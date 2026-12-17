# RISC-V MIE

This repository implements **Apple's Memory Integrity Enforcement** on a custom **RV32IMAC** core with **M/U privilege modes**. The goal is to replicate the hardware-level security primitives found in Apple silicon (M1/M2/M3) within the RISC-V ecosystem.

**Note:** We excluded features related to Apple's operating systems (like the XNU kernel), as our focus is on hardware primitives in a generic way.

## CPU

Custom RV32IMAC core simulated via Verilator. One instruction per cycle; PAC (7 cycles) and MUL/DIV (2 / 9 cycles) stall the core, always for the same number of cycles.

![Overview](docs/img/overview.svg)

| Feature | Details |
| ------- | ------- |
| **ISA** | RV32IMAC + Zicsr + Zba/Zbb/Zbs + Zkr + Sdtrig + Zfinx + PAC (custom-0) + MTE (custom-1) + GXF (custom-2); each optional ([build your own core](#build-your-own-core)) |
| **Privilege** | M-mode + U-mode (trap entry/MRET, privilege enforcement) + orthogonal guarded (`G`) flag |
| **PMP** | 4 entries by default, up to 16 — TOR, NA4, NAPOT modes; lock bit; U-mode enforcement; APRR mask + SPRR remap overlay |
| **CSRs** | fflags, frm, fcsr, seed, mseccfg(h), tselect, tdata1–3, tinfo, tcontrol, mstatus, misa, mie, mip, mtvec, mcounteren, mcountinhibit, mcycle(h), minstret(h), cycle/time/instret(h), mepc, mcause, mtval, mscratch, pmpcfg0–3, pmpaddr0–15, pac_ia_key0–3, pac_da_key0–3, ktrr_base, ktrr_limit, ktrr_lock, mte_ctrl, mte_seed, mte_status, mte_fault_addr, aprr, aprr1–3, sprr, gxf_vec, gxf_ret, gxf_ctrl, gxf_tvec, gxf_epc, gxf_cause, gxf_tval |
| **Memory** | 64 KiB IMEM + 64 KiB DMEM (Harvard) |
| **I/O** | UART (TX/RX via DPI-C) |

See [docs/architecture.md](docs/architecture.md) for the full architecture documentation (diagrams for every feature).

## Quick start

Needs Verilator and a `riscv64-unknown-elf` toolchain.

```sh
make                                   # build + run programs/hello_world
make PROGRAM=programs/pmp_test         # run another program
make PROGRAM=programs/freertos_demo    # FreeRTOS: preemptive tasks, a queue, per-task MTE
make test                              # QARMA test vectors, riscv-tests, every program
make help                              # everything else (bench, synth, equiv, diagrams)
```

## Build your own core

Every security feature and the M extension is a parameter on `Top`, so the core can be built
with only what a design needs. A feature that is left out costs no gates: its opcodes and
CSRs trap as illegal instructions, and `misa` reports what is there.

![Configuration](docs/img/config.svg)

| Parameter | Default | Adds |
| --------- | ------- | ---- |
| `ENABLE_M` | 1 | MUL/DIV |
| `ENABLE_PAC` | 1 | pointer authentication (QARMA-64) |
| `ENABLE_KTRR` | 1 | the locked kernel-text range |
| `PMP_ENTRIES` | 4 | PMP entries (0 to 16) |
| `ENABLE_MTE` | 1 | memory tagging |
| `ENABLE_EMTE` | 1 | synchronous/strict tagging (needs MTE) |
| `ENABLE_APRR` | 1 | per-entry permission mask (needs PMP) |
| `ENABLE_SPRR` | 1 | permission remap (needs PMP) |
| `ENABLE_GXF` | 1 | guarded execution |
| `ENABLE_ZIFENCEI` | 1 | FENCE.I |
| `ENABLE_ZICNTR` | 1 | cycle/time/instret counters (U-mode access via `mcounteren`) |
| `ENABLE_IRQ` | 1 | machine interrupts (`mie`/`mip`, WFI) and the CLINT timer; the UART RX is the external interrupt |
| `ENABLE_A` | 1 | atomics: LR/SC and the AMOs (word forms, one cycle each) |
| `ENABLE_ZBA` | 1 | `sh1add`/`sh2add`/`sh3add` |
| `ENABLE_ZBB` | 1 | basic bit manipulation: `andn`/`orn`/`xnor`, `clz`/`ctz`/`cpop`, `min`/`max`(`u`), sign/zero extends, rotates, `orc.b`, `rev8` |
| `ENABLE_ZBS` | 1 | single-bit `bset`/`bclr`/`binv`/`bext` and their immediate forms |
| `ENABLE_C` | 1 | compressed instructions (Zca): 16-bit forms, IALIGN 16 |
| `ENABLE_ZKR` | 1 | entropy source: the `seed` CSR (SoC pins; Top has a simulation model), U-mode access via `mseccfg.USEED` |
| `ENABLE_SDTRIG` | 1 | two address triggers (Sdtrig, `mcontrol6`): execute/load/store breakpoints for M-mode debuggers; inert while G = 1 |
| `ENABLE_ZFINX` | 1 | single-precision floating point on the integer registers (Zfinx), `fcsr` banked across `genter` |

Ready-made profiles live in `configs/`. Size and depth from `make synth-top CONFIG=...` (2-input
gates and flops, the MTE tag RAM counted as flops; relative numbers, not a real library):

| Profile | Contents | Cells | Logic levels |
| ------- | -------- | ----: | -----------: |
| `full` | everything | 134,212 | 53 |
| `max` | everything, 16 PMP entries | 150,649 | 55 |
| `mcu` | RV32IM + Zifencei + Zicntr + interrupts, 4 PMP entries, KTRR | 42,690 | 39 |
| `rv32im` | RV32IM | 36,896 | 37 |
| `minimal` | RV32I + Zicsr, M/U modes | 15,726 | 36 |

C costs 13 levels: in a single-cycle core the decompressor sits in front of decode, so the
whole datapath waits for it. `full` without C is 40.

```sh
make test CONFIG=mcu        # the test suite on that build (programs that need more are skipped)
make test-configs           # every profile
make synth-top CONFIG=full,minimal
```

Your own profile is a `configs/<name>.cfg` with one `PARAMETER = value` per line.

## Security Features

| Status | Feature | Apple Equivalent | Purpose |
| :---:  | ------- | ---------------- | ------- |
| ✅ | **PAC** | Pointer Auth | Signs pointers with QARMA-64-5 to kill ROP/JOP. 7-cycle latency (two cipher rounds per cycle). KAT-verified against the published test vector. |
| ✅ | **APRR** | APRR | Lets the kernel tighten its own permissions (e.g. make pages RO) without TLB flushes. |
| ✅ | **GXF** | GXF / Guarded Mode | Call-gated context walling guarded CSRs off from the kernel; guarded exceptions self-handle (own vector `gxf_tvec` + `gret`), so even a compromised kernel can't observe or redirect guarded execution. |
| ✅ | **PMP** | — | 4 hardware entries enforce R/W/X per region. M-mode configures, U-mode is restricted. Lock bit applies to M-mode too. |
| ✅ | **KTRR** | KTRR / KIP | Locks a physical memory range as immutable post-boot. Not even M-mode can write to it. |
| ✅ | **SPRR** | SPRR | Remaps page table permission bits at runtime. Works with APRR for fine-grained control. |
| ✅ | **MTE** | Memory Tagging | Tags memory and pointers with "colors" to catch UAF and buffer overflows. Async (sticky-status) mode. |
| ✅ | **EMTE** | *Enhanced MTE* | Extends MTE with synchronous tag checks and canonical validation (poison tag, strict mode). |
