#+build !wasm32
// VU1 on a thread of its own: PS_VU1T=1, off by default.
//
// A VIF1 chain that cannot stop half way is copied whole when the EE starts
// it, and this thread runs it: the unpacking, the microprograms and the
// packets they kick, up to the GS's front end. The EE goes on meanwhile and
// waits where it could see the difference (cpu/par.odin says where), so the
// machine is in the same state at every EE instruction that looks, on every
// run, whatever the two threads' timing.
//
// What the EE sees at once of a chain run in place, it sees here too: the
// channel's registers are walked to their end and guest memory is read when
// the chain starts. The chain's end and its FINISHes fall at the VU1 time
// each had reached, as the hold has them (Hold): the thread says how far
// VU1's clock has come, and the EE never runs past that.
//
// A chain goes this way when nothing in it or around it could stall or
// interrupt: no i-bit, no unknown or cut code, the VIF and the GIF at rest,
// SIGNAL's interrupt masked. Any other runs in place, as all do with this off.
//
// Set aside: exact in every check it had, but too little gained. Work, ms a
// frame, without and with it, one run each on a shared x86-64 machine, -o:speed,
// GS drawing left out (tests/homebrew's discs; the last two are tris with
// made-up EE work added):
//
//	tris      4.69  4.68   the EE only waits for the picture: nothing overlaps
//	windward  1.95  1.70
//	tris + 8  5.76  5.40
//	tris + 24 4.59  4.39
//
// Whole runs went from 9% slower to 5% faster, mostly slower with software
// drawing. The chain's end or a FINISH may interrupt, so the EE never passes
// the cycle VU1 has reached: it waits some 400 times a frame and only its work
// inside VU1's busy time overlaps. To gain more the EE would have to run on
// while neither interrupt is enabled and learn what is due when it reads a
// register. That changes when things happen on every platform, for a gain
// guessed at 20 to 40% on the last two and none on tris: judged not worth it.
//
// Not checked: pictures under random delays, save states, rollback, the
// compute GS, arm64, a race detector.
package ps2_dma

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:sync"
import "core:thread"
import "core:time"
import "ps:core"
import cpu "../cpu"
import gif "../gif"
import gs "../gs"
import mem "../mem"
import vu "../vu"

// Bytes a chain must have to go to the thread: a wake costs more than less.
@(private = "file")
JOB_MIN :: 1024

// Looks before a wait sleeps.
@(private = "file")
SPINS :: 4000

// Every JOB_WINDOW jobs the EE compares what it waited with what the thread
// worked. A game that waits for nearly all of it gains nothing: its next
// JOB_REST chains run in place.
@(private = "file")
JOB_WINDOW :: 64
@(private = "file")
JOB_REST :: 1024

@(private = "file")
job: struct {
	th:       ^thread.Thread,
	words:    [dynamic]u8, // the chain's bytes, on the host's heap
	t0:       u64, // the EE cycle it started at
	vu0:      u32, // vu1.cycle then
	taken:    int, // FINISHes the EE has taken into the hold
	first:    bool, // the EE has seen what the chain did before any VU1 time
	new_frame: bool, // a vblank since the last job
	rest:     int, // chains to run in place yet
	jobs:     int, // in this window
	waited:   time.Duration, // in this window
	ran:      u64, // ns the thread worked in it
	_:        [64]u8,
	// The thread's, but go.
	fin:      [16]u32, // the VU1 time of each FINISH
	fin_n:    u32,
	fin_more: bool, // and more of them past those (Hold.more)
	reached:  u32, // VU1 time run: what comes before it is all told
	fin_now:  u32, // a FINISH came before any VU1 time
	worked:   u64, // ns this job took
	_:        [64]u8,
	go:       sync.Futex, // jobs started
	done:     u32, // jobs ended
	idle:     u32, // the thread sleeps, or is about to
	asked:    u32, // the EE sleeps, or is about to
	tick:     sync.Futex, // moved to wake the EE
}

