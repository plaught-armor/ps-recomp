// Multiply/divide and FPU helpers called from recompiled code.
package ps2_cpu

import "base:intrinsics"
import "core:math"
import "core:simd"

// R5900 MULT/MULTU also write the low word of the product to rd.
// `unit` 1 is the second pipe (MULT1), writing HI1/LO1.
//
// The multiply, divide and PLZCW procs are unchecked: unit is masked to
// the two pipes and rd to the 32 registers.
mult :: proc(rd: u8, a, b: u32, unit: int) #no_bounds_check {
	p := i64(i32(a)) * i64(i32(b))
	state.lo.d[unit & 1] = sx32(u32(p))
	state.hi.d[unit & 1] = sx32(u32(p >> 32))
	if rd != 0 {reg(&state.r, rd & 31).d[0] = state.lo.d[unit & 1]}
}

multu :: proc(rd: u8, a, b: u32, unit: int) #no_bounds_check {
	p := u64(a) * u64(b)
	state.lo.d[unit & 1] = sx32(u32(p))
	state.hi.d[unit & 1] = sx32(u32(p >> 32))
	if rd != 0 {reg(&state.r, rd & 31).d[0] = state.lo.d[unit & 1]}
}

madd :: proc(rd: u8, a, b: u32, unit: int, signed: bool) #no_bounds_check {
	acc := (state.hi.d[unit & 1] << 32) | (state.lo.d[unit & 1] & 0xffffffff)
	p := signed ? u64(i64(i32(a)) * i64(i32(b))) : u64(a) * u64(b)
	s := acc + p
	state.lo.d[unit & 1] = sx32(u32(s))
	state.hi.d[unit & 1] = sx32(u32(s >> 32))
	if rd != 0 {reg(&state.r, rd & 31).d[0] = state.lo.d[unit & 1]}
}

div :: proc(a, b: u32, unit: int) #no_bounds_check {
	n, d := i32(a), i32(b)
	switch {
	case d == 0:
		state.lo.d[unit & 1] = n < 0 ? 1 : ~u64(0)
		state.hi.d[unit & 1] = sx32(a)
	case n == min(i32) && d == -1:
		state.lo.d[unit & 1] = sx32(0x80000000)
		state.hi.d[unit & 1] = 0
	case:
		state.lo.d[unit & 1] = sx32(u32(n / d))
		state.hi.d[unit & 1] = sx32(u32(n % d))
	}
}

divu :: proc(a, b: u32, unit: int) #no_bounds_check {
	if b == 0 {
		state.lo.d[unit & 1] = ~u64(0)
		state.hi.d[unit & 1] = sx32(a)
		return
	}
	state.lo.d[unit & 1] = sx32(a / b)
	state.hi.d[unit & 1] = sx32(a % b)
}

// PLZCW: for each word of the low doubleword, a and b, the count of the
// bits after the sign bit equal to it. The high doubleword of rd stays as
// it was, as in PCSX2's MMI.cpp PLZCW, which writes UL[0] and UL[1] only.
plzcw :: proc(a, b: u32, rd: u8) #no_bounds_check {
	f :: proc(v: u32) -> u32 {
		v := v
		if v & 0x80000000 != 0 {v = ~v}
		return v == 0 ? 31 : u32(intrinsics.count_leading_zeros(v)) - 1
	}
	if rd != 0 {reg(&state.r, rd & 31).d[0] = u64(f(a)) | u64(f(b)) << 32}
}

// The MMI multiplies, PDIVBW and PMFHL, called with register numbers by the
// interpreter and recompiled code alike. rs and rt are read before anything
// is written, and LO and HI are written when rd is 0 too.

@(private = "file")
Pmul :: enum u8 {Mult, Multu, Madd, Maddu, Msub}

// PMULTW and the rest: the low words of each doubleword of rs and rt
// multiplied (and added to or subtracted from that doubleword's hi:lo
// low words), each half of the result sign-extended into LO and HI, the
// whole into rd.
@(private = "file")
pmulw :: proc(op: Pmul, rd, rs, rt: u8) #no_bounds_check {
	s, t := reg(&state.r, rs & 31)^, reg(&state.r, rt & 31)^
	d: Gpr
	for k in 0 ..< 2 {
		p: i64
		if op == .Multu || op == .Maddu {
			p = i64(u64(s.w[2 * k]) * u64(t.w[2 * k]))
		} else {
			p = i64(s.sw[2 * k]) * i64(t.sw[2 * k])
		}
		acc := i64(u64(state.hi.w[2 * k]) << 32 | u64(state.lo.w[2 * k]))
		#partial switch op {
		case .Madd, .Maddu: p = acc + p
		case .Msub:         p = acc - p
		}
		state.lo.d[k] = sx32(u32(p))
		state.hi.d[k] = sx32(u32(u64(p) >> 32))
		d.sd[k] = p
	}
	if rd != 0 {reg(&state.r, rd & 31)^ = d}
}

