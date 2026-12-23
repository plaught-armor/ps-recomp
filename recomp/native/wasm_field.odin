// The EE's registers on wasm32: 64-bit operations from state field to state
// field, which i64 does in one instruction where a pair of Regs takes six,
// and the fields a function keeps in locals (field_locals).
//
// A field local holds its field from the function's start, or from the last
// call of the runtime's, to its end or the next. A call that leaves the
// fields alone moves none (wa_runtime's of a guest access, but the one that
// loads or stores a field by its number, which moves that one).
package native

FIELDS_MAX :: 32

@(private)
Wasm_Field :: struct {
	off:   u32,
	local: int,
	wide:  bool, // 64 bits, not 32
	dirty: bool, // the function writes it
}

// wasm32 only: the functions begun from here keep the state fields at wide,
// of 64 bits, and at narrow, of 32, in locals, until the next call. A vector
// access must not reach one.
field_locals :: proc(a: ^Asm, wide, narrow: []u32) {
	assert(a.arch == .Wasm32 && len(wide) + len(narrow) <= FIELDS_MAX, "native: field_locals")
	a.n_fields = 0
	for off in wide {
		a.fields[a.n_fields] = {off = off, wide = true}
		a.n_fields += 1
	}
	for off in narrow {
		a.fields[a.n_fields] = {off = off}
		a.n_fields += 1
	}
}

// The open function's field that off is in, or nil.
@(private)
wa_field_at :: proc(a: ^Asm, off: u32) -> ^Wasm_Field {
	w := &a.wa
	for &f in w.fields[:w.n_fields] {
		if off == f.off || f.wide && off == f.off + 4 {return &f}
	}
	return nil
}

@(private)
wa_fields_begin :: proc(a: ^Asm) {
	w := &a.wa
	w.fields, w.n_fields = a.fields, a.n_fields
	for &f in w.fields[:w.n_fields] {
		f.local = wa_new_local(a, I64 if f.wide else I32)
		f.dirty = false
	}
}

// Every field to the state, or from it (an item: which ones the function
// writes is known at its end).
@(private)
wa_fields_sync :: proc(a: ^Asm, store: bool) {
	w := &a.wa
	if w.n_fields == 0 || w.keep_fields {return}
	wa_flush(a)
	append(&w.items, Wasm_Item{kind = .Fields_Out if store else .Fields_In})
}

@(private)
wa_fields_emit :: proc(w: ^Wasm, body: ^[dynamic]u8, store: bool) {
	for f in w.fields[:w.n_fields] {
		if store && !f.dirty {continue}
		wa_field_move(body, w.st, f, store)
	}
}

// One field to the state or from it.
@(private = "file")
wa_field_move :: proc(body: ^[dynamic]u8, st: int, f: Wasm_Field, store: bool) {
	append(body, 0x23) // global.get
	wa_uleb(body, u64(st))
	if store {
		append(body, 0x20)
		wa_uleb(body, u64(f.local))
	}
	append(body, (I64_STORE if store else I64_LOAD) if f.wide else (I32_STORE if store else I32_LOAD))
	append(body, 3 if f.wide else 2)
	wa_uleb(body, u64(f.off))
	if !store {
		append(body, 0x21)
		wa_uleb(body, u64(f.local))
	}
}

// The field at off to the state before code that reads it there, or back
// after code that wrote it there. Nothing for one in no local.
@(private)
wa_field_spill :: proc(a: ^Asm, off: u32, store: bool) {
	f := wa_field_at(a, off)
	if f == nil {return}
	if !store {f.dirty = true}
	wa_field_move(&a.code, a.wa.st, f^, store)
}

@(private)
wa_field_load32 :: proc(a: ^Asm, dst: Reg, off: u32) -> bool {
	f := wa_field_at(a, off)
	if f == nil {return false}
	wa_push32(a, off)
	wa_set(a, wa_reg(dst))
	return true
}

@(private)
wa_field_store32 :: proc(a: ^Asm, off: u32, src: Reg) -> bool {
	f := wa_field_at(a, off)
	if f == nil {return false}
	f.dirty = true
	if !f.wide {
		wa_get(a, wa_reg(src))
		wa_set(a, f.local)
		return true
	}
	high := off != f.off
	wa_get(a, f.local)
	wa_i64(a, 0xffffffff if high else -0x1_0000_0000)
	emit8(a, I64_AND)
	wa_get(a, wa_reg(src))
	emit8(a, I64_EXTEND_U)
	if high {
		wa_i64(a, 32)
		emit8(a, I64_SHL)
	}
	emit8(a, I64_OR)
	wa_set(a, f.local)
	return true
}

