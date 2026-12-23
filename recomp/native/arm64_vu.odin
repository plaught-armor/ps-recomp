// arm64: the float work of a VU microprogram's function (recomp/vu), which
// runs with FPCR rounding toward zero and flushing denormals (Asm.round_zero,
// a64_fpcr): there fadd and fmul round, saturate and flush as the PS2's do,
// so what is left of its arithmetic is integer work on the operands.
//
// Such a function holds eight constants in v16-v23 (A64_Vu, func_begin's
// consts in this order), loaded at each entry and after each call. And any
// function with a pinned import may still have the value it stored in a
// 16-byte field of that import in v24-v31 (Vf_Cache): a load of one is then
// a register copy, which spares the wait for the store. The memory is always
// written, so nothing outside the code up to the next label or call depends
// on what the registers hold.
package native

@(private)
A64_Vu :: enum u32 {
	Max = 16, // the largest finite f32
	Nmax, // it with the sign set
	Abs, // the bits of a magnitude
	Exp, // the exponent field, so infinity too
	Cut_Lo, // a64_vu_add's shifts, bytes 0-31
	Cut_Hi,
	Sign,
	Bits, // 8, 4, 2, 1: vec_signs' bit of each lane
}
A64_VU_CONSTS :: 8

// FPCR as the host runs, 0, or in a round_zero function: RMode toward zero
// and FZ, which reads a denormal source as a zero of its sign too. A result
// is judged denormal before rounding, which is no difference: toward zero a
// result below 2^-126 is one that was.
@(private)
a64_fpcr :: proc(a: ^Asm, toward_zero: bool) {
	if !toward_zero {
		emit32(a, 0xd51b441f) // msr fpcr, xzr
		return
	}
	emit32(a, 0xd2a03810) // mov x16, #0x01c00000
	emit32(a, 0xd51b4410) // msr fpcr, x16
}

@(private)
a64_vu_consts :: proc(a: ^Asm) {
	base := u32(19 if a.lent[1] == "" else LENT + 1)
	for n in 0 ..< a.kregs {emit32(a, 0x3dc00000 | a.kreg[n] / 16 << 10 | base << 5 | u32(16 + n))} // ldr q, [base, off]
}

// arm64: for the code up to a64_lend_end, a VU macro op in an EE function that
// calls nothing, the addresses of the imports vf and (not "") k in registers,
// and k's fields at consts in v16 up, as a round_zero function's.
a64_lend :: proc(a: ^Asm, vf, k: string, consts: []u32) {
	assert(a.arch == .Arm64 && a.kregs == 0 && a.pin == "" && a.lent == {}, "native: a64_lend")
	names := [2]string{vf, k}
	for s, n in names {
		if s != "" {imp_reg(a, LENT + u32(n), s)}
	}
	a.lent = names
	copy(a.kreg[:], consts)
	a.kregs = len(consts)
	a64_vu_consts(a)
}

a64_lend_end :: proc(a: ^Asm) {
	a.lent = {}
	a.kregs = 0
}

@(private = "file")
v3 :: proc(a: ^Asm, op: u32, d, n, m: u32) {
	emit32(a, op | m << 16 | n << 5 | d)
}
// .4s and .16b forms: op vd, vn, vm
@(private = "file")
SMIN, UMIN, SMAX, UMAX :: 0x4ea06c00, 0x6ea06c00, 0x4ea06400, 0x6ea06400
@(private = "file")
AND, BIC, ORR, EOR, BIT :: 0x4e201c00, 0x4e601c00, 0x4ea01c00, 0x6e201c00, 0x6ea01c00
@(private = "file")
FADD, FMUL, ADD, CMEQ, CMGT, CMGE, UQSUB, SSHL :: 0x4e20d400, 0x6e20dc00, 0x4ea08400, 0x6ea08c00, 0x4ea03400, 0x4ea03c00, 0x6ea02c00, 0x4ea04400
// op vd, vn
@(private = "file")
FABS, UMAXV, ADDV :: 0x4ea0f800, 0x6eb0a800, 0x4eb1b800

