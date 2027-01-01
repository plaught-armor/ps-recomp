// IOP threads (thbase) and semaphores (thsemap). Each thread runs on a
// coroutine of its own, as the EE kernel's do: the interpreter keeps a MIPS
// call frame on the host stack, so a thread that waits leaves its host
// frames suspended there.
//
// Three things run the IOP, each from the EE's side and none inside
// another: a load (loadcore.odin), a command packet the EE sends to a
// module's handler (iop_cmd_deliver), and the EE's events once the IOP's
// clock is due (iop_tick). Each schedules from the caller's coroutine: it
// picks the ready thread of best priority, switches to it, and is switched
// back to when that thread waits, yields, ends, is preempted by a thread of
// better priority it readied, or spends the slice. It stops when no thread
// is ready. Threads still waiting then stay suspended, their coroutines and
// context kept, until a later run finds them ready.
//
// The IOP's clock is r3000's cycle count, which runs ahead of the EE's while
// IOP code runs and is brought up to it (at the EE's 8 cycles per IOP cycle)
// before each run. A DelayThread waits until a cycle count; a tick or a
// delivery that finds no thread ready moves the clock to the first such
// wake within its slice. iop_wake_ee is when, in EE cycles, the EE's events
// tick the IOP next: at a thread's wake, at once while one is ready, at a
// libsd interrupt (libsd.odin), or at a timer's compare (timrman.odin).
//
// A command handler, and a libsd, timer or cdvdman interrupt handler, runs
// on a coroutine of its own, not a thread's: retail runs it in an interrupt
// handler, where it may not wait. One that waits, or spins past its
// budget, is stopped there (th_intr_stop).
//
// Under FLAT (core/flat.odin) there are no coroutines: each thread, and the
// handlers, runs on a flat run of its own (r3000.Flat_Ctx, Iop_Flat), which
// keeps its call chain as data. The scheduler runs a thread's run until it
// ends or stops; a wait, a yield or an end stops it (r3000.flat_block) and
// returns to the HLE call that made it, which returns at once. What that
// call owed its caller after the wait, its v0 and the yield to a better
// thread, is then owed to the thread's resume (th_flat_stopped,
// th_flat_run). A host function that calls guest code and may wait
// inside it (sceSifRpcLoop, sdrdrv's server) runs as a continuation
// (iop_flat_step), not a nested call.
//
// A thread's context: the R3000's r[0..31], hi and lo, cop0's sr, cause and
// epc, frame_ret, tail_depth and its interpreted calls open, saved when it
// leaves the CPU and restored when it gets it back. Its pc and branch state
// are the interpreter's locals, on its coroutine's stack. The cycle count is global time: never saved.
//
// The ready and wait queues are the thread table itself: a thread's status
// says which it is in, and its seq orders it in there. Removing a thread from
// the table removes it from every queue.
package ps2_iop

import "core:fmt"
import "ps:core"
import cpu "../cpu"
import r3000 "ps:psx/cpu"

// A start's priority: the loader thread's, better than every user thread's
// (USER_HIGHEST 9), so a start that starts threads runs to its return
// before them unless it waits.
IOP_START_PRIO :: 8
// The system clock GetSystemTime reads counts the interpreter's cycles at
// the IOP's clock rate.
IOP_CLOCK :: 36_864_000
// EE cycles per IOP cycle: 294.912 MHz to 36.864 MHz.
IOP_EE_RATIO :: 8
// What a tick or a delivery runs threads for: a millisecond of IOP time.
IOP_SLICE :: 36_864
// What a command handler may spend before it is stopped as stuck.
IOP_INTR_BUDGET :: 1 << 20
// The stack command handlers run on, below the packet buffer they read.
IOP_INTR_STACK :: IOP_CMDBUF

KE_ILLEGAL_CONTEXT :: -100
KE_CPUDI :: -102
KE_NO_MEMORY :: -400
KE_ILLEGAL_ATTR :: -401
KE_ILLEGAL_ENTRY :: -402
KE_ILLEGAL_PRIORITY :: -403
KE_ILLEGAL_STACK_SIZE :: -404
KE_ILLEGAL_THID :: -406
KE_UNKNOWN_THID :: -407
KE_UNKNOWN_SEMID :: -408
KE_UNKNOWN_EVFID :: -409
KE_UNKNOWN_MBXID :: -410
KE_UNKNOWN_VPLID :: -411
KE_UNKNOWN_FPLID :: -412
KE_DORMANT :: -413
KE_NOT_DORMANT :: -414
KE_CAN_NOT_WAIT :: -417
KE_SEMA_ZERO :: -419
KE_SEMA_OVF :: -420
KE_EVF_COND :: -421
KE_EVF_MULTI :: -422
KE_EVF_ILPAT :: -423
KE_MBOX_NOMSG :: -424
KE_WAIT_DELETE :: -425
KE_ILLEGAL_MEMBLOCK :: -426
KE_ILLEGAL_MEMSIZE :: -427
KE_NOT_WAIT :: -416
KE_RELEASE_WAIT :: -418

@(private = "file")
PRIO_HIGHEST :: 1
@(private = "file")
PRIO_LOWEST :: 126
// The attr bits this ROM's CreateThread takes: 0x8, 0x01000000 and
// 0x02000000 (user mode, assembler and C entry) and the top three. Any
// other bit is refused with KE_ILLEGAL_ATTR, the no-fill 0x100000 and
// clear-stack 0x200000 among them, so every thread's stack is filled.
@(private = "file")
TH_ATTR_OK :: 0xe300_0008
// The least stack CreateThread takes, and the top part of it left out of
// the 0xff fill.
@(private = "file")
TH_STACK_MIN :: 0x130
@(private = "file")
TH_STACK_TOP :: 0x30
@(private = "file")
SA_ATTR_OK :: 0x101
@(private = "file")
SA_THPRI :: 1 // a semaphore's waiters by priority, else first come
@(private = "file")
EA_MULTI :: 2 // an event flag more than one thread may wait on
@(private = "file")
WEF_OR :: 1 // a wait any of whose bits will do, else all of them
@(private = "file")
WEF_CLEAR :: 0x10 // a wait that clears the flag's bits once met

Th_Status :: enum u8 {
	Dormant,
	Ready,
	Run,
	Wait, // on a semaphore
	Evf, // on an event flag
	Mbx, // on a message box (ReceiveMbx)
	Lock, // on sio2man's transfer lock (th_lock)
	Sleep,
	Delay, // on DelayThread, until wake_at
	Start, // in StartModule, until the start it runs returns
	Fpl, // on a block pool (AllocateFpl)
	Vpl, // on a variable pool (AllocateVpl)
}

Th_Context :: struct {
	r:          [32]u32,
	hi, lo:     u32,
	cop0:       type_of(r3000.cop0),
	frame_ret:  u32,
	tail_depth: int, // its own tail calls (r3000.jump), from 0 when it starts
	// Its interpreted calls open (r3000.interp_top), on its own stack: another
	// thread's records are no outer call of its own to unwind to.
	interp:     ^r3000.Interp_Frame,
}

Iop_Thread :: struct {
	id:                     u32,
	attr, option:           u32,
	entry, stack, stacksize: u32,
	gp, prio:               u32,
	init_prio:              u32, // what it was made with, StartThread's again
	status:                 Th_Status,
	start:                  bool, // a module's start
	exit_delete:            bool, // removed once it is dormant
	seq:                    i64, // its place in its ready or wait queue
	sema:                   u32, // what it waits on: a semaphore's, event flag's, message box's or pool's id
	evf_bits, evf_mode:     u32, // an event flag wait's pattern and mode
	evf_res:                u32, // and where its met bits go, 0 for nowhere
	msg_res:                u32, // where a ReceiveMbx wait's message goes
	pool_size:              u32, // the bytes an AllocateVpl wait asked for
	wakeups:                u32, // WakeupThread calls while it was awake
	intr_off:               bool, // it turned interrupts off (th_intr_off)
	wake:                   u32, // what its wait returns
	wake_at:                u64, // when its Delay ends, IOP cycles
	ctx:                    Th_Context,
	// Where a longjmp left it to go on, on a new host stack (th_longjmp); 0 none.
	resume:                 u32,
	// A longjmp restarted it: a run that ends with $ra not 0 goes on there.
	jumped:                 bool,
	// The $sp at the innermost guest call host code made in it and has open
	// (th_host_call); 0 none.
	host_sp:                u32,
	co:                     ^core.Coroutine,
	flat:                   Iop_Flat,
}

// A thread's flat run under FLAT, and what its resume owes. A native build
// fills it only from a FLAT build's state file, and turns it into the
// thread's coroutine at once (th_cross_resume).
Iop_Flat :: struct {
	run:  ^r3000.Flat_Ctx `snap:"own"`, // emu heap; nil until it first runs
	wait: bool, // it stopped in th_wait
	v0:   bool, // its resume puts the wait's wake in v0 (th_flat_stopped)
	post: bool, // its resume owes an HLE call's yield to a better thread
}

Iop_Sema :: struct {
	id, attr, option: u32,
	count, max:       i32,
	initial:          i32,
}

Iop_Evf :: struct {
	id, attr, option: u32,
	initial, bits:    u32,
}

// A message box, by retail's layout: a ring through the messages' own next
// words in IOP memory, `last` the newest, its next word the oldest; 0 when
// none was ever left. Only `count` says how many are queued: a message's
// next word the guest wrote over after the send changes what a poll takes,
// never whether one is there.
Iop_Mbx :: struct {
	id, attr, option: u32,
	count:            i32,
	last:             u32,
}

// A fixed-size block pool: `blocks` blocks of `block_size` bytes (rounded
// up to 4) from `base`, one sysmem block. The free blocks are a list through
// their own first words, `free` the head, 0 at its end.
Iop_Fpl :: struct {
	id, attr, option:   u32,
	block_size, blocks: u32,
	base, free:         u32,
}

// A pool blocks of any size are cut from: one sysmem block, its blocks one
// after the other from VPL_HEAD in, `units` of 8 bytes in all (vpl_alloc).
// base 0 when sysmem had no room, which CreateVpl does not refuse.
Iop_Vpl :: struct {
	id, attr, option: u32,
	base, units:      u32,
}

// Emulated state, in the emu heap: snapshotted (sif_snap).
iop_sched: struct {
	threads:              [dynamic]Iop_Thread,
	semas:                [dynamic]Iop_Sema,
	evfs:                 [dynamic]Iop_Evf,
	mbxs:                 [dynamic]Iop_Mbx,
	fpls:                 [dynamic]Iop_Fpl,
	vpls:                 [dynamic]Iop_Vpl,
	next_thid, next_semid: u32,
	next_evfid:           u32,
	next_mbxid:           u32,
	next_fplid:           u32,
	next_vplid:           u32,
	strtok:               u32, // sysclib strtok's place in its string, an IOP address
	lock:                 i32, // sio2man's transfer lock, a semaphore's count
	lock_holder:          u32, // the thread that last took it, 0 when given back
	head, tail:           i64, // the next seq at a queue's head, at its tail
	cur:                  u32, // the running thread, 0 on the loader
	loader_intr_off:      bool, // the loader turned interrupts off (th_intr_off)
	resched:              bool, // a thread of better priority than cur became ready
	budget:               bool, // the load's budget is spent
	start_done:           bool, // the EE load's start returned, its v0 in start_result
	start_result:         u32,
	intr:                 bool, // a handler runs, on intr_co
	intr_stop:            Intr_Stop, // why it was stopped
	intr_handler:         u32, // what it runs and its arguments
	intr_a0, intr_a1:     u32,
	intr_v0:              u32, // what it returned, when it returned
	intr_co:              ^core.Coroutine, // made at the first handler
}

Intr_Stop :: enum u8 {
	None,
	Blocked, // it waited or spent its budget
	Call, // it called what the HLE lacks
}

// When the EE's events tick the IOP next, in EE cycles (iop_wake_set). Off
// unless PS_IRX=1. Emulated state: snapshotted (sif_snap).
iop_wake_ee: u64 = max(u64)

