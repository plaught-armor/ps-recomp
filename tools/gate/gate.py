#!/usr/bin/env python3
"""Gate a branch against a base in one run: python3 -I tools/gate/gate.py BASE BRANCH [GAMES...]

Both git refs are checked out into fresh worktrees under tmp/gate/<id>/ and built (play,
-o:speed) in the build slot. Then:

Phase 1, correctness, runs in parallel. Every game of tools/gate/games.tsv (default: all of
them) runs once on each build, unpaced, each run with its own copy of the game's seed data dir and its
native and learned blobs deleted, so it converts afresh. A game passes when both runs exit 0
with the guard quiet, the branch writes every shot the base does with the same bytes, the
guest clock, EE RAM and IOP RAM hashes at the game's hash frame match (and exist), and the
branch logs no more fatal or unmapped
lines than the base. Blob bytes, learned bytes, peak RSS and convert time are reported, not
gated. Beside the runs, the branch tree runs tests/run.py --since BASE --no-wasm (the jobs the
diff can touch; wasm jobs need Node, which the gate does not use), odin check -target:wasi_wasm32
of ps2 and play when a changed file lies under ps2, gs, host, core, recomp or play, and a
headless Brave smoke of the web player (--web; on by default when those dirs or web/ change).

Phase 2, timing, runs only when phase 1 passed, one run at a time on the slot: every game
marked timing in games.tsv runs base, branch, base, branch (--repeats pairs) with PS_STATS=0
at the game's pace, and the per-thread CPU between its first and last shot is read from
/proc. Main is the emulation thread; rest is every other thread (the GS back thread and the
helpers), per frame of that window. Timing reports and never fails the gate.

The result goes to stdout and tmp/gate/<id>/result.md. Exit 0 only when every phase 1 gate
passes. Disc images, seed data dirs and the slot wait command come from tools/gate/local.tsv
(see local.example.tsv), which is never committed.
"""
import argparse
import glob
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

TOOL = os.path.dirname(os.path.abspath(__file__))
SLOT = "4-7,12-15"  # the CPUs ps-recomp builds and runs may use
RUN_TIMEOUT_S = 900
RESERVE_MIB = 4096  # memory left free when sizing phase 1
CHECK_DIRS = {"ps2", "gs", "host", "core", "recomp", "play"}  # a change here gets the wasm checks
WEB_FRAMES = 600
log_lock = threading.Lock()
log_file = None


def say(msg):
    line = f"{time.strftime('%H:%M:%S')} {msg}"
    with log_lock:
        print(line, flush=True)
        if log_file:
            log_file.write(line + "\n")
            log_file.flush()


def slot_cpus():
    n = 0
    for part in SLOT.split(","):
        a, _, b = part.partition("-")
        n += int(b or a) - int(a) + 1
    return n


