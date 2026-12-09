#include <stdint.h>

#define UART_ADDR     (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE   (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN  (*(volatile uint32_t *)0x80000104)
#define TRAP_MTVAL    (*(volatile uint32_t *)0x80000108)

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

static inline void write_pac_key0(uint32_t v) { __asm__ volatile("csrw 0x7C0, %0" :: "r"(v)); }
static inline uint32_t read_pac_key0(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7C0" : "=r"(v));
    return v;
}
static inline void write_gxf_vec(uint32_t v) { __asm__ volatile("csrw 0x7D1, %0" :: "r"(v)); }
static inline void write_gxf_tvec(uint32_t v) { __asm__ volatile("csrw 0x7D4, %0" :: "r"(v)); }
static inline void write_gxf_ctrl(uint32_t v) { __asm__ volatile("csrw 0x7D3, %0" :: "r"(v)); }
static inline uint32_t read_gxf_ctrl(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7D3" : "=r"(v));
    return v;
}

#define GXF_PROTECT 0x2u

// genter transfers to guarded code that returns (via gexit) without banking GPRs, so from
// the caller's view it is a call that clobbers all caller-saved registers -- declare them,
// or the compiler will wrongly assume a temporary survives across the guarded excursion.
static void do_genter(void) {
    __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0\n"
        ::: "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
            "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
}
static void do_gexit(void) {
    __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0\n" ::: "memory");
}

static volatile uint32_t guarded_ran;
static volatile uint32_t guarded_key_readback;
static volatile uint32_t guarded_resumed;
static volatile uint32_t decoy_ran;
static volatile uint32_t g_cause;    // gxf_cause captured by the guarded trap handler
static volatile uint32_t g_handled;  // guarded trap handler ran

// Phase 6 guarded trap handler (entered at gxf_tvec, G=1, GT=1). Records the guarded
// cause, skips the faulting instruction (gxf_epc += 4), and gret-resumes the stub.
// naked: no frame, so the stack survives the guarded-exception/gret round trip.
__attribute__((naked)) void guarded_handler(void) {
    __asm__ volatile(
        "addi sp, sp, -8\n"                  // preserve the temporaries we clobber, like any handler
        "sw   t0, 0(sp)\n"
        "sw   t1, 4(sp)\n"
        "csrr t0, 0x7D6\n"                   // gxf_cause
        "la   t1, g_cause\n"
        "sw   t0, 0(t1)\n"
        "csrr t0, 0x7D5\n"                   // gxf_epc
        "addi t0, t0, 4\n"                   // skip the faulting (illegal) instruction
        "csrw 0x7D5, t0\n"
        "li   t0, 1\n"
        "la   t1, g_handled\n"
        "sw   t0, 0(t1)\n"
        "lw   t0, 0(sp)\n"
        "lw   t1, 4(sp)\n"
        "addi sp, sp, 8\n"
        ".insn r 0x5B, 0, 2, x0, x0, x0\n"   // gret -> resume guarded code at gxf_epc
    );
}

// Entered directly via genter (PC <- gxf_vec) -- not a normal call, so it "returns" via
// gexit, not `ret`. Runs at the same privilege (M) with G=1: guarded-only CSRs open up.
void __attribute__((noinline)) guarded_stub(void) {
    guarded_ran = 1;
    write_pac_key0(0xABCD1234);
    guarded_key_readback = read_pac_key0();
    do_gexit();
}

// Deliberately traps (illegal instruction) mid-guarded-context. Under Phase 6 this is a
// GUARDED exception -> vectors to gxf_tvec (guarded_handler), which skips it and gret's
// back here. The untrusted kernel never sees the fault (closes A1).
void __attribute__((noinline)) guarded_fault_stub(void) {
    guarded_ran = 1;
    __asm__ volatile(".word 0xFFFFFFFF\n"); // illegal: guarded exception, handler skips it
    guarded_resumed = 1;
    do_gexit();
}

// A decoy the kernel tries to install as the guarded entry after PROTECT; it must never run,
// because gxf_vec is frozen once PROTECT is set.
void __attribute__((noinline)) decoy_stub(void) {
    decoy_ran = 1;
    do_gexit();
}

void __attribute__((noinline)) umode_genter_attempt(void) {
    __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0\n" ::: "memory");
    __asm__ volatile("li a0, 1; ecall");
}

void drop_to_umode(void (*fn)(void)) {
    volatile uint32_t *ret_addr = &MMODE_RETURN;
    __asm__ volatile(
        "la t0, 1f\n"
        "sw t0, 0(%[ret])\n"
        "csrw mepc, %[fn]\n"
        "li t0, 0x1800\n"
        "csrc mstatus, t0\n"
        "mret\n"
        "1:\n"
        :
        : [fn] "r"(fn), [ret] "r"(ret_addr)
        : "t0", "memory"
    );
}