// Counted for VU1T_STATS=1.
@(private = "file")
stats: struct {
	jobs, bytes, place, rests:             u64,
	place_why:                             [Why]u64,
	waits:                                 [Wait]u64,
	slept:                                 [Wait]time.Duration,
	worked:                                u64,
}

@(private = "file")
Why :: enum {Rest, State, Small, Code}
@(private = "file")
Wait :: enum {End, First, Ahead, Due}

@(private = "file")
delay_on: bool
@(private = "file")
delay_seed: [2]u64

vu1_thread_start :: proc() {
	if core.FLAT || core.env("VU1T") != "1" || !hold_on {return}
	if s := core.env("VU1T_DELAY"); s != "" {
		seed := strconv.parse_u64(s) or_else 1
		delay_on, delay_seed = true, {seed * 2 + 1, seed * 0x9e3779b97f4a7c15 | 1}
	}
	cpu.par_sync_hook = job_sync
	cpu.par_first_hook = job_first
	cpu.par_ahead_hook = job_ahead
	cpu.par_due_hook = job_due
	cpu.par_settle_hook = job_settle
	vu.vif1_ran_hook = job_reached
	job.words = make([dynamic]u8, 0, 1 << 20, runtime.heap_allocator())
	core.emu_heap_share()
	job.th = thread.create_and_start(job_thread)
	append(&core.snap_quiesce, proc() {cpu.par_sync()})
}

vu1_thread_print :: proc() {
	if job.th == nil || core.env("VU1T_STATS") != "1" {return}
	s := &stats
	fmt.eprintfln("vu1t: %d jobs, %d bytes, %.1f ms worked; %d chains in place %v, %d rests", s.jobs, s.bytes, f64(s.worked) / 1e6, s.place, s.place_why, s.rests)
	for w in Wait {fmt.eprintfln("vu1t: wait %v: %d, %.1f ms", w, s.waits[w], time.duration_milliseconds(s.slept[w]))}
}

// VU1T_DELAY=<seed>: stand still at random, for a test of the waits. who: 0
// the EE, 1 the thread.
@(private = "file")
delay :: proc(who: int) {
	if !delay_on {return}
	x := delay_seed[who]
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	delay_seed[who] = x
	switch x >> 32 & 31 {
	case 0: time.sleep(time.Duration(x & 0x3ffff)) // up to 0.26 ms
	case 1 ..< 6: for _ in 0 ..< x & 0xfff {intrinsics.cpu_relax()}
	}
}

// Start ch 1's chain, set up by dma_vif, on the thread. False: it runs in
// place, with nothing done.
@(private)
vu1_thread_take :: proc() -> bool {
	if job.th == nil {return false}
	why, ok := chain_take()
	if !ok {
		stats.place += 1
		stats.place_why[why] += 1
		return false
	}
	stats.jobs += 1
	stats.bytes += u64(len(job.words))
	job.t0, job.vu0 = cpu.state.cycles, vu.vu1.cycle
	job.taken, job.first = 0, false
	job.fin_n, job.fin_more, job.fin_now, job.reached = 0, false, 0, 0
	cpu.par_on = true
	cpu.par_next = cpu.state.next_event
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.par_next, job.t0)}
	intrinsics.atomic_add(&job.go, 1)
	if intrinsics.atomic_load(&job.idle) != 0 {sync.futex_signal(&job.go)}
	delay(0)
	return true
}

