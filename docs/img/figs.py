#!/usr/bin/env python3
"""Draw the doc figures that d2 is bad at: register bit-fields, the memory map, cycle timing,
the MTE pointer layout and a worked permission example. Plain SVG, no dependencies.

    python3 docs/img/figs.py          # writes docs/img/*.svg   (or: make diagrams)

Colours match the d2 diagrams (architecture.d2 / _style.d2).
"""
import os

OUT = os.path.dirname(os.path.abspath(__file__))
FONT = "'Source Sans Pro', 'Segoe UI', Helvetica, Arial, sans-serif"
MONO = "'Source Code Pro', Menlo, Consolas, monospace"

# fill, stroke
C = {
    "rw":   ("#dbeafe", "#1e3a8a"),   # normal read/write field
    "lock": ("#fee2e2", "#991b1b"),   # lock / write-once
    "ro":   ("#dcfce7", "#166534"),   # read-only / hardware-set
    "res":  ("#f1f5f9", "#94a3b8"),   # reserved, reads 0
    "tag":  ("#ede9fe", "#6d28d9"),
    "mux":  ("#fef3c7", "#92400e"),
    "ok":   ("#dcfce7", "#166534"),
    "bad":  ("#fee2e2", "#991b1b"),
}
INK, SOFT, EDGE = "#0f172a", "#475569", "#0D32B2"


def esc(s):
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


class Svg:
    def __init__(self):
        self.parts = []

    def rect(self, x, y, w, h, kind="rw", r=4, dash=False):
        f, s = C[kind]
        d = ' stroke-dasharray="5 4"' if dash else ""
        self.parts.append(f'<rect x="{x:.1f}" y="{y:.1f}" width="{w:.1f}" height="{h:.1f}" rx="{r}" '
                          f'fill="{f}" stroke="{s}" stroke-width="1.5"{d}/>')

    def text(self, x, y, s, size=14, bold=False, color=INK, anchor="middle", mono=False, italic=False):
        fam = MONO if mono else FONT
        wt = ' font-weight="700"' if bold else ""
        it = ' font-style="italic"' if italic else ""
        self.parts.append(f'<text x="{x:.1f}" y="{y:.1f}" font-family="{fam}" font-size="{size}"{wt}{it} '
                          f'fill="{color}" text-anchor="{anchor}">{esc(s)}</text>')

    def lines(self, x, y, rows, size=14, gap=None, **kw):
        gap = gap or size * 1.25
        for i, r in enumerate(rows):
            self.text(x, y + i * gap, r, size=size, **kw)

    def line(self, x1, y1, x2, y2, color=SOFT, width=1.2, dash=False, arrow=False):
        d = ' stroke-dasharray="4 4"' if dash else ""
        a = ' marker-end="url(#arr)"' if arrow else ""
        self.parts.append(f'<line x1="{x1:.1f}" y1="{y1:.1f}" x2="{x2:.1f}" y2="{y2:.1f}" '
                          f'stroke="{color}" stroke-width="{width}"{d}{a}/>')

    def path(self, d, color=EDGE, width=1.6, arrow=True, dash=False):
        a = ' marker-end="url(#arr)"' if arrow else ""
        ds = ' stroke-dasharray="4 4"' if dash else ""
        self.parts.append(f'<path d="{d}" fill="none" stroke="{color}" stroke-width="{width}"{a}{ds}/>')

    def save(self, name, w, h):
        head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{w:.0f}" height="{h:.0f}" '
                f'viewBox="0 0 {w:.0f} {h:.0f}">\n'
                '<defs><marker id="arr" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" '
                f'markerHeight="7" orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" fill="{EDGE}"/>'
                '</marker></defs>\n'
                f'<rect width="100%" height="100%" fill="#ffffff"/>\n')
        with open(os.path.join(OUT, name), "w") as f:
            f.write(head + "\n".join(self.parts) + "\n</svg>\n")


def tw(s, size=14, bold=False):
    """Rough text width for layout (a little generous, so labels never touch the edges)."""
    return len(s) * size * (0.64 if bold else 0.56)


# ---------------------------------------------------------------- bit-fields

