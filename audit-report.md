# RISC-V-MIE — external audit report (pass 2)

Date: 2026-09-12. Auditor: cold external review, RTL + tests + docs as ground truth.
Scope: the eight MIE primitives (PAC, PMP, KTRR, MTE, EMTE, APRR, SPRR, GXF) on the
RV32IM core, after the first audit's F1–F12 fixes (`da4b013`). Method: re-derive each
primitive's intended guarantee from the phase specs and external references, then check the
RTL against that — not against the repo's own comments or against what the tests happen to
assert. `make test` passing is treated as necessary, not sufficient.

This is a **second, independent** pass. The first `audit-report.md` was never committed and
is lost; its findings survive only in `devdocs/STATE.md`'s 2026-09-12 decision-log entry.
This report supersedes it and does not assume its conclusions.

> Note on process: this pass did **not** modify RTL, tests, or devdocs (per the audit
> brief). Line references are to the tree at `da4b013`. Nothing here was reproduced under
> synthesis; timing claims are flagged as unverified.

---

## Executive summary

**What is genuinely solid.**
- The F1–F12 base-ISA/hardening fixes are real and correctly implemented: `mstatus.MPG` is
  hardware-only (`csr_unit.sv:243`), `mtvec.MODE`/`mstatus.MPP` are WARL, unimplemented CSRs
  trap (`mie_pkg.sv:47`), misalignment (0/4/6) and fetch-region (1) faults exist with a
  distinct `exc_valid` bit, and illegal shift/`funct7` encodings are rejected.
- QARMA-64 is now **byte-exact** against the paper vector *and* a third-party reference — the
  original class of bug (self-consistency masquerading as correctness) is closed for the cipher.
- The permission stack (PMP → SPRR remap → APRR mask) is sound and **monotone by
  construction**: SPRR's remap is AND-ed with the raw code (`pmp_unit.sv:137`), APRR is
  AND-only, and both properties are asserted (`pmp_unit.sv:204`, `csr_unit.sv:337`). The
  "SPRR/APRR can only ever drop permission" invariant the demos never test is enforced in RTL
  and SVA. Likewise every one-way lock (KTRR, APRR LOCK, SPRR LOCK, GXF PROTECT, `gxf_vec`
  freeze) is write-once/monotone **and** SVA-guarded (`csr_unit.sv:332–343`).
- The naive GXF bypasses (`csrw mstatus` to forge MPG; clearing PROTECT) are closed in RTL:
  MPG is preserved on software writes and PROTECT is write-once (`csr_unit.sv:306`).

**What is not solid.**
- **A1 (High):** GXF's stated guarantee — "even a compromised kernel can't touch guarded
  state" — is *not* fully delivered. F1 closed the MPG-forge, but the **trap-from-guard
  resume path** is an open seam: a compromised plain-M trap handler can rewrite `mepc` (or
  `gxf_ret`) and re-enter guarded mode (`G=1`) at an attacker-chosen PC, reaching every
  guarded CSR. This is a live sibling of the documented-but-unfixed `gxf_ret` gap.
- **A2 (Medium):** `STG` is neither privilege- nor permission-checked, so the tag layer that
  MTE/EMTE detection rests on is not itself access-controlled.
- **A3 (Medium):** the tag-0 wildcard means default EMTE (`STRICT=0`) is bypassable by any
  tag-0 pointer.
- **B1 (Low–Med):** trap entry is not gated by `~stall`, corrupting `mstatus` on a fetch
  fault that coincides with a PAC/AUT stall.
- **Test net:** several suites are weaker than their claims — `trap_test` cannot fail,
  `buffer_overflow` wires in no primitive, no test trips two primitives at once, and the
  landed SVA is a subset of what `phase-V-verification.md` enumerated.

Confidence is High for every RTL-level finding below unless stated otherwise; the timing
finding (B3) is explicitly unverifiable in this environment.

---

## Track A — completeness & correctness, per primitive

### A1 — GXF: compromised kernel regains guarded execution via the trap-from-guard window  **[High]**

**Guarantee claimed** (`docs/architecture.md` §GXF, `README`): guarded-only state (PAC keys,
KTRR lock, PMP config, APRR/SPRR, MTE control) is walled off so *even a compromised M-mode
kernel* cannot touch it once `PROTECT` is set. F1 hardened this by making `mstatus.MPG`
hardware-only.