// Copy the chain, its registers walked on as vif_walk leaves them; or put
// them back.
@(private = "file")
chain_take :: proc() -> (why: Why, ok: bool) {
	if job.rest > 0 {
		job.rest -= 1
		return .Rest, false
	}
	if cpu.mod_depth > 0 || mem.gs_imr & 0x100 == 0 || !vu.vif1_at_rest() || !gif.gif_at_rest() {return .State, false}
	CH :: mem.DMA_VIF1
	OFFS :: [6]u32{0x00, 0x10, 0x20, 0x30, 0x40, 0x50}
	was: [6]u32
	for o, i in OFFS {was[i] = mem.dma_reg(CH, o)^}
	last := vif_last[CH]
	clear(&job.words)
	if chain_copy() {
		n := vu.vif1_scan(([^]u32)(raw_data(job.words))[:len(job.words) / 4])
		switch {
		case n < 0: why = .Code
		case n == 0 || len(job.words) < JOB_MIN: why = .Small
		case: return why, true
		}
	} else {why = .Code}
	for o, i in OFFS {mem.dma_reg(CH, o)^ = was[i]}
	vif_last[CH] = last
	return why, false
}

// vif_walk, with each span copied where that sends it.
@(private = "file")
chain_copy :: proc() -> bool {
	CH :: mem.DMA_VIF1
	chcr := mem.dma_reg(CH, 0x00)
	madr := mem.dma_reg(CH, 0x10)
	qwc := mem.dma_reg(CH, 0x20)
	tadr := mem.dma_reg(CH, 0x30)
	for _ in 0 ..< 1 << 20 {
		if n := qwc^ & 0xffff; n != 0 {
			append(&job.words, ..mem.ram_slice(mem.dma_addr(madr^), n * 16))
			madr^ += n * 16
			qwc^ -= n
		}
		if vif_last[CH] {return true}
		t := tadr^
		addr, n, id, last := src_tag(CH, t)
		madr^, qwc^, vif_last[CH] = addr, n, last
		if chcr^ & 0x40 == 0 {continue}
		switch id {
		case 1, 2, 5, 6, 7: // the tag's upper half and the data after it in one piece
			append(&job.words, ..mem.ram_slice(mem.dma_addr(t + 8), 8 + n * 16))
			if n != 0 {
				madr^ = t + 16 + n * 16
				qwc^ = 0
			}
		case: append(&job.words, ..mem.ram_slice(mem.dma_addr(t + 8), 8))
		}
	}
	return false
}

// ------------------------------------------------------------ the EE's side

// Wait until the job has ended, or with ahead until VU1 is past time x.
@(private = "file")
wait_for :: proc(w: Wait, ahead: bool, x: u32) {
	over :: #force_inline proc(ahead: bool, x: u32) -> bool {
		return intrinsics.atomic_load(&job.done) == u32(job.go) || ahead && intrinsics.atomic_load(&job.reached) > x
	}
	delay(0)
	if over(ahead, x) {return}
	stats.waits[w] += 1
	t := time.tick_now()
	for _ in 0 ..< SPINS {
		intrinsics.cpu_relax()
		if over(ahead, x) {break}
	}
	for !over(ahead, x) {
		v := intrinsics.atomic_load(&job.tick)
		intrinsics.atomic_store(&job.asked, 1) // seq_cst: pairs with tell
		if !over(ahead, x) {sync.futex_wait(&job.tick, u32(v))}
		intrinsics.atomic_store(&job.asked, 0)
	}
	d := time.tick_since(t)
	stats.slept[w] += d
	job.waited += d
}

// Take what the job has told so far into the machine: its FINISHes, and with
// it ended, the chain's end (vif_end).
@(private = "file")
job_take :: proc() {
	ended := intrinsics.atomic_load(&job.done) == u32(job.go)
	reached := intrinsics.atomic_load(&job.reached)
	n := int(intrinsics.atomic_load(&job.fin_n))
	if !job.first && (ended || reached > 0) {
		job.first = true
		if intrinsics.atomic_load(&job.fin_now) != 0 {gs.finish_raise()}
	}
	for ; job.taken < n; job.taken += 1 {
		at := job.t0 + u64(job.fin[job.taken])
		hold.fin[hold.fin_n] = at
		hold.fin_n += 1
		cpu.event_at(at)
	}
	if !ended {
		if !cpu.in_interrupt {cpu.state.next_event = min(cpu.par_next, job.t0 + u64(reached))}
		return
	}
	cpu.par_on = false
	if !cpu.in_interrupt {cpu.state.next_event = cpu.par_next}
	stats.worked += job.worked
	job.ran += job.worked
	job.jobs += 1
	if job.jobs == JOB_WINDOW {
		if u64(job.waited) > job.ran / 10 * 9 && !delay_on {
			job.rest = JOB_REST
			stats.rests += 1
		}
		job.jobs, job.waited, job.ran = 0, 0, 0
	}
	hold.more = job.fin_more
	// As vif_end at the cycle the chain started.
	if due := hold_at(); due == job.t0 {
		mem.dma_finish(mem.DMA_VIF1)
	} else {
		hold.due = due
		cpu.event_at(due)
	}
}

