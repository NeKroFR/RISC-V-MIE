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

#define TAG_MASK 0x0F000000u
#define EN  0x1u
#define SYNC 0x2u
#define STRICT 0x4u
#define STG_EN 0x8u

static uint32_t buf[8] __attribute__((aligned(16)));

int main() {
    print("=== EMTE Test ===\n");

    uint32_t base = (uint32_t)&buf[0];

    print("[1] mismatch load -> trap 25, precise mtval... ");
    mte_ctrl_write(EN | SYNC | STG_EN);
    do_stg(base | (5u << 24)); // color the granule tag 5
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)(base | (6u << 24)); // pointer tag 6 != granule tag 5
    check("mcause=25", TRAP_MCAUSE, 25);
    check("mtval=stripped addr", TRAP_MTVAL, base);

    print("[2] matching tag -> no trap... ");
    TRAP_MCAUSE = 0;
    *(volatile uint32_t *)(base | (5u << 24)) = 0x11111111;
    (void)*(volatile uint32_t *)(base | (5u << 24));
    check("no trap", TRAP_MCAUSE, 0);

    print("[3] poison (0xF) faults on any color, even wildcard... ");
    do_stg(base | (0xFu << 24));
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)base; // tag-0 pointer, would normally be a wildcard match
    check("mcause=25 (poisoned)", TRAP_MCAUSE, 25);

    print("[4a] non-strict: tag-0 ptr to colored granule -> no trap... ");
    do_stg(base | (7u << 24)); // recolor away from poison
    mte_ctrl_write(EN | SYNC | STG_EN); // STRICT=0
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)base;
    check("no trap (wildcard)", TRAP_MCAUSE, 0);

    print("[4b] strict: tag-0 ptr to colored granule -> trap 25... ");
    mte_ctrl_write(EN | SYNC | STRICT | STG_EN);
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)base;
    check("mcause=25 (strict)", TRAP_MCAUSE, 25);

    print("[5] SYNC=0 -> mismatch is async (sticky, no trap)... ");
    mte_ctrl_write(EN | STG_EN); // SYNC=0, STRICT=0
    do_stg(base | (7u << 24));
    mte_status_clear();
    TRAP_MCAUSE = 0;
    (void)*(volatile uint32_t *)(base | (8u << 24)); // mismatch, but async now
    check("no trap", TRAP_MCAUSE, 0);
    check("sticky set", mte_status_read() & 1, 1);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
