# Phase v2.5: stretch goals

Roadmap: [ROADMAP.md](../ROADMAP.md), row 5. Four independent items, each optional. Zkr is
small and security-relevant (it seeds PAC keys and `mte_seed`), so it goes first. Debug,
F/D and S+Sv32 are each a large design of their own and get their own spec before any code.

## 5.1 Zkr: the `seed` CSR (`ENABLE_ZKR`): done

Ratified scalar-crypto Zkr (v1.0.1), on an entropy source outside the core:

- **Pins.** `es_opst[1:0]` (00 BIST, 01 WAIT, 10 ES16, 11 DEAD), `es_entropy[15:0]` (valid in
  ES16), `es_take` out (pulses when an instruction consumed the 16 bits). The SoC owns the
  source; the core only reads it. Pins land first, unused, so the off build can be proven.
- **`seed` (0x015).** Reads `{OPST, 14'b0, entropy}`; the entropy field is 0 unless OPST =
  ES16. Writes are ignored. It must be accessed with a read-write instruction: `csrrw`/`csrrwi`,
  or `csrrs`/`csrrc(i)` with a nonzero rs1/uimm; a read-only access (`csrr`) is illegal (2).
  `es_take` follows the CSR write enables (retires, no exception, not stalled) and only in ES16,
  so a trapped or interrupted access consumes nothing.
- **`mseccfg` (0x747), `mseccfgh` (0x757).** Only `USEED` (bit 8) is implemented: U-mode may
  access `seed` when set (otherwise illegal). Every other field reads 0 (no Smepmp, no S-mode),
  `mseccfgh` reads 0. Reset 0: U-mode has no access. Not GXF-guarded (enabling user
  entropy reveals nothing guarded code holds: every read returns fresh bits).
- **Off.** 0x015, 0x747 and 0x757 are unknown CSRs (illegal), `es_take` is 0.
- **Top.** `entropy_src.sv`, a simulation model only, deterministic: BIST for a while after
  reset, then ES16, then WAIT for a few cycles after each take; the bits come from an LFSR
  stepped every clock. Not a TRNG: an integrator connects a real noise source with its health
  tests (which is what drives BIST and DEAD).
- **Constant time.** A `seed` access is one cycle in every state; software polls on WAIT.
- **Config.** `zkr` requires token; on in full/max, off in mcu/minimal/rv32im; sweep `no-zkr`.

**Tests.** `zkr_test`: BIST then ES16, WAIT right after a take, reserved bits 0, entropy 0
outside ES16, values change, `csrr`/`csrrsi 0` illegal, `csrrs` with rs1 != 0 legal, writes
ignored, U-mode illegal until USEED then legal, `mseccfg` WARL, U-mode `mseccfg` illegal, a
trapped access consumes nothing (SVA). `config_test`: the three CSRs both ways. Equiv: the off
build vs the pins commit.

**As built.** As specified. The model's WAIT is 128 cycles (a test poll loop is ~20 cycles a
read, so a shorter WAIT is gone before it can be observed). Pins 721e053; off build vs it
EQUIVALENT (3433/3433). zkr_test 22 checks; 6 RTL mutants caught (read-only access allowed, no
USEED gate, entropy outside ES16, mseccfg WARL: by the test; take on a trapped access, take
outside ES16: by the new SVA). Cells full +128, max +121; depth unchanged; off profiles
unchanged. `depth.py` now skips an endpoint whose bits are all constants (`es_take` in an
off build), which crashed synth-check.

## Later (own specs first)

- **Debug (`Sdext`/`Sdtrig`).** Triggers (`tselect`/`tdata1-2`, address match) first; the
  debug module and a JTAG DTM are a much larger step.
- **F/D.** A register file, `mstatus.FS`, and a multi-cycle FPU behind the existing stall.
- **S + Sv32.** S-mode, delegation, `satp`, a page walker and TLB; MTE on virtual addresses.
