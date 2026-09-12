// GXF attack demo (PPL-style containment): once PROTECT is set, a compromised M-mode
// kernel (G=0) can't touch the guarded-only CSR set -- only genter'd code can.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)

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
static inline void write_ktrr_lock(uint32_t v) { __asm__ volatile("csrw 0x7CA, %0" :: "r"(v)); }
static inline uint32_t read_ktrr_lock(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7CA" : "=r"(v));
    return v;
}
static inline void write_ktrr_base(uint32_t v)  { __asm__ volatile("csrw 0x7C8, %0" :: "r"(v)); }
static inline void write_ktrr_limit(uint32_t v) { __asm__ volatile("csrw 0x7C9, %0" :: "r"(v)); }
static inline void write_gxf_vec(uint32_t v)  { __asm__ volatile("csrw 0x7D1, %0" :: "r"(v)); }
static inline void write_gxf_ctrl(uint32_t v) { __asm__ volatile("csrw 0x7D3, %0" :: "r"(v)); }

#define GXF_PROTECT 0x2u

static void do_genter(void) { __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0\n" ::: "memory"); }
static void do_gexit(void)  { __asm__ volatile(".insn r 0x5B, 0, 1, x0, x0, x0\n" ::: "memory"); }

static volatile uint32_t guard_key_after;
static volatile int guarded_call_count;

// gxf_vec is frozen once PROTECT is set -- not even guarded code can redirect the call
// gate after commit -- so this single entry point serves both the "boot" call (sets up
// the real key + locks KTRR) and the later "verify" call (just reads the key back),
// distinguished by a call counter.
void __attribute__((noinline)) guarded_entry(void) {
    if (guarded_call_count == 0) {
        write_pac_key0(0xC0DE1234);
        write_ktrr_base(0x0);
        write_ktrr_limit(0x1000);
        write_ktrr_lock(1);
    } else {
        guard_key_after = read_pac_key0();
    }
    guarded_call_count++;
    do_gexit();
}

int main() {
    print("=== GXF PPL-containment demo ===\n");

    print("boot: guarded code sets the real PAC key and locks KTRR...\n");
    write_gxf_vec((uint32_t)&guarded_entry);
    TRAP_MCAUSE = 0;
    do_genter();
    check("boot OK", TRAP_MCAUSE, 0);

    print("kernel opts into GXF protection...\n");
    write_gxf_ctrl(GXF_PROTECT);

    print("compromised kernel (plain M-mode): try to overwrite the PAC key...\n");
    TRAP_MCAUSE = 0;
    write_pac_key0(0xDEADBEEF); // attacker's forged key
    check("blocked (cause 2)", TRAP_MCAUSE, 2);

    print("compromised kernel: try to re-open ktrr_lock...\n");
    TRAP_MCAUSE = 0;
    write_ktrr_lock(0); // attacker trying to clear the lock so it can rewrite "read-only" text
    check("blocked (cause 2)", TRAP_MCAUSE, 2);

    print("verify: guarded code still sees the real key, untouched...\n");
    guard_key_after = 0;
    TRAP_MCAUSE = 0;
    do_genter();
    check("no trap", TRAP_MCAUSE, 0);
    check("key untouched by the attack", guard_key_after, 0xC0DE1234);

    print("verify: read_ktrr_lock from M-mode is also blocked (can't even peek)...\n");
    TRAP_MCAUSE = 0;
    (void)read_ktrr_lock();
    check("blocked (cause 2)", TRAP_MCAUSE, 2);

    print("\n");
    print_hex(pass_count);
    print(" passed, ");
    print_hex(fail_count);
    print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
