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
Perf pass (2026-12-08/09, `devdocs/perf/REPORT.md`): whole-core critical path 82 -> 40 levels
(ks-fast; 78 -> 40 balanced), the security stack now costs +3..5 levels on it (was +28); PAC
15 -> 7 cycles, MUL 34 -> 6, DIV 34 -> 18 (latency opcode-only, constant-time). `make equiv`
(formal equivalence, black boxes cut into shared free inputs since 7cafb5a) gates every
combinational restructure. Note: `make synth`'s default abc inflates adders ~4x; use
`make synth-top` (ks-fast and ks-bal) for timing decisions.

Open (perf follow-ups, ranked in devdocs/perf/REPORT.md):

- SRT divider (18 -> ~10 cycles). Depth: PMP, MTE and KTRR faults all arrive at 32-33, so only a joint
  (e.g. sum-addressed) speedup of all three would shorten the path further.

Remaining (environment-limited, not code gaps):

- Vendored the full upstream `rv32ui`/`rv32um` `riscv-tests` suite (51 tests; 49 gated as
  `riscv_tests` in `make test`, 2 excluded by design — see `programs/riscv-tests/vendor/NOTICE.md`).
- Formal STA (real ns / Fmax) on a target PDK or FPGA — needs synthesis+timing tooling and a
  cell library. The relative logic-depth pass (`make synth`) is done and the critical path is
  measured whole-core by `make synth-top`; nanosecond sign-off is out of scope for this behavioral-sim environment.
