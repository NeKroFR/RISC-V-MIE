#include <stdint.h>

#define UART_ADDR     (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE   (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN  (*(volatile uint32_t *)0x80000104)
#define TRAP_MTVAL    (*(volatile uint32_t *)0x80000108)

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
static inline void write_pmpaddr2(uint32_t v) { __asm__ volatile("csrw 0x3B2, %0" :: "r"(v)); }
static inline void write_aprr(uint32_t v)     { __asm__ volatile("csrw 0x7CF, %0" :: "r"(v)); }
static inline uint32_t read_aprr(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7CF" : "=r"(v));
    return v;
}

// aprr mask field per entry: bit2=X, bit1=W, bit0=R (same order as pmpcfg's own R/W/X bits)
#define M_ALL   0x7u        // no tightening
#define M_NO_W  0x5u        // drop W, keep R (and X, irrelevant for a data-only entry)
#define M_NO_X  0x3u        // drop X, keep R/W (irrelevant for a data-only entry)
#define APRR(e0, e1, e2, e3) ((e0) | ((e1) << 3) | ((e2) << 6) | ((e3) << 9))
#define APRR_LOCK 0x80000000u

static uint32_t target_word;
static uint32_t ro_word;

void __attribute__((noinline)) umode_nop_exit(void) {
    __asm__ volatile("li a0, 1; ecall");
}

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
        : "t0", "memory"
    );
}

int main() {
    print("=== APRR Test ===\n");

    // entry0 = TOR|RX over all of IMEM (unlocked). entry1 = L|NA4|RW on target_word.
    write_pmpaddr0(0x00004000);
    write_pmpaddr1(((uint32_t)&target_word) >> 2);
    write_pmpcfg0(0x0000930D);

    print("[1] identity mask (0xFFF) behaves like plain PMP... ");
    write_aprr(0xFFF);
    TRAP_MCAUSE = 0;
    target_word = 0;
    *(volatile uint32_t *)&target_word = 0xAAAAAAAA;
    check("store OK", TRAP_MCAUSE, 0);
    (void)*(volatile uint32_t *)&target_word;
    check("load OK", TRAP_MCAUSE, 0);

    print("[2] drop W via aprr -> M-mode store faults cause 26... ");
    write_aprr(APRR(M_ALL, M_NO_W, M_ALL, M_ALL));
    TRAP_MCAUSE = 0;
    TRAP_MTVAL = 0;
    *(volatile uint32_t *)&target_word = 0xBBBBBBBB;
    check("mcause=26", TRAP_MCAUSE, 26);
    check("mtval=target", TRAP_MTVAL, (uint32_t)&target_word);
    check("write did not land", target_word, 0xAAAAAAAA);

    print("[3] load on that entry still OK (only W dropped)... ");
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)&target_word;
    check("no fault", TRAP_MCAUSE, 0);

    print("[4] lock, then attempt to re-widen -> mask unchanged... ");
    write_aprr(APRR_LOCK | APRR(M_ALL, M_NO_W, M_ALL, M_ALL));
    write_aprr(0xFFF); // attempted widen while locked
    check("mask still tightened", read_aprr(), APRR_LOCK | APRR(M_ALL, M_NO_W, M_ALL, M_ALL));
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&target_word = 0xCCCCCCCC;
    check("still faults after widen attempt", TRAP_MCAUSE, 26);

    print("[5] drop X on IMEM entry -> U-mode fetch faults... ");
    write_aprr(APRR(M_NO_X, M_ALL, M_ALL, M_ALL)); // further tighten while locked
    TRAP_MCAUSE = 0;
    drop_to_umode(umode_nop_exit);
    check("mcause=1", TRAP_MCAUSE, 1);

    // [6] The security invariant, not just the mechanism: an aprr mask can only DROP
    // permissions, never grant them past the pmpcfg ceiling. entry2 is a *locked R-only*
    // region; its aprr mask is all-pass (M_ALL, from the locked value above). If the AND-mask
    // could ever widen, this M-mode store would land -- it must fault as raw PMP (cause 7, not
    // the overlay cause 26), proving the overlay didn't amplify authority.
    print("[6] aprr all-pass cannot amplify a locked R-only entry past pmpcfg... ");
    *(volatile uint32_t *)&ro_word = 0x600DF00D;       // seed before the entry becomes R-only
    write_pmpaddr2(((uint32_t)&ro_word) >> 2);
    write_pmpcfg0(0x0091930D);                         // entry2 = L|NA4|R (locked entry1 byte unchanged)
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&ro_word = 0xDEADBEEF;        // must fault: aprr can't add W
    check("mcause=7 (raw PMP, not amplified to 26)", TRAP_MCAUSE, 7);
    check("ro_word unchanged", ro_word, 0x600DF00D);

    // [7]/[8] The load side of the mask: dropping R must make a load fault with cause 26 and
    // leave the destination register untouched (the handler skips the load, so a sentinel
    // preloaded into rd must survive). Two different entries, one at a time, so a mask bit
    // applied to the wrong entry is caught too.
    print("[7] drop R on entry1 via aprr -> M-mode load faults cause 26... ");
    write_aprr(APRR(M_NO_X, 0x0u, M_ALL, M_ALL));      // entry1: drop R (W already dropped)
    TRAP_MCAUSE = 0;
    TRAP_MTVAL = 0;
    uint32_t got = 0x5EED5EED;
    __asm__ volatile("lw %0, 0(%1)" : "+r"(got) : "r"(&target_word) : "memory");
    check("mcause=26", TRAP_MCAUSE, 26);
    check("mtval=target", TRAP_MTVAL, (uint32_t)&target_word);
    check("rd not written", got, 0x5EED5EED);
    TRAP_MCAUSE = 0;
    got = 0;
    __asm__ volatile("lw %0, 0(%1)" : "+r"(got) : "r"(&ro_word) : "memory");
    check("entry2 load still OK", TRAP_MCAUSE, 0);
    check("entry2 value", got, 0x600DF00D);

    print("[8] drop R on entry2 too -> its load faults cause 26... ");
    write_aprr(APRR(M_NO_X, 0x0u, 0x0u, M_ALL));
    TRAP_MCAUSE = 0;
    TRAP_MTVAL = 0;
    got = 0x5EED5EED;
    __asm__ volatile("lw %0, 0(%1)" : "+r"(got) : "r"(&ro_word) : "memory");
    check("mcause=26", TRAP_MCAUSE, 26);
    check("mtval=ro_word", TRAP_MTVAL, (uint32_t)&ro_word);
    check("rd not written", got, 0x5EED5EED);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
