// Zfinx: single-precision FP on the integer registers (phase-v2-5-stretch.md 5.3). The unit's
// arithmetic is checked bit for bit against the host in sim/verilator/fpu; this checks it in the
// core: every instruction's decode and operands, compiled C, fcsr, rounding modes, illegal
// encodings, U-mode, the guarded fcsr bank, fixed latency, and interrupts around a divide.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN (*(volatile uint32_t *)0x80000104)
#define TRAPS        (*(volatile uint32_t *)0x80000108)
#define IRQS         (*(volatile uint32_t *)0x8000010C)
#define IRQ_MEPC     (*(volatile uint32_t *)0x80000110)
#define IRQ_FFLAGS   (*(volatile uint32_t *)0x80000114)
#define MTIMECMP_LO  (*(volatile uint32_t *)0x02004000)
#define MTIMECMP_HI  (*(volatile uint32_t *)0x02004004)
#define MTIME_LO     (*(volatile uint32_t *)0x0200BFF8)

void print(const char *s) { while (*s) UART_ADDR = *s++; }
void print_hex(unsigned int x) {
    static const char h[] = "0123456789abcdef";
    for (int i = 7; i >= 0; i--) UART_ADDR = h[(x >> (i * 4)) & 0xf];
}
static int pass_count = 0, fail_count = 0;
void check(const char *name, uint32_t got, uint32_t expected) {
    print(name);
    if (got == expected) { print(" OK\n"); pass_count++; }
    else { print(" FAIL (got=0x"); print_hex(got); print(" exp=0x"); print_hex(expected); print(")\n"); fail_count++; }
}

#define CSRW(a, v) __asm__ volatile("csrw " #a ", %0" :: "r"((uint32_t)(v)))
#define CSRR(a) ({ uint32_t _v; __asm__ volatile("csrr %0, " #a : "=r"(_v)); _v; })
#define FFLAGS 0x001
#define FP1(insn, a) ({ uint32_t _r; __asm__ volatile(insn : "=r"(_r) : "r"((uint32_t)(a))); _r; })
#define FP2(insn, a, b) ({ uint32_t _r; __asm__ volatile(insn : "=r"(_r) : "r"((uint32_t)(a)), "r"((uint32_t)(b))); _r; })
#define FP3(insn, a, b, c) ({ uint32_t _r; __asm__ volatile(insn : "=r"(_r) \
    : "r"((uint32_t)(a)), "r"((uint32_t)(b)), "r"((uint32_t)(c))); _r; })

#define ONE   0x3F800000u
#define TWO   0x40000000u
#define THREE 0x40400000u
#define FOUR  0x40800000u
#define INF   0x7F800000u
#define QNAN  0x7FC00000u
#define SNAN  0x7F800001u
#define NEG   0x80000000u

extern void u_fp_fn(void), g_fp_stub(void), irq_fdiv_tgt(void);
extern void g_ill(void), g_ill_op(void), g_ill_th(void), g_mret(void), g_dbl(void), g_dbl_th(void);
extern uint32_t irq_fdiv(uint32_t a, uint32_t b, uint32_t delay);
extern volatile uint32_t u_out[3], g_out[4], g_flt[4];

static uint32_t bits(float f) { union { float f; uint32_t u; } x; x.f = f; return x.u; }

