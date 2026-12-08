// From-scratch riscv-tests environment shim (see NOTICE.md) -- same macro names as
// upstream's env/p/riscv_test.h so vendored isa/*.S files build unmodified, but stripped
// to what this core needs: no PMP/SATP/delegation/vector init, stays in M-mode throughout.
// `tohost` is linker-placed (env/link.ld) at the EXIT MMIO address, so
// RVTEST_PASS/FAIL's `sw TESTNUM, tohost` is the exit mechanism. RVTEST_PASS writes 0
// (upstream writes 1) to match this repo's `R==0` pass convention.

#ifndef _RVTEST_ENV_H
#define _RVTEST_ENV_H

#define TESTNUM gp

#define RVTEST_RV32U .macro init; .endm
#define RVTEST_RV64U .macro init; .endm

#define RVTEST_CODE_BEGIN                    \
        .section .text.init;                 \
        .align  2;                           \
        .globl _start;                       \
_start:                                      \
        j reset_vector;                      \
        .align 2;                            \
trap_vector:                                 \
        csrr t5, mcause;                     \
        li   t6, 8;    /* U-mode ECALL */    \
        beq  t5, t6, write_tohost;           \
        li   t6, 11;   /* M-mode ECALL */    \
        beq  t5, t6, write_tohost;           \
        /* unhandled trap: fail loudly with a distinctive nonzero code */ \
        li   TESTNUM, 0x7770001;             \
write_tohost:                                \
        sw   TESTNUM, tohost, t5;            \
        j write_tohost;                      \
reset_vector:                                \
        li   TESTNUM, 0;                     \
        la   t0, trap_vector;                \
        csrw mtvec, t0;                      \
        init;                                \
        /* jump, don't fall through: a test   \
           body with .align > 4 makes the      \
           linker pad between .text.init and   \
           .text, and the pad decodes illegal */ \
        j rvtest_body;                       \
        .section .text;                      \
rvtest_body:

#define RVTEST_CODE_END \
        unimp

#define RVTEST_PASS  \
        fence;         \
        li TESTNUM, 0; \
        li a7, 93;     \
        li a0, 0;      \
        ecall

#define RVTEST_FAIL              \
        fence;                   \
1:      beqz TESTNUM, 1b;        \
        sll TESTNUM, TESTNUM, 1; \
        or  TESTNUM, TESTNUM, 1; \
        li a7, 93;               \
        addi a0, TESTNUM, 0;     \
        ecall

#define RVTEST_DATA_BEGIN                            \
        .pushsection .tohost,"aw",@progbits;         \
        .align 4; .global tohost; tohost: .word 0;   \
        .popsection;                                  \
        .align 4; .global begin_signature; begin_signature:

#define RVTEST_DATA_END .align 4; .global end_signature; end_signature:

#endif
