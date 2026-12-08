# RISC-V MIE

This repository implements **Apple's Memory Integrity Enforcement** on a custom **RV32IM** core with **M/U privilege modes**. The goal is to replicate the hardware-level security primitives found in Apple silicon (M1/M2/M3) within the RISC-V ecosystem.

**Note:** We excluded features related to Apple's operating systems (like the XNU kernel), as our focus is on hardware primitives in a generic way.

## CPU

Custom RV32IM core simulated via Verilator. Stall-capable datapath for multi-cycle operations.

| Feature | Details |
| ------- | ------- |
| **ISA** | RV32IM + Zicsr + PAC (custom-0) + MTE (custom-1) + GXF (custom-2) |
| **Privilege** | M-mode + U-mode (trap entry/MRET, privilege enforcement) + orthogonal guarded (`G`) flag |
| **PMP** | 4 entries — TOR, NA4, NAPOT modes; lock bit; U-mode enforcement; APRR mask + SPRR remap overlay |
| **CSRs** | mstatus, mtvec, mepc, mcause, mtval, mscratch, pmpcfg0, pmpaddr0–3, pac_ia_key0–3, pac_da_key0–3, ktrr_base, ktrr_limit, ktrr_lock, mte_ctrl, mte_seed, mte_status, mte_fault_addr, aprr, sprr, gxf_vec, gxf_ret, gxf_ctrl, gxf_tvec, gxf_epc, gxf_cause, gxf_tval |
| **Memory** | 64 KiB IMEM + 64 KiB DMEM (Harvard) |
| **I/O** | UART (TX/RX via DPI-C) |

See [docs/architecture.md](docs/architecture.md) for the full architecture documentation.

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
