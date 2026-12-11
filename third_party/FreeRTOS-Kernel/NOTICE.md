# Vendored from FreeRTOS-Kernel

The files here are copied verbatim (byte-for-byte) from
[FreeRTOS/FreeRTOS-Kernel](https://github.com/FreeRTOS/FreeRTOS-Kernel), tag `V11.1.0`, commit
`dbf70559b27d39c1fdb68dfb9a32140b6a6777a0`. MIT license in `LICENSE.md`.

## What is vendored

Only what `programs/freertos_demo` builds:

- `tasks.c`, `list.c`, `queue.c`, `include/*.h`
- `portable/GCC/RISC-V/`: `port.c`, `portASM.S`, `portContext.h`, `portmacro.h`
- `portable/GCC/RISC-V/chip_specific_extensions/RISCV_MTIME_CLINT_no_extensions/` (for
  reference: the demo supplies its own extension header, see its `chip/`)

Nothing is modified. To update, copy the same files from a new tag and rerun `make test`.
