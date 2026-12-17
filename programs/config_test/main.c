// config_test: the core's build-time configuration is what software sees.
//
// For every optional feature (devdocs/phases/phase-v2-1-config.md), a feature that is built
// in must work: its opcodes and CSRs execute without trapping. A feature that is built
// without must be absent: every one of its opcodes and CSRs (read or write) traps illegal
// (cause 2), so software can't mistake it for present.
//
// The configuration under test comes in as CFG_* defines (CFG_CFLAGS in the Makefile); the
// defaults are the full core. Built for rv32i so it runs on every configuration.
#include <stdint.h>

#ifndef CFG_M
#define CFG_M 1
#endif
#ifndef CFG_PAC
#define CFG_PAC 1
#endif
#ifndef CFG_KTRR
#define CFG_KTRR 1
#endif
#ifndef CFG_PMP
#define CFG_PMP 4            // PMP entries
#endif
#ifndef CFG_MTE
#define CFG_MTE 1
#endif
#ifndef CFG_EMTE
#define CFG_EMTE 1
#endif
#ifndef CFG_APRR
#define CFG_APRR 1
#endif
#ifndef CFG_SPRR
#define CFG_SPRR 1
#endif
#ifndef CFG_GXF
#define CFG_GXF 1
#endif
#ifndef CFG_ZIFENCEI
#define CFG_ZIFENCEI 1
#endif
#ifndef CFG_ZICNTR
#define CFG_ZICNTR 1
#endif
#ifndef CFG_IRQ
#define CFG_IRQ 1
#endif
#ifndef CFG_A
#define CFG_A 1
#endif
#ifndef CFG_ZBA
#define CFG_ZBA 1
#endif
#ifndef CFG_ZBB
#define CFG_ZBB 1
#endif
#ifndef CFG_ZBS
#define CFG_ZBS 1
#endif
#ifndef CFG_C
#define CFG_C 1
#endif
#ifndef CFG_ZKR
#define CFG_ZKR 1
#endif
#ifndef CFG_SDTRIG
#define CFG_SDTRIG 1
#endif
#ifndef CFG_ZFINX
#define CFG_ZFINX 1
#endif
#define CLINT_MTIMECMP_LO (*(volatile uint32_t *)0x02004000)
#define CLINT_MTIMECMP_HI (*(volatile uint32_t *)0x02004004)

#define UART_ADDR     (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE   (*(volatile uint32_t *)0x80000100)   // written by start.s's handler

#define NO_TRAP       0xFFFFFFFFu
#define CAUSE_ILLEGAL 2u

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

// Run one instruction and check whether it trapped: present -> no trap, absent -> illegal.
// The trap handler records mcause and skips the instruction.
#define PROBE(name, present, insn)                                                   \
    do {                                                                             \
        TRAP_MCAUSE = NO_TRAP;                                                       \
        __asm__ volatile(insn ::: "t0", "t1", "memory");                             \
        check(name, TRAP_MCAUSE, (present) ? NO_TRAP : CAUSE_ILLEGAL);               \
    } while (0)

