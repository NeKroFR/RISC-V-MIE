# Performance report (2026-12-08 / 09; FPU pass 2026-12-17)

Baseline: `devdocs/perf/BASELINE.md` (commit `01f8d93`). Goal: faster without weakening any
MIE primitive. Every change below kept `make test` green (now 22 programs + QARMA KAT + the
muldiv C-model test + 49/49 upstream riscv-tests, SVAs on), had no `make bench` regression, and did not lengthen the
whole-core critical path on the two structural metrics (ks-fast, ks-bal).

## Before / after

### Logic depth (2-input gate levels, relative, not ns)

`make synth-top` mappings: **ks-fast** (Kogge-Stone adders + `abc -fast`, tracks the RTL's own
structure) and **ks-bal** (same plus AIG `balance`, i.e. the reassociation any timing-driven
tool does; added 2026-12-09). A real gain should show on both. `ks` / `ripple` use abc's
default area-oriented script and are kept for continuity (they wobble by ±2).

| metric | baseline | now |
|---|---:|---:|
| **Whole core, ks-fast** | **82** | **40** (−51%) |
| **Whole core, ks-bal** | **78** | **40** (−49%) |
| Whole core, security tied off (ks-fast / ks-bal) | 54 / 50 | 37 / 37 |
| Security stack's cost on the critical path (ks-fast / ks-bal) | +28 / +28 | +3 / +5 |
| Whole core, default abc + KS adders | 102 | 70 |
| Whole core, default abc + ripple (legacy) | 117 | 81 |
| Data address ready (ks-fast) | 34 | 19 |
| pc_next → PC (ks-fast) | 74 | 37 |
| mtval (ks-fast) | 82 | 37 |
| Leaf `make synth` (yowasp-yosys; ripple adders): pmp_unit / muldiv_unit | 48 / 121 | 40 / 100 |
| QARMA engine per-cycle depth (ks-fast) | 21 | 37 |
| M-ext per-cycle depth (ks-fast): multiply tree (from the regfile) / divide | 13–16 | 35 / 33 |

### Latency per op (`make opbench`)

| op | baseline | now |
|---|---:|---:|
| ALU / load / store (any security config), IRG/STG/LDG | 1 | 1 |
| PACIA/PACDA/AUTIA/AUTDA | 15 | **7** |
| MUL/MULH/MULHSU/MULHU (every operand) | 34 | **2** |
| DIV/DIVU/REM/REMU (every operand, incl. ÷0 and INT_MIN/−1) | 34 | **9** |
| trap entry, MRET, genter, gexit, gret | 1 | 1 |

Latency depends only on the opcode (public), never on operand values: no early termination.

### Cycles per program (`make bench`)

The bench is UART-print-bound (CPI 1.00 outside PAC/M-ext stalls), so only the programs that
execute PAC/M-ops moved: pac_test 3013 → 2925 (−2.9%) and stall_trap_test 1995 → 1987 at
C10, mul_test 8494 → 8249 (−2.9%) by C18. Counts also grew for reasons outside perf: aprr_test
runs two more test cases (below), and every program got the startup `.sbss` zeroing and
reserved test words (`00e3198`, `997ed9b`). `scripts/bench_baseline.txt` was regenerated after
each change that moved a count, each time logged in STATE.md (user-approved).

## Landed

