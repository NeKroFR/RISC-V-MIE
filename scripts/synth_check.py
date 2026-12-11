#!/usr/bin/env python3
"""make synth-check -- the critical-path and size gate, per profile.

Synthesizes each profile (scripts/synth_top.py, ks-fast and ks-bal mappings) and compares
against scripts/synth_baseline.txt:
  - depth (2-input gate levels into the deepest endpoint): any increase fails;
  - cells (ks-fast netlist): more than +1% fails (abc's mapping drifts a little with
    unrelated edits).
A decrease is reported, not failed: rewrite the baseline to lock it in.

usage: synth_check.py [--config p1,p2,...] [--update]
  --update   rewrite the baseline lines of the profiles measured (the user's call, as for
             scripts/bench_baseline.txt)
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(ROOT)
BASELINE = "scripts/synth_baseline.txt"
ADDERS = ("ks-fast", "ks-bal")
CELL_TOL = 0.01


def depth(path):
    out = subprocess.run([sys.executable, "scripts/depth.py", path, "riscv_cpu", "--top-n", "1"],
                         capture_output=True, text=True, check=True).stdout.splitlines()
    for ln in out:
        m = re.match(r"\s*(\d+)\s", ln)
        if m:
            return int(m.group(1))
    sys.exit(f"synth_check: no depth in {path}")


def cells(path):
    return len(json.load(open(path))["modules"]["riscv_cpu"]["cells"])


def load():
    base = {}
    if os.path.exists(BASELINE):
        for ln in open(BASELINE):
            f = ln.split("#", 1)[0].split()
            if len(f) == 4:
                base[f[0]] = (int(f[1]), int(f[2]), int(f[3]))
    return base


def main():
    a = sys.argv[1:]
    update = "--update" in a
    profs = None
    if "--config" in a:
        profs = a[a.index("--config") + 1].split(",")
    if not profs:
        profs = subprocess.run([sys.executable, "scripts/config.py", "list"], capture_output=True,
                               text=True, check=True).stdout.split()
    r = subprocess.run([sys.executable, "scripts/synth_top.py", "--config", ",".join(profs),
                        "--adders", ",".join(ADDERS), "--keep-work"],
                       capture_output=True, text=True)
    if r.returncode:
        print(r.stdout[-2000:], r.stderr[-2000:])
        sys.exit("synth_check: synth-top failed")

    base, fail = load(), False
    print(f"{'profile':10} {'ks-fast':>8} {'ks-bal':>8} {'cells':>9}   baseline")
    got = {}
    for p in profs:
        d = f".synth_top/{p}"
        v = (depth(f"{d}/ks-fast.json"), depth(f"{d}/ks-bal.json"), cells(f"{d}/ks-fast.json"))
        got[p] = v
        b = base.get(p)
        note = "(none)"
        if b:
            note = f"{b[0]:>3} {b[1]:>3} {b[2]:>9}"
            bad = []
            if v[0] > b[0]: bad.append(f"ks-fast {b[0]} -> {v[0]}")
            if v[1] > b[1]: bad.append(f"ks-bal {b[1]} -> {v[1]}")
            if v[2] > b[2] * (1 + CELL_TOL): bad.append(f"cells {b[2]} -> {v[2]}")
            better = v[0] < b[0] or v[1] < b[1] or v[2] < b[2] * (1 - CELL_TOL)
            if bad:
                note += "   FAIL: " + ", ".join(bad)
                fail = True
            elif better:
                note += "   better (--update to lock in)"
        elif not update:
            fail = True
        print(f"{p:10} {v[0]:>8} {v[1]:>8} {v[2]:>9}   {note}")

    if update:
        base.update(got)
        with open(BASELINE, "w") as f:
            f.write("# make synth-check baseline: profile, depth ks-fast, depth ks-bal, cells (ks-fast).\n")
            f.write("# Rewritten by `make synth-check UPDATE=1`, with the user's go-ahead.\n")
            for p in sorted(base):
                f.write(f"{p} {base[p][0]} {base[p][1]} {base[p][2]}\n")
        print(f"== baseline written: {BASELINE} ==")
        return
    print("== synth-check FAILED ==" if fail else "== synth-check OK ==")
    sys.exit(1 if fail else 0)


if __name__ == "__main__":
    main()
