// Fallback interpreter for code the recompiler did not cover (overlays not yet
// recompiled, unlabelled jump targets).
//
// It follows the same calling convention as recompiled code: `jal`/`jalr`
// become host calls through `call`, and `jr $ra` returns from interp_loop,
// which is what the PS1 and the IOP both set interp_run to.
// A link to its own return address (pc + 8: a get-pc idiom) is no call:
// the link register set, the delay slot run, on at pc + 8.
// A `jr` is a plain jump; only one to the run's return address (frame_ret)
// returns. A `jr $ra` elsewhere is either a return past the run's caller to
// an outer call still open (a function that pops its caller's frame and
// returns for it), which unwinds to that call (interp_unwind_find), or a
// jump, as any other `jr`.
// Plain jumps stay inside the interpreter unless they land on a function the
// dispatcher knows, in which case they become a tail call. A `j` at a run's
// first word is a tail call too: that is an import stub patched to
// `j export; nop`, and its run must not go on into another module.
//
// Cycles and events go as in recompiled code (recomp/r3000/lower.odin), so
// a run that interprets a function and one that runs it learned (native
// code compiled from the same words) see the same cycles everywhere:
//   - instructions are charged when their block ends: at a branch or jump,
//     after its delay slot and before anything follows it (a call, a tail
//     call, a return, the target).
//   - an access (a load or a store), a syscall or a cop0 move sees the
//     cycles of every instruction before it and its own, as if each were
//     charged as it ran: they are added for the access and taken off after
//     it (access_cycles). Every change to the cycles is a sum, or a max with
//     a later event (the BIOS's wait), so taking them off leaves what a
//     charge at the block's end adds back. The IOP's accesses see the
//     cycles of the block's start, as the PS2's learned IOP code does.
//     One known difference: learned, static and Odin-source code fuse an
//     lwl/lwr or swl/swr pair and charge both halves at the first word's
//     count, where this charges the first then the second's. Only an
//     access off RAM could tell, which is I/O or ROM: ROM is constant, and
//     an unaligned read of an I/O timer is not something a game does.
//   - due events run on entry, on a taken branch or jump back (its target
//     at or before it) and on a jump through a register other than $ra.
//     Every loop has such a jump or a call, and a call's callee checks on
//     its entry, so events are never starved.
package psx_cpu

import "core:fmt"
import "ps:core"

@(private)
Interp :: struct {
	pc:      u32,
	// The run's first word.
	start:   u32,
	// Branch target pending after the current delay slot, if any.
	target:  u32,
	taken:   bool,
	done:    bool,
	// Instructions run since the last charge.
	pending: u64,
	// The run's LEARN frame (core/learn.odin); nil without LEARN.
	learn:   ^core.Learn_Frame,
	// The run is the direct callee of an interpreted call (its record on top
	// of interp_top): a `jr $ra` in it may unwind past it.
	tight:   bool,
}

// An interpreted call still open, kept on the host stack of interp_call for
// the time the callee runs. The records form a chain, innermost first.
Interp_Frame :: struct {
	// Where the caller goes on, and its $sp then.
	ret, sp: u32,
	// The callee.
	target:  u32,
	// The caller run was tight: the record below is its own caller's.
	tight:   bool,
	// jump's tail call at a run's first word: its return is the caller's
	// caller's, so no `jr` unwinds to it.
	tail:    bool,
	prev:    ^Interp_Frame,
}

// The innermost interpreted call open, nil none. Each IOP thread has its
// own chain, on its coroutine's stack: the scheduler swaps it with the
// thread's context (ps2/iop Th_Context).
interp_top: ^Interp_Frame
// The call a `jr $ra` unwinds to: the runs above it end, it goes on.
@(private)
interp_unwind: ^Interp_Frame
// The callee interp_call is calling now, 0 none. A run that starts there
// with its record's $ra and $sp is that record's callee (tight). It is kept
// as a value so a run never reads a record before it knows the record is
// its own.
@(private)
interp_next: u32
// Records a `jr $ra` may pass on its way to an outer call (a bound only;
// none nests that deep).
INTERP_UNWIND_MAX :: 64
// `jr $ra` not to frame_ret: those that unwound to an outer call, and those
// that went on as a jump.
interp_unwinds, interp_jumps: u64

