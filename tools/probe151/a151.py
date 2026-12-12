#!/usr/bin/env python3
# a151.py RUNDIR [F0 F1]: card 151 off-CPU report for one r151.sh run.
# Frames: every over-16.7 frame n.log printed (stats: f N work W ... pace P, frame = [end-(W+P), end]),
# plus, given F0 F1, the frames F0..F1 placed by the 60 Hz grid from the nearest printed frame
# (marked ~). For each frame and each game thread: on-CPU ms (switch events), off-CPU ms, the
# biggest off-CPU gaps with the poller's state/wchan/syscall and the user callchain of the last
# sample before the gap, minor/major faults; and the slot's busy cores over the frame.
import bisect, collections, re, subprocess, sys

d = sys.argv[1]
win = (int(sys.argv[2]), int(sys.argv[3])) if len(sys.argv) > 3 else None
NS = 1_000_000

# perf.map for blob symbols
mp = []
for l in open(d + "/perf.map"):
    a, n, name = l.rstrip("\n").split(" ", 2)
    mp.append((int(a, 16), int(n, 16), name))
mp.sort()
mstart = [m[0] for m in mp]


def blob(ip):
    i = bisect.bisect_right(mstart, ip) - 1
    if i >= 0 and ip < mp[i][0] + mp[i][1]:
        return mp[i][2]
    return None


game = int(open(d + "/poll.log").readline().split()[1])
names, T, F, C = {}, collections.defaultdict(list), collections.defaultdict(list), []
for l in open(d + "/poll.log", errors="replace"):
    if l.startswith("N "):
        w = l.split()
        names[int(w[2])] = w[3]
    elif l.startswith("T "):
        w = l.split(" ", 4)
        T[int(w[2])].append((int(w[1]), w[4].strip()))
    elif l.startswith("C "):
        w = l.split()
        C.append((int(w[1]), w[2], [int(x) for x in w[3:]]))

frames = {}
for l in open(d + "/n.log", "rb"):
    l = l.decode("utf-8", "replace")
    m = re.search(r"stats: f (\d+)\s+work ([\d.]+).*pace ([\d.]+)", l)
    if m:
        te = int(l.split()[0])
        frames[int(m.group(1))] = (te - int((float(m.group(2)) + float(m.group(3))) * NS), te, "")
if win:
    known = sorted(frames)
    for f in range(win[0], win[1] + 1):
        if f in frames:
            continue
        k = min(known, key=lambda x: abs(x - f))
        a, e, _ = frames[k]
        if f < k:
            e = a - (k - f - 1) * 16_666_667
            frames[f] = (e - 16_666_667, e, "~")
        else:
            a = e + (f - k - 1) * 16_666_667
            frames[f] = (a, a + 16_666_667, "~")

out = subprocess.run(["perf", "script", "-i", d + "/perf.data", "--ns", "--show-switch-events",
                      "-F", "tid,time,event,ip,sym"], capture_output=True, text=True).stdout
hdr = re.compile(r"^\s*(\d+)\s+(\d+)\.(\d+):\s*(.*)$")
sw = collections.defaultdict(list)     # tid -> [(t, 'OUT'|'OUTp'|'IN')]
smp = collections.defaultdict(list)    # tid -> [(t, kind, chain)]
cur = None
for l in out.splitlines():
    m = hdr.match(l)
    if m:
        tid, t = int(m.group(1)), int(m.group(2)) * 1_000_000_000 + int(m.group(3).ljust(9, "0")[:9])
        ev = m.group(4)
        cur = None
        if "SWITCH" in ev:
            sw[tid].append((t, "IN" if " IN" in ev else ("OUTp" if "preempt" in ev else "OUT")))
        else:
            k = "cyc" if "cycles" in ev else ("maj" if "major" in ev else "flt")
            cur = (t, k, [])
            smp[tid].append(cur)
    elif cur is not None and l.strip():
        w = l.split(None, 1)
        ip = int(w[0], 16)
        s = w[1] if len(w) > 1 else ""
        if "[unknown]" in s:
            b = blob(ip)
            s = b if b else s
        s = re.sub(r"\+0x[0-9a-f]+", "", s)
        if len(cur[2]) < 8:
            cur[2].append(s.strip())

