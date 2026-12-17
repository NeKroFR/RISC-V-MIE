// Sdtrig: two mcontrol6 address triggers, breakpoint action only (phase-v2-5-stretch.md 5.2).
// The trap handler (start.s) logs each cause; on a breakpoint it records mepc/mtval, the
// word at mtval and tcontrol, clears both triggers and resumes, so the instruction then
// runs once.
#include <stdint.h>

#define UART_ADDR    (*(volatile uint32_t *)0x40000000)
#define TRAP_MCAUSE  (*(volatile uint32_t *)0x80000100)
#define MMODE_RETURN (*(volatile uint32_t *)0x80000104)
#define BP_MEPC      (*(volatile uint32_t *)0x80000108)
#define BP_MTVAL     (*(volatile uint32_t *)0x8000010C)
#define TRAPS        (*(volatile uint32_t *)0x80000110)
#define TCTL_AT_TRAP (*(volatile uint32_t *)0x80000114)
#define T1_AT_TRAP   (*(volatile uint32_t *)0x80000118)
#define WORD_AT_TRAP (*(volatile uint32_t *)0x8000011C)
#define CAUSE_LOG    ((volatile uint32_t *)0x80000120)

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

#define CSRW(a, v) __asm__ volatile("csrw " #a ", %0" :: "r"((uint32_t)(v)) : "memory")
#define CSRR(a) ({ uint32_t _v; __asm__ volatile("csrr %0, " #a : "=r"(_v) :: "memory"); _v; })

// tdata1 (mcontrol6) fields this core keeps.
#define TD1_TYPE6  0x60000000u
#define M_NAPOT    (1u << 7)
#define T_M        (1u << 6)
#define T_U        (1u << 3)
#define T_EXEC     (1u << 2)
#define T_STORE    (1u << 1)
#define T_LOAD     (1u << 0)

extern void u_exec_fn(void), u_exec_tgt(void), u_load_fn(void), u_load_tgt(void);
extern void u_store_fn(void), u_store_tgt(void), u_deny_fn(void), u_deny_tgt(void);
extern void u_csr_fn(void), m_exec_fn(void), m_exec_tgt(void), g_stub(void), g_stub_st(void);
extern void jump_alias(uint32_t a), nop_word(void), g_fault_stub(void), g_thandler(void), div_tgt(void);
extern uint32_t div_fn(uint32_t a, uint32_t b);
extern volatile uint32_t u_counter, m_counter, u_result, d_word, d_word2, d_word3, g_word;
extern volatile uint32_t d_arr[32], d_deny[4], d_mis[2];

static void trig(int i, uint32_t td1, uint32_t td2) {
    CSRW(0x7A0, i);
    CSRW(0x7A1, 0);          // disarm while tdata2 changes
    CSRW(0x7A2, td2);
    CSRW(0x7A1, td1);
}
static void clear_trigs(void) { trig(0, 0, 0); trig(1, 0, 0); }
static void reset_log(void) {
    TRAPS = 0; TRAP_MCAUSE = 0xFFFFFFFFu;
    for (int i = 0; i < 8; i++) CAUSE_LOG[i] = 0xFFFFFFFFu;
}

// Drop to U-mode at fn; fn leaves with ecall a0 = 1, which returns here in M-mode.
static void drop_to_umode(void (*fn)(void)) {
    volatile uint32_t *ret = &MMODE_RETURN;
    __asm__ volatile(
        "la   t0, 1f\n"
        "sw   t0, 0(%[ret])\n"
        "csrw mepc, %[fn]\n"
        "li   t0, 0x1800\n"
        "csrc mstatus, t0\n"   // MPP = U
        "mret\n"
        "1:\n"
        : : [fn] "r"(fn), [ret] "r"(ret)
        : "t0", "t1", "t2", "a0", "a1", "a2", "a3", "a4", "a5", "ra", "memory");
}