// The coroutine a load schedules from. Only set while a load runs. Under
// FLAT there is none; th_entered marks the same span.
when core.FLAT {
	@(private = "file")
	th_entered: bool
} else {
	@(private = "file")
	th_loader: ^core.Coroutine
}

// FLAT: the handlers' flat run (th_intr_flat), emu heap. A native build
// reads it only from a FLAT build's state file (th_cross_resume).
@(private = "file")
th_intr_flat: struct {
	run: ^r3000.Flat_Ctx `snap:"own"`,
}

when core.FLAT {
	// Drops the handlers' run, as co_kill drops the handler coroutine: the
	// calls still on it never return (r3000.flat_free). The next handler
	// makes a new one.
	@(private = "file")
	th_intr_drop :: proc() {
		if th_intr_flat.run == nil {return}
		r3000.flat_free(th_intr_flat.run)
		free(th_intr_flat.run, core.emu_allocator())
		th_intr_flat.run = nil
	}
}

// Emulated state (sif_snap): the handlers' run under FLAT. Each thread's
// run is its Iop_Flat, in iop_sched; the runs themselves are on the emu
// heap.
th_snap :: proc() {
	core.snap_add_flat(&th_intr_flat)
}

// Test-facing (tests/ps2_iop's coroutines), as th_intr_flat.run is file
// private: under FLAT the live flat runs, each thread's and the
// handlers', which stand for what core.co_stack_owner counts otherwise.
// 0 when !FLAT.
th_flat_runs :: proc() -> (n: int) {
	when core.FLAT {
		for t in iop_sched.threads {if t.flat.run != nil {n += 1}}
		if th_intr_flat.run != nil {n += 1}
	}
	return
}

// Why the flat runs a FLAT build's state file loaded into a native build
// holds are none this build goes on from (th_cross_resume), or "": a
// handler's run not ended, a game task's, or records th_cross_go cannot
// rebuild. Host code open in a run is an HLE call that stopped (on top), or
// one that went on as a continuation this build knows (th_cross_cont), right
// above it.
th_cross_refuse :: proc() -> (why: string, id: u32) {
	if x := th_intr_flat.run; x != nil && !x.ended {return "an IOP handler's run was open", 0}
	for t in iop_sched.threads {
		x := t.flat.run
		if x == nil {continue}
		if x.task {return "an IOP game task's run was open", t.id}
		if int(x.depth) > len(x.frames) {return "an IOP run's call records are cut short", t.id}
		fs := x.frames[:x.depth]
		for f, i in fs {
			switch {
			case f.kind == .Task:
				return "an IOP game task's call was open", t.id
			case f.kind == .Cont:
				if i == 0 || !fs[i - 1].host {return "an IOP continuation with no host call under it", t.id}
				if u32(f.slot) >= x.hosts {return "an IOP continuation past the run's", t.id}
				switch x.host[f.slot].tag {
				case FLAT_RPC_LOOP, FLAT_SDR_SERVE, FLAT_RPC_EXEC:
				case:
					return "an IOP continuation of a kind this build does not resume", t.id
				}
			case f.host:
				if i + 1 < len(fs) && fs[i + 1].kind != .Cont {return "IOP host code was open under guest code", t.id}
			}
		}
	}
	return "", 0
}

when !core.FLAT {
	// One IOP thread's flat run, copied out before the load lets go of it
	// (th_cross_resume); on the emulated heap, as the coroutine that reads it.
	@(private = "file")
	Th_Cross :: struct {
		id:        u32,
		pc:        u32,
		frame_ret: u32,
		enter:     bool,
		// What the run's resume owed (Iop_Flat).
		v0, post:  bool,
		frames:    []r3000.Flat_Frame,
		host:      [r3000.FLAT_HOST]r3000.Flat_Host,
	}

	// Makes each IOP thread's coroutine from the flat run a FLAT build's
	// state file left it, and lets go of the runs: the threads with none
	// start at their entry, as th_main does. The handlers' run (ended:
	// th_cross_refuse) the load frees with the other FLAT-only state.
	th_cross_resume :: proc() {
		s := &iop_sched
		s.intr_co = nil
		th_loader = nil
		for &t in s.threads {
			t.co = nil
			x := t.flat.run
			if x == nil {continue}
			// The record and its frames are the coroutine's own
			// (co_create_owned): co_kill frees them, even when the thread
			// is deleted before its run returns.
			head := (size_of(Th_Cross) + 15) &~ 15
			t.co = core.co_create_owned(th_cross_main, head + int(x.depth) * size_of(r3000.Flat_Frame), core.emu_allocator())
			c := (^Th_Cross)(t.co.arg)
			c^ = {
				id        = t.id,
				pc        = x.pc,
				frame_ret = x.frame_ret,
				enter     = x.enter,
				v0        = t.flat.v0,
				post      = t.flat.post,
				host      = x.host,
			}
			if x.depth > 0 {
				c.frames = ([^]r3000.Flat_Frame)(uintptr(c) + uintptr(head))[:x.depth]
				copy(c.frames, x.frames[:x.depth])
			}
			// The run's own blocks: the IOP's shadow stacks are on the emu
			// heap (r3000 flat_allocator). Their LEARN runs are not ended.
			delete(x.frames, core.emu_allocator())
			free(x, core.emu_allocator())
			t.flat = {}
		}
	}

	// A thread's coroutine after a FLAT build's state loaded: what the run's
	// resume owed (th_flat_run), then its calls (th_cross_go), then
	// ExitThread, as th_main's.
	@(private = "file")
	th_cross_main :: proc(arg: rawptr) {
		c := (^Th_Cross)(arg)
		id := c.id
		t := th_find(id)
		th_restore(t)
		r3000.frame_ret, r3000.tail_depth, r3000.interp_top = 0, 0, nil
		if c.v0 {r3000.state.r[2] = t.wake}
		if c.post && iop_sched.resched {th_preempt()}
		th_cross_go(c, th_find(id).jumped)
		// c is the coroutine's own (co_create_owned): co_kill frees it.
		th_exit()
	}

	// c's calls, innermost first, as th_main's longjmp resume runs a thread:
	// a run of guest records goes on at its pc as one jump (th_cross_jump),
	// each `jr $ra` in it a jump to the $ra the guest stack gave back, until
	// the run's outermost call returns. Under it is host code: an HLE call
	// that returns to its link, or a continuation that goes on as the native
	// code it stands for (th_cross_cont). The thread's first call's return
	// ends it. jumped: a longjmp restarted the thread (th_longjmp).
	@(private = "file")
	th_cross_go :: proc(c: ^Th_Cross, jumped: bool) {
		if c.enter {
			// The run's first call is owed: th_main's.
			if jumped {th_cross_jump(c.pc, 0)} else {r3000.call(c.pc)}
			return
		}
		fs := c.frames
		k := len(fs)
		pc := c.pc
		for k > 0 {
			j := k
			for j > 0 && !fs[j - 1].host && fs[j - 1].kind != .Cont {j -= 1}
			if j < k {
				// frame_ret while record j's callee runs: the next record
				// saved it, or the run did on top.
				th_cross_jump(pc, fs[j + 1].outer if j + 1 < len(fs) else c.frame_ret)
				if j == 0 {return}
				k = j
			}
			k -= 1
			f := fs[k]
			if f.kind == .Cont {
				th_cross_cont(&c.host[f.slot])
				continue
			}
			// An HLE call returns: to its link, or, a tail call, where $ra
			// says. The thread's first call ends it.
			if f.kind == .Base {return}
			pc = f.ret if f.kind == .Call else r3000.state.r[31]
		}
	}

	// Go on at pc until a return to bound, frame_ret meanwhile.
	@(private = "file")
	th_cross_jump :: proc(pc, bound: u32) {
		r3000.frame_ret = bound
		for p := pc; p != bound; p = r3000.state.r[31] {
			r3000.jump_unknown(0, p)
		}
	}

	// The native code continuation h stands for goes on from where its last
	// step left it, then its HLE call returns (hle_return).
	@(private = "file")
	th_cross_cont :: proc(h: ^r3000.Flat_Host) {
		switch h.tag {
		case FLAT_RPC_LOOP:
			rpc_loop_cross(h)
		case FLAT_SDR_SERVE:
			sdr_serve_cross(h)
		case FLAT_RPC_EXEC:
			rpc_exec_cross(h)
		case:
			r3000.fatal("iop: flat continuation %d resumed", h.tag)
		}
	}
}

// FLAT: an IOP run is live. Never at an EE frame boundary, where the IOP
// has returned to the EE: a snapshot there would miss the run's host frames.
th_flat_busy :: proc() -> bool {
	when core.FLAT {return r3000.flat_cur != nil} else {return false}
}

th_init :: proc() {
	s := &iop_sched
	for &t in s.threads {th_drop(&t)}
	when core.FLAT {th_intr_drop()} else {if s.intr_co != nil {core.co_kill(s.intr_co)}}
	clear(&s.threads)
	clear(&s.semas)
	clear(&s.evfs)
	clear(&s.mbxs)
	clear(&s.fpls)
	clear(&s.vpls)
	s^ = {
		threads    = s.threads,
		semas      = s.semas,
		evfs       = s.evfs,
		mbxs       = s.mbxs,
		fpls       = s.fpls,
		vpls       = s.vpls,
		next_thid  = 1,
		next_semid = 1,
		next_evfid = 1,
		next_mbxid = 1,
		next_fplid = 1,
		next_vplid = 1,
		lock       = 1,
		head       = -1,
	}
	iop_wake_ee = max(u64)
}

th_find :: proc(id: u32) -> ^Iop_Thread {
	for &t in iop_sched.threads {
		if t.id == id {return &t}
	}
	return nil
}

@(private = "file")
sema_find :: proc(id: u32) -> ^Iop_Sema {
	for &m in iop_sched.semas {
		if m.id == id {return &m}
	}
	return nil
}

// A dormant thread; its context starts with `gp` and the stack's top.
th_new :: proc(entry, stack, stacksize, gp, prio: u32) -> ^Iop_Thread {
	s := &iop_sched
	append(&s.threads, Iop_Thread{id = s.next_thid, entry = entry, stack = stack, stacksize = stacksize, gp = gp, prio = prio, init_prio = prio})
	s.next_thid += 1
	t := &s.threads[len(s.threads) - 1]
	th_reset(t)
	return t
}

@(private = "file")
th_reset :: proc(t: ^Iop_Thread) {
	t.ctx = {cop0 = r3000.cop0}
	t.ctx.r[28] = t.gp
	t.ctx.r[29] = t.stack + t.stacksize - 16
	t.wakeups = 0
	t.intr_off = false
	t.resume, t.jumped, t.host_sp = 0, false, 0
}

// The interrupt state CpuSuspendIntr stores when interrupts were on, as
// INTRMANI (the IOP-mode intrman a PS2 boot loads; INTRMANP is the PS1
// mode's) stores it: the old value of the global interrupt-enable register,
// 1 on and 0 off. CpuResumeIntr writes the state back to that register, so
// only its bit 0 counts.
INTR_ON_STATE :: 1

// Whether the running context has turned interrupts off with
// CpuDisableIntr or CpuSuspendIntr. Retail has one global register for
// this; here it is per thread and the loader's own, which differs from that
// only when a thread switches away with interrupts off, which retail does
// not let it do: nothing preempts it then, and WaitSema, SleepThread and
// DelayThread return -102. A handler always runs with them off. Nothing in the HLE is held
// off by it: it only shapes what those calls return.
th_intr_off :: proc() -> bool {
	s := &iop_sched
	if s.intr {return true}
	if t := th_find(s.cur); t != nil {return t.intr_off}
	return s.loader_intr_off
}

// Sets th_intr_off for the running context; a handler's stays off.
th_intr_set :: proc(off: bool) {
	s := &iop_sched
	if s.intr {return}
	if t := th_find(s.cur); t != nil {
		t.intr_off = off
	} else {
		s.loader_intr_off = off
	}
}

th_ready :: proc(t: ^Iop_Thread, head := false) {
	s := &iop_sched
	t.status = .Ready
	if head {
		t.seq = s.head
		s.head -= 1
	} else {
		t.seq = s.tail
		s.tail += 1
	}
}

