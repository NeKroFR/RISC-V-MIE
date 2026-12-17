#!/bin/sh
# Builds every vendored riscv-tests case and runs each through the same Verilator model
# `make test` uses, checking Top.sv's [EXIT] return value == 0 (this env's RVTEST_PASS
# writes 0, matching this repo's pass convention -- see env/riscv_test.h). Runs as a
# must-pass step in the root `make test` gate (see scripts/run_tests.sh).
set -u

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
SIM="$ROOT/sim/verilator"
TIMEOUT="${TEST_TIMEOUT:-10}"
# Core configuration, from scripts/run_tests.sh: the model's parameters and obj_dir, and the
# extensions it has (the suites of the others are not run).
VPARAMS="${VPARAMS:-}"
OBJ_DIR="${OBJ_DIR:-obj_dir}"
EXTS="${EXTS-m a c zba zbb zbs zfinx}"
has() { case " $EXTS " in *" $1 "*) return 0;; esac; return 1; }
suite() { sed -n "s/^$1 := //p" "$HERE/tests.mk"; }

ALL_TESTS="$(suite TESTS)"
EXCLUDED="$(suite EXCLUDED)"
M_TESTS="$(suite M_TESTS)"
not_run=""
has m || not_run="m"
for x in a:A c:C zba:ZBA zbb:ZBB zbs:ZBS zfinx:ZFINX; do
    if has "${x%%:*}"; then ALL_TESTS="$ALL_TESTS $(suite "${x##*:}_TESTS")"; else not_run="$not_run ${x%%:*}"; fi
done
TESTS=""
for t in $ALL_TESTS; do
    skip=0
    for e in $EXCLUDED; do [ "$t" = "$e" ] && skip=1; done
    if ! has m; then for e in $M_TESTS; do [ "$t" = "$e" ] && skip=1; done; fi
    [ "$skip" -eq 0 ] && TESTS="$TESTS $t"
done

echo "== building riscv-tests suite =="
( cd "$HERE" && make all >/dev/null ) || { echo "BUILD FAILED"; cd "$HERE" && make all; exit 2; }

echo "== building verilator model =="
make -C "$SIM" build VPARAMS="$VPARAMS" OBJ_DIR="$OBJ_DIR" >/dev/null 2>&1 \
    || { echo "MODEL BUILD FAILED"; make -C "$SIM" build VPARAMS="$VPARAMS" OBJ_DIR="$OBJ_DIR"; exit 2; }

pass=0; fail=0; failed_list=""
for t in $TESTS; do
    cp "$HERE/build/$t/imem.hex" "$HERE/build/$t/dmem.hex" "$SIM/"
    out="$( cd "$SIM" && timeout "$TIMEOUT" "./$OBJ_DIR/VTop" </dev/null 2>&1 )"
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
[ -n "$EXCLUDED" ] && echo "   excluded:$EXCLUDED"
[ -n "$not_run" ] && echo "   suites not run (extension absent): $not_run"
[ "$fail" -eq 0 ]