pmultw :: proc(rd, rs, rt: u8) {pmulw(.Mult, rd, rs, rt)}
pmultuw :: proc(rd, rs, rt: u8) {pmulw(.Multu, rd, rs, rt)}
pmaddw :: proc(rd, rs, rt: u8) {pmulw(.Madd, rd, rs, rt)}
pmadduw :: proc(rd, rs, rt: u8) {pmulw(.Maddu, rd, rs, rt)}
pmsubw :: proc(rd, rs, rt: u8) {pmulw(.Msub, rd, rs, rt)}

// PMULTH, PMADDH and PMSUBH: the eight halfword products land in LO and HI
// words in the order lo0 lo1 hi0 hi1 lo2 lo3 hi2 hi3; rd gets LO and HI's
// even words. As whole vectors: each register is one 16-byte store, so the
// next 16-byte load of LO, HI or rd forwards from it.
@(private = "file")
pmulh :: proc(op: Pmul, rd, rs, rt: u8) #no_bounds_check {
	p := cast(#simd[8]i32)reg(&state.r, rs & 31).vh * cast(#simd[8]i32)reg(&state.r, rt & 31).vh
	lo := simd.shuffle(p, p, 0, 1, 4, 5)
	hi := simd.shuffle(p, p, 2, 3, 6, 7)
	#partial switch op {
	case .Madd: lo, hi = state.lo.vsw + lo, state.hi.vsw + hi
	case .Msub: lo, hi = state.lo.vsw - lo, state.hi.vsw - hi
	}
	state.lo.vsw, state.hi.vsw = lo, hi
	if rd != 0 {reg(&state.r, rd & 31).vsw = simd.shuffle(lo, hi, 0, 4, 2, 6)}
}

pmulth :: proc(rd, rs, rt: u8) {pmulh(.Mult, rd, rs, rt)}
pmaddh :: proc(rd, rs, rt: u8) {pmulh(.Madd, rd, rs, rt)}
pmsubh :: proc(rd, rs, rt: u8) {pmulh(.Msub, rd, rs, rt)}

// PHMADH and PHMSBH: for each word, the product of the odd halfwords a plus
// or less that of the even ones, with LO = {v0, a0, v2, a2} and
// HI = {v1, a1, v3, a3}. PHMSBH's odd words hold the complement ~a.
@(private = "file")
phm :: proc(add: bool, rd, rs, rt: u8) #no_bounds_check {
	s, t := reg(&state.r, rs & 31)^, reg(&state.r, rt & 31)^
	for k in 0 ..< 4 {
		a := i32(s.sh[2 * k + 1]) * i32(t.sh[2 * k + 1])
		b := i32(s.sh[2 * k]) * i32(t.sh[2 * k])
		v := add ? a + b : a - b
		dst := (k & 1) != 0 ? &state.hi : &state.lo
		dst.sw[(k >> 1) * 2] = v
		dst.sw[(k >> 1) * 2 + 1] = add ? a : ~a
	}
	if rd != 0 {reg(&state.r, rd & 31).w = {state.lo.w[0], state.hi.w[0], state.lo.w[2], state.hi.w[2]}}
}

phmadh :: proc(rd, rs, rt: u8) {phm(true, rd, rs, rt)}
phmsbh :: proc(rd, rs, rt: u8) {phm(false, rd, rs, rt)}

// PDIVBW: each word of rs divided by rt's low halfword, quotients to LO's
// words and remainders to HI's, the zero divisor and min(i32) / -1 as div.
pdivbw :: proc(rs, rt: u8) #no_bounds_check {
	s, t := reg(&state.r, rs & 31)^, reg(&state.r, rt & 31)^
	dv := i32(t.sh[0])
	for k in 0 ..< 4 {
		n := s.sw[k]
		switch {
		case dv == 0:
			state.lo.sw[k] = n < 0 ? 1 : -1
			state.hi.sw[k] = n
		case n == min(i32) && dv == -1:
			state.lo.sw[k] = min(i32)
			state.hi.sw[k] = 0
		case:
			state.lo.sw[k] = n / dv
			state.hi.sw[k] = n % dv
		}
	}
}