**Defect.** The only ways to raise `G` are `genter` (lands at the frozen `gxf_vec`) and an
`MRET` that restores `G` from `MPG`. `MPG` is set *only* by the hardware trap-from-guarded
path (`csr_unit.sv:205,210`) — good. **But when guarded code takes a legitimate trap, control
lands in a plain-M handler with `MPG=1`, and that handler controls both `mepc` and the eventual
return:**

- `mepc` is an ordinary M-mode-writable CSR (`csr_unit.sv:252`, unconditional).
- `MRET` does `G ← mstatus.MPG` and `PC ← mepc` (`csr_unit.sv:213`; `trap_pc=mepc`,
  `csr_unit.sv:321`).

So a compromised handler, entered on any trap-from-guard, can `csrw mepc, <attacker_pc>` then
`mret`, resuming **`G=1` at an arbitrary PC** with full access to every guarded CSR. Nothing
consults the `gxf_trap_in_guard` sticky bit to constrain the resume; it is advisory only.

The documented `gxf_ret` seam is the same window from the other side: `gxf_ret` is written
unconditionally (`csr_unit.sv:304`) and is **not** in `is_guarded_csr()` (`mie_pkg.sv:61–70`),
so the same handler can redirect where a subsequent `gexit` returns.

**Concrete sequence.**
1. Secure boot: guarded stub sets PAC keys, `PROTECT=1`. Kernel later compromised (GXF's own
   threat model).
2. Guarded code is invoked (`genter`), and at some point takes a legitimate trap — an `ECALL`
   to the kernel, or any fault. This is a **designed, tested** path (`gxf_test[5]` exercises
   exactly a trap-in-guard + resume). Now: `MPG=1`, `G=0`, plain-M handler running.
3. Handler executes `csrw mepc, evil_gadget; mret`. Result: `G=1`, `PC=evil_gadget`, priv=M.
4. `evil_gadget` runs guarded: `csrr t0, 0x7C0` reads a PAC key; `csrw ktrr_lock…`; etc.

**Impact.** Full defeat of GXF containment, i.e. the primitive's entire purpose. **Severity
High.** Precondition: guarded code must take ≥1 trap while `G=1` — which the trap-in-guard
feature explicitly supports and `gxf_test` demonstrates, so this is not an exotic corner.

**Fix options** (design, not prescribed here): on an `MRET` that restores `G=1` (MPG was set),
force the resume target to a fixed/validated location rather than raw `mepc` (e.g. re-enter at
`gxf_vec`, or a dedicated guarded-trap-return vector), **or** save/restore the guarded return
site in hardware-protected state that plain-M cannot write, **or** add `gxf_ret` *and* the
guarded `mepc`-equivalent to the protected set with a hardware bypass for the auto-writes.
Whatever the choice, the invariant to establish and assert is: *plain-M code can never choose
the PC at which `G` next becomes 1.*

---

### A2 — MTE: `STG` has no privilege or permission check  **[Medium]**

**Expected** (ARM MTE): `STG`/`ST2G` require write access to the granule; setting a tag is a
memory-mutating operation gated by the same permissions as a store.

**Defect.** Custom-1 ops (`IRG`/`STG`/`LDG`) are decoded with **no `priv_mode` check**
(`controller.sv:145–160`), and `STG` writes the tag RAM gated only by `stg_en & in_dmem &
~stall & ~trap_taken` (`mte_unit.sv:63–66`) — it never consults PMP/APRR/SPRR or privilege.
`STG` sets `is_store=0`, so it also does not travel the store fault path.

**Impact.** Any code that can issue `STG` (including U-mode, gated only by the *global*
`mte_ctrl.STG_EN`) can recolor — or clear the poison on — **any** DMEM granule, including one
it has no write permission to. It cannot thereby *write* the data (the real access still goes
through PMP), but it can neutralise the tag on a granule and then perform a *read* it is
PMP-permitted to do but which MTE/EMTE should have flagged (e.g. a stale/freed object). The
detection guarantee EMTE advertises ("catch UAF"; README calls EMTE a security feature) is
therefore only as strong as "the attacker cannot run one `STG`." For a within-process
mitigation that is defensible; for the inter-domain framing the docs imply, it is not.
**Severity Medium** (detection bypass, not a direct memory-write escalation).

