// Every VU arithmetic op the native backend compiles (recomp/vu), with every
// dest mask and broadcast, against the interpreter bit for bit: the result,
// ACC, Q, clip, MAC and status. Each op is a VU1 program of its own that runs
// it six times on registers of its own, reading MAC and status after each
// (FMAND, FSAND), four ways: on two registers, with vf0 as ft, with vf0 as
// fs, and with an fs the code knows is clamped.
//
// Then the EE's: each op as a VU0 macro instruction, six in an EE function
// (recomp/r5900) with MAC and status read after each, and the FPU's ops the
// same way with ACC set before each.
//
// Operands: the cube of EDGES (zeros, denormals, the largest, infinite and
// NaN values, powers of two and their neighbours), then random ones by class:
// raw bits, exponents near each other (what an add cuts), and products at
// both ends of the range, with mantissas that end in runs of zeros or ones
// (ties and their neighbours).
//
// It prints a hash of every result. Those depend on the seed and the settings
// alone, so a host whose interpreter is slow (arm64 under an emulator) can
// run with VU_EXACT_INTERP=0, which checks nothing itself, and compare its
// hash with one that checked.
//   VU_EXACT_RUNS   random runs of each op's full dest mask, 24 lanes each
//                   (default 2000; the other masks and ways get 1/16)
//   VU_EXACT_PART   k/n: only every n-th op, from k
//
//   odin run tests/vu_exact -collection:ps=.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "ps:core"
import "ps:ps2"
import "ps:ps2/vu"
import "ps:ps2/cpu"
import "ps:ps2/mem"
import "ps:recomp/mips"
import "ps:recomp/native"
import "ps:recomp/r5900"
import rvu "ps:recomp/vu"
import P "ps:tests/vu_programs"

SLOTS :: 6
EDGES := [?]u32 {
	0, 0x80000000, 1, 0x80000001, 0x007fffff, 0x807fffff, 0x00800000, 0x80800000, 0x00800001, 0x80800001,
	0x7f7fffff, 0xff7fffff, 0x7f7ffffe, 0xff7ffffe, 0x7f800000, 0xff800000, 0x7f800001, 0xff800001, 0x7fffffff, 0xffffffff,
	0x3f800000, 0xbf800000, 0x3f7fffff, 0xbf7fffff, 0x3f800001, 0xbf800001, 0x34000000, 0x33800000, 0xb3ffffff, 0x33000000,
	0x4b000000, 0xcb7fffff, 0x4b800001, 0x4effffff, 0x4f000000, 0xcf000000, 0x4f000001, 0x7f000000, 0xfe800000, 0x7e7fffff,
	0x5f800000, 0x5f7fffff, 0x20000000, 0x1fffffff,
}

Way :: enum {Regs, Vf0_Ft, Vf0_Fs, Known}

state: u64
next :: proc "contextless" () -> u32 {
	state ~= state << 13
	state ~= state >> 7
	state ~= state << 17
	return u32((state * 0x2545f4914f6cdd1d) >> 32)
}

mantissa :: proc "contextless" () -> u32 {
	r := next()
	m, n := r & 0x7fffff, next()
	low := u32(1) << (n >> 8 % 24) - 1
	switch n & 3 {
	case 0: m &~= low
	case 1: m |= low
	case 2: m = m &~ low | (low + 1) >> 1 // half of the last place kept
	}
	return m & 0x7fffff | next() & 0x80000000
}

// Operands of one lane: fs, ft and ACC.
operands :: proc "contextless" () -> (x: [3]u32) {
	field :: proc "contextless" (e: i32) -> u32 {return u32(clamp(e, 0, 255)) << 23}
	r := next()
	near := i32(next() % 57) - 28
	switch r & 7 {
	case 0: return {next(), next(), next()}
	case 1 ..= 3: // all near one exponent, or the product near ACC
		e := i32(next() % 254) + 1
		other := r & 8 != 0 ? e + near : 127
		x = {field(e), field(other), field(e + (other - 127) + i32(next() % 57) - 28)}
	case 4, 5: // a product near the largest
		e := i32(next() % 254) + 1
		x = {field(e), field(381 - e + i32(next() % 3) - 1), field(255 - i32(next() % 32))}
	case 6: // or the smallest
		e := i32(next() % 254) + 1
		x = {field(e), field(127 - e + i32(next() % 5) - 1), field(i32(next() % 32))}
	case 7:
		x = {EDGES[next() % len(EDGES)], EDGES[next() % len(EDGES)], EDGES[next() % len(EDGES)]}
		return
	}
	for &v in x {v |= mantissa()}
	return
}

