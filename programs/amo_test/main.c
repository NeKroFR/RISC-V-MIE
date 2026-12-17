// amo_test: the A extension (Zalrsc + Zaamo, word forms). Every AMO op against a C model on
// edge values (rd = the old word, memory = op(old, rs2)); LR/SC success and failure and what
// clears the reservation (SC, a trap, mret, genter/gexit); the faults by tier: misaligned
// (LR 4, SC/AMO 6), PMP (an AMO needs R and W: 7; LR needs R: 5; SPRR/APRR: 26), KTRR (24),
// MTE (25), IMEM after GXF PROTECT (24); an AMO on MMIO (the CLINT, and the UART: its read
// consumes the pending RX byte, a refused one doesn't). A faulting AMO or SC
// leaves memory as it was.
//
// U-mode accesses are made from M-mode with mstatus.MPRV = 1, MPP = U (see mprv_test).
// The one-way locks (KTRR, PROTECT) come last.
#include <stdint.h>

#ifndef CFG_PMP
#define CFG_PMP 4
#endif
#ifndef CFG_APRR
#define CFG_APRR 1
#endif
#ifndef CFG_KTRR
#define CFG_KTRR 1
#endif
#ifndef CFG_MTE
#define CFG_MTE 1
#endif
#ifndef CFG_EMTE
#define CFG_EMTE 1
#endif
#ifndef CFG_GXF
#define CFG_GXF 1
#endif
#ifndef CFG_IRQ
#define CFG_IRQ 1
#endif

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
#define NO_TRAP      0xFFFFFFFFu

#define REG_RO ((volatile uint32_t *)0x8000A000)   // PMP: R only for U
#define REG_RW ((volatile uint32_t *)0x8000B000)   // PMP: RW for U (APRR masks it)
#define REG_KT ((volatile uint32_t *)0x8000E000)   // KTRR range [0x8000E000, 0x8000F000)
#define NAPOT4K(base) ((((uint32_t)(base)) >> 2) | 0x1FFu)
#define MPRV (1u << 17)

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

// One AMO: rd = op(*p, v) as the hardware does it. funct7 = funct5 << 2 (aq = rl = 0).
#define AMO(f7, p, v) ({ uint32_t _r;                                                     \
    __asm__ volatile("mv t1, %1\nmv t2, %2\n.insn r 0x2F, 2, " #f7 ", t0, t1, t2\nmv %0, t0" \
                     : "=r"(_r) : "r"(p), "r"(v) : "t0", "t1", "t2", "memory");          \
    _r; })
#define LR(p) ({ uint32_t _r;                                                             \
    __asm__ volatile("mv t1, %1\n.insn r 0x2F, 2, 0x08, t0, t1, x0\nmv %0, t0"           \
                     : "=r"(_r) : "r"(p) : "t0", "t1", "memory");                         \
    _r; })
#define SC(p, v) ({ uint32_t _r;                                                          \
    __asm__ volatile("mv t1, %1\nmv t2, %2\n.insn r 0x2F, 2, 0x0C, t0, t1, t2\nmv %0, t0" \
                     : "=r"(_r) : "r"(p), "r"(v) : "t0", "t1", "t2", "memory");          \
    _r; })

static volatile uint32_t word __attribute__((aligned(16)));
static volatile uint32_t other __attribute__((aligned(16)));

// The C model of each op.
static uint32_t model(int op, uint32_t a, uint32_t b) {
    switch (op) {
    case 0: return b;                                              // swap
    case 1: return a + b;                                          // add
    case 2: return a ^ b;                                          // xor
    case 3: return a & b;                                          // and
    case 4: return a | b;                                          // or
    case 5: return (int32_t)a < (int32_t)b ? a : b;                // min
    case 6: return (int32_t)a < (int32_t)b ? b : a;                // max
    case 7: return a < b ? a : b;                                  // minu
    default: return a < b ? b : a;                                 // maxu
    }
}
static uint32_t run(int op, volatile uint32_t *p, uint32_t v) {
    switch (op) {
    case 0: return AMO(0x04, p, v);
    case 1: return AMO(0x00, p, v);
    case 2: return AMO(0x10, p, v);
    case 3: return AMO(0x30, p, v);
    case 4: return AMO(0x20, p, v);
    case 5: return AMO(0x40, p, v);
    case 6: return AMO(0x50, p, v);
    case 7: return AMO(0x60, p, v);
    default: return AMO(0x70, p, v);
    }
}

