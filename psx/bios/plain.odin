// The kernel's side of the plain interpreter (psx/cpu/plain.odin): what the
// retail exception handler, ReturnFromException, ChangeTh and longjmp do to
// the registers, done to them. A thread is its TCB and nothing else here.
package psx_bios

import "core:fmt"

import cpu "../cpu"
import io "../io"

// TCB word after sr: the Cause of the exception that saved it.
@(private)
TCB_CAUSE :: 0x98

@(private = "file")
state: struct {
	// Set while an exception walks the interrupt chains: the depth its
	// handler was entered at, else -1 (ReturnFromException).
	chains: int,
	// The exec headers of the programs Exec started and not yet returned.
	execs:  [dynamic]u32,
}

@(init, private = "file")
plain_init :: proc "contextless" () {
	state.chains = -1
	cpu.plain_exception = plain_exception
	cpu.plain_table = plain_table
	cpu.plain_threads = plain_threads
	cpu.plain_exec_return = plain_exec_return
}

// Where each parked thread goes on, as the coroutines had it: 0 for one an
// exception return left, whose pc only its host frames know (switch_to).
@(private)
parked_pc: [MAX_THREADS]u32

// The TCB epc of a thread nothing can go on with, after a takeover.
@(private = "file")
LOST :: 0xfffffff0

@(private = "file")
plain_threads :: proc() {
	state.chains = -1
	clear(&state.execs)
	io.irq_regs.in_handler = false
	bios.rfe = false
	for i in 0 ..< thread_count() {
		t := tcb(i)
		if i == cur_thread || cpu.r32(t + TCB_STATUS) != TCB_USED || cpu.r32(t + TCB_EPC) != TCB_PARKED {continue}
		cpu.w32(t + TCB_EPC, parked_pc[i] if parked_pc[i] != 0 else LOST)
	}
}

// Whether the program asks for more than the host-side kernel can give a run
// that follows its calls: then it goes on in the plain interpreter from pc,
// where the BIOS call it has just made returns to. Not inside an interrupt
// or a mod hook, whose host callers wait.
@(private)
plain_wanted :: #force_inline proc(pc: u32) {
	if cpu.plain.on || !cpu.plain_vector_changed() {return}
	plain_vector_takeover(pc)
}

@(private = "file")
plain_vector_takeover :: proc(pc: u32) {
	if io.irq_regs.in_handler || cpu.mod_depth > 0 || io.events_frozen || cpu.plain_never() {return}
	cpu.plain_takeover(pc, "the program has an exception handler of its own")
}

// ---------------------------------------------------------------- registers

@(private = "file")
save :: proc(t, epc, sr: u32) {
	for v, n in cpu.state.r {
		cpu.w32(t + TCB_REGS + 4 * u32(n), v)
	}
	cpu.w32(t + TCB_EPC, epc)
	cpu.w32(t + TCB_HI, cpu.state.hi)
	cpu.w32(t + TCB_LO, cpu.state.lo)
	cpu.w32(t + TCB_SR, sr)
	cpu.w32(t + TCB_CAUSE, cpu.cop0.cause)
}

// The registers of the TCB the PCB names, and its pc: the end of every
// exception, and where a thread switch lands.
@(private = "file")
return_from_exception :: proc() {
	t := cpu.r32(pcb()) & 0x1fffffff
	if i := tcb_slot(t); i >= 0 {cur_thread = i}
	for n in 1 ..< len(cpu.state.r) {
		cpu.state.r[n] = cpu.r32(t + TCB_REGS + 4 * u32(n))
	}
	cpu.state.hi = cpu.r32(t + TCB_HI)
	cpu.state.lo = cpu.r32(t + TCB_LO)
	cpu.cop0.sr = cpu.r32(t + TCB_SR)
	cpu.rfe()
	pc := cpu.r32(t + TCB_EPC)
	if pc == LOST {cpu.fatal("thread %d was preempted in native code before the plain interpreter took over", cur_thread)}
	cpu.plain_goto(pc)
	io.irq_check()
}

// B(17h).
@(private)
plain_return_from_exception :: proc() {
	if state.chains >= 0 && cpu.plain_depth() > state.chains {
		cpu.plain_unwind(state.chains, 0)
		return
	}
	return_from_exception()
}

// ChangeTh and syscall 3: the running thread goes on at pc when it is
// switched back to.
@(private)
plain_switch :: proc(i: int, pc: u32) {
	save(tcb(cur_thread), pc, cpu.cop0.sr & ~u32(0x3f) | (cpu.cop0.sr << 2) & 0x3c)
	cpu.w32(pcb(), KSEG1 | tcb(i))
	return_from_exception()
}

