// VU microprograms through the native backend (recomp/vu native_program)
// against the interpreter, run on every target in CI. The programs are
// tests/vu_micro's (tests/vu_programs), each assembled for the host as a
// function of its own and loaded with the runtime's imports. From the same
// random state, the native function and the interpreter must leave the same
// vf, vi, ACC, Q, P, I, R, CLIP, MAC, the pending DIV's I and D bits
// (q_flags), what is pending and when it lands (pend, q_at, p_at), memory and stopping pc; status too on VU0, and on VU1
// in a program that reads it (FSEQ, FSAND, FSOR), as compiled code computes
// it there. Every native run must end the program, no program may call
// the interpreter but for its status reads, and a run from
// one of a program's leaves must leave at once. A miss capture of VU1
// records only what no registered program runs, once across runs
// (test_miss_capture). A second pass
// registers the functions as the runtime does (unless VUNATIVE=0) and runs the
// same trials through vu0_call_micro and vu1_start, which must leave what a
// direct call leaves; after a write into a program's micro memory, they
// must interpret it instead. Before that, one VU1 program with no status
// read, registered alone, must make each outside read of VU1 status a
// compat row (vu_programs.stale_status); after a VU0 program with none, an
// EE CFC2 of status must be one, and after one that reads the sticky bits
// not (vu_programs.stale_status_vu0). A VU0 program that waits for the
// EE parks in native code where the interpreter parks it (test_park).
// On x86-64 the host rounds to nearest after each run, and in each call
// the RZ_MIX program makes to vu.efu, vu.wait or vu1.wait (wait_check). DIV,
// SQRT and RSQRT round in a round_zero function as the interpreter does
// (test_div_rn), and so does ITOF (test_itof_rz; for every i32 with
// ITOF_ALL=1).
// The seed is fixed, so a run is reproducible.
//
//   odin run tests/vu_native -collection:ps=.
package main

import "base:intrinsics"
import "core:fmt"
import "core:math/rand"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "ps:core"
import "ps:ps2"
import "ps:ps2/cpu"
import "ps:ps2/vu"
import "ps:recomp/native"
import "ps:recomp/r5900"
import rvu "ps:recomp/vu"
import "ps:tests/rng"
import "ps:tests/vu_programs"

SEED :: 0x5eed_0b17
TRIALS :: 300
BUDGET :: 1000
END_BIT :: 0x80000000

SPECIAL := [?]u32{0, 0x80000000, 0x7f800000, 0xff800000, 0x7fffffff, 0xffffffff, 0x7f7fffff, 0xff7fffff, 1, 0x3f800000, 0xbf800000, 0x00800000, 0x007fffff,
	0x80800000, 0x807fffff, 0x7f800001, 0xff800001}

@(private = "file")
rnd :: proc() -> u32 {
	switch rand.uint32() % 3 {
	case 0: return SPECIAL[rand.uint32() % len(SPECIAL)]
	case 1: return transmute(u32)(rand.float32_range(-4, 4))
	}
	return rand.uint32()
}

// A random VU state to start from, with I and D clear in status, so the
// merge counts the program's.
@(private = "file")
random_state :: proc(init: ^vu.Vu, mem: []u32) {
	init.vf[0].f = {0, 0, 0, 1}
	for r in 1 ..< 32 {for l in 0 ..< 4 {init.vf[r].u[l] = rnd()}}
	// ACC is always clamped: the interpreter writes it through vclamp, and
	// native code puts it from a clamped result. A round_zero span counts on
	// that, so no infinite or NaN ACC starts a trial.
	for l in 0 ..< 4 {init.acc.f[l] = cpu.fclamp(transmute(f32)rnd())}
	init.vi[0] = 0
	for r in 1 ..< 16 {init.vi[r] = u16(rand.uint32())}
	init.vi[2] = 0xffff
	init.i = transmute(f32)rnd()
	init.q = transmute(f32)rnd()
	init.q_next, init.pend = transmute(f32)rnd(), 0 // as a microprogram starts: nothing pending
	init.q_flags = rand.uint32() & 0x30 // a stale DIV's bits
	init.p_next = transmute(f32)rnd()
	init.q_at, init.p_at = rand.uint32(), rand.uint32() // stale cycles
	init.vih = {} // nor a pair run before it (the branch VI delay's history)
	init.p = transmute(f32)rnd()
	init.mac = rand.uint32() & 0xffff
	init.clip = rand.uint32() & 0xffffff
	init.status = rand.uint32() & 0xfcf
	// As a microprogram starts: every older flag the newest.
	init.old_mac, init.old_status, init.old_clip = init.mac, init.status, init.clip
	init.mac_lazy = 0 // and none left to make (vu.vu_flags_seed settles them)
	for &w in mem {w = rnd()}
}

// At the end (pc with END_BIT), a pending Q and P land, as vu0_exec and
// vu1_exec drain them after the run.
@(private = "file")
drain :: proc(v: ^vu.Vu, pc: u32) {
	if pc & END_BIT != 0 {vu.vu_drain(v)}
}

// The compared runs that ended with flags left to make (vu.Vu.mac_lazy).
@(private = "file")
lazy_ends: int

// Whether got and want hold the same registers, but for the pc.
@(private = "file")
same_regs :: proc(got, want: ^vu.Vu, status: u32) -> bool {
	// A reader, as the runtime's: lazy flags (vu.vu_settle) settle first.
	if got.mac_lazy != 0 {lazy_ends += 1}
	vu.vu_settle(got)
	vu.vu_settle(want)
	same :=got.vi == want.vi && got.acc.u == want.acc.u
	for r in 0 ..< 32 {same &&= got.vf[r].u == want.vf[r].u}
	same &&= transmute(u32)got.q == transmute(u32)want.q && transmute(u32)got.p == transmute(u32)want.p
	// A due cycle is state only while its value is pending, and counts
	// from the cycle (a parked loop runs a different count of laps).
	q_pend, p_pend := want.pend & (vu.VU_PEND_Q | vu.VU_PEND_FLAGS) != 0, want.pend & vu.VU_PEND_P != 0
	same &&= transmute(u32)got.q_next == transmute(u32)want.q_next && (!q_pend || got.q_at - got.cycle == want.q_at - want.cycle)
	same &&= transmute(u32)got.p_next == transmute(u32)want.p_next && (!p_pend || got.p_at - got.cycle == want.p_at - want.cycle)
	same &&= transmute(u32)got.i == transmute(u32)want.i && got.r == want.r && got.clip == want.clip && got.mac == want.mac
	same &&= got.q_flags == want.q_flags && got.pend == want.pend
	return same && (got.status ~ want.status) & status == 0
}

