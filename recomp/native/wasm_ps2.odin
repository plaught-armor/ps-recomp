// The PS2's float rules as SIMD128 sequences, for the VU code recomp/vu
// writes on wasm32 (every ps2_* here is wasm32 only, called behind an
// arch test). WebAssembly has one float rounding, to nearest, with
// denormals kept, so ps2_add and ps2_mul put right what the host's
// add and multiply round away from zero by an integer test of the bits
// below the last mantissa bit, with no f64 lanes and no saved mode. They
// give ps2/vu ps2_add's and ps2_mul's bits (tests/vu_round).
//
// Each op reads its constants from locals the function sets at its start
// (wa_const): a local.get is two bytes where a v128.const is eighteen, and
// an engine keeps the ones a loop reads in registers.
package native

@(private)
Wasm_Const :: enum u8 {
	Exp, // the exponent field
	Sign,
	Abs,
	Max, // the largest finite value
	Inf,
	Frac, // the mantissa field, also the largest denormal
	Hide, // the mantissa's hidden bit, also the least normal
	Zero,
	Spread, // swizzle: each lane's byte 0 to its bytes 0-2, 0 to byte 3
	Byte, // what each byte's shift count is less than the lane's
	Bit, // swizzle: 1 << n for a byte n below 8, else 0
	Rebias, // the f64 bias less the f32 one, at bit 23
	Tiny, // the high word of an f64 just below 2^-126
}

@(private, rodata)
WASM_CONST := [Wasm_Const][4]u32 {
	.Exp    = {0x7f800000, 0x7f800000, 0x7f800000, 0x7f800000},
	.Sign   = {0x80000000, 0x80000000, 0x80000000, 0x80000000},
	.Abs    = {0x7fffffff, 0x7fffffff, 0x7fffffff, 0x7fffffff},
	.Max    = {0x7f7fffff, 0x7f7fffff, 0x7f7fffff, 0x7f7fffff},
	.Inf    = {0x7f800000, 0x7f800000, 0x7f800000, 0x7f800000},
	.Frac   = {0x007fffff, 0x007fffff, 0x007fffff, 0x007fffff},
	.Hide   = {0x00800000, 0x00800000, 0x00800000, 0x00800000},
	.Zero   = {0, 0, 0, 0},
	.Spread = {0x80000000, 0x80040404, 0x80080808, 0x800c0c0c},
	.Byte   = {0x80100800, 0x80100800, 0x80100800, 0x80100800},
	.Bit    = {0x08040201, 0x80402010, 0, 0},
	.Rebias = {0xc0000000, 0xc0000000, 0xc0000000, 0xc0000000},
	.Tiny   = {0x380fffff, 0x380fffff, 0x380fffff, 0x380fffff},
}

@(private = "file")
V_CONST, V_SWIZZLE, V_ANY :: 0x0c, 0x0e, 0x53
@(private = "file")
V_I8_BITMASK, V_I8_SUB :: 0x64, 0x71
@(private = "file")
V_NEG, V_ABS, V_SHL, V_SAR, V_SHR :: 0xa1, 0xa0, 0xab, 0xac, 0xad
@(private = "file")
V_GT, V_EQ, V_MUL, V_MIN_S, V_MIN_U :: 0x3b, 0x37, 0xb5, 0xb6, 0xb7
@(private = "file")
V_FADD, V_FSUB, V_FMUL, V_SHL64 :: 0xe4, 0xe5, 0xe6, 0xcb

// The float ops a function can call a routine for (Asm.shared_math), each
// of type (a, b: v128) -> v128: 12 bytes a site in place of 100 to 150, for
// a program so long that an engine would compile it late or badly.
@(private)
Wasm_Math :: enum u8 {
	Add,
	Add_Product, // ps2_add with product
	Mul,
	Product, // ps2_mul with product
}