**Fix options.** Route `STG` through the PMP/overlay write-permission check for `strip(rs1)`
(fault if not writable), and decide explicitly whether tag ops are U-mode-legal at all.

---

### A3 — MTE/EMTE: tag-0 wildcard makes default sync mode bypassable  **[Medium]**

**Defect (inherent to the model, worth stating as a security limit).** A pointer whose tag
nibble is 0 never mismatches unless `STRICT` is set or the granule is poisoned
(`mte_unit.sv:54–57`, `ptr_tag != 4'h0`). In the default EMTE config (`SYNC=1, STRICT=0`) an
attacker who can force a pointer's `[27:24]` to zero — or simply uses an un-`IRG`'d raw
pointer — dereferences any colored granule with no fault.

**Evidence it's untested as an attack.** `mte_test[7]` and `emte_test[4a]` only *confirm* tag-0
wildcarding as a feature; only `emte_test[3]` (poison) and `[4b]` (STRICT) close it, and no
attack demo ever forces a pointer's tag to 0 or frees a granule to tag 0
(`mte_uaf`/`emte_uaf` recolor to 1/2 only). So the security claim rests on two unstated
preconditions: `STRICT=1` *and* the program never handing out tag-0 pointers to tagged memory.

**Impact/recommendation.** Real but bounded and partly documented. Recommend: make `STRICT`
the documented default for the security claim; state the tag-0 precondition in
`docs/architecture.md` §MTE explicitly; add an attack demo that zeroes a pointer's tag and
shows EMTE catching it *only* under STRICT. **Severity Medium (mostly informational).**

---

### A4 — MTE: poison/STRICT are active in async mode too (doc/RTL mismatch)  **[Low]**

`match_fail` (poison `0xF` and STRICT) is computed identically for async and sync, then routed
by `sync` (`mte_unit.sv:54–60`). So `mte_ctrl.STRICT` / a poisoned granule also set the async
sticky bit — but `docs/architecture.md` frames poison/STRICT as **EMTE (sync) canonical
validation**. Behaviour is *stricter*, not weaker, so this is a documentation/RTL alignment
issue, not a hole. Either document that poison/STRICT apply in both modes, or gate them on
`sync`. **Severity Low.**

---

### A5 — PAC: correct cipher, but a thin and advisory construction  **[Info]**

Not bugs; margin notes now that the cipher itself is KAT-clean.
- The 32-bit MAC is carried in a **separate register** (`AUTIA` compares `PAC(rs1,rs2)` against
  `reg[rd]`, `riscv_cpu.sv:83`), not packed into the pointer. Nothing in hardware forces an
  `AUT` before a dereference — PAC here is advisory; security depends on software inserting
  `AUT`. Same as ARM in practice, but worth stating: an attacker who can drop the `AUT` isn't
  stopped by hardware.
