# Performance report (2026-12-08)

Baseline: `devdocs/perf/BASELINE.md` (commit `01f8d93`). Goal: faster without weakening any
MIE primitive. Every change below kept `make test` green (21 programs + QARMA KAT + 49/49
upstream riscv-tests, SVAs on), had no `make bench` regression, and did not lengthen the
whole-core critical path.

## Before / after

### Logic depth (2-input gate levels, relative, not ns)

| metric | baseline | now |
|---|---:|---:|
| **Whole core, ks-fast** (KS adders + `abc -fast`, the metric to optimize against) | **82** | **62** (−24%) |
| Whole core, security tied off, ks-fast | 54 | 52 |
| Security stack's share of the critical path | +28 | +10 |
| Whole core, default abc + KS adders | 102 | 89 |
| Whole core, default abc + ripple (legacy) | 117 | 102 |
| pc_next → PC (ks-fast) | 74 | 57 |
| mtval (ks-fast) | 82 | 62 |
| Leaf `make synth`: pmp_unit / muldiv_unit | 48 / 121 | 44 / 69 |
| QARMA engine per-cycle depth (ks-fast) | 21 | 38 |
| M-ext engine per-cycle depth (ks-fast) | 13–16 | 24–28 |

### Latency per op (`make opbench`)

| op | baseline | now |
|---|---:|---:|
| ALU / load / store (any security config), IRG/STG/LDG | 1 | 1 |
| PACIA/PACDA/AUTIA/AUTDA | 15 | **7** |
| MUL/MULH*/DIV*/REM* (every operand, incl. ÷0 and INT_MIN/−1) | 34 | **18** (constant-time) |
| trap entry, MRET, genter, gexit, gret | 1 | 1 |

### Cycles per program (`make bench`)

Only the programs that execute PAC/M-ops changed (the bench is UART-print-bound, CPI 1.00):
pac_test 3013 → 2925 (−2.9%), mul_test 8494 → 8350 (−1.7%), stall_trap_test 1995 → 1987.
All others identical. Suite total 69,584 → 69,344; stall cycles 465 → 225.
`scripts/bench_baseline.txt` regenerated with these counts on 2026-12-09 (user-approved).

## Landed

| commit | change |
|---|---|
| `b722100` | (pre-perf WIP) gxf: seal IMEM stores once PROTECT is set (A1) |
| `236a8e9` | riscv-tests: full upstream rv32ui/rv32um (51) vendored, 49 gated in `make test`; env fall-through fix |
| `01f8d93` | tooling: `make synth-top` (whole-core depth per endpoint, feature variants), `opbench`, `profile`, baseline |
| `3d0f76b` | `make equiv`: formal equivalence gate (yosys), mutation-tested |
| `72b03c1` | **C1** one-hot fault merge, trap_val from tiers, exc_valid last into pc_next/CSRs: 82 → 69 |
| `e187604` | **C2** SPRR/APRR applied per PMP entry off the address path: 69 → 62 |
| `2a21548` | **C3** two QARMA steps per cycle: PAC 15 → 7 cycles (KAT + 5000-vector differential) |
| `21a8df3`, `1cd82d6` | **C4** M-ext 2 bits/cycle: 34 → 18 cycles, constant-time; 33-bit hi/lo multiply, parallel radix-4 divide (200k-op differential) |

C1/C2 are proven equivalent to their parents by `make equiv` (all 118 registers matched), so
fault priority and every lock/mask semantic are bit-exact. C3/C4 change timing only; their
outputs were checked bit-identical by differential simulation against the old engines.

## Rejected / not done

- **Early-out MUL/DIV** (leading-zero skip): operand-dependent latency is a timing side channel
  on a security core. Rejected; constant time kept.
- **PAC result cache**: replay/leak risk across key, privilege or G changes. Rejected.
- **Skipping the PAC/M-ext stall when a higher-priority fault is pending**: would put
  `exc_valid` (the latest signal) on the global stall path, lengthening the critical path to
  save cycles only on faulting instructions. Rejected.
- **Precomputing PMP ranges at CSR write (registered)**: unnecessary; C2 gets the gain
  combinationally from CSR flops with no extra state.

## Findings along the way

- abc's default script (used by `make synth`) restructures for area and roughly quadruples adder
  depth (a 32-bit KS adder: 48 levels vs 11 with `-fast`). B3's "1060 → 121" and the leaf
  numbers are dominated by that; use `make synth-top` (ks-fast) for decisions.
- `make equiv` first ran with `-undef`, which made black-box outputs X and every proof vacuous.
  Mutation testing caught it, and it's fixed.
- Coverage gap (closed 2026-12-09 by aprr_test [7]/[8]): no program exercised an APRR **R**-mask on a **load** (a load-side mutation
  of the C2 fast path passed every test; the formal proof still covers C2). Worth a test.
- Known open gap (unchanged, not a perf item): `gxf_ret` is not guarded-only.

## Remaining opportunities (ranked)

1. **Critical path now: address generation (33) + PMP match/first-match (~15) + merge (~8).**
   A dedicated AGU adder (rs1 + I/S-imm, bypassing the ALU op mux and decode) could take a few
   levels off the address; PMP TOR compares could be shared between fetch and data. Est. −3..6.
2. **Three QARMA steps per cycle** (PAC 7 → 5): engine depth ~57, but the AUT output path
   (3 rounds + compare + merge) would likely exceed 62. Measure first.
3. **Radix-16 M-ext** (18 → 10 cycles): ~2× per-cycle depth (~50), still under 62.
4. ~~Add the missing APRR-R-on-load test~~ done 2026-12-09 (aprr_test [7]/[8]).