// Readies t from the running thread, which yields once its call returns
// when t's priority is better.
@(private = "file")
th_wake :: proc(t: ^Iop_Thread, v: u32) {
	t.wake = v
	th_ready(t)
	if c := th_find(iop_sched.cur); c != nil && t.prio < c.prio {iop_sched.resched = true}
}

// ------------------------------------------------------------- the scheduler

// Runs ready threads from the calling coroutine until none is ready, the
// clock reaches `until` (the budget), or the start returned from a failed
// load. With `idle`, no thread ready moves the clock to the first wake
// before `until`, and they run on from there.
th_schedule :: proc(until: u64, idle := false) {
	s := &iop_sched
	when core.FLAT {
		assert(!th_entered && s.cur == 0, "iop: the scheduler entered while the IOP runs")
		th_entered = true
	} else {
		assert(th_loader == nil && s.cur == 0, "iop: the scheduler entered while the IOP runs")
		th_loader = core.co_current
	}
	frame, depth, interp := r3000.frame_ret, r3000.tail_depth, r3000.interp_top
	s.budget = false
	s.resched = false
	r3000.next_event = until
	r3000.run_events = th_budget
	for !s.budget && !(s.start_done && load_ee_failed()) {
		th_due()
		t := th_pick()
		if t == nil {
			w := th_next_wake()
			if !idle || w > until {break}
			r3000.state.cycles = w
			continue
		}
		id := t.id
		t.status = .Run
		s.cur = id
		when core.FLAT {
			th_flat_run(t)
		} else {
			if t.co == nil {t.co = core.co_create(th_main, rawptr(uintptr(id)))}
			core.co_switch(t.co)
			// A longjmp left its host stack for good: dropped, a new one next time.
			if t = th_find(id); t != nil && t.resume != 0 {th_drop(t)}
		}
		s.cur = 0
		if t = th_find(id); t != nil && t.status == .Dormant {
			// A StartModule's start ended: its caller wakes, and a failed
			// one's undo may have deleted it.
			if t.start {load_start_finish(id)}
			if t = th_find(id); t != nil {th_stop(t)}
		}
	}
	th_due()
	r3000.next_event = IOP_EVENT_OFF
	r3000.run_events = proc() {}
	// A suspended thread's call has not restored them; a deleted one never will.
	r3000.frame_ret, r3000.tail_depth, r3000.interp_top = frame, depth, interp
	when core.FLAT {th_entered = false} else {th_loader = nil}
}

// Readies the delayed threads whose wake the clock reached, in the order
// they began to wait.
@(private = "file")
th_due :: proc() {
	now := r3000.state.cycles
	for {
		first: ^Iop_Thread
		for &t in iop_sched.threads {
			if t.status == .Delay && t.wake_at <= now && (first == nil || t.seq < first.seq) {first = &t}
		}
		if first == nil {return}
		th_ready(first)
	}
}

// The first delayed thread's wake, max(u64) when none is delayed.
@(private = "file")
th_next_wake :: proc() -> u64 {
	w := max(u64)
	for t in iop_sched.threads {
		if t.status == .Delay {w = min(w, t.wake_at)}
	}
	return w
}

// Brings the IOP's clock up to EE cycle `now`.
iop_sync :: proc(now: u64) {
	r3000.state.cycles = max(r3000.state.cycles, now / IOP_EE_RATIO)
}

// Sets iop_wake_ee from the threads, at once while one is ready, else at the
// first wake, from libsd's interrupts (sd_next_ee), the timers' compares
// (tim_next_ee), cdvdman's read callback (cd_next_ee), sifman's DMA
// completion callbacks (sif_dma_next_ee) and the vblank handlers' next
// edge (vbl_next_ee). The EE's next event moves up to it, unless the EE is
// handling events, which ends with update_next_event.
iop_wake_set :: proc() {
	iop_wake_ee = iop_next_ee()
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.state.next_event, iop_wake_ee)}
}

// The EE cycle the IOP next has work at, as iop_wake_set takes it: at once
// while a thread is ready, else the first of the threads' wakes and the
// interrupts due; max(u64) when none is.
iop_next_ee :: proc() -> u64 {
	w := th_next_wake()
	if th_pick() != nil {w = r3000.state.cycles}
	return min(w if w == max(u64) else w * IOP_EE_RATIO, sd_next_ee(), tim_next_ee(), cd_next_ee(), sif_dma_next_ee(), vbl_next_ee())
}

// Runs the interrupt handlers due by EE cycle `now`: libsd's, then the
// timers' compares, then cdvdman's pending read callback, then sifman's DMA
// completion callbacks, then the vblank handlers.
iop_intr_run :: proc(now: u64) {
	sd_intr_run(now)
	tim_intr_run()
	cd_intr_run()
	sif_dma_intr_run(now)
	vbl_intr_run()
}

// The EE's events at EE cycle `now`, the IOP's wake due: runs libsd's due
// interrupt handlers, then the timers' due compare handlers, then cdvdman's
// pending read callback, then sifman's DMA completion callbacks due, then the
// vblank handlers due, then its threads for a slice.
iop_tick :: proc(now: u64) {
	t := cpu.prof_start()
	defer cpu.prof_end(.IOP, t)
	iop_sync(now)
	iop_intr_run(now)
	iop_sched.start_done = false
	th_schedule(r3000.state.cycles + IOP_SLICE, idle = true)
	iop_wake_set()
}

// The ready thread of best priority, first in its queue.
@(private = "file")
th_pick :: proc() -> ^Iop_Thread {
	best: ^Iop_Thread
	for &t in iop_sched.threads {
		if t.status != .Ready {continue}
		if best == nil || t.prio < best.prio || t.prio == best.prio && t.seq < best.seq {best = &t}
	}
	return best
}

// A thread's coroutine: its entry, then ExitThread.
@(private = "file")
th_main :: proc(arg: rawptr) {
	t := th_find(u32(uintptr(arg)))
	entry, resume := t.entry, t.resume
	t.resume = 0
	th_restore(t)
	if resume != 0 {
		// Learned and recompiled code returns at each `jr $ra`, wherever
		// it goes: no host frame below is its caller's, so go on there,
		// until the entry's return to 0.
		for pc := resume; pc != 0; pc = r3000.state.r[31] {
			r3000.jump_unknown(0, pc)
		}
	} else {
		r3000.call(entry)
	}
	th_exit()
}

// longjmp in the running thread to pc with sp, its registers already the
// jmp_buf's and v0 setjmp's second return: the thread goes on at pc on a
// new host stack, the one it ran on dropped with every host frame on it
// (interpreted runs, learned and recompiled code, this HLE call). The
// guest stack holds all those frames' code still needs: each `jr $ra`
// into them goes on as a jump (no interpreted call is open to return to),
// and the thread ends at its entry's return as before (frame_ret 0, th_reset
// leaves $ra 0). False, nothing changed, in a handler, or when the setjmp
// was made inside a guest call host code has open (th_host_call): that host
// code would never go on.
th_longjmp :: proc(pc, sp: u32) -> bool {
	s := &iop_sched
	if s.intr || s.cur == 0 {return false}
	t := th_find(s.cur)
	if t == nil || t.host_sp != 0 && sp < t.host_sp {return false}
	if cpu.debug >= 1 {fmt.eprintfln("iop: thread %d longjmp to %08x", t.id, pc)}
	th_save(t)
	t.ctx.frame_ret, t.ctx.tail_depth, t.ctx.interp = 0, 0, nil
	t.host_sp = 0
	t.resume = pc
	t.jumped = true
	th_ready(t, head = true)
	when core.FLAT {
		r3000.flat_block("an IOP longjmp")
	} else {
		core.co_switch(th_loader)
		unreachable()
	}
	return true
}

// Host code's call of guest code at addr in the running thread (an RPC
// server's function, a handler sdrdrv serves): a longjmp to a setjmp made
// inside it is refused (th_longjmp).
th_host_call :: proc(addr: u32) {
	t := th_find(iop_sched.cur)
	if t == nil {
		r3000.call(addr)
		return
	}
	id, outer := t.id, t.host_sp
	t.host_sp = r3000.state.r[29]
	r3000.call(addr)
	if t = th_find(id); t != nil {t.host_sp = outer}
}

// FLAT: th_main and th_yield's resume for the running thread t (a pointer
// into iop_sched.threads, good only until the run). Its run
// starts at its entry when it has none; else it goes on, after what its
// stop owed (th_flat_stopped): v0, and the yield to a better thread its HLE
// call would make once the wait returned. A run that ends is the thread's
// ExitThread.
@(private = "file")
th_flat_run :: proc(t: ^Iop_Thread) {
	when core.FLAT {
		f := &t.flat
		th_restore(t)
		if t.resume != 0 {
			// A longjmp: its run is dropped, a new one goes on there (th_longjmp).
			th_drop(t)
			f.run = new(r3000.Flat_Ctx, core.emu_allocator())
			r3000.flat_start(f.run, t.resume)
			t.resume = 0
		} else if f.run == nil {
			f.run = new(r3000.Flat_Ctx, core.emu_allocator())
			r3000.flat_start(f.run, t.entry)
		} else {
			if f.v0 {r3000.state.r[2] = t.wake}
			post := f.post
			f.wait, f.v0, f.post = false, false, false
			if post && iop_sched.resched {
				// th_preempt, before the run goes on: v0 is the call's.
				iop_sched.resched = false
				th_ready(t, head = true)
				th_save(t)
				return
			}
		}
		// The run may create threads, growing iop_sched.threads: t is found
		// again by id, not trusted past it.
		id := t.id
		if r3000.flat_run(f.run) {
			now := th_find(id)
			assert(now != nil, "iop: the running thread gone during its run")
			if ra := r3000.state.r[31]; now.jumped && ra != 0 {
				// As th_main's loop: the guest goes on at $ra, on a new run.
				th_save(now)
				now.resume = ra
				th_ready(now, head = true)
				return
			}
			th_end(now)
		}
	}
}

// FLAT: the HLE call of the running thread stopped it (a wait, a yield or
// an end) before returning v. What it would do once the thread runs again
// is owed to th_flat_run: v0, v or a wait's wake, and its resched check.
// Nothing on a handler's run, which is dropped.
th_flat_stopped :: proc(v: u32) {
	when core.FLAT {
		t := th_find(iop_sched.cur)
		if t == nil {return}
		if t.flat.wait {
			t.flat.v0 = true
		} else {
			t.ctx.r[2] = v
		}
		t.flat.post = true
	}
}

// Drops a thread's coroutine or flat run.
@(private = "file")
th_drop :: proc(t: ^Iop_Thread) {
	when !core.FLAT {
		if t.co != nil {
			core.co_kill(t.co)
			t.co = nil
		}
	}
	when core.FLAT {
		if t.flat.run != nil {
			r3000.flat_free(t.flat.run)
			free(t.flat.run, core.emu_allocator())
		}
		t.flat = {}
	}
}

// Drops a dormant thread's coroutine, and the thread itself when it asked
// to be deleted; the RPC queues it served go (rpc_thread_gone).
@(private = "file")
th_stop :: proc(t: ^Iop_Thread) {
	t := t
	id := t.id
	if t.start {
		load_start_gone(id) // it may delete the module's other threads, and t moves
		if t = th_find(id); t == nil {return}
	}
	rpc_thread_gone(id)
	th_drop(t)
	if t.exit_delete {th_remove(id)}
}

@(private = "file")
th_remove :: proc(id: u32) {
	s := &iop_sched
	for t, i in s.threads {
		if t.id != id {continue}
		assert(t.co == nil, "iop: thread removed with its coroutine")
		sys_free(t.stack)
		ordered_remove(&s.threads, i)
		return
	}
}

@(private = "file")
th_save :: proc(t: ^Iop_Thread) {
	t.ctx = {
		r          = r3000.state.r,
		hi         = r3000.state.hi,
		lo         = r3000.state.lo,
		cop0       = r3000.cop0,
		frame_ret  = r3000.frame_ret,
		tail_depth = r3000.tail_depth,
		interp     = r3000.interp_top,
	}
}

