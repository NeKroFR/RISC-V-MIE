// EMTE attack demo: same UAF as programs/mte_uaf, but sync mode (SYNC=1) traps the
// dangling write precisely -- the corrupted value never reaches memory.
#include <stdint.h>

void *memcpy(void *dest, const void *src, uint32_t n) {
    uint8_t *d = dest;
    const uint8_t *s = src;
    while (n--) *d++ = *s++;
    return dest;
}

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define TRAP_MTVAL   (*(volatile uint32_t *)0x80000108)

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

static uint32_t do_irg(uint32_t ptr) {
    uint32_t result;
    __asm__ volatile(
        "mv a1, %1\n"
        ".insn r 0x2B, 0, 0, a0, a1, x0\n"
        "mv %0, a0\n"
        : "=r"(result)
        : "r"(ptr)
        : "a0", "a1"
    );
    return result;
}

static void do_stg(uint32_t ptr) {
    __asm__ volatile(
        "mv a1, %0\n"
        ".insn r 0x2B, 1, 0, x0, a1, x0\n"
        :
        : "r"(ptr)
        : "a1"
    );
}

static inline void mte_ctrl_write(uint32_t v) {
    __asm__ volatile("csrw 0x7CB, %0" :: "r"(v));
}

#define TAG_MASK 0x0F000000u
#define GRANULE  16u
#define EN     0x1u
#define SYNC   0x2u
#define STG_EN 0x8u

static uint32_t heap[8] __attribute__((aligned(16)));
static uint32_t bump_next = 0;

static uint32_t alloc_granule(void) {
    uint32_t addr = (uint32_t)&heap[0] + bump_next * GRANULE;
    bump_next++;
    uint32_t tagged = do_irg(addr);
    do_stg(tagged);
    return tagged;
}

static void free_granule(uint32_t tagged_ptr) {
    uint32_t old_tag = (tagged_ptr >> 24) & 0xF;
    uint32_t new_tag = (old_tag == 1) ? 2 : 1;
    do_stg((tagged_ptr & ~TAG_MASK) | (new_tag << 24));
}

int main() {
    print("=== EMTE UAF attack demo (sync) ===\n");
    mte_ctrl_write(EN | SYNC | STG_EN);

    print("alloc(A)...\n");
    uint32_t a = alloc_granule();
    print("  A = 0x"); print_hex(a); print("\n");

    volatile uint32_t *canary = (volatile uint32_t *)(a & ~TAG_MASK);
    *canary = 0xC0FFEE00;

    print("write through A (still live)...\n");
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)a = 0xCAFEBABE;
    check("no trap on live write", TRAP_MCAUSE, 0);
    check("write landed", *canary, 0xCAFEBABE);

    print("free(A) -- granule recolored...\n");
    free_granule(a);

    print("use-after-free: writing through the stale pointer...\n");
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)a = 0xDEADDEAD; // attacker's write attempt

    if (TRAP_MCAUSE == 25) {
        print("  UAF write trapped precisely (mcause=25), corruption blocked\n");
    } else {
        print("  UAF write NOT trapped\n");
    }
    check("write trapped", TRAP_MCAUSE, 25);
    check("mtval = freed granule addr", TRAP_MTVAL, a & ~TAG_MASK);
    check("memory unchanged (attacker write never landed)", *canary, 0xCAFEBABE);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