@(private = "file")
ushr :: proc(a: ^Asm, d, n, by: u32) {emit32(a, 0x6f000400 | (64 - by) << 16 | n << 5 | d)}
// d = all ones in each lane of n with its sign set
@(private = "file")
negative :: proc(a: ^Asm, d, n: u32) {emit32(a, 0x4ea0a800 | n << 5 | d)} // cmlt .4s, #0
@(private = "file")
to_gpr :: proc(a: ^Asm, r: Reg, v: u32) {emit32(a, 0x1e260000 | v << 5 | A64_REG[r])} // fmov w, s
@(private = "file")
from_gpr :: proc(a: ^Asm, v: u32, r: Reg) {emit32(a, 0x1e270000 | A64_REG[r] << 5 | v)} // fmov s, w

// Whether the vu_ procedures below that say so apply: arm64 in a round_zero
// function outside every near region.
vu_arm :: proc(a: ^Asm) -> bool {return a.arch == .Arm64 && a.round_zero && a.near == 0}

// Whether v16-v23 hold A64_Vu: in a round_zero function, its near regions too,
// and between a64_lend, given them, and its end.
vu_consts :: proc(a: ^Asm) -> bool {return a.arch == .Arm64 && a.kregs == A64_VU_CONSTS}

// v's infinite and NaN lanes = the largest finite value of their sign
// (vu_consts). Its denormal ones stay, as what reads them flushes them in a
// round_zero function.
vu_clamp :: proc(a: ^Asm, v: Vreg) {
	assert(vu_consts(a), "native: vu_clamp")
	r := u32(v)
	v3(a, SMIN, r, r, u32(A64_Vu.Max)) // a positive lane; a negative one is below it
	v3(a, UMIN, r, r, u32(A64_Vu.Nmax)) // a negative one; as unsigned a positive one is below it
}

// vu_clamp, with the denormal lanes to zeros of their sign. Loses t.
vu_clamp_flush :: proc(a: ^Asm, v, t: Vreg) {
	vu_clamp(a, v)
	v3(a, 0x4ea08c00, u32(t), u32(v), u32(A64_Vu.Exp)) // cmtst .4s
	v3(a, ORR, u32(t), u32(t), u32(A64_Vu.Sign))
	v3(a, AND, u32(v), u32(v), u32(t))
}

// V0 = V0 * V1 as recomp/vu ps2_mul, with the host rounding to nearest
// (vu_consts): in f64 lanes, exact, less the low 29 bits (the state field
// mask29). To f32 those that fit are exact, and fcvtxn, to odd, leaves one
// past the largest finite value at that and one below 2^-126 a denormal. For
// an add to take next (sum) the first is infinite and the second a zero.
// Uses V2-V4 and loses V1.
vu_mul_near :: proc(a: ^Asm, mask29: u32, sum: bool) {
	assert(vu_consts(a) && !vu_arm(a), "native: vu_mul_near")
	widen(a)
	v3(a, 0x6e60dc00, 2, 2, 3) // fmul .2d
	v3(a, 0x6e60dc00, 3, 0, 1)
	narrow(a, mask29)
	if !sum {return}
	emit32(a, 0x0e616800 | 2 << 5 | 1) // fcvtn v1.2s, v2.2d
	emit32(a, 0x4e616800 | 3 << 5 | 1) // fcvtn2 v1.4s, v3.2d
	v3(a, AND, 2, 1, u32(A64_Vu.Exp))
	v3(a, CMEQ, 2, 2, u32(A64_Vu.Exp))
	v3(a, BIT, 0, 1, 2)
	v3(a, 0x4ea08c00, 2, 0, u32(A64_Vu.Exp)) // cmtst .4s
	v3(a, ORR, 2, 2, u32(A64_Vu.Sign))
	v3(a, AND, 0, 0, 2)
}

// V2 and V3 = lanes 0-1 of V0 and V1 as f64, V0 and V1 = lanes 2-3.
@(private = "file")
widen :: proc(a: ^Asm) {
	emit32(a, 0x0e617800 | 0 << 5 | 2) // fcvtl v2.2d, v0.2s
	emit32(a, 0x0e617800 | 1 << 5 | 3)
	emit32(a, 0x4e617800 | 0 << 5 | 0) // fcvtl2 v0.2d, v0.4s
	emit32(a, 0x4e617800 | 1 << 5 | 1)
}

