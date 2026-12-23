// EE loops through the native backend. First random leaf functions, each a
// loop (or two nested) of integer, FPU, MMI, load, store and unaligned
// instructions with branches inside, against a small interpreter of their
// branches over ps2.exec_insn: the same registers, memory and cycle count.
// tests/ee_native runs one instruction a function, so it never sees the
// registers a wasm32 function keeps in locals (recomp/r5900/native.odin
// wasm_locals). Then five loops of the kind games run (CRC, bubble sort,
// 64-bit hash, a 4x4 matrix on the FPU, a quadword copy) are checked and
// timed: nanoseconds an iteration, the fastest of many rounds, this host's.
//
//   odin run tests/ee_loops -collection:ps=. -o:speed [-- <functions>]
//   odin build tests/ee_loops -collection:ps=. -o:speed -target:wasi_wasm32 \
//       -target-features:atomics,bulk-memory -extra-linker-flags:"--export-table \
//       --growable-table --shared-memory --import-memory --export-memory \
//       --max-memory=4294967296" -out:ee_loops.wasm
//   node tests/vu_bench/run.mjs ee_loops.wasm [<functions>]
//   jsc -m tests/vu_bench/run.mjs -- ee_loops.wasm [<functions>]
package main

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:time"
import "ps:core"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import pmem "ps:ps2/mem"
import "ps:recomp/mips"
import "ps:recomp/native"
import "ps:recomp/r5900"
import "ps:tests/rng"

BASE :: u32(0x00100000) // the code
DATA :: u32(0x00180000) // what it loads and stores
SIZE :: u32(0x4000)
BATCH :: 100 // functions a blob
LOOP_MS :: 500

JR_RA :: u32(0x03e00008)
r :: proc(fn, rd, rs, rt: u32, sa: u32 = 0) -> u32 {return rs << 21 | rt << 16 | rd << 11 | sa << 6 | fn}
imm :: proc(op, rt, rs: u32, v: i32) -> u32 {return op << 26 | rs << 21 | rt << 16 | u32(v) & 0xffff}
fpu :: proc(fn, fd, fs, ft: u32) -> u32 {return 0x46000000 | ft << 16 | fs << 11 | fd << 6 | fn}

// The random functions' registers: r1 to r15 hold values, r16 and r19 the
// loops' counts, r17 the data in RAM, r18 the same through kseg0, which the
// runtime's bus reads.
pick :: proc() -> u32 {return u32(rand.int_max(16))}

