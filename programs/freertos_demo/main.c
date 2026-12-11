// freertos_demo: FreeRTOS (V11.1.0, stock RISC-V port, machine mode) on the core. The one
// addition is chip/freertos_risc_v_chip_specific_extensions.h: mte_ctrl is per-task context.
//   [preemption] three equal-priority tasks spin without ever yielding; only the tick (MTIP)
//                time-slices them, so each must make progress
//   [atomics]    they also amoadd.w one shared counter: total = sum of their own counts
//   [queue]      producer -> consumer, 64 items through a 4-deep queue, order checked
//   [tags]       per-task MTE colours (sync EMTE, strict): task A uses its buffer; task B
//                reaching A's buffer with B's colour faults (cause 25) at once. The fault is
//                recorded, B deletes itself, the rest keeps running. Tasks that never turn MTE
//                on run with it off.
// The checker task (highest priority) sets up, waits in ticks, checks, ends the simulation.
#include <stdint.h>
#include <string.h>
#include "FreeRTOS.h"
#include "task.h"
#include "queue.h"

#define UART_ADDR  (*(volatile uint32_t *)0x40000000)
#define EXIT_ADDR  (*(volatile uint32_t *)0x10000000)

void *memset(void *d, int c, size_t n) {
    uint8_t *p = d;
    while (n--) *p++ = (uint8_t)c;
    return d;
}
void *memcpy(void *dest, const void *src, size_t n) {
    uint8_t *d = dest;
    const uint8_t *s = src;
    while (n--) *d++ = *s++;
    return dest;
}

static void print(const char *s) {
    while (*s) UART_ADDR = *s++;
}
static void print_hex(uint32_t x) {
    const char h[] = "0123456789abcdef";
    for (int i = 7; i >= 0; i--) UART_ADDR = h[(x >> (i * 4)) & 0xf];
}
static int pass_count, fail_count;
static void check(const char *name, uint32_t got, uint32_t expected) {
    print(name);
    if (got == expected) { print(" OK\n"); pass_count++; }
    else {
        print(" FAIL (got=0x"); print_hex(got); print(" exp=0x"); print_hex(expected); print(")\n");
        fail_count++;
    }
}
static void finish(void) {
    print("\n"); print_hex(pass_count); print(" passed, "); print_hex(fail_count); print(" failed\n");
    EXIT_ADDR = (uint32_t)fail_count;
    for (;;) ;
}

void vAssertCalled(unsigned long line) {
    print("configASSERT failed at tasks/queue line 0x"); print_hex(line); print("\n");
    fail_count++;
    finish();
}

// ---- static memory ----
#define STACK_WORDS 256
enum { T_CHECK, T_SPIN0, T_SPIN1, T_SPIN2, T_PROD, T_CONS, T_OWNER, T_ROGUE, T_N };
static StaticTask_t tcb[T_N];
static StackType_t stk[T_N][STACK_WORDS];
static TaskHandle_t th[T_N];
static StaticTask_t idle_tcb;
static StackType_t idle_stk[configMINIMAL_STACK_SIZE];

void vApplicationGetIdleTaskMemory(StaticTask_t **tcbp, StackType_t **stkp,
                                   configSTACK_DEPTH_TYPE *size) {
    *tcbp = &idle_tcb;
    *stkp = idle_stk;
    *size = configMINIMAL_STACK_SIZE;
}

// ---- trap hooks (called by the port's handler, on the ISR stack) ----
static volatile uint32_t exc_count, exc_cause, exc_epc;
static volatile TaskHandle_t exc_task;
static volatile uint32_t irq_other;

// The port resumes at mepc + 4 (it assumes a 32-bit instruction: the faulting access below
// is one).
void freertos_risc_v_application_exception_handler(uint32_t cause, uint32_t epc_plus4) {
    exc_count++;
    exc_cause = cause;
    exc_epc = epc_plus4 - 4;
    exc_task = xTaskGetCurrentTaskHandle();
}
void freertos_risc_v_application_interrupt_handler(uint32_t cause) {
    irq_other = cause;
    __asm__ volatile("csrc mie, %0" :: "r"(0x808));   // no external / software sources here
}

