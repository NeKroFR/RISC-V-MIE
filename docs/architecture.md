# Architecture

## Overview

RV32IM CPU with Zicsr extension and M/U privilege modes.
Stall-capable datapath (multi-cycle operations supported via stall signal).
Harvard architecture, separate instruction and data memory.
Simulated via Verilator with DPI-C for UART I/O.

## ISA Support

| Extension | Instructions |
|-----------|-------------|
| RV32I | ADD, SUB, AND, OR, XOR, SLL, SRL, SRA, SLT, SLTU + immediate variants, LB/H/W/BU/HU, SB/H/W, BEQ/NE/LT/GE/LTU/GEU, JAL, JALR, LUI, AUIPC, ECALL, EBREAK, FENCE (NOP), MRET |
| RV32M | MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU (iterative, `muldiv_unit`: MUL* 6 cycles, DIV*/REM* 10, constant-time) |
| Zicsr | CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI |
| Custom-0 (PAC) | PACIA, PACDA, AUTIA, AUTDA |
| Custom-1 (MTE) | IRG, STG, LDG |
| Custom-2 (GXF) | genter, gexit, gret |

## Datapath

![Architecture datapath](./img/architecture.svg)

### PC Priority

```
if exc_valid          => exc_pc     (mtvec, or gxf_tvec for a guarded exception)
else if ret_taken     => ret_pc     (mepc / gxf_vec / gxf_ret / gxf_epc for mret/genter/gexit/gret)
else if branch | jump => pc_target  (pc + imm, or rd1 + imm for jalr)
else                  => pc + 4
```

`exc_valid` is the last select (it arrives last, from the fault merge); `csr_unit` exports
`exc_pc`/`ret_taken`/`ret_pc` separately for that reason. `trap_taken = exc_valid | ret_taken`
and `trap_pc` are unchanged and still gate register/memory/tag writes.

### Result Mux

`result_src` is 4 bits (widened from 3 in the MIE continuation's Phase 0 refactor):

| result_src | Source |
|------------|--------|
| 0000 | ALU result |
| 0001 | Load value |
| 0010 | PC + 4 (JAL/JALR link) |
| 0011 | PC + imm (AUIPC) |
| 0100 | Immediate (LUI) |
| 0101 | CSR read value |
| 0110 | PAC result (QARMA-64 lower 32 bits) |
| 0111 | MTE `IRG` result |
| 1000 | MTE `LDG` result |
| 1001 | RV32M result (iterative `muldiv_unit`) |

### Critical path (logic depth)

Single-cycle core: every security check on a load/store is combinational and in series in one
cycle. `make synth-top` measures the whole flattened core in 2-input gate levels (Kogge-Stone
adders, structure-preserving `abc -fast`; relative, not ns). See `devdocs/perf/` for history.

| | levels |
|---|---:|
| Whole core, all features | **40** (82 at baseline; 69 after perf C1, 62 after C2, 49 after C5, 48 after C7, 47 after C11/C13, 42 after C12, 40 after C14) |
| Whole core, security tied off | 37 (54 at baseline; 52 after C1/C2, 45 after C6, 38 after C7, 37 after C8) |
| Data address ready (`mem_addr`) | 19 (33 before C5) |

Path: `instr` → regfile → dedicated address adder (perf C5) → `mem_addr` → PMP match →
first-match mux tree over per-entry denials (SPRR/APRR pre-applied per entry, perf C2; mux
tree perf C11) → load/store fault
(MTE tag compare in parallel) → fault merge →
`exc_valid` → `pc_next` / CSR trap state / `mtval`. The fault merge is a flat one-hot
priority encoder (`s_k = f_k & ~hi_{k-1}`, AND-OR cause select; `trap_val` from the four
early tiers only, perf C8, so the late PMP/KTRR/MTE faults never reach it), so the
late PMP tiers are ~2 gates from its outputs, and `exc_valid` is the last select into
`pc_next` and the CSR file (perf C1, proven equivalent to the old if/else ladder by
`make equiv`).

Branches resolve on a dedicated comparator (`rd1 == rd2`, signed and unsigned `<`) straight
off the register file, not the ALU's SUB/SLT + zero flag (perf C6, proven equivalent): with
security tied off, that ALU → zero → `taken` → `pc_next` chain was the longest path.

Load/store/STG/LDG addresses come from a dedicated adder, `rs1 + imm` with the immediate
picked by opcode bits alone, instead of the ALU (perf C5). It equals the ALU's add on every
memory op (SVA, and `make equiv` on a `is_memop ? agu : alu_result` variant); on other
instructions the address is a don't-care, since every consumer (PMP, KTRR, misalign, MTE,
STG, `trap_val`'s data tier, the memory port) is gated by the op. With the address 14 levels
earlier, the PAC AUT result (last QARMA step pair → compare → fault merge) became the longest
path; perf C7 computes the output from a copy of steps 12-13 with constant step numbers
(no step-select mux; +8% QARMA cells), so the longest path is address → PMP → merge again.

`csr_unit` gives every CSR register an explicit write enable and next value (perf C14): the
early part (decode, CSR state, lock bits) is computed first, and `exc_valid` comes in as the
final AND or 2:1 select. That replaces one long if/else chain, from which yosys extracted
enables with the fault OR ~6 levels deep. The priority is the old chain's (exception, mret,
genter, gexit, gret, async MTE latch, software write; all under `~stall`), proven equivalent
by `make equiv`. The path now ends on many endpoints at once (CSR enables, regfile write, PC,
memory port), all within a gate or two of `exc_valid`.

## Modules

### `Top.sv`
Top-level. Connects CPU to memory and I/O. Loads `imem.hex` and `dmem.hex` at init.
Handles UART TX/RX and the exit mechanism. IMEM supports both read and write paths
(KTRR enforcement happens in the CPU, not here). The core tells the memory system when an
access commits: `mem_be` is nonzero only for a committing store, and `mem_re` pulses only for a
committing load (no trap, no redirect, no stall). Read side effects (UART RX consume) key off
`mem_re`, so a refused load has none.

### `riscv_cpu.sv`
CPU core. PC logic, immediate decoder, controller/ALU/regfile/CSR/PMP/QARMA/muldiv
instantiation, load extension (LB/LH/LBU/LHU alignment), store alignment (SB/SH byte
enables), branch resolution, PMP + PAC + KTRR fault merge, result mux, and stall gating.
The QARMA-64 (PAC, 7 cycles) and `muldiv_unit` (RV32M: MUL* 6 cycles, DIV*/REM* 10) engines each stall the
pipeline while running. KTRR fault check is inline (two comparators, no separate module).

### `controller.sv`
Combinational decoder. Inputs: opcode, funct3, funct7, funct12_0, priv_mode.
Outputs: all control signals (reg_write, result_src, alu_src, alu_ctrl, branch, jump,
jalr, is_store, is_csr, is_pac, is_muldiv, trap_cause, is_mret). ALU decoder maps
funct3/funct7 to 5-bit ALU control (base only; RV32M routes to `muldiv_unit`).

### `alu.sv`
5-bit control, 32-bit datapath, base RV32I ops only (ADD–SLTU at `0_xxxx`). RV32M is **not**
here — it moved to the iterative `muldiv_unit` (B3: the combinational MUL/DIV was the core's
critical path). Purely combinational.

