// Loading code a run makes while it runs: the PS2's VU microprograms on a
// native build (midload_vu.odin), and a PS1 game's or a PS2 game's EE's
// learned functions (midload_learned.odin). This file is the policy they
// share; each job has only its own start and done steps.
//
// Once what the job loads from (the VU captures, the LEARN records) has
// stopped growing for MIDLOAD_FRAMES vblanks, the job starts making code
// from it as it is, and at a later vblank, the job done, the run loads what
// it made. A job with age (the EE's learned functions) also starts once
// what it loads from has grown for MIDLOAD_AGE vblanks, still growing.
// A slow run has fewer vblanks a second, and the code the interpreter runs
// till the load is what makes it slow, so neither wait is longer than its
// vblanks are at the console's own speed (MIDLOAD_QUIET_TIME,
// MIDLOAD_AGE_TIME). In a run that waits for its jobs only vblanks count, which
// keeps when a job starts the same from run to run; when the load comes depends on the job, except when the run
// waits for it at the vblank that starts it: with MIDLOAD_WAIT=1, and in a
// run whose output is compared with another's (DUMP, SHOT), so its dumps
// come out the same each time. Netplay and rollback runs (NET_PEER,
// SNAPTEST, RBTEST) never load mid-run: a peer's or a rewound frame must run
// the same code, and a wait mid-session would stall it. MIDLOAD=0 turns it
// off. The mode is said once at the start.
//
// One job of each kind is in flight at most, each counted on its own. One
// still running after MIDLOAD_DEADLINE is stopped, and a stopped or failed
// one counts as a failed load; one that cannot be stopped or waited for may
// still run, so none other of its kind starts.
package play

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "ps:core"

// The vblanks what a job loads from stays as it is before it starts. A
// wasm32 build waits less: on SO3 web, 20 left 530 VU starts to the
// interpreter against 60's 1634, for one more small conversion (WASM-VU).
MIDLOAD_FRAMES :: 20 when core.NATIVE_ARCH == core.NATIVE_ARCH_WASM32 else 60

// The vblanks a job whose Midload_Job.age is on waits, from the first growth
// after its last start, before it starts while what it loads from still
// grows. Cold gt4's race had 3112 of its 3160 EE records by vblank 2320,
// then a record or a few every 6 to 27 vblanks kept MIDLOAD_FRAMES from ever
// passing quiet until 2672, the interpreter running all the while; with
// 120 the job that takes them starts at 2350.
MIDLOAD_AGE :: 120

// The longest both waits are on the clock. Okami on a Pixel 8 Pro ran a new scene
// at 16% of its speed with its code and its VU's interpreted: 60 and 120 vblanks
// were 13 s of it, with the jobs' own time.
@(private = "file")
MIDLOAD_QUIET_TIME :: time.Second
@(private = "file")
MIDLOAD_AGE_TIME :: 2 * time.Second

// How long a job may take, as convert_store's would in a compat run
// (several minutes for the largest disc's whole conversion; a VU-only one
// takes seconds).
MIDLOAD_DEADLINE :: 5 * time.Minute

// How a job's start went.
@(private)
Midload_Start :: enum {
	Started,
	Not, // nothing to do, or a failure it said; a later vblank may start
	Off, // it never can (said); none other starts
}

// How a job stands at a poll.
@(private)
Midload_Poll :: enum {
	Running,
	Done, // ended, and what it made taken (loaded or not)
	More, // Done, and it left part of what it loads from for another job, which starts at the next vblank
	Failed, // ended without code to load (said)
	Lost, // cannot be waited for (said)
	Idle, // ended with nothing to do, or a failure it said, as a start's .Not: a later vblank may start
}

// A job: what it is called in the messages ("VU" and its "conversion"), and
// its steps. grown: a count that grows with what it loads from. poll: wait
// up to timeout for the job, taking what it made when it has ended. stop:
// end a running job (false: it may still run, said unless quit). cleanup:
// what it leaves (at quit, on a fatal error, after a stop). report: the
// quit line, given the failed loads. age: whether it also starts once it
// has grown MIDLOAD_AGE vblanks, quiet or not.
@(private)
Midload_Job :: struct {
	what, noun: string,
	age:        bool,
	grown:      proc() -> u64,
	start:      proc() -> Midload_Start,
	poll:       proc(timeout: time.Duration) -> Midload_Poll,
	stop:       proc(quit: bool) -> bool,
	cleanup:    proc(),
	report:     proc(fails: int),
}