@(private = "file")
th_restore :: proc(t: ^Iop_Thread) {
	r3000.state.r = t.ctx.r
	r3000.state.hi = t.ctx.hi
	r3000.state.lo = t.ctx.lo
	r3000.cop0 = t.ctx.cop0
	r3000.frame_ret = t.ctx.frame_ret
	r3000.tail_depth = t.ctx.tail_depth
	r3000.interp_top = t.ctx.interp
}

// Takes the running thread, its status already set, off the CPU, and puts
// its context back once the loader runs it again. Under FLAT it stops the
// thread's run and returns at once; th_flat_run puts the context back.
@(private = "file")
th_yield :: proc() {
	id := iop_sched.cur
	th_save(th_find(id))
	when core.FLAT {
		r3000.flat_block("an IOP thread switch")
	} else {
		core.co_switch(th_loader)
		th_restore(th_find(id))
	}
}

// The running thread back to the head of its ready queue.
th_preempt :: proc() {
	iop_sched.resched = false
	t := th_find(iop_sched.cur)
	if t == nil {return}
	th_ready(t, head = true)
	th_yield()
}

// run_events while the IOP runs: the budget is spent. The running thread
// stays ready, first in its queue, its context saved; a command handler is
// stopped. Under FLAT, native code cannot be stopped: the clock stays past
// the budget, so the next events check once it returned stops the run.
@(private = "file")
th_budget :: proc() {
	when core.FLAT {
		if !r3000.flat_can_stop() {
			r3000.flat_put_off()
			return
		}
	}
	if iop_sched.intr {
		th_intr_stop(.Blocked)
		return
	}
	if iop_sched.cur == 0 {return}
	iop_sched.budget = true
	th_preempt()
}

// The running thread waits; what its waker gave, or KE_CAN_NOT_WAIT on the
// loader. A command handler that waits is stopped. Under FLAT the wait only
// begins: what it returns is KE_OK, and the wake is the resume's (Iop_Flat).
@(private = "file")
th_wait :: proc(status: Th_Status, sema: u32 = 0) -> u32 {
	s := &iop_sched
	if s.intr {
		th_intr_stop(.Blocked)
		return ke(KE_CAN_NOT_WAIT)
	}
	t := th_find(s.cur)
	if t == nil {return ke(KE_CAN_NOT_WAIT)}
	t.status = status
	t.sema = sema
	t.seq = s.tail
	s.tail += 1
	t.wake = KE_OK
	when core.FLAT {t.flat.wait = true}
	th_yield()
	return th_find(s.cur).wake
}

// StartModule's caller waits for the start it runs (load_start_finish).
th_start_wait :: proc() -> u32 {
	return th_wait(.Start)
}

// Thread id, waiting in StartModule, wakes with v.
th_start_wake :: proc(id, v: u32) {
	if th_start_waits(id) {th_wake(th_find(id), v)}
}

// Whether thread id is there and waits in StartModule.
th_start_waits :: proc(id: u32) -> bool {
	t := th_find(id)
	return t != nil && t.status == .Start
}

// Deletes each thread but `keep` and the running one whose stack lies in
// `blocks`, which a failed StartModule frees: their RPC queues go, and the
// transfer lock one holds is given back.
th_kill_in :: proc(blocks: []Sys_Block, keep: u32) {
	s := &iop_sched
	kill := make([dynamic]u32, 0, 8, context.temp_allocator)
	for t in s.threads {
		if t.id != keep && t.id != s.cur && sys_in(blocks, t.stack) {append(&kill, t.id)}
	}
	for id in kill {
		t := th_find(id)
		if t == nil {continue} // a start's failure deleted it already
		if s.lock_holder == id {th_unlock()}
		t.status, t.exit_delete = .Dormant, true
		th_stop(t)
	}
}

// SleepThread: the running thread sleeps, unless a wakeup came while it was
// awake, which it uses up. What its sleep returns.
th_sleep :: proc() -> u32 {
	t := th_find(iop_sched.cur)
	if t != nil && t.wakeups > 0 {
		t.wakeups -= 1
		return KE_OK
	}
	return th_wait(.Sleep)
}

// The running thread waits until IOP cycle `at` as a delayed one, so the
// scheduler wakes it with DelayThread's; at once when `at` is not ahead
// (vblank.odin). A handler is stopped even then: retail refuses a wait in
// an interrupt handler before it looks at what it would wait for.
th_wait_until :: proc(at: u64) -> u32 {
	if iop_sched.intr {
		th_intr_stop(.Blocked)
		return ke(KE_CAN_NOT_WAIT)
	}
	if at <= r3000.state.cycles {return KE_OK}
	if t := th_find(iop_sched.cur); t != nil {t.wake_at = at}
	return th_wait(.Delay)
}

// The running thread waits for its RPC's RPC_END (sifclient.odin), on what
// retail's sifcmd keeps an event flag for, so no WakeupThread ends it.
th_rpc_wait :: proc() -> u32 {
	v := th_wait(.Wait)
	// Its callers return 0, not the wake: under FLAT the resume keeps it.
	when core.FLAT {
		if t := th_find(iop_sched.cur); t != nil {t.flat.wait = false}
	}
	return v
}

// Readies thread id if it waits so; else nothing, the flag retail would set
// being one nobody waits on.
th_rpc_wake :: proc(id: u32) {
	if t := th_find(id); t != nil && t.status == .Wait && t.sema == 0 {th_wake(t, KE_OK)}
}

// WakeupThread(id): readies thread id if it sleeps, else counts a wakeup.
th_wakeup :: proc(id: u32) -> u32 {
	if id == 0 {return ke(KE_ILLEGAL_THID)}
	t := th_find(id)
	if t == nil {return ke(KE_UNKNOWN_THID)}
	if t.id == iop_sched.cur {return ke(KE_ILLEGAL_THID)}
	if t.status == .Dormant {return ke(KE_DORMANT)}
	if t.status == .Sleep {
		th_wake(t, KE_OK)
	} else {
		t.wakeups += 1
	}
	return KE_OK
}

// ReleaseWaitThread(id), iReleaseWaitThread(id): thread id's wait, of any kind, ends with
// KE_RELEASE_WAIT. A StartModule caller released so returns at once; the
// start it ran goes on, and its end finds no caller to wake.
th_release_wait :: proc(id: u32) -> u32 {
	if id == 0 {return ke(KE_ILLEGAL_THID)}
	t := th_find(id)
	if t == nil {return ke(KE_UNKNOWN_THID)}
	if t.id == iop_sched.cur {return ke(KE_ILLEGAL_THID)}
	#partial switch t.status {
	case .Wait, .Evf, .Mbx, .Lock, .Sleep, .Delay, .Start, .Fpl, .Vpl:
		th_wake(t, ke(KE_RELEASE_WAIT))
		return KE_OK
	}
	return ke(KE_NOT_WAIT)
}

// Ends the running thread; the loader drops its coroutine. A start's end
// is its return, v0 its result. Under FLAT it stops the thread's run and
// returns.
th_exit :: proc(delete := false) {
	t := th_find(iop_sched.cur)
	if t == nil {return}
	th_end(t, delete)
	when core.FLAT {
		r3000.flat_block("an IOP thread's end")
	} else {
		core.co_switch(th_loader)
		unreachable()
	}
}

// Thread t ends: dormant, and a start's v0 is its result.
@(private = "file")
th_end :: proc(t: ^Iop_Thread, delete := false) {
	if t.start {load_start_end(t.id, r3000.state.r[2])}
	t.status = .Dormant
	t.exit_delete ||= delete
}

// An HLE call failed in the running thread. In a start the load fails once
// the start returns, or at once at its IOP_START_GAPS-th; any other thread,
// or a command handler, is stopped there, dormant.
th_call_failed :: proc() {
	if iop_sched.intr {
		th_intr_stop(.Call)
		return
	}
	t := th_find(iop_sched.cur)
	if t == nil || t.start {
		gaps := load_gap(t.id if t != nil else 0)
		if t != nil && gaps >= IOP_START_GAPS {
			fmt.eprintfln("iop: start stopped after %d failed calls", gaps)
			th_exit()
		}
		return
	}
	fmt.eprintfln("iop: thread %d stopped", t.id)
	th_exit()
}

// Runs handler `handler` (a command's or an interrupt's) with arguments a0
// and a1, on the handler coroutine, for at most IOP_INTR_BUDGET cycles; why
// it stopped early, if it did. The context it ran in is put back: no
// thread's is lost.
th_intr :: proc(handler, a0, a1: u32) -> Intr_Stop {
	s := &iop_sched
	when core.FLAT {
		assert(!th_entered && s.cur == 0, "iop: a handler run while the IOP runs")
	} else {
		assert(th_loader == nil && s.cur == 0, "iop: a handler run while the IOP runs")
	}
	saved := Th_Context{r3000.state.r, r3000.state.hi, r3000.state.lo, r3000.cop0, r3000.frame_ret, r3000.tail_depth, r3000.interp_top}
	when !core.FLAT {
		if s.intr_co == nil {s.intr_co = core.co_create(th_intr_main, nil)}
	}
	s.intr, s.intr_stop = true, .None
	s.intr_handler, s.intr_a0, s.intr_a1 = handler, a0, a1
	r3000.interp_top = nil // a handler has no outer interpreted call
	when core.FLAT {th_entered = true} else {th_loader = core.co_current}
	r3000.next_event = r3000.state.cycles + IOP_INTR_BUDGET
	r3000.run_events = th_budget
	when core.FLAT {
		// th_intr_main's one handler, on the handlers' run: a stopped one
		// is dropped after (th_intr_drop), the next making a new one.
		if th_intr_flat.run == nil {th_intr_flat.run = new(r3000.Flat_Ctx, core.emu_allocator())}
		r := &r3000.state.r
		r[4], r[5] = a0, a1
		r[29] = IOP_INTR_STACK - 16
		r3000.flat_start(th_intr_flat.run, handler)
		if r3000.flat_run(th_intr_flat.run) {s.intr_v0 = r[2]}
	} else {
		core.co_switch(s.intr_co)
	}
	when core.FLAT {th_entered = false} else {th_loader = nil}
	r3000.next_event = IOP_EVENT_OFF
	r3000.run_events = proc() {}
	s.intr = false
	when core.FLAT {
		if s.intr_stop != .None {th_intr_drop()}
	} else {
		if s.intr_stop != .None && s.intr_co != nil {
			core.co_kill(s.intr_co)
			s.intr_co = nil
		}
	}
	r3000.state.r, r3000.state.hi, r3000.state.lo = saved.r, saved.hi, saved.lo
	r3000.cop0, r3000.frame_ret, r3000.tail_depth = saved.cop0, saved.frame_ret, saved.tail_depth
	r3000.interp_top = saved.interp
	return s.intr_stop
}

when !core.FLAT {
	// The handler coroutine: each handler, then back to th_intr. It never
	// returns, so one coroutine serves every handler until one is stopped on
	// it.
	@(private = "file")
	th_intr_main :: proc(_: rawptr) {
		s := &iop_sched
		for {
			r := &r3000.state.r
			r[4], r[5] = s.intr_a0, s.intr_a1
			r[29] = IOP_INTR_STACK - 16
			r3000.call(s.intr_handler)
			s.intr_v0 = r[2]
			core.co_switch(th_loader)
		}
	}
}

// Stops the running command handler where it is; th_intr kills its
// coroutine. Under FLAT it stops the handler's run and returns.
@(private = "file")
th_intr_stop :: proc(why: Intr_Stop) {
	iop_sched.intr_stop = why
	when core.FLAT {
		r3000.flat_block("an IOP handler's stop")
	} else {
		core.co_switch(th_loader)
		unreachable()
	}
}

// The ids a load's threads, semaphores and event flags start from.
Th_Mark :: struct {
	thid, semid, evfid, mbxid, fplid, vplid: u32,
}

th_mark :: proc() -> Th_Mark {
	s := &iop_sched
	return {s.next_thid, s.next_semid, s.next_evfid, s.next_mbxid, s.next_fplid, s.next_vplid}
}

