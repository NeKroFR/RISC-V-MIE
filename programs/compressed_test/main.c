// compressed_test: the C extension (Zca) end to end. Every 16-bit encoding's expansion is
// checked exhaustively by sim/verilator/rvc (rvc_ref); this program checks what only a whole
// core shows:
//   [forms]    each Zca instruction once (or a few times), against the value it must produce
//   [straddle] 32-bit instructions at pc[1] = 1 (spanning two IMEM words), incl. a load and
//              a jal (link = pc + 4)
//   [links]    c.jal/c.jalr link pc + 2
//   [traps]    c.ebreak, illegal and reserved encodings (cause 2, skipped by their length),
//              ecall and a misaligned c.lw at 2-aligned addresses (mepc keeps bit 1)
//   [warl]     mepc and the GXF vectors/epc drop bit 0
//   [fetch]    a straddling instruction's high half outside IMEM (cause 1, mtval = pc + 2),
//              a 16-bit one at the very top of IMEM runs
//   [pmp]      U-mode code across a PMP X boundary: the high half denied -> cause 1, mepc =
//              pc, mtval = pc + 2; a 16-bit one up to the boundary runs
//   [gxf]      genter at a 2-aligned site: gxf_ret = {return pc[31:1], M}, gexit lands there
#include <stdint.h>

#ifndef CFG_PMP
#define CFG_PMP 4
#endif
#ifndef CFG_GXF
#define CFG_GXF 1
#endif
#ifndef CFG_ZIFENCEI
#define CFG_ZIFENCEI 1
#endif

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN (*(volatile uint32_t *)0x80000104)
#define TRAP_MTVAL   (*(volatile uint32_t *)0x80000108)
#define TRAP_MEPC    (*(volatile uint32_t *)0x8000010C)
#define NO_TRAP      0xFFFFFFFFu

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

// One compressed op on a0 (= a) and a1 (= b), result from a0.
#define C2(op, a, b) ({ uint32_t _r;                                                       \
    __asm__ volatile("mv a0, %1\nmv a1, %2\n" op "\nmv %0, a0"                               \
                     : "=r"(_r) : "r"(a), "r"(b) : "a0", "a1"); _r; })

static volatile uint32_t buf[64];

// ---- [straddle] ----
static void straddle(void) {
    uint32_t a0v, a1v, a2v, ra_v, lbl, br;
    buf[5] = 0xCAFEF00Du;
    __asm__ volatile(
        "mv   a3, %[p]\n"
        "li   a0, 0\n"
        "li   a4, 0\n"
        ".balign 4\n"
        "c.nop\n"
        ".option push\n.option norvc\n"
        "addi a0, a0, 0x123\n"       // 4k+2: spans two words
        "lui  a1, 0x12345\n"         // 4k+6
        "lw   a2, 20(a3)\n"          // 4k+10
        "beq  a4, x0, 2f\n"          // 4k+14: taken
        "li   a4, 99\n"
        "2:\n"
        "jal  ra, 1f\n"              // spans; link = the address after it
        "0:\n"
        ".option pop\n"
        "c.nop\n"
        "1:\n"
        "mv   %[a0v], a0\n mv %[a1v], a1\n mv %[a2v], a2\n mv %[ra_v], ra\n mv %[br], a4\n"
        "la   %[lbl], 0b\n"
        : [a0v] "=r"(a0v), [a1v] "=r"(a1v), [a2v] "=r"(a2v), [ra_v] "=r"(ra_v), [lbl] "=r"(lbl),
          [br] "=r"(br)
        : [p] "r"(buf) : "a0", "a1", "a2", "a3", "a4", "ra", "memory");
    check("  addi at pc[1]=1", a0v, 0x123);
    check("  lui at pc[1]=1", a1v, 0x12345000);
    check("  lw at pc[1]=1", a2v, 0xCAFEF00Du);
    check("  beq at pc[1]=1 taken", br, 0);
    check("  jal at pc[1]=1: link = pc + 4", ra_v, lbl);
    check("  ...which is 2-aligned", lbl & 3, 2);
}

