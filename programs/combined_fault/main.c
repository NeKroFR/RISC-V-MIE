// Combined-fault test (audit T3): trip two security primitives on a single access and
// confirm the fault-priority ladder reports the *highest* one. The B2 SVA proves the
// ladder formally; this exercises it at runtime, which no per-primitive test does.
//
// Ladder (riscv_cpu.sv): store-misalign(6) > KTRR(24) > PMP store(7) > EMTE tag(25).
// Cases here pin the rungs that can co-fire on one store:
//   A  misalign + KTRR      -> 6   (misalign beats KTRR)
//   B  KTRR + EMTE mismatch  -> 24  (KTRR beats the tag check)
//   C  EMTE mismatch alone   -> 25  (control: the same tagged store DOES fault 25)
//   D  PMP store + EMTE      -> 7   (a permission denial is checked before the tag)
#include <stdint.h>

#define UART_ADDR   (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE (*(volatile uint32_t *)0x80000100)

void *memcpy(void *dest, const void *src, uint32_t n) {
    uint8_t *d = dest; const uint8_t *s = src;
    while (n--) *d++ = *s++;
    return dest;
}

void print(const char *s) { while (*s) UART_ADDR = *s++; }
void print_hex(unsigned int x) {
    const char h[] = "0123456789abcdef";
    for (int i = 7; i >= 0; i--) UART_ADDR = h[(x >> (i * 4)) & 0xf];
}

static int pass_count = 0, fail_count = 0;
void check(const char *name, uint32_t got, uint32_t expected) {
    print(name);
    if (got == expected) { print(" OK\n"); pass_count++; }
    else { print(" FAIL (got=0x"); print_hex(got); print(" exp=0x");
           print_hex(expected); print(")\n"); fail_count++; }
}

// custom-1 0x2B: STG rs1 (funct3=1) -- color the granule of `p` with p[27:24].
static inline void stg(uint32_t p) { __asm__ volatile(".insn r 0x2B, 1, 0, x0, %0, x0" :: "r"(p)); }
static inline void store_w(uint32_t p, uint32_t v) { __asm__ volatile("sw %0, 0(%1)" :: "r"(v), "r"(p) : "memory"); }
static inline void mte_ctrl(uint32_t v) { __asm__ volatile("csrw 0x7CB, %0" :: "r"(v)); }
static inline void ktrr_base(uint32_t v) { __asm__ volatile("csrw 0x7C8, %0" :: "r"(v)); }
static inline void ktrr_limit(uint32_t v){ __asm__ volatile("csrw 0x7C9, %0" :: "r"(v)); }
static inline void ktrr_lock(void)       { __asm__ volatile("csrw 0x7CA, %0" :: "r"(1u)); }
static inline void pmpcfg0(uint32_t v)   { __asm__ volatile("csrw 0x3A0, %0" :: "r"(v)); }
static inline void pmpaddr0(uint32_t v)  { __asm__ volatile("csrw 0x3B0, %0" :: "r"(v)); }

#define EN 0x1u
#define SYNC 0x2u
#define STG_EN 0x8u
#define TAG(a, t) ((a) | ((uint32_t)(t) << 24))   // put tag t in pointer bits [27:24]

// Scratch DMEM granules, clear of .data/.bss (low) and the stack (top).
#define KTRR_ADDR 0x80008000u   // inside the locked KTRR window
#define MTE_ADDR  0x80009000u   // EMTE-only control granule
#define PMP_ADDR  0x8000A000u   // covered by a locked read-only PMP entry

int main(void) {
    print("=== Combined-fault priority (T3) ===\n");

    mte_ctrl(EN | SYNC | STG_EN);   // EMTE (synchronous tag trap) on

    // C (control): EMTE mismatch alone -> 25. Prove the tagged store really faults 25 when
    // nothing higher masks it, so B's "24" is genuinely a masking, not a silent no-fault.
    stg(TAG(MTE_ADDR, 3));                  // color granule 3
    TRAP_MCAUSE = 0xFF;
    store_w(TAG(MTE_ADDR, 5), 0xC0DE);      // pointer tag 5 != 3 -> mismatch
    check("[C] EMTE mismatch alone -> 25", TRAP_MCAUSE, 25);

    // Color the KTRR granule (tag 3) BEFORE locking; STG is not a store, so KTRR/lock order
    // does not matter, but this keeps intent clear.
    stg(TAG(KTRR_ADDR, 3));

    // Lock a KTRR window over [KTRR_ADDR, KTRR_ADDR+0x40). Write-once.
    ktrr_base(KTRR_ADDR);
    ktrr_limit(KTRR_ADDR + 0x40);
    ktrr_lock();

    // A: misaligned store inside the KTRR window -> misalign(6) and KTRR(24) both fire; 6 wins.
    TRAP_MCAUSE = 0xFF;
    store_w(KTRR_ADDR + 2, 0xBEEF);         // tag 0, misaligned by 2
    check("[A] misalign + KTRR -> 6", TRAP_MCAUSE, 6);

    // B: aligned store inside the KTRR window with a mismatched tag -> KTRR(24) and EMTE(25)
    // both fire; 24 wins.
    TRAP_MCAUSE = 0xFF;
    store_w(TAG(KTRR_ADDR, 5), 0xBEEF);     // tag 5 != 3, aligned
    check("[B] KTRR + EMTE -> 24", TRAP_MCAUSE, 24);

    // D: PMP store fault + EMTE mismatch -> PMP(7) wins (permission is checked before the tag).
    // Color the granule first, then lock a read-only NAPOT-16B entry over it (locked => it
    // binds M-mode too). STG must precede the lock: a read-only entry would deny the tag write.
    stg(TAG(PMP_ADDR, 3));
    pmpaddr0((PMP_ADDR >> 2) | 0x1);        // NAPOT, 16 B region (n=4)
    pmpcfg0(0x99);                          // L=1, A=NAPOT(11), R=1, W=0, X=0
    TRAP_MCAUSE = 0xFF;
    store_w(TAG(PMP_ADDR, 5), 0xBEEF);      // tag 5 != 3 -> would be 25, but PMP denies -> 7
    check("[D] PMP store + EMTE -> 7", TRAP_MCAUSE, 7);

    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    print("=== Done ===\n");
    return fail_count;
}
