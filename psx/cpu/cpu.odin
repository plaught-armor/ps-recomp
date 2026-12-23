// R3000A CPU state and the call dispatcher shared by recompiled code, the
// interpreter and HLE.
//
// Recompiled functions are host procedures. A MIPS `jal` becomes a host call
// through `call`, and `jr $ra` becomes a host return, so the MIPS return
// address only matters to code that inspects it. `call` resolves a target in
// this order: hand-written override, recompiled executable function, BIOS
// vector or table entry, recompiled overlay function whose overlay is
// resident (or executable function demoted by a write to its page, whose code
// is still the same: watch.odin), interpreter.
//
// The package's globals are one R3000's: the PS1's CPU in a psx binary, and
// the IOP's in a ps2 binary, which owns them as the IOP (ps2/iop). No binary
// runs both machines.
package psx_cpu

import "core:fmt"
import "core:os"

import "ps:core"

// Handlers in the packages above this one, set by package psx at init, or
// by ps2/iop for the IOP.
bios_a, bios_b, bios_c: proc(fn: u32)
bios_syscall: proc()
// Runs a call to one of the BIOS's B0 and C0 table entries, or with run
// false only reports that addr is one; false for any other address. May be
// nil.
bios_entry: proc(addr: u32, run: bool) -> bool
irq_check: proc()
interp_run: proc(start: u32)
// Runs the machine's due events; interp_loop calls it.
run_events: proc()
// The GTE (COP2), for interp_loop; nil on the IOP, which has none, so a
// COP2 instruction is bad_insn there. Recompiled PS1 code calls psx/gte
// directly.
gte_cmd: proc(cmd: u32)
gte_read: proc(r: u32) -> u32
gte_write: proc(r, v: u32)
io_read: proc(p: u32, size: u32) -> u32
io_write: proc(p, v: u32, size: u32)
// Loads and stores the bus has no device for (load_slow and store_slow's
// default case), when set: the IOP's devices outside the PS1's I/O window.
// The bus's own cases come first and mean the same on the IOP: the
// scratchpad, 0x1f801000..0x1f802fff to io_read/io_write, the ROM reading
// 0, and the cache control word. SIF, SIO2, SPU2 and expansion 1 reach
// these.
io_far_read: proc(p: u32, size: u32) -> u32
io_far_write: proc(p, v: u32, size: u32)
ram_keep: proc(p: u32)

Cpu :: struct {
	r:      [32]u32,
	hi, lo: u32,
	// Instructions retired; the time base for every device.
	cycles: u64,
}

state: Cpu

// Cycle count at which run_events must next be called.
next_event: u64

// Where the guest code goes on after the run_events being called, set by a
// caller that knows and has every register in state; 0 when it does not. A
// state can be taken there (psx/state.odin).
event_pc: u32

// Guest calls open that host code made and goes on after (call_callback):
// no state holds that host code.
callbacks: int

Func_Proc :: #type proc()

Func_Entry :: struct {
	addr: u32,
	fn:   Func_Proc,
}

// Recompiled function of one overlay: valid while `id` (the overlay's first
// word) is at `slot` in RAM and the function's first code words are `sig`.
// The signature catches a different overlay loaded over part of this one
// without touching its header.
Ovl_Entry :: struct {
	addr: u32,
	slot: u32,
	id:   u32,
	sig:  [4]u32,
	fn:   Func_Proc,
}

@(private)
ovl_resident :: #force_inline proc(e: ^Ovl_Entry) -> bool {
	if r32(e.slot) != e.id {
		return false
	}
	for w, k in e.sig {
		if r32(e.addr + u32(k) * 4) != w {
			return false
		}
	}
	return true
}

@(private)
FN_TABLE_SIZE :: RAM_SIZE / 4

dispatch: struct {
	// Executable functions and overrides, indexed by RAM word.
	fixed:     []Func_Proc,
	overlay:   map[u32][dynamic]Ovl_Entry,
	reported:  map[u32]bool,
}

fn_index :: #force_inline proc(addr: u32) -> u32 {
	return (addr & (RAM_SIZE - 1)) >> 2
}

is_ram_addr :: #force_inline proc(addr: u32) -> bool {
	return addr & 0x1fffffff < 0x800000
}

register_funcs :: proc(entries: []Func_Entry) {
	if dispatch.fixed == nil {
		dispatch.fixed = make([]Func_Proc, FN_TABLE_SIZE)
	}
	for e in entries {
		dispatch.fixed[fn_index(e.addr)] = e.fn
	}
}

