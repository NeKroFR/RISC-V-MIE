// uart_rx_test -- a refused load must not consume a received UART byte.
//
// Reading the UART data register (0x40000000) clears the RX-ready flag, which is a side effect.
// Until the core grew a load-commit strobe (mem_re), Top.sv cleared the flag on ANY load opcode
// addressed to the UART, including one the core refused: a PMP-denied U-mode load dropped the
// byte, so a privileged reader lost input to an access that was supposed to have no effect.
//
// stdin.txt feeds "ABCDE". The byte 'A' is pending when this starts; a U-mode load of the data
// register is denied by PMP (no matching entry). Every byte must then arrive exactly once and
// in order: the M-mode reads get 'A'..'E', and after that no byte is pending. [5] also covers a
// read landing in the cycle a new byte is latched. With the old
// Top.sv the denied load ate 'A' (the buffer refilled with 'B'), so the reads got 'B', 'C'.
#include <stdint.h>

#define UART_ADDR     (*(volatile uint32_t *)0x40000000)
#define UART_LSR      (*(volatile uint32_t *)0x40000004)
#define TRAP_MCAUSE   (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN  (*(volatile uint32_t *)0x80000104)
#define TRAP_MTVAL    (*(volatile uint32_t *)0x80000108)

void *memcpy(void *dest, const void *src, uint32_t n) {
    uint8_t *d = dest;
    const uint8_t *s = src;
    while (n--) *d++ = *s++;
    return dest;
}

void print(const char *s) {
    while (*s) UART_ADDR = *s++;
}

void print_hex(unsigned int x) {
    const char h[] = "0123456789abcdef";
    for (int i = 7; i >= 0; i--)
        UART_ADDR = h[(x >> (i * 4)) & 0xf];
}

static int pass_count = 0;
static int fail_count = 0;

void check(const char *name, uint32_t got, uint32_t expected) {
    print(name);
    if (got == expected) {
        print(" OK\n");
        pass_count++;
    } else {
        print(" FAIL (got=0x");
        print_hex(got);
        print(" exp=0x");
        print_hex(expected);
        print(")\n");
        fail_count++;
    }
}

// Bounded wait for RX-ready (LSR bit 0; reading LSR has no side effect). Returns 1 if ready.
static int wait_rx(void) {
    for (int i = 0; i < 1000; i++)
        if (UART_LSR & 1u) return 1;
    return 0;
}

void __attribute__((noinline)) umode_uart_load(void) {
    (void)UART_ADDR;                  // denied: no PMP entry covers the UART in U-mode
    __asm__ volatile("li a0, 1; ecall");
}

void drop_to_umode(void (*fn)(void)) {
    volatile uint32_t *ret_addr = &MMODE_RETURN;
    __asm__ volatile(
        "la t0, 1f\n"
        "sw t0, 0(%[ret])\n"
        "csrw mepc, %[fn]\n"
        "li t0, 0x1800\n"
        "csrc mstatus, t0\n"
        "mret\n"
        "1:\n"
        :
        : [fn] "r"(fn), [ret] "r"(ret_addr)
        : "t0", "memory"
    );
}

int main() {
    print("=== UART RX side-effect Test ===\n");

    print("[1] RX byte pending... ");
    check("rx ready", (uint32_t)wait_rx(), 1);

    // IMEM TOR RX (U-mode can fetch), DMEM NAPOT 64K RW; the UART is not covered, so with PMP
    // active a U-mode access to it matches nothing and is denied.
    print("[2] U-mode UART load denied... ");
    __asm__ volatile("csrw 0x3B0, %0" :: "r"(0x00004000u));  // pmpaddr0: IMEM top (TOR)
    __asm__ volatile("csrw 0x3B1, %0" :: "r"(0x20001FFFu));  // pmpaddr1: DMEM NAPOT 64K
    __asm__ volatile("csrw 0x3A0, %0" :: "r"(0x00001B0Du));  // entry0 TOR|RX, entry1 NAPOT|RW
    TRAP_MCAUSE = 0;
    TRAP_MTVAL = 0;
    drop_to_umode(umode_uart_load);
    check("mcause=5", TRAP_MCAUSE, 5);
    check("mtval=uart", TRAP_MTVAL, 0x40000000);
    __asm__ volatile("csrw 0x3A0, %0" :: "r"(0u));           // PMP off again

    print("[3] Denied load left 'A' pending... ");
    check("rx still ready", UART_LSR & 1u, 1);
    check("first byte is A", UART_ADDR & 0xFFu, 'A');

    print("[4] Then B and C, each exactly once... ");
    check("B ready", (uint32_t)wait_rx(), 1);
    check("second byte is B", UART_ADDR & 0xFFu, 'B');
    check("C ready", (uint32_t)wait_rx(), 1);
    check("third byte is C", UART_ADDR & 0xFFu, 'C');

    // [5] Two back-to-back reads of the data register: the first consumes 'D'; the second runs
    // in the very cycle the UART latches 'E' (rx_ready was 0), so it reads stale data and must
    // not clear the flag on top of the new byte. Before the fix, 'E' was silently lost.
    print("[5] Back-to-back reads don't drop the next byte... ");
    check("D ready", (uint32_t)wait_rx(), 1);
    uint32_t first, second;
    __asm__ volatile("lw %0, 0(%2)\n"
                     "lw %1, 0(%2)\n"
                     : "=&r"(first), "=&r"(second) : "r"(&UART_ADDR) : "memory");
    check("first read is D", first & 0xFFu, 'D');
    (void)second;                                      // stale buffer contents, unspecified
    check("E still arrives", (uint32_t)wait_rx(), 1);
    check("fifth byte is E", UART_ADDR & 0xFFu, 'E');
    check("input exhausted", (uint32_t)wait_rx(), 0);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
