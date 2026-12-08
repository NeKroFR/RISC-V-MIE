# STATE — resume point

**Update this file at the end of every session.** It is the single source of truth for
"where are we." A new session reads this first.

## Cursor

- **Current phase:** All actioned audit findings done — A1/B1, A2, B2, A5, A3, A4, **B4 (M-ext + misalign coverage)**. Nothing BLOCKED. Remaining audit items are either judgment/no-op (see below) or need external tooling (network) not available here.
- **Next task:** None mandatory. `make test` 21/21. Only leftover from audit-report.md: true upstream riscv-tests vendoring (needs network) and B3 (synthesis/timing — needs synth tooling); both environment-limited, not code gaps.
- **Baseline:** last green = 19/19 self-checking tests (`gxf_resume_test`, `stall_trap_test`, `stg_perm_test` added); `make bench` clean (B2 is SVA-only, cycle-neutral). QARMA KAT + `--assert` SVA + riscv-tests 10/10 all green.
- **Last-good commit:** B2 commit on branch `continuation/phase-0-infra`, not pushed. Prior: `a91b099` (A2), `fe08d29` (phase 6 + B1), `da4b013` (F1-F12).

## Feature status

| Feature | Phase | Status |
|---|---|---|
| PAC | — | ✅ done (pre-existing) |
| PMP | — | ✅ done (pre-existing) |
| KTRR | — | ✅ done (pre-existing) |
| Test runner | 0 | ✅ done |
| `mie_pkg` + fault-chain rewrite + `result_src` widen + addr strip | 0 | ✅ done |
| CI + cycle-count benchmark gate | 0 | ✅ done |
| MTE | 1 | ✅ done |
| EMTE | 2 | ✅ done |
| APRR | 3 | ✅ done |
| SPRR | 4 | ✅ done |
| GXF | 5 | ✅ done |
| QARMA KAT + SVA + riscv-tests | V | ✅ done (KAT fixed and passing this session) |

## Task ledger (Phase 0)

- [x] `0.1` local test runner `scripts/run_tests.sh` + `make test` — DONE, verified 5/5 green
- [x] `0.2` sim `build` target (build model once, rerun per program) — DONE
- [x] `0.3` `src/rtl/mie_pkg.sv` — cause/CSR localparams + shared functions — DONE
- [x] `0.4` fault-chain rewrite in `riscv_cpu.sv` — named priority ladder, behavior-identical — DONE
- [x] `0.5` widen `result_src` 3→4 bits (controller + riscv_cpu mux) — DONE
- [x] `0.6` data-address strip wire `data_addr_eff` (identity when MTE disabled) — DONE
- [x] `0.7` `make test` still 5/5 green → commit `refactor: mie_pkg + fault chain + result_src` — DONE, verified 5/5 green
- [x] `0.8` CI (`.github/workflows/ci.yml`, apt-installed toolchain, runs `make test` + `make bench`) — DONE, not pushed
- [x] `0.9` cycle-count benchmark harness (`tb.cpp` `[BENCH] cycles=N`, `scripts/bench.sh`, `make bench`/`make bench-regen`, `scripts/bench_baseline.txt`) — DONE, verified regression detection with an injected regression

## Task ledger (Phase 1 — MTE)

- [x] `1.1`–`1.4` CSRs + `mte_unit.sv` + custom-1 decode + `riscv_cpu.sv` wiring — DONE
- [x] `1.5` `programs/mte_test/` — DONE, 11/11 checks pass
- [x] `1.6` `programs/mte_uaf/` (UAF attack demo) — DONE, 3/3 checks pass
- [x] `1.7` docs (`architecture.md` MTE section + module docs, `architecture.d2` re-rendered) — DONE, `make test` 7/7 green, `make bench` clean

## Task ledger (Phase 2 — EMTE)

- [x] `2.1`–`2.2` `mte_unit.sv` sync/poison/strict compare + fault-chain wiring (cause 25) — DONE
- [x] `2.3` `programs/emte_test/` — DONE, 8/8 checks pass
- [x] `2.4` `programs/emte_uaf/` (sync UAF, corruption blocked) — DONE, 5/5 checks pass
- [x] `2.5` docs (`architecture.md` EMTE subsection) — DONE, `make test` 9/9 green, `make bench` clean

## Task ledger (Phase 3 — APRR)

