# Phase 3 — APRR (runtime permission tightening)

**Depends on:** Phase 0 (PMP is the perm source). **Unblocks:** Phase 4 (SPRR).
**Apple equivalent:** APRR. **Cause:** 26.

## Goal

Let M-mode instantly narrow its own effective permissions by writing one CSR — without editing
(possibly locked) `pmpcfg` and without a TLB flush (there is no TLB). AND-only ⇒ can only tighten.

## Mapping decision

- No paging/TLB → PMP is the permission source. APRR = a **per-PMP-entry AND-mask** applied to the
  matched region's RWX *after* PMP match. `eff_rwx = raw_rwx & aprr_mask[matched_entry]`.
- Index = **matched PMP entry number** (0–3). Only 4 regions → simpler than a permission-class field,
  and it doesn't touch PMP's reserved `[6:5]` bits.
- AND-only guarantees APRR can never turn a PMP *deny* into an *allow* — safe by construction.

## Tasks

- [x] `3.1` `aprr` CSR in `csr_unit.sv` — b[11:0]=4×{X,W,R}, b31 LOCK; reset `0x0000_0FFF` (all-pass). After LOCK, writes AND into current value (monotonic tighten). **DONE** — fixed the lock-bit placement to `32'h8000_0000 | (...)` after a first pass used `{1'b1, ...}` concatenation, which put the `1` at bit 12 instead of bit 31 (caught by `aprr_test`).
- [x] `3.2` Extend `pmp_unit.sv`: `input [11:0] aprr_mask`; compute `eff_rwx = raw_rwx & mask[entry]` before the fault decision; emit `output logic perm_overlay` (= PMP would allow but overlay denied). **DONE.**
- [x] `3.3` `riscv_cpu.sv`: wire `aprr`→pmp; fault-chain slot 5 cause = `perm_overlay ? 26 : (load?5:7)`; `trap_val=data_addr_eff`. **DONE.**
- [x] `3.4` `programs/aprr_test/` (return 0) + `programs/aprr_selfharden/` (demo). **DONE, 9/9 + 4/4 checks pass.**
- [x] `3.5` `docs/architecture.md` APRR section + `d2` annotation. `make test` green. Commit `APRR (perm tighten)`. **DONE.**

## RTL spec

**CSR `aprr` (0x7CF):** `b[11:0]` = entry i mask `{X,W,R}` at `[3i+2:3i]` (same bit order as pmpcfg RWX);
`b31` LOCK. Reset `0x0000_0FFF` (all bits set = no tightening). Write semantics:
```
if (!aprr[31]) aprr <= new;                 // free until locked
else           aprr <= aprr & new;          // monotonic tighten after lock (LOCK bit sticky)
```
This gives the security property: once locked, dropped permissions cannot be restored without reset.

**pmp_unit extension:** apply the mask to the matched entry's `{R,W,X}` before the existing
permission check. Keep the current structure; add the mask AND + a `perm_overlay` output that is 1
when the *raw* perms would have granted the access but the *masked* perms deny it (so the fault-chain
can label it cause 26 vs base 5/7). Reset all-pass ⇒ `pmp_test` byte-identical.

**Fault chain:** data-perm slot 5 (replaces separate load/store lines). Fetch-side overlay denial
keeps cause 1 (avoid churn). Precedence: APRR **gates PMP output** (composition), not a parallel check.

## Interaction

Below KTRR (hard lock wins). At the PMP tier. Composes with SPRR (Phase 4): `PMP → SPRR remap →
APRR mask → compare`. Independent of MTE/PAC. `aprr` reset all-pass ⇒ baseline tests unaffected.

## Test plan

`programs/aprr_test`:
1. Identity mask (`0xFFF`) → behaves exactly like PMP (re-run a PMP-style case).
2. Drop W on a RW entry via `aprr` → M-mode store faults cause 26 though pmpcfg still shows W.
3. Load on that entry still OK (only W dropped).
4. LOCK, then attempt to re-widen (write `0xFFF`) → mask unchanged (monotonic).
5. Drop X on the IMEM entry → fetch faults.

`programs/aprr_selfharden` (demo): "kernel" boots RW over a data region, drops W via one `aprr` write
and LOCKs; a subsequent stray store into that region → cause 26, blocked — instant self-hardening
without rewriting (locked) PMP config. Self-checking (return 0) preferred.

## Docs

`## APRR` in `docs/architecture.md`: CSR table, AND-mask semantics, monotonic-lock, composition-order
note (PMP→SPRR→APRR), cause-26 row. `architecture.d2`: annotate `csr → pmp` with `aprr_mask` and
`pmp → fault_merge` with cause 26.