// ---- [pmp] U-mode code across a PMP boundary. A = u_code (4-aligned):
//   A: c.nop | A+2: addi (32-bit, high half in the word at A+4) | A+6: c.nop | A+8: c.nop
__attribute__((naked, aligned(4))) void u_code(void) {
    __asm__ volatile(".option push\n"
                     "c.nop\n"
                     ".option norvc\n"
                     "addi a0, a0, 1\n"
                     ".option rvc\n"
                     "c.nop\n"
                     "c.nop\n"
                     "c.nop\n"
                     ".option pop\n");
}

// Run u_code in U-mode with X on [0, top) only; it ends in an instruction access fault and
// the handler brings us back here.
static void run_u(uint32_t top) {
    volatile uint32_t *ret = &MMODE_RETURN;
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile(
        "csrw pmpaddr0, %[top]\n"
        "li   t0, 0x0D\n"              // entry 0: TOR, X R
        "csrw pmpcfg0, t0\n"
        "la   t0, 1f\n"
        "sw   t0, 0(%[ret])\n"
        "csrw mepc, %[fn]\n"
        "li   t0, 0x1800\n"
        "csrc mstatus, t0\n"           // MPP = U
        "mret\n"
        "1:\n"
        "csrw pmpcfg0, zero\n"
        : : [top] "r"(top >> 2), [fn] "r"((uint32_t)&u_code), [ret] "r"(ret)
        : "t0", "a0", "memory");
}

// ---- [gxf] ----
static volatile uint32_t g_ret_csr, g_ran;
__attribute__((naked, aligned(4))) void g_stub(void) {
    __asm__ volatile("csrr t0, 0x7D2\n"           // gxf_ret
                     "la   t1, g_ret_csr\n"
                     "sw   t0, 0(t1)\n"
                     "li   t0, 1\n"
                     "la   t1, g_ran\n"
                     "sw   t0, 0(t1)\n"
                     ".insn r 0x5B, 0, 1, x0, x0, x0\n");   // gexit
}