// PMFHL by its sa field: LW, UW, SLW, LH, SH; any other sa writes zero.
pmfhl :: proc(rd, sa: u8) #no_bounds_check {
	sat16 :: #force_inline proc(v: i32) -> u16 {return u16(i16(clamp(v, -0x8000, 0x7fff)))}
	sat32 :: #force_inline proc(v: i64) -> u32 {return u32(i32(clamp(v, i64(min(i32)), i64(max(i32)))))}
	d: Gpr
	lo, hi := state.lo, state.hi
	switch sa {
	case 0: d.w = {lo.w[0], hi.w[0], lo.w[2], hi.w[2]}
	case 1: d.w = {lo.w[1], hi.w[1], lo.w[3], hi.w[3]}
	case 2:
		d.d[0] = sx32(sat32(i64(u64(hi.w[0]) << 32 | u64(lo.w[0]))))
		d.d[1] = sx32(sat32(i64(u64(hi.w[2]) << 32 | u64(lo.w[2]))))
	case 3: d.vh = simd.shuffle(lo.vh, hi.vh, 0, 2, 8, 10, 4, 6, 12, 14)
	case 4:
		d.h = {sat16(lo.sw[0]), sat16(lo.sw[1]), sat16(hi.sw[0]), sat16(hi.sw[1]),
		       sat16(lo.sw[2]), sat16(lo.sw[3]), sat16(hi.sw[2]), sat16(hi.sw[3])}
	}
	if rd != 0 {reg(&state.r, rd & 31)^ = d}
}

// VU float approximation: infinities and NaNs become the largest host
// float, denormals zero. The EE FPU uses the exact model below instead.
fclamp :: #force_inline proc(x: f32) -> f32 {
	u := transmute(u32)x
	switch u & 0x7f800000 {
	case 0x7f800000: return transmute(f32)((u & 0x80000000) | 0x7f7fffff)
	case 0:          return transmute(f32)(u & 0x80000000)
	}
	return x
}

// fdiv and frsqrt clamp their operands first, as vu_op does for the add
// and multiply family: the host then never meets an infinity or NaN, and
// exponent 255 divides as the large number it is (2^128 / 2^128 is 1, not
// a NaN whose sign is the host's).
fdiv :: proc(a, b: f32) -> f32 {
	x, y := fclamp(a), fclamp(b)
	if transmute(u32)y & 0x7f800000 == 0 {
		sign := (transmute(u32)x ~ transmute(u32)y) & 0x80000000
		return transmute(f32)(sign | 0x7f7fffff)
	}
	return fclamp(x / y)
}

frsqrt :: proc(a, b: f32) -> f32 {
	x := fclamp(a)
	s := math.sqrt(abs(fclamp(b)))
	if transmute(u32)s & 0x7f800000 == 0 {
		return transmute(f32)((transmute(u32)x & 0x80000000) | 0x7f7fffff)
	}
	return fclamp(x / s)
}

// EE FPU arithmetic. The EE float format has no infinities, NaNs or
// denormals: exponent 255 is an ordinary exponent (0x7f800000 is 2^128,
// FMAX the largest value), exponent 0 is zero whatever the mantissa holds,
// results of 2^129 or more saturate to +-FMAX and ones below 2^-126 flush
// to +-0, and x/0 gives +-FMAX. A host float holds neither exponent, so an
// operation that meets one goes through f64 in fpu_slow, the model, but
// for the forms fpu_add, fpu_sub, fpu_mul and fpu_sqrt scale by a power of
// two into host floats and back: exact, as the f64 result rounded to f32
// is the f32 result (53 >= 2 * 24 + 2). The model follows
// PS2Recomp's ps2_runtime_macros.h (GPLv3), checked there and in
// tests/fpu against real-PS2 results from ps2autotests. Left to the host:
// the hardware rounds toward zero, and its multiplier can lose one more
// unit of the last place, so a result here is now and then one off. With
// FPU_EXACT=1 (fpu_exact) every add, subtract and multiply comes out as the
// console's instead, at several times the cost (exact_add, exact_mul). A
// divide or root is the host's either way: DIV.S and SQRT.S give all of
// ps2autotests' results so, RSQRT.S is one off in some, whose rounding is
// not known.
//
// fadd, fsub, fmul, fpdiv and fsqrt in recomp/r5900 FAST_HELPERS are inline
// copies of fpu_add, fpu_sub, fpu_mul, fpu_div and fpu_sqrt, fwide of
// fpu_wide, fprsqrt of fpu_rsqrt and fcvtw of cvt_w; mulw writes LO and
// HI as mult, multu and madd do, divw and divuw are div and divu, plzw
// plzcw's count.
FMAX :: 0x7fffffff