def field_widths(fields, unit, res_cap):
    ws = []
    for hi, lo, name, kind, *rest in fields:
        n = hi - lo + 1
        w = n * unit
        if kind == "res":
            w = min(w, res_cap)
        note_w = max([tw(ln, 11.5) for ln in rest[0].split("\n")] if rest and rest[0] else [0])
        w = max(w, tw(name, 14, bold=kind != "res") + 16, note_w + 12, 30)
        ws.append(w)
    return ws


def bitfield(name, regs, unit=22, res_cap=110):
    """regs: [(title, [(hi, lo, label, kind, note), ...], unit?), ...]  fields MSB first."""
    s = Svg()
    pad, title_w, y = 16, 0, 16
    for title, *_ in regs:
        title_w = max(title_w, tw(title, 15) + 20)
    x0 = pad + title_w
    width = 0
    for title, fields, *ru in regs:
        ws = field_widths(fields, ru[0] if ru else unit, res_cap)
        notes = any(len(f) > 4 and f[4] for f in fields)
        s.text(pad, y + 40, title, size=15, bold=True, anchor="start", mono=True)
        x = x0
        for (hi, lo, label, kind, *rest), w in zip(fields, ws):
            s.rect(x, y + 20, w, 32, kind, r=2)
            s.text(x + w / 2, y + 41, label, size=14, bold=kind != "res",
                   color=SOFT if kind == "res" else INK)
            bits = str(hi) if hi == lo else f"{hi}:{lo}"
            s.text(x + w / 2, y + 14, bits, size=11, color=SOFT, mono=True)
            note = rest[0] if rest else ""
            if note:
                for i, ln in enumerate(note.split("\n")):
                    s.text(x + w / 2, y + 68 + i * 14, ln, size=11.5, color=SOFT)
            x += w
        width = max(width, x)
        nl = max([len(f[4].split("\n")) for f in fields if len(f) > 4 and f[4]] or [0])
        y += 62 + (nl * 14 + 8 if notes else 0)
    s.save(name, width + pad, y + 6)


def all_bitfields():
    bitfield("bits-mstatus.svg", [
        ("mstatus", [
            (31, 18, "0", "res"), (17, 17, "MPRV", "rw", "M loads/\nstores as MPP"),
            (16, 14, "0", "res"), (13, 13, "0", "res", "MPG\nretired"),
            (12, 11, "MPP", "rw", "U=00\nM=11"), (10, 8, "0", "res"),
            (7, 7, "MPIE", "rw"), (6, 4, "0", "res"), (3, 3, "MIE", "rw"), (2, 0, "0", "res")]),
    ])
    bitfield("bits-pmp.svg", [
        ("pmpcfgN", [(31, 24, "entry 4N+3", "rw"), (23, 16, "entry 4N+2", "rw"),
                     (15, 8, "entry 4N+1", "rw"), (7, 0, "entry 4N", "rw")], 14),
        ("entry", [(7, 7, "L", "lock", "lock"), (6, 5, "0", "res"),
                   (4, 3, "A", "rw", "OFF TOR\nNA4 NAPOT"),
                   (2, 2, "X", "rw"), (1, 1, "W", "rw"), (0, 0, "R", "rw")]),
    ], unit=40)
    xwr = lambda i, hi: (hi, hi - 2, f"e{i} XWR", "rw")
    bitfield("bits-overlay.svg", [
        ("aprr", [(31, 31, "LOCK", "lock"), (30, 12, "0", "res"),
                  xwr(3, 11), xwr(2, 8), xwr(1, 5), xwr(0, 2)]),
        ("aprrN", [(31, 12, "0", "res", "N = 1-3, under\naprr's LOCK")]
                  + [(3 * k + 2, 3 * k, f"e4N{f'+{k}' if k else ''} XWR", "rw") for k in range(3, -1, -1)]),
        ("sprr", [(31, 31, "EN", "rw"), (30, 30, "LOCK", "lock"), (29, 24, "0", "res")]
                 + [(3 * c + 2, 3 * c, f"lut[{c}]", "rw") for c in range(7, -1, -1)]),
    ])
    bitfield("bits-mte.svg", [
        ("mte_ctrl", [(31, 4, "0", "res"), (3, 3, "STG_EN", "rw", "STG may\nrecolor"),
                      (2, 2, "STRICT", "rw", "tag 0 is\nnot a wildcard"),
                      (1, 1, "SYNC", "rw", "trap\n(EMTE)"), (0, 0, "EN", "rw", "check\ntags")]),
        ("mte_status", [(31, 2, "0", "res"), (1, 1, "STORE", "ro", "fault was\na store"),
                        (0, 0, "FAULT", "ro", "sticky,\nclear with csrc")]),
    ])
    bitfield("bits-gxf.svg", [
        ("gxf_ctrl", [(31, 4, "0", "res"), (3, 3, "GT", "ro", "in guarded\nhandler"),
                      (2, 2, "TIG", "ro", "trap in guard\n(sticky)"),
                      (1, 1, "PROTECT", "lock", "write-once"), (0, 0, "G", "ro", "guarded")]),
        ("gxf_ret", [(31, 2, "return PC [31:2]", "ro",
                      "written by genter, read by gexit\n(with C: PC[31:1], then priv[0])"),
                     (1, 0, "priv", "ro")]),
    ])