main :: proc() {
	context.random_generator = rng.generator() // the default's stream, faster
	progs := vu_programs.programs()
	arch := native.Arch(core.NATIVE_ARCH)
	a := r5900.native_asm(arch)
	vus := make([]native.Blob_Span, len(progs))
	slow_fails := 0
	for p, k in progs {
		ranges := make([]native.Blob_Range, 1)
		ranges[0] = {0, p.words}
		slow: map[string]int
		kept := vu_programs.status_kept(p.words, p.unit)
		vus[k] = {p.unit == .VU0 ? .Vu0 : .Vu1, 0, u32(rvu.native_program(&a, p.words, nil, p.entries, p.unit, kept, &slow)), ranges}
		pairs := vu_programs.slow_pairs(p.words)
		if slow["pair"] != pairs {
			fmt.eprintfln("FAIL vu_native: program %d leaves %d of its %d slow pairs (status reads, FSSET, FCSET beside CLIP) to the interpreter", k, slow["pair"], pairs)
			slow_fails += 1
		}
		for key, n in slow {
			if key == "pair" && n == pairs {continue}
			fmt.eprintfln("FAIL vu_native: program %d calls the interpreter for %s (%d)", k, key, n)
			slow_fails += 1
		}
		free_all(context.temp_allocator)
	}
	imports := ps2.native_imports()
	imports["vu.wait"] = u64(uintptr(rawptr(wait0)))
	imports["vu1.wait"] = u64(uintptr(rawptr(wait1)))
	efu_host = cast(proc(unit, lw: u32) -> u32)rawptr(uintptr(imports["vu.efu"]))
	imports["vu.efu"] = u64(uintptr(rawptr(efu)))
	code, err := core.native_load(native.make_blob(&a, nil, {}, vus), imports)
	if err != "" {
		fmt.eprintln("FAIL vu_native: native_load:", err)
		os.exit(1)
	}
	if len(code.spans) != len(progs) {
		fmt.eprintfln("FAIL vu_native: %d programs loaded, want %d", len(code.spans), len(progs))
		os.exit(1)
	}

	rz_fails := round_zero_spans(code, progs[:])

	rand.reset(SEED)
	vu.vu_init()
	cases, fails, flagged, status_set, vu1_set := 0, 0, 0, 0, 0
	for p, k in progs {
		run := cast(proc())rawptr(code.base + uintptr(code.spans[k].off))
		vu0 := p.unit == .VU0
		status := vu_programs.status_kept(p.words, p.unit)
		v := vu0 ? &vu.vu0 : &vu.vu1
		nr := &vu.native_run[p.unit == .VU0 ? 0 : 1]
		mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
		mem_init := make([]u32, len(mem))
		mem_want := make([]u32, len(mem))
		defer delete(mem_init)
		defer delete(mem_want)
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(p.words)], p.words)
		for pc in p.pcs {
			cases += 1
			for _ in 0 ..< TRIALS {
				init := v^
				random_state(&init, mem_init)
				// A VU0 program reaches VU1's registers through its window.
				vu1_init := vu0 ? vu_programs.vu1_random(rnd) : vu.vu1

				if vu0 {vu.vu1 = vu1_init}
				v^ = init
				copy(mem, mem_init)
				if vu0 {vu.vu0_call_micro(pc)} else {vu.vu1_start(pc)}
				want := v^
				vu1_want := vu.vu1
				copy(mem_want, mem)

				if vu0 {vu.vu1 = vu1_init}
				v^ = init
				copy(mem, mem_init)
				nr.pc, nr.budget = i32(pc), BUDGET
				in_rz_mix = raw_data(p.words) == raw_data(vu_programs.RZ_MIX)
				run()
				in_rz_mix = false
				if !host_round_nearest() {
					rz_fails += 1
					if rz_fails < 10 {fmt.eprintfln("FAIL vu_native program %d (vu%d, from %04x): the host rounds toward zero after the run", k, vu0 ? 0 : 1, pc)}
				}
				drain(v, u32(nr.pc))
				got := v^
				got_pc := u32(nr.pc)

				if want.mac != init.mac {flagged += 1}
				if vu0 && want.status & 0x30 != 0 {status_set += 1}
				if !vu0 && status & 0x30 != 0 && want.status & 0x30 != 0 {vu1_set += 1}
				same := got_pc == want.tpc | END_BIT && same_regs(&got, &want, status) && slice.equal(mem, mem_want)
				same &&= !vu0 || vu_programs.vu1_same(&vu.vu1, &vu1_want)
				same &&= vu0 || got.cycle == want.cycle // VU1 pairs and stalls, which time an XGKICK's read
				if !same {
					fails += 1
					if fails < 10 {
						r := 0 // the first VF register that differs, else vf31
						for r < 31 && got.vf[r].u == want.vf[r].u {r += 1}
						fmt.eprintfln("FAIL vu_native program %d (vu%d, from %04x): got pc %08x mac %04x status %04x clip %06x vi1 %04x vf%d %08x, want pc %08x mac %04x status %04x clip %06x vi1 %04x vf%d %08x; same Q %v, P %v, I %v, R %v, memory %v",
							k, vu0 ? 0 : 1, pc, got_pc, got.mac, got.status, got.clip, got.vi[1], r, got.vf[r].u,
							want.tpc | END_BIT, want.mac, want.status, want.clip, want.vi[1], r, want.vf[r].u,
							transmute(u32)got.q == transmute(u32)want.q, transmute(u32)got.p == transmute(u32)want.p,
							transmute(u32)got.i == transmute(u32)want.i, got.r == want.r, slice.equal(mem, mem_want))
					}
					break
				}
			}
		}
		// A pair the clamp elision left unlabelled: the run leaves at once,
		// with nothing changed.
		for pc in p.leaves {
			cases += 1
			init := v^
			random_state(&init, mem_init)
			v^ = init
			copy(mem, mem_init)
			nr.pc, nr.budget = i32(pc), BUDGET
			run()
			if u32(nr.pc) != pc || !same_regs(v, &init, status) || !slice.equal(mem, mem_init) {
				fails += 1
				fmt.eprintfln("FAIL vu_native program %d (vu%d, from %04x): got pc %08x, want a leave at once", k, vu0 ? 0 : 1, pc, u32(nr.pc))
			}
		}
	}

	rz_fails += test_div_rn(arch)
	rz_fails += test_itof_rz(arch)
	rz_fails += test_macc_guard(arch)
	rz_fails += test_add_cut(arch)

	// A VU1 program with no status read, registered alone, so compiled VU1
	// code does not compute status: its outside readers are compat rows.
	stale := -1
	for p, k in progs {
		if p.unit == .VU1 && vu_programs.status_reads(p.words) == 0 {stale = k; break}
	}
	if stale < 0 {
		fmt.eprintln("FAIL vu_native: no VU1 program without a status read")
		fails += 1
	} else {
		vu.vu_register_native(1, {{0, progs[stale].words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[stale].off)), 0)
		if !vu_programs.stale_status(progs[stale].words, progs[stale].pcs[0]) {fails += 1}
	}
	// A VU1 program that reads S alone, registered beside it, so compiled
	// VU1 code keeps status bits 0-3 alone: a read of the others is a row.
	low := -1
	for p, k in progs {
		if p.unit == .VU1 && p.entries == nil && vu_programs.status_kept(p.words, p.unit) == rvu.STATUS_LOW {low = k; break}
	}
	if low < 0 {
		fmt.eprintln("FAIL vu_native: no VU1 program that reads S alone")
		fails += 1
	} else {
		vu.vu_register_native(1, {{0, progs[low].words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[low].off)), rvu.STATUS_LOW)
		if !vu_programs.stale_status_low(progs[low].words, progs[low].pcs[0]) {fails += 1}
	}
	// A VU1 program that reads the sticky bits, registered beside them: the
	// first program's code still keeps no status, whatever the others read.
	all := -1
	for p, k in progs {
		if p.unit == .VU1 && p.entries == nil && vu_programs.status_kept(p.words, p.unit) == vu.VU_STATUS_ALL {all = k; break}
	}
	if all < 0 {
		fmt.eprintln("FAIL vu_native: no VU1 program that reads the sticky bits")
		fails += 1
	} else {
		vu.vu_register_native(1, {{0, progs[all].words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[all].off)), vu.VU_STATUS_ALL)
		if stale >= 0 && !vu_programs.stale_status(progs[stale].words, progs[stale].pcs[0]) {fails += 1}
	}
	// The same for VU0: a program with no status read leaves every bit
	// stale for an EE CFC2 of status, one that reads the sticky bits none.
	stale0, all0 := -1, -1
	for p, k in progs {
		if p.unit != .VU0 || p.entries != nil {continue}
		kept := vu_programs.status_kept(p.words, p.unit)
		if stale0 < 0 && vu_programs.status_reads(p.words) == 0 {stale0 = k}
		if all0 < 0 && kept == vu.VU_STATUS_ALL {all0 = k}
	}
	if stale0 < 0 || all0 < 0 {
		fmt.eprintln("FAIL vu_native: no VU0 program without a status read, or none that reads the sticky bits")
		fails += 1
	} else {
		vu.vu_register_native(0, {{0, progs[stale0].words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[stale0].off)), 0)
		if !vu_programs.stale_status_vu0(progs[stale0].words, progs[stale0].pcs[0], 0) {fails += 1}
		vu.vu_register_native(0, {{0, progs[all0].words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[all0].off)), vu.VU_STATUS_ALL)
		if !vu_programs.stale_status_vu0(progs[all0].words, progs[all0].pcs[0], vu.VU_STATUS_ALL) {fails += 1}
	}

	// The runtime's dispatch: the same trials, the micro generation moved
	// for each program's micro memory.
	for p, k in progs {
		if k == stale || k == low || k == all || k == stale0 || k == all0 {continue} // registered above
		vu.vu_register_native(p.unit == .VU0 ? 0 : 1, {{0, p.words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[k].off)), vu_programs.status_kept(p.words, p.unit))
	}
	rand.reset(SEED)
	dispatch_fails := 0
	for p, k in progs {
		run := cast(proc())rawptr(code.base + uintptr(code.spans[k].off))
		vu0 := p.unit == .VU0
		status := vu_programs.status_kept(p.words, p.unit)
		v := vu0 ? &vu.vu0 : &vu.vu1
		nr := &vu.native_run[vu0 ? 0 : 1]
		mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
		mem_init := make([]u32, len(mem))
		mem_want := make([]u32, len(mem))
		defer delete(mem_init)
		defer delete(mem_want)
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(p.words)], p.words)
		if vu0 {vu.vu0_micro_touch()} else {vu.vu1_micro_touch()}
		for pc in p.pcs {
			for _ in 0 ..< TRIALS {
				init := v^
				random_state(&init, mem_init)
				vu1_init := vu0 ? vu_programs.vu1_random(rnd) : vu.vu1

				if vu0 {vu.vu1 = vu1_init}
				v^ = init
				copy(mem, mem_init)
				nr.pc, nr.budget = i32(pc), BUDGET
				run()
				drain(v, u32(nr.pc))
				want := v^
				want_pc := u32(nr.pc) &~ END_BIT
				vu1_want := vu.vu1
				copy(mem_want, mem)

				if vu0 {vu.vu1 = vu1_init}
				v^ = init
				copy(mem, mem_init)
				if vu0 {vu.vu0_call_micro(pc)} else {vu.vu1_start(pc)}
				got := v^
				if got.tpc != want_pc || !same_regs(&got, &want, status) || !slice.equal(mem, mem_want) || (vu0 && !vu_programs.vu1_same(&vu.vu1, &vu1_want)) {
					dispatch_fails += 1
					if dispatch_fails < 10 {
						fmt.eprintfln("FAIL vu_native dispatch program %d (vu%d, from %04x): got pc %04x, want %04x; same registers %v, memory %v",
							k, vu0 ? 0 : 1, pc, got.tpc, want_pc, same_regs(&got, &want, status), slice.equal(mem, mem_want))
					}
					break
				}
			}
		}
	}
	// A write into a registered program's range, which moves the micro
	// generation as every write path does, demotes it: the next call
	// interprets. The probe is run_pc, which only native code writes. The
	// write turns an upper NOP into one with dest bits, still a NOP.
	probed := false
	probe: for p in progs {
		for w, j in p.words {
			if j % 2 == 0 || w != vu_programs.NOP_U {continue}
			vu0 := p.unit == .VU0
			v := vu0 ? &vu.vu0 : &vu.vu1
			nr := &vu.native_run[vu0 ? 0 : 1]
			micro := ([^]u32)(&v.micro[0])[:len(v.micro) / 4]
			call := proc(vu0: bool, nr: ^vu.Native_Run, pc: u32) -> bool {
				if vu0 {vu.vu0_micro_touch()} else {vu.vu1_micro_touch()}
				nr.pc = -1
				if vu0 {vu.vu0_call_micro(pc)} else {vu.vu1_start(pc)}
				return nr.pc != -1
			}
			for &m in micro {m = 0}
			copy(micro, p.words)
			if !call(vu0, nr, p.pcs[0]) {
				fmt.eprintln("FAIL vu_native: the probe's program does not run native")
				dispatch_fails += 1
			}
			micro[j] = vu_programs.NOP_U | 15 << 21
			if call(vu0, nr, p.pcs[0]) {
				fmt.eprintfln("FAIL vu_native: program still runs native after a write at %04x", 4 * j)
				dispatch_fails += 1
			}
			probed = true
			break probe
		}
	}
	if !probed {
		fmt.eprintln("FAIL vu_native: no program to probe")
		dispatch_fails += 1
	}
	dispatch_fails += test_miss_capture(progs[:], arch)
	dispatch_fails += test_park(arch)
	dispatch_fails += test_xtop(arch)
	fmt.printfln("vu_native %v: %d cases x %d trials, %d failing, %d failing dispatched, MAC changed in %d, VU0 I or D set in %d, VU1 in %d, %d ended with flags left to make", arch, cases, TRIALS, fails, dispatch_fails, flagged, status_set, vu1_set, lazy_ends)
	// A VU0 case whose divisors never set I or D would not test the merge.
	if status_set < TRIALS * 3 {fmt.eprintfln("FAIL vu_native: VU0 I or D set in only %d trials", status_set); os.exit(1)}
	if vu1_set < TRIALS * 3 {fmt.eprintfln("FAIL vu_native: VU1 I or D set in only %d trials", vu1_set); os.exit(1)}
	fmt.printfln("vu_native: RZ_MIX called vu.efu, vu.wait or vu1.wait %d times, %d of them not rounding to nearest", wait_calls, wait_fails)
	when ODIN_ARCH == .amd64 {
		if wait_calls == 0 {fmt.eprintln("FAIL vu_native: RZ_MIX made no call out to vu.efu, vu.wait or vu1.wait"); rz_fails += 1}
		if wait_fails > 0 {fmt.eprintfln("FAIL vu_native: %d calls out of RZ_MIX ran the host in round toward zero", wait_fails); rz_fails += 1}
	}
	if fails > 0 || slow_fails > 0 || dispatch_fails > 0 || rz_fails > 0 {os.exit(1)}
}

