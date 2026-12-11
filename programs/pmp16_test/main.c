// pmp16_test: PMP entries 4-15 (PMP_ENTRIES = 16). Their CSRs (pmpcfg1-3, pmpaddr4-15),
// first-match priority across all 16 entries, TOR on a high entry, the APRR masks for entries
// 4-15 (aprr1-3) and their lock, the PMP locks (TOR base, last entry), and, once PROTECT is
// set, the new CSRs in the guarded set.
//
// U-mode data accesses are made from M-mode with mstatus.MPRV = 1, MPP = U (see mprv_test),
// so no entry needs X for U. Entries 0-3 stay OFF throughout. Regions (4 KiB each, DMEM):
//   A 0x8000_A000   entries 4/12 (R) and 15 (RW): priority
//   B 0x8000_B000   entry 9 TOR [pmpaddr8, pmpaddr9), RW; APRR mask; locked later
//   C 0x8000_C000   entry 13 NAPOT R, locked: binds M too
//   D 0x8000_D000   entry 4 NAPOT RW: the lowest new entry
// The locks and PROTECT are one-way, so they come last.
#include <stdint.h>

#ifndef CFG_APRR
#define CFG_APRR 1
#endif
#ifndef CFG_GXF
#define CFG_GXF 1
#endif

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
#define NO_TRAP      0xFFFFFFFFu

#define REG_A ((volatile uint32_t *)0x8000A000)
#define REG_B ((volatile uint32_t *)0x8000B000)
#define REG_C ((volatile uint32_t *)0x8000C000)
#define REG_D ((volatile uint32_t *)0x8000D000)

#define NAPOT4K(base) ((((uint32_t)(base)) >> 2) | 0x1FFu)
#define OFF   0x00u
#define TOR   0x08u
#define NAPOT 0x18u
#define LCK   0x80u
#define R     0x01u
#define W     0x02u

#define MPRV  (1u << 17)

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

// A U-mode store / load (MPRV = 1, MPP = U), MPRV cleared again at once. Returns the trap
// cause the handler recorded, or NO_TRAP.
static uint32_t u_store(volatile uint32_t *p, uint32_t v) {
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\n"
                     "csrs mstatus, %[mprv]\n"
                     "sw %[v], 0(%[p])\n"
                     "csrc mstatus, %[mprv]\n"
                     :: [mprv] "r"(MPRV), [v] "r"(v), [p] "r"(p) : "t0", "memory");
    return TRAP_MCAUSE;
}
static uint32_t u_load(volatile uint32_t *p) {
    uint32_t x;
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\n"
                     "csrs mstatus, %[mprv]\n"
                     "lw %[x], 0(%[p])\n"
                     "csrc mstatus, %[mprv]\n"
                     : [x] "=&r"(x) : [mprv] "r"(MPRV), [p] "r"(p) : "t0", "memory");
    (void)x;
    return TRAP_MCAUSE;
}
static uint32_t m_store(volatile uint32_t *p, uint32_t v) {
    TRAP_MCAUSE = NO_TRAP;
    *p = v;
    return TRAP_MCAUSE;
}

#define CSRW(addr, v) __asm__ volatile("csrw " #addr ", %0" :: "r"(v) : "memory")
#define CSRR(addr) ({ uint32_t _v; __asm__ volatile("csrr %0, " #addr : "=r"(_v) :: "memory"); _v; })
// Read a CSR expecting a trap: the handler skips the csrr. Returns the cause.
#define CSRR_CAUSE(addr) ({ TRAP_MCAUSE = NO_TRAP;                                        \
                            __asm__ volatile("csrr t0, " #addr ::: "t0", "memory");       \
                            TRAP_MCAUSE; })

static void pmp_clear(void) {
    CSRW(0x3A0, 0); CSRW(0x3A1, 0); CSRW(0x3A2, 0); CSRW(0x3A3, 0);
}