def git(*args, cwd=None):
    r = subprocess.run(["git", *args], cwd=cwd or TOOL, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"gate: git {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout.strip()


def read_games():
    games = {}
    for line in open(os.path.join(TOOL, "games.tsv")):
        if line.startswith("#") or not line.strip():
            continue
        name, frames, shots, hash_frame, pace, gpu, timing, press = line.rstrip("\n").split("\t")
        games[name] = {
            "name": name, "frames": int(frames), "shots": [int(s) for s in shots.split(",")],
            "hash": int(hash_frame),
            "pace": int(pace), "gpu_cap": gpu, "timing": timing == "yes",
            "press": open(os.path.join(TOOL, "press", press)).read().strip(),
        }
    return games


def read_local(repo):
    for path in (os.path.join(TOOL, "local.tsv"), os.path.join(repo, "tools", "gate", "local.tsv")):
        if os.path.exists(path):
            out = {}
            for line in open(path):
                if line.startswith("#") or "\t" not in line:
                    continue
                k, v = line.rstrip("\n").split("\t", 1)
                out[k] = v
            return out
    sys.exit("gate: no tools/gate/local.tsv (copy local.example.tsv and fill it in)")


def slot_wait(local):
    cmd = local.get("slot_wait")
    if cmd:
        subprocess.run(["bash", cmd], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def mem_available_mib():
    for line in open("/proc/meminfo"):
        if line.startswith("MemAvailable:"):
            return int(line.split()[1]) >> 10
    return 0


# Builds

def build(tree, out_bin, logpath, sha, local):
    slot_wait(local)
    t = time.monotonic()
    argv = ["systemd-run", "--user", "--wait", "--collect", "--pipe", "--quiet", f"--working-directory={tree}",
            "-E", f"PATH={os.environ['PATH']}", "-E", f"HOME={os.environ['HOME']}",
            "-p", "MemoryMax=12G", "-p", "MemorySwapMax=0", "-p", f"AllowedCPUs={SLOT}",
            shutil.which("odin") or "odin", "build", "play", "-collection:ps=.", "-o:speed", "-thread-count:8",
            f"-define:COMMIT={sha[:7]}", f"-out:{out_bin}"]
    with open(logpath, "w") as f:
        rc = subprocess.run(argv, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
    ok = rc == 0 and os.path.exists(out_bin)
    say(f"build {os.path.basename(os.path.dirname(out_bin))} {sha[:7]}: rc {rc} in {time.monotonic() - t:.0f}s")
    return ok


# One game run

def child_pid(parent, binary):
    """The pid of binary once timeout's child has exec'd into it (taskset, systemd-run and nice exec in place)."""
    real = os.path.realpath(binary)
    for _ in range(300):
        try:
            kids = open(f"/proc/{parent}/task/{parent}/children").read().split()
        except OSError:
            return None
        for k in kids:
            try:
                if os.readlink(f"/proc/{k}/exe") == real:
                    return int(k)
            except OSError:
                pass
        time.sleep(0.1)
    return None


def thread_ticks(pid):
    """utime+stime per thread name, the main thread as 'main' and every other thread as 'rest'."""
    per = {"main": 0, "rest": 0}
    for t in os.listdir(f"/proc/{pid}/task"):
        try:
            s = open(f"/proc/{pid}/task/{t}/stat").read()
        except OSError:
            continue
        f = s[s.rindex(")") + 2:].split()
        per["main" if t == str(pid) else "rest"] += int(f[11]) + int(f[12])
    return per, time.monotonic()


def cpu_window(pid, run_dir, first, last, out):
    """Per-thread CPU between the first and the last shot file appearing (polled every 10 ms)."""
    samples = []
    for frame in (first, last):
        path = os.path.join(run_dir, f"shot_{frame}.ppm")
        while not os.path.exists(path):
            if not os.path.exists(f"/proc/{pid}"):
                return
            time.sleep(0.01)
        try:
            samples.append(thread_ticks(pid))
        except OSError:
            return
    (a, ta), (b, tb) = samples
    hz = os.sysconf("SC_CLK_TCK")
    out.update({"wall_ms": (tb - ta) * 1000, "main_ms": (b["main"] - a["main"]) * 1000 / hz,
                "rest_ms": (b["rest"] - a["rest"]) * 1000 / hz, "frames": last - first})


def run_game(g, binary, iso, seed, run_dir, mode, opt):
    """One run of game g; mode 'gate' (stats on, hash-frame hashes) or 'time' (PS_STATS=0, CPU window)."""
    os.makedirs(run_dir)
    data = os.path.join(run_dir, "data")
    if seed:
        shutil.copytree(seed, data, symlinks=True)
    else:
        os.makedirs(data)
    for blob in ("native", "learned-ee", "learned-iop"):
        for p in glob.glob(os.path.join(data, "discs", "*", f"{blob}.x64_sysv.bin")):
            os.remove(p)
    last = g["shots"][-1]
    env = dict(os.environ, PS_PRESS=g["press"], PS_DATA=data, PS_HEADLESS="1", SDL_AUDIODRIVER="dummy",
               PS_SHOT=",".join(map(str, g["shots"])), PS_FRAMES=str(g["frames"]),
               PS_PACE=str(g["pace"] if mode == "time" else 0), PS_SCALE="1")
    if mode == "gate":
        env.update(STATS="1", PS_STATS="1", PS_DUMP=os.path.join(run_dir, "dump"), PS_DUMP_HASH="1",
                   PS_DUMP_FROM=str(g["hash"]), PS_DUMP_EVERY=str(g["hash"]))
        os.makedirs(os.path.join(run_dir, "dump"))
    else:
        env.update(STATS="0", PS_STATS="0")
    argv = ["timeout", "-k", "15", str(RUN_TIMEOUT_S), "taskset", "-c", SLOT, "systemd-run", "--user", "--scope",
            "-q", "-p", "MemoryMax=8G", "nice", "-n", "19", binary, iso]
    res = {"run": os.path.basename(run_dir)}
    t0 = time.time()
    with open(os.path.join(run_dir, "n.log"), "w") as logf:
        p = subprocess.Popen(argv, cwd=run_dir, env=env, stdout=logf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        pid = child_pid(p.pid, binary)
        cpu, cpu_t = {}, None
        if pid and mode == "time":
            cpu_t = threading.Thread(target=cpu_window, args=(pid, run_dir, g["shots"][0], last, cpu))
            cpu_t.start()
        guard_rc = -1
        if pid:
            guard_rc = subprocess.run([sys.executable, "-I", os.path.join(TOOL, "guard.py"), str(pid),
                                       os.path.join(run_dir, "guard.log"), g["gpu_cap"], str(opt.cpu_cap), "15",
                                       str(RUN_TIMEOUT_S)], stdin=subprocess.DEVNULL).returncode
        rc = p.wait()
        if cpu_t:
            cpu_t.join()
    res.update(rc=rc, guard=guard_rc, wall_s=time.time() - t0, cpu=cpu)
    text = open(os.path.join(run_dir, "n.log"), errors="replace").read()
    res["fatal"] = len(re.findall(r"^.*(?:fatal|unmapped).*$", text, re.M))
    res["shots"] = sorted(int(os.path.basename(s)[5:-4]) for s in glob.glob(os.path.join(run_dir, "shot_*.ppm")))
    hashes = os.path.join(run_dir, "dump", "hashes.tsv")
    res["hashes"] = open(hashes).read() if os.path.exists(hashes) else None
    hwm = re.findall(r"hwm (\d+) MiB", open(os.path.join(run_dir, "guard.log")).read()) if pid else []
    res["hwm"] = max(map(int, hwm)) if hwm else None
    for key, blob in (("blob", "native"), ("learned", "learned-ee")):
        files = glob.glob(os.path.join(data, "discs", "*", f"{blob}.x64_sysv.bin"))
        res[key] = sum(os.path.getsize(f) for f in files) if files else None
        if key == "blob":
            res["convert_s"] = max(os.path.getmtime(f) for f in files) - t0 if files else None
    shutil.rmtree(data)
    for p in glob.glob(os.path.join(run_dir, "dump", "*")):
        if not p.endswith("hashes.tsv"):
            os.remove(p) if os.path.isfile(p) else shutil.rmtree(p)
    say(f"run {res['run']}: rc {rc} guard {guard_rc} shots {len(res['shots'])} fatal {res['fatal']} in {res['wall_s']:.0f}s")
    return res


def compare(g, base, br):
    """Phase 1 gates of one game: a list of (gate, base text, branch text, verdict)."""
    rows = []
    ok_run = lambda r: r["rc"] == 0 and r["guard"] == 0
    rows.append(("exit, guard", f"{base['rc']}, {base['guard']}", f"{br['rc']}, {br['guard']}",
                 ok_run(base) and ok_run(br)))
    want = g["shots"]
    same = [s for s in want if s in base["shots"] and s in br["shots"] and files_equal(
        os.path.join(base["dir"], f"shot_{s}.ppm"), os.path.join(br["dir"], f"shot_{s}.ppm"))]
    rows.append(("shots", f"{len(base['shots'])} of {len(want)}", f"{len(same)} of {len(want)} same",
                 base["shots"] == want and len(same) == len(want)))
    hb, hr = base["hashes"], br["hashes"]
    lines = len(hb.splitlines()) if hb else 0
    # No lines means the run never presented the hash frame: nothing was compared, so it fails.
    rows.append((f"frame {g['hash']} hashes", f"{lines} lines", "same" if hb == hr else "DIFF",
                 lines > 0 and hb == hr))
    rows.append(("fatal/unmapped lines", str(base["fatal"]), str(br["fatal"]), br["fatal"] <= base["fatal"]))
    return rows


def files_equal(a, b):
    try:
        return open(a, "rb").read() == open(b, "rb").read()
    except OSError:
        return False


def delta(a, b, unit="", digits=0):
    if a is None or b is None:
        return f"{a} / {b}"
    d = b - a
    pct = f" ({100 * d / a:+.2f}%)" if a else ""
    return f"{a:.{digits}f} / {b:.{digits}f}{unit}, {d:+.{digits}f}{pct}"


# Side checks (beside the phase 1 runs)

def changed_files(tree, base):
    return git("diff", "--name-only", base, "HEAD", cwd=tree).split()


def touches(files, dirs):
    return any(set(f.split("/")[:-1]) & dirs for f in files)


def run_tests(tree, base, out, jobs):
    if "--no-wasm" not in open(os.path.join(tree, "tests", "run.py")).read():
        say("tests: the branch's tests/run.py has no --no-wasm (rebase it on main)")
        return False, "branch tests/run.py lacks --no-wasm"
    os.makedirs(os.path.join(out, "tests-tmp"))
    argv = ["taskset", "-c", SLOT, "systemd-run", "--user", "--scope", "-q", "-p", "MemoryMax=10G", "nice", "-n",
            "19", sys.executable, "-I", "tests/run.py", "--since", base, "--no-wasm", "-j", str(jobs)]
    t = time.monotonic()
    with open(os.path.join(out, "tests.log"), "w") as f:
        rc = subprocess.run(argv, cwd=tree, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                            env=dict(os.environ, TMPDIR=os.path.join(out, "tests-tmp"))).returncode
    tail = open(os.path.join(out, "tests.log"), errors="replace").read().strip().splitlines()
    say(f"tests: rc {rc} in {time.monotonic() - t:.0f}s: {tail[-1] if tail else ''}")
    return rc == 0, tail[-1] if tail else ""


def run_wasm_checks(tree, out):
    results = []
    for pkg, extra in (("ps2", ["-no-entry-point"]), ("play", [])):
        argv = ["taskset", "-c", SLOT, "nice", "-n", "19", shutil.which("odin") or "odin", "check", pkg,
                "-collection:ps=.", "-target:wasi_wasm32", *extra]
        with open(os.path.join(out, f"wasm-check-{pkg}.log"), "w") as f:
            rc = subprocess.run(argv, cwd=tree, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
        say(f"odin check {pkg} wasi_wasm32: rc {rc}")
        results.append((pkg, rc == 0))
    return results


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def run_web(tree, out, local):
    """Build the web player from the branch and play WEB_FRAMES frames of web.disc in headless Brave."""
    disc = local.get("web.disc")
    if not disc:
        return False, "no web.disc in local.tsv"
    web = os.path.join(out, "web")
    argv = ["systemd-run", "--user", "--wait", "--collect", "--pipe", "--quiet", f"--working-directory={tree}",
            "-E", f"PATH={os.environ['PATH']}", "-E", f"HOME={os.environ['HOME']}", "-p", "MemoryMax=12G",
            "-p", "MemorySwapMax=0", "-p", f"AllowedCPUs={SLOT}", "bash", "web/build.sh", web]
    with open(os.path.join(out, "web-build.log"), "w") as f:
        rc = subprocess.run(argv, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
    if rc != 0 or not os.path.exists(os.path.join(web, "play.wasm")):
        return False, f"web build rc {rc}"
    discs = [disc] + ([disc[:-4] + ".bin"] if disc.endswith(".cue") else [])
    res_path, port = os.path.join(out, "web-result.json"), free_port()
    serve = subprocess.Popen([sys.executable, "-I", "tests/wasi/serve.py", web, res_path, "--play", "play.wasm", *discs,
                              "--store", "url", "--no-input", "--seconds", "40", "--env", f"PS_FRAMES={WEB_FRAMES}",
                              "--port", str(port)], cwd=tree, stdout=open(os.path.join(out, "serve.log"), "w"),
                             stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
    url = None
    for _ in range(200):
        m = re.search(r"http://\S+", open(os.path.join(out, "serve.log"), errors="replace").read())
        if m:
            url = m.group(0)
            break
        if serve.poll() is not None:
            break
        time.sleep(0.1)
    if not url:
        serve.kill()
        return False, "serve.py printed no url"
    brave = subprocess.Popen(["timeout", "-k", "10", "120", "taskset", "-c", SLOT, "brave", "--headless=new",
                              "--mute-audio", *local.get("web.flags", "").split(),
                              f"--user-data-dir={os.path.join(out, 'brave-profile')}", url],
                             stdout=open(os.path.join(out, "brave.log"), "w"), stderr=subprocess.STDOUT,
                             stdin=subprocess.DEVNULL)
    try:
        serve.wait(timeout=180)
    except subprocess.TimeoutExpired:
        serve.kill()
    brave.terminate()
    brave.wait()
    shutil.rmtree(os.path.join(out, "brave-profile"), ignore_errors=True)
    try:
        r = json.load(open(res_path))
    except (OSError, ValueError):
        return False, "no web result"
    done = r.get("done") or {}
    ok = (r.get("frames") or 0) >= WEB_FRAMES and done.get("code") == 0
    note = f"frames {r.get('frames')} exit {done.get('code')} errors {len(r.get('errors') or [])}"
    say(f"web smoke: {'ok' if ok else 'FAIL'}: {note}")
    return ok, note


def side_checks(tree, base, out, opt, local, files):
    out_rows = []
    if not files:
        say("checks: no file changed, so no tests, wasm checks or web smoke")
        return out_rows
    if opt.tests:
        ok, note = run_tests(tree, base, out, opt.test_jobs)
        out_rows.append(("tests/run.py --since base", note, ok))
    if touches(files, CHECK_DIRS):
        for pkg, ok in run_wasm_checks(tree, out):
            out_rows.append((f"odin check {pkg} wasi_wasm32", "", ok))
    web = opt.web if opt.web is not None else touches(files, CHECK_DIRS | {"web"})
    if web:
        ok, note = run_web(tree, out, local)
        out_rows.append(("web smoke (Brave)", note, ok))
    return out_rows


# Main

def main():
    games = read_games()
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("base", help="the git ref to compare against")
    ap.add_argument("branch", help="the git ref under test")
    ap.add_argument("games", nargs="*", help=f"games to run (default: {' '.join(games)})")
    ap.add_argument("--id", help="the run's dir name under tmp/gate (default: date, time and both short hashes)")
    ap.add_argument("--repeats", type=int, default=2, help="base/branch pairs per timing game (0 skips phase 2)")
    ap.add_argument("--web", action=argparse.BooleanOptionalAction, default=None,
                    help="run the Brave smoke (default: when ps2, gs, host, core, recomp, play or web change)")
    ap.add_argument("--tests", action=argparse.BooleanOptionalAction, default=True, help="run tests/run.py --since BASE")
    ap.add_argument("--test-jobs", type=int, default=2, help="tests/run.py -j beside the game runs")
    ap.add_argument("--run-mib", type=int, default=2048, help="memory one game run is given when sizing phase 1")
    ap.add_argument("--cpu-cap", type=int, default=101,
                    help="the guard's cap on whole-machine CPU busy share (default off: the slot already bounds the runs)")
    opt = ap.parse_args()
    for name in opt.games:
        if name not in games:
            sys.exit(f"gate: no game {name} in games.tsv")
    names = opt.games or list(games)
    repo = os.path.dirname(os.path.abspath(git("rev-parse", "--git-common-dir", cwd=TOOL)))
    local = read_local(repo)
    for name in names:
        if f"{name}.iso" not in local:
            sys.exit(f"gate: no {name}.iso in local.tsv")
    shas = {"base": git("rev-parse", "--verify", opt.base + "^{commit}"),
            "branch": git("rev-parse", "--verify", opt.branch + "^{commit}")}
    gid = opt.id or f"{time.strftime('%m%d-%H%M%S')}-{shas['base'][:7]}-{shas['branch'][:7]}"
    out = os.path.join(repo, "tmp", "gate", gid)
    os.makedirs(out)
    global log_file
    log_file = open(os.path.join(out, "gate.log"), "w")
    t_start = time.monotonic()
    say(f"gate {gid}: base {opt.base} {shas['base'][:7]}, branch {opt.branch} {shas['branch'][:7]}, games {' '.join(names)}")
    trees = {}
    try:
        for side in ("base", "branch"):
            trees[side] = os.path.join(out, f"src-{side}")
            git("worktree", "add", "--detach", "--quiet", trees[side], shas[side], cwd=repo)
        bins = {}
        for side in ("base", "branch"):
            os.makedirs(os.path.join(out, side))
            bins[side] = os.path.join(out, side, "play")
            if not build(trees[side], bins[side], os.path.join(out, side, "build.log"), shas[side], local):
                say(f"GATE FAIL: the {side} build failed (see {out}/{side}/build.log)")
                write_result(out, gid, opt, shas, names, {}, [], {}, f"FAIL: {side} build failed", t_start)
                return 1
        t_build = time.monotonic() - t_start
        files = changed_files(trees["branch"], shas["base"])
        # The width is the smaller of the slot's cpus (2 per run, less the test jobs when
        # tests run beside) and what RAM holds; say which one set it.
        run_cpus = slot_cpus() - (opt.test_jobs if opt.tests and files else 0)
        by_cpu = max(1, run_cpus // 2)
        by_ram = max(1, (mem_available_mib() - RESERVE_MIB) // opt.run_mib)
        width = min(by_cpu, by_ram)
        limit = "cpus" if by_cpu <= by_ram else "RAM"
        say(f"phase 1: {2 * len(names)} runs, {width} at once (set by {limit}: cpus {by_cpu}, RAM {by_ram});"
            f" {len(files)} files changed")
        t1 = time.monotonic()
        # Longest first; phase 1 runs unpaced, so the frame count stands in for the run's length.
        order = sorted(names, key=lambda n: -games[n]["frames"])
        runs = {}
        with ThreadPoolExecutor(1) as side_pool, ThreadPoolExecutor(width) as pool:
            side_f = side_pool.submit(side_checks, trees["branch"], shas["base"], out, opt, local, files)
            for n in order:
                for side in ("base", "branch"):
                    d = os.path.join(out, "p1", f"{n}-{side}")
                    runs[(n, side)] = pool.submit(run_game, games[n], bins[side], local[f"{n}.iso"],
                                                  local.get(f"{n}.seed"), d, "gate", opt)
            results = {}
            for k, f in runs.items():
                results[k] = f.result()
                results[k]["dir"] = os.path.join(out, "p1", f"{k[0]}-{k[1]}")
            side_rows = side_f.result()
        t_p1 = time.monotonic() - t1
        per_game = {n: compare(games[n], results[(n, "base")], results[(n, "branch")]) for n in names}
        p1_ok = all(r[3] for rows in per_game.values() for r in rows) and all(r[2] for r in side_rows)
        timing = {}
        t2 = time.monotonic()
        timed = [n for n in names if games[n]["timing"]] if opt.repeats > 0 else []
        if p1_ok and timed:
            slot_wait(local)
            say(f"phase 2: {len(timed)} games x {opt.repeats} pairs, one run at a time")
            for n in timed:
                timing[n] = {"base": [], "branch": []}
                for r in range(1, opt.repeats + 1):
                    for side in ("base", "branch"):
                        d = os.path.join(out, "p2", f"{n}-{side}{r}")
                        res = run_game(games[n], bins[side], local[f"{n}.iso"], local.get(f"{n}.seed"), d, "time", opt)
                        timing[n][side].append(res["cpu"])
        elif timed:
            say("phase 2 skipped: phase 1 did not pass")
        t_p2 = time.monotonic() - t2
        verdict = "PASS" if p1_ok else "FAIL"
        walls = {"build": t_build, "phase 1": t_p1, "phase 2": t_p2, "all": time.monotonic() - t_start}
        write_result(out, gid, opt, shas, names, per_game, side_rows, timing, verdict, t_start, results, walls)
        return 0 if p1_ok else 1
    finally:
        for tree in trees.values():
            subprocess.run(["git", "worktree", "remove", "--force", tree], cwd=repo, capture_output=True)


def per_frame(c, key):
    return c[key] / c["frames"] if c and c.get("frames") else None


def write_result(out, gid, opt, shas, names, per_game, side_rows, timing, verdict, t_start, results=None, walls=None):
    L = [f"# gate {gid}", "", f"base {opt.base} {shas['base'][:7]}, branch {opt.branch} {shas['branch'][:7]}", ""]
    for n in names:
        if n not in per_game:
            continue
        b, r = results[(n, "base")], results[(n, "branch")]
        L += [f"## {n}", "", "| gate | base | branch | verdict |", "|---|---|---|---|"]
        L += [f"| {g} | {x} | {y} | {'PASS' if ok else 'FAIL'} |" for g, x, y, ok in per_game[n]]
        L += [f"| native blob bytes | {delta(b['blob'], r['blob'])} | | |",
              f"| learned EE bytes | {delta(b['learned'], r['learned'])} | | |",
              f"| RSS hwm MiB | {delta(b['hwm'], r['hwm'])} | | |",
              f"| convert s | {delta(b['convert_s'], r['convert_s'], digits=1)} | | |"]
        if n in timing:
            for key, label in (("main_ms", "main ms/f"), ("rest_ms", "rest ms/f")):
                pairs = list(zip(timing[n]["base"], timing[n]["branch"]))
                cells = []
                for cb, cr in pairs:
                    mb, mr = per_frame(cb, key), per_frame(cr, key)
                    cells.append(f"{mb:.2f} / {mr:.2f} ({100 * (mr - mb) / mb:+.1f}%)" if mb and mr is not None else "no window")
                L.append(f"| {label} (base / branch, per repeat) | {' ; '.join(cells)} | | |")
        L.append("")
    if side_rows:
        L += ["## checks", "", "| check | note | verdict |", "|---|---|---|"]
        L += [f"| {c} | {note} | {'PASS' if ok else 'FAIL'} |" for c, note, ok in side_rows]
        L.append("")
    fails = [f"{n}: {g}" for n, rows in per_game.items() for g, _, _, ok in rows if not ok]
    fails += [c for c, _, ok in side_rows if not ok]
    line = f"GATE {verdict}" + (f": {', '.join(fails)}" if fails else "")
    if walls:
        line += " (" + ", ".join(f"{k} {v / 60:.1f} min" for k, v in walls.items()) + ")"
    L += [line, ""]
    open(os.path.join(out, "result.md"), "w").write("\n".join(L))
    print("\n".join(L), flush=True)
    say(f"result: {os.path.join(out, 'result.md')}")


if __name__ == "__main__":
    sys.exit(main())
