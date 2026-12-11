// counter_test: Zicntr. What mcycle/minstret count, writes to them, the 64-bit carry, time,
// and U-mode access through mcounteren (0 at reset: no counter is visible to U-mode).
#include <stdint.h>

#ifndef CFG_M
#define CFG_M 1
#endif
#ifndef CFG_GXF
#define CFG_GXF 1
#endif

#define UART_ADDR     (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE   (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
#define MMODE_RETURN  (*(volatile uint32_t *)0x80000104)
#define NO_TRAP       0xFFFFFFFFu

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

// U-mode probes: each reads (or writes) one counter, then exits back to M (ecall, a0 = 1).
// The trap handler records mcause and skips a faulting instruction.
void __attribute__((noinline)) u_read_cycle(void)   { __asm__ volatile("csrr t0, cycle\nli a0, 1\necall" ::: "t0", "a0"); }
void __attribute__((noinline)) u_read_time(void)    { __asm__ volatile("csrr t0, time\nli a0, 1\necall" ::: "t0", "a0"); }
void __attribute__((noinline)) u_read_instret(void) { __asm__ volatile("csrr t0, instret\nli a0, 1\necall" ::: "t0", "a0"); }
void __attribute__((noinline)) u_write_cycle(void)  { __asm__ volatile("csrw cycle, zero\nli a0, 1\necall" ::: "a0"); }
void __attribute__((noinline)) u_read_mcycle(void)  { __asm__ volatile("csrr t0, mcycle\nli a0, 1\necall" ::: "t0", "a0"); }

// Drop to U-mode, run fn, come back when fn does the exit ecall (see programs/priv_test).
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
        : "t0", "memory");
}

#if CFG_GXF
// Guarded routines of different lengths, entered by genter (PC <- gxf_vec), left by gexit.
void __attribute__((naked)) guarded_short(void) {
    __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0");
}
void __attribute__((naked)) guarded_long(void) {
    __asm__ volatile("nop\nnop\nnop\nnop\nnop\nnop\nnop\nnop\n"
                     ".insn r 0x5B, 0, 1, x0, x0, x0");
}

// minstret and mcycle deltas across one genter ... gexit call into fn.
static void guarded_call(void (*fn)(void), uint32_t *d_ir, uint32_t *d_cy) {
    uint32_t i0, i1, c0, c1;
    __asm__ volatile("csrw 0x7D1, %0" :: "r"((uint32_t)fn));   // gxf_vec
    __asm__ volatile("csrr %0, minstret\ncsrr %2, mcycle\n"
                     ".insn r 0x5B, 0, 0, x0, x0, x0\n"     // genter
                     "csrr %1, minstret\ncsrr %3, mcycle\n"
                     : "=&r"(i0), "=&r"(i1), "=&r"(c0), "=&r"(c1) :: "memory");
    *d_ir = i1 - i0;
    *d_cy = c1 - c0;
}
#endif

static uint32_t u_probe(void (*fn)(void)) {
    TRAP_MCAUSE = NO_TRAP;
    drop_to_umode(fn);
    return TRAP_MCAUSE;   // NO_TRAP if fn's access was allowed (the exit ecall isn't recorded)
}

