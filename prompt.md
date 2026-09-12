# Planning brief — RISC-V-MIE continuation

You are a CPU / hardware-security architect. This repo (`RISC-V-MIE`) reimplements
Apple's **Memory Integrity Enforcement** primitives on a custom **RV32IM** core.
Three primitives are done (PAC, PMP, KTRR); five remain (MTE, EMTE, APRR, GXF, SPRR).

**Your job is to *design and plan* the continuation — not to implement it.** Produce a
dependency-ordered roadmap plus a per-feature design spec detailed enough that a later
implementation pass is mechanical. Do not write RTL/tests to disk or commit anything.
Design-level artifacts are welcome and expected: CSR maps, instruction encodings, module
interface signatures, fault-priority placement, algorithms/pseudocode, test outlines.

Before planning, **read the actual source** — this brief summarizes it but the code is
ground truth:

- `docs/architecture.md` — the single source-of-truth doc (memory map, CSRs, traps, per-module notes). Read fully.
- `README.md` — feature status table (✅/❌) and the Apple-equivalent framing.
- `TODO.md` — the five remaining features.
- `src/rtl/` — `riscv_cpu.sv` (datapath, fault merge, result mux, stall), `csr_unit.sv` (CSR file + trap/MRET + lock logic), `controller.sv` (decoder), `pmp_unit.sv`, `qarma64.sv`, `alu.sv`, `reg_file.sv`, `Top.sv` (memory/UART/exit).
- `programs/pac_test/` and `programs/ktrr_test/` — the test idiom (C harness, `start.s` trap handler, `linker.ld`, `Makefile`).
- `programs/buffer_overflow/` — an existing attack-demo program; the demo idiom to extend.
- `docs/img/architecture.d2` — the datapath diagram source (D2 + ELK).

---

## 1. What exists today

**Core.** Single-cycle RV32IM + Zicsr, M/U privilege, Harvard (64 KiB IMEM + 64 KiB DMEM),
stall-capable datapath (one `stall` signal gates PC/regwrite/store/csr-write; today only
QARMA drives it for 13 cycles). Verilator sim, UART TX/RX via DPI-C, MMIO exit.

**Security primitives implemented:**
- **PAC** — QARMA-64-5 (`qarma64.sv`), custom-0 opcode `0x0B`, R-type: PACIA/PACDA/AUTIA/AUTDA. Keys in M-mode CSRs; runnable from U-mode. Auth fail → trap cause 18.
- **PMP** — 4 entries, TOR/NA4/NAPOT, lock bit (enforced on M-mode too), U-mode enforcement, first-match priority. Faults: cause 1 (fetch) / 5 (load) / 7 (store).
- **KTRR** — write-once lock of an IMEM byte range; post-lock stores into it trap (cause 24), CSRs freeze. Inline in `riscv_cpu.sv` (two comparators).

**Fault priority (current):** `instr fault (1) > controller trap > PAC auth (18) > KTRR (24) > load (5) > store (7)`, merged combinationally in `riscv_cpu.sv`.

---

## 2. Ground rules (decided — honor these)