// The op of slot k at dest, or a lower one.
Op :: struct {
	name:  string,
	key:   u32,
	sp:    bool, // an upper special
	lower: bool, // the DIV family
}

ops :: proc() -> []Op {
	l := make([dynamic]Op)
	for k in u32(0) ..< 0x30 {append(&l, Op{fmt.aprintf("upper %02x", k), k, false, false})}
	for k in u32(0) ..< 0x2f {
		if k != 0x2b {append(&l, Op{fmt.aprintf("special %02x", k), k, true, false})}
	}
	for k in u32(0x38) ..= 0x3a {append(&l, Op{fmt.aprintf("lower %02x", k), k, true, true})}
	return l[:]
}

program :: proc(op: Op, dest: u32, way: Way) -> []u32 {
	w := make([dynamic]u32, context.temp_allocator)
	put :: proc(w: ^[dynamic]u32, upper: u32 = P.NOP_U, lower: u32 = P.NOP_L) {append(w, lower, upper)}
	MULw, MULAw :: 0x1b, 0x1b
	for k in u32(0) ..< SLOTS {
		fs, ft, fd := 1 + k, 7 + k, 13 + k
		if way == .Vf0_Ft {ft = 0}
		if way == .Vf0_Fs {fs = 0}
		if op.lower {
			// The slots' lanes take turns: fsf and ftf.
			put(&w, P.NOP_U, P.lower_sp(op.key, (dest + k) & 15, ft, fs))
			put(&w, P.NOP_U, P.lower_sp(P.WAITQ, 0, 0, 0))
			put(&w, P.upper(P.MULq, fd, 0, 0))
			continue
		}
		if way == .Known {put(&w, P.upper(MULw, fs, fs, 0))}
		put(&w, P.upper_sp(MULAw, 15, 0, 19 + k))
		switch {
		case !op.sp: put(&w, dest << 21 | ft << 16 | fs << 11 | fd << 6 | op.key)
		case op.key >= 0x10 && op.key < 0x18 || op.key == 0x1d: put(&w, P.upper_sp(op.key, dest, fd, fs)) // ITOF, FTOI, ABS
		case: put(&w, P.upper_sp(op.key, dest, ft, fs))
		}
		put(&w)
		put(&w)
		put(&w)
		put(&w, P.NOP_U, 0x1a << 25 | (1 + k) << 16 | 15 << 11) // FMAND vi1 + k, vi15
		put(&w, P.NOP_U, P.fs_op(P.FSAND, 7 + k, 0xfff))
	}
	put(&w, P.NOP_U | P.E_BIT)
	put(&w)
	out := make([]u32, len(w))
	copy(out, w[:])
	return out
}

// The FPU's ops by their fn field, fmt S.
FPU := [?]u32{0x00, 0x01, 0x02, 0x03, 0x04, 0x16, 0x18, 0x19, 0x1a, 0x1c, 0x1d, 0x1e, 0x1f, 0x24, 0x28, 0x29, 0x32, 0x34, 0x36}

// The words of an EE function: op at dest as macro instructions, or fn of the
// FPU.
ee_words :: proc(op: Op, dest: u32, way: Way, fpu: bool) -> []u32 {
	w := make([dynamic]u32, context.temp_allocator)
	for k in u32(0) ..< SLOTS {
		fs, ft, fd := 1 + k, 7 + k, 13 + k
		if fpu {
			if way == .Known {ft = fs}
			if k > 0 {append(&w, 0x46000018 | 25 << 16 | (19 + k) << 11)} // ADDA.S f19 + k, f25, which is 0
			append(&w, 0x46000000 | ft << 16 | fs << 11 | fd << 6 | op.key)
			append(&w, 0x4440f800 | (1 + k) << 16) // CFC1 r1 + k, fcr31
			switch op.key {
			case 0x18 ..= 0x1a, 0x1e, 0x1f: append(&w, 0x4600001c | 25 << 16 | 25 << 11 | fd << 6) // MADD.S fd, f25, f25: ACC
			}
			continue
		}
		if way == .Vf0_Ft {ft = 0}
		if way == .Vf0_Fs {fs = 0}
		append(&w, 0x4a000000 | P.upper_sp(0x1b, 15, 0, 19 + k)) // VMULAw
		switch {
		case op.lower: append(&w, 0x4a000000 | P.upper_sp(op.key, (dest + k) & 15, ft, fs), 0x4a0003bf) // and VWAITQ
		case !op.sp: append(&w, 0x4a000000 | dest << 21 | ft << 16 | fs << 11 | fd << 6 | op.key)
		case op.key >= 0x10 && op.key < 0x18 || op.key == 0x1d: append(&w, 0x4a000000 | P.upper_sp(op.key, dest, fd, fs))
		case: append(&w, 0x4a000000 | P.upper_sp(op.key, dest, ft, fs))
		}
		append(&w, 0x48400000 | (1 + k) << 16 | 17 << 11, 0x48400000 | (7 + k) << 16 | 16 << 11) // CFC2 MAC, status
		if op.lower {append(&w, 0x48400000 | (13 + k) << 16 | 22 << 11)} // Q
	}
	append(&w, 0x03e00008, 0)
	return w[:]
}