// True when a host operation cannot be trusted with x: exponent 255, or
// exponent 0 with a nonzero mantissa.
fspecial :: #force_inline proc "contextless" (x: f32) -> bool {
	t := transmute(u32)x & 0x7fffffff
	return t != 0 && t - 0x00800000 >= 0x7f000000
}

to_f64 :: proc "contextless" (x: f32) -> f64 {
	u := transmute(u32)x
	switch u & 0x7f800000 {
	case 0:          return f64(transmute(f32)(u & 0x80000000))
	case 0x7f800000: return f64(transmute(f32)(u - 0x00800000)) * 2
	}
	return f64(x)
}

@(private)
from_f64 :: proc "contextless" (d: f64) -> f32 {
	sign: u32 = math.sign_bit(d) ? 0x80000000 : 0
	e := (transmute(u64)d >> 52) & 0x7ff // 2^(e - 1023)
	switch {
	case e >= 1023 + 129: return transmute(f32)(sign | FMAX)
	case e < 1023 - 126:  return transmute(f32)sign
	case e == 1023 + 128:
		// Convert one exponent lower, then put exponent 255 back.
		b := transmute(u32)f32(d * 0.5)
		if b & 0x7f800000 == 0x7f800000 {return transmute(f32)(sign | FMAX)}
		return transmute(f32)(b + 0x00800000)
	}
	// Rounding up to 2^128 gives the host infinity, which is 2^128 here too.
	return f32(d)
}

// Madd and Msub are the second step of a multiply-add: a the accumulator, b
// the product. The Exact ones are the console's to the last bit.
Fpu_Op :: enum u8 {Add, Sub, Mul, Div, Sqrt, Madd, Msub, Exact_Add, Exact_Sub, Exact_Mul, Exact_Madd, Exact_Msub}

// FPU_EXACT=1: the EE's FPU to the last bit (exact_add, exact_mul). Set at
// init; native code is compiled for one or the other (r5900.fpu_exact).
fpu_exact: bool

// The f64 path of the operations, for operands or results with exponent 0
// or 255. The divisor of a Div is never zero; Sqrt is sqrt(|a|) for an a
// of exponent 255 and ignores b. A Madd or Msub whose product went past the
// largest value gives that product, whatever the accumulator holds, as the
// hardware's.
fpu_slow :: proc "contextless" (op: Fpu_Op, a, b: f32) -> f32 {
	when FALLBACK_COUNT {fallback_fpu_slow[op] += 1}
	x, y := to_f64(a), to_f64(b)
	switch op {
	case .Add: return from_f64(x + y)
	case .Sub: return from_f64(x - y)
	case .Mul: return from_f64(x * y)
	case .Div: return from_f64(x / y)
	case .Sqrt: return from_f64(math.sqrt(abs(x)))
	case .Madd, .Msub:
		p := transmute(u32)b ~ (op == .Msub ? 0x80000000 : 0)
		if p & 0x7fffffff == FMAX {return transmute(f32)p}
		return from_f64(x + to_f64(transmute(f32)p))
	case .Exact_Add: return exact_add(a, b)
	case .Exact_Sub: return exact_add(a, transmute(f32)(transmute(u32)b ~ 0x80000000))
	case .Exact_Mul: return exact_mul(a, b)
	case .Exact_Madd, .Exact_Msub:
		p := transmute(u32)b ~ (op == .Exact_Msub ? 0x80000000 : 0)
		if p & 0x7fffffff == FMAX {return transmute(f32)p}
		return exact_add(a, transmute(f32)p)
	}
	return 0
}