// V0 = V0 op V1, inline or by its routine.
@(private = "file")
math :: proc(a: ^Asm, op: Wasm_Math) {
	w := &a.wa
	if !w.shared_math {
		math_at(a, L_V, op)
		return
	}
	if op not_in w.math_used {
		w.math_used += {op}
		w.math[op] = new_label(a)
	}
	wa_get(a, L_V)
	wa_get(a, L_V + 1)
	wa_call_label(a, w.math[op])
	wa_set(a, L_V)
}

// op on the locals v0 and v0 + 1, with the three past them.
@(private = "file")
math_at :: proc(a: ^Asm, v0: int, op: Wasm_Math) {
	switch op {
	case .Add, .Add_Product: add_at(a, v0, op == .Add_Product)
	case .Mul, .Product: mul_at(a, v0, op == .Product)
	}
}

// The body of op's routine: parameters 0 and 1, locals 2 to 4.
@(private)
wa_emit_math :: proc(a: ^Asm, op: Wasm_Math) {
	a.wa.routine = true
	math_at(a, 0, op)
	wa_get(a, 0)
	a.wa.routine = false
}

@(private = "file")
wa_const_lit :: proc(body: ^[dynamic]u8, c: Wasm_Const) {
	append(body, 0xfd, V_CONST)
	for x in WASM_CONST[c] {append(body, u8(x), u8(x >> 8), u8(x >> 16), u8(x >> 24))}
}

// Push constant c.
@(private = "file")
wa_const :: proc(a: ^Asm, c: Wasm_Const) {
	w := &a.wa
	if w.routine {
		wa_const_lit(&a.code, c)
		return
	}
	if c not_in w.consts {
		w.consts += {c}
		w.const_at[c] = wa_new_local(a, V128)
	}
	wa_get(a, w.const_at[c])
}

// The code that sets the open function's constants, at its start.
@(private)
wa_const_init :: proc(w: ^Wasm, body: ^[dynamic]u8) {
	for c in Wasm_Const {
		if c not_in w.consts {continue}
		wa_const_lit(body, c)
		append(body, 0x21)
		wa_uleb(body, u64(w.const_at[c]))
	}
}

// Push x's bits under constant c.
@(private = "file")
wa_and :: proc(a: ^Asm, x: int, c: Wasm_Const) {
	wa_get(a, x)
	wa_const(a, c)
	wa_simd(a, V_AND)
}

@(private = "file")
wa_vshift :: proc(a: ^Asm, op, n: u32) {
	wa_i32(a, n)
	wa_simd(a, op)
}

// Push the lanes of magnitude local m that are normal, 0 in the others: a
// magnitude one below 0 counts as less than the least normal too.
@(private = "file")
ps2_flush :: proc(a: ^Asm, m: int) {
	wa_get(a, m)
	wa_get(a, m)
	wa_const(a, .Frac)
	wa_simd(a, V_GT)
	wa_simd(a, V_AND)
}

// x's lanes clamped as cpu.fclamp: infinite or NaN to the largest finite
// value of its sign, a denormal to a zero of its sign.
ps2_clamp :: proc(a: ^Asm, x: Vreg) {ps2_clamp_at(a, wa_vreg(x), L_VT)}

@(private = "file")
ps2_clamp_at :: proc(a: ^Asm, v, vt: int) {
	wa_and(a, v, .Abs)
	wa_const(a, .Max)
	wa_simd(a, V_MIN_S)
	wa_set(a, vt)
	ps2_flush(a, vt)
	wa_and(a, v, .Sign)
	wa_simd(a, V_OR)
	wa_set(a, v)
}

