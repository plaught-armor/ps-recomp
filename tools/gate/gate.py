#!/usr/bin/env python3
"""Gate a branch against a base in one run: python3 -I tools/gate/gate.py BASE BRANCH [GAMES...]

Both git refs are checked out into fresh worktrees under tmp/gate/<id>/ and built (play,
-o:speed) in the build slot. Then:

Phase 1, correctness, runs in parallel. Every game of tools/gate/games.tsv (default: all of
them) runs once on each build, unpaced, each run with its own copy of the game's seed data dir and its
native and learned blobs deleted. The first run of a build that converts a game stores the
converted native blob (see conv_dir), and later runs of that build start from a copy of it. A game passes when both runs exit 0
with the guard quiet, the branch writes every shot the base does with the same bytes, the
guest clock, EE RAM and IOP RAM hashes at the game's hash frame match (and exist), and the
branch logs no more fatal or unmapped
lines than the base. Blob bytes, learned bytes, peak RSS and convert time are reported, not
gated. Beside the runs, the branch tree runs tests/run.py --since BASE --no-wasm (the jobs the
diff can touch; wasm jobs need Node, which the gate does not use, so a SKIP row lists them),
odin check -target:wasi_wasm32 of ps2 and play when a changed file lies under ps2, gs, host,
core, recomp or play, and a headless Brave smoke of the web player (--web; by default on a PS2
disc for ps2 and recomp changes, the PS1 disc for psx, both for core, play and web).

Phase 2, timing, runs only for the games --time names (a comma list of games marked timing
in games.tsv; with no --time there is no phase 2), only when phase 1 passed, one run at a
time on the slot: each named game runs --repeats pairs in ABBA order (base, branch, branch,
base) with PS_STATS=0, unpaced up to PACE_LEAD vblanks before the window and at the game's
pace from there. The per-thread CPU between its first and last shot is read from /proc and the
user-space instructions from perf stat. Main is the emulation thread; rest is every other
thread (the GS back thread and the helpers), per frame of that window. A run whose window saw
other processes busy past --slot-other-max or --machine-other-max runs again (--noise-retries).
Each side reports its least ms/f and its mean instructions. Timing reports and never fails
the gate. The timing runs boot in phase 1's pool beside the gate runs, longest first, with
PS_STOP_AT one vblank before the paced span, so each stops itself there and holds; phase 2
starts once phase 1, its side checks and the tests are done, and goes on with the held runs
one at a time, in the ABBA order, so only one window is timed at once and nothing else runs
in the slot meanwhile. A run that cannot hold (a binary older than PS_STOP_AT, a window too
early to hold before, or a run that went on through its stop) boots alone in phase 2, and so
does every noise rerun. --time-rows FILE reads the timing rows of FILE (games.tsv's format)
in place of games.tsv's.

A game whose games.tsv state column names a presented frame starts its runs (gate and
timing) from a save state there instead of booting: a FLAT build of the base saves it once
into tmp/gate/states/ (built and run only when the state is missing or its key, the state
format, the row's state and press, the disc and the seed files, changed). When either side
does not load it, that game boots on both sides and result.md's start row says why;
--no-states boots every game.

Phase 1 runs at most one game run per 2 slot cpus at once, less the test jobs while the side
checks run, and no more than RAM holds: a run counts --run-mib until it ends, a held run the
RSS it holds at.

Base results are cached under tmp/gate/cache/<base sha>/: the base binary (keyed by the sha,
the odin toolchain and the build recipe) and each base phase 1 run that exited clean (keyed
as well by the game's row, its disc and seed files, its press bytes and the run's env).
Timing is never cached. --no-cache runs them afresh. Only the newest 4 base shas are kept.
The base and branch builds run at once.

The result goes to stdout and tmp/gate/<id>/result.md. Exit 0 only when every phase 1 gate
passes. Disc images, seed data dirs and the slot wait command come from tools/gate/local.tsv
(see local.example.tsv), which is never committed.
"""
import argparse
import glob
import hashlib
import inspect
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor

TOOL = os.path.dirname(os.path.abspath(__file__))
SLOT = "4-7,12-15"  # the CPUs ps-recomp builds and runs may use
RUN_TIMEOUT_S = 900
PACE_LEAD = 300  # a timing run is unpaced (PS_PACE_FROM) until this many vblanks before its window
STATE_TIMEOUT_S = 3600  # a FLAT save run: a FLAT build runs a game at a fraction of native speed
RESERVE_MIB = 4096  # memory left free when sizing phase 1
CACHE_KEEP = 4  # base shas kept in tmp/gate/cache
CONV = {}  # a run's binary -> the dir its converted native blobs are kept in (conv_dir)
VUCAP = None  # tmp/gate/vucap: each game's VU capture files, the same for a whole gate
VUCAP_NEW = None  # tmp/gate/<id>/vucap-new: the largest captures the base runs wrote
VUCAP_BIN = None  # the binary whose runs offer their captures (the base)
vucap_lock = threading.Lock()
CHECK_DIRS = {"ps2", "gs", "host", "core", "recomp", "play"}  # a change here gets the wasm checks
WEB_FRAMES = 600
# The web smoke's disc by the top dir of a changed file: web.ps2disc (PS2) for ps2 (gs and vu
# included) and recomp, web.disc (PS1) for psx, both for the dirs the two share.
WEB_DISCS = {"ps2": ("web.ps2disc",), "recomp": ("web.ps2disc",), "psx": ("web.disc",),
             "core": ("web.ps2disc", "web.disc"), "play": ("web.ps2disc", "web.disc"), "web": ("web.ps2disc", "web.disc")}
log_lock = threading.Lock()
log_file = None


def say(msg):
    line = f"{time.strftime('%H:%M:%S')} {msg}"
    with log_lock:
        print(line, flush=True)
        if log_file:
            log_file.write(line + "\n")
            log_file.flush()


def slot_list():
    out = []
    for part in SLOT.split(","):
        a, _, b = part.partition("-")
        out += range(int(a), int(b or a) + 1)
    return out


def slot_cpus():
    return len(slot_list())