// The f64 value d cut to an EE float, every exponent a number: rounded
// toward zero, past the largest value that, below 2^-126 a zero.
rtz_ee :: proc "contextless" (d: f64) -> f32 {
	b := transmute(u64)d
	sign, e := u32(b >> 32) & 0x80000000, i32(b >> 52 & 0x7ff) - 1023 + 127
	if e <= 0 {return transmute(f32)sign}
	if e > 255 {return transmute(f32)(sign | FMAX)}
	return transmute(f32)(sign | u32(e) << 23 | u32(b >> 29) & 0x7fffff)
}

// a + b as the EE adds: the operand with the smaller exponent keeps one bit
// below the other's last and loses the rest (all of them 25 or more
// exponents down), then the sum, which f64 holds exactly, rounds toward
// zero. The one bit shows in a difference: the EFU's sums (vu/lower/efu)
// need it, and PCSX2 keeps it too; cpu/ee_fpu's results fit with and
// without it.
exact_add :: proc "contextless" (a, b: f32) -> f32 {
	big, small := transmute(u32)a, transmute(u32)b
	if small & 0x7f800000 > big & 0x7f800000 {big, small = small, big}
	d := (big >> 23 & 0xff) - (small >> 23 & 0xff)
	if d >= 25 {small &= 0x80000000} else if d > 1 && small & 0x7f800000 != 0 {small &~= (u32(1) << (d - 1)) - 1}
	return rtz_ee(to_f64(transmute(f32)big) + to_f64(transmute(f32)small))
}

// a * b as the EE multiplies: the 48-bit product of the mantissas from a
// radix-4 Booth multiplier that leaves out the carries of its low columns,
// so that the product can come out one unit of bit 15 short, and then a
// unit of the last place once it is cut. The order counts: 1 * x can be
// below x, x * 1 is x. The tree is that of PCSX2's software float (GPLv3);
// it gives ps2autotests' products (cpu/ee_fpu muldiv) and, through the EFU,
// all of its ESIN results (vu/lower/efu), which nearest and plain truncation
// do not. It matters only where the bits the cut drops are less than that
// unit, one product in 256 of random ones: the others leave it out.
exact_mul :: proc "contextless" (a, b: f32) -> f32 {
	ua, ub := transmute(u32)a, transmute(u32)b
	sign := (ua ~ ub) & 0x80000000
	ea, eb := i32(ua >> 23 & 0xff), i32(ub >> 23 & 0xff)
	if ea == 0 || eb == 0 {return transmute(f32)sign}
	ma, mb := ua & 0x7fffff | 0x800000, ub & 0x7fffff | 0x800000
	m := u64(ma) * u64(mb)
	if m & (m >> 47 != 0 ? 0xffffff : 0x7fffff) < 0x8000 {m = exact_mantissa(ma, mb, m)}
	e := ea + eb - 127
	if m >> 47 != 0 {
		m >>= 1
		e += 1
	}
	if e <= 0 {return transmute(f32)sign}
	if e > 255 {return transmute(f32)(sign | FMAX)}
	return transmute(f32)(sign | u32(e) << 23 | u32(m >> 23) & 0x7fffff)
}

// The product of two 24-bit mantissas, `full` exactly, as exact_mul's
// multiplier gives it.
@(private)
exact_mantissa :: proc "contextless" (a, b: u32, full: u64) -> u64 {
	// Digit i of b, -2 to 2, times a, in place, a negative one as its
	// complement with the 1 still to add in neg.
	digit :: #force_inline proc "contextless" (a, b: u32, i: u32) -> (v, neg: u32) {
		t := (b << 1 >> (2 * i)) & 7
		if t == 0 || t == 7 {return 0, 0}
		v = a << (2 * i)
		if t == 3 || t == 4 {v += v}
		if t >= 4 {
			neg = 1 << (2 * i)
			v ~= -neg
		}
		return
	}
	// Three numbers to two, the sum's bits and its carries.
	csa :: #force_inline proc "contextless" (a, b, c: u32) -> (lo, hi: u32) {
		u := a ~ b
		return u ~ c, ((u & c) | (a & b)) << 1
	}
	v0, _ := digit(a, b, 0)
	v1, _ := digit(a, b, 1)
	v2, _ := digit(a, b, 2)
	v3, _ := digit(a, b, 3)
	v4, _ := digit(a, b, 4)
	v5, n5 := digit(a, b, 5)
	v6, n6 := digit(a, b, 6)
	v7, n7 := digit(a, b, 7)
	l0, h0 := csa(v1, v2, v3)
	l1, h1 := csa(v4 &~ 0x7ff, v5 &~ 0xfff, v6)
	// Bits left out above, put where a carry leaves room.
	h1 |= n6 | v5 & 0x800
	v7 |= v5 & 0x400 + n5
	l2, h2 := csa(v0, l0, h0)
	l3, h3 := csa(v7, l1, h1)
	l4, h4 := csa(h2, l3, h3)
	l5, h5 := csa(l2, l4, h4)
	low := l5 &~ 0x7fff + (h5 + n7) &~ 0x7fff
	return full - (u64(low) ~ full) & 0x8000
}

