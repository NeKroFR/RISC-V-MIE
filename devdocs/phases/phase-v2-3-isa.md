# v2 phase 3: A, B, C

Status: **spec.** Order of the steps below; each is its own commit (or short series) with
tests and docs, and keeps `make test`, `make config-sweep` and `make test-configs` green. Each
extension gets an `ENABLE_*` parameter (default 1 in `full`/`max`), an off path checked by
`config_test` (its opcodes decode illegal), a `requires` token, and its `-march` letter from
`config.py`. The off build is proven equal to the commit before (`make equiv`).

## 3.1 A: `Zalrsc` + `Zaamo` (`ENABLE_A`): done

RV32 word forms only: opcode `0x2F`, funct3 `010`. Any other funct3, LR with `rs2 != 0`, and
unused funct5 values are illegal (2). `aq`/`rl` are ignored: one hart, in order, no caches.

**Timing: one cycle.** Data memory reads are combinational and writes land at the clock edge,
so an AMO is a load and a store in the same cycle: `rd <- mem[rs1]`,
`mem[rs1] <- op(mem[rs1], rs2)`. No stall, no new state but the reservation. The new path is
`mem_rdata -> op -> mem_wdata`; `mem_rdata` is a core input, so in `synth-top` it starts at
level 0 and stays well under the register-file path (measure it).

**Faults.** An AMO is checked as a load *and* a store at `rs1`, reported as a store:

| Check | LR.W | SC.W, AMO*.W |
|---|---|---|
| `rs1[1:0] != 0` | 4 | 6 |
| PMP R (LR) / R and W (AMO, SC: W) denied | 5 | 7 |
| raw PMP allows, SPRR/APRR denies | 26 | 26 |
| KTRR range, IMEM after PROTECT | (load: none) | 24 |
| MTE tag mismatch (sync) | 25 | 25 |

pmp_unit has only ever seen one of `data_read`/`data_write` at a time: with both, its
`perm_overlay` (and the SVA that a raw load denial is never an overlay one) mixes the two
directions. As built: an AMO drives `data_write` alone plus a new `data_rmw` input, and each
entry's store denial counts a missing R too (raw and with the overlays), so 7 vs 26 comes out
of the existing store path and the one-direction rule holds. Same tiers and priority as plain loads
and stores; `mtval` = `rs1`. `MPRV` applies (data
privilege). An SC is checked like a store whether or not it would succeed, so a fault never
depends on the reservation.