// V0 = V0 + V1 as ps2/vu ps2_add, clamped. The operands are clamped,
// except that V0 can be infinite with product, which costs two more ops.
// Uses V1-V4.
//
// big and small by exponent field, d the fields' difference; small loses
// its low d bits, all of them from d 24 on, by a mask of -(1 << d), which
// is 0 there: 1 << d is made a byte at a time by a swizzle of d less 0, 8
// and 16. Then r = big + small to nearest, and r - big is exact
// (Fast2Sum). Of opposite signs the cut sum is a multiple of big's last
// bit no larger than big, so r is exact and r - big is small, bit for bit
// but for a zero's sign. Of the same sign r - big has small's sign, and
// is above it in magnitude, so as an integer, just where r was rounded
// up: r's bits less one are the sum rounded toward zero there, also where
// r is infinite. For small -0 and r - big +0 the difference is the least
// i32, not above 0.
ps2_add :: proc(a: ^Asm, product := false) {
	math(a, .Add_Product if product else .Add)
}

@(private = "file")
add_at :: proc(a: ^Asm, v0: int, product: bool) {
	v1, v2, v3, v4 := v0 + 1, v0 + 2, v0 + 3, v0 + 4
	wa_and(a, v0, .Exp)
	wa_and(a, v1, .Exp)
	wa_simd(a, V_I32_SUB)
	wa_set(a, v2) // the field difference, signed
	wa_get(a, v0)
	wa_get(a, v1)
	wa_simd(a, V_XOR)
	wa_get(a, v2)
	wa_vshift(a, V_SAR, 31)
	wa_simd(a, V_AND)
	wa_set(a, v3)
	wa_get(a, v0)
	wa_get(a, v3)
	wa_simd(a, V_XOR)
	wa_set(a, v4) // big
	wa_get(a, v1)
	wa_get(a, v3)
	wa_simd(a, V_XOR)
	wa_const(a, .Bit)
	wa_get(a, v2)
	wa_simd(a, V_ABS)
	wa_vshift(a, V_SHR, 23)
	wa_const(a, .Spread)
	wa_simd(a, V_SWIZZLE)
	wa_const(a, .Byte)
	wa_simd(a, V_I8_SUB)
	wa_simd(a, V_SWIZZLE)
	wa_simd(a, V_NEG)
	wa_simd(a, V_AND)
	wa_set(a, v1) // small, cut
	wa_get(a, v4)
	wa_get(a, v1)
	wa_simd(a, V_FADD)
	wa_set(a, v0)
	wa_get(a, v0)
	wa_get(a, v0)
	wa_get(a, v4)
	wa_simd(a, V_FSUB)
	wa_get(a, v1)
	wa_simd(a, V_I32_SUB)
	wa_const(a, .Zero)
	wa_simd(a, V_GT)
	wa_simd(a, V_I32_ADD)
	wa_set(a, v0)
	if product {
		// r is infinite or the largest where V0 was infinite.
		ps2_clamp_at(a, v0, v1)
		return
	}
	// Finite: only the denormals go, to a zero of their sign.
	wa_get(a, v0)
	wa_and(a, v0, .Abs)
	wa_const(a, .Frac)
	wa_simd(a, V_GT)
	wa_const(a, .Sign)
	wa_simd(a, V_OR)
	wa_simd(a, V_AND)
	wa_set(a, v0)
}

// V0 = V0 * V1 as ps2/vu ps2_mul, clamped, or with product, for an add,
// infinite where the exact product rounds toward zero past the largest
// finite value. The operands are clamped. Uses V1-V4.
//
// r = V0 * V1 to nearest. The mantissas' product P (48 bits) less r's
// mantissa times 2^23 or 2^24 is the exact rounding error, below 2^25 in
// magnitude, so its low 32 bits, from a 32-bit multiply, have its sign:
// where it is negative r was rounded up, and r's bits less one are the
// product rounded toward zero. It is 2^24 just where P is 2^47 or more or
// rounds to it, which is where r's fraction is below V0's: from 1 to 2,
// the other mantissa makes the product at least V0's, and halved, less.
// An infinite r of a finite product steps to the largest finite value,
// and the least normal to a denormal, which is flushed as every r below it
// is, also a zero stepped to -1. r infinite has no mantissa of its own, so
// with product its lanes come from the far routine (wa_emit_far).
ps2_mul :: proc(a: ^Asm, product := false) {
	math(a, .Product if product else .Mul)
}