static void drop_to_umode(void (*fn)(void)) {
    volatile uint32_t *ret = &MMODE_RETURN;
    __asm__ volatile(
        "la   t0, 1f\n sw t0, 0(%[ret])\n csrw mepc, %[fn]\n"
        "li   t0, 0x1800\n csrc mstatus, t0\n mret\n"
        "1:\n"
        : : [fn] "r"(fn), [ret] "r"(ret)
        : "t0", "t1", "t2", "a0", "a1", "a2", "a3", "a4", "a5", "ra", "memory");
}
static void do_genter(void) {
    __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0\n"
        ::: "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
            "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
}
// genter whose stub may come back through the trap handler or its own mret (to 1:).
static void __attribute__((noinline)) do_genter_ret(void) {
    __asm__ volatile("la t0, 1f\n lui t1, 0x80000\n sw t0, 0x104(t1)\n"
        ".option push\n .option norvc\n .insn r 0x5B, 0, 0, x0, x0, x0\n 1: nop\n nop\n .option pop\n"
        ::: "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
            "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
}
// Cycles of one fdiv with these operands (the csrr pair around it is constant).
static uint32_t __attribute__((noinline)) div_cycles(uint32_t a, uint32_t b) {
    uint32_t t0, t1, r;
    __asm__ volatile(".p2align 2\n csrr %0, mcycle\n fdiv.s %2, %3, %4, rne\n csrr %1, mcycle"
                     : "=&r"(t0), "=&r"(t1), "=&r"(r) : "r"(a), "r"(b));
    return t1 - t0;
}
static uint32_t __attribute__((noinline)) fma_cycles(uint32_t a, uint32_t b, uint32_t c) {
    uint32_t t0, t1, r;
    __asm__ volatile(".p2align 2\n csrr %0, mcycle\n fmadd.s %2, %3, %4, %5, rne\n csrr %1, mcycle"
                     : "=&r"(t0), "=&r"(t1), "=&r"(r) : "r"(a), "r"(b), "r"(c));
    return t1 - t0;
}

int main(void) {
    print("=== Zfinx ===\n");

    print("[1] every instruction\n");
    check("fcsr resets to 0", CSRR(0x003), 0);
    check("fadd 1.5 + 2.25", FP2("fadd.s %0, %1, %2", 0x3FC00000, 0x40100000), 0x40700000);
    check("fsub 1 - 3", FP2("fsub.s %0, %1, %2", ONE, THREE), NEG | TWO);
    check("fmul 1.5 * -2", FP2("fmul.s %0, %1, %2", 0x3FC00000, NEG | TWO), NEG | THREE);
    check("fdiv 1 / 3", FP2("fdiv.s %0, %1, %2", ONE, THREE), 0x3EAAAAAB);
    check("fsqrt 2", FP1("fsqrt.s %0, %1", TWO), 0x3FB504F3);
    check("fmadd 2*3+4", FP3("fmadd.s %0, %1, %2, %3", TWO, THREE, FOUR), 0x41200000);
    check("fmsub 2*3-4", FP3("fmsub.s %0, %1, %2, %3", TWO, THREE, FOUR), TWO);
    check("fnmsub -(2*3)+4", FP3("fnmsub.s %0, %1, %2, %3", TWO, THREE, FOUR), NEG | TWO);
    check("fnmadd -(2*3)-4", FP3("fnmadd.s %0, %1, %2, %3", TWO, THREE, FOUR), 0xC1200000);
    check("fmadd rounds once", FP3("fmadd.s %0, %1, %2, %3", 0x3F800001, 0x3F800001, 0xBF800002), 0x28800000);
    check("fsgnj", FP2("fsgnj.s %0, %1, %2", ONE, NEG), NEG | ONE);
    check("fsgnjn", FP2("fsgnjn.s %0, %1, %2", ONE, NEG), ONE);
    check("fsgnjx", FP2("fsgnjx.s %0, %1, %2", NEG | ONE, NEG), ONE);
    check("fmin -0, +0", FP2("fmin.s %0, %1, %2", 0, NEG), NEG);
    check("fmax NaN, 1", FP2("fmax.s %0, %1, %2", QNAN, ONE), ONE);
    check("feq", FP2("feq.s %0, %1, %2", 0, NEG), 1);
    check("feq 1, 2", FP2("feq.s %0, %1, %2", ONE, TWO), 0);
    check("flt 1 < 2", FP2("flt.s %0, %1, %2", ONE, TWO), 1);
    check("flt 2 < 1", FP2("flt.s %0, %1, %2", TWO, ONE), 0);
    check("fle 1 <= 2", FP2("fle.s %0, %1, %2", ONE, TWO), 1);
    check("fle 2 <= 1", FP2("fle.s %0, %1, %2", TWO, ONE), 0);
    check("fle 2 <= 2", FP2("fle.s %0, %1, %2", TWO, TWO), 1);
    check("fclass -inf", FP1("fclass.s %0, %1", NEG | INF), 1);
    check("fclass sNaN", FP1("fclass.s %0, %1", SNAN), 1u << 8);
    check("fcvt.w.s -2.5 rne", FP1("fcvt.w.s %0, %1, rne", 0xC0200000), (uint32_t)-2);
    check("fcvt.w.s -2.5 rmm", FP1("fcvt.w.s %0, %1, rmm", 0xC0200000), (uint32_t)-3);
    check("fcvt.wu.s 3e9", FP1("fcvt.wu.s %0, %1, rtz", 0x4F32D05E), 3000000000u);
    check("fcvt.wu.s -1 saturates", FP1("fcvt.wu.s %0, %1, rtz", NEG | ONE), 0);
    check("fcvt.s.w -7", FP1("fcvt.s.w %0, %1", -7), 0xC0E00000);
    check("fcvt.s.wu 2^32-1", FP1("fcvt.s.wu %0, %1", 0xFFFFFFFFu), 0x4F800000);
    check("min subnormal / 2 ties to 0", FP2("fdiv.s %0, %1, %2", 1, TWO), 0);
    check("subnormal sum is exact", FP2("fadd.s %0, %1, %2", 0x007FFFFF, 1), 0x00800000);

    print("[2] compiled C\n");
    {
        volatile float half = 0.5f, two = 2.0f;
        float sum = 0.0f;
        for (int i = 1; i <= 100; i++) sum += (float)i * half;
        check("sum of i / 2", bits(sum), 0x451DD000);
        check("(int)(-sum)", (uint32_t)(int)-sum, (uint32_t)-2525);
        float x = 1.0f;
        for (int i = 0; i < 6; i++) x = (x + two / x) * half;
        int32_t ulp = (int32_t)(bits(x) - 0x3FB504F3);
        check("Newton sqrt(2) within 1 ulp", ulp >= -1 && ulp <= 1, 1);
        check("compare and branch", (x > 1.41f && x < 1.42f), 1);
    }

    print("[3] fcsr\n");
    CSRW(0x003, 0xFFFFFFFF);
    check("fcsr WARL", CSRR(0x003), 0xFF);
    check("frm", CSRR(0x002), 7);
    check("fflags", CSRR(0x001), 0x1F);
    CSRW(0x001, 0);
    check("fflags write leaves frm", CSRR(0x003), 0xE0);
    CSRW(0x002, 0);
    (void)FP2("fadd.s %0, %1, %2", ONE, TWO);
    check("an exact op raises nothing", CSRR(0x001), 0);
    (void)FP2("fdiv.s %0, %1, %2", ONE, THREE);
    check("NX", CSRR(0x001), 0x01);
    (void)FP2("fdiv.s %0, %1, %2", ONE, 0);
    check("sticky, DZ added", CSRR(0x001), 0x09);
    (void)FP2("fmul.s %0, %1, %2", 0x7F7FFFFF, TWO);
    check("OF added", CSRR(0x001), 0x0D);
    (void)FP2("fmul.s %0, %1, %2", 0x00800001, 0x3F000000);
    check("UF added", CSRR(0x001), 0x0F);
    check("inf - inf", FP2("fsub.s %0, %1, %2", INF, INF), QNAN);
    check("NV added", CSRR(0x001), 0x1F);

    print("[4] rounding modes, illegal encodings\n");
    CSRW(0x003, 0);
    CSRW(0x002, 1);
    check("dynamic RTZ", FP2("fdiv.s %0, %1, %2, dyn", ONE, THREE), 0x3EAAAAAA);
    check("static RUP beats frm", FP2("fdiv.s %0, %1, %2, rup", ONE, THREE), 0x3EAAAAAB);
    CSRW(0x002, 2);
    check("dynamic RDN, negative", FP2("fdiv.s %0, %1, %2, dyn", NEG | ONE, THREE), 0xBEAAAAAB);
    CSRW(0x003, 5 << 5);
    TRAPS = 0; TRAP_MCAUSE = 0;
    uint32_t r = 0x1234;
    __asm__ volatile("fdiv.s %0, %1, %2, dyn" : "+r"(r) : "r"(ONE), "r"(THREE));
    check("dynamic with frm = 5: illegal", TRAPS == 1 && TRAP_MCAUSE == 2, 1);
    check("rd untouched", r, 0x1234);
    check("no flags", CSRR(0x001), 0);
    check("static mode still runs", FP2("fdiv.s %0, %1, %2, rne", ONE, THREE), 0x3EAAAAAB);
    check("no rounding: frm doesn't matter", FP2("flt.s %0, %1, %2", ONE, TWO), 1);
    CSRW(0x003, 0);
    TRAPS = 0;
    __asm__ volatile(".insn r 0x53, 5, 0x00, x0, x0, x0");   // fadd.s rm = 5
    __asm__ volatile(".insn r 0x53, 6, 0x00, x0, x0, x0");   // fadd.s rm = 6
    __asm__ volatile(".insn r 0x53, 0, 0x01, x0, x0, x0");   // fadd.d
    __asm__ volatile(".insn r 0x43, 0, 0x01, x0, x0, x0");   // fmadd.d
    __asm__ volatile(".insn r 0x53, 3, 0x10, x0, x0, x0");   // fsgnj funct3 = 3
    __asm__ volatile(".insn r 0x53, 2, 0x14, x0, x0, x0");   // fmin funct3 = 2
    __asm__ volatile(".insn r 0x53, 3, 0x50, x0, x0, x0");   // fcmp funct3 = 3
    __asm__ volatile(".insn r 0x53, 0, 0x70, x0, x0, x0");   // fmv.x.w (F only)
    __asm__ volatile(".insn r 0x53, 0, 0x78, x0, x0, x0");   // fmv.w.x (F only)
    __asm__ volatile(".insn r 0x53, 0, 0x2C, x0, x0, x1");   // fsqrt rs2 != 0
    __asm__ volatile(".insn r 0x53, 0, 0x60, x0, x0, x2");   // fcvt.l.s
    check("11 reserved encodings trap", TRAPS, 11);
    __asm__ volatile("fadd.s x0, %0, %1" :: "r"(ONE), "r"(TWO));
    uint32_t z; __asm__ volatile("mv %0, x0" : "=r"(z));
    check("x0 stays 0", z, 0);

    print("[5] U-mode\n");
    TRAPS = 0;
    drop_to_umode(u_fp_fn);
    check("no trap", TRAPS, 0);
    check("1 / 3", u_out[0], 0x3EAAAAAB);
    check("fflags", u_out[1], 1);
    check("fcsr after csrwi frm, 3", u_out[2], 0x61);

    print("[6] the guarded fcsr bank\n");
    CSRW(0x003, (1 << 5) | 0x10);          // kernel: RTZ, NV
    CSRW(0x7D1, (uint32_t)g_fp_stub);
    do_genter();
    check("guarded code starts with fcsr 0", g_out[0], 0);
    check("kernel frm doesn't steer it", g_out[1], 0x3EAAAAAB);
    check("guarded 1 / 0", g_out[2], INF);
    check("guarded flags accrue in its bank", g_out[3], 0x09);
    check("kernel fcsr unchanged", CSRR(0x003), (1 << 5) | 0x10);
    do_genter();
    check("cleared again at the next genter", g_out[0], 0);
    TRAPS = 0;                             // a guarded FP fault: handler, gret, retry
    CSRW(0x7D1, (uint32_t)g_ill);
    CSRW(0x7D4, (uint32_t)g_ill_th);
    do_genter_ret();
    check("guarded illegal frm: gxf_epc", g_flt[1], (uint32_t)g_ill_op);
    check("guarded illegal frm: gxf_cause", g_flt[2], 2);
    check("its handler sees the guarded fcsr", g_flt[3], (5 << 5) | 0x08);
    check("fcsr after gret and the retry", g_flt[0], (1 << 5) | 0x08);
    check("the kernel saw no trap", TRAPS, 0);
    check("kernel fcsr unchanged", CSRR(0x003), (1 << 5) | 0x10);
    CSRW(0x7D1, (uint32_t)g_mret);         // out of G by mret, flags live
    do_genter_ret();
    check("after a guarded mret: kernel fcsr", CSRR(0x003), (1 << 5) | 0x10);
    CSRW(0x7D1, (uint32_t)g_dbl);          // out of G by a double fault, flags live
    CSRW(0x7D4, (uint32_t)g_dbl_th);
    do_genter_ret();
    check("guarded double fault: cause 27", TRAPS == 1 && TRAP_MCAUSE == 27, 1);
    check("after it: kernel fcsr", CSRR(0x003), (1 << 5) | 0x10);
    CSRW(0x003, 0);

    print("[7] latency doesn't depend on the operands\n");
    uint32_t d = div_cycles(ONE, THREE), m = fma_cycles(ONE, THREE, TWO);
    check("fdiv: 9 cycles", d, 1 + 9);
    check("fdiv by zero", div_cycles(ONE, 0), d);
    check("fdiv NaN", div_cycles(QNAN, SNAN), d);
    check("fdiv subnormals", div_cycles(1, 0x007FFFFF), d);
    check("fmadd: 5 cycles", m, 1 + 5);
    check("fmadd zeros", fma_cycles(0, 0, 0), m);
    check("fmadd cancellation", fma_cycles(ONE, ONE, NEG | ONE), m);

    print("[8] interrupts around a divide\n");
    int wrong = 0, hit = 0, dirty = 0;
    uint32_t seen = 0;
    MTIMECMP_HI = 0;
    __asm__ volatile("csrsi mstatus, 8");   // MIE
    for (uint32_t k = 0; k < 64; k++) {
        IRQS = 0;
        MTIMECMP_LO = MTIME_LO + 30 + k;
        CSRW(mie, 0x80);
        uint32_t q = irq_fdiv(ONE, THREE, 16);
        if (q != 0x3EAAAAAB || CSRR(0x001) != 1) wrong++;
        while (IRQS == 0) ;
        seen += IRQS;
        if (IRQ_MEPC == (uint32_t)irq_fdiv_tgt) {  // preempted: it must run again, from scratch
            hit++;
            if (IRQ_FFLAGS != 0) dirty++;
        }
    }
    __asm__ volatile("csrci mstatus, 8");
    MTIMECMP_HI = 0xFFFFFFFFu;
    check("result and flags right every time", wrong, 0);
    check("one interrupt per round", seen, 64);
    check("some preempted the divide itself", hit > 0, 1);
    check("a preempted divide raised no flags", dirty, 0);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
