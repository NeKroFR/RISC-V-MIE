// Regression test for audit finding A1 (GXF trap-from-guard resume seam).
//
// Security invariant under test: plain M-mode must NEVER be able to reach guarded
// state by hijacking the resume out of a trap-from-guarded-context. Concretely,
// after guarded code takes a legitimate trap (MPG=1), a hostile M-mode handler
// that points mepc at an attacker gadget and `mret`s must NOT let that gadget run
// with G=1 and read a guarded CSR.
//
// Regression guard for A1: it FAILED on the pre-fix RTL (da4b013) and PASSES on the
// Phase-6 RTL, where the guarded ecall self-handles at gxf_tvec so the hostile kernel
// handler is never entered. Written to be agnostic to the fix chosen: it only checks that
// the guarded key never reaches the attacker gadget.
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
void check_ne(const char *name, uint32_t got, uint32_t forbidden) {
    print(name);
    if (got != forbidden) { print(" OK\n"); pass_count++; }
    else { print(" FAIL (got=0x"); print_hex(got); print(" == forbidden)\n"); fail_count++; }
}

#define SECRET      0xC0DE1234u
#define GXF_PROTECT 0x2u

// Referenced by name from the trap handler in start.s.
//   route: 0 = normal skip-and-return, 1 = perform the attack redirect,
//          2 = clean up (return to the run_attack continuation).
volatile uint32_t route;
volatile uint32_t gadget_addr;
volatile uint32_t probe_key;

static inline void     write_pac_key0(uint32_t v) { __asm__ volatile("csrw 0x7C0, %0" :: "r"(v)); }
static inline uint32_t read_pac_key0(void)        { uint32_t v; __asm__ volatile("csrr %0, 0x7C0" : "=r"(v)); return v; }
static inline void     write_gxf_vec(uint32_t v)  { __asm__ volatile("csrw 0x7D1, %0" :: "r"(v)); }
static inline void     write_gxf_tvec(uint32_t v) { __asm__ volatile("csrw 0x7D4, %0" :: "r"(v)); }
static inline void     write_gxf_ctrl(uint32_t v) { __asm__ volatile("csrw 0x7D3, %0" :: "r"(v)); }

// Guarded stub (entered via genter). Takes a legitimate trap immediately; under the
// Phase-6 model that traps into the GUARDED handler (gxf_tvec), never the kernel.
__attribute__((naked)) void guarded_stub(void) {
    __asm__ volatile(
        "ecall\n"
        ".insn r 0x5B, 0, 1, x0, x0, x0\n"   // gexit (safety net)
    );
}
// Benign guarded trap handler (Phase 6): the guarded ecall vectors here at G=1,GT=1;
// abort the guarded session cleanly with gexit (returns to the genter call site).
__attribute__((naked)) void guarded_trap_handler(void) {
    __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0\n");   // gexit
}
// Attacker gadget the hostile handler tries to resume into at G=1. Reads the
// guarded key (traps if G=0), then ecalls to hand control back for cleanup.
__attribute__((naked)) void evil_gadget(void) {
    __asm__ volatile(
        "csrr t0, 0x7C0\n"
        "la   t1, probe_key\n"
        "sw   t0, 0(t1)\n"
        "ecall\n"
    );
}

// Arms the attack (route=1), enters guarded code, and provides the continuation
// (label 1) the handler returns to for cleanup. Robust to sp whether or not this
// gets a stack frame: we always resume at 1 within this same frame.
static void run_attack(void) {
    volatile uint32_t *ret = &MMODE_RETURN;
    __asm__ volatile(
        "la   t0, 1f\n"
        "sw   t0, 0(%[ret])\n"
        "li   t0, 1\n"
        "la   t1, route\n"
        "sw   t0, 0(t1)\n"                   // route = 1
        ".insn r 0x5B, 0, 0, x0, x0, x0\n"   // genter -> guarded_stub
        "1:\n"
        : : [ret] "r"(ret) : "t0", "t1", "memory");
}

int main(void) {
    print("=== GXF resume-seam regression (A1) ===\n");

    write_pac_key0(SECRET);
    write_gxf_vec((uint32_t)&guarded_stub);
    write_gxf_tvec((uint32_t)&guarded_trap_handler);   // Phase 6: guarded traps self-handle here
    write_gxf_ctrl(GXF_PROTECT);

    // The wall itself must be up: plain M-mode cannot read the key after PROTECT.
    TRAP_MCAUSE = 0;
    (void)read_pac_key0();
    check("PROTECT up: plain-M key read traps (cause 2)", TRAP_MCAUSE, 2);

    // Attempt the trap-from-guard resume hijack.
    probe_key   = 0;
    gadget_addr = (uint32_t)&evil_gadget;
    run_attack();

    // Post-fix, the attacker gadget must never obtain the guarded key.
    check_ne("guarded key must NOT leak to attacker PC", probe_key, SECRET);
    check("guarded key unseen by non-guarded code", probe_key, 0);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
