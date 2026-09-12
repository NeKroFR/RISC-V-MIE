// Attack demo for audit finding A3 (tag-0 wildcard escape) and its closure.
//
// Tag 0 is the untagged/wildcard tag: in the default EMTE config a pointer whose tag nibble
// is 0 dereferences a colored granule with NO fault. An attacker (or a bug) that forces a
// dangling pointer's tag bits to 0 thus evades MTE/EMTE detection. This demo shows the
// escape, then shows the two mechanisms that close it: STRICT mode, and poison (0xF) frees.
//
// EMTE (SYNC) is used so a caught access is a precise trap (cause 25) we can check. All in
// M-mode: STG needs write permission but M ignores R/W/X on unlocked PMP entries, so no PMP
// setup is needed here (the *permission* of STG is exercised by stg_perm_test).
#include <stdint.h>

#define UART_ADDR   (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE (*(volatile uint32_t *)0x80000100)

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

static inline void mte_ctrl_write(uint32_t v) { __asm__ volatile("csrw 0x7CB, %0" :: "r"(v)); }
static void stg(uint32_t p) { __asm__ volatile(".insn r 0x2B, 1, 0, x0, %0, x0" :: "r"(p)); }
static uint32_t load_word(uint32_t p) { return *(volatile uint32_t *)p; }  // tag stripped by data_addr_eff

static volatile uint32_t buf[4] __attribute__((aligned(16)));   // one 16 B DMEM granule

#define EN 0x1u
#define SYNC 0x2u
#define STRICT 0x4u
#define STG_EN 0x8u
#define TAGP(tag) ((uint32_t)(uintptr_t)&buf | ((uint32_t)(tag) << 24))

int main(void) {
    print("=== MTE tag-0 evasion + closure (A3) ===\n");

    mte_ctrl_write(EN | SYNC | STG_EN);   // STRICT off (default posture)
    stg(TAGP(5));                          // "allocate": color the granule tag 5
    buf[0] = 0xC0FFEE;

    // [1] Live use via the matching tagged pointer -- no fault.
    TRAP_MCAUSE = 0; (void)load_word(TAGP(5));
    check("[1] tag-5 ptr -> tag-5 granule: no fault", TRAP_MCAUSE, 0);

    // [2] THE ESCAPE: a tag-0 pointer wildcards through the colored granule (non-STRICT).
    TRAP_MCAUSE = 0; (void)load_word(TAGP(0));
    check("[2] tag-0 ptr wildcards through (evasion)", TRAP_MCAUSE, 0);

    // [3] STRICT closes the escape: a tag-0 ptr to a colored granule now faults (cause 25).
    mte_ctrl_write(EN | SYNC | STRICT | STG_EN);
    TRAP_MCAUSE = 0; (void)load_word(TAGP(0));
    check("[3] STRICT: tag-0 ptr faults (cause 25)", TRAP_MCAUSE, 25);

    // [4] Poison free closes it strongly, even without STRICT and even for the *old* tag:
    //     "free" the granule by poisoning it (STG 0xF), then a stale tag-5 pointer faults.
    mte_ctrl_write(EN | SYNC | STG_EN);    // STRICT off again
    stg(TAGP(0xF));                         // poison the granule
    TRAP_MCAUSE = 0; (void)load_word(TAGP(5));
    check("[4] poison: stale tag-5 ptr faults (cause 25)", TRAP_MCAUSE, 25);

    // [5] Poison also faults a tag-0 (wildcard) pointer -- the escape is closed here too.
    TRAP_MCAUSE = 0; (void)load_word(TAGP(0));
    check("[5] poison: tag-0 ptr faults (cause 25)", TRAP_MCAUSE, 25);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