### `muldiv_unit.sv`
Iterative RV32M multiply/divide on the stall path, mirroring QARMA's `start`/`valid`/`busy`
handshake. 32 shift-add steps for MUL/MULH{,SU,U}, 32 restoring-division steps for
DIV{,U}/REM{,U}. Sign fix-up and the spec's divide-by-zero / signed-overflow special cases are
resolved at latch time. **Constant-time:** the latency depends only on the opcode (public),
never on operand values, including the special cases (no early termination), so M-ops leave
no operand-dependent timing channel.

- **Multiply, 6 cycles** (1 latch + 4 iterations + 1 result; was 34, then 18 after perf C4).
  The `{hi, lo}` product register keeps `hi` in carry-save form (`hi_s + hi_c`, perf C10), so
  a shift-add step is one 3:2 compressor with no carry propagation: bit 0 of the window is
  final after the compressor and shifts into `lo`. 8 steps per cycle (24-25 levels); the one
  real add, `hi = hi_s + hi_c`, is done once in the result cycle.
- **Divide, 10 cycles** (1 latch + 8 iterations + 1 result; was 34, then 18 at radix 4). One
  radix-16 restoring step per cycle (perf C15): shift in 4 dividend bits, compare the partial
  remainder against all 15 multiples 1x..15x of the divisor in parallel (carry-out-only
  compares), take the largest that fits as the digit, and subtract that one multiple. The odd
  multiples 3x..15x are latched at start (11x and 13x via one carry-save level, so no chained
  adds); the even ones are shifts. ~33 levels per cycle, +6.4k cells (ks-bal).

Both stay well under the core's critical path (`make synth-top`).

### `reg_file.sv`
32×32-bit register file. 2 async read ports (rs1, rs2) + 1 extra read port (rd_addr2/rd3
for AUT instructions). Sync write. x0 hardwired to zero.

### `csr_unit.sv`
CSR registers + trap/privilege logic. Routes trap entry three ways by `G`/`GT` — normal
(→M-mode), guarded exception (→`gxf_tvec`, kernel untouched), and nested-guarded double
fault — all gated by `~stall` (audit B1). The CSR write request arrives as `csr_req =
is_csr & ~stall`; the trap gate is applied inside (the update chain already excludes every
trap case), so the late `trap_taken` stays off the CSR registers' write paths (perf C1). Handles MRET (restore from MPP; never raises `G`),
`genter`/`gexit`/`gret` (§ GXF), and CSR read-modify-write. Holds PMP registers (pmpcfg0,
pmpaddr0–3) with lock enforcement, PAC key registers, KTRR registers with write-once lock,
APRR/SPRR (§ APRR, § SPRR), and GXF's `gxf_vec`/`gxf_ret`(hardware-only)/`gxf_ctrl` +
guarded-exception `gxf_tvec`/`gxf_epc`/`gxf_cause`/`gxf_tval` + the internal `G`/`GT` flags.

### `qarma64.sv`
Multi-cycle QARMA-64-5 tweakable block cipher engine for PAC. 7-cycle iterative
implementation, two cipher steps per cycle (perf C3; was one per cycle, 15 cycles), following
paper Figure 3: initial whitening → 5 forward rounds → a 3-stage central
construction (forward `R(w1+T)` → pseudo-reflector → backward `Rbar(w0+T)`) → 5 backward
rounds → final whitening. Uses involutory S-box (σ₀) and involutory MixColumns
(`M=Q=M4,2`, Midori-64 style). Driven by `start` pulse, asserts `valid` for 1 cycle when
the result is ready. (An earlier version used a shorter 14-cycle, 2-stage central
construction that did not match the paper's test vector — see § QARMA-64-5 and the KAT.)

### `pmp_unit.sv`
Combinational PMP checker. 4 entries, checks PC (fetch) and the effective data address
(load/store) against pmpaddr/pmpcfg. Faults merge with controller trap causes in `riscv_cpu.sv`.
Also composes the matched entry's raw R/W/X through SPRR's remap LUT (§ SPRR) and then
APRR's AND-mask (§ APRR) before the fault decision, and reports `perm_overlay` when either
overlay (not raw PMP) is what caused a load/store denial.

For data accesses the SPRR remap and APRR mask are applied **per entry, from CSR state only**,
in parallel with address generation (perf C2): each entry's load/store denial (with and without
overlays) is ready before the address is, so the address only drives match → one-hot
first-match → AND-OR. The original selected-entry formulation (select the matched entry, then
remap, mask, compare) is kept in the module as `ref_*`, asserted equal to the fast path in
simulation, and `make equiv` proves the rewrite equivalent. The fetch side (`pc` comes straight
from a register, off the critical path) keeps the select-then-remap form.

### `mie_pkg.sv`
Shared package: trap-cause and custom-CSR-address localparams, the MTE pointer-tag mask,
and `range_hit()` (half-open range check, used by KTRR and future region-match logic).
Centralizes the constants every MIE feature module reads instead of repeating magic
numbers; imported with `import mie_pkg::*;`.

### `mte_unit.sv`
Combinational tag checker + tag RAM (4096 x 4-bit) for MTE (§ Memory Tagging). Compares
the pointer's tag nibble against its granule's stored tag on load/store, drives `STG`'s tag
RAM write and `IRG`'s LFSR-based tag generation, and exposes `LDG`'s tag readback. No stall
(the tag RAM read is combinational, one cycle like the rest of this core).

### Effective data address (`data_addr_eff`)
`riscv_cpu.sv` computes `data_addr_eff` from `alu_result`, stripping the MTE pointer tag
(bits `[27:24]`) when MTE is enabled; identity otherwise. Feeds `mem_addr`, `pmp_unit`'s
`data_addr`, and the KTRR range check. `alu_result` itself (untouched) still feeds the
ALU writeback path, so tagged-pointer arithmetic preserves the tag in registers.

## Memory Map

| Address | Size | Description |
|---------|------|-------------|
| `0x00000000` | 64 KiB | IMEM, instruction memory (read-write, loaded from `imem.hex`, lockable via KTRR) |
| `0x10000000` | 4 B | EXIT, write here to terminate simulation (value = return code) |
| `0x40000000` | 4 B | UART data, write: TX byte, read: RX byte |
| `0x40000004` | 4 B | UART LSR, bit 0: RX ready, bit 5: TX ready (always 1) |
| `0x80000000` | 64 KiB | DMEM, data memory (read-write, loaded from `dmem.hex`) |

MTE's tag RAM (4096 x 4-bit, one entry per 16 B DMEM granule) is a dedicated array inside
`mte_unit.sv` — **not** carved out of the DMEM address space above, so this decode table
and `Top.sv` are unaffected by MTE.

### UART

- TX: Write a byte to `0x40000000`. Output via `$write`/`$fflush`.
- RX: Poll LSR bit 0. When set, read byte from `0x40000000`. A committing load of it (`mem_re`)
  clears the ready flag; a load the core refuses (PMP/KTRR/MTE fault, misaligned, ...) does not,
  so a denied U-mode read cannot steal input from M-mode (`programs/uart_rx_test`).
  Input comes from stdin via DPI-C `dpi_getchar()` (non-blocking, raw terminal mode).

## Privilege Modes

Two modes: **Machine (M)** and **User (U)**.

| Feature | M-mode | U-mode |
|---------|--------|--------|
| CSR access | Allowed | Traps (illegal instruction) |
| MRET | Allowed | Traps (illegal instruction) |
| ECALL cause | mcause = 11 | mcause = 8 |
| Memory access | Full (unless locked PMP entry) | PMP-enforced |

