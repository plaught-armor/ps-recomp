// The VU's ADD, SUB, MUL, MADD and MSUB as recomp/vu emits them against
// ps2/vu's ps2_add and ps2_mul, the interpreter's, over many operands: a
// VU1 loop reads a, b and ACC from data memory and writes the five results
// back, and each lane is compared bit for bit with the scalar procs. Built
// for wasi_wasm32 it checks recomp/native/wasm_ps2.odin's sequences; on
// x86-64 the round_zero ones. The operands are any 32-bit words, drawn so
// that every rule is met often: any bits; fields a few apart with mantissas
// all zeros, all ones, one bit or random; products beside 2^-126 and
// 2^128; products one unit from an f32; and zeros, denormals, infinities
// and NaNs of both signs. The argument is how many million
// results to compare (100).
//
// prove.py proves the wasm32 sequences for every operand pair.
//
// The build and run commands are tests/vu_bench's.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "ps:core"
import "ps:ps2"
import "ps:ps2/cpu"
import "ps:ps2/vu"
import "ps:recomp/native"
import "ps:recomp/r5900"
import rvu "ps:recomp/vu"
import P "ps:tests/vu_programs"

QUADS :: 128 // of each operand: 3 in, 5 out, all of VU1's memory

@(private = "file")
seed := u64(0x9e3779b97f4a7c15)

@(private = "file")
rnd :: #force_inline proc() -> u32 {
	seed ~= seed << 13
	seed ~= seed >> 7
	seed ~= seed << 17
	return u32((seed * 0x2545f4914f6cdd1d) >> 32)
}

@(private = "file")
SPECIAL := [16]u32{0, 0x80000000, 1, 0x80000001, 0x007fffff, 0x807fffff, 0x00800000, 0x80800000, 0x7f7fffff, 0xff7fffff, 0x7f800000, 0xff800000,
	0x7f800001, 0xffffffff, 0x3f800000, 0xbf7fffff}

@(private = "file")
mantissa :: proc(k: u32) -> u32 {
	r := rnd()
	switch k & 7 {
	case 0: return 0
	case 1: return 0x7fffff
	case 2: return 1 << (r % 23)
	case 3: return 0x7fffff ~ (1 << (r % 23))
	case 4: return 0x7fffff << (r % 23) & 0x7fffff
	}
	return r & 0x7fffff
}

// A float of field e (held in 0 ..= 254) and a mantissa mantissa gives.
@(private = "file")
make_float :: proc(e: i32) -> u32 {
	r := rnd()
	return r & 0x80000000 | u32(clamp(e, 0, 254)) << 23 | mantissa(r)
}

@(private = "file")
operands :: proc() -> (a, b, acc: u32) {
	r := rnd()
	switch r & 7 {
	case 0:
		return rnd(), rnd(), rnd()
	case 1:
		if r & 8 != 0 {a = SPECIAL[r >> 8 & 15]} else {a = rnd()}
		if r & 16 != 0 {b = SPECIAL[r >> 12 & 15]} else {b = rnd()}
		return a, b, SPECIAL[r >> 16 & 15]
	case 2, 3, 4: // fields a few apart; ACC near the product's
		e := i32(rnd() % 255)
		a, b = make_float(e), make_float(e + i32(rnd() % 53) - 26)
		acc = make_float(i32(a >> 23 & 0xff) + i32(b >> 23 & 0xff) - 127 + i32(rnd() % 53) - 26)
		return
	case 5: // a product beside 2^-126
		e := i32(rnd() % 127)
		return make_float(e), make_float(126 - e + i32(rnd() % 5) - 1), make_float(i32(rnd() % 30))
	case 6: // a product beside 2^128
		e := 126 + i32(rnd() % 129)
		return make_float(e), make_float(380 - e + i32(rnd() % 5) - 2), make_float(200 + i32(rnd() % 55))
	}
	// A product a unit or two of its last place from an f32: x * (1 + n
	// 2^-23) and the like.
	a = make_float(1 + i32(rnd() % 253))
	b = rnd() & 0x80000000 | (0x3f800000 + rnd() % 5 - 2)
	acc = a ~ (rnd() & 0x80000007)
	return
}