// U-mode (MPRV) AMO / LR / SC; MPRV cleared again at once. Return the trap cause or NO_TRAP.
static uint32_t u_amoadd(volatile uint32_t *p, uint32_t v) {
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\ncsrs mstatus, %[mprv]\n"
                     "mv t1, %[p]\nmv t2, %[v]\n.insn r 0x2F, 2, 0x00, t0, t1, t2\n"
                     "csrc mstatus, %[mprv]\n"
                     :: [mprv] "r"(MPRV), [p] "r"(p), [v] "r"(v) : "t0", "t1", "t2", "memory");
    return TRAP_MCAUSE;
}
static uint32_t u_lr(volatile uint32_t *p) {
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\ncsrs mstatus, %[mprv]\n"
                     "mv t1, %[p]\n.insn r 0x2F, 2, 0x08, t0, t1, x0\n"
                     "csrc mstatus, %[mprv]\n"
                     :: [mprv] "r"(MPRV), [p] "r"(p) : "t0", "t1", "memory");
    return TRAP_MCAUSE;
}
// LR then SC (both U-mode), so the SC has its reservation.
static uint32_t u_lr_sc(volatile uint32_t *p, uint32_t v) {
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\ncsrs mstatus, %[mprv]\n"
                     "mv t1, %[p]\nmv t2, %[v]\n"
                     ".insn r 0x2F, 2, 0x08, t0, t1, x0\n"
                     ".insn r 0x2F, 2, 0x0C, t0, t1, t2\n"
                     "csrc mstatus, %[mprv]\n"
                     :: [mprv] "r"(MPRV), [p] "r"(p), [v] "r"(v) : "t0", "t1", "t2", "memory");
    return TRAP_MCAUSE;
}

#if CFG_GXF
void __attribute__((naked)) guarded_exit(void) {
    __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0");               // gexit
}
void __attribute__((naked)) guarded_trap(void) {
    __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0");
}
#endif