// Say the `jr $ra` counts (at quit, in both builds; under FLAT from flat_print).
interp_print :: proc() {
	who := learn_cpu == .Iop ? "iop" : "psx"
	fmt.eprintfln("%s jr $ra: %d unwinds to an outer call, %d jumps; %d native returns past the caller; %d game task switches, %d tasks discarded, %d resumed after discard, %d replaced on their stack", who, interp_unwinds, interp_jumps, call_backs, task_switches, tasks_reaped, tasks_lost, tasks_replaced)
}

interp_loop :: proc(start: u32) {
	st := Interp {
		pc    = start,
		start = start,
		learn = core.learn_take(learn_cpu),
	}
	if interp_next == start {
		top := interp_top
		st.tight = top != nil && top.target == start && top.ret == state.r[31] && top.sp == state.r[29]
	}
	interp_next = 0
	events_due()
	for !st.done {
		w := lw(st.pc)
		pc := st.pc
		st.pc += 4
		st.pending += 1
		if st.learn != nil {core.learn_fetch(st.learn, pc, w)}
		if .Interp in core.trace.active && core.trace_pc_ok(pc) {
			core.tracef(.Interp, "%08x %08x", pc, w)
		}
		interp_exec(&st, pc, w, st.pending)
		state.r[0] = 0
	}
	charge(&st)
}

// The cycles an access at the end of pending instructions run since the
// last charge sees beyond state.cycles (see above): none on the IOP.
@(private)
access_cycles :: #force_inline proc(pending: u64) -> u64 {
	return learn_cpu == .Iop ? 0 : pending * CYCLES_PER_INSN
}

// Charge the instructions run since the last charge.
@(private)
charge :: #force_inline proc(st: ^Interp) {
	state.cycles += st.pending * CYCLES_PER_INSN
	st.pending = 0
}

// Run the events that are due, as recompiled code does at its check points.
@(private)
events_due :: #force_inline proc() {
	if state.cycles >= next_event {
		run_events()
	}
}

// Execute the delay slot at st.pc, then follow a taken branch to target.
// The block, branch and slot included, is charged first; a taken branch
// back runs the events that are due. own: see goto_target.
@(private)
branch :: proc(st: ^Interp, taken: bool, target: u32, own := true) {
	slot := st.pc
	w := lw(slot)
	st.pc += 4
	st.pending += 1
	if st.learn != nil {core.learn_fetch(st.learn, slot, w)}
	if .Interp in core.trace.active && core.trace_pc_ok(slot) {
		core.tracef(.Interp, "%08x %08x (delay)", slot, w)
	}
	interp_exec(st, slot, w, st.pending)
	state.r[0] = 0
	charge(st)
	if taken {
		if target <= slot - 4 {events_due()}
		goto_target(st, target, own)
	}
}

// Tail calls from a `j` at a run's first word now in progress on the host
// stack. Runs that each start with a `j` to the next (`X: j X; nop`, or two
// that jump to each other) would nest without end; past TAIL_DEPTH_MAX the
// `j` stays inside the run instead.
tail_depth: int
TAIL_DEPTH_MAX :: 16

// A `j` at pc to target: at the run's first word a tail call (as above),
// else a jump inside the run.
@(private)
jump :: proc(st: ^Interp, pc, target: u32) {
	if pc != st.start || tail_depth >= TAIL_DEPTH_MAX {
		branch(st, true, target, false)
		return
	}
	branch(st, false, 0)
	tail_depth += 1
	interp_call(st, state.r[31], target, true)
	tail_depth -= 1
	st.done = true
}

