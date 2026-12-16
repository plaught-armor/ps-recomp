// The EE spin skip (ps2/spin.odin) on native loops that call a function
// through cpu.call each pass, as learned code's every jal does. Each loop
// calls a leaf that reads a DMA channel's CHCR (a clean register read) and
// returns the flag the last of a few kernel alarms sets, and loops while it
// is 0. It runs once with the skip on and once with it off, from the same
// machine state, and both runs must end with the same cpu.state (cycles
// included), the same frame count and INTC_STAT, and the same alarm handler
// calls at the same cycles.
//
//   - The leaf is a learned function with a plain return: native code
//     calling native code, so the loop is skipped.
//   - The leaf is a registered function (cpu.call's lookup): skipped too.
//   - The leaf is interpreted: not skipped.
//   - The learned leaf's `jr $ra` goes to another address than its return
//     address, code that then returns there (interp_unwind_find): not
//     skipped.
//   - A registered function that calls the learned leaf through
//     cpu.host_call, as a handler is called: not skipped.
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "ps:core"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import kernel "ps:ps2/kernel"
import "ps:ps2/mem"
import "ps:recomp/mips"
import "ps:recomp/native"
import "ps:recomp/r5900"

FLAG :: u32(0x00100000) // what the last alarm sets
CODE :: u32(0x00200000) // the loops, one each 0x100
HANDLER :: u32(0x00300000) // the alarms' handler, an Odin proc
REG_LEAF :: HANDLER + 0x10 // the leaf as a registered Odin proc
HOST_LEAF :: HANDLER + 0x20 // an Odin proc calling LEARNED through cpu.host_call
LEARNED :: u32(0x00400000) // the leaf, learned
INTERP :: LEARNED + 0x100 // the leaf, interpreted
ELSEWHERE :: LEARNED + 0x200 // the leaf, learned, its jr $ra to LANDING
LANDING :: LEARNED + 0x300 // interpreted: ra = s1, the loop's return address, and back
// Alarm times, in lines; the vblanks between them are events too.
ALARMS :: [?]u32{300, 700, 1200, 2000}

// lui t3, 0x1001; lw t1, 0x9000(t3) (VIF1 CHCR, 0x10009000); lui t2, 0x10;
// lw v0, 0(t2) (FLAG).
LEAF_BODY :: [?]u32{0x3c0b1001, 0x8d699000, 0x3c0a0010, 0x8d420000}
JR_RA :: 0x03e00008

Case :: struct {
	name:    string,
	leaf:    u32, // what each pass calls
	skipped: bool, // what the skip must do with it
}

Call :: struct {
	id:     u64,
	cycles: u64,
}

Result :: struct {
	state:   cpu.Cpu,
	frame:   u64,
	intc:    u32,
	calls:   [len(ALARMS)]Call,
	n_calls: int,
	skipped: u64,
}

calls: [len(ALARMS)]Call
n_calls: int

// The alarm handler: note the call, and set the flag at the last.
handler :: proc() {
	calls[n_calls] = {cpu.reg(&cpu.state.r, 4).d[0], cpu.state.cycles}
	n_calls += 1
	if n_calls == len(ALARMS) {mem.wr32(FLAG, 1)}
}

// The leaf as native code would run it: v0 = FLAG.
reg_leaf :: proc() {
	cpu.reg(&cpu.state.r, 2).d[0] = u64(mem.rd32(FLAG))
}

// The learned leaf called as host code calls a handler.
host_leaf :: proc() {
	cpu.host_call(LEARNED)
}

// The loop at at, calling leaf: s0 = ra, s1 = the jal's return address,
// then jal leaf and beqz v0 back to it, and return.
program :: proc(at, leaf: u32) -> [11]u32 {
	ret := at + 0x14
	return {
		0x03e08021, // addu s0, ra, zero
		0x3c110000 | ret >> 16, // lui s1, ret >> 16
		0x36310000 | ret & 0xffff, // ori s1, s1, ret & 0xffff
		0x0c000000 | (leaf >> 2) & 0x03ffffff, // jal leaf
		0,
		0x1040fffd, // beqz v0, the jal
		0,
		0x0200f821, // addu ra, s0, zero
		JR_RA,
		0,
		0,
	}
}

put :: proc(at: u32, words: []u32) {
	for w, k in words {mem.wr32(at + 4 * u32(k), w)}
}

