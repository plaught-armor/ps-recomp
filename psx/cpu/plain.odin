// The plain interpreter: the PS1's CPU as one loop over a pc, with nothing of
// the program on the host's stack.
//
// Recompiled code, interp_loop and the FLAT interpreter all follow the
// program's calls as calls, which is what makes them fast and what a program
// may break: a longjmp out of an interrupt, an exception handler of its own,
// a thread switch from inside one. Here a call is a jump that sets $ra, an
// exception goes through the vector at 0x80, and a BIOS call is a jump to
// 0xa0, 0xb0 or 0xc0 that the host answers. Load delay slots, address errors
// and overflow traps are the console's too. It is slower than native code, so
// it runs only for the programs that need it.
//
// plain_takeover changes over to it in mid-run. The registers and RAM are the
// whole of a program's state, so it goes on at a guest pc from there and never
// comes back: the host frames under it are abandoned. PLAIN=1 starts a run in
// it; PLAIN=0 refuses to change over, and what would have asked is fatal or
// ignored, as before there was one.
package psx_cpu

import "core:fmt"

import "ps:core"

// What the host's calls into guest code return to: no memory is there.
PLAIN_RETURN :: 0x1ffffff0
// Where a program Exec started returns to (bios exec).
PLAIN_EXEC_RETURN :: 0x1fffffe0

EXC_INT :: 0
EXC_ADEL :: 4
EXC_ADES :: 5
EXC_IBE :: 6
EXC_SYS :: 8
EXC_BP :: 9
EXC_RI :: 10
EXC_CPU :: 11
EXC_OVF :: 12

// The program counter and what an instruction leaves for the next one: all
// that the CPU holds besides state and cop0.
Plain_State :: struct {
	on:       bool,
	pc, next: u32,
	// The instruction at pc is in a branch's delay slot.
	slot:     bool,
	// The load whose register the next instruction still sees unloaded.
	ld_r:     u32,
	ld_v:     u32,
	// The debug registers and BadVaddr, by COP0 number.
	cop0:     [16]u32,
	// An interrupt waits to be taken.
	irq:      bool,
}

plain: Plain_State

@(private = "file")
run: struct {
	// Guest calls from host code open now.
	depth:    int,
	// The nested runs deeper than this end at once: their callers are gone.
	unwind:   int,
	unwinding: bool,
	// What runs once the unwinding is done.
	stash:    Cpu,
	stash_pc: u32,
	// The host call running has set pc itself, or is to be made again.
	jumped:   bool,
	again:    bool,
}

// Whether an interrupt is raised and not masked (Cause bit 10).
irq_line: proc() -> bool
// The kernel's exception handler: called when the pc gets to it, through the
// vector or through a handler of the program's own that goes on to it.
plain_exception: proc()
// A BIOS table's entry fn when the program has replaced it, else 0.
plain_table: proc(vector, fn: u32) -> u32
// The program Exec started has returned.
plain_exec_return: proc()
// The threads' saved registers, made ones the plain interpreter can go on
// from, at a takeover.
plain_threads: proc()
// The kernel exception handler's address, and the vector as it writes it.
PLAIN_KERNEL_HANDLER :: 0xc80
PLAIN_VECTOR :: [4]u32{0x3c1a0000, 0x275a0000 | PLAIN_KERNEL_HANDLER, 0x03400008, 0}

// PLAIN=0: never change over.
plain_never :: proc() -> bool {
	@(static) read, never: bool
	if !read {
		read = true
		never = core.env("PLAIN") == "0"
	}
	return never
}

// Whether the program has put its own code at the exception vector.
plain_vector_changed :: proc "contextless" () -> bool {
	v := PLAIN_VECTOR
	w := (^[4]u32)(&ram[0x80])^
	return w != v && w != {}
}

// Go on in the plain interpreter from pc. Never returns.
plain_takeover :: proc(pc: u32, why: string) -> ! {
	fmt.eprintfln("psx: %s: going on in the plain interpreter from %#08x (present %d)", why, pc, presents)
	plain = {on = true}
	run = {}
	plain_threads()
	plain_goto(pc)
	next_event = min(next_event, state.cycles)
	plain_loop(0)
	fatal("the program returned")
}

// The next instruction is the one at pc: from a host call, in place of the
// return to $ra.
plain_goto :: proc(pc: u32) {
	plain.pc, plain.next, plain.slot = pc, pc + 4, false
	run.jumped = true
}

// Make the host call running again once the next event is due (a wait).
plain_again :: proc() {
	state.cycles = max(state.cycles, next_event)
	run.again = true
}

plain_depth :: proc() -> int {return run.depth}