| commit | change |
|---|---|
| `b722100` | (pre-perf WIP) gxf: seal IMEM stores once PROTECT is set (A1) |
| `236a8e9` | riscv-tests: full upstream rv32ui/rv32um (51) vendored, 49 gated in `make test`; env fall-through fix |
| `01f8d93` | tooling: `make synth-top`, `opbench`, `profile`, baseline |
| `3d0f76b` | `make equiv`: formal equivalence gate (see the soundness fix `7cafb5a` below) |
| `72b03c1` | **C1** one-hot fault merge, exc_valid last into pc_next/CSRs: 82 → 69 |
| `e187604` | **C2** SPRR/APRR applied per PMP entry off the address path: 69 → 62 |
| `2a21548` | **C3** two QARMA steps per cycle: PAC 15 → 7 cycles |
| `21a8df3`, `1cd82d6` | **C4** M-ext 2 bits/cycle: 34 → 18 cycles; 33-bit multiply, parallel radix-4 divide |
| `18f1d84` | bench baseline regenerated after C3/C4 |
| `cf643d6` | aprr_test [7]/[8]: APRR R-mask on loads (closes the coverage gap found by mutation) |
| `20762ce` | **C6** branches on a dedicated comparator (security-off path 52 → 45) |
| `caa8f4e` | **C5** dedicated load/store address adder: 62 → 49 |
| `ff0fbd3` | **C7** QARMA result from a specialized final step pair: 49 → 48 (+8% QARMA cells) |
| `0e00ad9` | synth-top: ks-bal mapping |
| `beef1b0` | **C8** trap_val from the early fault tiers only (mtval 48 → 43) |
| `bf3599b` | **C10** carry-save multiply, 8 steps/cycle: MUL 18 → 6 cycles |
| `7cafb5a` | **equiv soundness fix** (black boxes cut into shared free inputs); all past proofs re-run |
| `67a3530` | **C11 + C13** first-match mux tree in PMP, flat exc_valid, early/late cause split: 48 → 47 (ks-bal 46 → 44) |
| `c2ec92d` | **C12** fetch-side PMP check restructured like the data side: 47 → 42 (ks-bal 44 → 41) |
| `33ae772` | bench baseline regenerated after C10 |
| `daada16` | **C14** explicit per-register CSR write enables, `exc_valid` last: 42 → 40 (ks-bal 41 → 40) |
| `ee463a5` | **C15** radix-16 divide (15 multiples compared in parallel): DIV 18 → 10 cycles, +6.4k cells |
| `152a8c5` | **C16** Wallace-tree multiply: MUL 6 → 3 cycles, +5.9k cells (muldiv 9.5k → 15.4k), path unchanged (40 / ks-bal 40) |
| `c4ea2d2` | **C17** multiply tree moved into the issue cycle, signed (Baugh-Wooley) partial products: MUL 3 → 2 cycles, area ~same (15.6k), path unchanged (40 / ks-bal 40) |
| `623ae29` | **C18** first divide digit in the start cycle (remainder 0 there: a 4-bit table lookup): DIV 10 → 9 cycles, +0.3k cells, path unchanged (40 / ks-bal 40) |

