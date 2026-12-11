set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM="$ROOT/sim/verilator"
BASELINE="$ROOT/scripts/bench_baseline.txt"
TIMEOUT="${TEST_TIMEOUT:-20}"
THRESHOLD_PCT="${BENCH_THRESHOLD_PCT:-5}"
REGEN="${REGEN:-0}"
ONLY="${1:-}"

declare -A baseline
if [ -f "$BASELINE" ]; then
    while read -r name cycles; do
        [ -z "$name" ] && continue
        baseline["$name"]="$cycles"
    done < "$BASELINE"
fi

echo "== building verilator model =="
if ! make -C "$SIM" build >/dev/null 2>&1; then
    echo "BUILD FAILED — re-running verbosely:"
    make -C "$SIM" build
    exit 2
fi

regressed=0
results=""
for dir in "$ROOT"/programs/*/; do
    name="$(basename "$dir")"
    [ -f "$dir/main.c" ] || continue
    [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && continue

    if ! grep -q "passed, " "$dir/main.c"; then
        continue  # demo/interactive programs have no fixed cycle count
    fi
    # Benched on the default build: a program needing more (e.g. pmp16) has no cycle count here.
    if [ -f "$dir/requires" ] && [ -n "$(python3 "$ROOT/scripts/config.py" full missing "$dir/requires")" ]; then
        continue
    fi

    if ! ( cd "$dir" && make >/dev/null 2>&1 ); then
        printf "  %-20s FAIL (build)\n" "$name"; regressed=1; continue
    fi
    cp "$dir/imem.hex" "$dir/dmem.hex" "$SIM/" 2>/dev/null
    # UART RX input: programs/<name>/stdin.txt if present, else none.
    stdin=/dev/null; [ -f "$dir/stdin.txt" ] && stdin="$dir/stdin.txt"

    out="$( cd "$SIM" && timeout "$TIMEOUT" ./obj_dir/VTop <"$stdin" 2>&1 )"
    rc="$(printf '%s\n' "$out" | sed -n 's/.*return value \([0-9]\+\).*/\1/p' | head -1)"
    cycles="$(printf '%s\n' "$out" | sed -n 's/^\[BENCH\] cycles=\([0-9]\+\)/\1/p' | head -1)"

    if [ -z "$rc" ] || [ "$rc" != "0" ]; then
        printf "  %-20s FAIL (program did not pass, skipping bench)\n" "$name"; regressed=1; continue
    fi
    if [ -z "$cycles" ]; then
        printf "  %-20s FAIL (no [BENCH] line)\n" "$name"; regressed=1; continue
    fi

    results="$results$name $cycles\n"

    base="${baseline[$name]:-}"
    if [ -z "$base" ]; then
        printf "  %-20s %8d cycles  (no baseline)\n" "$name" "$cycles"
    else
        delta=$(( cycles - base ))
        pct=$(( delta * 100 / base ))
        if [ "$pct" -gt "$THRESHOLD_PCT" ]; then
            printf "  %-20s %8d cycles  (baseline %d, %+d%%)  REGRESSION\n" "$name" "$cycles" "$base" "$pct"
            regressed=1
        else
            printf "  %-20s %8d cycles  (baseline %d, %+d%%)\n" "$name" "$cycles" "$base" "$pct"
        fi
    fi
done

if [ "$REGEN" = "1" ]; then
    printf "%b" "$results" | sort > "$BASELINE"
    echo "== baseline regenerated: $BASELINE =="
    exit 0
fi

if [ "$regressed" -ne 0 ]; then
    echo "== benchmark FAILED (regression > ${THRESHOLD_PCT}% or build/run failure) =="
    exit 1
fi
echo "== benchmark OK (no regression > ${THRESHOLD_PCT}%) =="