// A miss capture (VU_CAPTURE=miss, ps2/vu/capture.odin) of VU1 into a file
// of its own: a start where a registered program holds records nothing;
// one where its micro memory differs records the image and the start, once;
// a reopen (the next run) appends nothing and cuts off a last record cut
// short; a run holds the file's lock, and one that finds it held, at
// opening the file or at making it, records nothing (Linux); and past CAPTURE_IMAGES images a start records no new image. Into
// a second file: a compiled program that leaves to a pc outside it records
// that pc, and so does one that leaves at once from a pair it has no label
// for (a clamp elision leave). The failures.
@(private = "file")
test_miss_capture :: proc(progs: []vu_programs.Prog, arch: native.Arch) -> (fails: int) {
	fail :: proc(fails: ^int, msg: string) {
		fmt.eprintln("FAIL vu_native capture:", msg)
		fails^ += 1
	}
	when ODIN_OS != .Linux {
		// The capture file's lock is flock (flock_linux.odin), and the wasi
		// shim (web/wasi.js) cannot cut a file or list a directory.
		fmt.println("vu_native capture: skipped, Linux only")
		return
	}
	IMAGE :: 9 + 16 * 1024
	ENTRY :: 13
	// The file's length and its images; -1 for a record that is not whole.
	parse :: proc(path: string) -> (n: int, images: int) {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil {return -1, -1}
		for pos := 0; pos < len(data); {
			switch data[pos] {
			case 'I': pos += IMAGE; images += 1
			case 'E': pos += ENTRY
			case: return -1, -1
			}
			if pos > len(data) {return -1, -1}
		}
		return len(data), images
	}
	prog: ^vu_programs.Prog
	nop := -1
	find: for &p in progs {
		if p.unit != .VU1 {continue}
		for w, j in p.words {
			if j % 2 == 1 && w == vu_programs.NOP_U {prog, nop = &p, j; break find}
		}
	}
	if prog == nil {
		fail(&fails, "no VU1 program with an upper NOP")
		return
	}
	dir, err := os.make_directory_temp("", "ps_vu_capture_*", context.temp_allocator)
	if err != nil {
		fail(&fails, fmt.tprint("no temp directory:", err))
		return
	}
	path := fmt.tprintf("%s/vu1.cap", dir)
	_ = os.set_env(core.env_name("VU1_CAPTURE"), path)
	_ = os.set_env(core.env_name("VU_CAPTURE"), "miss")
	defer {
		os.unset_env(core.env_name("VU1_CAPTURE"))
		os.unset_env(core.env_name("VU_CAPTURE"))
		vu.vu_capture_reopen()
		_ = os.remove_all(dir)
	}
	micro := ([^]u32)(&vu.vu1.micro[0])[:len(vu.vu1.micro) / 4]
	// Load the program, with its upper NOP given dest bits (still a NOP,
	// but no registered program holds it) unless dest is 0, and the last
	// word of micro memory, outside every program, set to tag.
	start :: proc(micro: []u32, prog: ^vu_programs.Prog, nop: int, dest, tag: u32) {
		for &m in micro {m = 0}
		copy(micro, prog.words)
		micro[nop] = vu_programs.NOP_U | dest << 21
		micro[len(micro) - 1] = tag
		vu.vu1_micro_touch()
		vu.vu1_start(prog.pcs[0])
	}
	vu.vu_capture_reopen()
	start(micro, prog, nop, 0, 0)
	// The file is made at the first record, so none exists yet.
	if os.exists(path) {fail(&fails, "a start a program runs made a capture file")}
	start(micro, prog, nop, 15, 0)
	n, images := parse(path)
	if n < IMAGE + ENTRY || images != 1 || (n - IMAGE) % ENTRY != 0 {fail(&fails, fmt.tprintf("a start no program runs left %d bytes, %d images", n, images))}
	start(micro, prog, nop, 15, 0)
	if again, _ := parse(path); again != n {fail(&fails, fmt.tprintf("the same start again grew the file from %d to %d bytes", n, again))}
	vu.vu_capture_reopen()
	start(micro, prog, nop, 15, 0)
	if again, _ := parse(path); again != n {fail(&fails, fmt.tprintf("a second run grew the file from %d to %d bytes", n, again))}
	when ODIN_OS == .Linux {
		// The run holds the file's lock; one that finds it held, whether at
		// opening the file or at making it, does not capture.
		lock :: proc(path: string, flags: os.File_Flags) -> ^os.File {
			f, e := os.open(path, flags, os.Permissions_Read_All + {.Write_User})
			if e != nil {return nil}
			if !flock_try(f) {
				_ = os.close(f)
				return nil
			}
			return f
		}
		if f := lock(path, {.Read}); f != nil {
			fail(&fails, "a capturing run does not hold its file's lock")
			_ = os.close(f)
		}
		// Close the run's file, then lock it from outside.
		_ = os.set_env(core.env_name("VU1_CAPTURE"), "")
		vu.vu_capture_reopen()
		held := lock(path, {.Read})
		if held == nil {fail(&fails, "cannot lock the capture file")}
		_ = os.set_env(core.env_name("VU1_CAPTURE"), path)
		vu.vu_capture_reopen()
		start(micro, prog, nop, 13, 0)
		if again, _ := parse(path); again != n {fail(&fails, fmt.tprintf("a run that found the file locked grew it from %d to %d bytes", n, again))}
		if held != nil {_ = os.close(held)}
		made := fmt.tprintf("%s/vu1-made.cap", dir)
		_ = os.set_env(core.env_name("VU1_CAPTURE"), made)
		vu.vu_capture_reopen()
		held = lock(made, {.Read, .Write, .Create})
		if held == nil {fail(&fails, "cannot lock a new capture file")}
		start(micro, prog, nop, 13, 0)
		if size, _ := parse(made); size != 0 {fail(&fails, fmt.tprintf("a run that found the file it made locked wrote %d bytes", size))}
		if held != nil {_ = os.close(held)}
		_ = os.set_env(core.env_name("VU1_CAPTURE"), path)
		vu.vu_capture_reopen()
	}
	// A last record cut short, then a reopen and a new image: the cut is gone.
	if f, e := os.open(path, {.Write, .Append}); e == nil {
		os.write(f, []u8{'E', 1, 2, 3, 4})
		_ = os.close(f)
	}
	vu.vu_capture_reopen()
	start(micro, prog, nop, 14, 0)
	grown, more := parse(path)
	if grown < n + IMAGE + ENTRY || more != 2 {fail(&fails, fmt.tprintf("after a cut record: %d bytes, %d images, want whole records past %d and 2 images", grown, more, n))}
	// Images up to the cap, then one more, which runs but is not recorded.
	for tag in 1 ..= u32(vu.CAPTURE_IMAGES - 2) {start(micro, prog, nop, 15, tag)}
	if _, full := parse(path); full != vu.CAPTURE_IMAGES {fail(&fails, fmt.tprintf("%d images, want %d", full, vu.CAPTURE_IMAGES))}
	at_cap, _ := parse(path)
	start(micro, prog, nop, 15, max(u32))
	if past, _ := parse(path); past != at_cap {fail(&fails, fmt.tprintf("past the cap the file grew from %d to %d bytes", at_cap, past))}

	// The pcs of the file's entries, in order.
	entries :: proc(path: string) -> (pcs: [dynamic]u32) {
		pcs.allocator = context.temp_allocator
		data, _ := os.read_entire_file(path, context.temp_allocator)
		for pos := 0; pos < len(data); {
			if data[pos] == 'E' && pos + ENTRY <= len(data) {append(&pcs, u32((^u32le)(&data[pos + 9])^))}
			pos += data[pos] == 'I' ? IMAGE : ENTRY
		}
		return
	}
	path = fmt.tprintf("%s/vu1-leave.cap", dir)
	_ = os.set_env(core.env_name("VU1_CAPTURE"), path)
	vu.vu_capture_reopen()
	// vi1 = TARGET / 8, then JR vi1 to a pair outside the program, which
	// ends there; compiled with its start as its only entry.
	TARGET :: 0x100
	words := []u32 {
		vu_programs.lower_op(vu_programs.IADDIU, 0, 1, 0, TARGET / 8), vu_programs.NOP_U,
		vu_programs.lower_op(vu_programs.JR, 0, 0, 1, 0), vu_programs.NOP_U,
		vu_programs.NOP_L, vu_programs.NOP_U,
	}
	a := r5900.native_asm(arch)
	off := u32(rvu.native_program(&a, words, nil, []u32{0}, .VU1, 0))
	code, err2 := core.native_load(native.make_blob(&a, nil, {}, []native.Blob_Span{{.Vu1, 0, off, []native.Blob_Range{{0, words}}}}), ps2.native_imports())
	if err2 != "" {
		fail(&fails, fmt.tprint("native_load:", err2))
		return
	}
	vu.vu_register_native(1, {{0, words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[0].off)), 0)
	for &m in micro {m = 0}
	copy(micro, words)
	micro[TARGET / 4], micro[TARGET / 4 + 1] = vu_programs.NOP_L, vu_programs.NOP_U | vu_programs.E_BIT
	micro[TARGET / 4 + 2], micro[TARGET / 4 + 3] = vu_programs.NOP_L, vu_programs.NOP_U
	vu.vu1_micro_touch()
	vu.vu1_start(0)
	if pcs := entries(path); len(pcs) != 1 || pcs[0] != TARGET {fail(&fails, fmt.tprintf("a leave to %04x outside the program recorded %v", TARGET, pcs[:]))}
	// A clamp elision leave: the program runs there, but leaves at once.
	elided := false
	for &p in progs {
		if p.unit != .VU1 || len(p.leaves) == 0 {continue}
		for &m in micro {m = 0}
		copy(micro, p.words)
		vu.vu1_micro_touch()
		vu.vu1_start(p.leaves[0])
		pcs := entries(path)
		if len(pcs) != 2 || pcs[1] != p.leaves[0] {fail(&fails, fmt.tprintf("a leave at once from %04x recorded %v", p.leaves[0], pcs[:]))}
		elided = true
		break
	}
	if !elided && rvu.VU_CLAMP_ELIDE {fail(&fails, "no VU1 program with a leave")}
	return
}

