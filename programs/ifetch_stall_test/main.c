// A fetch-faulted instruction never existed, so it must trap in the same time whatever its
// bits decode as. Otherwise the trap's latency tells what a word the fetch was denied is
// (MUL, DIV, PAC, other), an M-mode word that decodes as WFI hangs the core with no
// interrupt enabled, and a PAC/MUL run started by the denied word is left behind for the
// next real PAC/MUL. The words are fetched in M-mode through their DMEM alias, a fetch
// region fault (cause 1).
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define H_PAC        (*(volatile uint32_t *)0x80000110)   // the handler's PACIA(0x80001234, 0x42)
#define H_MUL        (*(volatile uint32_t *)0x80000114)   // the handler's MUL(0x80001234, 0x42)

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

extern uint32_t measure(uint32_t alias);
extern void t_nop(void), t_mul(void), t_div(void), t_pac(void), t_wfi(void), t_irg(void);

static uint32_t alias_of(void (*f)(void)) { return 0x80000000u | (uint32_t)f; }

static uint32_t do_pacia(uint32_t p, uint32_t m);
static uint32_t pac_ref, mul_ref, unit_bad;

// One fetch-faulted probe. The handler's MUL and PACIA must get their own results: a run
// the denied word started would still be in flight when they issue.
static uint32_t probe(void (*f)(void), uint32_t *cause) {
    TRAP_MCAUSE = 0xFFFFFFFF;
    H_PAC = 0; H_MUL = 0;
    uint32_t d = measure(alias_of(f));
    *cause = TRAP_MCAUSE;
    if (H_PAC != pac_ref) unit_bad |= 1;
    if (H_MUL != mul_ref) unit_bad |= 2;
    return d;
}

static uint32_t do_pacia(uint32_t p, uint32_t m) {
    register uint32_t a0 __asm__("a0") = p;
    register uint32_t a1 __asm__("a1") = m;
    __asm__ volatile(".insn r 0x0B, 0, 0, a0, a0, a1\n" : "+r"(a0) : "r"(a1));
    return a0;
}
static uint32_t do_mul(uint32_t a, uint32_t b) {
    uint32_t r;
    __asm__ volatile("mul %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));
    return r;
}
static uint32_t do_divu(uint32_t a, uint32_t b) {
    uint32_t r;
    __asm__ volatile("divu %0, %1, %2" : "=r"(r) : "r"(a), "r"(b));
    return r;
}

int main(void) {
    print("=== Fetch-faulted stall-class words: constant trap latency ===\n");

    uint32_t pac_before = do_pacia(0x80001234u, 0x42);
    pac_ref = pac_before;
    mul_ref = 0x80001234u * 0x42u;

    uint32_t c_nop, c_mul, c_div, c_pac, c_wfi;
    uint32_t d_nop = probe(t_nop, &c_nop);
    uint32_t d_mul = probe(t_mul, &c_mul);
    uint32_t d_div = probe(t_div, &c_div);
    uint32_t d_pac = probe(t_pac, &c_pac);
    uint32_t d_wfi = probe(t_wfi, &c_wfi);   // pre-fix: hangs here (no interrupt enabled)

    print("  cycles nop="); print_hex(d_nop); print(" mul="); print_hex(d_mul);
    print(" div="); print_hex(d_div); print(" pac="); print_hex(d_pac);
    print(" wfi="); print_hex(d_wfi); print("\n");

    check("nop word: fetch fault", c_nop, 1);
    check("mul word: fetch fault", c_mul, 1);
    check("div word: fetch fault", c_div, 1);
    check("pac word: fetch fault", c_pac, 1);
    check("wfi word: fetch fault, no hang", c_wfi, 1);
    check("mul word traps as fast as a nop", d_mul, d_nop);
    check("div word traps as fast as a nop", d_div, d_nop);
    check("pac word traps as fast as a nop", d_pac, d_nop);
    check("wfi word traps as fast as a nop", d_wfi, d_nop);

    check("handler MUL/PACIA right after each faulted word: own results", unit_bad, 0);

    // No unit run is left behind by a denied word: the next real ops get their own results.
    check("PACIA after the probes: same signature", do_pacia(0x80001234u, 0x42), pac_before);
    check("MUL after the probes", do_mul(12345, 6789), 83810205u);
    check("DIVU after the probes", do_divu(1000000, 7), 142857u);
    // And more faulted PAC/MUL/DIV probes, each followed by real ops in main.
    probe(t_pac, &c_pac);
    check("PACIA right after a faulted PAC word", do_pacia(0x80001234u, 0x42), pac_before);
    probe(t_mul, &c_mul);
    check("MUL right after a faulted MUL word", do_mul(0xFFFFFFFFu, 3), 0xFFFFFFFDu);
    probe(t_div, &c_div);
    check("DIVU right after a faulted DIV word", do_divu(0xFFFFFFFFu, 16), 0x0FFFFFFFu);

#if CFG_MTE
    // A denied IRG word must not step the tag generator, or the next tag tells what it was.
    uint32_t c_irg, tag_nop, tag_irg;
    __asm__ volatile("csrw 0x7CC, %0" :: "r"(1));
    probe(t_nop, &c_nop);
    __asm__ volatile(".insn r 0x2B, 0, 0, %0, x0, x0" : "=r"(tag_nop));
    __asm__ volatile("csrw 0x7CC, %0" :: "r"(1));
    uint32_t d_irg = probe(t_irg, &c_irg);
    __asm__ volatile(".insn r 0x2B, 0, 0, %0, x0, x0" : "=r"(tag_irg));
    check("irg word: fetch fault", c_irg, 1);
    check("irg word traps as fast as a nop", d_irg, d_nop);
    check("next tag: same as after a faulted nop", tag_irg, tag_nop);
#endif

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
