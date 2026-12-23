"""Generates every asset of the homebrew discs: textures, the font, meshes as
VIF display lists, sounds as SPU2 ADPCM, and the archive that holds them.
Nothing here is loaded from anywhere: it is all noise, shapes and sums.

A mesh is a DMA chain the EE CALLs: one CNT tag per batch, then RET. A batch
is at most BATCH vertices of a triangle strip, three quadwords each once
unpacked into VU1 memory (engine/vu1.vsm): position with the strip restart
flag in w, colour or normal, and texture coordinates.
"""

import math
import struct

import numpy as np
from PIL import Image

BATCH = 78
PRELIT, LIT = 0, 2  # the entry points at the top of vu1.vsm

# ---------------------------------------------------------------- textures


def rng(seed):
    return np.random.default_rng(seed)


def noise(size, beta, seed, lo=0):
    """Tileable noise in 0..1, its spectrum falling as 1/f^beta."""
    r = rng(seed)
    f = np.fft.fft2(r.standard_normal((size, size)))
    k = np.hypot(np.fft.fftfreq(size)[:, None], np.fft.fftfreq(size)[None, :]) * size
    k[0, 0] = 1
    f *= np.where(k > lo, k ** -beta, 0)
    f[0, 0] = 0
    n = np.fft.ifft2(f).real
    a, b = np.percentile(n, [1, 99])
    return np.clip((n - a) / (b - a), 0, 1)


def ramp(t, *stops):
    """Colour of t (0..1) along equally spaced rgb stops."""
    s = np.array(stops, float)
    x = np.clip(t, 0, 1) * (len(s) - 1)
    i = np.minimum(x.astype(int), len(s) - 2)
    f = (x - i)[..., None]
    return s[i] * (1 - f) + s[i + 1] * f


def rgba(rgb, a=255.0):
    h, w = rgb.shape[:2]
    out = np.empty((h, w, 4))
    out[..., :3] = rgb
    out[..., 3] = a
    return np.clip(out, 0, 255)


def grid(size):
    y, x = np.mgrid[0:size, 0:size]
    return (x + 0.5) / size, (y + 0.5) / size


def tex_grass(n=256):
    t = 0.55 * noise(n, 0.9, 1) + 0.45 * noise(n, 1.8, 2)
    c = ramp(t, (46, 70, 34), (84, 112, 48), (122, 142, 66), (166, 172, 96))
    r = rng(3)
    for _ in range(2600):  # blades
        x, y, l = r.integers(n), r.integers(n), r.integers(4, 10)
        k = r.uniform(0.75, 1.3)
        dx = r.uniform(-0.5, 0.5)
        for i in range(l):
            c[(y - i) % n, int(x + dx * i) % n] *= k ** (1 / (1 + i * 0.1)) if i < l - 1 else 1
    return rgba(c)


def tex_rock(n=256):
    base = noise(n, 1.5, 4)
    y = np.arange(n)[:, None] / n
    strata = 0.5 + 0.5 * np.sin(2 * math.pi * (6 * y + 0.55 * noise(n, 2.2, 5)))
    crack = np.abs(noise(n, 1.7, 6) - 0.5)
    t = 0.55 * base + 0.3 * strata + 0.15 * noise(n, 0.4, 7)
    c = ramp(t, (70, 62, 60), (116, 104, 96), (158, 146, 132), (198, 186, 168))
    c *= np.clip(crack * 14, 0.45, 1)[..., None]
    return rgba(c)


def tex_stone(n=256):
    """Coursed blocks with mortar, for the ruins."""
    x, y = grid(n)
    rows = 4
    row = np.floor(y * rows)
    u = x * 2 + 0.5 * (row % 2)
    fx, fy = u % 1, (y * rows) % 1
    cell = (np.floor(u) % 2 + row * 2).astype(int) % 8
    tint = rng(8).uniform(0.8, 1.12, 8)[cell]
    edge = np.minimum(np.minimum(fx, 1 - fx) * 2, np.minimum(fy, 1 - fy))
    edge = edge + 0.05 * (noise(n, 1.4, 9) - 0.5)
    t = 0.6 * noise(n, 1.2, 10) + 0.4 * noise(n, 0.5, 11)
    c = ramp(t, (120, 112, 100), (170, 160, 142), (208, 198, 176)) * tint[..., None]
    c *= np.clip(0.42 + edge * 9, 0, 1)[..., None]
    moss = np.clip(noise(n, 1.9, 12) * 2.6 - 1.7, 0, 1)[..., None]
    return rgba(c * (1 - 0.55 * moss) + np.array((78, 96, 44)) * 0.55 * moss)