// Call t from the run st, its caller going on at ret, with a record open
// for the time t runs. True when a `jr $ra` unwound past st: the run ends.
@(private)
interp_call :: proc(st: ^Interp, ret, t: u32, tail := false) -> bool {
	fr := Interp_Frame {
		ret    = ret,
		sp     = state.r[29],
		target = t,
		tight  = st.tight,
		tail   = tail,
		prev   = interp_top,
	}
	mine, nr := frame_ret, no_returns
	interp_top = &fr
	interp_next = t
	call(t)
	// No run of the interpreter took t: the callee was host code all through.
	host := interp_next == t
	interp_next = 0
	interp_top = fr.prev
	if interp_unwind == nil {
		// The host callee returned past this run, to the run's own return
		// address (a coroutine's yield, as cpu.call_back sees in native
		// code): the run returns too, not on at ret. An interpreted callee's
		// `jr`s are this interpreter's own, and $ra after one may hold
		// anything.
		if ra := state.r[31]; host && !tail && ra != ret && ra == mine {
			call_backs += 1
			st.done = true
			return true
		}
		// Back on another $sp: maybe a game's task switch (task_returned,
		// as cpu.call_back); this run goes on at ret once switched back to.
		if host && !tail && no_returns == nr {task_returned(fr.sp, ret)}
		return false
	}
	if interp_unwind == &fr {
		interp_unwind = nil
		return false
	}
	st.done = true
	return true
}

// A `jr $ra` to t, not frame_ret, in the run st: true when t is the return
// address of an outer call still open, with the $sp it was made with, that
// st's records reach: its runs above it end (interp_unwind), and it goes
// on at t. Else it is a jump.
@(private)
interp_unwind_find :: proc(st: ^Interp, t: u32) -> bool {
	if st.tight {
		f := interp_top
		for _ in 0 ..< INTERP_UNWIND_MAX {
			if f == nil {break}
			if !f.tail && f.ret == t && f.sp == state.r[29] {
				interp_unwind = f
				interp_unwinds += 1
				st.done = true
				return true
			}
			if !f.tight {break}
			f = f.prev
		}
	}
	interp_jumps += 1
	return false
}

// A jump to a function, or to a BIOS vector or table stub (no guest code
// there to step), is a tail call: call it, and its return is this code's,
// unless a function returns to a link of the run's own (goto_link) and made
// no call that never returns (no_returns): the run goes on there. own: a
// conditional branch, to more of the run's own function (call_own).
@(private)
goto_target :: proc(st: ^Interp, target: u32, own := false) {
	fixed := is_ram_addr(target) && dispatch.fixed[fn_index(target)] != nil
	// As flat_fn_target (interp_flat.odin): a port's hooks take a jump in from
	// other code, not a loop back to the function's first word.
	if hook_unseen {fixed = target != st.start && (fixed || hook_overlays && hook_overlay_at(target))}
	if fixed || host_call(target, false) {
		back := goto_link(target, st.start, st.pc)
		n := no_returns
		if own {call_own(target)} else {call(target)}
		if back != 0 && state.r[31] == back && no_returns == n {
			st.pc = back
			events_due()
			return
		}
		st.done = true
		return
	}
	st.pc = target
}

// Where a run from start that jumps to target, host code, next the word after
// the jump's delay slot, goes on when that code returns with $ra as it is now:
// 0 when that return is the run's too. It always is for a target that is no
// function (a BIOS vector or table stub, an IOP import): what is called there
// may never return on the console, and $ra may be a stale link, as a handler's
// is at its jump to ReturnFromException. As tail_call's pc in [start, end) in
// native code, with what an interpreted run knows of its extent: a $ra that
// is not the run's return address and is a pc from start up to next is a
// link the run made, or the one it began at (a loop through a routine whose
// link is no label, which jump_unknown interprets from), and no frame under
// the run goes on there. One outside may be an outer frame's, which goes on
// there itself.
@(private)
goto_link :: proc(target, start, next: u32) -> u32 {
	if !has_func(target) {return 0}
	ra := state.r[31]
	if ra == frame_ret || ra & 3 != 0 || ra < start || ra > next {return 0}
	return ra
}

@(private)
signed_imm :: #force_inline proc(w: u32) -> u32 {
	return u32(i32(i16(u16(w))))
}

// The word w about to run stores: note the address in f's run (core
// learn_store), before the store, as w's registers hold it.
@(private)
learn_store_of :: #force_inline proc(f: ^core.Learn_Frame, w: u32) {
	switch w >> 26 {
	case 0x28, 0x29, 0x2a, 0x2b, 0x2e, 0x3a: // SB SH SWL SW SWR SWC2
		core.learn_store(f, state.r[(w >> 21) & 31] + signed_imm(w))
	}
}

