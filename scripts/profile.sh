#!/usr/bin/env bash
# make profile -- where do the bench programs spend their cycles?
#
# Builds a SEPARATE Verilator model from a scratch copy of src/rtl with event counters appended
# to riscv_cpu (the repo RTL is never touched), runs every self-checking program, and prints
# per program: total cycles, retired instructions, PAC stall cycles, M-ext stall cycles, traps,
# loads, stores. Use it to rank optimizations by what they would actually save on `make bench`.
#
# Usage: scripts/profile.sh [program]
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ONLY="${1:-}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/rtl" "$WORK/sim"
cp "$ROOT"/src/rtl/*.sv "$WORK/rtl/"
cp "$ROOT/sim/verilator/tb.cpp" "$WORK/sim/"

python3 - "$WORK/rtl/riscv_cpu.sv" <<'EOF'
import sys
p = sys.argv[1]; s = open(p).read()
prof = r'''
    // ---- profiling counters (scripts/profile.sh scratch copy only) ----
    int unsigned p_cyc, p_ret, p_pac, p_md, p_trap, p_ld, p_st, p_pacn, p_mdn;
    initial begin p_cyc=0; p_ret=0; p_pac=0; p_md=0; p_trap=0; p_ld=0; p_st=0; p_pacn=0; p_mdn=0; end
    always_ff @(posedge clk) if (!reset) begin
        p_cyc <= p_cyc + 1;
        if (!stall & ~exc_valid) p_ret <= p_ret + 1;
        if (stall & is_pac)      p_pac <= p_pac + 1;
        if (stall & is_muldiv)   p_md  <= p_md + 1;
        if (!stall & exc_valid)  p_trap <= p_trap + 1;
        if (!stall & is_load & ~trap_taken)  p_ld <= p_ld + 1;
        if (!stall & is_store & ~trap_taken) p_st <= p_st + 1;
        if (qarma_valid)  p_pacn <= p_pacn + 1;
        if (muldiv_valid) p_mdn <= p_mdn + 1;
    end
    // Print on the falling edge of the exit store's cycle: Top's $finish fires on the next
    // rising edge, and a same-edge $display would race it.
    always @(negedge clk) if (!reset) begin
        if (|mem_be && mem_addr == 32'h1000_0000)
            $display("[PROF] cycles=%0d retired=%0d pac_ops=%0d pac_stall=%0d md_ops=%0d md_stall=%0d traps=%0d loads=%0d stores=%0d",
                     p_cyc + 1, p_ret + 1, p_pacn, p_pac, p_mdn, p_md, p_trap, p_ld, p_st + 1);
    end
endmodule'''
i = s.rindex("endmodule")
open(p, "w").write(s[:i] + prof.lstrip("\n") + s[i+len("endmodule"):])   # prof ends in endmodule
EOF

SRCS="$WORK/rtl/mie_pkg.sv $(ls "$WORK"/rtl/*.sv | grep -v mie_pkg | sort | tr '\n' ' ')"
( cd "$WORK/sim" && verilator -Wall --cc --exe --build --build-jobs 0 --verilate-jobs 1 --assert --top-module Top \
    -Wno-DECLFILENAME -Wno-WIDTHEXPAND -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINMISSING \
    -Wno-CASEINCOMPLETE -Wno-WIDTHTRUNC -Wno-BLKSEQ --x-initial unique tb.cpp $SRCS >/dev/null 2>"$WORK/build.log" ) \
    || { echo "profile model build failed:"; cat "$WORK/build.log"; exit 2; }

printf "%-17s %7s %7s %8s %9s %7s %8s %6s %6s %6s\n" program cycles retired pac_ops pac_stall md_ops md_stall traps loads stores
for dir in "$ROOT"/programs/*/; do
    name="$(basename "$dir")"
    [ -f "$dir/main.c" ] || continue
    [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && continue
    grep -q "passed, " "$dir/main.c" || continue
    ( cd "$dir" && make >/dev/null 2>&1 ) || { echo "$name: build failed"; continue; }
    cp "$dir/imem.hex" "$dir/dmem.hex" "$WORK/sim/"
    out="$( cd "$WORK/sim" && timeout 20 ./obj_dir/VTop </dev/null 2>&1 )"; line="$(printf "%s\n" "$out" | grep -o "\[PROF\].*" | head -1)"; [ -z "$line" ] && printf "%s\n" "$out" | tail -3 >&2
    v() { printf '%s' "$line" | sed -n "s/.* $1=\([0-9]*\).*/\1/p"; }
    printf "%-17s %7s %7s %8s %9s %7s %8s %6s %6s %6s\n" "$name" \
        "$(printf '%s' "$line" | sed -n 's/.*cycles=\([0-9]*\).*/\1/p')" "$(v retired)" "$(v pac_ops)" \
        "$(v pac_stall)" "$(v md_ops)" "$(v md_stall)" "$(v traps)" "$(v loads)" "$(v stores)"
done
