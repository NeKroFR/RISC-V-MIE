# CONVENTIONS — shared constants & idioms

The stable facts every phase references. Keep this in sync when a phase lands new CSRs/causes.
Centralize the localparams in `src/rtl/mie_pkg.sv` (Phase 0.3) and cite section numbers here.

## Memory map (fixed — do not change)

| Address | Size | Region decode | Use |
|---|---|---|---|
| `0x0000_0000` | 64 KiB | `addr[31:16]==0x0000` | IMEM (rw, KTRR-lockable) |
| `0x1000_0000` | 4 B | `addr==EXIT_ADDR` | EXIT (write = return code, ends sim) |
| `0x4000_0000` | 4 B | `addr==UART_ADDR` | UART data (TX/RX) |
| `0x4000_0004` | 4 B | `addr==UART_LSR` | UART status |
| `0x8000_0000` | 64 KiB | `addr[31:16]==0x8000` | DMEM (rw) |

DMEM pointers use `addr[15:0]`; **bits [27:24] are slack** (0 in every canonical address of
the fixed map) → used as the MTE pointer tag, stripped before decode.

## CSR map

Existing (do not move): `0x300 0x305 0x340–0x343 0x3A0 0x3B0–0x3B3 0x7C0–0x7CA`.
Free machine custom-RW: **`0x7CB–0x7FF`**, `0xBC0–0xBFF`, `0xFC0–0xFFF`.

Planned allocations (contiguous from `0x7CB`):

| Addr | Name | Phase | Fields |
|---|---|---|---|
| 0x7CB | mte_ctrl | 1/2 | b0 EN, b1 SYNC, b2 STRICT, b3 STG_EN |
| 0x7CC | mte_seed | 1 | 32-b LFSR state (IRG RNG) |
| 0x7CD | mte_status | 1 | b0 async fault sticky, b1 was-store (HW-set, SW clear-only) |
| 0x7CE | mte_fault_addr | 1 | first async faulting (stripped) addr |
| 0x7CF | aprr | 3 | b[11:0]=4×{X,W,R} mask, b31 LOCK |
| 0x7D0 | sprr | 4 | b[23:0]=8×{X,W,R} LUT, b30 LOCK, b31 EN |
| 0x7D1 | gxf_vec | 5 | guarded entry vector (call gate), frozen after PROTECT |
| 0x7D2 | gxf_ret | 5 | saved {PC,priv} (genter-written, gexit-read; HW-only, no SW write — A1) |
| 0x7D3 | gxf_ctrl | 5 | b0 G (ro), b1 PROTECT (write-once), b2 trap_in_guard, b3 GT (ro) |
| 0x7D4 | gxf_tvec | 6 | guarded trap vector, frozen after PROTECT (A1) |
| 0x7D5 | gxf_epc | 6 | guarded exception PC (HW-written, guarded-writable to skip) |
| 0x7D6 | gxf_cause | 6 | guarded exception cause (HW-written, SW read-only) |
| 0x7D7 | gxf_tval | 6 | guarded exception value (HW-written, SW read-only) |

`0x7D2` (`gxf_ret`) and `0x7D4–0x7D7` are guarded-only (access from `G=0` after PROTECT is illegal). Free custom-RW
now starts at `0x7D8`.

## Trap causes

In use: `0 1 2 3 4 5 6 7 8 11 18 24 25 26 27`. Standard causes `0/4/6` (instruction- and
load/store-address-misaligned) are enforced (audit F8/F9). Custom exception range `24–31` is
RISC-V "designated for custom use".

| Code | Cause | Phase |
|---|---|---|
| 24 | KTRR store fault | done |
| 25 | MTE/EMTE synchronous tag fault | 2 |
| 26 | APRR/SPRR permission-overlay fault | 3/4 |
| 27 | GXF nested-guarded (double) fault — terminal | 6 |

GXF misuse (genter-from-U or -while-G, gexit-without-G, gret-without-GT, guarded-CSR access
when locked) reuses illegal=2 (routed to the guarded vector if it happens while `G=1`).
All causes ≤31 → `trap_cause_merged` stays `[4:0]`, `mcause={27'b0,cause}` unchanged.

## Custom opcodes

| Opcode | Space | Use | Phase |
|---|---|---|---|
| `0x0B` | custom-0 | PAC (PACIA/PACDA/AUTIA/AUTDA) | done |
| `0x2B` | custom-1 | MTE (IRG/STG/LDG) | 1 |
| `0x5B` | custom-2 | GXF (genter/gexit/gret) | 5/6 |
| `0x7B` | custom-3 | free (APRR/SPRR are CSR-only) | — |

R-type `.insn r opcode, funct3, funct7, rd, rs1, rs2`. Pin operands with explicit `mv` to
`a0/a1/a2` (see `programs/pac_test/main.c` `do_pacia`).