// A VU0 program that waits for the EE (vu_programs.park_image) parks in
// native code where the interpreter parks it, with the same registers:
//   - recomp/vu marks the loops it can park in (wait_loop_heads), and no
//     loop with a pair that writes state, a forward branch or a branch that
//     reads an integer register late; its test of an idle pair agrees with
//     the runtime's on every lower opcode, every bit of the lower NOP and
//     every upper bit.
//   - Called directly, the native function stops at the loop's first pair
//     with bit 30 after one turn; with a Q pending, only once it landed;
//     compiled for VU1, never.
//   - Registered, each step of a script (the two loops, a CTC2 that does
//     not end one, a call over the parked program, the loops that end or
//     write state) leaves what the interpreter leaves: registers, older
//     flags, tpc, vu0_parked and VPU-STAT.
// The failures.
@(private = "file")
test_park :: proc(arch: native.Arch) -> (fails: int) {
	fail :: proc(fails: ^int, msg: string) {
		fmt.eprintln("FAIL vu_native park:", msg)
		fails^ += 1
	}
	NOP_L :: vu_programs.NOP_L
	NOP_U :: vu_programs.NOP_U
	PARK_BIT :: 1 << 30
	words := vu_programs.park_image()

	// The loops marked, and the one refused for its late read.
	{
		marked, refused := rvu.wait_loop_heads(words, nil)
		want := []u32{vu_programs.PARK_LOOP_1, vu_programs.PARK_LOOP_2, vu_programs.PARK_DIV_LOOP}
		if !slice.equal(marked, want) {fail(&fails, fmt.tprintf("loops marked: %04x, want %04x", marked, want))}
		if !slice.equal(refused, []u32{vu_programs.PARK_LATE_LOOP}) {
			fail(&fails, fmt.tprintf("loops refused for a late integer read: %04x, want [%04x]", refused, vu_programs.PARK_LATE_LOOP))
		}
		ibeq := vu_programs.lower_op(vu_programs.IBEQ, 0, 1, 0, 3)
		back := vu_programs.lower_op(vu_programs.B, 0, 0, 0, 0x7fd)
		shapes := []struct {name: string, words: []u32} {
			{"an upper that is no NOP", {ibeq, NOP_U, NOP_L, vu_programs.upper(vu_programs.ADD, 1, 2, 3), back, NOP_U, NOP_L, NOP_U}},
			{"a lower that writes an integer register", {ibeq, NOP_U, vu_programs.lower_op(vu_programs.IADDIU, 0, 5, 5, 1), NOP_U, back, NOP_U, NOP_L, NOP_U}},
			{"a delay slot that writes an integer register", {ibeq, NOP_U, NOP_L, NOP_U, back, NOP_U, vu_programs.lower_op(vu_programs.IADDIU, 0, 5, 5, 1), NOP_U}},
			{"a forward branch", {vu_programs.lower_op(vu_programs.B, 0, 0, 0, 1), NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U | vu_programs.E_BIT, NOP_L, NOP_U}},
			{"an E bit", {ibeq, NOP_U, NOP_L, NOP_U | vu_programs.E_BIT, back, NOP_U, NOP_L, NOP_U}},
		}
		for s in shapes {
			m, r := rvu.wait_loop_heads(s.words, nil)
			if len(m) != 0 || len(r) != 0 {fail(&fails, fmt.tprintf("a loop with %s: marked %04x, refused %04x, want neither", s.name, m, r))}
		}
		m, _ := rvu.wait_loop_heads([]u32{ibeq, NOP_U, NOP_L, NOP_U, back, NOP_U, NOP_L, NOP_U}, nil)
		if !slice.equal(m, []u32{0}) {fail(&fails, fmt.tprintf("the plain loop: marked %04x, want [0000]", m))}
	}

	// The two tests of an idle pair, the runtime's and the conversion's.
	{
		uppers, lowers: [dynamic]u32
		append(&uppers, NOP_U, 0, NOP_U | 15 << 21)
		for bit in u32(0) ..< 32 {append(&uppers, NOP_U ~ (1 << bit))}
		for op in u32(0) ..< 128 {
			append(&lowers, op << 25, op << 25 | 0x1ffffff, op << 25 | 0x033c, op << 25 | 1 << 16 | 2 << 11 | 3)
		}
		for bit in u32(0) ..< 32 {append(&lowers, NOP_L ~ (1 << bit))}
		append(&lowers, NOP_L)
		idle, differ := 0, 0
		for uw in uppers {
			for lw in lowers {
				got, want := rvu.pair_idle(uw, lw), vu.vu_pair_idle(uw, lw)
				if got != want {
					differ += 1
					if differ < 5 {fail(&fails, fmt.tprintf("idle pair %08x %08x: the conversion says %v, the runtime %v", uw, lw, got, want))}
				}
				if want {idle += 1}
			}
		}
		// Under the one idle upper: seven branch opcodes of four words each,
		// the NOP with any of its 10 free bits flipped, or none, and the
		// NOP again as its opcode's word.
		if idle != 7 * 4 + 11 + 1 {fail(&fails, fmt.tprintf("%d idle pairs in the sweep, want %d", idle, 7 * 4 + 11 + 1))}
		if !vu.vu_pair_idle(NOP_U, NOP_L) || vu.vu_pair_idle(NOP_U | vu_programs.E_BIT, NOP_L) || vu.vu_pair_idle(NOP_U, vu_programs.lower_op(vu_programs.IADDIU, 0, 7, 7, 1)) {
			fail(&fails, "the runtime's idle test: want a NOP pair idle, one with the E bit or an IADDIU not")
		}
	}

	a := r5900.native_asm(arch)
	ranges := []native.Blob_Range{{0, words}}
	slow: map[string]int
	// VU0 keeps every status bit, so its registers compare whole.
	off0 := u32(rvu.native_program(&a, words, nil, nil, .VU0, vu.VU_STATUS_ALL, &slow))
	off1 := u32(rvu.native_program(&a, words, nil, nil, .VU1, 0, &slow))
	if len(slow) != 0 {fail(&fails, fmt.tprintf("the programs call the interpreter: %v", slow))}
	code, err := core.native_load(native.make_blob(&a, nil, {}, []native.Blob_Span{{.Vu0, 0, off0, ranges}, {.Vu1, 0, off1, ranges}}), ps2.native_imports())
	if err != "" {
		fail(&fails, fmt.tprint("native_load:", err))
		return
	}
	run0 := cast(proc())rawptr(code.base + uintptr(code.spans[0].off))
	run1 := cast(proc())rawptr(code.base + uintptr(code.spans[1].off))

	// The state every run starts from: vf2 + vf3 changes MAC, vf4.x / vf2.x
	// is 2 over a Q of 5, and vi1-vi15 are 1.
	start :: proc(v: ^vu.Vu) {
		for r in 1 ..< 32 {v.vf[r].f = {f32(r), f32(r) + 1, -f32(r), 0}}
		v.acc.f = {}
		v.vi = 1
		v.vi[0] = 0
		v.q, v.q_next, v.q_flags, v.pend = 5, 0, 0, 0
		v.p, v.p_next = 0, 0
		v.vih = {}
		v.mac, v.clip, v.status = 0xffff, 0, 0
		v.old_mac, v.old_status, v.old_clip = v.mac, v.status, v.clip
		v.mac_lazy = 0
	}
	load :: proc(v: ^vu.Vu, words: []u32) {
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(words)], words)
	}
	load(&vu.vu0, words)
	load(&vu.vu1, words)
	vu.vu0_micro_touch()
	vu.vu1_micro_touch()

	// Called directly.
	{
		v, nr := &vu.vu0, &vu.native_run[0]
		start(v)
		nr.pc, nr.budget = 0, BUDGET
		run0()
		if u32(nr.pc) != vu_programs.PARK_LOOP_1 | PARK_BIT || nr.budget != BUDGET - 1 {
			fail(&fails, fmt.tprintf("a direct call into the first loop: pc %08x, budget %d; want %08x, %d", u32(nr.pc), nr.budget, u32(vu_programs.PARK_LOOP_1 | PARK_BIT), BUDGET - 1))
		}
		// From the loop's own first pair, as after a CTC2 that ends nothing.
		nr.pc, nr.budget = vu_programs.PARK_LOOP_1, BUDGET
		run0()
		if u32(nr.pc) != vu_programs.PARK_LOOP_1 | PARK_BIT || nr.budget != BUDGET - 1 {
			fail(&fails, fmt.tprintf("a direct call at the first loop: pc %08x, budget %d; want %08x, %d", u32(nr.pc), nr.budget, u32(vu_programs.PARK_LOOP_1 | PARK_BIT), BUDGET - 1))
		}
		start(v)
		nr.pc, nr.budget = vu_programs.PARK_DIV, BUDGET
		run0()
		if u32(nr.pc) != vu_programs.PARK_DIV_LOOP | PARK_BIT || nr.budget >= BUDGET - 1 || v.pend != 0 || v.q != 2 {
			fail(&fails, fmt.tprintf("a direct call with a DIV before the loop: pc %08x, budget %d, pend %d, Q %v; want %08x, under %d, 0, 2",
				u32(nr.pc), nr.budget, v.pend, v.q, u32(vu_programs.PARK_DIV_LOOP | PARK_BIT), BUDGET - 1))
		}
		v, nr = &vu.vu1, &vu.native_run[1]
		start(v)
		nr.pc, nr.budget = 0, BUDGET
		run1()
		if nr.pc < 0 || u32(nr.pc) & PARK_BIT != 0 || nr.budget > 0 {
			fail(&fails, fmt.tprintf("the first loop compiled for VU1: pc %08x, budget %d; want no bit 30 or 31 and no budget left", u32(nr.pc), nr.budget))
		}
	}

	// The script, interpreted and then with the program registered.
	Step :: struct {
		v:      vu.Vu,
		parked: bool,
		stat:   u32,
		native: bool,
	}
	STEPS :: 9
	NAMES := [STEPS]string {
		"a call into the first loop",
		"a CTC2 that does not end the loop",
		"a call over the parked program",
		"a CTC2 that ends the first loop",
		"a CTC2 that ends the second loop",
		"a loop that counts down",
		"a loop that writes vi7",
		"a DIV before the loop",
		"a loop entered behind an integer write",
	}
	script :: proc(out: ^[STEPS]Step) {
		v, nr := &vu.vu0, &vu.native_run[0]
		note :: proc(out: ^[STEPS]Step, k: int) {
			out[k] = {vu.vu0, vu.vu0_parked, vu.vu0_ctrl_read(29), vu.native_run[0].pc != -1}
			vu.native_run[0].pc = -1
		}
		start(v)
		nr.pc = -1
		vu.vu0_call_micro(0)
		note(out, 0)
		vu.vu0_ctrl_write(5, 9)
		note(out, 1)
		saved, saved_parked := v^, vu.vu0_parked
		vu.vu0_call_micro(vu_programs.PARK_END)
		note(out, 2)
		v^, vu.vu0_parked = saved, saved_parked
		vu.vu0_ctrl_write(1, 0)
		note(out, 3)
		vu.vu0_ctrl_write(2, 0)
		note(out, 4)
		start(v)
		vu.vu0_call_micro(vu_programs.PARK_COUNT)
		note(out, 5)
		start(v)
		vu.vu0_call_micro(vu_programs.PARK_BUSY)
		note(out, 6)
		start(v)
		vu.vu0_call_micro(vu_programs.PARK_DIV)
		note(out, 7)
		start(v)
		vu.vu0_call_micro(vu_programs.PARK_LATE)
		note(out, 8)
	}
	want, got: [STEPS]Step
	script(&want)
	// What the interpreter leaves: parked, and where.
	WANT := [STEPS]struct {parked: bool, tpc: u32} {
		{true, vu_programs.PARK_LOOP_1},
		{true, vu_programs.PARK_LOOP_1},
		{false, vu_programs.PARK_END + 0x10},
		{true, vu_programs.PARK_LOOP_2},
		{false, vu_programs.PARK_END},
		{false, vu_programs.PARK_COUNT_END},
		{false, 0},
		{true, vu_programs.PARK_DIV_LOOP},
		{false, vu_programs.PARK_LATE_END},
	}
	for w, k in want {
		if w.native {fail(&fails, fmt.tprintf("%s: native code ran before the program was registered", NAMES[k]))}
		if w.parked != WANT[k].parked || u32(w.parked) != w.stat || (k != 6 && w.v.tpc != WANT[k].tpc) {
			fail(&fails, fmt.tprintf("%s, interpreted: parked %v, VPU-STAT %d, tpc %04x; want %v at %04x", NAMES[k], w.parked, w.stat, w.v.tpc, WANT[k].parked, WANT[k].tpc))
		}
	}
	if want[4].v.vi[4] != 9 || want[4].v.vi[5] != 9 {fail(&fails, fmt.tprintf("the script's end, interpreted: vi4 %d vi5 %d, want 9 9", want[4].v.vi[4], want[4].v.vi[5]))}
	if want[0].v.old_mac == 0xffff {fail(&fails, "the first loop, interpreted: the ADD before it left the older MAC flags alone")}

	vu.vu_register_native(0, {{0, words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[0].off)), vu.VU_STATUS_ALL)
	vu.vu0_micro_touch()
	script(&got)
	for &g, k in got {
		w := &want[k]
		if !g.native {fail(&fails, fmt.tprintf("%s: no native code ran", NAMES[k]))}
		// The loop that writes vi7 runs to the step limit, which compiled
		// code counts in taken branches: only that it does not park.
		same := g.parked == w.parked && g.stat == w.stat
		if k != 6 {
			same &&= g.v.tpc == w.v.tpc && same_regs(&g.v, &w.v, vu.VU_STATUS_ALL)
			same &&= g.v.old_mac == w.v.old_mac && g.v.old_status == w.v.old_status && g.v.old_clip == w.v.old_clip
			// The integer history is state only while the program is parked.
			same &&= !g.parked || g.v.vih == w.v.vih
		}
		if !same {
			fail(&fails, fmt.tprintf("%s, native: parked %v, VPU-STAT %d, tpc %04x, older MAC %04x; interpreted: parked %v, VPU-STAT %d, tpc %04x, older MAC %04x; same registers %v",
				NAMES[k], g.parked, g.stat, g.v.tpc, g.v.old_mac, w.parked, w.stat, w.v.tpc, w.v.old_mac, same_regs(&g.v, &w.v, vu.VU_STATUS_ALL)))		}
	}
	return
}

