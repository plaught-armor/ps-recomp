// EE FPU model test (ps2/cpu alu.odin), run on every target in CI.
//
// Each row is a result printed by a real PS2, from ps2autotests
// (tests/cpu/ee_fpu/*.expected, https://github.com/unknownbrackets/ps2autotests),
// as collected in PS2Recomp's ps2xTest/src/ps2_float_hw_vectors.inc (GPLv3).
// Rows marked 1 are the hardware's own rounding, which is emulated only
// under fpu_exact (RSQRT.S never): else they may differ in the last
// mantissa bit. Rows marked 2 read an operand with
// exponent 0 and a nonzero mantissa as zero, which the model does too, so
// they are checked exactly. Then fkey orders exponent-255 values above every
// host float and treats every exponent-0 value as zero. With
// -define:FALLBACK_COUNT=true, cpu.fpu_slow counts once per row that needs
// it. The forms fpu_add, fpu_sub, fpu_mul and fpu_sqrt have inline are
// checked against fpu_slow, the model, on a grid and random operands.
package main

import "core:fmt"
import "core:math/rand"
import "core:os"
import cpu "ps:ps2/cpu"

Op :: enum u8 {Add, Sub, Mul, Div, Sqrt, Rsqrt, Max, Min}

Vector :: struct {
	op:          Op,
	fs, ft, res: u32,
	known:       u8,
}