// Undoes a failed load: deletes the semaphores, event flags, message boxes,
// block pools and threads made since mark `m`, killing the threads'
// coroutines. The threads' stacks and the pools' memory are freed by the
// caller's sys_blocks restore, so the pools are dropped without sys_free.
th_undo :: proc(m: Th_Mark) {
	s := &iop_sched
	thid := m.thid
	for i := len(s.semas) - 1; i >= 0; i -= 1 {
		if s.semas[i].id >= m.semid {sema_delete(i)}
	}
	for i := len(s.evfs) - 1; i >= 0; i -= 1 {
		if s.evfs[i].id >= m.evfid {evf_delete(i)}
	}
	for i := len(s.mbxs) - 1; i >= 0; i -= 1 {
		if s.mbxs[i].id >= m.mbxid {mbx_delete(i)}
	}
	for i := len(s.fpls) - 1; i >= 0; i -= 1 {
		if s.fpls[i].id >= m.fplid {fpl_delete(i)}
	}
	for i := len(s.vpls) - 1; i >= 0; i -= 1 {
		if s.vpls[i].id >= m.vplid {vpl_delete(i)}
	}
	for i := len(s.threads) - 1; i >= 0; i -= 1 {
		t := &s.threads[i]
		if t.id < thid {continue}
		if t.start {load_start_gone(t.id)}
		th_drop(t)
		ordered_remove(&s.threads, i)
	}
	for t in s.threads {assert(t.id < thid, "iop: a failed load's thread left queued")}
	if s.lock_holder >= thid {th_unlock()}
	s.resched = false
}

// sio2man's transfer lock: the semaphore its start makes {FIFO, initial 1,
// max 0x40}, which pad2_transfer_init and mc2_transfer_init wait on and
// transfer_reset3 signals (sio2.odin). Not a numbered semaphore: no guest
// code names it. A failed load is the HLE's, not retail's, so th_undo gives
// the lock back when that load's thread was the last to take it, and a
// waiter of that load goes with its thread; the lock taken by a thread from
// before the load stays held.
SIO2_LOCK_MAX :: 0x40

// The running thread takes the lock, waiting for it if it is held.
th_lock :: proc() -> u32 {
	s := &iop_sched
	if s.lock > 0 {
		s.lock -= 1
		s.lock_holder = s.cur
		return KE_OK
	}
	return th_wait(.Lock)
}

// Gives the lock to its first waiter, else back.
th_unlock :: proc() -> u32 {
	s := &iop_sched
	w: ^Iop_Thread
	for &t in s.threads {
		if t.status == .Lock && (w == nil || t.seq < w.seq) {w = &t}
	}
	if w != nil {
		th_wake(w, KE_OK)
		s.lock_holder = w.id
	} else if s.lock >= SIO2_LOCK_MAX {
		return ke(KE_SEMA_OVF)
	} else {
		s.lock += 1
		s.lock_holder = 0
	}
	return KE_OK
}

// Removes semaphore i; its waiters wake with KE_WAIT_DELETE.
@(private = "file")
sema_delete :: proc(i: int) {
	s := &iop_sched
	id := s.semas[i].id
	ordered_remove(&s.semas, i)
	th_wait_deleted(.Wait, id)
}

// ------------------------------------------------------------- call context

Fno_Set :: bit_set[0 ..< 64; u64]
Th_Lib :: enum u8 {Base, Semap, Event, Msgbx, Fpool, Vpool}

// ReferThreadStatus's iop_thread_info_t at `info` for thread id: attr,
// option, status, entry, stack, stacksize, gp, initPriority,
// currentPriority, waitType, waitId and wakeupCount, the rest 0 (no
// register context or run clock is kept here). The loader, id 0, shows as
// running at IOP_START_PRIO with nothing else known. A wait shows as
// retail's kind: sleep 1, delay 2 (a vblank wait too, which retail waits
// on an event flag for), semaphore 3 (sio2man's lock too, a semaphore in
// retail's), event flag 4 (an RPC's wait too, with no id here), message box 5, pool 7 (a
// variable pool's too, as ps2sdk's thvpool marks it).
@(private = "file")
th_refer :: proc(id, info: u32) -> u32 {
	TS_RUN :: 1
	TS_READY :: 2
	TS_WAIT :: 4
	TS_DORMANT :: 0x10
	TSW_SLEEP :: 1
	TSW_DELAY :: 2
	TSW_SEMA :: 3
	TSW_EVENTFLAG :: 4
	TSW_MBX :: 5
	TSW_FPL :: 7
	t := th_find(id)
	if t == nil && id != 0 {return ke(KE_UNKNOWN_THID)}
	for &b in iop_ram_at(info, 0x44) {b = 0}
	if t == nil {
		w32(info + 8, TS_RUN)
		w32(info + 0x1c, IOP_START_PRIO)
		w32(info + 0x20, IOP_START_PRIO)
		return KE_OK
	}
	status, wait_type, wait_id: u32
	switch t.status {
	case .Dormant: status = TS_DORMANT
	case .Ready: status = TS_READY
	case .Run: status = TS_RUN
	case .Sleep: status, wait_type = TS_WAIT, TSW_SLEEP
	case .Delay: status, wait_type = TS_WAIT, TSW_DELAY
	case .Start: status, wait_type = TS_WAIT, TSW_EVENTFLAG // modload's own event flag
	case .Wait:
		status, wait_type, wait_id = TS_WAIT, TSW_SEMA, t.sema
		if t.sema == 0 {wait_type = TSW_EVENTFLAG} // th_rpc_wait
	case .Evf: status, wait_type, wait_id = TS_WAIT, TSW_EVENTFLAG, t.sema
	case .Mbx: status, wait_type, wait_id = TS_WAIT, TSW_MBX, t.sema
	case .Lock: status, wait_type = TS_WAIT, TSW_SEMA
	case .Fpl, .Vpl: status, wait_type, wait_id = TS_WAIT, TSW_FPL, t.sema
	}
	w32(info, t.attr)
	w32(info + 4, t.option)
	w32(info + 8, status)
	w32(info + 0xc, t.entry)
	w32(info + 0x10, t.stack)
	w32(info + 0x14, t.stacksize)
	w32(info + 0x18, t.gp)
	w32(info + 0x1c, t.init_prio)
	w32(info + 0x20, t.prio)
	w32(info + 0x24, wait_type)
	w32(info + 0x28, wait_id)
	w32(info + 0x2c, t.wakeups)
	return KE_OK
}

// The calls of each library retail's threadman checks the context of, of
// those served here, and which of them are its i-variants.
@(rodata)
TH_CHECKED := [Th_Lib]Fno_Set {
	.Base  = {4, 5, 6, 7, 8, 9, 10, 11, 14, 16, 18, 19, 20, 22, 23, 24, 25, 26, 27, 28, 33, 35, 36, 37, 38, 42, 46},
	.Semap = {4, 5, 6, 7, 8, 9, 11, 12},
	.Event = {4, 5, 6, 7, 8, 9, 10, 11, 13, 14},
	.Msgbx = {4, 5, 6, 7, 8, 9, 11, 12},
	.Fpool = {4, 5, 6, 7, 8, 9, 11, 12},
	.Vpool = {4, 5, 6, 7, 8, 9, 11, 12},
}
@(rodata)
TH_IVAR := [Th_Lib]Fno_Set {
	.Base  = {11, 19, 23, 26, 28, 36, 38},
	.Semap = {7, 12},
	.Event = {7, 9, 14},
	.Msgbx = {7, 12},
	.Fpool = {8, 12},
	.Vpool = {8, 12},
}

// The calls refused so far, each shown once under PS_DEBUG; not state.
@(private = "file")
th_refused: [Th_Lib]Fno_Set

// Whether call fno of lib runs in the wrong context, as retail's threadman
// asks QueryIntrContext first: an i-variant only in a handler, its other
// checked calls only on a thread or the loader. The caller returns
// KE_ILLEGAL_CONTEXT then, before it touches anything.
@(private = "file")
th_wrong_context :: proc(lib: Th_Lib, fno: u32) -> bool {
	if fno >= 64 || int(fno) not_in TH_CHECKED[lib] || (int(fno) in TH_IVAR[lib]) == iop_sched.intr {return false}
	if cpu.debug >= 1 && int(fno) not_in th_refused[lib] {
		th_refused[lib] += {int(fno)}
		fmt.eprintfln("iop: %v fno %d in the wrong context (intr %v) ra %08x", lib, fno, iop_sched.intr, r3000.state.r[31])
	}
	return true
}

// QueryIntrContext: 1 in a handler, else 0.
iop_query_intr_context :: proc() -> u32 {return 1 if iop_sched.intr else 0}

// ------------------------------------------------------------- thbase, thsemap

