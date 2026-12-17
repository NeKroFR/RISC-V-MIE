.section .text.start
.global _start
.global main
.global u_fp_fn, g_fp_stub, irq_fdiv, irq_fdiv_tgt
.global g_ill, g_ill_op, g_ill_th, g_mret, g_dbl, g_dbl_th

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
# Mailbox (0x8000_01xx): 100 mcause, 104 M-mode return point, 108 trap count, 10C interrupt
# count, 110 mepc and 114 fflags at the last interrupt.
#   Interrupt: log it, turn interrupts off in mie, resume.
#   U-mode ecall with a0 = 1: back to M at the return point (not counted).
#   Anything else: log the cause, skip the instruction.
.org 0x100
trap_handler:
    addi sp, sp, -16
    sw t0, 0(sp)
    sw t1, 4(sp)
    sw t2, 8(sp)
    lui  t2, 0x80000
    csrr t0, mcause
    bgez t0, 1f
    csrw mie, zero
    csrr t0, mepc
    sw   t0, 0x110(t2)
    csrr t0, 0x001
    sw   t0, 0x114(t2)
    lw   t0, 0x10C(t2)
    addi t0, t0, 1
    sw   t0, 0x10C(t2)
    j    done
1:  li   t1, 8
    bne  t0, t1, 2f
    li   t1, 1
    beq  a0, t1, exit_to_m
2:  sw   t0, 0x100(t2)
    lw   t0, 0x108(t2)
    addi t0, t0, 1
    sw   t0, 0x108(t2)
    csrr t0, mepc
.if RVC
    lhu  t1, 0(t0)
    andi t1, t1, 3
    xori t1, t1, 3
    addi t0, t0, 2
    bnez t1, 3f
    addi t0, t0, 2
3:
.else
    addi t0, t0, 4
.endif
    csrw mepc, t0
    j    done
exit_to_m:
    lw   t0, 0x104(t2)
    csrw mepc, t0
    li   t0, 0x1800
    csrs mstatus, t0
done:
    lw t0, 0(sp)
    lw t1, 4(sp)
    lw t2, 8(sp)
    addi sp, sp, 16
    mret

main_entry:
    call main
_exit:
    li a1, 0x10000000
    sw a0, 0(a1)

# U-mode: 1 / 3 and its flags, frm written and read back, then ecall a0 = 1.
u_fp_fn:
    la   t0, u_out
    csrw 0x003, zero
    lui  t1, 0x3F800          # 1.0f
    li   t2, 0x40400000       # 3.0f
    fdiv.s t1, t1, t2, rne
    sw   t1, 0(t0)
    csrr t1, 0x001
    sw   t1, 4(t0)
    csrwi 0x002, 3
    csrr t1, 0x003
    sw   t1, 8(t0)
    li   a0, 1
    ecall

# Guarded: fcsr at entry, 1 / 3 under the dynamic mode, 1 / 0, fcsr after, then leave a
# rounding mode behind (the next genter must not see it).
g_fp_stub:
    la   t0, g_out
    csrr t1, 0x003
    sw   t1, 0(t0)
    lui  t1, 0x3F800
    li   t2, 0x40400000
    fdiv.s t2, t1, t2, dyn
    sw   t2, 4(t0)
    fdiv.s t2, t1, zero, rne
    sw   t2, 8(t0)
    csrr t1, 0x003
    sw   t1, 12(t0)
    csrwi 0x002, 2
    .insn r 0x5B, 0, 1, x0, x0, x0   # gexit

.option push
.option norvc
.balign 4
# Guarded: 1 / 0 (DZ), then a divide under a reserved frm. The guarded handler logs, sets RTZ
# and goes back with gret; the divide is then exact.
g_ill:
    lui  t1, 0x3F800
    fdiv.s t2, t1, zero, rne
    csrwi 0x002, 5
g_ill_op:
    fdiv.s t2, t1, t1, dyn
    la   t0, g_flt
    csrr t2, 0x003
    sw   t2, 0(t0)
    .insn r 0x5B, 0, 1, x0, x0, x0   # gexit
g_ill_th:
    la   t4, g_flt
    csrr t3, 0x7D5
    sw   t3, 4(t4)
    csrr t3, 0x7D6
    sw   t3, 8(t4)
    csrr t3, 0x003
    sw   t3, 12(t4)
    csrwi 0x002, 1
    .insn r 0x5B, 0, 2, x0, x0, x0   # gret
# Guarded: raise DZ, leave by mret to the return point.
g_mret:
    lui  t1, 0x3F800
    fdiv.s t2, t1, zero, rne
    lui  t2, 0x80000
    lw   t2, 0x104(t2)
    csrw mepc, t2
    li   t2, 0x1800
    csrs mstatus, t2
    mret
# Guarded: raise DZ, fault, and fault again in the guarded handler.
g_dbl:
    lui  t1, 0x3F800
    fdiv.s t2, t1, zero, rne
    csrwi 0x002, 6
    fadd.s t2, t1, t1, dyn
g_dbl_th:
    fadd.s t2, t1, t1, dyn
    lui  t2, 0x80000                 # the kernel's handler resumes here, G = 0
    lw   t2, 0x104(t2)
    jr   t2
.option pop

# irq_fdiv(a0, a1, a2): clear the flags, wait a2 loops, a0 / a1. An interrupt may land anywhere.
irq_fdiv:
    csrw 0x001, zero
1:  addi a2, a2, -1
    bgez a2, 1b
irq_fdiv_tgt:
    fdiv.s a0, a0, a1, rne
    ret

.section .bss
.p2align 2
.global u_out, g_out, g_flt
u_out: .space 12
g_out: .space 16
g_flt: .space 16
