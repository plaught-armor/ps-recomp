"""The archive of the stress scenes: the cape's world, and a finely cut knot.

    python3 assets/stress.py <out.pak>
"""

import sys

import cape
from kit import *


def knot(n=96, m=12, p=2, q=3):
    c = lambda t: np.array((math.cos(p * t) * (2 + math.cos(q * t)), math.sin(p * t) * (2 + math.cos(q * t)), -math.sin(q * t))) * 0.5
    rows = []
    for i in range(n + 1):
        t = 2 * math.pi * i / n
        o, d = c(t), c(t + 0.01) - c(t - 0.01)
        d /= np.linalg.norm(d)
        s = np.cross(d, (0.3, 0.1, 1))
        s /= np.linalg.norm(s)
        u = np.cross(s, d)
        rows.append([o + 0.24 * (s * math.cos(-2 * math.pi * j / m) + u * math.sin(-2 * math.pi * j / m)) for j in range(m + 1)])
    return lit_strip_grid(rows, lambda r, k: (k / m, (r % 16) / 4 if r % 16 or not r else 4), True)


if __name__ == "__main__":
    cape.build(sys.argv[1], {"knot.msh": pack_mesh(knot(), LIT)})
