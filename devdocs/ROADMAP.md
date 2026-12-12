# ROADMAP

## v2: a modular, complete RV32 core

Goal: one generic core you configure like an IP block. Each feature can be switched on or off
at build time, and anything switched off costs no gates. Specs per phase live in
[phases/](phases/). Order:

| Phase | Deliverable | Spec |
|---|---|---|
| **1** | Configurable core: per-feature parameters, profiles, `misa`; then `Zifencei`, `Zicntr` | [phase-v2-1-config.md](phases/phase-v2-1-config.md) |
| **2** | Interrupts (`mie`/`mip`, CLINT, `WFI`, vectored `mtvec`, `MPRV`), GXF interrupt rules, PMP to 16 entries | [phase-v2-2-irq.md](phases/phase-v2-2-irq.md) |
| **3** | `A` (`Zalrsc` + `Zaamo`), `B` (`Zba`/`Zbb`/`Zbs`), `C` (`Zca`) | [phase-v2-3-isa.md](phases/phase-v2-3-isa.md) |
| **4** | FreeRTOS or Zephyr demo; per-profile `make equiv` and `synth-top` baselines | [phase-v2-4-rtos.md](phases/phase-v2-4-rtos.md) |
| **5** | Stretch: `Zkr` entropy, `Sdtrig` triggers, `Zfinx` (`D`, `Sdext`, `S` + `Sv32` declined) | [phase-v2-5-stretch.md](phases/phase-v2-5-stretch.md) |

Each new extension lands with its own enable parameter, off-by-default rules, tests and docs.

Rules carried over from v1: every security feature is off at reset; locks are one-way and masks
only tighten; latency depends only on the opcode; a disabled feature must not weaken an enabled
one.

## v1: the eight MIE primitives (done)

Dependency-ordered plan for the five remaining MIE primitives. Full per-feature specs
live in [phases/](phases/); this file is the map and the rationale.

## Phases

| Phase | Deliverable | Why here / unblocks |
|---|---|---|
| **0** | Shared infra: test runner ✅, `mie_pkg.sv`, fault-chain rewrite, `result_src` 3→4b, addr-strip hook | Everything downstream slots into these. Behavior-preserving → existing tests stay green. |
| **1** | **MTE** — tag RAM, `IRG`/`STG`/`LDG`, async check | First feature; establishes tag datapath + addr strip that EMTE reuses. |
| **2** | **EMTE** — sync trap + poison/canonical | Extends MTE's comparator + one merge slot. Must follow MTE. |
| **3** | **APRR** — per-PMP-entry tighten mask | Needs PMP as perm source; establishes the perm-overlay path. |
| **4** | **SPRR** — permission-encoding LUT | Composes *before* APRR in the same overlay; must follow APRR. |
| **5** | **GXF** — guarded flag + guarded-only CSRs | Lands last: its value is gating the CSRs earlier phases created (PAC keys, KTRR lock, APRR/SPRR config). |
| **V** | Verification — QARMA KAT, per-unit SVA, riscv-tests adapter | Runner already done (Phase 0.1). Rest is cross-cutting. |

## Hard ordering constraints

- **EMTE after MTE** — EMTE is the synchronous mode of the same `mte_unit`.
- **SPRR after APRR** — same perm overlay; SPRR remaps the code (upstream), APRR masks the result (downstream). Composition: `PMP match → SPRR remap → APRR mask → compare`.

GXF-last is a choice, not a dependency: buildable anytime, but its demo is strongest once
there are secrets (keys, permission config) to guard.

## Core additions actually required (nothing more)

| Addition | Needed by | Note |
|---|---|---|
| `result_src` 3→4b | MTE (IRG/LDG writeback) | only 1 free 3-bit slot, need 2 |
| addr-strip wire | MTE/EMTE | identity when MTE off |
| `mstatus.MPG` bit + genter/gexit control | GXF | control-only |
| named fault-chain refactor | all | behavior-preserving |
| **cause bus widen** | — | **NOT needed** (25/26 fit in 5 bits) |
| interrupts / `mie`/`mip` / `mtime` / WFI / vectored `mtvec` | — | **NOT needed** — all five features are synchronous; async MTE uses a polled sticky CSR |
| new reg_file ports / stall sources | — | **NOT needed** (tag RAM is combinational-read) |

## Commit shape (one feature = one commit, RTL + test + doc, no Co-authored-by)

```
refactor: mie_pkg + fault chain + result_src
MTE (tag RAM + async)
EMTE (sync + poison)
APRR (perm tighten)
SPRR (perm LUT)
GXF (guarded context)
verification: QARMA KAT + SVA + riscv-tests
```

## Backward-compatibility invariant (load-bearing for the whole loop)

Every new feature is **OFF at reset** (enable bits clear, masks all-pass, LUTs identity,
`G=0`, protection un-enabled). Consequence: the 5 baseline tests must stay green at every
step. If an existing test breaks, the default-off invariant was violated — that's the bug,
not the test.
