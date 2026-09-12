# Phase V — verification (cross-cutting)

**Depends on:** the units it checks. The local runner (V.0) is already done in Phase 0.1.
Do the SVA/KAT items alongside or right after the feature they cover, not all at the end.

## Tasks

- [x] `V.0` Local test runner + `make test` exit-code gate. **DONE (Phase 0.1).**
- [x] `V.1` QARMA golden-vector (KAT) — validate `qarma64.sv` against the Avanzi-2016 published QARMA5-64 vector. **DONE.** Testbench built (`sim/verilator/kat/`), 9 real pre-existing cipher bugs found and fixed (see status note below), KAT passes and is wired into `make test` as a must-pass step.
- [x] `V.2` Per-unit SVA assertions (see list). Compile under Verilator `--assert`. **DONE.** `--assert` added to `sim/verilator/Makefile` so every `make test`/`make bench` run now checks them for free (not a separate step). Caught a real bug immediately: the first cut of the "`G` only rises on `genter`" assertion didn't account for `MRET` legitimately restoring `G` from `mstatus.MPG` — `gxf_test`'s guarded-fault-resume case fired it, fixed by widening the property, not by weakening/removing it.
- [x] `V.3` riscv-tests adapter — run `rv32ui`/`rv32um` through `Top` via the EXIT/tohost convention. **DONE** (a representative 10-test subset, not the full ~48; see status note below). `programs/riscv-tests/run.sh`, standalone like the KAT — not part of `make test`.

## V.1 — QARMA KAT

`qarma64.sv` has no known-answer test today. Add a small driver (`sim/verilator/qarma64_tb.cpp`, or a
tiny SV testbench with its own top) that feeds the module the paper's QARMA5-64 (key, tweak, plaintext)
and asserts the published ciphertext. Wire into the runner as a must-pass. This lets later phases
refactor around the cipher safely (the KAT is the guard). Source vector: `docs/2016-444.pdf`.

### Status (2026-09-11): PASSING — wired into `make test`

`sim/verilator/kat/qarma64_tb.sv` drives `qarma64.sv` with Appendix A.1's QARMA64_5/σ₀
vector (P=`fb623599da6e8127`, T=`477d469dec0b8762`, w0=`84be85ce9804e94b`,
k0=`ec2802d4e0a488e9`, expected C=`3ee99a6c82af0c38`) and **passes** —
`result=3ee99a6c82af0c38`, exact match. `scripts/run_tests.sh` runs it first, as part of
`make test`; run it alone with `make test T=qarma64_kat` or `make -C sim/verilator/kat run`.

Getting here took two passes. Reading `docs/2016-444.pdf` section by section against the
pre-existing (before this continuation) `qarma64.sv` found 7 citable bugs (wrong
MixColumns matrix, missing tweak LFSR, wrong backward-round key/missing α, wrong
central-construction shape, incomplete short-round skip, wrong `k1`) — fixing all 7 still
didn't pass. Two formulas remained genuinely ambiguous from the paper's prose/typography
alone (pdftotext can't reliably distinguish the paper's rotate symbol from a plain shift
symbol; the paper's Figure 3 algorithm box uses the same symbol "R" for two steps that
turn out to need different round shapes). Cross-checking against a third-party reference
implementation (`github.com/Phantom1003/QARMA64`, itself validated against the same
published vector) resolved both:
1. **Central construction**: the paper's Figure 3 labels step 9 "R" (same as step 6,
   suggesting another forward round), but only a **backward**-shaped round there
   (SubCells → MixColumns → InvShuffleCells → AddTweakey) reproduces the vector — the
   construction is forward-round / reflector / backward-round, not two forward rounds
   sandwiching the reflector.
