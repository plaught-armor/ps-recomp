// The R3000 interpreter of a FLAT build (core/flat.odin), for the PS1's CPU
// and the IOP. It does what interp_loop and call do, with the same
// execution, charges, events checks, dispatch order and counts, but keeps
// the call chain as data (Flat_Ctx) instead of in host frames: a call pushes
// a record and goes on at its target, and the end of a run pops it.
//
// A record is one call that has not returned, as one host frame of call is
// in the recursive model:
//   - a guest run's (kind Base, Call, Tail, Jump or Task), whose code runs at
//     Flat_Ctx.pc while it is on top;
//   - a host callee's (host set): a fixed or overlay function, a BIOS vector
//     or an HLE stub. It returns when the loop gets control back with the
//     record on top;
//   - a continuation's (kind Cont): host code that called guest code and
//     goes on after it returns, kept as plain data (Flat_Host) and run in
//     steps by flat_step. A host callee that would call guest code and then
//     wait pushes one instead (the IOP's rpc_loop, the PS1's mod thunks).
//
// The owner of a set of runs (the PS1's BIOS threads, the IOP's scheduler)
// runs one with flat_run until it ends or something stops it (flat_block:
// a thread switch, a wait), then picks the next. A guest call the host makes
// itself (call, from host code) runs nested: to its end, and a stop inside
// it is fatal, but for one switch: the owner may hold a run that is in native
// code, host frames and all, and run others until it is that one's turn
// again (flat_hold).
package psx_cpu

@(require) import "core:fmt" // used only under FLAT

@(require) import "core:strings" // used only under FLAT

@(require) import "base:runtime" // used only under FLAT

import "ps:core"

// Shadow stack records a run starts with; it grows by doubling up to
// FLAT_DEPTH_MAX, past which guest recursion is fatal.
FLAT_DEPTH_MIN :: 64
FLAT_DEPTH_MAX :: 32768
// frame_ret of a run whose callers have no record, and the ret of its first
// (flat_start_at): no code returns to it.
FLAT_OPEN :: 0xffffffff
// Continuations one run can hold at once.
FLAT_HOST :: 4
// Words of a continuation's state.
FLAT_HOST_WORDS :: 48
// Guest calls from host code nested inside one another, above each hold: a
// port's hooks nest one for each hooked function open.
FLAT_NEST :: 32
// Runs held at once (flat_hold). It bounds the host frames' count, not
// their bytes: they share one host stack.
FLAT_HOLDS :: 16

Flat_Kind :: enum u8 {
	Base, // the run's first call (flat_start): its return ends the run
	Call, // jal, jalr, a linking regimm branch: the caller goes on at ret
	Tail, // goto_target's tail call: its return ends the caller's run too, but one to ret (goto_link; 0 once it made a call that never returns, flat_enter)
	Jump, // jump's tail call at a run's first word, counted in tail_depth
	Cont, // a continuation, x.host[slot]
	Task, // a game task's first call (task_switch made the task): its return to its own entry calls it again, as task_run does; any other is fatal
}

// Where flat_enter looks for a callee: every table, as call does; all but
// the fixed table, as call_slow does; or none, as call_guest does (learned
// code, else the interpreter).
Flat_Lookup :: enum u8 {
	All,
	Slow,
	Guest,
}

Flat_Frame :: struct {
	ret:   u32, // where the caller goes on (Call; Tail, 0 none)
	start: u32, // the caller run's first word
	outer: u32, // frame_ret before the call, put back as it returns
	sp:    u32, // the caller's $sp at the call (a `jr $ra` unwinding to it, flat_unwind)
	kind:  Flat_Kind,
	host:  bool, // the callee is host code
	// Cont: its index in Flat_Ctx.host. Else the callee's LEARN run
	// (core.learn_handle), 0 none: ended as the record pops.
	slot:  u16,
}

// A continuation: what host code needs to go on after the guest code it
// called returns. tag and the words mean what its owner (flat_step) says.
Flat_Host :: struct {
	tag: u32,
	w:   [FLAT_HOST_WORDS]u32,
}

Flat_Ctx :: struct {
	pc:      u32,
	// The running run's first word.
	start:   u32,
	// Instructions run since the last charge.
	pending: u64,
	depth:   u32,
	// The run's first call (to pc) is owed: flat_start set it up.
	enter:   bool,
	// goto_target(pc) is owed: the events check before it stopped the run.
	goto_owed: bool,
	// It is a conditional branch's (goto_target's own).
	goto_own:  bool,
	// The word after the owed jump's delay slot (goto_link).
	goto_next: u32,
	ended:   bool,
	hosts:   u32,
	host:    [FLAT_HOST]Flat_Host,
	// frame_ret and tail_depth while the run is stopped: each thread's run
	// has its own, as each has its own records.
	frame_ret:  u32,
	tail_depth: int,
	// The records are a game task's that task_switch made: its first call
	// is .Task, and they are at most TASK_DEPTH_MAX. The run's own, and
	// those of the tasks suspended on it, are in task_switch's table.
	task:    bool,
	// Records, innermost last; len is the capacity, emu heap.
	frames:  []Flat_Frame,
}