// V0 = V2 (lanes 0-1) and V3 toward zero to 24 bits, as f32 to odd.
@(private = "file")
narrow :: proc(a: ^Asm, mask29: u32) {
	vec_load(a, .V4, mask29, VU_K)
	v3(a, AND, 2, 2, 4)
	v3(a, AND, 3, 3, 4)
	emit32(a, 0x2e616800 | 2 << 5 | 0) // fcvtxn v0.2s, v2.2d
	emit32(a, 0x6e616800 | 3 << 5 | 0) // fcvtxn2 v0.4s, v3.2d
}

@(private = "file")
VU_K :: "vu.k" // the import of the constants (recomp/vu)

// V0 = V0 + V1 as recomp/vu ps2_add, with the host rounding to nearest
// (vu_consts): vu_add's cut, after which the sum has 25 bits at most and is
// exact in f64, then as vu_mul_near's. Uses V2-V4 and loses V1.
vu_add_near :: proc(a: ^Asm, mask29: u32) {
	assert(vu_consts(a) && !vu_arm(a), "native: vu_add_near")
	add_cut(a)
	widen(a)
	v3(a, 0x4e60d400, 2, 2, 3) // fadd .2d
	v3(a, 0x4e60d400, 3, 0, 1)
	narrow(a, mask29)
}

// V0 = V0 + V1 as recomp/vu ps2_add (vu_arm): add_cut, then the sum toward
// zero. Uses V0-V4.
vu_add :: proc(a: ^Asm) {
	assert(vu_arm(a), "native: vu_add")
	add_cut(a)
	v3(a, FADD, 0, 0, 1)
}

// Of V0 and V1 the operand of the smaller exponent field cut to the larger's
// last mantissa bit. d, how far x's field is below the other's, picks x's mask: its top
// 32 - d bits up to 23, and past that the sign alone. The mask is the sign
// bit spread down by 31 - d, or by 0: tbl gives that shift, and 0 for a d
// past its bytes. Uses V2-V4.
@(private = "file")
add_cut :: proc(a: ^Asm) {
	tbl :: proc(a: ^Asm, d, m: u32) {emit32(a, 0x4e002000 | m << 16 | u32(A64_Vu.Cut_Lo) << 5 | d)} // tbl .16b, two registers
	v3(a, AND, 2, 0, u32(A64_Vu.Exp))
	v3(a, AND, 3, 1, u32(A64_Vu.Exp))
	v3(a, UQSUB, 4, 3, 2)
	v3(a, UQSUB, 2, 2, 3)
	ushr(a, 4, 4, 23)
	ushr(a, 2, 2, 23)
	tbl(a, 4, 4)
	tbl(a, 2, 2)
	v3(a, SSHL, 4, u32(A64_Vu.Sign), 4)
	v3(a, SSHL, 2, u32(A64_Vu.Sign), 2)
	v3(a, AND, 0, 0, 4)
	v3(a, AND, 1, 1, 2)
}

// C = nonzero where a lane of v that mask keeps is not zero: a lane mask in
// the state at that offset, or max(u32) for all four. Loses v and tmp.
@(private = "file")
any_lane :: proc(a: ^Asm, v, tmp: Vreg, mask: u32) {
	r := u32(v)
	if mask != max(u32) {
		a64_vec_ldst(a, tmp, mask, false)
		v3(a, AND, r, r, u32(tmp))
	}
	emit32(a, UMAXV | r << 5 | r)
	to_gpr(a, .C, r)
}