// ---- [preemption] + [atomics] ----
static uint32_t mte_ctrl_read(void) {
    uint32_t v;
    __asm__ volatile("csrr %0, 0x7CB" : "=r"(v));
    return v;
}
#define MTE_ON 0xFu   // EN | SYNC | STRICT | STG_EN
static void mte_on(void) { __asm__ volatile("csrw 0x7CB, %0" :: "r"(MTE_ON)); }

static volatile uint32_t count[3], shared, stop, spin_done[3], spin_mte[3];
static void spinner(void *arg) {
    uint32_t i = (uint32_t)arg;
    spin_mte[i] = mte_ctrl_read() | 0x100u;   // | 0x100: "ran"
    while (!stop) {
        count[i]++;
        __asm__ volatile("amoadd.w zero, %1, (%0)" :: "r"(&shared), "r"(1u) : "memory");
    }
    spin_done[i] = 1;
    vTaskSuspend(NULL);
}

// ---- [queue] ----
#define QLEN 4
#define NITEMS 64
static StaticQueue_t q_struct;
static uint8_t q_store[QLEN * sizeof(uint32_t)];
static QueueHandle_t q;
static volatile uint32_t q_got, q_bad, q_done;
static void producer(void *arg) {
    (void)arg;
    for (uint32_t v = 0; v < NITEMS; v++) xQueueSend(q, &v, portMAX_DELAY);
    vTaskDelete(NULL);
}
static void consumer(void *arg) {
    (void)arg;
    for (uint32_t n = 0; n < NITEMS; n++) {
        uint32_t v;
        xQueueReceive(q, &v, portMAX_DELAY);
        if (v != n) q_bad++;
        q_got++;
    }
    q_done = 1;
    vTaskDelete(NULL);
}

// ---- [tags] ----
#define TAG_A 0x5u
#define TAG_B 0x6u
#define BUF_WORDS 16                                   // 64 bytes = 4 granules
static uint32_t buf_a[BUF_WORDS] __attribute__((aligned(16)));
static uint32_t buf_b[BUF_WORDS] __attribute__((aligned(16)));
static uint32_t tagged(void *p, uint32_t tag) { return ((uint32_t)p & ~0x0F000000u) | (tag << 24); }
static void stg(uint32_t p) { __asm__ volatile(".insn r 0x2B, 1, 0, x0, %0, x0" :: "r"(p) : "memory"); }
static void colour(void *buf, uint32_t tag) {
    for (uint32_t off = 0; off < BUF_WORDS * 4; off += 16) stg(tagged((uint8_t *)buf + off, tag));
}
static volatile uint32_t owner_sum, owner_done, rogue_saw_fault, rogue_reached;
static volatile uint32_t rogue_pc;
static void owner(void *arg) {
    (void)arg;
    mte_on();
    volatile uint32_t *a = (volatile uint32_t *)tagged(buf_a, TAG_A);
    uint32_t s = 0;
    for (int i = 0; i < BUF_WORDS; i++) a[i] = (uint32_t)i * 3u;
    for (int i = 0; i < BUF_WORDS; i++) s += a[i];
    owner_sum = s;
    owner_done = 1;
    vTaskDelete(NULL);
}
static void rogue(void *arg) {
    (void)arg;
    mte_on();
    volatile uint32_t *mine = (volatile uint32_t *)tagged(buf_b, TAG_B);
    mine[0] = 0xB0B0B0B0u;                             // its own buffer: fine
    uint32_t forged = tagged(buf_a, TAG_B);            // A's memory, B's colour
    uint32_t v = 0, at;
    __asm__ volatile(".option push\n.option norvc\n"
                     "la   %1, 1f\n"
                     "1: lw %0, 0(%2)\n"               // 32-bit: the port resumes at mepc + 4
                     ".option pop\n"
                     : "+r"(v), "=&r"(at) : "r"(forged) : "memory");
    rogue_pc = at;
    rogue_reached = 1;
    rogue_saw_fault = (exc_count != 0 && exc_task == xTaskGetCurrentTaskHandle());
    vTaskDelete(NULL);
}

