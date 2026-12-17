#!/usr/bin/env bash
# make opbench -- per-op-class latency in cycles, measured in simulation.
#
# For each op class, assembles a bare program that runs N back-to-back copies of the op (plus
# the same setup with N=0), runs both on the Verilator model, and reports
#   cycles/op = (cycles(N) - cycles(0)) / N
# Exact for this core: single-cycle, no caches, so every non-stalling instruction is 1 cycle.
# Round-trip rows (trap+handler+return) include their handler instructions -- see the label.
#
# Usage: scripts/opbench.sh [N]   (default N=64)
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM="$ROOT/sim/verilator"
N="${1:-64}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
CC=riscv64-unknown-elf-gcc
OBJCOPY=riscv64-unknown-elf-objcopy

make -C "$SIM" build >/dev/null 2>&1 || { echo "MODEL BUILD FAILED"; make -C "$SIM" build; exit 2; }

# name | label | setup asm | repeated op asm
# Registers: a0 = DMEM pointer, a1/a2 = operands, a3 = PAC signature, s0..s3 scratch.
CASES=(
"nop|addi (1 ALU op)||addi x0, x0, 0"
"lw|lw, security off||lw s0, 0(a0)"
"sw|sw, security off||sw a1, 0(a0)"
"lw_sec|lw, PMP+SPRR+APRR+EMTE on|SECON|lw s0, 0(a0)"
"sw_sec|sw, PMP+SPRR+APRR+EMTE on|SECON|sw a1, 0(a0)"
"pacia|PACIA (sign)||.insn r 0x0B, 0, 0, s0, a1, a2"
"autia|AUTIA (auth, passing)|.insn r 0x0B, 0, 0, a3, a1, a2|.insn r 0x0B, 0, 1, a3, a1, a2"
"mul|MUL||mul s0, a1, a2"
"mulh|MULH||mulh s0, a1, a2"
"div|DIV (typical)||div s0, a1, a2"
"div_small|DIV small/small|li a1, 7; li a2, 3|div s0, a1, a2"
"div_zero|DIV by zero|li a2, 0|div s0, a1, a2"
"div_ovf|DIV INT_MIN/-1|li a1, 0x80000000; li a2, -1|div s0, a1, a2"
"remu|REMU||remu s0, a1, a2"
"fadd|FADD.S (also FSUB, FMUL, FMADD forms)||fadd.s s0, a1, a2"
"fdiv|FDIV.S (also FSQRT)||fdiv.s s0, a1, a2"
"flt|FLT.S (also sign injection, min/max, class)||flt.s s0, a1, a2"
"fcvtws|FCVT.W.S||fcvt.w.s s0, a1"
"fcvtsw|FCVT.S.W||fcvt.s.w s0, a1"
"irg|IRG|li s1, 0x9; csrw 0x7CB, s1|.insn r 0x2B, 0, 0, s0, a0, x0"
"stg|STG|li s1, 0x9; csrw 0x7CB, s1|.insn r 0x2B, 1, 0, x0, a0, x0"
"ldg|LDG|li s1, 0x9; csrw 0x7CB, s1|.insn r 0x2B, 2, 0, s0, a0, x0"
"ecall|trap round trip: ecall + 3-instr handler + mret||ecall"
"genter|genter + gexit round trip (stub = gexit)|GXFSTUB|.insn r 0x5B, 0, 0, x0, x0, x0"
"gtrap|guarded trap round trip: ecall@G + 3-instr handler + gret|GXFTRAP|ecall"
)

asm_for() {   # $1 setup  $2 op  $3 reps
    local setup="$1" op="$2" reps="$3" pre="" body="$op"
    case "$setup" in
        SECON)
            # PMP entry0 NAPOT over all DMEM, RW (L=0 so M-mode is checked only via lock... use
            # U-irrelevant M-mode: lock it so the check is live), SPRR on (identity), APRR all-pass
            # locked-free, EMTE sync on (granule untagged, pointer tag 0 -> no fault).
            pre='li s1, 0x80000000 >> 2; li s2, (0x10000 >> 3) - 1; or s1, s1, s2; csrw 0x3B0, s1
                 li s1, 0x9B; csrw 0x3A0, s1
                 li s1, 0x80FAC688; csrw 0x7D0, s1
                 li s1, 0x0FFF; csrw 0x7CF, s1
                 li s1, 0x3; csrw 0x7CB, s1';;
        GXFSTUB)
            pre='la s1, gstub; csrw 0x7D1, s1';;
        GXFTRAP)
            # genter into a stub that runs the N ecalls guarded, then gexits.
            pre='la s1, gtvec; csrw 0x7D4, s1; la s1, gbody; csrw 0x7D1, s1
                 .insn r 0x5B, 0, 0, x0, x0, x0
                 j done'
            body="";;
        *) pre="$setup";;
    esac
    cat <<EOF
    .section .text
    .globl _start
_start:
    la t0, mtrap; csrw mtvec, t0
    li a0, 0x80000100
    li a1, 0x12345678
    li a2, 0x00abcdef
    $pre
    .rept $reps
    $body
    .endr
done:
    li t0, 0x10000000
    sw x0, 0(t0)
1:  j 1b
    .balign 4
mtrap:                      # M-mode handler: skip the trapping instruction
    csrr t1, mepc; addi t1, t1, 4; csrw mepc, t1
    mret
    .balign 4
gstub:                      # GXF entry stub
    .insn r 0x5B, 0, 1, x0, x0, x0
    .balign 4
gtvec:                      # guarded trap handler: skip via gxf_epc, gret
    csrr t1, 0x7D5; addi t1, t1, 4; csrw 0x7D5, t1
    .insn r 0x5B, 0, 2, x0, x0, x0
    .balign 4
gbody:
    .rept $([ "$setup" = GXFTRAP ] && echo "$reps" || echo 0)
    $op
    .endr
    .insn r 0x5B, 0, 1, x0, x0, x0
EOF
}

cycles_of() {   # $1 asm file
    local d="$WORK/b"; rm -rf "$d"; mkdir -p "$d"
    $CC -march=rv32im_zicsr_zfinx -mabi=ilp32 -nostdlib -nostartfiles -Wl,-Ttext=0 -Wl,--no-relax \
        -o "$d/t.elf" "$1" || return 1
    $OBJCOPY --only-section=.text* -O verilog --verilog-data-width=4 "$d/t.elf" "$SIM/imem.hex"
    echo "@00000000 00000000" > "$SIM/dmem.hex"
    ( cd "$SIM" && timeout 20 ./obj_dir/VTop </dev/null 2>&1 ) | sed -n 's/^\[BENCH\] cycles=\([0-9]\+\)/\1/p'
}

printf "%-12s %-58s %s\n" "case" "what" "cycles/op"
for c in "${CASES[@]}"; do
    IFS='|' read -r name label setup op <<<"$c"
    asm_for "$setup" "$op" 0  > "$WORK/z.S"
    asm_for "$setup" "$op" "$N" > "$WORK/n.S"
    c0="$(cycles_of "$WORK/z.S")"; cn="$(cycles_of "$WORK/n.S")"
    if [ -z "$c0" ] || [ -z "$cn" ]; then
        printf "%-12s %-58s %s\n" "$name" "$label" "FAIL (no EXIT)"; continue
    fi
    printf "%-12s %-58s %s\n" "$name" "$label" \
        "$(awk -v a="$cn" -v b="$c0" -v n="$N" 'BEGIN{printf "%.2f", (a-b)/n}')"
done