// XTOP in native code reads VIF1's TOP as the interpreter does: a VIF1
// stream whose BASE + OFFSET passes 0x3ff, then three MSCALs of a
// registered program, leaves the wrapped TOP in vi1 each time. The failures.
@(private = "file")
test_xtop :: proc(arch: native.Arch) -> (fails: int) {
	words := []u32{vu_programs.lower_sp(0x68, 0, 1, 0), vu_programs.NOP_U | vu_programs.E_BIT, vu_programs.NOP_L, vu_programs.NOP_U}
	a := r5900.native_asm(arch)
	slow: map[string]int
	off := u32(rvu.native_program(&a, words, nil, nil, .VU1, 0, &slow))
	code, err := core.native_load(native.make_blob(&a, nil, {}, []native.Blob_Span{{.Vu1, 0, off, []native.Blob_Range{{0, words}}}}), ps2.native_imports())
	if err != "" || len(slow) != 0 {
		fmt.eprintfln("FAIL vu_native XTOP: native_load %q, interpreter calls %v", err, slow)
		return 1
	}
	vu.vu_register_native(1, {{0, words}}, cast(vu.Vu_Native)rawptr(code.base + uintptr(code.spans[0].off)), 0)
	for &b in vu.vu1.micro {b = 0}
	copy(([^]u32)(&vu.vu1.micro[0])[:len(words)], words)
	vu.vu1_micro_touch()
	feed :: proc(code: ..u32) {
		w := code
		vu.vif_feed(&vu.vifs[1], ([^]u8)(raw_data(w))[:len(w) * 4])
	}
	feed(0x030001ba, 0x02000246) // BASE 0x1ba, OFFSET 0x246
	nr := &vu.native_run[1]
	for want, k in ([3]u16{0x1ba, 0, 0x1ba}) {
		vu.vu1.vi[1] = 0xffff
		nr.pc = -1
		feed(0x14000000) // MSCAL 0
		if nr.pc == -1 || vu.vu1.vi[1] != want {
			fmt.eprintfln("FAIL vu_native XTOP, MSCAL %d: ran native %v, vi1 %x, want %x", k + 1, nr.pc != -1, vu.vu1.vi[1], want)
			fails += 1
		}
	}
	feed(0x03000000, 0x02000000)
	return
}

