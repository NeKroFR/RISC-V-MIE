/* riscv-tests environment linker script for RISC-V-MIE's memory map:
   IMEM 0x00000000 (64 KiB), DMEM 0x80000000 (64 KiB), EXIT MMIO 0x10000000.
   .tohost is placed exactly at EXIT_ADDR so RVTEST_PASS/FAIL's `sw TESTNUM, tohost`
   *is* Top.sv's exit mechanism -- no memory needs to actually back that address. */
ENTRY(_start)

MEMORY
{
    IMEM (rx) : ORIGIN = 0x00000000, LENGTH = 64K
    DMEM (rw) : ORIGIN = 0x80000000, LENGTH = 64K
}

SECTIONS
{
    .text : {
        KEEP(*(.text.init))
        *(.text*)
    } > IMEM

    .tohost 0x10000000 (NOLOAD) : {
        *(.tohost)
    }

    .data : {
        _data_start = .;
        *(.rodata*)
        *(.data*)
        _data_end = .;
    } > DMEM

    .bss : {
        _bss_start = .;
        *(.bss*)
        *(COMMON)
        _bss_end = .;
    } > DMEM

    _stack_top = ORIGIN(DMEM) + LENGTH(DMEM);
}
