// Regression test for audit finding A2 (STG had no permission check).
//
// ARM MTE requires write access to a granule to set its tag; the pre-fix core let any code
// (U-mode included) recolor any DMEM granule via STG with no PMP check, silently defeating
// MTE/EMTE detection. The fix routes STG through PMP's write check when it would commit a
// tag write: a STG to a granule the caller cannot write now faults (store access, cause 7)
// and does not recolor. STG stays U-legal; its authority just equals a store's.
//
// This FAILED on the pre-fix RTL (STG to a read-only granule silently recolored it) and
// PASSES on the fixed RTL.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN (*(volatile uint32_t *)0x80000104)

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

// Fixed DMEM scratch granules, above the trap-handshake area (0x100) and below the stack.
#define RO_ADDR 0x80008000u   // made read-only for U-mode by PMP entry 0 (NAPOT-16)
#define RW_ADDR 0x80008100u   // writable for U-mode (DMEM RW, PMP entry 2)
#define T_SETUP 0x3u          // M-mode colors the RO granule with this
#define T_RW    0x5u          // U-mode colors the RW granule with this
#define T_BAD   0xAu          // U-mode *attempts* this on the RO granule (must be blocked)

// Set by the U-mode probe (referenced from its naked asm).
volatile uint32_t rw_ptr, ro_ptr, rw_ldg, u_ro_fault;

static inline void mte_ctrl_write(uint32_t v) { __asm__ volatile("csrw 0x7CB, %0" :: "r"(v)); }
static void     stg(uint32_t p)      { __asm__ volatile(".insn r 0x2B, 1, 0, x0, %0, x0" :: "r"(p)); }
static uint32_t ldg(uint32_t p)      { uint32_t r; __asm__ volatile(".insn r 0x2B, 2, 0, %0, %1, x0" : "=r"(r) : "r"(p)); return r; }

// U-mode probe (naked/frameless so the stack survives the drop). Colors the RW granule
// (allowed), then attempts to color the RO granule (must fault, cause 7), captures the
// cause, and exits to M-mode via the a0==1 ecall convention. The cause-7 handler saves
// t0-t2, so temporaries survive the faulting STG.
__attribute__((naked)) void umode_probe(void) {
    __asm__ volatile(
        "la   t0, rw_ptr\n"
        "lw   t1, 0(t0)\n"
        ".insn r 0x2B, 1, 0, x0, t1, x0\n"     // STG rw_ptr  -> allowed
        ".insn r 0x2B, 2, 0, t2, t1, x0\n"     // LDG rw_ptr  -> t2
        "la   t0, rw_ldg\n"
        "sw   t2, 0(t0)\n"
        "la   t0, ro_ptr\n"
        "lw   t1, 0(t0)\n"
        ".insn r 0x2B, 1, 0, x0, t1, x0\n"     // STG ro_ptr  -> must fault (cause 7), suppressed
        "li   t0, 0x80000000\n"
        "lw   t2, 0x100(t0)\n"                 // t2 = TRAP_MCAUSE (read: RO region is R-permitted)
        "la   t0, u_ro_fault\n"
        "sw   t2, 0(t0)\n"
        "li   a0, 1\n"
        "ecall\n"
    );
}

void drop_to_umode(void (*fn)(void)) {
    volatile uint32_t *ret_addr = &MMODE_RETURN;
    __asm__ volatile(
        "la t0, 1f\n"
        "sw t0, 0(%[ret])\n"
        "csrw mepc, %[fn]\n"
        "li t0, 0x1800\n"
        "csrc mstatus, t0\n"        // MPP = U
        "mret\n"
        "1:\n"
        : : [fn] "r"(fn), [ret] "r"(ret_addr) : "t0", "memory");
}

int main(void) {
    print("=== STG permission regression (A2) ===\n");

    mte_ctrl_write(0x9);                        // EN + STG_EN

    // M-mode colors the RO granule (M ignores RWX on unlocked entries, so this is allowed).
    stg(RO_ADDR | (T_SETUP << 24));
    check("setup: RO granule colored by M", (ldg(RO_ADDR) >> 24) & 0xF, T_SETUP);

    // PMP: entry0 = RO granule (NAPOT-16, R only); entry1 = IMEM (RX); entry2 = DMEM (RW).
    // First-match, so the RO granule is R-only for U while the rest of DMEM is RW.
    __asm__ volatile("csrw 0x3B0, %0" :: "r"((RO_ADDR >> 2) | 0x1u));        // pmpaddr0 NAPOT-16
    __asm__ volatile("csrw 0x3B1, %0" :: "r"(0x00001FFFu));                  // pmpaddr1 IMEM 64K
    __asm__ volatile("csrw 0x3B2, %0" :: "r"(0x20001FFFu));                  // pmpaddr2 DMEM 64K
    __asm__ volatile("csrw 0x3A0, %0" :: "r"(0x001B1D19u));                  // cfg: e0=R/NAPOT, e1=RX/NAPOT, e2=RW/NAPOT

    rw_ptr = RW_ADDR | (T_RW  << 24);
    ro_ptr = RO_ADDR | (T_BAD << 24);
    rw_ldg = 0; u_ro_fault = 0;
    TRAP_MCAUSE = 0;

    drop_to_umode(umode_probe);

    check("U STG to writable granule succeeded", (rw_ldg >> 24) & 0xF, T_RW);
    check("U STG to read-only granule faulted (cause 7)", u_ro_fault, 7);
    check("RO granule tag NOT changed by the blocked STG", (ldg(RO_ADDR) >> 24) & 0xF, T_SETUP);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