# ---------------------------------------------------------------- memory map

def memory_map():
    s = Svg()
    ax, bx, bw = 20, 130, 250            # address column, box x, box width
    rows = [  # (addr, label, sub, kind, height)
        ("0x0000_0000", "IMEM  64 KiB", "code, loaded from imem.hex\nKTRR / PROTECT can lock it", "rw", 70),
        (None, "unmapped", "", "res", 26),
        ("0x0200_0000", "CLINT", "msip, mtimecmp, mtime (timer)", "ro", 44),
        (None, "unmapped", "", "res", 26),
        ("0x1000_0000", "EXIT", "store = stop, value = exit code", "mux", 44),
        (None, "unmapped", "", "res", 26),
        ("0x4000_0000", "UART", "+0 data (TX / RX)   +4 status", "ro", 44),
        (None, "unmapped", "", "res", 26),
        ("0x8000_0000", "DMEM  64 KiB", "data, loaded from dmem.hex", "rw", 70),
    ]
    y = 20
    pos = {}
    for addr, label, sub, kind, h in rows:
        s.rect(bx, y, bw, h, kind, dash=kind == "res")
        if kind == "res":
            s.text(bx + bw / 2, y + h / 2 + 5, label, size=12, color=SOFT, italic=True)
        else:
            s.text(bx + bw / 2, y + 22, label, size=15, bold=True)
            s.lines(bx + bw / 2, y + 40, sub.split("\n"), size=12, color=SOFT)
        if addr:
            s.text(bx - 10, y + 15, addr, size=12.5, anchor="end", mono=True, color=SOFT)
        pos[label] = (y, h)
        y += h + 6
    total_h = y

    # DMEM zoom
    zx, zw = 470, 300
    zrows = [
        ("0x8000_0000", "reserved, 1 KiB", "fixed test words: trap mailbox\n0x100-0x10F, scratch 0x200", "res", 62),
        ("0x8000_0400", ".rodata  .data", "", "rw", 36),
        ("", ".bss  .sbss", "zeroed by start.s", "rw", 44),
        ("", "free", "", "res", 64),
        ("", "stack", "grows to lower addresses", "mux", 44),
    ]
    zy = 20
    for addr, label, sub, kind, h in zrows:
        s.rect(zx, zy, zw, h, kind, r=2)
        if sub:
            s.text(zx + zw / 2, zy + 20, label, size=14, bold=kind != "res", color=INK)
            s.lines(zx + zw / 2, zy + 37, sub.split("\n"), size=12, color=SOFT)
        else:
            s.text(zx + zw / 2, zy + h / 2 + 5, label, size=14, bold=kind != "res",
                   color=SOFT if kind == "res" else INK)
        if addr:
            s.text(zx + zw + 10, zy + 14, addr, size=12, anchor="start", mono=True, color=SOFT)
        zy += h
    s.text(zx + zw + 10, zy, "0x8001_0000", size=12, anchor="start", mono=True, color=SOFT)
    s.path(f"M{zx + zw - 50:.0f},{zy - 46} L{zx + zw - 50:.0f},{zy - 84}", width=1.6)
    dy, dh = pos["DMEM  64 KiB"]
    s.line(bx + bw, dy, zx, 20, dash=True)
    s.line(bx + bw, dy + dh, zx, zy, dash=True)

    # tag RAM, not mapped
    ty = zy + 26
    s.rect(zx, ty, zw, 54, "tag", dash=True)
    s.text(zx + zw / 2, ty + 22, "MTE tag RAM  (not in the map)", size=14, bold=True)
    s.text(zx + zw / 2, ty + 41, "4096 x 4 bits, one tag per 16 B of DMEM", size=12, color=SOFT)
    s.save("memory-map.svg", zx + zw + 110, max(total_h, ty + 54) + 16)