int main(void) {
    print("== pmp16_test ==\n");

    print("[CSRs]\n");
    {
        // Every pmpaddr4-15 holds its own value (no aliasing onto entries 0-3 or each other).
        CSRW(0x3B0, 0x0BAD0000u);
        CSRW(0x3B4, 0x11110004u); CSRW(0x3B5, 0x11110005u); CSRW(0x3B6, 0x11110006u);
        CSRW(0x3B7, 0x11110007u); CSRW(0x3B8, 0x11110008u); CSRW(0x3B9, 0x11110009u);
        CSRW(0x3BA, 0x1111000Au); CSRW(0x3BB, 0x1111000Bu); CSRW(0x3BC, 0x1111000Cu);
        CSRW(0x3BD, 0x1111000Du); CSRW(0x3BE, 0x1111000Eu); CSRW(0x3BF, 0x1111000Fu);
        uint32_t bad = 0;
        uint32_t got[12] = {CSRR(0x3B4), CSRR(0x3B5), CSRR(0x3B6), CSRR(0x3B7),
                            CSRR(0x3B8), CSRR(0x3B9), CSRR(0x3BA), CSRR(0x3BB),
                            CSRR(0x3BC), CSRR(0x3BD), CSRR(0x3BE), CSRR(0x3BF)};
        for (int k = 0; k < 12; k++)
            if (got[k] != 0x11110004u + (uint32_t)k) bad |= 1u << k;
        check("  pmpaddr4-15 read back", bad, 0);
        check("  pmpaddr0 untouched by them", CSRR(0x3B0), 0x0BAD0000u);
        CSRW(0x3B0, 0);
        // pmpcfg1-3: every byte of every entry (A = NAPOT, no RWX: binds U only).
        CSRW(0x3A1, 0x18181818u); CSRW(0x3A2, 0x19191919u); CSRW(0x3A3, 0x1B1B1B1Bu);
        check("  pmpcfg1", CSRR(0x3A1), 0x18181818u);
        check("  pmpcfg2", CSRR(0x3A2), 0x19191919u);
        check("  pmpcfg3", CSRR(0x3A3), 0x1B1B1B1Bu);
        check("  pmpcfg0 untouched", CSRR(0x3A0), 0);
        pmp_clear();
    }

    print("[first match]\n");
    *REG_A = 0x11;
    *REG_D = 0x44;
    // Entry 15 (the last) alone: RW on A, and no match anywhere else.
    CSRW(0x3BF, NAPOT4K(REG_A));
    CSRW(0x3A3, (NAPOT | R | W) << 24);
    check("  entry 15: U store to A", u_store(REG_A, 0x12), NO_TRAP);
    check("  A written", *REG_A, 0x12);
    check("  entry 15 only: U load from D (no match)", u_load(REG_D), 5);
    // Entry 12, R only, on the same region: the lower entry wins.
    CSRW(0x3BC, NAPOT4K(REG_A));
    CSRW(0x3A3, ((NAPOT | R | W) << 24) | (NAPOT | R));
    check("  entry 12 (R) over 15 (RW): U store faults", u_store(REG_A, 0x13), 7);
    check("  A unchanged", *REG_A, 0x12);
    check("  entry 12 (R) over 15 (RW): U load", u_load(REG_A), NO_TRAP);
    // Entry 4 (the first new one), R only, wins over both; then RW on D.
    CSRW(0x3B4, NAPOT4K(REG_A));
    CSRW(0x3A1, NAPOT | R);
    CSRW(0x3A3, (NAPOT | R | W) << 24);
    check("  entry 4 (R) over 15 (RW): U store faults", u_store(REG_A, 0x14), 7);
    CSRW(0x3B4, NAPOT4K(REG_D));
    CSRW(0x3A1, NAPOT | R | W);
    check("  entry 4 on D: U store", u_store(REG_D, 0x45), NO_TRAP);
    check("  D written", *REG_D, 0x45);
    check("  entry 15 on A again: U store", u_store(REG_A, 0x15), NO_TRAP);
    pmp_clear();

    print("[TOR]\n");
    // Entry 9 TOR [pmpaddr8, pmpaddr9) = B; entry 8 is OFF (a base only).
    CSRW(0x3B8, ((uint32_t)REG_B) >> 2);
    CSRW(0x3B9, ((uint32_t)REG_C) >> 2);
    CSRW(0x3A2, (TOR | R | W) << 8);
    check("  U load B[0]", u_load(REG_B), NO_TRAP);
    check("  U store B[last]", u_store(REG_B + 1023, 0x99), NO_TRAP);
    check("  U load below B (no match)", u_load(REG_B - 1), 5);
    check("  U load C (top, no match)", u_load(REG_C), 5);

#if CFG_APRR
    print("[APRR 4-15]\n");
    check("  aprr1 reset", CSRR(0x7D8), 0xFFF);
    check("  aprr2 reset", CSRR(0x7D9), 0xFFF);
    check("  aprr3 reset", CSRR(0x7DA), 0xFFF);
    // Entry 9 is slot 1 of aprr2: {X,W,R} at [5:3]. Drop its W.
    CSRW(0x7D9, 0xFFFu & ~(1u << 4));
    check("  aprr2 W of entry 9 cleared", CSRR(0x7D9), 0xFEF);
    check("  masked: U store to B is an overlay fault", u_store(REG_B, 0x9A), 26);
    check("  masked: U load from B still fine", u_load(REG_B), NO_TRAP);
    CSRW(0x7D9, 0xFFF);   // unlocked: widening back is allowed
    check("  unlocked: widened back", u_store(REG_B, 0x9B), NO_TRAP);
    // Entry 15 is slot 3 of aprr3 ([11:9]); entry 4 is slot 0 of aprr1 ([2:0]).
    CSRW(0x3BF, NAPOT4K(REG_A));
    CSRW(0x3B4, NAPOT4K(REG_D));
    CSRW(0x3A1, NAPOT | R | W);
    CSRW(0x3A3, (NAPOT | R | W) << 24);
    CSRW(0x7DA, 0xFFFu & ~(1u << 9));
    check("  aprr3 R of entry 15: U load from A faults", u_load(REG_A), 26);
    CSRW(0x7D8, 0xFFFu & ~(1u << 1));
    check("  aprr1 W of entry 4: U store to D faults", u_store(REG_D, 0x46), 26);
    check("  aprr1 W of entry 4: U load from D fine", u_load(REG_D), NO_TRAP);
    // Lock APRR (aprr bit 31): aprr1-3 may then only tighten.
    CSRW(0x7D9, 0xFFFu & ~(1u << 4));
    __asm__ volatile("csrs 0x7CF, %0" :: "r"(1u << 31));
    CSRW(0x7D9, 0xFFF);
    check("  locked: aprr2 can't widen", CSRR(0x7D9), 0xFEF);
    CSRW(0x7D8, 0xFFF);
    check("  locked: aprr1 can't widen", CSRR(0x7D8), 0xFFD);
    check("  locked: still an overlay fault", u_store(REG_B, 0x9C), 26);
    CSRW(0x7D9, 0xFFFu & ~(1u << 3));
    check("  locked: aprr2 tightens (R of entry 9 too)", CSRR(0x7D9), 0xFE7);
    check("  locked: U load from B now faults", u_load(REG_B), 26);
    CSRW(0x7DA, 0xFFF);
    check("  locked: aprr3 can't widen", CSRR(0x7DA), 0xDFF);
    __asm__ volatile("csrs 0x7D8, %0" :: "r"(0x2u));   // read-modify-write widen attempt
    check("  locked: csrs can't widen aprr1", CSRR(0x7D8), 0xFFD);
    CSRW(0x3A1, 0);
    CSRW(0x3A3, 0);
#endif

    print("[locks]\n");
    // Lock entry 9 (TOR): pmpaddr9 and its base pmpaddr8 become read-only; pmpaddr7 doesn't.
    CSRW(0x3A2, (LCK | TOR | R | W) << 8);
    // (The writes would shrink the region to nothing if they landed: a broken lock reads
    // back wrong instead of taking DMEM away from the handler.)
    CSRW(0x3B8, ((uint32_t)REG_C) >> 2);
    check("  locked TOR: base pmpaddr8 read-only", CSRR(0x3B8), ((uint32_t)REG_B) >> 2);
    CSRW(0x3B9, ((uint32_t)REG_B) >> 2);
    check("  locked TOR: pmpaddr9 read-only", CSRR(0x3B9), ((uint32_t)REG_C) >> 2);
    CSRW(0x3B7, 0x7777u);
    check("  pmpaddr7 still writable", CSRR(0x3B7), 0x7777u);
    CSRW(0x3A2, 0);
    check("  locked byte of pmpcfg2 kept, the rest written", CSRR(0x3A2), (LCK | TOR | R | W) << 8);
    // Lock entry 4 (TOR over [pmpaddr3, pmpaddr4) = D): the base is in the other register
    // pair (pmpaddr3 / pmpcfg0), and pmpcfg1's other bytes stay writable.
    CSRW(0x3B3, ((uint32_t)REG_D) >> 2);
    CSRW(0x3B4, (((uint32_t)REG_D) + 0x1000u) >> 2);
    CSRW(0x3A1, (LCK | TOR | R | W));
    CSRW(0x3B3, (((uint32_t)REG_D) + 0x1000u) >> 2);
    check("  locked TOR entry 4: base pmpaddr3 read-only", CSRR(0x3B3), ((uint32_t)REG_D) >> 2);
    CSRW(0x3B4, ((uint32_t)REG_D) >> 2);
    check("  locked TOR entry 4: pmpaddr4 read-only", CSRR(0x3B4), (((uint32_t)REG_D) + 0x1000u) >> 2);
    CSRW(0x3A1, 0x00191900u);
    check("  pmpcfg1: locked byte kept, the rest written", CSRR(0x3A1), 0x00191900u | LCK | TOR | R | W);
    CSRW(0x3A1, LCK | TOR | R | W);
    // Lock entry 13 (NAPOT, R only, on C): binds M-mode too.
    *REG_C = 0xC0;
    CSRW(0x3BD, NAPOT4K(REG_C));
    CSRW(0x3A3, (LCK | NAPOT | R) << 8);
    check("  locked R entry 13: M store to C faults", m_store(REG_C, 0xC1), 7);
    check("  C unchanged", *REG_C, 0xC0);
    // Lock entry 15, the last one (NAPOT, so pmpaddr14 stays writable).
    CSRW(0x3BF, NAPOT4K(REG_D));
    CSRW(0x3A3, ((LCK | NAPOT | R | W) << 24) | ((LCK | NAPOT | R) << 8));
    CSRW(0x3BF, 0);
    check("  locked entry 15: pmpaddr15 read-only", CSRR(0x3BF), NAPOT4K(REG_D));
    CSRW(0x3BE, 0x1414u);
    check("  pmpaddr14 still writable", CSRR(0x3BE), 0x1414u);
    CSRW(0x3A3, 0);
    check("  pmpcfg3 locked bytes kept", CSRR(0x3A3), ((LCK | NAPOT | R | W) << 24) | ((LCK | NAPOT | R) << 8));

#if CFG_GXF
    print("[PROTECT]\n");
    // Readable from plain M-mode until PROTECT; then guarded-only (illegal outside G).
    check("  before: pmpcfg3 readable", CSRR_CAUSE(0x3A3), NO_TRAP);
    __asm__ volatile("csrs 0x7D3, %0" :: "r"(0x2u));
    check("  pmpcfg1 guarded", CSRR_CAUSE(0x3A1), 2);
    check("  pmpcfg3 guarded", CSRR_CAUSE(0x3A3), 2);
    check("  pmpaddr4 guarded", CSRR_CAUSE(0x3B4), 2);
    check("  pmpaddr15 guarded", CSRR_CAUSE(0x3BF), 2);
#if CFG_APRR
    check("  aprr1 guarded", CSRR_CAUSE(0x7D8), 2);
    check("  aprr3 guarded", CSRR_CAUSE(0x7DA), 2);
#endif
#endif

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