// MADD and MSUB in a round_zero function whose product guard
// (recomp/vu product_near) takes the vector: one lane FMAX times 1, a
// product of FMAX, the others a denormal times a normal of 2^1 to 2^127.
// product_near recomputes every lane at round to nearest, with no DAZ, so
// a denormal operand there would give a product of 2^-126 or more: the
// operand clamp must have made it zero (op's clamp: minps under DAZ).
// ACC zero or small. Each op alone in a VU1 program; it must leave
// the interpreter's registers. The failures.
MACC_GUARD_CASES :: 20_000
@(private = "file")
test_macc_guard :: proc(arch: native.Arch) -> (fails: int) {
	P :: vu_programs
	ops := [2]u32{P.MADD, P.MSUB}
	progs: [2][]u32
	a := r5900.native_asm(arch)
	spans: [2]native.Blob_Span
	status := [2]u32{}
	for op, k in ops {
		progs[k] = make([]u32, 6)
		copy(progs[k], []u32{P.NOP_L, P.upper(op, 4, 1, 2), P.NOP_L, P.NOP_U | P.E_BIT, P.NOP_L, P.NOP_U})
		status[k] = P.status_kept(progs[k], .VU1)
		slow: map[string]int
		ranges := make([]native.Blob_Range, 1)
		ranges[0] = {0, progs[k]}
		spans[k] = {.Vu1, 0, u32(rvu.native_program(&a, progs[k], nil, nil, .VU1, status[k], &slow)), ranges}
		if len(slow) != 0 {
			fmt.eprintfln("FAIL vu_native MACC_GUARD: op %x calls the interpreter for %v", op, slow)
			fails += 1
		}
	}
	code, err := core.native_load(native.make_blob(&a, nil, {}, spans[:]), ps2.native_imports())
	if err != "" {
		fmt.eprintln("FAIL vu_native MACC_GUARD: native_load:", err)
		return fails + 1
	}

	v := &vu.vu1
	saved := v^
	saved_micro := slice.clone(v.micro[:])
	defer {
		copy(v.micro[:], saved_micro)
		delete(saved_micro)
		v^ = saved
		vu.vu1_micro_touch()
	}
	mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
	mem_init := make([]u32, len(mem))
	defer delete(mem_init)
	init: vu.Vu = v^
	random_state(&init, mem_init)
	copy(mem, mem_init)
	nr := &vu.native_run[1]
	op_fails := [2]int{}
	sign :: proc() -> u32 {return rand.uint32() & 0x80000000}
	for k in 0 ..< 2 {
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(progs[k])], progs[k])
		vu.vu1_micro_touch()
		for _ in 0 ..< MACC_GUARD_CASES {
			start := init
			g := rand.uint32() % 4
			for l in 0 ..< u32(4) {
				x, y: u32
				if l == g {
					x, y = sign() | 0x7f7fffff, sign() | 0x3f800000
				} else {
					x = sign() | (rand.uint32() & 0x7fffff | 1)
					y = sign() | (128 + rand.uint32() % 127) << 23 | rand.uint32() & 0x7fffff
				}
				if rand.uint32() & 1 != 0 {x, y = y, x}
				start.vf[1].u[l], start.vf[2].u[l] = x, y
				start.acc.u[l] = rand.uint32() & 1 != 0 ? sign() : sign() | (1 + rand.uint32() % 140) << 23 | rand.uint32() & 0x7fffff
			}
			v^ = start
			vu.vu1_start(0)
			want := v^
			v^ = start
			nr.pc, nr.budget = 0, BUDGET
			run := cast(proc())rawptr(code.base + uintptr(code.spans[k].off))
			run()
			drain(v, u32(nr.pc))
			if u32(nr.pc) == want.tpc | END_BIT && same_regs(v, &want, status[k]) && v.cycle == want.cycle {continue}
			op_fails[k] += 1
			if op_fails[k] <= 5 {
				fmt.eprintfln("FAIL vu_native MACC_GUARD %s, a %08x b %08x acc %08x: vf4 %08x, want %08x",
					k == 0 ? "MADD" : "MSUB", start.vf[1].u, start.vf[2].u, start.acc.u, v.vf[4].u, want.vf[4].u)
			}
		}
	}
	fmt.printfln("vu_native MACC_GUARD: %d cases, failing MADD %d, MSUB %d", 2 * MACC_GUARD_CASES, op_fails[0], op_fails[1])
	return fails + op_fails[0] + op_fails[1]
}

// ADD's cut of the smaller operand as recomp/vu emits it (big by exponent
// field, small cut below big's last mantissa bit, or to its sign past 23)
// leaves the interpreter's vf4 bit for bit: an ADD alone in a VU1 program
// (a round_zero span) and beside an ESADD (a round to nearest one, as the
// EFU op is near), each from ADD_CUT_CASES vectors whose lanes are a pair
// of exponent difference 0, 1, 2, 22, 23, 24, 25, 30, 31, 64 or random,
// small's bits below the cut all ones, all zeros or random, every sign,
// either order. The failures.
ADD_CUT_CASES :: 200_000
@(private = "file")
test_add_cut :: proc(arch: native.Arch) -> (fails: int) {
	P :: vu_programs
	progs: [2][]u32
	a := r5900.native_asm(arch)
	spans: [2]native.Blob_Span
	status := [2]u32{}
	lows := [2]u32{P.NOP_L, P.lower_sp(P.ESADD, P.XYZ, 0, 5)}
	for low, k in lows {
		progs[k] = make([]u32, 6)
		copy(progs[k], []u32{low, P.upper(P.ADD, 4, 1, 2), P.NOP_L, P.NOP_U | P.E_BIT, P.NOP_L, P.NOP_U})
		status[k] = P.status_kept(progs[k], .VU1)
		slow: map[string]int
		ranges := make([]native.Blob_Range, 1)
		ranges[0] = {0, progs[k]}
		spans[k] = {.Vu1, 0, u32(rvu.native_program(&a, progs[k], nil, nil, .VU1, status[k], &slow)), ranges}
		if len(slow) != 0 {
			fmt.eprintfln("FAIL vu_native ADD_CUT: program %d calls the interpreter for %v", k, slow)
			fails += 1
		}
	}
	code, err := core.native_load(native.make_blob(&a, nil, {}, spans[:]), ps2.native_imports())
	if err != "" {
		fmt.eprintln("FAIL vu_native ADD_CUT: native_load:", err)
		return fails + 1
	}

	v := &vu.vu1
	saved := v^
	saved_micro := slice.clone(v.micro[:])
	defer {
		copy(v.micro[:], saved_micro)
		delete(saved_micro)
		v^ = saved
		vu.vu1_micro_touch()
	}
	mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
	mem_init := make([]u32, len(mem))
	defer delete(mem_init)
	init: vu.Vu = v^
	random_state(&init, mem_init)
	copy(mem, mem_init)
	nr := &vu.native_run[1]
	op_fails := [2]int{}
	ds := [?]u32{0, 1, 2, 22, 23, 24, 25, 30, 31, 64}
	for k in 0 ..< 2 {
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(progs[k])], progs[k])
		vu.vu1_micro_touch()
		for _ in 0 ..< ADD_CUT_CASES {
			start := init
			for l in 0 ..< u32(4) {
				n := rand.uint32() % (len(ds) + 1)
				d := n < len(ds) ? ds[n] : rand.uint32() % 254
				eb := 1 + d + rand.uint32() % (254 - d)
				low := d >= 23 ? u32(0x7fffff) : (u32(1) << d) - 1
				sm := rand.uint32() & 0x7fffff
				switch rand.uint32() % 3 {
				case 0: sm |= low
				case 1: sm &~= low
				}
				x := rand.uint32() & 0x807fffff | eb << 23
				y := rand.uint32() & 0x80000000 | (eb - d) << 23 | sm
				if rand.uint32() & 1 != 0 {x, y = y, x}
				start.vf[1].u[l], start.vf[2].u[l] = x, y
			}
			v^ = start
			vu.vu1_start(0)
			want := v^
			v^ = start
			nr.pc, nr.budget = 0, BUDGET
			run := cast(proc())rawptr(code.base + uintptr(code.spans[k].off))
			run()
			drain(v, u32(nr.pc))
			if u32(nr.pc) == want.tpc | END_BIT && same_regs(v, &want, status[k]) && v.cycle == want.cycle {continue}
			op_fails[k] += 1
			if op_fails[k] <= 5 {
				fmt.eprintfln("FAIL vu_native ADD_CUT %s, a %08x b %08x: vf4 %08x, want %08x",
					k == 0 ? "rz" : "near", start.vf[1].u, start.vf[2].u, v.vf[4].u, want.vf[4].u)
			}
		}
	}
	fmt.printfln("vu_native ADD_CUT: %d cases, failing rz %d, near %d", 2 * ADD_CUT_CASES, op_fails[0], op_fails[1])
	return fails + op_fails[0] + op_fails[1]
}

