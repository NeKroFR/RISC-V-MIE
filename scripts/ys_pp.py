#!/usr/bin/env python3
# Preprocess the MIE RTL into a form yosys's (non-Verific) SystemVerilog frontend accepts,
# WITHOUT changing datapath logic, so `make synth` can report per-module logic depth.
#
# Four transforms, all cosmetic to synthesis:
#   1. strip SVA (named `property` blocks + concurrent assert/assume/cover property);
#   2. rewrite `return EXPR;` inside functions to `<fname> = EXPR;` (the frontend chokes on
#      `return` with a compound expression, but accepts function-name assignment);
#   3. move `import pkg::*;` that sits between the module name and its port list to file scope;
#   4. flatten unpacked array PORTS (`... name [N]`) to a packed bus + a local unpacked array.
#
# Usage: ys_pp.py <out_dir> <file.sv>...   (writes massaged copies into out_dir)
import re, sys, os


def strip_sva(lines):
    out, i = [], 0
    while i < len(lines):
        st = lines[i].strip()
        if st.startswith("property "):                       # named property ... endproperty
            while i < len(lines) and "endproperty" not in lines[i]:
                i += 1
            i += 1
            continue
        if re.search(r"\b(assert|assume|cover)\s+property\b", st):  # concurrent assertion
            depth, started = 0, False
            while i < len(lines):
                for ch in lines[i]:
                    if ch == "(":
                        depth += 1; started = True
                    elif ch == ")":
                        depth -= 1
                i += 1
                if started and depth <= 0:
                    break
            continue
        out.append(lines[i]); i += 1
    return out


def fix_return(lines):
    out, fname = [], None
    for ln in lines:
        m = re.search(r"\bfunction\b.*?\b(\w+)\s*\(", ln)
        if m:
            fname = m.group(1)
        if "endfunction" in ln:
            out.append(ln); fname = None; continue
        if fname and re.search(r"\breturn\b", ln):
            ln = re.sub(r"\breturn\b", f"{fname} =", ln)
        out.append(ln)
    return out


def move_import(s):
    return re.sub(r"module\s+(\w+)\s*\n\s*import\s+([\w:]+::\*)\s*;\s*\n\s*\(",
                  r"import \2;\nmodule \1\n(", s)


def flatten_array_ports(s):
    port_re = re.compile(
        r"^(\s*)(input|output|inout)\s+(logic|wire|reg)\s+\[(\d+):0\]\s+(\w+)\s*\[(\d+)\]\s*(,?)\s*$",
        re.M)
    injects = []

    def repl(m):
        indent, dirn, typ, hi, name, n, comma = m.groups()
        hi, n = int(hi), int(n); w = hi + 1
        injects.append((dirn, typ, hi, name, n, w))
        return f"{indent}{dirn}  {typ} [{w*n-1}:0] {name}__f{comma}"

    s = port_re.sub(repl, s)
    if not injects:
        return s
    blk = []
    for dirn, typ, hi, name, n, w in injects:
        blk.append(f"    {typ} [{hi}:0] {name} [{n}];")
        for k in range(n):
            slc = f"{name}__f[{w*(k+1)-1}:{w*k}]"
            blk.append(f"    assign {name}[{k}] = {slc};" if dirn == "input"
                       else f"    assign {slc} = {name}[{k}];")
    inject = "\n".join(blk)
    out, done = [], False
    for ln in s.split("\n"):
        out.append(ln)
        if not done and ln.strip() == ");":     # first port-list close
            out.append(inject); done = True
    return "\n".join(out)


def process(src):
    s = "\n".join(fix_return(strip_sva(src.split("\n"))))
    return flatten_array_ports(move_import(s))


def main():
    out_dir, files = sys.argv[1], sys.argv[2:]
    os.makedirs(out_dir, exist_ok=True)
    for f in files:
        with open(f) as fh:
            open(os.path.join(out_dir, os.path.basename(f)), "w").write(process(fh.read()))


if __name__ == "__main__":
    main()
