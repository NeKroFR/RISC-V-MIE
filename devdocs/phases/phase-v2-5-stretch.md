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

## Design panel (2026-12-12)

Three independent reviewers, two rounds, converged on every open item (STATE.md has the log):

- **Fixes first.** A fetch-faulted instruction no longer stalls (0e90490); MTE strips only an
  upper-half base, so the CLINT is reachable with MTE on (c24066b, SVA change user-approved);
  the C depth was measured and closed at 53 (devdocs/perf/REPORT.md, item 4).
- **Build:** 5.2 Sdtrig (triggers only), then 5.3 Zfinx (single-precision FP in the integer
  registers; its own spec first).
- **Declined:**
  - **D / Zdinx.** Register pairs and a 64-bit datapath, for no stated need.
  - **Sdext, a debug module, a JTAG DTM.** Debug mode sits above M and by design reaches around
    PMP, KTRR, the locks and GXF; without an authentication design it is a back door, and Top
    has no JTAG pins.
  - **S-mode + Sv32.** A TLB's hit/miss latency breaks "latency depends only on the opcode";
    the no-cache-across-privilege/G rule would flush it on every trap; a TLB-less walk costs
    every fetch and access 2+ reads (the fetch has no second port); SPRR/APRR would need
    redefining over PTEs; and with 64 KiB memories paging has no use. Revisit only for a
    Linux-class target with a relaxed constant-time rule for translations.

## 5.2 Sdtrig: address triggers (`ENABLE_SDTRIG`): done

Debug spec 1.0, the trigger module only (no debug mode): two `mcontrol6` triggers whose only
action is a breakpoint exception, for M-mode software (a monitor, a debugger stub, the kernel
watching U).

- **CSRs** (M-level, so U-mode access is illegal by the existing rule):
  - `tselect` (0x7A0): WARL 0..1 (bit 0 kept), reset 0.
  - `tdata1` (0x7A1), per trigger, `mcontrol6`: `type` = 6 (read-only), `match` [10:7] WARL
    to 0 (equal) or 1 (NAPOT; anything else stores 0), `m` [6], `u` [3], `execute` [2],
    `store` [1], `load` [0]. Read-only 0: `dmode`, `uncertain`, `hit1`, `vs`, `vu`, `hit0`,
    `select` (address only), `size` (any), `action` (0: breakpoint), `chain`, `uncertainen`,
    `s` (no S-mode). Reset: `0x6000_0000` (type 6, nothing enabled).
  - `tdata2` (0x7A2), per trigger: the compare address. NAPOT as the spec: the trailing ones
    and the zero above them give the range, `maskmax6` = 31 (bit 31 is always compared;
    writing all ones to bits 30:0 while `match` = NAPOT stores bit 30 as 0).
  - `tdata3` (0x7A3): no `textra32`, reads 0, writes ignored.
  - `tinfo` (0x7A4): `0x0100_0040`, version 1 (Sdtrig 1.0), type 6 only.
  - `tcontrol` (0x7A5): `mte` [3], `mpte` [7], reset 0. A trap the kernel sees (to `mtvec`,
    interrupts included) sets `mpte` = `mte`, `mte` = 0; `mret` sets `mte` = `mpte`. With
    `mte` = 0 no trigger fires in M-mode, so a handler doesn't re-trigger itself. A guarded
    exception (to `gxf_tvec`) and `gret` leave it alone: otherwise the kernel could read that
    guarded code took a trap.
- **Match.** A trigger fires in the current mode when its `m` (and `tcontrol.mte`) or `u` bit
  says so:
  - `execute`: the instruction's address (`pc`; with C, the address of its first half).
  - `load` / `store`: the access address after the MTE strip (`data_addr_eff`, what PMP
    checks), on loads and LR (load), stores and SC (store), AMOs (both). Not on `LDG`/`STG`
    (tag memory) or the fetch.
  - `equal` compares all 32 bits; NAPOT compares the bits above the range.
