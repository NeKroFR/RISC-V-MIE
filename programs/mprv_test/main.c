// mprv_test: mstatus.MPRV. With MPRV = 1, M-mode loads and stores are checked at MPP's
// privilege (fetches never are); MRET clears MPRV when it returns to U-mode; guarded code
// (G = 1) ignores MPRV, so the kernel can't change what memory it may touch.
//
// PMP (none locked, so M-mode itself is unrestricted):
//   entry 0: 0x8000_8000, 4 KiB, R only       (RO below)
//   entry 1: 0x8000_0000, 64 KiB DMEM, RW     (the rest of DMEM)
//   entry 2: 0x0000_0000, 64 KiB IMEM, R, then RX
#include <stdint.h>

#ifndef CFG_GXF
#define CFG_GXF 1
#endif

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)   // written by start.s's handler
#define MMODE_RETURN (*(volatile uint32_t *)0x80000104)
#define G_FAULT      (*(volatile uint32_t *)0x80000200)   // set by the guarded trap handler
#define NO_TRAP      0xFFFFFFFFu

#define RO  ((volatile uint32_t *)0x80008000)   // read-only for U (entry 0)
#define RW  ((volatile uint32_t *)0x80009000)   // read/write for U (entry 1)
#define UART_LSR ((volatile uint32_t *)0x40000004)   // no PMP entry: denied to U

#define MPRV   (1u << 17)
#define MPP_U  0x0000u
#define MPP_M  0x1800u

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

// One store / load with MPRV = mprv and MPP = mpp, both restored to MPRV = 0 at once (the C
// code around it prints through the UART, which U has no PMP entry for). Returns the trap
// cause the handler recorded, or NO_TRAP.
static uint32_t store_as(uint32_t mprv, uint32_t mpp, volatile uint32_t *p, uint32_t v) {
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\ncsrs mstatus, %[mpp]\n"
                     "csrs mstatus, %[mprv]\n"
                     "sw %[v], 0(%[p])\n"
                     "li t0, 0x20000\ncsrc mstatus, t0\n"
                     :: [mpp] "r"(mpp), [mprv] "r"(mprv), [v] "r"(v), [p] "r"(p) : "t0", "memory");
    return TRAP_MCAUSE;
}
static uint32_t load_as(uint32_t mprv, uint32_t mpp, volatile uint32_t *p, uint32_t *v) {
    uint32_t x = 0xDEADBEEF;
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\ncsrs mstatus, %[mpp]\n"
                     "csrs mstatus, %[mprv]\n"
                     "lw %[x], 0(%[p])\n"
                     "li t0, 0x20000\ncsrc mstatus, t0\n"
                     : [x] "+r"(x) : [mpp] "r"(mpp), [mprv] "r"(mprv), [p] "r"(p) : "t0", "memory");
    *v = x;
    return TRAP_MCAUSE;
}

// U-mode round trip (see programs/priv_test).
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
        : "t0", "memory");
}
void __attribute__((naked)) u_exit(void) { __asm__ volatile("li a0, 1\necall"); }

#if CFG_GXF
// Guarded code: stores 0x5A to RO and leaves. If that store faulted, the guarded trap
// handler would run instead: it notes G_FAULT and leaves.
void __attribute__((naked)) guarded_store(void) {
    __asm__ volatile("lui t0, 0x80008\nli t1, 0x5A\nsw t1, 0(t0)\n"
                     ".insn r 0x5B, 0, 1, x0, x0, x0");                 // gexit
}
void __attribute__((naked)) guarded_trap(void) {
    __asm__ volatile("lui t0, 0x80000\nli t1, 1\nsw t1, 0x200(t0)\n"
                     ".insn r 0x5B, 0, 1, x0, x0, x0");
}
#endif

static inline uint32_t mstatus(void) { uint32_t v; __asm__ volatile("csrr %0, mstatus" : "=r"(v)); return v; }

