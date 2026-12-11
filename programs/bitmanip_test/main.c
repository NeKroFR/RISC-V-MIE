// bitmanip_test: Zba, Zbb, Zbs against a C model. Each register-register op over all pairs of
// a value set (edge values + pseudo-random words); shift/bit-index ops also over every amount
// 0-31; the immediate forms at a few fixed amounts. A sub-extension the build lacks: its ops
// trap as illegal instructions instead (cause 2).
//
// Built for plain RV32I (see the Makefile) so the model can't use the instructions it checks.
#include <stdint.h>

#ifndef CFG_ZBA
#define CFG_ZBA 1
#endif
#ifndef CFG_ZBB
#define CFG_ZBB 1
#endif
#ifndef CFG_ZBS
#define CFG_ZBS 1
#endif

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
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

// ---- the model (plain C) ----
static uint32_t m_clz(uint32_t x) { uint32_t n = 0; for (int i = 31; i >= 0 && !((x >> i) & 1); i--) n++; return n; }
static uint32_t m_ctz(uint32_t x) { uint32_t n = 0; for (int i = 0; i < 32 && !((x >> i) & 1); i++) n++; return n; }
static uint32_t m_cpop(uint32_t x) { uint32_t n = 0; for (int i = 0; i < 32; i++) n += (x >> i) & 1; return n; }
static uint32_t m_rol(uint32_t x, uint32_t s) { s &= 31; return s ? (x << s) | (x >> (32 - s)) : x; }
static uint32_t m_ror(uint32_t x, uint32_t s) { s &= 31; return s ? (x >> s) | (x << (32 - s)) : x; }
static uint32_t m_orcb(uint32_t x) {
    uint32_t r = 0;
    for (int i = 0; i < 4; i++) if ((x >> (8 * i)) & 0xFF) r |= 0xFFu << (8 * i);
    return r;
}
static uint32_t m_rev8(uint32_t x) { return (x >> 24) | ((x >> 8) & 0xFF00) | ((x << 8) & 0xFF0000) | (x << 24); }

// ---- the instructions ----
#define OPR(f3, f7, a, b) ({ uint32_t _r;                                                  \
    __asm__ volatile(".insn r 0x33, " #f3 ", " #f7 ", %0, %1, %2" : "=r"(_r) : "r"(a), "r"(b)); _r; })
#define ZEXTH(a) ({ uint32_t _r;                                                           \
    __asm__ volatile(".insn r 0x33, 4, 0x04, %0, %1, x0" : "=r"(_r) : "r"(a)); _r; })   /* rs2 = x0 */
#define OPI(f3, imm, a) ({ uint32_t _r;                                                    \
    __asm__ volatile(".insn i 0x13, " #f3 ", %0, %1, " #imm : "=r"(_r) : "r"(a)); _r; })

static uint32_t vals[32];
static int nv;

static void init_vals(void) {
    static const uint32_t edge[] = {0, 1, 2, 3, 0x7F, 0x80, 0xFF, 0x100, 0x7FFF, 0x8000, 0xFFFF,
                                    0x10000, 0x7FFFFFFF, 0x80000000u, 0x80000001u, 0xFFFFFFFEu,
                                    0xFFFFFFFFu, 0x12345678, 0xF0F0F0F0u, 0x00FF00FF};
    nv = 0;
    for (unsigned i = 0; i < sizeof edge / sizeof edge[0]; i++) vals[nv++] = edge[i];
    uint32_t x = 0x9E3779B9u;   // xorshift32
    while (nv < 32) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; vals[nv++] = x; }
}

// Every pair (a, b) from vals, and every b = 0..31 too (shift amounts, bit indices).
#define PAIRS(name, expr_hw, expr_model)                                                   \
    do {                                                                                   \
        uint32_t bad = 0, first_a = 0, first_b = 0;                                        \
        for (int i = 0; i < nv; i++)                                                       \
            for (int j = 0; j < nv + 32; j++) {                                            \
                uint32_t a = vals[i], b = j < nv ? vals[j] : (uint32_t)(j - nv);           \
                if ((expr_hw) != (expr_model)) { if (!bad) { first_a = a; first_b = b; } bad++; } \
            }                                                                              \
        check(name, bad, 0);                                                               \
        if (bad) { print("    first a="); print_hex(first_a); print(" b="); print_hex(first_b); print("\n"); } \
    } while (0)
#define UNARY(name, expr_hw, expr_model)                                                   \
    do {                                                                                   \
        uint32_t bad = 0;                                                                  \
        for (int i = 0; i < nv; i++) { uint32_t a = vals[i]; if ((expr_hw) != (expr_model)) bad++; } \
        for (int s = 0; s < 32; s++) {   /* single bits and low masks */                   \
            uint32_t a = 1u << s; if ((expr_hw) != (expr_model)) bad++;                    \
            a = (1u << s) - 1;    if ((expr_hw) != (expr_model)) bad++;                    \
        }                                                                                  \
        check(name, bad, 0);                                                               \
    } while (0)