@(rodata)
VECTORS := [?]Vector{
	{.Max, 0x80000000, 0x00000000, 0x00000000, 0},
	{.Max, 0x00000000, 0x80000000, 0x00000000, 0},
	{.Max, 0xbf800000, 0xc0000000, 0xbf800000, 0},
	{.Max, 0x7fffffff, 0xffffffff, 0x7fffffff, 0},
	{.Min, 0x00000000, 0x80000000, 0x80000000, 0},
	{.Min, 0xbf800000, 0xc0000000, 0xc0000000, 0},
	{.Min, 0x3f800000, 0x7f800000, 0x3f800000, 0},
	{.Add, 0x00000000, 0x00000000, 0x00000000, 0},
	{.Add, 0x00000000, 0x80000000, 0x00000000, 0},
	{.Add, 0x80000000, 0x00000000, 0x00000000, 0},
	{.Add, 0x80000000, 0x80000000, 0x80000000, 0},
	{.Add, 0x00000000, 0x3f800000, 0x3f800000, 0},
	{.Add, 0x3f800000, 0x3f800000, 0x40000000, 0},
	{.Add, 0x3f800000, 0x00000000, 0x3f800000, 0},
	{.Add, 0x40000000, 0x40000000, 0x40800000, 0},
	{.Add, 0x40400000, 0x3f800000, 0x40800000, 0},
	{.Add, 0x40400000, 0x40400000, 0x40c00000, 0},
	{.Add, 0x7fffffff, 0x7fffffff, 0x7fffffff, 0},
	{.Add, 0x7fffffff, 0xffffffff, 0x00000000, 0},
	{.Add, 0xffffffff, 0x7fffffff, 0x00000000, 0},
	{.Add, 0xffffffff, 0xffffffff, 0xffffffff, 0},
	{.Add, 0x7fffffff, 0x00000000, 0x7fffffff, 0},
	{.Add, 0x00000000, 0x7fffffff, 0x7fffffff, 0},
	{.Add, 0x00000000, 0x7f800000, 0x7f800000, 0},
	{.Add, 0x7f800000, 0x7f800000, 0x7fffffff, 0},
	{.Add, 0xff800000, 0x7f800000, 0x00000000, 0},
	{.Add, 0x3f800000, 0xbf800000, 0x00000000, 0},
	{.Add, 0x3fffffff, 0x3f800000, 0x403fffff, 1},
	{.Add, 0x7f800001, 0x3f800000, 0x7f800001, 0},
	{.Add, 0x00000001, 0x3f800000, 0x3f800000, 0},
	{.Add, 0x3f800000, 0x3fffffff, 0x403fffff, 1},
	{.Add, 0x3f800000, 0x7f800001, 0x7f800001, 0},
	{.Add, 0x3f800000, 0x00000001, 0x3f800000, 0},
	{.Add, 0x7fffffff, 0x3f800000, 0x7fffffff, 0},
	{.Add, 0xffffffff, 0x3f800000, 0xffffffff, 0},
	{.Add, 0x3f800000, 0x7fffffff, 0x7fffffff, 0},
	{.Add, 0x3f800000, 0xffffffff, 0xffffffff, 0},
	{.Add, 0x00001337, 0xdeadbeef, 0xdeadbeef, 0},
	{.Sub, 0x00000000, 0x00000000, 0x00000000, 0},
	{.Sub, 0x00000000, 0x80000000, 0x00000000, 0},
	{.Sub, 0x80000000, 0x00000000, 0x80000000, 0},
	{.Sub, 0x80000000, 0x80000000, 0x00000000, 0},
	{.Sub, 0x00000000, 0x3f800000, 0xbf800000, 0},
	{.Sub, 0x3f800000, 0x3f800000, 0x00000000, 0},
	{.Sub, 0x3f800000, 0x00000000, 0x3f800000, 0},
	{.Sub, 0x40000000, 0x40000000, 0x00000000, 0},
	{.Sub, 0x40400000, 0x3f800000, 0x40000000, 0},
	{.Sub, 0x40400000, 0x40400000, 0x00000000, 0},
	{.Sub, 0x7fffffff, 0x7fffffff, 0x00000000, 0},
	{.Sub, 0x7fffffff, 0xffffffff, 0x7fffffff, 0},
	{.Sub, 0xffffffff, 0x7fffffff, 0xffffffff, 0},
	{.Sub, 0xffffffff, 0xffffffff, 0x00000000, 0},
	{.Sub, 0x7fffffff, 0x00000000, 0x7fffffff, 0},
	{.Sub, 0x00000000, 0x7fffffff, 0xffffffff, 0},
	{.Sub, 0x00000000, 0x7f800000, 0xff800000, 0},
	{.Sub, 0x7f800000, 0x7f800000, 0x00000000, 0},
	{.Sub, 0xff800000, 0x7f800000, 0xffffffff, 0},
	{.Sub, 0x3f800000, 0xbf800000, 0x40000000, 0},
	{.Sub, 0x3fffffff, 0x3f800000, 0x3f7ffffe, 0},
	{.Sub, 0x7f800001, 0x3f800000, 0x7f800001, 0},
	{.Sub, 0x00000001, 0x3f800000, 0xbf800000, 0},
	{.Sub, 0x3f800000, 0x3fffffff, 0xbf7ffffe, 0},
	{.Sub, 0x3f800000, 0x7f800001, 0xff800001, 0},
	{.Sub, 0x3f800000, 0x00000001, 0x3f800000, 0},
	{.Sub, 0x7fffffff, 0x3f800000, 0x7fffffff, 0},
	{.Sub, 0xffffffff, 0x3f800000, 0xffffffff, 0},
	{.Sub, 0x3f800000, 0x7fffffff, 0xffffffff, 0},
	{.Sub, 0x3f800000, 0xffffffff, 0x7fffffff, 0},
	{.Sub, 0x00001337, 0xdeadbeef, 0x5eadbeef, 0},
	{.Mul, 0x00000000, 0x00000000, 0x00000000, 0},
	{.Mul, 0x00000000, 0x80000000, 0x80000000, 0},
	{.Mul, 0x80000000, 0x00000000, 0x80000000, 0},
	{.Mul, 0x80000000, 0x80000000, 0x00000000, 0},
	{.Mul, 0x00000000, 0x3f800000, 0x00000000, 0},
	{.Mul, 0x3f800000, 0x3f800000, 0x3f800000, 0},
	{.Mul, 0x3f800000, 0x00000000, 0x00000000, 0},
	{.Mul, 0x40000000, 0x40000000, 0x40800000, 0},
	{.Mul, 0x40400000, 0x3f800000, 0x40400000, 0},
	{.Mul, 0x40400000, 0x40400000, 0x41100000, 0},
	{.Mul, 0x7fffffff, 0x7fffffff, 0x7fffffff, 0},
	{.Mul, 0x7fffffff, 0xffffffff, 0xffffffff, 0},
	{.Mul, 0xffffffff, 0x7fffffff, 0xffffffff, 0},
	{.Mul, 0xffffffff, 0xffffffff, 0x7fffffff, 0},
	{.Mul, 0x7fffffff, 0x00000000, 0x00000000, 0},
	{.Mul, 0x00000000, 0x7fffffff, 0x00000000, 0},
	{.Mul, 0x00000000, 0x7f800000, 0x00000000, 0},
	{.Mul, 0x7f800000, 0x7f800000, 0x7fffffff, 0},
	{.Mul, 0xff800000, 0x7f800000, 0xffffffff, 0},
	{.Mul, 0x3f800000, 0xbf800000, 0xbf800000, 0},
	{.Mul, 0x3fffffff, 0x3f800000, 0x3fffffff, 0},
	{.Mul, 0x7f800001, 0x3f800000, 0x7f800001, 0},
	{.Mul, 0x00000001, 0x3f800000, 0x00000000, 0},
	{.Mul, 0x3f800000, 0x3fffffff, 0x3ffffffe, 1},
	{.Mul, 0x3f800000, 0x7f800001, 0x7f800001, 0},
	{.Mul, 0x3f800000, 0x00000001, 0x00000000, 0},
	{.Mul, 0x7fffffff, 0x3f800000, 0x7fffffff, 0},
	{.Mul, 0xffffffff, 0x3f800000, 0xffffffff, 0},
	{.Mul, 0x3f800000, 0x7fffffff, 0x7ffffffe, 1},
	{.Mul, 0x3f800000, 0xffffffff, 0xfffffffe, 1},
	{.Mul, 0x00001337, 0xdeadbeef, 0x80000000, 2},
	{.Div, 0x00000000, 0x00000000, 0x7fffffff, 0},
	{.Div, 0x00000000, 0x80000000, 0xffffffff, 0},
	{.Div, 0x80000000, 0x00000000, 0xffffffff, 0},
	{.Div, 0x80000000, 0x80000000, 0x7fffffff, 0},
	{.Div, 0x00000000, 0x3f800000, 0x00000000, 0},
	{.Div, 0x3f800000, 0x3f800000, 0x3f800000, 0},
	{.Div, 0x3f800000, 0x00000000, 0x7fffffff, 0},
	{.Div, 0x40000000, 0x40000000, 0x3f800000, 0},
	{.Div, 0x40400000, 0x3f800000, 0x40400000, 0},
	{.Div, 0x40400000, 0x40400000, 0x3f800000, 0},
	{.Div, 0x7fffffff, 0x7fffffff, 0x3f800000, 0},
	{.Div, 0x7fffffff, 0xffffffff, 0xbf800000, 0},
	{.Div, 0xffffffff, 0x7fffffff, 0xbf800000, 0},
	{.Div, 0xffffffff, 0xffffffff, 0x3f800000, 0},
	{.Div, 0x7fffffff, 0x00000000, 0x7fffffff, 0},
	{.Div, 0x00000000, 0x7fffffff, 0x00000000, 0},
	{.Div, 0x00000000, 0x7f800000, 0x00000000, 0},
	{.Div, 0x7f800000, 0x7f800000, 0x3f800000, 0},
	{.Div, 0xff800000, 0x7f800000, 0xbf800000, 0},
	{.Div, 0x3f800000, 0xbf800000, 0xbf800000, 0},
	{.Div, 0x3fffffff, 0x3f800000, 0x3fffffff, 0},
	{.Div, 0x7f800001, 0x3f800000, 0x7f800001, 0},
	{.Div, 0x00000001, 0x3f800000, 0x00000000, 0},
	{.Div, 0x3f800000, 0x3fffffff, 0x3f000001, 0},
	{.Div, 0x3f800000, 0x7f800001, 0x00000000, 0},
	{.Div, 0x3f800000, 0x00000001, 0x7fffffff, 0},
	{.Div, 0x7fffffff, 0x3f800000, 0x7fffffff, 0},
	{.Div, 0xffffffff, 0x3f800000, 0xffffffff, 0},
	{.Div, 0x3f800000, 0x7fffffff, 0x00000000, 0},
	{.Div, 0x3f800000, 0xffffffff, 0x80000000, 0},
	{.Div, 0x00001337, 0xdeadbeef, 0x80000000, 0},
	{.Sqrt, 0x00000000, 0x00000000, 0x00000000, 0},
	{.Sqrt, 0x80000000, 0x00000000, 0x00000000, 0},
	{.Sqrt, 0x3f800000, 0x00000000, 0x3f800000, 0},
	{.Sqrt, 0x40000000, 0x00000000, 0x3fb504f3, 0},
	{.Sqrt, 0x40400000, 0x00000000, 0x3fddb3d7, 0},
	{.Sqrt, 0x7fffffff, 0x00000000, 0x5fb504f3, 0},
	{.Sqrt, 0xffffffff, 0x00000000, 0x5fb504f3, 0},
	{.Sqrt, 0x7f800000, 0x00000000, 0x5f800000, 0},
	{.Sqrt, 0xff800000, 0x00000000, 0x5f800000, 0},
	{.Sqrt, 0x41c80000, 0x00000000, 0x40a00000, 0},
	{.Sqrt, 0xbf800000, 0x00000000, 0x3f800000, 0},
	{.Sqrt, 0x3fffffff, 0x00000000, 0x3fb504f3, 0},
	{.Sqrt, 0x7f800001, 0x00000000, 0x5f800000, 0},
	{.Sqrt, 0x00000001, 0x00000000, 0x00000000, 0},
	{.Sqrt, 0x00001337, 0x00000000, 0x00000000, 0},
	{.Sqrt, 0xdeadbeef, 0x00000000, 0x4f152108, 0},
	{.Rsqrt, 0x00000000, 0x00000000, 0x7fffffff, 0},
	{.Rsqrt, 0x00000000, 0x80000000, 0x7fffffff, 0},
	{.Rsqrt, 0x80000000, 0x00000000, 0xffffffff, 0},
	{.Rsqrt, 0x80000000, 0x80000000, 0xffffffff, 0},
	{.Rsqrt, 0x00000000, 0x3f800000, 0x00000000, 0},
	{.Rsqrt, 0x3f800000, 0x3f800000, 0x3f800000, 0},
	{.Rsqrt, 0x3f800000, 0x00000000, 0x7fffffff, 0},
	{.Rsqrt, 0x40000000, 0x40000000, 0x3fb504f3, 0},
	{.Rsqrt, 0x40400000, 0x3f800000, 0x40400000, 0},
	{.Rsqrt, 0x40400000, 0x40400000, 0x3fddb3d7, 1},
	{.Rsqrt, 0x7fffffff, 0x7fffffff, 0x5fb504f2, 1},
	{.Rsqrt, 0x7fffffff, 0xffffffff, 0x5fb504f2, 1},
	{.Rsqrt, 0xffffffff, 0x7fffffff, 0xdfb504f2, 1},
	{.Rsqrt, 0xffffffff, 0xffffffff, 0xdfb504f2, 1},
	{.Rsqrt, 0x7fffffff, 0x00000000, 0x7fffffff, 0},
	{.Rsqrt, 0x00000000, 0x7fffffff, 0x00000000, 0},
	{.Rsqrt, 0x00000000, 0x7f800000, 0x00000000, 0},
	{.Rsqrt, 0x7f800000, 0x7f800000, 0x5f800000, 0},
	{.Rsqrt, 0xff800000, 0x7f800000, 0xdf800000, 0},
	{.Rsqrt, 0x3f800000, 0x41c80000, 0x3e4ccccd, 0},
	{.Rsqrt, 0x40a00000, 0x41c80000, 0x3f800000, 0},
	{.Rsqrt, 0x41c80000, 0x41c80000, 0x40a00000, 0},
	{.Rsqrt, 0x3f800000, 0xbf800000, 0x3f800000, 0},
	{.Rsqrt, 0x3fffffff, 0x3f800000, 0x3fffffff, 0},
	{.Rsqrt, 0x7f800001, 0x3f800000, 0x7f800001, 0},
	{.Rsqrt, 0x00000001, 0x3f800000, 0x00000000, 0},
	{.Rsqrt, 0x3f800000, 0x3fffffff, 0x3f3504f3, 0},
	{.Rsqrt, 0x3f800000, 0x7f800001, 0x1f800000, 0},
	{.Rsqrt, 0x3f800000, 0x00000001, 0x7fffffff, 0},
	{.Rsqrt, 0x7fffffff, 0x3f800000, 0x7fffffff, 0},
	{.Rsqrt, 0xffffffff, 0x3f800000, 0xffffffff, 0},
	{.Rsqrt, 0x3f800000, 0x7fffffff, 0x1f3504f3, 0},
	{.Rsqrt, 0x3f800000, 0xffffffff, 0x1f3504f3, 0},
	{.Rsqrt, 0x00001337, 0xdeadbeef, 0x00000000, 0},
}