any_op :: proc(mmi: bool) -> u32 {
	SPECIAL := [?]u32{0x04, 0x06, 0x07, 0x0a, 0x0b, 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2a, 0x2b, 0x14, 0x16, 0x17, 0x2d, 0x2f, 0x2d, 0x21}
	SHIFTS := [?]u32{0x00, 0x02, 0x03, 0x38, 0x3a, 0x3b, 0x3c, 0x3e, 0x3f}
	IMMS := [?]u32{0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x19}
	MEMS := [?]u32{0x20, 0x21, 0x23, 0x24, 0x25, 0x27, 0x37, 0x28, 0x29, 0x2b, 0x3f, 0x31, 0x39}
	ALIGN := [?]i32{1, 2, 4, 1, 2, 4, 8, 1, 2, 4, 8, 4, 4}
	UNAL := [?]u32{0x22, 0x26, 0x1a, 0x1b, 0x2a, 0x2e, 0x2c, 0x2d}
	FPU := [?]u32{0x00, 0x01, 0x02, 0x05, 0x06, 0x07, 0x18, 0x19, 0x1a, 0x1c, 0x1d, 0x1e, 0x1f, 0x24, 0x28, 0x29}
	switch n := rand.int_max(100); {
	case n < 35: return r(rand.choice(SPECIAL[:]), pick(), pick(), pick())
	case n < 47: return r(rand.choice(SHIFTS[:]), pick(), 0, pick(), u32(rand.int_max(32)))
	case n < 62: 
		op := rand.choice(IMMS[:])
		return imm(op, pick(), 0 if op == 0x0f else pick(), i32(rand.uint32() & 0xffff))
	case n < 77:
		k := rand.int_max(len(MEMS))
		return imm(MEMS[k], pick(), 18 if rand.int_max(6) == 0 else 17, i32(rand.int_max(24)) * 8 + ALIGN[k] * i32(rand.int_max(int(8 / ALIGN[k]))))
	case n < 81: return imm(rand.choice(UNAL[:]), pick(), 18 if rand.int_max(6) == 0 else 17, i32(rand.int_max(200)))
	case n < 84: return r(rand.choice([]u32{0x18, 0x19}), pick(), pick(), pick()) // MULT, MULTU
	case n < 87: return r(rand.choice([]u32{0x10, 0x12}), pick(), 0, 0) // MFHI, MFLO
	case n < 88: return r(rand.choice([]u32{0x11, 0x13}), 0, pick(), 0) // MTHI, MTLO
	case n < 90: return 0x1c << 26 | r(rand.choice([]u32{0x00, 0x01, 0x20, 0x21, 0x18, 0x19}), pick(), pick(), pick()) // MADD to MULTU1
	case n < 91: return 0x1c << 26 | r(rand.choice([]u32{0x10, 0x12}), pick(), 0, 0)
	case n < 93: return (0x44000000 if rand.int_max(2) == 0 else 0x44800000) | pick() << 16 | pick() << 11 // MFC1, MTC1
	case n < 98 || !mmi: return fpu(rand.choice(FPU[:]), pick(), pick(), pick())
	case n < 99: return imm(0x1e if rand.int_max(2) == 0 else 0x1f, pick(), 17, i32(rand.int_max(12)) * 16) // LQ, SQ
	case: return 0x1c << 26 | r(0x08, pick(), pick(), pick(), rand.choice([]u32{0, 1, 0x12, 0x16})) // PADDW, PSUBW, PEXTLW, PEXTLH
	}
}

// A branch over the next n words past its delay slot.
any_branch :: proc(n: i32) -> u32 {
	switch rand.int_max(8) {
	case 0: return imm(0x04, pick(), pick(), n) // BEQ
	case 1: return imm(0x05, pick(), pick(), n) // BNE
	case 2: return imm(0x14, pick(), pick(), n) // BEQL
	case 3: return imm(0x15, pick(), pick(), n) // BNEL
	case 4: return imm(0x06, 0, pick(), n) // BLEZ
	case 5: return imm(0x07, 0, pick(), n) // BGTZ
	case 6: return imm(0x01, 0, pick(), n) // BLTZ
	}
	return imm(0x01, 1, pick(), n) // BGEZ
}

any_func :: proc() -> (w: [dynamic]u32) {
	mmi := rand.int_max(4) == 0
	body :: proc(w: ^[dynamic]u32, n: int, mmi: bool) {
		for left := n; left > 0; {
			if k := i32(1 + rand.int_max(4)); int(k) + 2 < left && rand.int_max(5) == 0 {
				append(w, any_branch(k + 1))
				for _ in 0 ..= k {append(w, any_op(mmi))}
				left -= int(k) + 2
			} else {
				append(w, any_op(mmi))
				left -= 1
			}
		}
	}
	loop :: proc(w: ^[dynamic]u32, count: u32, mmi: bool, inner: bool) {
		append(w, imm(0x09, count, 0, 1 + i32(rand.int_max(4))))
		top := len(w)
		body(w, 2 + rand.int_max(14), mmi)
		if inner {
			loop(w, 19, mmi, false)
			body(w, rand.int_max(5), mmi)
		}
		append(w, imm(0x09, count, count, -1))
		append(w, imm(0x05 if rand.int_max(3) > 0 else 0x15, 0, count, i32(top - len(w) - 1)))
		append(w, any_op(mmi))
	}
	body(&w, rand.int_max(4), mmi)
	loop(&w, 16, mmi, rand.int_max(3) == 0)
	body(&w, rand.int_max(4), mmi)
	append(&w, JR_RA, any_op(mmi))
	return
}