// Function fno of thbase, reading a0..a2; v0, or false when the HLE lacks
// it. Thread id 0 is the caller where thbase allows it.
th_base :: proc(fno: u32) -> (v0: u32, ok: bool) {
	s := &iop_sched
	r := &r3000.state.r
	a0, a1, a2 := r[4], r[5], r[6]
	if th_wrong_context(.Base, fno) {return ke(KE_ILLEGAL_CONTEXT), true}
	switch fno {
	case 4: // CreateThread(iop_thread_t *): attr, option, entry, stacksize, priority
		// Retail checks the attr, the priority, the entry's alignment (0 is
		// taken) and the stack size in that order, then writes the size,
		// rounded up to 256, back to the caller's struct before it takes
		// the stack. The stack is filled with 0xff but for its top 0x30.
		attr, entry, size, prio := r32(a0), r32(a0 + 8), r32(a0 + 12), r32(a0 + 16)
		if attr &~ TH_ATTR_OK != 0 {return ke(KE_ILLEGAL_ATTR), true}
		if prio < PRIO_HIGHEST || prio > PRIO_LOWEST {return ke(KE_ILLEGAL_PRIORITY), true}
		if entry & 3 != 0 {return ke(KE_ILLEGAL_ENTRY), true}
		if size < TH_STACK_MIN {return ke(KE_ILLEGAL_STACK_SIZE), true}
		// A size past all of sysmem is no memory, as retail's allocation
		// fails; rounding it would wrap to 0 here.
		if size > SYS_END - SYS_BASE {return ke(KE_NO_MEMORY), true}
		size = (size + SYS_ALIGN - 1) &~ (SYS_ALIGN - 1)
		w32(a0 + 12, size)
		stack := sys_alloc(.High, size)
		if stack == 0 {return ke(KE_NO_MEMORY), true}
		for &b in ram_w(stack, size - TH_STACK_TOP) {b = 0xff}
		t := th_new(entry, stack, size, r[28], prio)
		// Its current priority reads 0 until StartThread gives it one.
		t.attr, t.option, t.prio = r32(a0), r32(a0 + 4), 0
		if cpu.debug >= 1 {fmt.eprintfln("iop: thread %d entry %x prio %d stack %x", t.id, entry, prio, size)}
		return t.id, true
	case 5: // DeleteThread(thid)
		if a0 == 0 {return ke(KE_ILLEGAL_THID), true}
		t := th_find(a0)
		if t == nil {return ke(KE_UNKNOWN_THID), true}
		if t.status != .Dormant {return ke(KE_NOT_DORMANT), true}
		if t.start {load_start_gone(a0)} // it may delete threads, and t moves
		th_remove(a0)
		return KE_OK, true
	case 6, 7: // StartThread(thid, arg), StartThreadArgs(thid, args, argp)
		if a0 == 0 {return ke(KE_ILLEGAL_THID), true}
		t := th_find(a0)
		if t == nil {return ke(KE_UNKNOWN_THID), true}
		if t.status != .Dormant {return ke(KE_NOT_DORMANT), true}
		th_reset(t)
		t.prio = t.init_prio
		if fno == 6 {
			t.ctx.r[4] = a1
		} else {
			t.ctx.r[4], t.ctx.r[5] = a1, a2
		}
		th_wake(t, KE_OK)
		return KE_OK, true
	case 8, 9: // ExitThread, ExitDeleteThread
		th_exit(delete = fno == 9)
		return ke(KE_ILLEGAL_CONTEXT), true
	case 10, 11: // TerminateThread(thid), iTerminateThread(thid)
		if a0 == 0 {return ke(KE_ILLEGAL_THID), true}
		t := th_find(a0)
		if t == nil {return ke(KE_UNKNOWN_THID), true}
		if t.id == s.cur {return ke(KE_ILLEGAL_THID), true}
		if t.status == .Dormant {return ke(KE_DORMANT), true}
		t.status = .Dormant
		th_stop(t)
		return KE_OK, true
	case 14, 15: // ChangeThreadPriority(thid, prio), iChangeThreadPriority: thid 0 the caller, prio 0 the caller's own
		// Retail checks the thread, then that it is not dormant, then the
		// priority.
		t := th_find(s.cur if a0 == 0 else a0)
		c := th_find(s.cur)
		if t == nil && a0 != 0 {return ke(KE_UNKNOWN_THID), true}
		if t != nil && t.status == .Dormant {return ke(KE_DORMANT), true}
		prio := a1
		if prio == 0 {prio = c.prio if c != nil else IOP_START_PRIO}
		if prio < PRIO_HIGHEST || prio > PRIO_LOWEST {return ke(KE_ILLEGAL_PRIORITY), true}
		// The loader's priority is IOP_START_PRIO for good: a start's
		// change of its own is taken and changes nothing.
		if t == nil {return KE_OK, true}
		#partial switch t.status {
		case .Run:
			// From a handler: the thread it interrupted, which goes on until
			// the handler returns.
			if s.intr {
				t.prio = prio
				if b := th_pick(); b != nil && b.prio < prio {s.resched = true}
				break
			}
			// The caller keeps the CPU while it stays better than every
			// ready thread, else goes to the tail of its new priority's.
			t.prio = prio
			if b := th_pick(); b != nil && b.prio <= prio {
				th_ready(t)
				th_yield()
			}
		case .Ready:
			t.prio = prio
			th_ready(t)
			if c != nil && prio < c.prio {s.resched = true}
		case .Wait:
			// A waiter: retail moves one in a queue by priority to the
			// tail of its new equals; first come keeps its place. The
			// queue is by priority at the signal (sema_waiter).
			t.prio = prio
			if m := sema_find(t.sema); m != nil && m.attr & SA_THPRI != 0 {
				t.seq = s.tail
				s.tail += 1
			}
		case: t.prio = prio // the other waits are first come
		}
		return KE_OK, true
	case 17: // iRotateThreadReadyQueue(prio): the first ready thread of that priority goes behind its equals
		if a0 != 0 && (a0 < PRIO_HIGHEST || a0 > PRIO_LOWEST) {return ke(KE_ILLEGAL_PRIORITY), true}
		first: ^Iop_Thread
		for &t in s.threads {
			if t.status == .Ready && t.prio == a0 && (first == nil || t.seq < first.seq) {first = &t}
		}
		if first != nil {
			first.seq = s.tail
			s.tail += 1
		}
		return KE_OK, true
	case 44: // ReferSystemStatus(iop_sys_status_t *, size): what it is running, a 32-bit clock, the counters 0
		if a1 < TH_SYS_STATUS {return ke(KE_ERROR), true}
		for i in 0 ..< TH_SYS_STATUS / 4 {w32(a0 + u32(i) * 4, 0)}
		w32(a0, 4 if s.intr else th_intr_off() ? 3 : 0) // TSS_NOTHREAD, DISABLEINTR, THREAD
		w32(a0 + 4, 32)
		return KE_OK, true
	case 16: // RotateThreadReadyQueue(prio): the caller yields to its equals
		if t := th_find(s.cur); t != nil {
			th_ready(t)
			th_yield()
		}
		return KE_OK, true
	case 20: // GetThreadId
		return s.cur, true
	case 21: // CheckThreadStack: the caller's stack is never found overrun
		return KE_OK, true
	case 46: // GetThreadStackFreeSize(thid): the bytes at its stack's low end still 0xff, thid 0 the caller
		t := th_find(s.cur if a0 == 0 else a0)
		if t == nil {return ke(KE_UNKNOWN_THID), true}
		free: u32
		for free < t.stacksize && r32(t.stack + free) == ~u32(0) {free += 4}
		return free, true
	case 12, 13, 29, 30, 31, 32: // DisableDispatchThread, EnableDispatchThread, (i)SuspendThread, (i)ResumeThread: the only answer ps2sdk's threadman has
		return ke(-1), true
	case 22, 23: // ReferThreadStatus(thid, iop_thread_info_t *), iReferThreadStatus: thid 0 the caller
		return th_refer(s.cur if a0 == 0 else a0, a1), true
	case 24: // SleepThread
		return th_sleep(), true
	case 18, 19: // ReleaseWaitThread(thid), iReleaseWaitThread(thid): thid's wait ends
		return th_release_wait(a0), true
	case 25, 26: // WakeupThread(thid), iWakeupThread(thid)
		return th_wakeup(a0), true
	case 27, 28: // CancelWakeupThread(thid), iCancelWakeupThread(thid): thid 0 the caller, which a handler has not; its wakeups, now none
		if a0 == 0 && fno == 28 {return ke(KE_ILLEGAL_THID), true}
		t := th_find(s.cur if a0 == 0 else a0)
		if t == nil {return ke(KE_UNKNOWN_THID), true}
		n := t.wakeups
		t.wakeups = 0
		return n, true
	case 33: // DelayThread(usec)
		if t := th_find(s.cur); t != nil {t.wake_at = r3000.state.cycles + u64(a0) * (IOP_CLOCK / 1000) / 1000}
		return th_wait(.Delay), true
	case 34: // GetSystemTime(iop_sys_clock_t *)
		t := th_system_time()
		w32(a0, u32(t))
		w32(a0 + 4, u32(t >> 32))
		return KE_OK, true
	case 39: // USec2SysClock(usec, iop_sys_clock_t *)
		c := u64(a0) * IOP_CLOCK / 1_000_000
		w32(a1, u32(c))
		w32(a1 + 4, u32(c >> 32))
		return KE_OK, true
	case 40: // SysClock2USec(iop_sys_clock_t *, u32 *sec, u32 *usec)
		c := u64(r32(a0)) | u64(r32(a0 + 4)) << 32
		w32(a1, u32(c / IOP_CLOCK))
		w32(a2, u32(c % IOP_CLOCK * 1_000_000 / IOP_CLOCK))
		return KE_OK, true
	case 35, 36: // SetAlarm, iSetAlarm(iop_sys_clock_t *, handler, arg)
		return alarm_set(a0, a1, a2), true
	case 37, 38: // CancelAlarm, iCancelAlarm(handler, arg)
		return alarm_cancel(a0, a1), true
	case 42: // GetThreadCurrentPriority: the caller's priority now, as ChangeThreadPriority left it; the loader's IOP_START_PRIO
		if t := th_find(s.cur); t != nil {return t.prio, true}
		return IOP_START_PRIO, true
	case 43: // GetSystemTimeLow: the system clock's low 32 bits, as 34 gives them
		return u32(th_system_time()), true
	}
	return 0, false
}

// IOP_BOOT_TIME: cycles the system clock has run before the HLE IOP's first instruction.
// Retail thbase starts the clock at IOP reboot, then the game's modules load from disc,
// which takes far more than a second; HLE loads them in no time. FFX's IOPSOUND timer
// stores its first reading whole and later ones >>8, then adds 0x1000000 when the new one
// is smaller: a first reading under 0x1000000 makes the second tick run ~27k sound steps.
IOP_BOOT_TIME :: IOP_CLOCK

// The bytes of an iop_sys_status_t.
@(private = "file")
TH_SYS_STATUS :: 64

// th_system_time: the thbase system clock (GetSystemTime, GetSystemTimeLow), in IOP cycles
th_system_time :: proc() -> u64 {return r3000.state.cycles + IOP_BOOT_TIME}

// Function fno of thsemap, as th_base.
th_semap :: proc(fno: u32) -> (v0: u32, ok: bool) {
	s := &iop_sched
	a0 := r3000.state.r[4]
	if th_wrong_context(.Semap, fno) {return ke(KE_ILLEGAL_CONTEXT), true}
	switch fno {
	case 4: // CreateSema(iop_sema_t *): attr, option, initial, max
		// Retail takes only SA_THPRI and SA_IHTHPRI; the counts go unchecked.
		if r32(a0) &~ SA_ATTR_OK != 0 {return ke(KE_ILLEGAL_ATTR), true}
		append(&s.semas, Iop_Sema{s.next_semid, r32(a0), r32(a0 + 4), i32(r32(a0 + 8)), i32(r32(a0 + 12)), i32(r32(a0 + 8))})
		s.next_semid += 1
		return s.next_semid - 1, true
	case 5: // DeleteSema(semid)
		for m, i in s.semas {
			if m.id == a0 {
				sema_delete(i)
				return KE_OK, true
			}
		}
		return ke(KE_UNKNOWN_SEMID), true
	case 6, 7: // SignalSema(semid), iSignalSema(semid)
		m := sema_find(a0)
		if m == nil {return ke(KE_UNKNOWN_SEMID), true}
		if w := th_waiter(.Wait, m.id, m.attr & SA_THPRI != 0); w != nil {
			th_wake(w, KE_OK)
		} else if m.count >= m.max {
			return ke(KE_SEMA_OVF), true
		} else {
			m.count += 1
		}
		return KE_OK, true
	case 8: // WaitSema(semid)
		m := sema_find(a0)
		if m == nil {return ke(KE_UNKNOWN_SEMID), true}
		if m.count > 0 {
			m.count -= 1
			return KE_OK, true
		}
		return th_wait(.Wait, m.id), true
	case 9: // PollSema(semid)
		m := sema_find(a0)
		if m == nil {return ke(KE_UNKNOWN_SEMID), true}
		if m.count == 0 {return ke(KE_SEMA_ZERO), true}
		m.count -= 1
		return KE_OK, true
	case 11, 12: // ReferSemaStatus(semid, iop_sema_info_t *), iReferSemaStatus
		m := sema_find(a0)
		if m == nil {return ke(KE_UNKNOWN_SEMID), true}
		waiters := th_waiters(.Wait, m.id)
		info := r3000.state.r[5]
		for w, i in ([6]u32{m.attr, m.option, u32(m.initial), u32(m.max), u32(m.count), waiters}) {
			w32(info + 4 * u32(i), w)
		}
		return KE_OK, true
	}
	return 0, false
}

// The first thread waiting so on object `id` (a semaphore's, box's or
// pool's): the best priority's first with by_prio, its THPRI attribute, else
// first come; nil when none waits.
@(private = "file")
th_waiter :: proc(status: Th_Status, id: u32, by_prio: bool) -> ^Iop_Thread {
	best: ^Iop_Thread
	for &t in iop_sched.threads {
		if t.status != status || t.sema != id {continue}
		better := best == nil || t.seq < best.seq
		if by_prio && best != nil {
			better = t.prio < best.prio || t.prio == best.prio && t.seq < best.seq
		}
		if better {best = &t}
	}
	return best
}

// How many threads wait so on object `id`.
@(private = "file")
th_waiters :: proc(status: Th_Status, id: u32) -> (n: u32) {
	for t in iop_sched.threads {
		if t.status == status && t.sema == id {n += 1}
	}
	return
}

// Object `id` is deleted: the threads waiting so on it wake with
// KE_WAIT_DELETE.
@(private = "file")
th_wait_deleted :: proc(status: Th_Status, id: u32) {
	for &t in iop_sched.threads {
		if t.status == status && t.sema == id {th_wake(&t, ke(KE_WAIT_DELETE))}
	}
}

// ------------------------------------------------------------- thmsgbx

MBA_THPRI :: 1 // waiters by priority, else first come
MBA_MSPRI :: 4 // a box's messages queue by priority, else first come
// The most messages an MBA_MSPRI send walks over: as many as IOP RAM holds,
// so a ring the guest broke by hand ends.
@(private = "file")
MBX_WALK_MAX :: IOP_RAM_SIZE / 8

