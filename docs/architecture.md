# Architecture

An RV32IM core (Zicsr, M/U privilege) with eight hardware security features modelled on
Apple's Memory Integrity Enforcement. It runs one instruction per cycle. PAC and
multiply/divide are the exceptions: they stall the core for a fixed number of cycles.
Instruction and data memory are separate. It runs in Verilator, with the UART on your terminal.

![Overview](./img/overview.svg)

Every security check runs between execute and commit, in the same cycle. If one fails,
nothing commits and the core traps.

**Contents:** [ISA](#isa) · [Datapath](#datapath) · [Memory map](#memory-map) ·
[Privilege and traps](#privilege-and-traps) · [CSRs](#csrs) · [PMP](#pmp) ·
[SPRR and APRR](#sprr-and-aprr) · [KTRR](#ktrr) · [MTE and EMTE](#mte-and-emte) ·
[PAC](#pac) · [GXF](#gxf) · [Multi-cycle units](#multi-cycle-units) ·
[Critical path](#critical-path) · [Source files](#source-files) · [Testing](#testing)

## ISA

| Extension | Instructions |
|-----------|-------------|
| RV32I | ADD, SUB, AND, OR, XOR, SLL, SRL, SRA, SLT, SLTU + immediate forms, LB/H/W/BU/HU, SB/H/W, BEQ/NE/LT/GE/LTU/GEU, JAL, JALR, LUI, AUIPC, ECALL, EBREAK, FENCE (no-op), MRET |
| RV32M | MUL, MULH, MULHSU, MULHU (2 cycles), DIV, DIVU, REM, REMU (9 cycles) |
| RV32A | LR.W, SC.W, AMOSWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU.W (one cycle; see [Atomics](#atomics)) |
| Zca (C) | every RV32 Zca form, expanded to its 32-bit twin in front of decode (see [Compressed instructions](#compressed-instructions)) |
| Zba | SH1ADD, SH2ADD, SH3ADD |
| Zbb | ANDN, ORN, XNOR, CLZ, CTZ, CPOP, MIN, MAX, MINU, MAXU, SEXT.B, SEXT.H, ZEXT.H, ROL, ROR, RORI, ORC.B, REV8 |
| Zbs | BSET, BCLR, BINV, BEXT and the immediate forms BSETI, BCLRI, BINVI, BEXTI |
| Zicsr | CSRRW, CSRRS, CSRRC, CSRRWI, CSRRSI, CSRRCI |
| Zkr | the `seed` CSR: 16 bits from the SoC's entropy source (see [Entropy source](#entropy-source-zkr)) |
| Sdtrig | two address triggers (execute / load / store, equal or NAPOT) raising a breakpoint (see [Triggers](#triggers-sdtrig)) |
| Zfinx | single-precision FADD.S ... FMADD.S, FDIV.S, FSQRT.S, conversions, compares on the integer registers (see [Floating point](#floating-point-zfinx)) |
| Zifencei | FENCE.I (a no-op: no cache, and a store to IMEM is visible to the next fetch) |
| Zicntr | RDCYCLE, RDTIME, RDINSTRET (+ high halves) |
| Machine mode | MRET; WFI (waits for an interrupt; a no-op without `ENABLE_IRQ`) |
| custom-0 (PAC) | PACIA, PACDA, AUTIA, AUTDA |
| custom-1 (MTE) | IRG, STG, LDG |
| custom-2 (GXF) | genter, gexit, gret |

## Configuration

The optional features are parameters on `Top` (passed to `riscv_cpu`): `ENABLE_M`,
`ENABLE_PAC`, `ENABLE_KTRR`, `PMP_ENTRIES` (0 to 16, default 4), `ENABLE_MTE`, `ENABLE_EMTE`,
`ENABLE_APRR`, `ENABLE_SPRR`, `ENABLE_GXF`, `ENABLE_ZIFENCEI`, `ENABLE_ZICNTR`,
`ENABLE_IRQ`, `ENABLE_A`, `ENABLE_ZBA`, `ENABLE_ZBB`, `ENABLE_ZBS`, `ENABLE_C`, `ENABLE_ZKR`, `ENABLE_SDTRIG`, `ENABLE_ZFINX`. All default to on. Profiles are in `configs/`.

![Configuration](./img/config.svg)

A feature built without:

- decodes its opcodes as illegal instructions (cause 2), in every mode;
- has no CSRs: they trap as unknown instead of reading 0, so software can't think it's there;
- has its state tied to the reset value, so synthesis removes the logic;
- never raises its fault. The priority of the other faults doesn't change.

Details per feature: PMP entries past `PMP_ENTRIES` read as OFF (their `pmpcfg` bytes read 0
and ignore writes); a `pmpcfgN`, `pmpaddrN` or `aprrN` CSR with no entry behind it traps as
unknown. With no entries, U-mode is unrestricted. Without EMTE, `mte_ctrl` SYNC and
STRICT read 0 and tag 0xF is an ordinary tag. Without GXF, the IMEM seal (stores to code after
PROTECT, cause 24) goes too, since it belongs to GXF. `misa` (read-only) shows RV32, I, U, M,
A and C when built in, B when Zba, Zbb and Zbs all are, and X when any MIE feature is (each adds custom opcodes or CSRs). A broken combination (EMTE without MTE,
APRR/SPRR without PMP entries) stops elaboration with an error.

## Datapath

![Datapath](./img/architecture.svg)

The full datapath. Open the image to zoom in.

The next PC is picked in this order:

```
if   fault (exc_valid)   -> mtvec, or gxf_tvec for a guarded exception
elif mret/genter/gexit/gret -> mepc / gxf_vec / gxf_ret / gxf_epc
elif branch or jump      -> pc + imm  (rs1 + imm for jalr)
else                     -> pc + 4  (pc + 2 after a 16-bit instruction)
```

The fault signal is the last select because it is the last thing to settle in the cycle.

Load/store addresses come from their own adder (the AGU, `rs1 + imm`), not the ALU. Branches
compare on their own comparator. Both exist only to shorten the critical path.

`result_src` picks what gets written back:

| result_src | Source | result_src | Source |
|---|---|---|---|
| 0000 | ALU | 0101 | CSR read |
| 0001 | load | 0110 | PAC result |
| 0010 | PC + 4 (JAL/JALR link; PC + 2 for c.jal/c.jalr) | 0111 | IRG |
| 0011 | PC + imm (AUIPC) | 1000 | LDG |
| 0100 | immediate (LUI) | 1001 | RV32M |

## Memory map

![Memory map](./img/memory-map.svg)

| Address | Size | What |
|---------|------|------|
| `0x0000_0000` | 64 KiB | IMEM. Writable until KTRR or GXF PROTECT locks it |
| `0x0200_0000` | 4 B | CLINT `msip`: bit 0 raises the software interrupt (`ENABLE_IRQ`) |
| `0x0200_4000` | 8 B | CLINT `mtimecmp` (reset all ones): the timer interrupt is pending while `mtime >= mtimecmp` |
| `0x0200_BFF8` | 8 B | CLINT `mtime`: counts every clock, writable; the `time` CSR reads it |
| `0x1000_0000` | 4 B | EXIT. A store ends the simulation, the value is the exit code |
| `0x4000_0000` | 4 B | UART data. Store sends a byte, load reads the received byte |
| `0x4000_0004` | 4 B | UART status. Bit 0: byte received. Bit 5: TX ready (always 1) |
| `0x8000_0000` | 64 KiB | DMEM |

The MTE tag RAM is not in this map. It is a separate array inside `mte_unit.sv`.

**UART.** To receive, poll status bit 0, then load the data register. Only a load that commits
consumes the byte. A load the core refuses (PMP, KTRR, MTE, misaligned...) leaves it pending,
so a denied U-mode read can't steal input from M-mode. Input comes from stdin, non-blocking. With `ENABLE_IRQ`, a waiting byte is
the machine external interrupt (MEIP); reading it clears the interrupt.

**CLINT.** `src/rtl/clint.sv`, a SoC block outside the core (SiFive layout, one hart). It
drives the core's `irq_msip`/`irq_mtip` pins and its `mtime` input; `mtip` is registered, so
it rises one clock after `mtime` reaches `mtimecmp`. Like any MMIO, U-mode reaches it only
through PMP. Built without `ENABLE_IRQ` there is no CLINT and the region reads 0.

**Linker layout.** Code starts at `0x0000_0000` with `_start`. In DMEM, the first 1 KiB is
reserved for fixed-address test words (the trap mailbox at `0x100`-`0x10F`). Then `.rodata`,
`.data`, and `.bss`/`.sbss`, which `start.s` zeroes. The stack starts at `0x8001_0000` and
grows down.

## Privilege and traps

| | M-mode | U-mode |
|---|---|---|
| CSR access | yes | only the counters, with their `mcounteren` bit; else illegal (2) |
| MRET | yes | illegal instruction (2) |
| WFI | waits for an interrupt | illegal instruction (2) with `ENABLE_IRQ` (no-op without) |
| ECALL cause | 11 | 8 |
| Memory | everything, unless a PMP entry is locked | checked by PMP |

The core starts in M-mode. On top of M-mode there is a guarded flag, `G` (see [GXF](#gxf)).
It is not a third privilege level. Guarded code is plain M-mode code that may also touch the
guarded CSRs.

Where a trap goes depends on `G` and `GT` (in a guarded handler):

![Trap routing](./img/trap-routing.svg)

A normal trap does:

```
mepc   <- PC
mcause <- cause
mtval  <- faulting address (PMP, KTRR, SPRR/APRR, EMTE), pointer (PAC), else 0
mstatus: MPP <- priv, MPIE <- MIE, MIE <- 0
priv   <- M,  PC <- mtvec
```

MRET does:

```
priv <- MPP,  G <- 0
mstatus: MIE <- MPIE, MPIE <- 1, MPP <- U, MPRV <- 0 unless it returns to M
PC   <- mepc
```

**MPRV** (`mstatus` bit 17). With MPRV = 1, M-mode loads and stores are checked by PMP (and
SPRR/APRR, which work inside it) as if at the privilege in MPP; instruction fetches always use
the current mode. Ignored while `G` = 1: the kernel sets `mstatus`, and it must not be able to
change what memory guarded code may touch. `mprv_test` checks all of this.

**Interrupts** (`ENABLE_IRQ`). The software (MSI, code 3), timer (MTI, 7) and external (MEI,
11) interrupts come in on pins, show in `mip` and are enabled per source in `mie`. One is taken
when it is pending and enabled in `mie`, and enabled globally: `mstatus.MIE` in M-mode, always
in U-mode. Priority MEI > MSI > MTI. It is taken instead of the next instruction, like a trap:
`mepc` is that instruction (it runs after `mret`), `mcause` = `0x8000_0000 | code`, `mtval` = 0,
then `mstatus`, `priv` and the PC move as above. Three rules keep it safe and simple:

- **Never while `G` = 1.** Guarded code runs with interrupts off; a pending interrupt is taken
  at the first instruction after `gexit`, with `mepc` = its return address. So an interrupt
  never shows the kernel a guarded PC or guarded state, and the guarded trap path is
  unchanged. A guarded routine that never exits starves interrupts (guarded code is the TCB).
- **Never during a stall.** A PAC or mul/div finishes its cycles, is then preempted and runs
  again after `mret`. Interrupt latency is at most the longest stall (9 cycles, DIV), and a
  stream of DIVs can't starve an interrupt. Instruction latency still depends only on the opcode.
- **Never on WFI itself.** WFI waits (stalls) until some interrupt is pending and enabled in
  `mie`, even with `mstatus.MIE` = 0, then completes; the interrupt, if enabled, is taken at
  the next instruction, so `mepc` = WFI + 4.

`irq_test` checks each of these, plus priority, preemption of a stalled DIV, and U-mode.

MRET never sets `G`. Only `genter` does. Nothing traps while PAC or mul/div is stalling the
core (an AUT failure fires on the cycle the result is ready, interrupts wait for the stall to
end); trap entry is also held during a stall, as defence in depth (`stall |-> !exc_valid` is
an SVA).

An instruction whose fetch faults never stalls and starts no unit, whatever its bits decode
as: it traps in one cycle like any other fetch fault. Otherwise the trap's latency would tell
U-mode (or the kernel, about guarded code) whether a word it may not fetch is a PAC, MUL, DIV
or something else, an M-mode word that decodes as WFI would hang the core with no interrupt
enabled, and the unit's run would be left for the next PAC or MUL to pick up.
`ifetch_stall_test` checks equal latency for NOP/MUL/DIV/PAC/WFI words and the next ops'
results.

### Trap causes

| Code | Cause |
|------|-------|
| 0 | instruction address misaligned (jump or branch to a non-4-byte target; never with C) |
| 1 | instruction access fault (PMP, or fetch outside IMEM) |
| 2 | illegal instruction (also GXF misuse) |
| 3 | breakpoint (EBREAK, or a trigger: [Sdtrig](#triggers-sdtrig)) |
| 4 | load address misaligned |
| 5 | load access fault (PMP) |
| 6 | store address misaligned |
| 7 | store access fault (PMP) |
| 8 | ECALL from U-mode |
| 11 | ECALL from M-mode |
| 18 | PAC authentication failure |
| 24 | store to a KTRR-locked range, or to IMEM after GXF PROTECT |
| 25 | EMTE tag fault (sync mode only) |
| 26 | load/store denied by SPRR or APRR (raw PMP would have allowed it) |
| 27 | GXF double fault: a fault inside a guarded handler. Terminal |

### Fault priority

One instruction can hit several faults at once. The highest one is reported:

![Fault priority](./img/fault-priority.svg)

The two breakpoint tiers exist with `ENABLE_SDTRIG`: an execute trigger is above everything (as
the privileged spec orders it), a load/store trigger after PAC. Without triggers they never fire.

Cause 0 is a real cause, so "trap or not" is a separate bit (`exc_valid`), not "cause != 0".
With C it can't happen: every jump target is 2-byte aligned.
An assertion in `riscv_cpu.sv` checks this whole order for every combination of faults.

## CSRs

Colours in the bit-field figures: blue is read/write, red is a lock bit, green is read-only or
set by hardware, grey reads 0.

| Address | Name | What |
|---------|------|------|
| `0x015` | seed | Zkr: `{OPST, 0, entropy[15:0]}`; read-write access only ([Entropy source](#entropy-source-zkr)) |
| `0x300` | mstatus | MIE, MPIE, MPP, MPRV (below) |
| `0x301` | misa | read-only: RV32, I, U, and M, A, C if built in, B if Zba+Zbb+Zbs are, X if any MIE feature is |
| `0x305` | mtvec | trap vector (reset `0x100`); MODE `01` (vectored) with `ENABLE_IRQ`, else direct only |
| `0x304` | mie | interrupt enables MSIE (b3), MTIE (b7), MEIE (b11); reset 0; reads 0 without `ENABLE_IRQ` |
| `0x306` | mcounteren | which counters U-mode may read: CY, TM, IR (reset 0: none) |
| `0x320` | mcountinhibit | stops mcycle (CY, b0) or minstret (IR, b2) counting; writes still land (reset 0) |
| `0x340` | mscratch | scratch for trap handlers |
| `0x341` | mepc | trapping PC |
| `0x342` | mcause | trap cause |
| `0x343` | mtval | trap value |
| `0x344` | mip | pending MSIP (b3), MTIP (b7), MEIP (b11): follow the pins, writes ignored |
| `0x001` | fflags | Zfinx: sticky exception flags NV, DZ, OF, UF, NX (b4..b0); U-mode may access it |
| `0x002` | frm | Zfinx: the dynamic rounding mode (b2..b0); U-mode may access it |
| `0x003` | fcsr | Zfinx: frm (b7..b5) and fflags (b4..b0) together |
| `0x747` | mseccfg | Zkr: USEED (b8) lets U-mode access `seed` (reset 0); other bits read 0 |
| `0x757` | mseccfgh | Zkr: reads 0 |
| `0x7A0` | tselect | Sdtrig: which trigger `tdata1`/`tdata2` show, 0 or 1 ([Triggers](#triggers-sdtrig)) |
| `0x7A1` | tdata1 | Sdtrig: `mcontrol6` (type 6): match (equal/NAPOT), m, u, execute, store, load |
| `0x7A2` | tdata2 | Sdtrig: the compare address (NAPOT: trailing ones give the range) |
| `0x7A3` | tdata3 | Sdtrig: reads 0 (no `textra32`) |
| `0x7A4` | tinfo | Sdtrig: `0x0100_0040` (version 1, type 6) |
| `0x7A5` | tcontrol | Sdtrig: mte (b3), mpte (b7): M-mode triggers armed, saved across a trap |
| `0xB00`, `0xB80` | mcycle, mcycleh | clock count, 64 bits (stalls included; not while `G` = 1) |
| `0xB02`, `0xB82` | minstret, minstreth | completed instructions, 64 bits (a trapped one doesn't count; nor guarded ones) |
| `0xC00`-`0xC02`, `0xC80`-`0xC82` | cycle, time, instret (+h) | read-only copies for U-mode; `time` is the cycle count (no timer yet) |
| `0x3A0`-`0x3A3` | pmpcfg0-3 | PMP config, 4 entries each ([PMP](#pmp)) |
| `0x3B0`-`0x3BF` | pmpaddr0-15 | PMP addresses |
| `0x7C0`-`0x7C3` | pac_ia_key0-3 | PAC IA key, 128 bits ([PAC](#pac)) |
| `0x7C4`-`0x7C7` | pac_da_key0-3 | PAC DA key, 128 bits |
| `0x7C8` | ktrr_base | KTRR start, inclusive ([KTRR](#ktrr)) |
| `0x7C9` | ktrr_limit | KTRR end, exclusive |
| `0x7CA` | ktrr_lock | bit 0: lock, write-once |
| `0x7CB` | mte_ctrl | MTE mode bits ([MTE](#mte-and-emte)) |
| `0x7CC` | mte_seed | IRG random seed (reset 1) |
| `0x7CD` | mte_status | async fault flag |
| `0x7CE` | mte_fault_addr | first async fault address since the last clear |
| `0x7CF` | aprr | APRR masks + lock ([APRR](#sprr-and-aprr)) |
| `0x7D0` | sprr | SPRR table + lock + enable |
| `0x7D1` | gxf_vec | guarded entry point ([GXF](#gxf)). Frozen by PROTECT. Bit 0 reads 0 with C |
| `0x7D2` | gxf_ret | return point saved by genter: `{PC[31:2], priv}`, `{PC[31:1], priv[0]}` with C. Hardware only |
| `0x7D3` | gxf_ctrl | G, PROTECT, trap-in-guard, GT |
| `0x7D4` | gxf_tvec | guarded trap vector. Frozen by PROTECT |
| `0x7D5` | gxf_epc | guarded trap PC (guarded code may change it) |
| `0x7D6` | gxf_cause | guarded trap cause, read-only |
| `0x7D7` | gxf_tval | guarded trap value, read-only |
| `0x7D8`-`0x7DA` | aprr1-3 | APRR masks for PMP entries 4-7, 8-11, 12-15 ([APRR](#sprr-and-aprr)) |

![mstatus](./img/bits-mstatus.svg)

- `MPP` only takes `00` (U) or `11` (M). Writing `01` or `10` keeps the old value.
- Bit 13 (`MPG`) is retired and reads 0.
- `mtvec` MODE is `00` (direct) or, with `ENABLE_IRQ`, `01` (vectored: an interrupt goes to
  BASE + 4 × code, an exception to BASE; a vectored BASE is 64-byte aligned, so the vector is a
  plain concatenation). Any other MODE value is stored as direct. Guarded traps always use
  `gxf_tvec`.
- Writing a read-only CSR (address bits [11:10] = `11`) is illegal; `csrr` (CSRRS/CSRRC with
  x0) is a pure read with no write side effects. U-mode reaches only user-level CSRs (the
  counters, with their `mcounteren` bit).
- Any CSR not listed here (and not one of the mandatory read-only ones: `mvendorid`,
  `marchid`, `mimpid`, `mhartid`, which read 0) is an illegal instruction.
  Missing counters never pretend to exist, and neither do the CSRs of a feature the core
  was built without.

## Security features

| Feature | In one line |
|---|---|
| [PMP](#pmp) | 4 regions with R/W/X permissions. U-mode is always checked, M-mode on locked regions |
| [SPRR](#sprr-and-aprr) | redefines what a permission code means, flipping many regions with one write |
| [APRR](#sprr-and-aprr) | the kernel tightens its own permissions per region, instantly |
| [KTRR](#ktrr) | makes an address range read-only forever, even for M-mode |
| [MTE](#mte-and-emte) | 4-bit colours on memory and pointers. A wrong colour is flagged |
| [EMTE](#mte-and-emte) | MTE that traps right away, plus poison and strict rules |
| [PAC](#pac) | signs pointers with a cipher so they can't be forged |
| [GXF](#gxf) | a call-gated guarded mode that walls the security CSRs off from the kernel |

Everything is off at reset. A program that doesn't touch these CSRs sees a plain RV32IM core.

A load or store goes through every check at once:

![Access check](./img/access-check.svg)

## PMP

`PMP_ENTRIES` regions, 4 by default and up to 16. M-mode sets them up. U-mode is checked on
every fetch, load and store. Entry `i` is byte `i % 4` of `pmpcfg(i / 4)`.

![PMP bits](./img/bits-pmp.svg)

| A | Mode | Matches when |
|---|------|--------------|
| 00 | OFF | never |
| 01 | TOR | `pmpaddr[i-1] <= addr[31:2] < pmpaddr[i]` (entry 0 starts at 0) |
| 10 | NA4 | `addr[31:2] == pmpaddr[i]` |
| 11 | NAPOT | aligned power-of-two region: `pmpaddr = (base >> 2) \| ((1 << (n-3)) - 1)` for `2^n` bytes, `n >= 3` |

Rules:

- The first matching entry wins (entry 0 first).
- U-mode, no match: fault if any entry is on, else allowed.
- M-mode, no match: allowed. M-mode, match: only checked if the entry is locked (`L=1`).
- A locked entry's config byte is read-only. `pmpaddr[i]` is read-only if entry `i` is
  locked, or if entry `i+1` is a locked TOR entry (its base).
- Faults: fetch 1, load 5, store 7. `mtval` is the address.

## SPRR and APRR

Two overlays on top of PMP. They change the permissions of the PMP entry that matched, never
the matching itself. Both can only remove permissions:

![Permission example](./img/perm-example.svg)

![SPRR and APRR bits](./img/bits-overlay.svg)

**SPRR** redefines what a permission code means. The matched entry's `{X,W,R}` (a code
0-7) indexes an 8-entry table: `remapped = EN ? (lut[code] & code) : code`. The `& code` means
a remap can drop bits but never add them, so SPRR can't make a locked read-only region writable.
Since every region with the same code changes at once, one write flips them all.

**APRR** is a per-entry AND mask: `effective = remapped & aprr[entry]`. One CSR write, no
`pmpcfg` change (which may be locked), no TLB flush. `aprr` holds entries 0-3; with more PMP
entries, `aprr1`-`aprr3` hold 4-7, 8-11 and 12-15 the same way (`{X,W,R}` per entry in bits
11:0). The one `LOCK` in `aprr` covers all four. SPRR's table is indexed by permission code,
not by entry, so it doesn't grow with the entry count.

| | SPRR | APRR |
|---|---|---|
| reset | identity table, `EN=0` | `0xFFF` (all allowed) |
| lock | `LOCK` freezes the whole register | `LOCK` is sticky; after it, writes to `aprr` and `aprr1-3` can only clear more bits |
| under GXF PROTECT | guarded only | guarded only |

**Who is affected.** The overlays feed the normal PMP decision. U-mode is always checked.
M-mode is only checked on locked entries, so to restrict the kernel: lock a PMP entry at the
widest permission it will ever need (e.g. RWX), then narrow it at runtime with `aprr` or `sprr`.

**W^X example.** Make the JIT region a locked RWX entry (code 7). Then one write to `lut[7]`
flips every RWX region:

| Want | `lut[7]` | Effective |
|------|----------|-----------|
| write the JIT code | `011` | RW |
| run it | `101` | RX |
| seal it | `001` | R |

**Faults.** A load/store denied because of an overlay is cause 26 (`mtval` = address). If raw
PMP would have denied it anyway, it's the normal 5/7. A fetch denied by an overlay is plain
cause 1.

## KTRR

Locks an address range so nobody can write it, not even M-mode. Loads and fetches still work.

1. Write `ktrr_base` (inclusive) and `ktrr_limit` (exclusive).
2. Write 1 to `ktrr_lock`.

After that, all three CSRs ignore writes until reset, and any store into
`[ktrr_base, ktrr_limit)` traps with cause 24 (`mtval` = address). If `base >= limit` the range
is empty. Everything resets to 0, unlocked.

Cause 24 is also used by GXF's code seal: after PROTECT, any store to IMEM traps
([GXF](#gxf)).

## MTE and EMTE

Each 16-byte granule of DMEM has a 4-bit colour (tag) in a tag RAM. Pointers carry a colour
in bits 27:24. On a load or store the two must match.

![Pointer tag](./img/mte-pointer.svg)

The tag bits are stripped before the address reaches PMP, KTRR or memory, so a tagged pointer
still gets every permission check first. Registers keep the tag. Only DMEM is tagged. Accesses
to IMEM and the UART are never tag-checked.

The strip applies only when the base register is in the upper half (bit 31 set, where DMEM
is), like Arm's per-half top-byte-ignore. Below `0x8000_0000` every address bit decodes, so
the CLINT (`0x0200_xxxx`, bit 25 set) and any other device stay reachable with MTE on, and a
low address with tag bits set (`0x0F00_4000`) is just an unmapped address, not IMEM. The base
decides, not the sum: `rd1[31]` arrives early, so the gate adds no depth, and the two can only
differ when the offset carries across bit 31, where bits 30:24 are all ones (an unmapped
`0x7FFF_Fxxx` either way) or all zeros (nothing to strip). Three SVAs pin it: with the strip
no tag nibble survives, without it the address passes unchanged, and no tagged address ever
reaches DMEM. `mte_clint_test` drives the CLINT with MTE on (mtime, mtimecmp, msip, a timer
interrupt) and checks that the IMEM words it used to alias stay untouched.

(Before 2026-12-12 every data address was stripped, so with MTE on a CLINT access reached
IMEM `0x0000_xxxx` and a store there overwrote code; `freertos_demo` still clears `mte_ctrl`
on trap entry, now only so that handlers run untagged.)

![MTE bits](./img/bits-mte.svg)

| funct3 | Instruction | Does |
|--------|-------------|------|
| 000 | `IRG rd, rs1` | `rd = rs1` with a random non-zero tag (never 0 or 0xF) |
| 001 | `STG rs1` | set the tag of the granule at `rs1` to `rs1`'s tag |
| 010 | `LDG rd, rs1` | `rd = rs1` with the granule's stored tag |

They use `rs1` alone as the address (no offset). `STG` needs `STG_EN` and PMP write
permission on the granule, just like a store. A denied `STG` traps (7 or 26) and the tag is
not changed. `IRG`'s random source is an LFSR that a write to `mte_seed` reseeds, so runs are
repeatable. Only an `IRG` that retires steps it: not one that traps, is interrupted, or whose
fetch was denied (the next tag would tell what the denied word was).

The check for one access:

![MTE check](./img/mte-check.svg)

- **Async (MTE, `SYNC=0`).** The access completes. The first mismatch since the last clear sets
  `mte_status` and records `mte_fault_addr`. Clear with `csrc mte_status, -1`.
- **Sync (EMTE, `SYNC=1`).** The access traps with cause 25, `mepc` = the load/store, and
  nothing is written. `mtval` is the stripped address.
- **Poison.** Tag `0xF` on a granule faults on any access. To free memory "strongly", `STG` it
  with `0xF`: every stale pointer faults, whatever its colour.
- **Strict.** By default tag 0 is a wildcard: a tag-0 pointer matches any granule. With
  `STRICT=1`, a tag-0 pointer to a coloured granule is a mismatch.

Poison and strict apply in both modes.

**The tag-0 hole.** Without `STRICT`, any pointer whose tag bits get cleared (by a bug, an
attacker, or a raw untagged pointer) passes every check. For real protection use
`EN | SYNC | STRICT` and free with poison. `programs/mte_tag0_evade` shows the hole and the fix.

This is MTE's idea, not ARM's exact design: ARM carries the tag through the MMU. This core has
no MMU, so it uses spare pointer bits (top-byte-ignore style).

## PAC

Signs pointers with the QARMA-64-5 block cipher. A forged or corrupted pointer fails the check.

![PAC flow](./img/pac-flow.svg)

custom-0 (`0x0B`), R-type. Allowed in M and U mode.

| funct7 | funct3 | Instruction | Does |
|--------|--------|-------------|------|
| 0000000 | 000 | `PACIA rd, rs1, rs2` | `rd = PAC(rs1, rs2, key_ia)` |
| 0000000 | 001 | `PACDA rd, rs1, rs2` | `rd = PAC(rs1, rs2, key_da)` |
| 0000001 | 000 | `AUTIA rd, rs1, rs2` | trap 18 if `PAC(rs1, rs2, key_ia) != rd` |
| 0000001 | 001 | `AUTDA rd, rs1, rs2` | trap 18 if `PAC(rs1, rs2, key_da) != rd` |

`rs1` is the pointer, `rs2` the modifier (context). The tag is the low 32 bits of the
ciphertext of `{32'b0, rs1}` with tweak `{32'b0, rs2}`. On a failed check `mtval = rs1`.

**Keys.** Each key is 128 bits over 4 CSRs: `k0 = {key1, key0}`, `w0 = {key3, key2}`. Only
M-mode can read or write them. U-mode can still sign and check. After GXF PROTECT only guarded
code can touch them.

What PAC does and doesn't give you:

- The tag lives in a separate register, not in spare pointer bits.
- Nothing forces an `AUT` before a pointer is used. The compiler or runtime has to insert it,
  same as ARM.
- A guess passes with probability 2^-32, and each wrong guess traps, so brute force crashes
  instead of retrying quietly.
- No replay protection. A valid (pointer, modifier, tag) works anywhere the same modifier is
  used, so pick modifiers that bind the pointer to its context.

**QARMA-64-5.** The 13 steps of the paper's Algorithm 1:

1. whitening: `P ^ w0`
2. 5 forward rounds with `k0 + T + c_i` (round 0 is short: no shuffle, no mix)
3. one forward round with `w1 + T`
4. pseudo-reflector: shuffle, mix, add `k1`, inverse shuffle
5. one backward round with `w0 + T`
6. 5 backward rounds (round 0 short)
7. whitening: `^ w1`

`k1 = k0`. `w1 = ω(w0)`: rotate right by 1, then XOR the original top bit into bit 0. The S-box
(σ₀) and the mix matrix (`M = Q = M4,2`) are both involutions. The hardware runs two steps per
cycle, so 7 cycles in total (see [Multi-cycle units](#multi-cycle-units)).

It matches the paper's published test vector bit for bit, plus a second vector from an
independent model. Both run in `make test` (`sim/verilator/kat/`). Two bugs in early versions
(the central rounds and `ω`) only showed up against a third-party implementation, not from
the paper's text.

## GXF

A guarded mode for the security CSRs. Even a compromised kernel can't read or change them.
Code enters only through a fixed gate.

![GXF states](./img/gxf-states.svg)

![GXF bits](./img/bits-gxf.svg)

custom-2 (`0x5B`), R-type:

| funct7 | Instruction | Allowed when | Does |
|--------|-------------|--------------|------|
| 0000000 | `genter` | M-mode, `G=0` | `gxf_ret <- {PC+4, priv}`, `G <- 1`, `PC <- gxf_vec` |
| 0000001 | `gexit` | `G=1` | `priv <- gxf_ret`, `G <- 0`, `GT <- 0`, `PC <- gxf_ret` |
| 0000010 | `gret` | `GT=1` | `GT <- 0`, `PC <- gxf_epc` (back from a guarded exception) |

Used at the wrong time, each one is an illegal instruction (2). `genter` saves `PC+4`, like a
call, so `gexit` continues after it. Registers are not banked: a C wrapper around `genter` has
to mark all caller-saved registers as clobbered (see `programs/gxf_test`).

**PROTECT.** Setting `gxf_ctrl.PROTECT` (write-once) turns the walls on:

- These CSRs become guarded only: PAC keys, `ktrr_lock`, `pmpcfg0-3`, `pmpaddr0-15`, `mte_ctrl`,
  `mte_seed`, `aprr`, `aprr1-3`, `sprr`, `gxf_ret`, `gxf_tvec`, `gxf_epc`, `gxf_cause`, `gxf_tval`.
  From `G=0`, reading or writing them is illegal (2).
- `gxf_vec` and `gxf_tvec` freeze, even for guarded code.
- All of IMEM becomes read-only (cause 24). Otherwise the kernel could rewrite the guarded code
  and then call `genter`. KTRR can still lock code earlier, during boot.

`gxf_ret` has no software write path at all. Guarding its read is just tidiness: it only ever
holds the kernel's own `genter` return address. `gxf_ctrl` stays a normal M-mode CSR.

**Guarded exceptions.** A fault while `G=1` never goes to the kernel. Hardware fills
`gxf_epc`/`gxf_cause`/`gxf_tval`, sets `GT=1` and jumps to `gxf_tvec`. The kernel's `mepc`,
`mcause`, `mtval` and `mstatus` are untouched. The handler can bump `gxf_epc` past the fault
and `gret`, or give up with `gexit`. A fault inside the handler is a double fault: it goes to
the kernel with cause 27 and `G=0`, and there is no way back into the guarded context.

`G` only rises through `genter`, and `genter` always lands on the frozen `gxf_vec`. That is
why MRET clears `G` and never sets it: the kernel can't pick where guarded code resumes.

The counters (`mcycle`, `minstret`) stop while `G` = 1, so reading them around a guarded call
gives the same delta whatever the guarded code did; otherwise the kernel could count its
instructions and see secret-dependent branches. `counter_test` checks this with two guarded
routines of different lengths. A clock outside the core (the CLINT's `mtime`, v2 phase 2)
still measures a call's wall time, as on any platform: guarded code that handles secrets
must not branch on them.
`gxf_resume_test` runs that attack and checks it fails.

### Atomics

`ENABLE_A`: LR/SC (Zalrsc) and the AMOs (Zaamo), word forms only; `aq`/`rl` are ignored (one
hart, in order, no cache). Data memory reads are combinational and writes land at the clock
edge, so an AMO takes one cycle like any other instruction: `rd` gets the old word,
`mem[rs1]` gets `op(old, rs2)`.

- **Faults.** LR is a word load (misaligned 4, PMP 5, overlay 26, MTE 25). SC and the AMOs
  are word stores (misaligned 6, PMP 7, overlay 26, KTRR or sealed IMEM 24, MTE 25); an AMO
  also needs PMP read permission, and a missing R is reported the same way as a missing W (7,
  or 26 when SPRR/APRR removed it). Same priority as plain loads and stores. A faulting AMO or
  SC changes nothing; a refused one doesn't consume a UART RX byte.
- **Reservation.** One word. LR sets it, every SC clears it (success or not), and so does every
  trap, interrupt, `mret`, `genter`, `gexit` and `gret`, so an LR in one privilege or G-mode
  never pairs with an SC in another. An SC is checked as a store whether or not it would
  succeed: its faults never depend on the reservation. `rd` = 0 if it stored, 1 if not.

### Compressed instructions

`ENABLE_C`: Zca, so IALIGN is 16 and an instruction can start at `pc[1] = 1`. The core reads
two IMEM words each cycle, `instr` (the word holding `pc`) and `instr_next` (the one after).

- **Fetch.** The 32 bits at `pc` are `instr` or, at `pc[1] = 1`, `{instr_next[15:0],
  instr[31:16]}`. Low bits other than `11` make it a 16-bit instruction, which
  `rvc_expand.sv` turns into its 32-bit twin; everything after that only sees 32-bit
  instructions. `0x0000`, the reserved encodings, the F/D loads and stores and RV32's
  `shamt[5] = 1` shifts raise the decompressor's `illegal` flag, which joins the controller
  tier (cause 2). HINTs are legal no-ops.
- **Fetch faults.** A 32-bit instruction at `pc[1] = 1` straddles two words, and both are
  checked: IMEM region and PMP X (with SPRR/APRR) for the second word too (`pmp_unit`'s
  `FETCH_HI` match, same per-entry denials). A fault in either is cause 1; `mepc` = `pc`,
  `mtval` = the address of the half that faulted (`pc` or `pc + 2`).
- **Alignment.** No jump target is misaligned, so cause 0 never fires. `mepc`, `gxf_epc`,
  `gxf_vec` and `gxf_tvec` keep bit 1 and read bit 0 as 0 (WARL). Without C they hold what is
  written, as before.
- **GXF.** A genter site may be 2-aligned, so `gxf_ret` becomes `{PC[31:1], priv[0]}` (priv is
  M or U); without C it stays `{PC[31:2], priv}`.
- **Trap handlers** that skip the trapping instruction must add its length, 2 or 4 (read its
  low bits); the programs' `start.s` do when built with C (`.if RVC`, see `programs/common.mk`).

### Entropy source (Zkr)

`ENABLE_ZKR`: the `seed` CSR (0x015) hands software 16 bits from an entropy source outside the
core, to seed PAC keys, `mte_seed` or a DRBG. The SoC drives `es_opst` and `es_entropy`; the
core pulses `es_take` when an instruction consumed them.

- **Value.** `{OPST[31:30], 0, entropy[15:0]}`. OPST: `00` BIST (start-up self-test), `01`
  WAIT (no fresh bits yet), `10` ES16 (16 bits), `11` DEAD (the source failed). The entropy
  field is 0 in every state but ES16, so no bits are ever returned twice.
- **Access.** Only with a read-write instruction: `csrrw`/`csrrwi`, or `csrrs`/`csrrc(i)` with
  a nonzero source. A plain `csrr` is illegal (2), so a read can't consume entropy by accident.
  Written values are ignored. U-mode only with `mseccfg.USEED` (0x747, b8; reset 0).
- **Consumption.** `es_take` follows the CSR write enables: the access retires (no exception,
  no interrupt, not stalled) in ES16. A trapped access takes nothing.
- **Timing.** One cycle in every state; software polls on WAIT.
- **Top's source** (`entropy_src.sv`) is a simulation model: a fixed-seed xorshift, BIST for
  64 cycles after reset, WAIT for 128 cycles after each take, never DEAD. It is not a TRNG. A
  real SoC connects a physical noise source and its health tests.

### Triggers (Sdtrig)

`ENABLE_SDTRIG`: the Sdtrig trigger module (debug spec 1.0) without debug mode: two
`mcontrol6` address triggers whose action is a breakpoint exception, for M-mode software (a
monitor, a debugger stub, a kernel watching U-mode). `tselect` picks the trigger that
`tdata1`/`tdata2` show.

- **Match.** `execute` compares `pc` (with C, the address of the instruction's first half);
  `load` and `store` compare the access address after the MTE strip, the one PMP checks (loads
  and LR, stores and SC, AMOs both; not `LDG`/`STG` or fetches). `match` 0 compares all 32
  bits; 1 (NAPOT) compares the bits above the range that `tdata2`'s trailing ones and the 0
  above them encode (`maskmax6` = 31: bit 31 is always compared). Other `match` values store 0.
- **Modes.** `u` arms a trigger in U-mode, `m` in M-mode, the latter only while `tcontrol.mte`
  is set. A trap the kernel sees (to `mtvec`, interrupts included) saves `mte` in `mpte` and
  clears it, so a handler doesn't re-trigger itself; `mret` restores it. A guarded exception
  and `gret` leave `tcontrol` alone (the kernel must not learn that guarded code trapped).
- **Action.** Cause 3 before the instruction does anything: no register write, store or unit
  start. (The trap clears an LR reservation, as every trap does, so an SC resumed after its
  breakpoint fails and the usual retry loop runs again.) `mepc` = the instruction, `mtval` =
  `pc` (execute) or the access address. An execute breakpoint, like a fetch fault, neither stalls nor starts a unit.
  Priority: see [Fault priority](#fault-priority).
- **GXF.** No trigger fires while `G` = 1, so a kernel-set trigger never sees guarded code
  (like the counters and interrupts).
- **Not built:** debug mode (`dmode`, action 1), chains, data-value match (`select`), sizes,
  `hit` bits, `textra32` (`tdata3` reads 0), S/VS/VU modes: those fields read 0.

`sdtrig_test` covers the CSRs and WARL, execute/load/store triggers in both modes, NAPOT,
`tcontrol` across a trap, `mret` and a guarded exception, the priority over a fetch fault, a
misaligned access and a PMP fault, LR/SC/AMO, a tagged pointer with MTE on, G = 1, and an
execute breakpoint on `IRG` and on an FP divide.

### Floating point (Zfinx)

`ENABLE_ZFINX`: ratified Zfinx, single precision only. FP instructions read and write the `x`
registers, so there is no FP register file, no `flw`/`fsw`/`fmv` and no `mstatus.FS`.
`fpu_unit.sv` does the arithmetic (see [Multi-cycle units](#multi-cycle-units)).

- **Arithmetic.** Subnormals in hardware, the five rounding modes (static, or `frm` when the
  instruction says dynamic), tininess after rounding, canonical NaN results, one rounding for
  the fused forms. A reserved rounding mode (5, 6, or dynamic with `frm` above 4) and any other
  format are illegal.
- **Third operand.** The fused forms read `rs3` through the register file's third port, the one
  `AUT` reads `rd` with.
- **Flags** accrue in `fflags` when the instruction completes; one that traps or is interrupted
  raises none.
- **GXF.** `fcsr` has two banks, picked by `G`. `genter` clears the guarded one. The kernel never
  sees the flags guarded code raised (an inexact result says something about its operands), and
  its `frm` doesn't steer guarded results.

`sim/verilator/fpu` checks the unit bit for bit (result, flags, latency) against the host's
floating point; `zfinx_test` checks it in the core.

## Multi-cycle units

PAC, RV32M and Zfinx stall the core while they run. The PC, register writes, stores, CSR writes and
trap entry are all held (only `mcycle` keeps counting, since it counts clocks):

```
stall = ((is_pac & ~qarma_valid) | (is_muldiv & ~muldiv_valid) | (is_wfi & ~wfi_wake)
         | (is_fp & ~fpu_valid)) & ~f_front
```

`f_front` is a fetch fault or an execute breakpoint. Such an instruction neither stalls nor
starts a unit (`qarma_start`, the muldiv FSM and the FPU's are gated by `~f_front`; the muldiv `start` still drives operand isolation, which keeps
the gate off the deep path).

![Timing](./img/timing.svg)

Each unit latches on `start` (its operands; the multiply, its reduced tree), then raises
`valid` for one cycle and the instruction retires. The latency depends only on the opcode, never
on the operands, including divide by zero and overflow (no early exit). So there's no timing
side channel.

- **Multiply:** all 33 partial products at once, straight from `rs1` and `rs2` in the issue
  cycle. They are signed (Baugh-Wooley: a sign bit's products go in inverted, plus one
  constant), so nothing is negated first. A Wallace tree of 3:2 compressors (8 levels, no
  carry chain) squeezes them into two 64-bit words, which are latched. The next cycle does the
  one real add. Tree and add together didn't fit in one cycle (50 levels against the core's 40).
- **Divide:** radix 16, one quotient digit (4 bits) per cycle. All 15 multiples of the divisor
  are compared in parallel and the largest that fits is subtracted. The odd multiples are
  computed once at the start. The start cycle also does the first digit: the remainder is 0
  there, so that digit is just the top 4 bits of the dividend over a divisor below 16, a
  256-entry table.
- **Floating point:** one fused multiply-add path for add, subtract, multiply and the fused
  forms (5 cycles); a radix-4 recurrence, two digits per cycle, for divide and square root (9);
  conversions from integer 3, to integer 2; sign injection, min/max, compares and class 2. Zeros,
  infinities, NaNs and subnormals take as long as anything else.

## Critical path

Single cycle means the whole load/store check chain sits in one cycle. `make synth-top`
measures the depth in 2-input gate levels (a relative number, not nanoseconds):

| | levels |
|---|---:|
| whole core | 40 (82 at the start); 53 with C |
| security features tied off | 37 |
| load/store address ready | 19 |

The longest path: register file → AGU → PMP match → fault merge → `exc_valid` → next PC, CSR
writes, register write. The security features cost 3 to 5 levels, depending on the synthesis
script. C adds 13 in front of all of it: the instruction is only known after the decompressor
(about 15 levels from the IMEM word), and decode, the register read and the AGU wait for it.
A fast path that pulls the register indices and the load/store immediate straight from the
raw bits, in parallel with the expansion, would win some of that back (not done). The full history and the ideas
that didn't work are in `devdocs/perf/REPORT.md`.

## Source files

All in `src/rtl/`.

| File | What |
|------|------|
| `Top.sv` | CPU + memories + UART + exit. Loads `imem.hex` / `dmem.hex` |
| `riscv_cpu.sv` | the core: PC, decode wiring, AGU, branches, load/store alignment, KTRR check, fault merge, stall |
| `controller.sv` | instruction decoder |
| `alu.sv` | RV32I ALU |
| `bitmanip_unit.sv` | Zba/Zbb/Zbs (one cycle; log-depth `clz`/`ctz`/`cpop`) |
| `rvc_expand.sv` | Zca decompressor: a 16-bit instruction to its 32-bit twin |
| `muldiv_unit.sv` | RV32M multiply/divide |
| `fpu_unit.sv` | Zfinx single-precision unit |
| `reg_file.sv` | 32 x 32 registers, 3 read ports (the third for AUT's `rd` and the fused FP ops' `rs3`) |
| `csr_unit.sv` | CSRs, trap entry/return, GXF flags |
| `pmp_unit.sv` | PMP + SPRR + APRR |
| `mte_unit.sv` | tag RAM, tag check, IRG/STG/LDG |
| `qarma64.sv` | QARMA-64-5 cipher for PAC |
| `clint.sv` | SoC: machine timer and software interrupt (Top, with `ENABLE_IRQ`) |
| `entropy_src.sv` | SoC: simulation model of the entropy source behind `seed` (Top, with `ENABLE_ZKR`) |
| `mie_pkg.sv` | shared constants: cause codes, CSR addresses |

The core tells memory when an access really happens: the store byte-enables are non-zero only
for a committing store, and `mem_re` pulses only for a committing load. That is what keeps
refused loads from having side effects (like eating a UART byte).

## Testing

| Command | Checks |
|---------|--------|
| `make test` | QARMA test vectors, 99 upstream riscv-tests (I, M, A, C, Zba, Zbb, Zbs, and F's on Zfinx), the PMP/MUL-DIV C models, the FPU against the host's floating point, the decompressor against objdump, every program in `programs/` (with assertions on); on a build with C the programs are compiled compressed |
| `make test CONFIG=<profile>` | the same on another configuration; programs it can't run are skipped |
| `make test-configs` | `make test` on every profile in `configs/` |
| `make config-sweep` | each feature off on its own (and all off): `config_test` checks what's in works and what's out traps |
| `make config-pairs` | `make test` on 21 mixed configurations that together contain every valid pair of settings (7 PMP sizes); long |
| `make bench` | cycle counts against `scripts/bench_baseline.txt` |
| `make equiv` | formal proof that a refactor didn't change behaviour (`CONFIG=` for another build) |
| `make equiv-configs` | `make equiv` on every profile |
| `make synth-top` | logic depth and cells of the whole core, per configuration |
| `make synth-check` | depth and cells of every profile against `scripts/synth_baseline.txt`: any deeper path, or 1% more cells, fails |
| `make diagrams` | re-renders the figures in `docs/img/` |

Each security feature has its own programs in `programs/`, including attack demos
(`gxf_resume_test`, `mte_tag0_evade`, `emte_uaf`, `sprr_flip`, ...).
