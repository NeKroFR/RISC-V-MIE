# Task: vendor the full upstream rv32ui + rv32um riscv-tests and gate them in `make test`

You are a contractor working in a git worktree of the RISC-V-MIE repo (an RV32IM CPU in
SystemVerilog, simulated with Verilator). Follow this brief exactly. If something in it is
impossible, stop and explain why in REPORT.md. Do not improvise around it.

## Goal

Today `programs/riscv-tests/` holds 10 upstream tests (`add addi beq lw sw lui jal simple
mul div`), and they run only standalone via `programs/riscv-tests/run.sh`, not as part of
`make test`. Vendor **every** test that upstream builds for `rv32ui` and `rv32um`, and make
`make test` run them as a must-pass step (like the QARMA KAT).

## Current state (read these first)

- `programs/riscv-tests/vendor/NOTICE.md`: what was vendored and how. The `.S` bodies come
  from upstream `isa/rv64ui/*.S` / `isa/rv64um/*.S` and are used directly (upstream's own
  `isa/rv32ui/*.S` are one-line `#include "../rv64ui/<name>.S"` wrappers).
- `programs/riscv-tests/vendor/isa/`: the vendored `.S` files + `test_macros.h`.
- `programs/riscv-tests/env/riscv_test.h` + `env/link.ld`: a local replacement for
  upstream's `env/p/`. **Do not replace it with upstream's env.** It stays in M-mode, and
  `RVTEST_PASS` writes 0 to the EXIT MMIO address.
- `programs/riscv-tests/Makefile`: `TESTS := ...` list, and a build rule per test.
- `programs/riscv-tests/run.sh`: `TESTS="..."` list (duplicated from the Makefile).
- `scripts/run_tests.sh`: the `make test` runner. It runs the KAT first, then every
  `programs/*/main.c`.

## Steps

1. Fetch upstream: `git clone --depth 1 https://github.com/riscv-software-src/riscv-tests /tmp/rvt-upstream`
   (if `/tmp` is not writable, use a directory outside the worktree and say so in REPORT.md).
   Record the upstream commit hash (`git -C /tmp/rvt-upstream rev-parse HEAD`).
2. Get the authoritative test lists from upstream `isa/rv32ui/Makefrag` (`rv32ui_sc_tests`)
   and `isa/rv32um/Makefrag` (`rv32um_sc_tests`). Those lists, and nothing else, define the set.
3. For each listed test, copy upstream `isa/rv64ui/<name>.S` (or `isa/rv64um/<name>.S`) into
   `programs/riscv-tests/vendor/isa/`, **byte-for-byte unmodified**. For any test whose
   `isa/rv32ui/<name>.S` is NOT a plain `#include "../rv64ui/<name>.S"` wrapper, vendor the
   rv32 file itself instead and note it in NOTICE.md. Overwrite `test_macros.h` with
   upstream's `isa/macros/scalar/test_macros.h` only if it differs, and note that too.
4. Replace the duplicated test lists with ONE list: create `programs/riscv-tests/tests.mk`
   containing `TESTS := <space-separated names>`. `include` it from the Makefile, and have
   `run.sh` read it (e.g. `TESTS="$(sed -n 's/^TESTS := //p' "$HERE/tests.mk")"`).
5. Build and run: `sh programs/riscv-tests/run.sh`. For every test that fails, find out
   WHY (read the `.S`, look at the testnum it reports, compare with the core's documented
   behavior in `docs/architecture.md`). Expected legitimate exclusions:
   - `ma_data`: the core TRAPS on misaligned loads/stores (cause 4/6, documented, audit F8).
     Upstream's `ma_data` expects misaligned access to either succeed or be emulated by a trap
     handler, and this env's trap handler does neither. Exclude it.
   - anything needing `fence.i` semantics on this Harvard IMEM/DMEM split: check first
     (the core treats FENCE as a NOP, and IMEM is writable by stores until GXF PROTECT is set,
     so `fence_i` may actually pass).
   An excluded test goes on a separate `EXCLUDED := name1 name2` line in `tests.mk` with a
   `# name: reason` comment for each. **Never** edit a vendored `.S` file to make it pass.
   **Never** edit RTL (`src/rtl/`) to make a test pass. If a test fails for a reason that
   looks like a real CPU bug (not a documented design choice), do NOT fix it: list it in
   REPORT.md under "Possible RTL bugs" with the test name, the failing testnum, and the
   instruction the failing case exercises, and leave it in EXCLUDED with reason "suspected
   RTL bug, see REPORT.md".
6. Wire into `make test`: in `scripts/run_tests.sh`, right after the QARMA KAT block, add a
   `riscv-tests` step that runs `sh "$ROOT/programs/riscv-tests/run.sh"` and counts as ONE
   pass/fail entry named `riscv_tests`. It must respect the `ONLY` filter the same way the
   KAT does (`[ -z "$ONLY" ] || [ "$ONLY" = "riscv_tests" ]`). Print run.sh's summary line
   (`== N passed, M failed ... ==`) indented under it so the count is visible.
7. Update `programs/riscv-tests/vendor/NOTICE.md`: upstream commit hash, full list vendored,
   the exclusions with reasons, and that the suite now runs in `make test`.
8. Update `TODO.md`: remove the "Vendor the full upstream rv32ui/rv32um riscv-tests" bullet
   and replace it with a one-line note of what is done (N tests, M excluded).

## Files you MAY touch

- `programs/riscv-tests/vendor/isa/*` (adding upstream files only)
- `programs/riscv-tests/vendor/NOTICE.md`
- `programs/riscv-tests/Makefile`, `programs/riscv-tests/run.sh`, new `programs/riscv-tests/tests.mk`
- `scripts/run_tests.sh` (only the new riscv-tests step)
- `TODO.md` (only the riscv-tests bullet)
- new file `REPORT.md` at the worktree root

## Files you MUST NOT touch

- anything under `src/rtl/`, `sim/`, `programs/*/main.c`, `programs/riscv-tests/env/`
- `scripts/bench_baseline.txt`, `scripts/bench.sh`, `scripts/synth.sh`, `scripts/ys_pp.py`
- `devdocs/` (except nothing: don't touch it at all), `docs/`, `README.md`
- Do NOT run `make bench-regen`. Do NOT `git commit`. Do NOT `git push`.

## Acceptance (run all of these, paste their summary lines into REPORT.md)

1. `sh programs/riscv-tests/run.sh` exits 0, and its summary shows every non-excluded test passing.
2. `make test` exits 0: all previously passing programs still PASS, plus `riscv_tests PASS`.
3. `make test T=riscv_tests` runs only the riscv-tests step.
4. `make bench` exits 0 (you changed no RTL, so cycle counts must be identical).
5. `git status --short` shows only files from the "MAY touch" list.

## REPORT.md (required, at the worktree root)

- Upstream commit hash.
- Table: test name | suite (ui/um) | PASS / EXCLUDED | reason if excluded.
- The four acceptance outputs (summary lines).
- "Possible RTL bugs" section (or "none").
- Open doubts.