## result_src mux (widen to 4 bits in Phase 0.5)

| Value | Source |
|---|---|
| 0000 | ALU result |
| 0001 | Load value |
| 0010 | PC+4 (JAL/JALR link) |
| 0011 | PC+imm (AUIPC) |
| 0100 | Immediate (LUI) |
| 0101 | CSR read |
| 0110 | PAC (qarma[31:0]) |
| 0111 | MTE IRG result *(new, Phase 1)* |
| 1000 | MTE LDG result *(new, Phase 1)* |
| 1001 | RV32M result (iterative `muldiv_unit`) |

## Fault priority chain (as implemented, `riscv_cpu.sv`)

Highest → lowest; named tier conditions `f_*` + cumulative `hi*` feed both the merge and
the full-ladder SVA (audit B2). The merge is a flat one-hot priority encoder: tier k wins as
`s_k = f_k & ~hi_{k-1}`, and the cause is an AND-OR select over the `s_k` (perf C1; same
function as the original if/else ladder, proven by `make equiv`). `trap_val` is selected from
the four early tiers only (perf C8): it is latched only on `exc_valid`, and every data tier
reports the address, so "no early tier fired" means the address; its no-exception value is a
don't-care. Standard misalignment tiers 0/4/6 (F8/F9)
were added after the original Phase-0.4 target; STG participates in the store tier (A2).

```
1  instr fetch (pmp_instr_fault | out-of-IMEM) .. cause 1
2  instr-addr-misaligned ....................... cause 0    (F9)
3  controller trap / illegal (GXF misuse here) . cause 2/3/8/11
4  pac_auth_fail ............................... cause 18
5  load-addr-misaligned ........................ cause 4    (F8)
6  store-addr-misaligned ....................... cause 6    (F8)
7  ktrr_fault .................................. cause 24
8  pmp_load_fault  (SPRR/APRR-aware) ........... load →(overlay?26:5)
9  pmp_store_fault (SPRR/APRR-aware; incl STG) . store→(overlay?26:7)
10 mte_sync_fault .............................. cause 25   [EMTE]
```

A trap taken while `G=1` (except a nested one, cause 27) is re-routed to the guarded vector
`gxf_tvec` instead of `mtvec`, and trap entry is gated by `~stall` (B1) — both in `csr_unit`.

`trap_val`: cause 0→target PC; 1→PC; 4/5/6/7/24/25/26→faulting (stripped) data addr;
18→rs1 pointer; 27→underlying faulting value; else 0.

## Test/host handshake (fixed — reuse in every new test)

`start.s` trap handler stashes: `mcause`→`0x8000_0100`, mmode-return→`0x8000_0104`,
`mtval`→`0x8000_0108`, scratch→`0x8000_010C`. C reads them as volatile pointers.
Drop-to-U-mode via the `mret` trick (`programs/pac_test/main.c drop_to_umode`).

## Build & test commands

```
make PROGRAM=programs/<name> sim   # build + run one program interactively (UART on stdio)
make test                          # run all self-checking programs, exit 0 iff all pass
make test T=<name>                 # run one self-checking program
make test CONFIG=<profile>         # the same on another core configuration (configs/*.cfg)
make test-configs                  # make test on every profile
make synth-check                   # depth/cells of every profile vs scripts/synth_baseline.txt
make equiv-configs [REF=<rev>]     # make equiv on every profile
make config-sweep                  # config_test on every one-feature-off build, and all-off
make bench                         # cycle-count regression vs scripts/bench_baseline.txt, >5% fails
make bench-regen                   # regenerate the baseline (only for an intentional cycle-count change)
```

CI (`.github/workflows/ci.yml`) runs `make test` then `make bench` on every push/PR — same commands as local.

The main Verilator build (`sim/verilator/Makefile`) compiles with `--assert`, so the SVA
properties embedded in `mte_unit.sv`/`pmp_unit.sv`/`csr_unit.sv`/`riscv_cpu.sv` (§ Phase
V.2) are checked on every `make test`/`make bench` run automatically — a violation aborts
the sim, which the runner reports as a build/no-EXIT failure. No separate flag needed.

The QARMA-64 known-answer test (`sim/verilator/kat/`) is part of the `make test` gate
(`scripts/run_tests.sh` runs it first) — run it alone with `make test T=qarma64_kat` or
`make -C sim/verilator/kat run`.

The muldiv differential test (`sim/verilator/muldiv/`) runs next: `muldiv_unit` against a C
model of RV32M (2.7M ops, about 30 s), including the exact documented latency of every op. Run
it alone with `make test T=muldiv_ref`, or longer with `make -C sim/verilator/muldiv run
N=3000000`. A latency change must update `MUL_LAT`/`DIV_LAT` in its Makefile.

