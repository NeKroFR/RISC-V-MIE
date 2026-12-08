# TODO

All eight Memory Integrity Enforcement primitives are implemented and verified (see README's
Security Features table): PAC, PMP, KTRR, MTE, EMTE, APRR, SPRR, GXF. Phase V verification is
complete: QARMA-64 KAT (two vectors), per-unit SVA (run under `--assert` on every `make test`),
and a `riscv-tests` conformance subset (`programs/riscv-tests/`, 10/10).

Two external audit passes have run; all findings are fixed (see repo-root `audit-report.md`
and `devdocs/STATE.md`'s decision log): A1/B1 (GXF guarded exceptions + trap stall-gating),
A2 (STG permission check), B2 (full fault-chain SVA), A3/A4 (tag-0 semantics doc + demo),
A5 (second KAT vector + PAC margins), B4 (M-extension + misalignment coverage), B3 (M-ext
made iterative — see below), B5 (`tag_ram` power-on init), T3 (combined-fault priority test,
`programs/combined_fault/`).

B3 (critical path): `make synth` (yowasp-yosys `ltp`) found the combinational M-extension
MUL/DIV in `alu.sv` was the core's critical path by ~20x (1060 gate levels vs the security
stack's 27-49). Fixed by moving RV32M to the iterative `muldiv_unit` on the stall path: core
path 1060 -> 121 (one datapath adder). `make synth` is the repeatable check.

Remaining (environment-limited, not code gaps):

- Vendored the full upstream `rv32ui`/`rv32um` `riscv-tests` suite (51 tests; 49 gated as
  `riscv_tests` in `make test`, 2 excluded by design — see `programs/riscv-tests/vendor/NOTICE.md`).
- Formal STA (real ns / Fmax) on a target PDK or FPGA — needs synthesis+timing tooling and a
  cell library. The relative logic-depth pass (`make synth`) is done and the critical path is
  fixed; nanosecond sign-off is out of scope for this behavioral-sim environment.