register_overlay_funcs :: proc(entries: []Ovl_Entry) {
	for e in entries {
		list := dispatch.overlay[e.addr]
		append(&list, e)
		dispatch.overlay[e.addr] = list
	}
}

// Set by a game port while its own host-side camera replaces the PS1's.
// Also read by recompiled code at patch points (the recompiler's patches
// table names it as the condition): the game's patches skip culling written
// for the PS1 camera.
host_camera: bool

// Columns a wide picture adds on each side of the console's 320
// (render.wide_set), 0 while the picture is the console's. A game's screen
// tests miss what shows only there; they ask host_wide_shows as well.
host_wide: u32

// Whether a corner of a quad, as projected (x low, y high), lies on the wide
// picture's screen, with the 16 pixels a game's tests allow round the
// console's; false while the picture is the console's.
host_wide_shows :: proc "contextless" (corners: [4]u32) -> bool {
	if host_wide == 0 {
		return false
	}
	for s in corners {
		if u16(s) + u16(16 + host_wide) < u16(352 + 2 * host_wide) && u16(s >> 16) + 16 < 272 {
			return true
		}
	}
	return false
}

// host_wide_shows for the four corner words at `at`: the form a recompiled
// patch point can name as its condition.
host_wide_shows_at :: proc(at: u32) -> bool {
	return host_wide != 0 && host_wide_shows({r32(at), r32(at + 4), r32(at + 8), r32(at + 12)})
}

// Average R3000A cost per instruction including memory stalls, what the
// interpreter charges; matches the recompiler's cycles_per_insn option.
CYCLES_PER_INSN :: 2

// Frames presented (one per emulated vblank) since power-on.
presents: u64

// Emulated vblanks since power-on: the clock for anything that must advance
// with emulated time rather than with frames drawn.
vblanks :: proc() -> u64 {
	return presents
}

// Replace the executable's function at addr with a hand-written procedure,
// demoted or not (watch.odin). Returns the recompiled one so the
// replacement can fall back to it; ok is false when no function was
// recompiled at addr, unless hook_unseen takes it (hook.odin).
hook :: proc(addr: u32, fn: Func_Proc) -> (original: Func_Proc, ok: bool) {
	if !registered(addr) {
		if original, ok = demoted_hook(addr, fn); ok {return}
		return hook_exe(addr, fn)
	}
	slot := &dispatch.fixed[fn_index(addr)]
	original, slot^ = slot^, fn
	return original, true
}

// Whether the executable has a function at addr (register_funcs).
registered :: proc(addr: u32) -> bool {
	return dispatch.fixed != nil && is_ram_addr(addr) && addr & 3 == 0 && dispatch.fixed[fn_index(addr)] != nil
}

// Replace the recompiled function at addr of overlay `id` at `slot` with a
// hand-written procedure. Returns the recompiled one so the replacement can
// fall back to it; ok is false when no such function was recompiled, unless
// hook_unseen takes it (hook.odin).
hook_overlay :: proc(addr, slot, id: u32, fn: Func_Proc) -> (original: Func_Proc, ok: bool) {
	list := dispatch.overlay[addr]
	for &e in list {
		if e.slot == slot && e.id == id {
			if e.slot == e.addr {
				return demoted_hook(addr, fn)
			}
			original, e.fn = e.fn, fn
			return original, true
		}
	}
	return hook_late(addr, slot, id, fn)
}

// Return address of the innermost host-level call.
frame_ret: u32
// Native calls that returned past their function to its caller (call_back).
call_backs: u64

// Counts host calls that returned here though on the console they never do
// (ReturnFromException, exit, a longjmp refused). A run that jumped to a
// function which made one does not go on at its link (goto_target). An
// interrupt's are not the interrupted code's (bios.deliver_irq).
no_returns: u32

// Execute the MIPS function at addr and return when it returns.
call :: proc(addr: u32) {
	if plain.on {
		plain_call(addr)
		return
	}
	// A jump to the caller's return address through a register other than
	// $ra (hand-written code saves $ra elsewhere) is a return; track it.
	if .Call in core.trace.active && core.trace_pc_ok(addr) {
		core.tracef(.Call, "%08x ra=%x sp=%x a0=%x a1=%x", addr, state.r[31], state.r[29], state.r[4], state.r[5])
	}
	outer := frame_ret
	frame_ret = state.r[31]
	defer frame_ret = outer
	call_on(addr)
}