main :: proc() {
	millions := 100
	if len(os.args) > 1 {millions = strconv.parse_int(os.args[1]) or_else millions}
	arch := native.Arch(core.NATIVE_ARCH)
	vu.vu_init()
	L, N :: P.NOP_L, P.NOP_U
	SUB, ADDAw, MSUB, MULA :: 0x2c, 0x03, 0x2d, 0x2a
	lq := proc(r, q: u32) -> u32 {return P.lower_op(P.LQ, 15, r, 1, q)}
	sq := proc(r, q: u32) -> u32 {return P.lower_op(P.SQ, 15, 1, r, q)}
	// ACC is written by ADDA of a value and vf0.x, 0: its clamp.
	words := []u32 {
		lq(1, 0), N, lq(2, QUADS), N, lq(3, 2 * QUADS), N,
		L, P.upper(P.ADD, 4, 1, 2),
		L, P.upper(SUB, 5, 1, 2),
		L, P.upper(P.MUL, 6, 1, 2),
		L, P.upper_sp(0x00, 15, 0, 3),
		sq(4, 3 * QUADS), P.upper(P.MADD, 7, 1, 2),
		sq(5, 4 * QUADS), P.upper(MSUB, 8, 1, 2),
		sq(6, 5 * QUADS), N,
		sq(7, 6 * QUADS), N, sq(8, 7 * QUADS), N,
		P.lower_op(P.IADDIU, 0, 1, 1, 1), N,
		L, N,
		P.lower_op(P.IBNE, 0, 1, 3, 0x7f1), N,
		L, N,
		L, N | P.E_BIT, L, N,
	}
	a := r5900.native_asm(arch)
	slow: map[string]int
	off := rvu.native_program(&a, words, nil, {0}, .VU1, P.status_kept(words, .VU1), &slow, timed = false)
	assert(len(slow) == 0, "the loop calls the interpreter")
	ranges := make([]native.Blob_Range, 1)
	ranges[0] = {0, words}
	code, err := core.native_load(native.make_blob(&a, nil, {}, {{.Vu1, 0, u32(off), ranges}}), ps2.native_imports())
	if err != "" {
		fmt.eprintln("FAIL vu_round: native_load:", err)
		os.exit(1)
	}
	run := cast(proc())rawptr(code.base + uintptr(code.spans[0].off))
	v := &vu.vu1
	nr := &vu.native_run[1]
	mem := ([^][QUADS * 4]u32)(raw_data(v.mem))[:8]
	fails: [5]int
	results, inf_products, tiny := 0, 0, 0
	NAMES := [5]string{"ADD", "SUB", "MUL", "MADD", "MSUB"}
	for results < millions * 1_000_000 {
		for i in 0 ..< QUADS * 4 {mem[0][i], mem[1][i], mem[2][i] = operands()}
		v.vi = {}
		v.vi[3] = QUADS
		v.pend = 0
		nr.pc, nr.budget = 0, 1 << 20
		run()
		assert(u32(nr.pc) & 0x80000000 != 0, "the loop did not end")
		for i in 0 ..< QUADS * 4 {
			x, y := cpu.fclamp(transmute(f32)mem[0][i]), cpu.fclamp(transmute(f32)mem[1][i])
			acc := cpu.fclamp(vu.ps2_add(cpu.fclamp(transmute(f32)mem[2][i]), 0))
			neg := transmute(f32)(transmute(u32)y ~ 0x80000000)
			p := vu.ps2_mul(x, y)
			np := transmute(f32)(transmute(u32)p ~ 0x80000000)
			inf_products += int(transmute(u32)p & 0x7fffffff == 0x7f800000)
			tiny += int(transmute(u32)p & 0x7fffffff == 0)
			want := [5]f32{vu.ps2_add(x, y), vu.ps2_add(x, neg), p, vu.ps2_add(p, acc), vu.ps2_add(np, acc)}
			for w, k in want {
				if transmute(u32)cpu.fclamp(w) == mem[3 + k][i] {continue}
				fails[k] += 1
				if fails[k] <= 5 {
					fmt.eprintfln("FAIL vu_round %s a %08x b %08x acc %08x: %08x, want %08x", NAMES[k], mem[0][i], mem[1][i], mem[2][i], mem[3 + k][i], transmute(u32)cpu.fclamp(w))
				}
			}
		}
		results += QUADS * 4 * 5
	}
	total := 0
	for n in fails {total += n}
	fmt.printfln("vu_round %v: %d results of ADD, SUB, MUL, MADD and MSUB, %d differ; %d infinite products, %d zero", arch, results, total, inf_products, tiny)
	if total > 0 {os.exit(1)}
}