// Run the words at at to the `jr $ra`, as the FLAT interpreter does.
interp :: proc(at: u32, words: []u32) {
	c := &cpu.state
	for pc := at; true; {
		i := r5900.decode(pc, words[(pc - at) / 4])
		c.cycles += cpu.CYCLES_PER_INSN
		s, t := i64(cpu.reg(&c.r, i.rs).d[0]), i64(cpu.reg(&c.r, i.rt).d[0])
		taken, likely := false, false
		#partial switch i.op {
		case .BEQ: taken = s == t
		case .BNE: taken = s != t
		case .BEQL: taken, likely = s == t, true
		case .BNEL: taken, likely = s != t, true
		case .BLEZ: taken = s <= 0
		case .BGTZ: taken = s > 0
		case .BLTZ: taken = s < 0
		case .BGEZ: taken = s >= 0
		case .JR:
			c.cycles += cpu.CYCLES_PER_INSN
			ps2.exec_insn(r5900.decode(pc + 4, words[(pc - at) / 4 + 1]))
			return
		case:
			ps2.exec_insn(i)
			pc += 4
			continue
		}
		if taken || !likely {
			c.cycles += cpu.CYCLES_PER_INSN
			ps2.exec_insn(r5900.decode(pc + 4, words[(pc - at) / 4 + 1]))
		}
		pc = pc + 4 + u32(i32(i16(i.imm))) * 4 if taken else pc + 8
	}
}

Code :: struct {
	at:    u32,
	words: []u32,
	run:   rawptr,
}

// The machine code of each function, in one blob; its size.
compile :: proc(cs: []Code) -> int {
	a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
	slow: map[string]int
	defer delete(slow)
	funcs := make([]native.Blob_Func, len(cs))
	for c, k in cs {
		data := ([^]u8)(raw_data(c.words))[:4 * len(c.words)]
		f := mips.func_make(c.at, c.at + u32(len(data)))
		mips.discover(r5900.RULES, {base = c.at, data = data}, f, {})
		fs := r5900.native_func(&a, f, {}, cpu.CYCLES_PER_INSN, &slow)
		if fs == nil {
			fmt.eprintfln("FAIL ee_loops: %08x is not lowered", c.at)
			os.exit(1)
		}
		funcs[k] = fs[0]
		free_all(context.temp_allocator)
	}
	blob := native.make_blob(&a, funcs, {})
	code, err := core.native_load(blob, ps2.native_imports())
	if err != "" {
		fmt.eprintln("FAIL ee_loops: native_load:", err)
		os.exit(1)
	}
	for &c, k in cs {c.run = rawptr(code.base + uintptr(code.funcs[k].off))}
	return len(blob)
}

run :: #force_inline proc(c: Code) {
	when ODIN_ARCH == .wasm32 {
		(cast(proc(pc: u32))c.run)(c.at)
	} else {
		(cast(proc())c.run)()
	}
}

ram: []u8

random_state :: proc() {
	VALS := [?]u64{0, 1, max(u64), 0x7fffffff, 0xffffffff80000000, 0x80000000, 0x7fffffffffffffff, 1 << 63, 0xffffffff, 1 << 32}
	c := &cpu.state
	for n in 1 ..< 32 {
		for &d in cpu.reg(&c.r, n).d {
			switch rand.int_max(4) {
			case 0: d = rand.choice(VALS[:])
			case 1: d = u64(i64(i32(rand.uint32())))
			case 2: d = u64(rand.int_max(64))
			case 3: d = rand.uint64()
			}
		}
	}
	for &f in c.f {f = transmute(cpu.Fpr)(rand.uint32() if rand.int_max(4) == 0 else transmute(u32)rand.float32_range(-100, 100))}
	c.acc = transmute(cpu.Fpr)rand.float32_range(-100, 100)
	c.hi.d, c.lo.d = {rand.uint64(), rand.uint64()}, {rand.uint64(), rand.uint64()}
	cpu.reg(&c.r, 17).d[0] = u64(DATA)
	cpu.reg(&c.r, 18).d[0] = 0xffffffff00000000 | 0x80000000 | u64(DATA)
	cpu.reg(&c.r, 31).d[0] = 0x00200000
	c.fcr31 = 0x01000001
	c.cycles, c.next_event = 0, max(u64)
}