// call, for a jump that stays in the function making it (a conditional
// branch, a fall past the code known to be its own) to where host code
// starts: the frame is still that function's, and so its return address,
// whatever link of its own calls $ra holds. As a call the code there would
// take that link for its return address, and a true one that is a link in the
// same code (a function that calls itself) for a jump.
call_own :: proc(addr: u32) {
	if plain.on {
		plain_call(addr)
		return
	}
	if .Call in core.trace.active && core.trace_pc_ok(addr) {
		core.tracef(.Call, "%08x own ra=%x sp=%x a0=%x a1=%x", addr, state.r[31], state.r[29], state.r[4], state.r[5])
	}
	mine := frame_ret
	defer frame_ret = mine
	call_on(addr)
}

@(private)
call_on :: #force_inline proc(addr: u32) {
	when core.FLAT {
		host := flat_host_call
		flat_host_call = true
		defer flat_host_call = host
	}
	if is_ram_addr(addr) && addr & 3 == 0 {
		if fn := dispatch.fixed[fn_index(addr)]; fn != nil {
			fn()
			return
		}
	}
	call_slow(addr)
}

// call, from native code whose call to addr may return elsewhere
// (recomp/r3000 returns_elsewhere): 1 when addr came back to the return
// address of the function making the call (its frame_ret), not to the
// call's own (the $ra the jal left): that function returns too, as the
// interpreter's `jr $ra` unwinds to the outer call. Else 0: it goes on.
// One that came back on another $sp may have entered another task (a game's
// own task switch, task_returned): this task waits in task_switch until it
// is switched back to, and then goes on. Not one that made a host call that
// never returns on the console (no_returns): its registers are another
// context's for that reason.
call_back :: proc(addr: u32) -> u32 {
	mine, link, sp, nr := frame_ret, state.r[31], state.r[29], no_returns
	call(addr)
	ra := state.r[31]
	if ra != link && ra == mine {
		call_backs += 1
		return 1
	}
	if no_returns == nr {task_returned(sp, link)}
	return 0
}

// A `j` (or a fall) from recompiled code in [start, end) to addr, which is
// not one of its blocks. On the R3000 a `jr` is a plain jump: the callee's
// `jr $ra` goes to the $ra it holds then, the $ra this code left in it or
// one the callee loaded itself (a longjmp, or hand-written code that keeps
// $ra in memory and uses the register for data). When that is a pc in this
// code (code that set $ra to one of its own labels, then jumped: a loop
// through a routine) the caller goes on there, and this returns that pc.
// Else it returns 1 (never an aligned pc): the Return that follows runs.
// frame_ret alone cannot tell a return: code that holds data in $ra and
// jumps on sets the callee's frame_ret to that data, so a later `jr $ra`
// back to the true caller matches no frame_ret on the way. A pc outside
// this code goes on in a host frame under this one, so it returns. It
// returns too when $ra is frame_ret (a true tail call; it may be a pc in
// this code when the function called itself).
// A jump at or past this code's start where no function starts goes on in
// this frame, as jump_unknown runs it: a learned run is made from the words
// the interpreter saw, so its function may go on past them (a fall past its
// end, or a `j` over words it never ran to a label it never reached), and
// its `jr $ra` then returns to this code's caller. As a call it would take
// the $ra of the last call made as its frame_ret, and run every outer
// return after it as a jump, until a thread's top returned to ra 0 and
// code ran from address 0. A routine that returns to a label of this code
// comes back the same way: run there, its `jr $ra` to the label either
// goes on in the interpreter or (learned code) returns with $ra the label.
// With own (bit 0 of end) the jump is a conditional branch or a fall: the
// code at addr is this function's own, and runs in its frame (call_own).
tail_call :: proc(addr, start, end_own: u32) -> u32 {
	e, end := state.r[31], end_own &~ 1
	if addr >= start && !has_func(addr) {
		jump_unknown(start, addr)
	} else if end_own & 1 != 0 {
		call_own(addr)
	} else {
		call(addr)
	}
	ra := state.r[31]
	if e == frame_ret || ra == frame_ret || ra - start >= end - start {return 1}
	return ra
}

// A `jr $ra` in recompiled code in [start, end) that calls a routine in its
// own code (recomp/r3000 local_links): the pc in this code where it goes on,
// when $ra is one other than this code's return address (a link of a call
// it made, the loop through a routine having branched into that routine's
// code); else 1 (never an aligned pc), a return.
return_link :: proc(start, end: u32) -> u32 {
	ra := state.r[31]
	if ra == frame_ret || ra - start >= end - start {return 1}
	return ra
}

