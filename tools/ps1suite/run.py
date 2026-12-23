#!/usr/bin/env python3
"""Runs PS1 test programs with hardware-recorded expectations and scores them.

  run.py --play BIN --work DIR [--nugget SRC] [--ps1-tests SRC EXES]
         [--exe FILE...] [--filter TEXT] [--plain] [-j N] [--baseline FILE]

Every program goes on a disc image of its own (disc.py) with a SYSTEM.CNF,
as the BIOS boots a game, and runs headless and interpreted. README.md says
where the programs come from and what each suite's score means.

A nugget program passes when it prints its success line; a ps1-tests one is
scored by the lines of its psx.log that the run printed too, in order, and by
the pixels of its vram.png the run's VRAM matches.
"""
import argparse
import concurrent.futures as cf
import difflib
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import disc

DATA_TRACK = 150 * 6


def tty(log):
    out = []
    for line in log.splitlines():
        if line.startswith("[tty] "):
            out.append(re.sub(r"\x1b\[[0-9;]*m", "", line[6:]).rstrip())
        elif line == "[tty]":
            out.append("")
    return out


def run(args, name, exe, frames, stop=None, vram=False, files=None, audio=()):
    d = os.path.join(args.work, name.replace("/", "_"))
    os.makedirs(d + "/data", exist_ok=True)
    cue = disc.game(d + "/disc", open(exe, "rb").read(), files, audio=audio)
    env = dict(os.environ, PS_DATA=d + "/data", PS_HEADLESS="1", PS_FRAMES=str(frames), PS_PACE="0", PS_NATIVE="0",
               PS_LEARNED="0", PS_LEARN="0", PS_SW="1", PS_GPU="sw", PS_SCALE="1", PS_MCD=d + "/card1.mcd", PS_MCD2=d + "/card2.mcd")
    if args.plain:
        env["PS_PLAIN"] = "1"
    if vram:
        os.makedirs(d + "/dump", exist_ok=True)
        env.update(PS_DUMP=d + "/dump", PS_DUMP_EVERY="150", PS_DUMP_FROM=str(frames - frames % 150))
    with open(d + "/log", "wb") as f:
        try:
            code = subprocess.run([args.play, cue], env=env, cwd=d, stdout=f, stderr=f, timeout=args.timeout).returncode
        except subprocess.TimeoutExpired:
            code = -1
    log = open(d + "/log", encoding="latin-1").read()
    os.remove(d + "/disc.bin")
    return code, log, d


def fatal(log):
    m = [l for l in log.splitlines() if l.startswith("fatal:") and "BIOS A(3ah)" not in l]
    return m[-1][:140] if m else ""


# ------------------------------------------------------------------ nugget


def nugget_list(src):
    """name, exe and the success line of each suite run-emulator.sh runs."""
    text = open(src + "/tests/run-emulator.sh").read()
    cester = re.search(r"CESTER='(.*)'", text).group(1)
    for m in re.finditer(r'^    "([^";]+);([^;]+);[^;]*;([^;]*);', text, re.M):
        yield m.group(2), m.group(3).replace("$CESTER", cester)
    m = re.search(r"for s in (.*?); do\n    TESTS", text, re.S)
    for s in m.group(1).replace("\\\n", " ").split():
        yield "gpu/raster/%s/gpu-raster-%s" % (s, s), cester
    # Suites Redux itself skips that print a verdict all the same.
    for s in ("mdec/status/mdec-status", "spu/endx/spu-endx", "spu/endmute/spu-endmute", "spu/flag07/spu-flag07",
              "spu/revirq/spu-revirq", "spu/konlatch/spu-konlatch", "spu/offvoice/spu-offvoice",
              "spu/endredirect/spu-endredirect", "cpu/io-map/io-map", "cdrom/commands/cdrom-commands",
              "cdrom/reading/cdrom-reading", "cdrom/playback/cdrom-playback", "cdrom/errors/cdrom-errors",
              "sio/multitap/multitap"):
        yield s, cester


def nugget_disc():
    """What nugget's tests/cdrom/common/create-test-iso.lua makes, as far as
    the tests read it: data sectors that hold their MSF, and audio tracks."""
    silence = bytes(2352 * 75 * 4)
    return {"files": None, "audio": [silence] * 3}


def nugget(args, name, want):
    exe = "%s/tests/%s.ps-exe" % (args.nugget, name)
    if not os.path.exists(exe):
        return name, None, "not built"
    extra = nugget_disc() if name.startswith("cdrom/") else {}
    code, log, d = run(args, "nugget/" + name.split("/")[-1], exe, args.frames, **extra)
    out = tty(log)
    ok = any(re.search(want, l) for l in out)
    m = [re.search(r"Passing: (\d+) \| Failing: (\d+)", l) for l in out]
    m = [x for x in m if x]
    count = "%s of %d" % (m[-1].group(1), int(m[-1].group(1)) + int(m[-1].group(2))) if m else "no verdict"
    why = "" if ok else fatal(log) or ("timed out" if code == -1 else "frame limit" if "reached" in log else "")
    return name, ok, count + ("; " + why if why else "")