@(private = "file")
job_sync :: proc() {
	if cpu.prof_worker {return} // a fatal error of the job's own ends the program
	wait_for(.End, false, 0)
	job_take()
}

@(private = "file")
job_first :: proc() {
	if job.first {return}
	wait_for(.First, true, 0)
	job_take()
}

@(private = "file")
job_ahead :: proc() -> u64 {return job.t0 + u64(intrinsics.atomic_load(&job.reached))}

@(private = "file")
job_due :: proc(now: u64) -> bool {
	wait_for(.Due, true, u32(min(now - job.t0, u64(max(u32)))))
	job_take()
	return cpu.state.next_event <= now
}

@(private = "file")
job_settle :: proc() {
	for cpu.par_on && cpu.state.next_event < cpu.par_next {
		wait_for(.Ahead, true, u32(min(cpu.state.next_event - job.t0, u64(max(u32)))))
		job_take()
	}
}

// -------------------------------------------------------- the thread's side

// A FINISH of the job (finish_hold).
@(private)
job_finish :: proc() {
	at := vu.vu1.cycle - job.vu0
	if at == 0 {
		intrinsics.atomic_store(&job.fin_now, 1)
		return
	}
	if job.fin_n == len(job.fin) {
		job.fin_more = true
		return
	}
	job.fin[job.fin_n] = at
	intrinsics.atomic_store(&job.fin_n, job.fin_n + 1)
}

@(private = "file")
tell :: proc() {
	if intrinsics.atomic_load(&job.asked) != 0 {
		intrinsics.atomic_add(&job.tick, 1)
		sync.futex_signal(&job.tick)
	}
}

// A microprogram of the job has run (vu.vif1_ran_hook).
@(private = "file")
job_reached :: proc() {
	delay(1)
	intrinsics.atomic_store(&job.reached, vu.vu1.cycle - job.vu0)
	tell()
}

@(private = "file")
job_thread :: proc() {
	context.allocator = core.emu_allocator()
	core.perf_thread()
	defer core.perf_thread_end()
	cpu.prof_worker, cpu.prof_depth = true, 1 // its sections are no time of the EE's
	n: u32 = 0
	for {
		for _ in 0 ..< SPINS {
			if u32(intrinsics.atomic_load(&job.go)) != n {break}
			intrinsics.cpu_relax()
		}
		for u32(intrinsics.atomic_load(&job.go)) == n {
			intrinsics.atomic_store(&job.idle, 1) // seq_cst: pairs with vu1_thread_take
			if u32(intrinsics.atomic_load(&job.go)) == n {sync.futex_wait(&job.go, n)}
			intrinsics.atomic_store(&job.idle, 0)
		}
		n += 1
		delay(1)
		if job.new_frame {
			job.new_frame = false
			free_all(context.temp_allocator)
		}
		t := time.tick_now()
		vu.vif1_run(([^]u32)(raw_data(job.words))[:len(job.words) / 4])
		job.worked = u64(time.tick_since(t))
		delay(1)
		intrinsics.atomic_store(&job.done, n)
		tell()
	}
}

// The host's vblank, no job out: what the thread's temp arena holds is a
// frame's.
vu1_thread_vblank :: proc() {job.new_frame = true}
