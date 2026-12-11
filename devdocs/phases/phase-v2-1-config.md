# v2 Phase 1: configurable core

**Goal:** pick the features at build time, like an IP block. Off means gone: no gates, opcodes
and CSRs trap as illegal, nothing else changes.

## Parameters

Top-level parameters on `Top`, passed down to `riscv_cpu` and the units. The defaults give
today's core.

| Parameter | Default | Covers | Needs |
|---|---|---|---|
| `ENABLE_M` | 1 | MUL/DIV (`muldiv_unit`) | |
| `ENABLE_PAC` | 1 | PAC opcodes, key CSRs 0x7C0-0x7C7, `qarma64`, regfile port 3 | |
| `ENABLE_KTRR` | 1 | KTRR CSRs 0x7C8-0x7CA, the store range check | |
| `PMP_ENTRIES` | 4 | `pmpcfg0`, `pmpaddr0..N-1`; 0 removes PMP | 0..4 (16 in phase 2) |
| `ENABLE_MTE` | 1 | IRG/STG/LDG, MTE CSRs 0x7CB-0x7CE, tag RAM, address strip | |
| `ENABLE_EMTE` | 1 | `mte_ctrl` SYNC/STRICT, poison, cause 25 | MTE |
| `ENABLE_APRR` | 1 | CSR 0x7CF, the per-entry mask | PMP_ENTRIES > 0 |
| `ENABLE_SPRR` | 1 | CSR 0x7D0, the code remap | PMP_ENTRIES > 0 |
| `ENABLE_GXF` | 1 | genter/gexit/gret, CSRs 0x7D1-0x7D7, guarded CSRs, the IMEM seal | |

Later extensions bring their own: `ENABLE_A`, `ENABLE_B`, `ENABLE_C`, `ENABLE_ZICNTR`,
`ENABLE_IRQ`. A broken dependency (EMTE without MTE, APRR with no PMP entries) stops
elaboration with an error.

## What "off" means

- **Opcodes:** illegal instruction (cause 2), from every mode.
- **CSRs:** unknown, so any access traps illegal. They don't read 0, which would let software
  think a feature is there.
- **State:** tied to its reset value, so synthesis drops the logic.
- **Faults:** the feature's fault never fires; the priority of the rest is unchanged.
- **GXF:** only enabled features' CSRs are in the guarded set. The IMEM seal belongs to GXF
  (cause 24) whether or not KTRR is on.
- **`misa`:** reads MXL = 1 and the I/M bits that are present (now it reads 0). Its own commit,
  since it changes a CSR's value.

## Profiles

`configs/<name>.cfg`, one `PARAM=value` per line. `make ... CONFIG=<name>`, default `full`.
`scripts/config.py` is the one reader of these files.

| Profile | Content |
|---|---|
| `full` | everything (today's core) |
| `minimal` | RV32I + Zicsr, M-mode/U-mode, no security features |
| `rv32im` | `minimal` + M |
| `mcu` | `rv32im` + 4 PMP entries + KTRR |
| `security-max` | later, once it differs from `full` (Zkr etc.) |
| `rtos-full` | later: `full` + A, C, IRQ, Zicntr |

## Flow

- **Sim:** Verilator `-G<param>=<value>` from the profile.
- **Synth:** `chparam` in `synth_top.py` and `equiv.sh`. The `synth-top` variants are
  parameter sets (the regex tie-offs are gone); it takes `CONFIG=` once profiles exist.
- **Programs:** `-march` comes from the profile (`rv32i_zicsr`, plus `m` with M).
- **Tests:** each program lists what it needs in a `requires` file (e.g. `pac gxf`; `pmpN`
  is at least N entries).
  `run_tests.sh` skips a program whose needs aren't met and says why. A new `config_test`
  checks that every disabled feature's opcodes and CSRs trap illegal.
- **C-model / KAT tests** run only if M / PAC is in.

## Steps (one commit each)

1. Parameters plumbed through with defaults = today, every gate a constant. `make equiv` must
   prove the `full` build equal to the previous commit.
2. Each feature's off path (decode, CSRs, state, faults), with `config_test` and
   `make config-sweep` (each feature off alone, and all off).
3. `PMP_ENTRIES` (0..4): flat vectors in `pmp_unit`/`csr_unit`; `ys_pp.py` learns parameter
   bounds if needed.
4. `misa` built from the parameters.
5. Profiles, `CONFIG=`, `-march`, `requires` files, `make test-configs` (all profiles).
6. Docs: README feature table + "build your core" section, architecture.md, a config figure.

Then `Zifencei` (done: `ENABLE_ZIFENCEI`, `fencei_test`) and `Zicntr` (done: `ENABLE_ZICNTR`,
`counter_test`), each with its own parameter.

## Checks per step

- `make test` for every profile; `full` stays 25/25 and the bench baseline doesn't move.
- `synth-top` per profile: `full` stays at 40 / 40; record the others.
- `make equiv` (`full` vs the parent) for every commit that should not change `full`.