**How each change was verified.** Combinational restructures (C1, C2, C5, C6, C8, C11–C14) are
proven equivalent to their parent by `make equiv` (every register and output; fault priority
and lock/mask semantics bit-exact), each with a mutation that the proof must reject. C5 changes
the address on non-memory cycles, where it is a don't-care; the proof covers an `is_memop ? agu
: alu` variant, plus an SVA. C8/C13 change internal wires only on cycles where nothing reads
them (`NOMATCH`). Timing changes (C3, C4, C7, C10) were checked bit-identical by differential
simulation against the previous engine (QARMA 20,000 vectors + KAT; M-ext 200,000 ops incl.
edge operands), with constant latency. C15 to C18 were checked against a C model of RV32M
(3.5M to 5.5M ops each: exhaustive small operands, all pairs of 217 edge values, random, resets
mid-op, exact latency on every op), on the RTL and on yosys gate netlists (2.8M to 4.0M ops).
They change only `muldiv_unit.sv`, ports unchanged, and the rest of the core is proven
untouched: `make equiv` of `2b44e55` (C18 plus operand isolation) against `010f202` (before
C16) with `muldiv_unit` black-boxed is EQUIVALENT (125/125 registers, 2712 points). That test
now runs in `make test` (`sim/verilator/muldiv/`).

## The `make equiv` soundness bug (found and fixed 2026-12-09)

While mutation-testing C13, a deliberately wrong gate (PMP-store vs MTE priority swapped)
"proved" equivalent, although the `combined_fault` program rejects it in simulation. Probes
confirmed it: forcing MTE's fault to 0, or dropping rd1 from the address, also "proved"
equivalent. The black-boxed modules (register file, MTE, QARMA, M-ext) stayed in the netlist
and their outputs were not free variables in the proof, so **every proof before `7cafb5a` only
covered those outputs at fixed values**. The fix cuts each box into primary inputs/outputs
named by instance and port, and the script now fails unless both sides expose identical inputs.
All three probes now fail, and C1, C2, C5, C6 and C8 were re-proven with the fixed tool, each
against its parent: all hold. Until then those commits were backed by the full test suites and
reference-model asserts; the "formally proven" claim was overstated.

## Independent review (2026-12-09, after C14)

Two fresh reviewers (no access to my reasoning, only the code and the rules) checked the
whole pass from `01f8d93` to `daada16`:

- **Combinational restructures, end to end.** HEAD proven equivalent to the pre-perf core
  `01f8d93` in one proof (118/118 registers, 2147/2147 points), with the AGU reverted to
  `alu_result` (its non-memory don't-care was checked by hand: every consumer of the address is
  gated by the op) and `trap_val` un-matched. This covers the whole chain, including the commits
  whose own per-commit proofs predate the equiv fix. A mutant without the APRR lock was rejected.
- **Timing engines.** muldiv: 2,001,568 ops against a C RV32M model (all edge-value pairs,
  back-to-back, ~40k mid-op resets): 0 errors, latency exactly 6 / 18. QARMA: 300,000 vectors
  against the pre-perf engine, inputs and keys changed mid-op, back-to-back sign/auth: 0
  mismatches, 7 cycles. CPU handshakes: no double start, no stale valid.
- **No regression found.** Follow-ups landed:
  - the constant-latency property is now an SVA (shadow counter vs the documented 6/18);
  - a pre-existing bug the review surfaced: a refused UART load (e.g. PMP-denied U-mode)
    still consumed the RX byte. The core now exports a load-commit strobe `mem_re`
    (`programs/uart_rx_test`);
  - writing that test exposed a test-harness bug: the trap mailbox at `0x80000100` overlapped
    program data in 21 programs (truncated strings, one printed pass count; no verdict
    affected). linker.ld now reserves DMEM `0x000-0x3FF`;
  - `make equiv-selftest`: 10 known-bad mutants (each black box's outputs, fault priority,
    locks, a GXF wall) must be rejected by `make equiv`, so the soundness bug can't come back
    silently.

## FPU pass (2026-12-17)

`fpu_unit.sv` (Zfinx) rewritten for latency; the core's path didn't move.

| op | first version | now |
|---|---:|---:|
| FADD / FSUB / FMUL / fused forms | 7 | **5** |
| FDIV / FSQRT | 19 | **9** |
| FCVT.W[U].S | 4 | **2** |
| FCVT.S.W[U] | 5 | **3** |
| sign injection, min/max, compares, class | 2 | 2 |

Depth: full 53/52, max 55/54, both unchanged. Cells: full 132,089 to 134,212 (+1.6%), max 148,793
to 150,649 (+1.2%). Latency still depends only on the opcode.

- The start cycle does work instead of only latching: exponent arithmetic (carry-save), the
  integer's magnitude, the float-to-integer shift, the divide/root operand normalisation. The
  operands are isolated by an early `sel` from the opcode bits, so this stays off the critical path.
- The addend is aligned beside the product tree, then product and addend meet in one 3-input add.
- Divide and square root: two radix-4 digits a cycle (was one 2-bit digit), and the last cycle
  shifts the quotient into its final (possibly subnormal) place.
- The result is combinational on the valid cycle: no result register to fill first.

Checked by: 89,100,224 operations against the host's floating point and 13,251,649 against a
separate integer-only reference (independent review), 0 errors in result, flags or latency; 30
deliberate bugs in the unit and 19 in its decode and CSRs, all caught; upstream's `rv32uf` tests; the
Zfinx-off build proven equal to the commit before Zfinx (3633/3633).

## Rejected / not done

- **Early-out MUL/DIV** (leading-zero skip): operand-dependent latency is a timing side channel.
- **PAC result cache**: replay/leak risk across key, privilege or G changes.
- **Skipping the PAC/M-ext stall when a higher-priority fault is pending**: puts `exc_valid` on
  the global stall path, lengthening the critical path to save cycles only on faulting ops.
- **C9, fused add-compare for PMP TOR / KTRR ranges** (carry-save `a + b − c`, so the compare
  runs beside the address add): built, proven equivalent and 2M-case checked, but **no gain**.
  PMP's limiting match was NAPOT/NA4 equality, not TOR; the fused 34-bit carry chain is about as
  deep as add-then-compare under KS; and the extra carry-out slowed the shared adder by 2 levels.
  Reverted.
- **Three QARMA steps per cycle** (PAC 7 → 5): its per-cycle depth (~55) would exceed the core's
  path (now 41–42) and become the critical path. Folding step 2 into the start cycle doesn't
  save a cycle (13 steps still need 7 cycles at ≤2 full rounds per cycle).

## Findings along the way

- abc's default script (used by `make synth`) restructures for area and roughly quadruples
  adder depth; use `make synth-top` (ks-fast and ks-bal) for decisions.
- `make equiv` first ran with `-undef` (proofs vacuous, caught by mutation), then had the black-box
  bug above. Mutation-test any proof you rely on.
- The `gxf_ret` gap is closed (2026-12-09, user-requested): it joined the guarded-only set
  (defence in depth; it only ever holds the kernel's own genter site, so nothing confidential).

## Remaining opportunities (ranked)

1. ~~**CSR-file write enables**~~ done (C14, 42 → 40). ~~**Joint PMP/MTE/KTRR redesign**~~ measured
   and rejected: an oracle that gives every security check its address for free reaches only
   38, so sum-addressed compares could win at most 2 levels (a real version maybe 1) while
   rewriting the most security-critical logic; a precomputed MTE tag check made it worse (41).
2. ~~**Divide**~~ done (C15, C18): radix-16 restoring, 18 → 9 cycles; the start cycle does the first
   digit too (C18). SRT was the alternative; with its
   normalisation and correction cycles it would have landed at ~14-16 cycles.
   ~~**Multiply**~~ done (C16, C17): Wallace tree, 6 → 2 cycles. The tree runs in the issue cycle
   straight from the regfile (35 levels; signed partial products, so no negate first) and the
   next cycle adds. One cycle is out of reach: tree and add together came to 50 levels.
   Radix-4 Booth would halve the tree's area (17 partial products), if area ever matters.
3. Nothing ranked left on depth: the path is a plateau at `exc_valid` + 2..4 on many endpoints,
   and the address-side ceiling is 38 (item 1).
4. **C (Zca) depth, 40 → 53 on full: measured, closed (2026-12-12, design panel item 3).**
   Panel rule: measure an oracle first, build only if it reaches <= 46 on both mappings, and
   accept a real version only with >= 4 levels on both. Experiments (full, ks-fast/ks-bal):
   - Oracle, register indices + AGU immediate from the raw fetch (functionally wrong): 51/47.
   - Oracle, all decode from the raw fetch (`insn = fetch_raw`, expander kept for `illegal`):
     41/40. The ceiling passes the gate, so a real version was tried.
   - Real: `rvc_expand` as a flat one-hot AND-OR with per-bit reduction-OR trees, x identical
     for all 2^32 inputs: standalone 13/13 → 12/11; in the core 53/51 (+138 cells). Fails the
     accept gate. (A `x |=` chain instead of reduction ORs: 30 levels under ks-fast.)
   - Per field, both expanders put every output at 11-13 levels, the opcode bits included: the
     cost is identifying the form (quadrant, funct3 and the 5-bit rd/rs2 zero tests) and the OR
     over its sources, not one slow field. A field-specific fast path (indices, immediate) can't
     skip it either: `mem_addr` follows the AGU ungated, so a pure restructure (provable by
     `make equiv`) needs every field exact for every encoding, illegal ones included.
   - Also tried by a panel reviewer: fast rs1 index + fast AGU immediate (52), parallel
     register reads per candidate index (54).
   Closed at 53. A real recovery needs a predecode bit in IMEM or a fetch register, both
   declined (SoC/FENCE.I change, a pipeline). Profiles that want the clock (mcu, rv32im) leave
   C off (39/37).