// DIV, SQRT and RSQRT in a round_zero function (recomp/native
// float_div_rn, float_sqrt_rn) leave the interpreter's Q bit for bit: each
// op beside an ADD, alone in a VU1 program, from DIV_RN_PAIRS random normal
// a and b (half of them with near exponents, so the quotient lands in
// range); quotients 1/(b * 2^24) of an ulp from an f32 midpoint, the
// closest an f32 quotient comes; the one tie, 2^-126 - 2^-150, and 2^-126
// itself; overflow to FMAX; b of exponent 0 and signed zeros; roots of b
// beside a binade edge, where s may round up a step; and the SPECIAL
// values, exponent 255 among them. On x86-64 each program must set round
// toward zero. The failures.
DIV_RN_PAIRS :: 1_000_000
@(private = "file")
test_div_rn :: proc(arch: native.Arch) -> (fails: int) {
	P :: vu_programs
	ops := [3]u32{P.DIV, P.SQRT, P.RSQRT}
	progs: [3][]u32
	a := r5900.native_asm(arch)
	spans: [3]native.Blob_Span
	status := [3]u32{}
	for op, k in ops {
		progs[k] = make([]u32, 6)
		copy(progs[k], []u32{P.lower_sp(op, 0, 2, 1), P.upper(P.ADD, 4, 1, 2), P.NOP_L, P.NOP_U | P.E_BIT, P.NOP_L, P.NOP_U})
		status[k] = P.status_kept(progs[k], .VU1)
		slow: map[string]int
		ranges := make([]native.Blob_Range, 1)
		ranges[0] = {0, progs[k]}
		spans[k] = {.Vu1, 0, u32(rvu.native_program(&a, progs[k], nil, nil, .VU1, status[k], &slow)), ranges}
		if len(slow) != 0 {
			fmt.eprintfln("FAIL vu_native DIV_RN: op %x calls the interpreter for %v", op, slow)
			fails += 1
		}
	}
	code, err := core.native_load(native.make_blob(&a, nil, {}, spans[:]), ps2.native_imports())
	if err != "" {
		fmt.eprintln("FAIL vu_native DIV_RN: native_load:", err)
		return fails + 1
	}
	when ODIN_ARCH == .amd64 {
		bytes := ([^]u8)(rawptr(code.base))[:code.size]
		for s, k in code.spans {
			end := k + 1 < len(code.spans) ? int(code.spans[k + 1].off) : code.size
			has := false
			for i in int(s.off) ..< end {
				if sets_rz(bytes, i) {has = true; break}
			}
			if !has {
				fmt.eprintfln("FAIL vu_native DIV_RN: op %x's program does not set round toward zero", ops[k])
				fails += 1
			}
		}
	}

	v := &vu.vu1
	saved := v^
	saved_micro := slice.clone(v.micro[:])
	defer {
		copy(v.micro[:], saved_micro)
		delete(saved_micro)
		v^ = saved
		vu.vu1_micro_touch()
	}
	mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
	mem_init := make([]u32, len(mem))
	defer delete(mem_init)
	init: vu.Vu = v^
	random_state(&init, mem_init)
	copy(mem, mem_init)
	runs, midpoints, op_fails := 0, 0, [3]int{}
	// One case: a and b in every lane of vf1 and vf2.
	check :: proc(k: int, ab: [2]u32, code: core.Native_Code, init: ^vu.Vu, progs: ^[3][]u32, status: [3]u32, op_fails: ^[3]int, runs: ^int) {
		v := &vu.vu1
		nr := &vu.native_run[1]
		start := init^
		start.vf[1].u = ab[0]
		start.vf[2].u = ab[1]
		v^ = start
		vu.vu1_start(0)
		want := v^
		v^ = start
		nr.pc, nr.budget = 0, BUDGET
		run := cast(proc())rawptr(code.base + uintptr(code.spans[k].off))
		run()
		drain(v, u32(nr.pc))
		runs^ += 1
		if u32(nr.pc) == want.tpc | END_BIT && same_regs(v, &want, status[k]) && v.cycle == want.cycle {return}
		op_fails[k] += 1
		if op_fails[k] <= 5 {
			names := [3]string{"DIV", "SQRT", "RSQRT"}
			fmt.eprintfln("FAIL vu_native DIV_RN %s, a %08x b %08x: Q %08x flags %x status %04x, want Q %08x flags %x status %04x",
				names[k], ab[0], ab[1],
				transmute(u32)v.q, v.q_flags, v.status, transmute(u32)want.q, want.q_flags, want.status)
		}
	}
	// Each op's program in micro memory in turn, interpreted from pc 0.
	for k in 0 ..< 3 {
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(progs[k])], progs[k])
		vu.vu1_micro_touch()
		normal :: proc(e: u32) -> u32 {return rand.uint32() & 0x807fffff | e << 23}
		for n in 0 ..< DIV_RN_PAIRS {
			eb := 1 + rand.uint32() % 254
			ea := 1 + rand.uint32() % 254
			if n & 1 == 0 {ea = u32(clamp(i32(eb) + i32(rand.uint32() % 241) - 120, 1, 254))}
			check(k, {normal(ea), normal(eb)}, code, &init, &progs, status, &op_fails, &runs)
		}
		// Quotients next to a midpoint: B odd, M = -e B^-1 mod 2^24 + 2^24
		// (odd, so M / 2^24 is an f32 midpoint), A = (M B + e) / 2^24
		// exactly; A / B lies e / (B 2^24) from it.
		for n in 0 ..< 60_000 {
			B := u64(rand.uint32() & 0x7fffff | 0x800001)
			inv := B // B^-1 mod 2^24 by Newton: each step doubles the good bits
			for _ in 0 ..< 5 {inv = inv * (2 - B * inv) & 0xffffff}
			M, A: u64
			if n & 1 == 0 { // e = +1, above the midpoint
				M = (0x1000000 - inv) & 0xffffff + 0x1000000
				A = (M * B + 1) >> 24
				if A << 24 != M * B + 1 {continue}
			} else { // e = -1, below it
				M = inv + 0x1000000
				A = (M * B - 1) >> 24
				if A << 24 != M * B - 1 {continue}
			}
			if A >= 0x1000000 || A < 0x800000 {continue}
			midpoints += 1
			eb := 1 + rand.uint32() % 254
			ea := u32(clamp(i32(eb) + i32(rand.uint32() % 201) - 100, 1, 254))
			sa, sb := rand.uint32() & 0x80000000, rand.uint32() & 0x80000000
			check(k, {sa | ea << 23 | u32(A) & 0x7fffff, sb | eb << 23 | u32(B) & 0x7fffff}, code, &init, &progs, status, &op_fails, &runs)
		}
		fixed := [?][2]u32{
			{0x3f7fffff, 0x7e800000}, {0xbf7fffff, 0x7e800000}, {0x3f7fffff, 0xfe800000}, // 2^-126 - 2^-150: the tie
			{0x3f800000, 0x7e800000}, {0x3f800000, 0x7f000000}, {0x3f800001, 0x7e800000}, {0x3f7ffffe, 0x7e800000}, // 2^-126, 2^-127, by it
			{0x7f7fffff, 0x3f000000}, {0xff7fffff, 0x3f000000}, {0x7f7fffff, 0x3f7fffff}, {0x7f000000, 0x3f800001}, // overflow, edge
			{0x3f800000, 0}, {0x3f800000, 0x80000000}, {0, 0}, {0x80000000, 0x80000000}, {0, 0x3f800000}, {0x80000000, 0x3f800000},
			{0x3f800000, 1}, {0xbf800000, 0x007fffff}, {0x3f800000, 0x80400000}, // b of exponent 0
			{0x3f800000, 0x7f800000}, {0x3f800000, 0x7fffffff}, {0x3f800000, 0xff800000}, {0x7f800000, 0x3f800000}, // exponent 255
		}
		for ab in fixed {check(k, ab, code, &init, &progs, status, &op_fails, &runs)}
		for x in SPECIAL {for y in SPECIAL {check(k, {x, y}, code, &init, &progs, status, &op_fails, &runs)}}
		// Roots beside a binade edge, b in steps of an ulp about 2^n.
		for edge in ([?]u32{0x00800000, 0x3f000000, 0x3f800000, 0x40000000, 0x40800000, 0x7f000000, 0x7f7fff00}) {
			for d in 0 ..< 64 {
				b := edge - 32 + u32(d)
				check(k, {0x3f800000, b}, code, &init, &progs, status, &op_fails, &runs)
				check(k, {rand.uint32() & 0x807fffff | (1 + rand.uint32() % 254) << 23, b}, code, &init, &progs, status, &op_fails, &runs)
			}
		}
	}
	fmt.printfln("vu_native DIV_RN: %d runs (%d by a midpoint), failing DIV %d, SQRT %d, RSQRT %d", runs, midpoints, op_fails[0], op_fails[1], op_fails[2])
	if midpoints < 3 * 5_000 {
		fmt.eprintfln("FAIL vu_native DIV_RN: only %d quotients by a midpoint", midpoints)
		fails += 1
	}
	return fails + op_fails[0] + op_fails[1] + op_fails[2]
}