def git(*args, cwd=None):
    r = subprocess.run(["git", *args], cwd=cwd or TOOL, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"gate: git {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout.strip()


def read_games(path=os.path.join(TOOL, "games.tsv")):
    games = {}
    for line in open(path):
        if line.startswith("#") or not line.strip():
            continue
        cols = line.rstrip("\n").split("\t")
        name, frames, shots, hash_frame, pace, gpu, timing, press = cols[:8]
        # The state column came later: a --time-rows file without it boots.
        state = cols[8] if len(cols) > 8 else "boot"
        games[name] = {
            "name": name, "frames": int(frames), "shots": [int(s) for s in shots.split(",")],
            "hash": int(hash_frame),
            "pace": int(pace), "gpu_cap": gpu, "timing": timing == "yes",
            "press": open(os.path.join(TOOL, "press", press)).read().strip(),
            "state": None if state == "boot" else int(state),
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

def build(tree, out_bin, logpath, sha, local, odin, defines=()):
    """Builds play from tree with the odin binary odin (the branch's from PATH, the base's from
    --base-odin or PATH)."""
    slot_wait(local)
    # COMMIT is the full hash: a short one of digits only would parse as an integer.
    t = time.monotonic()
    argv = ["systemd-run", "--user", "--wait", "--collect", "--pipe", "--quiet", f"--working-directory={tree}",
            "-E", f"PATH={os.environ['PATH']}", "-E", f"HOME={os.environ['HOME']}",
            "-p", "MemoryMax=12G", "-p", "MemorySwapMax=0", "-p", f"AllowedCPUs={SLOT}",
            odin, "build", "play", "-collection:ps=.", "-o:speed", "-thread-count:8",
            f"-define:COMMIT={sha}", *defines, f"-out:{out_bin}"]
    with open(logpath, "w") as f:
        rc = subprocess.run(argv, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
    ok = rc == 0 and os.path.exists(out_bin)
    say(f"build {os.path.basename(os.path.dirname(out_bin))} {sha[:7]} ({odin_version(odin)}): rc {rc}"
        f" in {time.monotonic() - t:.0f}s")
    return ok


# The base cache (tmp/gate/cache/<base sha>/): the base binary and each base phase 1 result,
# keyed by everything that sets them. Timing is never cached: ABBA needs both sides live.

def digest(*parts):
    return hashlib.sha256(json.dumps(parts, sort_keys=True).encode()).hexdigest()[:16]


def odin_version(odin):
    """What `odin version` prints, stripped."""
    return subprocess.run([odin, "version"], capture_output=True, text=True, stdin=subprocess.DEVNULL).stdout.strip()


def build_key(sha, odin):
    return digest(sha, os.path.realpath(odin), odin_version(odin), inspect.getsource(build), SLOT)


def game_inputs(local, n):
    """What a run of game n reads besides its row: the disc image and the seed dir's files."""
    iso = local[f"{n}.iso"]
    seed = local.get(f"{n}.seed")
    files = []
    if seed:
        for root, dirs, names in os.walk(seed):
            dirs.sort()
            for name in sorted(names):
                p = os.path.join(root, name)
                st = os.lstat(p)
                files.append([os.path.relpath(p, seed), st.st_size, st.st_mtime_ns])
    st = os.stat(iso)
    return [iso, st.st_size, st.st_mtime_ns], seed, files


def p1_key(bkey, g, local, n, opt, state_key):
    """The key of a base phase 1 run: the build, the games.tsv row (press bytes included), the
    disc image, the seed dir's files, the VU captures, the state it loads ('boot' when none), the
    run's env (the gate's own PS_ vars too) and its guard."""
    env = {k: v for k, v in os.environ.items() if k.startswith("PS_") or k == "STATS"}
    env.update(run_env(g, "DATA", "DIR", "gate"))
    return digest(bkey, g, *game_inputs(local, n), vucap_files(n), state_key, env, opt.cpu_cap, RUN_TIMEOUT_S)


def cache_dir(cache, sha, kind, key):
    d = os.path.join(cache, sha)
    if os.path.isdir(d):
        os.utime(d)  # the prune keeps the shas used last
    return os.path.join(d, f"{kind}-{key}")


def cache_put(src_files, dest, result=None):
    """Stores files (and a result dict) under dest at once: a half-written entry is never read."""
    tmp = dest + ".tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    for f in src_files:
        shutil.copy2(f, tmp)
    if result is not None:
        json.dump(result, open(os.path.join(tmp, "result.json"), "w"))
    shutil.rmtree(dest, ignore_errors=True)
    os.replace(tmp, dest)


def cache_prune(cache):
    shas = sorted((os.path.join(cache, d) for d in os.listdir(cache)), key=os.path.getmtime, reverse=True)
    for d in shas[CACHE_KEEP:]:
        say(f"cache: pruned {os.path.basename(d)}")
        shutil.rmtree(d, ignore_errors=True)


# Converted blobs and VU captures. A run converts the disc into native.x64_sysv.bin and .key
# unless its data dir holds a blob whose key matches its build and its VU captures (play checks
# the key). The first run of a binary that converts a game stores the pair under conv_dir, and
# later runs of that binary start from a copy. The base binary's dir is in the base cache, so
# later gates on the same base reuse it. Learned blobs are not kept: their records can grow
# during a run. VU captures (tmp/gate/vucap/<game>/, at the data dir's paths) go into every run's
# data dir before the blob, and they are part of conv_dir's key. Base runs offer the captures
# they wrote (vucap_offer); vucap_promote keeps the larger ones once the gate ends, never during
# it, so every run of one gate sees the same captures.

def tree_files(root):
    """root's files as sorted [relative path, size, mtime] lists; [] when root is missing."""
    out = []
    for r, dirs, names in os.walk(root):
        dirs.sort()
        for name in sorted(names):
            st = os.stat(os.path.join(r, name))
            out.append([os.path.relpath(os.path.join(r, name), root), st.st_size, st.st_mtime_ns])
    return out


def copy_tree_into(src, dest):
    """Copies src's files into dest at the same relative paths."""
    for rel, _, _ in tree_files(src):
        d = os.path.join(dest, rel)
        os.makedirs(os.path.dirname(d), exist_ok=True)
        shutil.copy2(os.path.join(src, rel), d)


def vucap_dir(n):
    return os.path.join(VUCAP, n) if VUCAP else None


def vucap_files(n):
    return tree_files(vucap_dir(n)) if VUCAP else []


def conv_dir(binary, n, iso, seed):
    """Where binary's converted blob of game n is kept, keyed by the disc, the seed dir's files
    and the VU captures; None when binary has no conv dir."""
    root = CONV.get(binary)
    if root is None:
        return None
    st = os.stat(iso)
    return os.path.join(root, f"{n}-" + digest(iso, st.st_size, st.st_mtime_ns,
                                               tree_files(seed) if seed else [], vucap_files(n)))


def conv_put(data, dest):
    """Stores a run's native blob and key under dest at once; a dest already there is kept."""
    files = [p for k in ("bin", "key") for p in glob.glob(os.path.join(data, "discs", "*", f"native.x64_sysv.{k}"))]
    if len(files) != 2 or os.path.isdir(dest):
        return
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp =f"{dest}.tmp-{os.getpid()}-{threading.get_ident()}"
    for p in files:
        d = os.path.join(tmp, os.path.relpath(p, data))
        os.makedirs(os.path.dirname(d), exist_ok=True)
        shutil.copy2(p, d)
    try:
        os.rename(tmp, dest)
    except OSError:  # another run stored it first
        shutil.rmtree(tmp, ignore_errors=True)


def vucap_offer(n, data):
    """Keeps a base run's VU capture files under VUCAP_NEW when larger than the ones kept."""
    with vucap_lock:
        for p in glob.glob(os.path.join(data, "discs", "*", "vu[01]-capture.bin")):
            d = os.path.join(VUCAP_NEW, n, os.path.relpath(p, data))
            if not os.path.exists(d) or os.path.getsize(p) > os.path.getsize(d):
                os.makedirs(os.path.dirname(d), exist_ok=True)
                shutil.copy2(p, d)


def vucap_promote():
    """Moves the offered captures into VUCAP where they are larger than the ones there."""
    if not VUCAP_NEW or not os.path.isdir(VUCAP_NEW):
        return
    for rel, size, _ in tree_files(VUCAP_NEW):
        d = os.path.join(VUCAP, rel)
        if not os.path.exists(d) or size > os.path.getsize(d):
            os.makedirs(os.path.dirname(d), exist_ok=True)
            shutil.copy2(os.path.join(VUCAP_NEW, rel), d + ".tmp")
            os.replace(d + ".tmp", d)
            say(f"vucap: kept {rel} ({size} bytes)")


def pre_convert(rows, binaries, local, out, width, opt):
    """Converts each game of rows (name -> games.tsv row) once per binary that has no stored blob
    for it, width at a time, with a one-vblank run: play converts before its first vblank, and
    finish_run stores the blob (conv_put). Phase 1 runs and timing boots, which start together,
    then all copy it in, where each would convert it again."""
    jobs = [(n, g, side, b) for n, g in rows.items() for side, b in binaries.items()
            if CONV.get(b) and not os.path.isdir(conv_dir(b, n, local[f"{n}.iso"], local.get(f"{n}.seed")))]
    if not jobs:
        return
    t0 = time.monotonic()

    def one(job):
        n, g, side, b = job
        d = os.path.join(out, "conv-runs", f"{n}-{side}")
        res = run_game(dict(g, frames=1, shots=[1]), b, local[f"{n}.iso"], local.get(f"{n}.seed"), d, "conv", opt)
        shutil.rmtree(d, ignore_errors=True)
        return res["rc"]

    with ThreadPoolExecutor(width) as pool:
        bad = [f"{j[0]}-{j[2]}" for j, rc in zip(jobs, pool.map(one, jobs)) if rc != 0]
    say(f"convert: {len(jobs)} game builds in {time.monotonic() - t0:.0f}s"
        + (f"; failed {' '.join(bad)} (their runs convert alone)" if bad else ""))


def build_base(tree, out_bin, logpath, sha, local, odin, cache, opt):
    """build(), or the cached binary of the same key."""
    key = build_key(sha, odin)
    d = cache_dir(cache, sha, "bin", key)
    if opt.cache and os.path.exists(os.path.join(d, "play")):
        shutil.copy2(os.path.join(d, "play"), out_bin)
        say(f"base build cached: {key}")
        return True
    ok = build(tree, out_bin, logpath, sha, local, odin)
    if ok:
        cache_put([out_bin], d)
    return ok


def p1_cached(d, run_dir):
    """A cached base phase 1 result, its shots copied into run_dir; None when there is none."""
    if not os.path.exists(os.path.join(d, "result.json")):
        return None
    shutil.copytree(d, run_dir)
    return json.load(open(os.path.join(run_dir, "result.json")))


# Save states (tmp/gate/states/): a game whose row names a state frame starts its runs from a
# state that a FLAT build of the base saved at that presented frame, made once and kept until
# its key changes. A native build loads a FLAT build's state (state_cross).

def state_format(tree):
    """The STATE_FORMAT of tree's core/state_file.odin; None when it names none."""
    text = open(os.path.join(tree, "core", "state_file.odin")).read()
    m = re.search(r"^STATE_FORMAT :: u32\((\d+)\)", text, re.M)
    return int(m.group(1)) if m else None


def state_limit(g):
    """The vblank a state must be saved before: the first shot, or for a timing game the vblank
    its timing runs hold at (pace_from - 1), as PS_STOP_AT stops at that vblank only."""
    return pace_from(g) - 1 if g["timing"] else g["shots"][0]


def state_file(g, n, local, fmt, states):
    """Game n's state file, its key (the state frame, the press bytes, the disc, the seed dir's
    files and the format) and its stored meta; the meta is None when the file is missing or
    was saved under another key."""
    key = digest(g["state"], g["press"], *game_inputs(local, n), fmt)
    path = os.path.join(states, f"{n}-{fmt}.state")
    meta_path = os.path.join(states, f"{n}-{fmt}.json")
    meta = None
    if os.path.exists(path) and os.path.exists(meta_path):
        meta = json.load(open(meta_path))
        if meta.get("key") != key:
            meta = None
    return path, meta_path, key, meta


def state_ready(g, n, local, fmt, states):
    """Game n's state as its runs take it: {'path', 'key', 'frame', 'vblank'}, {'why'} when
    the one saved is too late to load, or None when there is none for its key yet."""
    path, _, key, meta = state_file(g, n, local, fmt, states)
    if meta is None:
        return None
    v = meta["vblank"]
    if v is not None and v >= state_limit(g):
        return {"why": f"saved at vblank {v}, not before vblank {state_limit(g)}"}
    return {"path": path, "key": key, "frame": meta["frame"], "vblank": v}


def state_cache_key(st):
    """The part of a base run's cache key that its state sets: from a state_ready result, the
    state's key and file stamp (a state saved afresh is another), or 'boot' when it has none."""
    if not st or "path" not in st:
        return "boot"
    s = os.stat(st["path"])
    return f"{st['key']}-{s.st_size}-{s.st_mtime_ns}"


def ensure_state(g, n, local, fmt, states, flat, flat_bin, lanes, out):
    """state_ready, saving the state first (save_state, in one of phase 1's lanes) when there
    is none for its key. flat is a future of whether the FLAT build of flat_bin passed.
    Returns state_ready's result, or {'why'} when no state was saved."""
    st = state_ready(g, n, local, fmt, states)
    if st is not None:
        return st
    if not flat.result():
        return {"why": "the FLAT build failed"}
    path, meta_path, key, _ = state_file(g, n, local, fmt, states)
    lanes.take()
    try:
        meta = save_state(g, n, local, flat_bin, path, os.path.join(out, "states", n))
    finally:
        lanes.give()
    if "why" in meta:
        return meta
    meta.update(key=key, frame=g["state"])
    json.dump(meta, open(meta_path + ".tmp", "w"))
    os.replace(meta_path + ".tmp", meta_path)
    return state_ready(g, n, local, fmt, states)


def save_state(g, n, local, flat_bin, path, run_dir):
    """Saves game n's state with the FLAT build at the row's state frame, in a run that ends at
    the first shot's vblank. Returns {'vblank'} (None when the build's save line does not
    say it), or {'why'} when no state was saved."""
    os.makedirs(run_dir)
    data = os.path.join(run_dir, "data")
    seed = local.get(f"{n}.seed")
    if seed:
        shutil.copytree(seed, data, symlinks=True)
    else:
        os.makedirs(data)
    tmp = path + ".tmp"
    env = dict(os.environ, PS_PRESS=g["press"], PS_DATA=data, PS_HEADLESS="1", SDL_AUDIODRIVER="dummy",
               PS_FRAMES=str(g["shots"][0]), PS_PACE="0", PS_SCALE="1", PS_STATE=f"{g['state']},-1,{tmp}")
    argv = ["timeout", "-k", "15", str(STATE_TIMEOUT_S), "taskset", "-c", SLOT, "systemd-run", "--user",
            "--scope", "-q", "-p", "MemoryMax=8G", "nice", "-n", "19", flat_bin, local[f"{n}.iso"]]
    t0 = time.monotonic()
    logpath = os.path.join(run_dir, "n.log")
    with open(logpath, "w") as logf:
        rc = subprocess.run(argv, cwd=run_dir, env=env, stdout=logf, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL).returncode
    shutil.rmtree(data)
    m = re.search(r"^state: saved .* at frame \d+(?: \(vblank (\d+)\))?", open(logpath, errors="replace").read(), re.M)
    if rc != 0 or not m or not os.path.exists(tmp):
        why = f"the FLAT save run exited {rc}" + ("" if m else f", no save by vblank {g['shots'][0]}")
        say(f"state {n}: {why} (see {logpath})")
        return {"why": f"{why}, see {logpath}"}
    os.replace(tmp, path)
    v = int(m.group(1)) if m.group(1) else None
    say(f"state {n}: saved at frame {g['state']} (vblank {v}) in {time.monotonic() - t0:.0f}s, {os.path.getsize(path) >> 20} MiB")
    return {"vblank": v}


def load_outcome(text):
    """'loaded' when a run's log says its state loaded, else why it did not."""
    if re.search(r"^state: loaded ", text, re.M):
        return "loaded"
    m = re.search(r"^state: (?:.* not loaded: |cannot read .*: )(.*)$", text, re.M)
    return m.group(1) if m else "no state line in the log"


def done(value):
    f = Future()
    f.set_result(value)
    return f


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


def cpu_ticks():
    """(busy, total) ticks from /proc/stat: the whole machine, and the slot's CPUs."""
    slot = {f"cpu{c}" for c in slot_list()}
    whole, mine = (0, 0), (0, 0)
    for line in open("/proc/stat"):
        f = line.split()
        if not f or not f[0].startswith("cpu"):
            continue
        v = list(map(int, f[1:9]))
        busy, total = sum(v) - v[3] - v[4], sum(v)
        if f[0] == "cpu":
            whole = (busy, total)
        elif f[0] in slot:
            mine = (mine[0] + busy, mine[1] + total)
    return whole, mine


def cpu_window(pid, run_dir, first, last, out):
    """Per-thread CPU between the first and the last shot file appearing (polled every 10 ms), and
    the busy share of the whole machine and of the slot's CPUs by every other process meanwhile."""
    samples, perf = [], None
    perf_out = os.path.join(run_dir, "perf.csv")
    for frame in (first, last):
        path = os.path.join(run_dir, f"shot_{frame}.ppm")
        while not os.path.exists(path):
            if not os.path.exists(f"/proc/{pid}"):
                if perf:
                    perf.kill()
                return
            time.sleep(0.01)
        try:
            samples.append((thread_ticks(pid), cpu_ticks()))
        except OSError:
            return
        if perf is None and shutil.which("perf"):
            perf = subprocess.Popen(["perf", "stat", "--per-thread", "-x,", "-e", "cycles:u,instructions:u",
                                     "-p", str(pid), "-o", perf_out], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if perf:
        perf.send_signal(signal.SIGINT)
        perf.wait()
        cyc = {"main_cyc": 0, "rest_cyc": 0, "main_ins": 0, "rest_ins": 0}
        for line in open(perf_out, errors="replace"):
            f = line.split(",")
            if len(f) > 3 and f[1].isdigit() and f[3] in ("cycles:u", "instructions:u"):
                who = "main" if f[0].rsplit("-", 1)[-1] == str(pid) else "rest"
                cyc[f"{who}_{f[3][:3]}"] += int(f[1])
        out.update(cyc)
    ((a, ta), (wa, sa)), ((b, tb), (wb, sb)) = samples
    hz = os.sysconf("SC_CLK_TCK")
    run = b["main"] + b["rest"] - a["main"] - a["rest"]
    out.update({"wall_ms": (tb - ta) * 1000, "main_ms": (b["main"] - a["main"]) * 1000 / hz,
                "rest_ms": (b["rest"] - a["rest"]) * 1000 / hz, "frames": last - first,
                "machine_other": 100 * max(0, wb[0] - wa[0] - run) / max(1, wb[1] - wa[1]),
                "slot_other": 100 * max(0, sb[0] - sa[0] - run) / max(1, sb[1] - sa[1])})


def quiet(c, opt):
    return c.get("frames") and c["slot_other"] <= opt.slot_other_max and c["machine_other"] <= opt.machine_other_max


def time_order(opt):
    """A timing game's runs, --repeats pairs in ABBA order: odd repeats run base first, even
    ones branch first, so a drift in the machine over the game's runs falls on both sides alike."""
    return [(side, r) for r in range(1, opt.repeats + 1)
            for side in (("base", "branch") if r % 2 else ("branch", "base"))]


class Lanes:
    """Phase 1's admission: up to n runs at once (n rises when the side checks end), and no
    more than budget MiB of RAM, a run counted at run_mib until it ends and a held timing run
    at the RSS it holds at. A run starts when none is going, whatever the RAM, so the pool
    always moves."""

    def __init__(self, n, budget, run_mib):
        self.cv = threading.Condition()
        self.n, self.budget, self.run_mib = n, budget, run_mib
        self.active, self.held = 0, 0

    def widen(self, n):
        with self.cv:
            self.n = max(self.n, n)
            self.cv.notify_all()

    def take(self):
        with self.cv:
            self.cv.wait_for(lambda: self.active < self.n and (
                self.active == 0 or (self.active + 1) * self.run_mib + self.held <= self.budget))
            self.active += 1

    def give(self, held_mib=0):
        with self.cv:
            self.active -= 1
            self.held += held_mib
            self.cv.notify_all()


def gate_task(lanes, state_f, *args):
    """run_game in one of phase 1's lanes, from the state state_f gives (ensure_state; None,
    or a result with no path, boots)."""
    state = state_f.result().get("path") if state_f else None
    lanes.take()
    try:
        return run_game(*args, state=state)
    finally:
        lanes.give()


def boot_task(lanes, state_f, g, binary, iso, seed, run_dir, opt, stop_at, hold_s):
    """A timing run's boot in phase 1's pool, from the state state_f gives as gate_task does:
    started with PS_STOP_AT, it holds there, its lane freed and its RSS counted held. Returns
    the run and whether it held."""
    state = state_f.result().get("path") if state_f else None
    lanes.take()
    held, mib = False, 0
    try:
        run = start_run(g, binary, iso, seed, run_dir, "time", opt, stop_at, hold_s, state)
        held = wait_stopped(run)
        mib = rss_mib(run["pid"]) if held else 0
        return run, held
    finally:
        lanes.give(mib)


def kill_held(booted):
    """Ends the held runs phase 2 will not go on with (phase 1 failed, or the gate stopped)."""
    for f in booted.values():
        if not f.done() or f.exception():
            continue
        run, held = f.result()
        if run.get("finished"):
            continue
        run["finished"] = True
        if run["pid"]:
            try:
                os.kill(run["pid"], signal.SIGKILL)
            except OSError:
                pass
        run["p"].wait()
        if run["guard"]:
            run["guard"].wait()
        shutil.rmtree(run["data"], ignore_errors=True)


def time_game(g, bins, local, n, out, opt, booted, state):
    """The timing runs of game g in time_order, each timed alone, from the state file state
    (None boots). A run phase 1 booted and held goes on from its stop (SIGCONT); one it booted
    that went on through its stop (beside other runs) is run again alone, and so is every run
    of a game phase 1 did not boot (booted holds none of its runs). When a held run did not
    load the state, every run of the game boots alone. Returns the runs per side and why the
    game booted (None when it loaded the state, or had none)."""
    mine = {k: f for k, f in booted.items() if k[0] == n}
    try:
        if state:
            for (_, side, _), f in mine.items():
                run = f.result()[0]
                o = load_outcome(open(os.path.join(run["dir"], "n.log"), errors="replace").read())
                if o != "loaded":
                    raise Refused(f"{side} refused the state ({o})")
        return time_runs(g, bins, local, n, out, opt, mine, state), None
    except Refused as e:
        why = str(e)
    say(f"timing {n}: every run boots alone, {why}")
    kill_held(mine)
    for side in ("base", "branch"):
        for d in glob.glob(os.path.join(out, "p2", f"{n}-{side}*")):
            os.rename(d, d + "-refused")
    return time_runs(g, bins, local, n, out, opt, {}, None), why


class Refused(Exception):
    """A timing run that did not load its state; the message says which side and why."""


def time_runs(g, bins, local, n, out, opt, booted, state):
    """time_game's runs; raises Refused when one did not load the state."""
    stop_at = pace_from(g) - 1
    out_c = {"base": [], "branch": []}
    for side, r in time_order(opt):
        f = booted.get((n, side, r))
        first = None
        if f:
            run, held = f.result()
            if held:
                os.kill(run["pid"], signal.SIGCONT)
            run["finished"] = True
            first = finish_run(run)["cpu"]
            if not held:
                say(f"timing {n}-{side}{r}: ran through vblank {stop_at} unheld, run again alone")
                first = None
        if first is None:
            first = time_alone(g, bins[side], local, n, side, os.path.join(out, "p2", f"{n}-{side}{r}-alone"), opt, state)
        out_c[side].append(time_run(g, bins[side], local, n, side, r, out, opt, first, state))
    return out_c


def time_alone(g, binary, local, n, side, run_dir, opt, state):
    """One timing run of game g booted alone, its CPU window; raises Refused when it did not
    load its state."""
    res = run_game(g, binary, local[f"{n}.iso"], local.get(f"{n}.seed"), run_dir, "time", opt, state)
    if state and res["state"] != "loaded":
        raise Refused(f"{side} refused the state ({res['state']})")
    return res["cpu"]


def time_run(g, binary, local, n, side, r, out, opt, first, state):
    """One timing run, first its held boot's CPU window; a run whose window saw other processes
    busy past the caps is run again (one fresh boot at a time), up to --noise-retries times, and
    the last one is kept (marked noisy) when none was quiet."""
    c = first
    for k in range(opt.noise_retries + 1):
        if k:
            d = os.path.join(out, "p2", f"{n}-{side}{r}-retry{k}")
            c = time_alone(g, binary, local, n, side, d, opt, state)
        if not c.get("frames"):
            say(f"timing {n}-{side}{r}: no window")
            return c
        c["noisy"] = not quiet(c, opt)
        say(f"timing {n}-{side}{r}: main {c['main_ms'] / c['frames']:.2f} ms/f, others busy: slot {c['slot_other']:.1f}%,"
            f" machine {c['machine_other']:.1f}%" + (" NOISY" if c["noisy"] else ""))
        if not c["noisy"]:
            break
    return c


def pace_from(g):
    return max(0, g["shots"][0] - PACE_LEAD)


def run_env(g, data, run_dir, mode):
    """The env a run of game g gets on top of the gate's own."""
    env = dict(PS_PRESS=g["press"], PS_DATA=data, PS_HEADLESS="1", SDL_AUDIODRIVER="dummy",
               PS_SHOT=",".join(map(str, g["shots"])), PS_FRAMES=str(g["frames"]),
               PS_PACE=str(g["pace"] if mode == "time" else 0), PS_SCALE="1")
    if mode == "gate":
        env.update(STATS="1", PS_STATS="1", PS_DUMP=os.path.join(run_dir, "dump"), PS_DUMP_HASH="1",
                   PS_DUMP_FROM=str(g["hash"]), PS_DUMP_EVERY=str(g["hash"]))
    else:
        env.update(STATS="0", PS_STATS="0", PS_PACE_FROM=str(pace_from(g)))
    return env


def run_game(g, binary, iso, seed, run_dir, mode, opt, state=None):
    """One run of game g; mode 'gate' (stats on, hash-frame hashes) or 'time' (PS_STATS=0, CPU window)."""
    return finish_run(start_run(g, binary, iso, seed, run_dir, mode, opt, state=state))


def start_run(g, binary, iso, seed, run_dir, mode, opt, stop_at=0, hold_s=0, state=None):
    """Starts one run of game g (see run_game) with its guard. With stop_at the run stops itself
    at that vblank (PS_STOP_AT, state T) until a SIGCONT, and its timeout and guard leave up to
    hold_s seconds of that out. With state (a state file's path) it loads that state at its
    first presented frame (PS_STATE=-1,1,<state>) and goes on from there."""
    os.makedirs(run_dir)
    data = os.path.join(run_dir, "data")
    if seed:
        shutil.copytree(seed, data, symlinks=True)
    else:
        os.makedirs(data)
    for blob in ("native", "learned-ee", "learned-iop"):
        for p in glob.glob(os.path.join(data, "discs", "*", f"{blob}.x64_sysv.bin")):
            os.remove(p)
    n = g["name"]
    if VUCAP:
        copy_tree_into(vucap_dir(n), data)
    conv = conv_dir(binary, n, iso, seed)
    conv_hit = conv is not None and os.path.isdir(conv)
    if conv_hit:
        copy_tree_into(conv, data)
    env = dict(os.environ, **run_env(g, data, run_dir, mode))
    if mode == "gate":
        os.makedirs(os.path.join(run_dir, "dump"))
    if stop_at > 0:
        env["PS_STOP_AT"] = str(stop_at)
    env.pop("PS_STATE", None)
    if state:
        env["PS_STATE"] = f"-1,1,{state}"
    argv = ["timeout", "-k", "15", str(RUN_TIMEOUT_S + hold_s), "taskset", "-c", SLOT, "systemd-run", "--user",
            "--scope", "-q", "-p", "MemoryMax=8G", "nice", "-n", "19", binary, iso]
    t0 = time.time()
    with open(os.path.join(run_dir, "n.log"), "w") as logf:
        p = subprocess.Popen(argv, cwd=run_dir, env=env, stdout=logf, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
    pid = child_pid(p.pid, binary)
    guard = None
    if pid:
        guard = subprocess.Popen([sys.executable, "-I", os.path.join(TOOL, "guard.py"), str(pid),
                                  os.path.join(run_dir, "guard.log"), g["gpu_cap"], str(opt.cpu_cap), "15",
                                  str(RUN_TIMEOUT_S), str(hold_s)], stdin=subprocess.DEVNULL)
    return {"g": g, "mode": mode, "dir": run_dir, "data": data, "p": p, "pid": pid, "guard": guard, "t0": t0,
            "state": state, "binary": binary, "conv": conv}


def proc_state(pid):
    """The state letter of /proc/PID/stat ('T' stopped, 'Z' ended), or None when it is gone."""
    try:
        return open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[0]
    except (OSError, IndexError):
        return None


def wait_stopped(run):
    """True once a run started with stop_at holds itself (state T); False when it ended first."""
    for _ in range(RUN_TIMEOUT_S * 10):
        state = proc_state(run["pid"]) if run["pid"] else None
        if state == "T":
            return True
        if state in (None, "Z", "X"):
            return False
        time.sleep(0.1)
    return False


def rss_mib(pid):
    try:
        for line in open(f"/proc/{pid}/status"):
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) >> 10
    except OSError:
        pass
    return 0


def finish_run(run):
    """Times (mode 'time') and waits out a started run, then reads its results."""
    g, run_dir, data, pid = run["g"], run["dir"], run["data"], run["pid"]
    res = {"run": os.path.basename(run_dir)}
    cpu, cpu_t = {}, None
    if pid and run["mode"] == "time":
        cpu_t = threading.Thread(target=cpu_window, args=(pid, run_dir, g["shots"][0], g["shots"][-1], cpu))
        cpu_t.start()
    guard_rc = run["guard"].wait() if run["guard"] else -1
    rc = run["p"].wait()
    if cpu_t:
        cpu_t.join()
    t0 = run["t0"]
    res.update(rc=rc, guard=guard_rc, wall_s=time.time() - t0, cpu=cpu)
    text = open(os.path.join(run_dir, "n.log"), errors="replace").read()
    res["fatal"] = len(re.findall(r"^.*(?:fatal|unmapped).*$", text, re.M))
    res["state"] = load_outcome(text) if run["state"] else None
    res["shots"] = sorted(int(os.path.basename(s)[5:-4]) for s in glob.glob(os.path.join(run_dir, "shot_*.ppm")))
    hashes = os.path.join(run_dir, "dump", "hashes.tsv")
    res["hashes"] = open(hashes).read() if os.path.exists(hashes) else None
    hwm = re.findall(r"hwm (\d+) MiB", open(os.path.join(run_dir, "guard.log")).read()) if pid else []
    res["hwm"] = max(map(int, hwm)) if hwm else None
    for key, blob in (("blob", "native"), ("learned", "learned-ee")):
        files = glob.glob(os.path.join(data, "discs", "*", f"{blob}.x64_sysv.bin"))
        res[key] = sum(os.path.getsize(f) for f in files) if files else None
        if key == "blob":
            # A blob copied from conv_dir keeps its older mtime: written before t0 = not converted.
            made = max(os.path.getmtime(f) for f in files) if files else None
            res["conv"] = None if made is None else "converted" if made >= t0 else "cached"
            res["convert_s"] = made - t0 if res["conv"] == "converted" else None
    if rc == 0 and run["conv"] and res["conv"] == "converted":
        conv_put(data, run["conv"])
    if rc == 0 and VUCAP_NEW and run["binary"] == VUCAP_BIN:
        vucap_offer(g["name"], data)
    shutil.rmtree(data)
    for p in glob.glob(os.path.join(run_dir, "dump", "*")):
        if not p.endswith("hashes.tsv"):
            os.remove(p) if os.path.isfile(p) else shutil.rmtree(p)
    say(f"run {res['run']}: rc {rc} guard {guard_rc} shots {len(res['shots'])} fatal {res['fatal']} blob {res['conv']} in {res['wall_s']:.0f}s"
        + (f", state {res['state']}" if res["state"] else ""))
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


def run_web(tree, out, local, keys):
    """Build the web player from the branch and play WEB_FRAMES vblanks of each disc of local.tsv's
    keys (web.disc, PS1; web.ps2disc, PS2) in headless Brave. One (key, ok, note) per key."""
    web = os.path.join(out, "web")
    argv = ["systemd-run", "--user", "--wait", "--collect", "--pipe", "--quiet", f"--working-directory={tree}",
            "-E", f"PATH={os.environ['PATH']}", "-E", f"HOME={os.environ['HOME']}", "-p", "MemoryMax=12G",
            "-p", "MemorySwapMax=0", "-p", f"AllowedCPUs={SLOT}", "bash", "web/build.sh", web]
    with open(os.path.join(out, "web-build.log"), "w") as f:
        rc = subprocess.run(argv, stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
    if rc != 0 or not os.path.exists(os.path.join(web, "play.wasm")):
        return [(k, False, f"web build rc {rc}") for k in keys]
    rows = []
    for k in keys:
        disc = local.get(k)
        ok, note = web_smoke(tree, os.path.join(out, k), web, disc, local.get("web.flags", "")) if disc else (False, f"no {k} in local.tsv")
        rows.append((k, ok, note))
    return rows


def web_smoke(tree, out, web, disc, flags):
    os.makedirs(out)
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
                              "--mute-audio", *flags.split(),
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
    # PS_FRAMES counts vblanks and ends the run with exit 0; r["frames"] counts presented frames,
    # which a PS2 game that drops frames or draws at 30 fps keeps below WEB_FRAMES (okami: 555).
    # Half of WEB_FRAMES still tells a player that froze from one that ran.
    done = r.get("done") or {}
    ok = done.get("code") == 0 and (r.get("frames") or 0) >= WEB_FRAMES // 2
    note = (f"{r.get('frames')} of {WEB_FRAMES} vblanks presented, exit {done.get('code')}, "
            f"errors {len(r.get('errors') or [])}")
    say(f"web smoke {os.path.basename(disc)}: {'ok' if ok else 'FAIL'}: {note}")
    return ok, note


def side_checks(tree, base, out, opt, local, files):
    out_rows = []
    if not files:
        say("checks: no file changed, so no tests, wasm checks or web smoke")
        return out_rows
    if opt.tests:
        ok, note = run_tests(tree, base, out, opt.test_jobs)
        out_rows.append(("tests/run.py --since base", note, ok))
        wasm = wasm_jobs(tree, base)
        if wasm:
            # A SKIP row, not a FAIL: the gate cannot run them, and says so rather than drop them unseen.
            out_rows.append(("tests/run.py wasm jobs", f"SKIP: {len(wasm)} need Node, which the gate does not use:"
                             f" {', '.join(wasm)}", True))
    if touches(files, CHECK_DIRS):
        for pkg, ok in run_wasm_checks(tree, out):
            out_rows.append((f"odin check {pkg} wasi_wasm32", "", ok))
    if opt.web is None:
        hit = {k for f in files for k in WEB_DISCS.get(f.split("/")[0], ())}
        keys = [k for k in ("web.ps2disc", "web.disc") if k in hit]
    else:
        keys = ["web.ps2disc", "web.disc"] if opt.web else []
    if keys:
        for k, ok, note in run_web(tree, out, local, keys):
            out_rows.append((f"web smoke (Brave, {k})", note, ok))
    return out_rows


def wasm_jobs(tree, base):
    """The labels of the wasm jobs tests/run.py --since base would run (the gate runs it with --no-wasm)."""
    p = subprocess.run([sys.executable, "-I", "tests/run.py", "--since", base, "--list"], cwd=tree,
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return [line for line in p.stdout.splitlines() if line.endswith("(wasm)")]


# Main

def main():
    games = read_games()
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("base", help="the git ref to compare against")
    ap.add_argument("branch", help="the git ref under test")
    ap.add_argument("games", nargs="*", help=f"games to run (default: {' '.join(games)})")
    ap.add_argument("--id", help="the run's dir name under tmp/gate (default: date, time and both short hashes)")
    ap.add_argument("--time", default="", metavar="GAMES",
                    help="phase 2 times these games, a comma list of games marked timing (default: none, no phase 2)")
    ap.add_argument("--repeats", type=int, default=2, help="base/branch pairs per timing game (0 skips phase 2)")
    ap.add_argument("--slot-other-max", type=float, default=2.0,
                    help="a timing run is noisy when other processes kept the slot's CPUs busier than this percent")
    ap.add_argument("--machine-other-max", type=float, default=5.0,
                    help="a timing run is noisy when other processes kept the whole machine busier than this percent")
    ap.add_argument("--noise-retries", type=int, default=2, help="times a noisy timing run is run again")
    ap.add_argument("--web", action=argparse.BooleanOptionalAction, default=None,
                    help="run the Brave smoke on both discs (default: by the changed top dirs, see WEB_DISCS)")
    ap.add_argument("--tests", action=argparse.BooleanOptionalAction, default=True, help="run tests/run.py --since BASE")
    ap.add_argument("--test-jobs", type=int, default=2, help="tests/run.py -j beside the game runs")
    ap.add_argument("--run-mib", type=int, default=2048, help="memory one game run is given when sizing phase 1")
    ap.add_argument("--cpu-cap", type=int, default=101,
                    help="the guard's cap on whole-machine CPU busy share (default off: the slot already bounds the runs)")
    ap.add_argument("--cache", action=argparse.BooleanOptionalAction, default=True,
                    help="reuse the base binary and base phase 1 results of tmp/gate/cache (--no-cache runs them"
                         " afresh, and stores the new ones)")
    ap.add_argument("--states", action=argparse.BooleanOptionalAction, default=True,
                    help="start each game whose row names a state frame from its save state (--no-states boots"
                         " every game)")
    ap.add_argument("--base-odin", metavar="PATH",
                    help="build the base (and its FLAT build) with this odin binary in place of PATH's, as for an"
                         " A/B of two toolchains; the branch and the side checks keep PATH's")
    ap.add_argument("--time-rows", metavar="FILE",
                    help="--time reads its games' rows from FILE (games.tsv's format; a press file name may be"
                         " an absolute path) in place of games.tsv, each game named as in local.tsv")
    opt = ap.parse_args()
    for name in opt.games:
        if name not in games:
            sys.exit(f"gate: no game {name} in games.tsv")
    names = opt.games or list(games)
    time_games = read_games(os.path.abspath(opt.time_rows)) if opt.time_rows else games
    timed = [t for t in opt.time.split(",") if t] if opt.repeats > 0 else []
    for name in timed:
        if name not in time_games:
            sys.exit(f"gate: --time: no game {name} in {opt.time_rows or 'games.tsv'}")
        if not time_games[name]["timing"]:
            sys.exit(f"gate: --time: {name} is not marked timing")
        # One state file per game: its two rows must save the same state.
        if name in names and any(games[name][k] != time_games[name][k] for k in ("state", "press", "shots")):
            sys.exit(f"gate: --time-rows: {name}'s state, press or shots differ from games.tsv's")
    repo = os.path.dirname(os.path.abspath(git("rev-parse", "--git-common-dir", cwd=TOOL)))
    local = read_local(repo)
    for name in names + timed:
        if f"{name}.iso" not in local:
            sys.exit(f"gate: no {name}.iso in local.tsv")
    branch_odin = shutil.which("odin") or sys.exit("gate: no odin on PATH")
    if opt.base_odin and not (os.path.isfile(opt.base_odin) and os.access(opt.base_odin, os.X_OK)):
        sys.exit(f"gate: --base-odin: {opt.base_odin} is not an executable file")
    odins = {"base": os.path.abspath(opt.base_odin) if opt.base_odin else branch_odin, "branch": branch_odin}
    cache = os.path.join(repo, "tmp", "gate", "cache")
    os.makedirs(cache, exist_ok=True)
    shas = {"base": git("rev-parse", "--verify", opt.base + "^{commit}"),
            "branch": git("rev-parse", "--verify", opt.branch + "^{commit}")}
    gid = opt.id or f"{time.strftime('%m%d-%H%M%S')}-{shas['base'][:7]}-{shas['branch'][:7]}"
    out = os.path.join(repo, "tmp", "gate", gid)
    os.makedirs(out)
    global log_file
    log_file = open(os.path.join(out, "gate.log"), "w")
    t_start = time.monotonic()
    say(f"gate {gid}: base {opt.base} {shas['base'][:7]}, branch {opt.branch} {shas['branch'][:7]}, games {' '.join(names)}"
        + (f", timing {' '.join(timed)}" if timed else ""))
    trees, booted = {}, {}
    global VUCAP, VUCAP_NEW, VUCAP_BIN
    VUCAP = os.path.join(repo, "tmp", "gate", "vucap")
    VUCAP_NEW = os.path.join(out, "vucap-new")
    VUCAP_BIN = os.path.join(out, "base", "play")
    try:
        for side in ("base", "branch"):
            trees[side] = os.path.join(out, f"src-{side}")
            git("worktree", "add", "--detach", "--quiet", trees[side], shas[side], cwd=repo)
        bins, built = {}, {}
        # The games that start from a state, each with the row its state is saved by.
        fmt = state_format(trees["base"])
        state_rows = {} if not opt.states or fmt is None else {
            n: (time_games[n] if n in timed else games[n]) for n in dict.fromkeys(names + timed)
            if (time_games[n] if n in timed else games[n])["state"] is not None}
        states = os.path.join(repo, "tmp", "gate", "states")
        os.makedirs(states, exist_ok=True)
        flat_bin = os.path.join(out, "flat", "play")
        need_flat = any(state_ready(g, n, local, fmt, states) is None for n, g in state_rows.items())
        # The builds at once in the slot (a cached base takes no build; the FLAT build of the
        # base only when a state is to be saved).
        with ThreadPoolExecutor(3) as build_pool:
            for side in ("base", "branch"):
                os.makedirs(os.path.join(out, side))
                bins[side] = os.path.join(out, side, "play")
                CONV[bins[side]] = (cache_dir(cache, shas[side], "conv", build_key(shas[side], odins[side]))
                                    if side == "base" and opt.cache else os.path.join(out, side, "conv"))
                args =(trees[side], bins[side], os.path.join(out, side, "build.log"), shas[side], local, odins[side])
                built[side] = (build_pool.submit(build_base, *args, cache, opt) if side == "base"
                               else build_pool.submit(build, *args))
            flat = done(False)
            if need_flat:
                os.makedirs(os.path.dirname(flat_bin))
                flat = build_pool.submit(build, trees["base"], flat_bin, os.path.join(out, "flat", "build.log"),
                                         shas["base"], local, odins["base"], ("-define:PS_FLAT=true",))
        for side in ("base", "branch"):
            if not built[side].result():
                say(f"GATE FAIL: the {side} build failed (see {out}/{side}/build.log)")
                write_result(out, gid, opt, shas, names, {}, [], {}, f"FAIL: {side} build failed", t_start)
                return 1
        t_build = time.monotonic() - t_start
        bkey = build_key(shas["base"], odins["base"])
        files = changed_files(trees["branch"], shas["base"])
        # The width is the slot's cpus, 2 per run, less the test jobs while the side checks
        # run; RAM bounds it as Lanes counts. Say what set it.
        full = max(1, slot_cpus() // 2)
        by_cpu = max(1, (slot_cpus() - (opt.test_jobs if opt.tests and files else 0)) // 2)
        budget = mem_available_mib() - RESERVE_MIB
        by_ram = max(1, budget // opt.run_mib)
        width = min(by_cpu, by_ram)
        limit = "cpus" if by_cpu <= by_ram else "RAM"
        # A binary older than PS_STOP_AT cannot hold: its game's runs then boot and are timed
        # one at a time in phase 2, both sides alike.
        no_hold = {b for b in set(bins.values()) if b'STOP_AT' not in open(b, 'rb').read()}
        if timed and no_hold:
            say(f"phase 2: {', '.join(sorted(no_hold))} has no PS_STOP_AT, runs boot one at a time")
        boots = [] if no_hold else [(n, side, r) for n in timed if pace_from(time_games[n]) > 1
                                     for side, r in time_order(opt)]
        pre_convert({n: games.get(n) or time_games[n] for n in dict.fromkeys(names + timed)},
                    bins, local, out, width, opt)
        say(f"phase 1: {2 * len(names)} runs and {len(boots)} timing boots, {width} at once, {min(full, by_ram)} after the"
            f" side checks (set by {limit}: cpus {by_cpu}, RAM {by_ram}); {len(files)} files changed")
        t1 = time.monotonic()
        # A held run waits out every phase 1 run, and in phase 2 every timing run with its
        # noise retries and a rerun alone, each up to RUN_TIMEOUT_S.
        hold_s = RUN_TIMEOUT_S * (2 * len(names) + len(boots) * (opt.noise_retries + 2))
        # Longest first; phase 1 runs and boots go unpaced, so the vblanks to the run's end or
        # stop stand in for its length.
        # A state there now starts its runs from its vblank; one still to save counts as a boot.
        ready = {n: state_ready(g, n, local, fmt, states) for n, g in state_rows.items()}
        start = {n: (st or {}).get("vblank") or 0 for n, st in ready.items()}
        tasks = [(games[n]["frames"] - start.get(n, 0), n, side, 0) for n in names for side in ("base", "branch")]
        tasks += [(pace_from(time_games[n]) - 1 - start.get(n, 0), n, side, r) for n, side, r in boots]
        tasks.sort(key=lambda t: -t[0])
        lanes = Lanes(width, budget, opt.run_mib)
        runs, dirs, hits = {}, {}, set()

        def submit_p1(n, side, state_f, skey, suffix=""):
            """A phase 1 run of game n, or the base's cached result for the state key skey ('boot'
            when it boots; None when its state is still to be saved, which no cache entry has)."""
            d = dirs[(n, side)] = os.path.join(out, "p1", f"{n}-{side}{suffix}")
            if side == "base" and opt.cache and skey:
                key = p1_key(bkey, games[n], local, n, opt, skey)
                hit = p1_cached(cache_dir(cache, shas["base"], "p1", key), d)
                if hit:
                    say(f"base p1 cached: {n} {key}")
                    hits.add(n)
                    return done(hit)
            if side == "base":
                hits.discard(n)
            return pool.submit(gate_task, lanes, state_f, games[n], bins[side], local[f"{n}.iso"],
                               local.get(f"{n}.seed"), d, "gate", opt)

        with ThreadPoolExecutor(1) as side_pool, ThreadPoolExecutor(max(1, len(state_rows))) as state_pool, \
                ThreadPoolExecutor(max(full, width, len(tasks))) as pool:
            side_f = side_pool.submit(side_checks, trees["branch"], shas["base"], out, opt, local, files)
            side_f.add_done_callback(lambda _: lanes.widen(min(full, by_ram)))
            state_fs = {n: state_pool.submit(ensure_state, g, n, local, fmt, states, flat, flat_bin, lanes, out)
                        for n, g in state_rows.items()}
            for length, n, side, r in tasks:
                if r:
                    g = time_games[n]
                    booted[(n, side, r)] = pool.submit(boot_task, lanes, state_fs.get(n), g, bins[side],
                                                       local[f"{n}.iso"], local.get(f"{n}.seed"),
                                                       os.path.join(out, "p2", f"{n}-{side}{r}"), opt,
                                                       pace_from(g) - 1, hold_s)
                    continue
                skey = state_cache_key(ready[n]) if ready.get(n) else ("boot" if n not in ready else None)
                runs[(n, side)] = submit_p1(n, side, state_fs.get(n), skey)
            results = {k: f.result() for k, f in runs.items()}
            # A state either side refused: both sides of that game boot, never one side alone.
            notes, refused = {}, []
            for n in names:
                st = state_fs[n].result() if n in state_fs else None
                notes[n] = state_note(games[n], opt, fmt, st, results[(n, "base")], results[(n, "branch")])
                if notes[n] and notes[n].startswith("booted: ") and st and "path" in st:
                    refused.append(n)
            for n in refused:
                say(f"phase 1 {n}: {notes[n]}; both sides boot")
                for side in ("base", "branch"):
                    runs[(n, side)] = submit_p1(n, side, None, "boot", "-boot")
            results.update({(n, side): runs[(n, side)].result() for n in refused for side in ("base", "branch")})
            for k in results:
                results[k]["dir"] = dirs[k]
            side_rows = side_f.result()
            for f in booted.values():
                f.result()
        held = sum(f.result()[1] for f in booted.values())
        if booted:
            say(f"phase 1: {held} of {len(booted)} timing boots held, RSS {lanes.held} MiB in all")
        t_p1 = time.monotonic() - t1
        for n in names:
            b = results[(n, "base")]
            # Only a clean base run is kept: a failure may be the machine's, not the build's.
            if n not in hits and b["rc"] == 0 and b["guard"] == 0:
                skey = state_cache_key(state_fs[n].result()) if b["state"] == "loaded" else "boot"
                shots = glob.glob(os.path.join(b["dir"], "shot_*.ppm"))
                cache_put(shots, cache_dir(cache, shas["base"], "p1", p1_key(bkey, games[n], local, n, opt, skey)),
                          {k: v for k, v in b.items() if k != "dir"})
        cache_prune(cache)
        per_game = {n: compare(games[n], results[(n, "base")], results[(n, "branch")]) for n in names}
        p1_ok = all(r[3] for rows in per_game.values() for r in rows) and all(r[2] for r in side_rows)
        timing, tnotes = {}, {}
        t2 = time.monotonic()
        if p1_ok and timed:
            slot_wait(local)
            say(f"phase 2: {len(timed)} games x {opt.repeats} pairs, one window at a time")
            for n in timed:
                st = state_fs[n].result() if n in state_fs else {}
                timing[n], why = time_game(time_games[n], bins, local, n, out, opt, booted, st.get("path"))
                v = 0 if why or "path" not in st else st["vblank"]
                tnotes[n] = (f"booted: {why}" if why else None,
                             f"from vblank {v} unpaced to {pace_from(time_games[n])}, paced to {time_games[n]['shots'][0]}")
        elif timed:
            say("phase 2 skipped: phase 1 did not pass")
        t_p2 = time.monotonic() - t2
        verdict = "PASS" if p1_ok else "FAIL"
        walls = {"build": t_build, "phase 1": t_p1, "phase 2": t_p2, "all": time.monotonic() - t_start}
        write_result(out, gid, opt, shas, names, per_game, side_rows, timing, verdict, t_start, results, walls,
                     notes, tnotes)
        return 0 if p1_ok else 1
    finally:
        kill_held(booted)
        vucap_promote()
        for tree in trees.values():
            subprocess.run(["git", "worktree", "remove", "--force", tree], cwd=repo, capture_output=True)


def per_frame(c, key):
    return c[key] / c["frames"] if c and c.get("frames") and key in c else None


def timing_rows(t):
    """The timing rows of one game's result table, from its runs per side."""
    L = []
    # ms/f: the least of the repeats per side (other load only ever adds time);
    # M instr/f: user-space instructions retired, near exact run to run, the mean.
    for key, label, scale, pick in (("main_ms", "main ms/f", 1, min), ("rest_ms", "rest ms/f", 1, min),
                                    ("main_ins", "main M instr/f", 1e6, None),
                                    ("rest_ins", "rest M instr/f", 1e6, None)):
        sides = []
        for side in ("base", "branch"):
            v = [per_frame(c, key) / scale for c in t[side] if per_frame(c, key) is not None]
            sides.append((pick(v) if pick else sum(v) / len(v)) if v else None)
        cells = " ; ".join(
            "/".join(f"{per_frame(c, key) / scale:.2f}{'*' if c.get('noisy') else ''}"
                     if per_frame(c, key) is not None else "-" for c in t[side])
            for side in ("base", "branch"))
        L.append(f"| {label} ({'least' if pick else 'mean'}; runs base ; branch) | {delta(*sides, digits=2)}"
                 f" | {cells} | |")
    if any(c.get("noisy") for s in t.values() for c in s):
        L.append("| (* a noisy run: no quiet one in its retries) | | | |")
    return L


def state_note(g, opt, fmt, st, b, r):
    """How game g's phase 1 runs started, for result.md: None when its row names no state, else
    'state: ...' when both sides loaded it and 'booted: ...' with the reason when they did not."""
    if g["state"] is None:
        return None
    if not opt.states:
        return "booted: --no-states"
    if fmt is None:
        return "booted: the base's core/state_file.odin names no STATE_FORMAT"
    if "path" not in st:
        return f"booted: no state ({st['why']})"
    why = [f"{side} refused the state ({x['state']})" for side, x in (("base", b), ("branch", r))
           if x["state"] != "loaded"]
    if why:
        return "booted: " + ", ".join(why)
    return f"state: {os.path.basename(st['path'])}, frame {st['frame']} (vblank {st['vblank']}), loaded by both sides"


def timing_notes(tn):
    """A timing game's rows on how its runs started (time_game's why) and its untimed warmup."""
    if not tn:
        return []
    booted, warmup = tn
    return ([f"| timing start | {booted} | | |"] if booted else []) + [f"| timing warmup (not timed) | {warmup} | | |"]


def write_result(out, gid, opt, shas, names, per_game, side_rows, timing, verdict, t_start, results=None, walls=None,
                 notes=None, tnotes=None):
    notes, tnotes = notes or {}, tnotes or {}
    L = [f"# gate {gid}", "", f"base {opt.base} {shas['base'][:7]}, branch {opt.branch} {shas['branch'][:7]}", ""]
    if opt.base_odin:
        L += [f"base built with {opt.base_odin} ({odin_version(opt.base_odin)}), branch with"
              f" {shutil.which('odin')} ({odin_version(shutil.which('odin'))})", ""]
    for n in names:
        if n not in per_game:
            continue
        b, r = results[(n, "base")], results[(n, "branch")]
        L += [f"## {n}", "", "| gate | base | branch | verdict |", "|---|---|---|---|"]
        if notes.get(n):
            L.append(f"| start | {notes[n]} | | |")
        L += [f"| {g} | {x} | {y} | {'PASS' if ok else 'FAIL'} |" for g, x, y, ok in per_game[n]]
        L += [f"| native blob bytes | {delta(b['blob'], r['blob'])} | | |",
              f"| learned EE bytes | {delta(b['learned'], r['learned'])} | | |",
              f"| RSS hwm MiB | {delta(b['hwm'], r['hwm'])} | | |",
              f"| convert s | {delta(b['convert_s'], r['convert_s'], digits=1)} | | |"]
        if n in timing:
            L += timing_notes(tnotes.get(n)) + timing_rows(timing[n])
        L.append("")
    for n in [n for n in timing if n not in per_game]:
        # A --time-rows game that phase 1 did not run.
        L += [f"## {n} (timing only)", "", "| gate | base | branch | verdict |", "|---|---|---|---|"]
        L += timing_notes(tnotes.get(n)) + timing_rows(timing[n]) + [""]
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