f :: #force_inline proc(u: u32) -> f32 {return transmute(f32)u}

// Exponent 255, or exponent 0 with a nonzero mantissa.
special :: proc(u: u32) -> bool {
	e := u & 0x7f800000
	return e == 0x7f800000 || (e == 0 && u & 0x007fffff != 0)
}

// Add to want the fpu_slow calls a row makes: the operation when an operand
// or the host's result is special, past fpu_div's zero divisor and
// fpu_rsqrt's zero b, but for an Add or Sub with an operand or result of
// exponent 255 (fpu_wide). fpu_mul and fpu_sqrt never call it.
slow_ops :: proc(v: Vector, want: ^[cpu.Fpu_Op]u64) {
	a, b := f(v.fs), f(v.ft)
	r: f32
	op: cpu.Fpu_Op
	switch v.op {
	case .Add: r, op = a + b, .Add
	case .Sub: r, op = a - b, .Sub
	case .Mul: r, op = a * b, .Mul
	case .Div, .Rsqrt:
		if v.ft & 0x7f800000 == 0 {return}
		if v.op == .Rsqrt {b = cpu.fpu_sqrt(b)}
		r, op = a / b, .Div
	case .Sqrt, .Max, .Min:
		return
	}
	if op == .Mul {return}
	ur := transmute(u32)r
	if !special(transmute(u32)a) && !special(transmute(u32)b) && !special(ur) {return}
	if op != .Div && max(transmute(u32)a & 0x7f800000, transmute(u32)b & 0x7f800000, ur & 0x7f800000) == 0x7f800000 {return}
	want[op] += 1
}