// End the nested runs deeper than to; the one there goes on at pc with the
// registers now in state.
plain_unwind :: proc(to: int, pc: u32) {
	if run.depth <= to {
		plain_goto(pc)
		return
	}
	run.unwinding, run.unwind = true, to
	run.stash, run.stash_pc = state, pc
}

// The nested runs that a plain_unwind gave up are over: a host caller at
// depth to asks before it goes on, and takes the registers back.
plain_unwound :: proc(to: int) -> bool {
	if !run.unwinding || run.unwind < to {return false}
	run.unwinding = false
	cycles := state.cycles
	state = run.stash
	state.cycles = cycles
	plain_goto(run.stash_pc)
	return true
}

// call under the plain interpreter: guest code run for the host until it
// returns.
plain_call :: proc(addr: u32) {
	if run.unwinding {return}
	saved, jumped := plain, run.jumped
	if run.depth >= 64 {fatal("guest calls from the host nested %d deep at %08x", run.depth, addr)}
	run.depth += 1
	state.r[31] = PLAIN_RETURN
	plain.ld_r, plain.slot = 0, false
	plain.pc, plain.next = addr, addr + 4
	plain_loop(run.depth)
	run.depth -= 1
	irq := plain.irq
	plain.pc, plain.next, plain.slot = saved.pc, saved.next, saved.slot
	plain.ld_r, plain.irq = 0, irq
	run.jumped = jumped
}

// Take an exception before the instruction at pc, or for it.
plain_raise :: proc(code: u32, cop: u32 = 0) {
	if plain.ld_r != 0 {state.r[plain.ld_r], plain.ld_r = plain.ld_v, 0}
	cop0.cause = cop0.cause & 0xff00 | code << 2 | cop << 28 | (0x80000000 if plain.slot else 0)
	cop0.epc = plain.pc - (4 if plain.slot else 0)
	cop0.sr = cop0.sr & ~u32(0x3f) | (cop0.sr << 2) & 0x3c
	plain.pc, plain.next, plain.slot = 0x80000080, 0x80000084, false
}

@(private = "file")
plain_bad_address :: proc(code, a: u32) {
	plain.cop0[8] = a
	plain_raise(code)
}

// Due events, and the interrupt they or a register write left to take. An
// instruction of the GTE is let through first: the console runs it even when
// the interrupt comes on it, and its handler knows to skip it.
@(private = "file")
plain_events :: proc() {
	if state.cycles >= next_event {
		if plain.ld_r != 0 && !plain.slot {
			// The events may look at the registers.
			state.r[plain.ld_r], plain.ld_r = plain.ld_v, 0
		}
		run_events()
	}
	if !plain.irq {return}
	plain.irq = false
	if cop0.sr & 0x401 != 0x401 {return}
	if plain.pc & 0x1fffffff < RAM_SIZE && r32(plain.pc) >> 25 == 0x25 {
		plain.irq = true
		return
	}
	plain_raise(EXC_INT)
}

// The pc is not in the program's part of RAM: the vectors, the kernel's
// functions the host stands for, and the addresses host code returns
// through. False: there is code to run there after all.
@(private = "file")
plain_special :: proc() -> bool {
	p := plain.pc & 0x1fffffff
	host := false
	switch {
	case p == 0x80:
		host = !plain_vector_changed()
	case p == PLAIN_KERNEL_HANDLER:
		host = true
	case p == 0xa0, p == 0xb0, p == 0xc0, p < 0x10000 && dispatch.fixed != nil && dispatch.fixed[p >> 2] != nil && p & 3 == 0:
		if plain.ld_r != 0 {state.r[plain.ld_r], plain.ld_r = plain.ld_v, 0}
		if p > 0xc0 {
			dispatch.fixed[p >> 2]()
		} else {
			if to := plain_table(p, state.r[9]); to != 0 {
				plain_goto(to)
				return true
			}
			at := plain.pc
			run.jumped, run.again = false, false
			host_call(p, true)
			if run.again {
				plain.pc, plain.next = at, at + 4
				return true
			}
			if run.jumped {return true}
		}
		plain_goto(state.r[31])
		return true
	case p == PLAIN_EXEC_RETURN:
		plain_exec_return()
		return true
	}
	if host {
		if plain.ld_r != 0 {state.r[plain.ld_r], plain.ld_r = plain.ld_v, 0}
		plain_exception()
		return true
	}
	if p >= 0x800000 && !(p >= SCRATCH_BASE && p < SCRATCH_BASE + SCRATCH_SIZE) && !(p >= 0x1fc00000 && p < 0x1fc80000) {
		plain_raise(EXC_IBE)
		if !plain_vector_changed() {fatal("jump to %#08x, where there is no memory (ra %#08x)", plain.pc, state.r[31])}
		return true
	}
	return false
}