ram_was, ram_want: [SIZE]u8

// c's native code against the interpreter from the state and memory now;
// it leaves the native code's.
check :: proc(c: Code, name: string) -> bool {
	was := cpu.state
	copy(ram_was[:], ram)
	interp(c.at, c.words)
	want := cpu.state
	copy(ram_want[:], ram)
	cpu.state = was
	copy(ram, ram_was[:])
	run(c)
	got := &cpu.state
	same := true
	for n in 0 ..< 32 {
		x, y := cpu.reg(&got.r, n).d, cpu.reg(&want.r, n).d
		if x != y {
			if same {fmt.eprintfln("FAIL ee_loops: %s: r%d %x, want %x", name, n, x, y)}
			same = false
		}
	}
	ok := got.hi == want.hi && got.lo == want.lo && transmute([32]u32)got.f == transmute([32]u32)want.f
	ok &&= transmute(u32)got.acc == transmute(u32)want.acc && got.fcr31 == want.fcr31
	if !ok {fmt.eprintfln("FAIL ee_loops: %s: HI, LO or the FPU's registers", name)}
	if got.cycles != want.cycles {
		fmt.eprintfln("FAIL ee_loops: %s: %d cycles, want %d", name, got.cycles, want.cycles)
		ok = false
	}
	if mem.compare(ram, ram_want[:]) != 0 {
		fmt.eprintfln("FAIL ee_loops: %s: memory", name)
		ok = false
	}
	if !same || !ok {
		for w, n in c.words {fmt.eprintfln("  %08x: %08x %v", c.at + 4 * u32(n), w, r5900.decode(0, w).op)}
	}
	return same && ok
}

