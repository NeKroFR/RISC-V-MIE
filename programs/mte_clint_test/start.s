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

# === Trap handler at 0x100 (mtvec, direct) ===
# Runs with whatever mte_ctrl main left on. Records mcause; on the machine timer interrupt it
# silences the timer by writing mtimecmp = all ones through the CLINT (with MTE still on);
# on an exception it skips the instruction (none is expected).
.org 0x100
trap_handler:
    addi sp, sp, -16
    sw t0, 0(sp)
    sw t1, 4(sp)
    csrr t0, mcause
    lui  t1, 0x80000
    sw   t0, 0x100(t1)          # TRAP_MCAUSE
    bgez t0, 1f                 # exception
    li   t1, 0x02004000         # mtimecmp
    li   t0, -1
    sw   t0, 4(t1)
    sw   t0, 0(t1)
    j    2f
1:  csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
2:  lw t0, 0(sp)
    lw t1, 4(sp)
    addi sp, sp, 16
    mret

main_entry:
    call main
_exit:
    li a1, 0x10000000
    sw a0, 0(a1)