@(private)
resolve_overlay :: proc(addr: u32) -> ^Ovl_Entry {
	list := dispatch.overlay[addr]
	for &e, k in list {
		if ovl_resident(&e) {
			if k != 0 {
				// Keep the resident variant first for the next lookup.
				list[0], list[k] = list[k], list[0]
			}
			return &list[0]
		}
	}
	return hook_adopt(addr) if hook_overlays else nil
}

// Whether the cpu runs a call to addr without guest code: the A0, B0 and C0
// vectors, a mod's call to its original (MOD_ORIGINAL) and the table
// entries' stubs (bios_entry). With run, the call
// runs too. call_slow runs these; the interpreter asks without run before
// following a jump into one, as the vectors' RAM holds no code to step.
host_call :: proc(addr: u32, run: bool) -> bool {
	switch addr & 0x1fffffff {
	case 0xa0:
		if run {bios_a(state.r[9])}
		return true
	case 0xb0:
		if run {bios_b(state.r[9])}
		return true
	case 0xc0:
		if run {bios_c(state.r[9])}
		return true
	case MOD_ORIGINAL:
		if run {mod_call_original()}
		return true
	}
	return bios_entry != nil && bios_entry(addr, run)
}

@(private)
call_slow :: proc(addr: u32) {
	if host_call(addr, true) {
		return
	}
	if e := resolve_overlay(addr); e != nil {
		when FALLBACK_COUNT {
			if addr in dispatch_demoted {
				dispatch_demoted[addr] += 1
			} else {
				dispatch_overlay[addr] += 1
			}
		}
		if e.slot == e.addr {code_promote(e)}
		e.fn()
		return
	}
	call_guest(addr)
}

// Run the guest code at addr with no recompiled function standing for it:
// a mod function's native code (mod_ram.odin), its learned code, or the
// interpreter. What runs a hooked function no recompiled code stands for
// (mod.odin), whose own entry in the tables is the hook.
@(private)
call_guest :: proc(addr: u32) {
	if mod_run(addr) || run_learned(addr) {
		return
	}
	report_once(addr, "interpreting")
	interpret(addr)
}

// Run the learned function at addr, if one is loaded and current; false
// when there is none. Its code is native, so it is not reported as
// interpreted.
@(private)
run_learned :: proc(addr: u32) -> bool {
	if !learned_loaded {
		return false
	}
	fn := learned_resolve(addr)
	if fn == nil {
		return false
	}
	learned_hits += 1
	fn()
	return true
}

@(private)
interpret :: proc(addr: u32) {
	when FALLBACK_COUNT {fallback_interp[addr] += 1}
	when core.COMPAT_COUNT {core.compat_entry(addr, learn_cpu)}
	// Inside a flat run the run is noted on its own record (flat_nested). A
	// mod region run is not noted: learned code is the game's only.
	nested := false
	when core.FLAT {nested = flat_cur != nil}
	if nested || !core.learn_on(learn_cpu) || mod_ram_has(addr) {
		interp_run(addr)
		return
	}
	f := core.learn_begin(learn_cpu, addr)
	core.learn_handoff[learn_cpu] = f
	interp_run(addr)
	core.learn_handoff[learn_cpu] = nil
	if f != nil {core.learn_end(f)}
}

// Which processor this package is for LEARN (core/learn.odin): the PS1's,
// or the IOP's once iop_cpu_init has run.
learn_cpu: core.Learn_Cpu = .Psx

report_once :: proc(addr: u32, what: string) {
	if !dispatch.reported[addr] {
		dispatch.reported[addr] = true
		fmt.eprintfln("%s %#08x (ra %#08x) at present %d", what, addr, state.r[31], presents)
		// With DUMP, keep RAM as it was so the code can be identified.
		if dir := core.dump_dir(); dir != "" {
			name := fmt.tprintf("%s/ram_interp_%08x.bin", dir, addr)
			if err := os.write_entire_file(name, ram[:]); err != nil {
				fmt.eprintln(core.ENV_PREFIX + "DUMP: ram write failed:", name, err)
			}
		}
	}
}

// A recompiled function jumped to pc, which is not one of its block labels.
jump_unknown :: proc(func, pc: u32) {
	if pc == frame_ret {
		when FALLBACK_COUNT {fallback_jump[{func, pc, .Return}] += 1}
		return
	}
	if pc < func || !is_ram_addr(pc) {
		when FALLBACK_COUNT {fallback_jump[{func, pc, .Call}] += 1}
		call(pc)
		return
	}
	// A host call too: an IOP import stub is known by its address, its words
	// a bare `jr $ra`, and a learned function may end in a `j` to one.
	if has_func(pc) || host_call(pc, false) {
		when FALLBACK_COUNT {fallback_jump[{func, pc, .Call}] += 1}
		call(pc)
		return
	}
	when FALLBACK_COUNT {fallback_jump[{func, pc, .Interp}] += 1}
	if run_learned(pc) {
		return
	}
	report_once(pc, "unlabelled jump target, interpreting")
	interpret(pc)
}

