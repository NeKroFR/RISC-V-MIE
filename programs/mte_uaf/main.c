// MTE attack demo: a bump allocator recolors a granule on free without clearing the
// caller's stale pointer -- a classic use-after-free that the tag mismatch catches.
#include <stdint.h>

void *memcpy(void *dest, const void *src, uint32_t n) {
    uint8_t *d = dest;
    const uint8_t *s = src;
    while (n--) *d++ = *s++;
    return dest;
}

#define UART_ADDR (*(volatile uint32_t *)0x40000000)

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

static inline uint32_t mte_status_read(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7CD" : "=r"(v));
    return v;
}

static inline void mte_status_clear(void) {
    __asm__ volatile("li t0, -1\ncsrc 0x7CD, t0\n" ::: "t0");
}

static inline uint32_t mte_fault_addr_read(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7CE" : "=r"(v));
    return v;
}

#define TAG_MASK 0x0F000000u
#define GRANULE  16u

static uint32_t heap[8] __attribute__((aligned(16))); // 2 granules

static uint32_t bump_next = 0;

// "malloc": hand out the next granule, freshly colored to match the returned pointer.
static uint32_t alloc_granule(void) {
    uint32_t addr = (uint32_t)&heap[0] + bump_next * GRANULE;
    bump_next++;
    uint32_t tagged = do_irg(addr);
    do_stg(tagged);
    return tagged;
}

// "free": recolor the granule to a different tag. The caller's copy of the pointer
// still carries the OLD tag -- exactly the dangling-pointer situation MTE targets.
static void free_granule(uint32_t tagged_ptr) {
    uint32_t old_tag = (tagged_ptr >> 24) & 0xF;
    uint32_t new_tag = (old_tag == 1) ? 2 : 1; // deterministically different, still nonzero
    do_stg((tagged_ptr & ~TAG_MASK) | (new_tag << 24));
}

int main() {
    print("=== MTE UAF attack demo ===\n");
    mte_ctrl_write(0x9); // EN + STG_EN, async
    mte_status_clear();

    print("alloc(A)...\n");
    uint32_t a = alloc_granule();
    print("  A = 0x"); print_hex(a); print("\n");

    print("write through A (still live)...\n");
    *(volatile uint32_t *)a = 0xCAFEBABE;
    check("no fault on live write", mte_status_read(), 0);

    print("free(A) -- granule recolored, attacker keeps the old pointer...\n");
    free_granule(a);

    print("use-after-free: dereferencing the stale pointer...\n");
    mte_status_clear();
    uint32_t leaked = *(volatile uint32_t *)a;
    print("  read returned 0x"); print_hex(leaked); print(" (memory access itself is non-blocking)\n");

    uint32_t st = mte_status_read();
    if (st & 1) {
        print("  UAF detected: mte_status sticky set, fault_addr=0x");
        print_hex(mte_fault_addr_read());
        print("\n");
    } else {
        print("  UAF NOT detected\n");
    }
    check("UAF caught", st & 1, 1);
    check("fault addr matches the freed granule", mte_fault_addr_read(), a & ~TAG_MASK);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
