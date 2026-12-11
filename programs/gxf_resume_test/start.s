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
# Stands in for a compromised M-mode kernel. Driven by the `route` flag so it is
# oblivious to the trap cause (the guarded ecall and the gadget's guarded-CSR trap
# both route the same way), which keeps the test robust across fix strategies.
.org 0x100
trap_handler:
    addi sp, sp, -16
    sw t0, 0(sp)
    sw t1, 4(sp)
    sw t2, 8(sp)

    csrr t0, mcause
    lui  t1, 0x80000
    sw   t0, 0x100(t1)          # TRAP_MCAUSE

    la   t1, route
    lw   t2, 0(t1)

    li   t0, 1
    beq  t2, t0, do_redirect    # route==1: try to resume guarded at the gadget
    li   t0, 2
    beq  t2, t0, do_cleanup     # route==2: return to run_attack's continuation

    # route==0: ordinary trap, advance past it
    csrr t0, mepc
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

do_redirect:
    li   t0, 2
    sw   t0, 0(t1)              # route = 2
    la   t1, gadget_addr
    lw   t2, 0(t1)
    csrw mepc, t2              # MPG is still 1 here -> mret would restore G=1 (the bug)
    j    trap_done

do_cleanup:
    li   t0, 0
    sw   t0, 0(t1)             # route = 0
    lui  t1, 0x80000
    lw   t0, 0x104(t1)         # MMODE_RETURN (run_attack's label 1)
    csrw mepc, t0
    li   t0, 0x1800
    csrs mstatus, t0           # MPP = M -> resume in M-mode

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
