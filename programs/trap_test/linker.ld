ENTRY(_start)

MEMORY
{
    IMEM (rx) : ORIGIN = 0x00000000, LENGTH = 64K
    DMEM (rw) : ORIGIN = 0x80000000, LENGTH = 64K
}

SECTIONS
{
    .text : {
        KEEP(*(.text.start))    /* force _start first */
        *(.text*)
    } > IMEM

    .data : {
        _data_start = .;
        /* 0x80000000-0x800003FF is reserved for fixed-address test words: the trap mailbox that
           start.s and main.c share (0x80000100-0x8000010F: mcause, M-mode return, mtval, ...)
           and scratch targets such as 0x80000200. Without the gap, .rodata/.sbss landed there
           and a trap overwrote program data. */
        . = . + 0x400;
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

    _stack_top = ORIGIN(DMEM) + LENGTH(DMEM);   /* 0x80010000 */
}
