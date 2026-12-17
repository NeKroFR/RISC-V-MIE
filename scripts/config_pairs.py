#!/usr/bin/env python3
# Core configurations that together contain every valid pair of settings (make config-pairs).
#
# There are about 6.4 million valid configurations. Most interaction bugs need only two settings
# to meet, and some 20 builds are enough to have each pair (feature X on/off with feature Y
# on/off, or with a PMP size) at least once. Writes <outdir>/pwNN.cfg, in the format of
# configs/*.cfg; the set is the same on every run (fixed seed).
#
# Usage: config_pairs.py <outdir>
import itertools
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from config import DEFAULTS  # noqa: E402

FEATURES = ("ENABLE_M ENABLE_PAC ENABLE_KTRR ENABLE_MTE ENABLE_EMTE ENABLE_APRR ENABLE_SPRR ENABLE_GXF "
            "ENABLE_ZIFENCEI ENABLE_ZICNTR ENABLE_IRQ ENABLE_A ENABLE_ZBA ENABLE_ZBB ENABLE_ZBS "
            "ENABLE_C ENABLE_ZKR ENABLE_SDTRIG ENABLE_ZFINX").split()
PMP = [0, 1, 2, 4, 5, 8, 16]     # none, one, a TOR pair, the default, past one pmpcfg register, ...
KEYS = FEATURES + ["PMP_ENTRIES"]
TRIES = 3000
rng = random.Random(2026)


def ok(c):                       # the rules of config.py and riscv_cpu
    return (not (c["ENABLE_EMTE"] and not c["ENABLE_MTE"])
            and not ((c["ENABLE_APRR"] or c["ENABLE_SPRR"]) and c["PMP_ENTRIES"] == 0))


def draw():
    while True:
        c = {f: rng.randint(0, 1) for f in FEATURES}
        c["PMP_ENTRIES"] = rng.choice(PMP)
        if ok(c):
            return c


def pairs(c):
    return {(a, c[a], b, c[b]) for a, b in itertools.combinations(KEYS, 2)}


def possible(a, x, b, y):        # can this pair occur in a valid configuration?
    ruled = ("ENABLE_MTE", "ENABLE_EMTE", "ENABLE_APRR", "ENABLE_SPRR")
    for bits in itertools.product((0, 1), repeat=4):
        for n in PMP:
            c = dict(zip(ruled, bits), PMP_ENTRIES=n)
            c[a], c[b] = x, y
            if ok(c):
                return True
    return False


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: config_pairs.py <outdir>")
    if set(KEYS) != set(DEFAULTS):
        sys.exit(f"config_pairs: parameter list differs from config.py: {sorted(set(KEYS) ^ set(DEFAULTS))}")
    values = {f: (0, 1) for f in FEATURES}
    values["PMP_ENTRIES"] = PMP
    need = {(a, x, b, y) for a, b in itertools.combinations(KEYS, 2)
            for x in values[a] for y in values[b] if possible(a, x, b, y)}
    total, rows = len(need), []
    while need:                  # greedy: the draw that adds the most missing pairs
        best = max((draw() for _ in range(TRIES)), key=lambda c: len(pairs(c) & need))
        new = pairs(best) & need
        if not new:              # only rare pairs left: aim at one
            a, x, b, y = min(need, key=str)
            while True:
                best = draw()
                best[a], best[b] = x, y
                if ok(best):
                    break
            new = pairs(best) & need
        need -= new
        rows.append(best)
    os.makedirs(sys.argv[1], exist_ok=True)
    for i, c in enumerate(rows):
        with open(os.path.join(sys.argv[1], f"pw{i:02d}.cfg"), "w") as f:
            f.writelines(f"{k}={c[k]}\n" for k in KEYS)
    print(f"{len(rows)} configurations cover all {total} valid pairs of settings")


if __name__ == "__main__":
    main()