static void do_genter(void) {
    __asm__ volatile(".insn r 0x5B, 0, 0, x0, x0, x0\n"
        ::: "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
            "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
}

int main(void) {
    print("=== Sdtrig: address triggers ===\n");

    print("[1] reset values, WARL\n");
    check("tcontrol resets to 0", CSRR(0x7A5), 0);
    check("tselect resets to 0", CSRR(0x7A0), 0);
    check("tdata1[0] reset: type 6, off", CSRR(0x7A1), TD1_TYPE6);
    CSRW(0x7A0, 1);
    check("tselect = 1", CSRR(0x7A0), 1);
    check("tdata1[1] reset: type 6, off", CSRR(0x7A1), TD1_TYPE6);
    CSRW(0x7A0, 2);
    check("tselect = 2 reads 0 (two triggers)", CSRR(0x7A0), 0);
    check("tinfo: version 1, mcontrol6", CSRR(0x7A4), 0x01000040u);
    CSRW(0x7A3, 0xFFFFFFFFu);
    check("tdata3 reads 0", CSRR(0x7A3), 0);
    CSRW(0x7A1, 0xFFFFFFFFu);
    check("tdata1 all ones: kept fields only", CSRR(0x7A1), TD1_TYPE6 | T_M | T_U | T_EXEC | T_STORE | T_LOAD);
    CSRW(0x7A1, TD1_TYPE6 | M_NAPOT | T_M | T_EXEC);
    check("tdata1 NAPOT match kept", CSRR(0x7A1), TD1_TYPE6 | M_NAPOT | T_M | T_EXEC);
    CSRW(0x7A1, TD1_TYPE6 | (2u << 7) | T_LOAD);
    check("tdata1 match 2 (ge) stores 0", CSRR(0x7A1), TD1_TYPE6 | T_LOAD);
    CSRW(0x7A1, 0);
    CSRW(0x7A2, 0xFFFFFFFFu);
    check("tdata2 equal: all ones kept", CSRR(0x7A2), 0xFFFFFFFFu);
    CSRW(0x7A1, TD1_TYPE6 | M_NAPOT);
    CSRW(0x7A2, 0xFFFFFFFFu);
    check("tdata2 NAPOT: all ones -> bit 30 = 0 (maskmax6 31)", CSRR(0x7A2), 0xBFFFFFFFu);
    CSRW(0x7A2, 0x12345678u);
    CSRW(0x7A0, 1); CSRW(0x7A2, 0xCAFEF00Du);
    CSRW(0x7A0, 0);
    check("tdata2 per trigger (0)", CSRR(0x7A2), 0x12345678u);
    CSRW(0x7A0, 1);
    check("tdata2 per trigger (1)", CSRR(0x7A2), 0xCAFEF00Du);
    CSRW(0x7A5, 0xFFFFFFFFu);
    check("tcontrol WARL: mte, mpte", CSRR(0x7A5), 0x88);
    CSRW(0x7A5, 0);
    clear_trigs();

    print("[2] U-mode execute trigger\n");
    reset_log(); u_counter = 0;
    trig(0, TD1_TYPE6 | T_U | T_EXEC, (uint32_t)u_exec_tgt);
    drop_to_umode(u_exec_fn);
    check("one trap", TRAPS, 1);
    check("cause 3", CAUSE_LOG[0], 3);
    check("mepc = the instruction", BP_MEPC, (uint32_t)u_exec_tgt);
    check("mtval = the instruction", BP_MTVAL, (uint32_t)u_exec_tgt);
    check("it hadn't run at the trap", T1_AT_TRAP, 0);
    check("then ran exactly once", u_counter, 1);
    check("handler cleared the trigger", CSRR(0x7A1), TD1_TYPE6);

    print("[3] U-mode load trigger (trigger 1)\n");
    reset_log(); u_result = 0;
    trig(1, TD1_TYPE6 | T_U | T_LOAD, (uint32_t)&d_word);
    drop_to_umode(u_load_fn);
    check("one trap, cause 3", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("mepc = the load", BP_MEPC, (uint32_t)u_load_tgt);
    check("mtval = the address", BP_MTVAL, (uint32_t)&d_word);
    check("rd not written at the trap", T1_AT_TRAP, 0x55);
    check("then the load ran", u_result, 0x1234);

    print("[4] U-mode store trigger\n");
    reset_log(); d_word2 = 0;
    trig(0, TD1_TYPE6 | T_U | T_STORE, (uint32_t)&d_word2);
    drop_to_umode(u_store_fn);
    check("one trap, cause 3", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("mepc = the store", BP_MEPC, (uint32_t)u_store_tgt);
    check("mtval = the address", BP_MTVAL, (uint32_t)&d_word2);
    check("memory untouched at the trap", WORD_AT_TRAP, 0);
    check("then the store ran", d_word2, 0x77);

    print("[5] an M-only trigger doesn't fire in U-mode\n");
    reset_log();
    trig(0, TD1_TYPE6 | T_M | T_EXEC, (uint32_t)u_exec_tgt);
    CSRW(0x7A5, 0x8);
    drop_to_umode(u_exec_fn);
    check("no trap", TRAPS, 0);
    clear_trigs();

    print("[6] M-mode triggers and tcontrol.mte\n");
    reset_log(); m_counter = 0;
    CSRW(0x7A5, 0);
    trig(0, TD1_TYPE6 | T_M | T_EXEC, (uint32_t)m_exec_tgt);
    m_exec_fn();
    check("mte = 0: no trap in M-mode", TRAPS, 0);
    check("ran", m_counter, 1);
    CSRW(0x7A5, 0x8);
    m_exec_fn();
    check("mte = 1: trap", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("mepc", BP_MEPC, (uint32_t)m_exec_tgt);
    check("it hadn't run at the trap", T1_AT_TRAP, 1);
    check("in the handler: mpte = 1, mte = 0", TCTL_AT_TRAP, 0x80);
    check("after mret: mte = mpte = 1", CSRR(0x7A5), 0x88);
    check("ran once more", m_counter, 2);
    trig(1, TD1_TYPE6 | T_U | T_EXEC, (uint32_t)m_exec_tgt);
    reset_log();
    m_exec_fn();
    check("a U-only trigger doesn't fire in M-mode", TRAPS, 0);
    clear_trigs();

    print("[7] NAPOT range, load vs store\n");
    reset_log();
    trig(0, TD1_TYPE6 | M_NAPOT | T_M | T_STORE, (uint32_t)&d_arr[0] | 0x1F);   // 64 bytes
    d_arr[16] = 1;   // byte 64: outside
    check("store past the range: no trap", TRAPS, 0);
    d_arr[10] = 2;   // byte 40: inside
    check("store inside the range: trap", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("mtval = the store address", BP_MTVAL, (uint32_t)&d_arr[10]);
    check("then the store ran", d_arr[10], 2);
    reset_log();
    trig(1, TD1_TYPE6 | T_M | T_LOAD, (uint32_t)&d_word3);
    d_word3 = 5;
    check("load trigger: a store doesn't fire it", TRAPS, 0);
    uint32_t v = d_word3;
    check("a load does", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("load value", v, 5);
    clear_trigs();
    // The largest range is half the address space: bit 31 is compared even when every bit
    // below it is ignored (tdata2 written while match = equal, so it isn't clamped).
    reset_log();
    trig(0, TD1_TYPE6 | M_NAPOT | T_M | T_STORE, 0x7FFFFFFFu);
    d_arr[0] = 3;
    check("lower-half range: a DMEM store doesn't fire it", TRAPS, 0);
    trig(0, TD1_TYPE6 | M_NAPOT | T_M | T_STORE, 0xFFFFFFFFu);
    d_arr[0] = 4;
    check("upper-half range: it does", CAUSE_LOG[0], 3);
    clear_trigs();

    print("[8] priority\n");
    reset_log();
    trig(0, TD1_TYPE6 | T_M | T_EXEC, 0x80000000u | (uint32_t)nop_word);
    jump_alias(0x80000000u | (uint32_t)nop_word);
    check("execute breakpoint before the fetch fault", CAUSE_LOG[0], 3);
    check("then the fetch fault", CAUSE_LOG[1], 1);
    check("breakpoint mtval = pc", BP_MTVAL, 0x80000000u | (uint32_t)nop_word);
    reset_log();
    uint32_t mis = (uint32_t)&d_mis[0] + 1;
    trig(0, TD1_TYPE6 | T_M | T_LOAD, mis);
    uint32_t junk;
    __asm__ volatile("lw %0, 0(%1)" : "=r"(junk) : "r"(mis) : "memory");
    (void)junk;
    check("load breakpoint before misaligned", CAUSE_LOG[0], 3);
    check("then misaligned", CAUSE_LOG[1], 4);
    // PMP: entry 0 denies d_deny (16-byte NAPOT, no RWX), entry 1 allows everything else.
    CSRW(0x3B0, ((uint32_t)&d_deny[0] >> 2) | 1);
    CSRW(0x3B1, 0xFFFFFFFFu);
    CSRW(0x3A0, 0x1F18);
    reset_log();
    trig(0, TD1_TYPE6 | T_U | T_LOAD, (uint32_t)&d_deny[0]);
    drop_to_umode(u_deny_fn);
    check("load breakpoint before the PMP fault", CAUSE_LOG[0], 3);
    check("then the PMP load fault", CAUSE_LOG[1], 5);
    CSRW(0x3A0, 0);
    clear_trigs();

    print("[9] U-mode can't touch the trigger CSRs\n");
    reset_log();
    drop_to_umode(u_csr_fn);
    check("csrr tselect from U: illegal", CAUSE_LOG[0], 2);

    print("[10] no trigger fires while G = 1\n");
    reset_log(); g_word = 0;
    CSRW(0x7A5, 0x8);
    trig(0, TD1_TYPE6 | T_M | T_EXEC, (uint32_t)g_stub_st);
    trig(1, TD1_TYPE6 | T_M | T_LOAD | T_STORE, (uint32_t)&g_word);
    CSRW(0x7D1, (uint32_t)g_stub);
    do_genter();
    check("guarded store and load: no trap", TRAPS, 0);
    check("the guarded store ran", g_word, 0x99);
    g_word = 1;
    check("after gexit the store trigger fires again", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    clear_trigs();
    // A guarded exception (self-handled at gxf_tvec) must leave tcontrol alone, or the kernel
    // could read that guarded code trapped.
    reset_log();
    CSRW(0x7A5, 0x8);
    CSRW(0x7D4, (uint32_t)g_thandler);
    CSRW(0x7D1, (uint32_t)g_fault_stub);
    do_genter();
    check("guarded fault handled inside G (kernel saw no trap)", TRAPS, 0);
    check("tcontrol unchanged by the guarded exception", CSRR(0x7A5), 0x8);
    CSRW(0x7A5, 0);

    print("[11] an execute breakpoint on a divide: no stall, then the divide runs\n");
    reset_log();
    CSRW(0x7A5, 0x8);
    trig(0, TD1_TYPE6 | T_M | T_EXEC, (uint32_t)div_tgt);
    uint32_t q = div_fn(1000, 7);
    check("trap, cause 3", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("mepc = the divide", BP_MEPC, (uint32_t)div_tgt);
    check("quotient", q, 142);
    clear_trigs();
    CSRW(0x7A5, 0);

    print("[12] LR is a load, SC a store, an AMO both\n");
    uint32_t r;
    CSRW(0x7A5, 0x8);
    reset_log(); d_word3 = 10;
    trig(0, TD1_TYPE6 | T_M | T_LOAD, (uint32_t)&d_word3);
    __asm__ volatile("amoadd.w %0, %1, (%2)" : "=&r"(r) : "r"(1), "r"(&d_word3) : "memory");
    check("load trigger fires on an AMO", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("memory untouched at the trap", WORD_AT_TRAP, 10);
    check("then the AMO ran once", r == 10 && d_word3 == 11, 1);
    reset_log();
    trig(0, TD1_TYPE6 | T_M | T_STORE, (uint32_t)&d_word3);
    __asm__ volatile("amoadd.w %0, %1, (%2)" : "=&r"(r) : "r"(1), "r"(&d_word3) : "memory");
    check("store trigger fires on an AMO", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("then the AMO ran once", r == 11 && d_word3 == 12, 1);
    reset_log();
    trig(0, TD1_TYPE6 | T_M | T_LOAD, (uint32_t)&d_word3);
    __asm__ volatile("lr.w %0, (%1)" : "=r"(r) : "r"(&d_word3) : "memory");
    check("load trigger fires on LR", TRAPS == 1 && CAUSE_LOG[0] == 3 && r == 12, 1);
    reset_log();
    trig(0, TD1_TYPE6 | T_M | T_STORE, (uint32_t)&d_word3);
    uint32_t sc;
    __asm__ volatile("lr.w %0, (%2)\n sc.w %1, %3, (%2)"
                     : "=&r"(r), "=&r"(sc) : "r"(&d_word3), "r"(99) : "memory");
    check("store trigger: not on LR, once on SC", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("the trap cleared the reservation: SC fails", sc, 1);
    check("and memory is unchanged", d_word3, 12);
    clear_trigs();

    print("[13] MTE on: the address is compared after the tag strip\n");
    reset_log();
    trig(0, TD1_TYPE6 | T_M | T_LOAD, (uint32_t)&d_word3);
    __asm__ volatile("csrw 0x7CB, %3\n"    // EN, async: the tag mismatch itself doesn't trap
                     "lw   %0, 0(%1)\n"
                     "csrw 0x7CB, %2\n"
                     : "=&r"(r) : "r"((uint32_t)&d_word3 | 0x05000000u), "r"(0), "r"(1) : "memory");
    check("a tagged pointer fires the untagged trigger", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("mtval = the stripped address", BP_MTVAL, (uint32_t)&d_word3);
    check("then the load ran", r, 12);
    clear_trigs();

    print("[14] an execute breakpoint comes before any effect\n");
    uint32_t tag;
    reset_log();
    CSRW(0x7A0, 0);
    __asm__ volatile("csrw 0x7CC, %2\n"     // tag LFSR = 1: the first tag is 1
                     "la   %0, 1f\n csrw 0x7A2, %0\n csrw 0x7A1, %1\n"
                     "1: .insn r 0x2B, 0, 0, %0, x0, x0\n"    // IRG
                     : "=&r"(tag) : "r"(TD1_TYPE6 | T_M | T_EXEC), "r"(1) : "memory");
    check("IRG: one trap, cause 3", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("IRG: the trap didn't use up a tag", tag >> 24, 1);
    clear_trigs();
#if CFG_ZFINX
    uint32_t fq;
    reset_log();
    CSRW(0x7A0, 0);
    CSRW(0x003, 0);
    __asm__ volatile("la   %0, 1f\n csrw 0x7A2, %0\n csrw 0x7A1, %1\n"
                     "1: .insn r 0x53, 0, 0x0C, %0, %2, %3\n"  // fdiv.s, rne
                     : "=&r"(fq) : "r"(TD1_TYPE6 | T_M | T_EXEC), "r"(0x3F800000), "r"(0x40400000) : "memory");
    check("fdiv: one trap, cause 3", TRAPS == 1 && CAUSE_LOG[0] == 3, 1);
    check("fdiv: then 1 / 3, inexact", fq == 0x3EAAAAAB && CSRR(0x003) == 1, 1);
    clear_trigs();
#endif
    CSRW(0x7A5, 0);

    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    return fail_count;
}
