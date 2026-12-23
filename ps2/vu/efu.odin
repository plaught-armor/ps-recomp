// The EFU: VU1's elementary functions, as the console computes them. They
// are rare and slow there too, so every backend calls vu_efu for all of them.
//
// Sums are cpu.exact_add's and products cpu.exact_mul's, with exponent 255 an
// ordinary large number, in P too. That gives ps2autotests vu/lower/efu's
// ESADD, ERSADD and ESIN to the bit and nearly all of the others; where a
// result is one unit of the last place off, the order or rounding of the
// hardware's steps is not known.
package ps2_vu

import "core:math"
import cpu "ps:ps2/cpu"

// The value d rounded to the nearest 24-bit mantissa, as an EE float.
@(private = "file")
near_ee :: proc "contextless" (d: f64) -> f32 {
	return cpu.rtz_ee(transmute(f64)(transmute(u64)d + 1 << 28))
}

@(private = "file")
root :: proc "contextless" (x: f32) -> f32 {return near_ee(math.sqrt(abs(cpu.to_f64(x))))}

// a / b, the largest value of the signs' product for a zero b.
@(private = "file")
div :: proc "contextless" (a, b: f32) -> f64 {
	if transmute(u32)b & 0x7f800000 == 0 {
		return (transmute(u32)a ~ transmute(u32)b) >> 31 != 0 ? -EFU_MAX : EFU_MAX
	}
	return cpu.to_f64(a) / cpu.to_f64(b)
}
@(private = "file")
EFU_MAX :: 0h4810000000000000 // 2^130, past the largest EE float

// P of EFU op `key` (0x70 to 0x7e, not WAITP) of a register's words s; fsf
// the lane of an op of one.
//
// The sine, the arctangent and exp(-x) are the series and coefficients the
// VU User's Manual gives. They are far from the functions outside the ranges
// the manual allows, as on the console.
vu_efu :: proc "contextless" (key: u32, s: [4]u32, fsf: u32) -> f32 {
	ATAN :: [8]f32{0.999999344348907, -0.333298563957214, 0.199465364217758, -0.139085337519646, 0.096420042216778, -0.055909886956215, 0.021861229091883, -0.004054057877511}
	SIN :: [5]f32{1, -0.166666567325592, 0.008333025500178, -0.000198074136279, 0.000002601886990}
	EXP :: [6]f32{0.249998688697815, 0.031257584691048, 0.002591371303424, 0.000171562001924, 0.000005430199963, 0.000000690600018}
	add, mul :: cpu.exact_add, cpu.exact_mul
	neg :: proc "contextless" (a: f32) -> f32 {return transmute(f32)(transmute(u32)a ~ 0x80000000)}
	// (n - d) / (n + d), the arctangent's argument about pi / 4, then the
	// series: a coefficient times x, x * x^2, ... first to last.
	atan :: proc "contextless" (n, d: f32) -> f32 {
		y := near_ee(div(add(n, neg(d)), add(n, d)))
		c := ATAN
		p, step := y, mul(y, y)
		t := mul(c[0], p)
		for k in 1 ..< len(c) {
			p = mul(p, step)
			t = add(t, mul(c[k], p))
		}
		return add(t, 0h3f490fda) // pi / 4, cut
	}
	v := transmute([4]f32)s
	x := v[fsf & 3]
	squares := key <= 0x73 ? add(add(mul(v.x, v.x), mul(v.y, v.y)), mul(v.z, v.z)) : 0
	switch key {
	case 0x70: return squares // ESADD
	case 0x71: return near_ee(div(1, squares)) // ERSADD
	case 0x72: return root(squares) // ELENG
	case 0x73: return cpu.rtz_ee(div(1, root(squares))) // ERLENG
	case 0x74: return atan(v.y, v.x) // EATANxy
	case 0x75: return atan(v.z, v.x) // EATANxz
	case 0x76: return add(add(add(v.x, v.y), v.z), v.w) // ESUM
	case 0x78: return root(x) // ESQRT
	case 0x79: return cpu.rtz_ee(div(1, root(x))) // ERSQRT
	case 0x7a: return near_ee(div(1, x)) // ERCPR
	case 0x7c: // ESIN
		c := SIN
		p, step := x, mul(x, x)
		t := x
		for k in 1 ..< len(c) {
			p = mul(p, step)
			t = add(t, mul(p, c[k]))
		}
		return t
	case 0x7d: return atan(x, 1) // EATAN
	case 0x7e: // EEXP: 1 / (1 + the series)^4
		c := EXP
		p := x
		t := mul(c[0], p)
		for k in 1 ..< len(c) {
			p = mul(p, x)
			t = add(t, mul(c[k], p))
		}
		t = add(t, 1)
		t = mul(t, t)
		return near_ee(div(1, mul(t, t)))
	}
	return 0
}