def tex_sea(n=128):
    a = np.abs(noise(n, 1.6, 13) - 0.5) * 2
    t = 0.7 * (1 - a) ** 3 + 0.3 * noise(n, 1.0, 14)
    return rgba(ramp(t, (96, 112, 124), (122, 136, 144), (160, 172, 176), (240, 246, 246)))


def tex_foam(n=64):
    a = np.abs(noise(n, 1.5, 15) - 0.5) * 2
    _, y = grid(n)
    v = np.clip((1 - a) ** 2 * 1.5 - 0.5, 0, 1) * np.sin(math.pi * y)
    return rgba(np.full((n, n, 3), 244.0), 128 * v)


def tex_cloth(n=64):
    x, y = grid(n)
    weave = 0.5 + 0.25 * np.sin(2 * math.pi * 16 * x) + 0.25 * np.sin(2 * math.pi * 16 * y)
    t = 0.45 * weave + 0.55 * noise(n, 1.4, 16)
    return rgba(ramp(t, (150, 148, 146), (212, 210, 206), (240, 238, 232)))


def tex_plaster(n=128):
    """The lighthouse: a red band between white ones, streaked by rain."""
    _, y = grid(n)
    c = ramp(0.6 * noise(n, 1.4, 17) + 0.4 * noise(n, 0.4, 18), (196, 190, 178), (238, 234, 224))
    red = ramp(noise(n, 1.4, 19), (140, 44, 34), (182, 66, 48))
    band = ((y > 0.5).astype(float))[..., None]
    streak = noise(n, 1.3, 20).mean(0)[None, :, None]
    return rgba((c * (1 - band) + red * band) * (0.8 + 0.35 * streak))


def tex_tuft(n=64):
    """A clump of grass, cut out by alpha."""
    im = np.zeros((n, n, 4))
    im[..., :3] = (96, 116, 52)
    r = rng(21)
    for _ in range(46):
        x0, h = r.uniform(0.25, 0.75) * n, r.uniform(0.45, 0.98) * n
        lean = r.uniform(-0.38, 0.38) * n
        col = np.array(ramp(np.array(r.uniform()), (70, 92, 38), (132, 148, 66), (196, 190, 112)))
        for i in range(int(h)):
            f = i / h
            w = 1.7 * (1 - f) + 0.3
            cx = x0 + lean * f * f
            for x in range(int(cx - w), int(cx + w) + 1):
                if 0 <= x < n:
                    im[n - 1 - i, x, :3] = col * (0.6 + 0.5 * f)
                    im[n - 1 - i, x, 3] = 128
    return im


def tex_puff(n=64):
    """A soft round puff: smoke, dust, clouds."""
    x, y = grid(n)
    r = np.hypot(x - 0.5, y - 0.5) * 2
    v = np.clip(1 - r, 0, 1) ** 1.2 * (0.55 + 0.75 * noise(n, 1.8, 22))
    return rgba(np.full((n, n, 3), 255.0), 128 * np.clip(v * 1.3, 0, 1))


def tex_glow(n=64):
    """A hot core with a wide falloff, for additive light."""
    x, y = grid(n)
    r = np.hypot(x - 0.5, y - 0.5) * 2
    v = np.clip(1 - r, 0, 1) ** 2 * 0.65 + np.exp(-(r * 7) ** 2)
    v *= r < 1
    return rgba(np.repeat(np.clip(v, 0, 1)[..., None] * 255, 3, 2), 128 * np.clip(v, 0, 1))


def tex_cloud(n=128):
    x, y = grid(n)
    body = np.zeros((n, n))
    r = rng(23)
    for _ in range(26):
        cx, cy, s = r.uniform(0.2, 0.8), r.uniform(0.42, 0.66), r.uniform(0.06, 0.17)
        s *= 1.2 - abs(cx - 0.5) * 1.6
        body = np.maximum(body, np.clip(1.25 - np.hypot(x - cx, (y - cy) * 1.7) / s, 0, 1))
    a = np.clip(body * 1.5 - 0.7 * noise(n, 1.5, 24), 0, 1)
    shade = np.clip(1.25 - y * 0.8 + 0.2 * noise(n, 1.6, 25), 0, 1)
    return rgba(ramp(shade, (188, 170, 178), (250, 226, 204), (255, 250, 240)), 128 * a)


