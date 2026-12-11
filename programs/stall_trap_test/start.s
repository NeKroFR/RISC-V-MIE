.section .text.start
.global _start
.global main
.global pac_target_insn
.global nop_target_insn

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
.org 0x100
trap_handler:
    addi sp, sp, -16
    sw t0, 0(sp)
    sw t1, 4(sp)
    sw t2, 8(sp)

    csrr t0, mcause
    lui  t1, 0x80000
    sw   t0, 0x100(t1)          # TRAP_MCAUSE

    csrr t2, mstatus            # capture BEFORE the handler modifies mstatus
    la   t1, cap_mstatus
    sw   t2, 0(t1)

    li   t1, 1
    beq  t0, t1, exit_to_m      # instruction access fault -> exit to M-mode

    csrr t0, mepc               # ordinary trap: advance past it
.if RVC   # compressed code (common.mk): skip the trapping instruction by its length, 2 or 4
    addi sp, sp, -4
    sw t1, 0(sp)
    lhu t1, 0(t0)
    andi t1, t1, 3
    xori t1, t1, 3
    addi t0, t0, 2
    bnez t1, 97f
    addi t0, t0, 2
97: lw t1, 0(sp)
    addi sp, sp, 4
.else
    addi t0, t0, 4
.endif
    csrw mepc, t0
    j    trap_done

exit_to_m:
    lui  t1, 0x80000
    lw   t0, 0x104(t1)          # MMODE_RETURN
    csrw mepc, t0
    li   t0, 0x1800
    csrs mstatus, t0            # MPP = M so mret returns to M-mode

trap_done:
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

# ---- Aliased fetch targets, reached only via a jump to (0x8000_0000 | addr),
#      which forces a fetch-region fault. Only the PAC one raises `stall`. ----
.p2align 2
pac_target_insn:
    .insn r 0x0B, 0, 0, x0, x0, x0   # PACIA x0,x0,x0  -> is_pac=1 -> 14-cycle stall
    ret
.p2align 2
nop_target_insn:
    addi x0, x0, 0                    # nop            -> not PAC -> no stall
    ret
