# compressed_test: startup and trap handler. The handler records mcause, mtval and mepc
# (0x80000100/108/10C). An instruction access fault (cause 1) returns to M-mode at
# MMODE_RETURN (0x80000104); any other trap resumes after the trapping instruction, whose
# length (2 or 4) it reads from the instruction itself.
.section .text.start
.global _start
.global main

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

    lui  t1, 0x80000
    csrr t0, mtval
    sw   t0, 0x108(t1)          # TRAP_MTVAL
    csrr t0, mepc
    sw   t0, 0x10C(t1)          # TRAP_MEPC
    csrr t0, mcause
    sw   t0, 0x100(t1)          # TRAP_MCAUSE
    li   t2, 1
    beq  t0, t2, exit_to_m      # instruction access fault -> back to M at MMODE_RETURN

    csrr t0, mepc               # skip the trapping instruction: 2 or 4 bytes
    lhu  t1, 0(t0)
    andi t1, t1, 3
    xori t1, t1, 3
    addi t0, t0, 2
    bnez t1, 1f
    addi t0, t0, 2
1:  csrw mepc, t0
    j    trap_done

exit_to_m:
    lw   t0, 0x104(t1)          # MMODE_RETURN
    csrw mepc, t0
    li   t0, 0x1800
    csrs mstatus, t0            # MPP = M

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
