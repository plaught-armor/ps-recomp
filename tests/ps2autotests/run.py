#!/usr/bin/env python3
"""Run ps2autotests (programs recorded on a real PS2) and compare the output.

From the repository root:
  python3 tests/ps2autotests/run.py [-j N] [--only TEXT] [--native] [--play BIN]
                                    [--wasm PLAY.WASM] [--diff] [--list FILE]

The programs are not in this repository: they are fetched once, at the commit
COMMIT, from https://github.com/unknownbrackets/ps2autotests (ISC licence;
they link ps2sdk code) into $PS2AUTOTESTS, or ~/.cache/ps-recomp/ps2autotests.

An .elf runs from a disc image made here, headless, by the player (--play, else
one built with -o:minimal), interpreted or, with --native, on native code; with
--wasm by that play.wasm under Node (tests/wasi/play.mjs), and --native then
converts for wasm32 first. An .irx runs by tests/ps2autotests/main.odin on the
IOP's interpreter, whatever the options.

One line per program: PASS, FAIL or KNOWN, its matching lines, and its name.
KNOWN are the programs of KNOWN below, which differ for the reason written
there; the exit code is 1 when any other program fails, or a KNOWN one matches
fewer lines than it says. --diff prints each difference.
"""
import argparse, difflib, os, shutil, struct, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
URL = "https://github.com/unknownbrackets/ps2autotests"
COMMIT = "97469ffbed8631277b94e28d01dabd702aa97ef3"
FRAMES = 600
TIMEOUT = 180

# Programs that do not match in full: (least lines matching, why).
_SLOT = "a branch or load in a branch's delay slot, which the manual forbids and no compiler emits"
KNOWN = {
	"cpu/ee/branch": (326, "with --native, one line too many: a jal into its own function whose target returns for the whole function comes back to the jal when native code called it"),
	"cpu/ee/branchdelay": (1, _SLOT),
	"cpu/ee_fpu/branchdelay": (1, _SLOT),
	"cpu/iop/branchdelay": (8, _SLOT),
	"cpu/iop/lsudelay": (8, "a register read in the slot after its own load gives the old value; compilers leave the slot free"),
	"cpu/ee_fpu/arithmetic": (289, "the last bit of a sum; all match with PS_FPU_EXACT=1, off by default for its cost"),
	"cpu/ee_fpu/muldiv": (342, "the last bit of a product; all match with PS_FPU_EXACT=1, off by default for its cost"),
	"cpu/ee_fpu/sqrt": (59, "RSQRT.S rounds in a way not known, one bit off in 7 lines"),
	"cpu/ee_fpu/fcr": (48, "FPU operations raise no flags in FCR31, which would cost on every one; nothing seen reads them"),
	"cpu/vu0_macro/transfer": (33, "what reads of the reserved control registers 19 and 24 give, and CTC2 to 31"),
	"dma/vif/intstall": (14, "a VIF stalled by an i-bit still takes up to 16 quadwords (8 for VIF0) into its FIFO; here it takes none until it goes on"),
	"vu/lower/efu": (204, "the last bits of some results: the order of the unit's steps is not known"),
	"vu/lower/fdivdelay": (326, "an upper operation that waits for an earlier one's result is not timed, so Q can land a pair early or late"),
}


def fetch():
	d = os.environ.get("PS2AUTOTESTS") or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "ps-recomp", "ps2autotests")
	if not os.path.isdir(os.path.join(d, "tests")):
		os.makedirs(d, exist_ok=True)
		for a in (["init", "-q"], ["fetch", "-q", "--depth", "1", URL, COMMIT], ["checkout", "-q", "FETCH_HEAD"]):
			subprocess.run(["git", "-C", d] + a, check=True)
	return os.path.join(d, "tests")


def iso(path, name, elf):
	"""A disc of SYSTEM.CNF and the program, ISO9660 as far as the player reads it."""
	S = 2048
	cnf = f"BOOT2 = cdrom0:\\{name};1\r\nVER = 1.00\r\nVMODE = NTSC\r\n".encode()
	files, lba, recs, body = [("SYSTEM.CNF;1", cnf), (name + ";1", elf)], 21, b"", b""

	def both32(v):
		return struct.pack("<I", v) + struct.pack(">I", v)

	def rec(n, at, size, d):
		r = bytes([0]) + both32(at) + both32(size) + bytes(7) + bytes([2 if d else 0, 0, 0]) + struct.pack("<H", 1) + struct.pack(">H", 1) + bytes([len(n)]) + n
		r += bytes((len(r) + 1) & 1)
		return bytes([len(r) + 1]) + r

	for n, b in files:
		recs += rec(n.encode(), lba, len(b), False)
		b += bytes(-len(b) % S)
		body += b
		lba += len(b) // S
	root = (rec(b"\0", 20, S, True) + rec(b"\1", 20, S, True) + recs).ljust(S, b"\0")
	pvd = bytearray(S)
	pvd[0:7] = b"\1CD001\1"
	pvd[8:40], pvd[40:72] = b"PLAYSTATION".ljust(32), b"AUTOTEST".ljust(32)
	pvd[80:88] = both32(lba)
	pvd[120:124] = pvd[124:128] = struct.pack("<H", 1) + struct.pack(">H", 1)
	pvd[128:132] = struct.pack("<H", S) + struct.pack(">H", S)
	pvd[156:190] = rec(b"\0", 20, S, True)
	with open(path, "wb") as f:
		f.write(bytes(16 * S) + pvd + b"\xffCD001\1".ljust(S, b"\0") + bytes(2 * S) + root + body)


