#!/usr/bin/env python3
# Preprocess the MIE RTL into a form yosys's (non-Verific) SystemVerilog frontend accepts,
# WITHOUT changing datapath logic, so `make synth` can report logic depth -- per leaf module
# and for the whole composed core (riscv_cpu).
#
# Transforms, all cosmetic to synthesis (each preserves the logic function exactly):
#   1. strip SVA (named `property` blocks + concurrent assert/assume/cover property);
#   2. rewrite `return EXPR;` inside functions to `<fname> = EXPR;` (the frontend chokes on
#      `return` with a compound expression, but accepts function-name assignment);
#   3. move `import pkg::*;` that sits between the module name and its parameter/port list to
#      file scope;
#   4. flatten unpacked array PORTS (`... name [N]`) to a packed bus + a local unpacked array;
#   5. expand a whole-array `assign A = B;` onto a flattened output-array port into per-element
#      assigns (csr_unit's `pmpaddr_out = pmpaddr`);
#   6. in an instantiating module, an unpacked array wired to a flattened port of a child is
#      re-declared as a packed bus (`<sig>__bus`) and connected to the child's `<port>__f`;
#      any other reader sees it through a per-element alias (riscv_cpu's `pmpaddr`). Assumes
#      the array is driven only through a child's output port, which is the case here;
#   7. copy package functions into every module that imports the package (the frontend
#      asserts on package-scoped function calls); constants stay in the package;
#   8. hoist block-local declarations out of an `always_comb` (with an initializer, the
#      initializer becomes the block's first blocking assignment -- same semantics).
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
    return re.sub(r"module\s+(\w+)\s*\n\s*import\s+([\w:]+::\*)\s*;\s*\n\s*(#\s*)?\(",
                  r"import \2;\nmodule \1\n\3(", s)


def inject_after_ports(s, text):
    out, done = [], False
    for ln in s.split("\n"):
        out.append(ln)
        if not done and ln.strip() == ");":     # first port-list close
            out.append(text); done = True
    return "\n".join(out)


def flatten_array_ports(s):
    """Returns (new_source, {port: (dir, elem_width, count)})."""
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
        return s, {}
    blk = []
    for dirn, typ, hi, name, n, w in injects:
        blk.append(f"    {typ} [{hi}:0] {name} [{n}];")
        for k in range(n):
            slc = f"{name}__f[{w*(k+1)-1}:{w*k}]"
            blk.append(f"    assign {name}[{k}] = {slc};" if dirn == "input"
                       else f"    assign {slc} = {name}[{k}];")
        if dirn == "output":   # (5) whole-array assign onto this output -> per element
            s = re.sub(rf"^(\s*)assign\s+{name}\s*=\s*(\w+)\s*;",
                       lambda m: "\n".join(f"{m.group(1)}assign {name}[{k}] = {m.group(2)}[{k}];"
                                           for k in range(n)), s, flags=re.M)
    return inject_after_ports(s, "\n".join(blk)), {nm: (d, w, n) for d, _, _, nm, n, w in injects}


def rewire_array_instances(s, flat_ports):
    # (6) for each instance of a module with flattened ports, rewrite `.port(sig)` where sig is
    # a local unpacked array into `.port__f(sig__bus)`.
    arrays = {m.group(2): (int(m.group(1)) + 1, int(m.group(3)))
              for m in re.finditer(r"^\s*logic\s+\[(\d+):0\]\s+(\w+)\s*\[(\d+)\]\s*;", s, re.M)}
    used = set()
    for mod, ports in flat_ports.items():
        # optional `#( .P(v), ... )` parameter override between the module and instance names
        params = r"(?:#\s*\((?:[^()]|\([^()]*\))*\)\s*)?"
        for inst in re.finditer(rf"\b{mod}\s+{params}(\w+)\s*\((.*?)\);", s, re.S):
            body = inst.group(2)
            new = body
            for port in ports:
                m = re.search(rf"\.{port}\s*\(\s*(\w+)\s*\)", new)
                if m and m.group(1) in arrays:
                    used.add(m.group(1))
                    new = new.replace(m.group(0), f".{port}__f({m.group(1)}__bus)")
            if new != body:
                s = s.replace(body, new, 1)
    for sig in used:
        w, n = arrays[sig]
        alias = [f"logic [{w*n-1}:0] {sig}__bus;", f"logic [{w-1}:0] {sig} [{n}];"]
        alias += [f"assign {sig}[{k}] = {sig}__bus[{w*(k+1)-1}:{w*k}];" for k in range(n)]
        s = re.sub(rf"^(\s*)logic\s+\[\d+:0\]\s+{sig}\s*\[\d+\]\s*;",
                   lambda m: m.group(1) + (" ".join(alias)), s, count=1, flags=re.M)
    return s


def inline_pkg_functions(s, pkg_funcs):
    # (7) every module importing a package gets that package's functions as local functions.
    for pkg, funcs in pkg_funcs.items():
        if re.search(rf"\bimport\s+{pkg}::\*\s*;", s) and funcs and not s.lstrip().startswith("package"):
            s = inject_after_ports(s, funcs)
    return s


def hoist_comb_locals(s):
    # (8) `always_comb begin <decls> ...` -> decls hoisted before the block.
    decl = re.compile(r"^(\s*)logic\s+(\[[^\]]+\]\s+)?(\w+)\s*(=\s*([^;]+))?;\s*$")
    lines, out, i = s.split("\n"), [], 0
    while i < len(lines):
        ln = lines[i]
        if re.match(r"^\s*always_comb\s+begin\s*$", ln):
            j, hoisted, inits = i + 1, [], []
            while j < len(lines) and decl.match(lines[j]):
                m = decl.match(lines[j])
                hoisted.append(f"    logic {m.group(2) or ''}{m.group(3)};")
                if m.group(4):
                    inits.append(f"{m.group(1)}{m.group(3)} = {m.group(5).strip()};")
                j += 1
            out.extend(hoisted); out.append(ln); out.extend(inits)
            i = j
            continue
        out.append(ln); i += 1
    return "\n".join(out)


def package_functions(src):
    m = re.match(r"\s*(?://.*\n\s*)*package\s+(\w+)\s*;", src)
    if not m:
        return None, None
    funcs = re.findall(r"(    function automatic.*?endfunction)", src, re.S)
    return m.group(1), "\n".join(funcs)


def main():
    out_dir, files = sys.argv[1], sys.argv[2:]
    os.makedirs(out_dir, exist_ok=True)
    srcs, flat_ports, pkg_funcs = {}, {}, {}
    for f in files:
        with open(f) as fh:
            raw = fh.read()
        pkg, funcs = package_functions(fix_return_str(raw))
        if pkg:
            pkg_funcs[pkg] = funcs
        s = "\n".join(fix_return(strip_sva(raw.split("\n"))))
        s, ports = flatten_array_ports(move_import(s))
        mod = re.search(r"^\s*module\s+(\w+)", s, re.M)
        if mod and ports:
            flat_ports[mod.group(1)] = ports
        srcs[f] = s
    for f, s in srcs.items():
        s = hoist_comb_locals(inline_pkg_functions(rewire_array_instances(s, flat_ports), pkg_funcs))
        open(os.path.join(out_dir, os.path.basename(f)), "w").write(s)


def fix_return_str(src):
    return "\n".join(fix_return(src.split("\n")))


if __name__ == "__main__":
    main()