// The EE's ADD.S, SUB.S and MUL.S, and the sum of a MADD.S or
// MSUB.S from the accumulator and the product, as fpu_exact says.
ee_add :: #force_inline proc "contextless" (a, b: f32) -> f32 {return fpu_exact ? exact_add(a, b) : fpu_add(a, b)}
ee_sub :: #force_inline proc "contextless" (a, b: f32) -> f32 {return fpu_exact ? fpu_slow(.Exact_Sub, a, b) : fpu_sub(a, b)}
ee_mul :: #force_inline proc "contextless" (a, b: f32) -> f32 {return fpu_exact ? exact_mul(a, b) : fpu_mul(a, b)}
ee_madd :: #force_inline proc "contextless" (acc, p: f32) -> f32 {
	if fpu_exact || transmute(u32)p & 0x7fffffff == FMAX {return fpu_slow(fpu_exact ? .Exact_Madd : .Madd, acc, p)}
	return fpu_add(acc, p)
}
ee_msub :: #force_inline proc "contextless" (acc, p: f32) -> f32 {
	if fpu_exact || transmute(u32)p & 0x7fffffff == FMAX {return fpu_slow(fpu_exact ? .Exact_Msub : .Msub, acc, p)}
	return fpu_sub(acc, p)
}

// MAX.S and MIN.S: the words as sign and magnitude, whole, so +0 is above
// -0. Both negative turn the integer order round.
ee_max :: #force_inline proc "contextless" (a, b: u32) -> u32 {return (i32(a) >= i32(b)) != (a & b >> 31 != 0) ? a : b}
ee_min :: #force_inline proc "contextless" (a, b: u32) -> u32 {return (i32(a) <= i32(b)) != (a & b >> 31 != 0) ? a : b}

// a + b when a, b or the host sum r has exponent 255, so that one operand
// is 2^127 or more: the host sum of the halves with the exponent put back,
// +-FMAX from 2^129. An operand of exponent 0 or 1 halves to +-0, too
// small to move the sum; a nonzero sum is 2^104 or more, so a half-sum of
// exponent 0 is +-0, the sign as the host gives it, as fpu_slow's.
fpu_wide :: #force_inline proc "contextless" (ua, ub: u32) -> f32 {
	ha := ua & 0x7f800000 >= 0x01000000 ? ua - 0x00800000 : ua & 0x80000000
	hb := ub & 0x7f800000 >= 0x01000000 ? ub - 0x00800000 : ub & 0x80000000
	h := transmute(u32)(transmute(f32)ha + transmute(f32)hb)
	switch h & 0x7f800000 {
	case 0:          return transmute(f32)h
	case 0x7f800000: return transmute(f32)(h | FMAX)
	}
	return transmute(f32)(h + 0x00800000)
}

// An operand of exponent 0 with a nonzero mantissa or a host sum below
// 2^-126 goes to fpu_slow, the rest of the special cases to fpu_wide.
fpu_add :: #force_inline proc "contextless" (a, b: f32) -> f32 {
	r := a + b
	if !(fspecial(a) | fspecial(b) | fspecial(r)) {return r}
	ua, ub := transmute(u32)a, transmute(u32)b
	if max(ua & 0x7f800000, ub & 0x7f800000, transmute(u32)r & 0x7f800000) == 0x7f800000 {return fpu_wide(ua, ub)}
	return fpu_slow(.Add, a, b)
}

// a - b as a + -b, which rounds the same and gives the same zero.
fpu_sub :: #force_inline proc "contextless" (a, b: f32) -> f32 {
	r := a - b
	if !(fspecial(a) | fspecial(b) | fspecial(r)) {return r}
	ua, ub := transmute(u32)a, transmute(u32)b
	if max(ua & 0x7f800000, ub & 0x7f800000, transmute(u32)r & 0x7f800000) == 0x7f800000 {return fpu_wide(ua, ub ~ 0x80000000)}
	return fpu_slow(.Sub, a, b)
}