mix :: proc(h: ^u64, x: u32) {h^ = (h^ ~ u64(x)) * 0x100000001b3; h^ ~= h^ >> 29}

// The EE's ops of this part: the hash of all, the lanes run and the ops that
// fail.
ee :: proc(interp: bool, runs, from, step: int) -> (total, lanes: u64, fails: int) {
	mem.mem_init()
	base := vu.vu0
	base.vf[0].f = {0, 0, 0, 1}
	AT :: 0x100000
	list := make([dynamic]Op)
	for o in ops() {append(&list, o)}
	n_vu := len(list)
	for fn in FPU {append(&list, Op{fmt.aprintf("fpu %02x", fn), fn, false, false})}
	for op, n in list {
		if n % step != from {continue}
		fpu := n >= n_vu
		Case :: struct {
			dest: u32,
			way:  Way,
		}
		cases := make([dynamic]Case, context.temp_allocator)
		for way in Way {
			if fpu ? way != .Regs && way != .Known : way == .Known {continue}
			for d := u32(15); d < 16; d -= 1 {
				if !fpu || d == 15 {append(&cases, Case{d, way})}
			}
		}
		a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
		funcs := make([]native.Blob_Func, len(cases), context.temp_allocator)
		progs := make([][]u32, len(cases), context.temp_allocator)
		slow: map[string]int
		for c, i in cases {
			progs[i] = ee_words(op, c.dest, c.way, fpu)
			at := u32(AT + 0x1000 * i)
			data := (cast([^]u8)raw_data(progs[i]))[:4 * len(progs[i])]
			f := mips.func_make(at, at + u32(len(data)))
			mips.discover(r5900.RULES, {base = at, data = data}, f, {})
			funcs[i] = {at, r5900.native_func(&a, f, {}, 1, &slow)[0].off}
		}
		if len(slow) != 0 {
			fmt.eprintln("FAIL vu_exact: macro", op.name, "calls the interpreter for", slow)
			fails += 1
		}
		code, err := core.native_load(native.make_blob(&a, funcs, {}), ps2.native_imports())
		if err != "" {
			fmt.eprintln("FAIL vu_exact: native_load:", err)
			os.exit(1)
		}
		width := fpu ? 1 : 4
		hash, bad := u64(0xcbf29ce484222325), 0
		for c, i in cases {
			run := cast(proc())rawptr(code.base + uintptr(code.funcs[i].off))
			full := c.dest == 15 && c.way == .Regs
			CUBE :: len(EDGES) * len(EDGES) * len(EDGES)
			edges := (CUBE + width * SLOTS - 1) / (width * SLOTS)
			state = 1 << 60 | u64(n) << 32 | u64(i) << 8 | 1
			edge := full ? 0 : int(next() % CUBE)
			for r in 0 ..< (full ? edges + runs : edges / 16 + runs / 16) {
				ee0 := cpu.Cpu{next_event = max(u64)}
				vu0 := base
				for k in 0 ..< SLOTS {
					for l in 0 ..< width {
						x: [3]u32
						if r < (full ? edges : edges / 16) {
							e := edge % CUBE
							x = {EDGES[e % len(EDGES)], EDGES[e / len(EDGES) % len(EDGES)], EDGES[e / len(EDGES) / len(EDGES)]}
							edge += full ? 1 : 7919
						} else {
							x = operands()
						}
						if fpu {
							ee0.f[1 + k].u, ee0.f[7 + k].u, ee0.f[19 + k].u = x[0], x[1], x[2]
							if k == 0 {ee0.acc.u = x[2]}
						} else {
							vu0.vf[1 + k].u[l], vu0.vf[7 + k].u[l], vu0.vf[19 + k].u[l] = x[0], x[1], x[2]
						}
					}
				}
				vu0.q, vu0.i = transmute(f32)vu0.vf[7].u[0], transmute(f32)vu0.vf[7].u[1]
				lanes += u64(width * SLOTS)
				cpu.state, vu.vu0 = ee0, vu0
				run()
				for k in 0 ..< SLOTS {
					mix(&hash, cpu.state.f[13 + k].u)
					for l in 0 ..< 4 {mix(&hash, vu.vu0.vf[13 + k].u[l])}
				}
				for k in 1 ..< 19 {mix(&hash, cpu.reg(&cpu.state.r, k).w[0])}
				for l in 0 ..< 4 {mix(&hash, vu.vu0.acc.u[l])}
				mix(&hash, vu.vu0.clip)
				mix(&hash, cpu.state.acc.u)
				if !interp {continue}
				got, got_vu := cpu.state, vu.vu0
				cpu.state, vu.vu0 = ee0, vu0
				for w, k in progs[i][:len(progs[i]) - 2] {ps2.exec_insn(r5900.decode(u32(AT + 4 * k), w))}
				same := got.acc.u == cpu.state.acc.u && got.fcr31 == cpu.state.fcr31 && got_vu.acc.u == vu.vu0.acc.u && got_vu.clip == vu.vu0.clip && got_vu.status == vu.vu0.status && got_vu.mac == vu.vu0.mac && transmute(u32)got_vu.q == transmute(u32)vu.vu0.q
				at := -1
				for q in 0 ..< 32 {
					if got_vu.vf[q].u != vu.vu0.vf[q].u || got.f[q].u != cpu.state.f[q].u || q < 19 && cpu.reg(&got.r, q).q != cpu.reg(&cpu.state.r, q).q {same, at = false, at < 0 ? q : at}
				}
				if same {continue}
				bad += 1
				if bad > 3 {continue}
				k := max(at - 1, 0) % 6
				fmt.eprintfln("FAIL vu_exact ee %s dest %x %v: register %d; f %08x %08x %08x: %08x, want %08x; vf %08x %08x %08x: %08x, want %08x; r %08x, want %08x", op.name, c.dest, c.way, at,
					ee0.f[1 + k].u, ee0.f[7 + k].u, ee0.f[19 + k].u, got.f[13 + k].u, cpu.state.f[13 + k].u,
					vu0.vf[1 + k].u, vu0.vf[7 + k].u, vu0.vf[19 + k].u, got_vu.vf[13 + k].u, vu.vu0.vf[13 + k].u, cpu.reg(&got.r, max(at, 0)).w[0], cpu.reg(&cpu.state.r, max(at, 0)).w[0])
			}
		}
		if bad != 0 {fails += 1}
		fmt.printfln("ee %s %016x%s", op.name, hash, bad != 0 ? fmt.tprintf(" FAIL %d", bad) : "")
		total = (total ~ hash) * 0x100000001b3
		free_all(context.temp_allocator)
	}
	return
}

