# Phase 1 — MTE (Memory Tagging, async)

**Depends on:** Phase 0. **Unblocks:** Phase 2 (EMTE).
**Apple equivalent:** MTE. **Cause:** none (async = polled sticky CSR).

## Goal

Tag memory per 16-byte granule and pointers per top-nibble; on a load/store tag mismatch,
set a sticky status bit (async) that software polls. Catches UAF / overflow after the fact.

## Mapping decision

- **Pointer tag** = bits `[27:24]` (slack in the fixed map; doesn't collide with `0x8` DMEM base),
  stripped from the effective address via `data_addr_eff` (Phase 0.6).
- **Granule** = 16 B, **tag** = 4 bits. 64 KiB DMEM → 4096 granules → 2 KiB tag RAM in a dedicated
  `mte_unit` (NOT carved from DMEM, so `Top.sv` decode is untouched). Index = `data_addr_eff[15:4]`.
- Normal pointer arithmetic (`addi`) preserves the tag (it's above bit 15) → no `ADDG` needed.
- RNG for `IRG` = 32-bit maximal-length LFSR seeded from `mte_seed` (reproducible in sim).

## Tasks

- [x] `1.1` `mte_ctrl`/`mte_seed`/`mte_status`/`mte_fault_addr` CSRs in `csr_unit.sv` (M-mode; reset 0 except seed=1). Wire `mte_ctrl.EN` to `mte_en` in `riscv_cpu.sv`. **DONE.**
- [x] `1.2` `src/rtl/mte_unit.sv` — tag RAM, LFSR, combinational compare, STG write, LDG/IRG results (signature below). **DONE.**
- [x] `1.3` Decode custom-1 `0x2B` in `controller.sv`: IRG (reg_write, result_src=0111), LDG (reg_write, result_src=1000), STG (no reg_write, `is_stg`). **DONE.**
- [x] `1.4` `riscv_cpu.sv`: instantiate `mte_unit`, feed `data_addr_eff`+`ptr_tag=alu_result[27:24]`, add IRG/LDG to result mux, sticky-status update, gate STG by `~stall & ~trap_taken`. **DONE.**
- [x] `1.5` `programs/mte_test/` (functional) — see below. Must return 0. **DONE, 11/11 checks pass.**
- [x] `1.6` `programs/mte_uaf/` (attack demo) — UAF detection via async flag. **DONE, 3/3 checks pass.**
- [x] `1.7` `docs/architecture.md` MTE section + `architecture.d2` tag-RAM node. `make test` green. Commit `MTE (tag RAM + async)`. **DONE.**

## RTL spec

**CSRs** (also in [CONVENTIONS.md](../CONVENTIONS.md)): `mte_ctrl` b0 EN/b1 SYNC/b2 STRICT/b3 STG_EN;
`mte_seed` LFSR state; `mte_status` b0 sticky/b1 was-store (HW-set, SW clear-only via CSRRC); `mte_fault_addr` first async addr.

**Instructions** (custom-1 `0x2B`, R-type):

| funct7 | funct3 | Mnemonic | Op |
|---|---|---|---|
| 0000000 | 000 | `IRG rd,rs1` | rd = (rs1 & ~TAG_MASK) \| (rand_nonzero<<24); advance LFSR |
| 0000000 | 001 | `STG rs1` | tag_ram[strip(rs1)[15:4]] ← rs1[27:24] (needs STG_EN) |
| 0000000 | 010 | `LDG rd,rs1` | rd = (rs1 & ~TAG_MASK) \| (tag_ram[strip(rs1)[15:4]]<<24) |

**Module:**
```systemverilog
module mte_unit (
  input  logic clk, reset,
  input  logic en, sync, strict, stg_en,     // mte_ctrl
  input  logic [31:0] seed,                   // mte_seed (reseed on CSR write)
  input  logic seed_we,
  input  logic [31:0] data_addr_eff,          // stripped
  input  logic [3:0]  ptr_tag,                // alu_result[27:24]
  input  logic is_load, is_store, is_stg, is_ldg, is_irg,
  input  logic stall, trap_taken,
  output logic tag_sync_fault,                // Phase 2 uses this
  output logic tag_async_set,                 // Phase 1: sets mte_status sticky
  output logic [3:0] mem_tag,                 // for LDG writeback
  output logic [3:0] rand_tag);               // for IRG writeback
```
- `mem_tag = tag_ram[data_addr_eff[15:4]]` (async read).
- mismatch = `en & (is_load|is_store) & (ptr_tag != mem_tag) & (ptr_tag != 4'h0)`  (tag 0 = wildcard/untagged).
- Phase 1: `tag_async_set = mismatch & ~sync`; `tag_sync_fault = 1'b0` (Phase 2 flips this on `sync`).
- STG write on posedge: `if (is_stg & stg_en & ~stall & ~trap_taken) tag_ram[strip[15:4]] <= ptr_tag;`
- LFSR advance on `is_irg` (posedge, `~stall`); `rand_tag` = mapped-nonzero nibble of state.
- STRICT/poison semantics deferred to Phase 2.

**riscv_cpu wiring:** result mux `0111 → {alu_result & ~TAG_MASK, ...}`? No — compute in `mte_unit`
outputs: `irg_result = (rd1 & ~TAG_MASK) | (rand_tag<<24)`, `ldg_result = (rd1 & ~TAG_MASK) | (mem_tag<<24)`;
mux slot 0111→irg_result, 1000→ldg_result. On `tag_async_set`, in `csr_unit`: set `mte_status[0]`, latch
`mte_fault_addr` if not already set, record `mte_status[1]=is_store`.

**Fault chain:** async raises no trap (slot 6 stays 0 in Phase 1). Sticky CSR only.

## Interaction

Strip feeds PMP/KTRR too → a mis-tagged pointer is still PMP/KTRR-checked first. No stall (combinational
tag RAM). Orthogonal to PAC (not a load/store). `mte_en=0` at reset → baseline tests unaffected.

## Test plan

`programs/mte_test` (check() idiom), enable MTE async (`mte_ctrl=0x9` EN+STG_EN):
1. `IRG` result nonzero & tag in [27:24]; deterministic under fixed `mte_seed`.
2. `IRG` twice → different tags (LFSR advanced).
3. `STG` a granule then `LDG` → round-trips the tag.
4. Matching-tag load & store → `mte_status==0`.
5. Mismatch load → `mte_status[0]==1`, `mte_fault_addr==strip(ptr)`, `mte_status[1]==0`.
6. Mismatch store → `mte_status[1]==1`.
7. tag-0 pointer to tagged granule → no flag (wildcard).
8. `mte_ctrl.EN=0` → no checking even on mismatch.

`programs/mte_uaf` (demo): bump-allocator hands an `IRG`-colored DMEM pointer; "free" recolors the
granule (`STG` new tag); dangling pointer's load sets `mte_status` → print "UAF detected". May exit
(self-checking) so it can also gate, or loop as a pure demo — prefer self-checking.

## Docs

`## Memory Tagging (MTE)` in `docs/architecture.md`: CSR table, granule/strip description, async-status
behavior, "sync path = EMTE" note; add tag RAM to memory-map note; add IRG/STG/LDG to ISA table; add
cause-25 row (marked EMTE). `architecture.d2`: `mte: "Tag RAM 4096×4b"` on the `alu → dmem` path +
`mte → fault_merge: tag_flt` edge. Re-render SVG (`d2 --layout=elk --pad=20 ...`).