int main(void) {
    print("== counter_test ==\n");
    uint32_t a, b, c;

    // minstret counts every completed instruction: csrr, 8 nops, csrr -> 9 apart.
    __asm__ volatile("csrr %0, minstret\n"
                     "nop\nnop\nnop\nnop\nnop\nnop\nnop\nnop\n"
                     "csrr %1, minstret\n" : "=r"(a), "=r"(b));
    check("minstret: 8 nops between reads", b - a, 9);

    // mcycle counts clocks: one instruction per cycle here, so the same 9.
    __asm__ volatile("csrr %0, mcycle\n"
                     "nop\nnop\nnop\nnop\nnop\nnop\nnop\nnop\n"
                     "csrr %1, mcycle\n" : "=r"(a), "=r"(b));
    check("mcycle: 8 nops between reads", b - a, 9);

#if CFG_M
    // A MUL takes 2 cycles: mcycle sees both, minstret one instruction.
    uint32_t ia, ib;
    __asm__ volatile("csrr %0, mcycle\ncsrr %2, minstret\n"
                     ".insn r 0x33, 0, 1, t0, t0, t0\n"
                     "csrr %1, mcycle\ncsrr %3, minstret\n"
                     : "=r"(a), "=r"(b), "=r"(ia), "=r"(ib) :: "t0");
    check("mcycle across a 2-cycle MUL", b - a, 4);
    check("minstret across a MUL", ib - ia, 3);
#endif

    // time reads the cycle counter (no separate timer yet).
    __asm__ volatile("csrr %0, cycle\ncsrr %1, time\n" : "=r"(a), "=r"(b));
    check("time is the cycle count", b - a, 1);

    // A write wins over that cycle's increment, then counting resumes.
    __asm__ volatile("csrw minstret, %1\ncsrr %0, minstret\n" : "=r"(a) : "r"(100u));
    check("minstret written 100", a, 100);
    __asm__ volatile("csrw mcycle, %1\ncsrr %0, mcycle\n" : "=r"(a) : "r"(1000u));
    check("mcycle written 1000 (the write lands at the end of its cycle)", a, 1000);
    __asm__ volatile("csrw minstreth, %1\ncsrr %0, minstreth\n" : "=r"(a) : "r"(5u));
    check("minstreth written 5", a, 5);

    // Writing a high half doesn't stop the low half: the write lands after the increment.
    __asm__ volatile("csrw minstret, zero\ncsrw minstreth, zero\ncsrr %0, minstret\n" : "=r"(a));
    check("minstret keeps counting across a minstreth write", a, 1);
    __asm__ volatile("csrw mcycle, zero\ncsrw mcycleh, zero\ncsrr %0, mcycle\n" : "=r"(a));
    check("mcycle keeps counting across an mcycleh write", a, 1);
    // ...and writing the low half keeps the carry the increment made into the high half.
    __asm__ volatile("csrw minstreth, zero\ncsrw minstret, %1\ncsrw minstret, %1\n"
                     "csrr %0, minstreth\n" : "=r"(a) : "r"(0xFFFFFFFFu));
    check("minstret write after the low half wraps: carry kept", a, 1);

    // 64-bit carry: low half at all ones, the next instruction carries into the high half.
    __asm__ volatile("csrw minstreth, zero\ncsrw minstret, %3\n"
                     "csrr %0, minstreth\ncsrr %1, minstreth\ncsrr %2, minstret\n"
                     : "=r"(a), "=r"(b), "=r"(c) : "r"(0xFFFFFFFFu));
    check("minstreth before the carry", a, 0);
    check("minstreth after the carry", b, 1);
    check("minstret after the carry", c, 1);

#if CFG_GXF
    // Guarded code is invisible to the counters: the deltas around a guarded call are the
    // same whatever it runs (csrr, genter and csrr each count; nothing at G = 1 does).
    {
        uint32_t ir_s, cy_s, ir_l, cy_l;
        guarded_call(guarded_short, &ir_s, &cy_s);
        guarded_call(guarded_long, &ir_l, &cy_l);
        check("minstret across a short guarded call", ir_s, 3);
        check("minstret across a long guarded call", ir_l, 3);
        check("mcycle across a short guarded call", cy_s, 3);
        check("mcycle across a long guarded call", cy_l, 3);
    }
#endif

    // mcounteren: WARL to CY/TM/IR, 0 at reset, gates U-mode access.
    __asm__ volatile("csrr %0, mcounteren" : "=r"(a));
    check("mcounteren resets to 0", a, 0);
    check("U cycle, mcounteren=0: illegal", u_probe(u_read_cycle), 2);
    check("U time, mcounteren=0: illegal", u_probe(u_read_time), 2);
    check("U instret, mcounteren=0: illegal", u_probe(u_read_instret), 2);
    __asm__ volatile("csrw mcounteren, %1\ncsrr %0, mcounteren" : "=r"(a) : "r"(0xFFFFFFFFu));
    check("mcounteren keeps only CY/TM/IR", a, 7);
    __asm__ volatile("csrw mcounteren, %0" :: "r"(1u));   // CY only
    check("U cycle, CY=1: allowed", u_probe(u_read_cycle), NO_TRAP);
    check("U time, CY only: illegal", u_probe(u_read_time), 2);
    check("U instret, CY only: illegal", u_probe(u_read_instret), 2);
    __asm__ volatile("csrw mcounteren, %0" :: "r"(7u));
    check("U time, TM=1: allowed", u_probe(u_read_time), NO_TRAP);
    check("U instret, IR=1: allowed", u_probe(u_read_instret), NO_TRAP);
    check("U write to cycle: illegal (read-only)", u_probe(u_write_cycle), 2);
    check("U read of mcycle: illegal (M-level)", u_probe(u_read_mcycle), 2);
    __asm__ volatile("csrw mcounteren, zero");

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