**Reservation.** `resv_valid` + `resv_addr[31:2]`. LR sets it when it commits. SC succeeds
(`rd = 0`, the store happens) iff `resv_valid` and the word matches; otherwise `rd = 1`, no
store. Every SC clears it, success or not. It is also cleared by every trap and interrupt,
`mret`, `genter`, `gexit` and `gret`: a reservation never survives a privilege or G-mode change
(an LR in U-mode can't pair with an SC in M or in guarded code, and the reverse). Reset 0.

**Tests.** `amo_test`: every op incl. signed/unsigned min/max edges, `rd` = old value, SC
success/failure paths and `rd`, reservation cleared by SC, trap, `mret`, `genter`/`gexit`;
faults by tier (misaligned, PMP R-only region: AMO faults 7 and leaves memory unchanged, LR is
fine; APRR 26; KTRR 24; MTE 25); AMO to UART/CLINT MMIO. `config_test`: the opcodes trap
without A. riscv-tests `rv32ua` if the suite has them.

## 3.2 B: `Zba`, `Zbb`, `Zbs` (`ENABLE_ZBA`, `ENABLE_ZBB`, `ENABLE_ZBS`): done

Three parameters (an IP integrator may want `Zba` alone). All single-cycle ALU ops:

- Zba: `sh1add`, `sh2add`, `sh3add`.
- Zbb: `andn`, `orn`, `xnor`, `clz`, `ctz`, `cpop`, `max`, `maxu`, `min`, `minu`, `sext.b`,
  `sext.h`, `zext.h`, `rol`, `ror`, `rori`, `orc.b`, `rev8`.
- Zbs: `bclr`, `bclri`, `bext`, `bexti`, `binv`, `binvi`, `bset`, `bseti`.

Risk: `clz`/`ctz`/`cpop` on the ALU -> register-file path. Measure after each; if the whole
core goes past 40 ks-fast, take them off the result mux's late side the way the counters were
(perf note in STATE).

**Tests.** `bitmanip_test` against a C model per op (like `muldiv vs C model`), edge values
(0, all ones, sign bits, shift amounts 0/31); `config_test` per sub-extension.

## 3.3 C: `Zca` (`ENABLE_C`): done

The largest change; it touches fetch, PC alignment and a GXF CSR format.

- **Fetch.** IALIGN becomes 16. A 32-bit instruction at `pc[1] = 1` spans two IMEM words, so
  `Top` provides the next word too (new core input, added first in its own commit as for the
  IRQ pins). PMP checks X on both halves (both words when the instruction straddles); a fault
  on either is cause 1, `mtval` = the address of the faulting half.
- **Decode.** A decompressor expands the 16-bit form to its 32-bit equivalent in front of the
  controller; `0x0000` and reserved encodings are illegal (2). `pc_plus4` becomes
  `pc + (c ? 2 : 4)` (link address, `mepc` skip in handlers is software's business).
- **Alignment.** Branch/jump targets need only 2-byte alignment: cause 0 can no longer happen
  with C. `mepc` keeps bit 1 (WARL `mepc[0] = 0`); without C, `mepc[1:0]` stays 0 as now.
- **GXF.** `gxf_ret` holds `{PC[31:2], priv}`; with C the genter site may be 2-aligned. With C,
  it becomes `{PC[31:1], priv[0]}` (priv is M or U, one bit is enough); without C the format
  is unchanged. `gxf_epc` keeps bit 1. Check every GXF test with compressed code around genter.
- `misa.C`.

**Tests.** `compressed_test` (every Zca form against its 32-bit twin, straddling instructions at
word boundaries, PMP boundary between the halves, misaligned targets that are now legal); the
whole suite rebuilt with `-march=..._zca` on the C profiles; riscv-tests `rv32uc`.

**As built.** Everything above, with these choices and findings:

- `instr_next` went in first, unused (db62011); the C-off build is proven equal to it.
- The decompressor flags every illegal form on a separate `illegal` output, which joins the
  controller tier (cause 2). A first version zeroed the expansion instead; the wide
  zero-detects in front of every output bit cost a logic level. It is checked exhaustively against objdump (`sim/verilator/rvc`, `rvc_ref`), not by hand-written
  twins only: 49152 encodings, 28823 legal. objdump prints `c.addi16sp` with nzimm 0 as a legal
  `addi sp, sp, 0`; the spec reserves it, the check says so explicitly.
- `pmp_unit` got a `FETCH_HI` match on `pc_hi` that reuses the per-entry X denials; only a
  straddling instruction uses it. pmp_ref drives it at every tree size.
- WARL bit 0 (with C) on `mepc`, `gxf_epc`, `gxf_vec`, `gxf_tvec`. Without C those four keep
  any written value, as they did before this phase (not `mepc[1:0] = 0` as the spec above
  assumed): left alone so the C-off build stays provably unchanged.
- The whole suite runs compressed on C builds. That needed the trap handlers in `start.s` to
  skip by length (`.if RVC`, assembled only with C, so C-off builds assemble the same code),
  `.option norvc` around `irq_test`'s vector table, and `NO_RVC` for `fencei_test` (it checks
  its own code words as 32-bit encodings). No `main.c` changed except `config_test`'s new
  [C] section and `misa` bit.
- No upstream `rv32uc` tests: not vendored and the network isn't available.
