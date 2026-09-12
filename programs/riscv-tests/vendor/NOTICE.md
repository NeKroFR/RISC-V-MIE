# Vendored from riscv-tests

The files in `isa/` (`*.S`, `test_macros.h`) are copied verbatim from
[riscv-software-src/riscv-tests](https://github.com/riscv-software-src/riscv-tests)
(`isa/rv64ui/`, `isa/rv64um/`, `isa/macros/scalar/test_macros.h`) and
[riscv/riscv-test-env](https://github.com/riscv/riscv-test-env) (license only — the
environment header itself is *not* vendored; see below). BSD-3-Clause license in
`LICENSE`, Copyright (c) 2012-2015 The Regents of the University of California.

A small representative subset (`add`, `addi`, `beq`, `lw`, `sw`, `lui`, `jal`, `simple`
from `rv32ui`; `mul`, `div` from `rv32um` — the `rv64u*` bodies are used directly, since
`__riscv_xlen`-aware `MASK_XLEN()` in `test_macros.h` already makes them XLEN-portable,
exactly how upstream's own `rv32ui/*.S` work (they just `#include "../rv64ui/*.S"`)),
enough to confirm the RV32IM base under this core's own Verilator flow without vendoring
the full ~48-test suite.

**Not vendored:** `env/p/riscv_test.h` and `env/p/link.ld`. Upstream's environment assumes
a single flat memory region and a boot sequence (PMP/SATP/delegation/vector init, an
`MRET` into U-mode) this core doesn't have or need. `../env/riscv_test.h` and
`../env/link.ld` in this directory are a from-scratch replacement providing the same
macro names (`RVTEST_CODE_BEGIN`, `RVTEST_PASS`, `RVTEST_FAIL`, `RVTEST_DATA_BEGIN`, …) so
the vendored `.S` files build unmodified, but targeting this core's actual memory map
(Harvard IMEM/DMEM, `tohost` linker-placed at the EXIT MMIO address) and staying in
M-mode throughout instead of switching to U-mode. See `../env/riscv_test.h`'s header
comment and `devdocs/phases/phase-V-verification.md` for the adaptation notes.
