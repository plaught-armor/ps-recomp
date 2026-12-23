// Emotion Engine CPU state and the call dispatcher shared by recompiled code.
//
// Recompiled functions are Odin procs that read and write `state` directly.
// MIPS calls become host calls; `call` finds the proc for an address
// through a table indexed by word offset into .text.
package ps2_cpu

import "base:intrinsics"
import "core:fmt"
import "ps:core"
import r5900 "../r5900"

// A general-purpose register: 128 bits on the R5900. Non-MMI instructions
// only touch the low doubleword.
Gpr :: struct #raw_union {
	q:  u128,
	d:  [2]u64,
	sd: [2]i64,
	w:  [4]u32,
	sw: [4]i32,
	h:  [8]u16,
	sh: [8]i16,
	b:  [16]u8,
	sb: [16]i8,
	// SIMD views for MMI instructions the recompiler emits inline
	vw: #simd[4]u32,
	vsw: #simd[4]i32,
	vh: #simd[8]i16,
	vuh: #simd[8]u16,
	vb: #simd[16]u8,
	vsb: #simd[16]i8,
}

Fpr :: struct #raw_union {
	f: f32,
	u: u32,
	i: i32,
}

// The GPRs, in the slots r5900.GPR_SLOT gives: reach GPR n through reg.
// A struct and not an array, so that indexing it by a GPR's number does
// not compile, and so that a state file from before the permutation
// refuses to load ("its type changed") instead of loading into the
// wrong registers.
Gpr_File :: struct {
	slot: [32]Gpr,
}

// GPR n (its low 5 bits) of a register file.
reg :: #force_inline proc "contextless" (f: ^Gpr_File, n: $T) -> ^Gpr where intrinsics.type_is_integer(T) {
	return &f.slot[r5900.gpr_slot[n & 31]]
}

// The header before r is the machine's, not a thread's: state_restore keeps
// it, and the spin probe and a hook's return leave it out. It sits before r
// so native code reaches it, and r's first 14 slots (the GPRs it uses
// most, r5900.GPR_SLOT), with a one-byte displacement (recomp/r5900
// native.odin STATE_SLOT).
Cpu :: struct {
	cycles:     u64,
	// The cycles at which run_events next has work: native code, the
	// interpreter and recompiled code call it once cycles reach it.
	next_event: u64,
	// Set while an unwind returns to an outer call (ps2 interp_call): native
	// code tests it after each guest call (recomp/r5900 native.odin) and
	// recompiled Odin code too (emit.odin), and returns at once. Set and
	// cleared within one call chain.
	unwinding:  bool,
	r:          Gpr_File,
	hi, lo:     Gpr, // d[1] are HI1/LO1 of the second multiply pipe
	sa:         u32, // shift amount for QFSRV, in bits: 8 times what MFSA reads
	f:          [32]Fpr,
	acc:        Fpr,
	fcr31:      u32,
	cop0:       [32]u32, // [9] is not Count but its base (count_read)
}

state: Cpu

// What the interpreter charges an instruction; matches the recompiler's
// cycles_per_insn option.
CYCLES_PER_INSN :: 1

EE_CLOCK :: 294_912_000

// The timing of a video mode, in EE cycles: a field (a vblank to the next),
// a scan line, and the blank from a vblank's start to its end. hz_num /
// hz_den is the field rate, which the host paces to.
Video :: struct {
	pal:    bool,
	frame:  u64,
	line:   u64,
	blank:  u64,
	hz_num: u64,
	hz_den: u64,
}

// NTSC 59.94 Hz and its progressive modes: 262 whole lines a field, 22 of
// them blank.
CYCLES_PER_FRAME :: EE_CLOCK * 1001 / 60000
CYCLES_PER_LINE :: CYCLES_PER_FRAME / 262
VIDEO_NTSC :: Video{false, CYCLES_PER_FRAME, CYCLES_PER_LINE, 22 * CYCLES_PER_LINE, 60000, 1001}
// PAL 50 Hz, and 576p: 625 lines a frame of two fields, of which 576 show,
// so 24 whole lines of each field's 312.5 are blank.
CYCLES_PER_FRAME_PAL :: EE_CLOCK / 50
CYCLES_PER_LINE_PAL :: EE_CLOCK / (25 * 625)
VIDEO_PAL :: Video{true, CYCLES_PER_FRAME_PAL, CYCLES_PER_LINE_PAL, 24 * CYCLES_PER_LINE_PAL, 50, 1}