// A job's state. One job of each kind may be in flight at once, so each
// has its own; vblanks counts for all.
@(private = "file")
Midload :: struct {
	job:     Midload_Job,
	wait:    bool, // MIDLOAD_WAIT=1, DUMP or SHOT
	running: bool,
	started: time.Tick, // when the job started
	stuck:   bool, // a job could not be stopped or waited for, or none can start: none other of its kind starts
	count:   u64, // job.grown() at the last vblank
	pending: bool, // grown since the last job started
	since:   u64, // the vblank it first grew after the last job started (or one left part for another)
	quiet:   int, // vblanks since it last grew
	grew:    time.Tick, // when it last grew
	from:    time.Tick, // since, on the clock
	grow:    bool, // COMMIT=test, MIDLOAD_GROW=1: grown() counts each vblank too (tests/play)
	again:   bool, // the last job left part for another: the next starts without waiting MIDLOAD_FRAMES
	fails:   int, // jobs that failed or were stopped
}

// The kinds of job a run can take on: a PS2 game's VU microprograms and its
// EE's learned functions.
@(private = "file")
MIDLOAD_JOBS :: 2

@(private = "file")
mls: [MIDLOAD_JOBS]Midload

@(private = "file")
n_mls: int

// The vblanks since boot, for the log.
@(private = "file")
ml_vblanks: u64

// Whether MIDLOAD=0 turns mid-run loading off.
@(private)
midload_off :: proc() -> bool {
	return core.env("MIDLOAD") == "0"
}

// Take on job for the run, unless netplay or rollback runs: false then,
// after a message, and the boot hooks nothing for it. Says the mode.
@(private)
midload_begin :: proc(job: Midload_Job) -> bool {
	for name in ([?]string{"NET_PEER", "SNAPTEST", "RBTEST"}) {
		if _, set := core.env_lookup(name); set {
			fmt.eprintfln("play: mid-run %s loading off (%s%s: netplay and rollback keep the %s code they start with)", job.what, core.ENV_PREFIX, name, job.what)
			return false
		}
	}
	assert(n_mls < MIDLOAD_JOBS, "play: more mid-run jobs than MIDLOAD_JOBS")
	why := ""
	for name in ([?]string{"MIDLOAD_WAIT", "DUMP", "SHOT"}) {
		v, set := core.env_lookup(name)
		if set && v != "" && (name != "MIDLOAD_WAIT" || v == "1") {
			why = name
			break
		}
	}
	mls[n_mls] = {job = job, wait = why != ""}
	when core.COMMIT == "test" {mls[n_mls].grow = core.env("MIDLOAD_GROW") == "1"}
	n_mls += 1
	if why != "" {
		fmt.eprintfln("play: mid-run %s loading on, each %s waited for (%s%s)", job.what, job.noun, core.ENV_PREFIX, why)
	} else {
		fmt.eprintfln("play: mid-run %s loading on, %ss in the background", job.what, job.noun)
	}
	core.fatal_cleanup = midload_cleanup
	return true
}

// Boot.vblank: for each job, take a finished one's code, then start one
// once what it loads from has been quiet MIDLOAD_FRAMES vblanks, or, for a
// job with age, has grown for MIDLOAD_AGE.
midload_vblank :: proc() {
	ml_vblanks += 1
	for &ml in mls[:n_mls] {midload_step(&ml)}
}

@(private = "file")
midload_step :: proc(ml: ^Midload) {
	if ml.stuck {return}
	if ml.running {midload_poll(ml, 0)}
	n := ml.job.grown()
	when core.COMMIT == "test" {if ml.grow {n += ml_vblanks}}
	if n != ml.count {
		ml.count = n
		ml.grew = time.tick_now()
		if !ml.pending {ml.since, ml.from = ml_vblanks, ml.grew}
		ml.pending = true
		ml.quiet = 0
	} else {
		ml.quiet += 1
	}
	quiet := ml.quiet >= MIDLOAD_FRAMES || (ml.again && ml.quiet > 0)
	aged := ml.job.age && ml_vblanks - ml.since >= MIDLOAD_AGE
	if !ml.pending || ml.running {return}
	if !ml.wait {
		quiet ||= time.tick_since(ml.grew) >= MIDLOAD_QUIET_TIME
		aged ||= ml.job.age && time.tick_since(ml.from) >= MIDLOAD_AGE_TIME
	}
	if !(quiet || aged) {return}
	ml.pending = false
	ml.again = false
	switch ml.job.start() {
	case .Started:
		ml.running = true
		ml.started = time.tick_now()
		if ml.wait {midload_poll(ml, MIDLOAD_DEADLINE)}
	case .Not:
	case .Off:
		ml.stuck = true
	}
}

// Boot.quit: stop the jobs still running, clean up after them, and say what
// was loaded.
midload_quit :: proc() {
	core.fatal_cleanup = nil
	for &ml in mls[:n_mls] {
		midload_end(&ml, true)
		ml.job.report(ml.fails)
	}
}

// midload_end of every job at a fatal error (core.fatal_cleanup).
@(private = "file")
midload_cleanup :: proc() {
	for &ml in mls[:n_mls] {midload_end(&ml, true)}
}