// ---- checker ----
static void checker(void *arg) {
    (void)arg;
    print("== freertos_demo ==\n");
    mte_on();
    colour(buf_a, TAG_A);
    colour(buf_b, TAG_B);
    q = xQueueCreateStatic(QLEN, sizeof(uint32_t), q_store, &q_struct);

    th[T_SPIN0] = xTaskCreateStatic(spinner, "spin0", STACK_WORDS, (void *)0, 1, stk[T_SPIN0], &tcb[T_SPIN0]);
    th[T_SPIN1] = xTaskCreateStatic(spinner, "spin1", STACK_WORDS, (void *)1, 1, stk[T_SPIN1], &tcb[T_SPIN1]);
    th[T_SPIN2] = xTaskCreateStatic(spinner, "spin2", STACK_WORDS, (void *)2, 1, stk[T_SPIN2], &tcb[T_SPIN2]);
    th[T_PROD]  = xTaskCreateStatic(producer, "prod", STACK_WORDS, NULL, 2, stk[T_PROD], &tcb[T_PROD]);
    th[T_CONS]  = xTaskCreateStatic(consumer, "cons", STACK_WORDS, NULL, 2, stk[T_CONS], &tcb[T_CONS]);
    th[T_OWNER] = xTaskCreateStatic(owner, "owner", STACK_WORDS, NULL, 3, stk[T_OWNER], &tcb[T_OWNER]);
    th[T_ROGUE] = xTaskCreateStatic(rogue, "rogue", STACK_WORDS, NULL, 3, stk[T_ROGUE], &tcb[T_ROGUE]);

    vTaskDelay(20);                                    // everyone else runs for 20 ticks

    print("[queue]\n");
    check("  consumer got every item", q_got, NITEMS);
    check("  in order", q_bad, 0);
    check("  done", q_done, 1);

    print("[tags]\n");
    uint32_t want = 0;
    for (int i = 0; i < BUF_WORDS; i++) want += (uint32_t)i * 3u;
    check("  owner used its buffer", owner_done, 1);
    check("  owner's data intact", owner_sum, want);
    check("  one fault", exc_count, 1);
    check("  cause 25 (tag mismatch)", exc_cause, 25);
    check("  at the rogue's load", exc_epc, rogue_pc);
    check("  in the rogue task", rogue_saw_fault, 1);
    check("  rogue went on past it", rogue_reached, 1);
    check("  checker's MTE survived its switches", mte_ctrl_read(), MTE_ON);
    check("  spinners started with MTE off", spin_mte[0] | spin_mte[1] | spin_mte[2], 0x100);

    print("[preemption]\n");
    uint32_t c0 = count[0], c1 = count[1], c2 = count[2];
    check("  spin0 ran", c0 != 0, 1);
    check("  spin1 ran", c1 != 0, 1);
    check("  spin2 ran", c2 != 0, 1);
    vTaskDelay(5);
    check("  spin0 still running after the fault", count[0] > c0, 1);
    check("  spin1 still running after the fault", count[1] > c1, 1);
    check("  spin2 still running after the fault", count[2] > c2, 1);

    print("[atomics]\n");
    stop = 1;
    vTaskDelay(3);
    check("  spinners stopped", spin_done[0] & spin_done[1] & spin_done[2], 1);
    check("  shared = sum of counts", shared, count[0] + count[1] + count[2]);
    check("  no stray interrupt", irq_other, 0);
    finish();
}

int main(void) {
    th[T_CHECK] = xTaskCreateStatic(checker, "check", STACK_WORDS, NULL, 4, stk[T_CHECK], &tcb[T_CHECK]);
    vTaskStartScheduler();
    print("scheduler did not start\n");
    return 1;
}