gaps = {}
for tid, ev in sw.items():
    g, o = [], None
    for t, k in ev:
        if k.startswith("OUT"):
            o = (t, k)
        elif o:
            g.append((o[0], t, o[1] == "OUTp"))
            o = None
    gaps[tid] = g
stimes = {tid: [s[0] for s in v] for tid, v in smp.items()}


def state_at(tid, t0, t1):
    v = T.get(tid, [])
    ts = [x[0] for x in v]
    i = bisect.bisect_right(ts, t1) - 1
    seen = []
    while i >= 0 and v[i][0] >= t0 - NS // 2:
        if not v[i][1].startswith("R "):
            seen.append(v[i][1])
        i -= 1
    return seen[::-1][:3]


def last_chain(tid, t):
    ts = stimes.get(tid, [])
    i = bisect.bisect_right(ts, t) - 1
    if i < 0:
        return None
    s = smp[tid][i]
    return "%s %.2fms before: %s" % (s[1], (t - s[0]) / NS, " < ".join(s[2][:6]))


def slot(a, e):
    def snap(t):
        r = {}
        for ct, cpu, v in C:
            if ct > t:
                break
            r[cpu] = v
        return r
    s0, s1 = snap(a), snap(e)
    busy = tot = 0
    for cpu in s1:
        if cpu in s0:
            d0 = [y - x for x, y in zip(s0[cpu], s1[cpu])]
            idle = d0[3] + d0[4]
            busy += sum(d0) - idle
            tot += sum(d0)
    return busy / tot * 8 if tot else -1


tids = sorted(set(sw) | set(smp))
for f in sorted(frames):
    if win and not (win[0] <= f <= win[1]) and not frames[f][2] == "":
        continue
    a, e, mark = frames[f]
    span = (e - a) / NS
    print("f %d%s span %.2f ms  slot busy %.2f cores (game+poller+other)" % (f, mark, span, slot(a, e)))
    for tid in tids:
        on = 0.0
        g_in = []
        for o, i, pre in gaps.get(tid, []):
            lo, hi = max(o, a), min(i, e)
            if hi > lo:
                g_in.append((hi - lo, o, i, pre))
        off = sum(x[0] for x in g_in) / NS
        fl = sum(1 for s in smp.get(tid, []) if a <= s[0] <= e and s[1] == "flt")
        mj = sum(1 for s in smp.get(tid, []) if a <= s[0] <= e and s[1] == "maj")
        cy = sum(1 for s in smp.get(tid, []) if a <= s[0] <= e and s[1] == "cyc")
        if cy == 0 and fl == 0:
            continue
        nvol = sum(1 for x in g_in if not x[3])
        print("  tid %d %-14s cyc %.2f ms  off %.2f ms (%d gaps, %d preempt)  faults %d major %d  krn %.2f" % (
            tid, names.get(tid, "?"), cy / 1.999, off, len(g_in), len(g_in) - nvol, fl, mj, span - off - cy / 1.999))
        if fl > 200:
            fs = collections.Counter(" < ".join(s[2][:3]) for s in smp[tid] if a <= s[0] <= e and s[1] == "flt")
            for k, v in fs.most_common(4):
                print("     faults %d at %s" % (v, k[:160]))
        if tid in (game,) or off > 2:
            for dur, o, i, pre in sorted(g_in, reverse=True)[:3]:
                if dur < 0.3 * NS:
                    break
                print("     gap %.2f ms at +%.2f %s  state %s" % (dur / NS, (o - a) / NS, "preempt" if pre else "block",
                                                              state_at(tid, o, i)))
                print("        %s" % last_chain(tid, o))
