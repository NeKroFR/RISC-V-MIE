#!/usr/bin/env bash
# Local test runner (no CI). Builds the Verilator model once, then runs every
# self-checking program under programs/ and turns the UART
#   "[EXIT] ... return value R"   (R == fail_count, see main.c check())
# line into a real pass/fail exit code. Demo/interactive programs (no summary
# line, or infinite loops) are timed out and reported SKIP — they never gate.
# Also runs the QARMA-64 KAT (sim/verilator/kat/) and the muldiv-vs-C-model test
# (sim/verilator/muldiv/), the pmp_unit-vs-C-model test (sim/verilator/pmp/) and the
# fpu_unit-vs-host test (sim/verilator/fpu/) as must-pass steps.
#
# Usage:  scripts/run_tests.sh            # run all self-checking programs
#         scripts/run_tests.sh pac_test   # run one program by name
#         TEST_TIMEOUT=40 scripts/run_tests.sh
#         CONFIG=rv32im scripts/run_tests.sh   # on another core configuration (configs/*.cfg)
#
# Under a configuration the model is built with its parameters (its own obj_dir), programs
# are compiled for its ISA, and a program whose programs/<name>/requires lists a feature the
# build lacks is SKIPped with the reason. The KAT needs PAC, the muldiv test M.
#
# Exit code: 0 iff every self-checking program returned 0.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM="$ROOT/sim/verilator"
TIMEOUT="${TEST_TIMEOUT:-20}"
ONLY="${1:-}"
CONFIG="${CONFIG:-full}"
cfg() { python3 "$ROOT/scripts/config.py" "$CONFIG" "$@"; }
VPARAMS="$(cfg vparams)" || exit 2
MARCH="$(cfg march)"; CFG_CFLAGS="$(cfg cflags)"
OBJ_DIR="obj_dir"; [ "$CONFIG" = full ] || OBJ_DIR="obj_dir_$CONFIG"
export VPARAMS OBJ_DIR   # for programs/riscv-tests/run.sh

echo "== configuration: $CONFIG ($(cfg features)) =="
echo "== building verilator model =="
if ! make -C "$SIM" build VPARAMS="$VPARAMS" OBJ_DIR="$OBJ_DIR" >/dev/null 2>&1; then
    echo "BUILD FAILED — re-running verbosely:"
    make -C "$SIM" build VPARAMS="$VPARAMS" OBJ_DIR="$OBJ_DIR"
    exit 2
fi

pass=0; fail=0; skip=0; failed_list=""

if { [ -z "$ONLY" ] || [ "$ONLY" = "qarma64_kat" ]; } && cfg has pac; then
    echo "== QARMA-64 KAT =="
    if make -C "$ROOT/sim/verilator/kat" run >/dev/null 2>&1; then
        printf "  %-20s PASS\n" "qarma64_kat"; pass=$((pass+1))
    else
        printf "  %-20s FAIL\n" "qarma64_kat"; fail=$((fail+1)); failed_list="$failed_list qarma64_kat"
    fi
fi

if { [ -z "$ONLY" ] || [ "$ONLY" = "muldiv_ref" ]; } && cfg has m; then
    echo "== muldiv vs C model =="
    if md_out="$(make -C "$ROOT/sim/verilator/muldiv" run 2>&1)"; then
        printf "  %-20s PASS\n" "muldiv_ref"; pass=$((pass+1))
    else
        printf "  %-20s FAIL\n" "muldiv_ref"; fail=$((fail+1)); failed_list="$failed_list muldiv_ref"
        printf '%s\n' "$md_out" | grep -E "FAIL|errs=|Error|Assertion" | head -20 | sed 's/^/      /'
    fi
fi

if { [ -z "$ONLY" ] || [ "$ONLY" = "pmp_ref" ]; } && cfg has pmp1; then
    echo "== pmp_unit vs C model =="
    if pm_out="$(make -C "$ROOT/sim/verilator/pmp" run 2>&1)"; then
        printf "  %-20s PASS\n" "pmp_ref"; pass=$((pass+1))
    else
        printf "  %-20s FAIL\n" "pmp_ref"; fail=$((fail+1)); failed_list="$failed_list pmp_ref"
        printf '%s\n' "$pm_out" | grep -E "MISMATCH|mismatches|Error|Assertion" | head -20 | sed 's/^/      /'
    fi
fi

