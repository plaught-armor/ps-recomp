#!/usr/bin/env python3
# c151.py RUNDIR F...: main-thread user cycles samples (1999 Hz, ~0.5 ms each) and faults in each
# printed over frame F, split by the first midload function found in the callchain.
import collections, re, subprocess, sys

d = sys.argv[1]
want = [int(x) for x in sys.argv[2:]]
NS = 1_000_000
game = int(open(d + "/poll.log").readline().split()[1])
frames = {}
for l in open(d + "/n.log", "rb"):
    l = l.decode("utf-8", "replace")
    m = re.search(r"stats: f (\d+)\s+work ([\d.]+).*pace ([\d.]+)", l)
    if m:
        te = int(l.split()[0])
        frames[int(m.group(1))] = (te - int((float(m.group(2)) + float(m.group(3))) * NS), te)
TAGS = ["midlearn_host_start", "process_start", "process_wait", "learn_compact", "learn_read",
        "read_entire_file", "midlearn_start", "midlearn_take", "midload"]
out = subprocess.run(["perf", "script", "-i", d + "/perf.data", "--ns", "--tid", str(game),
                      "-F", "tid,time,event,ip,sym"], capture_output=True, text=True).stdout
hdr = re.compile(r"^\s*(\d+)\s+(\d+)\.(\d+):\s*(.*)$")
smp, cur = [], None
for l in out.splitlines():
    m = hdr.match(l)
    if m:
        t = int(m.group(2)) * 1_000_000_000 + int(m.group(3).ljust(9, "0")[:9])
        ev = m.group(4)
        k = "cyc" if "cycles" in ev else ("maj" if "major" in ev else "flt")
        cur = [t, k, []]
        smp.append(cur)
    elif cur is not None and l.strip():
        w = l.split(None, 1)
        cur[2].append(re.sub(r"\+0x[0-9a-f]+", "", w[1] if len(w) > 1 else "").strip())
for f in want:
    if f not in frames:
        print(f"f{f}: not printed")
        continue
    a, e = frames[f]
    c = collections.Counter()
    for t, k, ch in smp:
        if not a <= t <= e:
            continue
        tag = "game:" + (ch[0][:30] if ch else "?") + ("<" + ch[1][:24] if len(ch) > 1 else "")
        for s in ch:
            hit = next((x for x in TAGS if x in s), None)
            if hit:
                tag = hit
                break
        c[(k, tag)] += 1
    cyc = sum(v for (k, _), v in c.items() if k == "cyc")
    print(f"f{f}: span {(e - a) / NS:.2f} ms, cyc samples {cyc} (~{cyc / 1.999:.2f} ms)")
    for (k, tag), v in sorted(c.items(), key=lambda x: (x[0][0], -x[1])):
        ms = f" ~{v / 1.999:.2f} ms" if k == "cyc" else ""
        print(f"   {k:3} {tag:20} {v}{ms}")
