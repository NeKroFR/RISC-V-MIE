// zkr_test: the Zkr seed CSR (0x015) and mseccfg.USEED (0x747).
//   seed = {OPST[31:30], 0[29:16], entropy[15:0]}; the entropy field is 0 unless OPST = ES16.
//   It must be accessed with a write (csrrw, or csrrs/c with a nonzero source); a plain read is
//   illegal. U-mode only with mseccfg.USEED. Top's entropy source is a simulation model
//   (src/rtl/entropy_src.sv): BIST after reset, ES16, then WAIT for a few cycles after each take.
#include <stdint.h>

#define UART_ADDR     (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE   (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
#define MMODE_RETURN  (*(volatile uint32_t *)0x80000104)
#define U_VAL         (*(volatile uint32_t *)0x80000108)   // what a U-mode probe read
#define BOOT_SEED     (*(volatile uint32_t *)0x80000110)   // start.s: seed before anything else
#define NO_TRAP       0xFFFFFFFFu
#define CAUSE_ILLEGAL 2u
#define U_MARK        0x5EED5EEDu

#define OPST(v)       ((v) >> 30)
#define BIST 0u
#define WAIT 1u
#define ES16 2u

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

static uint32_t reserved_seen;   // OR of bits [29:16] over every seed value read
static uint32_t stale_seen;      // OR of the entropy field of every non-ES16 read

static uint32_t seed(void) {
    uint32_t v;
    __asm__ volatile("csrrw %0, 0x015, x0" : "=r"(v) :: "memory");
    reserved_seen |= v & 0x3FFF0000u;
    if (OPST(v) != ES16) stale_seen |= v & 0xFFFFu;
    return v;
}

// Poll until ES16; returns the value, *polls = the non-ES16 reads before it.
static uint32_t seed_es16(uint32_t *polls) {
    uint32_t v, n = 0;
    while (OPST(v = seed()) != ES16 && n < 1000) n++;
    if (polls) *polls = n;
    return v;
}

// One access in M-mode: the trap cause it raised, or NO_TRAP.
#define M_PROBE(insn)                                                                    \
    ({                                                                                   \
        TRAP_MCAUSE = NO_TRAP;                                                           \
        __asm__ volatile("li t1, -1\n" insn ::: "t0", "t1", "memory");                   \
        TRAP_MCAUSE;                                                                     \
    })

// U-mode probes: each runs one access, stores t0 to U_VAL (a faulting access is skipped by the
// trap handler, which records mcause, and U_VAL keeps the marker), then exits back to M.
#define U_PROBE(fn, insn)                                                                \
    void __attribute__((noinline)) fn(void) {                                            \
        __asm__ volatile("li t0, 0x5EED5EED\n" insn "\n"                                 \
                         "lui t1, 0x80000\nsw t0, 0x108(t1)\nli a0, 1\necall"            \
                         ::: "t0", "t1", "a0", "memory");                                 \
    }
U_PROBE(u_seed_rw, "csrrw t0, 0x015, x0")
U_PROBE(u_seed_r, "csrr t0, 0x015")
U_PROBE(u_mseccfg_r, "csrr t0, 0x747")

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

static uint32_t u_probe(void (*fn)(void)) {
    TRAP_MCAUSE = NO_TRAP;
    U_VAL = U_MARK;
    drop_to_umode(fn);
    return TRAP_MCAUSE;   // NO_TRAP if the access was allowed (the exit ecall isn't recorded)
}

static uint32_t mseccfg_rd(void) { uint32_t v; __asm__ volatile("csrr %0, 0x747" : "=r"(v)); return v; }
static void mseccfg_wr(uint32_t v) { __asm__ volatile("csrw 0x747, %0" :: "r"(v)); }
static uint32_t mseccfgh_rd(void) { uint32_t v; __asm__ volatile("csrr %0, 0x757" : "=r"(v)); return v; }
static void mseccfgh_wr(uint32_t v) { __asm__ volatile("csrw 0x757, %0" :: "r"(v)); }

