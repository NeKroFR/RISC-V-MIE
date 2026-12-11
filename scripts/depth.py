#!/usr/bin/env python3
# Per-endpoint combinational depth of a flattened, gate-mapped yosys netlist (write_json after
# `abc -g simple`). Same metric as yosys `ltp -noff` (one level per combinational cell), but
# reported per ENDPOINT -- register D/enable/reset pins grouped by register, and output ports
# -- with the longest path traced back through the named RTL signals it crosses, so the
# critical path has named start and end points instead of a bare number.
#
# Usage: depth.py <netlist.json> [top] [--top-n N] [--grep REGEX] [--trace NAME]...
#   --top-n N    show the N deepest endpoints (default 15)
#   --grep RE    only endpoints whose name matches RE
#   --trace NAME print the full named path into endpoint NAME (repeatable)
#   --nets A,B   print the arrival depth (max over bits) of named internal nets A, B, ...
import json, re, sys
from collections import defaultdict

argv = sys.argv[1:]
opts = {"top_n": 15, "grep": None, "trace": [], "nets": []}
pos = []
i = 0
while i < len(argv):
    a = argv[i]
    if a == "--top-n": opts["top_n"] = int(argv[i + 1]); i += 2
    elif a == "--grep": opts["grep"] = re.compile(argv[i + 1]); i += 2
    elif a == "--trace": opts["trace"].append(argv[i + 1]); i += 2
    elif a == "--nets": opts["nets"] += argv[i + 1].split(","); i += 2
    else: pos.append(a); i += 1

data = json.load(open(pos[0]))
top = pos[1] if len(pos) > 1 else next(iter(data["modules"]))
mod = data["modules"][top]

def is_ff(t):
    return "DFF" in t or "DLATCH" in t or t in ("$_SR_",) or "MEM" in t

# Best (shortest, non-hidden) name for each bit; used for both labelling and tracing.
bit_name = {}
for nm, nn in mod["netnames"].items():
    hidden = nn.get("hide_name", 0) or nm.startswith("$")
    for k, b in enumerate(nn["bits"]):
        if isinstance(b, str):
            continue
        label = nm if len(nn["bits"]) == 1 else f"{nm}[{k}]"
        rank = (1 if hidden else 0, len(nm))
        if b not in bit_name or rank < bit_name[b][0]:
            bit_name[b] = (rank, label)

driver = {}           # bit -> (cell, [input bits])
endpoints = defaultdict(list)   # endpoint label -> [bits]
for cname, c in mod["cells"].items():
    t = c["type"]
    dirs = c.get("port_directions", {})
    conns = c["connections"]
    if is_ff(t):
        q = conns.get("Q", [None])[0]
        reg = bit_name.get(q, ((1, 0), cname))[1] if q is not None else cname
        reg = re.sub(r"\[\d+\]", "", reg)
        for p, bits in conns.items():
            if dirs.get(p) == "input":
                for b in bits:
                    if not isinstance(b, str):
                        endpoints[f"{reg} ({p})"].append(b)
        continue
    ins = [b for p, bits in conns.items() if dirs.get(p) == "input" for b in bits if not isinstance(b, str)]
    for p, bits in conns.items():
        if dirs.get(p) == "output":
            for b in bits:
                driver[b] = (cname, ins)

for pname, p in mod["ports"].items():
    if p["direction"] == "output":
        endpoints[f"port {pname}"].extend(b for b in p["bits"] if not isinstance(b, str))

sys.setrecursionlimit(1_000_000)
depth, pred = {}, {}
def d(b):
    # Iterative DFS (netlists are deep); depth = longest #combinational cells from a start.
    if b in depth:
        return depth[b]
    stack = [b]
    while stack:
        x = stack[-1]
        if x in depth:
            stack.pop(); continue
        if x not in driver:
            depth[x] = 0; pred[x] = None; stack.pop(); continue
        _, ins = driver[x]
        pending = [y for y in ins if y not in depth]
        if pending:
            stack.extend(pending); continue
        best, bp = -1, None
        for y in ins:
            if depth[y] > best:
                best, bp = depth[y], y
        depth[x] = best + 1 if ins else 1
        pred[x] = bp
        stack.pop()
    return depth[b]

rows = []
for ep, bits in endpoints.items():
    if opts["grep"] and not opts["grep"].search(ep):
        continue
    if not bits:   # every bit a constant (a port tied off in this build): no path
        continue
    best_b = max(bits, key=d)
    rows.append((d(best_b), ep, best_b))
rows.sort(reverse=True)

def trace(b):
    path = []
    while b is not None:
        path.append(b)
        b = pred.get(b)
    path.reverse()
    named, last = [], None
    for x in path:
        r, nm = bit_name.get(x, ((1, 0), None))
        if nm and r[0] == 0:
            base = re.sub(r"\[\d+\]$", "", nm)
            if base != last:
                named.append(f"{nm}@{depth[x]}")
                last = base
    return named

print(f"{'depth':>5}  endpoint")
for dep, ep, b in rows[: opts["top_n"]]:
    start = trace(b)[0] if trace(b) else "?"
    print(f"{dep:5d}  {ep:40s} <- from {start}")
for want in opts["trace"]:
    hits = [r for r in rows if want in r[1]]
    if not hits:
        print(f"\n(no endpoint matching {want!r})"); continue
    dep, ep, b = hits[0]
    print(f"\npath into {ep} (depth {dep}):\n  " + "\n  -> ".join(trace(b)))

if opts["nets"]:
    print("\nnet arrival depth:")
    for nm in opts["nets"]:
        nn = mod["netnames"].get(nm)
        bits = [b for b in (nn["bits"] if nn else []) if not isinstance(b, str)]
        print(f"  {nm:28s} {max(map(d, bits)) if bits else '(optimized away / constant)'}")
