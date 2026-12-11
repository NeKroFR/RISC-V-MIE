# v2 phase 2: interrupts, CLINT, WFI, vectored mtvec, MPRV, PMP 16

Status: **done** (2026-12-11). Order of the steps below; each is its own commit with tests
and docs, and keeps `make test`, `make config-sweep` and `make test-configs` green.

## 2.0 `mcountinhibit` (left over from phase 1): done

`0x320`, WARL to CY (b0) and IR (b2), reset 0, under `ENABLE_ZICNTR`. A set bit stops that
counter's increment; a CSR write to the counter still lands. `counter_test` checks both bits.

## 2.1 Machine interrupts (`ENABLE_IRQ`, default 1): done

**Split.** The core gets interrupt *pins*; the timer lives outside it, like any IP core:

| Core input | Meaning |
|---|---|
| `irq_msip` | machine software interrupt pending (CLINT `msip`) |
| `irq_mtip` | machine timer interrupt pending (`mtime >= mtimecmp`) |
| `irq_meip` | machine external interrupt pending (in this SoC: UART RX has a byte) |
| `mtime[63:0]` | the platform timer, read by the `time`/`timeh` CSRs |

`Top` adds `clint.sv` at `0x0200_0000` (standard SiFive layout): `msip` at `+0x0000` (b0),
`mtimecmp` at `+0x4000`/`+0x4004`, `mtime` at `+0xBFF8`/`+0xBFFC`. `mtime` counts every
clock; `mtimecmp` resets to all ones, so MTIP is 0 at reset. Software reaches the CLINT only
through PMP like any other MMIO. Built without IRQ, `Top` has no CLINT and ties the pins to 0.

**CSRs.** `mie` (`0x304`): MSIE b3, MTIE b7, MEIE b11, WARL, reset 0. `mip` (`0x344`):
MSIP b3, MTIP b7, MEIP b11, read-only (they follow the pins; writes are ignored). With Zicntr,
`time`/`timeh` read `mtime` instead of aliasing `mcycle`. Built without IRQ: both still exist
and read 0 (they are mandatory M-mode CSRs, and that's what the core always did), `time` keeps
aliasing `mcycle`.

**Taking an interrupt.** `irq_take = |(mip & mie) & (mstatus.MIE | priv == U) & ~G_on & ~stall`.
Priority MEI > MSI > MTI (spec order). It is the highest tier of the fault merge: the
instruction in flight has not started, so it is suppressed entirely (every write enable is
already gated by `exc_valid`) and `mepc` = its PC. `mcause` = `{1, 27'b0, code}` with code
11 / 3 / 7, `mtval` = 0; `mstatus` and `priv` move exactly as for an exception. The existing
synchronous causes and their order are untouched; with `mie = 0` (reset) nothing changes.

Taken only when not stalled (B1: nothing architectural moves during a stall). A PAC/MUL/DIV
that is stalling when an interrupt arrives finishes its cycles, is then preempted and runs
again after `mret`; latency to the handler is at most the longest stall (9 cycles, DIV), and
a stream of DIVs can't starve it. Instruction latency stays a function of the opcode.

**GXF.** Interrupts are masked while `G = 1` (and so while `GT = 1`); a pending one is taken
at the first instruction after `gexit`, with `mepc` = the `gexit` return address. So an
interrupt never exposes a guarded PC, register state or `gxf_*` CSR to the kernel, and the
guarded handler path (`gxf_tvec`) is unchanged. Apple's guarded code runs with interrupts
off for the same reason. A guarded routine that never exits starves interrupts; guarded code
is the TCB, as for any long critical section.

**WFI** (`0x10500073`). M-mode: stalls until `|(mip & mie)` (regardless of `mstatus.MIE`
and `G`, per spec), then retires; if the interrupt is enabled it is taken next. U-mode:
illegal (the spec's bounded time limit, chosen as 0, since there is no `TW` to clear). Built
without IRQ: a no-op in both modes, as today (legal: it completes at once).

**Off build.** `ENABLE_IRQ = 0` must be `make equiv` EQUIVALENT to the previous commit. The
pins came first in a commit of their own (unused), so both sides have the same ports.

**Tests.** `irq_test` (requires `irq`): MTIP via `mtimecmp`, MSIP via the CLINT, MEIP via
UART RX; `mip` reflects pins with `mie = 0`; nothing is taken with `MIE = 0` in M-mode but
is in U-mode; priority with all three pending; `mepc` = the preempted instruction, which then
runs exactly once; a stalled DIV is preempted and its result is right after `mret`; WFI wakes
on a pending-but-disabled interrupt; U-mode WFI illegal; masked under `G` and taken right
after `gexit` (`mepc` = return address), including `genter` with one pending. `config_test`
probes `mie`/`mip`/WFI both ways.

## 2.2 Vectored `mtvec`: done

With `ENABLE_IRQ`, `mtvec.MODE` is WARL to `00` (direct) and `01` (vectored): interrupts go
to `BASE + 4 * code`, exceptions always to `BASE`. Guarded traps (`gxf_tvec`) are direct. A
vectored BASE is 64-byte aligned (WARL), so the vector is `{BASE[31:6], code, 00}` with no
adder; MODE is a separate register bit so the build without IRQ is the old logic exactly.

## 2.3 `mstatus.MPRV`: done

Audit of the privilege inputs: only `pmp_unit` uses the mode for access checks (SPRR and APRR
are applied inside it; MTE and KTRR don't depend on the mode). So `pmp_unit` gets a separate
`data_priv = (MPRV & priv == M & ~G) ? MPP : priv` for loads and stores; fetch keeps `priv`.
MRET clears MPRV unless it returns to M. While `G = 1` MPRV is ignored (decided: the kernel
owns `mstatus`, and must not change guarded code's memory view). Mandatory once U-mode exists,
so there's no parameter: every build has it.

## 2.4 PMP to 16 entries: done

`PMP_ENTRIES` up to 16 (`pmpcfg0..3`, `pmpaddr0..15`), APRR/SPRR masks widened. Measure the
critical path per entry count (`make synth-top`).

As built: `pmp_unit` takes `NP` = 4, 8 or 16 physical entries (`PMP_ENTRIES` rounded up; the
rest arrive OFF) and picks the first match with a log2(NP) mux tree. APRR gets `aprr1-3`
(`0x7D8-0x7DA`, entries 4-7 / 8-11 / 12-15, `{X,W,R}` in bits 11:0) under `aprr`'s one LOCK.
SPRR needs nothing: its table is indexed by permission code, not by entry. A CSR with no entry
behind it traps as unknown, and is guarded under PROTECT only where it exists. The default stays
4 entries (proven equivalent to the 4-entry core); the `max` profile has 16.

| Entries | ks-fast | ks-bal | Cells (ks-fast) |
|--------:|--------:|-------:|----------------:|
| 4 (`full`) | 40 | 40 | 105,721 |
| 8 | 41 | 40 | 110,366 |
| 16 (`max`) | 42 | 41 | 120,104 |

One level per doubling, from the first-match tree.
