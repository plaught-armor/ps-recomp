#!/usr/bin/env python3
"""Replay a recorded debug session (ps2/host/record.odin) under a given build and environment, and
print its over-budget frame census.

    tools/rec_replay.py <session dir> --iso <disc> [--bin <play binary>] [--env NAME=VALUE]...
                        [--window A,B] [--out <dir>] [--log-only]

The session dir is the one a "Debug play" run (or PS_DEBUG_DIR=<dir>) wrote: input.rec, frames.log,
settings.tsv, cards/. The replay runs headless and unpaced (PS_PACE=0) to the session's last vblank,
on the session's settings and cards, and writes its own frames.log into --out (default
<session dir>/replay-<time>), where its input.rec, a record of the replay, matches the session's.
--env sets more of the run's environment (a name without PS_ gets it). --log-only replays nothing
and prints the census of the session's own frames.log, timed as it was played.

The census: frames, the count over budget (work > 16.67 ms), the mean and maximum of each stage in
all frames and in those over budget, and the slowest over-budget frames. --window A,B keeps the
frames presented from vblank A to vblank B.
"""
import argparse
import os
import re
import subprocess
import sys
import time

BUDGET_MS = 1000 / 60
NUM = re.compile(r"(EE\+rest|RB|VU0|VU1|VIF|GIF|IPU|MIX|IOP|PRESENT|pace|gpu|slots|max|fence|read|screen|gst|work|vb) (-?[\d.]+)")
COLS = ["work", "gpu", "max", "wait_gpu", "gst", "own", "EE+rest", "VU1", "VIF", "GIF", "IOP"]
SLOWEST = 8


def session_end(rec):
    """The session's last vblank: its E entry, else its last entry's."""
    end = 0
    for line in open(rec, errors="replace"):
        f = line.split()
        if len(f) >= 2 and f[0] != "V" and f[1].isdigit():
            end = max(end, int(f[1]))
    return end


def frames(path):
    """The stats lines of a frames.log, one dict each."""
    for line in open(path, errors="replace"):
        if not line.startswith("stats: f "):
            continue
        d = {k: float(v) for k, v in NUM.findall(line)}
        d["f"] = int(line.split()[2])
        for k in ("gpu", "max", "fence", "read", "screen", "gst"):
            d.setdefault(k, 0.0)
        d["wait_gpu"] = d["fence"] + d["read"] + d["screen"]
        d["own"] = d["work"] - d["wait_gpu"] - d["gst"]
        yield d


def census(rows, title):
    over = [d for d in rows if d["work"] > BUDGET_MS]
    print(f"## {title}: {len(rows)} frames, {len(over)} over {BUDGET_MS:.2f} ms")
    for label, part in (("all", rows), ("over", over)):
        if not part:
            continue
        print(f"  {label} mean: " + "  ".join(f"{c} {sum(r[c] for r in part) / len(part):.2f}" for c in COLS))
        print(f"  {label} max:  " + "  ".join(f"{c} {max(r[c] for r in part):.2f}" for c in COLS))
    for d in sorted(over, key=lambda r: -r["work"])[:SLOWEST]:
        print("   f %d vb %d  " % (d["f"], d.get("vb", -1)) + "  ".join(f"{c} {d[c]:.2f}" for c in COLS))


def replay(args, session, rec):
    out = args.out or os.path.join(session, "replay-" + time.strftime("%Y%m%d-%H%M%S"))
    if os.path.exists(os.path.join(out, "input.rec")):
        sys.exit(f"rec_replay: {out} holds a record already")
    env = dict(os.environ, PS_REPLAY=rec, PS_DEBUG_DIR=out, PS_HEADLESS="1", PS_PACE="0",
               PS_FRAMES=str(session_end(rec)), PS_GPU_TS="-1", SDL_AUDIODRIVER="dummy")
    for kv in args.env:
        name, eq, value = kv.partition("=")
        if not eq:
            sys.exit(f"rec_replay: --env {kv} is not NAME=VALUE")
        env[name if name.startswith("PS_") else "PS_" + name] = value
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "run.log"), "w") as log:
        rc = subprocess.run([args.bin, args.iso], env=env, stdout=log, stderr=subprocess.STDOUT,
                            stdin=subprocess.DEVNULL).returncode
    if rc != 0:
        sys.exit(f"rec_replay: the replay exited {rc}; see {os.path.join(out, 'run.log')}")
    return os.path.join(out, "frames.log")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("session")
    ap.add_argument("--iso")
    ap.add_argument("--bin", default="play-bin")
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--window")
    ap.add_argument("--out")
    ap.add_argument("--log-only", action="store_true")
    args = ap.parse_args()
    session = os.path.abspath(args.session)
    rec = os.path.join(session, "input.rec")
    if not os.path.exists(rec):
        sys.exit(f"rec_replay: no {rec}")
    if args.log_only:
        log = os.path.join(session, "frames.log")
    elif not args.iso:
        sys.exit("rec_replay: --iso names the session's disc")
    else:
        log = replay(args, session, rec)
    rows = list(frames(log))
    title = log
    if args.window:
        a, _, b = args.window.partition(",")
        lo, hi = int(a), int(b)
        rows = [d for d in rows if lo <= d.get("vb", -1) <= hi]
        title += f" vblanks {lo}-{hi}"
    census(rows, title)


if __name__ == "__main__":
    main()