main :: proc() {
	env :: proc(name: string, or: string) -> string {
		v, ok := os.lookup_env(name, context.allocator)
		return v if ok else or
	}
	interp := env("VU_EXACT_INTERP", "1") != "0"
	runs, _ := strconv.parse_int(env("VU_EXACT_RUNS", "2000"))
	part := strings.split(env("VU_EXACT_PART", "0/1"), "/")
	from, _ := strconv.parse_int(part[0])
	step, _ := strconv.parse_int(part[1])

	vu.vu_init()
	v := &vu.vu1
	nr := &vu.native_run[1]
	base := v^
	base.vf[0].f = {0, 0, 0, 1}
	base.vi[15] = 0xffff
	total, lanes, fails := u64(0), u64(0), 0
	for op, n in ops() {
		if n % step != from {continue}
		Case :: struct {
			dest: u32,
			way:  Way,
		}
		cases := make([dynamic]Case, context.temp_allocator)
		for way in Way {
			for d := u32(15); d < 16; d -= 1 {append(&cases, Case{d, way})}
		}
		a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
		progs := make([][]u32, len(cases), context.temp_allocator)
		spans := make([]native.Blob_Span, len(cases), context.temp_allocator)
		slow: map[string]int
		for c, i in cases {
			progs[i] = program(op, c.dest, c.way)
			ranges := make([]native.Blob_Range, 1)
			ranges[0] = {0, progs[i]}
			spans[i] = {.Vu1, 0, u32(rvu.native_program(&a, progs[i], nil, nil, .VU1, P.status_kept(progs[i], .VU1), &slow)), ranges}
		}
		if len(slow) != 0 {
			fmt.eprintln("FAIL vu_exact:", op.name, "calls the interpreter for", slow)
			fails += 1
		}
		code, err := core.native_load(native.make_blob(&a, nil, {}, spans), ps2.native_imports())
		if err != "" {
			fmt.eprintln("FAIL vu_exact: native_load:", err)
			os.exit(1)
		}
		hash, bad := u64(0xcbf29ce484222325), 0
		for c, i in cases {
			run := cast(proc())rawptr(code.base + uintptr(code.spans[i].off))
			if interp {
				for &b in v.micro {b = 0}
				copy(([^]u32)(&v.micro[0])[:len(progs[i])], progs[i])
				vu.vu1_micro_touch()
			}
			full := c.dest == 15 && c.way == .Regs
			CUBE :: len(EDGES) * len(EDGES) * len(EDGES)
			edges := (CUBE + 4 * SLOTS - 1) / (4 * SLOTS)
			state = u64(n) << 32 | u64(i) << 8 | 1
			edge := full ? 0 : int(next() % CUBE)
			for r in 0 ..< (full ? edges + runs : edges / 16 + runs / 16) {
				start := base
				for k in 0 ..< SLOTS {
					for l in 0 ..< 4 {
						x: [3]u32
						if r < (full ? edges : edges / 16) {
							e := edge % CUBE
							x = {EDGES[e % len(EDGES)], EDGES[e / len(EDGES) % len(EDGES)], EDGES[e / len(EDGES) / len(EDGES)]}
							edge += full ? 1 : 7919
						} else {
							x = operands()
						}
						start.vf[1 + k].u[l], start.vf[7 + k].u[l], start.vf[19 + k].u[l] = x[0], x[1], x[2]
					}
				}
				start.q, start.i = transmute(f32)start.vf[7].u[0], transmute(f32)start.vf[7].u[1]
				lanes += 4 * SLOTS
				v^ = start
				nr.pc, nr.budget = 0, 1000
				run()
				if u32(nr.pc) & 0x80000000 != 0 {vu.vu_drain(v)}
				vu.vu_settle(v)
				for k in 0 ..< SLOTS {
					for l in 0 ..< 4 {mix(&hash, v.vf[13 + k].u[l])}
					mix(&hash, u32(v.vi[1 + k]) | u32(v.vi[7 + k]) << 16)
				}
				for l in 0 ..< 4 {mix(&hash, v.acc.u[l])}
				mix(&hash, v.clip)
				mix(&hash, transmute(u32)v.q)
				if !interp {continue}
				got := v^
				v^ = start
				vu.vu1_start(0)
				vu.vu_settle(v)
				same := got.vi == v.vi && got.acc.u == v.acc.u && got.clip == v.clip && got.mac == v.mac && transmute(u32)got.q == transmute(u32)v.q && got.cycle == v.cycle
				at := -1
				for q in 0 ..< 32 {
					if got.vf[q].u != v.vf[q].u {same, at = false, at < 0 ? q : at}
				}
				if same {continue}
				bad += 1
				if bad > 3 {continue}
				k := clamp(at - 13, 0, SLOTS - 1)
				fmt.eprintfln("FAIL vu_exact %s dest %x %v: fs %08x ft %08x acc %08x: vf%d %08x, want %08x; ACC %08x, %08x; clip %06x, %06x; Q %08x, %08x; flags %04x, %04x", op.name, c.dest, c.way,
					start.vf[1 + k].u, start.vf[7 + k].u, start.vf[19 + k].u, at, got.vf[max(at, 0)].u, v.vf[max(at, 0)].u, got.acc.u, v.acc.u, got.clip, v.clip,
					transmute(u32)got.q, transmute(u32)v.q, got.vi, v.vi)
			}
		}
		if bad != 0 {fails += 1}
		fmt.printfln("%s %016x%s", op.name, hash, bad != 0 ? fmt.tprintf(" FAIL %d", bad) : "")
		total = (total ~ hash) * 0x100000001b3
		free_all(context.temp_allocator)
	}
	ee_total, ee_lanes, ee_fails := ee(interp, runs, from, step)
	total, lanes, fails = total ~ ee_total, lanes + ee_lanes, fails + ee_fails
	fmt.printfln("vu_exact: %d lanes, hash %016x%s", lanes, total, interp ? "" : ", not compared")
	if fails != 0 {
		fmt.println("vu_exact:", fails, "ops FAIL")
		os.exit(1)
	}
	if interp {fmt.println("ok")}
}