// Whether a broken ring was shown yet, once under PS_DEBUG; not state.
@(private = "file")
mbx_ring_broken: bool

// Function fno of thmsgbx, as th_base: CreateMbx, DeleteMbx, SendMbx and
// iSendMbx, ReceiveMbx, PollMbx and (i)ReferMbxStatus. A send to a box a thread waits on hands
// the message to that thread and queues nothing, as retail's.
th_msgbx :: proc(fno: u32) -> (v0: u32, ok: bool) {
	s := &iop_sched
	a0, a1 := r3000.state.r[4], r3000.state.r[5]
	if th_wrong_context(.Msgbx, fno) {return ke(KE_ILLEGAL_CONTEXT), true}
	switch fno {
	case 4: // CreateMbx(iop_mbx_t *): attr, option
		if r32(a0) &~ (MBA_THPRI | MBA_MSPRI) != 0 {return ke(KE_ILLEGAL_ATTR), true}
		append(&s.mbxs, Iop_Mbx{id = s.next_mbxid, attr = r32(a0), option = r32(a0 + 4)})
		s.next_mbxid += 1
		return s.next_mbxid - 1, true
	case 5: // DeleteMbx(mbxid): its waiters wake with KE_WAIT_DELETE
		for m, i in s.mbxs {
			if m.id == a0 {
				mbx_delete(i)
				return KE_OK, true
			}
		}
		return ke(KE_UNKNOWN_MBXID), true
	case 6, 7: // SendMbx(mbxid, iop_message_t *), iSendMbx: next word, then a priority byte
		m := mbx_find(a0)
		if m == nil {return ke(KE_UNKNOWN_MBXID), true}
		if w := th_waiter(.Mbx, m.id, m.attr & MBA_THPRI != 0); w != nil {
			w32(w.msg_res, a1)
			th_wake(w, KE_OK)
		} else {
			mbx_put(m, a1)
		}
		return KE_OK, true
	case 8: // ReceiveMbx(void **recvmsg, mbxid): the first message, or a wait for one
		m := mbx_find(a1)
		if m == nil {return ke(KE_UNKNOWN_MBXID), true}
		if m.count > 0 {
			w32(a0, mbx_take(m))
			return KE_OK, true
		}
		if t := th_find(s.cur); t != nil {t.msg_res = a0}
		return th_wait(.Mbx, m.id), true
	// recvmsg is written unchecked, null too, as retail's PollMbx does.
	// The oldest is `last`'s next word, read now: what retail takes.
	case 9: // PollMbx(void **recvmsg, mbxid): the first message, or NOMSG
		m := mbx_find(a1)
		if m == nil {return ke(KE_UNKNOWN_MBXID), true}
		if m.count <= 0 {return ke(KE_MBOX_NOMSG), true}
		w32(a0, mbx_take(m))
		return KE_OK, true
	case 11, 12: // ReferMbxStatus(mbxid, iop_mbx_status_t *), iReferMbxStatus: the oldest message last, 0 for none
		m := mbx_find(a0)
		if m == nil {return ke(KE_UNKNOWN_MBXID), true}
		top := r32(m.last) if m.count > 0 && m.last != 0 else 0
		for w, i in ([5]u32{m.attr, m.option, th_waiters(.Mbx, m.id), u32(m.count), top}) {
			w32(a1 + 4 * u32(i), w)
		}
		return KE_OK, true
	}
	return 0, false
}

// Takes box m's oldest message, which the caller checked is there.
@(private = "file")
mbx_take :: proc(m: ^Iop_Mbx) -> u32 {
	m.count -= 1
	first := r32(m.last)
	after := r32(first)
	if after == first {m.last = 0} else {w32(m.last, after)}
	return first
}

@(private = "file")
mbx_delete :: proc(i: int) {
	s := &iop_sched
	id := s.mbxs[i].id
	ordered_remove(&s.mbxs, i)
	th_wait_deleted(.Mbx, id)
}

@(private = "file")
mbx_find :: proc(id: u32) -> ^Iop_Mbx {
	for &m in iop_sched.mbxs {
		if m.id == id {return &m}
	}
	return nil
}

// Queues message `msg` in box `m` as retail does: newest, or under
// MBA_MSPRI after every message of the same or a better (lower) priority,
// walking the ring from the oldest. A message sent again while still queued
// is linked again, as on retail, which leaves the ring as retail leaves it:
// the same message sent twice to an empty box counts 2 on a one-message
// ring, and the second poll reads through a last of 0. Retail's PollMbx
// does the same, so this is on purpose; no refusal of a resend belongs here.
// A ring the guest broke so the walk never comes back to the last message
// stops at MBX_WALK_MAX, and the message then goes in as the newest.
@(private = "file")
mbx_put :: proc(m: ^Iop_Mbx, msg: u32) {
	m.count += 1
	if m.last == 0 {
		m.last = msg
		w32(msg, msg)
		return
	}
	// After `at`: the newest when no message ranks below it.
	at, newest := m.last, true
	if m.attr & MBA_MSPRI != 0 {
		prio := u8(r32(msg + 4))
		newest = false
		walked := 0
		for ; walked < MBX_WALK_MAX; walked += 1 {
			next := r32(at)
			if prio < u8(r32(next + 4)) {break}
			at = next
			if at == m.last {
				newest = true
				break
			}
		}
		if walked == MBX_WALK_MAX {
			if cpu.debug >= 1 && !mbx_ring_broken {
				mbx_ring_broken = true
				fmt.eprintfln("iop: mbx %d ring has no way back to its last message %08x; message %08x goes in as the newest", m.id, m.last, msg)
			}
			at, newest = m.last, true
		}
	}
	w32(msg, r32(at))
	w32(at, msg)
	if newest {m.last = msg}
}

// ------------------------------------------------------------- thevent

// Function fno of thevent, as th_base. Each call runs only in its context:
// the i-variants in a handler, the rest on a thread or the loader.
th_event :: proc(fno: u32) -> (v0: u32, ok: bool) {
	s := &iop_sched
	r := &r3000.state.r
	a0, a1, a2, a3 := r[4], r[5], r[6], r[7]
	if fno < 4 || fno > 14 || fno == 12 {return 0, false}
	if th_wrong_context(.Event, fno) {return ke(KE_ILLEGAL_CONTEXT), true}
	switch fno {
	case 4: // CreateEventFlag(iop_event_t *): attr, option, bits
		attr := r32(a0)
		if attr &~ EA_MULTI != 0 {return ke(KE_ILLEGAL_ATTR), true}
		append(&s.evfs, Iop_Evf{s.next_evfid, attr, r32(a0 + 4), r32(a0 + 8), r32(a0 + 8)})
		s.next_evfid += 1
		return s.next_evfid - 1, true
	case 5: // DeleteEventFlag(ef)
		for e, i in s.evfs {
			if e.id == a0 {
				evf_delete(i)
				return KE_OK, true
			}
		}
		return ke(KE_UNKNOWN_EVFID), true
	case 6, 7: // SetEventFlag(ef, bits), iSetEventFlag(ef, bits)
		e := evf_find(a0)
		if e == nil {return ke(KE_UNKNOWN_EVFID), true}
		e.bits |= a1
		evf_wake(e)
		return KE_OK, true
	case 8, 9: // ClearEventFlag(ef, bits), iClearEventFlag(ef, bits): the bits kept
		e := evf_find(a0)
		if e == nil {return ke(KE_UNKNOWN_EVFID), true}
		e.bits &= a1
		return KE_OK, true
	case 10, 11: // WaitEventFlag(ef, bits, mode, u32 *resbits), PollEventFlag
		if a2 &~ (WEF_OR | WEF_CLEAR) != 0 {return ke(KE_ILLEGAL_MODE), true}
		if a1 == 0 {return ke(KE_EVF_ILPAT), true}
		e := evf_find(a0)
		if e == nil {return ke(KE_UNKNOWN_EVFID), true}
		// Retail threadman tests EA_MULTI before the bits, in Wait and Poll alike.
		if e.attr & EA_MULTI == 0 && evf_waiters(e.id) > 0 {return ke(KE_EVF_MULTI), true}
		if evf_met(e^, a1, a2) {
			if a3 != 0 {w32(a3, e.bits)}
			if a2 & WEF_CLEAR != 0 {e.bits = 0}
			return KE_OK, true
		}
		if fno == 11 {return ke(KE_EVF_COND), true}
		if t := th_find(s.cur); t != nil {t.evf_bits, t.evf_mode, t.evf_res = a1, a2, a3}
		return th_wait(.Evf, e.id), true
	case 13, 14: // ReferEventFlagStatus(ef, iop_event_info_t *), iReferEventFlagStatus
		e := evf_find(a0)
		if e == nil {return ke(KE_UNKNOWN_EVFID), true}
		// Five words, as retail threadman writes; reserved1/2 are left as they are.
		for w, i in ([5]u32{e.attr, e.option, e.initial, e.bits, evf_waiters(e.id)}) {
			w32(a1 + 4 * u32(i), w)
		}
		return KE_OK, true
	}
	return 0, false
}

@(private = "file")
evf_find :: proc(id: u32) -> ^Iop_Evf {
	for &e in iop_sched.evfs {
		if e.id == id {return &e}
	}
	return nil
}

@(private = "file")
evf_waiters :: proc(id: u32) -> (n: u32) {
	for t in iop_sched.threads {
		if t.status == .Evf && t.sema == id {n += 1}
	}
	return
}

// Whether e's bits meet pattern `bits` in `mode`: any of them for WEF_OR,
// else all.
@(private = "file")
evf_met :: proc(e: Iop_Evf, bits, mode: u32) -> bool {
	m := e.bits & bits
	return m != 0 if mode & WEF_OR != 0 else m == bits
}

// Wakes e's waiters its bits now meet, first come first. Each gets the bits
// as they were before its own WEF_CLEAR, which leaves none for the rest.
@(private = "file")
evf_wake :: proc(e: ^Iop_Evf) {
	for e.bits != 0 {
		first: ^Iop_Thread
		for &t in iop_sched.threads {
			if t.status != .Evf || t.sema != e.id || !evf_met(e^, t.evf_bits, t.evf_mode) {continue}
			if first == nil || t.seq < first.seq {first = &t}
		}
		if first == nil {return}
		if first.evf_res != 0 {w32(first.evf_res, e.bits)}
		if first.evf_mode & WEF_CLEAR != 0 {e.bits = 0}
		th_wake(first, KE_OK)
	}
}

// Removes event flag i; its waiters wake with KE_WAIT_DELETE.
@(private = "file")
evf_delete :: proc(i: int) {
	s := &iop_sched
	id := s.evfs[i].id
	ordered_remove(&s.evfs, i)
	th_wait_deleted(.Evf, id)
}

// ------------------------------------------------------------------ thfpool

@(private = "file")
FA_THPRI :: 0x001
@(private = "file")
FA_MEMBTM :: 0x200 // the pool at the top of the highest gap that fits

// A broken free list was shown, once a run; not state.
@(private = "file")
fpl_broken_logged: bool