// Run at the depth given until the code called there returns, or the run is
// given up (plain_unwind).
@(private = "file")
plain_loop :: proc(depth: int) #no_bounds_check {
	r := &state.r
	for {
		if state.cycles >= next_event || plain.irq {
			plain_events()
		}
		pc := plain.pc
		p := pc & 0x1fffffff
		if p - 0x10000 >= 0x800000 - 0x10000 || pc & 3 != 0 {
			if pc == PLAIN_RETURN && depth > 0 {
				if plain.ld_r != 0 {r[plain.ld_r], plain.ld_r = plain.ld_v, 0}
				return
			}
			if pc & 3 != 0 {
				plain_bad_address(EXC_ADEL, pc)
				continue
			}
			if plain_special() {
				if run.unwinding {
					if run.unwind < depth {return}
					plain_unwound(depth)
				}
				continue
			}
			if p - SCRATCH_BASE < SCRATCH_SIZE {
				plain_raise(EXC_IBE)
				continue
			}
		}
		w := p < 0x800000 ? u32((^u32le)(&ram[p & (RAM_SIZE - 1)])^) : lw(pc)
		if .Interp in core.trace.active && core.trace_pc_ok(pc) {core.tracef(.Interp, "%08x %08x", pc, w)}
		state.cycles += CYCLES_PER_INSN

		target := plain.next + 4
		branch := false
		// The register the last instruction loads: it takes its value once
		// this one has read the old, unless this one writes it.
		pr, pv := plain.ld_r, plain.ld_v
		plain.ld_r = 0
		rs := (w >> 21) & 31
		rt := (w >> 16) & 31
		imm := u32(i32(i16(u16(w))))
		a := r[rs]
		b := r[rt]
		addr := a + imm
		// rd's new value, 0 none.
		d, v: u32
		switch w >> 26 {
		case 0x00:
			rd := (w >> 11) & 31
			sa := (w >> 6) & 31
			d = rd
			switch w & 0x3f {
			case 0x00: v = b << sa
			case 0x02: v = b >> sa
			case 0x03: v = u32(i32(b) >> sa)
			case 0x04: v = b << (a & 31)
			case 0x06: v = b >> (a & 31)
			case 0x07: v = u32(i32(b) >> (a & 31))
			case 0x08:
				d = 0
				branch, target = true, a
			case 0x09:
				v = pc + 8
				branch, target = true, a
			case 0x0c:
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_SYS)
				continue
			case 0x0d:
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_BP)
				continue
			case 0x10: v = state.hi
			case 0x11: d = 0; state.hi = a
			case 0x12: v = state.lo
			case 0x13: d = 0; state.lo = a
			case 0x18: d = 0; mult(a, b)
			case 0x19: d = 0; multu(a, b)
			case 0x1a: d = 0; div(a, b)
			case 0x1b: d = 0; divu(a, b)
			case 0x20:
				v = a + b
				if (~(a ~ b) & (a ~ v)) >> 31 != 0 {
					plain.ld_r, plain.ld_v = pr, pv
					plain_raise(EXC_OVF)
					continue
				}
			case 0x21: v = a + b
			case 0x22:
				v = a - b
				if ((a ~ b) & (a ~ v)) >> 31 != 0 {
					plain.ld_r, plain.ld_v = pr, pv
					plain_raise(EXC_OVF)
					continue
				}
			case 0x23: v = a - b
			case 0x24: v = a & b
			case 0x25: v = a | b
			case 0x26: v = a ~ b
			case 0x27: v = ~(a | b)
			case 0x2a: v = i32(a) < i32(b) ? 1 : 0
			case 0x2b: v = a < b ? 1 : 0
			case:
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_RI)
				continue
			}
		case 0x01:
			branch = true
			if (rt & 1 != 0) == (i32(a) >= 0) {target = pc + 4 + imm << 2}
			if rt & 0x1e == 0x10 {d, v = 31, pc + 8}
		case 0x02, 0x03:
			branch, target = true, (pc + 4) & 0xf0000000 | (w & 0x3ffffff) << 2
			if w >> 26 == 3 {d, v = 31, pc + 8}
		case 0x04:
			branch = true
			if a == b {target = pc + 4 + imm << 2}
		case 0x05:
			branch = true
			if a != b {target = pc + 4 + imm << 2}
		case 0x06:
			branch = true
			if i32(a) <= 0 {target = pc + 4 + imm << 2}
		case 0x07:
			branch = true
			if i32(a) > 0 {target = pc + 4 + imm << 2}
		case 0x08:
			d, v = rt, addr
			if (~(a ~ imm) & (a ~ v)) >> 31 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_OVF)
				continue
			}
		case 0x09: d, v = rt, addr
		case 0x0a: d, v = rt, i32(a) < i32(imm) ? 1 : 0
		case 0x0b: d, v = rt, a < imm ? 1 : 0
		case 0x0c: d, v = rt, a & (w & 0xffff)
		case 0x0d: d, v = rt, a | (w & 0xffff)
		case 0x0e: d, v = rt, a ~ (w & 0xffff)
		case 0x0f: d, v = rt, w << 16
		case 0x10:
			rd := (w >> 11) & 31
			if cop0.sr & 0x10000002 == 2 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_CPU, 0)
				continue
			}
			switch rs {
			case 0x00:
				switch rd {
				case COP0_SR, COP0_CAUSE, COP0_EPC, 15:
					plain.ld_r, plain.ld_v = rt, mfc0(rd)
					if rd == COP0_CAUSE && irq_line() {plain.ld_v |= 0x400}
				case 3, 5, 6, 7, 8, 9, 11:
					plain.ld_r, plain.ld_v = rt, plain.cop0[rd]
				case 0, 1, 2, 4, 10:
					plain.ld_r, plain.ld_v = pr, pv
					plain_raise(EXC_RI)
					continue
				case:
					plain.ld_r, plain.ld_v = rt, 0
				}
			case 0x04:
				switch rd {
				case 3, 5, 6, 9, 11: plain.cop0[rd] = b
				case 7: plain.cop0[rd] = b & 0xff80f03f
				case: mtc0(rd, b)
				}
			case 0x10:
				if w & 0x3f == 0x10 {
					rfe()
					irq_check()
				} else {
					plain.ld_r, plain.ld_v = pr, pv
					plain_raise(EXC_RI)
					continue
				}
			case:
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_RI)
				continue
			}
		case 0x12:
			if cop0.sr & 0x40000000 == 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_CPU, 2)
				continue
			}
			if w & 0x02000000 != 0 {
				gte_cmd(w & 0x1ffffff)
			} else {
				rd := (w >> 11) & 31
				switch rs {
				case 0x00: plain.ld_r, plain.ld_v = rt, gte_read(rd)
				case 0x02: plain.ld_r, plain.ld_v = rt, gte_read(rd + 32)
				case 0x04: gte_write(rd, b)
				case 0x06: gte_write(rd + 32, b)
				}
			}
		case 0x11, 0x13:
			if cop := (w >> 26) & 3; cop0.sr & (0x10000000 << cop) == 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_CPU, cop)
				continue
			}
		case 0x20: plain.ld_r, plain.ld_v = rt, lb(addr)
		case 0x21:
			if addr & 1 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_bad_address(EXC_ADEL, addr)
				continue
			}
			plain.ld_r, plain.ld_v = rt, lh(addr)
		case 0x22: plain.ld_r, plain.ld_v = rt, lwl(addr, rt == pr ? pv : b)
		case 0x23:
			if addr & 3 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_bad_address(EXC_ADEL, addr)
				continue
			}
			plain.ld_r, plain.ld_v = rt, lw(addr)
		case 0x24: plain.ld_r, plain.ld_v = rt, lbu(addr)
		case 0x25:
			if addr & 1 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_bad_address(EXC_ADEL, addr)
				continue
			}
			plain.ld_r, plain.ld_v = rt, lhu(addr)
		case 0x26: plain.ld_r, plain.ld_v = rt, lwr(addr, rt == pr ? pv : b)
		case 0x28: sb(addr, b)
		case 0x29:
			if addr & 1 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_bad_address(EXC_ADES, addr)
				continue
			}
			sh(addr, b)
		case 0x2a: swl(addr, b)
		case 0x2b:
			if addr & 3 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_bad_address(EXC_ADES, addr)
				continue
			}
			sw(addr, b)
		case 0x2e: swr(addr, b)
		case 0x32, 0x3a:
			if cop0.sr & 0x40000000 == 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_CPU, 2)
				continue
			}
			if addr & 3 != 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_bad_address(w >> 26 == 0x32 ? EXC_ADEL : EXC_ADES, addr)
				continue
			}
			if w >> 26 == 0x32 {gte_write(rt, lw(addr))} else {sw(addr, gte_read(rt))}
		case 0x30, 0x31, 0x33, 0x38, 0x39, 0x3b:
			if cop := (w >> 26) & 3; cop0.sr & (0x10000000 << cop) == 0 || cop == 0 {
				plain.ld_r, plain.ld_v = pr, pv
				plain_raise(EXC_CPU, cop)
				continue
			}
		case:
			plain.ld_r, plain.ld_v = pr, pv
			plain_raise(EXC_RI)
			continue
		}
		if pr != 0 && pr != plain.ld_r {r[pr] = pv}
		if d != 0 {r[d] = v}
		r[0] = 0
		plain.pc, plain.next, plain.slot = plain.next, target, branch
	}
}