- The KAT vets a **single** vector (`sim/verilator/kat/qarma64_tb.sv`). One vector can miss a
  bug that doesn't perturb that plaintext/key/tweak. Recommend ≥2 vectors with distinct
  key/tweak (matches STATE.md's own "F6" note that a second vector is a test-widening).
- `pac_test` never attempts a **forgery, modifier-substitution (`sign(P,m1)` vs `auth …,m2`),
  or cross-key** authentication — it cannot distinguish a real MAC from `ptr^mod^key`. The KAT
  covers the cipher; the *AUT binding* to key/modifier is untested. Add these (they should
  pass, but they're the property that matters).

---

## Track B — cross-cutting

### B1 — Trap entry is not gated by `~stall`; a fetch fault on a PAC/AUT instruction corrupts `mstatus`  **[Low–Medium]**

`stall = is_pac & ~qarma_valid` (`riscv_cpu.sv:87`) freezes the PC (`:98`), and `csr_write`,
register write and the store path are all gated by `~stall`. **Trap entry is not.** `csr_unit`
has no `stall` input; its trap-entry block runs whenever `exc_valid` (`csr_unit.sv:198`).

If a PAC/AUT instruction sits at a PC that raises `pmp_instr_fault`/`fetch_region_fault`/
`instr_addr_misaligned`, then for each of the ~14 stall cycles: `exc_valid=1`, but PC is
frozen by `stall`, so the redirect to `mtvec` cannot happen until QARMA finishes. Meanwhile the
trap-entry block re-fires every cycle: after the first cycle `priv=M`, so `MPP<=M` (was U), and
`MPIE<=MIE=0` — `mstatus.MPP`/`MPIE` are clobbered before the trap is even delivered. `mepc`
re-latches the same (frozen) PC harmlessly. The trap *does* eventually deliver (PC moves when
`stall` drops), but with corrupted `mstatus`.

Reachability is narrow (a PAC instruction in a fetch-denied/misaligned location), hence Low–Med,
but it's a real correctness defect and a latent trap-atomicity hole. **Fix:** qualify the
trap-entry block (and `trap_taken`'s effect) with `~stall`, so no architectural state changes
mid-stall. Add an SVA: no CSR/priv state update while `stall`.

### B2 — Landed SVA is a subset of the phase-V spec  **[Low, verification]**

`phase-V-verification.md` enumerated, for the fault chain, **"at most one nonzero cause"** and
**"if a higher-priority fault asserts, merged == it."** Only the second, and only for the top
tier, landed (`riscv_cpu.sv:476`). The full mutual-exclusion / ordering ladder is unasserted —
exactly the property a combined-fault refactor could silently break, and no *program* tests
combined faults either (Track-T below). Also spec'd but not obviously landed: MTE
"sync mismatch ⇒ fault same cycle" as a positive property (only the async-never-sync direction
is asserted, `mte_unit.sv:104`). Recommend landing the enumerated set; the invariants are cheap
and this is a security core.

### B3 — Combinational depth / never synthesized  **[Info, unverified]**

Per-cycle a data access now chains `alu_result → tag strip → PMP match (TOR/NAPOT compare ×4) →
SPRR LUT index+AND → APRR mask → fault merge → CSR write`, and PAC runs a 64-bit QARMA round
combinationally between register stages. This has only ever been behaviourally simulated. On
real silicon or an FPGA this is a plausible critical path; I cannot quantify it here. Flag for a
synthesis/timing pass before any "hardware" claim. The single-cycle+stall choice still looks
right for a teaching/security core (Track C), but depth — not cycle count — is now the binding
constraint.

### B4 — Conformance coverage: 10 of ~48 riscv-tests  **[Low]**

The vendored subset (`programs/riscv-tests/`) covers add/addi/beq/lw/sw/lui/jal/simple + mul/div.
Not covered and relevant to code this core implements idiosyncratically: `MULHU`/`MULHSU`
(`mul_test` also omits them), the full misaligned-access matrix and `ma_data`/`ma_addr` beyond
what F8/F9 added, and the branch/`jalr` target-misalign cases. Widen toward the arithmetic and
memory-ordering tests, not more of the same.

### B5 — `tag_ram` has no reset  **[Info]**

`tag_ram` (`mte_unit.sv:40`) is never reset; initial contents are simulator-dependent. Benign
today because MTE is off at reset and software is expected to `STG` before relying on tags, but
on a target with random SRAM init this would spuriously fault. Note it, or zero-init.

---

## Track T — test-suite integrity (the QARMA pattern, generalized)

These don't break the RTL, but they mean `make test` green is weaker evidence than it looks —
the same failure mode that hid the QARMA bug for the project's life.

| ID | Finding | Sev |
|----|---------|-----|
| T1 | `trap_test/main.c` uses raw `if/print`, not `check()`, and `return 0` unconditionally — **it can never fail.** | Med |
| T2 | `buffer_overflow` wires in **no primitive**: it overflows a function pointer and calls it, with no PAC-signed "after" that catches it (`mcause==18`) and no pass/fail. It's the "before" with no "after." | Med |
| T3 | **No combined-fault test anywhere** — nothing trips two primitives on one access to pin the priority ladder (5/7 vs 24 vs 25/26). Pairs the B2 SVA gap. | Med |
| T4 | `pac_test` never attempts forgery / modifier-substitution / cross-key auth (see A5) — cannot distinguish a MAC from XOR. | Med |
| T5 | GXF negative bypasses untested: no MPG-forge attempt, no `gxf_ret`/`mepc` redirect, no PROTECT-clear attempt (`gxf_ppl` tries only naive direct `csrw`). MPG-forge & PROTECT-clear are closed in RTL; **A1's redirect is not** — and no test would catch a regression of any of them. | Med |
| T6 | APRR/SPRR monotonicity ("overlay can only *drop* permission") tested only in the safe direction; the widening/upgrade attempt (W^X, X-on-data) is never issued. Closed in RTL+SVA, but the demo doesn't show it. | Low |
| T7 | No MTE tag-survival-across-arithmetic test, and no tag-0-evasion attack demo (A3). PMP lock: no negative control that an *unlocked* entry doesn't bind M-mode; `pmpcfg` immutability-after-lock untested. | Low |

---

## Track C — architecture

- **C1 — single-cycle + stall still holds.** All eight primitives are synchronous; no
  interrupt/timer is required by any of them, so the "no `mie`/`mip`/`mtvec`-vectored delivery"
  simplification is honest. The one thing straining is *combinational depth* (B3), not the
  microarchitecture choice. Keep single-cycle; budget a timing pass.
- **C2 — address space is still roomy.** Custom-3 (`0x7B`) is free; CSR `0x7D4–0x7FF`,
  `0xBC0–0xBFF`, `0xFC0–0xFFF` are free; causes ≤26 leave the 5-bit merged bus with headroom.
  No corner has been painted. A *second hart* or a *real MMU* would break the fixed-map and
  single-`stall` assumptions, but nothing plausible in the current scope needs them.
- **C3 — the ambiguity policy is the wrong default for a security core.** `LOOP.md` optimises
  for the loop never stalling: pick a default, log it, continue; escalate only on a §3 hard
  constraint. The **SPRR-widening bug (F2)** is the proof this is unsafe: the phase-4 spec
  literally said `remapped = EN ? lut[raw] : raw` — no AND with the raw code — so the
  autonomous default shipped a permission-*amplification* bug that a later audit had to close.
  A silently-chosen default that can *widen authority* is worse than stopping to ask.
  **Recommendation:** carve out a class — anything that composes permissions, weakens a lock,
  or can turn a deny into an allow — and make it *escalate*, not default, even though it isn't a
  §3 constraint. A1 is arguably a second instance (the trap-resume seam was "known simplification,
  not fixed" rather than escalated).
- **C4 — over/under-built.** Appropriately built: the byte-exact QARMA and the AND-only overlay
  invariants with SVA are the right level of rigor. Over-built relative to the demo goal:
  nothing egregious (8-entry SPRR LUT + APRR + separate cause 26 is more than the demo strictly
  needs, but it's legible and cheap — leave it). **Under-built:** the GXF wall (A1), STG access
  control (A2), and the test net (Track T) are the honest gaps.

---

## Fix-first list (one week)

Ranked by security impact × reachability.

1. **A1 — close the GXF trap-resume seam.** Constrain the PC at which `G` next becomes 1 so
   plain-M can't choose it (fix options in A1). This is the only finding that defeats a
   primitive's core guarantee. Add the negative test (T5) and an SVA.
2. **B1 — gate trap entry / architectural state by `~stall`.** Small, self-contained, closes a
   real trap-atomicity hole; add the "no state change while stall" SVA.
3. **A2 — give `STG` a permission (and privilege) check.** Route it through the PMP/overlay
   write check; decide U-mode legality explicitly.
4. **Test net (T1–T5):** make `trap_test` gate on a `check()`-style result; add a combined-fault
   test (T3) + the fault-chain mutual-exclusion SVA (B2); add PAC forgery/substitution (T4); add
   the GXF redirect/forge negative tests (T5); give `buffer_overflow` a PAC-defended "after".
5. **A3/A4 — documentation + STRICT default.** State the tag-0 precondition, make STRICT the
   documented security default, reconcile poison/STRICT-in-async with the docs; add the
   tag-0-evasion demo.
6. **A5/B4 — widen KATs (≥2 QARMA vectors) and the riscv-tests subset (MULHU/MULHSU, misaligned
   matrix).**

Then, before any silicon/FPGA claim: **B3 synthesis + timing pass.** And adopt **C3**'s
escalate-on-authority-change policy change so the next primitive isn't shipped on a silent
default.
