// irq_test: machine interrupts (ENABLE_IRQ). The CLINT's software and timer interrupts, the
// UART's external one (stdin.txt holds one byte), mie/mip, the global enable (mstatus.MIE in
// M-mode, always in U-mode), priority, preemption (the interrupted instruction runs exactly
// once, a stalled DIV included), WFI, and GXF: no interrupt is taken while G = 1.
//
// start.s's handler logs each interrupt (cause, mepc, mstatus at entry), clears its source
// (msip = 0, mtimecmp = all ones, or reads the UART byte) and returns to mepc unchanged.
#include <stdint.h>

#ifndef CFG_M
#define CFG_M 1
#endif
#ifndef CFG_GXF
#define CFG_GXF 1
#endif
#ifndef CFG_MTE
#define CFG_MTE 1
#endif

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)   // synchronous traps (start.s)
#define MMODE_RETURN (*(volatile uint32_t *)0x80000104)
#define IRQ_N        (*(volatile uint32_t *)0x80000110)   // interrupts taken so far
#define LOG_CAUSE    ((volatile uint32_t *)0x80000120)
#define LOG_EPC      ((volatile uint32_t *)0x80000160)
#define LOG_MSTATUS  ((volatile uint32_t *)0x800001A0)
#define RX_BYTE      (*(volatile uint32_t *)0x800001E0)   // what the external handler read
#define LAST_VEC     (*(volatile uint32_t *)0x800001F0)   // set by a vector table entry
#define LOG_VEC      ((volatile uint32_t *)0x80000220)    // per interrupt: vector used (0: direct)
extern void vec_table(void);
#define G_FLAG_A     (*(volatile uint32_t *)0x80000200)   // set by the guarded stubs
#define G_FLAG_B     (*(volatile uint32_t *)0x80000204)

#define CLINT_MSIP   (*(volatile uint32_t *)0x02000000)
#define MTIMECMP_LO  (*(volatile uint32_t *)0x02004000)
#define MTIMECMP_HI  (*(volatile uint32_t *)0x02004004)
#define MTIME_LO     (*(volatile uint32_t *)0x0200BFF8)

#define NO_TRAP 0xFFFFFFFFu
#define IRQ_MSI 0x80000003u
#define IRQ_MTI 0x80000007u
#define IRQ_MEI 0x8000000Bu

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

static inline uint32_t csr_mip(void) { uint32_t v; __asm__ volatile("csrr %0, mip" : "=r"(v)); return v; }
static inline void set_mie(uint32_t v) { __asm__ volatile("csrw mie, %0" :: "r"(v)); }
static inline void mie_global_off(void) { __asm__ volatile("csrci mstatus, 8"); }
static inline void timer_off(void) { MTIMECMP_HI = 0xFFFFFFFFu; MTIMECMP_LO = 0xFFFFFFFFu; }
static inline void timer_in(uint32_t ticks) {       // mtime stays below 2^32 in this test
    MTIMECMP_HI = 0xFFFFFFFFu;
    MTIMECMP_LO = MTIME_LO + ticks;
    MTIMECMP_HI = 0;
}

// U-mode helpers (see programs/priv_test): drop to U at fn, back when fn does ecall a0 = 1.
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
void __attribute__((noinline)) u_wfi(void)  { __asm__ volatile("wfi\nli a0, 1\necall" ::: "a0"); }
void __attribute__((noinline)) u_spin(void) { __asm__ volatile("nop\nnop\nli a0, 1\necall" ::: "a0"); }

#if CFG_GXF
// Guarded stubs (entered by genter at gxf_vec, left by gexit). A raises the software
// interrupt from inside guarded code and runs on; B just marks that it ran.
void __attribute__((naked)) guarded_a(void) {
    __asm__ volatile("lui t0, 0x2000\nli t1, 1\nsw t1, 0(t0)\n"      // CLINT msip = 1
                     "nop\nnop\nnop\nnop\nnop\nnop\n"
                     "lui t0, 0x80000\nsw t1, 0x200(t0)\n"            // G_FLAG_A = 1
                     ".insn r 0x5B, 0, 1, x0, x0, x0");               // gexit
}
void __attribute__((naked)) guarded_b(void) {
    __asm__ volatile("lui t0, 0x80000\nli t1, 1\nsw t1, 0x204(t0)\n" // G_FLAG_B = 1
                     ".insn r 0x5B, 0, 1, x0, x0, x0");
}
#endif