// ITOF0, ITOF4, ITOF12 and ITOF15 in a round_zero function (recomp/vu op:
// only a lane outside -2^24 ..< 2^24 converts in round to nearest) leave
// the interpreter's vf3 bit for bit: each beside an ADD, alone in a VU1
// program, from vf1 with every lane at each edge value (2^24 - 1, 2^24,
// 2^24 + 1, their negatives, the i32 extremes, 0, 2^25 - 1 and 2^25 + 1,
// and an odd value above 2^30), each edge value in one lane among small
// ones, and ITOF_RZ_CASES random vectors, each lane in range or any i32 by
// a coin. On x86-64 each program must set round toward zero. The failures.
ITOF_RZ_CASES :: 200_000
@(private = "file")
test_itof_rz :: proc(arch: native.Arch) -> (fails: int) {
	P :: vu_programs
	progs: [4][]u32
	a := r5900.native_asm(arch)
	spans: [4]native.Blob_Span
	status: [4]u32
	for bc in 0 ..< 4 {
		progs[bc] = make([]u32, 6)
		copy(progs[bc], []u32{P.NOP_L, P.upper_sp(P.ITOF0 + u32(bc), 15, 3, 1), P.NOP_L, P.upper(P.ADD, 4, 2, 2) | P.E_BIT, P.NOP_L, P.NOP_U})
		status[bc] = P.status_kept(progs[bc], .VU1)
		slow: map[string]int
		ranges := make([]native.Blob_Range, 1)
		ranges[0] = {0, progs[bc]}
		spans[bc] = {.Vu1, 0, u32(rvu.native_program(&a, progs[bc], nil, nil, .VU1, status[bc], &slow)), ranges}
		if len(slow) != 0 {
			fmt.eprintfln("FAIL vu_native ITOF_RZ: bc %d calls the interpreter for %v", bc, slow)
			fails += 1
		}
	}
	code, err := core.native_load(native.make_blob(&a, nil, {}, spans[:]), ps2.native_imports())
	if err != "" {
		fmt.eprintln("FAIL vu_native ITOF_RZ: native_load:", err)
		return fails + 1
	}
	when ODIN_ARCH == .amd64 {
		bytes := ([^]u8)(rawptr(code.base))[:code.size]
		for s, k in code.spans {
			end := k + 1 < len(code.spans) ? int(code.spans[k + 1].off) : code.size
			has := false
			for i in int(s.off) ..< end {
				if sets_rz(bytes, i) {has = true; break}
			}
			if !has {
				fmt.eprintfln("FAIL vu_native ITOF_RZ: bc %d's program does not set round toward zero", k)
				fails += 1
			}
		}
	}

	v := &vu.vu1
	saved := v^
	saved_micro := slice.clone(v.micro[:])
	defer {
		copy(v.micro[:], saved_micro)
		delete(saved_micro)
		v^ = saved
		vu.vu1_micro_touch()
	}
	mem := ([^]u32)(raw_data(v.mem))[:len(v.mem) / 4]
	mem_init := make([]u32, len(mem))
	defer delete(mem_init)
	init: vu.Vu = v^
	random_state(&init, mem_init)
	copy(mem, mem_init)
	runs, bc_fails := 0, [4]int{}
	all := core.env("ITOF_ALL") == "1"
	// One case: lanes x of vf1.
	check :: proc(bc: int, x: [4]i32, code: core.Native_Code, init: ^vu.Vu, status: [4]u32, bc_fails: ^[4]int, runs: ^int) {
		v := &vu.vu1
		nr := &vu.native_run[1]
		start := init^
		start.vf[1].i = x
		v^ = start
		vu.vu1_start(0)
		want := v^
		v^ = start
		nr.pc, nr.budget = 0, BUDGET
		run := cast(proc())rawptr(code.base + uintptr(code.spans[bc].off))
		run()
		drain(v, u32(nr.pc))
		runs^ += 1
		if u32(nr.pc) == want.tpc | END_BIT && same_regs(v, &want, status[bc]) && v.cycle == want.cycle {return}
		bc_fails[bc] += 1
		if bc_fails[bc] <= 5 {
			fmt.eprintfln("FAIL vu_native ITOF_RZ bc %d, vf1 %v: vf3 %08x, want %08x", bc, x, v.vf[3].u, want.vf[3].u)
		}
	}
	EDGE := [?]i32{1 << 24 - 1, 1 << 24, 1 << 24 + 1, -(1 << 24) + 1, -(1 << 24), -(1 << 24) - 1, min(i32), max(i32), 0, 1 << 25 - 1, 1 << 25 + 1, 0x4000_0001}
	for bc in 0 ..< 4 {
		for &b in v.micro {b = 0}
		copy(([^]u32)(&v.micro[0])[:len(progs[bc])], progs[bc])
		vu.vu1_micro_touch()
		small :: proc() -> i32 {return i32(rand.uint32() % (1 << 25)) - 1 << 24}
		for e in EDGE {
			check(bc, {e, e, e, e}, code, &init, status, &bc_fails, &runs)
			for l in 0 ..< 4 {
				x := [4]i32{small(), small(), small(), small()}
				x[l] = e
				check(bc, x, code, &init, status, &bc_fails, &runs)
			}
		}
		for _ in 0 ..< ITOF_RZ_CASES {
			x: [4]i32
			for &l in x {l = rand.uint32() & 1 == 0 ? small() : i32(rand.uint32())}
			check(bc, x, code, &init, status, &bc_fails, &runs)
		}
		if all {bc_fails[bc] += itof_all(bc, code, &init, &runs)}
	}
	fmt.printfln("vu_native ITOF_RZ: %d runs, failing ITOF0 %d, ITOF4 %d, ITOF12 %d, ITOF15 %d", runs, bc_fails[0], bc_fails[1], bc_fails[2], bc_fails[3])
	return fails + bc_fails[0] + bc_fails[1] + bc_fails[2] + bc_fails[3]
}

// With ITOF_ALL=1, test_itof_rz also runs bc's program once for each
// quad of i32s 4k ..< 4k + 4 (each i32 in one lane), from init and with
// nothing reset between runs but vf1 and the run's pc and budget, and
// checks vf3 against f32(i) times the scale, as the interpreter computes it
// (round to nearest; no lane is clamped). The failures, the first 5 shown.
@(private = "file")
itof_all :: proc(bc: int, code: core.Native_Code, init: ^vu.Vu, runs: ^int) -> (fails: int) {
	SCALE := [4]f32{1, 1.0 / 16, 1.0 / 4096, 1.0 / 32768}
	v := &vu.vu1
	nr := &vu.native_run[1]
	v^ = init^
	run := cast(proc())rawptr(code.base + uintptr(code.spans[bc].off))
	for k in u32(0) ..< 1 << 30 {
		x := [4]u32{4 * k, 4 * k + 1, 4 * k + 2, 4 * k + 3}
		v.vf[1].u = x
		nr.pc, nr.budget = 0, BUDGET
		run()
		for l in 0 ..< 4 {
			want := transmute(u32)(f32(i32(x[l])) * SCALE[bc])
			if v.vf[3].u[l] == want {continue}
			fails += 1
			if fails <= 5 {
				fmt.eprintfln("FAIL vu_native ITOF_RZ all, bc %d, i %d: vf3 %08x, want %08x", bc, i32(x[l]), v.vf[3].u[l], want)
			}
		}
	}
	runs^ += 1 << 30
	fmt.printfln("vu_native ITOF_RZ all: bc %d, every i32, %d failing", bc, fails)
	return fails
}

// ldmxcsr of round toward zero (recomp/native x64_mxcsr): ldmxcsr
// [rip + rel32], the word there MXCSR_RZ.
RZ_LDMXCSR :: [?]u8{0x0f, 0xae, 0x15}

// Whether the code at i is an ldmxcsr of the round toward zero word.
@(private = "file")
sets_rz :: proc(bytes: []u8, i: int) -> bool {
	op := RZ_LDMXCSR
	if i + len(op) + 4 > len(bytes) || !slice.equal(bytes[i:][:len(op)], op[:]) {return false}
	rel := (^i32le)(&bytes[i + len(op)])^
	at := i + len(op) + 4 + int(rel)
	return at >= 0 && at + 4 <= len(bytes) && (^u32le)(&bytes[at])^ == native.MXCSR_RZ
}

// On x64 the RZ_MIX and RZ_EDGE programs' functions on each unit must set
// round toward zero (recomp/vu round_zero_span), and RZ_UNDER's must not;
// says how many functions do. Returns the failures.
round_zero_spans :: proc(code: core.Native_Code, progs: []vu_programs.Prog) -> (fails: int) {
	when ODIN_ARCH != .amd64 {return}
	bytes := ([^]u8)(rawptr(code.base))[:code.size]
	n := 0
	for p, k in progs {
		start, end := int(code.spans[k].off), code.size
		for s in code.spans {if int(s.off) > start && int(s.off) < end {end = int(s.off)}}
		has := false
		for i in start ..< end {
			if sets_rz(bytes, i) {has = true; break}
		}
		if has {n += 1}
		if (raw_data(p.words) == raw_data(vu_programs.RZ_MIX) || raw_data(p.words) == raw_data(vu_programs.RZ_EDGE)) && !has {
			fmt.eprintfln("FAIL vu_native: program %d (vu%d), %d words, does not set round toward zero", k, p.unit == .VU0 ? 0 : 1, len(p.words))
			fails += 1
		}
		if raw_data(p.words) == raw_data(vu_programs.RZ_UNDER) && has {
			fmt.eprintfln("FAIL vu_native: program %d (vu%d), RZ_UNDER, 4 add or mul ops to 1 near op, sets round toward zero", k, p.unit == .VU0 ? 0 : 1)
			fails += 1
		}
	}
	fmt.printfln("vu_native: %d of %d functions set round toward zero", n, len(progs))
	return
}

// The host's rounding after a native run: 1 + 0.75 ulp is 1 + 1 ulp to
// nearest, 1 toward zero.
rn_one: f32 = 1
rn_part := transmute(f32)u32(0x33c00000) // 1.5 * 2^-24
host_round_nearest :: proc() -> bool {
	sum := intrinsics.volatile_load(&rn_one) + intrinsics.volatile_load(&rn_part)
	return transmute(u32)sum == 0x3f800001
}

// vu.efu, vu.wait and vu1.wait as the test loads them: each call out of the
// RZ_MIX program, a round_zero function on x86-64 and arm64, must find the
// host rounding to nearest (recomp/native x64_call, a64_call), which
// wait_fails counts it does not. Not the waits on arm64, integer work that
// keeps the mode it finds (recomp/vu micro_wait_pair).
in_rz_mix: bool
efu_host: proc(unit, lw: u32) -> u32
efu :: proc(unit, lw: u32) -> u32 {wait_check(); return efu_host(unit, lw)}
wait_calls, wait_fails: int
wait_check :: proc() {
	if !in_rz_mix {return}
	wait_calls += 1
	if !host_round_nearest() {wait_fails += 1}
}
wait0 :: proc(s: u32) {when ODIN_ARCH != .arm64 {wait_check()}; vu.vu0_wait(s); clobber()}
wait1 :: proc(s: u32) {when ODIN_ARCH != .arm64 {wait_check()}; vu.vu1_wait(s); clobber()}

// x86-64 SysV: every vector register is caller-saved, so a call out of a
// span may change the ones holding its constants (recomp/native Asm.kreg),
// which the span must load again after it. vu.wait and vu1.wait set
// xmm12-15 to all ones (pcmpeqd) before they return, from code mapped
// once (clobber_code); Win64 keeps them across a call, arm64 has none.
CLOBBER := [?]u8 {
	0x66, 0x45, 0x0f, 0x76, 0xe4, // pcmpeqd xmm12, xmm12
	0x66, 0x45, 0x0f, 0x76, 0xed, // pcmpeqd xmm13, xmm13
	0x66, 0x45, 0x0f, 0x76, 0xf6, // pcmpeqd xmm14, xmm14
	0x66, 0x45, 0x0f, 0x76, 0xff, // pcmpeqd xmm15, xmm15
	0xc3, // ret
}
clobber_code: proc "c" ()
clobber :: proc() {
	when ODIN_ARCH == .amd64 && ODIN_OS != .Windows {
		if clobber_code == nil {
			page, err := virtual.reserve_and_commit(4096)
			assert(err == nil, "vu_native: clobber page")
			copy(page, CLOBBER[:])
			assert(virtual.protect(raw_data(page), 4096, {.Read, .Execute}), "vu_native: clobber page protect")
			clobber_code = transmute(proc "c" ())raw_data(page)
		}
		clobber_code()
	} else {
		// The import is for the branch above; -vet counts it unused on the
		// other targets.
		_ = virtual.protect
	}
}
