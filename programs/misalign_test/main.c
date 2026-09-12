// Coverage for the data-address-misalignment matrix (audit B4 / F8): loads and stores must
// be naturally aligned to their width, else trap load-misaligned (4) / store-misaligned (6)
// with mtval = the faulting address; byte accesses are always aligned. This exercises the
// F8 fix beyond what any single primitive test does.
#include <stdint.h>

#define UART_ADDR   (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE (*(volatile uint32_t *)0x80000100)
#define TRAP_MTVAL  (*(volatile uint32_t *)0x80000108)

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

static uint32_t ld_h(uint32_t a) { uint32_t r; __asm__ volatile("lh  %0,0(%1)":"=r"(r):"r"(a)); return r; }
static uint32_t ld_w(uint32_t a) { uint32_t r; __asm__ volatile("lw  %0,0(%1)":"=r"(r):"r"(a)); return r; }
static void     st_h(uint32_t a, uint32_t v) { __asm__ volatile("sh %0,0(%1)"::"r"(v),"r"(a):"memory"); }
static void     st_w(uint32_t a, uint32_t v) { __asm__ volatile("sw %0,0(%1)"::"r"(v),"r"(a):"memory"); }
static uint32_t ld_b(uint32_t a) { uint32_t r; __asm__ volatile("lb  %0,0(%1)":"=r"(r):"r"(a)); return r; }

static volatile uint32_t buf[4] __attribute__((aligned(8)));

int main(void) {
    print("=== Misalignment matrix (B4/F8) ===\n");
    uint32_t base = (uint32_t)(uintptr_t)&buf;

    // Controls: naturally aligned accesses do not fault.
    TRAP_MCAUSE = 0xFF; (void)ld_w(base);       check("aligned lw: no fault", TRAP_MCAUSE, 0xFF);
    TRAP_MCAUSE = 0xFF; st_w(base, 0x1234);     check("aligned sw: no fault", TRAP_MCAUSE, 0xFF);

    // lh on an odd address -> load-misaligned (4), mtval = address.
    TRAP_MCAUSE = 0; TRAP_MTVAL = 0; (void)ld_h(base + 1);
    check("lh @odd -> cause 4", TRAP_MCAUSE, 4);
    check("  mtval = addr", TRAP_MTVAL, base + 1);

    // lw not 4-aligned -> load-misaligned (4).
    TRAP_MCAUSE = 0; (void)ld_w(base + 2);      check("lw @+2 -> cause 4", TRAP_MCAUSE, 4);

    // sh on an odd address -> store-misaligned (6), mtval = address.
    TRAP_MCAUSE = 0; TRAP_MTVAL = 0; st_h(base + 1, 0xBEEF);
    check("sh @odd -> cause 6", TRAP_MCAUSE, 6);
    check("  mtval = addr", TRAP_MTVAL, base + 1);

    // sw not 4-aligned -> store-misaligned (6).
    TRAP_MCAUSE = 0; st_w(base + 1, 0xCAFE);    check("sw @+1 -> cause 6", TRAP_MCAUSE, 6);

    // Byte accesses are always aligned -> never fault, even at an odd address.
    TRAP_MCAUSE = 0; (void)ld_b(base + 1);      check("lb @odd: no fault", TRAP_MCAUSE, 0);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