// CVT.S.W, word bits to the PS2's single bits: ps2autotests
// tests/cpu/ee_fpu/convert.expected, its rows with a hex operand.
@(rodata)
CVT_S_W := [?][2]u32{
	{0x00000000, 0x00000000},
	{0x80000000, 0xcf000000},
	{0x3f800000, 0x4e7e0000},
	{0x40000000, 0x4e800000},
	{0x40400000, 0x4e808000},
	{0x7fffffff, 0x4effffff},
	{0xffffffff, 0xbf800000},
	{0x7f800000, 0x4eff0000},
	{0xff800000, 0xcb000000},
	{0x00000005, 0x40a00000},
	{0x0000ffff, 0x477fff00},
	{0x4f000000, 0x4e9e0000},
	{0xcf000000, 0xce440000},
	{0x4effffff, 0x4e9dffff},
	{0xceffffff, 0xce440000},
	{0x3fbeb852, 0x4e7efae1},
	{0x3fc00000, 0x4e7f0000},
	{0x3fc147ae, 0x4e7f051e},
	{0xbfbeb852, 0xce80828f},
	{0xbfc00000, 0xce808000},
	{0xbfc147ae, 0xce807d70},
}

// cpu.cvt_s against CVT_S_W, then against the integer form of round toward
// zero (the magnitude's bits below its top 24 cleared, then converted) on
// every power of two, its neighbours and random words. Returns the failures.
cvt_s_check :: proc() -> (fails: int) {
	for v in CVT_S_W {
		got := transmute(u32)cpu.cvt_s(i32(v[0]))
		if got == v[1] {continue}
		fmt.eprintfln("FAIL cvt.s.w %08x: PS2 gives %08x, got %08x", v[0], v[1], got)
		fails += 1
	}
	truncated :: proc(w: u32) -> u32 {
		i := i32(w)
		m := i < 0 ? u32(-i64(i)) : w
		sh := u32(0)
		for m >= 1 << 24 {m, sh = m >> 1, sh + 1} // at most 8 times
		f := f32(m) * f32(u32(1) << sh) // both exact
		return transmute(u32)(i < 0 ? -f : f)
	}
	words: [dynamic]u32
	defer delete(words)
	for b in 0 ..< u32(32) {
		p := u32(1) << b
		append(&words, p, p - 1, p + 1, ~p, ~(p - 1), ~(p + 1))
	}
	for _ in 0 ..< 200_000 {append(&words, rand.uint32())}
	for w in words {
		got, want := transmute(u32)cpu.cvt_s(i32(w)), truncated(w)
		if got == want {continue}
		fails += 1
		if fails < 10 {fmt.eprintfln("FAIL cvt.s.w %08x: truncated gives %08x, got %08x", w, want, got)}
	}
	return
}

