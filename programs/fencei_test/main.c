// fencei_test: Zifencei. Code patched through a store becomes visible to instruction fetch
// after FENCE.I. A routine in IMEM is rewritten (li a0, 1 -> li a0, 42), FENCE.I, and called;
// then restored the same way. (On this core every store to IMEM is visible to the very next
// fetch, so FENCE.I is a no-op; the test pins the architectural contract, not the mechanism.)
#include <stdint.h>

#define UART_ADDR (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
#define NO_TRAP     0xFFFFFFFFu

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

// The routine to patch: its first instruction is `li a0, 1` (addi a0, x0, 1).
__attribute__((naked, noinline, aligned(4))) int slot(void) {
    __asm__ volatile("li a0, 1\nret\n");
}

#define LI_A0_1  0x00100513u   // addi a0, x0, 1
#define LI_A0_42 0x02A00513u   // addi a0, x0, 42

static void fence_i(void) { __asm__ volatile(".insn i 0x0F, 1, x0, x0, 0" ::: "memory"); }

int main(void) {
    print("== fencei_test ==\n");
    volatile uint32_t *code = (volatile uint32_t *)(uintptr_t)&slot;   // IMEM, 0x0000xxxx

    check("slot starts as li a0, 1", *code, LI_A0_1);
    check("slot() before the patch", (uint32_t)slot(), 1);

    *code = LI_A0_42;
    TRAP_MCAUSE = NO_TRAP;
    fence_i();
    check("fence.i doesn't trap", TRAP_MCAUSE, NO_TRAP);
    check("patched word reads back", *code, LI_A0_42);
    check("slot() runs the patched code", (uint32_t)slot(), 42);

    *code = LI_A0_1;
    fence_i();
    check("slot() runs the restored code", (uint32_t)slot(), 1);

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