// V0 = V0 * V1 toward zero (vu_arm), as the product an add takes next:
// infinite where the PS2's is past the largest finite value, in the lanes
// mask keeps (any_lane). C is nonzero where the rare path ran, which makes
// them so. The operands are not clamped, for the rare path does that too.
// Uses V2-V4.
vu_product :: proc(a: ^Asm, mask: u32) {
	assert(vu_arm(a), "native: vu_product")
	a64_vec_copy(a, .V2, .V0)
	v3(a, FMUL, 0, 0, 1)
	// Toward zero a product past the largest finite value is that value, and
	// so is one that only rounds to it: far tells them apart. An infinite or
	// NaN operand gives a product with exponent 255, above it as an integer:
	// far clamps the operands.
	v3(a, AND, 3, 0, u32(A64_Vu.Abs))
	v3(a, CMGE, 3, 3, u32(A64_Vu.Max))
	any_lane(a, .V3, .V4, mask)
	far, done := out_of_line(a, proc(a: ^Asm) {
		vu_clamp(a, .V2)
		vu_clamp(a, .V1)
		v3(a, FMUL, 0, 2, 1)
		// Half the product is at or past 2^127 just where the whole is at or
		// past 2^128.
		emit32(a, 0x4f03f400 | 3) // fmov v3.4s, #0.5
		v3(a, FMUL, 3, 3, 2)
		v3(a, FMUL, 3, 3, 1)
		v3(a, AND, 3, 3, u32(A64_Vu.Abs))
		emit32(a, 0x4f0367e0 | 4) // movi v4.4s, #0x7f, lsl #24
		v3(a, CMGE, 3, 3, 4)
		v3(a, AND, 4, 0, u32(A64_Vu.Sign))
		v3(a, ORR, 4, 4, u32(A64_Vu.Exp))
		v3(a, BIT, 0, 4, 3)
	})
	br_zero(a, .C, far, nonzero = true)
	bind_keep(a, done)
}

// arm64: V0 = the larger (max) or smaller of each lane of V0 and V1, by sign
// and magnitude, whatever the bits: as signed integers, and the other way
// round where both are negative. Uses V3 and V4.
vu_minmax :: proc(a: ^Asm, max: bool) {
	v3(a, AND, 4, 0, 1)
	v3(a, UMIN if max else UMAX, 3, 0, 1)
	v3(a, SMAX if max else SMIN, 0, 0, 1)
	negative(a, 4, 4)
	v3(a, BIT, 0, 3, 4)
}

// arm64: V0 = the i32 lanes of V1 over 2^n as f32, rounded to nearest. In a
// round_zero function toward zero, which is the same where every lane mask
// keeps (any_lane) comes back as it was. Uses C and V2-V3.
vu_itof :: proc(a: ^Asm, n: u32, mask: u32) {
	itof :: proc(a: ^Asm, n: u32) {
		emit32(a, (0x4e21d800 if n == 0 else 0x4f00e400 | (64 - n) << 16) | 1 << 5) // scvtf v0.4s, v1.4s, #n
	}
	itof(a, n)
	if !vu_arm(a) {return}
	emit32(a, (0x4ea1b800 if n == 0 else 0x4f00fc00 | (64 - n) << 16) | 2) // fcvtzs v2.4s, v0.4s, #n
	v3(a, EOR, 2, 2, 1)
	any_lane(a, .V2, .V3, mask)
	far, done := out_of_line(a, proc(a: ^Asm) {
		near_begin(a)
		itof(a, a.cold_arg)
		near_end(a)
	}, n)
	br_zero(a, .C, far, nonzero = true)
	bind_keep(a, done)
}

// arm64: V0 = the f32 lanes of V1 times 2^n as i32, toward zero, one out of
// range or not finite as the largest of its sign: fcvtzs saturates, and gives
// 0 only for a NaN, which the clamp takes away. max and nmax: the state
// fields of A64_Vu.Max and Nmax. Loses V1 and uses V2.
vu_ftoi :: proc(a: ^Asm, n: u32, max, nmax: u32) {
	if vu_consts(a) {
		vu_clamp(a, .V1)
	} else {
		a64_vec_ldst(a, .V2, max, false)
		v3(a, SMIN, 1, 1, 2)
		a64_vec_ldst(a, .V2, nmax, false)
		v3(a, UMIN, 1, 1, 2)
	}
	emit32(a, (0x4ea1b800 if n == 0 else 0x4f00fc00 | (64 - n) << 16) | 1 << 5) // fcvtzs v0.4s, v1.4s, #n
}

