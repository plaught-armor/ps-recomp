"""Makes everything the game draws and plays: assets.py <out dir>

Writes ASSETS.BIN (linked into the program), assets.h (where each part is)
and MUSIC.XA (2336-byte sector bodies). All of it is generated here; nothing
is taken from elsewhere. 128 units are a metre, y points down.
"""
import struct
import sys

import numpy as np

M = 128
rng = np.random.default_rng(7)
blob, head = bytearray(), []


def put(name, data, count=None):
    while len(blob) % 4:
        blob.append(0)
    head.append("#define A_%s %d" % (name, len(blob)))
    if count is not None:
        head.append("#define N_%s %d" % (name, count))
    blob.extend(data)


# ---------------------------------------------------------------- textures


def noise(n, cells, seed):
    """Smooth noise that repeats every n texels."""
    g = np.random.default_rng(seed).random((cells, cells))
    t = np.arange(n) * cells / n
    i = t.astype(int)
    f = t - i
    f = f * f * (3 - 2 * f)
    a = g[i][:, i] * (1 - f) + g[i][:, (i + 1) % cells] * f
    b = g[(i + 1) % cells][:, i] * (1 - f) + g[(i + 1) % cells][:, (i + 1) % cells] * f
    return a * (1 - f[:, None]) + b * f[:, None]


def fractal(seed, base=4):
    return sum(noise(64, base << k, seed + k) * 0.5 ** k for k in range(4)) / 1.875


def ramp(v, stops):
    v = np.clip(v, 0, 1) * (len(stops) - 1)
    i = np.minimum(v.astype(int), len(stops) - 2)
    s = np.array(stops, float)
    return s[i] + (s[i + 1] - s[i]) * (v - i)[..., None]


