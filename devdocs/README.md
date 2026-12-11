# devdocs — RISC-V-MIE continuation

Working docs for implementing the five remaining Memory Integrity Enforcement
primitives (MTE, EMTE, APRR, SPRR, GXF) autonomously across multiple sessions.

## What this is

Apple's MIE primitives re-mapped onto a custom RV32IM core. Three are done (PAC,
PMP, KTRR); five remain. The plan below is detailed enough that each step is
mechanical, and a real pass/fail test signal (`make test`) lets an agent verify
its own work with no human in the loop.

## Read order for a new session

1. **[STATE.md](STATE.md)** — where we are, what's next, the decision log. Source of truth.
2. **[LOOP.md](LOOP.md)** — the per-session protocol: what to do, the gate, the guardrails.
3. **[CONVENTIONS.md](CONVENTIONS.md)** — shared constants: CSR map, cause map, opcode map, style, test idiom.
4. The current phase file in **[phases/](phases/)** — the detailed spec for the task at hand.

Only ROADMAP + the current phase file are "big"; STATE/LOOP/CONVENTIONS stay small so a
session can reload context cheaply.

## Files

| File | Role |
|---|---|
| [ROADMAP.md](ROADMAP.md) | Phase ordering + rationale + commit shape |
| [STATE.md](STATE.md) | Live progress tracker + resume point + decision log (**update every session**) |
| [LOOP.md](LOOP.md) | Autonomous loop protocol, session prompt, guardrails |
| [CONVENTIONS.md](CONVENTIONS.md) | Master CSR/cause/opcode/result_src maps, fault chain, style, test idiom |
| [phases/phase-0-infra.md](phases/phase-0-infra.md) | Shared infra: `mie_pkg`, fault-chain rewrite, `result_src` widen, addr strip |
| [phases/phase-1-mte.md](phases/phase-1-mte.md) | Memory Tagging (async) |
| [phases/phase-2-emte.md](phases/phase-2-emte.md) | Enhanced MTE (sync + canonical/poison) |
| [phases/phase-3-aprr.md](phases/phase-3-aprr.md) | Runtime permission tightening |
| [phases/phase-4-sprr.md](phases/phase-4-sprr.md) | Permission-encoding remap |
| [phases/phase-5-gxf.md](phases/phase-5-gxf.md) | Guarded execution context |
| [phases/phase-V-verification.md](phases/phase-V-verification.md) | QARMA KAT, per-unit SVA, riscv-tests adapter |
| [phases/phase-v2-1-config.md](phases/phase-v2-1-config.md) | v2: configurable core (per-feature parameters, profiles) |

## The test signal (already live)

```
make test            # build model once, run every self-checking program, exit 0 iff all pass
make test T=pac_test # run one program
```

Self-checking programs print `N passed, M failed` and `return fail_count`; the runner
(`scripts/run_tests.sh`) parses the `[EXIT] ... return value R` line — `R==0` is pass.
Demo/interactive programs (infinite loops, no summary) are timed out and reported SKIP;
they never gate. New `*_test` programs join the gate automatically. The QARMA-64 KAT
(`sim/verilator/kat/`, § Phase V.1) also runs as part of this gate, first, then the muldiv
test against a C model of RV32M (`sim/verilator/muldiv/`), then `pmp_unit` against a C model
of the PMP decision at 4, 8 and 16 entries (`sim/verilator/pmp/`, builds with PMP).

## The benchmark signal (already live)

```
make bench            # cycle-count regression check vs scripts/bench_baseline.txt (fails if any program is >5% slower)
make bench-regen      # regenerate the baseline after an intentional cycle-count change
```

`tb.cpp` prints `[BENCH] cycles=N` (total clock cycles to `$finish`) for every run;
`scripts/bench.sh` parses it alongside the pass/fail line and compares against the
committed baseline. Regenerate the baseline deliberately (and note why in `STATE.md`'s
decision log) whenever a feature legitimately changes cycle count — e.g. a real stall
source — never to silently hide a regression.

## CI (GitHub Actions, `.github/workflows/ci.yml`)

Runs on every push/PR to `main`: installs `gcc-riscv64-unknown-elf` + `verilator` via
`apt`, then runs `make test` (functional gate) and `make bench` (cycle-count gate) —
the exact same commands as local development, so CI can never diverge from what a
session already verified with `make test`/`make bench` before committing.