// The timing of the mode the console is in now. Host state: kernel.k.pal is
// the mode a snapshot holds, and a load sets this from it.
video := VIDEO_NTSC

// Set while the kernel runs interrupt handlers; a raised interrupt then
// waits for them to return instead of ending the current block.
in_interrupt: bool

// What ran since the spin skip (ps2/spin.odin) armed its probe that a loop
// at a fixed point must not do: SPIN_SIDE for an effect the snapshot of EE
// state and RAM cannot show (a register read, a syscall, the interpreter, a
// read or write of COP0 Count), SPIN_EVENT for run_events and all its handlers did,
// SPIN_ROTATE for a RotateThreadReadyQueue, whose effects on the threads the
// probe compares itself (kernel/spin.odin). Nonzero but for SPIN_ROTATE, the
// probe does not skip.
spin_dirty: u32
SPIN_SIDE :: 1
SPIN_EVENT :: 2
SPIN_ROTATE :: 4
// The bytes of a Cpu the spin probe compares, from r: all but the header.
STATE_BYTES :: int(offset_of(Cpu, cop0)) + size_of(Cpu{}.cop0) - int(offset_of(Cpu, r))
// The cycles the spin skip added, for STATS.
spin_cycles: u64

// DEBUG=1: dump threads every two seconds; 2: also trace syscalls; 3: trace
// GS register writes. Set by the kernel at init.
debug: int

FCR31_C :: 0x800000
FCR31_WRITE :: r5900.FCR31_WRITE
FCR31_ONES :: r5900.FCR31_ONES

sx32 :: #force_inline proc "contextless" (v: u32) -> u64 {
	return u64(i64(i32(v)))
}

// COP0 Count runs with the cycles, so cop0[9] holds its base: the cycles at
// which it read 0. A write of v moves the base. Emitted and native code do
// the same inline (recomp/r5900).
count_read :: proc "contextless" (c: ^Cpu) -> u32 {
	return u32(c.cycles) - c.cop0[9]
}

count_write :: proc "contextless" (c: ^Cpu, v: u32) {
	c.cop0[9] = u32(c.cycles) - v
}

// The performance counters. MTC0 and MFC0 of register 25 reach three: PCCR,
// which cop0[25] holds, with the word's low bit clear, and PCR0 and PCR1 by
// its bits 1 to 5. The two live in cop0[21] and cop0[22], numbers the R5900
// leaves unused: the count while stopped, and while running what to add to
// the cycles. The events that count time or finished instructions count
// cycles here; the rest (cache misses, stalls) stay still. Measured:
// ps2autotests cpu/ee_cop0/performance.
PERF_PCCR :: 25
@(private)
PERF_PCR :: 21

@(private)
perf_runs :: proc "contextless" (c: ^Cpu, n: uint) -> bool {
	ctl := c.cop0[PERF_PCCR]
	if ctl >> 31 == 0 || ctl >> (10 * n) & 0x1e == 0 {return false}
	switch ctl >> (10 * n + 5) & 31 {
	case 1, 2, 12: return true // cycles, single issues, instructions finished
	}
	return false
}

perf_read :: proc "contextless" (c: ^Cpu, w: u32) -> u32 {
	if w & 1 == 0 {return c.cop0[PERF_PCCR]}
	n := uint(w >> 1 & 1)
	return c.cop0[PERF_PCR + n] + (perf_runs(c, n) ? u32(c.cycles) : 0)
}

perf_write :: proc "contextless" (c: ^Cpu, w, v: u32) {
	now := u32(c.cycles)
	if w & 1 != 0 {
		n := uint(w >> 1 & 1)
		c.cop0[PERF_PCR + n] = v - (perf_runs(c, n) ? now : 0)
		return
	}
	if w >> 1 & 31 != 0 {return} // only MTPS 0 writes PCCR
	for n in uint(0) ..< 2 {if perf_runs(c, n) {c.cop0[PERF_PCR + n] += now}}
	c.cop0[PERF_PCCR] = v & 0x800ffbfe
	for n in uint(0) ..< 2 {if perf_runs(c, n) {c.cop0[PERF_PCR + n] -= now}}
}

// Make state the saved registers of a thread or of interrupted code. The
// header and Count's base are the machine's, so they stay as they are.
state_restore :: proc "contextless" (saved: ^Cpu) {
	cycles, next, unwinding, base := state.cycles, state.next_event, state.unwinding, state.cop0[9]
	pccr, pcr0, pcr1 := state.cop0[PERF_PCCR], state.cop0[PERF_PCR], state.cop0[PERF_PCR + 1]
	state = saved^
	state.cycles, state.next_event, state.unwinding, state.cop0[9] = cycles, next, unwinding, base
	state.cop0[PERF_PCCR], state.cop0[PERF_PCR], state.cop0[PERF_PCR + 1] = pccr, pcr0, pcr1
}

