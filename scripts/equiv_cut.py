#!/usr/bin/env python3
# Cut black-box cells out of a flattened yosys JSON netlist, for `make equiv`.
# Each black-box OUTPUT becomes a primary input named bb.<instance>.<port> -- a free variable,
# shared between gold and gate because the name is the same on both sides -- each black-box
# INPUT a primary output of the same form (a proof obligation), and the cell is removed.
# The top module is renamed to <new-top-name> and every other module is dropped.
# Usage: equiv_cut.py <in.json> <out.json> <new-top-name> "<black-box module names>"
import json
import sys

src, dst, name, boxes = sys.argv[1], sys.argv[2], sys.argv[3], set(sys.argv[4].split())
d = json.load(open(src))
top = d["modules"]["riscv_cpu"]
seen = set()
for cname, c in list(top["cells"].items()):
    if c["type"] not in boxes:
        continue
    dirs = c.get("port_directions", {})
    if set(dirs) != set(c["connections"]):
        sys.exit(f"equiv_cut: black box {cname} ({c['type']}) lacks port directions")
    for port, bits in c["connections"].items():
        pname = f"bb.{cname}.{port}"
        if pname in top["ports"]:
            sys.exit(f"equiv_cut: port name clash {pname}")
        top["ports"][pname] = {"direction": "input" if dirs[port] == "output" else "output",
                               "bits": bits}
    del top["cells"][cname]
    seen.add(c["type"])
if seen != boxes:
    sys.exit(f"equiv_cut: black box module(s) not instantiated: {sorted(boxes - seen)}")
d["modules"] = {name: top}
json.dump(d, open(dst, "w"))
print(f"  {name}: cut black boxes {sorted(seen)}")
