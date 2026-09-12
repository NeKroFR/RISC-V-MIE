# Phase 6 — GXF guarded exceptions (fix for audit A1)

Status: **IMPLEMENTED** (committed with the B1 stall/trap fix). Closes audit finding **A1**
(GXF trap-from-guard resume seam) and its `gxf_ret` facet. Composes with the B1 fix (they
share the trap-entry `always_ff`, both gated by `~stall`). The sections below are the
as-built spec; see `docs/architecture.md` § GXF for the canonical account.

## Problem being fixed

Today a trap taken while `G=1` drops to the **normal M-mode handler** (`mtvec`, `G=0`) and
`MRET` restores `G` from `mstatus.MPG`. A compromised kernel handler, entered on any
trap-from-guard (so `MPG=1`), can `csrw mepc,<gadget>; mret` and resume `G=1` at an
attacker-chosen PC, reaching every guarded CSR. The F1 fix (MPG hardware-only) closed the
`csrw mstatus` forge but **not** this path — see `audit-report.md` §A1 and
`poc/a1_gxf_resume/` (confirmed) / `programs/gxf_resume_test/` (regression, currently red).

Root cause: guarded exceptions are serviced by the untrusted kernel. Apple's model handles
guarded exceptions **inside the guarded context**. This phase does that.

## Design decision

A trap taken while `G=1` does **not** enter the normal handler. It vectors to a
guarded trap handler at `gxf_tvec`, staying `G=1`, with its own EPC/cause/tval in
guarded-only CSRs, and returns via a new `gret` instruction. The normal kernel is never in
the loop for guarded exceptions, so it can neither observe nor redirect them. The
`MRET`-restores-`G` mechanism (and `mstatus.MPG`) is **removed** — `G` now rises only via
`genter` (which always lands at the frozen `gxf_vec`).

Companion change (do together): `gxf_ret` becomes **hardware-only** (written by `genter`,
read by `gexit`) — its plain-M CSR write path is deleted, closing the `gxf_ret` facet.

## New CSRs (free space 0x7D4–0x7D7; block now 0x7CB–0x7D7, 0x7D8–0x7FF still free)

| Addr | Name | Fields / semantics | Reset |
|------|------|--------------------|-------|
| 0x7D4 | `gxf_tvec`  | Guarded trap vector. **Frozen once `PROTECT`** (like `gxf_vec`), even from `G=1`. | 0 |
| 0x7D5 | `gxf_epc`   | Guarded exception PC. HW-written on a guarded exception; **guarded-writable** (`G=1`) so the handler can adjust the resume point (e.g. `+4` to skip). | 0 |
| 0x7D6 | `gxf_cause` | Guarded exception cause. HW-written; software read-only. | 0 |
| 0x7D7 | `gxf_tval`  | Guarded exception value (faulting addr, etc.). HW-written; software read-only. | 0 |

All four join the **guarded-only set** (`is_guarded_csr`): once `PROTECT`, access from
`G=0` is illegal(2). `gxf_ctrl` gains **bit 3 = `GT`** (read-only guarded-trap-active
status, mirrors internal flag; symmetric to bit 0 = `G`).

Removed/retired: `mstatus.MPG` (bit 13) loses its role — retained as WPRI read-0 for layout
stability, no functional effect. `gxf_ret` (0x7D2) loses its CSR write path.

## New internal state

- `GT` (guarded-trap-active): set on entry to a guarded exception, cleared by `gret`/`gexit`.
  Bars nested guarded exceptions (a fault while `GT=1` is the double-fault below). Reset 0.

## New instruction (custom-2, opcode 0x5B, R-type)

| funct7 | funct3 | mnemonic | gate | operation |
|--------|--------|----------|------|-----------|
| 0000000 | 000 | `genter rs1` | M-mode **and `~G`**, else illegal(2) | `gxf_ret ← {PC+4[31:2],priv}`, `G←1`, `PC←gxf_vec` |
| 0000001 | 000 | `gexit`      | `G=1`, else illegal(2) | `priv←gxf_ret[1:0]`, `G←0`, `GT←0`, `PC←{gxf_ret[31:2],00}` |
| 0000010 | 000 | `gret`       | `GT=1`, else illegal(2) | `GT←0`, `G` stays 1, `PC←gxf_epc` |