2. **`omega(w0)`** (deriving `w1`): rotate `w0` right by 1, then XOR `w0`'s *original* top
   bit into the **rotated result's bit 0** — not bit 63, which is where the pre-existing
   code (and this session's first fix attempt) put it.

Both fixed in `qarma64.sv` (see its header comment). `pac_test`'s self-consistency checks
were green throughout this whole investigation — only the KAT could tell the two fix
attempts apart, which is exactly why Phase V asked for one.

## V.2 — SVA (concurrent `assert property`, always-on where cheap)

- **mte_unit:** `mte_en |-> data_addr_eff[27:24]==0` (strip invariant); STG-then-LDG same granule ⇒
  returned tag == stored; `sync` mismatch ⇒ `tag_sync_fault` same cycle; async never asserts `tag_sync_fault`.
- **pmp_unit (+overlay):** `eff_rwx ⊆ raw_rwx` (APRR only subtracts); after `aprr.LOCK`, `mask' ⊆ mask`
  each cycle (monotonic); `perm_overlay |-> raw-would-allow`.
- **csr_unit/GXF:** `G` rises only in a `genter` cycle, falls only on `gexit`/trap-entry; `genter |=>
  pc==gxf_vec`; `PROTECT & ~G |-> guarded-CSR write does not update`; `gxf_vec` stable after PROTECT;
  ktrr_lock / aprr / sprr write-once/monotonic invariants.
- **fault chain:** at most one nonzero cause; if a higher-priority fault asserts, merged cause == it.

Run with `verilator --assert`; a failed assertion aborts the sim → the runner sees no clean EXIT → FAIL.

## V.3 — riscv-tests adapter (lower priority, local only)

`programs/riscv-tests/`: build the standard `rv32ui`/`rv32um` ELFs, `objcopy → imem.hex/dmem.hex`, and
map the `tohost` write convention onto our EXIT MMIO (a thin `_start`/handler shim, or a `tohost`-addr
alias in `Top.sv` decode). Confirms the RV32IM base under the same Verilator flow. No CI.

### Status (2026-09-11): 10-test representative subset, all passing

Went with **the `_start`/handler shim** option: `programs/riscv-tests/env/riscv_test.h` +
`env/link.ld` are a from-scratch replacement for upstream's `env/p/riscv_test.h` (same
macro names, so the vendored `.S` files build unmodified) that targets this core's actual
Harvard memory map and places `tohost` exactly at the EXIT MMIO address (`0x10000000`) —
no `Top.sv` change needed, the existing `mem_addr==EXIT_ADDR` decode already does the
right thing the moment `RVTEST_PASS`/`FAIL`'s `sw TESTNUM, tohost` executes. Stays in
M-mode throughout (skips upstream's `MRET`-into-U-mode + PMP/SATP/delegation init, none of
which this core has or needs). `RVTEST_PASS` writes `0` (not upstream's `1`), matching
this repo's `R==0` pass convention.

Vendored (BSD-3-Clause, see `programs/riscv-tests/vendor/NOTICE.md`) a **10-test
representative subset**, not the full ~48-test suite: `rv32ui` `add`, `addi`, `beq`, `lw`,
`sw`, `lui`, `jal`, `simple`, and `rv32um` `mul`, `div` — covering R-type/I-type ALU,
branches, load, store, upper-immediate, jump, and the M-extension. All 10 pass on the
first real run against the same Verilator model `make test` uses (`--assert` included, so
also exercises the Phase V.2 SVA under conformance-test stimulus, not just this repo's own
hand-written programs). Run with `programs/riscv-tests/run.sh` — standalone, unlike the
QARMA KAT: not wired into `make test`/CI (per the phase spec, "No CI" for this item).
Widening the subset later is mechanical: add a name to `Makefile`'s `TESTS`/`run.sh`'s
`TESTS` and vendor the matching `.S` file.

## Acceptance

`make test` green including the KAT (met); `verilator --assert` build clean with no
assertion failures during any self-checking program (met); (V.3) the riscv-tests subset
reports pass through EXIT (met, 10-test subset).