int main(void) {
    print("== compressed_test ==\n");

    print("[forms]\n");
    check("  c.addi",      C2("c.addi a0, -5", 10, 0), 5);
    check("  c.addi 31",   C2("c.addi a0, 31", 1, 0), 32);
    check("  c.li -32",    C2("c.li a0, -32", 0, 0), 0xFFFFFFE0u);
    check("  c.li 31",     C2("c.li a0, 31", 0, 0), 31);
    check("  c.lui 1",     C2("c.lui a0, 1", 0, 0), 0x1000);
    check("  c.lui 0x1f",  C2("c.lui a0, 0x1f", 0, 0), 0x1F000);
    check("  c.lui 0xfffff", C2("c.lui a0, 0xfffff", 0, 0), 0xFFFFF000u);
    check("  c.srli 31",   C2("c.srli a0, 31", 0x80000000u, 0), 1);
    check("  c.srli 1",    C2("c.srli a0, 1", 0xF0000000u, 0), 0x78000000);
    check("  c.srai 31",   C2("c.srai a0, 31", 0x80000000u, 0), 0xFFFFFFFFu);
    check("  c.srai 4",    C2("c.srai a0, 4", 0x80000010u, 0), 0xF8000001u);
    check("  c.andi -32",  C2("c.andi a0, -32", 0x12345678, 0), 0x12345660);
    check("  c.andi 31",   C2("c.andi a0, 31", 0x12345678, 0), 0x18);
    check("  c.slli 31",   C2("c.slli a0, 31", 3, 0), 0x80000000u);
    check("  c.slli 4",    C2("c.slli a0, 4", 0x0F00000F, 0), 0xF00000F0u);
    check("  c.sub",       C2("c.sub a0, a1", 5, 7), 0xFFFFFFFEu);
    check("  c.xor",       C2("c.xor a0, a1", 0xFF00FF00u, 0x0FF00FF0), 0xF0F0F0F0u);
    check("  c.or",        C2("c.or a0, a1", 0xFF000000u, 0x000000FF), 0xFF0000FFu);
    check("  c.and",       C2("c.and a0, a1", 0xFF00FF00u, 0x0FF00FF0), 0x0F000F00);
    check("  c.mv",        C2("c.mv a0, a1", 1, 0xABCD), 0xABCD);
    check("  c.add",       C2("c.add a0, a1", 0x7FFFFFFF, 1), 0x80000000u);
    {
        uint32_t sp0, r1, r2;
        __asm__ volatile("mv %0, sp\nc.addi4spn a0, sp, 4\nmv %1, a0\nc.addi4spn a0, sp, 1020\nmv %2, a0"
                         : "=r"(sp0), "=r"(r1), "=r"(r2) :: "a0");
        check("  c.addi4spn 4", r1 - sp0, 4);
        check("  c.addi4spn 1020", r2 - sp0, 1020);
        __asm__ volatile("mv %0, sp\nc.addi16sp sp, -496\nmv %1, sp\nc.addi16sp sp, 496\nmv %2, sp"
                         : "=r"(sp0), "=r"(r1), "=r"(r2) :: "memory");
        check("  c.addi16sp -496", sp0 - r1, 496);
        check("  c.addi16sp +496", r2, sp0);
    }
    {
        uint32_t v0, v1, v2;
        for (int i = 0; i < 64; i++) buf[i] = 0;
        __asm__ volatile("mv a0, %3\nli a1, 0x11111111\nc.sw a1, 0(a0)\n"
                         "li a1, 0x22222222\nc.sw a1, 64(a0)\n"
                         "li a1, 0x33333333\nc.sw a1, 124(a0)\n"
                         "c.lw a2, 0(a0)\nmv %0, a2\nc.lw a2, 64(a0)\nmv %1, a2\nc.lw a2, 124(a0)\nmv %2, a2"
                         : "=r"(v0), "=r"(v1), "=r"(v2) : "r"(buf) : "a0", "a1", "a2", "memory");
        check("  c.sw/c.lw 0",   v0, 0x11111111);
        check("  c.sw/c.lw 64",  v1, 0x22222222);
        check("  c.sw/c.lw 124", v2, 0x33333333);
        check("  c.sw 124 hit buf[31]", buf[31], 0x33333333);
        check("  c.sw 64 hit buf[16]",  buf[16], 0x22222222);
        __asm__ volatile("addi sp, sp, -256\n"
                         "li a1, 0x44444444\nc.swsp a1, 252(sp)\nlw %0, 252(sp)\n"
                         "li a1, 0x55555555\nsw a1, 4(sp)\nc.lwsp %1, 4(sp)\n"
                         "li a1, 0x66666666\nc.swsp a1, 128(sp)\nc.lwsp %2, 128(sp)\n"
                         "addi sp, sp, 256"
                         : "=&r"(v0), "=&r"(v1), "=&r"(v2) :: "a1", "memory");
        check("  c.swsp 252", v0, 0x44444444);
        check("  c.lwsp 4",   v1, 0x55555555);
        check("  c.swsp/c.lwsp 128", v2, 0x66666666);
    }
    {
        uint32_t t, nt, j;
        __asm__ volatile("li a0, 0\nli %0, 0\nc.beqz a0, 1f\nli %0, 1\n1:" : "=&r"(t) :: "a0");
        __asm__ volatile("li a0, 5\nli %0, 0\nc.beqz a0, 1f\nli %0, 1\n1:" : "=&r"(nt) :: "a0");
        check("  c.beqz taken", t, 0);
        check("  c.beqz not taken", nt, 1);
        __asm__ volatile("li a0, 5\nli %0, 0\nc.bnez a0, 1f\nli %0, 1\n1:" : "=&r"(t) :: "a0");
        __asm__ volatile("li a0, 0\nli %0, 0\nc.bnez a0, 1f\nli %0, 1\n1:" : "=&r"(nt) :: "a0");
        check("  c.bnez taken", t, 0);
        check("  c.bnez not taken", nt, 1);
        __asm__ volatile("li %0, 0\nc.j 1f\nli %0, 1\n1:" : "=&r"(j));
        check("  c.j", j, 0);
        __asm__ volatile("li %0, 0\nla a0, 1f\nc.jr a0\nli %0, 1\n1:" : "=&r"(j) :: "a0");
        check("  c.jr", j, 0);
    }

    print("[links]\n");
    {
        uint32_t ra_v, lbl;
        __asm__ volatile("c.jal 1f\n0: c.nop\n1: mv %0, ra\nla %1, 0b" : "=r"(ra_v), "=r"(lbl) :: "ra");
        check("  c.jal link = pc + 2", ra_v, lbl);
        __asm__ volatile("la a0, 1f\nc.jalr a0\n0: c.nop\n1: mv %0, ra\nla %1, 0b"
                         : "=r"(ra_v), "=r"(lbl) :: "a0", "ra");
        check("  c.jalr link = pc + 2", ra_v, lbl);
    }

    print("[straddle]\n");
    straddle();

    print("[traps]\n");
    {
        uint32_t at;
#define TRAP_AT(name, body, cause)                                                         \
        TRAP_MCAUSE = NO_TRAP;                                                             \
        __asm__ volatile(".balign 4\nc.nop\n0: " body "\nla %0, 0b" : "=r"(at) :: "memory"); \
        check(name, TRAP_MCAUSE, cause);                                                   \
        check("    mepc = its (2-aligned) address", TRAP_MEPC, at);
        TRAP_AT("  c.ebreak -> 3", "c.ebreak", 3);
        TRAP_AT("  ecall at pc[1]=1 -> 11", "ecall", 11);
        TRAP_AT("  0x0000 -> 2", ".half 0x0000", 2);
        TRAP_AT("  c.addi4spn imm 0 (0x0004) -> 2", ".half 0x0004", 2);
        TRAP_AT("  c.lui x1, 0 (0x6081) -> 2", ".half 0x6081", 2);
        TRAP_AT("  c.addi16sp 0 (0x6101) -> 2", ".half 0x6101", 2);
        TRAP_AT("  c.lwsp x0 (0x4002) -> 2", ".half 0x4002", 2);
        TRAP_AT("  c.jr x0 (0x8002) -> 2", ".half 0x8002", 2);
        TRAP_AT("  c.srli shamt[5] (0x9001) -> 2", ".half 0x9001", 2);
        TRAP_AT("  c.flw (0x6000) -> 2", ".half 0x6000", 2);
        TRAP_AT("  c.fldsp (0x2002) -> 2", ".half 0x2002", 2);
        TRAP_AT("  q0 funct3 100 (0x8000) -> 2", ".half 0x8000", 2);
        TRAP_MCAUSE = NO_TRAP;
        __asm__ volatile("addi a0, %1, 2\n.balign 4\nc.nop\n0: c.lw a1, 0(a0)\nla %0, 0b"
                         : "=r"(at) : "r"(buf) : "a0", "a1", "memory");
        check("  misaligned c.lw -> 4", TRAP_MCAUSE, 4);
        check("    mepc", TRAP_MEPC, at);
        check("    mtval", TRAP_MTVAL, (uint32_t)buf + 2);
    }

    print("[warl]\n");
    {
        uint32_t v;
        __asm__ volatile("li t0, 0x1235\ncsrw mepc, t0\ncsrr %0, mepc" : "=r"(v) :: "t0");
        check("  mepc bit 0 reads 0", v, 0x1234);
        __asm__ volatile("li t0, 0x1236\ncsrw mepc, t0\ncsrr %0, mepc" : "=r"(v) :: "t0");
        check("  mepc bit 1 kept", v, 0x1236);
#if CFG_GXF
        __asm__ volatile("li t0, 0x2003\ncsrw 0x7D1, t0\ncsrr %0, 0x7D1" : "=r"(v) :: "t0");
        check("  gxf_vec bit 0 reads 0", v, 0x2002);
        __asm__ volatile("li t0, 0x2007\ncsrw 0x7D4, t0\ncsrr %0, 0x7D4" : "=r"(v) :: "t0");
        check("  gxf_tvec bit 0 reads 0", v, 0x2006);
        __asm__ volatile("li t0, 0x2009\ncsrw 0x7D5, t0\ncsrr %0, 0x7D5" : "=r"(v) :: "t0");
        check("  gxf_epc bit 0 reads 0", v, 0x2008);
        __asm__ volatile("csrw 0x7D4, zero\ncsrw 0x7D5, zero");
#endif
    }

    print("[fetch]\n");
    {
        volatile uint16_t *top = (volatile uint16_t *)0x0000FFFEu;
        volatile uint32_t *ret = &MMODE_RETURN;
        *top = 0x8082;                                   // c.jr ra
#if CFG_ZIFENCEI
        __asm__ volatile("fence.i" ::: "memory");
#endif
        TRAP_MCAUSE = NO_TRAP;
        __asm__ volatile("li t0, 0xFFFE\njalr ra, 0(t0)" ::: "t0", "ra", "memory");
        check("  16-bit at 0xFFFE runs", TRAP_MCAUSE, NO_TRAP);
        *top = 0x0013;                                   // low half of a 32-bit nop
#if CFG_ZIFENCEI
        __asm__ volatile("fence.i" ::: "memory");
#endif
        __asm__ volatile("la t0, 1f\nsw t0, 0(%0)\nli t0, 0xFFFE\njr t0\n1:" :: "r"(ret) : "t0", "memory");
        check("  32-bit at 0xFFFE -> 1", TRAP_MCAUSE, 1);
        check("    mepc = 0xFFFE", TRAP_MEPC, 0xFFFE);
        check("    mtval = 0x10000 (high half)", TRAP_MTVAL, 0x10000);
    }

#if CFG_PMP >= 1
    print("[pmp]\n");
    {
        uint32_t a = (uint32_t)&u_code;
        check("  u_code 4-aligned", a & 3, 0);
        run_u(a + 4);                       // the addi's high half is past the boundary
        check("  straddle into no-X -> 1", TRAP_MCAUSE, 1);
        check("    mepc = pc", TRAP_MEPC, a + 2);
        check("    mtval = pc + 2", TRAP_MTVAL, a + 4);
        run_u(a + 8);                       // addi and the c.nop at A+6 run, A+8 is denied
        check("  straddle inside X runs -> fault at +8", TRAP_MEPC, a + 8);
        check("    mtval = pc (low half)", TRAP_MTVAL, a + 8);
        run_u(a);                           // nothing executable
        check("  low half denied: mtval = pc", TRAP_MTVAL, a);
    }
#endif

#if CFG_GXF
    print("[gxf]\n");
    {
        uint32_t back, lbl;
        g_ran = 0; g_ret_csr = 0;
        __asm__ volatile("csrw 0x7D1, %0" :: "r"((uint32_t)&g_stub));
        __asm__ volatile(".balign 4\nc.nop\n"
                         ".insn r 0x5B, 0, 0, x0, x0, x0\n"   // genter at pc[1] = 1
                         "0: li %0, 1\nla %1, 0b"
                         : "=r"(back), "=r"(lbl)
                         :: "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
                            "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
        check("  guarded code ran", g_ran, 1);
        check("  gexit returned after genter", back, 1);
        check("  return pc is 2-aligned", lbl & 3, 2);
        check("  gxf_ret = {pc[31:1], M}", g_ret_csr, lbl | 1);
        TRAP_MCAUSE = NO_TRAP;
        __asm__ volatile("csrr t0, mscratch" ::: "t0");      // M-only: traps in U
        check("  back in M", TRAP_MCAUSE, NO_TRAP);
    }
#endif

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
