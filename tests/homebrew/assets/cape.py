"""The world of "Windward Light": a windy cliff walk with ruins and a lighthouse.

    python3 assets/cape.py <out.pak>
"""

import math
import struct
import sys

import numpy as np

from kit import *

SUN = np.array((-0.40, 0.38, 0.82))
SUN /= np.linalg.norm(SUN)
CELL, NX, NZ, X0, Z0 = 2.5, 40, 144, -30.0, -30.0  # the height grid: 100 m by 360 m
CHUNK = 8


# ---------------------------------------------------------------- the land

BUMP = noise(256, 1.7, 40)
FINE = noise(256, 0.9, 41)


def tile(n, x, z, scale):
    u, v = (x / scale) % 256, (z / scale) % 256
    i, j = int(u), int(v)
    f, g = u - i, v - j
    a, b = n[j, i] * (1 - f) + n[j, (i + 1) % 256] * f, n[(j + 1) % 256, i] * (1 - f) + n[(j + 1) % 256, (i + 1) % 256] * f
    return a * (1 - g) + b * g


def smooth(a, b, x):
    t = min(1, max(0, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)


def edge(z):
    """x of the cliff's lip."""
    return -7 + 5 * math.sin(z * 0.045) + 2.5 * math.sin(z * 0.13 + 1) - 8 * smooth(255, 290, z)


def path(z):
    return edge(z) + 9 + 3.5 * math.sin(z * 0.06 + 2)


def plateau(z):
    return 15 + 3 * math.sin(z * 0.028 + 0.5) + 5 * smooth(120, 200, z) + 4 * smooth(240, 290, z) - 3 * smooth(70, 95, z) * (1 - smooth(105, 125, z))


def height(x, z):
    e = edge(z)
    h = plateau(z)
    end = smooth(300, 322, z)  # the cape ends in the sea
    h = h * (1 - end) - 4 * end
    d = x - e
    n, f = tile(BUMP, x, z, 0.5), tile(FINE, x, z, 0.35)
    hill = max(0, d - 24)
    top = h + (n - 0.5) * 3.4 + 0.016 * hill * hill + 0.1 * hill * n * 2
    p = abs(x - path(z))
    top = top * (1 - 0.55 * smooth(5, 1, p)) + (h - 0.25) * 0.55 * smooth(5, 1, p)
    if d < 0:
        fall = min(1, -d / 7) ** 0.75
        top = top * (1 - fall) + (-3.5 + 4.5 * f) * fall + 5 * (f - 0.5) * math.sin(math.pi * fall)
    elif d < 2:
        top -= 0.4 * (1 - d / 2)
    return top


H = np.array([[height(X0 + c * CELL, Z0 + r * CELL) for c in range(NX + 1)] for r in range(NZ + 1)])


def at(x, z):
    u, v = (x - X0) / CELL, (z - Z0) / CELL
    c, r = min(NX - 1, max(0, int(u))), min(NZ - 1, max(0, int(v)))
    f, g = u - c, v - r
    return (H[r, c] * (1 - f) + H[r, c + 1] * f) * (1 - g) + (H[r + 1, c] * (1 - f) + H[r + 1, c + 1] * f) * g


gz, gx = np.gradient(H, CELL)
N = np.stack([-gx, np.ones_like(H), -gz], 2)
N /= np.linalg.norm(N, axis=2, keepdims=True)


def sunlit(r, c):
    """1 in the sun, less where the land shades it."""
    x, y, z = X0 + c * CELL, H[r, c] + 0.4, Z0 + r * CELL
    lit = 1.0
    for i in range(1, 14):
        t = i * 2.2
        px, pz = x + SUN[0] * t, z + SUN[2] * t
        if not (X0 < px < X0 + NX * CELL and Z0 < pz < Z0 + NZ * CELL):
            break
        lit = min(lit, 1 + (y + SUN[1] * t - at(px, pz)) * 0.8)
    return max(0.0, min(1.0, lit))


def light(n, sun):
    d = max(0.0, float(np.dot(n, SUN))) * sun
    sky = 0.5 + 0.5 * n[1]
    return np.array((158, 128, 88)) * d + np.array((58, 66, 88)) * sky + np.array((22, 20, 18))


def ground_color(r, c):
    x, z = X0 + c * CELL, Z0 + r * CELL
    col = light(N[r, c], sunlit(r, c))
    trail = smooth(3.2, 0.8, abs(x - path(z))) * smooth(-25, -10, z)
    col = col * (1 - trail) + col * np.array((1.55, 1.18, 1.05)) * trail
    return col * (0.86 + 0.28 * tile(BUMP, x + 90, z, 0.33))


COL = np.array([[ground_color(r, c) for c in range(NX + 1)] for r in range(NZ + 1)])


def rocky(r, c):
    return N[r : r + 2, c : c + 2, 1].min() < 0.72


def chunk(r0, c0, step=1):
    """The strips of 8x8 cells, or of every other point for one far away."""
    grass, rock = [], []
    for r in range(r0, r0 + CHUNK, step):
        run, kind = [], None
        for c in range(c0, c0 + CHUNK, step):
            k = rocky(r, c) if step == 1 else N[r + 1, c + 1, 1] < 0.74
            if k != kind:
                if run:
                    (rock if kind else grass).append(run)
                run, kind = [], k
            for q in (c, c + step) if not run else (c + step,):
                for s in (r, r + step):
                    x, z = X0 + q * CELL, Z0 + s * CELL
                    # texture coordinates stay small: they start at the chunk
                    uv = ((z - Z0 - r0 * CELL) / 9, -(H[s, q] + (q - c0) * CELL * 0.8) / 9) if k else ((x - X0 - c0 * CELL) / 5, (z - Z0 - r0 * CELL) / 5)
                    col = COL[s, q] * (1.08 if k else 1.0)
                    run.append(((x, H[s, q], z), (*col, 128), uv))
        (rock if kind else grass).append(run)
    return grass, rock


def tufts(r0, c0, r):
    out = []
    for _ in range(10):
        x, z = X0 + (c0 + r.uniform(0, CHUNK)) * CELL, Z0 + (r0 + r.uniform(0, CHUNK)) * CELL
        y = at(x, z)
        c, k = min(NX - 1, int((x - X0) / CELL)), min(NZ - 1, int((z - Z0) / CELL))
        if rocky(k, c) or abs(x - path(z)) < 2.2 or y < 3 or z > 300 or math.hypot(x - path(284) - 2, z - 288) < 6:
            continue
        col = COL[k, c] * 1.05
        s, a = r.uniform(0.5, 1.0), r.uniform(0, math.pi)
        for b in (a, a + math.pi / 2):
            dx, dz = math.cos(b) * s * 0.8, math.sin(b) * s * 0.8
            top = 1.25 * s
            out.append([
                ((x - dx, y + top, z - dz), (*col * 1.15, 128), (0.02, 0.02)), ((x - dx, y - 0.1, z - dz), (*col * 0.8, 128), (0.02, 1)),
                ((x + dx, y + top, z + dz), (*col * 1.15, 128), (0.98, 0.02)), ((x + dx, y - 0.1, z + dz), (*col * 0.8, 128), (0.98, 1)),
            ])  # fmt: skip
    return out


# ---------------------------------------------------------------- what stands on it


def column(h, broken=False):
    s = box(-0.75, 0, -0.75, 0.75, 0.45, 0.75)
    s += loft([(0, 0.45, 0, 0.58, 0.58), (0, 0.7, 0, 0.5, 0.5), (0, h * 0.5, 0, 0.47, 0.47), (0, h - 0.4, 0, 0.42, 0.42), (0, h, 0, 0.46, 0.46)], 10, 2, 0.25)
    if not broken:
        s += box(-0.65, h, -0.65, 0.65, h + 0.35, 0.65)
    return s


def arch(span, h, t):
    """Two piers and a round arch of wedge stones."""
    s = box(-span / 2 - t, 0, -t / 2, -span / 2, h, t / 2) + box(span / 2, 0, -t / 2, span / 2 + t, h, t / 2)
    n, r0, r1 = 10, span / 2, span / 2 + t
    ring = lambda r, z: [(r * math.cos(math.pi * i / n), h + r * math.sin(math.pi * i / n), z) for i in range(n + 1)]
    for z, nz in ((t / 2, 1), (-t / 2, -1)):
        a, b = ring(r0, z), ring(r1, z)
        s.append([(p, (0, 0, nz), (p[0] / 4, -p[1] / 4)) for i in range(n + 1) for p in (a[i], b[i])])
    for r, k in ((r0, -1), (r1, 1)):
        a, b = ring(r, -t / 2), ring(r, t / 2)
        s.append([(p, (k * math.cos(math.pi * i / n), k * math.sin(math.pi * i / n), 0), (i * 0.4, p[2] / 4)) for i in range(n + 1) for p in (a[i], b[i])])
    return s


def steps(n, w, rise, run):
    s = []
    for i in range(n):
        s += box(-w / 2, 0, i * run, w / 2, (i + 1) * rise, (i + 1) * run + (0 if i < n - 1 else 1.5))
    return s


def lighthouse():
    body = [(0, y, 0, 3.4 - 0.085 * y, 3.4 - 0.085 * y) for y in np.linspace(0, 17, 9)]
    tower = [[(p, n, (uv[0], -p[1] / 6.8)) for p, n, uv in s] for s in loft(body, 16, 3, 0.15)]
    stone = loft([(0, -2.5, 0, 4.6, 4.6), (0, 0.5, 0, 4.4, 4.4)], 16, 5, 0.2)
    stone += loft([(0, 17, 0, 2.6, 2.6), (0, 17.5, 0, 2.8, 2.8)], 16, 4, 0.3)
    for i in range(8):
        a = i * math.pi / 4
        x, z = 1.5 * math.cos(a), 1.5 * math.sin(a)
        stone += box(x - 0.07, 17.5, z - 0.07, x + 0.07, 20.2, z + 0.07)
    stone += loft([(0, 20.2, 0, 1.95, 1.95), (0, 20.5, 0, 1.9, 1.9), (0, 21.6, 0, 0.5, 0.5), (0, 22.2, 0, 0.08, 0.08)], 12, 2, 0.4)
    stone += box(-0.7, 0.5, 3.2, 0.7, 2.7, 3.9)
    return tower, stone


def rock(seed):
    r = rng(seed)
    rings = [(r.uniform(-0.1, 0.1), y, r.uniform(-0.1, 0.1), s * r.uniform(0.8, 1.2), s * r.uniform(0.8, 1.2)) for y, s in ((-0.4, 0.9), (0.1, 1.05), (0.5, 0.85), (0.85, 0.45))]
    return loft(rings, 7, 1, 0.5)


# ---------------------------------------------------------------- the traveller


def body_parts():
    """Each around its own joint, y up, facing +z."""
    torso = loft([(0, -0.06, 0, 0.15, 0.11), (0, 0.1, 0, 0.16, 0.12), (0, 0.32, 0.01, 0.19, 0.13), (0, 0.46, 0, 0.17, 0.11), (0, 0.54, 0, 0.07, 0.07)], 10, 2, 1)
    hood = loft([(0, -0.02, 0, 0.12, 0.13), (0, 0.06, -0.01, 0.15, 0.16), (0, 0.18, -0.02, 0.15, 0.17), (0, 0.28, -0.05, 0.1, 0.13), (0, 0.35, -0.13, 0.03, 0.04)], 10, 2, 1)
    face = loft([(0, 0.02, 0.085, 0.085, 0.07), (0, 0.1, 0.1, 0.1, 0.075), (0, 0.19, 0.09, 0.09, 0.07)], 8, 1, 1)
    thigh = loft([(0, -0.42, 0, 0.065, 0.07), (0, -0.2, 0, 0.08, 0.09), (0, 0.02, 0, 0.09, 0.1)], 8, 1, 1)
    shin = loft([(0, -0.40, 0.01, 0.055, 0.06), (0, -0.15, -0.01, 0.07, 0.075), (0, 0.03, 0, 0.065, 0.07)], 8, 1, 1)
    boot = loft([(0, -0.46, 0.04, 0.07, 0.13), (0, -0.40, 0.03, 0.07, 0.115), (0, -0.33, 0, 0.075, 0.08), (0, -0.2, 0, 0.08, 0.085)], 8, 1, 1)
    arm = loft([(0, -0.29, 0, 0.045, 0.045), (0, -0.12, 0, 0.055, 0.06), (0, 0.03, 0, 0.06, 0.065)], 8, 1, 1)
    fore = loft([(0, -0.34, 0, 0.03, 0.035), (0, -0.27, 0, 0.045, 0.05), (0, -0.1, 0, 0.045, 0.05), (0, 0.02, 0, 0.045, 0.045)], 8, 1, 1)
    return {"torso": torso, "hood": hood, "face": face, "thigh": thigh, "shin": shin, "boot": boot, "arm": arm, "fore": fore}


def shard():
    s = []
    top, bot = (0, 0.55, 0), (0, -0.55, 0)
    for i in range(6):
        a, b = i * math.pi / 3, (i + 1) * math.pi / 3
        p, q = (0.24 * math.cos(a), 0.08, 0.24 * math.sin(a)), (0.24 * math.cos(b), 0.08, 0.24 * math.sin(b))
        m = (a + b) / 2
        s.append([(top, (math.cos(m) * 0.8, 0.6, math.sin(m) * 0.8), (0.5, 0)), (p, (math.cos(m), 0.2, math.sin(m)), (0, 0.5)), (q, (math.cos(m), 0.2, math.sin(m)), (1, 0.5)), (bot, (math.cos(m) * 0.8, -0.6, math.sin(m) * 0.8), (0.5, 1))])
    return s


# ---------------------------------------------------------------- sky and far things


def sky():
    """A dome around the camera, one colour a vertex, brightest around the sun."""
    s = []
    el = [-0.25, -0.02, 0.02, 0.08, 0.18, 0.34, 0.6, 1.0, 1.5]
    n = 24

    def v(e, i):
        a = 2 * math.pi * i / n
        d = np.array((math.cos(e) * math.sin(a), math.sin(e), math.cos(e) * math.cos(a)))
        c = ramp(np.array(max(0, min(1, (e + 0.02) / 1.1))), (236, 196, 158), (206, 186, 182), (146, 160, 190), (92, 122, 172), (66, 96, 150))
        g = max(0.0, float(np.dot(d, SUN * np.array((1, 0.62, 1)) / np.linalg.norm(SUN * np.array((1, 0.62, 1))))))
        c = c + np.array((70, 48, 10)) * g ** 5 + np.array((50, 44, 30)) * g ** 30
        if e < -0.1:
            c = np.array((150, 160, 168))
        return (tuple(d * 380), (*np.minimum(c, 255), 128), (0, 0))

    for j in range(len(el) - 1):
        s.append([v(el[k], i) for i in range(n + 1) for k in (j, j + 1)])
    return s


def clouds():
    s = []
    r = rng(50)
    for i in range(15):
        a, e = i * 2 * math.pi / 15 + r.uniform(-0.15, 0.15), r.uniform(0.1, 0.36)
        w, h, flip = r.uniform(0.16, 0.34), r.uniform(0.045, 0.085), r.integers(2)
        q = []
        for u in (0, 1):
            for t in (1, 0):
                b, f = a + (u - 0.5) * 2 * w, e + (t - 0.5) * 2 * h
                p = (370 * math.cos(f) * math.sin(b), 370 * math.sin(f), 370 * math.cos(f) * math.cos(b))
                q.append((p, (132, 126, 122, 112), (u if flip else 1 - u, 1 - t)))
        s.append(q)
    return s


def foam():
    """A band of foam where the cliff meets the sea."""
    s, run, u = [], [], 0.0
    for r in range(NZ * 2):
        z = Z0 + r * CELL / 2
        x = next((x for x in np.arange(X0, edge(z) + 30, 0.5) if at(x, z) > 0.1), None) if z < 318 else None
        if x is None or x < X0 + 0.6:
            continue
        fade = 110 * smooth(-30, -24, z)
        run += [((x - 3.4, 0.35, z), (128, 128, 128, 0), (u, 0)), ((x + 0.8, 0.45, z), (128, 128, 128, fade), (u, 1))]
        u += 0.28
        if len(run) >= 32:
            s.append(run)
            run, u = run[-2:], u % 1 + 0
            run = [(p, c, (u - 0.28 + 0, t[1])) for p, c, t in run]
    s.append(run)
    return s


# ---------------------------------------------------------------- where things are


def place():
    """Props {mesh, x, y, z, turn, scale}, colliders {kind, x, z, a, b, turn, base, top}, shards {x, y, z}."""
    props, solid, shards = [], [], []

    def put(mesh, x, z, turn=0.0, scale=1.0, sink=0.15, y=None):
        y = (min(at(x + a, z + b) for a in (-0.6, 0.6) for b in (-0.6, 0.6)) if y is None else y) - sink
        props.append((mesh, x, y, z, turn, scale))
        return y

    def col(x, z, h=5, broken=False):
        y = put("column_low" if broken else "column", x, z)
        solid.append((0, x, z, 0.62, 0.62, 0.0, y, y + (2.1 if broken else 5.35)))

    def block(x, z, w, d, h, turn=0.0, mesh="block"):  # block is 2 by 1 by 2
        y = put(mesh, x, z, turn)
        solid.append((1, x, z, w / 2, d / 2, turn, y, y + h))
        return y + h

    # The colonnade.
    for i in range(5):
        z = 32 + i * 6.5
        for side in (-1, 1):
            col(path(z) + side * 3.6, z, broken=(i * 3 + side) % 4 == 2)
    for z in (16, 80, 150, 218):  # arches over the trail
        x = path(z)
        t = math.atan2(path(z + 1) - path(z - 1), 2)
        y = put("arch", x, z, t, sink=0.4)
        for side in (-1, 1):
            solid.append((1, x + side * 2.5 * math.cos(t), z - side * 2.5 * math.sin(t), 0.5, 0.5, t, y, y + 7))
    # Terraces to climb, each with a shard on top.
    for z, side in ((60, 1), (112, 1), (178, 1), (236, 1)):
        x = path(z) + side * 7.5
        y = put("stairs", x, z, 0, sink=0.3)
        for i in range(6):
            solid.append((1, x, z + (i + 0.5) * 0.7 + (0.75 if i == 5 else 0), 1.5, 0.35 + (0.75 if i == 5 else 0), 0, y, y + (i + 1) * 0.42))
        top = y + 6 * 0.42
        shards.append((x, top + 0.9, z + 5.0))
    # Fallen blocks, some a jump up.
    r = rng(60)
    for z in (46, 72, 94, 101, 134, 141, 165, 196, 206, 228, 250, 258):
        x = path(z) + r.choice([-1, 1]) * r.uniform(3.2, 6)
        block(x, z, 2, 2, 1, r.uniform(0, 1.5))
    for i, z in enumerate((26, 92, 128, 160, 200, 252)):  # shards off the trail
        x = path(z) + (-4.6 if i & 1 else 5.5)
        shards.append((x, at(x, z) + 1.0, z))
    for z in range(-8, 296, 11):  # rocks
        x = path(z) + r.choice([-1, 1]) * r.uniform(5.5, 13)
        x = max(x, edge(z) + 2)
        put("rock", x, z, r.uniform(0, 6), r.uniform(0.5, 1.7), 0.2)
    for z in range(-20, 300, 16):  # and sea stacks
        x = edge(z) - r.uniform(11, 17)
        props.append(("stack", x, -2.5, z, r.uniform(0, 6), r.uniform(0.7, 1.5)))
    lx, lz = path(284) + 2, 288.0
    ly = put("tower", lx, lz, math.pi, sink=0.2)
    props.append(("tower_stone", lx, ly, lz, math.pi, 1.0))
    solid.append((0, lx, lz, 4.5, 4.5, 0.0, ly - 4, ly + 0.5))
    solid.append((0, lx, lz, 3.5, 3.5, 0.0, ly - 4, ly + 17.0))
    return props, solid, shards, (lx, ly, lz)


# ---------------------------------------------------------------- sound


def sounds():
    rate = 22050
    t = lambda s: np.arange(int(s * rate)) / rate
    out = {}
    wind = filtered(rate * 3, 120, 700, 70, rate) * 0.7
    out["wind"] = (loop_fade(wind * (0.75 + 0.25 * np.sin(2 * math.pi * np.arange(len(wind)) / len(wind) * 2)), 6000), True, rate)
    sea = filtered(rate * 4, 200, 2600, 71, rate)
    swell = 0.35 + 0.65 * (0.5 - 0.5 * np.cos(2 * math.pi * np.arange(len(sea)) / len(sea))) ** 2
    out["sea"] = (loop_fade(sea * swell * 0.8, 6000), True, rate)
    s = t(0.11)
    out["step"] = (filtered(len(s), 150, 2200, 72, rate) * np.exp(-s * 45) * 0.8, False, rate)
    s = t(0.26)
    out["jump"] = (filtered(len(s), 300, 1500, 73, rate) * np.sin(math.pi * s / 0.26) ** 2 * 0.6, False, rate)
    s = t(0.2)
    out["land"] = ((np.sin(2 * math.pi * 75 * s) * 0.6 + filtered(len(s), 80, 1200, 74, rate) * 0.7) * np.exp(-s * 26), False, rate)
    s = t(1.3)
    out["chime"] = (sum(a * np.sin(2 * math.pi * f * s) * np.exp(-s * d) for f, a, d in ((880, 0.4, 3.2), (2217, 0.24, 5), (1320, 0.22, 4), (4434, 0.08, 9))), False, rate)

    def pluck(f, sec):  # a struck string, Karplus and Strong's way
        n = round(rate / f)
        buf = filtered(n, 60, 5000, 75, rate)
        x = np.empty(int(sec * rate))
        for i in range(len(x)):
            k = i % n
            x[i] = buf[k]
            buf[k] = 0.4985 * (buf[k] + buf[(k + 1) % n])
        return x / np.abs(x).max() * 0.8

    out["harp"] = (pluck(220.5, 1.4), False, rate)
    s = np.arange(rate // 21 * 21) / rate  # whole periods of 220.5 Hz, so it loops
    pad = sum(a * np.sin(2 * math.pi * f * s + p) for f, a, p in ((220.5, 0.3, 0), (221.55, 0.25, 1), (441, 0.12, 2), (661.5, 0.06, 0.4)))
    n = len(s) // 28 * 28
    pad = pad[:n]
    out["pad"] = (loop_fade(pad, 2800), True, rate)
    return out


def bank(snds):
    """{count}, then per sound {offset, size, pitch, loop}, then ADPCM on 64 bytes."""
    data, head = bytearray(), struct.pack("<4I", len(snds), 0, 0, 0)
    for pcm, loop, rate in snds.values():
        a = adpcm(pcm, loop)
        head += struct.pack("<4I", len(data), len(a), round(rate / 48000 * 4096), int(loop))
        data += a + bytes(-len(a) % 64)
    head += bytes(256 - len(head))
    return head + bytes(data)


def textures():
    return {
        "grass.tex": pack_texture(tex_grass()), "rock.tex": pack_texture(tex_rock()), "stone.tex": pack_texture(tex_stone()),
        "sea.tex": pack_texture(tex_sea()), "foam.tex": pack_texture(tex_foam(), alpha=True), "cloth.tex": pack_texture(tex_cloth()),
        "plaster.tex": pack_texture(tex_plaster()), "tuft.tex": pack_texture(tex_tuft(), alpha=True), "puff.tex": pack_texture(tex_puff(), alpha=True),
        "glow.tex": pack_texture(tex_glow(), alpha=True), "cloud.tex": pack_texture(tex_cloud(), alpha=True), "font.tex": tex_font(),
    }  # fmt: skip


def meshes():
    m = {}
    tower, stone = lighthouse()
    for name, s in {
        "column": column(5), "column_low": column(1.75, True), "arch": arch(4, 4.2, 1), "stairs": steps(6, 3, 0.42, 0.7), "block": box(-1, 0, -1, 1, 1, 1),
        "rock": rock(80), "stack": loft([(0, -1, 0, 4, 3.4), (0.3, 2.5, 0.1, 3.1, 2.8), (0.2, 6, 0.4, 2.3, 2.6), (0.5, 9, 0.2, 1.9, 1.5), (0.6, 10.5, 0.2, 1.0, 0.8)], 9, 3, 0.14),
        "tower": tower, "tower_stone": stone, "shard": shard(), **body_parts(),
    }.items():  # fmt: skip
        m[name + ".msh"] = pack_mesh(s, LIT)
    m["sky.msh"], m["clouds.msh"], m["foam.msh"] = pack_mesh(sky(), PRELIT), pack_mesh(clouds(), PRELIT), pack_mesh(foam(), PRELIT)
    return m


PROPS = ["column", "column_low", "arch", "stairs", "block", "rock", "stack", "tower", "tower_stone"]


def build(path_, extra={}):
    files = textures() | meshes() | extra
    r = rng(90)
    land = bytearray()
    index = []
    for r0 in range(0, NZ, CHUNK):
        for c0 in range(0, NX, CHUNK):
            row = []
            g, k = chunk(r0, c0)
            for s in (g, k, tufts(r0, c0, r), *chunk(r0, c0, 2)):
                if s:
                    row.append(len(land))
                    land += pack_mesh(s, PRELIT)
                    land += bytes(-len(land) % 16)
                else:
                    row.append(0xFFFFFFFF)
            index.append(struct.pack("<8I", *row, 0, 0, 0))
    files["land.idx"], files["land.msh"] = b"".join(index), bytes(land)
    files["height.bin"] = struct.pack("<2I3f3I", NX + 1, NZ + 1, X0, Z0, CELL, 0, 0, 0) + H.astype("<f4").tobytes()
    props, solid, shards, lamp = place()
    trail = [(path(z), at(path(z), z), z) for z in range(-20, 291, 5)]
    files["place.bin"] = (
        struct.pack("<4I", len(props), len(solid), len(shards), len(trail)) + struct.pack("<4f", *lamp, 0)
        + b"".join(struct.pack("<I5f2I", PROPS.index(p[0]), *p[1:], 0, 0) for p in props)
        + b"".join(struct.pack("<I7f", *s) for s in solid) + b"".join(struct.pack("<4f", *s, 0) for s in shards) + b"".join(struct.pack("<4f", *s, 0) for s in trail)
    )  # fmt: skip
    files["sound.bnk"], files["icon.icn"] = bank(sounds()), icon()
    size = pack(path_, files)
    print(f"{path_}: {len(files)} files, {size} bytes, land {len(land)}, {len(props)} props, {len(solid)} solids, {len(shards)} shards")


if __name__ == "__main__":
    build(sys.argv[1])
