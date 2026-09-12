#!/bin/sh
# Builds every vendored riscv-tests case and runs each through the same Verilator model
# `make test` uses, checking Top.sv's [EXIT] return value == 0 (this env's RVTEST_PASS
# writes 0, matching this repo's pass convention -- see env/riscv_test.h). Standalone,
# like the QARMA KAT (sim/verilator/kat/) -- not part of the root `make test` gate.
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
SIM="$ROOT/sim/verilator"
TIMEOUT="${TEST_TIMEOUT:-10}"

TESTS="add addi beq lw sw lui jal simple mul div"

echo "== building riscv-tests subset =="
( cd "$HERE" && make all >/dev/null ) || { echo "BUILD FAILED"; cd "$HERE" && make all; exit 2; }

echo "== building verilator model =="
make -C "$SIM" build >/dev/null 2>&1 || { echo "MODEL BUILD FAILED"; make -C "$SIM" build; exit 2; }

pass=0; fail=0; failed_list=""
for t in $TESTS; do
    cp "$HERE/build/$t/imem.hex" "$HERE/build/$t/dmem.hex" "$SIM/"
    out="$( cd "$SIM" && timeout "$TIMEOUT" ./obj_dir/VTop </dev/null 2>&1 )"
    rc="$(printf '%s\n' "$out" | sed -n 's/.*return value \([0-9]\+\).*/\1/p' | head -1)"

    if [ -z "$rc" ]; then
        printf "  %-10s FAIL (no EXIT / timeout / assertion)\n" "$t"; fail=$((fail+1)); failed_list="$failed_list $t"
    elif [ "$rc" = "0" ]; then
        printf "  %-10s PASS\n" "$t"; pass=$((pass+1))
    else
        printf "  %-10s FAIL (testnum=%s)\n" "$t" "$rc"; fail=$((fail+1)); failed_list="$failed_list $t"
    fi
done

echo "== $pass passed, $fail failed (of $(echo $TESTS | wc -w) riscv-tests) =="
[ -n "$failed_list" ] && echo "   failing:$failed_list"
[ "$fail" -eq 0 ]