// ---------------------------------------------------------------- dispatch

Func_Proc :: #type proc()

// The program's code range, from the recompiler's text_range call.
text_lo, text_hi: u32

@(private)
fn_table: []Func_Proc

@(private)
reported: map[u32]bool

// Host state, outside the emulated heap: snapshots never need it.
text_range :: proc(lo, hi: u32) {
	text_lo, text_hi = lo, hi
	fn_table = make([]Func_Proc, (hi - lo) / 4, core.long_allocator())
}

// The table's address, for wasm32 native code's in-line calls, which read
// its slice (data at 0, len at 4) and text_lo at every call: dispatch_set
// may have taken it away since.
fn_table_at :: proc() -> rawptr {return &fn_table}

register :: proc(addr: u32, fn: Func_Proc) {
	t := fn_held != nil ? fn_held : fn_table
	t[(addr - text_lo) >> 2] = fn
}

// The table while dispatch_set has it off, nil while it is on.
@(private)
fn_held: []Func_Proc

// Turn the whole table on or off: off, lookup finds no function, so every
// call is interpreted. The kernel turns it off when a program switch
// (ExecPS2) leaves other code over the recompiled range: a native function
// calls the others it knew directly, so only the whole table can go.
dispatch_set :: proc(on: bool) {
	if on && fn_held != nil {
		fn_table, fn_held = fn_held, nil
	} else if !on && fn_held == nil {
		fn_table, fn_held = nil, fn_table
	}
}

// The address of each function in the table, and the word ram held there
// at entries_keep. Host state, as the table is.
@(private)
entry_addr, entry_word: []u32

// The table entry kept at each entry_addr, and which of entry_fns
// functions it belongs to: entries with the same proc are one function's
// (wasm32 code registers every block of a function, all with the
// function's proc). For entries_apply.
@(private)
entry_fn: []Func_Proc
@(private)
entry_fid: []u32
@(private)
entry_fns: int

// Keep the first word of every entry in the table, on or off, as ram holds
// it now, and the entry itself. The range has to be in ram.
entries_keep :: proc(ram: []u8) {
	t := fn_held != nil ? fn_held : fn_table
	n := 0
	for fn in t {n += int(fn != nil)}
	delete(entry_addr)
	delete(entry_word)
	delete(entry_fn)
	delete(entry_fid)
	entry_addr, entry_word = make([]u32, n), make([]u32, n)
	entry_fn, entry_fid = make([]Func_Proc, n), make([]u32, n)
	fid := make(map[Func_Proc]u32, context.temp_allocator)
	n = 0
	for fn, i in t {
		if fn == nil {continue}
		a := text_lo + u32(i) << 2
		entry_addr[n], entry_word[n] = a, intrinsics.unaligned_load((^u32)(&ram[a]))
		id, ok := fid[fn]
		if !ok {
			id = u32(len(fid))
			fid[fn] = id
		}
		entry_fn[n], entry_fid[n] = fn, id
		n += 1
	}
	entry_fns = len(fid)
}

// How many of the kept words ram no longer holds, of how many.
entries_changed :: proc(ram: []u8) -> (changed, of: int) {
	for a, i in entry_addr {
		changed += int(intrinsics.unaligned_load((^u32)(&ram[a])) != entry_word[i])
	}
	return changed, len(entry_addr)
}

// The table, on or off, as entries_keep kept it less every function one
// of whose kept words ram no longer holds: all of that function's entries
// are cleared, the others hold their function again. A function of the
// state of ram alone, not of what was applied before. changed: the kept
// words ram no longer holds, of `of`; fns: the functions cleared; slots:
// the entries cleared.
entries_apply :: proc(ram: []u8) -> (changed, of, fns, slots: int) {
	t := fn_held != nil ? fn_held : fn_table
	gone := make([]bool, entry_fns, context.temp_allocator)
	for a, i in entry_addr {
		if intrinsics.unaligned_load((^u32)(&ram[a])) == entry_word[i] {continue}
		changed += 1
		f := entry_fid[i]
		fns += int(!gone[f])
		gone[f] = true
	}
	for a, i in entry_addr {
		fn := entry_fn[i]
		if gone[entry_fid[i]] {
			fn = nil
			slots += 1
		}
		t[(a - text_lo) >> 2] = fn
	}
	return changed, len(entry_addr), fns, slots
}