CPU starts in M-mode after reset.

There is also an orthogonal **G (guarded)** flag on top of M-mode — see § GXF. `G` isn't a
third privilege ring: guarded code still runs as M-mode, just with the guarded-only CSR
set unlocked (once § GXF's PROTECT is set). A trap taken while `G=1` is a **guarded
exception**, handled in the guarded context (vector `gxf_tvec`, flag `GT`), never by the
normal kernel — so `G` rises only via `genter` and `mstatus.MPG` is retired (see § GXF).

### Trap Entry

Routing depends on `G`/`GT` (§ GXF). Trap entry (all forms) is gated by `~stall`: a fault
coincident with a PAC/AUT stall waits for the stall to clear before committing, so the frozen
instruction's saved state is not corrupted (audit B1).

**Normal exception** (`exc_valid & ~G`):

1. `mepc ← PC` (faulting instruction address)
2. `mcause ← trap_cause`
3. `mtval ← trap_val` (faulting address for PMP/KTRR/APRR/SPRR/EMTE, faulting pointer for PAC, 0 otherwise)
4. `mstatus.MPP ← current privilege`
5. `mstatus.MPIE ← mstatus.MIE`
6. `mstatus.MIE ← 0`
7. `privilege ← M`
8. `PC ← mtvec`

**Guarded exception** (`exc_valid & G & ~GT`): handled in the guarded context, kernel state
untouched (§ GXF, closes A1): `gxf_epc ← PC`, `gxf_cause ← cause`, `gxf_tval ← trap_val`,
`GT ← 1`, `trap_in_guard` sticky-latches; `G` stays 1, privilege stays M; `PC ← gxf_tvec`.

**Nested guarded (double) fault** (`exc_valid & G & GT`): terminal. As a normal exception but
`mcause ← 27` and `GT ← 0` — no guarded resume path.

### MRET

1. `privilege ← mstatus.MPP`
2. `G ← 0` — **MRET never raises `G`.** Guarded exceptions self-handle, so the old MPG-restore
   path is removed; plain M-mode can no longer choose a PC at which `G` becomes 1 (audit A1).
   `G` rises only via `genter` (which always lands at the frozen `gxf_vec`).
3. `mstatus.MIE ← mstatus.MPIE`
4. `mstatus.MPIE ← 1`
5. `mstatus.MPP ← U`
6. `PC ← mepc`

`mstatus.MPG` (bit 13) is retired by the guarded-exception model — it reads 0 (WPRI) and has
no functional role.

## CSRs

| Address | Name | Description |
|---------|------|-------------|
| `0x300` | mstatus | MIE [3], MPIE [7], MPP [12:11] |
| `0x305` | mtvec | Trap vector base (reset: `0x100`) |
| `0x340` | mscratch | Scratch register for trap handlers |
| `0x341` | mepc | Exception PC |
| `0x342` | mcause | Trap cause code |
| `0x343` | mtval | Trap value (faulting address for access faults) |
| `0x3A0` | pmpcfg0 | PMP config for entries 0–3 (4 packed bytes) |
| `0x3B0` | pmpaddr0 | PMP address register 0 |
| `0x3B1` | pmpaddr1 | PMP address register 1 |
| `0x3B2` | pmpaddr2 | PMP address register 2 |
| `0x3B3` | pmpaddr3 | PMP address register 3 |
| `0x7C0` | pac_ia_key0 | PAC IA key bits [31:0] (M-mode only) |
| `0x7C1` | pac_ia_key1 | PAC IA key bits [63:32] |
| `0x7C2` | pac_ia_key2 | PAC IA key bits [95:64] |
| `0x7C3` | pac_ia_key3 | PAC IA key bits [127:96] |
| `0x7C4` | pac_da_key0 | PAC DA key bits [31:0] (M-mode only) |
| `0x7C5` | pac_da_key1 | PAC DA key bits [63:32] |
| `0x7C6` | pac_da_key2 | PAC DA key bits [95:64] |
| `0x7C7` | pac_da_key3 | PAC DA key bits [127:96] |
| `0x7C8` | ktrr_base | KTRR region start address (byte, inclusive) |
| `0x7C9` | ktrr_limit | KTRR region end address (byte, exclusive) |
| `0x7CA` | ktrr_lock | Bit 0: locked (write-once, cannot clear until reset) |
| `0x7CB` | mte_ctrl | b0 EN, b1 SYNC (EMTE), b2 STRICT (EMTE), b3 STG_EN |
| `0x7CC` | mte_seed | LFSR reseed value for IRG (reset: 1) |
| `0x7CD` | mte_status | b0 sticky async fault, b1 was-store (HW-set; SW clear-only, e.g. `csrc` all-ones) |
| `0x7CE` | mte_fault_addr | First async-faulting (stripped) address since last clear |
| `0x7CF` | aprr | b[11:0]: 4 entries x {X,W,R} AND-mask (3 bits each), b31 LOCK. Reset `0xFFF` (all-pass) |
| `0x7D0` | sprr | b[23:0]: 8-entry {X,W,R} remap LUT (3 bits each), b30 LOCK, b31 EN. Reset: identity LUT, EN=0 |
| `0x7D1` | gxf_vec | Guarded entry vector (call-gate target). Frozen once `gxf_ctrl.PROTECT` is set |
| `0x7D2` | gxf_ret | `{PC[31:2], priv}` saved by `genter`, restored by `gexit`. **Hardware-only** (no software write path) — closes the A1 `gxf_ret` redirect facet |
| `0x7D3` | gxf_ctrl | b0 G (ro), b1 PROTECT (write-once), b2 trap_in_guard (sticky), b3 GT (ro, guarded-trap-active) |
| `0x7D4` | gxf_tvec | Guarded trap vector (§ GXF guarded exceptions). Frozen once `PROTECT` is set |
| `0x7D5` | gxf_epc | Guarded exception PC. HW-written on a guarded exception; guarded-writable (adjust to skip) |
| `0x7D6` | gxf_cause | Guarded exception cause. HW-written, software read-only |
| `0x7D7` | gxf_tval | Guarded exception value. HW-written, software read-only |

### Trap Causes

| Code | Cause |
|------|-------|
| 0 | Instruction address misaligned (taken jump/branch to a non-4-byte target) |
| 1 | Instruction access fault (PMP, or fetch outside IMEM) |
| 2 | Illegal instruction |
| 3 | Breakpoint (EBREAK) |
| 4 | Load address misaligned (lh/lhu 2-byte, lw 4-byte) |
| 5 | Load access fault (PMP) |
| 6 | Store address misaligned (sh 2-byte, sw 4-byte) |
| 7 | Store/AMO access fault (PMP) |
| 8 | Environment call from U-mode |
| 11 | Environment call from M-mode |
| 18 | PAC authentication failure (AUTIA/AUTDA mismatch) |
| 24 | KTRR store fault: write to a locked KTRR range, or any store to IMEM once GXF PROTECT seals code (A1) |
| 25 | EMTE synchronous tag fault (mismatch / poison / strict) — not raised by MTE's async mode |
| 26 | Permission-overlay fault — load/store denied by SPRR's remap and/or APRR's mask, not raw PMP |
| 27 | GXF nested-guarded (double) fault — a trap taken while already in a guarded handler (`GT=1`); terminal, drops to the kernel with `G=0` |

## Physical Memory Protection (PMP)

4 PMP entries. M-mode configures regions + permissions; U-mode access is checked
against them on every fetch/load/store.

### pmpcfg0 Entry Format

Each entry = one byte of `pmpcfg0` (entry 0 = bits [7:0], entry 3 = bits [31:24]).

| Bit | Field | Description |
|-----|-------|-------------|
| 7 | L | Lock, when set the entry is locked and also enforced for M-mode |
| 6:5 | — | Reserved (WIRI) |
| 4:3 | A | Address matching mode |
| 2 | X | Execute permission |
| 1 | W | Write permission |
| 0 | R | Read permission |

### Address Matching Modes

| A | Mode | Matching |
|---|------|----------|
| 00 | OFF | Entry disabled |
| 01 | TOR | Top of Range: `pmpaddr[i-1] <= addr[31:2] < pmpaddr[i]` (entry 0 lower bound = 0) |
| 10 | NA4 | Naturally Aligned 4-byte: `addr[31:2] == pmpaddr[i]` |
| 11 | NAPOT | Naturally Aligned Power-of-Two: masked comparison using `pmpaddr` encoding |

### NAPOT Address Encoding

For a region of size `2^n` bytes at base address `base` (n >= 3):
`pmpaddr = (base >> 2) | ((1 << (n-3)) - 1)`

### Matching & Permissions

- First matching entry wins (priority encoder, entry 0 = highest).
- U-mode no match: fault if any entry is active (A != OFF), otherwise allow (backward compat).
- M-mode no match: always allow.
- Lock (L=1): M-mode also subject to RWX bits.

### Faults

| Fault | mcause | mtval |
|-------|--------|-------|
| Instruction address misaligned | 0 | Target address |
| Instruction access | 1 | PC |
| Load address misaligned | 4 | Address |
| Load access | 5 | Address |
| Store address misaligned | 6 | Address |
| Store/AMO access | 7 | Address |

Priority: `instr fetch fault (1) > instr-addr-misaligned (0) > controller trap > PAC auth fail
(18) > load/store-addr-misaligned (4/6) > KTRR fault (24) > load/store access
(SPRR/APRR-aware: 26 if the overlay caused the denial, else 5/7) > EMTE sync fault (25)`.
Because cause 0 is a real exception code, the merge carries a separate `exc_valid` bit rather
than treating a zero cause as "no trap". The **full ladder is asserted** in `riscv_cpu.sv`
(audit B2): for every combination, the merged cause equals the highest asserted fault, and
`exc_valid` fires iff some fault is asserted — so a reorder or a leaked lower cause under a
combined fault (which the per-primitive tests never construct together) is caught by `--assert`.

### Lock Bit Writes

- `pmpcfg0`: bytes with L=1 are read-only.
- `pmpaddr[i]`: blocked if entry i locked, or if entry i+1 uses TOR and is locked.

### CSR write legalization (WARL)

- `mstatus.MPP` (b12:11) is WARL to the two privileges this core implements — `U=00`, `M=11`;
  a write of the illegal `01`/`10` keeps the current value (so software can't fabricate an
  S-mode return state).
- `mstatus.MPG` (b13) is retired (§ GXF guarded exceptions) — reads 0, no functional role;
  software writes to `mstatus` preserve it at 0.
- `mtvec.MODE` (b1:0) is WARL to `00` (direct); this core has no vectored trap delivery, so
  MODE bits never survive to be used as a trap vector.
- Accessing a CSR the core does not implement (anything outside `is_known_csr`) is an illegal
  instruction (cause 2), not a silent read-0 / swallowed write — so absent optional registers
  (the `cycle`/`instret` counters, `mcounteren`/`mcountinhibit`, the Sdtrig trigger CSRs)
  can't masquerade as present. The priv-spec **mandatory** M-mode CSRs are recognized and read
  0 where their value is fixed here (`misa`, `mie`, `mip`, `mvendorid`/`marchid`/`mimpid`/
  `mhartid`), so portable code that inspects them (e.g. `misa.C` to pick IALIGN) still runs.

## Access Protection Rerouting (APRR)

Apple APRR analog: lets M-mode instantly narrow its own effective permissions on a PMP
entry by writing one CSR — no `pmpcfg` edit (which may itself be locked), no TLB flush
(this core has no TLB to flush). AND-only, so it can only ever tighten, never widen, a
region's permissions relative to what `pmpcfg` already grants.

### CSR

See the CSR table above (`aprr`, `0x7CF`).

### Behavior

- `eff_rwx = raw_rwx & aprr_mask[matched_entry]`, applied to whichever PMP entry actually
  matched the access (fetch and data accesses are masked independently — they can match
  different entries). A non-match is untouched; there's no entry to index.
- Composition, not a parallel check: the masked R/W/X feeds the *same* fault decision PMP
  already made (locked-entry-gates-M-mode, U-mode always checked) — the structure is
  unchanged from plain PMP, just fed narrower permissions. Consequence: on an **unlocked**
  entry, M-mode still ignores R/W/X entirely (as it always has) and `aprr` has no effect
  for M-mode there; `aprr` only bites M-mode on entries that are *also* locked. For
  U-mode, `aprr` always applies (U-mode already respects every entry's R/W/X).
- `aprr` resets to `0xFFF` (every entry's mask = `111`, i.e. no tightening) — byte-identical
  to pre-APRR PMP behavior until software writes it.
- Lock (`b31`): free to write until locked; once locked it's sticky (can't be cleared
  without a reset) and further writes can only narrow the mask further (bitwise AND with
  the new value) — the same one-way-lock idiom as `ktrr_lock`.
- Fetch-side denial caused by the mask still reports cause 1 (folded into the regular PMP
  instruction fault, no separate cause) — only load/store denials get the dedicated
  overlay cause below.

### Usage idiom (M-mode self-tightening)

APRR only bites **M-mode** on entries that are also **locked** (`L=1`) — on an unlocked entry
M-mode ignores R/W/X, so the mask has nothing to gate. The pattern for "kernel narrows its own
permissions at runtime" is therefore: **provision the region as a locked PMP entry at the full
ceiling it will ever need (e.g. RWX), then tighten at runtime by writing `aprr`.** The lock
binds M-mode to the entry; APRR narrows within that ceiling and — until `aprr[31]` locks — can
widen back up to it. U-mode is masked on every matched entry regardless of the lock. This is
the same "locked ceiling, overlay flips within it" model SPRR uses (§ SPRR W^X).

### Fault

| Fault | mcause | mtval |
|-------|--------|-------|
| Load/store denied by the `aprr` mask specifically (raw PMP would have allowed it) | 26 | Faulting (effective) address |

If raw PMP would have denied the access anyway, the ordinary PMP cause (5/7) is reported
instead — 26 means "the mask is why," not just "the access was denied."

### Interaction

Below KTRR in the priority chain (a KTRR-locked region still wins outright). Composes with
SPRR (below): `PMP match -> SPRR remap -> APRR mask -> compare`. Independent of MTE/PAC/GXF.

## Secure Permission Remapping (SPRR)

Apple SPRR analog: redefines what a permission *code* means at runtime via an 8-entry
lookup table, so one CSR write can flip every region using that code at once — the
"mass-flip" property a per-region `pmpcfg`/`aprr` edit can't give you in a single
operation. Division of labor: **SPRR remaps the encoding** (upstream, changes what raw
code N means), **APRR tightens the result** (downstream, narrows whatever SPRR produces).

### CSR

See the CSR table above (`sprr`, `0x7D0`).

### LUT semantics

- The matched PMP entry's raw `{X,W,R}` (3 bits, same order as `pmpcfg`) is treated as an
  index `c` (0–7) into an 8-entry table: `remapped = sprr_en ? (lut[c] & c) : c`.
- **The LUT output is AND-ed with the raw code**, so a remap can only ever *drop* permission
  bits, never grant them (`remapped ⊆ raw`, asserted in `pmp_unit`). Without this, remapping a
  locked read-only entry's code to RW would make it writable — SPRR amplifying authority past a
  PMP lock, the opposite of its role. A remap that would widen a bit is silently a no-op for
  that bit.
- Reset is the **identity table** (`lut[c] == c` for every `c`) with `EN=0` — byte-identical
  to pre-SPRR PMP behavior until software both fills in a non-identity entry *and* sets EN.
- Composition: `remapped` (SPRR's output) feeds APRR's mask exactly like PMP's raw R/W/X
  used to — `eff_rwx = remapped & aprr_mask[entry]`. Fetch and data checks remap
  independently, since they can match different PMP entries.
- Lock (`b30`): write-once, like `ktrr_lock` — once set, the *entire* register (LUT, LOCK,
  EN) is frozen; unlike APRR's monotonic-AND-tighten, there's no "only narrows further"
  rule here, because a remap table isn't a permission mask to begin with.

### W^X and the ceiling model

`& raw` bounds a remap by the entry's **provisioned** `pmpcfg` code (its ceiling), not by
whatever the LUT last produced — so it blocks *amplification past PMP*, never *flipping within
PMP*. Runtime W^X is therefore fully expressible: provision a JIT region as a **locked PMP
entry at RWX** (code 7). Because `lut[7] & 7 == lut[7]`, one write to `sprr` presents any
subset and flips **every** RWX-coded region at once:

| Intent | `lut[7]` | eff `{X,W,R}` |
|--------|----------|---------------|
| Writable (fill JIT) | `011` | RW |
| Executable (run JIT) | `101` | RX |
| Sealed | `001` | R |

The LUT is mutable until `sprr[30]` locks, so the flip repeats. Under GXF PROTECT `sprr` is
guarded, so only the guarded context owns the flip — mirroring Apple's PPL-owned SPRR. (APRR
gives the same toggle per-entry via its mask; SPRR's distinction is the mass flip by code.)
`& raw` only ever costs you the ability to exceed the PMP-provisioned ceiling — which is
exactly the authority-amplification it exists to prevent.

### Fault

Shares APRR's cause 26 and `mtval` semantics (§ APRR) — `perm_overlay` doesn't distinguish
whether SPRR's remap or APRR's mask (or both) caused the denial.

### Interaction

Upstream of APRR, below KTRR, orthogonal to MTE/PAC. PMP + SPRR + APRR are the full
permission stack GXF (below) guards access to.

## Guarded Execution Context (GXF)

Apple GXF analog: a call-gated context that walls off sensitive control state (PAC keys,
KTRR's lock, APRR/SPRR config) from the normal M-mode kernel, so even a compromised kernel
can't touch it. Modeled as an **orthogonal `G` flag on top of M-mode**, not a third
privilege ring — this core only has M/U, and the security value is protecting *CSRs*, not
banking all 32 GPRs (guarded code saves/restores registers like any trap handler would, if
it needs to).

### CSRs

See the CSR table above (`gxf_vec`, `gxf_ret`, `gxf_ctrl`, and the guarded-exception CSRs
`gxf_tvec`/`gxf_epc`/`gxf_cause`/`gxf_tval`).

### Instructions (custom-2, opcode `0x5B`, R-type)

| funct7 | Mnemonic | Operation |
|--------|----------|-----------|
| 0000000 | `genter rs1` | M-mode and `~G` (else illegal(2)): `gxf_ret ← {PC+4[31:2], priv}`, `G ← 1`, `PC ← gxf_vec` |
| 0000001 | `gexit` | `G=1` only (else illegal(2)): `priv ← gxf_ret[1:0]`, `G ← 0`, `GT ← 0`, `PC ← {gxf_ret[31:2], 2'b00}` |
| 0000010 | `gret` | `GT=1` only (else illegal(2)): `GT ← 0` (G stays 1), `PC ← gxf_epc` — return from a guarded exception |

All three route through the same `trap_taken`/`trap_pc` mux as `MRET` — no separate
PC-redirect path. `genter` saves **`PC+4`**, not `PC` — it's a call gate, so `gexit` resumes
past it (like `JAL`/`JALR`'s link register), not re-execute it. `rs1` is a software-convention
argument to the guarded stub; hardware doesn't route it anywhere special (GPRs aren't banked).
**Because GPRs aren't banked, a C wrapper for `genter` must declare all caller-saved
registers clobbered** (it is a call that returns via `gexit`); see `programs/gxf_test`.

### Guarded-only CSR set

PAC keys (`0x7C0`–`0x7C7`), `ktrr_lock` (`0x7CA`), the PMP config `pmpcfg0` (`0x3A0`) and
`pmpaddr0`–`3` (`0x3B0`–`0x3B3`), `mte_ctrl` (`0x7CB`), `mte_seed` (`0x7CC`), `aprr` (`0x7CF`),
`sprr` (`0x7D0`). The base PMP config and the MTE RNG seed are guarded too, not just the
APRR/SPRR overlays — otherwise a post-PROTECT kernel could rewrite an unlocked PMP entry (or
reseed the tag RNG) and undercut the very permission stack the overlays sit on. Before
`gxf_ctrl.PROTECT` is set, these behave exactly as their own
sections describe (plain M-mode access) — every prior-phase test that writes them stays
green. Once `PROTECT=1`, reading **or** writing any of them from outside a guarded context
(`G=0`) is illegal(2), exactly like attempting a CSR from U-mode; from `G=1` they're
unaffected. The guarded-exception CSRs `gxf_tvec`/`gxf_epc`/`gxf_cause`/`gxf_tval`
(`0x7D4`–`0x7D7`) are **also** in this set. `gxf_vec` and `gxf_tvec` have their own freeze
(write-ignored once `PROTECT=1`, for anyone, guarded code included, so neither vector can be
redirected after commit); `gxf_ret` is now **hardware-only** (written by `genter`, read by
`gexit`, no software write path), which closes the earlier `gxf_ret` redirect gap, and it is
in the guarded-only set too, so after PROTECT plain M-mode can't even read it (`gxf_test` [10]).
That is defence in depth, not a confidentiality fix: `genter` is M-mode-only and can't nest, so
`gxf_ret` only ever holds the kernel's own `genter` site (`PC+4`, mode M), which it already knows.
The register simply has no use outside the guarded context. `gxf_ctrl`
stays a plain M-mode CSR (only PROTECT/trap_in_guard are software-writable; `G`/`GT` are ro).

### Behavior

- `gxf_ctrl` bit 0 (`G`) and bit 3 (`GT`, guarded-trap-active) are read-only, mirroring the
  internal flags. Bit 1 (`PROTECT`) is write-once (same idiom as `ktrr_lock`). Bit 2
  (`trap_in_guard`) is a sticky status bit: hardware sets it when a trap is taken while
  `G=1`; software clears it with a normal write (e.g. `csrc`).
- **`G` rises only via `genter`**, which always lands at the frozen `gxf_vec`. `MRET` never
  raises `G` (it sets `G←0`). This is the core of the A1 fix: plain M-mode cannot choose a
  PC at which `G` becomes 1, because the old MPG/`MRET`-resume path is gone entirely — a trap
  taken while guarded no longer routes through the kernel (see § Guarded exceptions).
- Reset: `G=0`, `GT=0`, `PROTECT=0` — full back-compat until software opts in.

### Guarded exceptions

A trap taken while `G=1` is a **guarded exception**: it is handled inside the guarded
context, never by the normal (untrusted) kernel. This is the honest realization of GXF's
threat model — a compromised kernel cannot observe or redirect guarded execution.

- On a guarded exception (`G=1`, `GT=0`): hardware saves `gxf_epc ← PC`, `gxf_cause ← cause`,
  `gxf_tval ← trap_val`, sets `GT=1`, keeps `G=1` and privilege `M`, and vectors to the
  guarded handler at `gxf_tvec`. **`mepc`/`mcause`/`mtval`/`mstatus` are untouched** — the
  kernel's trap state is undisturbed.
- The guarded handler runs at `G=1, GT=1`. It may adjust `gxf_epc` (e.g. `+4` to skip a
  faulting instruction — it has guarded write access), then returns with **`gret`**, which
  sets `GT=0`, keeps `G=1`, and resumes at `gxf_epc`. A guarded handler may instead `gexit`
  to abort the guarded session and return to the `genter` call site.
- A fault *inside* the guarded handler (`GT=1`) is a **nested guarded (double) fault**:
  terminal. It drops to the kernel with `mcause=27`, `G=0`, `GT=0` (no guarded resume). A
  correct guarded handler does not fault; this is the safety valve, not a resume path.
- Verified by `gxf_test` (a guarded illegal-instruction fault handled + `gret`-resumed) and
  by `gxf_resume_test` (the A1 attack: the kernel handler is never entered, guarded state
  never leaks).

### Fault

GXF misuse (`genter` from U-mode or while already `G=1`, `gexit` with `G=0`, `gret` with
`GT=0`, a guarded-only CSR touched from outside a guarded context) reuses illegal
instruction, cause **2** — folded into the "controller trap" priority tier. When such an
illegal fires while `G=1` it becomes a guarded exception (routed to `gxf_tvec` with
`gxf_cause=2`), not a kernel trap. The nested-guarded (double) fault uses cause **27**
(§ Trap Causes). `mtval=0` for the illegal cases.

### Code sealing under PROTECT (closes A1's composition gap)

GXF's guarantee — "even a compromised kernel can't reach guarded state" — rests on the
guarded stub being **immutable**: `genter` is executable by *any* M-mode code (it is gated
only on M-mode and `~G`, with no PROTECT precondition — a compromised kernel may call the
gate), and `gxf_vec` freezes only the entry *address*, not the *instructions* there. If the
stub's code stayed writable, a compromised kernel could overwrite it, `genter`, and run
arbitrary code at `G=1` with the full guarded-CSR set open.

So **setting `gxf_ctrl.PROTECT` seals all code**: once PROTECT is set, any store to IMEM
(`addr[31:16]==0x0000`) faults with cause 24 (§ Trap Causes), for M-mode and guarded code
alike. This is enforced in hardware (`riscv_cpu.sv` `imem_store_sealed`), so the guarded
stub — and every other instruction — is immutable the moment guarded protection is committed.
The integrator no longer has to remember to KTRR-lock the stub separately; PROTECT is
self-sufficient. (KTRR remains available to lock a code range write-once *before* PROTECT,
e.g. during boot; the two compose — KTRR is a per-range write-once lock, PROTECT is the
whole-IMEM seal that turns on with guarded mode.) Verified by `gxf_test` (a plain-M-mode
attempt to overwrite the guarded stub after PROTECT faults 24, and the stub then still runs
unchanged) and by the `imem_store_sealed |-> ktrr_fault` SVA.

### Interaction

Composes with every prior phase: PROTECT is the outer wall around PMP+SPRR+APRR's
permission stack and PAC's keys — and, per § Code sealing, over IMEM itself. Because
protection is opt-in and off at reset, every baseline and prior-phase test stays green
without modification.

**Audit A1 closed (Phase 6).** The original design routed guarded traps through the normal
kernel and restored `G` from `mstatus.MPG` on `MRET`, so a compromised kernel entered on a
trap-from-guard could point `mepc` (or the plain-writable `gxf_ret`) at an attacker gadget
and `mret`/`gexit` back into `G=1` at that PC. Closed by (a) self-handling guarded exceptions
(above) so the kernel is never in the loop, (b) removing the MPG/`MRET`-resume path so `G`
rises only via `genter`, and (c) making `gxf_ret` hardware-only. See
`devdocs/phases/phase-6-gxf-guarded-exceptions.md`.

## Stall Infrastructure

A `stall` signal in `riscv_cpu.sv` gates PC updates, register writes, store operations,
CSR writes, **and trap entry** (audit B1: a fault coincident with a stall must wait for the
stall to clear, else re-firing trap entry each frozen cycle corrupts `mstatus`/`mepc`).
Driven by two multi-cycle units sharing the same handshake:
`stall = (is_pac & ~qarma_valid) | (is_muldiv & ~muldiv_valid)`.
QARMA-64 (PAC) freezes the pipeline for 6 cycles (7 including the retiring cycle); `muldiv_unit` (RV32M) for 5 on a
multiply (8 carry-save steps per cycle) and 9 on a divide (one radix-16 step per cycle). Each latches its operands on a `start`
pulse and pulses `valid` for one cycle when the result is ready, at which point `stall`
drops and the instruction retires.

## Pointer Authentication Code (PAC)

Signs and verifies pointers using QARMA-64-5 (tweakable block cipher).
Each pointer gets a cryptographic tag tied to a context value. Corrupted or tampered pointers fail verification.

### Instructions

Custom-0 opcode space (`0x0B`), R-type encoding. Allowed in both M-mode and U-mode.

| funct7 | funct3 | Mnemonic | Operation |
|--------|--------|----------|-----------|
| 0000000 | 000 | PACIA rd,rs1,rs2 | rd = PAC(rs1, rs2, key_ia) |
| 0000000 | 001 | PACDA rd,rs1,rs2 | rd = PAC(rs1, rs2, key_da) |
| 0000001 | 000 | AUTIA rd,rs1,rs2 | trap(18) if PAC(rs1, rs2, key_ia) != rd |
| 0000001 | 001 | AUTDA rd,rs1,rs2 | trap(18) if PAC(rs1, rs2, key_da) != rd |

- **PACIA/PACDA:** Compute a 32-bit authentication code from pointer (rs1), modifier (rs2), and key. Result goes in rd.
- **AUTIA/AUTDA:** Recompute the PAC and compare against rd. On mismatch, trap with mcause=18 and mtval=rs1.
- funct7[0]: 0 = sign (PAC), 1 = authenticate (AUT)
- funct3[0]: 0 = IA key, 1 = DA key

### QARMA-64-5

64-bit tweakable block cipher. Plaintext = `{32'b0, pointer}`, tweak = `{32'b0, modifier}`,
key = 128-bit from PAC CSRs. Result: lower 32 bits of ciphertext.

Iterative schedule of 13 steps, following the paper's Algorithm 1 (Figure 3) directly rather
than a shortcut (an earlier version of this module used a simplified 14-cycle, 2-stage
central construction that did not match the published algorithm or its own test vectors):
1. Initial whitening: `IS = P ^ w0`
2. Forward rounds `i=0..4`: AddTweakey(`k0+T+c_i`) → ShuffleCells → MixColumns → SubCells
   (`i=0` is a *short round*: skips ShuffleCells and MixColumns entirely)
3. `IS = R(IS, w1+T)` — one more full **forward** round, no constant
4. Pseudo-reflector: ShuffleCells → MixColumns (as `Q`, same matrix as `M`) → AddTweakey(`k1`) → InvShuffleCells
5. `IS = Rbar(IS, w0+T)` — one full **backward** round, no constant (the paper's Figure 3
   box labels this step "R" like step 3, but only a backward-shaped round here reproduces
   the published test vector — see `qarma64.sv`'s header)
6. Backward rounds `i=4..0`: tweak updates *first*, then SubCells → MixColumns → InvShuffleCells → AddTweakey(`k0+T+c_i+α`)
   (`i=0` is a short round: skips MixColumns and InvShuffleCells)
7. Final whitening: `C = IS ^ w1`

`k1 = k0`, `w1 = ω(w0)` — a whole-word LFSR: rotate `w0` right by 1, then XOR `w0`'s
*original* top bit into the rotated result's bit 0 (easy to get backwards — an earlier
version XORed it into bit 63 instead, which doesn't match the published vector). The tweak
update is the `h` cell permutation followed by a 4-bit per-cell LFSR applied *only* to
cells `{0,1,3,4,8,11,13}`.

Properties: involutory S-box (σ₀ = σ₀⁻¹), involutory `M = Q = M4,2` (circulant of
per-nibble rotations, not a plain XOR matrix).

**Hardware schedule (perf C3).** The 13 steps run two per cycle: the start cycle does the
whitening plus step 1 straight from the operands; the next five cycles do steps {2,3} …
{10,11}; the seventh does {12,13} and applies the final whitening combinationally while
`valid` is high. 7 cycles per PACIA/PACDA/AUTIA/AUTDA (was 15), constant for every input, no
result caching. Each step is the same pure function (`qstep`) as before, chained twice, so the
output is bit-identical: KAT v1/v2, plus a 5000-random-vector differential run against the
one-step-per-cycle engine (0 mismatches) when the change landed. Per-cycle depth: 38 levels
inside the engine; the AUT result → compare → fault-merge path stays under the core's
critical path (`make synth-top`).

**Verification status:** self-consistency (same inputs → same tag, different inputs/key →
different tag, exercised by `pac_test`) and bit-exact conformance to the paper's published
QARMA64_5/σ₀ test vector (`sim/verilator/kat/qarma64_tb.sv`, run as part of `make test`)
are both green. See `devdocs/STATE.md`'s decision log for the debugging history — the
central-construction and `omega` bugs above were only pinned down by cross-checking
against a third-party reference implementation, not from the paper's prose alone.

The KAT runs **two** vectors (audit A5/F6): v1 is the paper's published Appendix A.1
ciphertext (the external correctness anchor); v2 is a second input set whose expected
ciphertext came from an independent model of the algorithm — validated to reproduce v1's
published result first, then cross-checked against this RTL — so two independent
implementations agree on it. The paper gives only one vector for this exact config
(QARMA64_5-σ₀), so v2 widens data-path coverage beyond v1's single input.

### Security margin & threat model

PAC here is a **32-bit MAC carried in a separate register**, not packed into spare pointer
bits: `PACIA rd,rs1,rs2` puts the tag in `rd`, and `AUTIA rd,rs1,rs2` recomputes and compares
against `rd` (`riscv_cpu.sv`). Consequences worth stating plainly:

- **Advisory, not enforced.** Nothing in hardware forces an `AUT` before a dereference — the
  compiler/runtime must insert it (same as ARM PAC in practice). An attacker who can elide the
  `AUT` is not stopped by PAC; PAC raises the cost of *forging* a pointer, it doesn't mandate
  checking one.
- **Forgery margin.** A forged (pointer, tag) pair passes `AUT` with probability 2⁻³² per guess;
  a failed `AUT` traps (cause 18), so online brute force means repeated crashes, not silent
  retries. There is **no anti-replay**: a valid (pointer, modifier, tag) triple is reusable, so
  the modifier (`rs2`) is the only per-site diversifier — reusing one modifier across call sites
  lets a leaked tag be replayed at another. Choose modifiers that bind the pointer's context.
- **Keys.** M-mode-only; U-mode can sign/authenticate but not read keys. Under GXF PROTECT the
  keys join the guarded-only set (§ GXF), so a post-PROTECT kernel can't read or rewrite them.

### PAC Key CSRs

128-bit keys split across 4 CSRs each. Layout: `k0 = {key1, key0}` (core), `w0 = {key3, key2}` (whitening).
M-mode only. U-mode access traps as illegal instruction. U-mode can still execute PAC/AUT instructions
since the keys are used internally but not readable.

## Kernel Text Read-Only Region (KTRR)

Locks a physical address range so nothing can write to it, not even M-mode.
Once locked, stores to the protected range trap with mcause=24. Loads and fetches still work.

### CSRs

| Address | Name | Description |
|---------|------|-------------|
| `0x7C8` | ktrr_base | Start address of locked region (byte address, inclusive) |
| `0x7C9` | ktrr_limit | End address of locked region (byte address, exclusive) |
| `0x7CA` | ktrr_lock | Bit 0: locked. Write-once, cannot be cleared until reset. |

### Behavior

Before locking, all three CSRs are freely writable and IMEM is read-write.

After locking (`ktrr_lock[0] == 1`):
- Writes to `ktrr_base`, `ktrr_limit`, and `ktrr_lock` are silently ignored.
- Stores to addresses in `[ktrr_base, ktrr_limit)` trap with mcause=24, mtval=faulting address.
- Loads and instruction fetches from the region are unaffected.

All three registers reset to zero (unlocked, no region defined).
If `ktrr_base >= ktrr_limit`, the range is empty and no stores are blocked.

### Fault

| Fault | mcause | mtval |
|-------|--------|-------|
| KTRR store | 24 | Faulting store address |
| Store to IMEM while GXF PROTECT seals code (A1) | 24 | Faulting store address |

KTRR sits after PAC and before PMP data faults in the priority chain. Only fires on stores.
The same tier also carries the GXF code seal: once `gxf_ctrl.PROTECT` is set, **any** store to
IMEM (`addr[31:16]==0x0000`) faults with cause 24, independent of the KTRR range — see § GXF.

## Memory Tagging (MTE)

Apple MTE analog: colors each 16 B DMEM granule with a 4-bit tag in a dedicated tag RAM,
and colors pointers in their top nibble (bits `[27:24]`, stripped before the address reaches
DMEM/PMP/KTRR — see [`data_addr_eff`](#effective-data-address-data_addr_eff)). A load or
store whose pointer tag disagrees with its granule's stored tag is a *mismatch*. This phase
(async) only latches a sticky status bit for software to poll; EMTE (Phase 2) adds a
synchronous trapping path on the same `mte_unit`.

**Only DMEM is tagged.** The tag check and `STG` writes are gated on the effective address
being in DMEM (`addr[31:16]==0x8000`). The tag RAM is indexed by the low 16 address bits, so
without this gate IMEM and MMIO accesses would alias onto DMEM granules and a DMEM poison
could fault an unrelated UART or instruction-fetch-as-data access. Outside DMEM, MTE is inert.

**This is a concept-preserving simplification of real ARM MTE** (which checks tags against
dedicated per-granule shadow memory the same way, but ARM's tag is carried out-of-band by
the MMU/page tables, not stuffed into spare pointer bits). RV32 here has no MMU, and pointer
bits `[27:24]` are genuinely unused slack in the fixed memory map (§ Memory Map), so this
core reuses them top-byte-ignore-style. Treat this as "the idea of MTE", not a literal port.

### CSRs

See the CSR table above (`mte_ctrl`, `mte_seed`, `mte_status`, `mte_fault_addr`).

### Instructions (custom-1, opcode `0x2B`, R-type)

| funct3 | Mnemonic | Operation |
|--------|----------|-----------|
| 000 | `IRG rd, rs1` | `rd = (rs1 & ~tag_mask) \| (rand_nonzero_nibble << 24)`; advances the LFSR |
| 001 | `STG rs1` | `tag_ram[strip(rs1)[15:4]] = rs1[27:24]` (requires `mte_ctrl.STG_EN` **and PMP write permission** to the granule — audit A2) |
| 010 | `LDG rd, rs1` | `rd = (rs1 & ~tag_mask) \| (tag_ram[strip(rs1)[15:4]] << 24)` |

These ops take the pointer from `rs1` only — hardware forces the ALU's `src_b` to 0, so the
effective address is `rs1`, not `rs1+rs2`, and a stray `rs2` can't corrupt it. Tag `0` is the
wildcard/untagged value: `IRG` never generates it, and a tag-0 pointer never mismatches
regardless of the granule's stored tag.

### Behavior

- `mte_ctrl.EN=0` (reset default): `data_addr_eff` is identity and `mte_unit` never checks —
  full backward compatibility with every pre-MTE test.
- Mismatch (full condition, `mte_unit.sv`) =
  `EN & in_DMEM & (load|store) & ( (mem_tag==0xF) | (ptr_tag!=mem_tag & ptr_tag!=0) | (STRICT & ptr_tag==0 & mem_tag!=0) )`,
  checked combinationally (no stall — tag RAM is a plain array, not multi-cycle). The plain
  tag compare is the middle term; the poison (`0xF`) and STRICT terms are the canonical rules
  below.
- **Poison and STRICT apply in *both* modes** (audit A4): they are part of the one `match_fail`
  compare, routed by `SYNC` — async latches the sticky bit on them just as it does on a plain
  mismatch; sync traps. (The EMTE section frames them as "canonical validation" because that's
  their purpose, but the RTL does not gate them on `SYNC` — the behavior is stricter, never
  weaker, and both require explicit opt-in via `STRICT`/an `0xF` STG.)
- On a mismatch (async mode, `mte_ctrl.SYNC=0`): the access still completes normally
  (load returns data, store writes memory) and `mte_status[0]` sticky-latches, recording
  `mte_fault_addr` and `mte_status[1]` (was-store) **only for the first fault** since the
  last clear. Software clears with `csrc mte_status, <all-ones>`.
- `STG` needs `mte_ctrl.STG_EN` — MTE can be enabled read/check-only without letting code
  recolor granules.
- **`STG` requires PMP write permission to the target granule** (audit A2): `riscv_cpu`
  drives PMP's `data_write` with `is_store | stg_wr`, where `stg_wr` is asserted exactly when
  a `STG` would commit a tag write (`STG_EN` set, target in DMEM). A denied `STG` traps
  (store access, cause 7, or overlay cause 26) and the recolor is suppressed. `STG`'s
  authority thus equals a store's: it stays U-legal, and M-mode still ignores R/W/X on
  unlocked PMP entries (lock the entry to bind M-mode). This closes the pre-fix hole where
  any code could recolor a granule it couldn't write, silently defeating tag detection.
- `IRG`'s RNG is a 32-bit maximal-length LFSR seeded from `mte_seed` (reset: 1), so results
  are deterministic and reproducible in simulation, never truly random.

### Fault (async mode)

Async mode (`mte_ctrl.SYNC=0`) raises no trap — sticky CSR only. See EMTE below for the
synchronous path.

### Interaction

`data_addr_eff` feeds PMP and KTRR too, so a mis-tagged pointer is still permission-checked
first — MTE is a check layered *after* PMP/KTRR pass, not a replacement for them. Orthogonal
to PAC (PAC works on signed pointers before dereference; MTE checks the dereference itself).

### EMTE (synchronous / canonical)

`mte_ctrl.SYNC=1` turns the same `mte_unit` compare into a precise, synchronous trap
instead of the async sticky bit: the mismatch is combinational in the faulting cycle, so
`mepc == PC` of the faulting load/store and the instruction's side effect (register
writeback for a load, the DMEM write for a store) never lands — it's gated by the same
`~trap_taken` logic every other fault already uses, so no new suppression path was needed.

**Canonical validation** here means two rules layered on the plain tag compare — poison and
strict. This is a concept-port: it borrows MTE's *intent* of rejecting non-canonical
tag/pointer combinations, not ARM's specific tag-of-tag encoding.

| Rule | Condition | Effect |
|------|-----------|--------|
| Poison | granule's stored tag `== 0xF` | faults on *any* access, even a tag-0 (wildcard) pointer |
| Strict (`mte_ctrl.STRICT=1`) | pointer tag `== 0` and granule tag `!= 0` | an untagged pointer touching a colored granule faults instead of wildcarding through |

`0xF` is reserved for poison the same way `0` is reserved for wildcard: `IRG` never
generates either, only colors `1`–`14`. `STG`ing a granule with `0xF` is how software
"strongly" frees it — every dangling pointer faults regardless of its old color, not just
ones that happen to still carry the exact freed tag.

No new CSRs or instructions — `STG` with an explicit `0xF` operand is the poison op.

### Tag-0 wildcard: guarantee and precondition (audit A3)

Tag `0` is the untagged/wildcard value: a pointer whose tag nibble is `0` **never mismatches**
a colored granule unless STRICT is set or the granule is poisoned. This is inherent to the
top-byte model (ARM MTE has the same "match-all" tag) and is what lets untagged and tagged
code interoperate. But it means the "catches UAF / overflow" guarantee is **conditional**:

- Detection holds only when the program **never dereferences a tag-0 pointer into tagged
  memory** — an attacker (or a bug) that forces a pointer's tag bits to `0` wildcards straight
  through in the default config. `IRG` never *hands out* tag 0, but arithmetic that clears
  bits `[27:24]`, or a raw (un-`IRG`'d) pointer, produces one.
- **For a security boundary, set `mte_ctrl.STRICT`** (and free with poison `0xF`, not a random
  recolor): STRICT makes a tag-0 pointer to a colored granule fault, and poison makes *every*
  stale pointer fault regardless of its tag. Under STRICT+poison the tag-0 escape is closed.
- The recommended EMTE-as-mitigation posture is therefore `EN | SYNC | STRICT`, plus poisoning
  on free. `programs/mte_tag0_evade/` demonstrates the escape (non-STRICT: a tag-0 dangling
  read wildcards through) and its closure (STRICT / poison: cause 25).

### Fault (sync mode)

| Fault | mcause | mtval |
|-------|--------|-------|
| EMTE tag mismatch / poison / strict | 25 | `data_addr_eff` (stripped faulting address) |

Priority: below PMP/KTRR, above nothing else — it's the last check in the chain (a
permission-denied access never reaches the tag check; see the priority table above).

## Linker Layout

```
IMEM  0x00000000  .text.start (_start first), .text*
DMEM  0x80000000  .rodata*, .data*, .bss*
Stack 0x80010000  grows downward
```