- [x] `3.1`–`3.3` `aprr` CSR + `pmp_unit.sv` mask/overlay + fault-chain wiring (cause 26) — DONE
- [x] `3.4` `programs/aprr_test/` + `programs/aprr_selfharden/` — DONE, 9/9 + 4/4 checks pass
- [x] `3.5` docs (`architecture.md` APRR section, `architecture.d2` re-rendered) — DONE, `make test` 11/11 green, `make bench` clean

## Task ledger (Phase 4 — SPRR)

- [x] `4.1`–`4.3` `sprr` CSR + `pmp_unit.sv` LUT remap (feeds APRR) + fault-chain wiring — DONE
- [x] `4.4` `programs/sprr_test/` + `programs/sprr_flip/` — DONE, 9/9 + 5/5 checks pass
- [x] `4.5` docs (`architecture.md` SPRR section, `architecture.d2` re-rendered) — DONE, `make test` 13/13 green, `make bench` clean

## Task ledger (Phase 5 — GXF)

- [x] `5.1`–`5.3` `G`/MPG + `gxf_vec`/`gxf_ret`/`gxf_ctrl` CSRs + `genter`/`gexit` decode and redirect — DONE
- [x] `5.4` `programs/gxf_test/` + `programs/gxf_ppl/` — DONE, 13/13 + 6/6 checks pass
- [x] `5.5` docs (`architecture.md` GXF section + privilege-modes MPG note, `architecture.d2` re-rendered) — DONE, `make test` 15/15 green, `make bench` clean

## Task ledger (Phase V — verification)

