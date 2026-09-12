# Phase 2 — EMTE (Enhanced MTE)

**Depends on:** Phase 1 (same `mte_unit`). **Apple equivalent:** Enhanced MTE. **Cause:** 25.

## Goal

Add the synchronous, precise tag-check fault (trap on the faulting instruction) plus canonical
validation. EMTE is a *mode* of the Phase-1 `mte_unit`, not a new datapath.

## Mapping decision

- `mte_ctrl.SYNC=1` → a tag mismatch raises trap cause 25 on the faulting instruction (precise:
  single-cycle core, combinational tag read → `mepc==PC`, no stall) instead of the async sticky bit.
- **Canonical validation** = two rules:
  - **Poison tag `0xF`**: a granule stored with tag `0xF` faults on *any* pointer tag (strong UAF —
    free ⇒ `STG 0xF` ⇒ every dangling color faults).
  - **STRICT** (`mte_ctrl.STRICT=1`): a tag-0 (canonical/untagged) pointer accessing a *non-zero-tagged*
    granule faults — catches "forgot to tag / confused-deputy" pointers instead of wildcarding.

## Tasks

- [x] `2.1` `mte_unit.sv`: implement `sync`, `strict`, poison(0xF) in the compare; drive `tag_sync_fault`. **DONE.** Also fixed `IRG` to skip `0xF` (poison) as well as `0` (wildcard).
- [x] `2.2` `riscv_cpu.sv`: wire `mte_sync_fault` into fault-chain slot 6 (cause 25), `trap_val=data_addr_eff`. **DONE.** Existing `~trap_taken` gating on reg-write/store already made the fault precise for free — no new suppression logic needed.
- [x] `2.3` `programs/emte_test/` — sync/poison/strict cases (return 0). **DONE, 8/8 checks pass.**
- [x] `2.4` `programs/emte_uaf/` — sync UAF: the write traps at the instruction, corruption never lands. **DONE, 5/5 checks pass, verified via an untagged "canary" read that the corrupting write never landed.**
- [x] `2.5` `docs/architecture.md` EMTE subsection. `make test` green. Commit `EMTE (sync + poison)`. **DONE.** No `.d2` edit needed — the `mte -> fault_merge: tag_flt` edge already existed from Phase 1.

## RTL spec

Extend the `mte_unit` compare:
```
match_fail = en & (is_load|is_store) & (
                 (mem_tag == 4'hF)                                   // poison: any access faults
               | (ptr_tag != mem_tag & ptr_tag != 4'h0)              // color mismatch (non-wildcard)
               | (strict & ptr_tag == 4'h0 & mem_tag != 4'h0) );     // strict: untagged ptr to tagged granule
assign tag_sync_fault  = match_fail &  sync;
assign tag_async_set   = match_fail & ~sync;
```
No new CSRs, no new instructions (STG with `0xF` poisons). Fault chain slot 6, cause 25, mtval =
`data_addr_eff`. Precise because the check is combinational in the faulting cycle. **No stall** —
keep tag RAM combinational-read (a registered RAM would need a 1-cycle stall gate; not chosen).

## Interaction

Below PMP/KTRR/APRR/SPRR in the chain (a permission-denied access never reaches the tag check).
SYNC/async mutually exclusive via the `sync` bit. Shares tag RAM + strip with Phase 1.

## Test plan

`programs/emte_test` (SYNC on):
1. Mismatch load/store → trap cause 25, `mtval==strip(ptr)`, precise (handler sees faulting PC).
2. Matching tag → no trap.
3. Poison a granule (`STG` tag 0xF) → any-color access traps 25.
4. STRICT: tag-0 pointer to a colored granule → trap 25; non-strict same case → no trap.
5. SYNC off but EN on → mismatch sets sticky (async), no trap (regression vs Phase 1).

`programs/emte_uaf`: repeat the MTE UAF in sync mode — the dangling *write* traps (25) and the
target memory is verified unchanged afterward; contrast with async which flags only after the write.

## Docs

`### EMTE (synchronous / canonical)` subsection under the MTE section: SYNC/STRICT semantics,
poison-tag table, precise-fault note. Cause-25 row already present from Phase 1.