// Function fno of thfpool, as th_base: CreateFpl, DeleteFpl, AllocateFpl,
// pAllocateFpl, ipAllocateFpl, FreeFpl and (i)ReferFplStatus. The free list lives in guest memory, so a guest write
// to a freed block can break it: an allocation checks the link it takes,
// and a walk stops at the first bad one.
th_fpool :: proc(fno: u32) -> (v0: u32, ok: bool) {
	s := &iop_sched
	a0, a1 := r3000.state.r[4], r3000.state.r[5]
	if th_wrong_context(.Fpool, fno) {return ke(KE_ILLEGAL_CONTEXT), true}
	switch fno {
	case 4: // CreateFpl(iop_fpl_param *): attr, option, block_size, blocks
		attr, size, n := r32(a0), r32(a0 + 8), r32(a0 + 12)
		if attr &~ (FA_THPRI | FA_MEMBTM) != 0 {return ke(KE_ILLEGAL_ATTR), true}
		if size == 0 || n == 0 {return ke(KE_ILLEGAL_MEMSIZE), true}
		// Checked before rounding: a size within 3 of 2^32 rounds to 0,
		// and a pool of 0-byte blocks has no block for fpl_block to find.
		if size > IOP_RAM_SIZE {return ke(KE_NO_MEMORY), true}
		size = (size + 3) &~ 3
		if u64(size) * u64(n) > IOP_RAM_SIZE {return ke(KE_NO_MEMORY), true}
		base := sys_alloc(.High if attr & FA_MEMBTM != 0 else .Low, size * n)
		if base == 0 {return ke(KE_NO_MEMORY), true}
		for i in 0 ..< n {
			b := base + i * size
			w32(b, b + size if i + 1 < n else 0)
		}
		append(&s.fpls, Iop_Fpl{id = s.next_fplid, attr = attr, option = r32(a0 + 4), block_size = size, blocks = n, base = base, free = base})
		s.next_fplid += 1
		return s.next_fplid - 1, true
	case 5: // DeleteFpl(fplid): its memory goes back to sysmem
		for f, i in s.fpls {
			if f.id != a0 {continue}
			sys_free(f.base)
			fpl_delete(i)
			return KE_OK, true
		}
		return ke(KE_UNKNOWN_FPLID), true
	case 6, 7, 8: // AllocateFpl(fplid), pAllocateFpl, ipAllocateFpl: a free block, else a wait for one or KE_NO_MEMORY
		f := fpl_find(a0)
		if f == nil {return ke(KE_UNKNOWN_FPLID), true}
		if f.free == 0 && fno == 6 {return th_wait(.Fpl, f.id), true}
		if f.free == 0 {return ke(KE_NO_MEMORY), true}
		b := f.free
		next := r32(b)
		if next != 0 && !fpl_block(f, next) {
			// A guest write to the free block broke the link: the pool is
			// left as it is, and no block outside it is handed out.
			if !fpl_broken_logged {
				fpl_broken_logged = true
				fmt.eprintfln("iop: pool %d's free block %08x links to %08x, not a block of the pool; KE_NO_MEMORY", f.id, b, next)
			}
			return ke(KE_NO_MEMORY), true
		}
		f.free = next
		return b, true
	case 9: // FreeFpl(fplid, block): to the first waiter, else back on the free list
		f := fpl_find(a0)
		if f == nil {return ke(KE_UNKNOWN_FPLID), true}
		if !fpl_block(f, a1) {return ke(KE_ILLEGAL_MEMBLOCK), true}
		// A block already free would make the list loop on itself.
		if _, listed := fpl_walk(f, a1); listed {return ke(KE_ILLEGAL_MEMBLOCK), true}
		if w := th_waiter(.Fpl, f.id, f.attr & FA_THPRI != 0); w != nil {
			th_wake(w, a1)
			return KE_OK, true
		}
		w32(a1, f.free)
		f.free = a1
		return KE_OK, true
	case 11, 12: // ReferFplStatus(fplid, iop_fpl_info_t *), iReferFplStatus
		f := fpl_find(a0)
		if f == nil {return ke(KE_UNKNOWN_FPLID), true}
		free, _ := fpl_walk(f, 0)
		// attr, option, block size, blocks, free blocks, waiters, then 4
		// reserved words.
		for w, i in ([10]u32{f.attr, f.option, f.block_size, f.blocks, free, th_waiters(.Fpl, f.id), 0, 0, 0, 0}) {
			w32(a1 + 4 * u32(i), w)
		}
		return KE_OK, true
	}
	return 0, false
}

// Whether `b` is a block of pool `f`: inside it, on a block's start.
@(private = "file")
fpl_block :: proc(f: ^Iop_Fpl, b: u32) -> bool {
	off := b - f.base
	return b >= f.base && off < f.block_size * f.blocks && off % f.block_size == 0
}

// Walks pool `f`'s free list, at most `blocks` links and only through
// blocks of the pool: the free blocks counted, and whether `b` (not 0) is
// one of them.
@(private = "file")
fpl_walk :: proc(f: ^Iop_Fpl, b: u32) -> (free: u32, listed: bool) {
	for p := f.free; p != 0 && free < f.blocks && fpl_block(f, p); p = r32(p) {
		if p == b {return free, true}
		free += 1
	}
	return free, false
}

// Drops pool i, its memory the caller's to free; its waiters wake with
// KE_WAIT_DELETE.
@(private = "file")
fpl_delete :: proc(i: int) {
	id := iop_sched.fpls[i].id
	ordered_remove(&iop_sched.fpls, i)
	th_wait_deleted(.Fpl, id)
}

@(private = "file")
fpl_find :: proc(id: u32) -> ^Iop_Fpl {
	for &f in iop_sched.fpls {
		if f.id == id {return &f}
	}
	return nil
}

// ------------------------------------------------------------------ thvpool

// The bytes a pool keeps of its memory before its first block and after its
// last, which retail's hold its heap's records: a pool of 0x1000 bytes has
// 0x1000 - 40 to give.
@(private = "file")
VPL_HEAD :: 32
@(private = "file")
VPL_TAIL :: 8

// Function fno of thvpool, as th_base: CreateVpl, DeleteVpl, AllocateVpl,
// pAllocateVpl, ipAllocateVpl, FreeVpl and (i)ReferVplStatus, as retail's
// over one heaplib heap each, which never grows.
th_vpool :: proc(fno: u32) -> (v0: u32, ok: bool) {
	s := &iop_sched
	a0, a1 := r3000.state.r[4], r3000.state.r[5]
	if th_wrong_context(.Vpool, fno) {return ke(KE_ILLEGAL_CONTEXT), true}
	switch fno {
	case 4: // CreateVpl(iop_vpl_param *): attr, option, size
		attr, size := r32(a0), r32(a0 + 8)
		if attr &~ (FA_THPRI | FA_MEMBTM) != 0 {return ke(KE_ILLEGAL_ATTR), true}
		if size == 0 {return ke(KE_ILLEGAL_MEMSIZE), true}
		s.next_vplid = max(s.next_vplid, 1) // 0 from a state file older than the pools
		p := Iop_Vpl{id = s.next_vplid, attr = attr, option = r32(a0 + 4)}
		// No room is no refusal: the pool is there, its sizes -4.
		if size <= IOP_RAM_SIZE {p.base = sys_alloc(.High if attr & FA_MEMBTM != 0 else .Low, (size + 3) &~ 3)}
		if p.base != 0 && size > VPL_HEAD + VPL_TAIL {
			p.units = ((size + 3) &~ 3 - VPL_HEAD - VPL_TAIL) / 8
			if p.units != 0 {vpl_put(&p, 0, p.units, true)}
		}
		append(&s.vpls, p)
		s.next_vplid += 1
		return p.id, true
	case 5: // DeleteVpl(vplid): its memory goes back to sysmem
		for p, i in s.vpls {
			if p.id != a0 {continue}
			if p.base != 0 {sys_free(p.base)}
			vpl_delete(i)
			return KE_OK, true
		}
		return ke(KE_UNKNOWN_VPLID), true
	case 6, 7, 8: // AllocateVpl(vplid, size), pAllocateVpl, ipAllocateVpl: a block, else a wait for one or KE_NO_MEMORY
		p := vpl_find(a0)
		if p == nil {return ke(KE_UNKNOWN_VPLID), true}
		// A size past the whole pool never fits; both compared signed, so a
		// negative size goes on and finds no room.
		if fno != 8 && (a1 == 0 || i32(vpl_size(p)) < i32(a1)) {return ke(KE_ILLEGAL_MEMSIZE), true}
		if b := vpl_alloc(p, a1); b != 0 {return b, true}
		if fno != 6 {return ke(KE_NO_MEMORY), true}
		if t := th_find(s.cur); t != nil {t.pool_size = a1}
		return th_wait(.Vpl, p.id), true
	case 9: // FreeVpl(vplid, block): then the first waiter's, if its size now fits
		p := vpl_find(a0)
		if p == nil {return ke(KE_UNKNOWN_VPLID), true}
		if !vpl_free(p, a1) {return ke(-1), true}
		if w := th_waiter(.Vpl, p.id, p.attr & FA_THPRI != 0); w != nil {
			if b := vpl_alloc(p, w.pool_size); b != 0 {th_wake(w, b)}
		}
		return KE_OK, true
	case 11, 12: // ReferVplStatus(vplid, iop_vpl_info_t *), iReferVplStatus
		p := vpl_find(a0)
		if p == nil {return ke(KE_UNKNOWN_VPLID), true}
		free := vpl_size(p)
		if p.base != 0 {
			free = 0
			for at: u32 = 0; at < p.units; {
				n, is_free := vpl_get(p, at)
				if n == 0 {break}
				if is_free {free += 8 * n}
				at += n
			}
		}
		// attr, option, size, free size, waiters, then 3 reserved words.
		for w, i in ([8]u32{p.attr, p.option, vpl_size(p), free, th_waiters(.Vpl, p.id), 0, 0, 0}) {
			w32(a1 + 4 * u32(i), w)
		}
		return KE_OK, true
	}
	return 0, false
}

// The bytes a pool had to give when it was made: -4 when it got no memory,
// as heaplib says of no heap.
@(private = "file")
vpl_size :: proc(p: ^Iop_Vpl) -> u32 {
	return p.units * 8 if p.base != 0 else ke(-4)
}

// The block at unit `at` of pool p: its length in units, its 8-byte header
// among them, and whether it is free. 0 units for a header the guest broke.
// A header is a word that is the pool's own memory for a block in use, as
// retail's, and 0 for a free one, then the length.
@(private = "file")
vpl_get :: proc(p: ^Iop_Vpl, at: u32) -> (n: u32, free: bool) {
	h := p.base + VPL_HEAD + 8 * at
	owner := r32(h)
	n = r32(h + 4)
	if n > p.units - at || owner != 0 && owner != p.base {return 0, false}
	return n, owner == 0
}

@(private = "file")
vpl_put :: proc(p: ^Iop_Vpl, at, n: u32, free: bool) {
	h := p.base + VPL_HEAD + 8 * at
	w32(h, 0 if free else p.base)
	w32(h + 4, n)
}

// A block of `size` bytes rounded up to 8, from the end of the first free
// block it fits; 0 when none has the room.
@(private = "file")
vpl_alloc :: proc(p: ^Iop_Vpl, size: u32) -> u32 {
	// Rounded as retail's heaplib does, its sum wrapping: -1 to -7 come out
	// as a block of no bytes.
	want := (size + 7 if size >= 8 else 15) >> 3 + 1
	if p.base == 0 {return 0}
	for at: u32 = 0; at < p.units; {
		n, free := vpl_get(p, at)
		if n == 0 {return 0}
		if free && n >= want {
			if n > want {vpl_put(p, at, n - want, true)}
			at += n - want
			vpl_put(p, at, want, false)
			return p.base + VPL_HEAD + 8 * at + 8
		}
		at += n
	}
	return 0
}

// Frees `block` of pool p, joined with the free ones at its sides; false
// when it is none in use.
@(private = "file")
vpl_free :: proc(p: ^Iop_Vpl, block: u32) -> bool {
	if p.base == 0 {return false}
	before: u32 // the free units that end where `at` is
	for at: u32 = 0; at < p.units; {
		n, free := vpl_get(p, at)
		if n == 0 {return false}
		if p.base + VPL_HEAD + 8 * at + 8 != block {
			before = before + n if free else 0
			at += n
			continue
		}
		if free {return false}
		if at + n < p.units {
			if after, is_free := vpl_get(p, at + n); is_free {n += after}
		}
		vpl_put(p, at - before, before + n, true)
		return true
	}
	return false
}

// Drops pool i, as fpl_delete.
@(private = "file")
vpl_delete :: proc(i: int) {
	id := iop_sched.vpls[i].id
	ordered_remove(&iop_sched.vpls, i)
	th_wait_deleted(.Vpl, id)
}

@(private = "file")
vpl_find :: proc(id: u32) -> ^Iop_Vpl {
	for &p in iop_sched.vpls {
		if p.id == id {return &p}
	}
	return nil
}
