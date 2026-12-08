// SPRR attack demo: two locked regions share one raw permission code. One SPRR LUT
// write remaps what that code means, atomically flipping both to read-only.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)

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
static inline void write_sprr(uint32_t v)     { __asm__ volatile("csrw 0x7D0, %0" :: "r"(v)); }

#define SPRR_REMAP_RW_TO_R 0x00FAC288u // identity LUT except lut[3](RW)=1(R-only)
#define SPRR_IDENTITY      0x00FAC688u // lut[c]=c
#define SPRR_EN   0x80000000u
#define SPRR_LOCK 0x40000000u

static uint32_t region_a, region_b;

int main() {
    print("=== SPRR mass-remap demo ===\n");

    write_pmpaddr0(0x00004000);
    write_pmpaddr1(((uint32_t)&region_a) >> 2);
    write_pmpaddr2(((uint32_t)&region_b) >> 2);
    write_pmpcfg0(0x0093930D); // entry0=TOR|RX, entry1/2=L|NA4|RW (both locked, both code 3)

    print("both regions writable (normal RW code)...\n");
    TRAP_MCAUSE = 0;
    region_a = 0xAAAA0000;
    region_b = 0xBBBB0000;
    check("both writes OK", TRAP_MCAUSE, 0);

    print("one SPRR write: remap code RW -> R for every region using it...\n");
    write_sprr(SPRR_EN | SPRR_REMAP_RW_TO_R);

    print("region A: write attempt...\n");
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&region_a = 0xDEAD0000;
    check("region A now read-only (cause 26)", TRAP_MCAUSE, 26);
    check("region A unchanged", region_a, 0xAAAA0000);

    print("region B: write attempt (different PMP entry, same code)...\n");
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&region_b = 0xDEAD0000;
    check("region B now read-only too (cause 26)", TRAP_MCAUSE, 26);
    check("region B unchanged", region_b, 0xBBBB0000);

    // Containment, not just mechanism: the owner seals the read-only remap (SPRR LOCK is
    // write-once), then a compromised kernel tries to revert it back to RW. The LUT is frozen,
    // so the revert is ignored and both regions stay read-only.
    print("attacker: seal the flip, then try to revert code R -> RW...\n");
    write_sprr(SPRR_LOCK | SPRR_EN | SPRR_REMAP_RW_TO_R); // owner freezes the remap
    write_sprr(SPRR_EN | SPRR_IDENTITY);                  // attacker: restore RW -- ignored (locked)
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)&region_a = 0xF00D0000;
    check("attacker cannot revert the seal (cause 26)", TRAP_MCAUSE, 26);
    check("region A still unchanged", region_a, 0xAAAA0000);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
