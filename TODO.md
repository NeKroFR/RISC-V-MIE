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

B3 (critical path): RV32M moved off the single-cycle path into the iterative `muldiv_unit`.
Perf pass (2026-12-08, `devdocs/perf/REPORT.md`): first whole-core depth measurement
(`make synth-top`); critical path 82 -> 62 levels (fault merge flattened, SPRR/APRR applied per
PMP entry off the address path), PAC 15 -> 7 cycles, RV32M 34 -> 18 cycles (constant-time),
`make equiv` formal-equivalence gate. Note: `make synth`'s default abc inflates adders ~4x; use
`make synth-top` for timing decisions.

Open (perf follow-ups, ranked in devdocs/perf/REPORT.md):

- Regenerate the bench baseline for pac_test / mul_test / stall_trap_test (faster now; awaiting OK).
- Dedicated AGU adder; 3 QARMA steps/cycle; radix-16 M-ext.
- Add a test for an APRR R-mask on a load (coverage gap found by mutation testing).

Remaining (environment-limited, not code gaps):

- Vendored the full upstream `rv32ui`/`rv32um` `riscv-tests` suite (51 tests; 49 gated as
  `riscv_tests` in `make test`, 2 excluded by design — see `programs/riscv-tests/vendor/NOTICE.md`).
- Formal STA (real ns / Fmax) on a target PDK or FPGA — needs synthesis+timing tooling and a
  cell library. The relative logic-depth pass (`make synth`) is done and the critical path is
  measured whole-core by `make synth-top`; nanosecond sign-off is out of scope for this behavioral-sim environment.
