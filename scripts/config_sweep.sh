#!/usr/bin/env bash
# Off-path check for the configurable core (devdocs/phases/phase-v2-1-config.md): builds the
# Verilator model once per configuration -- each optional feature turned off on its own, and
# everything off at once -- and runs programs/config_test on it, compiled for the same
# configuration. Built-in features must work; built-out ones must trap illegal (cause 2).
#
# Usage: scripts/config_sweep.sh [name ...]     (default: every configuration below)
# Exit code: 0 iff config_test passes on every configuration run.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM="$ROOT/sim/verilator"
PROG="$ROOT/programs/config_test"
TIMEOUT="${TEST_TIMEOUT:-20}"

# name | parameter overrides (riscv_cpu / Top)
CONFIGS=(
  "full|"
  "no-m|ENABLE_M=0"
  "no-pac|ENABLE_PAC=0"
  "no-ktrr|ENABLE_KTRR=0"
  "no-mte|ENABLE_MTE=0 ENABLE_EMTE=0"
  "no-emte|ENABLE_EMTE=0"
  "no-aprr|ENABLE_APRR=0"
  "no-sprr|ENABLE_SPRR=0"
  "no-gxf|ENABLE_GXF=0"
  "no-zifencei|ENABLE_ZIFENCEI=0"
  "no-zicntr|ENABLE_ZICNTR=0"
  "no-irq|ENABLE_IRQ=0"
  "no-a|ENABLE_A=0"
  "no-zba|ENABLE_ZBA=0"
  "no-zbb|ENABLE_ZBB=0"
  "no-zbs|ENABLE_ZBS=0"
  "zba-only|ENABLE_ZBB=0 ENABLE_ZBS=0"
  "no-c|ENABLE_C=0"
  "no-zkr|ENABLE_ZKR=0"
  "no-sdtrig|ENABLE_SDTRIG=0"
  "no-zfinx|ENABLE_ZFINX=0"
  "pmp-16|PMP_ENTRIES=16"
  "pmp-8|PMP_ENTRIES=8"
  "pmp-5|PMP_ENTRIES=5"
  "pmp-16-no-aprr|PMP_ENTRIES=16 ENABLE_APRR=0"
  "pmp-2|PMP_ENTRIES=2"
  "pmp-1|PMP_ENTRIES=1"
  "pmp-0|PMP_ENTRIES=0 ENABLE_APRR=0 ENABLE_SPRR=0"
  "none|ENABLE_M=0 ENABLE_PAC=0 ENABLE_KTRR=0 PMP_ENTRIES=0 ENABLE_MTE=0 ENABLE_EMTE=0 ENABLE_APRR=0 ENABLE_SPRR=0 ENABLE_GXF=0 ENABLE_ZIFENCEI=0 ENABLE_ZICNTR=0 ENABLE_IRQ=0 ENABLE_A=0 ENABLE_ZBA=0 ENABLE_ZBB=0 ENABLE_ZBS=0 ENABLE_C=0 ENABLE_ZKR=0 ENABLE_SDTRIG=0 ENABLE_ZFINX=0"
)

# ENABLE_X=v -> -DCFG_X=v ; PMP_ENTRIES=n -> -DCFG_PMP=n
defines() {
    local out="" kv
    for kv in $1; do
        case "$kv" in
            PMP_ENTRIES=*) out="$out -DCFG_PMP=${kv#*=}" ;;
            ENABLE_*)      out="$out -DCFG_${kv#ENABLE_}" ;;
        esac
    done
    printf '%s' "$out"
}

pass=0; fail=0; failed=""
for entry in "${CONFIGS[@]}"; do
    name="${entry%%|*}"; params="${entry#*|}"
    if [ $# -gt 0 ] && ! printf '%s\n' "$@" | grep -qx "$name"; then continue; fi
    vparams=""; for kv in $params; do vparams="$vparams -G$kv"; done
    objdir="obj_dir_$name"; [ "$name" = full ] && objdir="obj_dir"
    if ! make -C "$SIM" build VPARAMS="$vparams" OBJ_DIR="$objdir" >/dev/null 2>&1; then
        printf "  %-10s FAIL (sim build)\n" "$name"; fail=$((fail+1)); failed="$failed $name"; continue
    fi
    if ! make -C "$PROG" CFG_CFLAGS="$(defines "$params")" >/dev/null 2>&1; then
        printf "  %-10s FAIL (program build)\n" "$name"; fail=$((fail+1)); failed="$failed $name"; continue
    fi
    cp "$PROG/imem.hex" "$PROG/dmem.hex" "$SIM/"
    out="$(cd "$SIM" && timeout "$TIMEOUT" "./$objdir/VTop" </dev/null 2>&1)"
    rc="$(printf '%s\n' "$out" | sed -n 's/.*return value \([0-9]\+\).*/\1/p' | head -1)"
    if [ "$rc" = "0" ]; then
        printf "  %-10s PASS  %s\n" "$name" "${params:-(defaults)}"; pass=$((pass+1))
    else
        printf "  %-10s FAIL  %s\n" "$name" "${params:-(defaults)}"; fail=$((fail+1)); failed="$failed $name"
        printf '%s\n' "$out" | grep -E "FAIL|Assertion|Error|EXIT" | head -20 | sed 's/^/      /'
    fi
done
echo "== config sweep: $pass passed, $fail failed =="
[ -n "$failed" ] && echo "   failing:$failed"
[ "$fail" -eq 0 ]