def palettize(im, colors=256):
    """An rgba image and its half sizes down to 8 texels, on one palette."""
    levels = [im]
    while min(levels[-1].shape[:2]) > 8 and len(levels) < 7:
        a = levels[-1]
        w = np.maximum(a[..., 3:], 1e-3)
        s = lambda b: b[::2, ::2] + b[1::2, ::2] + b[::2, 1::2] + b[1::2, 1::2]
        n = np.empty((a.shape[0] // 2, a.shape[1] // 2, 4))
        n[..., :3] = s(a[..., :3] * w) / s(w)
        n[..., 3] = s(a[..., 3:])[..., 0] / 4
        levels.append(n)
    strip = np.concatenate([l.reshape(-1, 4) for l in levels])
    px = np.clip(strip + 0.5, 0, 255).astype(np.uint8)
    side = Image.fromarray(px[None], "RGBA")
    q = side.quantize(colors, method=Image.Quantize.FASTOCTREE, dither=Image.Dither.NONE)
    pal = np.array(q.getpalette("RGBA"), np.uint8).reshape(-1, 4)
    # Refine the octree's palette with a few k-means steps, then map to it.
    pal = pal[: q.im.getextrema()[1] + 1].astype(float)
    pick = strip if len(strip) < 6000 else strip[rng(1).choice(len(strip), 6000, False)]
    if len(pal) < colors:
        pal = np.concatenate([pal, pick[rng(2).choice(len(pick), colors - len(pal))]])
    for _ in range(6):
        near = np.argmin(((pick[:, None] - pal[None]) ** 2).sum(2), 1)
        for i in range(len(pal)):
            hit = near == i
            if hit.any():
                pal[i] = pick[hit].mean(0)
    idx = []
    for l in levels:
        flat = l.reshape(-1, 4)
        near = np.concatenate([np.argmin(((c[:, None] - pal[None]) ** 2).sum(2), 1) for c in np.array_split(flat, max(1, len(flat) // 2048))])
        idx.append(near.astype(np.uint8).reshape(l.shape[:2]))
    return idx, np.clip(pal + 0.5, 0, 255).astype(np.uint8)


PSMT8, PSMT4 = 0x13, 0x14


def pack_texture(im, mips=True, psm=PSMT8, alpha=False):
    """{psm, width, height, levels, sizes...} then CLUT, then levels, each 16-byte aligned."""
    if not alpha:
        im = im.copy()
        im[..., 3] = 128
    n = 256 if psm == PSMT8 else 16
    idx, pal = palettize(im, n)
    if not mips:
        idx = idx[:1]
    pal = np.concatenate([pal, np.zeros((n - len(pal), 4), np.uint8)])
    if psm == PSMT8:  # CSM1 storage: entries 8-15 and 16-23 of each 32 trade places
        pal = pal.reshape(8, 4, 8, 4)[:, [0, 2, 1, 3]].reshape(256, 4)
    out = struct.pack("<8I", psm, im.shape[1], im.shape[0], len(idx), 0, 0, 0, 0) + pal.tobytes()
    for l in idx:
        b = l.tobytes() if psm == PSMT8 else (l.reshape(-1)[::2] | l.reshape(-1)[1::2] << 4).astype(np.uint8).tobytes()
        out += b + bytes(-len(b) % 16)
    return out


# ---------------------------------------------------------------- the font

# Strokes on a 4 by 6 grid, y down: polylines split by spaces, points as xy.
STROKES = {
    "A": "0620260 0422 1434", "B": "060030413303 33443506 36260", "C": "4130100105163645", "D": "06002042442606",
    "E": "40000646 0333", "F": "400006 0333", "G": "41301001051636454323", "H": "0006 4046 0343", "I": "2026", "J": "4045361605",
    "K": "0006 4003 0346", "L": "000646", "M": "0600234046", "N": "06004640", "O": "103041453616050110",
    "P": "0600304142330 0333", "Q": "103041453616050110 2446", "R": "060030414233 0333 2346", "S": "41301001021343 4445361605 1333 334",
    "T": "0040 2026", "U": "000516364540", "V": "002640", "W": "0016233640", "X": "0046 4006", "Y": "002340 2326", "Z": "00400646",
    "0": "103041453616050110 1531", "1": "112026", "2": "011030414206 0646", "3": "011030414233 1333 3344453616 05 1605", "4": "36300444",
    "5": "400003 0333444536160 1605", "6": "4030100105163645443303", "7": "004026", "8": "13020110304142331304051636454433",
    "9": "434130100102134343 4345361605", ".": "2526", ",": "2517", "!": "2024 2626", "?": "0110304142232 2324 2626", ":": "2222 2525",
    "-": "1333", "/": "0640", "+": "2125 0343", "'": "2021", "(": "30121436", ")": "10323416", "%": "0640 0101 4545", "*": "2125 0244 0442",
}  # fmt: skip


def tex_font():
    """16 by 6 cells of 16 by 20 texels, ASCII 32 to 127, in 256 by 128."""
    scale = 4
    im = np.zeros((128 * scale, 256 * scale))
    yy, xx = np.mgrid[0 : 20 * scale, 0 : 16 * scale] / scale
    for ch in range(33, 97):
        s = STROKES.get(chr(ch))
        if not s:
            continue
        d = np.full(xx.shape, 1e9)
        for line in s.split():
            pts = [(int(line[i]) * 2.4 + 3.2, int(line[i + 1]) * 2.35 + 3.0) for i in range(0, len(line) - 1, 2)]
            for (ax, ay), (bx, by) in zip(pts, pts[1:] if len(pts) > 1 else pts):
                l2 = (bx - ax) ** 2 + (by - ay) ** 2
                t = np.clip(((xx - ax) * (bx - ax) + (yy - ay) * (by - ay)) / l2, 0, 1) if l2 else 0
                d = np.minimum(d, np.hypot(xx - ax - t * (bx - ax), yy - ay - t * (by - ay)))
        c, r = (ch - 32) % 16, (ch - 32) // 16
        im[r * 20 * scale : (r + 1) * 20 * scale, c * 16 * scale : (c + 1) * 16 * scale] = np.clip(1.55 - d, 0, 1)
    a = im.reshape(128, scale, 256, scale).mean((1, 3))
    lv = np.clip(a * 15 + 0.5, 0, 15).astype(np.uint8)
    pal = np.array([(255, 255, 255, round(i * 128 / 15)) for i in range(16)], np.uint8)
    b = (lv.reshape(-1)[::2] | lv.reshape(-1)[1::2] << 4).astype(np.uint8).tobytes()
    return struct.pack("<8I", PSMT4, 256, 128, 1, 0, 0, 0, 0) + pal.tobytes() + b


# ---------------------------------------------------------------- meshes


def vif(cmd, num, imm):
    return cmd << 24 | num << 16 | imm


def pack_mesh(strips, program):
    """strips: lists of (position, colour rgba 0..255 or normal -1..1, uv)."""
    batches, cur = [], []
    for s in strips:
        i = 0
        while i < len(s) - 2:
            room = BATCH - len(cur)
            if room < 3:
                batches.append(cur)
                cur, room = [], BATCH
            part = s[i : i + room]
            odd = i & 1  # keep the winding across a split: repeat the first vertex
            if odd and len(part) + 1 <= room:
                part = [part[0]] + part
                cur += [(v, k < 3) for k, v in enumerate(part)]
                i += len(part) - 3
            else:
                cur += [(v, k < 2) for k, v in enumerate(part)]
                i += len(part) - 2
    if cur:
        batches.append(cur)
    out = bytearray()
    pts = [v[0] for s in strips for v in s]
    lo, hi = np.min(pts, 0), np.max(pts, 0)
    mid = (lo + hi) / 2
    rad = max(np.linalg.norm(np.array(p) - mid) for p in pts)
    tris = 0
    for b in batches:
        n = len(b)
        tris += sum(not cut for _, cut in b)
        w = struct.pack("<4I", vif(0x01, 0, 0x0103), vif(0x6C, n, 0x8001), 0, 0)[:8]  # STCYCL 1,3; V4-32
        for (p, _, _), cut in b:
            w += struct.pack("<4f", *p, 2048.0 if cut else 0.0)
        if program == LIT:
            w += struct.pack("<I", vif(0x6E, n, 0x8002))  # V4-8, signed
            for (_, c, _), _ in b:
                w += struct.pack("<4b", *(int(max(-127, min(127, round(x * 127)))) for x in c), 0)
        else:
            w += struct.pack("<I", vif(0x6E, n, 0xC002))  # V4-8, unsigned
            for (_, c, _), _ in b:
                w += struct.pack("<4B", *(int(max(0, min(255, round(x)))) for x in c))
        w += struct.pack("<I", vif(0x65, n, 0x8003))  # V2-16, signed, 12 fraction bits
        for (_, _, t), _ in b:
            w += struct.pack("<2h", *(int(max(-32768, min(32767, round(x * 4096)))) for x in t))
        w += struct.pack("<3I", vif(0x01, 0, 0x0101), vif(0x60, 1, 0x8000), n)  # S-32: the count
        w += struct.pack("<I", vif(0x14, 0, program))  # MSCAL
        w += bytes(-(len(w) + 8) % 16)
        out += struct.pack("<2I", 0x10000000 | (len(w) - 8) // 16, 0) + w  # CNT, two codes in the tag
    # The tag's upper half holds two VIF codes, so each batch is tag + data.
    out += struct.pack("<4I", 0x60000000, 0, 0, 0)
    head = struct.pack("<4f4I", *mid, rad, tris, sum(len(b) for b in batches), len(batches), program)
    return head + bytes(out)


def lit_strip_grid(p, uv, close=False):
    """Strips over a grid of points p[row][col] with smooth normals."""
    p = np.array(p, float)
    du = np.empty_like(p)
    if close:
        du = np.roll(p[:, :-1], -1, 1) - np.roll(p[:, :-1], 1, 1)
        du = np.concatenate([du, du[:, :1]], 1)
    else:
        du = np.gradient(p, axis=1)
    dv = np.gradient(p, axis=0)
    n = np.cross(du, dv)
    n /= np.maximum(np.linalg.norm(n, axis=2, keepdims=True), 1e-9)
    strips = []
    for r in range(len(p) - 1):
        s = []
        for c in range(p.shape[1]):
            for q in (r, r + 1):
                s.append((tuple(p[q, c]), tuple(n[q, c]), uv(q, c)))
        strips.append(s)
    return strips


def loft(rings, sides=8, us=2.0, vs=0.5, cap=True):
    """A closed tube through rings of (x, y, z, rx, rz), bottom to top."""
    p = []
    for x, y, z, rx, rz in rings:
        p.append([(x + rx * math.cos(-2 * math.pi * c / sides), y, z + rz * math.sin(-2 * math.pi * c / sides)) for c in range(sides + 1)])
    strips = lit_strip_grid(p, lambda r, c: (c / sides * us, -rings[r][1] * vs), True)
    if cap:
        for ring, up in ((rings[-1], 1), (rings[0], -1)):
            x, y, z, rx, rz = ring
            if max(rx, rz) < 0.02:
                continue
            q = [(x + rx * math.cos(2 * math.pi * c / sides), y, z + rz * math.sin(2 * math.pi * c / sides)) for c in range(sides)]
            order, a, b = [], 0, sides - 1
            while a <= b:
                order.append(a)
                if a != b:
                    order.append(b)
                a, b = a + 1, b - 1
            strips.append([(q[i], (0, up, 0), (q[i][0] * vs, q[i][2] * vs)) for i in order])
    return strips


def box(x0, y0, z0, x1, y1, z1, s=0.25):
    """Six faces, textured by position."""
    f = []
    for n, a, b, o in (
        ((0, 0, 1), (1, 0, 0), (0, 1, 0), (x0, y0, z1)), ((0, 0, -1), (-1, 0, 0), (0, 1, 0), (x1, y0, z0)),
        ((1, 0, 0), (0, 0, -1), (0, 1, 0), (x1, y0, z1)), ((-1, 0, 0), (0, 0, 1), (0, 1, 0), (x0, y0, z0)),
        ((0, 1, 0), (1, 0, 0), (0, 0, -1), (x0, y1, z1)), ((0, -1, 0), (1, 0, 0), (0, 0, 1), (x0, y0, z0)),
    ):  # fmt: skip
        d = np.array((x1 - x0, y1 - y0, z1 - z0))
        la, lb = abs(np.dot(a, d)), abs(np.dot(b, d))
        o, a, b = np.array(o, float), np.array(a, float) * la, np.array(b, float) * lb
        nu, nv = max(1, round(la / 4)), max(1, round(lb / 4))
        for j in range(nv):
            s_ = []
            for i in range(nu + 1):
                for k in (j + 1, j):
                    p = o + a * i / nu + b * k / nv
                    s_.append((tuple(p), n, (la * i / nu * s, -lb * k / nv * s)))
            f.append(s_)
    return f


# ---------------------------------------------------------------- sounds

COEF = ((0, 0), (60, 0), (115, -52), (98, -55), (122, -60))


def adpcm(pcm, loop=False):
    """SPU2 ADPCM of floats in -1..1, 28 samples a block, looped or ended."""
    x = np.clip(np.asarray(pcm) * 32000, -32768, 32767)
    x = np.concatenate([x, np.zeros(-len(x) % 28)])
    out = bytearray(16)
    s1 = s2 = 0.0
    n = len(x) // 28
    for b in range(n):
        blk = x[b * 28 : b * 28 + 28].tolist()
        best = None
        for f, (c1, c2) in enumerate(COEF):
            p1, p2, m = s1, s2, 0.0
            for v in blk:
                m = max(m, abs(v - (p1 * c1 + p2 * c2) / 64))
                p1, p2 = v, p1
            shift = 12
            while shift > 0 and m / (1 << (12 - shift)) > 7:
                shift -= 1
            q1, q2, err, nib = s1, s2, 0.0, []
            for v in blk:
                pred = (q1 * c1 + q2 * c2) / 64
                d = max(-8, min(7, round((v - pred) / (1 << (12 - shift)))))
                nib.append(d & 15)
                o = max(-32768, min(32767, pred + d * (1 << (12 - shift))))
                err += (o - v) ** 2
                q1, q2 = o, q1
            if best is None or err < best[0]:
                best = (err, f, shift, nib, q1, q2)
        _, f, shift, nib, s1, s2 = best
        flag = (6 if b == 0 else 3 if b == n - 1 else 2) if loop else (1 if b == n - 1 else 0)
        out += bytes((shift | f << 4, flag)) + bytes(nib[i] | nib[i + 1] << 4 for i in range(0, 28, 2))
    if not loop:
        out += bytes((0, 7)) + bytes(14)
    return bytes(out)


def loop_fade(x, n):
    """Blend the tail into the head so a loop has no seam."""
    t = np.linspace(0, 1, n)
    y = x[:-n].copy()
    y[:n] = y[:n] * np.sqrt(t) + x[-n:] * np.sqrt(1 - t)
    return y


def filtered(n, lo, hi, seed, rate):
    f = np.fft.rfft(rng(seed).standard_normal(n))
    k = np.fft.rfftfreq(n, 1 / rate)
    f *= (1 / np.sqrt(1 + (k / hi) ** 4)) * (1 - 1 / np.sqrt(1 + (k / max(lo, 1)) ** 4))
    y = np.fft.irfft(f, n)
    return y / np.abs(y).max()


# ---------------------------------------------------------------- archive


def pack(path, files):
    """{magic, count}, then per file {name[24], offset, size}, then the files on sectors."""
    pos = (16 + 32 * len(files) + 2047) // 2048 * 2048
    head, body = struct.pack("<4sI8x", b"CAPE", len(files)), bytearray()
    for name, data in files.items():
        head += struct.pack("<24sII", name.encode(), pos + len(body), len(data))
        body += data + bytes(-len(data) % 2048)
    with open(path, "wb") as f:
        f.write(head + bytes(pos - len(head)) + body)
    return pos + len(body)


def icon():
    """The save's 3D icon: a turning shard, one still shape and a 128 by 128 texture."""
    tri = []
    for i in range(6):
        a, b = i * math.pi / 3, (i + 1) * math.pi / 3
        p, q = (1.1 * math.cos(a), -2.6, 1.1 * math.sin(a)), (1.1 * math.cos(b), -2.6, 1.1 * math.sin(b))
        m = (a + b) / 2
        for tip, up in (((0, -5, 0), -0.4), ((0, -0.2, 0), 0.4)):
            tri += [(v, (math.cos(m), up, math.sin(m)), uv) for v, uv in ((tip, (0.5, 0)), (p, (0, 1)), (q, (1, 1)))]
    out = struct.pack("<3IfI", 0x00010000, 1, 7, 1.0, len(tri))
    for v, n, uv in tri:
        out += struct.pack("<4h", *(int(x * 1024) for x in v), 1024) + struct.pack("<4h", *(int(x * 4096) for x in n), 0)
        out += struct.pack("<2h4B", int(uv[0] * 4095), int(uv[1] * 4095), 255, 190, 110, 128)
    out += struct.pack("<2IfII", 1, 1, 1.0, 0, 1) + struct.pack("<2I2f", 0, 1, 0.0, 1.0)
    t = ramp(noise(128, 1.2, 30), (214, 150, 70), (250, 214, 150), (255, 246, 220)).astype(np.uint16) >> 3
    return out + (t[..., 0] | t[..., 1] << 5 | t[..., 2] << 10 | 0x8000).astype("<u2").tobytes()