int main(void) {
    print("== mprv_test ==\n");
    uint32_t v;

    // mstatus.MPRV is writable.
    __asm__ volatile("csrs mstatus, %0" :: "r"(MPRV));
    check("MPRV sticks", mstatus() & MPRV, MPRV);
    __asm__ volatile("csrc mstatus, %0" :: "r"(MPRV));
    check("MPRV clears", mstatus() & MPRV, 0);

    *RO = 0x11;
    *RW = 0x22;
    __asm__ volatile("csrw pmpaddr0, %0\ncsrw pmpaddr1, %1\ncsrw pmpaddr2, %2\ncsrw pmpcfg0, %3"
                     :: "r"(0x200021FFu), "r"(0x20001FFFu), "r"(0x00001FFFu), "r"(0x00191B19u));

    // M-mode with MPRV = 0 isn't bound by unlocked entries.
    check("MPRV=0: store to RO", store_as(0, MPP_U, RO, 0x33), NO_TRAP);
    check("MPRV=0: RO written", *RO, 0x33);

    // MPRV = 1, MPP = U: loads and stores are U-mode accesses.
    check("MPRV, MPP=U: store to RO faults", store_as(MPRV, MPP_U, RO, 0x44), 7);
    check("MPRV, MPP=U: RO unchanged", *RO, 0x33);
    check("MPRV, MPP=U: load RO", load_as(MPRV, MPP_U, RO, &v), NO_TRAP);
    check("MPRV, MPP=U: loaded value", v, 0x33);
    check("MPRV, MPP=U: store to RW", store_as(MPRV, MPP_U, RW, 0x55), NO_TRAP);
    check("MPRV, MPP=U: RW written", *RW, 0x55);
    check("MPRV, MPP=U: load with no PMP match faults", load_as(MPRV, MPP_U, UART_LSR, &v), 5);
    // ...and fetches are not: IMEM has no X for U right now, yet this code keeps running.
    check("MPRV, MPP=U: fetch still M (no instruction fault)", TRAP_MCAUSE, 5);

    // MPRV = 1, MPP = M: M-mode accesses.
    check("MPRV, MPP=M: store to RO", store_as(MPRV, MPP_M, RO, 0x66), NO_TRAP);
    check("MPRV, MPP=M: RO written", *RO, 0x66);

    // MRET into U-mode clears MPRV; MRET back into M keeps it.
    __asm__ volatile("csrw pmpcfg0, %0" :: "r"(0x001D1B19u));   // IMEM RX for U
    __asm__ volatile("csrs mstatus, %0" :: "r"(MPRV | MPP_M));
    TRAP_MCAUSE = NO_TRAP;
    __asm__ volatile("ecall");                                  // trap and mret, M to M
    v = mstatus() & MPRV;
    __asm__ volatile("csrc mstatus, %0" :: "r"(MPRV));
    check("mret to M keeps MPRV", v, MPRV);
    check("(that was an ecall from M)", TRAP_MCAUSE, 11);
    // drop_to_umode sets MPP = U itself, and its mret is the one under test; the U-mode
    // function only does the exit ecall (no loads or stores).
    __asm__ volatile("csrs mstatus, %0" :: "r"(MPRV));
    drop_to_umode(u_exit);
    check("mret to U clears MPRV", mstatus() & MPRV, 0);

#if CFG_GXF
    // Guarded code ignores MPRV: with MPRV = 1 and MPP = U set by the kernel, a guarded store
    // to RO still has M-mode rights.
    __asm__ volatile("csrw 0x7D1, %0\ncsrw 0x7D4, %1"
                     :: "r"((uint32_t)&guarded_store), "r"((uint32_t)&guarded_trap));  // gxf_vec, gxf_tvec
    G_FAULT = 0;
    __asm__ volatile("li t0, 0x1800\ncsrc mstatus, t0\n"
                     "li t0, 0x20000\ncsrs mstatus, t0\n"
                     ".insn r 0x5B, 0, 0, x0, x0, x0\n"                  // genter
                     "li t0, 0x20000\ncsrc mstatus, t0\n" ::: "t0", "t1", "memory");
    check("guarded store with MPRV, MPP=U: no fault", G_FAULT, 0);
    check("guarded store landed", *RO, 0x5A);
#endif

    __asm__ volatile("csrw pmpcfg0, zero");
    print("\n");
    print_hex(pass_count); print(" passed, ");
    print_hex(fail_count); print(" failed\n");
    return fail_count;
}
