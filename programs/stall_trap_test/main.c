// Regression test for audit finding B1 (trap entry not gated by ~stall).
//
// Invariant under test: the mstatus a trap saves (MPP, MPIE) must not depend on
// whether the faulting instruction happens to raise `stall`. Two identical U-mode
// fetch-region faults are taken; the only difference is whether the aliased slot
// decodes as PAC (which stalls ~6 cycles). Both must save MPP=U(0), MPIE=1.
//
// This asserts the FIXED behavior: on the pre-fix RTL (da4b013) the PAC case saves
// MPP=M(3), MPIE=0 (trap entry re-fires each stalled cycle) and the last two checks
// FAIL; once trap entry is qualified by ~stall, all four pass.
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

// Captured by the trap handler: mstatus as seen at handler entry.
volatile uint32_t cap_mstatus;

// IMEM slots fetched via a DMEM alias (0x8000_0000 | addr) to force a fetch-region
// fault; one decodes as PAC (stalls), one does not.
extern void pac_target_insn(void);
extern void nop_target_insn(void);

static uint32_t alias_of(void (*f)(void)) { return 0x80000000u | (uint32_t)f; }

// naked: jump to the alias in a0, no frame, so the stack survives the fault.
__attribute__((naked)) void umode_jump(void) { __asm__ volatile("jr a0\n"); }

// Enter `fn` in U-mode with a0=arg and MIE=1 (MPIE=1), so a correct trap saves MPIE=1.
static void drop_to_umode(void (*fn)(void), uint32_t arg) {
    volatile uint32_t *ret = &MMODE_RETURN;
    __asm__ volatile(
        "la   t0, 1f\n"
        "sw   t0, 0(%[ret])\n"
        "csrw mepc, %[fn]\n"
        "mv   a0, %[arg]\n"
        "li   t0, 0x1800\n"
        "csrc mstatus, t0\n"        // MPP = U
        "li   t0, 0x80\n"
        "csrs mstatus, t0\n"        // MPIE = 1  -> U-mode runs with MIE=1
        "mret\n"
        "1:\n"
        : : [fn] "r"(fn), [ret] "r"(ret), [arg] "r"(arg) : "t0", "a0", "memory");
}

static void probe(void (*target)(void), uint32_t *mpp, uint32_t *mpie) {
    cap_mstatus = 0xFFFFFFFF;
    drop_to_umode(umode_jump, alias_of(target));
    *mpp  = (cap_mstatus >> 11) & 3;
    *mpie = (cap_mstatus >> 7)  & 1;
}

int main(void) {
    print("=== Stall/trap-atomicity regression (B1) ===\n");

    uint32_t c_mpp, c_mpie, p_mpp, p_mpie;
    probe(nop_target_insn, &c_mpp, &c_mpie);   // control: no stall
    probe(pac_target_insn, &p_mpp, &p_mpie);   // PAC: multi-cycle stall

    print("  non-PAC MPP="); print_hex(c_mpp); print(" MPIE="); print_hex(c_mpie); print("\n");
    print("  PAC     MPP="); print_hex(p_mpp); print(" MPIE="); print_hex(p_mpie); print("\n");

    // Baseline (passes on both pre- and post-fix): the non-stalling fault is correct.
    check("non-PAC fault saves MPP=U", c_mpp, 0);
    check("non-PAC fault saves MPIE=1", c_mpie, 1);
    // The property B1 breaks: the PAC-stalled fault must save the SAME correct state.
    check("PAC fault saves MPP=U (not corrupted to M)", p_mpp, 0);
    check("PAC fault saves MPIE=1 (not cleared)", p_mpie, 1);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