`.insn r 0x5B, 0, 2, x0, x0, x0` emits `gret`. `genter` gains a `~G` gate (nested genter is
meaningless and would clobber `gxf_ret`). `gexit` now also clears `GT` (lets a guarded
handler abort the session instead of `gret`-resuming).

## Trap routing (replaces the single `exc_valid` branch)

Decided in `csr_unit` from `(G, GT)`; the fault **merge** in `riscv_cpu` is unchanged (still
produces `exc_valid`, `trap_cause`, `trap_val`). Gate the whole block on `~stall` (B1).

```
// on posedge, when ~stall:
if (exc_valid && G && !GT) begin        // GUARDED exception -> guarded handler
    gxf_epc   <= pc_current;
    gxf_cause <= {27'b0, trap_cause};
    gxf_tval  <= trap_val;
    GT        <= 1'b1;
    // G stays 1, priv stays M; mepc/mcause/mtval/mstatus UNTOUCHED
end else if (exc_valid && G && GT) begin // NESTED guarded fault -> terminal, to kernel
    mepc   <= pc_current;
    mcause <= CAUSE_GXF_DOUBLE;          // 27
    mtval  <= trap_val;
    mstatus[12:11] <= priv;  mstatus[7] <= mstatus[3];  mstatus[3] <= 1'b0;
    priv <= M;  G <= 1'b0;  GT <= 1'b0;  // no resume path (MPG gone)
end else if (exc_valid) begin            // NORMAL exception (existing path, G=0)
    mepc <= pc_current; mcause <= {27'b0,trap_cause}; mtval <= trap_val;
    mstatus[12:11] <= priv; mstatus[7] <= mstatus[3]; mstatus[3] <= 1'b0;
    priv <= M;  // G already 0
end else if (is_mret) begin
    priv <= mstatus[12:11];  G <= 1'b0;  // MRET NEVER raises G anymore
    mstatus[3] <= mstatus[7]; mstatus[7] <= 1'b1; mstatus[12:11] <= U;
end else if (is_genter) begin gxf_ret <= {pc_plus4[31:2],priv}; G <= 1'b1;
end else if (is_gexit && G) begin priv <= gxf_ret[1:0]; G <= 1'b0; GT <= 1'b0;
end else if (is_gret && GT) begin GT <= 1'b0;            // G stays 1
end else if (...csr_write / mte sticky as today...) begin ... end
```

### `trap_pc` / `trap_taken` mux

```
trap_taken = exc_valid || is_mret || is_genter || (is_gexit & G) || (is_gret & GT);

if      (exc_valid && G && !GT) trap_pc = gxf_tvec;      // guarded exception
else if (exc_valid)             trap_pc = mtvec;         // normal + double-fault
else if (is_mret)               trap_pc = mepc;
else if (is_genter)             trap_pc = gxf_vec;
else if (is_gexit & G)          trap_pc = {gxf_ret[31:2],2'b00};
else if (is_gret  & GT)         trap_pc = gxf_epc;
else                            trap_pc = 32'b0;
```

## Fault / cause

| Cause | # | mtval | Placement |
|-------|---|-------|-----------|
| `CAUSE_GXF_DOUBLE` | 27 | underlying `trap_val` | not a new merge tier — a routing outcome when `exc_valid & G & GT` |
| `gret` misuse (`GT=0`) | 2 (illegal) | 0 | folded into the controller-trap tier via `gxf_illegal` (like `gexit` with `G=0`) |

`gxf_illegal` (in `riscv_cpu`) extends to `| (is_gret & ~GT)`. `is_guarded_csr` extends to
`0x7D4–0x7D7`. `is_known_csr` extends to `0x7D7`. `CAUSE_GXF_DOUBLE=27` (still ≤31, merged
cause bus stays 5 bits).

## Module change list

- **`mie_pkg.sv`**: add `CSR_GXF_TVEC=0x7D4`, `CSR_GXF_EPC=0x7D5`, `CSR_GXF_CAUSE=0x7D6`,
  `CSR_GXF_TVAL=0x7D7`; `CAUSE_GXF_DOUBLE=5'd27`; extend `is_guarded_csr` (+0x7D4–0x7D7) and
  `is_known_csr` (upper bound 0x7D7).
- **`controller.sv`**: decode `is_gret` (custom-2 funct7=0000010); add `~G` note for `genter`
  (the `~G` check itself lives in `riscv_cpu`/`csr_unit` since controller can't see `G` —
  fold `is_genter & G` into `gxf_illegal` like the other GXF gates).