- [x] `V.0` local test runner — DONE (Phase 0.1)
- [x] `V.1` QARMA KAT — DONE. Testbench (`sim/verilator/kat/`) passes; 9 total real cipher bugs found and fixed across two passes in `qarma64.sv` (7 from paper-reading, 2 more — the central construction's step-9 round shape and the `omega` bit convention — pinned down by cross-checking a third-party reference implementation). Wired into `make test` as the first step.
- [x] `V.2` per-unit SVA — DONE. `mte_unit.sv` (STG-write-lands, sync/async mutual exclusion, reserved-tag invariant), `pmp_unit.sv` (immediate asserts — no clk in this module — for APRR-only-subtracts and perm_overlay-implies-raw-would-allow), `csr_unit.sv` (ktrr_lock/aprr/sprr/gxf_protect one-way-lock invariants, `G` rise/fall causes), `riscv_cpu.sv` (MTE strip invariant, genter->PC redirect, guarded-CSR-gate-actually-blocks, fault-chain top-priority sanity). `--assert` added to `sim/verilator/Makefile`, so this runs on every `make test`/`make bench`, not as a separate opt-in step.
- [x] `V.3` riscv-tests adapter — DONE. Vendored a 10-test subset (BSD-3-Clause, `programs/riscv-tests/vendor/`), wrote a from-scratch `env/riscv_test.h`+`link.ld` (tohost placed at EXIT MMIO, stays M-mode, no PMP/SATP/delegation boilerplate needed). All 10 pass first try (`programs/riscv-tests/run.sh`). Standalone, not in `make test`/CI.

## Decision log

Record every design choice made autonomously (so the human can audit later). Format:
`YYYY-MM-DD  <decision>  — <why>`.

- 2026-07-04  Test runner parses `[EXIT] return value R` instead of adding a `dpi_exit` DPI call — non-invasive, no RTL change, `R` already equals `fail_count`.
- 2026-07-04  MTE pointer tag lives in bits [27:24], stripped from the effective data address — only genuinely-slack bits that don't collide with the `0x8` DMEM base. (Pending build; see phase-1.)
- 2026-07-04  Custom exception causes: MTE sync=25, APRR/SPRR overlay=26; GXF misuse reuses illegal=2. All ≤31 → merged cause bus stays 5 bits (no widening).
- 2026-07-04  APRR/SPRR add no instructions (CSR overlays only); custom-3 `0x7B` stays free.
- 2026-07-04  GXF modeled as an orthogonal `G` flag + guarded-only CSRs (opt-in `PROTECT`), not a third privilege mode; GPRs not banked.
- 2026-09-11  Architecture rediscussion (core microarch + feature mapping + repo process) confirmed all prior autonomous defaults — see below.
- 2026-09-11  Core stays single-cycle + generalized `stall` (no pipeline). All 5 features are synchronous; pipelining buys nothing here and is high blast-radius for a security-teaching core.
- 2026-09-11  GXF context save/restore stays CSR-only (`gxf_ret` = `{PC,priv}`); no banked GPRs — consistent with the single-cycle decision above.
- 2026-09-11  MTE tag-in-pointer (`[27:24]`) confirmed as a documented concept-preserving simplification of real per-granule tag RAM — call this out explicitly wherever MTE is described (docs + phase-1 spec) so it isn't mistaken for literal ARM MTE.
- 2026-09-11  Async MTE polled-sticky-CSR reporting confirmed; phase-1 demo must make the non-blocking nature legible (fault visible only on a later poll/instruction, not immediately).
- 2026-09-11  devdocs/ pattern (tool-agnostic markdown, no CLAUDE.md/AGENTS.md dependency) confirmed as the LLM-facing interface. Gap closed via CI (Phase 0 follow-up): `make test` red fails the build, wiring the loop discipline mechanically instead of by convention alone.
- 2026-09-11  Verilator errors out on unused `localparam`s inside a package under `-Wall` (all Phase 1-5 CSR addrs are pre-declared in `mie_pkg` but not yet referenced) — added `-Wno-UNUSEDPARAM` to `sim/verilator/Makefile`, matching the existing suppression style for `UNUSEDSIGNAL`/`CASEINCOMPLETE`.
- 2026-09-11  Benchmark = cycle-count regression only (not a ported suite, not attack-demo tracking — those can be added later if wanted). `tb.cpp` already had an unused `cycles` counter; just print it, no new RTL. Threshold 5%, blocking (not informational) in both `make bench` and CI — a silent perf regression is exactly the kind of thing an autonomous loop could otherwise miss. `make bench-regen` is the only sanctioned way to move the baseline, and doing so must be logged here.
- 2026-09-11  CI installs the toolchain via `apt` (`gcc-riscv64-unknown-elf` + `verilator`, same packages as this dev machine) rather than a Docker image — simplest option that matches local exactly; revisit only if install time becomes a real problem. Workflow created on branch `continuation/phase-0-infra`, not pushed (per instruction: everything this session stays local).
- 2026-09-11  Verilator elaborates source files in command-line order, and `csr_unit.sv` (c) sorts before `mie_pkg.sv` (m) alphabetically, so `import mie_pkg::*` failed to resolve. Fixed by listing packages first in `sim/verilator/Makefile`'s `V_SOURCES` regardless of alphabetical order — any future `*_pkg.sv` should be added to `V_PKGS` there.
- 2026-09-11  `mte_unit`'s internal LFSR resets to `32'd1`, matching `mte_seed`'s CSR reset value (not an arbitrary `0xFFFFFFFF`) — keeps IRG deterministic and consistent with the documented default before any reseed.
- 2026-09-11  MTE ops (`IRG`/`STG`/`LDG`) read the pointer via `alu_result` (i.e. `rd1+rd2`) exactly like the phase spec says, which only works if `rs2=x0`; documented as a hard convention in the test idiom and `architecture.md`, same pattern PAC already uses for pinning operands.
- 2026-09-11  `mte_status`'s software-write path and the hardware `tag_async_set` latch share one `always_ff` as mutually-exclusive `if/else-if` branches (not two always blocks) — safe because a load/store (sets the flag) and a CSR op (clears it) can never be the same instruction on this single-issue core, so there's no real race, just clean single-driver RTL.
- 2026-09-11  EMTE's precise-fault semantics (corrupting write never lands) needed zero new RTL beyond wiring `tag_sync_fault` into `trap_cause_merged` — the existing `reg_write & ~trap_taken` / `is_store & ~trap_taken` gating (already there for PMP/KTRR/PAC) suppresses the faulting instruction's side effect automatically since `trap_taken` is combinational in the same cycle. Verified by `emte_uaf` reading the target address back through an untagged "canary" pointer.
- 2026-09-11  Retroactively changed `mte_unit`'s `IRG` to also skip tag `0xF` (not just `0`) once EMTE reserved `0xF` for poison — otherwise a random legitimate color had a 1/16 chance of being born already-poisoned. Non-breaking for Phase 1's tests (they only asserted nonzero).
- 2026-09-11  APRR's `aprr` write logic in `csr_unit.sv` originally computed the locked-tighten branch as `{1'b1, aprr[11:0] & csr_new_val[11:0]}` intending bit31=LOCK — but concatenation places that `1'b1` at bit 12 of the zero-extended 32-bit result, not bit 31. `aprr_test`'s lock-then-widen-attempt check caught it (readback had bit12 set, bit31 clear). Fixed to `32'h8000_0000 | (aprr[11:0] & csr_new_val[11:0])`.
- 2026-09-11  Confirmed (matches "keep the current structure" in the phase spec): APRR only affects M-mode's own access on a PMP entry that is **also locked** (L=1) — on an unlocked entry M-mode already ignores R/W/X entirely by this PMP model's pre-existing design, so masking R/W/X there changes nothing. For U-mode, APRR always applies (U-mode already respects every entry). `aprr_test`/`aprr_selfharden` both lock the PMP entry they exercise from M-mode; the fetch-fault case uses U-mode instead, where locking isn't needed.
- 2026-09-11  SPRR's `perm_overlay` needed zero changes from Phase 3 — it was already defined as "final eff-based fault but raw-PMP-based fault says no," which is agnostic to *which* overlay (SPRR remap, APRR mask, or both) caused the difference. Composition order (`PMP match -> SPRR remap -> APRR mask -> compare`) is literally the order the two remap steps are chained in `pmp_unit.sv`.
- 2026-09-11  SPRR's LOCK (b30) is plain write-once (whole register freezes), unlike APRR's monotonic-AND-tighten (b31) — a remap table isn't a permission mask, so "can only narrow further" doesn't have an obvious meaning for it; matches the phase spec's "LOCK freezes (write-once)" language directly, no ambiguity to resolve here.
- 2026-09-11  **QARMA KAT (Phase V.1) found the pre-existing `qarma64.sv` (predates this continuation, from the original `PAC (QARMA cipher)` commit) does not match the paper's own published test vector.** Confirmed against `docs/2016-444.pdf` section-by-section: (1) MixColumns used a plain XOR matrix (`circ(0,1,1,1)`) instead of the paper's actual `M=Q=M4,2=circ(0,ρ,ρ²,ρ)` (per-nibble-rotation circulant); (2) the tweak update was missing its per-cell 4-bit LFSR entirely (applied to cells `{0,1,3,4,8,11,13}` after the `h` permutation — only the permutation was implemented); (3) `k1` was computed as `omega(k0)` instead of the paper's `k1=k0` (plain copy); (4) the "short round" (`i=0`) only skipped MixColumns, not ShuffleCells too, on both forward and backward loops (spec: "omits the ShuffleCells and MixColumns operations"); (5) the central construction (`docs/2016-444.pdf` Figure 3, steps 7-9) needs 3 distinct stages (`R(IS,w1+T)`, the reflector, `R(IS,w0+T)`) — the original code conflated this into 2 differently-shaped stages using the wrong key (`k0`+a stray round constant instead of `w1`/`w0`/`k1`); (6) the backward loop used `k1` instead of `k0` and omitted the `α` constant (`C0AC29B7C97C50DD`) entirely; (7) the backward loop's short-round index was inverted (skipped at the *first* backward iteration instead of the *last*, i.e. `i=4` instead of `i=0`).
- 2026-09-11  **All 7 bugs above were fixed in `qarma64.sv` — the KAT still did not pass at that point.** Cross-validated the already-correct parts first (S-box σ₀, `ShuffleCells`/`τ`, `InvShuffleCells`/`τ⁻¹`, the `h`/`h⁻¹` tweak permutations all matched the paper exactly, nibble-for-nibble, giving confidence in the cell-indexing convention used throughout). Two formulas remained genuinely uncertain from paper-reading alone: `omega(w0)`'s exact bit convention, and the `M4,2` circulant's row/column orientation. A 64-combination brute-force search over both (plus cell-indexing direction, LFSR bit order, LFSR-before/after-permutation ordering) found no match — **resolved below** by cross-checking a third-party reference instead of continuing to guess blind.
- 2026-09-11  **QARMA KAT now PASSES.** Found `github.com/Phantom1003/QARMA64`, a third-party C reference implementation that itself reproduces the paper's Appendix A.1 vector (verified by compiling and running it standalone) — ported it to Python and diffed against this session's Verilog logic function-by-function instead of continuing to guess from paper prose. Confirmed the `M4,2` matrix orientation and `rho` rotation direction were *already correct* in `qarma64.sv` (so that 64-combination brute force was searching in the wrong two dimensions — its own port of the tweak's inverse-LFSR had an independent transcription bug, `sim/verilator/kat/qarma_search.py` has since been deleted since it's now superseded and would mislead a future reader who assumes it's still accurate). The two real bugs: (1) the paper's Figure 3 algorithm box labels step 9 "R" — same symbol as step 6/forward round — but only a **backward**-shaped round (SubCells → MixColumns → InvShuffleCells → AddTweakey) at that step reproduces the vector; the central construction is forward-round / reflector / backward-round, not two forward rounds around the reflector. (2) `omega(w0)`: rotate right by 1, then XOR `w0`'s original top bit into the rotated result's **bit 0**, not bit 63 (both this session's original fix attempt and the pre-existing code before it had this XOR term on the wrong end). Both fixed, `qarma64.sv`'s header comment rewritten with the full corrected account, KAT wired into `make test` (`scripts/run_tests.sh` runs it first) since it now belongs in the must-pass gate the phase spec always asked for. 16/16 `make test`, `make bench` clean (no cycle-count change — same 15-cycle schedule, only the computed values changed).
- 2026-09-11  SVA (V.2) added as `assert property`/immediate `assert` statements directly inside the existing modules rather than a separate `bind`-based checker file — simpler, and matches this codebase's preference for locality over indirection. `pmp_unit.sv` has no clock, so its assertions are immediate (`assert (...)` inside `always_comb`), not concurrent (`@(posedge clk)`). `--assert` is now part of the DEFAULT build (`sim/verilator/Makefile`), not a separate opt-in flag/target — every `make test`/`make bench` run checks these for free, and CI inherits it automatically since CI just runs `make test`.
- 2026-09-11  The first cut of the "`G` only rises on a `genter` cycle" assertion was itself wrong, not the RTL: it didn't account for `MRET` legitimately restoring `G` from `mstatus.MPG` (the documented "guarded code resumes after a trap" path, exactly what `gxf_test`'s test [5] exercises). Caught immediately when `make test` went red on `gxf_test`. Fixed by widening the property to allow `$past(is_mret) && $past(mstatus[13])` as a second valid cause — this is the intended, useful failure mode for a new assertion (catches an incomplete spec of the invariant, not a real bug), logged here since it's a good example of what "the assertion was wrong" debugging looks like versus "the RTL was wrong."
- 2026-09-11  V.3 riscv-tests: chose to vendor a **10-test representative subset** rather than the full ~48-test suite, and to write a **from-scratch environment** (`programs/riscv-tests/env/`) rather than vendoring upstream's `env/p/` — upstream's boot sequence (PMP/SATP/delegation/vector init, `MRET` into U-mode) assumes CSRs and a flat memory model this core doesn't have, while a from-scratch shim providing the same macro names lets the vendored `.S` test bodies build completely unmodified. `tohost` is linker-placed exactly at the EXIT MMIO address so `Top.sv` needed zero changes. `RVTEST_PASS` writes `0` (upstream writes `1`) to match this repo's existing `R==0` convention. All 10 tests passed on the first real simulation run.
- 2026-09-11  Decided to **keep the improved `qarma64.sv` rather than revert to the original** (this held up: it's now fully fixed) — every fix was independently citable against the paper or a validated reference (not a guess), `pac_test`'s self-consistency checks (same inputs → same tag, different inputs/key → different tag) stayed green throughout, and reverting would have discarded real, well-documented progress. The one lasting behavior change: QARMA's latency grew from 14 to 15 cycles (13→14-cycle PAC/AUT stall) because the central construction genuinely has 3 stages, not 2 — `docs/architecture.md`, `README.md`, and the bench baseline reflect this. The KAT is now wired into `make test` (`scripts/run_tests.sh` runs it first) since it passes — see the resolution entry above.
- 2026-09-11  **Corrected the phase-5 spec's RTL note**: `genter` saves `PC+4` into `gxf_ret`, not `PC` as literally written. `genter` is a call gate (`gxf_test`'s test plan explicitly expects "gexit returns" to the instruction after genter, not a re-execution loop) — saving bare `PC` would make `gexit` land back on the `genter` instruction itself, an infinite loop. This mirrors JAL/JALR's link-register convention, not MRET's `mepc` (which intentionally targets the trapping instruction, since traps are often instruction-restartable). Caught by `gxf_test` before it was ever wrong in committed code — writing the test from the spec's own stated behavior ("stub runs, gexit returns") surfaced the discrepancy immediately.
- 2026-09-11  Guarded-only CSR gating (`is_csr & gxf_protect & ~G & is_guarded_csr(addr)`) and `gexit`-without-`G` are both computed in `riscv_cpu.sv`'s fault merge, not inside `controller.sv` or `csr_unit.sv` — `controller.sv` doesn't see CSR addresses or `G`, and duplicating the check inside `csr_unit.sv` would be redundant: `trap_taken` already suppresses `csr_write` (`is_csr & ~trap_taken & ~stall`) the same cycle, so a single point of truth in the fault merge is sufficient. Same pattern as PAC-auth-fail/KTRR, which also live outside `controller.sv`.
- 2026-09-11  `gxf_ret` and `gxf_ctrl` are deliberately **not** added to the guarded-only CSR set (matches the phase spec's explicit enumeration, which excludes them) — flagged in `docs/architecture.md` as a known simplification: a compromised plain-M-mode kernel could overwrite `gxf_ret` between `genter` and `gexit` to redirect where guarded code resumes. Not fixed this pass; would need either adding `gxf_ret` to the guarded set (with `genter`'s own hardware write bypassing the gate) or a different mechanism.
- 2026-09-11  All five Memory Integrity Enforcement primitives (MTE, EMTE, APRR, SPRR, GXF) are now implemented, alongside the three pre-existing ones (PAC, PMP, KTRR) — `TODO.md` and `README.md`'s feature table updated accordingly. Only Phase V (verification: QARMA KAT, SVA, riscv-tests) remains on the roadmap.
- 2026-09-11  Phase V is now also complete (QARMA KAT fixed and passing, see the resolution entry above) — the entire devdocs roadmap (Phase 0 through Phase V) is done. Everything landed on branch `continuation/phase-0-infra`, nothing pushed, per session instruction. Nothing is BLOCKED. Remaining work from here is optional widening (more riscv-tests cases beyond the 10-test subset, more SVA coverage beyond V.2's representative list), not a resume point on unfinished roadmap items.
- 2026-09-12  **External audit run** (report in repo-root `audit-report.md`), then its confirmed findings fixed this session. All fixes keep `make test` 16/16, `make bench` +0%, riscv-tests 10/10, QARMA KAT + `--assert` clean. Three exploit PoCs that worked pre-fix now fail post-fix. Fixes:
  - **F1 (GXF bypass)** — `mstatus.MPG` (b13) made hardware-only: `csrw mstatus` now preserves it (`csr_unit.sv`), so plain M-mode can no longer forge `G=1` via `MRET`. This *supersedes* the earlier "gxf_ret known simplification" as the reachable break; the gxf_ret trap-window seam remains documented but is far narrower now that arbitrary-PC guarded entry is closed.
  - **F2 (SPRR widening)** — SPRR remap AND-ed with the raw code in `pmp_unit.sv` (`remapped ⊆ raw`), so a remap can only drop permissions, never grant them past a locked PMP entry. New SVA asserts the subset invariant.
  - **F3 (guarded set)** — added `pmpcfg0`/`pmpaddr0-3` and `mte_seed` to `is_guarded_csr()` (`mie_pkg.sv`).
  - **F4 (MTE region gate)** — tag check + STG gated on `addr[31:16]==0x8000` (`mte_unit.sv`); MTE is now inert outside DMEM (no MMIO/IMEM over-fault).
  - **F8/F9 (misalignment)** — data-address-misaligned (cause 4/6) and instruction-address-misaligned (cause 0) now trap with `mtval`; merge carries a new `exc_valid` bit since cause 0 aliased the no-trap sentinel (`riscv_cpu.sv`, `csr_unit.sv`, `mie_pkg.sv`). Verified against upstream `lw/lh/sh-misaligned`, `ma_addr`, `ma_fetch` (now PASS).
  - **F10 (illegal encodings)** — `controller.sv` rejects RV32 shift immediates with `shamt[5]=1` and unvalidated R-type `funct7`. Verified against upstream `shamt` (now PASS).
  - **F11 (WARL)** — `mstatus.MPP` WARL to {U,M}, `mtvec.MODE` forced to 0 (`csr_unit.sv`).
  - **F12 (fetch region)** — instruction fetch outside IMEM (`pc[31:16]!=0`) now faults cause 1 instead of aliasing IMEM.
  - Not changed: F5 (tag-0 wildcard) is a deliberate MTE semantic (STRICT closes it) — left as-is; F6 (second QARMA vector) is a test-widening, not a bug. Baseline `bench` unchanged (all fixes behavior-preserving for existing programs), so no `bench-regen` needed.
- 2026-09-12  **Second audit pass** (repo-root `audit-report.md`, read-only) found residual findings beyond F1-F12. Two confirmed with throwaway PoCs and then FIXED this commit; spec in `devdocs/phases/phase-6-gxf-guarded-exceptions.md`:
  - **A1 (High) — GXF trap-from-guard resume seam.** F1 closed the csrw-MPG forge, but a compromised kernel entered on a trap-from-guard could rewrite `mepc`/`gxf_ret` and `mret`/`gexit` back into `G=1` at an attacker PC. **Fixed by Phase 6:** guarded exceptions self-handle (new `gxf_tvec`/`gxf_epc`/`gxf_cause`/`gxf_tval` CSRs `0x7D4-0x7D7`, `GT` flag, `gret` insn custom-2 funct7=2); the kernel is never in the loop; MRET no longer restores G (mstatus.MPG retired); `gxf_ret` made hardware-only; `genter` gated `~G`; nested guarded fault = terminal cause 27. `gxf_resume_test` (was red) now passes.
  - **B1 (Low-Med) — trap entry not gated by `~stall`.** A fetch fault on a PAC/AUT instruction re-fired trap entry each stalled cycle, corrupting `mstatus.MPP/MPIE`. **Fixed by** gating the whole trap/CSR `always_ff` block on `~stall` in `csr_unit.sv` (new `stall` input) + SVA. `stall_trap_test` (was red) now passes.
  - New SVA in `csr_unit.sv`: `$rose(G) |-> $past(is_genter)` (tightened), guarded-exception-doesn't-touch-kernel-state, gret-resumes-at-gxf_epc, nested=double-fault, gxf_tvec-frozen, and the B1 stall-transparency property. All green under `--assert`.
  - **`make bench-regen` run** (sanctioned baseline move, logged here): `gxf_test` 4473->4986 (rewritten test [5] + guarded handler + more checks — not an RTL perf change; every other program +0%), plus baselines for the two new tests (`gxf_resume_test` 1310, `stall_trap_test` 1995).
  - Test note: `genter` doesn't bank GPRs, so a C wrapper must declare caller-saved clobbers (fixed in `gxf_test`'s `do_genter`) — documented in `architecture.md` § GXF. Throwaway PoCs under `poc/` deleted (findings fixed).
  - Still OPEN (not that commit): A2 (STG no priv/perm check), A3 (tag-0 wildcard default), A4/A5 (doc/second-KAT), B2 (fuller fault-chain SVA), B4 (riscv-tests width). See `audit-report.md`.
- 2026-09-12  **A2 fixed (STG permission check).** `STG` now participates in PMP's write check exactly when it would commit a tag write: `riscv_cpu` drives `pmp.data_write = is_store | stg_wr`, `stg_wr = is_stg & mte_ctrl.STG_EN & (data_addr_eff in DMEM)`. A denied STG traps (store access cause 7, or overlay 26) and the existing `~trap_taken` gate in `mte_unit` suppresses the recolor. STG stays U-legal (ARM-faithful); its authority now equals a store's (M-mode still ignores RWX on unlocked entries — lock the entry to bind M). New SVA in `riscv_cpu`: `(stg_wr & pmp_store_fault) |-> trap_taken`. Regression test `programs/stg_perm_test/` (U-mode STG to a PMP-read-only granule faults cause 7 and does not recolor; STG to a writable granule works). `make test` 19/19, `--assert` clean, `make bench` OK (A2 cycle-neutral for existing programs; `stg_perm_test` baseline 1546 added). No controller/privilege change — permission alone is the fix. Still OPEN: A3, A4/A5, B2, B4.

- 2026-09-12  **B2 done (full fault-chain SVA).** Phase V.2 had only landed the top-tier property (`pmp_instr_fault |-> IFETCH`). Named the 10 fault-tier conditions (`f_ifetch..f_mte`) + a cumulative `hi1..hi9` "some higher tier asserted" chain in `riscv_cpu.sv` (single source shared by the priority merge and the SVA, so they can't drift), then asserted the full ladder: each tier, when it is the highest asserted fault (`~hi_{k-1} & f_tier`), yields exactly its cause and `exc_valid`; plus completeness (`exc_valid == (hi9|f_mte)`, `~exc_valid -> cause 0`). The merge `if/else if` chain was refactored to use the same `f_*` wires (behavior-identical). Validated non-vacuous by injecting a wrong KTRR cause -> `ktrr_test` tripped the assertion (reverted). Catches a combined-fault reorder the per-primitive tests never construct together. `make test` 19/19, `--assert` clean, bench cycle-neutral (SVA/wires only). Docs: architecture.md priority note. Still OPEN: A3, A4/A5, B4.

- 2026-09-12  **A5 done (2nd QARMA KAT vector + PAC margin doc).** The paper gives only one vector for this exact config (QARMA64_5-σ0), so a genuine 2nd vector needed an independent oracle -- fabricating one from the DUT would be the exact self-consistency-standing-in-for-correctness anti-pattern. Wrote an independent Python model (`sim/verilator/kat/qarma_ref.py`) from the algorithm, validated it reproduces the paper's published v1 (3ee9...), then derived v2 (P=0123..., T=fedc..., w0=0f1e..., k0=8796... -> C=df3817e1ace6fb25) and cross-checked the RTL agrees. `qarma64_tb.sv` now runs both. Also documented PAC's real margins in architecture.md (32-bit MAC carried separately, advisory/not-enforced, 2^-32 forgery + no anti-replay so modifier is the only diversifier). No RTL change. `make test` 19/19. Still OPEN: A3, A4, B4.

- 2026-09-12  **A3 + A4 done (doc + demo; option (a), no RTL behavior change).** A3: documented the tag-0 wildcard as a conditional guarantee in architecture.md -- EMTE "catches UAF/overflow" only when the program never dereferences a tag-0 pointer into tagged memory; recommended posture `EN|SYNC|STRICT` + poison-on-free, which closes the escape. Added attack demo `programs/mte_tag0_evade/`: shows a tag-0 dangling read wildcarding through in the default config, then STRICT and poison(0xF) each faulting it (cause 25). A4: documented that poison/STRICT are part of the one `match_fail` compare and apply in BOTH async and sync (routed by SYNC) -- stricter than the doc previously implied, never weaker; aligned architecture.md to the RTL rather than gating the RTL on SYNC. `make test` 20/20, bench regen (mte_tag0_evade 1708). Still OPEN: B4.

- 2026-09-12  **B4 done (M-ext + misalignment coverage).** True upstream riscv-tests vendoring needs network (unavailable here), so closed the concrete gaps the audit named with local self-checking tests instead: extended `mul_test` with MULHU (max*max -> 0xFFFFFFFE, 0x80000000*2 -> 1), MULHSU (-1*umax -> 0xFFFFFFFF, pos*4 -> 1) and REM-overflow (INT_MIN%-1 -> 0), all via inline asm for exact opcodes; added `programs/misalign_test/` covering lh/lw @misaligned -> cause 4 + mtval, sh/sw @misaligned -> cause 6 + mtval, aligned lw/sw and odd lb -> no fault (exercises the F8 fix beyond any single primitive test). `make test` 21/21, bench regen (misalign_test 1839; mul_test 6264->8197 as it does more). Note for a future networked session: vendoring the remaining ~38 upstream rv32ui/rv32um `.S` tests into `programs/riscv-tests/vendor/` is still the ideal external-conformance widening.
- 2026-12-08  **A1 composition gap closed: PROTECT seals IMEM.** Once `gxf_ctrl.PROTECT` is set, any store to IMEM faults cause 24 (`riscv_cpu.sv` `imem_store_sealed`, ORed into the KTRR tier, so fault priority is unchanged) + SVA. Without it GXF relied on the integrator KTRR-locking the guarded stub. Tests grew (gxf_test [7]-[9], plus containment/no-amplification checks in aprr_test, aprr_selfharden, pmp_test, sprr_test, sprr_flip); bench regen for exactly those 6 (+18-38%, all from new test code; the 15 untouched programs are +0%, so the RTL is cycle-neutral).

## Open questions for Louis (non-blocking — proceed with the recommended default, log it here)

These have a documented default so the loop never stalls. Flag if a build reveals a problem.

1. Guarded-only CSR set (§ phase-5): default = PAC keys, `ktrr_lock`, `aprr`, `sprr`, `mte_ctrl`. Confirm `mte_ctrl` belongs.
2. Async-MTE reporting = polled sticky CSR (no interrupts). Confirm we are NOT modeling deferred-at-exception-boundary delivery.
3. APRR/SPRR distinct cause 26 vs reuse 5/7. Default = distinct 26 (legible demos).

## BLOCKED

(empty — if a session gets stuck, replace this with: the failing task id, the exact
failure, what was tried, and 1–2 hypotheses. Then stop rather than thrash.)
