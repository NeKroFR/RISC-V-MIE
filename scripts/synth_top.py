#!/usr/bin/env python3
# make synth-top -- logic depth of the WHOLE composed core (riscv_cpu), not just leaf modules.
#
# The full core is flattened and mapped to 2-input gates (yosys `abc -g simple`, same metric as
# `make synth`'s per-leaf `ltp`), then scripts/depth.py reports the depth into each named
# endpoint and traces the longest path. This is the measurement the per-leaf numbers cannot
# give: the security stack's checks compose IN SERIES in one cycle (address -> PMP match ->
# SPRR remap -> APRR mask -> MTE tag compare -> fault-priority merge -> trap -> pc_next).
#
# Variants tie CSR outputs to their reset/disabled values in a copy of csr_unit (the hardware
# a core WITHOUT that feature would have, after constant propagation), so the depth each
# feature adds to the load/store path can be read off:
#   secoff   -- no PMP entries, APRR all-pass, SPRR off, MTE off, KTRR unlocked, GXF off
#   pmp      -- + PMP
#   overlay  -- + SPRR + APRR (PMP permission overlays)
#   lsec     -- + EMTE (the brief's "PMP+SPRR+APRR+EMTE on"; KTRR + GXF still off)
#   full     -- everything (the real design: hardware must support every configuration)
# Adders: `ripple` = yosys's default $lcu techmap (what `make synth` uses); `ks` = Kogge-Stone
# prefix carry (+/choices/kogge-stone.v), closer to what a timing-driven tool would build.
# The default adder inflates every adder AND comparator (incl. PMP TOR compares) to ~2 levels
# per bit. abc's DEFAULT script (used by `make synth`) also restructures for area and loses
# the prefix structure (a bare 32-bit KS adder maps to 48 levels, vs 11 with `-fast`), so
# `ks-fast` (KS techmap + `abc -g simple -fast`) is the metric that tracks the RTL's own
# structure; `ks`/`ripple` are kept for continuity. `ks-bal` adds an AIG `balance` pass
# (`strash; balance; dretime; map`): it reassociates AND/OR trees by arrival depth, as any
# timing-driven flow does, so it doesn't charge the RTL for the order a late signal is ANDed
# into an enable chain. A real gain should show on ks-fast AND ks-bal; one that shows only on
# ks-fast is likely a reassociation a real tool would do anyway.
#
# Usage: synth_top.py [--variants full,secoff,...] [--adders ks,ripple] [--keep-work]
# Numbers are relative 2-input-gate levels, not ns. Uses yowasp-yosys (sandbox: the work dir
# must sit under the repo) or a system yosys.
import os, re, shutil, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)
YOSYS = shutil.which("yowasp-yosys") or shutil.which("yosys")
WORK = ".synth_top"

ORDER = ["mie_pkg", "alu", "controller", "csr_unit", "mte_unit", "muldiv_unit", "pmp_unit",
         "qarma64", "reg_file", "riscv_cpu"]

# Tie-offs, applied to the preprocessed csr_unit.sv copy. Each feature lists (regex, replacement).
SPRR_RESET = "{8'b0, 24'b111_110_101_100_011_010_001_000}"
TIE = {
    "pmp":  [(r"assign pmpcfg0_out = pmpcfg0;", "assign pmpcfg0_out = 32'b0;"),
             (r"assign pmpaddr_out\[(\d)\] = pmpaddr\[\d\];", r"assign pmpaddr_out[\1] = 32'b0;")],
    "aprr": [(r"assign aprr_out = aprr;", "assign aprr_out = 32'h0000_0FFF;")],
    "sprr": [(r"assign sprr_out = sprr;", f"assign sprr_out = {SPRR_RESET};")],
    "mte":  [(r"assign mte_ctrl_out\s*= mte_ctrl;", "assign mte_ctrl_out = 32'b0;")],
    "ktrr": [(r"assign ktrr_locked_out = ktrr_locked;", "assign ktrr_locked_out = 1'b0;")],
    # GXF off: PROTECT never set, G/GT constant 0 -- also inside csr_unit, so the guarded
    # trap-vector routing (gxf_tvec) folds away.
    "gxf":  [(r"assign gxf_protect_out = gxf_protect;", "assign gxf_protect_out = 1'b0;"),
             (r"\n(\s*)logic\s+G;", r"\n\1logic G_r; logic G; assign G = 1'b0;"),
             (r"\n(\s*)logic\s+GT;", r"\n\1logic GT_r; logic GT; assign GT = 1'b0;"),
             (r"\bG(\s*)<=", r"G_r\1<="), (r"\bGT(\s*)<=", r"GT_r\1<=")],
}
FEATURES = ["pmp", "aprr", "sprr", "mte", "ktrr", "gxf"]
VARIANTS = {   # features left ON
    "full":    FEATURES,
    "lsec":    ["pmp", "aprr", "sprr", "mte"],
    "overlay": ["pmp", "aprr", "sprr"],
    "pmp":     ["pmp"],
    "secoff":  [],
}
ENDPOINTS = [("pc (D)", "pc_next -> PC register"),
             ("csr.mtval (D)", "trap value -> mtval"),
             ("register_file_inst.rf (E)", "regfile write-enable"),
             ("port mem_be", "store byte-enables (commit)"),
             ("port mem_addr", "data address (AGU)")]