@(private = "file")
midload_end :: proc(ml: ^Midload, quit: bool) {
	if ml.running {midload_stop(ml, quit)}
	ml.job.cleanup()
}

// Poll the job for up to timeout; stop it when it has run past
// MIDLOAD_DEADLINE or cannot be waited for, a failed load.
@(private = "file")
midload_poll :: proc(ml: ^Midload, timeout: time.Duration) {
	switch state := ml.job.poll(timeout); state {
	case .Running:
		if time.tick_since(ml.started) < MIDLOAD_DEADLINE {return}
		fmt.eprintfln("play: mid-run %s %s took over %.0f s, stopped", ml.job.what, ml.job.noun, time.duration_seconds(MIDLOAD_DEADLINE))
	case .Done, .More:
		ml.running = false
		if state == .More {
			ml.pending = true
			ml.since, ml.from = ml_vblanks, time.tick_now()
			ml.again = true
		}
		fmt.eprintfln("play: mid-run %s %s done at vblank %d, %.1f s", ml.job.what, ml.job.noun, ml_vblanks, time.duration_seconds(time.tick_since(ml.started)))
		return
	case .Failed:
		ml.running = false
		ml.fails += 1
		return
	case .Idle:
		ml.running = false
		return
	case .Lost:
	}
	midload_end(ml, false)
	ml.fails += 1
}

// End the running job. One that may still run lets no other of its kind
// start (stuck).
@(private = "file")
midload_stop :: proc(ml: ^Midload, quit: bool) {
	ml.running = false
	if !ml.job.stop(quit) {ml.stuck = true}
}

// A job's temporary file in the temporary directory, named for its prefix
// (one per job, such as "ps-vu-") and this run's pid, with the extension
// ext: <prefix><pid>-<random><ext>. Allocated; false after a message, which
// names the job's step. midload_tmp_sweep removes the ones a run that ended
// left.
@(private)
midload_tmp :: proc(prefix, ext, step: string) -> (string, bool) {
	f, err := os.create_temp_file("", fmt.tprintf("%s%d-*%s", prefix, os.get_pid(), ext))
	if err != nil {
		fmt.eprintfln("play: mid-run %s: no temporary file: %v", step, err)
		return "", false
	}
	path := strings.clone(os.name(f))
	_ = os.close(f)
	return path, true
}

// Remove the temporary file at path^ (midload_tmp), if any, and forget it.
@(private)
midload_tmp_remove :: proc(path: ^string) {
	if path^ == "" {return}
	_ = os.remove(path^)
	delete(path^)
	path^ = ""
}

// Remove the temporary files with prefix of runs that have ended (killed,
// or a panic, before they removed theirs): those named for a pid no
// process has, last written before this run started.
@(private)
midload_tmp_sweep :: proc(prefix: string) {
	dir, err := os.temp_directory(context.temp_allocator)
	if err != nil {return}
	fis, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	start, self := time.now(), os.get_pid()
	for fi in fis {
		if !strings.has_prefix(fi.name, prefix) {continue}
		pid, _, _ := strings.partition(fi.name[len(prefix):], "-")
		n, ok := strconv.parse_int(pid, 10)
		if !ok || n == self || time.diff(fi.modification_time, start) <= 0 || !midload_pid_gone(n) {continue}
		_ = os.remove(fi.fullpath)
	}
}

// How a job's child that failed ended, for its message: "exit N", or
// "killed" when it did not exit. On Linux core:os reports a child killed by
// a signal as exited, with the signal's number as N.
@(private)
midload_ended :: proc(state: os.Process_State) -> string {
	if !state.exited {return "killed"}
	return fmt.tprintf("exit %d", state.exit_code)
}

// The start of a job's child (mode, such as "--convert-vu"), given its
// run's pid: on Linux it dies with the run, and false when the run has
// already ended. With COMMIT=test, MIDLOAD_FAIL=1 makes it fail, and
// MIDLOAD_CHILD_SLEEP=ms makes it wait that long once it dies with the run
// (tests/play).
midload_child :: proc(mode, parent: string) -> bool {
	when core.COMMIT == "test" {
		if core.env("MIDLOAD_FAIL") == "1" {
			fmt.eprintfln("play: %s: failing for %sMIDLOAD_FAIL=1", mode, core.ENV_PREFIX)
			return false
		}
	}
	pid, ok := strconv.parse_int(parent, 10)
	if !ok {
		fmt.eprintfln("play: %s: bad parent pid %s", mode, parent)
		return false
	}
	if !midload_die_with(pid) {
		fmt.eprintfln("play: %s: its run has ended", mode)
		return false
	}
	when core.COMMIT == "test" {
		if ms, set := strconv.parse_int(core.env("MIDLOAD_CHILD_SLEEP")); set {time.sleep(time.Duration(ms) * time.Millisecond)}
	}
	return true
}
