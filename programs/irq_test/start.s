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
.global trap_handler
trap_handler:
    # Save t0-t2 on stack
    addi sp, sp, -12
    sw t0, 0(sp)
    sw t1, 4(sp)
    sw t2, 8(sp)

    csrr t0, mcause
    bltz t0, irq_entry      # interrupt (mcause bit 31)

    # Check for "exit to M-mode" syscall: mcause==8 (U-mode ECALL) && a0==1
    # Do this BEFORE storing mcause so exit doesn't overwrite the test result
    li t1, 8
    bne t0, t1, store_mcause
    li t1, 1
    beq a0, t1, exit_handler

store_mcause:
    # Store mcause at 0x80000100 for C code to read
    lui t1, 0x80000
    sw t0, 0x100(t1)
    j normal_return

exit_handler:

    # --- Exit syscall: return to M-mode ---
    # Load saved M-mode return address from 0x80000104
    lui t1, 0x80000
    lw t0, 0x104(t1)
    csrw mepc, t0
    # Set MPP = M-mode (bits 12:11 = 11 = 0x1800)
    li t0, 0x1800
    csrs mstatus, t0
    j trap_done

normal_return:
    # Advance mepc past trapping instruction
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
    j trap_done

# --- Vectored mtvec (BASE = vec_table, MODE = 1): each used entry notes its index at
# 0x800001F0 (LAST_VEC) and goes to the common handler; exceptions land on entry 0.
.option push
.option norvc   # every entry is one 4-byte jump (BASE + 4 * code)
.balign 64
.global vec_table
vec_table:
    j vec_exc       # 0: exceptions
    j vec_bad
    j vec_bad
    j vec_3         # machine software
    j vec_bad
    j vec_bad
    j vec_bad
    j vec_7         # machine timer
    j vec_bad
    j vec_bad
    j vec_bad
    j vec_11        # machine external
    j vec_bad
    j vec_bad
    j vec_bad
    j vec_bad
.option pop
vec_exc: addi sp, sp, -8
    sw t0, 0(sp)
    li t0, 0xEE
    j vec_note
vec_bad: addi sp, sp, -8
    sw t0, 0(sp)
    li t0, 0xBAD
    j vec_note
vec_3: addi sp, sp, -8
    sw t0, 0(sp)
    li t0, 3
    j vec_note
vec_7: addi sp, sp, -8
    sw t0, 0(sp)
    li t0, 7
    j vec_note
vec_11: addi sp, sp, -8
    sw t0, 0(sp)
    li t0, 11
vec_note:
    sw t1, 4(sp)
    lui t1, 0x80000
    sw t0, 0x1F0(t1)
    lw t1, 4(sp)
    lw t0, 0(sp)
    addi sp, sp, 8
    j trap_handler

# --- Interrupt: log it (0x80000110 count, then per entry cause / mepc / mstatus), clear its
# source, and return to mepc unchanged (the interrupted instruction hasn't run yet).
irq_entry:
    lui t1, 0x80000
    lw t2, 0x110(t1)
    slli t2, t2, 2
    add t2, t2, t1
    sw t0, 0x120(t2)        # cause
    csrr t0, mepc
    sw t0, 0x160(t2)        # mepc
    csrr t0, mstatus
    sw t0, 0x1A0(t2)        # mstatus at entry
    lw t0, 0x1F0(t1)        # vector used (0 in direct mode), then clear it
    sw t0, 0x220(t2)
    sw zero, 0x1F0(t1)
    lw t2, 0x110(t1)
    addi t2, t2, 1
    sw t2, 0x110(t1)
    csrr t0, mcause
    andi t0, t0, 0x1f
    li t2, 3
    beq t0, t2, clr_msip
    li t2, 7
    beq t0, t2, clr_mtip
    lui t2, 0x40000         # 11, external: consume the UART byte
    lw t2, 0(t2)
    sw t2, 0x1E0(t1)
    j trap_done
clr_msip:
    lui t2, 0x2000          # CLINT msip
    sw zero, 0(t2)
    j trap_done
clr_mtip:
    lui t2, 0x2004          # CLINT mtimecmp = all ones
    li t0, -1
    sw t0, 4(t2)
    sw t0, 0(t2)

trap_done:
    lw t0, 0(sp)
    lw t1, 4(sp)
    lw t2, 8(sp)
    addi sp, sp, 12
    mret

main_entry:
    call main
_exit:
    li a1, 0x10000000
    sw a0, 0(a1)
