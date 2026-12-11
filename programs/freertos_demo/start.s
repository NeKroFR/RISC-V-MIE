# freertos_demo: startup. Traps go to the FreeRTOS port's handler (mtvec, direct mode).
.section .text.start
.global _start

_start:
    li sp, 0x80010000
    la a0, _bss_start
    la a1, _bss_end
1:  beq a0, a1, 2f
    sw zero, 0(a0)
    addi a0, a0, 4
    j 1b
2:  la t0, freertos_risc_v_trap_handler
    csrw mtvec, t0
    call main
    li a1, 0x10000000           # main only returns if the scheduler could not start
    sw a0, 0(a1)
3:  j 3b