def prep(variant):
    d = f"{WORK}/{variant}"
    shutil.rmtree(d, ignore_errors=True)
    subprocess.run([sys.executable, "scripts/ys_pp.py", d] + [f"src/rtl/{m}.sv" for m in ORDER],
                   check=True)
    p = f"{d}/csr_unit.sv"
    s = open(p).read()
    for feat in FEATURES:
        if feat in VARIANTS[variant]:
            continue
        for pat, rep in TIE[feat]:
            s, n = re.subn(pat, rep, s)
            if n == 0:
                sys.exit(f"tie-off {feat}: pattern {pat!r} matched nothing in csr_unit -- update TIE")
    open(p, "w").write(s)
    return d


def run(variant, adder):
    d = f"{WORK}/{variant}"
    tm = "techmap" if adder == "ripple" else "techmap -map +/techmap.v -map +/choices/kogge-stone.v"
    abc = ("abc -g simple -fast" if adder.endswith("-fast")
           else 'abc -g simple -script "+strash;balance;dretime;map"' if adder.endswith("-bal")
           else "abc -g simple")
    ys = f"{d}/{adder}.ys"
    files = " ".join(f"{d}/{m}.sv" for m in ORDER)
    open(ys, "w").write(f"""read_verilog -sv {files}
hierarchy -top riscv_cpu
proc; chformal -remove; flatten; memory_map; opt -full; {tm}; opt -full
{abc}
opt_clean
ltp -noff
write_json {d}/{adder}.json
""")
    log = f"{d}/{adder}.log"
    with open(log, "w") as fh:
        r = subprocess.run([YOSYS, ys], stdout=fh, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        return variant, adder, None, f"yosys failed, see {log}"
    m = re.search(r"Longest topological path in riscv_cpu \(length=(\d+)\)", open(log).read())
    out = subprocess.run([sys.executable, "scripts/depth.py", f"{d}/{adder}.json", "riscv_cpu",
                          "--top-n", "100000"], capture_output=True, text=True).stdout
    dep = {}
    for ln in out.splitlines()[1:]:
        mm = re.match(r"\s*(\d+)\s+(.*?)\s+<- from", ln)
        if mm:
            dep[mm.group(2)] = int(mm.group(1))
    return variant, adder, (int(m.group(1)) if m else None, dep), None


def main():
    args = sys.argv[1:]
    variants = list(VARIANTS)
    adders = ["ks-fast", "ks-bal", "ks", "ripple"]
    keep = "--keep-work" in args
    if "--variants" in args:
        variants = args[args.index("--variants") + 1].split(",")
    if "--adders" in args:
        adders = args[args.index("--adders") + 1].split(",")
    if not YOSYS:
        sys.exit("yosys not found. Install the no-root WASM build:  pip install yowasp-yosys")
    for v in variants:
        prep(v)
    jobs = [(v, a) for v in variants for a in adders]
    print(f"synthesizing {len(jobs)} flat netlists (~2-3 min each, run in parallel)...", flush=True)
    with ThreadPoolExecutor(max_workers=min(len(jobs), max(1, (os.cpu_count() or 2) // 2))) as ex:
        results = list(ex.map(lambda j: run(*j), jobs))
    res = {(v, a): (r, e) for v, a, r, e in results}
    for a in adders:
        print(f"\n== adder mapping: {a} ==")
        hdr = f"{'endpoint':38s}" + "".join(f"{v:>9s}" for v in variants)
        print(hdr); print("-" * len(hdr))
        row = f"{'longest path (whole core)':38s}"
        for v in variants:
            r, e = res[(v, a)]
            row += f"{(r[0] if r else 'ERR'):>9}"
        print(row)
        for ep, label in ENDPOINTS:
            row = f"{label:38s}"
            for v in variants:
                r, e = res[(v, a)]
                row += f"{(r[1].get(ep, '-') if r else 'ERR'):>9}"
            print(row)
        for v in variants:
            if res[(v, a)][1]:
                print(f"  {v}: {res[(v, a)][1]}")
    print("\nTrace a path:  python3 scripts/depth.py .synth_top/<variant>/<adder>.json riscv_cpu "
          "--trace 'pc (D)'   (rerun with --keep-work)")
    if not keep:
        shutil.rmtree(WORK, ignore_errors=True)


if __name__ == "__main__":
    main()