int main(void) {
    print("== irq_test ==\n");
    uint32_t n, at, v;

    // --- Reset state; mip follows the lines whatever mie says.
    __asm__ volatile("csrr %0, mie" : "=r"(v));
    check("mie resets to 0", v, 0);
    check("mip: only MEIP (the UART byte is waiting)", csr_mip(), 0x800);

    // --- Software interrupt: pending, enabled in mie, but mstatus.MIE = 0 in M-mode.
    CLINT_MSIP = 1;
    check("mip.MSIP follows the CLINT", csr_mip() & 0x8, 0x8);
    set_mie(0x8);
    __asm__ volatile("nop\nnop\nnop\nnop");
    check("M-mode, MIE = 0: not taken", IRQ_N, 0);
    // Setting MIE: taken at the very next instruction, which then runs once after mret.
    __asm__ volatile("la %0, 1f\ncsrsi mstatus, 8\n1: nop\n" : "=&r"(at));
    check("MSI taken once", IRQ_N, 1);
    check("MSI cause", LOG_CAUSE[0], IRQ_MSI);
    check("MSI mepc = the next instruction", LOG_EPC[0], at);
    check("at entry: MPP = M, MPIE = 1, MIE = 0", LOG_MSTATUS[0] & 0x1888, 0x1880);
    __asm__ volatile("csrr %0, mstatus" : "=r"(v));
    check("after mret: MIE back to 1", v & 0x8, 0x8);
    check("handler cleared MSIP", csr_mip() & 0x8, 0);
    mie_global_off();
    set_mie(0);

    // --- Timer interrupt: pending without MIE first, then taken.
    set_mie(0x80);
    timer_in(40);
    while (!(csr_mip() & 0x80)) {}
    check("MTIP pending with MIE = 0: not taken", IRQ_N, 1);
    __asm__ volatile("csrsi mstatus, 8\nnop");
    check("MTI taken", IRQ_N, 2);
    check("MTI cause", LOG_CAUSE[1], IRQ_MTI);
    check("handler cleared MTIP", csr_mip() & 0x80, 0);
    mie_global_off();
    set_mie(0);

    // --- mtvec MODE: WARL to direct (00) and vectored (01); a vectored BASE is 64-byte aligned.
    uint32_t vt = (uint32_t)&vec_table;
    check("vec_table is 64-byte aligned", vt & 63, 0);
    __asm__ volatile("csrw mtvec, %1\ncsrr %0, mtvec" : "=r"(v) : "r"(vt + 0x24 + 1));
    check("vectored: BASE aligned down to 64 bytes", v, vt | 1);
    __asm__ volatile("csrw mtvec, %1\ncsrr %0, mtvec" : "=r"(v) : "r"(0x100u | 2));
    check("MODE 2 isn't supported: direct", v, 0x100);
    __asm__ volatile("csrw mtvec, %1\ncsrr %0, mtvec" : "=r"(v) : "r"(0x100u | 3));
    check("MODE 3 isn't supported: direct", v, 0x100);
    // In vectored mode an exception still goes to BASE (entry 0).
    __asm__ volatile("csrw mtvec, %0" :: "r"(vt | 1));
    LAST_VEC = 0;
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("ecall");
    check("vectored: ecall reaches BASE", LAST_VEC, 0xEE);
    check("vectored: ecall cause", TRAP_MCAUSE, 11);
    LAST_VEC = 0;

    // --- All three pending (vectored mode): taken back to back in priority order (MEI, MSI,
    // MTI), each through its own vector, all at the same instruction, which then runs once.
    CLINT_MSIP = 1;
    MTIMECMP_HI = 0; MTIMECMP_LO = 0;
    while ((csr_mip() & 0x888) != 0x888) {}
    set_mie(0x888);
    n = IRQ_N;
    uint32_t once;
    __asm__ volatile("li t3, 0\nla %1, 1f\ncsrsi mstatus, 8\n1: addi t3, t3, 1\nmv %0, t3\n"
                     : "=&r"(once), "=&r"(at) :: "t3");
    check("three interrupts taken", IRQ_N - n, 3);
    check("1st: external", LOG_CAUSE[n], IRQ_MEI);
    check("2nd: software", LOG_CAUSE[n + 1], IRQ_MSI);
    check("3rd: timer", LOG_CAUSE[n + 2], IRQ_MTI);
    check("all at the preempted instruction (1)", LOG_EPC[n], at);
    check("all at the preempted instruction (2)", LOG_EPC[n + 1], at);
    check("all at the preempted instruction (3)", LOG_EPC[n + 2], at);
    check("the preempted instruction ran once", once, 1);
    check("the external handler read the UART byte", RX_BYTE, 'Z');
    check("1st through vector 11", LOG_VEC[n], 11);
    check("2nd through vector 3", LOG_VEC[n + 1], 3);
    check("3rd through vector 7", LOG_VEC[n + 2], 7);
    check("earlier ones went direct", LOG_VEC[0], 0);
    __asm__ volatile("csrw mtvec, %0" :: "r"(0x100u));
    check("nothing pending after", csr_mip(), 0);
    mie_global_off();
    set_mie(0);

#if CFG_M
    // --- A DIV that is stalling when the interrupt arrives finishes, is preempted, and runs
    // again after mret with the right result.
    set_mie(0x8);
    n = IRQ_N;
    uint32_t q;
    __asm__ volatile("csrsi mstatus, 8\nli t4, 1000\nli t5, 7\nla %1, 1f\nli t6, 1\n"
                     "sw t6, 0(%2)\n"                        // msip = 1: pending from the DIV's 1st cycle
                     "1: div %0, t4, t5\n"
                     : "=&r"(q), "=&r"(at) : "r"(&CLINT_MSIP) : "t4", "t5", "t6", "memory");
    check("interrupt during a DIV: taken once", IRQ_N - n, 1);
    check("mepc = the DIV", LOG_EPC[n], at);
    check("DIV result after mret", q, 142);
    mie_global_off();
    set_mie(0);
#endif

    // --- WFI: waits for a pending interrupt enabled in mie, even with MIE = 0, and doesn't
    // take it then.
    set_mie(0x80);
    n = IRQ_N;
    uint32_t t0, t1;
    timer_in(300);
    t0 = MTIME_LO;
    __asm__ volatile("wfi");
    t1 = MTIME_LO;
    check("WFI waited for the timer", t1 - t0 >= 290, 1);
    check("WFI with MIE = 0: nothing taken", IRQ_N, n);
    timer_off();
    while (csr_mip() & 0x80) {}
    // With MIE = 1 the WFI completes and the interrupt is taken at the next instruction.
    timer_in(100);
    __asm__ volatile("csrsi mstatus, 8\nwfi\n1: nop\nla %0, 1b\n" : "=&r"(at));
    check("WFI then the timer interrupt", IRQ_N - n, 1);
    check("mepc = WFI + 4", LOG_EPC[n], at);
    mie_global_off();
    set_mie(0);

    // --- U-mode: WFI is illegal; an enabled interrupt is taken even with mstatus.MIE = 0.
    TRAP_MCAUSE = NO_TRAP;
    drop_to_umode(u_wfi);
    check("U-mode WFI: illegal", TRAP_MCAUSE, 2);
    // MIE and MPIE both 0, so the drop's mret leaves MIE = 0 in U-mode too.
    __asm__ volatile("csrc mstatus, %0" :: "r"(0x88u));
    CLINT_MSIP = 1;
    set_mie(0x8);
    n = IRQ_N;
    drop_to_umode(u_spin);
    check("U-mode, MIE = 0: taken", IRQ_N - n, 1);
    check("U-mode: mepc = first U instruction", LOG_EPC[n], (uint32_t)&u_spin);
    check("U-mode: MPP = U, and MIE was 0 there (MPIE = 0)", LOG_MSTATUS[n] & 0x1880, 0);
    mie_global_off();
    set_mie(0);

#if CFG_GXF
    // --- GXF: an interrupt raised inside guarded code waits for gexit; mepc is the return
    // address, never a guarded PC.
    set_mie(0x8);
    __asm__ volatile("csrw 0x7D1, %0" :: "r"((uint32_t)&guarded_a));
    G_FLAG_A = 0;
    n = IRQ_N;
    __asm__ volatile("csrsi mstatus, 8\nla %0, 1f\n"
                     ".insn r 0x5B, 0, 0, x0, x0, x0\n"     // genter
                     "1: nop\n" : "=&r"(at) :: "t0", "t1", "memory");
    check("guarded code ran to the end", G_FLAG_A, 1);
    check("taken once, after gexit", IRQ_N - n, 1);
    check("mepc = gexit's return address", LOG_EPC[n], at);
    mie_global_off();
    // A pending interrupt is taken before genter (still G = 0); genter then runs.
    __asm__ volatile("csrw 0x7D1, %0" :: "r"((uint32_t)&guarded_b));
    G_FLAG_B = 0;
    CLINT_MSIP = 1;
    n = IRQ_N;
    __asm__ volatile("la %0, 1f\ncsrsi mstatus, 8\n"
                     "1: .insn r 0x5B, 0, 0, x0, x0, x0\n" : "=&r"(at) :: "t0", "t1", "memory");
    check("pending at genter: taken first", IRQ_N - n, 1);
    check("mepc = the genter", LOG_EPC[n], at);
    check("genter ran after mret", G_FLAG_B, 1);
    mie_global_off();
    set_mie(0);
#endif

#if CFG_MTE
    // --- An interrupted IRG runs once: the tag sequence is the same wherever the timer lands.
    uint32_t tag_ref = 0, tag_bad = 0, on_irg = 0;
    for (uint32_t k = 0; k < 17; k++) {            // round 0: no interrupt, the reference
        uint32_t tag, lo, hi;
        IRQ_N = 0;
        MTIMECMP_HI = 0;
        MTIMECMP_LO = MTIME_LO + 16 + k;
        set_mie(k ? 0x80 : 0);
        __asm__ volatile("csrw 0x7CC, %3\n la %1, 1f\n la %2, 2f\n csrsi mstatus, 8\n"
                         "1: .rept 40\n .insn r 0x2B, 0, 0, %0, x0, x0\n .endr\n"
                         "2: csrci mstatus, 8\n"
                         : "=&r"(tag), "=&r"(lo), "=&r"(hi) : "r"(1) : "memory");
        if (k == 0) tag_ref = tag;
        else if (tag != tag_ref) tag_bad++;
        if (IRQ_N == 1 && LOG_EPC[0] >= lo && LOG_EPC[0] < hi) on_irg++;
    }
    MTIMECMP_HI = 0xFFFFFFFFu;
    set_mie(0);
    check("IRG: every interrupt landed on one", on_irg, 16);
    check("IRG: same tag sequence every time", tag_bad, 0);
#endif

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