@(private = "file")
mul_at :: proc(a: ^Asm, v0: int, product: bool) {
	v1, v2, v3, v4 := v0 + 1, v0 + 2, v0 + 3, v0 + 4
	wa_get(a, v0)
	wa_get(a, v1)
	wa_simd(a, V_FMUL)
	wa_set(a, v2) // r
	wa_and(a, v0, .Frac)
	wa_set(a, v3)
	wa_get(a, v2)
	wa_vshift(a, V_SHL, 23)
	wa_set(a, v4)
	wa_and(a, v2, .Abs)
	wa_get(a, v3)
	wa_const(a, .Hide)
	wa_simd(a, V_OR)
	wa_and(a, v1, .Frac)
	wa_const(a, .Hide)
	wa_simd(a, V_OR)
	wa_simd(a, V_MUL)
	wa_get(a, v4)
	wa_get(a, v4)
	wa_get(a, v3)
	wa_and(a, v2, .Frac)
	wa_simd(a, V_GT)
	wa_simd(a, V_AND)
	wa_simd(a, V_I32_ADD)
	wa_simd(a, V_I32_SUB)
	wa_vshift(a, V_SAR, 31)
	wa_simd(a, V_I32_ADD)
	wa_set(a, v3) // the magnitude
	if !product {
		ps2_flush(a, v3)
		wa_const(a, .Max)
		wa_simd(a, V_MIN_S)
		wa_and(a, v2, .Sign)
		wa_simd(a, V_OR)
		wa_set(a, v0)
		return
	}
	wa_and(a, v2, .Abs)
	wa_const(a, .Inf)
	wa_simd(a, V_EQ)
	wa_simd(a, V_ANY)
	emit8(a, OP_IF, V128)
	wa_get(a, v0)
	wa_get(a, v1)
	if !a.wa.has_far {
		a.wa.has_far = true
		a.wa.far_at = new_label(a)
	}
	wa_call_label(a, a.wa.far_at)
	emit8(a, OP_ELSE)
	ps2_flush(a, v3)
	wa_and(a, v2, .Sign)
	wa_simd(a, V_OR)
	emit8(a, OP_END)
	wa_set(a, v0)
}

// The body of the far routine, (a, b: v128) -> v128: ps2_mul's product by
// way of f64 lanes, exact there. An f64's bits 29 to 60 are the f32's
// mantissa, rounded toward zero, and the low 9 bits of its exponent, off by
// the biases' difference.
@(private)
wa_emit_far :: proc(a: ^Asm) {
	lit :: proc(a: ^Asm, x: u32) {wa_splat(a, x)}
	hi: [16]u8
	for i in u8(0) ..< 16 {hi[i] = (8 + i) & 15}
	odd: [16]u8 // words 1 and 3 of each
	for k in u8(0) ..< 4 {
		for j in u8(0) ..< 4 {odd[4 * k + j] = 8 * k + 4 + j}
	}
	for l in 0 ..< 2 { // locals 2 and 3 the products
		for x in 0 ..< 2 {
			wa_get(a, x)
			if l == 1 {
				wa_get(a, x)
				wa_shuffle(a, hi)
			}
			wa_simd(a, V_PROMOTE)
		}
		wa_simd(a, V_F64_MUL)
		wa_set(a, 2 + l)
	}
	wa_get(a, 2)
	wa_get(a, 3)
	wa_shuffle(a, odd)
	wa_set(a, 0) // the high words: signs and exponents
	for l in 0 ..< 2 {
		wa_get(a, 2 + l)
		wa_vshift(a, V_SHL64, 3)
	}
	wa_shuffle(a, odd)
	lit(a, WASM_CONST[.Rebias][0])
	wa_simd(a, V_I32_SUB)
	wa_get(a, 0)
	lit(a, 0x7fffffff)
	wa_simd(a, V_AND)
	lit(a, WASM_CONST[.Tiny][0])
	wa_simd(a, V_GT)
	wa_simd(a, V_AND)
	lit(a, 0x7f800000)
	wa_simd(a, V_MIN_U)
	wa_get(a, 0)
	lit(a, 0x80000000)
	wa_simd(a, V_AND)
	wa_simd(a, V_OR)
}