# ---------------------------------------------------------------- timing

def timing():
    s = Svg()
    lx, cx, cw, ch = 20, 150, 74, 34
    rows = [
        ("PAC / AUT", "7 cycles", ["W + 1", "2, 3", "4, 5", "6, 7", "8, 9", "10, 11", "12, 13 + W"],
         ["mux"] + ["tag"] * 5 + ["ok"]),
        ("MUL*", "2 cycles", ["tree", "add"],
         ["mux", "ok"]),
        ("DIV* / REM*", "9 cycles", ["4 bits"] * 8 + ["fix sign"],
         ["mux"] + ["rw"] * 7 + ["ok"]),
    ]
    y = 34
    ncol = max(len(r[2]) for r in rows)
    for i in range(ncol):
        s.text(cx + i * cw + cw / 2, y - 12, str(i + 1), size=12, color=SOFT, mono=True)
    s.text(cx - 12, y - 12, "cycle", size=12, color=SOFT, anchor="end")
    for name, lat, cells, kinds in rows:
        s.text(lx, y + 15, name, size=14, bold=True, anchor="start")
        s.text(lx, y + 31, lat, size=12, color=SOFT, anchor="start")
        n = len(cells)
        for i, (c, k) in enumerate(zip(cells, kinds)):
            s.rect(cx + i * cw + 2, y, cw - 4, ch, k, r=3)
            s.text(cx + i * cw + cw / 2, y + 22, c, size=12.5, bold=i in (0, n - 1))
        # stall bar
        by = y + ch + 7
        s.parts.append(f'<rect x="{cx + 2}" y="{by}" width="{(n - 1) * cw - 4}" height="6" rx="3" '
                       f'fill="#fca5a5"/>')
        stall = "stall: PC and writes held" if n > 2 else "stall"
        s.text(cx + (n - 1) * cw / 2, by + 20, stall, size=11.5, color="#991b1b")
        s.text(cx + (n - 1) * cw + cw / 2, by + 20, "retire", size=11.5, color="#166534", bold=True)
        y += ch + 50
    s.text(lx, y + 4, "PAC: 13 QARMA steps, two per cycle (W = whitening). Latency never depends on the operands.",
           size=12, color=SOFT, anchor="start")
    s.save("timing.svg", cx + ncol * cw + 20, y + 20)


# ---------------------------------------------------------------- MTE pointer