def norm(s):
	s = s.replace("\r", "")
	i, j = s.find("-- TEST BEGIN"), s.find("-- TEST END")
	return [l.rstrip() for l in s[max(i, 0):j + 11 if j >= 0 else len(s)].strip().split("\n")]


def run(cmd, env, cwd, log):
	"""What cmd prints, up to the end marker: the programs then idle on."""
	with open(log, "wb") as err:
		p = subprocess.Popen(cmd, env=env, cwd=cwd, stdout=subprocess.PIPE, stderr=err)
		t = threading.Timer(TIMEOUT, p.kill)
		t.start()
		out = b""
		for line in p.stdout:
			out += line
			if b"-- TEST END" in line:
				break
		p.kill()
		p.wait()
		t.cancel()
	return out.decode("latin1")


def main():
	ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
	ap.add_argument("-j", type=int, default=max(1, (os.cpu_count() or 2) // 2))
	ap.add_argument("--only", default="")
	ap.add_argument("--native", action="store_true")
	ap.add_argument("--play")
	ap.add_argument("--wasm")
	ap.add_argument("--diff", action="store_true")
	ap.add_argument("--keep", help="keep each program's image, output and log in this directory")
	o = ap.parse_args()
	tests = fetch()
	names = sorted(os.path.relpath(os.path.join(d, f[:-9]), tests) for d, _, fs in os.walk(tests) for f in fs if f.endswith(".expected"))
	names = [n for n in names if o.only in n]
	tmp = os.path.abspath(o.keep) if o.keep else tempfile.mkdtemp(prefix="ps2autotests")
	os.makedirs(tmp, exist_ok=True)

	def build(pkg, out):
		subprocess.run(["odin", "build", pkg, "-collection:ps=.", "-o:minimal", "-out:" + out], cwd=ROOT, check=True)
		return out

	is_iop = {n: not os.path.exists(os.path.join(tests, n + ".elf")) for n in names}
	irx = build("tests/ps2autotests", os.path.join(tmp, "irx")) if any(is_iop.values()) else None
	play = o.play and os.path.abspath(o.play)
	if not play and not o.wasm and not all(is_iop.values()):
		play = build("play", os.path.join(tmp, "play"))

	def one(n):
		d = os.path.join(tmp, n.replace("/", "_"))
		shutil.rmtree(d, ignore_errors=True)
		os.makedirs(os.path.join(d, "data"))
		env = dict(os.environ, PS_DATA=d + "/data", PS_HEADLESS="1", PS_FRAMES=str(FRAMES), PS_NATIVE="1" if o.native else "0", PS_SW="1", PS_LEARN="0")
		log = d + "/log"
		if is_iop[n]:
			got = run([irx, os.path.join(tests, n + ".irx")], env, d, log)
		else:
			disc = d + "/disc.iso"
			iso(disc, "SLUS_999.99", open(os.path.join(tests, n + ".elf"), "rb").read())
			if o.wasm:
				node = ["node", os.path.join(ROOT, "tests/wasi/play.mjs"), os.path.abspath(o.wasm), d + "/w", disc, str(FRAMES)]
				del env["PS_DATA"]
				if o.native:
					subprocess.run(node, env=dict(env, PLAY_CONVERT="1"), cwd=d, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=TIMEOUT)
					env["PLAY_DATA"] = d + "/w/data"
				got = run(node, env, d, log)
			else:
				got = run([play, disc], env, d, log)
		open(d + "/out", "w").write(got)
		e, g = norm(open(os.path.join(tests, n + ".expected"), encoding="latin1").read()), norm(got)
		m = sum(b.size for b in difflib.SequenceMatcher(None, e, g, autojunk=False).get_matching_blocks())
		return n, e, g, m

	total, bad, passed, lines, matched = 0, 0, 0, 0, 0
	with ThreadPoolExecutor(o.j) as ex:
		for n, e, g, m in ex.map(one, names):
			ok = e == g
			known = KNOWN.get(n)
			word = "PASS" if ok else "KNOWN" if known and m >= known[0] else "FAIL"
			print(f"{word:5} {m:4}/{len(e):<4} {n}" + (f"  ({known[1]})" if word == "KNOWN" else ""), flush=True)
			if not ok and o.diff:
				print("\n".join(difflib.unified_diff(e, g, "recorded", "here", lineterm="", n=1)), flush=True)
			total, passed, bad = total + 1, passed + ok, bad + (word == "FAIL")
			lines, matched = lines + len(e), matched + m
	print(f"{passed} of {total} programs match, {matched} of {lines} lines")
	if not o.keep:
		shutil.rmtree(tmp)
	sys.exit(bad != 0)


if __name__ == "__main__":
	main()