1. **RISC-V-idiomatic mapping.** These are Apple/ARM features; map their *intent* onto clean
   RISC-V mechanisms (custom CSRs, custom opcodes, custom trap causes) as PMP/KTRR already do.
   Do **not** slavishly mirror Apple/ARM register layouts. Where a public spec exists and fits
   (e.g. the QARMA cipher for PAC, ARM's tag-per-granule model for MTE), borrow the concept, not
   the encoding.
2. **Every feature ships attack + defense.** Each primitive needs (a) a self-checking functional
   test in the existing `check()` idiom, and (b) an exploit demo showing it stopping a concrete
   attack (e.g. MTE catching a UAF/overflow, GXF isolating state). Model the demo on
   `programs/buffer_overflow/`.
3. **Refactor when it clearly helps** — keep existing tests green. Good candidates to *evaluate*:
   unify the permission/fault-check logic that PMP, KTRR, and MTE will all share; generalize the
   fault-merge/trap-priority chain so new causes slot in cleanly; factor a reusable
   region-match helper. Don't refactor for its own sake.
4. **Scope.** Security payload = the five features only (invent no extra primitives). Also plan the
   *enabling* work each feature actually needs:
   - **Core / priv-spec** additions where a feature depends on them (e.g. interrupts / `mie`/`mip`,
     `mtime`/timer, WFI, vectored `mtvec`, extra M-mode CSRs). Only add what a feature requires —
     justify each.
   - **Formal / assertions** — SVA properties on the security units, a golden-vector check for the
     crypto, and integration with `riscv-tests` / a conformance path where sensible.
   - A **local test suite / testbench** — a runner that builds every `programs/*`, runs it under
     Verilator, and turns pass/fail into a real exit code (today it's eyeballed from UART).
     **Local only — no GitHub Actions / CI.**

---

## 3. Hard technical constraints & resource inventory

Design within these; call out explicitly if a feature forces you past one.

- **ISA:** RV32 (32-bit), Harvard, physical addressing only — **no MMU/TLB/paging.** Permission
  enforcement is PMP-style region checks, not page tables. This matters for APRR/SPRR (Apple ties
  them to page-permission bits — you must find the RISC-V analog).
- **Memory map (fixed):** IMEM `0x0000_0000` (region = `addr[31:16]==0x0000`), DMEM `0x8000_0000`
  (`==0x8000`), UART `0x4000_0000`, exit `0x1000_0000`. DMEM is 64 KiB so a data pointer only needs
  `addr[15:0]`; bits `[30:16]` are effectively slack within a DMEM pointer. Relevant to any
  "tag-in-pointer" (top-byte-ignore) scheme for MTE — assess whether there are usable bits or
  whether tags need dedicated storage.
- **CSR addresses in use:** `0x300, 0x305, 0x340–0x343, 0x3A0, 0x3B0–0x3B3, 0x7C0–0x7CA`.
  Free machine custom-RW space: **`0x7CB–0x7FF`** (also `0xBC0–0xBFF`, `0xFC0–0xFFF`). Allocate new
  CSRs here and keep one contiguous, documented map.
- **Custom opcode space:** custom-0 `0x0B` is PAC. Free: **custom-1 `0x2B`, custom-2 `0x5B`,
  custom-3 `0x7B`.** Allocate new instructions (MTE tag ops, GXF enter/exit, etc.) from these.
- **Trap causes in use:** `1,2,3,5,7,8,11,18,24`. Pick new custom cause numbers that don't collide
  and place each precisely in the priority chain.
- **Test/host handshake (fixed convention):** trap handler in `start.s` stashes `mcause`→
  `0x8000_0100`, `mmode-return`→`0x8000_0104`, `mtval`→`0x8000_0108`, scratch→`0x8000_010C`.
  New tests reuse this.
- **Toolchain/build:** `riscv64-unknown-elf-gcc`, `-march=rv32im_zicsr -mabi=ilp32 -ffreestanding
  -nostdlib -Os -mno-relax`, `objcopy` → `imem.hex`/`dmem.hex`. Root `Makefile` selects `PROGRAM=`,
  copies hex into `sim/verilator/`, runs Verilator. Custom instrs are emitted via `.insn r`.

---

## 4. Style contract (the plan must produce work that looks like the repo)

- **SystemVerilog:** one module per file; `logic` only; `always_comb`/`always_ff`; snake_case;
  aligned declaration columns; explicit `localparam` for magic values; priority chains written out
  as `if/else if` with a one-line comment naming the order. Comments explain *why* and cross-
  reference the Apple equivalent and the spec section (see `qarma64.sv` header for the bar).
- **Docs:** terse, technical, table-first. `docs/architecture.md` is the canonical doc and each
  feature extends it with the same section shape KTRR/PAC use (CSR table, behavior, fault table,
  priority note). No marketing prose, no filler. Update the `docs/img/architecture.d2` diagram when
  the datapath changes.
- **Tests:** freestanding C, `print`/`print_hex` to UART, `check()`/`check_ne()` accumulating
  `pass_count`/`fail_count`, `return fail_count`. Per-program dir = `main.c` + `start.s` +
  `linker.ld` + `Makefile`. Custom ops via `.insn r`; CSRs via inline `csrr`/`csrw`. Drop-to-U-mode
  via the `mret` trick in `pac_test`.
- **Commits (for the later Opus phase — note in the plan):** short lowercase imperative, one feature
  per commit with its tests + doc, e.g. `PMP + tests + doc`, `PAC (QARMA cipher)`. **No
  Co-authored-by trailers.**

---

## 5. Features to design (frame the RISC-V mapping — these are the hard questions)

For each: resolve the RISC-V-idiomatic mapping, then produce the full spec (see §6). The bullets
below are the *open questions you must answer*, not answers.

### MTE — Memory Tagging
- Where do tags live? Dedicated tag RAM / shadow memory keyed by granule, vs. bits stuffed in the
  pointer (top-byte-ignore) — given RV32 + a 64 KiB DMEM, is there usable pointer slack (§3)?
- Tag granule size (ARM uses 16 B / 4-bit tag) — pick and justify for this core.
- Instruction set: analogs of ARM `IRG` (insert random tag), `ADDG`, `STG`/`ST2G` (set memory tag),
  `LDG` (load tag). Which custom opcode, what encodings, how does `reg_file`/datapath change?
- Tag check on load/store: how it merges into the fault chain, its cause code, `mtval` contents.
- Async vs sync check — MTE here = the async/lazy path; sync is EMTE (below). Define the boundary.
- Where's the RNG for `IRG`? (deterministic LFSR seeded from a CSR, to stay reproducible in sim.)

### EMTE — Enhanced MTE
- Synchronous, precise tag-check faults (trap on the faulting instruction, not deferred).
- Canonical / tag-of-tag validation — define what "canonical validation" means for this core.
- A mode CSR to select async (MTE) vs sync (EMTE) checking. Interaction with the stall path if a
  check needs an extra cycle.

### APRR — runtime permission tightening without TLB flush
- No TLB here. The RISC-V analog: an indexed remap table (CSR-held) that post-processes the R/W/X
  a region check produces, letting M-mode narrow its own effective permissions instantly.
- How does APRR compose with PMP? Does it gate PMP output, or is it a separate parallel check?
  Define precedence in the fault chain.
- What's the index — PMP entry number, a per-region attribute field, something new?

### GXF — guarded execution context
- A separate execution context walled off from the normal kernel: banked register/CSR state entered
  via a `genter`-style instruction and left via `gexit`, distinct from M/U traps.
- What state banks (GPR subset? dedicated CSRs? separate `mepc`/`mcause` equivalents)? How is entry
  gated (who may `genter`)? How does it interact with existing traps/MRET and privilege mode?
- Is this a new privilege sub-mode or an orthogonal flag? Justify the RISC-V modeling.

### SPRR — secure permission remapping
- Runtime remap of permission encodings, working *with* APRR. Define the division of labor: APRR =
  tighten effective perms, SPRR = remap the permission-bit meaning.
- In a PMP world (no page tables), what exactly gets remapped — the PMP cfg permission encoding via
  a lookup table? Specify the table, its CSR, and the composition order with PMP + APRR.

---

## 6. Deliverables (what to output)

Produce a written plan with these parts. Prefer the repo's terse table-first style.

1. **Roadmap.** Dependency-ordered phases with rationale. Recommend an implementation order across
   all features + cross-cutting work, and say *why* (what unblocks what — e.g. refactor the fault
   chain before adding MTE; add interrupts before EMTE-sync if needed).
2. **Refactor plan (phase 0).** The shared-infrastructure changes to land first (unified
   region-match / permission-check helper, generalized fault-priority chain, any `reg_file`/stall
   generalization). For each: what changes, why, how existing PAC/PMP/KTRR tests stay green.
3. **Per-feature spec** (one section each, MTE → EMTE → APRR → GXF → SPRR):
   - RISC-V mapping decision + one-paragraph justification.
   - New CSRs: address (from free space), fields, reset value, lock/write semantics.
   - New instructions: mnemonic, opcode/funct encoding, `.insn` form, datapath effect.
   - New modules / changes to existing modules (name the files and the interface signatures).
   - Fault: cause code, `mtval`, exact placement in the priority chain.
   - Interaction with already-implemented features (esp. PMP/PAC/KTRR and each other).
   - Test plan: functional test cases (in `check()` terms) + the attack-demo scenario.
   - Doc/diagram updates required (`docs/architecture.md` section shape, `architecture.d2` edits).
4. **Core / priv-spec additions** actually required, each tied to the feature that needs it. If a
   feature can be done without it, say so.
5. **Verification plan.** SVA assertions per security unit, crypto golden-vector check,
   `riscv-tests`/conformance integration, and the **local** test-runner design (how it builds every
   `programs/*`, runs Verilator, and yields a pass/fail exit code). No CI.
6. **Risks & decisions for me (Louis).** A short list of open choices where you need my input before
   implementation, each with your recommendation. Flag anything that strains a §3 constraint.

---

## 7. How to work

- Read the source first (§ top). Verify claims against the code, not just this brief.
- Think hardest about the *mapping* questions in §5 — that's the real design work; the plumbing
  follows. Where Apple's mechanism assumes paging/TLB (APRR/SPRR) or banked state (GXF), the
  interesting part is the honest RISC-V analog.
- State assumptions explicitly; keep the plan implementation-ready but at design altitude (no full
  RTL). The implementation happens later in a separate Opus pass.
- If a decision materially changes the architecture, surface it in §6.6 rather than silently picking.
