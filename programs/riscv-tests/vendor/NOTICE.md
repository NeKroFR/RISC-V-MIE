# Vendored from riscv-tests

The files in `isa/` (`*.S`, `test_macros.h`) are copied verbatim (byte-for-byte) from
[riscv-software-src/riscv-tests](https://github.com/riscv-software-src/riscv-tests) at
commit `5cb0e0fb635eb5d5507850b5b7b9aaf807bc9040`, and
[riscv/riscv-test-env](https://github.com/riscv/riscv-test-env) (license only — the
environment header itself is *not* vendored; see below). BSD-3-Clause license in
`LICENSE`, Copyright (c) 2012-2015 The Regents of the University of California.

## What is vendored

101 tests. The base set is exactly upstream's `isa/rv32ui/Makefrag` `rv32ui_sc_tests` (43
tests) plus `isa/rv32um/Makefrag` `rv32um_sc_tests` (8 tests):

- `rv32ui`: `simple add addi and andi auipc beq bge bgeu blt bltu bne fence fence_i
  jal jalr lb lbu lh lhu lw ld_st lui ma_data or ori sb sh sw st_ld sll slli slt slti
  sltiu sltu sra srai srl srli sub xor xori`
- `rv32um`: `div divu mul mulh mulhsu mulhu rem remu`

One suite per optional extension, 50 tests. `run.sh` runs the suites of the extensions the
core configuration has:

- `rv32ua` (10): the nine `amo*_w` and `lrsc`
- `rv32uc` (1): `rvc`
- `rv32uzba` (3), `rv32uzbb` (18), `rv32uzbs` (8): all of them
- `rv32uf` (10): all but `ldst`, which tests `flw`/`fsw`; Zfinx has neither

Where upstream's rv32 file is a wrapper around an rv64 one, the rv64 body is what's copied
(as for `rv32ui` below); otherwise the rv32 file is.

The `rv32uf` tests are written for F, with FP registers. On Zfinx the shim
(`../env/riscv_test.h`) maps the `f` registers they name to saved `x` registers, `flw` to
`lw` and the `fmv` moves to `mv`. The test files themselves are unchanged.

Upstream's `isa/rv32ui/*.S` are plain wrappers (`#include "../rv64ui/<name>.S"` with the
RV64U macro redefined to RV32U), so the `rv32ui` bodies are copied from `isa/rv64ui/`
and used directly, exactly as upstream builds them.

Upstream's `isa/rv32um/*.S` are **not** wrappers: they are full RV32-specific tests with
different expected values and extra cases (for example `divu` test 3, the `mulh`/
`mulhsu`/`mulhu` asymmetric-width cases, and the extra `mul`/`mulh`/`mulhu` cases 30-37).
For those eight tests the `isa/rv32um/<name>.S` file itself is vendored, not the
`rv64um` variant, because the `rv64um` bodies test RV64 results and would fail on an
RV32 core for reasons unrelated to the CPU.

`test_macros.h` is upstream's `isa/macros/scalar/test_macros.h`. It previously differed
from upstream in three lines (`li x1, val1` where upstream has `li x1,
MASK_XLEN(val1)`); it has been overwritten with the upstream file and is now identical.

`tests.mk` is the single source of truth for the test list. It is included by the
`Makefile` and parsed by `run.sh`, so the list is no longer duplicated. The suite runs
as a must-pass step (`riscv_tests`) in the root `make test` gate.

## Exclusions

`tests.mk`'s `EXCLUDED` list, with reasons:

- `ma_data`: the core traps on misaligned loads/stores (cause 4/6), a documented design
  choice (audit F8). Upstream's `ma_data` expects misaligned accesses to either succeed
  or be emulated by a trap handler; this environment has no such handler.
- `fence_i`: copies code into `.data` (0x8000xxxx) and `jalr`s there. Under this Harvard
  IMEM/DMEM split a fetch outside IMEM is an instruction access fault (cause 1, audit F12),
  so upstream's flat-memory self-modifying-code test is incompatible with the memory model.

`auipc` used to fail on an env-shim bug, not the instruction: its `.align 3` makes the
linker pad between `.text.init` and `.text`, and `reset_vector` fell through into the zero
pad (illegal, cause 2). `env/riscv_test.h` now jumps to `rvtest_body` instead, and `auipc`
passes.

**Note:** the excluded tests are still built by `make all`; only the pass gate skips them.

## Not vendored: env

`env/p/riscv_test.h` and `env/p/link.ld` are *not* used. Upstream's environment assumes
a single flat memory region and a boot sequence (PMP/SATP/delegation/vector init, an
`MRET` into U-mode) this core doesn't have or need. `../env/riscv_test.h` and
`../env/link.ld` in this directory are a from-scratch replacement providing the same
macro names (`RVTEST_CODE_BEGIN`, `RVTEST_PASS`, `RVTEST_FAIL`, `RVTEST_DATA_BEGIN`, …)
so the vendored `.S` files build unmodified, but targeting this core's actual memory map
(Harvard IMEM/DMEM, `tohost` linker-placed at the EXIT MMIO address) and staying in
M-mode throughout instead of switching to U-mode. See `../env/riscv_test.h`'s header
comment and `devdocs/phases/phase-V-verification.md` for the adaptation notes.

The base build uses `-march=rv32im_zicsr_zifencei` (the optional suites add their extension) so the assembler accepts `fence.i` in
`fence_i.S`; the core decodes FENCE/FENCE.I as a NOP.