main :: proc() {
	ps2.init()
	kernel.k.threads[1].co = &core.co_main_thread
	cpu.text_range(CODE, HANDLER + 0x100)
	cpu.register(HANDLER, handler)
	cpu.register(REG_LEAF, reg_leaf)
	cpu.register(HOST_LEAF, host_leaf)

	// The leaves in RAM, two of them learned.
	plain := [?]u32{LEAF_BODY[0], LEAF_BODY[1], LEAF_BODY[2], LEAF_BODY[3], JR_RA, 0}
	// lui ra, LANDING >> 16; ori ra, ra, LANDING & 0xffff; jr ra.
	elsewhere := [?]u32{LEAF_BODY[0], LEAF_BODY[1], LEAF_BODY[2], LEAF_BODY[3], 0x3c1f0000 | LANDING >> 16, 0x37ff0000 | LANDING & 0xffff, JR_RA, 0}
	landing := [?]u32{0x0220f821, JR_RA, 0} // addu ra, s1, zero; jr ra
	put(LEARNED, plain[:])
	put(INTERP, plain[:])
	put(ELSEWHERE, elsewhere[:])
	put(LANDING, landing[:])
	blob, blob_skipped := r5900.learned_blob({{LEARNED, LEARNED, plain[:]}, {ELSEWHERE, ELSEWHERE, elsewhere[:]}}, native.Arch(core.NATIVE_ARCH))
	if blob_skipped != 0 || !ps2.load_learned_blob(blob, "ee_spin_call") {
		fmt.eprintln("FAIL cannot load the learned leaves")
		os.exit(1)
	}

	cases := [?]Case {
		{"learned leaf", LEARNED, true},
		{"registered leaf", REG_LEAF, true},
		{"interpreted leaf", INTERP, false},
		{"jr ra elsewhere", ELSEWHERE, false},
		{"host_call", HOST_LEAF, false},
	}

	arch := native.Arch(core.NATIVE_ARCH)
	a := r5900.native_asm(arch)
	funcs: [len(cases)]native.Blob_Func
	slow: map[string]int
	defer delete(slow)
	for c, k in cases {
		at := CODE + 0x100 * u32(k)
		words := program(at, c.leaf)
		put(at, words[:])
		data := make([]u8, 4 * len(words))
		for w, n in words {
			data[4 * n], data[4 * n + 1], data[4 * n + 2], data[4 * n + 3] = u8(w), u8(w >> 8), u8(w >> 16), u8(w >> 24)
		}
		f := mips.func_make(at, at + u32(len(data)))
		mips.discover(r5900.RULES, {base = at, data = data}, f, {})
		funcs[k] = {at, r5900.native_func(&a, f, {}, 1, &slow)[0].off}
		free_all(context.temp_allocator)
	}
	if len(slow) != 0 {
		fmt.eprintln("FAIL interpreter calls in native code:", slow)
		os.exit(1)
	}
	code, err := core.native_load(native.make_blob(&a, funcs[:], {}), ps2.native_imports())
	if err != "" {
		fmt.eprintln("native_load:", err)
		os.exit(1)
	}

	// The machine state each run starts from.
	start := cpu.state
	vblank_start, vblank_end, frame, next_alarm := kernel.k.vblank_start, kernel.k.vblank_end, kernel.k.frame, kernel.k.next_alarm
	intc_stat, gs_csr := mem.intc_stat, mem.gs_csr

	failed := 0
	for c, k in cases {
		got: [2]Result
		learned_calls: [2]u64
		for on, n in ([2]bool{true, false}) {
			cpu.state = start
			kernel.k.vblank_start, kernel.k.vblank_end, kernel.k.frame, kernel.k.next_alarm = vblank_start, vblank_end, frame, next_alarm
			mem.intc_stat, mem.intc_pending, mem.gs_csr = intc_stat, 0, gs_csr
			mem.wr32(FLAG, 0)
			n_calls = 0
			for t in ALARMS {kernel.set_alarm(t, HANDLER, 0)}
			ps2.spin_on, ps2.spin_tick = on, 1
			skipped := cpu.spin_cycles
			lc := cpu.learned_calls
			run := cast(proc())rawptr(code.base + uintptr(code.funcs[k].off))
			run()
			learned_calls[n] = cpu.learned_calls - lc
			got[n] = {
				state   = cpu.state,
				frame   = kernel.k.frame,
				intc    = mem.intc_stat,
				calls   = calls,
				n_calls = n_calls,
				skipped = cpu.spin_cycles - skipped,
			}
		}
		on, off := got[0], got[1]
		if on.n_calls != len(ALARMS) || len(kernel.k.alarms) != 0 {
			failed += 1
			fmt.eprintfln("FAIL %s: %d alarm calls, %d alarms left", c.name, on.n_calls, len(kernel.k.alarms))
		}
		// A learned leaf must run as learned code, or the case proves nothing.
		if (c.leaf == LEARNED || c.leaf == ELSEWHERE || c.leaf == HOST_LEAF) && learned_calls[1] == 0 {
			failed += 1
			fmt.eprintfln("FAIL %s: the leaf did not run as learned code", c.name)
		}
		on_skipped := on.skipped
		on.skipped = 0
		if !runtime.memory_equal(&on, &off, size_of(Result)) {
			failed += 1
			fmt.eprintfln("FAIL %s: skip on and off differ", c.name)
			fmt.eprintfln("  cycles %d %d, frame %d %d, intc %x %x, calls %v %v", on.state.cycles, off.state.cycles, on.frame, off.frame, on.intc, off.intc, on.calls, off.calls)
		}
		if off.skipped != 0 || (on_skipped != 0) != c.skipped {
			failed += 1
			fmt.eprintfln("FAIL %s: skipped %d cycles on, %d off; want skipped %v", c.name, on_skipped, off.skipped, c.skipped)
		}
		fmt.printfln("%-17s cycles %d, skipped %d (%.1f%%), learned calls %d", c.name, on.state.cycles, on_skipped, 100 * f64(on_skipped) / f64(on.state.cycles), learned_calls[1])
	}
	if failed != 0 {os.exit(1)}
	fmt.println("ok")
}
