#!/usr/bin/env bash
# make equiv-selftest -- check that `make equiv` can still tell designs apart.
#
# An equivalence checker that "proves" everything looks exactly like one that works. Until
# 7cafb5a it silently treated black-box outputs as fixed values, so a wrong gate passed (see
# devdocs/STATE.md). This script guards against that class of bug: it builds a gate from a git
# ref (default HEAD), applies one known-bad mutation at a time, and requires `scripts/equiv.sh`
# to REJECT each one. The unmutated copy must be proven equivalent first.
#
# The mutants cover each black box (its outputs must be free variables in the proof), the
# fault priority, and the one-way locks. Each mutation is a literal text replacement: if a
# pattern stops matching after an RTL edit, the script reports it as STALE and fails, so
# the list is kept in step with the RTL instead of silently testing nothing.
#
# Usage: scripts/equiv_selftest.sh [git-ref]     (several minutes: one proof per mutant)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REF="${1:-HEAD}"
G=".synth_eqst"   # under the repo: the yowasp sandbox only sees the cwd
MODS="mie_pkg alu bitmanip_unit controller csr_unit fpu_unit mte_unit muldiv_unit pmp_unit qarma64 reg_file riscv_cpu rvc_expand"
rm -rf "$G"; mkdir -p "$G/pristine" "$G/gate"
trap 'rm -rf "$G"' EXIT
for m in $MODS; do
    git cat-file -e "$REF:src/rtl/$m.sv" 2>/dev/null || continue   # added after REF
    git show "$REF:src/rtl/$m.sv" > "$G/pristine/$m.sv" || exit 2
done

# name | file | text to find (must occur exactly once) | replacement
MUTANTS=(
  "bb-mte: MTE fault ignored|riscv_cpu|assign f_mte    = tag_sync_fault;|assign f_mte    = 1'b0;"
  "bb-regfile: rs1 dropped from the address|riscv_cpu|assign agu_addr = rd1 + agu_imm;|assign agu_addr = agu_imm;"
  "bb-qarma: one PAC bit not compared|riscv_cpu|(qarma_result[31:0] != rd3)|(qarma_result[31:1] != rd3[31:1])"
  "bb-muldiv: M-ext result bit 0 lost|riscv_cpu|4'b1001: result = muldiv_result;|4'b1001: result = {muldiv_result[31:1], 1'b0};"
  "priority: PMP store vs MTE swapped|riscv_cpu|(f_pstore ? pstore_cause : (f_mte ? CAUSE_MTE : 5'd0))|(f_mte ? CAUSE_MTE : (f_pstore ? pstore_cause : 5'd0))"
  "pmp: U-mode no-match allowed|pmp_unit|assign u_nomatch_d = (data_priv == 2'b00) & any_active;|assign u_nomatch_d = 1'b0;"
  "lock: SPRR writable when locked|csr_unit|& ~sprr[30]) & ~exc_valid|) & ~exc_valid"
  "lock: APRR can widen when locked|csr_unit|aprr[11:0] & csr_new_val[11:0]|csr_new_val[11:0]"
  "lock: PMP TOR base writable|csr_unit|(pmpcfg_m[8*(i+1)+7] & (pmpcfg_m[8*(i+1)+3 +: 2] == 2'b01))|1'b0"
  "gxf: guarded trap writes mstatus|csr_unit|assign en_mstatus = exc_valid ? (go & ~g_trap)|assign en_mstatus = exc_valid ? (go)"
)

# Own work dir and fail log, so a concurrent `make equiv` and the user's .equiv-fail.log are
# left alone.
run_equiv() { GATE="$G/gate" EQUIV_WORK="$G/work" EQUIV_FAIL_LOG="$G/fail.log" \
                bash scripts/equiv.sh "$REF" > "$G/last.log" 2>&1; }
# A real rejection: equiv_status's final count of unproven points ("... and N are unproven",
# N > 0), or a changed set of free inputs. Anything else (a yosys error, a prep failure, an
# unmatched register) is a broken run, not a rejection. (Not "N unproven" alone: equiv_simple
# logs "Found N unproven $equiv cells" on every run before proving anything.)
rejected() { grep -Eq "and [1-9][0-9]* are unproven|input ports differ" "$G/last.log"; }

fail=0
cp "$G"/pristine/*.sv "$G/gate/"
if run_equiv; then
    echo "  ok      unmutated copy of $REF is proven equivalent"
else
    echo "  FAIL    unmutated copy of $REF is NOT proven equivalent (tool broken):"
    tail -5 "$G/last.log"; exit 1
fi

for entry in "${MUTANTS[@]}"; do
    IFS='|' read -r name file find repl <<< "$entry"
    cp "$G"/pristine/*.sv "$G/gate/"
    if ! python3 - "$G/gate/$file.sv" "$find" "$repl" <<'PY'
import sys
p, a, b = sys.argv[1:4]
s = open(p).read()
if s.count(a) != 1:
    sys.exit(1)
open(p, "w").write(s.replace(a, b))
PY
    then
        echo "  STALE   $name (pattern not found exactly once in $file.sv)"; fail=1; continue
    fi
    if run_equiv; then
        echo "  FAIL    $name: proved equivalent (the checker missed a real change)"; fail=1
    elif rejected; then
        echo "  ok      $name: rejected"
    else
        echo "  FAIL    $name: equiv.sh broke instead of rejecting:"; tail -4 "$G/last.log"; fail=1
    fi
done
[ $fail -eq 0 ] && echo "== equiv self-test OK (${#MUTANTS[@]} mutants rejected) ==" || echo "== equiv self-test FAILED =="
exit $fail