# --------------------------------------------------------------- ps1-tests


def png_rgb(path):
    r = subprocess.run(["python3", "-c", "import sys\nfrom PIL import Image\ni=Image.open(sys.argv[1]).convert('RGB')\n"
                        "sys.stdout.buffer.write(b'%d %d\\n'%i.size+i.tobytes())", path], capture_output=True)
    if r.returncode:
        return None
    head, px = r.stdout.split(b"\n", 1)
    w, h = map(int, head.split())
    return w, h, px


def ps1_test(args, name):
    src, exes = args.ps1_tests
    d = "%s/%s" % (src, os.path.dirname(name))
    base = os.path.basename(name)
    vram = [p for p in (d + "/vram.png", d + "/vram-%s.png" % ("24bit" if "24" in base else "15bit")) if os.path.exists(p)]
    want = open(d + "/psx.log", encoding="latin-1").read().splitlines() if os.path.exists(d + "/psx.log") else None
    if want is None and not vram:
        return name, None, "no recorded result"
    code, log, out = run(args, "ps1-tests/" + name, "%s/%s.exe" % (exes, name), args.frames, vram=bool(vram))
    note, ok = [], True
    if want is not None:
        want = [l.rstrip() for l in want if l.strip() and not l.startswith("ResetGraph")]
        got = [l for l in tty(log) if l.strip() and not l.startswith("ResetGraph")]
        same = sum(b.size for b in difflib.SequenceMatcher(None, want, got, autojunk=False).get_matching_blocks())
        note.append("%d of %d lines" % (same, len(want)))
        ok &= same == len(want)
    if vram:
        pics = sorted(f for f in os.listdir(out + "/dump") if f.startswith("vram_"))
        ref = png_rgb(vram[0])
        if not pics or not ref:
            note.append("no picture")
            ok = False
        else:
            raw = open(out + "/dump/" + pics[-1], "rb").read()
            head = re.match(rb"P6\s+(\d+)\s+(\d+)\s+255\s", raw)
            px = raw[head.end():]
            # 5 bits a channel, however the capture widened them.
            bad = sum(1 for i in range(0, len(px), 3) if any((px[i + c] >> 3) != (ref[2][i + c] >> 3) for c in range(3)))
            note.append("%d pixels off" % bad)
            ok &= bad == 0
    why = fatal(log) or ("timed out" if code == -1 else "")
    return name, ok, ", ".join(note) + ("; " + why if why else "")


def ps1_tests_list(exes):
    for root, _, names in os.walk(exes):
        for n in sorted(names):
            if n.endswith(".exe") and "tools" not in root:
                yield os.path.relpath(os.path.join(root, n), exes)[:-4]


# -------------------------------------------------------------------- main


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--play", required=True)
    p.add_argument("--work", required=True)
    p.add_argument("--nugget")
    p.add_argument("--ps1-tests", nargs=2, metavar=("SRC", "EXES"))
    p.add_argument("--exe", nargs="*", default=[], help="run these and print what they say")
    p.add_argument("--filter", default="")
    p.add_argument("--plain", action="store_true", help="start in the plain interpreter")
    p.add_argument("--frames", type=int, default=3000)
    p.add_argument("--timeout", type=int, default=150)
    p.add_argument("-j", type=int, default=2)
    p.add_argument("--baseline", help="a results file: fail on a test that passed there and no longer does")
    args = p.parse_args()
    args.play, args.work = os.path.abspath(args.play), os.path.abspath(args.work)
    jobs = []
    if args.nugget:
        jobs += [lambda n=n, w=w: nugget(args, n, w) for n, w in nugget_list(args.nugget) if args.filter in n]
    if args.ps1_tests:
        jobs += [lambda n=n: ps1_test(args, n) for n in ps1_tests_list(args.ps1_tests[1]) if args.filter in n]
    for e in args.exe:
        print("\n".join(tty(run(args, os.path.basename(e), e, args.frames)[1])))
    if not jobs:
        return 0
    results = {}
    with cf.ThreadPoolExecutor(args.j) as ex:
        for f in cf.as_completed([ex.submit(j) for j in jobs]):
            name, ok, note = f.result()
            results[name] = (ok, note)
    word = {True: "PASS", False: "FAIL", None: "skip"}
    os.makedirs(args.work, exist_ok=True)
    with open(args.work + "/results.tsv", "w") as f:
        for name, (ok, note) in sorted(results.items()):
            line = "%s\t%s\t%s" % (word[ok], name, note)
            print(line)
            f.write(line + "\n")
    n = [ok for ok, _ in results.values()]
    print("%d of %d pass, %d not scored" % (n.count(True), n.count(True) + n.count(False), n.count(None)))
    if args.baseline:
        was = [l.split("\t") for l in open(args.baseline) if l.startswith("PASS")]
        lost = [w[1] for w in was if w[1] in results and results[w[1]][0] is not True]
        for w in lost:
            print("LOST\t" + w)
        return 1 if lost else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