// Execute the word w at pc, the last of pending instructions run since the
// last charge.
@(private)
interp_exec :: proc(st: ^Interp, pc, w: u32, pending: u64) {
	when FALLBACK_COUNT {
		fallback_interp_insns += 1
		if mod_ram_has(pc) {fallback_mod_insns += 1}
	}
	when core.COMPAT_COUNT {core.compat.interp_insns += 1}
	r := &state.r
	rs := (w >> 21) & 31
	rt := (w >> 16) & 31
	imm := signed_imm(w)
	addr := r[rs] + imm
	if st.learn != nil {learn_store_of(st.learn, w)}
	// What a load or a store off RAM sees beyond state.cycles goes to the
	// bus as k, which only its slow path adds (bus.odin load_slow): the
	// interpreters run every instruction through here, and RAM hits are most
	// of the accesses.
	switch w >> 26 {
	case 0x00:
		interp_special(st, pc, w, pending)
	case 0x01:
		interp_regimm(st, pc, w)
	case 0x02:
		jump(st, pc, (pc & 0xf0000000) | ((w & 0x3ffffff) << 2))
	case 0x03:
		r[31] = pc + 8
		branch(st, false, 0)
		if t := (pc & 0xf0000000) | ((w & 0x3ffffff) << 2); t != pc + 8 {interp_call(st, pc + 8, t)}
	case 0x04:
		branch(st, r[rs] == r[rt], pc + 4 + (imm << 2))
	case 0x05:
		branch(st, r[rs] != r[rt], pc + 4 + (imm << 2))
	case 0x06:
		branch(st, i32(r[rs]) <= 0, pc + 4 + (imm << 2))
	case 0x07:
		branch(st, i32(r[rs]) > 0, pc + 4 + (imm << 2))
	case 0x08, 0x09:
		r[rt] = r[rs] + imm
	case 0x0a:
		r[rt] = i32(r[rs]) < i32(imm) ? 1 : 0
	case 0x0b:
		r[rt] = r[rs] < imm ? 1 : 0
	case 0x0c:
		r[rt] = r[rs] & (w & 0xffff)
	case 0x0d:
		r[rt] = r[rs] | (w & 0xffff)
	case 0x0e:
		r[rt] = r[rs] ~ (w & 0xffff)
	case 0x0f:
		r[rt] = w << 16
	case 0x10:
		ahead := access_cycles(pending)
		state.cycles += ahead
		interp_cop0(pc, w)
		state.cycles -= ahead
	case 0x12:
		interp_cop2(pc, w)
	case 0x20:
		r[rt] = lb(addr, access_cycles(pending))
	case 0x21:
		r[rt] = lh(addr, access_cycles(pending))
	case 0x22:
		r[rt] = lwl(addr, r[rt], access_cycles(pending))
	case 0x23:
		r[rt] = lw(addr, access_cycles(pending))
	case 0x24:
		r[rt] = lbu(addr, access_cycles(pending))
	case 0x25:
		r[rt] = lhu(addr, access_cycles(pending))
	case 0x26:
		r[rt] = lwr(addr, r[rt], access_cycles(pending))
	case 0x28:
		sb(addr, r[rt], access_cycles(pending))
	case 0x29:
		sh(addr, r[rt], access_cycles(pending))
	case 0x2a:
		swl(addr, r[rt], access_cycles(pending))
	case 0x2b:
		sw(addr, r[rt], access_cycles(pending))
	case 0x2e:
		swr(addr, r[rt], access_cycles(pending))
	case 0x32:
		if gte_write == nil {bad_insn(pc, w); return}
		gte_write(rt, lw(addr, access_cycles(pending)))
	case 0x3a:
		if gte_read == nil {bad_insn(pc, w); return}
		sw(addr, gte_read(rt), access_cycles(pending))
	case:
		bad_insn(pc, w)
	}
}