mult :: #force_inline proc(a, b: u32) {
	p := i64(i32(a)) * i64(i32(b))
	state.lo = u32(p)
	state.hi = u32(u64(p) >> 32)
}

multu :: #force_inline proc(a, b: u32) {
	p := u64(a) * u64(b)
	state.lo = u32(p)
	state.hi = u32(p >> 32)
}

div :: #force_inline proc(a, b: u32) {
	n, d := i32(a), i32(b)
	switch {
	case d == 0:
		state.hi = a
		state.lo = n >= 0 ? 0xffffffff : 1
	case a == 0x80000000 && d == -1:
		state.lo = 0x80000000
		state.hi = 0
	case:
		state.lo = u32(n / d)
		state.hi = u32(n % d)
	}
}

divu :: #force_inline proc(a, b: u32) {
	if b == 0 {
		state.lo = 0xffffffff
		state.hi = a
		return
	}
	state.lo = a / b
	state.hi = a % b
}

brk :: proc(pc, code: u32) {
	fmt.eprintfln("break %#x at %#08x", code, pc)
}

bad_insn :: proc(pc, w: u32) {
	fatal("reserved instruction %#08x at %#08x", w, pc)
}

// Stop the game on an error it cannot get past: say so, then save RAM
// (RAMDUMP) and print the compat line (COMPAT).
fatal :: proc(format: string, args: ..any) -> ! {
	msg := fmt.tprintf(format, ..args)
	fmt.eprintln("fatal:", msg)
	ram_dump_env()
	unmapped_print()
	when core.FLAT {flat_print()} else {interp_print()}
	core.learn_report()
	core.compat_report(msg)
	core.exit(1, fmt.tprint("fatal:", msg))
}

// Debug aid: RAMDUMP=<file> saves main RAM for post-mortem, and a
// FALLBACK_COUNT build reports its counters; called where the port exits
// on purpose.
ram_dump_env :: proc() {
	when FALLBACK_COUNT {fallback_dump()}
	if path := core.env("RAMDUMP"); path != "" {
		if err := os.write_entire_file(path, ram[:]); err != nil {
			fmt.eprintln(core.ENV_PREFIX + "RAMDUMP: write failed:", path, err)
		}
	}
}

// ---------------------------------------------------------------- COP0

COP0_SR :: 12
COP0_CAUSE :: 13
COP0_EPC :: 14

cop0: struct {
	sr:    u32,
	cause: u32,
	epc:   u32,
}

// COP0 register r. Recompiled code calls it with a constant r, and the
// switch folds away.
mfc0 :: #force_inline proc(r: u32) -> u32 {
	switch r {
	case COP0_SR:
		return cop0.sr
	case COP0_CAUSE:
		return cop0.cause
	case COP0_EPC:
		return cop0.epc
	case 15:
		return 2 // PRId
	}
	return 0
}

mtc0 :: proc(r, v: u32) {
	switch r {
	case COP0_SR:
		cop0.sr = v
		irq_check()
	case COP0_CAUSE:
		cop0.cause = (cop0.cause & ~u32(0x300)) | (v & 0x300)
	}
}

rfe :: proc() {
	cop0.sr = (cop0.sr & ~u32(0xf)) | ((cop0.sr >> 2) & 0xf)
}

// ExitCriticalSection: interrupts on, and any pending one taken.
exit_critical :: #force_inline proc() {
	cop0.sr |= 0x401
	irq_check()
}

// `syscall`: EnterCriticalSection (a0=1) and ExitCriticalSection (a0=2),
// which the BIOS implements by editing SR, are done here; the BIOS does
// the rest.
syscall :: proc(pc: u32) {
	switch state.r[4] {
	// The BIOS edits the SR saved on exception entry (bits 0x404), which rfe
	// turns into the live IEc/IM2 bits 0x401; edit those directly.
	case 1:
		state.r[2] = (cop0.sr & 0x401) == 0x401 ? 1 : 0
		cop0.sr &= ~u32(0x401)
	case 2:
		exit_critical()
	case 0:
		// NoFunction
	case:
		bios_syscall()
	}
}
