# Phase 0 — shared infrastructure

**Depends on:** nothing. **Unblocks:** all feature phases.
**Invariant:** every change here is behavior-preserving → the 5 baseline tests stay green.

## Goal

Land the shared scaffolding so features 1–5 are pure additions, not merge surgery: a
constants/functions package, a readable priority-ordered fault chain, a wider result mux,
and the effective-data-address strip hook MTE needs.

## Tasks

- [x] `0.1` `scripts/run_tests.sh` + root `make test` (build model once, run self-checking programs, exit-code gate). **DONE, verified 5/5.**
- [x] `0.2` `build` target in `sim/verilator/Makefile`. **DONE.**
- [x] `0.3` `src/rtl/mie_pkg.sv` — cause + CSR-addr localparams, `MTE_TAG_MASK`, shared `range_hit()`. **DONE.**
- [x] `0.4` Fault-chain rewrite in `riscv_cpu.sv` — named priority ladder (order comment per branch), behavior-identical to today. **DONE.**
- [x] `0.5` Widen `result_src` 3→4 bits (`controller` output + `riscv_cpu` result mux `case`). **DONE.**
- [x] `0.6` `data_addr_eff` strip wire in `riscv_cpu.sv` (feeds mem_addr, pmp.data_addr, ktrr, later mte); identity when MTE disabled. **DONE.**
- [x] `0.7` Verify `make test` still 5/5; commit `refactor: mie_pkg + fault chain + result_src`. **DONE, verified 5/5.**

## Spec

**0.3 `mie_pkg.sv`** — see the localparam block in the design notes; at minimum:
- causes: `CAUSE_IFETCH=1, ILLEGAL=2, LOAD=5, STORE=7, PAC=18, KTRR=24, MTE=25, PERM=26`
- CSR addrs `0x7CB–0x7D3` (table in [CONVENTIONS.md](../CONVENTIONS.md))
- `MTE_TAG_MASK = 32'h0F00_0000`
- `function automatic logic range_hit(input [31:0] a, base, limit)` = `(a>=base)&&(a<limit)` (KTRR reuses it)
- Add the package to the Verilator source list (it's globbed by `find $(RTL_DIR) -name '*.sv'`, so just create the file) and `import mie_pkg::*;` where used.

**0.4 fault chain** — replace the current `always_comb` merge with the ordered ladder in
[CONVENTIONS.md](../CONVENTIONS.md#fault-priority-chain-target-after-phase-04-rewrite). For Phase 0
it produces the *same* causes as today (1 > ctrl > 18 > 24 > 5 > 7); the perm-overlay (26) and
mte (25) branches are stubs (`1'b0`) until Phases 3/1 wire them. `trap_val` mux likewise centralized.

**0.5 result_src** — `logic [3:0] result_src`. Existing encodings keep value (MSB 0). Reserve
`0111`/`1000` for MTE (used in Phase 1). No functional change now.

**0.6 addr strip**:
```
logic mte_en;                         // = mte_ctrl.EN, tied 0 until Phase 1 adds the CSR
logic [31:0] data_addr_eff;
assign data_addr_eff = mte_en ? (alu_result & ~mie_pkg::MTE_TAG_MASK) : alu_result;
```
Route `data_addr_eff` to `mem_addr`, `pmp.data_addr`, and the KTRR comparators. Keep `alu_result`
for the ALU writeback path (so tagged-pointer arithmetic preserves the tag). With `mte_en=0`
(Phase 0) this is identity — no address in the fixed map has bits [27:24] set, so nothing changes.

## Acceptance

`make test` → `5 passed, 0 failed`. `mie_pkg.sv` compiles under Verilator. `git grep` shows the
fault merge and result mux reference the new package localparams, not bare magic numbers.

## Docs

None strictly required (no user-visible behavior change). Optionally note the package + strip
hook in `docs/architecture.md` datapath section. Diagram unchanged.
