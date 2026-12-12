#!/usr/bin/env python3
# l151.py OUTDIR GUARD -- CMD...: card 151 off-CPU probe. Runs CMD (perf record ... -- play ...) as
# our child, so the game is our grandchild and yama ptrace_scope=1 lets us read its
# /proc/<pid>/task/<tid>/syscall. Writes:
#   n.log    CMD's stdout+stderr, each line prefixed by CLOCK_MONOTONIC ns (perf -k mono).
#   poll.log one line per thread state change: ns T tid comm state minflt majflt wchan | syscall | fd-note
#            and every ~16 ms "F ns tid minflt majflt" per thread, and every ~20 ms
#            "C ns cpuN user nice sys idle iowait irq softirq steal" for the slot cpus.
import os, subprocess, sys, threading, time

o, guard = sys.argv[1], sys.argv[2]
cmd = sys.argv[sys.argv.index("--") + 1:]
SLOT = {"cpu%d" % c for c in (4, 5, 6, 7, 12, 13, 14, 15)}
mono = lambda: time.clock_gettime_ns(time.CLOCK_MONOTONIC)

p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def pump():
    with open(o + "/n.log", "wb") as f:
        for line in p.stdout:
            f.write(b"%d " % mono() + line)
            f.flush()


th = threading.Thread(target=pump, daemon=True)
th.start()


def rd(path):
    try:
        with open(path, "rb") as f:
            return f.read().decode("utf-8", "replace").strip()
    except OSError:
        return None


game = None
for _ in range(300):
    kids = rd("/proc/%d/task/%d/children" % (p.pid, p.pid))
    if kids:
        game = int(kids.split()[0])
        break
    if p.poll() is not None:
        break
    time.sleep(0.1)
if game is None:
    print("no game pid")
    p.wait()
    sys.exit(2)
tp = subprocess.Popen(["top", "-b", "-d", "0.5", "-w", "220", "-o", "%CPU"], stdout=subprocess.PIPE)


def tpump():
    with open(o + "/top.log", "wb") as f:
        n = 0
        for line in tp.stdout:
            if line.startswith(b"top -"):
                n = 0
            n += 1
            if n <= 22:
                f.write(b"%d " % mono() + line)


th2 = threading.Thread(target=tpump, daemon=True)
th2.start()
g = subprocess.Popen(["python3", "-I", guard, str(game), o + "/guard.log", "60", "85", "15", "900"])

last, tids, comm = {}, [], {}
t_tids = t_f = t_c = 0
out = open(o + "/poll.log", "w", buffering=1 << 20)
out.write("game %d\n" % game)
base = "/proc/%d/task/" % game
while p.poll() is None:
    now = mono()
    if now - t_tids > 1_000_000_000:
        try:
            tids = [int(t) for t in os.listdir(base)]
        except OSError:
            break
        for t in tids:
            if t not in comm:
                comm[t] = (rd(base + "%d/comm" % t) or "?").replace(" ", "_")
                out.write("N %d %d %s\n" % (now, t, comm[t]))
        t_tids = now
    fl = now - t_f > 16_000_000
    for t in tids:
        st = rd(base + "%d/stat" % t)
        if not st:
            continue
        f = st[st.rindex(")") + 2:].split()
        state, minf, majf = f[0], f[7], f[9]
        if state == "R":
            key = ("R",)
            sc = wc = note = ""
        else:
            wc = rd(base + "%d/wchan" % t) or "?"
            sc = rd(base + "%d/syscall" % t) or "?"
            note = ""
            a = sc.split()
            if len(a) > 2 and a[0] in ("0", "17", "1", "18", "3", "19", "295"):
                fd = int(a[1], 16)
                note = (os.readlink("/proc/%d/fd/%d" % (game, fd)) if os.path.exists("/proc/%d/fd/%d" % (game, fd)) else "?")
                pos = rd("/proc/%d/fdinfo/%d" % (game, fd))
                if pos:
                    note += " " + pos.split("\n")[0]
            key = (state, wc, a[0] if a else "", a[-1] if a else "")
        if last.get(t) != key:
            last[t] = key
            out.write("T %d %d %s %s %s %s %s | %s | %s\n" % (now, t, comm.get(t, "?"), state, minf, majf, wc, sc, note))
        if fl:
            out.write("F %d %d %s %s\n" % (now, t, minf, majf))
    if fl:
        t_f = now
    if now - t_c > 20_000_000:
        s = rd("/proc/stat") or ""
        for l in s.split("\n"):
            w = l.split()
            if w and w[0] in SLOT:
                out.write("C %d %s\n" % (now, " ".join(w[:9])))
        t_c = now
    time.sleep(0.0002)
out.close()
tp.terminate()
th.join(5)
g.wait()
sys.exit(p.returncode)
