#!/usr/bin/env bash
# make synth -- per-module combinational logic depth via yosys `ltp`.
#
# Reports the longest topological path (in 2-input gates, after `abc -g simple`) between
# registers for each leaf module -- a tool-free RELATIVE proxy for the critical path, not
# nanoseconds (a real STA needs a target PDK/FPGA + Liberty). Uses the no-root WASM build
# `yowasp-yosys` if present, else a system `yosys`. The RTL is massaged by scripts/ys_pp.py
# first (SVA stripped, array ports flattened, etc.) because this frontend can't parse the
# raw SV; the massaging is cosmetic to logic depth. Originals are never touched.
#
# The full riscv_cpu/csr_unit do not elaborate under this frontend (package functions +
# unpacked array ports), so this reports per-LEAF-module depth. That is enough to rank the
# critical path: after the B3 fix the deepest block is muldiv_unit (~one adder/cycle), the
# security stack (pmp/mte) is well below, and alu is base-ISA only.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

YOSYS="$(command -v yowasp-yosys || command -v yosys || true)"
if [ -z "$YOSYS" ]; then
    echo "yosys not found. Install the no-root WASM build:  pip install yowasp-yosys" >&2
    exit 2
fi

# Work dir must live UNDER the repo: the yowasp-yosys WASM sandbox only sees the current
# directory, not /tmp. Referenced by relative path so the sandbox can read it.
TMP=".synth_work"
rm -rf "$TMP"
trap 'rm -rf "$TMP"' EXIT
python3 scripts/ys_pp.py "$TMP" src/rtl/*.sv

# Leaf modules on the single-cycle datapath. qarma64 is multi-cycle (own stall) and slow to
# map, so it is omitted; add it here if you want its inter-register depth too.
MODULES="${SYNTH_MODULES:-alu bitmanip_unit rvc_expand muldiv_unit fpu_unit controller reg_file pmp_unit mte_unit}"

printf "%-14s %s\n" "module" "longest comb. path (2-input gates)"
printf "%-14s %s\n" "--------------" "----------------------------------"
for m in $MODULES; do
    cat > "$TMP/$m.ys" <<EOF
read_verilog -sv $TMP/$m.sv
hierarchy -top $m
proc; chformal -remove; flatten; memory_map; opt -full; techmap; opt -full
abc -g simple
opt_clean
ltp -noff
EOF
    n="$("$YOSYS" "$TMP/$m.ys" 2>/dev/null \
         | sed -n 's/.*Longest topological path in .* (length=\([0-9]*\)).*/\1/p' | head -1)"
    printf "%-14s %s\n" "$m" "${n:-<synth failed>}"
done

echo
echo "Note: relative logic-level counts, not ns. RV32M is iterative (muldiv_unit, ~one adder"
echo "per cycle); the old single-cycle combinational MUL/DIV in alu (was ~1060) is gone (B3)."