- **Action.** A breakpoint exception, cause 3, before the instruction has any effect (no
  register write, no store, no unit started; the trap clears the reservation, like every
  trap). `mepc` = the instruction, `mtval` = the matched address (`pc` for execute, the access address for a
  load/store).
- **Priority** (privileged spec): the execute breakpoint above every other exception (a new
  top tier, above the fetch fault); a load/store breakpoint after the decode and PAC tiers,
  before the misaligned and access faults. The existing tiers keep their order. The B2 ladder
  SVAs gain the two tiers (each tier still yields its cause when it is the highest asserted);
  with triggers off every new term is constant 0.
- **GXF.** No trigger fires while G = 1: a kernel-set trigger would otherwise see guarded
  PCs and accesses (as the counters and interrupts already stop).
- **Constant time.** A fired trigger is a one-cycle trap like any other; the execute
  breakpoint, like a fetch fault, neither stalls nor starts a unit.
- **Off.** 0x7A0-0x7A5 are unknown CSRs (illegal), nothing fires; the off build is proven
  equivalent to the previous commit (no new pins).
- **Config.** `sdtrig` requires token; on in full/max, off in mcu/minimal/rv32im; sweep
  `no-sdtrig`.

**Tests.** `sdtrig_test`: CSR reset values, WARL (tselect, tdata1 fields, match, NAPOT
tdata2), tinfo, tdata3; execute, load and store triggers in U-mode (cause 3, mepc, mtval, the
instruction had no effect, then runs once the trigger is cleared); NAPOT range in and out;
load-only doesn't fire on a store and vice versa; M-mode triggers gated by `tcontrol.mte`, the
`mte`/`mpte` dance across a trap and `mret`; priority over a fetch fault, a misaligned access
and a PMP fault; U-mode access to the trigger CSRs is illegal. `config_test`: the six CSRs
both ways. SVAs: nothing fires while G = 1; a fired trigger traps with cause 3; tcontrol is
untouched by a guarded exception.

**As built.** As specified. Off build vs e11713f EQUIVALENT (3428/3428). sdtrig_test 84
checks, including LR/SC/AMO triggers, a tagged pointer with MTE on, and a NAPOT range of half the
address space (bit 31 is always compared); 25 RTL mutants, all caught. The load/store breakpoint
merges in the late cause path (with KTRR), not the early tier: the first version put it in the
early tier and cost a level (54). Depth is unchanged on full (53/52) and max (55/54). Cells full
115,990 (+1.38% on the baseline), max 132,859 (+1.24%): over synth-check's 1% limit, so it fails
on cells until the baseline is regenerated, which needs the user's approval.

## 5.3 Zfinx: single-precision FP in the integer registers (`ENABLE_ZFINX`): done