// The inline special cases of fpu_add, fpu_sub, fpu_mul and fpu_sqrt
// against fpu_slow, the model, bits and fcr31 both: every pair of a grid
// of exponents (0, 1, around 2^+-64, 2^-1 to 2^1, 252 to 255) by mantissas
// and signs whose operands or host result is special, then random pairs
// with exponents near the ends. Returns the failures.
grid :: proc() -> int {
	EXPS :: [?]u32{0, 1, 2, 63, 64, 65, 126, 127, 128, 190, 191, 192, 252, 253, 254, 255}
	MANTS :: [?]u32{0, 1, 0x2aaaab, 0x400000, 0x7ffffe, 0x7fffff}
	vals: [len(EXPS) * len(MANTS) * 2]u32
	n := 0
	for e in EXPS {
		for m in MANTS {
			vals[n], vals[n + 1] = e << 23 | m, 0x80000000 | e << 23 | m
			n += 2
		}
	}
	fails := 0
	FCR31 :: 0x5a5a5a5a
	cpu.state.fcr31 = FCR31
	check :: proc(op: cpu.Fpu_Op, x, y: u32, fails: ^int) {
		a, b := f(x), f(y)
		got: f32
		host: f32
		switch op {
		case .Add:  got, host = cpu.fpu_add(a, b), a + b
		case .Sub:  got, host = cpu.fpu_sub(a, b), a - b
		case .Mul:  got, host = cpu.fpu_mul(a, b), a * b
		case .Sqrt: got = cpu.fpu_sqrt(a)
		case .Div, .Madd, .Msub, .Exact_Add, .Exact_Sub, .Exact_Mul, .Exact_Madd, .Exact_Msub:  return
		}
		if op != .Sqrt && !special(x) && !special(y) && !special(transmute(u32)host) {return}
		want := cpu.fpu_slow(op, a, b)
		if transmute(u32)got == transmute(u32)want && cpu.state.fcr31 == FCR31 {return}
		fails^ += 1
		if fails^ <= 10 {fmt.eprintfln("FAIL fpu %v %08x, %08x: fpu_slow gives %08x, got %08x, fcr31 %08x", op, x, y, transmute(u32)want, transmute(u32)got, cpu.state.fcr31)}
		cpu.state.fcr31 = FCR31
	}
	for x in vals {
		check(.Sqrt, x, 0, &fails)
		for y in vals {
			for op in ([?]cpu.Fpu_Op{.Add, .Sub, .Mul}) {check(op, x, y, &fails)}
		}
	}
	RAND_EXPS :: [?]u32{0, 1, 2, 3, 125, 126, 127, 128, 129, 250, 251, 252, 253, 254, 255}
	r := rand.create(0x0fb0_5eed)
	gen := rand.default_random_generator(&r)
	pick :: proc(gen: rand.Generator) -> u32 {
		exps := RAND_EXPS
		return rand.uint32(gen) & 0x807fffff | exps[rand.uint32(gen) % len(exps)] << 23
	}
	for _ in 0 ..< 1_000_000 {
		x, y := pick(gen), pick(gen)
		check(.Sqrt, x, 0, &fails)
		for op in ([?]cpu.Fpu_Op{.Add, .Sub, .Mul}) {check(op, x, y, &fails)}
	}
	// Results worked by hand: x - x at +-FMAX is +0, the root of a negative
	// exponent-255 value that of its magnitude, and sums whose half lands
	// at exponent 254 (the result at 255) or 253, or reaches 2^129.
	Hand :: struct {op: cpu.Fpu_Op, x, y, want: u32}
	HAND :: [?]Hand{
		{.Sub, 0x7fffffff, 0x7fffffff, 0x00000000},
		{.Sub, 0xffffffff, 0xffffffff, 0x00000000},
		{.Add, 0xffffffff, 0x7fffffff, 0x00000000},
		{.Sqrt, 0x7f800000, 0, 0x5f800000},
		{.Sqrt, 0xff800000, 0, 0x5f800000},
		{.Sqrt, 0xffffffff, 0, 0x5fb504f3},
		{.Add, 0x7f000000, 0x7f000000, 0x7f800000},
		{.Add, 0x7f7fffff, 0x7f7fffff, 0x7fffffff},
		{.Sub, 0x7f800000, 0x7f000000, 0x7f000000},
		{.Add, 0x7fffffff, 0x7fffffff, 0x7fffffff},
		{.Sub, 0xffffffff, 0x7f800000, 0xffffffff},
		{.Add, 0x7f800000, 0x00000001, 0x7f800000},
		{.Mul, 0x7f800000, 0x3f000000, 0x7f000000},
		{.Mul, 0x3f000000, 0xff800000, 0xff000000},
		{.Mul, 0x7f800000, 0x7f800000, 0x7fffffff},
	}
	for h in HAND {
		got: f32
		switch h.op {
		case .Add:  got = cpu.fpu_add(f(h.x), f(h.y))
		case .Sub:  got = cpu.fpu_sub(f(h.x), f(h.y))
		case .Mul:  got = cpu.fpu_mul(f(h.x), f(h.y))
		case .Sqrt: got = cpu.fpu_sqrt(f(h.x))
		case .Div, .Madd, .Msub, .Exact_Add, .Exact_Sub, .Exact_Mul, .Exact_Madd, .Exact_Msub:
		}
		if transmute(u32)got == h.want {continue}
		fails += 1
		fmt.eprintfln("FAIL fpu %v %08x, %08x: want %08x, got %08x", h.op, h.x, h.y, h.want, transmute(u32)got)
	}
	return fails
}