// arm64: A = the bits VCLIP shifts into clip: lane k of V0 (x, y, z) against
// the magnitude of every lane of V1, 1 << 2k where above it and 2 << 2k where
// below its negative. None for a NaN: a NaN V1 is above every other
// magnitude, and a NaN lane of V0 is left out. exp and weights: the state
// fields of infinity and of {1, 4, 16, 0}. Loses V1 and uses V2-V4.
vu_clip :: proc(a: ^Asm, exp, weights: u32) {
	emit32(a, FABS | 0 << 5 | 2)
	emit32(a, FABS | 1 << 5 | 1)
	vec_load(a, .V4, exp, VU_K)
	v3(a, CMGT, 3, 2, 1)
	v3(a, CMGT, 4, 2, 4)
	v3(a, BIC, 3, 3, 4)
	negative(a, 4, 0)
	vec_load(a, .V0, weights, VU_K)
	v3(a, AND, 4, 4, 0)
	v3(a, ADD, 0, 0, 4)
	v3(a, AND, 0, 0, 3)
	emit32(a, ADDV | 0 << 5 | 0)
	to_gpr(a, .A, 0)
}

// vec_signs with its constant in a register: false without. Loses v.
@(private)
a64_vu_signs :: proc(a: ^Asm, dst: Reg, v: Vreg) -> bool {
	if a.kregs == 0 {return false}
	r := u32(v)
	negative(a, r, r)
	v3(a, AND, r, r, u32(A64_Vu.Bits))
	emit32(a, ADDV | r << 5 | r)
	to_gpr(a, dst, r)
	return true
}

// A = the PS2's A / B (key 0x38), sqrt(|B|) (0x39) or A / sqrt(|B|) (0x3a) of
// the bits in A and B, as recomp/vu quotient (vu_arm), rounded to nearest: in
// f64, truncated to 53 bits, then half a last f32 bit added and truncated
// again. The f64 quotient or root of f32 values is never an f32 midpoint, so
// that rounds as fdiv and fsqrt do; past the largest finite value it is that
// value and below 2^-126 a zero, as the clamp makes them, but for one quotient
// there. Uses C, V0 and V1.
vu_quotient :: proc(a: ^Asm, key: u32) {
	assert(vu_arm(a), "native: vu_quotient")
	// v, one f64, as f32.
	round :: proc(a: ^Asm, v: u32) {
		emit32(a, 0x9e660000 | v << 5 | 16) // fmov x16, d
		emit32(a, 0xd2a20000 | 12) // mov x12, #0x10000000
		emit32(a, 0x8b0c0210) // add x16, x16, x12
		emit32(a, 0x9e670000 | 16 << 5 | v) // fmov d, x16
		emit32(a, 0x1e624000 | v << 5 | v) // fcvt s, d
	}
	widen :: proc(a: ^Asm, v: u32) {emit32(a, 0x1e22c000 | v << 5 | v)} // fcvt d, s
	far, done: Label
	if key != 0x39 {
		// A divisor of exponent 0 gives the largest, with the sign of A ^ B, or
		// of A.
		mov(a, .C, .B)
		alu_imm(a, .And, .C, 0x7f800000)
		far, done = out_of_line(a, proc(a: ^Asm) {
			if a.cold_arg == 0x38 {alu(a, .Xor, .A, .B)}
			alu_imm(a, .And, .A, 0x80000000)
			alu_imm(a, .Or, .A, 0x7f7fffff)
		}, key)
		br_zero(a, .C, far)
	}
	from_gpr(a, 1, .B)
	if key != 0x38 {emit32(a, FABS | 1 << 5 | 1)}
	vu_clamp(a, .V1)
	widen(a, 1)
	if key != 0x38 {
		emit32(a, 0x1e61c000 | 1 << 5 | 1) // fsqrt d1, d1
		round(a, 1)
	}
	if key == 0x39 {
		to_gpr(a, .A, 1)
		return
	}
	if key == 0x3a {widen(a, 1)}
	from_gpr(a, 0, .A)
	vu_clamp(a, .V0)
	widen(a, 0)
	emit32(a, 0x1e611800) // fdiv d0, d0, d1
	round(a, 0)
	to_gpr(a, .A, 0)
	bind_keep(a, done)
	// Below 2^-126 the host rounds at a coarser step, whose one tie with
	// 2^-126 is 2^-126 - 2^-150 (a divisor that is a power of two): that
	// goes up to it. x16 is that and the half added.
	emit32(a, 0x531f7800 | A64_REG[.A] << 5 | A64_REG[.C]) // lsl wC, wA, #1
	tiny, back := out_of_line(a, proc(a: ^Asm) {
		emit32(a, 0xd2a00000 | 0xf000 << 5 | 12) // movz x12, #0xf000, lsl #16
		emit32(a, 0xf2c00000 | 0xffff << 5 | 12) // movk x12, #0xffff, lsl #32
		emit32(a, 0xf2e00000 | 0x380f << 5 | 12) // movk x12, #0x380f, lsl #48
		emit32(a, 0xd37ff800 | 16 << 5 | 13) // lsl x13, x16, #1
		emit32(a, 0xeb0c05bf) // cmp x13, x12, lsl #1
		emit32(a, 0x1a9f07e0 | (0x0 ~ 1) << 12 | A64_REG[.C]) // cset wC, eq
		alu_imm(a, .Shl, .C, 23)
		alu(a, .Or, .A, .C)
	})
	br_zero(a, .C, tiny)
	bind_keep(a, back)
}