if { [ -z "$ONLY" ] || [ "$ONLY" = "rvc_ref" ]; } && cfg has c; then
    echo "== rvc_expand vs objdump (every 16-bit encoding) =="
    if rv_out="$(make -C "$ROOT/sim/verilator/rvc" run 2>&1)"; then
        printf "  %-20s PASS\n" "rvc_ref"; pass=$((pass+1))
    else
        printf "  %-20s FAIL\n" "rvc_ref"; fail=$((fail+1)); failed_list="$failed_list rvc_ref"
        printf '%s\n' "$rv_out" | grep -E "MISMATCH|rvc_check|Error" | head -20 | sed 's/^/      /'
    fi
fi

if { [ -z "$ONLY" ] || [ "$ONLY" = "fpu_ref" ]; } && cfg has zfinx; then
    echo "== fpu_unit vs host floating point =="
    if fp_out="$(make -C "$ROOT/sim/verilator/fpu" run 2>&1)"; then
        printf "  %-20s PASS\n" "fpu_ref"; pass=$((pass+1))
    else
        printf "  %-20s FAIL\n" "fpu_ref"; fail=$((fail+1)); failed_list="$failed_list fpu_ref"
        printf '%s\n' "$fp_out" | grep -E "FAIL|errs=|Error|Assertion" | head -20 | sed 's/^/      /'
    fi
fi

if [ -z "$ONLY" ] || [ "$ONLY" = "riscv_tests" ]; then
    echo "== riscv-tests =="
    exts=""; for x in m a c zba zbb zbs zfinx; do cfg has $x && exts="$exts $x"; done
    rvt_out="$(EXTS="$exts" sh "$ROOT/programs/riscv-tests/run.sh" 2>&1)"
    rvt_rc=$?
    if [ "$rvt_rc" -eq 0 ]; then
        printf "  %-20s PASS\n" "riscv_tests"; pass=$((pass+1))
    else
        printf "  %-20s FAIL\n" "riscv_tests"; fail=$((fail+1)); failed_list="$failed_list riscv_tests"
    fi
    # Show run.sh's own count so the individual-test tally is visible.
    printf '%s\n' "$rvt_out" | sed -n 's/^\(== [0-9][0-9]* passed,.*\)$/  \1/p'
    if [ "$rvt_rc" -ne 0 ]; then
        printf '%s\n' "$rvt_out" | grep '^   failing:' | sed 's/^/  /'
    fi
fi

for dir in "$ROOT"/programs/*/; do
    name="$(basename "$dir")"
    [ -f "$dir/main.c" ] || continue
    [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && continue

    # A self-checking program prints "N passed, M failed" and returns fail_count.
    if ! grep -q "passed, " "$dir/main.c"; then
        printf "  %-20s SKIP (demo/interactive)\n" "$name"; skip=$((skip+1)); continue
    fi

    missing="$(cfg missing "$dir/requires")" || exit 2
    if [ -n "$missing" ]; then
        printf "  %-20s SKIP (needs %s)\n" "$name" "$missing"; skip=$((skip+1)); continue
    fi

    if ! ( cd "$dir" && make MARCH="$MARCH" CFG_CFLAGS="$CFG_CFLAGS" >/dev/null 2>&1 ); then
        printf "  %-20s FAIL (build)\n" "$name"; fail=$((fail+1)); failed_list="$failed_list $name"; continue
    fi
    cp "$dir/imem.hex" "$dir/dmem.hex" "$SIM/" 2>/dev/null
    # UART RX input: programs/<name>/stdin.txt if present, else none.
    stdin=/dev/null; [ -f "$dir/stdin.txt" ] && stdin="$dir/stdin.txt"

    out="$( cd "$SIM" && timeout "$TIMEOUT" "./$OBJ_DIR/VTop" <"$stdin" 2>&1 )"
    rc="$(printf '%s\n' "$out" | sed -n 's/.*return value \([0-9]\+\).*/\1/p' | head -1)"

    if [ -z "$rc" ]; then
        printf "  %-20s FAIL (no EXIT / timeout)\n" "$name"; fail=$((fail+1)); failed_list="$failed_list $name"
    elif [ "$rc" = "0" ]; then
        printf "  %-20s PASS\n" "$name"; pass=$((pass+1))
    else
        printf "  %-20s FAIL (%s failing checks)\n" "$name" "$rc"; fail=$((fail+1)); failed_list="$failed_list $name"
    fi
done

echo "== $pass passed, $fail failed, $skip skipped =="
[ -n "$failed_list" ] && echo "   failing:$failed_list"
[ "$fail" -eq 0 ]
