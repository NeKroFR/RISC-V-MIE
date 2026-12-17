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

void check_ne(const char *name, uint32_t a, uint32_t b) {
    print(name);
    if (a != b) {
        print(" OK\n");
        pass_count++;
    } else {
        print(" FAIL (both=0x");
        print_hex(a);
        print(")\n");
        fail_count++;
    }
}

// custom-1 0x2B: IRG rd,rs1 (funct3=0) / STG rs1 (funct3=1) / LDG rd,rs1 (funct3=2).
// rs2 must be x0 -- riscv_cpu feeds the ALU's rd1+rd2 result into mte_unit as the pointer.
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

static uint32_t do_ldg(uint32_t ptr) {
    uint32_t result;
    __asm__ volatile(
        "mv a1, %1\n"
        ".insn r 0x2B, 2, 0, a0, a1, x0\n"
        "mv %0, a0\n"
        : "=r"(result)
        : "r"(ptr)
        : "a0", "a1"
    );
    return result;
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

static uint32_t buf[8] __attribute__((aligned(16)));

int main() {
    print("=== MTE Test ===\n");

    mte_ctrl_write(0x9); // EN + STG_EN, async (SYNC=0)
    mte_status_clear();

    uint32_t base = (uint32_t)&buf[0];

    print("[1] IRG nonzero tag, addr preserved... ");
    uint32_t tagged1 = do_irg(base);
    check_ne("nonzero tag", (tagged1 >> 24) & 0xF, 0);
    check("addr bits preserved", tagged1 & ~TAG_MASK, base & ~TAG_MASK);

    print("[2] IRG advances on repeat call... ");
    uint32_t tagged2 = do_irg(base);
    check_ne("differs", tagged2, tagged1);

    print("[3] STG/LDG round-trip... ");
    do_stg(tagged1);
    uint32_t ldg_result = do_ldg(base);
    check("tag round-trips", (ldg_result >> 24) & 0xF, (tagged1 >> 24) & 0xF);

    print("[4] matched load/store -> no fault... ");
    mte_status_clear();
    *(volatile uint32_t *)tagged1 = 0x11111111;
    (void)*(volatile uint32_t *)tagged1;
    check("status clean", mte_status_read(), 0);

    uint32_t good_tag = (tagged1 >> 24) & 0xF;
    uint32_t bad_tag = (good_tag == 1) ? 2 : 1;
    uint32_t bad_ptr = (base & ~TAG_MASK) | (bad_tag << 24);

    print("[5] mismatched load -> sticky + fault addr... ");
    mte_status_clear();
    (void)*(volatile uint32_t *)bad_ptr;
    uint32_t st = mte_status_read();
    check("sticky set", st & 1, 1);
    check("fault addr recorded", mte_fault_addr_read(), base);
    check("not was-store", (st >> 1) & 1, 0);

    print("[6] mismatched store -> was-store bit... ");
    mte_status_clear();
    *(volatile uint32_t *)bad_ptr = 0x22222222;
    st = mte_status_read();
    check("was-store set", (st >> 1) & 1, 1);

    print("[7] tag-0 pointer is wildcard... ");
    mte_status_clear();
    (void)*(volatile uint32_t *)base; // plain DMEM pointer, bits[27:24]==0
    check("no flag", mte_status_read(), 0);

    print("[8] EN=0 disables checking... ");
    mte_ctrl_write(0x0);
    mte_status_clear();
    (void)*(volatile uint32_t *)bad_ptr;
    check("no flag while disabled", mte_status_read(), 0);

    print("[9] one mte_seed write seeds IRG with the value written\n");
    __asm__ volatile("csrw 0x7CC, %0" :: "r"(6));
    check("seed 6: first tag", (do_irg(base) >> 24) & 0xF, 6);
    __asm__ volatile("csrw 0x7CC, %0" :: "r"(0x12345679));
    check("seed ..9: first tag", (do_irg(base) >> 24) & 0xF, 9);
    __asm__ volatile("csrw 0x7CC, zero");          // would lock the LFSR up: all ones instead
    check("seed 0: first tag", (do_irg(base) >> 24) & 0xF, 0xE);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
