// With MTE on, the tag is stripped only from addresses whose base register is in the upper
// half (DMEM, 0x8000_0000 and up). The CLINT at 0x0200_xxxx (bit 25 set) must stay
// reachable: before, its accesses lost bit 25 and landed on IMEM 0x0000_xxxx (a store there
// overwrote code). And a low address with tag bits set must not alias IMEM any more.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)

#define CLINT_MSIP   (*(volatile uint32_t *)0x02000000)
#define MTIMECMP_LO  (*(volatile uint32_t *)0x02004000)
#define MTIMECMP_HI  (*(volatile uint32_t *)0x02004004)
#define MTIME_LO     (*(volatile uint32_t *)0x0200BFF8)

// IMEM words the CLINT registers alias once bit 25 is stripped (unused by the program).
#define IMEM_CMP     (*(volatile uint32_t *)0x00004000)
#define IMEM_CMP_HI  (*(volatile uint32_t *)0x00004004)
#define IMEM_TIME    (*(volatile uint32_t *)0x0000BFF8)
// 0x0000_4000 with tag 0xF in bits 27:24: a low-half address, decoded as is (unmapped).
#define TAGGED_LOW   (*(volatile uint32_t *)0x0F004000)

#define NO_TRAP 0xFFFFFFFFu
#define IRQ_MTI 0x80000007u
#define MARK_A  0xA5A5A5A5u
#define MARK_B  0x5A5A5A5Au
#define MARK_C  0xC3C3C3C3u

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
static inline uint32_t mte_ctrl_read(void) { uint32_t v; __asm__ volatile("csrr %0, 0x7CB" : "=r"(v)); return v; }
static inline uint32_t mip_read(void) { uint32_t v; __asm__ volatile("csrr %0, mip" : "=r"(v)); return v; }

static uint32_t do_irg(uint32_t ptr) {
    uint32_t r;
    __asm__ volatile("mv a1, %1\n.insn r 0x2B, 0, 0, a0, a1, x0\nmv %0, a0\n"
                     : "=r"(r) : "r"(ptr) : "a0", "a1");
    return r;
}
static void do_stg(uint32_t ptr) {
    __asm__ volatile("mv a1, %0\n.insn r 0x2B, 1, 0, x0, a1, x0\n" :: "r"(ptr) : "a1");
}

static volatile uint32_t buf[8] __attribute__((aligned(16)));

int main(void) {
    print("=== MTE on: the CLINT stays reachable, low addresses don't alias ===\n");

    // Markers in the IMEM words the CLINT would alias, written with MTE off.
    IMEM_CMP = MARK_A; IMEM_CMP_HI = MARK_C; IMEM_TIME = MARK_B;
    MTIMECMP_HI = 0xFFFFFFFFu; MTIMECMP_LO = 0xFFFFFFFFu;

    mte_ctrl_write(0x9);   // EN | STG_EN, async
    check("MTE on", mte_ctrl_read() & 0x9, 0x9);

    // mtime: the CLINT's counter, not the IMEM marker, and it advances.
    uint32_t t0 = MTIME_LO;
    for (volatile int i = 0; i < 10; i++) ;
    uint32_t t1 = MTIME_LO;
    check("mtime read is not the IMEM word", t0 != MARK_B, 1);
    check("mtime advances", (t1 - t0) > 0 && (t1 - t0) < 10000, 1);

    // mtimecmp: written and read back through the CLINT; the IMEM words are untouched.
    MTIMECMP_LO = 0x12345678u;
    check("mtimecmp reads back", MTIMECMP_LO, 0x12345678u);
    check("IMEM 0x4000 untouched by the mtimecmp store", IMEM_CMP, MARK_A);
    MTIMECMP_LO = 0xFFFFFFFFu;

    // msip: raises mip.MSIP (no interrupt: mie is 0).
    CLINT_MSIP = 1;
    check("msip raises mip.MSIP", (mip_read() >> 3) & 1, 1);
    CLINT_MSIP = 0;
    check("msip clears mip.MSIP", (mip_read() >> 3) & 1, 0);

    // A timer interrupt, armed and silenced (in the handler) through the CLINT, MTE on.
    TRAP_MCAUSE = NO_TRAP;
    uint32_t now = MTIME_LO;
    MTIMECMP_HI = 0; MTIMECMP_LO = now + 200;
    __asm__ volatile("csrs mie, %0" :: "r"(1u << 7));       // MTIE
    __asm__ volatile("csrsi mstatus, 8");                    // MIE
    for (volatile int i = 0; i < 2000 && TRAP_MCAUSE == NO_TRAP; i++) ;
    __asm__ volatile("csrci mstatus, 8");
    __asm__ volatile("csrc mie, %0" :: "r"(1u << 7));
    check("timer interrupt taken", TRAP_MCAUSE, IRQ_MTI);
    check("handler silenced the timer (mtimecmp hi)", MTIMECMP_HI, 0xFFFFFFFFu);
    check("IMEM 0x4004 untouched by the handler's store", IMEM_CMP_HI, MARK_C);

    // A low-half address with tag bits set is decoded as is: unmapped, not IMEM 0x4000.
    TAGGED_LOW = 0xDEADBEEFu;
    check("store to 0x0F00_4000 doesn't reach IMEM 0x4000", IMEM_CMP, MARK_A);
    check("load from 0x0F00_4000 isn't IMEM 0x4000", TAGGED_LOW != MARK_A, 1);

    // DMEM pointers are still stripped: a coloured pointer reaches the untagged word.
    uint32_t base = (uint32_t)&buf[0];
    uint32_t p = do_irg(base);
    do_stg(p);
    *(volatile uint32_t *)p = 0x1111u;
    check("tagged DMEM pointer is stripped", buf[0], 0x1111u);
    check("tagged DMEM load", *(volatile uint32_t *)p, 0x1111u);
    uint32_t st; __asm__ volatile("csrr %0, 0x7CD" : "=r"(st));
    check("no async tag fault", st & 1, 0);

    mte_ctrl_write(0);
    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