// Unchecked: the slot is tested against len(fn_table) first.
lookup :: proc(addr: u32) -> Func_Proc #no_bounds_check {
	i := (addr - text_lo) >> 2
	if addr < text_lo || addr & 3 != 0 || i >= u32(len(fn_table)) {
		return nil
	}
	return fn_table[i]
}

// Runs the guest code at an address no function is registered at, as a
// call that returns at its `jr $ra`: ps2 sets the EE interpreter here. Nil
// makes such a call fatal.
interp_hook: proc(addr: u32)

// A guest call to addr. To the spin skip (ps2/spin.odin) it is code calling
// code, no side effect of its own outside FLAT: a registered function is
// native code, whose effects mark spin_dirty where they happen, and
// interp_hook marks what it runs that is not (the interpreter, an unwind, a
// mod's chain). Host code's calls are host_call and thread_call, which mark.
// Under FLAT every call is the runner's nested one (flat_call), still a side
// effect.
call :: proc(addr: u32) {
	// FLAT runs no recompiled code: every call goes to the interpreter.
	when core.FLAT {
		spin_dirty |= SPIN_SIDE
	} else {
		if fn := lookup(addr); fn != nil {
			fn()
			return
		}
	}
	if interp_hook != nil {
		interp_hook(addr)
		return
	}
	fatal("call to unknown function %08x (ra %08x)", addr, u32(reg(&state.r, 31).d[0]))
}

// cpu.call from host code that runs guest code and goes on after it (an
// interrupt handler, a syscall the program installed): a barrier record
// marks it on the chain, so an unwind never goes past it (ps2
// interp_unwind_find) and a run it enters is not direct.
host_call :: proc(addr: u32) {
	spin_dirty |= SPIN_SIDE // host code calling guest code (ps2/spin.odin)
	when core.FLAT {
		call(addr)
	} else {
		fr := Interp_Frame {
			target  = addr,
			sp      = u32(reg(&state.r, 29).d[0]),
			depth   = interp_top == nil ? 0 : interp_top.depth,
			barrier = true,
			prev    = interp_top,
		}
		interp_top = &fr
		interp_barriers += 1
		call(addr)
		interp_top = fr.prev
	}
}

// cpu.call for a thread's entry (the kernel's thread start, ExecPS2, the boot).
thread_call :: proc(addr: u32) {
	spin_dirty |= SPIN_SIDE // host code calling guest code (ps2/spin.odin)
	interp_base = addr
	call(addr)
}

// Runs the rest of a native function from pc, inside it but no label of it
// (jump_unknown), and returns at the function's `jr $ra`: ps2 sets the EE
// interpreter here (interp_jump). Nil makes such a jump fatal.
jump_hook: proc(pc: u32)

// A jump inside a function to an address that is no label of it. Discovery
// splits a function after a mid-body `jr $ra`, so switch cases past it land
// in what was recompiled as another function: continue there as a tail call
// (the guest stack frame is shared). A pc no function is registered at runs
// in jump_hook, whose `jr $ra` returns here, the function's return: the
// native code then returns too.
jump_unknown :: proc(fn, pc: u32) {
	spin_dirty |= SPIN_SIDE
	// Only x64 and arm64 code calls it, which FLAT never runs; a FLAT
	// build's table holds wasm32 code, which is no Func_Proc.
	when !core.FLAT {
		if f := lookup(pc); f != nil {
			f()
			return
		}
	}
	if jump_hook != nil {
		jump_hook(pc)
		return
	}
	fatal("function %08x: jump to %08x which is not a label", fn, pc)
}

// ---------------------------------------------------------------- mods

// EE mod hooks (ps2/mod.odin) keep here what the kernel and recompiled
// code see. Host state, not in snapshots.
//
// mod_on: mods are loaded. mod_depth: before and after hooks now running,
// nested; while it is above 0, run_events handles nothing and sets
// mod_held instead, and a thread switch or a program switch is fatal.
mod_on: bool
mod_depth: int
mod_held: bool

// The hooked set (recomp option mod_hooks) the registered recompiled code
// was built for: its register procedure sets it, 0 for none. Loaded mods
// must hook exactly that set (ps2 mods_check).
mod_hooks_hash: u64

