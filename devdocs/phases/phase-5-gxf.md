# Phase 5 — GXF (guarded execution context)

**Depends on:** Phases 1–4 exist (there are secrets to guard). **Apple equivalent:** GXF / Guarded Mode.
**Cause:** reuses illegal=2 (no new cause).

## Goal

A guarded context, entered via a call-gate instruction, that walls off sensitive control state
(crypto keys, permission config, region locks) from the normal M-mode kernel — even a compromised
kernel can't touch it.

## Mapping decision

- Only M/U here → model GXF as an **orthogonal `G` (guarded) flag on top of M-mode**, not a third
  privilege ring. The "wall" = **access-gating a set of guarded-only CSRs** + a **call-gate entry**
  (`genter` can only land at a pre-registered vector).
- **GPRs are not banked** (heavy for 32 regs; the security value is protecting *CSRs*). Guarded code
  saves/restores like a trap handler.
- **Trap while `G=1`:** new `mstatus.MPG` (b13, symmetric to MPP) ← old `G`; enter M-mode with `G=0`;
  `MRET` restores `G` from MPG. Lets guarded code take a legitimate fault and resume.
- **Opt-in protection:** `gxf_ctrl.PROTECT` (write-once) transfers the guarded-only set to guarded-only.
  Before PROTECT, those CSRs behave as today → `pac_test` (M-mode key writes, no GXF) stays green.

## Tasks

- [x] `5.1` `csr_unit.sv`: `G` reg, `mstatus.MPG` (b13), `gxf_vec`/`gxf_ret`/`gxf_ctrl` CSRs, guarded-only CSR gate (illegal when `PROTECT & ~G`), MPG save/restore on trap/MRET. **DONE.** Guarded-only gating is computed in `riscv_cpu.sv` (not `csr_unit.sv`) via `mie_pkg::is_guarded_csr()`, folded into `trap_cause_merged`, which transitively blocks the write through the existing `csr_write = is_csr & ~trap_taken & ~stall` gate — no duplicate check needed inside `csr_unit.sv`.
- [x] `5.2` `controller.sv`: decode custom-2 `0x5B` → `is_genter`/`is_gexit` (M-mode only, else illegal). No reg_write. **DONE.** `gexit`'s `G=1` requirement is checked in `riscv_cpu.sv` (controller has no visibility into `G`), not in `controller.sv`.
- [x] `5.3` `csr_unit.sv`/`riscv_cpu.sv`: genter/gexit redirect in the trap_taken/trap_pc path (like `is_mret`): genter saves {PC,priv}→gxf_ret, sets G, PC←gxf_vec; gexit clears G, restores. **DONE, with a correction:** `genter` saves **PC+4**, not PC — see decision log (a call gate must resume past itself, unlike a trap's `mepc`, which is deliberately re-executable).
- [x] `5.4` `programs/gxf_test/` (return 0) + `programs/gxf_ppl/` (demo). **DONE, 13/13 + 6/6 checks pass.**
- [x] `5.5` `docs/architecture.md` GXF section + privilege-section MPG note + `d2`. `make test` green. Commit `GXF (guarded context)`. **DONE.**

## RTL spec

**CSRs:** `gxf_vec` (0x7D1) guarded entry vector, freezes when PROTECT set; `gxf_ret` (0x7D2) saved
`{PC[31:2],priv}`, auto-written by genter; `gxf_ctrl` (0x7D3) b0 G (read-only status), b1 PROTECT
(write-once), b2 trap_in_guard (sticky). Reset all 0 (`G=0`, unprotected).

**Instructions** (custom-2 `0x5B`, R-type):

| funct7 | funct3 | Mnemonic | Op |
|---|---|---|---|
| 0000000 | 000 | `genter rs1` | M-only: save {PC,priv}→gxf_ret, G←1, PC←gxf_vec (rs1 = arg) |
| 0000001 | 000 | `gexit` | G=1 only: G←0, restore PC/priv from gxf_ret |

Both route through the existing `trap_taken`/`trap_pc` mechanism (like MRET). `genter` from U →
illegal(2). `gexit` when `G=0` → illegal(2).

**Guarded-only CSR set** (default; confirm in STATE.md open-questions): PAC keys `0x7C0–0x7C7`,
`ktrr_lock 0x7CA`, `aprr 0x7CF`, `sprr 0x7D0`, `mte_ctrl 0x7CB`. When `PROTECT & ~G`, read/write →
illegal(2) (like a locked CSR). Before PROTECT → normal M-mode access (back-compat).

**Fault:** GXF misuse → illegal(2), mtval=0. No new cause.

## Interaction

The outer wall: once PROTECT is set, a non-guarded M-mode kernel cannot rewrite PAC keys, re-open
KTRR, or change APRR/SPRR — only `genter`'d code can. Composes with all prior phases. Because
protection is opt-in and off at reset, every baseline + prior-phase test stays green.

## Test plan

`programs/gxf_test`:
1. Set `gxf_vec`; `genter` runs a guarded stub that writes a PAC key + reads it back; `gexit` returns.
2. PROTECT, then M-mode (`G=0`) write to a PAC key → illegal cause 2.
3. `genter` from U-mode → cause 2.
4. `gexit` with `G=0` → cause 2.
5. Guarded stub takes a deliberate fault → traps to M with MPG set, MRET restores G (stub resumes).
6. Before PROTECT, PAC key writable from M (back-compat).

`programs/gxf_ppl` (demo): a "compromised kernel" tries to overwrite PAC keys and re-open ktrr_lock
from normal M-mode after PROTECT — both blocked (cause 2); only guarded code succeeds. PPL-style
containment of a kernel compromise. Self-checking (return 0) preferred.

## Docs

`## GXF` in `docs/architecture.md`: G-flag model, call-gate entry, guarded-only CSR list, MPG/trap
semantics, PROTECT write-once. Update the privilege-modes section (G flag + MPG bit). `architecture.d2`:
`gxf` annotation on the CSR node + `genter/gexit` edge into the PC redirect.