main :: proc() {
	functions := 2000
	if len(os.args) > 1 {functions = strconv.parse_int(os.args[1]) or_else functions}
	context.random_generator = rng.generator()
	rand.reset(0xee)
	pmem.mem_init()
	cpu.text_range(BASE, BASE + 0x40000)
	ram = pmem.ram_base[DATA:][:SIZE]
	fails := 0
	for at := 0; at < functions; at += BATCH {
		cs: [BATCH]Code
		for &c, k in cs {c = {at = BASE + 0x1000 * u32(k % 32), words = any_func()[:]}}
		compile(cs[:])
		for c in cs {
			for _ in 0 ..< 4 {
				random_state()
				for &b in ram[:0x200] {b = u8(rand.uint32())}
				if !check(c, "random") {
					fails += 1
					break
				}
			}
			delete(c.words)
		}
		if fails > 3 {break}
	}
	fmt.printfln("ee_loops %v: %d random functions, %d failing", native.Arch(core.NATIVE_ARCH), functions, fails)

	LBU, LW, SW, LD, LQ, SQ, LWC1, SWC1 :: 0x24, 0x23, 0x2b, 0x37, 0x1e, 0x1f, 0x31, 0x39
	ADDIU, ANDI, BNE, BEQ :: 0x09, 0x0c, 0x05, 0x04
	crc := [?]u32 {
		imm(LBU, 8, 4, 0), imm(ADDIU, 4, 4, 1), r(0x26, 9, 2, 8), imm(ANDI, 9, 9, 0xff), r(0, 9, 0, 9, 2), r(0x21, 9, 9, 6),
		imm(LW, 9, 9, 0), r(2, 2, 0, 2, 8), imm(ADDIU, 5, 5, -1), imm(BNE, 0, 5, -10), r(0x26, 2, 2, 9), JR_RA, 0,
	}
	sort := [?]u32 { // a0 the words, a1 the count
		r(0x2d, 8, 4, 0), imm(ADDIU, 9, 5, -1),
		imm(LW, 10, 8, 0), imm(LW, 11, 8, 4), r(0x2a, 12, 11, 10), imm(BEQ, 0, 12, 3), 0, imm(SW, 11, 8, 0), imm(SW, 10, 8, 4),
		imm(ADDIU, 9, 9, -1), imm(BNE, 0, 9, -9), imm(ADDIU, 8, 8, 4),
		imm(ADDIU, 5, 5, -1), imm(0x0a, 12, 5, 2), imm(BEQ, 0, 12, -15), 0, JR_RA, 0,
	}
	hash := [?]u32 { // xorshift and add over doublewords
		imm(LD, 8, 4, 0), imm(ADDIU, 4, 4, 8), r(0x26, 2, 2, 8), r(0x38, 9, 0, 2, 13), r(0x26, 2, 2, 9), r(0x3a, 9, 0, 2, 7),
		r(0x26, 2, 2, 9), r(0x2d, 2, 2, 5), imm(ADDIU, 5, 5, -1), imm(BNE, 0, 5, -10), 0, JR_RA, 0,
	}
	matrix_ := [18 + 22]u32{}
	n := 0
	for w in ([?]u32{imm(LWC1, 1, 4, 0), imm(LWC1, 2, 4, 4), imm(LWC1, 3, 4, 8), imm(LWC1, 4, 4, 12)}) {matrix_[n] = w; n += 1}
	for k in u32(0) ..< 4 { // f5 to f8 = the rows f10 to f25 by f1 to f4
		m := 10 + 4 * k
		for w in ([?]u32{fpu(0x1a, 0, m, 1), fpu(0x1e, 0, m + 1, 2), fpu(0x1e, 0, m + 2, 3), fpu(0x1c, 5 + k, m + 3, 4), imm(SWC1, 5 + k, 6, i32(4 * k))}) {matrix_[n] = w; n += 1}
	}
	for w in ([?]u32{imm(ADDIU, 4, 4, 16), imm(ADDIU, 6, 6, 16), imm(ADDIU, 5, 5, -1), imm(BNE, 0, 5, -28), 0, JR_RA, 0}) {matrix_[n] = w; n += 1}
	quads := [?]u32{imm(LQ, 8, 4, 0), imm(ADDIU, 4, 4, 16), imm(SQ, 8, 6, 0), imm(ADDIU, 5, 5, -1), imm(BNE, 0, 5, -5), imm(ADDIU, 6, 6, 16), JR_RA, 0}

	Bench :: struct {
		name:  string,
		words: []u32,
		count: u32, // a1
		iters: int,
	}
	for b in ([?]Bench{{"crc", crc[:], 1000, 1000}, {"sort", sort[:], 60, 1770}, {"hash", hash[:], 500, 500}, {"matrix", matrix_[:n], 200, 200}, {"quads", quads[:], 500, 500}}) {
		c := [1]Code{{at = BASE, words = b.words}}
		size := compile(c[:])
		random_state()
		for w := u32(0); w < SIZE; w += 4 {
			(^u32)(&ram[w])^ = transmute(u32)rand.float32_range(-2, 2) if b.name == "matrix" else rand.uint32()
		}
		s := &cpu.state
		for &f in s.f {f = transmute(cpu.Fpr)rand.float32_range(-2, 2)}
		cpu.reg(&s.r, 2).d[0] = 0xffffffffffffffff
		cpu.reg(&s.r, 4).d[0], cpu.reg(&s.r, 5).d[0], cpu.reg(&s.r, 6).d[0] = u64(DATA), u64(b.count), u64(DATA + 0x2000)
		init := s^
		data: [SIZE]u8
		copy(data[:], ram)
		if !check(c[0], b.name) {fails += 1}
		best, first := f64(1e30), f64(0)
		for t0, k := time.tick_now(), 0; time.duration_milliseconds(time.tick_since(t0)) < LOOP_MS; k += 1 {
			REPS :: 40
			ns: time.Duration
			t := time.tick_now()
			for _ in 0 ..< REPS {
				s^ = init
				if b.name == "sort" {copy(ram[:0x100], data[:0x100])}
				run(c[0])
			}
			ns = time.tick_since(t)
			each := f64(ns) / f64(REPS * b.iters)
			best = min(best, each)
			if k == 0 {first = each}
		}
		fmt.printfln("%-10s %7.2f ns/iteration (first 40 runs %7.2f), module %d bytes", b.name, best, first, size)
	}
	if fails > 0 {os.exit(1)}
}