- **`riscv_cpu.sv`**: `is_gret` wire from controller; `gxf_illegal |= (is_gret & ~gxf_gt) |
  (is_genter & gxf_g)`; new `gxf_gt` input from `csr_unit`; pass `is_gret` to `csr_unit`.
- **`csr_unit.sv`**: 4 new CSR regs + `GT` flag; read-mux entries; write logic (freeze
  `gxf_tvec` post-PROTECT, `gxf_epc` guarded-writable, `gxf_cause`/`gxf_tval` HW-only);
  the routing `always_ff` above; `trap_pc` mux above; **delete** `CSR_GXF_RET` write case;
  retire MPG; expose `gxf_gt_out`. New inputs: `is_gret`.

## SVA (Phase V.2 style — add to `csr_unit`)

```
$rose(G) |-> $past(is_genter);                                   // G rises ONLY via genter
(is_gret & GT) |=> (pc == $past(gxf_epc)) && G && !GT;           // gret resumes at gxf_epc, still guarded
(exc_valid & G & !GT) |=> G && GT && $stable(mepc) && $stable(mcause)
                          && $stable(mstatus) && (pc == $past(gxf_tvec)); // guarded exc never touches kernel state
(exc_valid & G & GT)  |=> !G && !GT && (mcause == CAUSE_GXF_DOUBLE);      // nested = terminal
$past(gxf_protect) |-> (gxf_tvec == $past(gxf_tvec));            // guarded vector frozen
```
The existing `$fell(G)` property widens to allow `gexit`/normal-exc as before; the
`$rose(G)` property **tightens** (drop the old MPG alternative).

## Test plan

Rewrite `programs/gxf_test` case [5] and add coverage (new `programs/gxf_traps_test/`):

1. Setup: `gxf_vec=stub`, `gxf_tvec=ghandler`, PAC key set, `PROTECT`.
2. **Restartable guarded fault**: `genter`; stub triggers a recoverable fault; `ghandler`
   runs at `G=1,GT=1`, `check(gxf_cause==expected)`, `check(gxf_epc==fault_pc)`, fixes the
   condition, `gret`; stub resumes and finishes, `gexit`. Assert stub completed and `G==0`.
3. **Skip via gxf_epc**: `ghandler` sets `gxf_epc += 4` then `gret`; assert stub resumes past
   the faulting instruction (the illegal-insn case the old [5] used).
4. **A1 regression** (`programs/gxf_resume_test`): must now **pass** — the guarded `ecall`
   vectors to `gxf_tvec`, so the kernel's hostile handler is never entered, `mepc`/`mstatus`
   untouched, guarded key never leaks. *Update that test to set `gxf_tvec` to a benign
   guarded handler that `gexit`s, so the post-fix path terminates cleanly.*
5. **Negatives**: `gret` with `GT=0` → cause 2; plain-M access to `gxf_tvec/epc/cause/tval`
   after PROTECT → cause 2; nested guarded fault → `mcause==27`, `G==0` after.
6. Keep the SVA green across all self-checking programs (`--assert`).

## Doc / diagram updates

- `docs/architecture.md` §GXF: replace the "trap while G=1 → MPG/MRET resume" paragraph and
  the "Known simplification: gxf_ret" note with the guarded-exception model; add the 4 CSRs
  to the CSR table, `gret` to the instruction table, cause 27 to the trap table, and the
  guarded-trap routing to §Trap Entry. Remove the MPG rows/bit-13 notes.
- `README.md`: GXF row — note guarded exceptions are self-handled (closes A1).
- `docs/img/architecture.d2`: add the guarded-trap vector path (`gxf_tvec`) alongside the
  existing `genter`/`gexit` redirect into the trap mux; re-render.
- `devdocs/STATE.md`: log this phase and the A1/gxf_ret closure; move A1 out of open findings.

## Back-compat

Everything off at reset (`gxf_tvec=0`, `GT=0`, `gxf_ctrl.bit3=0`). No program that never
takes a guarded trap changes behavior. The only behavioral change to a *passing* pre-phase
test is `gxf_test[5]` (the deliberate guarded fault), which is rewritten here. `make bench`
cycle counts for all other programs are unaffected (no new stall paths; the guarded-trap
entry is single-cycle like every other trap).
```