// The registers of a setjmp buffer, and v0: longjmp, and the hook an
// exception ends in. The pc it goes on at.
@(private)
jmpbuf_load :: proc(buf, v: u32) -> u32 {
	r := &cpu.state.r
	r[31] = cpu.r32(buf)
	r[29] = cpu.r32(buf + 4)
	r[30] = cpu.r32(buf + 8)
	for i in u32(0) ..< 8 {
		r[16 + i] = cpu.r32(buf + 12 + i * 4)
	}
	r[28] = cpu.r32(buf + 44)
	r[2] = v
	return r[31]
}

// ---------------------------------------------------------------- exceptions

// The retail exception handler: the registers into the running thread's TCB,
// then the interrupt chains on the kernel's stack, then the hook, unless one
// of them returned from the exception.
@(private = "file")
plain_exception :: proc() {
	cause := cpu.cop0.cause
	epc := cpu.cop0.epc
	t := cpu.r32(pcb()) & 0x1fffffff
	code := (cause >> 2) & 31
	if code == cpu.EXC_INT && cpu.r32(epc) >> 25 == 0x25 {epc += 4}
	save(t, epc, cpu.cop0.sr)
	switch code {
	case cpu.EXC_SYS:
		plain_syscall(t)
		return
	case cpu.EXC_BP:
		cpu.brk(epc, (cpu.r32(epc) >> 6) & 0xfffff)
		cpu.w32(t + TCB_EPC, epc + 4)
		return_from_exception()
		return
	}
	outer := state.chains
	state.chains = cpu.plain_depth()
	bios.rfe = false
	cpu.state.r[29] = 0x80000000 | EXC_STACK_TOP
	if code == cpu.EXC_INT {
		run_int_chains()
	} else {
		run_int_chains(all = false)
	}
	depth := state.chains
	state.chains = outer
	ended := cpu.plain_unwound(depth) || bios.rfe
	bios.rfe = false
	if ended {
		return_from_exception()
		return
	}
	if bios.hook != 0 {
		cpu.plain_goto(jmpbuf_load(bios.hook, 1))
		return
	}
	if code != cpu.EXC_INT {
		names := [16]string{4 = "address error on a load", 5 = "address error on a store", 6 = "bus error on a fetch", 7 = "bus error", 10 = "reserved instruction", 11 = "coprocessor unusable", 12 = "overflow", 0 ..< 4 = "?", 8 = "?", 9 = "?", 13 ..< 16 = "?"}
		cpu.fatal("exception %d (%s) at %#08x with no handler (word %#08x, address %#08x, ra %#08x)", code, names[code & 15], epc, cpu.r32(epc), cpu.plain.cop0[8], cpu.r32(t + TCB_REGS + 4 * 31))
	}
	return_from_exception()
}

// The kernel's syscall handler, on the registers saved in t.
@(private = "file")
plain_syscall :: proc(t: u32) {
	cpu.w32(t + TCB_EPC, cpu.r32(t + TCB_EPC) + 4)
	sr := cpu.r32(t + TCB_SR)
	switch a0 := cpu.state.r[4]; a0 {
	case 0:
	case 1:
		cpu.w32(t + TCB_REGS + 8, 1 if sr & 0x404 == 0x404 else 0)
		cpu.w32(t + TCB_SR, sr &~ 0x404)
	case 2:
		cpu.w32(t + TCB_SR, sr | 0x404)
	case 3:
		cpu.w32(t + TCB_REGS + 8, 1)
		cpu.w32(pcb(), cpu.state.r[5])
	case:
		deliver_event(0xf0000010, 0x4000)
	}
	return_from_exception()
}

// A BIOS table's entry the program has pointed at code of its own.
@(private = "file")
plain_table :: proc(vector, fn: u32) -> u32 {
	table, count: u32
	switch vector {
	case 0xa0: table, count = A0_TABLE, A0_ENTRIES
	case 0xb0: table, count = B0_TABLE, B0_ENTRIES
	case 0xc0: table, count = C0_TABLE, C0_ENTRIES
	}
	if fn >= count {return 0}
	to := cpu.r32(table + 4 * fn)
	if to == table_entry(vector, fn) {return 0}
	return to
}

// ---------------------------------------------------------------- Exec

// Exec's work once the header is read: the program at pc0 runs on this loop.
@(private)
plain_exec :: proc(hdr, pc0: u32) {
	append(&state.execs, hdr)
	cpu.state.r[31] = cpu.PLAIN_EXEC_RETURN
	cpu.plain_goto(pc0)
}

// LoadExec's: nothing of the caller's is left to return to.
@(private)
plain_exec_reset :: proc() {
	clear(&state.execs)
}

@(private = "file")
plain_exec_return :: proc() {
	if len(state.execs) == 0 {
		fmt.eprintln("bios: the program LoadExec ran returned, running the boot executable again")
		boot_again()
		return
	}
	exec_restore(pop(&state.execs))
	cpu.plain_goto(cpu.state.r[31])
}
