#!/usr/bin/env python3
"""Run the test suite of docs/testing.md (its first code block) in parallel.

From the repository root: python3 tests/run.py [-j N] [--since REF] [--only TEXT] [--no-wasm]

Each line of the block is one job. `odin run tests/X FLAGS [-- ARGS]` builds
tests/X with FLAGS to a binary of its own and runs it with ARGS from the
repository root, as `odin run` does; lines with the same build share one
binary. An `odin build ... -out:F.wasm` line is built the same way and runs at
its `node tests/X/run.mjs F.wasm` line. N jobs run at once (default: half the
CPUs this process may use), the longest first by the times of the last run
(kept in $XDG_CACHE_HOME/ps-recomp/test_times.tsv). Each job gets its own
TMPDIR; binaries, logs and temp dirs go to one temp dir, removed when every
job passes and kept (its path printed) when one fails.

One line per job as it ends, then a summary naming each failing job; the exit
code is 1 when any job fails.

--since REF runs only the jobs whose package imports (through `import "ps:..."`
and relative imports, transitively, generated test sources included) a package
changed since REF (`git diff --name-only REF`, the working tree included). A
changed file outside every Odin package, other than Markdown, runs every job.

--no-wasm drops the wasm jobs (their node line), for a machine that runs no Node.

Generated tests (vu_macro, vu_micro, ee_emit) write tests/X/cases in the tree:
run one runner per worktree at a time.
"""
import argparse, os, re, shlex, shutil, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor, as_completed

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TIMES = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "ps-recomp", "test_times.tsv")
LOG_TAIL = 30  # lines of a failing job's log printed


class Job:
	def __init__(self, label, pkg, build, run):
		self.label = label  # unique, also the key in TIMES
		self.pkg = pkg  # tests/X
		self.build = build  # odin build argv, without -out
		self.run = run  # argv; None marks where the binary goes
		self.secs, self.ok = 0.0, False


def parse_suite():
	"""The jobs of docs/testing.md's first code block, in its order."""
	text = open(os.path.join(ROOT, "docs/testing.md")).read().split("```")[1]
	jobs, wasm = [], {}
	for line in text.splitlines():
		a = shlex.split(line.split("#")[0])
		if len(a) < 3:
			continue
		if a[:2] == ["odin", "run"]:
			args = []
			if "--" in a:
				k = a.index("--")
				a, args = a[:k], a[k + 1:]
			build = ["odin", "build"] + [x for x in a[2:] if x != "-keep-executable"]
			jobs.append(Job(" ".join([a[2]] + short(a[3:]) + args), a[2], build, [None] + args))
		elif a[:2] == ["odin", "build"]:
			out = [x for x in a if x.startswith("-out:")]
			assert len(out) == 1, f"no single -out in {line!r}"
			wasm[out[0][5:]] = [x for x in a if not x.startswith("-out:")]
		elif a[0] == "node":
			build = wasm.pop(a[-1])  # the .wasm an earlier line built
			jobs.append(Job(" ".join([build[2]] + [x for x in short(build[3:]) if x.startswith("-define:")] + ["(wasm)"]), build[2], build, a[:-1] + [None]))
		else:
			sys.exit(f"tests/run.py: cannot read the suite line {line!r}")
	assert not wasm, f"wasm builds with no node line: {list(wasm)}"
	labels = [j.label for j in jobs]
	assert len(set(labels)) == len(labels), "two suite lines are the same"
	return jobs


def short(flags):
	"""A job label's flags: all but the -collection every line gives."""
	return [x for x in flags if x != "-collection:ps=."]


def odin_package(path):
	"""The repository-relative Odin package dir holding path (a file or dir), or None."""
	d = path if os.path.isdir(os.path.join(ROOT, path)) else os.path.dirname(path)
	for _ in range(16):
		full = os.path.join(ROOT, d)
		if os.path.isdir(full) and any(f.endswith(".odin") for f in os.listdir(full)):
			return d
		if d in ("", "."):
			return None
		d = os.path.dirname(d)
	return None


IMPORT = re.compile(r'import\s+(?:\w+\s+)?\\?"([^"\\]+)')


def imports(pkg, all_pkgs):
	"""Package dirs pkg imports directly, read from its .odin files (string literals included,
	so a generated test's imports count; "ps:a/%s" stands for every package under a/)."""
	out = set()
	full = os.path.join(ROOT, pkg)
	for f in sorted(os.listdir(full)):
		if not f.endswith(".odin"):
			continue
		for path in IMPORT.findall(open(os.path.join(full, f), errors="replace").read()):
			if ":" in path and not path.startswith("ps:"):
				continue  # core:, base:, vendor:, system:
			p = os.path.normpath(path[3:] if path.startswith("ps:") else os.path.join(pkg, path))
			if "%" in p:
				prefix = p.split("%")[0].rstrip("/")
				out |= {q for q in all_pkgs if q.startswith(prefix + "/")}
			else:
				out.add(p)
	return out


def package_closure(roots, all_pkgs):
	"""roots and every package they import, transitively."""
	seen, todo = set(), list(roots)
	for _ in range(100000):  # bounded: each package is visited once
		if not todo:
			return seen
		p = todo.pop()
		if p in seen or not os.path.isdir(os.path.join(ROOT, p)):
			continue
		seen.add(p)
		todo.extend(imports(p, all_pkgs) - seen)
	sys.exit("tests/run.py: import walk did not end")


def all_packages():
	out = set()
	for d, dirs, files in os.walk(ROOT):
		dirs[:] = [x for x in dirs if not x.startswith(".")]
		if any(f.endswith(".odin") for f in files):
			out.add(os.path.relpath(d, ROOT))
	return out