// A CSR: read it; when the feature is absent, a write must trap as well. (Writes to present
// CSRs are left to the feature's own tests: they change protection state.)
#define CSR(addr, present)                                                           \
    do {                                                                             \
        PROBE("  csrr " #addr, present, "csrr t0, " #addr);                          \
        if (!(present))                                                              \
            PROBE("  csrw " #addr, 0, "csrw " #addr ", zero");                        \
    } while (0)

static volatile uint32_t dmem_word __attribute__((aligned(16)));

#if CFG_GXF
static volatile uint32_t guarded_ran;
// Entered by genter (PC <- gxf_vec); leaves by gexit, back after the genter.
void __attribute__((noinline)) guarded_stub(void) {
    guarded_ran = 1;
    __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0\n" ::: "memory");   // gexit
}
#endif

int main(void) {
    print("== config_test ==\n");
    print("config: M="); print_hex(CFG_M); print(" PAC="); print_hex(CFG_PAC);
    print(" KTRR="); print_hex(CFG_KTRR); print(" PMP="); print_hex(CFG_PMP);
    print(" MTE="); print_hex(CFG_MTE); print(" EMTE="); print_hex(CFG_EMTE);
    print(" APRR="); print_hex(CFG_APRR); print(" SPRR="); print_hex(CFG_SPRR);
    print(" GXF="); print_hex(CFG_GXF); print(" ZIFENCEI="); print_hex(CFG_ZIFENCEI);
    print(" ZICNTR="); print_hex(CFG_ZICNTR);
    print(" IRQ="); print_hex(CFG_IRQ); print("\n");

    // The base CSRs are always there.
    print("[base]\n");
    CSR(0x300, 1);   // mstatus
    CSR(0x305, 1);   // mtvec
    CSR(0x341, 1);   // mepc
    // Read-only CSRs: reading is fine, any write is illegal (even of the same value), but a
    // CSRRS/CSRRC with rs1 = x0 is a pure read. SYSTEM funct3 = 100 is reserved.
    PROBE("  csrr mhartid",       1, "csrr t0, mhartid");
    PROBE("  csrw mhartid",       0, "csrw mhartid, zero");
    PROBE("  csrrs mhartid, x0",  1, "csrrs t0, mhartid, x0");
    PROBE("  csrrsi mhartid, 1",  0, "csrrsi t0, mhartid, 1");
    PROBE("  csrrci mvendorid, 0", 1, "csrrci t0, mvendorid, 0");
    PROBE("  system f3=100",      0, ".insn i 0x73, 4, t0, x0, 0x300");
    // CSRRS/CSRRC with a nonzero rs1 write even when the register holds 0.
    PROBE("  csrrs mhartid, t1=0", 0, "li t1, 0\n csrrs t0, mhartid, t1");
    PROBE("  csrrc mhartid, t1=0", 0, "li t1, 0\n csrrc t0, mhartid, t1");
    // funct3 = 000 decodes exact encodings only; ecall/ebreak/mret themselves are checked
    // by priv_test and trap_test. wfi: see [IRQ] below.

    // Interrupts: mie/mip always exist (mandatory M-mode CSRs). With IRQ, mie is WARL to
    // MSIE/MTIE/MEIE and WFI waits for a pending enabled interrupt (irq_test covers the rest);
    // without, both read 0, ignore writes, and WFI is a no-op.
    print("[IRQ]\n");
    {
        uint32_t v;
        __asm__ volatile("csrw mie, %1\ncsrr %0, mie\ncsrw mie, zero" : "=r"(v) : "r"(0xFFFFFFFFu));
        check("  mie WARL", v, CFG_IRQ ? 0x888u : 0u);
        __asm__ volatile("csrw mip, %1\ncsrr %0, mip" : "=r"(v) : "r"(0xFFFFFFFFu));
        check("  mip ignores writes (nothing pending)", v, 0);
        // mtvec MODE 01 (vectored) exists only with interrupts.
        __asm__ volatile("csrw mtvec, %1\ncsrr %0, mtvec\ncsrw mtvec, %2"
                         : "=&r"(v) : "r"(0x101u), "r"(0x100u));
        check("  mtvec vectored mode", v, CFG_IRQ ? 0x101u : 0x100u);
#if CFG_IRQ
        // Make the timer pending (mtimecmp = 0) and enable it in mie only (mstatus.MIE = 0):
        // WFI wakes on it and completes without taking it.
        CLINT_MTIMECMP_HI = 0; CLINT_MTIMECMP_LO = 0;
        __asm__ volatile("csrw mie, %0" :: "r"(0x80u));
        PROBE("  wfi (timer pending, MIE=0)", 1, "wfi");
        __asm__ volatile("csrw mie, zero");
        CLINT_MTIMECMP_HI = 0xFFFFFFFFu; CLINT_MTIMECMP_LO = 0xFFFFFFFFu;
#else
        PROBE("  wfi (no-op)", 1, "wfi");
#endif
    }
    PROBE("  sret",               0, ".word 0x10200073");
    PROBE("  uret",               0, ".word 0x00200073");
    PROBE("  sfence.vma",         0, ".word 0x12000073");
    PROBE("  ecall rd=t0",        0, ".word 0x000002F3");
    PROBE("  mret rs1=t0",        0, ".word 0x30228073");
    PROBE("  funct12=0x7FF",      0, ".word 0x7FF00073");

    // misa describes the build: MXL = 1, I, U, M, A and C if built in, B if all of Zba/Zbb/Zbs
    // are, X if any MIE feature is.
    {
        uint32_t want = (1u << 30) | (1u << 8) | (1u << 20) | (CFG_M ? 1u << 12 : 0) | (CFG_A ? 1u : 0)
                      | (CFG_C ? 1u << 2 : 0)
                      | ((CFG_ZBA && CFG_ZBB && CFG_ZBS) ? 1u << 1 : 0)
                      | ((CFG_PAC || CFG_KTRR || CFG_MTE || CFG_APRR || CFG_SPRR || CFG_GXF)
                         ? 1u << 23 : 0);
        uint32_t v, v2;
        __asm__ volatile("csrr %0, misa\ncsrw misa, zero\ncsrr %1, misa"
                         : "=r"(v), "=r"(v2) :: "memory");
        check("  misa", v, want);
        check("  misa ignores writes", v2, want);
    }

    // MISC-MEM: FENCE runs; the reserved funct3 values (010-111) are illegal on every build.
    print("[MISC-MEM]\n");
    PROBE("  fence",          1, "fence");
    PROBE("  fence.i",        CFG_ZIFENCEI, ".insn i 0x0F, 1, x0, x0, 0");
    PROBE("  misc-mem f3=010", 0, ".insn i 0x0F, 2, x0, x0, 0");
    PROBE("  misc-mem f3=111", 0, ".insn i 0x0F, 7, x0, x0, 0");

    // RV32M: all eight funct3 under funct7 = 0000001.
    print("[M]\n");
    PROBE("  mul",    CFG_M, ".insn r 0x33, 0, 1, t0, t0, t0");
    PROBE("  mulh",   CFG_M, ".insn r 0x33, 1, 1, t0, t0, t0");
    PROBE("  mulhsu", CFG_M, ".insn r 0x33, 2, 1, t0, t0, t0");
    PROBE("  mulhu",  CFG_M, ".insn r 0x33, 3, 1, t0, t0, t0");
    PROBE("  div",    CFG_M, ".insn r 0x33, 4, 1, t0, t0, t0");
    PROBE("  divu",   CFG_M, ".insn r 0x33, 5, 1, t0, t0, t0");
    PROBE("  rem",    CFG_M, ".insn r 0x33, 6, 1, t0, t0, t0");
    PROBE("  remu",   CFG_M, ".insn r 0x33, 7, 1, t0, t0, t0");

    // A (opcode 0x2F, word forms). The probes leave dmem_word (0) as it is: LR, SC of x0,
    // AMOADD/AMOOR of x0. Some encodings are illegal
    // even with A: doubleword funct3, LR with rs2 != 0, an unused funct5.
    print("[A]\n");
#define APROBE(name, present, insn)                                                  \
    do {                                                                             \
        TRAP_MCAUSE = NO_TRAP;                                                       \
        __asm__ volatile("mv t1, %0\n" insn :: "r"(&dmem_word) : "t0", "t1", "memory"); \
        check(name, TRAP_MCAUSE, (present) ? NO_TRAP : CAUSE_ILLEGAL);               \
    } while (0)
    APROBE("  lr.w",          CFG_A, ".insn r 0x2F, 2, 0x08, t0, t1, x0");
    APROBE("  sc.w",          CFG_A, ".insn r 0x2F, 2, 0x0C, t0, t1, x0");
    APROBE("  amoadd.w",      CFG_A, ".insn r 0x2F, 2, 0x00, t0, t1, x0");
    APROBE("  amoor.w aq rl", CFG_A, ".insn r 0x2F, 2, 0x23, t0, t1, x0");
    APROBE("  amo funct3=011", 0,    ".insn r 0x2F, 3, 0x00, t0, t1, x0");
    APROBE("  lr.w rs2=t1",   0,     ".insn r 0x2F, 2, 0x08, t0, t1, t1");
    APROBE("  amo funct5=00101", 0,  ".insn r 0x2F, 2, 0x14, t0, t1, x0");

    // Zba/Zbb/Zbs: one sample per instruction group; values are checked by bitmanip_test.
    print("[B]\n");
    PROBE("  sh2add",  CFG_ZBA, ".insn r 0x33, 4, 0x10, t0, t0, t0");
    PROBE("  andn",    CFG_ZBB, ".insn r 0x33, 7, 0x20, t0, t0, t0");
    PROBE("  maxu",    CFG_ZBB, ".insn r 0x33, 7, 0x05, t0, t0, t0");
    PROBE("  rol",     CFG_ZBB, ".insn r 0x33, 1, 0x30, t0, t0, t0");
    PROBE("  cpop",    CFG_ZBB, ".insn i 0x13, 1, t0, t0, 0x602");
    PROBE("  rori",    CFG_ZBB, ".insn i 0x13, 5, t0, t0, 0x605");
    PROBE("  orc.b",   CFG_ZBB, ".insn i 0x13, 5, t0, t0, 0x287");
    PROBE("  bclr",    CFG_ZBS, ".insn r 0x33, 1, 0x24, t0, t0, t0");
    PROBE("  bexti",   CFG_ZBS, ".insn i 0x13, 5, t0, t0, 0x483");
    PROBE("  binvi",   CFG_ZBS, ".insn i 0x13, 1, t0, t0, 0x683");

    // C: a jump to a 2-aligned target. Without C that is instruction-address-misaligned
    // (cause 0; the handler resumes after the jump); with C it is legal and lands on a 16-bit
    // c.nop. The compressed forms themselves are compressed_test's.
    print("[C]\n");
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("la   t0, 1f\n"
                     "addi t0, t0, 2\n"
                     "jalr x0, 0(t0)\n"
                     "j    2f\n"
                     ".balign 4\n"
                     "1: .half 0x0001\n"    // c.nop, skipped
                     ".half 0x0001\n"       // c.nop: the jump's target (with C)
                     "j    2f\n"
                     "2:\n" ::: "t0", "memory");
    check("  jump to a 2-aligned target", TRAP_MCAUSE, CFG_C ? NO_TRAP : 0);

    // Zkr: seed is only legal as a read-write access (a plain csrr traps even when present);
    // mseccfg/mseccfgh exist with it. The seed values themselves are zkr_test's.
    print("[ZKR]\n");
    PROBE("  csrrw seed",      CFG_ZKR, "csrrw t0, 0x015, x0");
    PROBE("  csrr seed",       0,       "csrr t0, 0x015");
    CSR(0x747, CFG_ZKR); CSR(0x757, CFG_ZKR);

    // Sdtrig: the six trigger CSRs exist with it (their behaviour is sdtrig_test's).
    print("[SDTRIG]\n");
    CSR(0x7A0, CFG_SDTRIG); CSR(0x7A1, CFG_SDTRIG); CSR(0x7A2, CFG_SDTRIG);
    CSR(0x7A3, CFG_SDTRIG); CSR(0x7A4, CFG_SDTRIG); CSR(0x7A5, CFG_SDTRIG);

    // Zfinx: the three user CSRs, an OP-FP and a fused instruction (x0 destinations).
    print("[ZFINX]\n");
    CSR(0x001, CFG_ZFINX); CSR(0x002, CFG_ZFINX); CSR(0x003, CFG_ZFINX);
    PROBE("  fadd.s",          CFG_ZFINX, ".insn r 0x53, 0, 0, x0, x0, x0");
    PROBE("  fmadd.s",         CFG_ZFINX, ".insn r 0x43, 0, 0, x0, x0, x0");
    PROBE("  fadd.d (fmt D)",  0,         ".insn r 0x53, 0, 1, x0, x0, x0");
    PROBE("  fadd.s rm=5",     0,         ".insn r 0x53, 5, 0, x0, x0, x0");
    PROBE("  fmv.x.w",         0,         ".insn r 0x53, 0, 0x70, x0, x0, x0");

    // PAC (custom-0). Present: the sign ops run (an AUT would fault on a mismatch, cause 18,
    // which pac_test covers). Absent: sign and auth, both keys, all trap.
    print("[PAC]\n");
    PROBE("  pacia", CFG_PAC, ".insn r 0x0B, 0, 0, t0, t0, t1");
    PROBE("  pacda", CFG_PAC, ".insn r 0x0B, 1, 0, t0, t0, t1");
    if (!CFG_PAC) {
        PROBE("  autia", 0, ".insn r 0x0B, 0, 1, t0, t0, t1");
        PROBE("  autda", 0, ".insn r 0x0B, 1, 1, t0, t0, t1");
    }
    CSR(0x7C0, CFG_PAC); CSR(0x7C1, CFG_PAC); CSR(0x7C2, CFG_PAC); CSR(0x7C3, CFG_PAC);
    CSR(0x7C4, CFG_PAC); CSR(0x7C5, CFG_PAC); CSR(0x7C6, CFG_PAC); CSR(0x7C7, CFG_PAC);

    print("[KTRR]\n");
    CSR(0x7C8, CFG_KTRR); CSR(0x7C9, CFG_KTRR); CSR(0x7CA, CFG_KTRR);

    print("[PMP]\n");
    CSR(0x3A0, CFG_PMP > 0);  CSR(0x3A1, CFG_PMP > 4);
    CSR(0x3A2, CFG_PMP > 8);  CSR(0x3A3, CFG_PMP > 12);
    CSR(0x3B0, CFG_PMP > 0);  CSR(0x3B1, CFG_PMP > 1);  CSR(0x3B2, CFG_PMP > 2);
    CSR(0x3B3, CFG_PMP > 3);  CSR(0x3B4, CFG_PMP > 4);  CSR(0x3B5, CFG_PMP > 5);
    CSR(0x3B6, CFG_PMP > 6);  CSR(0x3B7, CFG_PMP > 7);  CSR(0x3B8, CFG_PMP > 8);
    CSR(0x3B9, CFG_PMP > 9);  CSR(0x3BA, CFG_PMP > 10); CSR(0x3BB, CFG_PMP > 11);
    CSR(0x3BC, CFG_PMP > 12); CSR(0x3BD, CFG_PMP > 13); CSR(0x3BE, CFG_PMP > 14);
    CSR(0x3BF, CFG_PMP > 15);
    // pmpcfg0-3 are WARL to the entries that exist: a missing entry's byte reads 0. (A = NAPOT,
    // RWX = 0, unlocked: binds U-mode only, and this runs in M.)
    if (CFG_PMP > 0) {
        uint32_t v, want = 0;
        for (int k = 0; k < CFG_PMP && k < 4; k++) want |= 0x18u << (8 * k);
        __asm__ volatile("csrw 0x3A0, %1\ncsrr %0, 0x3A0\ncsrw 0x3A0, zero"
                         : "=r"(v) : "r"(0x18181818u) : "memory");
        check("  pmpcfg0 bytes", v, want);
    }
#define PMPCFG_BYTES(n, addr)                                                               \
    if (CFG_PMP > 4 * (n)) {                                                                \
        uint32_t v, want = 0;                                                               \
        for (int k = 4 * (n); k < CFG_PMP && k < 4 * (n) + 4; k++)                          \
            want |= 0x18u << (8 * (k - 4 * (n)));                                           \
        __asm__ volatile("csrw " #addr ", %1\ncsrr %0, " #addr "\ncsrw " #addr ", zero"     \
                         : "=r"(v) : "r"(0x18181818u) : "memory");                          \
        check("  pmpcfg" #n " bytes", v, want);                                             \
    }
    PMPCFG_BYTES(1, 0x3A1)
    PMPCFG_BYTES(2, 0x3A2)
    PMPCFG_BYTES(3, 0x3A3)

    // MTE (custom-1). IRG and LDG (on a DMEM word) are harmless with MTE disabled at runtime;
    // STG is probed only when absent (present, it may recolor a granule).
    print("[MTE]\n");
    {
        uint32_t p = (uint32_t)&dmem_word;
        TRAP_MCAUSE = NO_TRAP;
        __asm__ volatile("mv t1, %0\n.insn r 0x2B, 0, 0, t0, t1, x0" :: "r"(p) : "t0", "t1", "memory");
        check("  irg", TRAP_MCAUSE, CFG_MTE ? NO_TRAP : CAUSE_ILLEGAL);
        TRAP_MCAUSE = NO_TRAP;
        __asm__ volatile("mv t1, %0\n.insn r 0x2B, 2, 0, t0, t1, x0" :: "r"(p) : "t0", "t1", "memory");
        check("  ldg", TRAP_MCAUSE, CFG_MTE ? NO_TRAP : CAUSE_ILLEGAL);
        if (!CFG_MTE) {
            TRAP_MCAUSE = NO_TRAP;
            __asm__ volatile("mv t1, %0\n.insn r 0x2B, 1, 0, x0, t1, x0" :: "r"(p) : "t0", "t1", "memory");
            check("  stg", TRAP_MCAUSE, CAUSE_ILLEGAL);
        }
    }
    CSR(0x7CB, CFG_MTE); CSR(0x7CC, CFG_MTE); CSR(0x7CD, CFG_MTE); CSR(0x7CE, CFG_MTE);

    // A CSR read has no write side effects: reading mte_seed must not reseed IRG's LFSR.
    // Seed 1 gives tags 1 then 3; a reseed in between would give 1 again.
    if (CFG_MTE) {
        uint32_t t1, t2, s;
        __asm__ volatile("csrw 0x7CC, %3\n"
                         ".insn r 0x2B, 0, 0, %0, x0, x0\n"     // irg
                         "csrr %2, 0x7CC\n"                     // read the seed
                         ".insn r 0x2B, 0, 0, %1, x0, x0\n"     // irg
                         : "=&r"(t1), "=&r"(t2), "=&r"(s) : "r"(1u) : "memory");
        check("  irg after seed 1", (t1 >> 24) & 0xF, 1);
        check("  irg after reading mte_seed (no reseed)", (t2 >> 24) & 0xF, 3);
    }

    // EMTE lives in mte_ctrl: SYNC (b1) and STRICT (b2) stick only when it is built in.
    // EN stays 0, so no access is checked while the bits are set.
    if (CFG_MTE) {
        print("[EMTE]\n");
        uint32_t v;
        __asm__ volatile("csrw 0x7CB, %1\ncsrr %0, 0x7CB\ncsrw 0x7CB, zero"
                         : "=r"(v) : "r"(0x6u) : "memory");
        check("  mte_ctrl SYNC|STRICT", v & 0x6u, CFG_EMTE ? 0x6u : 0u);
    }

    // Zicntr: the counters and mcounteren (counter_test checks what they count).
    print("[Zicntr]\n");
    CSR(0x306, CFG_ZICNTR); CSR(0x320, CFG_ZICNTR);
    CSR(0xB00, CFG_ZICNTR); CSR(0xB80, CFG_ZICNTR); CSR(0xB02, CFG_ZICNTR); CSR(0xB82, CFG_ZICNTR);
    CSR(0xC00, CFG_ZICNTR); CSR(0xC01, CFG_ZICNTR); CSR(0xC02, CFG_ZICNTR);
    CSR(0xC80, CFG_ZICNTR); CSR(0xC81, CFG_ZICNTR); CSR(0xC82, CFG_ZICNTR);

    print("[APRR/SPRR]\n");
    CSR(0x7CF, CFG_APRR);
    // The masks for PMP entries 4-15 exist only with that many entries.
    CSR(0x7D8, CFG_APRR && CFG_PMP > 4);
    CSR(0x7D9, CFG_APRR && CFG_PMP > 8);
    CSR(0x7DA, CFG_APRR && CFG_PMP > 12);
    CSR(0x7D0, CFG_SPRR);

    // GXF (custom-2). Present: genter runs a stub that gexits back. (gexit and gret outside a
    // guarded context are illegal even when GXF is built in; gxf_test covers them.)
    print("[GXF]\n");
#if CFG_GXF
    {
        __asm__ volatile("csrw 0x7D1, %0" :: "r"((uint32_t)&guarded_stub));
        guarded_ran = 0;
        TRAP_MCAUSE = NO_TRAP;
        __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0\n"
            ::: "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
                "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
        check("  genter", TRAP_MCAUSE, NO_TRAP);
        check("  guarded stub ran", guarded_ran, 1);
    }
#else
    PROBE("  genter", 0, ".insn r 0x5B, 0, 0, x0, x0, x0");
    PROBE("  gexit",  0, ".insn r 0x5B, 0, 1, x0, x0, x0");
    PROBE("  gret",   0, ".insn r 0x5B, 0, 2, x0, x0, x0");
#endif
    CSR(0x7D1, CFG_GXF); CSR(0x7D2, CFG_GXF); CSR(0x7D3, CFG_GXF); CSR(0x7D4, CFG_GXF);
    CSR(0x7D5, CFG_GXF); CSR(0x7D6, CFG_GXF); CSR(0x7D7, CFG_GXF);

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
