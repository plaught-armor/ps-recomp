#!/usr/bin/env python3
# sum151.py RUNDIR F0 F1: one line per frame F0..F1 from RUNDIR/a151w.txt: span, slot busy cores,
# main on-CPU (cycles) ms, main off-CPU ms with preempt gaps, main faults; GS thread the same.
import re, sys
d, f0, f1 = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
game = int(open(d + "/poll.log").readline().split()[1])
cur, rows = None, {}
rx = re.compile(r"  tid (\d+) \S+\s+cyc ([\d.]+) ms  off ([\d.]+) ms \((\d+) gaps, (\d+) preempt\)  faults (\d+) major (\d+)")
for l in open(d + "/a151w.txt"):
    m = re.match(r"f (\d+)(~?) span ([\d.]+) ms  slot busy ([-\d.]+)", l)
    if m:
        cur = int(m.group(1))
        rows[cur] = [m.group(2), float(m.group(3)), float(m.group(4)), None, None]
        continue
    m = rx.match(l)
    if m and cur is not None:
        v = (float(m.group(2)), float(m.group(3)), int(m.group(5)), int(m.group(6)), int(m.group(7)))
        if int(m.group(1)) == game:
            rows[cur][3] = v
        elif rows[cur][4] is None or v[0] > rows[cur][4][0]:
            rows[cur][4] = v
print("frame span slot | main cyc off preempt flt maj | gs cyc off")
for f in range(f0, f1 + 1):
    if f not in rows:
        continue
    r = rows[f]
    m = r[3] or (0, 0, 0, 0, 0)
    g = r[4] or (0, 0, 0, 0, 0)
    print("%d%s %.1f %.1f | %.1f %.1f %d %d %d | %.1f %.1f" % (f, r[0], r[1], r[2], m[0], m[1], m[2], m[3], m[4], g[0], g[1]))