def select_since(jobs, ref):
	"""The jobs a change since ref can touch (see --since)."""
	r = subprocess.run(["git", "diff", "--name-only", ref], cwd=ROOT, capture_output=True, text=True)
	if r.returncode != 0:
		sys.exit(f"tests/run.py: git diff {ref}: {r.stderr.strip()}")
	changed = set()
	for f in r.stdout.split():
		pkg = odin_package(f)
		if pkg is None and f.endswith(".md"):
			continue
		if pkg is None:
			print(f"{f} is in no Odin package: every job runs")
			return jobs
		changed.add(pkg)
	pkgs = all_packages()
	closures = {}
	for j in jobs:
		if j.pkg not in closures:
			closures[j.pkg] = package_closure([j.pkg], pkgs)
	return [j for j in jobs if closures[j.pkg] & changed]


class Builds:
	"""One build per distinct build argv, shared by the jobs that need it."""

	def __init__(self, out):
		self.out, self.lock, self.done = out, threading.Lock(), {}

	def get(self, build, log):
		"""The binary of build and its exit code, building it now if no job has; log gets its output."""
		key = tuple(build)
		with self.lock:
			entry = self.done.get(key)
			mine = entry is None
			if mine:
				entry = self.done[key] = [threading.Event(), None, -1]
		if mine:
			ext = ".wasm" if any(x.startswith("-target:wasi") for x in build) else ""
			entry[1] = os.path.join(self.out, "bin", f"b{len(self.done)}_{os.path.basename(build[2])}{ext}")
			entry[2] = subprocess.run(build + [f"-out:{entry[1]}"], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT).returncode
			entry[0].set()
		else:
			entry[0].wait()
			log.write(f"(built by another job: {entry[1]}, rc {entry[2]})\n")
		return entry[1], entry[2]


def run_job(job, builds, out, n):
	t = time.monotonic()
	tmp = os.path.join(out, "tmp", str(n))
	os.makedirs(tmp)
	with open(os.path.join(out, "logs", f"{n}.log"), "w") as log:
		log.write(f"$ {job.label}\n")
		log.flush()
		binary, rc = builds.get(job.build, log)
		if rc == 0:
			argv = [binary if x is None else x for x in job.run]
			log.flush()
			rc = subprocess.run(argv, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, env=dict(os.environ, TMPDIR=tmp)).returncode
		log.write(f"\nexit {rc}\n")
	job.secs, job.ok = time.monotonic() - t, rc == 0
	return job


def load_times():
	try:
		return {l.split("\t")[1].rstrip("\n"): float(l.split("\t")[0]) for l in open(TIMES)}
	except (OSError, ValueError, IndexError):
		return {}


def save_times(jobs):
	times = load_times()
	times.update({j.label: j.secs for j in jobs if j.ok})
	os.makedirs(os.path.dirname(TIMES), exist_ok=True)
	with open(TIMES, "w") as f:
		for label, s in sorted(times.items()):
			f.write(f"{s:.1f}\t{label}\n")


def cpus():
	"""The CPUs this process may run on; all of them where the OS cannot say (macOS, Windows)."""
	if hasattr(os, "sched_getaffinity"):
		return len(os.sched_getaffinity(0))
	return os.cpu_count() or 1


def main():
	ap = argparse.ArgumentParser(description="Run docs/testing.md's suite in parallel.")
	ap.add_argument("-j", type=int, default=max(1, cpus() // 2), help="jobs at once")
	ap.add_argument("--since", help="only jobs a change since this git ref can touch")
	ap.add_argument("--only", action="append", default=[], help="only jobs whose line holds this text (repeatable)")
	ap.add_argument("--no-wasm", action="store_true", help="drop the wasm jobs, which run under Node")
	ap.add_argument("--list", action="store_true", help="print the jobs chosen and run none")
	opt = ap.parse_args()
	jobs = parse_suite()
	if opt.since:
		jobs = select_since(jobs, opt.since)
	if opt.no_wasm:
		jobs = [j for j in jobs if j.run[0] != "node"]
	if opt.only:
		jobs = [j for j in jobs if any(o in j.label for o in opt.only)]
	if not jobs:
		print("no jobs to run")
		return 0
	if opt.list:
		for j in jobs:
			print(j.label)
		return 0
	times = load_times()
	order = sorted(jobs, key=lambda j: -times.get(j.label, 1e9))  # unknown first, then longest first
	out = tempfile.mkdtemp(prefix="ps_tests_")
	os.makedirs(os.path.join(out, "bin"))
	os.makedirs(os.path.join(out, "logs"))
	builds, t0 = Builds(out), time.monotonic()
	print(f"{len(jobs)} jobs, {opt.j} at once", flush=True)
	with ThreadPoolExecutor(opt.j) as pool:
		futures = [pool.submit(run_job, j, builds, out, n) for n, j in enumerate(order)]
		for f in as_completed(futures):
			j = f.result()
			print(f"{'ok  ' if j.ok else 'FAIL'} {j.secs:6.1f}s  {j.label}", flush=True)
			if not j.ok:
				print_tail(out, order.index(j))
	fails = [j for j in jobs if not j.ok]
	save_times(jobs)
	wall = time.monotonic() - t0
	if fails:
		print(f"{len(fails)} of {len(jobs)} FAIL in {wall:.1f}s (logs: {out}/logs):")
		for j in fails:
			print(f"  FAIL {j.label}")
		return 1
	shutil.rmtree(out)
	print(f"all {len(jobs)} ok in {wall:.1f}s")
	return 0


def print_tail(out, n):
	lines = open(os.path.join(out, "logs", f"{n}.log"), errors="replace").read().splitlines()
	for l in lines[-LOG_TAIL:]:
		print(f"    | {l}")


if __name__ == "__main__":
	sys.exit(main())