// FPU_EXACT: the rows of VECTORS to the bit, then products and sums the
// console rounds in its own way, and multiply-adds whose product goes past
// the largest value, which come out so without it too (ps2autotests
// cpu/ee_fpu arithmetic and muldiv). Returns the failures.
exact :: proc() -> (fails: int) {
	Row :: struct {fs, ft, res: u32}
	Macc :: struct {sub: bool, acc, fs, ft, res: u32, always: bool} // always: without FPU_EXACT too
	MUL :: [?]Row {
		{0x3f800000, 0x3fffffff, 0x3ffffffe}, {0x3fffffff, 0x3f800000, 0x3fffffff}, {0x3f800000, 0x7fffffff, 0x7ffffffe},
		{0x3f800000, 0xffffffff, 0xfffffffe}, {0x7fffffff, 0x3f800000, 0x7fffffff}, {0x00001337, 0xdeadbeef, 0x80000000},
	}
	MACC :: [?]Macc {
		{false, 0, 0x3f800000, 0x3fffffff, 0x3ffffffe, false},
		{true, 0, 0x3f800000, 0x3fffffff, 0xbffffffe, false},
		{true, 0x3f800000, 0x33800000, 0x3f800000, 0x3f7fffff, false}, // 1 - 2^-24: the one bit kept
		{true, 0x3f800000, 0x33000000, 0x3f800000, 0x3f800000, false}, // 1 - 2^-25
		{false, 0xffffffff, 0x7fffffff, 0x7fffffff, 0x7fffffff, true},
		{false, 0x7fffffff, 0x7fffffff, 0xffffffff, 0xffffffff, true},
		{true, 0x7fffffff, 0x7fffffff, 0x7fffffff, 0xffffffff, true},
		{true, 0x7f800000, 0x7f800000, 0x7f800000, 0xffffffff, true},
		{true, 0x7f800001, 0x7f800001, 0x7f800001, 0xffffffff, true},
		{false, 0x3f800000, 0x40000000, 0x40400000, 0x40e00000, true},
	}
	macc :: proc(m: Macc) -> u32 {
		p := cpu.ee_mul(f(m.fs), f(m.ft))
		return transmute(u32)(m.sub ? cpu.ee_msub(f(m.acc), p) : cpu.ee_madd(f(m.acc), p))
	}
	for m in MACC {
		if got := macc(m); m.always && got != m.res {
			fails += 1
			fmt.eprintfln("FAIL macc %v: got %08x", m, got)
		}
	}
	cpu.fpu_exact = true
	defer cpu.fpu_exact = false
	for v in VECTORS {
		// RSQRT.S keeps the host's rounding
		if got := run(v); got != v.res && !(v.op == .Rsqrt && v.known == 1) {
			fails += 1
			fmt.eprintfln("FAIL exact %v %08x, %08x: PS2 gives %08x, got %08x", v.op, v.fs, v.ft, v.res, got)
		}
	}
	for m in MUL {
		if got := transmute(u32)cpu.ee_mul(f(m.fs), f(m.ft)); got != m.res {
			fails += 1
			fmt.eprintfln("FAIL exact mul %v: got %08x", m, got)
		}
	}
	for m in MACC {
		if got := macc(m); got != m.res {
			fails += 1
			fmt.eprintfln("FAIL exact macc %v: got %08x", m, got)
		}
	}
	return
}

