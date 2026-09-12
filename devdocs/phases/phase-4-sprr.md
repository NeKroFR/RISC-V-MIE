# Phase 4 — SPRR (secure permission remapping)

**Depends on:** Phase 3 (same perm overlay path). **Apple equivalent:** SPRR. **Cause:** 26.

## Goal

Redefine the *meaning* of a permission code at runtime via a lookup table, so one CSR write flips
large permission classes atomically. Division of labor: **SPRR remaps the encoding (upstream),
APRR tightens the result (downstream).**

## Mapping decision

- No page tables → the thing to remap is the PMP per-entry `{R,W,X}` code. PMP's 3-bit RWX becomes
  an **index into an 8-entry RWX LUT**: `remapped = SPRR_EN ? sprr_lut[raw_rwx] : raw_rwx`.
- One LUT write changes what "code N" means for *every* region at once (the mass-flip Apple gets).
- Composition order (final): `PMP match (region + raw code) → SPRR remap → APRR mask → compare`.

## Tasks

- [x] `4.1` `sprr` CSR in `csr_unit.sv` — b[23:0]=8×{X,W,R}, b30 LOCK, b31 EN; reset = identity LUT, EN=0. LOCK freezes (write-once). **DONE.**
- [x] `4.2` `pmp_unit.sv`: insert LUT remap between raw-perm read and the APRR mask: `eff = (EN ? lut[raw] : raw) & aprr_mask[entry]`. `perm_overlay` covers SPRR-caused denials too. **DONE** — `perm_overlay`'s existing raw-vs-eff comparison needed no changes, it already covers any overlay cause.
- [x] `4.3` `riscv_cpu.sv`: wire `sprr`→pmp (cause/`trap_val` already handled by Phase 3 slot 5). **DONE.**
- [x] `4.4` `programs/sprr_test/` (return 0) + `programs/sprr_flip/` (demo). **DONE, 9/9 + 5/5 checks pass.**
- [x] `4.5` `docs/architecture.md` SPRR section + `d2`. `make test` green. Commit `SPRR (perm LUT)`. **DONE.**

## RTL spec

**CSR `sprr` (0x7D0):** `b[23:0]` = LUT entry `c` at `[3c+2:3c]` giving output `{X,W,R}`; `b30` LOCK,
`b31` EN. **Reset = identity** (`lut[c]=c` for c=0..7) and EN=0 → no behavior change. LOCK sticky/write-once.
Encoding the identity reset value: `24'b111_110_101_100_011_010_001_000` (entry7..entry0).

**pmp_unit:** `raw_rwx` = matched entry's `{R,W,X}` (3-bit index c). `remapped = EN ? sprr_lut[c] : c`.
Then `eff_rwx = remapped & aprr_mask[entry]` (Phase 3). Fault decision uses `eff_rwx`; `perm_overlay`
= raw would allow ∧ eff denies. Identity+off reset ⇒ `pmp_test`/`aprr_test` unaffected.

**Fault:** shares data-perm slot 5, cause 26, `trap_val=data_addr_eff` (all from Phase 3).

## Interaction

Upstream of APRR; below KTRR; orthogonal to MTE/PAC. All three (PMP/SPRR/APRR) intended to be
configured behind GXF (Phase 5) for a tamper-proof permission stack.

## Test plan

`programs/sprr_test`:
1. Identity LUT + EN=0 → == PMP (regression).
2. Remap a code so its W bit maps to 0 (R-only), EN=1 → stores under that code fault 26 while pmpcfg unchanged.
3. Two PMP entries sharing one code both flip on a single LUT write (atomic mass change).
4. LOCK → subsequent LUT writes ignored.

`programs/sprr_flip` (demo): two DMEM regions share a RW code; flip that LUT slot RW→RO in one write;
a post-flip store to *either* region → cause 26. Shows atomic global remap a per-region PMP rewrite
couldn't do in one op. Self-checking (return 0) preferred.

## Docs

`## SPRR` in `docs/architecture.md`: LUT table, EN/LOCK semantics, the PMP→SPRR→APRR composition
diagram. `architecture.d2`: add `sprr_lut` to the `csr → pmp` annotation.