// Absent: the instruction traps illegal (the handler skips it).
#define ABSENT(name, insn)                                                                 \
    do {                                                                                   \
        TRAP_MCAUSE = NO_TRAP;                                                             \
        __asm__ volatile(insn ::: "t0", "memory");                                         \
        check(name, TRAP_MCAUSE, 2);                                                       \
    } while (0)

int main(void) {
    print("== bitmanip_test ==\n");
    init_vals();

    print("[Zba]\n");
#if CFG_ZBA
    PAIRS("  sh1add", OPR(2, 0x10, a, b), (a << 1) + b);
    PAIRS("  sh2add", OPR(4, 0x10, a, b), (a << 2) + b);
    PAIRS("  sh3add", OPR(6, 0x10, a, b), (a << 3) + b);
#else
    ABSENT("  sh1add illegal", ".insn r 0x33, 2, 0x10, t0, t0, t0");
    ABSENT("  sh3add illegal", ".insn r 0x33, 6, 0x10, t0, t0, t0");
#endif

    print("[Zbb]\n");
#if CFG_ZBB
    PAIRS("  andn", OPR(7, 0x20, a, b), a & ~b);
    PAIRS("  orn",  OPR(6, 0x20, a, b), a | ~b);
    PAIRS("  xnor", OPR(4, 0x20, a, b), ~(a ^ b));
    PAIRS("  min",  OPR(4, 0x05, a, b), (int32_t)a < (int32_t)b ? a : b);
    PAIRS("  minu", OPR(5, 0x05, a, b), a < b ? a : b);
    PAIRS("  max",  OPR(6, 0x05, a, b), (int32_t)a < (int32_t)b ? b : a);
    PAIRS("  maxu", OPR(7, 0x05, a, b), a < b ? b : a);
    PAIRS("  rol",  OPR(1, 0x30, a, b), m_rol(a, b));
    PAIRS("  ror",  OPR(5, 0x30, a, b), m_ror(a, b));
    UNARY("  clz",    OPI(1, 0x600, a), m_clz(a));
    UNARY("  ctz",    OPI(1, 0x601, a), m_ctz(a));
    UNARY("  cpop",   OPI(1, 0x602, a), m_cpop(a));
    UNARY("  sext.b", OPI(1, 0x604, a), (uint32_t)(int32_t)(int8_t)a);
    UNARY("  sext.h", OPI(1, 0x605, a), (uint32_t)(int32_t)(int16_t)a);
    UNARY("  zext.h", ZEXTH(a), a & 0xFFFF);
    UNARY("  orc.b",  OPI(5, 0x287, a), m_orcb(a));
    UNARY("  rev8",   OPI(5, 0x698, a), m_rev8(a));
    UNARY("  rori 0",  OPI(5, 0x600, a), m_ror(a, 0));
    UNARY("  rori 1",  OPI(5, 0x601, a), m_ror(a, 1));
    UNARY("  rori 13", OPI(5, 0x60D, a), m_ror(a, 13));
    UNARY("  rori 31", OPI(5, 0x61F, a), m_ror(a, 31));
    // Reserved neighbours stay illegal: unary rs2 = 3, zext.h with rs2 != 0, orc.b's field +1.
    ABSENT("  unary rs2=3 illegal", ".insn i 0x13, 1, t0, t0, 0x603");
    ABSENT("  zext.h rs2=1 illegal", ".insn r 0x33, 4, 0x04, t0, t0, x1");
    ABSENT("  orc.b neighbour illegal", ".insn i 0x13, 5, t0, t0, 0x288");
#else
    ABSENT("  andn illegal", ".insn r 0x33, 7, 0x20, t0, t0, t0");
    ABSENT("  clz illegal",  ".insn i 0x13, 1, t0, t0, 0x600");
    ABSENT("  rev8 illegal", ".insn i 0x13, 5, t0, t0, 0x698");
    ABSENT("  max illegal",  ".insn r 0x33, 6, 0x05, t0, t0, t0");
#endif

    print("[Zbs]\n");
#if CFG_ZBS
    PAIRS("  bset", OPR(1, 0x14, a, b), a | (1u << (b & 31)));
    PAIRS("  bclr", OPR(1, 0x24, a, b), a & ~(1u << (b & 31)));
    PAIRS("  binv", OPR(1, 0x34, a, b), a ^ (1u << (b & 31)));
    PAIRS("  bext", OPR(5, 0x24, a, b), (a >> (b & 31)) & 1);
    UNARY("  bseti 0",  OPI(1, 0x280, a), a | 1u);
    UNARY("  bseti 31", OPI(1, 0x29F, a), a | 0x80000000u);
    UNARY("  bclri 5",  OPI(1, 0x485, a), a & ~(1u << 5));
    UNARY("  binvi 17", OPI(1, 0x691, a), a ^ (1u << 17));
    UNARY("  bexti 31", OPI(5, 0x49F, a), a >> 31);
    UNARY("  bexti 0",  OPI(5, 0x480, a), a & 1);
#else
    ABSENT("  bset illegal",  ".insn r 0x33, 1, 0x14, t0, t0, t0");
    ABSENT("  bexti illegal", ".insn i 0x13, 5, t0, t0, 0x480");
#endif

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
