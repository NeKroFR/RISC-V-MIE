.section .text.start
.global _start
.global main
.global u_exec_fn, u_exec_tgt, u_load_fn, u_load_tgt, u_store_fn, u_store_tgt
.global u_deny_fn, u_deny_tgt, u_csr_fn, m_exec_fn, m_exec_tgt, g_stub, g_stub_st
.global jump_alias, nop_word, g_fault_stub, g_thandler, div_fn, div_tgt

_start:
    li sp, 0x80010000
    la a0, _bss_start
    la a1, _bss_end
bss_loop:
    beq a0, a1, bss_done
    sw zero, 0(a0)
    addi a0, a0, 4
    j bss_loop
bss_done:
    j main_entry

# === Trap handler at 0x100 (mtvec) ===
# Mailbox (0x8000_01xx): 100 mcause, 104 M-mode return point, 108 mepc and 10C mtval of the
# last breakpoint, 110 trap count, 114 tcontrol at entry, 118 t1 at entry, 11C the word at
# mtval at entry (memory before the access), 120.. a log of causes (8 entries).
#   U-mode ecall with a0 = 1: back to M at the return point (not counted).
#   Breakpoint (3): clear both triggers and resume at mepc, so the instruction runs now.
#   Fetch fault (1): back to M at the return point.
#   Anything else: skip the instruction.
.org 0x100
trap_handler:
    addi sp, sp, -16
    sw t0, 0(sp)
    sw t1, 4(sp)
    sw t2, 8(sp)
    sw t3, 12(sp)
    lui  t3, 0x80000
    csrr t0, mcause
    li   t2, 8
    bne  t0, t2, 1f
    li   t2, 1
    beq  a0, t2, exit_to_m
1:  sw   t1, 0x118(t3)
    csrr t2, 0x7A5
    sw   t2, 0x114(t3)
    sw   t0, 0x100(t3)
    lw   t1, 0x110(t3)
    andi t2, t1, 7
    slli t2, t2, 2
    add  t2, t2, t3
    sw   t0, 0x120(t2)
    addi t1, t1, 1
    sw   t1, 0x110(t3)
    li   t1, 3
    beq  t0, t1, on_bp
    li   t1, 1
    beq  t0, t1, exit_to_m
    csrr t0, mepc
.if RVC
    lhu  t1, 0(t0)
    andi t1, t1, 3
    xori t1, t1, 3
    addi t0, t0, 2
    bnez t1, 2f
    addi t0, t0, 2
2:
.else
    addi t0, t0, 4
.endif
    csrw mepc, t0
    j    done
on_bp:
    csrr t0, mepc
    sw   t0, 0x108(t3)
    csrr t0, mtval
    sw   t0, 0x10C(t3)
    andi t0, t0, -4
    lw   t0, 0(t0)
    sw   t0, 0x11C(t3)
    csrr t1, 0x7A0
    csrw 0x7A0, zero
    csrw 0x7A1, zero
    li   t0, 1
    csrw 0x7A0, t0
    csrw 0x7A1, zero
    csrw 0x7A0, t1
    j    done
exit_to_m:
    lw   t0, 0x104(t3)
    csrw mepc, t0
    li   t0, 0x1800
    csrs mstatus, t0
done:
    lw t0, 0(sp)
    lw t1, 4(sp)
    lw t2, 8(sp)
    lw t3, 12(sp)
    addi sp, sp, 16
    mret

main_entry:
    call main
_exit:
    li a1, 0x10000000
    sw a0, 0(a1)

# ---- U-mode routines (entered by mret, leave with ecall a0 = 1) ----
# Execute trigger target: the increment (t1 at the trap shows whether it ran first).
u_exec_fn:
    la   t0, u_counter
    lw   t1, 0(t0)
u_exec_tgt:
    addi t1, t1, 1
    sw   t1, 0(t0)
    li   a0, 1
    ecall
# Load trigger target: t1 = 0x55 before, the word after.
u_load_fn:
    la   t0, d_word
    li   t1, 0x55
u_load_tgt:
    lw   t1, 0(t0)
    la   t0, u_result
    sw   t1, 0(t0)
    li   a0, 1
    ecall
# Store trigger target.
u_store_fn:
    la   t0, d_word2
    li   t1, 0x77
u_store_tgt:
    sw   t1, 0(t0)
    li   a0, 1
    ecall
# A load from the PMP-denied granule.
u_deny_fn:
    la   t0, d_deny
u_deny_tgt:
    lw   t1, 0(t0)
    li   a0, 1
    ecall
# U-mode touching tselect: illegal.
u_csr_fn:
    csrr t0, 0x7A0
    li   a0, 1
    ecall

# ---- M-mode routine with an execute trigger target ----
m_exec_fn:
    la   t0, m_counter
    lw   t1, 0(t0)
m_exec_tgt:
    addi t1, t1, 1
    sw   t1, 0(t0)
    ret

# ---- Guarded stub (genter lands here): a store and a load, then gexit ----
g_stub:
    la   t0, g_word
    li   t1, 0x99
g_stub_st:
    sw   t1, 0(t0)
    lw   t2, 0(t0)
    .insn r 0x5B, 0, 1, x0, x0, x0   # gexit

# ---- Guarded stub that faults (illegal), its guarded handler skips it and grets ----
g_fault_stub:
    .word 0                          # illegal: a guarded exception (to gxf_tvec)
    .insn r 0x5B, 0, 1, x0, x0, x0   # gexit
.p2align 2
g_thandler:
    csrr t0, 0x7D5                   # gxf_epc
    addi t0, t0, 4
    csrw 0x7D5, t0
    .insn r 0x5B, 0, 2, x0, x0, x0   # gret

# div_fn(a0, a1): a0 / a1, with an execute trigger target on the divide (a stalling op).
div_fn:
div_tgt:
    divu a0, a0, a1
    ret

# jump_alias(a0): jump to a0 (a DMEM alias: the fetch faults), back via the return point.
jump_alias:
    lui  t1, 0x80000
    la   t0, 1f
    sw   t0, 0x104(t1)
    jr   a0
1:  ret

.p2align 2
nop_word:
    addi x0, x0, 0
    ret

.section .data
.p2align 6
.global u_counter, m_counter, u_result, d_word, d_word2, d_word3, d_arr, d_deny, g_word, d_mis
u_counter: .word 0
m_counter: .word 0
u_result:  .word 0
d_word:    .word 0x1234
d_word2:   .word 0
d_word3:   .word 0
g_word:    .word 0
d_mis:     .word 0x11223344, 0x55667788
.p2align 6
d_arr:     .space 128
.p2align 4
d_deny:    .word 0xDEADBEEF, 0, 0, 0
