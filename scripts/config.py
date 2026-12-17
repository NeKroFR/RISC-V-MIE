#!/usr/bin/env python3
# Core configurations: configs/<name>.cfg, one PARAM=value per line (# comments). A parameter
# a profile leaves out keeps its default (the full core). This script is the one reader of
# those files; the flows ask it for what they need:
#
#   config.py <name> vparams    Verilator overrides:   -GENABLE_PAC=0 ...
#   config.py <name> chparam    yosys overrides:       -set ENABLE_PAC 0 ...
#   config.py <name> cflags     program defines:       -DCFG_PAC=0 ... (config_test)
#   config.py <name> march      -march for programs:   rv32ima_zicsr / rv32i_zicsr
#   config.py <name> features   what the build has:    m pac ktrr pmp1 .. pmp16 mte emte ...
#   config.py <name> has <tok>  exit 0 iff the build has every feature token given
#   config.py <name> missing <file>   print the `requires` tokens the build lacks (none: empty)
#   config.py list              the profiles
#
# CONFIG_DIR=<dir> reads the .cfg files from another directory (make config-pairs).
#
# Feature tokens (for programs/<name>/requires): m pac ktrr mte emte aprr sprr gxf zifencei
# zicntr irq a zba zbb zbs c zkr sdtrig zfinx, and pmpN (at least N PMP entries).
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CFGS = os.environ.get("CONFIG_DIR") or os.path.join(ROOT, "configs")
DEFAULTS = {"ENABLE_M": 1, "ENABLE_PAC": 1, "ENABLE_KTRR": 1, "PMP_ENTRIES": 4,
            "ENABLE_MTE": 1, "ENABLE_EMTE": 1, "ENABLE_APRR": 1, "ENABLE_SPRR": 1,
            "ENABLE_GXF": 1, "ENABLE_ZIFENCEI": 1, "ENABLE_ZICNTR": 1, "ENABLE_IRQ": 1,
            "ENABLE_A": 1, "ENABLE_ZBA": 1, "ENABLE_ZBB": 1, "ENABLE_ZBS": 1, "ENABLE_C": 1,
            "ENABLE_ZKR": 1, "ENABLE_SDTRIG": 1, "ENABLE_ZFINX": 1}


def load(name):
    path = os.path.join(CFGS, f"{name}.cfg")
    if not os.path.exists(path):
        sys.exit(f"config: no such profile '{name}' (configs/*.cfg: {' '.join(profiles())})")
    params = dict(DEFAULTS)
    for n, line in enumerate(open(path), 1):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        key, sep, val = (s.strip() for s in line.partition("="))
        if not sep or key not in DEFAULTS or not val.isdigit():
            sys.exit(f"{path}:{n}: expected one of {', '.join(DEFAULTS)} = <number>")
        params[key] = int(val)
    # Same rules riscv_cpu enforces at elaboration, so a bad profile fails here first (yosys
    # chparam would truncate an out-of-range bit silently).
    for k, v in params.items():
        if k.startswith("ENABLE_") and v not in (0, 1):
            sys.exit(f"{path}: {k} must be 0 or 1, got {v}")
    if not 0 <= params["PMP_ENTRIES"] <= 16:
        sys.exit(f"{path}: PMP_ENTRIES must be 0..16, got {params['PMP_ENTRIES']}")
    if params["ENABLE_EMTE"] and not params["ENABLE_MTE"]:
        sys.exit(f"{path}: ENABLE_EMTE needs ENABLE_MTE")
    if (params["ENABLE_APRR"] or params["ENABLE_SPRR"]) and params["PMP_ENTRIES"] == 0:
        sys.exit(f"{path}: ENABLE_APRR/ENABLE_SPRR need PMP_ENTRIES > 0")
    return params


def profiles():
    return sorted(f[:-4] for f in os.listdir(CFGS) if f.endswith(".cfg"))


def features(p):
    f = [k[len("ENABLE_"):].lower() for k, v in p.items() if k.startswith("ENABLE_") and v]
    return f + [f"pmp{i}" for i in range(1, p["PMP_ENTRIES"] + 1)]


def overrides(p):
    return [(k, v) for k, v in p.items() if v != DEFAULTS[k]]


def main():
    a = sys.argv[1:]
    if a[:1] == ["list"]:
        print(" ".join(profiles()))
        return
    if len(a) < 2:
        sys.exit(__doc__ or "usage: config.py <name> vparams|chparam|cflags|march|features|has|missing")
    p, what = load(a[0]), a[1]
    if what == "vparams":
        print(" ".join(f"-G{k}={v}" for k, v in overrides(p)))
    elif what == "chparam":
        print(" ".join(f"-set {k} {v}" for k, v in overrides(p)))
    elif what == "cflags":
        print(" ".join(f"-DCFG_{k[len('ENABLE_'):] if k.startswith('ENABLE_') else 'PMP'}={v}"
                       for k, v in p.items()))
    elif what == "march":
        print("rv32i" + ("m" if p["ENABLE_M"] else "") + ("a" if p["ENABLE_A"] else "")
              + ("c" if p["ENABLE_C"] else "") + "_zicsr"
              + ("_zifencei" if p["ENABLE_ZIFENCEI"] else "")
              + "".join(f"_{z}" for z in ("zba", "zbb", "zbs", "zfinx") if p[f"ENABLE_{z.upper()}"]))
    elif what == "features":
        print(" ".join(features(p)))
    elif what == "has":
        sys.exit(0 if set(a[2:]) <= set(features(p)) else 1)
    elif what == "missing":
        need = [t for ln in (open(a[2]) if os.path.exists(a[2]) else [])
                for t in ln.split("#", 1)[0].split()]
        known = set(features(dict(DEFAULTS, PMP_ENTRIES=16)))   # the largest build
        bad = [t for t in need if t not in known]
        if bad:
            sys.exit(f"{a[2]}: unknown feature token(s) {' '.join(bad)} (known: {' '.join(sorted(known))})")
        print(" ".join(t for t in need if t not in features(p)))
    else:
        sys.exit(f"config: unknown query '{what}'")


if __name__ == "__main__":
    main()
