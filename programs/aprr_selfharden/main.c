// APRR attack demo: self-hardens a locked RW region at runtime with one aprr write --
// no pmpcfg edit, no TLB flush -- and a subsequent stray store is blocked.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define TRAP_MTVAL   (*(volatile uint32_t *)0x80000108)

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

static inline void write_pmpcfg0(uint32_t v)  { __asm__ volatile("csrw 0x3A0, %0" :: "r"(v)); }
static inline void write_pmpaddr0(uint32_t v) { __asm__ volatile("csrw 0x3B0, %0" :: "r"(v)); }
static inline void write_pmpaddr1(uint32_t v) { __asm__ volatile("csrw 0x3B1, %0" :: "r"(v)); }
static inline void write_aprr(uint32_t v)     { __asm__ volatile("csrw 0x7CF, %0" :: "r"(v)); }

#define APRR_LOCK 0x80000000u
#define M_ALL     0x7u
#define M_NO_W    0x5u
#define APRR(e0, e1, e2, e3) ((e0) | ((e1) << 3) | ((e2) << 6) | ((e3) << 9))

static uint32_t kernel_config; // the "sensitive kernel data" being protected

int main() {
    print("=== APRR self-hardening demo ===\n");

    print("boot: RW data region, PMP entry locked (so M-mode itself is checked)...\n");
    write_pmpaddr0(0x00004000);                            // entry0: IMEM TOR
    write_pmpaddr1(((uint32_t)&kernel_config) >> 2);        // entry1: NA4 on kernel_config
    write_pmpcfg0(0x0000930D);                              // entry0=TOR|RX, entry1=L|NA4|RW

    TRAP_MCAUSE = 0;
    kernel_config = 0x1000;
    check("initial config write OK", TRAP_MCAUSE, 0);

    print("self-harden: drop W via aprr, lock it...\n");
    write_aprr(APRR_LOCK | APRR(M_ALL, M_NO_W, M_ALL, M_ALL));

    print("attacker/bug: stray store into kernel_config...\n");
    TRAP_MCAUSE = 0;
    TRAP_MTVAL = 0;
    *(volatile uint32_t *)&kernel_config = 0xDEADBEEF; // should be blocked

    if (TRAP_MCAUSE == 26) {
        print("  blocked: cause=26 (APRR overlay), no pmpcfg edit was needed\n");
    } else {
        print("  NOT blocked (BUG)\n");
    }
    check("stray store blocked", TRAP_MCAUSE, 26);
    check("mtval = kernel_config addr", TRAP_MTVAL, (uint32_t)&kernel_config);
    check("kernel_config unchanged", kernel_config, 0x1000);

    // Containment, not just mechanism: a compromised kernel tries to re-open W by rewriting
    // aprr. The mask was locked (APRR_LOCK above) and is AND-only, so the widen is a no-op and
    // the region stays protected.
    print("attacker: try to re-open W by rewriting the (locked) aprr mask...\n");
    write_aprr(APRR(M_ALL, M_ALL, M_ALL, M_ALL)); // widen attempt: ignored (locked + AND-only)
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&kernel_config = 0x0BADF00D;
    check("attacker cannot re-open the region (cause 26)", TRAP_MCAUSE, 26);
    check("kernel_config still unchanged", kernel_config, 0x1000);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