Y, X = np.mgrid[0:64, 0:64]
grass = ramp(fractal(1) * 0.7 + noise(64, 32, 9) * 0.45 - 0.05, [(48, 74, 28), (92, 126, 44), (134, 160, 62), (186, 186, 92)])
path = ramp(fractal(20) * 0.8 + noise(64, 32, 29) * 0.3, [(110, 98, 48), (164, 146, 78), (206, 180, 112)])
rock = ramp(np.abs(fractal(40, 3) - 0.5) * 3 + noise(64, 16, 49) * 0.35, [(62, 54, 52), (120, 106, 98), (168, 150, 134)])
joint = ((Y % 32 < 2) | ((X + (Y // 32) * 32) % 64 < 2)) * 0.45
stone = ramp(fractal(60) * 0.8 + 0.25 - joint, [(48, 46, 50), (130, 122, 114), (186, 176, 158)])
sea = ramp(np.abs(noise(64, 8, 80) - noise(64, 16, 81)) * 1.4 + 0.1, [(150, 170, 170), (92, 126, 138), (64, 98, 116)])
tuft = np.zeros((64, 64, 3))
for k in range(26):
    x0, lean, top = rng.uniform(14, 50), rng.uniform(-20, 20), rng.uniform(4, 34)
    c = np.array((104, 134, 52)) + rng.uniform(-26, 44)
    for y in range(int(top), 64):
        t = (63 - y) / (63 - top)
        x, w = x0 + lean * t * t, 1.8 * (1 - t) + 0.5
        tuft[y, max(0, int(x - w)):min(64, int(x + w) + 1)] = c * (0.55 + 0.6 * t)
r = np.hypot(X - 31.5, Y - 31.5) / 32
glow = np.clip(1 - r, 0, 1)[..., None] ** 2 * np.array((255, 226, 170))

FONT = {
    "A": "0E11111F111111", "B": "1E11111E11111E", "C": "0E11101010110E", "D": "1E11111111111E", "E": "1F10101E10101F",
    "F": "1F10101E101010", "G": "0E11101713110F", "H": "1111111F111111", "I": "0E04040404040E", "J": "0702020202120C",
    "K": "11121418141211", "L": "1010101010101F", "M": "111B1515111111", "N": "11191513111111", "O": "0E11111111110E",
    "P": "1E11111E101010", "Q": "0E11111115120D", "R": "1E11111E141211", "S": "0F10100E01011E", "T": "1F040404040404",
    "U": "1111111111110E", "V": "11111111110A04", "W": "11111115151B11", "X": "11110A040A1111", "Y": "11110A04040404",
    "Z": "1F01020408101F", "0": "0E11131519110E", "1": "040C040404040E", "2": "0E11010204081F", "3": "1F02040201110E",
    "4": "02060A121F0202", "5": "1F101E0101110E", "6": "0608101E11110E", "7": "1F010204080808", "8": "0E11110E11110E",
    "9": "0E11110F01020C", "/": "01010204081010", ":": "00040400040400", ".": "00000000000404", "-": "0000001F000000",
    "+": "0004041F040400", "!": "04040404040004", ",": "00000000040408",
}
font = np.zeros((64, 64, 3))
for ch, rows in FONT.items():
    k = ord(ch) - 32
    for y in range(7):
        for x in range(5):
            if int(rows[y * 2:y * 2 + 2], 16) >> (4 - x) & 1:
                font[k // 10 * 8 + y, k % 10 * 6 + x] = 255

names = ["GRASS", "PATH", "ROCK", "STONE", "SEA", "TUFT", "GLOW", "FONT"]
tiles = [grass, path, rock, stone, sea, tuft, glow, font]
average = [t.reshape(-1, 3).mean(0) for t in tiles]
bayer = np.array([[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]]) / 16
page = np.zeros((128, 256), np.uint16)
for k, t in enumerate(tiles):
    q = np.clip(t / 8 + (np.tile(bayer, (16, 16))[..., None] - 0.5) * (k < 7), 0, 31).astype(int)
    v = q[..., 0] | q[..., 1] << 5 | q[..., 2] << 10
    if k < 5:
        v = np.maximum(v, 1)
    if k == 6:
        v = np.where(v > 0, v | 0x8000, 0)  # blended
    page[k // 4 * 64:k // 4 * 64 + 64, k % 4 * 64:k % 4 * 64 + 64] = v
    head.append("#define T_%s %d" % (names[k], k))
head.append("#define T_NONE 255")
put("TEXTURES", page.tobytes())

# ------------------------------------------------------------------ meshes
# Evening light from ahead and the sea's side; a cool sky from above.

SUN = np.array((0.55, -0.42, 0.72)) / np.linalg.norm((0.55, -0.42, 0.72))
GAIN = 128 / 118


def light(n, shade=1.0):
    sun = np.clip(n @ SUN, 0, None) * shade
    sky = 0.5 - n[..., 1] * 0.5
    return (np.array((120, 88, 52)) * sun[..., None] + np.array((54, 58, 72)) * sky[..., None] + np.array((38, 34, 36))) * GAIN


class Mesh:
    def __init__(self):
        self.v, self.q = [], []

    def quad(self, p, tex, tint=(255, 255, 255), normal=None, shade=1.0):
        """p: four corners in order (u,v) 00, 10, 01, 11."""
        p = np.array(p, float)
        n = np.cross(p[1] - p[0], p[2] - p[0]) + np.cross(p[3] - p[1], p[2] - p[1])
        n = -n / (np.linalg.norm(n) + 1e-9)
        base = len(self.v)
        for k in range(4):
            c = light(np.array(normal[k] if normal is not None else n), shade) * np.array(tint) / 255
            flat = c * (average[tex] / 128 if tex != 255 else 1)
            self.v.append((p[k], c, flat))
        self.q.append((base, base + 1, base + 2, base + 3, tex))

    def box(self, lo, hi, tex, tint=(255, 255, 255), top=1.0, turn=0.0, at=(0, 0, 0)):
        """A box whose top (the smaller y) is scaled by top about its middle."""
        lo, hi, at = np.array(lo, float), np.array(hi, float), np.array(at, float)
        mid = (lo + hi) / 2
        c, s = np.cos(turn), np.sin(turn)

        def pt(x, y, z):
            p = np.array((hi[0] if x else lo[0], hi[1] if y else lo[1], hi[2] if z else lo[2]))
            if not y:
                p[0], p[2] = mid[0] + (p[0] - mid[0]) * top, mid[2] + (p[2] - mid[2]) * top
            return np.array((p[0] * c + p[2] * s, p[1], -p[0] * s + p[2] * c)) + at

        for f in ((0, 1), (1, 3), (3, 2), (2, 0)):
            a, b = f
            self.quad([pt(a & 1, 0, a >> 1), pt(b & 1, 0, b >> 1), pt(a & 1, 1, a >> 1), pt(b & 1, 1, b >> 1)], tex, tint)
        self.quad([pt(0, 0, 1), pt(1, 0, 1), pt(0, 0, 0), pt(1, 0, 0)], tex, tint)

    def tube(self, at, rings, sides, tex, tints=None, cap=True):
        """rings: (y, radius) from the bottom up."""
        at = np.array(at, float)
        for k in range(len(rings) - 1):
            (y0, r0), (y1, r1) = rings[k], rings[k + 1]
            tint = tints[k] if tints else (255, 255, 255)
            for s in range(sides):
                a, b = 2 * np.pi * s / sides, 2 * np.pi * (s + 1) / sides
                d0, d1 = np.array((np.sin(a), 0, -np.cos(a))), np.array((np.sin(b), 0, -np.cos(b)))
                up = np.array((0, y1, 0)), np.array((0, y0, 0))
                self.quad([at + d0 * r1 + up[0], at + d1 * r1 + up[0], at + d0 * r0 + up[1], at + d1 * r0 + up[1]], tex, tint, [d0, d1, d0, d1])
        if cap:
            y, r = rings[-1]
            pts = [at + np.array((np.sin(2 * np.pi * s / sides) * r, y, -np.cos(2 * np.pi * s / sides) * r)) for s in range(sides)]
            for s in range(1, sides - 1, 2):
                self.quad([pts[(s + 2) % sides], pts[s + 1], pts[0], pts[s]], tex, tints[-1] if tints else (255, 255, 255), [(0, -1, 0)] * 4)

    def pack(self):
        seen, order, at = {}, [], []
        for p, c, f in self.v:  # one of each corner that looks the same
            key = tuple(int(round(x)) for x in (*p, *c, *f))
            if key not in seen:
                seen[key] = len(order)
                order.append((p, c, f))
            at.append(seen[key])
        self.v, self.q = order, [(at[a], at[b], at[c], at[d], t) for a, b, c, d, t in self.q]
        v = b"".join(struct.pack("<4h4B4B", *(int(round(c)) for c in p), 0, *(int(min(max(x, 0), 255)) for x in c), 0, *(int(min(max(x, 0), 255)) for x in f), 0) for p, c, f in self.v)
        q = b"".join(struct.pack("<4H2BH", *f, 0, 0) for f in self.q)
        return v, q


# ----------------------------------------------------------------- terrain

ROWS, STEP = 66, 3.0
D = [-52, -40, -31, -24, -18, -13.5, -10, -7.6, -5.2, -3.0, -1.2, 0, 0.7, 1.1, 2.0, 2.6]
COLS = len(D)


def edge(z):
    return 6 + 3.2 * np.sin(z * 0.045) + 1.4 * np.sin(z * 0.13 + 1)


def ground(z):
    return 1.6 * np.sin(z * 0.05 + 0.6) + 0.8 * np.sin(z * 0.021) + z * 0.012


def height(d, z):
    b = ground(z)
    bump = 0.22 * np.sin(d * 0.9 + z * 0.7) + 0.16 * np.sin(z * 0.43 - d * 1.7)
    if d > 0:
        return b - {0.7: 4, 1.1: 8, 2.0: 12, 2.6: 17}[d]
    h = b + bump * min(1, abs(d + 5.2) / 3)
    if d < -9:
        m = -9 - d
        h += 0.42 * m ** 1.22 * (1 + 0.32 * np.sin(z * 0.07 + d * 0.05) + 0.18 * np.sin(z * 0.19))
    return h


SEA_Y = -12.5
P = np.zeros((ROWS, COLS, 3))
for i in range(ROWS):
    z = i * STEP
    for j, d in enumerate(D):
        wob = 0.5 * np.sin(i * 2.1 + j) if d > 0 else 0
        P[i, j] = (edge(z) + d + wob, -height(d, z), z)
du = np.gradient(P, axis=1)
dv = np.gradient(P, axis=0)
nrm = np.cross(du, dv)
nrm /= np.linalg.norm(nrm, axis=2, keepdims=True)
nrm *= -np.sign(nrm[..., 1:2])
cells = bytearray()
lean = np.arange(COLS)
for i in range(ROWS - 1):
    for j in range(COLS - 1):
        d = D[j]
        cells.append(2 if d >= 0 or (d <= -31 and (i * 7 + j * 3) % 5) or (d <= -18 and (i * 5 + j) % 7 == 0) else 1 if -7.6 <= d <= -5.2 else 0)
tv = bytearray()
col = light(nrm)
for i in range(ROWS):
    for j in range(COLS):
        c = col[i, j] * (0.9 + 0.2 * np.sin(i * 1.7 + j * 2.9)) * (1.12 if D[j] < 0 else 0.95)
        tex = 2 if D[j] > 0 or D[j] <= -31 else 1 if -7.6 <= D[j] <= -3 else 0
        f = c * average[tex] / 128
        p = P[i, j] * M
        tv += struct.pack("<4h4B4B", *(int(round(x)) for x in p), 0, *(int(min(255, x)) for x in c), 0, *(int(min(255, x)) for x in f), 0)
put("GROUND", tv)
put("CELLS", cells)
head += ["#define ROWS %d" % ROWS, "#define COLS %d" % COLS, "#define STEP %d" % (STEP * M), "#define SEA_Y %d" % (-SEA_Y * M)]


def spot(d, z):
    """A point on the ground, d metres from the edge."""
    x = edge(z) + d
    i = min(int(z / STEP), ROWS - 2)
    f = z / STEP - i
    y = sum(w * np.interp(x, P[k, :, 0], P[k, :, 1]) for k, w in ((i, 1 - f), (i + 1, f)))
    return np.array((x, y, z)) * M


# ------------------------------------------------------------------- props
# Each its own piece with a middle and a radius, so it can be left undrawn.

pieces, blocks = [], []


def piece(mesh):
    pieces.append(mesh)


def pillar(d, z, h, broken=False):
    at, m = spot(d, z), Mesh()
    m.box((-0.62 * M, -0.35 * M, -0.62 * M), (0.62 * M, 0.5 * M, 0.62 * M), 3, at=at)
    rings = [(-0.3 * M, 0.44 * M), (-h * 0.5 * M, 0.41 * M), (-h * M, 0.38 * M)]
    m.tube(at, rings, 6, 3, cap=broken)
    if not broken:
        m.box((-0.6 * M, -(h + 0.35) * M, -0.6 * M), (0.6 * M, -h * M, 0.6 * M), 3, at=at)
    piece(m)
    blocks.append((at[0], at[2], 0.62 * M))
    return at


def arch(d, z, w, h):
    a, b = pillar(d - w / 2, z, h, True), pillar(d + w / 2, z, h, True)
    m, mid = Mesh(), (a + b) / 2
    top, n, r = min(a[1], b[1]) - h * M, 6, w * M / 2
    for k in range(n):
        p = []
        for t in (k, k + 1):
            ang = np.pi * t / n
            for rr in (r + 0.42 * M, r - 0.42 * M):
                p.append(np.array((mid[0] - np.cos(ang) * rr, top - np.sin(ang) * rr * 0.8, z * M)))
        o0, i0, o1, i1 = p
        f, bk = np.array((0, 0, -0.42 * M)), np.array((0, 0, 0.42 * M))
        m.quad([o0 + f, o1 + f, i0 + f, i1 + f], 3)
        m.quad([o1 + bk, o0 + bk, i1 + bk, i0 + bk], 3)
        m.quad([o0 + bk, o1 + bk, o0 + f, o1 + f], 3)
        m.quad([i0 + f, i1 + f, i0 + bk, i1 + bk], 3)
    piece(m)


def boulder(d, z, r, sink=0.3, at=None):
    m = Mesh()
    at = spot(d, z) if at is None else at
    rings = [(0.2, 1.0), (-0.5, 0.95), (-0.95, 0.5)]
    m.tube(at + np.array((0, sink * r * M, 0)), [(y * r * M * rng.uniform(0.85, 1.1), k * r * M * rng.uniform(0.85, 1.1)) for y, k in rings], 6, 2)
    piece(m)
    if r > 0.5:
        blocks.append((at[0], at[2], r * M))


def tufts(d, z):
    m = Mesh()
    for _ in range(3):
        at = spot(d + rng.uniform(-1.2, 1.2), z + rng.uniform(-1.2, 1.2)) + np.array((0, 8, 0))
        a, w, h = rng.uniform(0, np.pi), 0.55 * M, 0.95 * M * rng.uniform(0.7, 1.2)
        for t in (a, a + np.pi / 2):
            s = np.array((np.cos(t) * w, 0, np.sin(t) * w))
            up = np.array((0, -h, 0))
            m.quad([at - s + up, at + s + up, at - s, at + s], 5, normal=[(0, -1, 0)] * 4)
            m.q[-1] = m.q[-1][:4] + (5 | 0x80,)
    piece(m)


for k in range(7):
    z = 12 + k * 7.5
    pillar(-9.6, z, 4.2 if k % 3 != 1 else 2.2, k % 3 == 1)
    if k % 2 == 0:
        pillar(-1.9, z + 2, 4.2 if k % 4 == 0 else 1.6, k % 4 != 0)
arch(-6.2, 66, 4.6, 3.6)
arch(-6.2, 72, 4.6, 3.6)
arch(-6.2, 118, 5.2, 4.2)
for z in (92, 100, 109, 128, 137):
    pillar(-9.8 if z % 2 else -2.0, z, 3.0 + z % 5 * 0.4, z % 3 == 0)
for z in np.arange(6, 180, 6.5):
    boulder(-11.5 - rng.uniform(0, 6), z + rng.uniform(-2, 2), rng.uniform(0.6, 1.5))
for z in np.arange(4, 170, 4.5):
    tufts(-9 - rng.uniform(0, 5), z)
    if rng.random() < 0.75:
        tufts(-1.8 - rng.uniform(0, 1.5), z + 2)
for z in np.arange(10, 190, 13.0):  # rocks in the sea
    x = edge(z) + rng.uniform(8, 26)
    boulder(0, z, rng.uniform(1.5, 3.2), 0.2, np.array((x, -SEA_Y, z + rng.uniform(-3, 3))) * M)

# The lighthouse, on the last rise.
LZ = 184.0
lh, m = spot(-6.4, LZ), Mesh()
m.box((-3.0 * M, -0.7 * M, -3.0 * M), (3.0 * M, 1.6 * M, 3.0 * M), 3, at=lh)
bands = [(-0.6, 1.9), (-3.6, 1.7), (-6.6, 1.5), (-9.6, 1.32), (-12.6, 1.15)]
m.tube(lh, [(y * M, r * M) for y, r in bands], 8, 3, [(255, 250, 240), (250, 120, 90)] * 2, False)
m.tube(lh, [(-12.6 * M, 1.7 * M), (-13.0 * M, 1.7 * M)], 8, 3, [(190, 180, 170)])
piece(m)
m = Mesh()
m.tube(lh, [(-15.0 * M, 1.25 * M), (-16.4 * M, 0.12 * M)], 8, 3, [(230, 110, 80)], False)
for s in range(4):
    a = np.pi / 4 + s * np.pi / 2
    m.box((-8, -15.0 * M, -8), (8, -13.0 * M, 8), 255, (90, 84, 84), at=lh + np.array((np.sin(a) * M, 0, np.cos(a) * M)))
piece(m)
blocks.append((lh[0], lh[2], 2.9 * M))
head += ["#define LAMP_X %d" % lh[0], "#define LAMP_Y %d" % (lh[1] - 14 * M), "#define LAMP_Z %d" % lh[2]]

av, aq, table = bytearray(), bytearray(), bytearray()
for m in pieces:
    v, q = m.pack()
    pts = np.array([p for p, _, _ in m.v])
    lo, hi = pts.min(0), pts.max(0)
    mid = (lo + hi) / 2
    table += struct.pack("<4h4H", *(int(c) for c in mid), int(np.linalg.norm(pts - mid, axis=1).max()), len(av) // 16, len(m.v), len(aq) // 12, len(m.q))
    av += v
    aq += q
put("PROP_VERTS", av)
put("PROP_QUADS", aq)
put("PROPS", table, len(pieces))
put("BLOCKS", b"".join(struct.pack("<4h", int(x), int(z), int(r), 0) for x, z, r in blocks), len(blocks))

# Shards: on the way, on broken pillars, out over the edge.
shards = [spot(-6, 14), spot(-1.6, 30), spot(-7.9, 21) - (0, 1.4 * M, 0), spot(-6.2, 69) - (0, 1.2 * M, 0), spot(-3, 84),
          spot(-12.5, 96), spot(-0.8, 109) - (0, 0.8 * M, 0), spot(-6.2, 118) - (0, 1.6 * M, 0), spot(-9, 143), spot(-2, 160)]
put("SHARDS", b"".join(struct.pack("<4h", *(int(c) for c in s - np.array((0, 0.9 * M, 0))), 0) for s in shards), len(shards))

# --------------------------------------------------- the traveller and more

TUNIC, TROUSERS, BOOT, NAVY, SKIN = (198, 170, 128), (150, 138, 122), (118, 76, 50), (62, 84, 142), (226, 174, 136)


def model(name, build):
    m = Mesh()
    build(m)
    for i, (p, c, d) in enumerate(m.v):  # seen from the shaded side most of the time
        m.v[i] = (p, np.clip(np.asarray(c, float) * 1.7, 0, 255), np.clip(np.asarray(d, float) * 1.7, 0, 255))
    v, q = m.pack()
    put("V_" + name, v, len(v) // 16)
    put("Q_" + name, q, len(m.q))


model("TORSO", lambda m: (m.box((-24, -72, -15), (24, 0, 15), 255, TUNIC, 1.08), m.box((-25, -8, -16), (25, 0, 16), 255, BOOT)))
model("HEAD", lambda m: (m.tube((0, 0, 0), [(4, 14), (-10, 19), (-26, 18), (-40, 6)], 6, 255, [NAVY] * 3), m.box((-10, -26, 10), (10, -8, 19), 255, SKIN)))
model("THIGH", lambda m: m.box((-10, 0, -11), (10, 52, 11), 255, TROUSERS, 1.15))
model("SHIN", lambda m: (m.box((-9, 0, -9), (9, 30, 9), 255, TROUSERS), m.box((-10, 26, -10), (10, 52, 18), 255, BOOT, 0.8)))
model("ARM", lambda m: (m.box((-8, 0, -8), (8, 40, 8), 255, TUNIC), m.box((-7, 40, -7), (7, 68, 7), 255, (150, 104, 70))))


def crystal(m):
    for s in range(4):
        a, b = s * np.pi / 2, (s + 1) * np.pi / 2
        p, q = np.array((np.sin(a) * 26, 0, np.cos(a) * 26)), np.array((np.sin(b) * 26, 0, np.cos(b) * 26))
        t, u = np.array((0, -52, 0)), np.array((0, 46, 0))
        c = (255, 214, 120) if s % 2 else (255, 244, 190)
        for f in ([t, t, q, p], [q, p, u, u]):
            m.quad(f, 255, c)
            for k in range(1, 5):
                pt, _, _ = m.v[-k]
                m.v[-k] = (pt, np.array(c), np.array(c) * (0.8 if s % 2 else 1))


model("SHARD", crystal)

put("SIN", (np.sin(np.arange(1024) * np.pi / 512) * 4096).round().astype("<i2").tobytes())

# ------------------------------------------------------------------- sound

FILTERS = [(0, 0), (60, 0), (115, -52), (98, -55), (122, -60)]


def adpcm(pcm, filters, hist=(0, 0)):
    """28-sample units of 4-bit ADPCM: (filter, shift, 28 nibbles)."""
    pcm = np.asarray(pcm, float)
    pcm = np.concatenate([pcm, np.zeros(-len(pcm) % 28)])
    before = np.concatenate([[0, 0], pcm])
    err = np.array([np.abs(pcm - (before[1:-1] * a + before[:-2] * b) / 64).reshape(-1, 28).max(1) for a, b in FILTERS[:filters]])
    pick, peak = err.argmin(0), err.min(0)
    out = []
    s1, s2 = hist
    src = pcm.tolist()
    for u in range(len(pick)):
        a, b = FILTERS[pick[u]]
        shift = 12
        while shift > 0 and peak[u] * 1.08 > (7 << (12 - shift)):
            shift -= 1
        step, nib = 1 << (12 - shift), []
        for s in src[u * 28:u * 28 + 28]:
            pred = (s1 * a + s2 * b) / 64
            n = max(-8, min(7, int(round((s - pred) / step))))
            v = max(-32768, min(32767, int(pred + n * step)))
            nib.append(n & 15)
            s1, s2 = v, s1
        out.append((int(pick[u]), shift, nib))
    return out


def sample(name, pcm, loop=None):
    data = bytearray()
    units = adpcm(pcm, 5)
    for k, (f, sh, n) in enumerate(units):
        flag = 1 if k == len(units) - 1 else 0
        if loop is not None:
            flag = 3 if flag else (4 if k == loop else 0) | 2
        data += bytes((f << 4 | sh, flag)) + bytes(n[i] | n[i + 1] << 4 for i in range(0, 28, 2))
    put("S_" + name, data, len(data))


t = np.arange(22050) / 22050
bell = sum(a * np.sin(2 * np.pi * 880 * k * t) * np.exp(-t * d) for a, k, d in ((1, 1, 5), (0.5, 2.0, 8), (0.35, 2.76, 11), (0.2, 5.4, 19)))
sample("BELL", bell * 11000)
sample("STEP", np.convolve(rng.normal(size=2600), np.ones(7) / 7, "same") * np.exp(-np.arange(2600) / 420) * 15000)
w = np.fft.irfft(np.fft.rfft(rng.normal(size=16128)) * (np.arange(8065) > 60) / (1 + (np.arange(8065) / 420) ** 2))
sample("WIND", w / np.abs(w).max() * 15000, 0)

# The music: a harp over held chords, 48 s, its tail folded onto its start.
RATE, BEAT = 37800, 0.75
SCALE = [0, 2, 4, 7, 9]


def tone(f, length, kind):
    t = np.arange(int(length * RATE)) / RATE
    if kind == "harp":
        return sum(np.sin(2 * np.pi * f * k * t) * np.exp(-t * (2.2 + k * 1.1)) / k ** 1.5 for k in range(1, 7)) * np.minimum(1, t * 400)
    env = np.minimum(1, t / 1.6) * np.minimum(1, (length - t) / 1.8)
    return sum(np.sin(2 * np.pi * f * (1 + dt) * k * t + dt * 900) / k ** 2.2 for k in (1, 2, 3) for dt in (-0.0021, 0.0019)) * env * 0.5


def song(seed, lift):
    r = np.random.default_rng(seed)
    n = int(64 * BEAT * RATE)
    out = np.zeros((n, 2))

    def add(at, wave, gain, pan):
        idx = (int(at * RATE) + np.arange(len(wave))) % n
        out[idx, 0] += wave * gain * (1 - pan)
        out[idx, 1] += wave * gain * (1 + pan)

    freq = lambda m: 440 * 2 ** ((m - 69) / 12)
    roots = [50, 47, 43, 45, 50, 54 - 12, 43, 45]
    chords = [(0, 7, 12, 16), (0, 7, 12, 15), (0, 7, 14, 16), (0, 7, 12, 17), (0, 7, 14, 16), (0, 7, 12, 15), (0, 7, 11, 16), (0, 5, 7, 14)]
    for bar in range(8):
        at = bar * 8 * BEAT
        for k, c in enumerate(chords[bar]):
            add(at, tone(freq(roots[bar] + c), 8 * BEAT + 1.8, "pad"), 0.10, (-0.5, 0.5, -0.2, 0.3)[k])
        line = [roots[bar] + 12 + chords[bar][k % 4] + 12 * (k // 4) for k in (0, 1, 2, 3, 4, 3, 2, 1)]
        for k in range(16):
            if r.random() < (0.72 + lift * 0.2):
                add(at + k * BEAT / 2 + r.normal() * 0.008, tone(freq(line[k % 8] + (12 if lift and k % 4 == 2 else 0)), 2.6, "harp"), 0.13 * (1 if k % 4 == 0 else 0.7), 0.5 * np.sin(k))
        step = r.integers(5, 9)
        for k in range(0, 8, 1 if lift else 2):
            step = int(np.clip(step + r.integers(-2, 3), 4, 11))
            if r.random() < 0.7:
                add(at + k * BEAT, tone(freq(62 + 12 * (step // 5) - 12 + SCALE[step % 5]), 3.4, "harp"), 0.2, 0.1)
    ir = r.normal(size=(int(1.9 * RATE), 2)) * np.exp(-np.arange(int(1.9 * RATE)) / RATE * 3.2)[:, None]
    ir = np.fft.rfft(ir, n, axis=0)
    ir /= 1 + (np.arange(len(ir))[:, None] / (3800 / (RATE / n))) ** 2
    wet = np.fft.irfft(np.fft.rfft(out, axis=0) * ir, n, axis=0)
    out += wet * 0.02
    return out / np.abs(out).max() * 23000


def xa(pcm, channel):
    """4-bit stereo 37800 Hz sectors, 2016 frames each."""
    pcm = np.concatenate([pcm, np.zeros((-len(pcm) % 2016, 2))])
    left, right = adpcm(pcm[:, 0], 4), adpcm(pcm[:, 1], 4)
    out = []
    for s in range(len(pcm) // 2016):
        sub = bytes((1, channel, 0x64, 1)) * 2
        body = bytearray(sub)
        for g in range(18):
            k = (s * 18 + g) * 4
            u = [x for i in range(4) for x in (left[k + i], right[k + i])]
            p = [f << 4 | sh for f, sh, _ in u]
            body += bytes(p[:4] * 2 + p[4:] * 2)
            for i in range(28):
                body += bytes(u[j][2][i] | u[j + 1][2][i] << 4 for j in range(0, 8, 2))
        out.append(bytes(body).ljust(2336, b"\0"))
    return out


out = sys.argv[1]
first, second = xa(song(3, 0), 0), xa(song(5, 1), 1)
gap = bytes((1, 9, 0x64, 1)) * 2 + bytes(2328)
with open(out + "/MUSIC.XA", "wb") as f:
    for a, b in zip(first, second):
        f.write(a + b + gap + gap)
head.append("#define MUSIC_SECTORS %d" % (len(first) * 4))
with open(out + "/ASSETS.BIN", "wb") as f:
    f.write(blob)
with open(out + "/assets.h", "w") as f:
    f.write("\n".join(head) + "\n")
print("%d bytes of assets, %d pieces, %d prop quads, %d music sectors" % (len(blob), len(pieces), len(aq) // 12, len(first) * 4))
