# LOOP — autonomous session protocol

How a session (human-triggered or agent-driven) makes progress with no human in the loop.
The design goal: every step, including tests, is self-verified via `make test`.

## Per-session procedure

1. **Orient.** Read [STATE.md](STATE.md) (cursor + ledger + decision log), this file, and the
   current phase file. Read [CONVENTIONS.md](CONVENTIONS.md) if touching CSRs/causes/opcodes.
2. **Confirm baseline.** Run `make test`. It must be green (all self-checking programs return 0).
   - Green → proceed.
   - Red at start → the tree is broken; do NOT start new work. `git stash`/inspect, restore the
     last-good commit from STATE.md, and record what happened in the decision log.
3. **Do exactly the next task** (the smallest atomic unit in the ledger). Not the whole phase.
4. **Verify.** Run `make test`. Iterate implementation until green. A new feature must also add
   its `programs/<name>_test` (which joins the gate automatically) and that test must return 0.
   Then run `make bench` — a cycle-count regression >5% on an existing program means the change
   wasn't behavior/timing-preserving; only run `make bench-regen` if the shift is an intentional,
   justified part of the feature (log why in STATE.md's decision log).
5. **Land.** When green:
   - Update STATE.md: check off the task, set the next cursor, append a one-line decision-log entry
     for any choice made.
   - `git add -A && git commit -m "<message>"` using the [ROADMAP](ROADMAP.md) commit shape
     (short lowercase imperative, **no Co-authored-by** trailer). One task or one feature per commit.
     Update STATE.md's "last-good commit".
6. **Repeat or stop.** Continue to the next task, or stop cleanly at a phase boundary.

## The gate (single source of truth)

```
make test    →    exit 0  ⟺  every self-checking program returned fail_count == 0
make bench   →    exit 0  ⟺  no program regressed cycle count >5% vs scripts/bench_baseline.txt
```

A task is DONE only when both gates are green. Nothing advances the cursor on a red gate.
CI runs the identical two commands — it is not a separate source of truth.

## Guardrails (do not violate to make the gate pass)

- **Never** delete, skip, or weaken a test to go green. Fix the RTL.
- **Never** weaken a security semantic (locks are one-way; masks only tighten; write-once stays once).
- **Keep the 5 baseline tests green at all times** (`ktrr_test mul_test pac_test pmp_test priv_test`).
  A feature that breaks one violated the default-OFF-at-reset invariant — that's the bug.
- **Don't touch `qarma64.sv` behavior** — it's validated by the KAT (Phase V). Refactor only if the
  KAT stays green.
- **Backward-compat:** new enable bits reset to 0, masks reset all-pass, LUTs reset identity, `G=0`,
  protection un-enabled. Verify with a "feature-off ⇒ existing tests unchanged" check.
- **One feature per commit**, with its test + doc.

## Ambiguity policy (so the loop never stalls)

If a design decision is not pinned by the phase file:
- If the phase file gives a recommended default → take it, log it in STATE.md's decision log, continue.
- If it's a genuinely new fork with no default → pick the option most consistent with existing code
  (PMP/PAC/KTRR idioms), log it, continue.
- **Escalate to Louis** (write it under STATE.md "Open questions" and keep going on other tasks) only
  if the choice risks a §3 hard constraint (RV32, Harvard, no MMU, fixed memory map, CSR/opcode/cause
  space). Never block the whole loop on a question.

## When stuck

Bounded effort per task. If the gate won't go green after a genuine debugging effort
(≈ read the failing UART output, check the fault chain, check reset/default values):
- Write the **BLOCKED** section of STATE.md: task id, exact failure (paste the failing check line),
  what was tried, 1–2 hypotheses.
- Leave the tree at the last-good commit. Stop. Do not thrash or hack around it.

## Running it as a loop

Options, best-fit first:

- **`/loop` self-paced.** Feed the session prompt below; each iteration reads STATE.md and does the
  next task. Good for "run auto." Stops itself at a phase boundary or on BLOCKED.
- **One session per phase.** Trigger a fresh session per phase; larger, self-contained units.
- **Subagent verification.** Before committing a phase, spawn a reviewer agent to adversarially check
  the RTL against the phase spec + run `make test`; only commit if it concurs.

### Session prompt (copy/paste or loop on)

```
Read devdocs/STATE.md, devdocs/LOOP.md, and the current phase file under devdocs/phases/.
Run `make test` to confirm the baseline is green. Then implement exactly the next incomplete
task from STATE.md's ledger. Run `make test` until green (add the feature's *_test program if
the task calls for it), then `make bench` (regenerate only if the cycle-count shift is an
intentional, logged part of the feature). When both are green: update STATE.md (check off
task, advance cursor, log any decision) and commit with the ROADMAP commit shape (no
Co-authored-by). If blocked, fill in STATE.md's BLOCKED section and stop. Do not weaken or
delete tests to pass.
```