// Push the 32-bit field at off.
@(private = "file")
wa_push32 :: proc(a: ^Asm, off: u32) {
	f := wa_field_at(a, off)
	if f == nil {
		wa_global(a, a.wa.st)
		wa_mem(a, I32_LOAD, 2, off)
		return
	}
	wa_get(a, f.local)
	if !f.wide {return}
	if off != f.off {
		wa_i64(a, 32)
		emit8(a, I64_SHR_U)
	}
	emit8(a, I32_WRAP)
}

// Push the 64-bit field at off.
@(private)
wa_push64 :: proc(a: ^Asm, off: u32) {
	if a.cached64 != NO_CACHE64 && off == a.cached64 {
		wa_get(a, L_C64)
		return
	}
	if f := wa_field_at(a, off); f != nil {
		assert(f.wide && off == f.off, "native: 64 bits of a narrow field")
		wa_get(a, f.local)
		return
	}
	wa_global(a, a.wa.st)
	wa_mem(a, I64_LOAD, 3, off)
}

// Before the code that pushes the 64-bit field at off's new value, and
// after it.
@(private)
wa_set64_begin :: proc(a: ^Asm, off: u32) {
	if wa_field_at(a, off) == nil {wa_global(a, a.wa.st)}
}
@(private)
wa_set64_end :: proc(a: ^Asm, off: u32) {
	f := wa_field_at(a, off)
	if f == nil {
		wa_mem(a, I64_STORE, 3, off)
		return
	}
	assert(f.wide && off == f.off, "native: 64 bits of a narrow field")
	f.dirty = true
	wa_set(a, f.local)
}

Op64 :: enum u8 {
	Add,
	Sub,
	And,
	Or,
	Xor,
	Shl,
	Shr,
	Sar,
	Lt, // 1 or 0, signed
	Ltu,
}

// An operand of state64_op: the field at off, or with imm the value v.
Src64 :: struct {
	off: u32,
	v:   i64,
	imm: bool,
}

// wasm32 only: the 64-bit state field at dst = x op y, a shift's count in y
// modulo the width; with word, of their low words, the result sign-extended.
// invert: the complement of it. Changes no Reg.
state64_op :: proc(a: ^Asm, op: Op64, dst: u32, x, y: Src64, word := false, invert := false) {
	OPS := [Op64][2]u8 { // i32, i64
		.Add = {0x6a, 0x7c},
		.Sub = {0x6b, 0x7d},
		.And = {0x71, 0x83},
		.Or  = {0x72, 0x84},
		.Xor = {0x73, 0x85},
		.Shl = {0x74, 0x86},
		.Sar = {0x75, 0x87},
		.Shr = {0x76, 0x88},
		.Lt  = {0x48, 0x53},
		.Ltu = {0x49, 0x54},
	}
	assert(a.arch == .Wasm32, "native: state64_op off wasm32")
	wa_set64_begin(a, dst)
	for s in ([2]Src64{x, y}) {
		switch {
		case s.imm && word: wa_i32(a, u32(s.v))
		case s.imm: wa_i64(a, s.v)
		case word: wa_push32(a, s.off)
		case: wa_push64(a, s.off)
		}
	}
	emit8(a, OPS[op][0 if word else 1])
	if word {
		emit8(a, I64_EXTEND_S)
	} else if op == .Lt || op == .Ltu {
		emit8(a, I64_EXTEND_U)
	}
	if invert {
		wa_i64(a, -1)
		emit8(a, I64_XOR)
	}
	wa_set64_end(a, dst)
}

// wasm32 only: the 64-bit state field at dst = r extended to 64 bits.
state64_set :: proc(a: ^Asm, dst: u32, r: Reg, signed: bool) {
	assert(a.arch == .Wasm32, "native: state64_set off wasm32")
	wa_set64_begin(a, dst)
	wa_get(a, wa_reg(r))
	emit8(a, I64_EXTEND_S if signed else I64_EXTEND_U)
	wa_set64_end(a, dst)
}

// wasm32 only: the 64-bit state field at dst = v.
state64_imm :: proc(a: ^Asm, dst: u32, v: i64) {
	assert(a.arch == .Wasm32, "native: state64_imm off wasm32")
	wa_set64_begin(a, dst)
	wa_i64(a, v)
	wa_set64_end(a, dst)
}