`sim/verilator/pmp/` does the same for `pmp_unit` (`make test T=pmp_ref`): 300k random
vectors at each match-tree size (NP = 4, 8, 16) against a C model of first match, SPRR, APRR,
the lock/M-mode rule and the raw-vs-overlay split (and the second, high-half fetch check that
C builds use), with the unit's own SVAs on.

`sim/verilator/rvc/` checks the Zca decompressor exhaustively (`make test T=rvc_ref`, builds
with C): every 16-bit encoding, against the GNU disassembler (`scripts/rvc_check.py`). A legal
one must expand to a 32-bit word objdump prints the same way; anything else (0x0000, reserved,
F/D, RV32 `shamt[5]`) must raise `illegal`.

The core is configurable (`ENABLE_*`, `PMP_ENTRIES` on `Top`; devdocs/phases/phase-v2-1-config.md).
`programs/config_test` checks that the build is what software sees: a built-in feature's
opcodes and CSRs run, a built-out one's trap illegal (cause 2). It takes the configuration as
`CFG_*` defines (`CFG_CFLAGS`, default the full core), so `make test` runs it on `full`;
`make config-sweep` (`scripts/config_sweep.sh`) builds the sim once per configuration
(`VPARAMS="-G..."`, its own `OBJ_DIR`) and runs it on each. Change a feature's off path, run it.

Profiles (`configs/<name>.cfg`: full, minimal, rv32im, mcu) are read by `scripts/config.py`
only. `CONFIG=<profile>` works on `make test` (model with the profile's parameters, programs
for its `-march` with `CFG_*` defines, `requires` skips, KAT only with PAC, muldiv test and the
rv32um riscv-tests only with M), `make synth-top` (depth + cells per profile, comma list) and
`make equiv` (proves that configuration; both sides get its `chparam`). `make test-configs`
runs the suite on every profile.

Toolchain (programs/common.mk; `-march` is `rv32i_zicsr` on a profile without M, libgcc linked
for soft multiply): `riscv64-unknown-elf-gcc -march=rv32im_zicsr -mabi=ilp32 -ffreestanding -nostdlib
-Os -mno-relax`; `objcopy -O verilog` → `imem.hex`/`dmem.hex`. Verilator 5.020.

## Test program idiom (per `programs/<name>/`)

Files: `main.c` + `start.s` + `linker.ld` + `Makefile` (copy from `pac_test`, change `TARGET`;
the build itself is `programs/common.mk`) + `requires` if it needs optional features: the
feature tokens (`m pac ktrr mte emte aprr sprr gxf`, `pmpN` = at least N PMP entries) a
configuration must have for the program to run; without them `make test CONFIG=...` SKIPs it
and says why.
`main()`:
- `print`/`print_hex` to UART; `check(name, got, exp)` / `check_ne(name, a, b)` accumulate
  `pass_count`/`fail_count`; end with the `N passed, M failed` summary; `return fail_count`.
- A program that prints `passed, ` and returns 0 is auto-added to the `make test` gate.
- Attack demos may loop / read stdin — they are SKIPped by the gate (model on `programs/buffer_overflow`).
- UART input for a gated program: put it in `programs/<name>/stdin.txt` (the test and bench
  runners feed it to the sim; otherwise stdin is empty). Wait for RX with a bounded loop.
- DMEM `0x80000000-0x800003FF` is reserved by `linker.ld` for fixed-address test words: the trap
  mailbox `start.s` writes (`0x80000100` mcause, `0x104` M-mode return, `0x108` mtval, `0x10C`)
  and scratch targets like `0x80000200`. Program data starts at `0x80000400`.
- Compressed code: on a build with C, programs are compiled with `c` in `-march`, so a trapping
  instruction may be 2 bytes. A handler that resumes after it must skip its length (read its
  low two bits); `start.s` does under `.if RVC` (`common.mk` defines `RVC`). A table of jumps
  that must stay 4 bytes each needs `.option norvc`. A program that reads its own instruction
  words as 32-bit encodings sets `NO_RVC := 1` in its Makefile (`fencei_test`).

## Style contract (SystemVerilog)

One module per file; `logic` only; `always_comb`/`always_ff`; snake_case; aligned decl columns;
`localparam` for magic values; priority chains as `if/else if` with a one-line order comment (exception: the fault merge
is a one-hot AND-OR encoder for timing, see § Fault priority chain).
Comments explain *why* and cite the Apple equivalent + spec section (see `qarma64.sv` header for the bar).
Docs: terse, table-first; each feature extends `docs/architecture.md` with the KTRR/PAC section
shape (CSR table, behavior, fault table, priority note) and updates `docs/img/architecture.d2`.
