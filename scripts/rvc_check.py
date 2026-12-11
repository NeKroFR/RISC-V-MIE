#!/usr/bin/env python3
"""Check rvc_expand's output (sim/verilator/rvc: "hhhh xxxxxxxx" for every 16-bit encoding)
against the GNU disassembler, an independent decoder:

- a halfword objdump decodes as a Zca instruction must expand to a 32-bit word that objdump
  prints identically (it shows both in the same canonical form: c.li a0,1 and addi a0,x0,1
  are both "li x10,1");
- every other halfword (0x0000, reserved, the F/D loads and stores, RV32's shamt[5] = 1
  shifts) must raise `illegal` (the core traps it, cause 2); its expansion is a don't-care.

usage: rvc_check.py <expand.txt>
"""
import os
import re
import struct
import subprocess
import sys
import tempfile

OBJDUMP = os.environ.get("OBJDUMP", "riscv64-unknown-elf-objdump")


def disasm(blob, step):
    """objdump a raw RV32 blob; returns {offset: 'mnemonic operands'}."""
    with tempfile.NamedTemporaryFile(suffix=".bin", delete=False) as f:
        f.write(blob)
        path = f.name
    try:
        out = subprocess.run([OBJDUMP, "-D", "-b", "binary", "-m", "riscv:rv32",
                              "-M", "numeric", path], capture_output=True, text=True,
                             check=True).stdout
    finally:
        os.unlink(path)
    res = {}
    for ln in out.splitlines():
        m = re.match(r"\s*([0-9a-f]+):\s+[0-9a-f]+\s+(.*)$", ln)
        if not m:
            continue
        off = int(m.group(1), 16)
        if off % step:
            sys.exit(f"rvc_check: objdump lost alignment at {off:#x}: {ln}")
        txt = m.group(2).split("#")[0].strip()
        res[off] = canon(" ".join(txt.split()), off, step == 2)
    return res


PCREL = {"jal", "j", "beqz", "bnez", "beq", "bne"}


def canon(txt, off, short):
    """One spelling per instruction. objdump prints HINTs in their c.* form and uses aliases
    (li, mv, nop); rewrite both to the spec's 32-bit expansion, and PC-relative targets
    relative to the instruction (the two blobs place it at different offsets)."""
    if not txt or " " not in txt:
        return {"nop": "addi x0,x0,0"}.get(txt, txt)
    mnem, ops = txt.split(" ", 1)
    o = ops.split(",")
    if mnem in PCREL:
        o[-1] = hex(int(o[-1], 16) - off)
    elif mnem == "c.nop":
        mnem, o = "addi", ["x0", "x0", o[0]]
    elif mnem in ("c.li", "li"):
        mnem, o = "addi", [o[0], "x0", o[1]]
    elif mnem == "c.lui":
        mnem = "lui"
    elif mnem in ("c.slli", "c.srli", "c.srai"):
        mnem, o = mnem[2:], [o[0], o[0], o[1]]
    elif mnem in ("c.slli64", "c.srli64", "c.srai64"):
        mnem, o = mnem[2:-2], [o[0], o[0], "0x0"]
    elif mnem == "c.mv" or (mnem == "mv" and short):     # c.mv rd, rs2 = add rd, x0, rs2
        mnem, o = "add", [o[0], "x0", o[1]]
    elif mnem == "c.add":
        mnem, o = "add", [o[0], o[0], o[1]]
    elif mnem == "mv":                                    # 32-bit: addi rd, rs, 0
        mnem, o = "addi", [o[0], o[1], "0"]
    return mnem + " " + ",".join(o)


def zca_legal(txt, h):
    """Is this objdump text a Zca instruction on RV32?"""
    if not txt or txt.startswith((".", "unimp", "0x", "(bad)")):
        return False
    mnem = txt.split()[0]
    if mnem.startswith(("f", "c.f")):            # c.flw/c.fsw/c.fld/c.fsd (+sp): Zcf/Zcd
        return False
    quad, f3 = h & 3, h >> 13
    if quad == 1 and f3 == 3 and ((h >> 7) & 31) == 2 and (h & 0x107C) == 0:
        return False                             # c.addi16sp, nzimm = 0: reserved
    shift = (quad == 1 and f3 == 4 and ((h >> 10) & 3) < 2) or (quad == 2 and f3 == 0)
    if shift and (h >> 12) & 1:                  # RV32: shamt[5] = 1 is reserved
        return False
    return True


def main():
    pairs, ill = {}, {}
    for ln in open(sys.argv[1]):
        h, x, i = ln.split()
        pairs[int(h, 16)] = int(x, 16)
        ill[int(h, 16)] = i == "1"
    if len(pairs) != 3 * 16384:
        sys.exit(f"rvc_check: {len(pairs)} encodings, expected 49152")
    hs = sorted(pairs)
    htxt = disasm(b"".join(struct.pack("<H", h) for h in hs), 2)
    legal = {h: zca_legal(htxt.get(2 * i, ""), h) for i, h in enumerate(hs)}
    xs = [h for h in hs if not ill[h]]
    xtxt = disasm(b"".join(struct.pack("<I", pairs[h]) for h in xs), 4)
    xmap = {h: xtxt.get(4 * i, "") for i, h in enumerate(xs)}

    bad = []
    for i, h in enumerate(hs):
        c = htxt.get(2 * i, "")
        if legal[h]:
            if ill[h]:
                bad.append(f"{h:04x}: '{c}' flagged illegal")
            elif xmap[h] != c:
                bad.append(f"{h:04x}: '{c}' expanded to {pairs[h]:08x} '{xmap[h]}'")
        elif not ill[h]:
            bad.append(f"{h:04x}: '{c}' is not Zca but expanded to {pairs[h]:08x} '{xmap[h]}'")
    n_legal = sum(legal.values())
    for b in bad[:40]:
        print("  MISMATCH", b)
    print(f"rvc_check: {len(hs)} encodings, {n_legal} legal Zca, {len(bad)} mismatches")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
