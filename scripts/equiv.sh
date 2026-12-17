#!/usr/bin/env bash
# make equiv -- formal equivalence of the working-tree core against a git ref (default HEAD).
#
# For refactors that keep every register and only restructure combinational logic (e.g. the
# fault-merge / PMP depth work): both versions of riscv_cpu are flattened, registers are
# matched by name, and yosys proves every matched register's next-state input and every
# output port are the same function of the registers + inputs (`equiv_simple`, then
# `equiv_induct` for anything left). Exit 0 iff all equivalence points are proven.
#
# Soundness notes.
# - Black boxes (BBOX) are CUT out of each flattened netlist before matching
#   (scripts/equiv_cut.py): a box's outputs become primary inputs named bb.<instance>.<port>,
#   free variables shared by gold and gate (the names are identical by construction), and its
#   inputs become primary outputs, i.e. proof obligations. The script fails unless gold and gate
#   end up with exactly the same input ports. (Before 2026-12-09 the boxes were left in place
#   and their outputs were NOT free in the proof: forcing MTE's fault to 0 or dropping rd1 from
#   the address both "proved" equivalent. See devdocs/STATE.md.)
# - Every same-named wire is a cut point (a shared free variable), so a refactor that relies on
#   an invariant BETWEEN named signals can be reported "not equivalent" spuriously, never the
#   reverse. NOMATCH="wire ..." un-matches internal wires whose value legitimately changed on
#   cycles where nothing consumes it (equiv_make -blacklist): it only removes cut points; every
#   register and output is still proven, through the wire's full cone.
# - No `-undef`: with it an X in gold is a don't-care, which made proofs vacuous.
# - Registers are matched by name; the script fails if a gold register has no gate match.
# Mutation-test a proof you rely on (a deliberately wrong gate must be rejected).
#
# Not for changes that alter cycle timing (PAC/M-ext latency): those have different state
# machines by design and are checked by the KAT / riscv-tests / programs instead.
#
# Usage: scripts/equiv.sh [git-ref]      env: GATE=<rtl dir>  BBOX="<modules>"  NOMATCH  KEEP=1
#        EQUIV_WORK=<dir> (default .synth_eq)  EQUIV_FAIL_LOG=<file> (default .equiv-fail.log)
#        CHPARAM="-set ENABLE_PAC 0 ..." proves that core configuration (both sides get it; `make
#        equiv CONFIG=<profile>` fills it in from configs/<profile>.cfg)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REF="${1:-HEAD}"
YOSYS="$(command -v yowasp-yosys || command -v yosys || true)"
[ -n "$YOSYS" ] || { echo "yosys not found (pip install yowasp-yosys)"; exit 2; }
W="${EQUIV_WORK:-.synth_eq}"   # under the repo: the yowasp sandbox only sees the cwd
# It is rm -rf'd below: accept only a relative path under one of the repo's gitignored .synth*
# scratch dirs (like the default), never ".", "..", .git, an absolute path or anything that
# climbs out.
case "$W" in
    /*|*..*|.|./*|"") echo "EQUIV_WORK must be a relative dot-dir under the repo, got '$W'"; exit 2 ;;
esac
case "${W%%/*}" in .synth*) ;; *) echo "EQUIV_WORK must be under a .synth* scratch dir (e.g. .synth_eq), got '$W'"; exit 2 ;; esac
FAILLOG="${EQUIV_FAIL_LOG:-.equiv-fail.log}"
rm -rf "$W"; mkdir -p "$W/gold_src"
[ -n "${KEEP:-}" ] || trap 'rm -rf "$W"' EXIT   # KEEP=1 keeps the work dir
MODS="mie_pkg alu bitmanip_unit controller csr_unit fpu_unit mte_unit muldiv_unit pmp_unit qarma64 reg_file riscv_cpu rvc_expand"
# A module a side doesn't have (added after REF, or a GATE copy without it) is left out of that
# side: an off build doesn't instantiate it, and a missing module that IS used fails `hierarchy`.
GOLD_MODS=""
for m in $MODS; do
    git cat-file -e "$REF:src/rtl/$m.sv" 2>/dev/null || continue
    git show "$REF:src/rtl/$m.sv" > "$W/gold_src/$m.sv" || exit 2
    GOLD_MODS="$GOLD_MODS $m"
done
python3 scripts/ys_pp.py "$W/gold" $(for m in $GOLD_MODS; do printf '%s ' "$W/gold_src/$m.sv"; done)
# Modules the refactors don't touch are black-boxed (their huge cones -- the 4096-entry tag RAM,
# the QARMA rounds -- otherwise make the SAT calls crawl). Clear BBOX (BBOX= scripts/equiv.sh)
# when one of these modules itself is refactored.
BBOX="${BBOX-mte_unit qarma64 muldiv_unit reg_file}"
GATE="${GATE:-src/rtl}"   # override to check a scratch copy
GATE_MODS=""
for m in $MODS; do [ -f "$GATE/$m.sv" ] && GATE_MODS="$GATE_MODS $m"; done
python3 scripts/ys_pp.py "$W/gate" $(for m in $GATE_MODS; do printf "%s " "$GATE/$m.sv"; done)

echo "== equivalence: working tree vs $REF (riscv_cpu, flattened) =="

prep() {   # $1 = gold|gate
    local mods="$GOLD_MODS"; [ "$1" = gate ] && mods="$GATE_MODS"
    printf 'read_verilog -sv %s\n' "$(for m in $mods; do printf '%s ' "$W/$1/$m.sv"; done)"
    [ -z "${CHPARAM:-}" ] || printf 'chparam %s riscv_cpu\n' "$CHPARAM"
    # Black-box BEFORE hierarchy: a parameterized instance would otherwise be derived into a
    # \$paramod copy that `blackbox <name>` no longer names, and get flattened in.
    [ -z "$BBOX" ] || printf 'blackbox %s\n' "$BBOX"
    printf 'hierarchy -top riscv_cpu\n'
    printf 'proc; chformal -remove; flatten; memory_map; opt_clean\n'
    printf 'write_json %s\n' "$W/$1_pre.json"
}
{ prep gold; printf 'design -reset\n'; prep gate; } > "$W/prep.ys"
"$YOSYS" "$W/prep.ys" > "$W/prep.log" 2>&1 || { tail -20 "$W/prep.log"; echo "== prep failed"; exit 2; }
for side in gold gate; do
    python3 scripts/equiv_cut.py "$W/${side}_pre.json" "$W/$side.json" "$side" "$BBOX" || exit 2
done

# Gold and gate must expose the same inputs: an input only one side has is not shared, so the
# proof would not treat it as the same free variable on both sides.
python3 - "$W/gold.json" "$W/gate.json" <<'PY' || { echo "== NOT PROVEN EQUIVALENT =="; exit 1; }
import json, sys
def ins(p, top):
    m = json.load(open(p))["modules"][top]
    return {n for n, q in m["ports"].items() if q["direction"] == "input"}
g, t = ins(sys.argv[1], "gold"), ins(sys.argv[2], "gate")
if g != t:
    print("  input ports differ between gold and gate:")
    print("   only gold:", sorted(g - t), " only gate:", sorted(t - g))
    sys.exit(1)
print(f"  inputs: {len(g)} (incl. black-box outputs), identical on both sides")
PY

[ -z "${NOMATCH:-}" ] || { printf '%s\n' $NOMATCH > "$W/nomatch.txt"; echo "  not matched by name: $NOMATCH"; }
{
    printf 'read_json %s\ndesign -stash gold\n' "$W/gold.json"
    printf 'read_json %s\ndesign -stash gate\n' "$W/gate.json"
    printf 'design -copy-from gold -as gold gold\ndesign -copy-from gate -as gate gate\n'
    if [ -n "${NOMATCH:-}" ]; then
        printf 'equiv_make -blacklist %s gold gate equiv\n' "$W/nomatch.txt"
    else
        printf 'equiv_make gold gate equiv\n'
    fi
    printf 'hierarchy -top equiv\nopt_clean\nequiv_simple\nequiv_induct\nequiv_status -assert\n'
} > "$W/eq.ys"

# Registers are matched by NAME; a register renamed in the gate would silently go unchecked,
# so every gold register must exist in the gate (checked after the run, from the netlists).
regcheck() {
    python3 - "$W/gold.json" "$W/gate.json" <<'PY'
import json, sys
def regs(p, top):
    m = json.load(open(p))["modules"][top]
    q = set()
    for c in m["cells"].values():
        if "dff" in c["type"].lower() or "dlatch" in c["type"].lower():
            q.update(b for b in c["connections"]["Q"] if not isinstance(b, str))
    return {n for n, nn in m["netnames"].items()
            if not n.startswith("$") and any(b in q for b in nn["bits"] if not isinstance(b, str))}
g, t = regs(sys.argv[1], "gold"), regs(sys.argv[2], "gate")
miss = sorted(g - t)
print(f"  registers: {len(g)} in gold, {len(g & t)} matched in gate")
if miss:
    print("  UNMATCHED gold registers (renamed? they are NOT checked):", " ".join(miss[:20]))
    sys.exit(1)
PY
}
if "$YOSYS" "$W/eq.ys" > "$W/eq.log" 2>&1 && regcheck; then
    grep -E "Found [0-9]+ \\\$equiv cells|Of those cells [0-9]+ are proven" "$W/eq.log" | tail -2 | sed 's/^/  /'
    echo "== EQUIVALENT =="
else
    grep -E "Found [0-9]+ \\\$equiv|proven|unproven|ERROR" "$W/eq.log" | head -20 | sed 's/^/  /'
    cp "$W/eq.log" "$FAILLOG" && echo "  full log: $FAILLOG"
    echo "== NOT PROVEN EQUIVALENT =="
    exit 1
fi