int main() {
    print("=== GXF Test ===\n");

    // Phase 6: install the guarded trap vector once (before PROTECT freezes it).
    write_gxf_tvec((uint32_t)&guarded_handler);

    print("[6] before PROTECT: PAC key writable from plain M-mode... ");
    TRAP_MCAUSE = 0;
    write_pac_key0(0x11111111);
    check("no trap", TRAP_MCAUSE, 0);
    check("readback", read_pac_key0(), 0x11111111);

    print("[1] genter runs guarded stub (PAC key write+read), gexit returns... ");
    write_gxf_vec((uint32_t)&guarded_stub);
    guarded_ran = 0;
    guarded_key_readback = 0;
    TRAP_MCAUSE = 0;
    do_genter();
    check("guarded code ran", guarded_ran, 1);
    check("guarded write+readback", guarded_key_readback, 0xABCD1234);
    check("gxf_ctrl.G cleared after gexit", read_gxf_ctrl() & 1, 0);

    print("[4] gexit with G=0 -> cause 2... ");
    TRAP_MCAUSE = 0;
    do_gexit();
    check("mcause=2", TRAP_MCAUSE, 2);

    print("[5] guarded stub faults; guarded handler skips + gret resumes it... ");
    write_gxf_vec((uint32_t)&guarded_fault_stub);
    guarded_ran = 0;
    guarded_resumed = 0;
    g_cause = 0;
    g_handled = 0;
    TRAP_MCAUSE = 0;
    do_genter();
    check("guarded handler ran (kernel untouched)", g_handled, 1);
    check("guarded cause = illegal(2)", g_cause, 2);
    check("kernel mcause untouched", TRAP_MCAUSE, 0);
    check("guarded code resumed after gret", guarded_resumed, 1);
    check("back in plain M-mode (G=0)", read_gxf_ctrl() & 1, 0);

    print("[3] genter from U-mode -> cause 2... ");
    write_gxf_vec((uint32_t)&guarded_stub);
    TRAP_MCAUSE = 0;
    drop_to_umode(umode_genter_attempt);
    check("mcause=2", TRAP_MCAUSE, 2);

    print("[2] PROTECT, then plain M-mode write to PAC key -> cause 2... ");
    write_gxf_ctrl(GXF_PROTECT);
    TRAP_MCAUSE = 0;
    write_pac_key0(0x99999999);
    check("mcause=2", TRAP_MCAUSE, 2);

    print("[2b] guarded code can still reach it after PROTECT... ");
    write_gxf_vec((uint32_t)&guarded_stub);
    guarded_ran = 0;
    guarded_key_readback = 0;
    TRAP_MCAUSE = 0;
    do_genter();
    check("no trap", TRAP_MCAUSE, 0);
    check("guarded write+readback", guarded_key_readback, 0xABCD1234);

    // [7] A1: PROTECT seals code. This program never locks KTRR, so the only thing stopping
    // a compromised kernel from rewriting the guarded stub (which genter jumps to) is the
    // PROTECT code-seal: any store to IMEM must now fault (cause 24) and leave the stub intact.
    print("[7] PROTECT seals code: M-mode overwrite of the guarded stub -> cause 24... ");
    volatile uint32_t *stub_word = (volatile uint32_t *)&guarded_stub;
    uint32_t stub_before = *stub_word;                 // load from IMEM (reads are unaffected)
    TRAP_MCAUSE = 0;
    *stub_word = 0x00000013;                            // attacker: neuter the stub -> must fault
    check("mcause=24 (code sealed)", TRAP_MCAUSE, 24);
    check("stub instruction unchanged", *stub_word, stub_before);
    guarded_key_readback = 0;
    TRAP_MCAUSE = 0;
    do_genter();
    check("stub still runs unmodified", guarded_key_readback, 0xABCD1234);

    // [8] gxf_vec is frozen after PROTECT: a decoy the kernel installs must never run.
    print("[8] gxf_vec frozen after PROTECT (decoy entry ignored)... ");
    write_gxf_vec((uint32_t)&decoy_stub);              // ignored: vector frozen
    decoy_ran = 0;
    guarded_key_readback = 0;
    TRAP_MCAUSE = 0;
    do_genter();
    check("decoy did NOT run", decoy_ran, 0);
    check("original stub ran", guarded_key_readback, 0xABCD1234);

    // [9] gret outside a guarded-trap context (GT=0) is illegal.
    print("[9] gret with GT=0 -> cause 2... ");
    TRAP_MCAUSE = 0;
    __asm__ volatile(".insn r 0x5B, 0, 2, x0, x0, x0\n" ::: "memory");
    check("mcause=2", TRAP_MCAUSE, 2);

    // [10] gxf_ret (genter's saved return PC + priv) is guarded-only after PROTECT: a plain
    // M-mode read is illegal and leaks nothing (rd keeps its old value).
    print("[10] plain M-mode read of gxf_ret after PROTECT -> cause 2... ");
    uint32_t leak = 0x5EED5EEDu;
    TRAP_MCAUSE = 0;
    __asm__ volatile("csrr %0, 0x7D2" : "+r"(leak) :: "memory");
    check("mcause=2", TRAP_MCAUSE, 2);
    check("rd not written", leak, 0x5EED5EEDu);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
