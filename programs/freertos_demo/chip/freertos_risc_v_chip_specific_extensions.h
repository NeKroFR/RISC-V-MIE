/*
 * freertos_demo's chip extension for the FreeRTOS RISC-V port (replaces the stock
 * RISCV_MTIME_CLINT_no_extensions one, which it otherwise matches).
 *
 * mte_ctrl (CSR 0x7CB) is part of each task's context: saved and cleared on every trap
 * entry, restored before mret. Tasks start with it at 0 (pxPortInitialiseStack zeroes the
 * extra words) and turn MTE on for themselves.
 *
 * Handlers (the tick, the port's mtimecmp update) run untagged. Before the core stripped
 * tags only from upper-half (DMEM) addresses, this was also needed for the CLINT: its
 * 0x0200_xxxx addresses lost bit 25 with MTE on and landed on IMEM.
 */
#ifndef __FREERTOS_RISC_V_EXTENSIONS_H__
#define __FREERTOS_RISC_V_EXTENSIONS_H__

#define portasmHAS_SIFIVE_CLINT           1
#define portasmHAS_MTIME                  1
#define portasmADDITIONAL_CONTEXT_SIZE    2 /* even, for 16-byte stack alignment: mte_ctrl and a pad word */

.macro portasmSAVE_ADDITIONAL_REGISTERS
    addi sp, sp, -( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )
    csrrw t0, 0x7CB, zero       /* mte_ctrl: read and turn MTE off for the handler */
    sw t0, 1 * portWORD_SIZE( sp )
.endm

.macro portasmRESTORE_ADDITIONAL_REGISTERS
    lw t0, 1 * portWORD_SIZE( sp )
    csrw 0x7CB, t0
    addi sp, sp, ( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )
.endm

#endif /* __FREERTOS_RISC_V_EXTENSIONS_H__ */