int main(void) {
    print("== zkr_test ==\n");
    uint32_t polls, v, w;

    print("[states]\n");
    check("  first read after reset: BIST, all zero", BOOT_SEED, 0);
    // Back to back (no printing in between: WAIT lasts only a few dozen cycles).
    uint32_t v1 = seed_es16(&polls);
    v = seed();
    uint32_t v2 = seed_es16(&polls);
    check("  then ES16", OPST(v1), ES16);
    check("  right after a take: WAIT, entropy 0", v, (uint32_t)WAIT << 30);
    check("  then ES16 again", OPST(v2), ES16);
    check("  after some WAIT reads", polls != 0, 1);
    check("  with new bits", (v2 & 0xFFFF) != (v1 & 0xFFFF), 1);

    // 32 samples: no two in a row equal, and each of the 16 bits seen both 0 and 1.
    uint32_t prev = v2 & 0xFFFF, ors = 0, ands = 0xFFFF, repeats = 0;
    for (int i = 0; i < 32; i++) {
        uint32_t e = seed_es16(0) & 0xFFFF;
        repeats += (e == prev);
        prev = e;
        ors |= e;
        ands &= e;
    }
    check("  32 samples: no repeat in a row", repeats, 0);
    check("  every bit seen set", ors, 0xFFFF);
    check("  every bit seen clear", ands, 0);

    print("[access]\n");
    check("  csrr seed (read-only access)", M_PROBE("csrr t0, 0x015"), CAUSE_ILLEGAL);
    check("  csrrs seed, x0",               M_PROBE("csrrs t0, 0x015, x0"), CAUSE_ILLEGAL);
    check("  csrrc seed, x0",               M_PROBE("csrrc t0, 0x015, x0"), CAUSE_ILLEGAL);
    check("  csrrsi seed, 0",               M_PROBE("csrrsi t0, 0x015, 0"), CAUSE_ILLEGAL);
    check("  csrrci seed, 0",               M_PROBE("csrrci t0, 0x015, 0"), CAUSE_ILLEGAL);
    check("  csrrs seed, t1 (nonzero)",     M_PROBE("csrrs t0, 0x015, t1"), NO_TRAP);
    check("  csrrc seed, t1 (nonzero)",     M_PROBE("csrrc t0, 0x015, t1"), NO_TRAP);
    check("  csrrwi seed, 31",              M_PROBE("csrrwi t0, 0x015, 31"), NO_TRAP);
    check("  csrrw seed, t1 (all ones)",    M_PROBE("csrrw t0, 0x015, t1"), NO_TRAP);
    seed_es16(0);
    check("  writes leave no trace: reserved bits", reserved_seen, 0);
    check("  entropy 0 outside ES16", stale_seen, 0);
    // The written value comes back nowhere: an ES16 read right after an all-ones write.
    __asm__ volatile("li t1, -1\ncsrrw x0, 0x015, t1" ::: "t1", "memory");
    v = seed_es16(0);
    check("  a write is not read back", (v & 0x3FFF0000u) | (OPST(v) << 30), (uint32_t)ES16 << 30);

    print("[mseccfg]\n");
    check("  reset 0", mseccfg_rd(), 0);
    mseccfg_wr(0xFFFFFFFFu);
    check("  WARL: only USEED (b8)", mseccfg_rd(), 0x100);
    check("  mseccfgh reads 0", mseccfgh_rd(), 0);
    mseccfgh_wr(0xFFFFFFFFu);
    check("  mseccfgh stays 0", mseccfgh_rd(), 0);
    mseccfg_wr(0);
    check("  cleared", mseccfg_rd(), 0);

    print("[U-mode]\n");
    check("  seed, USEED=0: illegal", u_probe(u_seed_rw), CAUSE_ILLEGAL);
    check("  nothing read", U_VAL, U_MARK);
    check("  mseccfg: illegal", u_probe(u_mseccfg_r), CAUSE_ILLEGAL);
    mseccfg_wr(0x100);
    seed_es16(0);                          // the source is in ES16 again before the drop
    check("  seed, USEED=1: allowed", u_probe(u_seed_rw), NO_TRAP);
    w = U_VAL;
    check("  got a seed value (OPST ES16 or WAIT, reserved 0)",
          (w & 0x3FFF0000u) == 0 && (OPST(w) == ES16 || OPST(w) == WAIT), 1);
    check("  csrr seed, USEED=1: still illegal", u_probe(u_seed_r), CAUSE_ILLEGAL);
    check("  mseccfg, USEED=1: still illegal", u_probe(u_mseccfg_r), CAUSE_ILLEGAL);
    mseccfg_wr(0);
    check("  USEED cleared: illegal again", u_probe(u_seed_rw), CAUSE_ILLEGAL);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    return fail_count;
}