// The replacements running in the recursive model, innermost first, on the
// host stack: what mod_call_original calls. depth is mod_depth when it was
// called. site -1 is a marker: code inside it is not inside the
// replacement below (an original, an interrupt handler). Each thread has
// its own (mod_inners by thread id, swapped by the kernel's thread switch);
// an exec starts with none. Unused under FLAT, whose runs keep the chain as
// data (ps2/mod.odin).
Mod_Inner :: struct {
	site, depth: int,
	prev:        ^Mod_Inner,
}
mod_inner: ^Mod_Inner
mod_inners: [256]^Mod_Inner

// ---------------------------------------------------------------- unwind

// The calls the EE interpreter's runs are inside (ps2 interp_body),
// innermost first, on the host stack: the address each returns to and the
// guest sp at the call, so a `jr $ra` to an outer call's return address
// with that call's sp (a longjmp) returns there instead of to its own
// caller. target is the address called; direct: no host code's call
// (barrier) is under the run that made the call, so an unwind may return
// past the native code between (unwinding); gaps: the runs down to the
// thread's base, this one's included, with host code between one and the
// record below (native code, or the kernel's at the base). Each
// thread has its own (interp_tops by thread id, swapped by the kernel's
// thread switch); an exec starts with none. Emulated: the records are on
// the coroutines' stacks, which snapshots hold. Unused under FLAT, whose
// runs keep the chain as data (kernel.Flat_Ctx).
Interp_Frame :: struct {
	ret, sp, target: u32,
	depth:           u32, // records in the chain, this one included (barriers not counted)
	gaps:            u32,
	direct:          bool,
	barrier:         bool, // host code's call (host_call), no interpreted run's
	prev:            ^Interp_Frame,
}
interp_top: ^Interp_Frame
interp_tops: [256]^Interp_Frame

// A run's own facts, an interpreted one's (ps2 interp_body) or a learned
// function's: its return address and the guest sp at its call; whether no
// host code's call is under it (direct: mods' chains count as one); and the
// gaps under it (Interp_Frame): one more than the top record's when the call
// into it is not that record's, or with none, not the thread's base.
// jumped: the run is the rest of a native function from a pc no label of
// it (jump_hook), so its `jr $ra` that unwinds to no call returns.
Interp_Run :: struct {
	ra, sp, gaps: u32,
	direct:       bool,
	jumped:       bool,
}

// A learned function running (ps2 interp_call), so its `jr $ra` to another
// address than run.ra with another sp than run.sp unwinds or jumps as an
// interpreted run's does (ps2 learned_jr): learned code makes its calls as
// native code does, with no Interp_Frame, so its own return is the only
// one to check. It is also the record of the call that entered it: a
// `jr $ra` above it to run.ra with run.sp unwinds to it (ps2
// interp_unwind_find), which is how a call learned code made is found.
// Each thread has its own (learned_tops by thread id, swapped with
// interp_top); like those records, on the coroutines' stacks, so of any
// two of a thread's records and runs the inner is at the lower address.
Learned_Run :: struct {
	using run: Interp_Run,
	entry:     u32,
	prev:      ^Learned_Run,
}
learned_top: ^Learned_Run
learned_tops: [256]^Learned_Run
// The most records any chain held (printed as the game ends: not state).
interp_max_depth: u32
// Barrier records host_call pushed (printed as the game ends: not state).
interp_barriers: u64
// Unwinds and jumps (ps2 interp_unwind_find), all and those across native
// code's calls, and jumps refused at NATIVE_STALE_MAX (printed as the game
// ends: not state).
interp_unwinds, interp_unwinds_native, interp_jumps, interp_jumps_native, interp_stale: u64

// The entry of the thread starting now (thread_call): an interpreted run
// entered there with no records open is the thread's base, with only the
// kernel's host code under it (ps2 interp_body). Not state: read only as a
// run starts, right after thread_call sets it.
interp_base: u32

// The most calls an unwind looks through, both interpreters: past it a
// `jr $ra` returns as before.
UNWIND_MAX :: 64

// The most host code gaps (Interp_Frame.gaps) a jump leaves open under
// its run, each of them native frames that no return may reach again: past
// it the `jr $ra` returns as before (shown once). A jump walks every record
// to the base, so UNWIND_MAX bounds the records; this bounds the native
// frames among them.
NATIVE_STALE_MAX :: 32

