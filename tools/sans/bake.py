#!/usr/bin/env python3
"""Bake the launcher's proportional font, play/sans.bin, from a TrueType font.

Usage: bake.py FONT.ttf OUT.bin

Only printable ASCII (32..126) is kept: each glyph's advance and its
outline, the quadratic contours of the font's glyf table, in font units.
The launcher (play/sans.odin) fills the outlines at whatever size it needs,
so one small file serves every scale. Made from Fira Sans Medium (SIL Open
Font License 1.1, play/sans_OFL.txt) with:

    tools/sans/bake.py /usr/share/fonts/TTF/FiraSans-Medium.ttf play/sans.bin

The file, all numbers little-endian:

    "SANS"
    u16 units per em, i16 ascender, i16 descender, u16 glyph count (95)
    u32 offset of each glyph's record, from the file's start
    each record: u16 advance, u16 contour count, then each contour: u16
    point count, its points as i16 x, i16 y * 2 + (1 on the curve, 0 a
    control point); y is up, as in the font.
"""
import struct
import sys

FIRST, LAST = 32, 126


def tables(b):
    n = struct.unpack(">H", b[4:6])[0]
    t = {}
    for i in range(n):
        tag, _, off, ln = struct.unpack(">4sIII", b[12 + 16 * i:28 + 16 * i])
        t[tag.decode()] = (off, ln)
    return t


def cmap4(b, t):
    off = t["cmap"][0]
    n = struct.unpack(">H", b[off + 2:off + 4])[0]
    for i in range(n):
        pid, eid, sub = struct.unpack(">HHI", b[off + 4 + 8 * i:off + 12 + 8 * i])
        s = off + sub
        if struct.unpack(">H", b[s:s + 2])[0] == 4 and (pid, eid) in ((3, 1), (0, 3)):
            break
    else:
        sys.exit("no format 4 cmap")
    segs = struct.unpack(">H", b[s + 6:s + 8])[0] // 2
    ends = struct.unpack(">%dH" % segs, b[s + 14:s + 14 + 2 * segs])
    at = s + 16 + 2 * segs
    starts = struct.unpack(">%dH" % segs, b[at:at + 2 * segs])
    deltas = struct.unpack(">%dh" % segs, b[at + 2 * segs:at + 4 * segs])
    ro_at = at + 4 * segs
    ranges = struct.unpack(">%dH" % segs, b[ro_at:ro_at + 2 * segs])

    def glyph(c):
        for k in range(segs):
            if starts[k] <= c <= ends[k]:
                if ranges[k] == 0:
                    return (c + deltas[k]) & 0xFFFF
                p = ro_at + 2 * k + ranges[k] + 2 * (c - starts[k])
                g = struct.unpack(">H", b[p:p + 2])[0]
                return (g + deltas[k]) & 0xFFFF if g else 0
        return 0
    return glyph


def outline(b, t, loca, gid, dx=0, dy=0):
    """The glyph's contours as lists of (x, y, on), components flattened."""
    start, end = loca[gid], loca[gid + 1]
    if start == end:
        return []
    g = t["glyf"][0] + start
    nc = struct.unpack(">h", b[g:g + 2])[0]
    if nc < 0:
        out, p = [], g + 10
        while True:
            flags, comp = struct.unpack(">HH", b[p:p + 4])
            p += 4
            if flags & 1:
                a1, a2 = struct.unpack(">hh", b[p:p + 4])
                p += 4
            else:
                a1, a2 = struct.unpack(">bb", b[p:p + 2])
                p += 2
            if not flags & 2:
                sys.exit("component placed by points: not supported")
            if flags & 8:
                p += 2
            elif flags & 0x40:
                p += 4
            elif flags & 0x80:
                p += 8
            if flags & (8 | 0x40 | 0x80):
                sys.exit("scaled component: not supported")
            out += outline(b, t, loca, comp, dx + a1, dy + a2)
            if not flags & 0x20:
                return out
    ends = struct.unpack(">%dH" % nc, b[g + 10:g + 10 + 2 * nc])
    npts = ends[-1] + 1
    p = g + 10 + 2 * nc
    ilen = struct.unpack(">H", b[p:p + 2])[0]
    p += 2 + ilen
    flags = []
    while len(flags) < npts:
        f = b[p]
        p += 1
        flags.append(f)
        if f & 8:
            flags += [f] * b[p]
            p += 1
    xs, ys = [], []
    for coords, short, same in ((xs, 2, 16), (ys, 4, 32)):
        v = 0
        for f in flags:
            if f & short:
                d = b[p]
                p += 1
                v += d if f & same else -d
            elif not f & same:
                v += struct.unpack(">h", b[p:p + 2])[0]
                p += 2
            coords.append(v)
    out, s = [], 0
    for e in ends:
        out.append([(xs[i] + dx, ys[i] + dy, flags[i] & 1) for i in range(s, e + 1)])
        s = e + 1
    return out


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    b = open(sys.argv[1], "rb").read()
    t = tables(b)
    h = t["head"][0]
    em = struct.unpack(">H", b[h + 18:h + 20])[0]
    long_loca = struct.unpack(">h", b[h + 50:h + 52])[0] == 1
    hh = t["hhea"][0]
    asc, desc = struct.unpack(">hh", b[hh + 4:hh + 8])
    n_hm = struct.unpack(">H", b[hh + 34:hh + 36])[0]
    ng = struct.unpack(">H", b[t["maxp"][0] + 4:t["maxp"][0] + 6])[0]
    lo = t["loca"][0]
    if long_loca:
        loca = struct.unpack(">%dI" % (ng + 1), b[lo:lo + 4 * (ng + 1)])
    else:
        loca = [2 * v for v in struct.unpack(">%dH" % (ng + 1), b[lo:lo + 2 * (ng + 1)])]
    glyph = cmap4(b, t)
    hm = t["hmtx"][0]
    count = LAST - FIRST + 1
    recs = []
    for c in range(FIRST, LAST + 1):
        gid = glyph(c)
        adv = struct.unpack(">H", b[hm + 4 * min(gid, n_hm - 1):][:2])[0]
        cs = outline(b, t, loca, gid)
        r = struct.pack("<HH", adv, len(cs))
        for pts in cs:
            r += struct.pack("<H", len(pts))
            for x, y, on in pts:
                r += struct.pack("<hh", x, y * 2 + on)
        recs.append(r)
    head = b"SANS" + struct.pack("<HhhH", em, asc, desc, count)
    at = len(head) + 4 * count
    offs = b""
    for r in recs:
        offs += struct.pack("<I", at)
        at += len(r)
    open(sys.argv[2], "wb").write(head + offs + b"".join(recs))
    print(sys.argv[2], at, "bytes")


main()
