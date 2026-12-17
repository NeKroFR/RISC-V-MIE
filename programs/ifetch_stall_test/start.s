.section .text.start
.global _start
.global main
.global measure
.global t_nop
.global t_mul
.global t_div
.global t_pac
.global t_wfi
.global t_irg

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
# Only fetch faults from measure() land here. A MUL, then a PACIA, on the operands measure()
# left in a1/a2, before anything else: a unit run that the denied word started would still
# be in flight and hand these its result. Then stamp mcycle, record mcause and resume at
# the return point measure() left in the mailbox. Clobbers t0/t1, which measure() owns.
.org 0x100
trap_handler:
    mul  t1, a1, a2
    .insn r 0x0B, 0, 0, t0, a1, a2  # PACIA t0, a1, a2
    sw   t1, 0x114(a3)          # handler MUL result
    sw   t0, 0x110(a3)          # handler PACIA result
    csrr t0, mcycle
    sw   t0, 0x10C(a3)          # cycle stamp
    csrr t0, mcause
    sw   t0, 0x100(a3)          # TRAP_MCAUSE
    lw   t0, 0x104(a3)          # MMODE_RETURN
    csrw mepc, t0
    mret                        # MPP = M (trapped from M)

main_entry:
    call main
_exit:
    li a1, 0x10000000
    sw a0, 0(a1)

# uint32_t measure(uint32_t alias): jump (in M-mode) to alias = 0x8000_0000 | word, which
# faults on fetch (cause 1); returns handler mcycle - pre-jump mcycle. The handler's MUL and
# PACIA take a1 = 0x80001234, a2 = 0x42; a3 is the mailbox base.
measure:
    lui  a3, 0x80000
    li   a1, 0x80001234
    li   a2, 0x42
    la   t0, 1f
    sw   t0, 0x104(a3)
    csrr t0, mcycle
    sw   t0, 0x108(a3)
    jr   a0
1:  lw   a0, 0x10C(a3)
    lw   t0, 0x108(a3)
    sub  a0, a0, t0
    ret

# ---- Fetch targets, reached only through their DMEM alias, so the fetch faults. Each
#      word would stall if it executed (MUL 2, DIV 9, PAC ~7 cycles, WFI until an
#      interrupt, and none is enabled). ----
.p2align 2
t_nop: addi x0, x0, 0
.p2align 2
t_mul: mul  x0, x0, x0
.p2align 2
t_div: div  x0, x0, x0
.p2align 2
t_pac: .insn r 0x0B, 0, 0, x0, x0, x0   # PACIA x0, x0, x0
.p2align 2
t_wfi: wfi
.p2align 2
t_irg: .insn r 0x2B, 0, 0, x0, x0, x0   # IRG x0, x0: steps the tag LFSR if it executes