// dst = V0's zero lanes in bits 0-3 and its signs in 4-7, lane 0 in bits 3
// and 7, of the lanes of dest: MAC as an upper op writes it. V0 is not a
// denormal. Uses V1.
ps2_mac :: proc(a: ^Asm, dst: Reg, dest: u32) {
	wa_and(a, L_V, .Abs)
	wa_const(a, .Zero)
	wa_simd(a, V_EQ)
	wa_get(a, L_V)
	// each lane's top byte, the last lane first; the high half repeats
	wa_shuffle(a, {15, 11, 7, 3, 31, 27, 23, 19, 15, 11, 7, 3, 31, 27, 23, 19})
	wa_simd(a, V_I8_BITMASK)
	wa_i32(a, dest | dest << 4)
	emit8(a, I32_AND)
	wa_set(a, wa_reg(dst))
}

// V0 = the larger lanes of V0 and V1, or with mini the smaller, as ps2/vu
// vmax and vmin order raw words: by sign, then magnitude, V1's where they
// are equal. Uses V2 and V3.
ps2_max :: proc(a: ^Asm, mini: bool) {
	for k in 0 ..< 2 {
		// x ^ 0x7fffffff where x < 0
		wa_get(a, L_V + k)
		wa_get(a, L_V + k)
		wa_vshift(a, V_SAR, 31)
		wa_vshift(a, V_SHR, 1)
		wa_simd(a, V_XOR)
		wa_set(a, L_V + 2 + k)
	}
	wa_get(a, L_V)
	wa_get(a, L_V + 1)
	wa_get(a, L_V + (3 if mini else 2))
	wa_get(a, L_V + (2 if mini else 3))
	wa_simd(a, V_GT)
	wa_simd(a, V_BITSELECT)
	wa_set(a, L_V)
}

// V0 = the i32 of V0's lanes, times scale, rounded toward zero, and where
// that is out of range, infinite or NaN the least or the largest i32 by
// the sign. raw: a lane may be a NaN, which trunc_sat makes 0, so it goes
// to an infinite value first.
ps2_ftoi :: proc(a: ^Asm, scale: f32, raw: bool) {
	if raw {
		wa_and(a, L_V, .Abs)
		wa_const(a, .Inf)
		wa_simd(a, V_MIN_S)
		wa_and(a, L_V, .Sign)
		wa_simd(a, V_OR)
		wa_set(a, L_V)
	}
	wa_get(a, L_V)
	if scale != 1 {
		wa_splat(a, transmute(u32)scale)
		wa_simd(a, V_FMUL)
	}
	wa_simd(a, V_TRUNC_SAT)
	wa_set(a, L_V)
}

// V0 = its lanes dest, V1's in the others. dest has lane 0 in bit 3.
ps2_merge :: proc(a: ^Asm, dest: u32) {
	wa_get(a, L_V)
	wa_get(a, L_V + 1)
	w := &a.wa
	if w.dest_at[dest] == 0 {w.dest_at[dest] = wa_new_local(a, V128)}
	wa_get(a, w.dest_at[dest])
	wa_simd(a, V_BITSELECT)
	wa_set(a, L_V)
}

@(private)
wa_dest_init :: proc(w: ^Wasm, body: ^[dynamic]u8) {
	for at, dest in w.dest_at {
		if at == 0 {continue}
		append(body, 0xfd, V_CONST)
		for k in u32(0) ..< 4 {
			b := u8(0xff if u32(dest) & (8 >> k) != 0 else 0)
			append(body, b, b, b, b)
		}
		append(body, 0x21)
		wa_uleb(body, u64(at))
	}
}