// The most records a chain holds, each a run's host frames on its thread's
// coroutine stack (core.CO_STACK, 8 MiB): past it the call is fatal. A call
// whose callee jumps away and never returns leaves its record open (ps2
// interp_call: a `jr $ra` no call returns to), so a loop of those would
// grow the host stack without end. Measured on linux amd64 (the distance
// between nested records): a record takes 2656 bytes with -o:speed, 672
// with -o:none. With 4 KiB each for those and any native code between,
// 8 MiB less 1 MiB of headroom holds 1792.
INTERP_DEPTH_MAX :: 1792

bad_insn :: proc(pc, w: u32) {
	fatal("invalid instruction %08x at %08x", w, pc)
}

brk :: proc(pc, w: u32) {
	if trap_hook != nil {
		spin_dirty |= SPIN_SIDE
		trap_hook(pc)
		return
	}
	fatal("break %d at %08x", (w >> 6) & 0xfffff, pc)
}

// For tests only: with trap_hook set, a trap or a BREAK calls it in place of
// fatal and the guest carries on past it.
trap_hook: proc(pc: u32)

trap :: proc(pc: u32) {
	if trap_hook != nil {
		spin_dirty |= SPIN_SIDE
		trap_hook(pc)
		return
	}
	fatal("trap at %08x", pc)
}

// Stop the game on an error it cannot get past: say so with the registers,
// then print the compat line (COMPAT).
fatal :: proc(format: string, args: ..any) -> ! {
	core.fatal_cleanup_run()
	msg := fmt.tprintf(format, ..args)
	fmt.eprintln("ee:", msg)
	dump_regs()
	unmapped_print()
	learned_print()
	flat_print()
	core.learn_report()
	core.compat_report(msg)
	core.exit(1, fmt.tprint("ee:", msg))
}

// The distinct addresses logged per kind of unmapped access (read, write);
// past them a game sweeping unmapped memory is counted, not logged.
UNMAPPED_LOG :: 64

// Unmapped accesses: the addresses logged (a snap region, ps2 snap.odin),
// and per kind how many were logged and how many there were. The counts
// are diagnostics, not in snapshots.
unmapped_seen: map[u32]bool
@(private = "file")
unmapped_logged: [2]int
@(private = "file")
unmapped_count: [2]u64

// An access to an unmapped address (from the bus), said once per address
// up to UNMAPPED_LOG per kind.
unmapped :: proc(a: u32, write: bool) {
	k := int(write)
	what := write ? "write" : "read"
	unmapped_count[k] += 1
	if unmapped_logged[k] == UNMAPPED_LOG || a in unmapped_seen {return}
	unmapped_seen[a] = true
	unmapped_logged[k] += 1
	fmt.eprintfln("ee: unmapped %s at %08x", what, a)
	if unmapped_logged[k] == UNMAPPED_LOG {
		fmt.eprintfln("ee: unmapped %ss: %d addresses logged, more only counted", what, UNMAPPED_LOG)
	}
}

// Where a run ends: the counts, when any access went unlogged.
unmapped_print :: proc() {
	logged := unmapped_logged[0] + unmapped_logged[1]
	if unmapped_count[0] + unmapped_count[1] == u64(logged) {return}
	fmt.eprintfln("ee: unmapped accesses: %d reads, %d writes, %d logged", unmapped_count[0], unmapped_count[1], logged)
}

GPR_NAMES := [32]string {
	"zero", "at", "v0", "v1", "a0", "a1", "a2", "a3", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7",
	"s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "t8", "t9", "k0", "k1", "gp", "sp", "fp", "ra",
}

dump_regs :: proc() {
	for n in 0 ..< 32 {
		fmt.eprintf("%4s %016x%s", GPR_NAMES[n], reg(&state.r, n).d[0], n % 4 == 3 ? "\n" : "  ")
	}
	fmt.eprintfln("  hi %016x    lo %016x  cycles %d", state.hi.d[0], state.lo.d[0], state.cycles)
}

// Emulated state, saved and restored by snapshots (snap.odin).
cpu_snap :: proc() {
	core.snap_add(&state)
	// A state file from before GPR_SLOT holds r as [32]Gpr in register order.
	core.state_convert(Gpr_File, [32]Gpr, proc(dst: ^Gpr_File, src: ^[32]Gpr) {
		for g, n in src {reg(dst, n)^ = g}
	})
	// Before it moved into state, its own region: the name stays, so state
	// files from then load.
	core.snap_add(&state.next_event, "&next_event")
	core.snap_add(&in_interrupt)
	core.snap_add(&reported)
	when !core.FLAT {
		core.snap_add_native(&interp_top)
		core.snap_add_native(&interp_tops)
		core.snap_add_native(&learned_top)
		core.snap_add_native(&learned_tops)
	}
}