@(private)
interp_special :: proc(st: ^Interp, pc, w: u32, pending: u64) {
	r := &state.r
	rs := (w >> 21) & 31
	rt := (w >> 16) & 31
	rd := (w >> 11) & 31
	sa := (w >> 6) & 31
	switch w & 0x3f {
	case 0x00:
		r[rd] = r[rt] << sa
	case 0x02:
		r[rd] = r[rt] >> sa
	case 0x03:
		r[rd] = u32(i32(r[rt]) >> sa)
	case 0x04:
		r[rd] = r[rt] << (r[rs] & 31)
	case 0x06:
		r[rd] = r[rt] >> (r[rs] & 31)
	case 0x07:
		r[rd] = u32(i32(r[rt]) >> (r[rs] & 31))
	case 0x08:
		t := r[rs]
		branch(st, false, 0)
		if t == frame_ret || rs == 31 && interp_unwind_find(st, t) {
			st.done = true
		} else {
			events_due()
			goto_target(st, t)
		}
	case 0x09:
		t := r[rs]
		r[rd] = pc + 8
		branch(st, false, 0)
		if t != pc + 8 {interp_call(st, pc + 8, t)}
	case 0x0c:
		ahead := access_cycles(pending)
		state.cycles += ahead
		syscall(pc)
		state.cycles -= ahead
	case 0x0d:
		brk(pc, (w >> 6) & 0xfffff)
	case 0x10:
		r[rd] = state.hi
	case 0x11:
		state.hi = r[rs]
	case 0x12:
		r[rd] = state.lo
	case 0x13:
		state.lo = r[rs]
	case 0x18:
		mult(r[rs], r[rt])
	case 0x19:
		multu(r[rs], r[rt])
	case 0x1a:
		div(r[rs], r[rt])
	case 0x1b:
		divu(r[rs], r[rt])
	case 0x20, 0x21:
		r[rd] = r[rs] + r[rt]
	case 0x22, 0x23:
		r[rd] = r[rs] - r[rt]
	case 0x24:
		r[rd] = r[rs] & r[rt]
	case 0x25:
		r[rd] = r[rs] | r[rt]
	case 0x26:
		r[rd] = r[rs] ~ r[rt]
	case 0x27:
		r[rd] = ~(r[rs] | r[rt])
	case 0x2a:
		r[rd] = i32(r[rs]) < i32(r[rt]) ? 1 : 0
	case 0x2b:
		r[rd] = r[rs] < r[rt] ? 1 : 0
	case:
		bad_insn(pc, w)
	}
}

@(private)
interp_regimm :: proc(st: ^Interp, pc, w: u32) {
	r := &state.r
	rs := (w >> 21) & 31
	rt := (w >> 16) & 31
	target := pc + 4 + (signed_imm(w) << 2)
	taken := (rt & 1 != 0) == (i32(r[rs]) >= 0)
	if rt & 0x1e == 0x10 {
		r[31] = pc + 8
		branch(st, false, 0)
		if taken && target != pc + 8 {
			interp_call(st, pc + 8, target)
		}
		return
	}
	branch(st, taken, target)
}

@(private)
interp_cop0 :: proc(pc, w: u32) {
	rt := (w >> 16) & 31
	rd := (w >> 11) & 31
	switch (w >> 21) & 31 {
	case 0x00:
		state.r[rt] = mfc0(rd)
	case 0x04:
		mtc0(rd, state.r[rt])
	case 0x10:
		if w & 0x3f == 0x10 {
			rfe()
			return
		}
		bad_insn(pc, w)
	case:
		bad_insn(pc, w)
	}
}

@(private)
interp_cop2 :: proc(pc, w: u32) {
	rt := (w >> 16) & 31
	rd := (w >> 11) & 31
	if gte_cmd == nil {
		bad_insn(pc, w) // no GTE: the IOP
		return
	}
	if w & 0x02000000 != 0 {
		gte_cmd(w & 0x1ffffff)
		return
	}
	switch (w >> 21) & 31 {
	case 0x00:
		state.r[rt] = gte_read(rd)
	case 0x02:
		state.r[rt] = gte_read(rd + 32)
	case 0x04:
		gte_write(rd, state.r[rt])
	case 0x06:
		gte_write(rd + 32, state.r[rt])
	case:
		fatal("bad cop2 %#08x at %#08x", w, pc)
	}
}
