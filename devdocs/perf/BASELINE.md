# Performance baseline (2026-12-08, commit `ef5aa4e` + riscv-tests vendoring)

Measured before any performance change. Tools: `make test`, `make bench`, `make synth`
(per leaf), `scripts/synth_top.py` (whole core, new), `scripts/opbench.sh` (op latency, new),
`scripts/profile.sh` (cycle breakdown, new).

## 1. Gates

| Gate | Result |
|---|---|
| `make test` | 23 passed, 0 failed, 4 demos skipped: 21 programs + QARMA KAT + `riscv_tests` (49/49 upstream rv32ui+rv32um, `ma_data`/`fence_i` excluded by design) |
| `make bench` | OK, every program +0% vs `scripts/bench_baseline.txt` |

## 2. Cycles per program and where they go (`scripts/profile.sh`)

| program | cycles | PAC stall | M-ext stall | traps |
|---|---:|---:|---:|---:|
| aprr_selfharden | 3384 | 0 | 0 | 2 |
| aprr_test | 3872 | 0 | 0 | 4 |
| combined_fault | 1668 | 0 | 0 | 4 |
| emte_test | 3346 | 0 | 0 | 3 |
| emte_uaf | 2862 | 0 | 0 | 1 |
| gxf_ppl | 3168 | 0 | 0 | 3 |
| gxf_resume_test | 1310 | 0 | 0 | 2 |
| gxf_test | 6884 | 0 | 0 | 8 |
| ktrr_test | 4213 | 0 | 0 | 1 |
| misalign_test | 1839 | 0 | 0 | 4 |
| mte_tag0_evade | 1708 | 0 | 0 | 3 |
| mte_test | 3689 | 0 | 0 | 0 |
| mte_uaf | 3442 | 0 | 0 | 0 |
| mul_test | 8494 | 0 | 297 (9 ops) | 0 |
| pac_test | 3013 | 154 (11 ops) | 0 | 4 |
| pmp_test | 3612 | 0 | 0 | 10 |
| priv_test | 1991 | 0 | 0 | 7 |
| sprr_flip | 3413 | 0 | 0 | 3 |
| sprr_test | 4135 | 0 | 0 | 4 |
| stall_trap_test | 1995 | 14 (1 op) | 0 | 2 |
| stg_perm_test | 1546 | 0 | 0 | 2 |

CPI is exactly 1.00 outside the PAC and M-ext stalls. Those stalls total 465 cycles, 0.67% of
the suite's 69,584. **The bench programs are UART-print-bound, so cutting PAC/MUL latency can
move `make bench` by at most ~0.7%.** On a single-cycle core the real per-program lever is
cycle time, i.e. the critical path (section 4).

## 3. Latency per op class (`scripts/opbench.sh`, N=64, exact)

| op | cycles |
|---|---:|
| ALU op, lw, sw (security off) | 1 |
| lw, sw with PMP+SPRR+APRR+EMTE on | 1 |
| IRG / STG / LDG | 1 |
| PACIA (sign), AUTIA (auth) | 15 = 1 latch/whitening + 13 rounds + 1 output |
| MUL, MULH, DIV, REMU, DIV small/small, DIV by zero, DIV INT_MIN/-1 | 34 = 1 latch + 32 iterations + 1 output (constant-time) |
| trap entry, MRET | 1 each (round trip ecall + 3-instr handler + mret = 5) |
| genter, gexit | 1 each (round trip = 2) |
| guarded trap entry, gret | 1 each (round trip = 5) |

Trap and GXF transitions waste no cycles. The only stall/trap inefficiency: a higher-priority
fault on a PAC/M-ext instruction still waits out the full stall (B1 gating), which only
happens on faulting paths.

## 4. Logic depth

### Leaf modules (`make synth`, default abc)

| module | depth |
|---|---:|
| alu | 70 |
| muldiv_unit | 121 |
| controller | 11 |
| reg_file | 10 |
| pmp_unit | 48 |
| mte_unit | 27 |

**Caveat found during this baseline:** abc's default script restructures for area and destroys
adder structure. A bare 32-bit adder maps to 62 levels (ripple techmap) or 48 (Kogge-Stone
techmap), against 11 with `abc -g simple -fast` + Kogge-Stone. The leaf numbers above, and B3's
"1060 → 121", are dominated by that artifact. They are kept for continuity only.

### Whole core (`scripts/synth_top.py`, new: first top-level measurement)

`riscv_cpu` now elaborates under yowasp-yosys (via `ys_pp.py` transforms 5–8), is flattened and
gate-mapped, and `scripts/depth.py` reports depth per endpoint. Variants tie CSR outputs to their
disabled values, giving the hardware a core without each feature would have.

Metric `ks-fast` (Kogge-Stone techmap + `abc -g simple -fast`), **the one to optimize against**:

| endpoint | full | PMP+SPRR+APRR+EMTE | PMP+SPRR+APRR | PMP | security off |
|---|---:|---:|---:|---:|---:|
| **longest path (whole core)** | **82** | 81 | 80 | 71 | 54 |
| pc_next → PC | 74 | 71 | 69 | 63 | 46 |
| trap value → mtval | 82 | 81 | 80 | 71 | 54 |
| regfile write-enable | 77 | 74 | 72 | 66 | 49 |
| store byte-enables | 76 | 73 | 71 | 65 | 48 |
| data address (`mem_addr`) | 34 | 34 | 34 | 34 | 31 |

(Default-abc `ks`: full 102 / off 80. `ripple`: full 117 / off 116, where the off number is
muldiv's adder.)

**Critical path (full, 82):** `instr` (opcode bits) → decode → regfile read → ALU add →
`mem_addr` (**34**) → PMP TOR/NAPOT match → first-match priority → SPRR LUT → APRR mask →
load/store fault, with MTE tag compare in parallel → fault-priority merge → `trap_cause_merged`
(**72**) → `trap_val` case-decode on the merged cause (**81**) → `csr.mtval` D (**82**).
`csr.mstatus` D also sits at 82 (exception update). `pc_next` lands at 74.

The security stack adds **+28 levels (+52%)** to the core's critical path: PMP +17,
SPRR/APRR +9, EMTE +1, KTRR/GXF +1. **48 of the 82 levels come after the address.**

Multi-cycle units, depth per cycle (same metric): one QARMA round **21**, one M-ext iteration
**13–16**. Both are far below the 82-level core path.

Note: `instr` and `mem_rdata` are `riscv_cpu` inputs. In a real system the IMEM read before
`instr`, and the DMEM read between `mem_addr` and `mem_rdata`, add to these numbers; they are
outside the core and unchanged by any core change.

## 5. Known open gap (not a perf item)

`gxf_ret` is not guarded-only (see `docs/architecture.md`). Not addressed here.
