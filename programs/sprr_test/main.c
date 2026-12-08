#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define TRAP_MTVAL   (*(volatile uint32_t *)0x80000108)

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
static inline void write_pmpaddr3(uint32_t v) { __asm__ volatile("csrw 0x3B3, %0" :: "r"(v)); }
static inline void write_sprr(uint32_t v)     { __asm__ volatile("csrw 0x7D0, %0" :: "r"(v)); }
static inline uint32_t read_sprr(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7D0" : "=r"(v));
    return v;
}

// LUT is 8 entries x {X,W,R} at [3c+2:3c]. Identity: lut[c]=c for c=0..7. This test
// remaps code 3 (RW: X=0,W=1,R=1) to 1 (R-only: X=0,W=0,R=1) -- every other code stays
// identity. Two PMP entries below share raw code 3 to show the mass-flip property.
#define SPRR_IDENTITY 0x00FAC688u
#define SPRR_REMAP_RW_TO_R 0x00FAC288u // same as identity except lut[3]=1 instead of 3
#define SPRR_EN   0x80000000u
#define SPRR_LOCK 0x40000000u
// Build an 8-entry LUT from per-code {X,W,R} values (same bit order as pmpcfg): lut[c] at [3c+2:3c].
#define SLUT(c0,c1,c2,c3,c4,c5,c6,c7) \
    ((c0)|((c1)<<3)|((c2)<<6)|((c3)<<9)|((c4)<<12)|((c5)<<15)|((c6)<<18)|((c7)<<21))

static uint32_t target1, target2, ro_word;

int main() {
    print("=== SPRR Test ===\n");

    // entry0: IMEM TOR|RX (unlocked, boilerplate). entry1/entry2: L|NA4|RW on two
    // separate words -- both raw code 3 (RW), so both are affected by remapping code 3.
    write_pmpaddr0(0x00004000);
    write_pmpaddr1(((uint32_t)&target1) >> 2);
    write_pmpaddr2(((uint32_t)&target2) >> 2);
    write_pmpcfg0(0x0093930D);

    print("[1] identity LUT + EN=0 behaves like plain PMP... ");
    TRAP_MCAUSE = 0;
    target1 = 0; target2 = 0;
    *(volatile uint32_t *)&target1 = 0x11111111;
    *(volatile uint32_t *)&target2 = 0x22222222;
    check("both stores OK", TRAP_MCAUSE, 0);

    print("[2] remap code 3 (RW->R), EN=1 -> store faults 26, pmpcfg unchanged... ");
    write_sprr(SPRR_EN | SPRR_REMAP_RW_TO_R);
    TRAP_MCAUSE = 0;
    TRAP_MTVAL = 0;
    *(volatile uint32_t *)&target1 = 0x33333333;
    check("mcause=26", TRAP_MCAUSE, 26);
    check("mtval=target1", TRAP_MTVAL, (uint32_t)&target1);
    check("write did not land", target1, 0x11111111);
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)&target1;
    check("load still OK (R kept)", TRAP_MCAUSE, 0);

    print("[3] second entry sharing code 3 flips atomically too... ");
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&target2 = 0x44444444;
    check("mcause=26 on target2 too", TRAP_MCAUSE, 26);
    check("target2 write did not land", target2, 0x22222222);

    // [3b] The security invariant, not just the mass-flip: SPRR's remap is AND-ed with the
    // raw code (remapped = lut[c] & c), so it can only ever DROP bits, never grant them past
    // the pmpcfg ceiling. entry3 is a *locked R-only* region (raw code 001). We set lut[1]=111
    // (RWX) to try to widen it to RW; because lut[1] & 001 == 001 it stays R-only, so the
    // M-mode store must still fault as raw PMP (cause 7), proving no amplification.
    print("[3b] SPRR cannot amplify a locked R-only entry past pmpcfg (& raw)... ");
    *(volatile uint32_t *)&ro_word = 0x0FF1CE00;
    write_pmpaddr3(((uint32_t)&ro_word) >> 2);
    write_pmpcfg0(0x9193930D);                          // entry3 = L|NA4|R (others unchanged)
    write_sprr(SPRR_EN | SLUT(0,7,2,3,4,5,6,7));        // lut[1]=RWX: attempt to widen R-only
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&ro_word = 0xDEADBEEF;         // must fault: & raw blocks the widen
    check("mcause=7 (& raw blocks amplification)", TRAP_MCAUSE, 7);
    check("ro_word unchanged", ro_word, 0x0FF1CE00);

    print("[4] lock, then subsequent LUT writes are ignored... ");
    write_sprr(SPRR_LOCK | SPRR_EN | SPRR_REMAP_RW_TO_R);
    write_sprr(SPRR_IDENTITY); // attempt to restore identity + disable EN
    check("register unchanged", read_sprr(), SPRR_LOCK | SPRR_EN | SPRR_REMAP_RW_TO_R);
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&target1 = 0x55555555;
    check("still faults after write attempt", TRAP_MCAUSE, 26);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
