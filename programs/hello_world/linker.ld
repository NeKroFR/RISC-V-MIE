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
        *(.srodata*)
        *(.data*)
        *(.sdata*)
        _data_end = .;
    } > DMEM

    /* Small-data .sbss (gcc puts pass_count/fail_count there) belongs inside the zeroed range;
       as an orphan section it landed after _bss_end and start.s never cleared it. Both bounds
       are word-aligned: start.s zeroes with sw and stops on an exact match. */
    .bss : {
        . = ALIGN(4);
        _bss_start = .;
        *(.sbss*)
        *(.bss*)
        *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } > DMEM

    _stack_top = ORIGIN(DMEM) + LENGTH(DMEM);   /* 0x80010000 */
}
