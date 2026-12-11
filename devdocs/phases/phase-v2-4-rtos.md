# Phase v2.4: an RTOS on the core, and per-profile baselines

Roadmap: [ROADMAP.md](../ROADMAP.md), row 4. Two independent parts, in this order.

## 4.1 Per-profile baselines (`make synth-check`, `make equiv-configs`): done

Every profile's depth and size are numbers in the README today, measured by hand. Make them a
gate, like `make bench` is for cycles:

- `scripts/synth_baseline.txt`: per profile, the ks-fast and ks-bal depth and the cell count.
- `make synth-check [CONFIG=...]`: runs `synth-top` and compares. Any depth increase fails;
  cells may grow 1% before it fails (abc is not perfectly stable across unrelated edits).
  `--update` rewrites the file; like the bench baseline, only with the user's go-ahead once
  it exists (it is created here, from the current tree).
- `make equiv-configs [REF=...]`: `make equiv` on every profile (`CHPARAM` per profile), for
  refactors: each build, not just the default one, must be proven unchanged.

No new profiles: the five cover min to max. (The roadmap's `rtos-full`/`security-max` names
are `full`/`max` here.)

## 4.2 FreeRTOS demo (`programs/freertos_demo`)

FreeRTOS-Kernel V11.1.0 (MIT), vendored like riscv-tests: `third_party/FreeRTOS-Kernel/` with
only what the demo builds (`tasks.c`, `list.c`, `queue.c`, `include/`, the `GCC/RISC-V` port
and its `RISCV_MTIME_CLINT_no_extensions` header, `LICENSE.md`), a NOTICE with the tag and
commit, unmodified.

The stock RISC-V port runs every task in M-mode with `mtime`/`mtimecmp` from the CLINT, `ecall`
for yield, and its own trap handler (mtvec, direct mode). Nothing in the core changes.

The demo (self-checking, in `make test` on builds with `irq a mte emte`):

- **Preemption.** Three tasks of equal priority spin without ever yielding; each counts its
  own progress. The tick (MTIP, `configTICK_RATE_HZ` against an mtime that counts every clock)
  time-slices them: all three must advance.
- **Atomics.** The same tasks add to one shared counter with `amoadd.w` from inside the
  preemptible loop; the total must equal the sum of the per-task counts (a plain
  read-modify-write would lose updates across a preemption).
- **Queue.** A producer/consumer pair passes a sequence; the consumer checks order and count.
- **Per-task memory tags (MTE/EMTE).** Each task owns a buffer coloured with its own tag
  (sync EMTE, strict). A task that dereferences another task's buffer through its own colour
  faults (cause 25) at once; the demo's exception handler records it and deletes the task,
  and the others keep running.
- Then the checker task prints the summary and ends the simulation.

**Not here:** per-task PMP/APRR isolation. M-mode ignores unlocked PMP entries, and the stock
port has no U-mode/MPU support; running tasks in U-mode is a port of its own (a later step).

**Tests.** The demo itself (counts, order, the fault and the survivor tasks); it runs compiled
with the build's `-march` (so compressed on full/max).