def mte_pointer():
    s = Svg()
    x0, y0, u = 150, 40, 24
    fields = [(31, 28, "8", "rw"), (27, 24, "tag", "tag"), (23, 16, "0", "res"),
              (15, 4, "granule index", "mux"), (3, 0, "byte", "rw")]

    def row(y, title, fl):
        s.text(x0 - 14, y + 21, title, size=14, bold=True, anchor="end")
        x = x0
        out = {}
        for hi, lo, label, kind in fl:
            w = (hi - lo + 1) * u
            s.rect(x, y, w, 32, kind, r=2)
            s.text(x + w / 2, y + 21, label, size=13.5, bold=kind != "res",
                   color=SOFT if kind == "res" else INK)
            s.text(x + w / 2, y - 6, f"{hi}:{lo}", size=11, color=SOFT, mono=True)
            out[label] = (x, w)
            x += w
        return out

    p = row(y0, "pointer", fields)
    a = row(y0 + 110, "address", [(31, 28, "8", "rw"), (27, 24, "0", "res"), (23, 16, "0", "res"),
                                  (15, 4, "granule index", "mux"), (3, 0, "byte", "rw")])
    tx, tw_ = p["tag"]
    s.path(f"M{tx + tw_ / 2 - 10:.0f},{y0 + 34} L{tx + tw_ / 2 - 10:.0f},{y0 + 90}")
    s.text(tx + tw_ / 2 - 18, y0 + 84, "stripped before PMP, KTRR and memory", size=12, color=SOFT, anchor="end")

    # tag RAM
    gx, gw = p["granule index"]
    rx, ry, rw_ = x0 + 32 * u + 50, y0 - 8, 200
    s.rect(rx, ry, rw_, 110, "tag")
    s.text(rx + rw_ / 2, ry + 24, "tag RAM", size=15, bold=True)
    s.lines(rx + rw_ / 2, ry + 44, ["4096 entries x 4 bits", "one per 16 B granule"], size=12, color=SOFT)
    s.text(rx + rw_ / 2, ry + 92, "stored tag", size=13, bold=True, color="#6d28d9")
    s.path(f"M{gx + gw / 2:.0f},{y0} L{gx + gw / 2:.0f},{y0 - 22} L{rx - 30:.0f},{y0 - 22} "
           f"L{rx - 30:.0f},{ry + 40} L{rx - 2:.0f},{ry + 40}")
    s.text((gx + gw / 2 + rx - 30) / 2, y0 - 27, "index", size=12, color=SOFT)

    # compare
    cy = y0 + 182
    s.rect(rx, cy, rw_, 46, "bad")
    s.text(rx + rw_ / 2, cy + 20, "pointer tag vs stored tag", size=13, bold=True)
    s.text(rx + rw_ / 2, cy + 37, "mismatch: trap 25 or sticky bit", size=12, color=SOFT)
    s.path(f"M{rx + rw_ / 2:.0f},{ry + 112} L{rx + rw_ / 2:.0f},{cy - 2}")
    s.path(f"M{tx + tw_ / 2 + 10:.0f},{y0 + 34} L{tx + tw_ / 2 + 10:.0f},{y0 + 54} L{rx - 16:.0f},{y0 + 54} "
           f"L{rx - 16:.0f},{cy + 23} L{rx - 2:.0f},{cy + 23}", dash=True, color="#6d28d9")
    s.text(tx + tw_ / 2 + 18, y0 + 72, "pointer tag", size=12, color="#6d28d9", anchor="start", bold=True)
    s.save("mte-pointer.svg", rx + rw_ + 20, cy + 62)


# ---------------------------------------------------------------- permission example

def perm_example():
    s = Svg()
    bw, bh, gap, y = 200, 150, 44, 20
    steps = [
        ("PMP entry (locked)", "pmpcfg grants", (1, 1, 1), "RWX", "rw"),
        ("SPRR", "lut[7] = 101, AND code", (1, 0, 1), "RX", "tag"),
        ("APRR", "mask = 011, AND", (0, 0, 1), "R", "tag"),
    ]
    x = 20
    for title, sub, bits, name, kind in steps:
        s.rect(x, y, bw, bh, kind)
        s.text(x + bw / 2, y + 26, title, size=15, bold=True)
        s.text(x + bw / 2, y + 46, sub, size=12.5, color=SOFT)
        for i, (lab, b) in enumerate(zip("XWR", bits)):
            cx = x + bw / 2 - 66 + i * 46
            s.rect(cx, y + 66, 40, 40, "ok" if b else "res", r=3)
            s.text(cx + 20, y + 92, str(b), size=18, bold=True, mono=True, color=INK if b else SOFT)
            s.text(cx + 20, y + 122, lab, size=12, color=SOFT, mono=True)
        s.text(x + bw / 2, y + 142, name, size=13, bold=True, color=SOFT)
        if x > 20:
            s.path(f"M{x - gap + 4},{y + bh / 2} L{x - 4},{y + bh / 2}")
        x += bw + gap
    s.rect(x, y, bw, bh, "bad")
    s.lines(x + bw / 2, y + 30, ["store needs W", "W = 0: denied"], size=14, bold=True)
    s.lines(x + bw / 2, y + 84, ["raw PMP had W, so an", "overlay denied it:", "cause 26"], size=12.5,
            color=SOFT)
    s.path(f"M{x - gap + 4},{y + bh / 2} L{x - 4},{y + bh / 2}")
    s.text(20, y + bh + 30, "SPRR and APRR can only clear bits, never set them. "
           "M-mode is only checked on locked entries; U-mode always.", size=12.5, color=SOFT, anchor="start")
    s.save("perm-example.svg", x + bw + 20, y + bh + 46)


if __name__ == "__main__":
    all_bitfields()
    memory_map()
    timing()
    mte_pointer()
    perm_example()