int main(void) {
    print("== amo_test ==\n");

    print("[ops]\n");
    {
        static const uint32_t vals[] = {0, 1, 5, 0x7FFFFFFFu, 0x80000000u, 0xFFFFFFFFu, 0x12345678u};
        const int nv = sizeof vals / sizeof vals[0];
        static const char *names[] = {"  swap", "  add", "  xor", "  and", "  or",
                                      "  min", "  max", "  minu", "  maxu"};
        for (int op = 0; op < 9; op++) {
            uint32_t bad_rd = 0, bad_mem = 0;
            for (int i = 0; i < nv; i++)
                for (int j = 0; j < nv; j++) {
                    word = vals[i];
                    uint32_t rd = run(op, &word, vals[j]);
                    if (rd != vals[i]) bad_rd++;
                    if (word != model(op, vals[i], vals[j])) bad_mem++;
                }
            print(names[op]);
            check(" rd = old", bad_rd, 0);
            print(names[op]);
            check(" mem = op(old, rs2)", bad_mem, 0);
        }
        // rd = x0: the write still happens.
        word = 7;
        __asm__ volatile("mv t1, %0\nli t2, 3\n.insn r 0x2F, 2, 0x00, x0, t1, t2"
                         :: "r"(&word) : "t1", "t2", "memory");
        check("  amoadd rd=x0 still writes", word, 10);
        // rs1 = rd: rd gets the old value, the address was read first.
        uint32_t r;
        word = 0x55;
        __asm__ volatile("mv t0, %1\nli t2, 1\n.insn r 0x2F, 2, 0x00, t0, t0, t2\nmv %0, t0"
                         : "=r"(r) : "r"(&word) : "t0", "t2", "memory");
        check("  amoadd rd=rs1: rd = old", r, 0x55);
        check("  amoadd rd=rs1: mem", word, 0x56);
    }

    print("[LR/SC]\n");
    word = 0x10;
    check("  lr.w value", LR(&word), 0x10);
    check("  sc.w after lr: success", SC(&word, 0x11), 0);
    check("  stored", word, 0x11);
    check("  sc.w again: fails (SC cleared it)", SC(&word, 0x12), 1);
    check("  not stored", word, 0x11);
    (void)LR(&word);
    check("  sc.w to another word: fails", SC(&other, 0x13), 1);
    check("  other not stored", other, 0);
    check("  and the reservation is gone", SC(&word, 0x14), 1);
    (void)LR(&word);
    (void)AMO(0x00, &other, 1);
    word = 0x20;   // a plain store doesn't clear it (one hart)
    check("  amo and store between: sc.w succeeds", SC(&word, 0x21), 0);
    check("  stored", word, 0x21);
    // A trap clears it (ecall from M: the handler records the cause and returns).
    (void)LR(&word);
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("ecall");
    check("  (ecall trapped)", TRAP_MCAUSE, 11);
    check("  trap cleared it: sc.w fails", SC(&word, 0x22), 1);
    // mret clears it (M to M).
    (void)LR(&word);
    __asm__ volatile("la t0, 1f\ncsrw mepc, t0\nli t0, 0x1800\ncsrs mstatus, t0\nmret\n1:"
                     ::: "t0", "memory");
    check("  mret cleared it: sc.w fails", SC(&word, 0x23), 1);
    check("  word unchanged", word, 0x21);
#if CFG_GXF
    __asm__ volatile("csrw 0x7D1, %0\ncsrw 0x7D4, %1"
                     :: "r"((uint32_t)&guarded_exit), "r"((uint32_t)&guarded_trap));
    (void)LR(&word);
    __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0" ::: "memory");   // genter -> gexit
    check("  genter/gexit cleared it: sc.w fails", SC(&word, 0x24), 1);
#endif

    print("[misaligned]\n");
    {
        volatile uint32_t *mis = (volatile uint32_t *)((uint32_t)&word + 2);
        word = 0x30;
        TRAP_MCAUSE = NO_TRAP; (void)LR(mis);
        check("  lr.w: 4", TRAP_MCAUSE, 4);
        TRAP_MCAUSE = NO_TRAP; (void)SC(mis, 1);
        check("  sc.w (no reservation): 6", TRAP_MCAUSE, 6);
        TRAP_MCAUSE = NO_TRAP; (void)AMO(0x00, mis, 1);
        check("  amoadd.w: 6", TRAP_MCAUSE, 6);
        check("  word unchanged", word, 0x30);
    }

#if CFG_PMP >= 2
    print("[PMP]\n");
    // entry 0: RO, R only; entry 1: RW, read/write (U-mode, unlocked).
    *REG_RO = 0x40;
    *REG_RW = 0x50;
    __asm__ volatile("csrw pmpaddr0, %0\ncsrw pmpaddr1, %1\ncsrw pmpcfg0, %2"
                     :: "r"(NAPOT4K(REG_RO)), "r"(NAPOT4K(REG_RW)), "r"(0x1B19u));
    check("  U amo on R-only: 7", u_amoadd(REG_RO, 1), 7);
    check("  R-only word unchanged", *REG_RO, 0x40);
    check("  U lr on R-only: fine", u_lr(REG_RO), NO_TRAP);
    check("  U lr+sc on R-only: 7", u_lr_sc(REG_RO, 1), 7);
    check("  R-only word unchanged", *REG_RO, 0x40);
    check("  U amo on RW: fine", u_amoadd(REG_RW, 1), NO_TRAP);
    check("  RW word added", *REG_RW, 0x51);
    check("  U lr+sc on RW: fine", u_lr_sc(REG_RW, 0x60), NO_TRAP);
    check("  RW word stored", *REG_RW, 0x60);
    check("  U amo with no match: 7", u_amoadd(&word, 1), 7);
    check("  U lr with no match: 5", u_lr(&word), 5);
#if CFG_APRR
    // APRR drops R of entry 1: the raw entry allows an AMO, the overlay doesn't (26).
    __asm__ volatile("csrw 0x7CF, %0" :: "r"(0xFFFu & ~(1u << 3)));
    check("  APRR no R: U amo 26", u_amoadd(REG_RW, 1), 26);
    check("  APRR no R: U lr 26", u_lr(REG_RW), 26);
    __asm__ volatile("csrw 0x7CF, %0" :: "r"(0xFFFu & ~(1u << 4)));
    check("  APRR no W: U amo 26", u_amoadd(REG_RW, 1), 26);
    check("  APRR no W: U lr fine", u_lr(REG_RW), NO_TRAP);
    check("  RW word unchanged", *REG_RW, 0x60);
    __asm__ volatile("csrw 0x7CF, %0" :: "r"(0xFFFu));
#endif
    __asm__ volatile("csrw pmpcfg0, zero");
#endif

    print("[UART]\n");
    {
        // stdin.txt holds one byte, pending from the start. An AMO reads like a load: a
        // refused one must not consume it, a committed one does (and its write is printed).
        volatile uint32_t *rx = (volatile uint32_t *)0x40000000;
        volatile uint32_t *lsr = (volatile uint32_t *)0x40000004;
        check("  byte pending", *lsr & 1, 1);
#if CFG_PMP >= 1
        __asm__ volatile("csrw pmpaddr0, %0\ncsrw pmpcfg0, %1" :: "r"(NAPOT4K(REG_RO)), "r"(0x19u));
        check("  U amo on the UART (no PMP match): 7", u_amoadd(rx, 0), 7);
        __asm__ volatile("csrw pmpcfg0, zero");
        check("  refused amo kept the byte", *lsr & 1, 1);
#endif
        uint32_t r = AMO(0x20, rx, 0);      // amoor x0: reads the byte, writes it back out
        print("\n");
        check("  amoor reads the byte", r & 0xFF, 'Z');
        check("  and consumes it", *lsr & 1, 0);
    }

#if CFG_MTE
    print("[MTE]\n");
    {
        // Granule of `word` tagged 5; an AMO through a tag-6 pointer faults 25 (sync mode).
        // Without EMTE there is no sync mode: the access lands and mte_status records it.
        uint32_t st;
        uint32_t base = (uint32_t)&word;
        word = 0x70;
        __asm__ volatile("csrw 0x7CB, %0" :: "r"(0x1u | 0x2u | 0x8u));      // EN | SYNC | STG_EN
        __asm__ volatile("mv a1, %0\n.insn r 0x2B, 1, 0, x0, a1, x0" :: "r"(base | (5u << 24)) : "a1");
        TRAP_MCAUSE = NO_TRAP;
        uint32_t r = AMO(0x00, (volatile uint32_t *)(base | (5u << 24)), 1);
        check("  amo, matching tag: fine", TRAP_MCAUSE, NO_TRAP);
        check("  amo, matching tag: rd", r, 0x70);
        __asm__ volatile("csrrc %0, 0x7CD, %1" : "=r"(st) : "r"(3u));
        check("  amo, matching tag: mte_status", st & 1u, 0);
        TRAP_MCAUSE = NO_TRAP;
        (void)AMO(0x00, (volatile uint32_t *)(base | (6u << 24)), 1);
        check("  amo, other tag: 25 (async: no trap)", TRAP_MCAUSE, CFG_EMTE ? 25 : NO_TRAP);
        __asm__ volatile("csrrc %0, 0x7CD, %1" : "=r"(st) : "r"(3u));
        check("  amo, other tag: mte_status (async: a store)", st & 3u, CFG_EMTE ? 0 : 3);
        TRAP_MCAUSE = NO_TRAP;
        (void)LR((volatile uint32_t *)(base | (6u << 24)));
        check("  lr, other tag: 25 (async: no trap)", TRAP_MCAUSE, CFG_EMTE ? 25 : NO_TRAP);
        __asm__ volatile("csrrc %0, 0x7CD, %1" : "=r"(st) : "r"(3u));
        check("  lr, other tag: mte_status (async: a load)", st & 3u, CFG_EMTE ? 0 : 1);
        __asm__ volatile("csrw 0x7CB, zero");
        check("  word: the other-tag amo landed only in async mode", word, CFG_EMTE ? 0x71 : 0x72);
    }
#endif

#if CFG_IRQ
    print("[MMIO]\n");
    {
        // CLINT mtimecmp (low word) resets to all ones: swap in a value, swap it back.
        volatile uint32_t *cmp = (volatile uint32_t *)0x02004000;
        uint32_t old = AMO(0x04, cmp, 0x1234);
        check("  amoswap on mtimecmp: old", old, 0xFFFFFFFFu);
        check("  amoswap on mtimecmp: new", *cmp, 0x1234);
        (void)AMO(0x04, cmp, old);
        check("  restored", *cmp, 0xFFFFFFFFu);
    }
#endif

#if CFG_KTRR
    print("[KTRR]\n");
    *REG_KT = 0x80;
    __asm__ volatile("csrw 0x7C8, %0\ncsrw 0x7C9, %1\ncsrw 0x7CA, %2"
                     :: "r"((uint32_t)REG_KT), "r"((uint32_t)REG_KT + 0x1000u), "r"(1u));
    TRAP_MCAUSE = NO_TRAP; (void)AMO(0x00, REG_KT, 1);
    check("  amo into KTRR: 24", TRAP_MCAUSE, 24);
    TRAP_MCAUSE = NO_TRAP; (void)LR(REG_KT);
    check("  lr from KTRR: fine", TRAP_MCAUSE, NO_TRAP);
    TRAP_MCAUSE = NO_TRAP; (void)SC(REG_KT, 1);
    check("  sc into KTRR (with reservation): 24", TRAP_MCAUSE, 24);
    check("  KTRR word unchanged", *REG_KT, 0x80);
#endif

#if CFG_GXF
    print("[GXF]\n");
    {
        // After PROTECT, IMEM is sealed against stores: AMOs included.
        volatile uint32_t *code = (volatile uint32_t *)0x00000004;   // (not 0: GCC treats that as null)
        uint32_t before = *code;
        __asm__ volatile("csrs 0x7D3, %0" :: "r"(0x2u));                   // PROTECT
        TRAP_MCAUSE = NO_TRAP; (void)AMO(0x20, code, 0);
        check("  amoor on IMEM after PROTECT: 24", TRAP_MCAUSE, 24);
        check("  code unchanged", *code, before);
    }
#endif

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