// wasm32 only: the 64-bit state field at dst = the one at src; with sign,
// src's low word sign-extended.
state64_copy :: proc(a: ^Asm, dst, src: u32, sign := false) {
	assert(a.arch == .Wasm32, "native: state64_copy off wasm32")
	if dst == src && !sign {return}
	wa_set64_begin(a, dst)
	if sign {
		wa_push32(a, src)
		emit8(a, I64_EXTEND_S)
	} else {
		wa_push64(a, src)
	}
	wa_set64_end(a, dst)
}

// wasm32 only: the 64-bit state field at dst = x where the one at test is
// zero (with nonzero, is not), else as it was.
state64_select :: proc(a: ^Asm, dst: u32, x: Src64, test: u32, nonzero: bool) {
	assert(a.arch == .Wasm32, "native: state64_select off wasm32")
	push :: proc(a: ^Asm, x: Src64) {
		if x.imm {wa_i64(a, x.v)} else {wa_push64(a, x.off)}
	}
	wa_set64_begin(a, dst)
	if nonzero {
		wa_push64(a, dst)
		push(a, x)
	} else {
		push(a, x)
		wa_push64(a, dst)
	}
	wa_push64(a, test)
	emit8(a, 0x50, 0x1b) // i64.eqz, select
	wa_set64_end(a, dst)
}

// ---------------------------------------------------------------- the EE's FPU

@(private)
Wasm_Fpu :: enum u8 {
	Add,
	Sub,
	Mul,
	Div,
	Madd, // Add and Sub of a product, b
	Msub,
}

// k's f32 and f64 instruction, from add's.
@(private = "file")
wa_fpu_ins :: proc(k: Wasm_Fpu) -> u8 {return u8(k) - 4 if k >= .Madd else u8(k)}

// wasm32 only: A = A op B on f32 bits as cpu.fpu_add, fpu_sub, fpu_mul and
// fpu_div with a divisor of nonzero exponent: the host's result, or where an
// operand or it is special (cpu.fspecial) the f64 path of cpu.fpu_slow, one
// routine an op.
//
// Of y = 2x, which drops the sign, a special x has 1 to 0x00ffffff or
// 0xff000000 up: y - 0x01000000 (mod 2^32) is 0xfe000000 or above for both,
// and for a zero x too, which the routine sees to first.
//
// product: a multiply-add's Fadd or Fsub, B its product, which it gives alone
// where that went past the largest value (cpu.fpu_slow's Madd and Msub). Such
// a B is special, so only the routine looks.
fpu_op :: proc(a: ^Asm, op: Vop, product := false) {
	assert(a.arch == .Wasm32, "native: fpu_op off wasm32")
	k: Wasm_Fpu
	#partial switch op {
	case .Fadd: k = .Madd if product else .Add
	case .Fsub: k = .Msub if product else .Sub
	case .Fmul: k = .Mul
	case .Fdiv: k = .Div
	case: panic("native: fpu_op")
	}
	w := &a.wa
	if k not_in w.fpu_used {
		w.fpu_used += {k}
		w.fpu[k] = new_label(a)
	}
	x, y := wa_reg(.A), wa_reg(.B)
	wa_get(a, x)
	emit8(a, F32_REINTERPRET)
	wa_get(a, y)
	emit8(a, F32_REINTERPRET, 0x92 + wa_fpu_ins(k), I32_REINTERPRET) // f32.add, sub, mul, div
	wa_set(a, L_T0)
	for l, n in ([3]int{x, y, L_T0}) {
		wa_get(a, l)
		wa_i32(a, 1)
		emit8(a, I32_SHL)
		wa_i32(a, 0x01000000)
		emit8(a, I32_SUB)
		wa_i32(a, 0xfe000000)
		emit8(a, I32_GE_U)
		if n > 0 {emit8(a, I32_OR)}
	}
	emit8(a, OP_IF, VOID)
	wa_get(a, x)
	wa_get(a, y)
	wa_call_label(a, w.fpu[k])
	wa_set(a, L_T0)
	emit8(a, OP_END)
	wa_get(a, L_T0)
	wa_set(a, x)
}