// The interpreter: under FLAT only, so a default build carries none of it.
when core.FLAT {
	// Set by flat_block: the run on top stops at the next point it can.
	flat_stop: bool
	// The run the loop is on, nil outside one.
	flat_cur: ^Flat_Ctx
	// The run flat_run is on, the one under the nested runs open (flat_cur
	// in none): a BIOS thread's, whose records a game task switch swaps.
	flat_own: ^Flat_Ctx
	// Steps the continuation h on top of x (the owner's: the IOP's, the PS1's mod_flat_step).
	flat_step: proc(x: ^Flat_Ctx, h: ^Flat_Host)
	// Calls returned by `jr`, those whose target was not the call's return
	// address (the run went on at the call's, as the recursive model does),
	// and the deepest shadow stack.
	flat_returns, flat_mismatch: u64
	flat_max_depth: u32
	// Stops put off until native code or a nested run returned (the IOP's
	// budget, th_budget, and flat_stop_soon), each counted once (flat_put_off).
	flat_late: u64
	// Thread switches a stopped run owed that its owner dropped: by the time
	// the run stopped, the guest had named the running thread again.
	flat_switches_dropped: u64
	@(private = "file")
	flat_late_owed: bool // the running run has one put off, counted
	// flat_stop_soon's stop waits for the run to be one that can stop
	// (flat_settle takes it).
	@(private = "file")
	flat_stop_owed: bool
	// LEARN notes the runs of this flat_run (learn_on as it began): its
	// loop is the one that fetches into them (flat_loop's learn).
	@(private = "file")
	flat_learning: bool
	// What a standalone native blob leaves to the interpreter (its
	// interp list and the known thread switches; psx load_native): a run
	// from one of these entries, or inside one of these ranges, is not
	// noted, as a default build runs that code native and notes none of it.
	flat_interp: []core.Native_Interp

	@(private = "file")
	flat_nest: [FLAT_NEST * (FLAT_HOLDS + 1)]Flat_Ctx
	@(private = "file")
	flat_nest_depth: int
	// Fixed, overlay or learned functions running: native code, whose host
	// frames a stop would leave running on.
	@(private = "file")
	flat_native: int
	// The entries of the native functions flat_enter and flat_call_native
	// run now, outermost first (the first FLAT_NAMED of flat_native; 0 for
	// one flat_call_native names none), which flat_block's fatal names.
	// Native code's own calls to native code do not pass here.
	@(private = "file")
	flat_native_at: [FLAT_NAMED]u32
	// The runs held (flat_hold), and the nested runs open below the last:
	// those above are the runs' that run meanwhile.
	@(private = "file")
	flat_held: int
	@(private = "file")
	flat_nest_base: int
	// Runs held, and those of them gone on (flat_resume).
	flat_holds, flat_resumes: u64
	// Called with the native entries running (those not 0, outermost
	// first; flat_native_named) when a switch was made under them: just
	// before flat_block's fatal, and when a game task's switch holds the run
	// (task_go). Nil none. Play keeps them for the runs after to leave to the
	// interpreter (core.known_switches). Each names at least the outermost
	// native function; one it reached through native code alone is named
	// once that one is interpreted.
	flat_native_switched: proc(entries: []u32)
	@(private = "file")
	flat_dummy: Interp
	// Set while call runs a callee for host code, so a mod thunk it reaches
	// runs its chain nested; clear when flat_enter reached the thunk from a
	// flat run's guest code (mod_enter). Exec and LoadExec run the new
	// executable through call, so all of it runs with this set: its hooks
	// all run nested, and a stop inside one is fatal.
	flat_host_call: bool

	// Set up x to run the guest function at entry from the start, as call does
	// (the call itself is made once x runs). Its shadow stack is kept.
	flat_start :: proc(x: ^Flat_Ctx, entry: u32) {
		x.pc = entry
		x.start = 0
		x.pending = 0
		x.depth = 0
		x.hosts = 0
		x.enter = true
		x.goto_owed = false
		x.ended = false
		x.frame_ret, x.tail_depth = 0, 0
		x.task = false
	}

	// Set up x to go on at pc, in the middle of code whose callers have no
	// record (a state's, psx/state.odin): the guest's own stack and $ra are
	// all there is of them, so a return past the first record is the jump it
	// is on the console, to code interpreted from there on.
	flat_start_at :: proc(x: ^Flat_Ctx, pc: u32) {
		flat_start(x, pc)
		x.enter = false
		if len(x.frames) == 0 {flat_grow(x)}
		x.frames[0] = {ret = FLAT_OPEN, kind = .Base}
		x.depth = 1
		x.start, x.frame_ret = pc, FLAT_OPEN
		// A function's entry or a BIOS vector: enter it.
		x.goto_owed, x.goto_next = true, 0
	}

	// Where run x, stopped, goes on, for flat_start_at. link: its thread's
	// $ra, where the host callee that stopped it returns.
	flat_stopped_at :: proc(x: ^Flat_Ctx, link: u32) -> u32 {
		if x.enter || x.goto_owed || x.depth == 0 || !x.frames[x.depth - 1].host {return x.pc}
		return link
	}

	// Why no state can be taken in the running code; "" when one can. Native
	// code and what it called can be dropped (flat_start_at); host code that
	// called guest code cannot, nor a run held.
	flat_unsaved :: proc() -> string {
		switch {
		case callbacks > 0: return "the game's handler runs"
		case flat_held > 0 || task_holding(): return "a thread is held inside converted code"
		case mod_depth > 0 || mod_inner != nil: return "a mod's code runs"
		case flat_own == nil: return "no code runs"
		case flat_own.hosts > 0: return "a call of the game's waits"
		}
		return ""
	}

	// Let go of x's shadow stack.
	flat_free :: proc(x: ^Flat_Ctx) {
		// The runs still on x never return: each is written as .Open and
		// its LEARN frame is free again. Record i's callee began at the
		// start the next record saved, the top one's at x.start.
		for i in 0 ..< x.depth {
			f := x.frames[i]
			if f.host || f.kind == .Cont {continue}
			entry := i + 1 < x.depth ? x.frames[i + 1].start : x.start
			if lf := core.learn_frame(f.slot, entry); lf != nil {core.learn_cut(lf)}
		}
		delete(x.frames, flat_allocator())
		x.frames = nil
	}

	// Run x until it ends (true) or stops (false). Not inside another run.
	flat_run :: proc(x: ^Flat_Ctx) -> bool {
		if flat_cur != nil {fatal("a flat run started inside another")}
		flat_cur = x
		// A run inside a hold (task_go) puts the held one's back at its end.
		outer_own := flat_own
		flat_own = x
		outer_ret, outer_tail := frame_ret, tail_depth
		frame_ret, tail_depth = x.frame_ret, x.tail_depth
		flat_learning = core.learn_on(learn_cpu)
		if flat_learning {flat_loop(x, true)} else {flat_loop(x, false)}
		x.frame_ret, x.tail_depth = frame_ret, tail_depth
		frame_ret, tail_depth = outer_ret, outer_tail
		flat_cur, flat_own = nil, outer_own
		flat_stop = false
		flat_stop_owed = false
		flat_late_owed = false
		return x.ended
	}

	// A stop the running run cannot take now (flat_can_stop) is put off: the
	// clock stays past it, so each events check until it lands asks again.
	// Counted once a run.
	flat_put_off :: proc() {
		if flat_late_owed {return}
		flat_late_owed = true
		flat_late += 1
	}

	// interp_run under FLAT: call ran its checks and dispatch, and the code at
	// addr is interpreted. Run it to its end on a run of its own.
	flat_nested :: proc(addr: u32) {
		if flat_cur == nil {fatal("guest code at %08x interpreted outside a flat run", addr)}
		if flat_nest_depth - flat_nest_base == FLAT_NEST {fatal("guest calls from the host nested %d deep at %08x", FLAT_NEST, addr)}
		outer := flat_cur
		x := &flat_nest[flat_nest_depth]
		flat_nest_depth += 1
		flat_cur = x
		x.pending, x.depth, x.hosts = 0, 0, 0
		x.enter, x.goto_owed, x.ended = false, false, false
		f := flat_push(x, .Base, 0)
		x.pc, x.start = addr, addr
		flat_learn_begin(f, addr)
		// The nested run counts its own tail calls (cpu.call keeps frame_ret).
		outer_tail := tail_depth
		tail_depth = 0
		events_due()
		if flat_learning {flat_loop(x, true)} else {flat_loop(x, false)}
		tail_depth = outer_tail
		if !x.ended {fatal("guest code at %08x the host called stopped", addr)}
		flat_nest_depth -= 1
		flat_cur = outer
	}

	// What a wait or a thread switch calls before it lets the run stop: only
	// the guest code a run is on can stop, not host code it called. Inside a
	// guest call the host made itself (nested), or native code, the host frames
	// below would run on as if it had returned: fatal.
	flat_block :: proc(what: string) {
		if flat_cur == nil {fatal("%s outside a flat run", what)}
		// Native code first, below a nested run or in it: the nested run may
		// be its call of guest code, and the next run can leave it to the
		// interpreter, where there is no nesting.
		if flat_native > 0 {
			b := strings.builder_make(context.temp_allocator)
			named := flat_native_named()
			for e, k in named {
				fmt.sbprintf(&b, "%s%08x", " > " if k > 0 else "", e)
			}
			fatal("%s inside native code (FLAT), entered at %s, ra %08x", what, strings.to_string(b), state.r[31])
		}
		if flat_nest_depth > flat_nest_base {fatal("%s inside a guest call made by host code (FLAT runs those nested)", what)}
		flat_stop = true
	}

	// The native entries running now, outermost first, given to
	// flat_native_switched: a switch was made under them.
	flat_native_named :: proc() -> []u32 {
		named := flat_native_at[:min(flat_native, FLAT_NAMED)]
		if flat_native_switched != nil {flat_native_switched(named)}
		return named
	}

	@(private = "file")
	FLAT_NAMED :: 16

	// Count native code entered at addr in, for flat_block.
	@(private = "file")
	flat_native_in :: #force_inline proc(addr: u32) {
		if flat_native < FLAT_NAMED {flat_native_at[flat_native] = addr}
		flat_native += 1
	}

	// Whether flat_block may stop the running run now: on its own guest code,
	// not inside a nested run or native code.
	flat_can_stop :: proc() -> bool {
		return flat_cur != nil && flat_nest_depth == flat_nest_base && flat_native == 0
	}

	// Native code is running, at the run's own level or below a nested run:
	// flat_hold can hold the run there (task_go).
	flat_under_native :: proc() -> bool {return flat_native > 0}

	// What flat_hold puts aside: the state of the running run that is not in
	// its Flat_Ctx or its host frames.
	Flat_Hold :: struct {
		cur:        ^Flat_Ctx,
		nest_base:  int,
		native:     int,
		native_at:  [FLAT_NAMED]u32,
		no_returns: type_of(no_returns),
		stop:       bool,
		learning:   bool,
		host_call:  bool,
	}

	// Hold the running run where it is, in native code, so that its owner can
	// run others (flat_run) from inside it, as a coroutine's switch would,
	// then go on with it (flat_resume), the last held first. False, nothing
	// changed, outside native code or with FLAT_HOLDS held: the caller puts
	// its stop off then (flat_stop_soon).
	flat_hold :: proc(h: ^Flat_Hold) -> bool {
		if flat_cur == nil || flat_native == 0 || flat_held == FLAT_HOLDS {return false}
		h^ = {flat_cur, flat_nest_base, flat_native, flat_native_at, no_returns, flat_stop, flat_learning, flat_host_call}
		flat_cur, flat_native = nil, 0
		flat_stop, flat_host_call = false, false
		// A switch owed before is this one, or stale.
		flat_stop_owed, flat_late_owed = false, false
		flat_held += 1
		flat_nest_base = flat_nest_depth
		flat_holds += 1
		return true
	}

	// Go on with the run h holds, the runs since stopped or ended.
	flat_resume :: proc(h: ^Flat_Hold) {
		if flat_held == 0 || flat_cur != nil || flat_native != 0 || flat_nest_depth != flat_nest_base {
			fatal("a held flat run resumed inside another")
		}
		flat_cur, flat_native, flat_native_at = h.cur, h.native, h.native_at
		no_returns, flat_stop = h.no_returns, h.stop
		flat_learning, flat_host_call = h.learning, h.host_call
		flat_held -= 1
		flat_resumes += 1
		flat_nest_base = h.nest_base
	}

	// What an exception return that names another thread calls: the run
	// stops now, or where native code or a nested run below has returned and
	// interrupts are on, as they were at that return (a switch cannot land in
	// a critical section). False outside a run, which nothing can stop.
	flat_stop_soon :: proc() -> bool {
		if flat_cur == nil {return false}
		if flat_can_stop() {
			flat_stop = true
		} else {
			flat_stop_owed = true
			flat_put_off()
		}
		return true
	}

	// Push a continuation on the running run, for host code to go on in steps
	// (flat_step) instead of returning.
	flat_push_cont :: proc(tag: u32) -> ^Flat_Host {
		x := flat_cur
		if x.hosts == FLAT_HOST {fatal("continuations nested %d deep", FLAT_HOST)}
		slot := x.hosts
		x.hosts += 1
		f := flat_push(x, .Cont, 0)
		f.slot = u16(slot)
		h := &x.host[slot]
		h^ = {tag = tag}
		return h
	}

	// The continuation on top is done: its host code returns.
	flat_pop_cont :: proc() {
		x := flat_cur
		if x.depth == 0 || x.frames[x.depth - 1].kind != .Cont {fatal("no continuation to pop")}
		x.depth -= 1
		x.hosts -= 1
	}

	// From a continuation's step: call the guest function at addr, as call
	// does; the step after it returns is the continuation's next.
	// lookup is where the callee is looked for: a mod's continuation calls the
	// code its thunk stands in for, past the thunk.
	flat_call :: proc(addr: u32, lookup := Flat_Lookup.All) {
		x := flat_cur
		if x.depth == 0 || x.frames[x.depth - 1].kind != .Cont {fatal("a flat call to %08x not from a continuation", addr)}
		flat_enter(x, addr, 0, .Call, lookup)
	}

	// From a continuation's step: run the native function fn now, counted as
	// native code (a stop inside it is put off or fatal).
	flat_call_native :: proc(fn: Func_Proc) {
		flat_native_in(0)
		fn()
		flat_native -= 1
	}

	// True when the host callee on top of the running run did not return yet:
	// it pushed a continuation, or stopped the run.
	flat_deferred :: proc() -> bool {
		x := flat_cur
		if flat_stop {return true}
		return x != nil && x.depth > 0 && !x.frames[x.depth - 1].host
	}

	flat_print :: proc() {
		when core.FLAT {
			who := learn_cpu == .Iop ? "iop" : "psx"
			fmt.eprintfln("%s flat: %d returns, %d with the target not the call's return address, %d deep at most, %d stops put off past native code or a nested run, %d owed thread switches dropped, %d runs held in native code, %d gone on", who, flat_returns, flat_mismatch, flat_max_depth, flat_late, flat_switches_dropped, flat_holds, flat_resumes)
			interp_print()
		}
	}

	// Push a record on x with its caller's state, growing the stack.
	@(private = "file")
	flat_push :: proc(x: ^Flat_Ctx, kind: Flat_Kind, ret: u32) -> ^Flat_Frame {
		if int(x.depth) == len(x.frames) {flat_grow(x)}
		f := &x.frames[x.depth]
		f^ = {ret = ret, start = x.start, outer = frame_ret, sp = state.r[29], kind = kind}
		x.depth += 1
		if x.depth > flat_max_depth {flat_max_depth = x.depth}
		return f
	}

	// The shadow stacks' allocator. The IOP means snapshotted: its runs are
	// emulated state, on the emulated heap (core.snap_init) a snapshot holds.
	// The PS1 has none: no emulated heap, so long-lived host memory.
	@(private = "file")
	flat_allocator :: proc() -> runtime.Allocator {
		return learn_cpu == .Iop ? core.emu_allocator() : core.long_allocator()
	}

	@(private = "file")
	flat_grow :: proc(x: ^Flat_Ctx) {
		n := max(2 * len(x.frames), FLAT_DEPTH_MIN)
		if x.task && n > TASK_DEPTH_MAX {fatal("guest calls nested %d deep in a game task at %08x", TASK_DEPTH_MAX, x.pc)}
		if n > FLAT_DEPTH_MAX {fatal("guest calls nested %d deep at %08x", FLAT_DEPTH_MAX, x.pc)}
		frames, err := make([]Flat_Frame, n, flat_allocator())
		if err != nil {fatal("flat: shadow stack of %d not allocated", n)}
		copy(frames, x.frames)
		flat_free(x)
		x.frames = frames
	}

	// call(addr) from x: the record, then the dispatch call and call_slow make.
	// Host code runs now; an interpreted callee goes on at x.pc after the
	// checks it makes on entry.
	@(private = "file")
	flat_enter :: proc(x: ^Flat_Ctx, addr, ret: u32, kind: Flat_Kind, lookup := Flat_Lookup.All, own := false) {
		if .Call in core.trace.active && core.trace_pc_ok(addr) {
			core.tracef(.Call, "%08x ra=%x sp=%x a0=%x a1=%x", addr, state.r[31], state.r[29], state.r[4], state.r[5])
		}
		f := flat_push(x, kind, ret)
		if !own {frame_ret = state.r[31]}
		if kind == .Jump {tail_depth += 1}
		// A game task held in native code: the others run interpreted (task_holding).
		native := !task_holding()
		if native && lookup == .All && is_ram_addr(addr) && addr & 3 == 0 {
			if fn := dispatch.fixed[fn_index(addr)]; fn != nil {
				f.host = true
				at, n := x.depth - 1, no_returns
				flat_native_in(addr)
				fn()
				flat_native -= 1
				// A tail call that made a call which never returns has no
				// link to go on at (goto_target). fn may have grown the
				// stack, or restarted the run: f is not used again.
				if kind == .Tail && ret != 0 && no_returns != n && at < x.depth {x.frames[at].ret = 0}
				flat_task_switch(x, at, ret, kind, n)
				return
			}
		}
		if lookup != .Guest && host_call(addr, false) {
			f.host = true
			host_call(addr, true)
			return
		}
		if e := native && lookup != .Guest ? resolve_overlay(addr) : nil; e != nil {
			when FALLBACK_COUNT {
				if addr in dispatch_demoted {
					dispatch_demoted[addr] += 1
				} else {
					dispatch_overlay[addr] += 1
				}
			}
			if e.slot == e.addr {code_promote(e)}
			f.host = true
			at, n := x.depth - 1, no_returns
			flat_native_in(addr)
			e.fn()
			flat_native -= 1
			flat_task_switch(x, at, ret, kind, n)
			return
		}
		if native && learned_loaded {
			f.host = true
			at, n := x.depth - 1, no_returns
			flat_native_in(addr)
			ok := run_learned(addr)
			flat_native -= 1
			if ok {
				flat_task_switch(x, at, ret, kind, n)
				return
			}
			f.host = false
		}
		report_once(addr, "interpreting")
		when FALLBACK_COUNT {fallback_interp[addr] += 1}
		when core.COMPAT_COUNT {core.compat_entry(addr, learn_cpu)}
		x.pc, x.start = addr, addr
		flat_learn_begin(f, addr)
		event_pc = addr
		events_due()
		event_pc = 0
	}

	// A game's own task switch (task_switch): the host callee of the call
	// record at came back in another task (task_leaves; no_returns n before
	// it). The record pops, the run's records become that task's, and it
	// goes on at its $ra. One back at the calling run's own return address
	// is a coroutine's yield (flat_settle). One made inside a guest call the
	// host made cannot switch: task_switch counts and warns, and the run goes
	// on at the $ra on the records it has.
	@(private = "file")
	flat_task_switch :: proc(x: ^Flat_Ctx, at, ret: u32, kind: Flat_Kind, n: u32) {
		if kind != .Call || at != x.depth - 1 || no_returns != n {return}
		f := x.frames[at]
		if state.r[31] == f.outer || !task_leaves(f.sp, ret) {return}
		flat_pop(x, false)
		task_switch(f.sp, ret)
		x.pc = state.r[31]
	}

	// A task held in native code (task_holding), the others interpreted: the
	// switch routine's `jr $ra` back in another task (task_leaves on the $sp
	// and link of the call on top) switches as its host code's return would
	// (flat_task_switch), so the one back to the held task stops the run.
	@(private = "file")
	flat_task_jr :: proc(x: ^Flat_Ctx, $L: bool) -> bool {
		if x.depth == 0 {return false}
		f := x.frames[x.depth - 1]
		if f.host || f.kind != .Call || state.r[31] == f.outer || !task_leaves(f.sp, f.ret) {return false}
		flat_pop(x, L)
		task_switch(f.sp, f.ret)
		x.pc = state.r[31]
		return true
	}

	// The interpreted callee of f, from entry, begins a LEARN run: not a mod
	// region's, as interpret notes none (learned code is the game's only).
	@(private = "file")
	flat_learn_begin :: #force_inline proc(f: ^Flat_Frame, entry: u32) {
		if flat_learning && core.learn_on(learn_cpu) && !mod_ram_has(entry) && !flat_interp_has(entry) {
			f.slot = core.learn_handle(core.learn_begin(learn_cpu, entry))
		}
	}

	// Whether entry is one flat_interp holds: an entry, or inside a range.
	@(private = "file")
	flat_interp_has :: proc(entry: u32) -> bool {
		for v in flat_interp {
			if entry == v.entry || entry >= v.lo && entry < v.hi {return true}
		}
		return false
	}

	// The LEARN run of the record on top of x, nil none: what its guest
	// code fetches and stores into.
	@(private = "file")
	flat_learn_top :: #force_inline proc(x: ^Flat_Ctx) -> ^core.Learn_Frame {
		if x.depth == 0 {return nil}
		f := &x.frames[x.depth - 1]
		if f.host || f.kind == .Cont {return nil}
		return core.learn_frame(f.slot, x.start)
	}

	// The innermost call returns: pop its record, and as a tail call's return
	// ends its caller's run too, that one's. The run goes on where the last
	// popped record's caller does, or has ended.
	@(private = "file")
	flat_pop :: proc(x: ^Flat_Ctx, $L: bool) {
		for {
			if x.depth == 0 {fatal("flat: return with no call")}
			x.depth -= 1
			f := x.frames[x.depth]
			// The callee's run returned: x.start is its first word.
			when L {
				if !f.host && f.kind != .Cont {
					if lf := core.learn_frame(f.slot, x.start); lf != nil {core.learn_end(lf)}
				}
			}
			frame_ret = f.outer
			x.pc, x.start = f.ret, f.start
			switch f.kind {
			case .Base:
				if f.ret == FLAT_OPEN {
					// Its caller's code goes on, as on the console.
					x.depth += 1
					frame_ret = FLAT_OPEN
					x.pc, x.start = state.r[31], state.r[31]
					return
				}
				x.ended = true
				return
			case .Call:
				return
			case .Tail:
			case .Jump:
				tail_depth -= 1
			case .Cont:
				fatal("flat: a return into a continuation's record")
			case .Task:
				// x.pc, x.start and frame_ret are its entry again.
				if state.r[31] != f.ret {fatal("game task started at %#08x returned (ra %#08x)", f.ret, state.r[31])}
				x.enter = true
				return
			}
		}
	}

	// Whether goto_target makes a jump to target a tail call. Not native code
	// flat_enter would interpret (task_holding): a loop branching back to its
	// function's first word would push a record each time round.
	@(private = "file")
	// A jump of a port's hooked function back to its first word stays in it,
	// as recompiled code's does, and one to a hooked overlay function is a
	// call to its hook (hook.odin).
	flat_fn_target :: #force_inline proc(x: ^Flat_Ctx, target: u32) -> bool {
		if hook_unseen {
			if target == x.start {return host_call(target, false)}
			if hook_overlays && !task_holding() && hook_overlay_at(target) {return true}
		}
		return !task_holding() && is_ram_addr(target) && dispatch.fixed[fn_index(target)] != nil || host_call(target, false)
	}

	// Do what x owes before its guest code runs on: start it, return from host
	// callees, step continuations, follow an owed jump. False when x stopped or
	// ended.
	@(private = "file")
	flat_settle :: proc(x: ^Flat_Ctx, $L: bool) -> bool {
		for {
			if flat_stop_owed && flat_can_stop() && cop0.sr & 0x401 == 0x401 {
				flat_stop_owed = false
				flat_stop = true
			}
			if flat_stop || x.ended {return false}
			if x.enter {
				x.enter = false
				if x.task {flat_enter(x, x.pc, x.pc, .Task)} else {flat_enter(x, x.pc, 0, .Base)}
				continue
			}
			if x.depth > 0 {
				f := &x.frames[x.depth - 1]
				if f.host {
					// A host callee that returned past its caller, to the
					// calling run's own return address (a coroutine's yield,
					// as cpu.call_back sees in native code): that run
					// returns too.
					back := f.kind == .Call && state.r[31] != f.ret && state.r[31] == f.outer
					// A tail call that returned to the run's own link
					// returns as a call made there does (goto_target).
					linked := f.kind == .Tail && f.ret != 0 && state.r[31] == f.ret
					if linked {f.kind = .Call}
					flat_pop(x, L)
					if linked {events_due()}
					if back && !x.ended && x.depth > 0 {
						if top := x.frames[x.depth - 1]; !top.host && top.kind != .Cont {
							call_backs += 1
							flat_pop(x, L)
						}
					}
					continue
				}
				if f.kind == .Cont {
					depth := x.depth
					flat_step(x, &x.host[f.slot])
					if !flat_stop && x.depth == depth && x.frames[depth - 1].kind == .Cont {
						fatal("flat: continuation %d made no progress", x.host[x.frames[depth - 1].slot].tag)
					}
					continue
				}
			}
			if x.goto_owed {
				x.goto_owed = false
				if flat_fn_target(x, x.pc) {flat_enter(x, x.pc, goto_link(x.pc, x.start, x.goto_next), .Tail, own = x.goto_own)}
				continue
			}
			return true
		}
	}

	// The delay slot of the branch at pc, then the block's charge (branch).
	@(private = "file")
	flat_slot :: #force_inline proc(x: ^Flat_Ctx, pc: u32, $L: bool, lf: ^core.Learn_Frame) {
		slot := pc + 4
		w := lw(slot)
		x.pc = slot + 4
		x.pending += 1
		when L {
			if lf != nil {core.learn_fetch(lf, slot, w)}
		}
		if .Interp in core.trace.active && core.trace_pc_ok(slot) {
			core.tracef(.Interp, "%08x %08x (delay)", slot, w)
		}
		switch w >> 26 {
		case 0x01 ..= 0x07:
			fatal("flat: control transfer %08x in the delay slot at %08x", w, slot)
		case 0x00:
			switch w & 0x3f {
			case 0x08, 0x09, 0x0c, 0x0d:
				fatal("flat: control transfer %08x in the delay slot at %08x", w, slot)
			}
		}
		when L {
			if lf != nil {learn_store_of(lf, w)}
		}
		interp_exec(&flat_dummy, slot, w, x.pending)
		state.r[0] = 0
		state.cycles += x.pending * CYCLES_PER_INSN
		x.pending = 0
	}

	// A taken jump from pc to target that is not a call (branch's, after the
	// slot): events first when it goes back (or always, check), then
	// goto_target. False when x then has something to settle. A stop the
	// delay slot asked for (a store's event) is taken first: no events run
	// while one is owed, or a callback they deliver would nest under a run
	// that has to stop.
	@(private = "file")
	flat_goto :: #force_inline proc(x: ^Flat_Ctx, pc, target: u32, check: bool, own := false) -> bool {
		x.pc = target
		if flat_stop {
			x.goto_owed, x.goto_own, x.goto_next = true, own, pc + 8
			return false
		}
		if (check || target <= pc) && state.cycles >= next_event {
			x.goto_owed, x.goto_own, x.goto_next = true, own, pc + 8
			event_pc = target
			run_events()
			return false
		}
		if flat_fn_target(x, target) {
			x.goto_owed, x.goto_own, x.goto_next = true, own, pc + 8
			return false
		}
		return true
	}

	// `jr` to t ended the run on top: return.
	@(private = "file")
	flat_return :: #force_inline proc(x: ^Flat_Ctx, t: u32, $L: bool) {
		flat_returns += 1
		flat_pop(x, L)
		if !x.ended && t != x.pc && (x.depth == 0 || x.frames[x.depth - 1].kind != .Cont) {flat_mismatch += 1}
	}

	// A `jr $ra` to t, not frame_ret: when t is the return address of a
	// call still open, with the $sp it was made with, that the records of
	// interpreted calls on top of x reach, the runs above it end and it goes
	// on at t (interp_unwind_find). Else false: a jump. A record whose callee
	// is host code, a continuation's or a run's first ends the search, as a
	// run not tight does in the recursive model.
	@(private = "file")
	flat_unwind :: proc(x: ^Flat_Ctx, t: u32, $L: bool) -> bool {
		sp := state.r[29]
		lo := x.depth > INTERP_UNWIND_MAX ? x.depth - INTERP_UNWIND_MAX : 0
		for i := x.depth; i > lo; i -= 1 {
			f := &x.frames[i - 1]
			if f.host || f.kind != .Call && f.kind != .Jump {break}
			if f.kind == .Call && f.ret == t && f.sp == sp {
				for x.depth >= i {flat_pop(x, L)}
				interp_unwinds += 1
				return true
			}
		}
		interp_jumps += 1
		return false
	}

	// With L (LEARN on, flat_learning), every word fetched and every store
	// is noted in the run on top (lf); the loop without pays nothing for it.
	// flat_dummy's learn stays nil, so interp_exec notes nothing here and
	// its own check costs the loop without nothing either.
	@(private = "file")
	flat_loop :: proc(x: ^Flat_Ctx, $L: bool) {
		r := &state.r
		if !flat_settle(x, L) {return}
		lf: ^core.Learn_Frame
		when L {lf = flat_learn_top(x)}
		for {
			pc := x.pc
			w := lw(pc)
			x.pc = pc + 4
			x.pending += 1
			when L {
				if lf != nil {core.learn_fetch(lf, pc, w)}
			}
			if .Interp in core.trace.active && core.trace_pc_ok(pc) {
				core.tracef(.Interp, "%08x %08x", pc, w)
			}
			settle := false
			switch w >> 26 {
			case 0x00:
				rs := (w >> 21) & 31
				switch w & 0x3f {
				case 0x08:
					t := r[rs]
					flat_slot(x, pc, L, lf)
					// Before the return: tasks waiting in one routine go on at one link.
					if rs == 31 && task_holding() && flat_task_jr(x, L) {
						settle = true
					} else if t == frame_ret {
						flat_return(x, t, L)
						settle = true
					} else if rs == 31 && flat_unwind(x, t, L) {
						settle = true
					} else {
						settle = !flat_goto(x, pc, t, true)
					}
				case 0x09:
					t := r[rs]
					r[(w >> 11) & 31] = pc + 8
					r[0] = 0
					flat_slot(x, pc, L, lf)
					if t != pc + 8 {
						flat_enter(x, t, pc + 8, .Call)
						settle = true
					} else {
						settle = flat_stop
					}
				case 0x0c, 0x0d:
					interp_exec(&flat_dummy, pc, w, x.pending)
					r[0] = 0
					settle = flat_stop
				case:
					interp_exec(&flat_dummy, pc, w, x.pending)
					r[0] = 0
				}
			case 0x01:
				rt := (w >> 16) & 31
				target := pc + 4 + (signed_imm(w) << 2)
				taken := (rt & 1 != 0) == (i32(r[(w >> 21) & 31]) >= 0)
				if rt & 0x1e == 0x10 {
					r[31] = pc + 8
					flat_slot(x, pc, L, lf)
					if taken && target != pc + 8 {
						flat_enter(x, target, pc + 8, .Call)
						settle = true
					} else {
						settle = flat_stop
					}
				} else {
					flat_slot(x, pc, L, lf)
					settle = taken ? !flat_goto(x, pc, target, false, own = true) : flat_stop
				}
			case 0x02:
				target := (pc & 0xf0000000) | ((w & 0x3ffffff) << 2)
				flat_slot(x, pc, L, lf)
				if pc != x.start || tail_depth >= TAIL_DEPTH_MAX {
					settle = !flat_goto(x, pc, target, false)
				} else {
					flat_enter(x, target, 0, .Jump)
					settle = true
				}
			case 0x03:
				r[31] = pc + 8
				flat_slot(x, pc, L, lf)
				if t := (pc & 0xf0000000) | ((w & 0x3ffffff) << 2); t != pc + 8 {
					flat_enter(x, t, pc + 8, .Call)
					settle = true
				} else {
					settle = flat_stop
				}
			case 0x04 ..= 0x07:
				rs, rt := r[(w >> 21) & 31], r[(w >> 16) & 31]
				taken: bool
				switch w >> 26 {
				case 0x04: taken = rs == rt
				case 0x05: taken = rs != rt
				case 0x06: taken = i32(rs) <= 0
				case: taken = i32(rs) > 0
				}
				target := pc + 4 + (signed_imm(w) << 2)
				flat_slot(x, pc, L, lf)
				settle = taken ? !flat_goto(x, pc, target, false, own = true) : flat_stop
			case 0x28 ..= 0x2e:
				// A store to I/O can run events (an interrupt acknowledged)
				// that switch threads: the run stops before the next
				// instruction, as the switch would come on hardware.
				when L {
					if lf != nil {learn_store_of(lf, w)}
				}
				interp_exec(&flat_dummy, pc, w, x.pending)
				r[0] = 0
				settle = flat_stop
			case 0x10:
				interp_exec(&flat_dummy, pc, w, x.pending)
				r[0] = 0
				settle = flat_stop
			case:
				when L {
					if lf != nil {learn_store_of(lf, w)}
				}
				interp_exec(&flat_dummy, pc, w, x.pending)
				r[0] = 0
			}
			if settle {
				if !flat_settle(x, L) {return}
				when L {lf = flat_learn_top(x)}
			}
		}
	}

	#assert(size_of(Flat_Frame) == 20)
}