Ratified Zfinx (v1.0), single precision only. The FP operations read and write the x
registers: no FP register file, no `flw`/`fsw`/`fmv`, no `mstatus.FS` (reads 0), `misa.F`
stays 0 (Zfinx doesn't set it). GCC builds it as `-march=..._zfinx` (GCC 13 here).

- **Instructions.** OP-FP with fmt = S: `fadd`, `fsub`, `fmul`, `fdiv`, `fsqrt`, `fsgnj`,
  `fsgnjn`, `fsgnjx`, `fmin`, `fmax`, `fcvt.w.s`, `fcvt.wu.s`, `fcvt.s.w`, `fcvt.s.wu`,
  `feq`, `flt`, `fle`, `fclass`; and `fmadd`, `fmsub`, `fnmsub`, `fnmadd` (R4: rs3 is
  `insn[31:27]`, read through the register file's third port, which AUT uses for rd). Any
  other fmt, a reserved rm (5, 6), or rm = 7 (dynamic) while `frm` holds 5..7 is illegal (2).
  `x0` as a destination discards the result, as everywhere.
- **IEEE 754-2008 / RISC-V semantics.** Subnormals in hardware (inputs and results, no
  flush). Five rounding modes (RNE, RTZ, RDN, RUP, RMM), static or from `frm`. Flags NV,
  DZ, OF, UF, NX; tininess after rounding; UF only when also inexact. Every NaN result is the
  canonical NaN `0x7FC0_0000`; a signaling NaN input raises NV where the spec says so.
  `fmin`/`fmax` are 754-2019 minimumNumber/maximumNumber (-0 < +0, one NaN returns the
  other operand). `fcvt.w[u].s` saturate (NaN and +inf to the max) and raise NV when out of
  range. FMA is fused (one rounding).
- **CSRs.** `fflags` (0x001), `frm` (0x002), `fcsr` (0x003): user CSRs, U-mode may access
  them (an exception to the "address [9:8] = 00 traps from U" rule, like the counters).
  Reset 0.
- **GXF: banked `fcsr`.** Guarded code gets its own `fcsr`, cleared by `genter` (RNE, no
  flags); the kernel's is held aside and comes back at `gexit`. Otherwise the sticky
  `fflags` would tell the kernel facts about guarded computation (an inexact or underflow
  says something about secret operands), and a kernel-set `frm` would steer guarded results.
  Guarded exceptions stay in the guarded bank.
- **Microarchitecture.** A multi-cycle unit behind `stall`, like PAC and RV32M: the start
  cycle latches the operands (and rs3), the result returns on the valid cycle, latency fixed
  per opcode class, never operand-dependent (no early-out on zero, infinity, NaN or
  subnormal). One fused multiply-add datapath serves `fadd`/`fsub`/`fmul`/`fmadd` and
  friends (b = 1.0 for add, c = -0 for multiply); a radix-4 recurrence, two digits per cycle,
  serves `fdiv`/`fsqrt`; the rest (sign injection, min/max, compares, class, conversions) is a short
  path. Each stage's depth stays under the core's critical path; the short path
  runs on the result cycle, from the latched operands. A fetch-faulted instruction or an execute breakpoint starts
  nothing (as for the other units). No result cache.
- **Off.** OP-FP / FMADD opcodes and 0x001-0x003 illegal; the off build proven equivalent to
  the previous commit.
- **Config.** `zfinx` requires token, `march` gains `_zfinx`; on in full/max, off in
  mcu/minimal/rv32im; sweep `no-zfinx`. The cell growth in full/max moves `synth_baseline.txt`,
  which needs the user's approval.

**Tests.** `sim/verilator/fpu/`: the unit against the host's IEEE single precision
(`fesetround`, `fetestexcept`, `fmaf`; NaN results canonicalised, min/max and the saturating
conversions modelled in C), millions of random and edge vectors (zeros, subnormals,
min/max normal, infinities, quiet and signaling NaNs, halfway cases) in every rounding mode,
results and flags bit-exact, and the latency per opcode constant (wired into `make test`).
`zfinx_test`: compiled C float code (arithmetic, conversions, compares) against expected bit
patterns, `frm`/`fflags`/`fcsr` behaviour, dynamic rounding, illegal rm, U-mode access, the
GXF bank (guarded flags invisible to the kernel, kernel `frm` not seen by guarded code).
`config_test`: the CSRs and an OP-FP instruction both ways.

**As built.** As specified. Latency in cycles: short operations 2, float to integer 2, integer to
float 3, add/multiply/fused 5, divide and square root 9 (first version: 2, 4, 5, 7, 19; see the
perf pass in `devdocs/perf/REPORT.md`). Off build vs the Sdtrig commit EQUIVALENT
(3633/3633). `fpu_ref`: 89,100,224 operations against the host, 0 errors (make test runs fewer);
30 FPU mutants and 19 decode/CSR mutants, all caught. zfinx_test 89 checks, including a timer
interrupt landing on a divide. Depth unchanged (full 53/52, max 55/54): the first version was 4 levels
deeper on ks-fast, because the FP opcodes were arms of the main decode case and the short operations
ran in the start cycle, after the register read. Cells full 134,212, max 150,649; the FPU alone is
about 17,600.

## Later

Nothing further is planned for phase 5 (see the declined list above).