// The body of op's routine: the host's result where neither it nor an
// operand is special, else cpu.fpu_slow(op, a, b). Locals: a, b (i32), d
// (i64).
//
// special(x) with one compare, for y = 2x: adding 0x01000000 (mod 2^32) and
// flipping that bit takes 0xff000000 up to 0x01000000 to 0x01ffffff, leaves
// 1 to 0x00ffffff as it is and 0 as 0, and keeps any other y at 0x02000000
// or above.
@(private)
wa_emit_fpu :: proc(a: ^Asm, op: Wasm_Fpu) {
	X, D :: 0, 2
	SIGN, EXP, FMAX :: u32(0x80000000), u32(0x7f800000), u32(0x7fffffff)
	host :: proc(a: ^Asm, op: Wasm_Fpu) {
		wa_get(a, X)
		emit8(a, F32_REINTERPRET)
		wa_get(a, X + 1)
		emit8(a, F32_REINTERPRET, 0x92 + wa_fpu_ins(op), I32_REINTERPRET)
	}
	for k in 0 ..< 3 {
		if k < 2 {wa_get(a, k)} else {host(a, op)}
		wa_i32(a, 1)
		emit8(a, I32_SHL)
		wa_i32(a, 0x01000000)
		emit8(a, I32_ADD)
		wa_i32(a, 0x01000000)
		emit8(a, I32_XOR)
		wa_i32(a, 1)
		emit8(a, I32_SUB)
		wa_i32(a, 0x01ffffff)
		emit8(a, I32_LT_U)
		if k > 0 {emit8(a, I32_OR)}
	}
	emit8(a, I32_EQZ, OP_IF, VOID)
	host(a, op)
	emit8(a, OP_RETURN, OP_END)
	if op == .Madd || op == .Msub {
		wa_get(a, X + 1)
		wa_i32(a, FMAX)
		emit8(a, I32_AND)
		wa_i32(a, FMAX)
		emit8(a, I32_EQ, OP_IF, VOID)
		wa_get(a, X + 1)
		if op == .Msub {
			wa_i32(a, SIGN)
			emit8(a, I32_XOR)
		}
		emit8(a, OP_RETURN, OP_END)
	}
	// The f64 of an operand, by its bits: exponent 0 is +-0 and 255 a number.
	for l in X ..< D {
		wa_get(a, l)
		emit8(a, I64_EXTEND_U)
		wa_i64(a, i64(SIGN))
		emit8(a, I64_AND)
		wa_i64(a, 32)
		emit8(a, I64_SHL)
		wa_get(a, l)
		wa_i32(a, EXP)
		emit8(a, I32_AND, OP_IF, I64)
		wa_get(a, l)
		emit8(a, I64_EXTEND_U)
		wa_i64(a, i64(FMAX))
		emit8(a, I64_AND)
		wa_i64(a, 29)
		emit8(a, I64_SHL)
		wa_i64(a, 896 << 52)
		emit8(a, 0x7c, OP_ELSE) // i64.add
		wa_i64(a, 0)
		emit8(a, OP_END, I64_OR, 0xbf) // f64.reinterpret_i64
	}
	emit8(a, 0xa0 + wa_fpu_ins(op), 0xbd) // f64.add, sub, mul, div; i64.reinterpret_f64
	wa_set(a, D)
	sign :: proc(a: ^Asm) {
		wa_get(a, D)
		wa_i64(a, 32)
		emit8(a, I64_SHR_U, I32_WRAP)
		wa_i32(a, SIGN)
		emit8(a, I32_AND)
	}
	// X = the exponent, 2^(X - 1023).
	wa_get(a, D)
	wa_i64(a, 52)
	emit8(a, I64_SHR_U, I32_WRAP)
	wa_i32(a, 0x7ff)
	emit8(a, I32_AND)
	wa_set(a, X)
	wa_get(a, X)
	wa_i32(a, 1023 + 129)
	emit8(a, I32_GE_U, OP_IF, VOID)
	sign(a)
	wa_i32(a, FMAX)
	emit8(a, I32_OR, OP_RETURN, OP_END)
	wa_get(a, X)
	wa_i32(a, 1023 - 126)
	emit8(a, I32_LT_U, OP_IF, VOID)
	sign(a)
	emit8(a, OP_RETURN, OP_END)
	// 2^128 up: converted one exponent lower, then put back.
	wa_get(a, X)
	wa_i32(a, 1023 + 128)
	emit8(a, I32_EQ, OP_IF, VOID)
	wa_get(a, D)
	wa_i64(a, 1 << 52)
	emit8(a, 0x7d, 0xbf, 0xb6, I32_REINTERPRET) // i64.sub, f64.reinterpret_i64, f32.demote_f64
	wa_set(a, X)
	wa_get(a, X)
	wa_i32(a, EXP)
	emit8(a, I32_AND)
	wa_i32(a, EXP)
	emit8(a, I32_EQ, OP_IF, VOID)
	sign(a)
	wa_i32(a, FMAX)
	emit8(a, I32_OR, OP_RETURN, OP_END)
	wa_get(a, X)
	wa_i32(a, 0x00800000)
	emit8(a, I32_ADD, OP_RETURN, OP_END)
	wa_get(a, D)
	emit8(a, 0xbf, 0xb6, I32_REINTERPRET)
}