// arm64: V0 = its own lanes where dest (lane 0 in bit 3) is set, V1's in the
// others. Loses V1.
vu_merge :: proc(a: ^Asm, dest: u32) {
	n := 0
	for k in u32(0) ..< 4 {n += int(dest >> (3 - k) & 1)}
	keep, other := u32(0), u32(1)
	if n <= 2 {keep, other = 1, 0} // V0's lanes into V1
	switch dest {
	case 0b1100, 0b0011:
		k := u32(dest == 0b0011)
		emit32(a, 0x6e000400 | (k << 4 | 8) << 16 | k << 14 | other << 5 | keep) // ins v.d[k], v.d[k]
	case:
		for k in u32(0) ..< 4 {
			if (dest >> (3 - k) & 1 != 0) != (n <= 2) {continue}
			emit32(a, 0x6e000400 | (k << 3 | 4) << 16 | k << 13 | other << 5 | keep) // ins v.s[k], v.s[k]
		}
	}
	if keep != 0 {a64_vec_copy(a, .V0, .V1)}
}

// ---------------------------------------------------------------- stored fields

@(private)
VF_REGS :: 8 // v24-v31
@(private)
Vf_Cache :: struct {
	off:  [VF_REGS]u32, // 1 + the offset of the pinned import's field each holds, 0: none
	next: u32, // the one to lose next
}

// The register that holds the field at off of the pinned import, or -1.
@(private)
a64_vf_find :: proc(a: ^Asm, off: u32) -> int {
	for o, n in a.vf.off {if o == off &~ 15 + 1 {return 24 + n}}
	return -1
}

// The field at off was stored from register v, or (nil) some of its bytes
// were from elsewhere.
@(private)
a64_vf_stored :: proc(a: ^Asm, off: u32, v: Maybe(Vreg)) {
	n := a64_vf_find(a, off) - 24
	r, whole := v.?
	if !whole {
		if n >= 0 {a.vf.off[n] = 0}
		return
	}
	if n < 0 {
		n = int(a.vf.next)
		a.vf.next = (a.vf.next + 1) % VF_REGS
	}
	a.vf.off[n] = off + 1
	a64_vec_copy(a, Vreg(24 + n), r)
}

// The registers of c loaded again, after a rare path that called out.
@(private)
a64_vf_reload :: proc(a: ^Asm, c: Vf_Cache) {
	for o, n in c.off {
		if o != 0 {emit32(a, 0x3dc00000 | (o - 1) / 16 << 10 | 23 << 5 | u32(24 + n))} // ldr q, [x23, off]
	}
}