run :: proc(v: Vector) -> u32 {
	a, b := f(v.fs), f(v.ft)
	r: f32
	switch v.op {
	case .Add:   r = cpu.ee_add(a, b)
	case .Sub:   r = cpu.ee_sub(a, b)
	case .Mul:   r = cpu.ee_mul(a, b)
	case .Max:   return cpu.ee_max(v.fs, v.ft)
	case .Min:   return cpu.ee_min(v.fs, v.ft)
	case .Div:   r = cpu.fpu_div(a, b)
	case .Sqrt:  r = cpu.fpu_sqrt(a)
	case .Rsqrt: r = cpu.fpu_rsqrt(a, b)
	}
	return transmute(u32)r
}

main :: proc() {
	fails := 0
	for v in VECTORS {
		got := run(v)
		d := i64(got) - i64(v.res)
		if got == v.res || (v.known == 1 && abs(d) == 1) {continue}
		fmt.eprintfln("FAIL %v %08x, %08x: PS2 gives %08x, got %08x", v.op, v.fs, v.ft, v.res, got)
		fails += 1
	}
	fails += grid()
	fails += exact()
	fails += cvt_s_check()
	// Ascending EE floats: each key must be above the one before.
	order := [?]u32{0xffffffff, 0xff800000, 0xff7fffff, 0xbf800000, 0x80800000, 0x00000000,
	                0x00800000, 0x3f800000, 0x7f7fffff, 0x7f800000, 0x7fffffff}
	for i in 1 ..< len(order) {
		if cpu.fkey(f(order[i - 1])) >= cpu.fkey(f(order[i])) {
			fmt.eprintfln("FAIL fkey %08x >= %08x", order[i - 1], order[i])
			fails += 1
		}
	}
	for z in ([?]u32{0x80000000, 0x00000001, 0x807fffff}) {
		if cpu.fkey(f(z)) != 0 {
			fmt.eprintfln("FAIL fkey %08x is not zero", z)
			fails += 1
		}
	}
	when cpu.FALLBACK_COUNT {
		cpu.fallback_fpu_slow = {}
		want: [cpu.Fpu_Op]u64
		for v in VECTORS {
			slow_ops(v, &want)
			run(v)
		}
		// Rows reach fpu_slow's Add, Sub and Div; fpu_mul and fpu_sqrt
		// have every case inline.
		for n, op in want {
			if (n == 0) != (op != .Add && op != .Sub && op != .Div) || cpu.fallback_fpu_slow[op] != n {
				fmt.eprintfln("FAIL fallback_fpu_slow[%v] = %d, want %d (nonzero for Add, Sub and Div alone)", op, cpu.fallback_fpu_slow[op], n)
				fails += 1
			}
		}
	}
	if fails > 0 {
		fmt.eprintfln("%d failed", fails)
		os.exit(1)
	}
	when cpu.FALLBACK_COUNT {
		fmt.printfln("fpu: %d vectors ok, fpu_slow counted %v", len(VECTORS), cpu.fallback_fpu_slow)
	} else {
		fmt.printfln("fpu: %d vectors ok", len(VECTORS))
	}
}