// The special cases inline, as fpu_slow gives them: an operand of exponent
// 0, or a host result below 2^-126, gives +-0; else the product with an
// operand of exponent 255, or that is a host infinity, is the product with
// that operand one exponent lower, the exponent put back, or +-FMAX from
// 2^129. With an operand of exponent 255 the product is 4 or more, and the
// other operand of exponent 255 a host infinity or NaN, so +-FMAX.
fpu_mul :: #force_inline proc "contextless" (a, b: f32) -> f32 {
	r := a * b
	if !(fspecial(a) | fspecial(b) | fspecial(r)) {return r}
	ua, ub := transmute(u32)a, transmute(u32)b
	sign := (ua ~ ub) & 0x80000000
	ea, eb := ua & 0x7f800000, ub & 0x7f800000
	if ea == 0 || eb == 0 || transmute(u32)r & 0x7f800000 == 0 {return transmute(f32)sign}
	if eb == 0x7f800000 {ua, ub = ub, ua}
	// The product is near 2^128 or more, so a is 1 or more and a / 2 a
	// host float.
	h := transmute(u32)(transmute(f32)(ua - 0x00800000) * transmute(f32)ub)
	return transmute(f32)(h & 0x7f800000 == 0x7f800000 ? sign | FMAX : h + 0x00800000)
}

// A zero divisor gives +-FMAX with the sign of a xor b.
fpu_div :: proc "contextless" (a, b: f32) -> f32 {
	ua, ub := transmute(u32)a, transmute(u32)b
	if ub & 0x7f800000 == 0 {return transmute(f32)(((ua ~ ub) & 0x80000000) | FMAX)}
	r := a / b
	return fspecial(a) | fspecial(b) | fspecial(r) ? fpu_slow(.Div, a, b) : r
}

// sqrt(|x|), never negative. For exponent 255 the root of |x| / 4, a host
// float, then the exponent one higher.
fpu_sqrt :: proc "contextless" (x: f32) -> f32 {
	u := transmute(u32)x & 0x7fffffff
	switch u & 0x7f800000 {
	case 0:          return 0
	case 0x7f800000: return transmute(f32)(transmute(u32)math.sqrt(transmute(f32)(u - 0x01000000)) + 0x00800000)
	}
	return from_f64(math.sqrt(abs(f64(x))))
}

// a / sqrt(|b|). The root is rounded to a float first, as on the hardware;
// a zero b gives +-FMAX with the sign of a alone.
fpu_rsqrt :: proc "contextless" (a, b: f32) -> f32 {
	if transmute(u32)b & 0x7f800000 == 0 {
		return transmute(f32)((transmute(u32)a & 0x80000000) | FMAX)
	}
	return fpu_div(a, fpu_sqrt(b))
}

// Order of EE floats for C.cond: sign and magnitude as a
// signed integer, every exponent-0 value 0.
fkey :: #force_inline proc "contextless" (x: f32) -> i32 {
	u := transmute(u32)x
	if u & 0x7f800000 == 0 {return 0}
	m := i32(u & 0x7fffffff)
	return u & 0x80000000 != 0 ? -m : m
}

fcond :: #force_inline proc(t: bool) {
	if t {state.fcr31 |= FCR31_C} else {state.fcr31 &~= FCR31_C}
}

// CVT.S.W rounds toward zero: an i32 with more than 24 significant bits
// loses its low bits (ps2autotests cpu/ee_fpu convert.expected: 7fffffff
// gives 4effffff, not 4f000000). The i32 is exact in an f64; with the low
// 29 of its 52 mantissa bits cleared it has at most 24 significant bits, so
// the f32 conversion is exact whatever the host rounding mode.
cvt_s :: #force_inline proc "contextless" (i: i32) -> f32 {
	return f32(transmute(f64)(transmute(u64)f64(i) & 0xffff_ffff_e000_0000))
}

cvt_w :: proc(x: f32) -> i32 {
	u := transmute(u32)x
	if u & 0x7f800000 >= 0x4f000000 { // |x| >= 2^31
		return u & 0x80000000 != 0 ? min(i32) : max(i32)
	}
	return i32(x)
}
