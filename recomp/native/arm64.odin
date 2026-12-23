// arm64 encoding of the operations in asm.odin (AAPCS64).
//
// x19 holds the guest state address and x20 the context pointer; T and LD
// live in w21 and w22, kept across calls. With guest RAM, x23 holds its
// address and x24 that of its page bytes; without, in a function with a pinned
// import (Asm.pin), those of the import and of a second one (Asm.pin2). A, B
// and C are w9, w10 and w11,
// which a call may change. x12, x13 and x16 are temporaries inside one
// operation. x18 is never touched (the platform register on macOS and
// Windows). The cached state fields live in w4 to w7, never an argument:
// calls take at most four, the context included.
package native

import "base:intrinsics"

@(private, rodata)
A64_REG := [Reg]u32{
	.A  = 9,
	.B  = 10,
	.C  = 11,
	.T  = 21,
	.LD = 22,
}

@(private = "file", rodata)
A64_CACHE := [CACHE_MAX]u32{4, 5, 6, 7}

@(private = "file")
S :: 19
@(private = "file")
CTX :: 20
@(private = "file")
RAM :: 23
@(private = "file")
PAGES :: 24
@(private = "file")
T0 :: 12
@(private = "file")
T1 :: 13
@(private)
LENT :: 14 // and 15: Asm.lent
@(private = "file")
IP0 :: 16
@(private = "file")
ZR :: 31

@(private = "file", rodata)
CC := [Cond]u32{
	.Eq  = 0x0,
	.Ne  = 0x1,
	.Geu = 0x2, // hs
	.Ltu = 0x3, // lo
	.Ge  = 0xa,
	.Lt  = 0xb,
	.Gt  = 0xc,
	.Le  = 0xd,
}

@(private = "file")
rrr :: proc(a: ^Asm, op, d, n, m: u32) {
	emit32(a, op | m << 16 | n << 5 | d)
}

// ldr/str of a 4- or 8-byte field at [n + off]; past the scaled 12-bit
// offset, through x16 = n + the offset's high bits.
@(private = "file")
ldst :: proc(a: ^Asm, op, t, n, off, size: u32) {
	assert(off % size == 0 && off < 1 << 24, "native: state offset")
	n, off := n, off
	if off / size >= 4096 {
		emit32(a, 0x91400000 | off >> 12 << 10 | n << 5 | IP0) // add x16, xn, #hi, lsl #12
		n, off = IP0, off & 0xfff
	}
	emit32(a, op | off / size << 10 | n << 5 | t)
}

// x(d) = the contents of import slot k (adrp + ldr).
@(private = "file")
load_imp :: proc(a: ^Asm, d: u32, k: int) {
	append(&a.imp_refs, Fixup{at = len(a.code), target = k, kind = .A64_Adrp})
	emit32(a, 0x90000000 | d)
	emit32(a, 0xf9400000 | d << 5 | d)
}

@(private = "file")
movw :: proc(a: ^Asm, d, v: u32) {
	if v >> 16 == 0 || v & 0xffff != 0 {
		emit32(a, 0x52800000 | (v & 0xffff) << 5 | d) // movz
		if v >> 16 != 0 {emit32(a, 0x72a00000 | (v >> 16) << 5 | d)} // movk lsl 16
	} else {
		emit32(a, 0x52a00000 | (v >> 16) << 5 | d) // movz lsl 16
	}
}

@(private = "file")
branch :: proc(a: ^Asm, op: u32, kind: Fixup_Kind, l: Label) {
	append(&a.jumps, Fixup{at = len(a.code), target = int(l), kind = kind})
	emit32(a, op)
}

// Whether the frame keeps x23 and x24, for RAM or pinned imports.
@(private = "file")
keeps_ram :: proc(a: ^Asm) -> bool {return a.ram.base != "" || a.pin != ""}

a64_prologue :: proc(a: ^Asm, state: int) {
	ram := keeps_ram(a)
	emit32(a, 0xa9bc7bfd if ram else 0xa9bd7bfd) // stp x29, x30, [sp, #-64 or -48]!
	emit32(a, 0x910003fd) // mov x29, sp
	emit32(a, 0xa90153f3) // stp x19, x20, [sp, #16]
	emit32(a, 0xa9025bf5) // stp x21, x22, [sp, #32]
	if ram {emit32(a, 0xa90363f7)} // stp x23, x24, [sp, #48]
	emit32(a, 0xaa0003e0 | CTX) // mov x20, x0
	load_imp(a, S, state)
	switch {
	case a.pin != "":
		load_imp(a, RAM, imp(a, a.pin))
		if a.pin2 != "" {load_imp(a, PAGES, imp(a, a.pin2))}
	case ram:
		load_imp(a, RAM, imp(a, a.ram.base))
		load_imp(a, PAGES, imp(a, a.ram.pages))
	}
	a64_vu_consts(a)
	if a.round_zero {a64_fpcr(a, true)}
}

// The register that holds import base's address: a pinned one's, or d, loaded
// here.
@(private)
imp_reg :: proc(a: ^Asm, d: u32, base: string) -> u32 {
	if a.pin != "" {
		if base == a.pin {return RAM}
		if base == a.pin2 {return PAGES}
	}
	for l, n in a.lent {
		if l == base && l != "" {return LENT + u32(n)}
	}
	load_imp(a, d, imp(a, base))
	return d
}

a64_epilogue :: proc(a: ^Asm, ret := true) {
	ram := keeps_ram(a)
	if a.round_zero && a.near == 0 {a64_fpcr(a, false)}
	if ram {emit32(a, 0xa94363f7)} // ldp x23, x24, [sp, #48]
	emit32(a, 0xa9425bf5) // ldp x21, x22, [sp, #32]
	emit32(a, 0xa94153f3) // ldp x19, x20, [sp, #16]
	emit32(a, 0xa8c47bfd if ram else 0xa8c37bfd) // ldp x29, x30, [sp], #64 or #48
	if ret {emit32(a, 0xd65f03c0)} // ret
}

a64_cache_sync :: proc(a: ^Asm, k: int, off: u32, store: bool) {
	ldst(a, 0xb9000000 if store else 0xb9400000, A64_CACHE[k], S, off, 4)
}

// r = cached field k, or (to_cache) the field = r.
a64_cache_mov :: proc(a: ^Asm, r: Reg, k: int, to_cache: bool) {
	if to_cache {
		rrr(a, 0x2a0003e0, A64_CACHE[k], 0, A64_REG[r])
	} else {
		rrr(a, 0x2a0003e0, A64_REG[r], 0, A64_CACHE[k])
	}
}

a64_cache_imm :: proc(a: ^Asm, k: int, v: u32) {
	movw(a, A64_CACHE[k], v)
}

a64_state_load :: proc(a: ^Asm, dst: Reg, off: u32) {
	ldst(a, 0xb9400000, A64_REG[dst], S, off, 4)
}

a64_state_store :: proc(a: ^Asm, off: u32, src: Reg) {
	ldst(a, 0xb9000000, A64_REG[src], S, off, 4)
}

a64_state64_cond :: proc(a: ^Asm, c: Cond, dst: Reg, x, y: u32, zero: bool) {
	ldst(a, 0xf9400000, T0, S, x, 8) // ldr x12
	if zero {
		rrr(a, 0xeb00001f, 0, T0, ZR) // cmp x12, xzr
	} else {
		ldst(a, 0xf9400000, T1, S, y, 8) // ldr x13
		rrr(a, 0xeb00001f, 0, T0, T1) // cmp x12, x13
	}
	emit32(a, 0x1a9f07e0 | (CC[c] ~ 1) << 12 | A64_REG[dst]) // cset wd, c
}

a64_state_add64 :: proc(a: ^Asm, off: u32, v: u32, sub: bool) {
	ldst(a, 0xf9400000, T0, S, off, 8)
	if v < 4096 {
		op := u32(0xd1000000 if sub else 0x91000000)
		emit32(a, op | v << 10 | T0 << 5 | T0) // sub or add x12, x12, #v
	} else {
		movw(a, T1, v)
		op := u32(0xcb000000 if sub else 0x8b000000)
		rrr(a, op, T0, T0, T1) // sub or add x12, x12, x13
	}
	ldst(a, 0xf9000000, T0, S, off, 8)
}

a64_mov_imm :: proc(a: ^Asm, dst: Reg, v: u32) {
	movw(a, A64_REG[dst], v)
}

a64_mov :: proc(a: ^Asm, dst, src: Reg) {
	rrr(a, 0x2a0003e0, A64_REG[dst], 0, A64_REG[src]) // orr wd, wzr, wm
}

@(private = "file", rodata)
ALU_RRR := [Alu]u32{
	.Add = 0x0b000000,
	.Sub = 0x4b000000,
	.And = 0x0a000000,
	.Or  = 0x2a000000,
	.Xor = 0x4a000000,
	.Shl = 0x1ac02000, // lslv
	.Shr = 0x1ac02400, // lsrv
	.Sar = 0x1ac02800, // asrv
}

a64_alu :: proc(a: ^Asm, op: Alu, dst, src: Reg) {
	d := A64_REG[dst]
	rrr(a, ALU_RRR[op], d, d, A64_REG[src])
}

a64_alu_imm :: proc(a: ^Asm, op: Alu, dst: Reg, v: u32) {
	d := A64_REG[dst]
	switch op {
	case .Add, .Sub:
		if v < 4096 {
			emit32(a, (0x11000000 if op == .Add else 0x51000000) | v << 10 | d << 5 | d)
			return
		}
		if -v < 4096 {
			emit32(a, (0x51000000 if op == .Add else 0x11000000) | -v << 10 | d << 5 | d)
			return
		}
		movw(a, T0, v)
		rrr(a, ALU_RRR[op], d, d, T0)
	case .And, .Or, .Xor:
		if f, ok := logical_run(v); ok {
			emit32(a, (0x12000000 if op == .And else 0x32000000 if op == .Or else 0x52000000) | f | d << 5 | d) // and, orr, eor #v
			return
		}
		movw(a, T0, v)
		rrr(a, ALU_RRR[op], d, d, T0)
	case .Shl:
		assert(v < 32, "native: shift count")
		emit32(a, 0x53000000 | (32 - v) % 32 << 16 | (31 - v) << 10 | d << 5 | d) // ubfm
	case .Shr:
		assert(v < 32, "native: shift count")
		emit32(a, 0x53007c00 | v << 16 | d << 5 | d) // ubfm #v, #31
	case .Sar:
		assert(v < 32, "native: shift count")
		emit32(a, 0x13007c00 | v << 16 | d << 5 | d) // sbfm #v, #31
	}
}

// ldr/str q of the field at off: in the state, or, through x16, from the
// address in import base.
a64_vec_ldst :: proc(a: ^Asm, v: Vreg, off: u32, store: bool, base := "") {
	assert(off % 16 == 0 && off / 16 < 4096, "native: state offset")
	n: u32 = S
	pinned := base != "" && base == a.pin
	if base != "" {
		if pinned && !store {
			if r := a64_vf_find(a, off); r >= 0 {
				a64_vec_copy(a, v, Vreg(r))
				return
			}
		}
		n = imp_reg(a, IP0, base)
	}
	if !store && (base == "" || base == a.lent[1]) {
		for k in 0 ..< a.kregs {
			if a.kreg[k] == off {
				a64_vec_copy(a, v, Vreg(16 + k))
				return
			}
		}
	}
	emit32(a, (0x3d800000 if store else 0x3dc00000) | off / 16 << 10 | n << 5 | u32(v)) // str/ldr q
	if pinned && store {a64_vf_stored(a, off, v)}
}

// Through x16 = buf and q0.
a64_vec_funnel8 :: proc(a: ^Asm, dst, lo, hi: u32, buf: int) {
	load_imp(a, IP0, buf)
	a64_vec_ldst(a, .V0, lo, false)
	emit32(a, 0x3d800000 | IP0 << 5) // str q0, [x16]
	a64_vec_ldst(a, .V0, hi, false)
	emit32(a, 0x3d800000 | 1 << 10 | IP0 << 5) // str q0, [x16, #16]
	rrr(a, 0x3ce06800, 0, IP0, A64_REG[.A]) // ldr q0, [x16, x9]
	a64_vec_ldst(a, .V0, dst, true)
}

// Through x16 = the import's address.
a64_vec_ldst_at :: proc(a: ^Asm, v: Vreg, base: string, store: bool) {
	if store && base != "" && base == a.pin {a.vf = {}} // any field
	n := imp_reg(a, IP0, base)
	rrr(a, 0x3ca06800 if store else 0x3ce06800, u32(v), n, A64_REG[.A]) // str/ldr q, [x16, x9]
}

a64_vec_op :: proc(a: ^Asm, op: Vop, dst, src: Vreg) {
	OPS :: [Vop]u32 {
		.Or       = 0x4ea01c00, // orr .16b
		.Add16    = 0x4e608400, // add .8h
		.Sub32    = 0x6ea08400, // sub .4s
		.Max16    = 0x4e606400, // smax .8h
		.Min16    = 0x4e606c00, // smin .8h
		.Gt16     = 0x4e603400, // cmgt .8h
		.Nor      = 0x4ea01c00, // orr .16b, then mvn
		.Zip_Lo8  = 0x4e003800, // zip1 .16b
		.Zip_Hi8  = 0x4e007800, // zip2 .16b
		.Zip_Lo64 = 0x4ec03800, // zip1 .2d
		.Zip_Hi64 = 0x4ec07800, // zip2 .2d
		.Zip_Lo16 = 0x4e403800, // zip1 .8h
		.Even8    = 0x4e001800, // uzp1 .16b
		.Even16   = 0x4e401800, // uzp1 .8h
		.And      = 0x4e201c00, // and .16b
		.Andn     = 0x4e601c00, // bic .16b, of src and dst
		.Eq32     = 0x6ea08c00, // cmeq .4s
		.Fadd     = 0x4e20d400, // fadd .4s
		.Fsub     = 0x4ea0d400, // fsub .4s
		.Fmul     = 0x6e20dc00, // fmul .4s
		.Fdiv     = 0x6e20fc00, // fdiv .4s
		.Itof     = 0x4e21d800, // scvtf .4s
		.Ftoi     = 0x4ea1b800, // fcvtzs .4s
		.Gt32     = 0x4ea03400, // cmgt .4s
		.Xor      = 0x6e201c00, // eor .16b
		.Sub8     = 0x6e208400, // sub .16b
		.Zip_Lo32 = 0x4e803800, // zip1 .4s
		.Zip_Hi32 = 0x4e807800, // zip2 .4s
		.Dup16    = 0x4e402800, // trn1 .8h, then trn1 .4s
		.Adds16   = 0x4e600c00, // sqadd .8h
		.Addu8    = 0x6e200c00, // uqadd .16b
		.Add32    = 0x4ea08400, // add .4s
		.Addu32   = 0x6ea00c00, // uqadd .4s
		.Madd16   = 0x4ea0bc00, // addp .4s, of smull and smull2
		.Sub16    = 0x6e608400, // sub .8h
		.Add8     = 0x4e208400, // add .16b
		.Eq16     = 0x6e608c00, // cmeq .8h
		.Zip_Hi16 = 0x4e407800, // zip2 .8h
		.Adds8    = 0x4e200c00, // sqadd .16b
		.Subs8    = 0x4e202c00, // sqsub .16b
		.Subs16   = 0x4e602c00, // sqsub .8h
		.Addu16   = 0x6e600c00, // uqadd .8h
		.Subu8    = 0x6e202c00, // uqsub .16b
		.Subu16   = 0x6e602c00, // uqsub .8h
		.Subu32   = 0x6ea02c00, // uqsub .4s
		.Adds32   = 0x4ea00c00, // sqadd .4s
		.Subs32   = 0x4ea02c00, // sqsub .4s
		.Gt8      = 0x4e203400, // cmgt .16b
		.Eq8      = 0x6e208c00, // cmeq .16b
		.Max32    = 0x4ea06400, // smax .4s
		.Min32    = 0x4ea06c00, // smin .4s
		.Abs16    = 0x4e607800, // sqabs .8h
		.Abs32    = 0x4ea07800, // sqabs .4s
		.Even32   = 0x4e801800, // uzp1 .4s
		.Min32p   = 0x4ea06c00, // smin .4s
		.Widen_Lo = 0x0e617800, // fcvtl .2d, .2s
		.Widen_Hi = 0x4e617800, // fcvtl2 .2d, .4s
		.Narrow   = 0x0e616800, // fcvtn .2s, .2d, then fcvtn2 .4s, .2d
		.Fmul64   = 0x6e60dc00, // fmul .2d
		.Lt64f    = 0x6ee0e400, // fcmgt .2d, of src and dst
		.Andf     = 0x4e201c00, // and .16b
		.Orf      = 0x4ea01c00, // orr .16b
		.Xorf     = 0x6e201c00, // eor .16b
	}
	ops := OPS
	if op == .Narrow {
		rrr(a, ops[op], u32(dst), u32(dst), 0)
		rrr(a, 0x4e616800, u32(dst), u32(src), 0) // fcvtn2
		return
	}
	if op == .Itof || op == .Ftoi || op == .Abs16 || op == .Abs32 || op == .Widen_Lo || op == .Widen_Hi {
		rrr(a, ops[op], u32(dst), u32(src), 0)
		return
	}
	if op == .Dup16 {
		rrr(a, ops[op], u32(dst), u32(src), u32(src)) // halfwords 0, 0, 2, 2, 4, 4, 6, 6
		rrr(a, 0x4e802800, u32(dst), u32(dst), u32(dst)) // trn1 .4s: words 0, 0, 2, 2
		return
	}
	if op == .Madd16 {
		v2, v3 := u32(Vreg.V2), u32(Vreg.V3)
		rrr(a, 0x0e60c000, v2, u32(dst), u32(src)) // smull .4s, .4h: halfwords 0-3
		rrr(a, 0x4e60c000, v3, u32(dst), u32(src)) // smull2: halfwords 4-7
		rrr(a, ops[op], u32(dst), v2, v3)
		return
	}
	if op == .Andn || op == .Lt64f {
		rrr(a, ops[op], u32(dst), u32(src), u32(dst))
		return
	}
	rrr(a, ops[op], u32(dst), u32(dst), u32(src))
	if op == .Nor {emit32(a, 0x6e205800 | u32(dst) << 5 | u32(dst))} // mvn .16b
}

a64_float_op :: proc(a: ^Asm, op: Vop, dst, src: Reg) {
	S_OPS :: #partial [Vop]u32 {
		.Fadd = 0x1e202800, // fadd s
		.Fsub = 0x1e203800, // fsub s
		.Fmul = 0x1e200800, // fmul s
		.Fdiv = 0x1e201800, // fdiv s
	}
	ops := S_OPS
	d, v0, v1 := A64_REG[dst], u32(Vreg.V0), u32(Vreg.V1)
	emit32(a, 0x1e270000 | d << 5 | v0) // fmov s0, wd
	emit32(a, 0x1e270000 | A64_REG[src] << 5 | v1) // fmov s1, ws
	rrr(a, ops[op], v0, v0, v1)
	emit32(a, 0x1e260000 | v0 << 5 | d) // fmov wd, s0
}

a64_float_sqrt :: proc(a: ^Asm, r: Reg) {
	d, v0 := A64_REG[r], u32(Vreg.V0)
	emit32(a, 0x1e270000 | d << 5 | v0) // fmov s0, wr
	emit32(a, 0x1e21c000 | v0 << 5 | v0) // fsqrt s0, s0
	emit32(a, 0x1e260000 | v0 << 5 | d) // fmov wr, s0
}

// cpu.cvt_s: through d0 and xr.
a64_int_to_float :: proc(a: ^Asm, r: Reg) {
	d, v0 := A64_REG[r], u32(Vreg.V0)
	emit32(a, 0x1e620000 | d << 5 | v0) // scvtf d0, wr
	emit32(a, 0x9e660000 | v0 << 5 | d) // fmov xr, d0
	emit32(a, 0x92638800 | d << 5 | d) // and xr, xr, #0xffffffffe0000000
	emit32(a, 0x9e670000 | d << 5 | v0) // fmov d0, xr
	emit32(a, 0x1e624000 | v0 << 5 | v0) // fcvt s0, d0
	emit32(a, 0x1e260000 | v0 << 5 | d) // fmov wr, s0
}

// fcvtzs saturates and gives 0 for NaN; NaN becomes 0x80000000, as on x64.
// Through w12.
a64_float_to_int :: proc(a: ^Asm, r: Reg) {
	d, v0 := A64_REG[r], u32(Vreg.V0)
	emit32(a, 0x1e270000 | d << 5 | v0) // fmov s0, wr
	emit32(a, 0x1e380000 | v0 << 5 | d) // fcvtzs wr, s0
	rrr(a, 0x1e202000, 0, v0, v0) // fcmp s0, s0
	movw(a, T0, 0x80000000)
	emit32(a, 0x1a800000 | d << 16 | 0x6 << 12 | T0 << 5 | d) // csel wr, w12, wr, vs
}

a64_vec_copy :: proc(a: ^Asm, dst, src: Vreg) {
	rrr(a, 0x4ea01c00, u32(dst), u32(src), u32(src)) // orr .16b
}

a64_vec_shuf32 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	d, n := u32(dst), u32(src)
	if lanes == {lanes[0], lanes[0], lanes[0], lanes[0]} {
		emit32(a, 0x4e000400 | (u32(lanes[0]) << 3 | 4) << 16 | n << 5 | d) // dup .4s
		return
	}
	// The rotation of src that has the most lanes in place, then the others.
	best, right := 0, -1
	for r in 0 ..< 4 {
		same := 0
		for l, k in lanes {same += int(int(l) == (k + r) & 3)}
		if same > right {best, right = r, same}
	}
	emit32(a, 0x6e000000 | n << 16 | u32(4 * best) << 11 | n << 5 | d) // ext .16b
	for l, k in lanes {
		if int(l) == (k + best) & 3 {continue}
		emit32(a, 0x6e000400 | (u32(k) << 3 | 4) << 16 | u32(l) << 13 | n << 5 | d) // ins .s
	}
}

a64_vec_shuf16 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	d, n := u32(dst), u32(src)
	for h in 0 ..< 2 {
		for l, k in lanes {
			i, j := u32(4 * h + k), u32(4 * h) + u32(l)
			emit32(a, 0x6e000400 | (i << 2 | 2) << 16 | j << 12 | n << 5 | d) // ins .h
		}
	}
}

// Through x16. ld1r takes no offset, so a nonzero off costs an add.
a64_vec_splat_load :: proc(a: ^Asm, dst: Vreg, base: string, off: u32) {
	if base != "" && base == a.pin {
		if r := a64_vf_find(a, off); r >= 0 {
			emit32(a, 0x4e000400 | (off / 4 & 3 << 3 | 4) << 16 | u32(r) << 5 | u32(dst)) // dup .4s
			return
		}
	}
	n := imp_reg(a, IP0, base)
	if off != 0 {
		assert(off < 4096, "native: import offset")
		emit32(a, 0x91000000 | off << 10 | n << 5 | IP0) // add x16, xn, #off
		n = IP0
	}
	emit32(a, 0x4d40c800 | n << 5 | u32(dst)) // ld1r .4s
}

// Each lane's sign as a bit 16 apart, gathered by a multiply: lane k's
// bit 16k times 1 << (51 - 17k) lands on bit 51 - k, and every other
// product below bit 48. Through x16.
a64_vec_signs :: proc(a: ^Asm, dst: Reg, v: Vreg) {
	if a64_vu_signs(a, dst, v) {return}
	n, d := u32(v), A64_REG[dst]
	emit32(a, 0x6f000400 | 33 << 16 | n << 5 | n) // ushr .4s, #31
	emit32(a, 0x0e612800 | n << 5 | n) // xtn .4h
	emit32(a, 0x9e660000 | n << 5 | d) // fmov xd, dn
	emit32(a, 0xd2800000 | 1 << 5 | IP0) // movz x16, #1
	emit32(a, 0xf2a00000 | 2 << 5 | IP0) // movk x16, #2, lsl 16
	emit32(a, 0xf2c00000 | 4 << 5 | IP0) // movk x16, #4, lsl 32
	emit32(a, 0xf2e00000 | 8 << 5 | IP0) // movk x16, #8, lsl 48
	rrr(a, 0x9b007c00, d, d, IP0) // mul
	emit32(a, 0xd3400000 | 48 << 16 | 51 << 10 | d << 5 | d) // ubfx #48, #4
}

// Through x16.
a64_imp_ldst :: proc(a: ^Asm, r: Reg, base: string, store: bool, off: u32, w: Width, signed: bool) {
	assert(w == .B16 || w == .B32, "native: import access width")
	n := imp_reg(a, IP0, base)
	if store && base == a.pin {a64_vf_stored(a, off, nil)}
	size: u32 = 2 if w == .B16 else 4
	op: u32
	switch {
	case store:
		op = 0x78000000 if w == .B16 else 0xb8000000 // sturh, stur w
	case w == .B16:
		op = 0x78c00000 if signed else 0x78400000 // ldursh w, ldurh
	case:
		op = 0xb8400000 // ldur w
	}
	if off % size == 0 && off / size < 4096 {
		// The scaled form: strh, str w, ldrsh w, ldrh, ldr w.
		emit32(a, op | 0x01000000 | off / size << 10 | n << 5 | A64_REG[r])
	} else {
		assert(off < 256, "native: import offset")
		emit32(a, op | off << 12 | n << 5 | A64_REG[r])
	}
}

a64_vec_shift16 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	r := u32(v)
	switch op {
	case .Shl:
		emit32(a, 0x4f005400 | (16 + n) << 16 | r << 5 | r) // shl .8h
	case .Shr, .Sar:
		emit32(a, (0x6f000400 if op == .Shr else 0x4f000400) | (32 - n) << 16 | r << 5 | r) // ushr/sshr .8h
	case .Add, .Sub, .And, .Or, .Xor:
		unreachable()
	}
}

a64_vec_shift32 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	r := u32(v)
	switch op {
	case .Shl:
		emit32(a, 0x4f005400 | (32 + n) << 16 | r << 5 | r) // shl .4s
	case .Shr, .Sar:
		emit32(a, (0x6f000400 if op == .Shr else 0x4f000400) | (64 - n) << 16 | r << 5 | r) // ushr/sshr .4s
	case .Add, .Sub, .And, .Or, .Xor:
		unreachable()
	}
}

a64_clz :: proc(a: ^Asm, dst: Reg) {
	d := A64_REG[dst]
	rrr(a, 0x5ac01000, d, d, 0) // clz wd, wd
}

a64_not :: proc(a: ^Asm, dst: Reg) {
	d := A64_REG[dst]
	rrr(a, 0x2a2003e0, d, 0, d) // orn wd, wzr, wd
}

a64_set_cond :: proc(a: ^Asm, c: Cond, dst, src: Reg) {
	d := A64_REG[dst]
	rrr(a, 0x6b00001f, 0, d, A64_REG[src]) // cmp wd, ws
	emit32(a, 0x1a9f07e0 | (CC[c] ~ 1) << 12 | d) // cset wd, c
}

a64_mul_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	rrr(a, 0x9b207c00 if signed else 0x9ba07c00, T0, A64_REG[x], A64_REG[y]) // smull/umull x12
	ldst(a, 0xb9000000, T0, S, lo, 4)
	emit32(a, 0xd360fc00 | T0 << 5 | T0) // lsr x12, x12, #32
	ldst(a, 0xb9000000, T0, S, hi, 4)
}

a64_mac64 :: proc(a: ^Asm, op: Mac, x, y: Reg) {
	d := A64_REG[.A]
	switch op {
	case .Set:
		rrr(a, 0x9b207c00, d, A64_REG[x], A64_REG[y]) // smull xA, x, y
	case .Add:
		rrr(a, 0x9b200000 | d << 10, d, A64_REG[x], A64_REG[y]) // smaddl xA, x, y, xA
	case .Sub:
		rrr(a, 0x9b208000 | d << 10, d, A64_REG[x], A64_REG[y]) // smsubl xA, x, y, xA
	}
}

a64_mac64_split :: proc(a: ^Asm, dst: Reg) {
	d := A64_REG[.A]
	emit32(a, 0x9360fc00 | d << 5 | A64_REG[dst]) // asr x dst, xA, #32
	a64_mov(a, .A, .A) // the high half cleared
}

a64_mac64_wrap :: proc(a: ^Asm, n: u32, dst: Reg) {
	d := A64_REG[.A]
	emit32(a, 0x93400000 | (n - 1) << 10 | d << 5 | T0) // sbfx x12, xA, #0, #n
	rrr(a, 0xcb000000, T1, d, T0) // sub x13, xA, x12
	emit32(a, 0x9340fc00 | n << 16 | T1 << 5 | T1) // asr x13, x13, #n
	rrr(a, 0x2a0003e0, A64_REG[dst], 0, T1) // mov w dst, w13
	rrr(a, 0xaa0003e0, d, 0, T0) // mov xA, x12
}

a64_div_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	rrr(a, 0x1ac00c00 if signed else 0x1ac00800, T0, A64_REG[x], A64_REG[y]) // sdiv/udiv w12
	emit32(a, 0x1b008000 | A64_REG[y] << 16 | A64_REG[x] << 10 | T0 << 5 | T1) // msub w13, w12, y, x
	ldst(a, 0xb9000000, T0, S, lo, 4)
	ldst(a, 0xb9000000, T1, S, hi, 4)
}

// A round_zero function's call runs with the host's FPCR, and its constants
// are loaded again after.
a64_call :: proc(a: ^Asm, k: int, args: []Reg) {
	assert(a.lent == {}, "native: a call from a macro op with lent registers")
	rz := a.round_zero && a.near == 0
	if rz {a64_fpcr(a, false)}
	for r, n in args {
		rrr(a, 0x2a0003e0, u32(n), 0, A64_REG[r]) // mov wn, r
	}
	emit32(a, 0xaa0003e0 | CTX << 16 | u32(len(args))) // the context, last
	load_imp(a, IP0, k)
	emit32(a, 0xd63f0000 | IP0 << 5) // blr x16
	rrr(a, 0x2a0003e0, A64_REG[.A], 0, 0) // mov w9, w0
	a.vf = {}
	a64_vu_consts(a)
	if rz {a64_fpcr(a, true)}
}

// a64_call's sequence with no arguments, to a label in the code.
a64_call_func :: proc(a: ^Asm, l: Label) {
	emit32(a, 0xaa0003e0 | CTX << 16) // mov x0, the context
	a64_call_label(a, l)
}

// a64_call_func's tail form: the context goes in first, as the epilogue
// restores x20, then the frame goes with x30 back to the caller's return.
a64_tail_func :: proc(a: ^Asm, l: Label) {
	emit32(a, 0xaa0003e0 | CTX << 16) // mov x0, the context
	a64_epilogue(a, ret = false)
	a64_jmp(a, l)
}

a64_jmp :: proc(a: ^Asm, l: Label) {
	branch(a, 0x14000000, .A64_B26, l)
}

a64_br_zero :: proc(a: ^Asm, r: Reg, l: Label, nonzero: bool) {
	branch(a, (0x35000000 if nonzero else 0x34000000) | A64_REG[r], .A64_B19, l) // cbnz/cbz
}

a64_br_cmp_imm :: proc(a: ^Asm, c: Cond, r: Reg, v: u32, l: Label) {
	if v < 4096 {
		emit32(a, 0x7100001f | v << 10 | A64_REG[r] << 5) // cmp wr, #v
	} else {
		movw(a, T0, v)
		rrr(a, 0x6b00001f, 0, A64_REG[r], T0)
	}
	branch(a, 0x54000000 | CC[c], .A64_B19, l)
}

a64_br_cmp :: proc(a: ^Asm, c: Cond, r1, r2: Reg, l: Label) {
	rrr(a, 0x6b00001f, 0, A64_REG[r1], A64_REG[r2]) // cmp w1, w2
	branch(a, 0x54000000 | CC[c], .A64_B19, l)
}

a64_br_state64_below :: proc(a: ^Asm, off: u32, limit: int, l: Label) {
	load_imp(a, T0, limit)
	emit32(a, 0xf9400000 | T0 << 5 | T0) // ldr x12, [x12]
	ldst(a, 0xf9400000, T1, S, off, 8)
	rrr(a, 0xeb00001f, 0, T1, T0) // cmp x13, x12
	branch(a, 0x54000000 | CC[.Ltu], .A64_B19, l) // b.lo
}

a64_br_state64_below_field :: proc(a: ^Asm, off, limit: u32, l: Label) {
	ldst(a, 0xf9400000, T0, S, limit, 8)
	ldst(a, 0xf9400000, T1, S, off, 8)
	rrr(a, 0xeb00001f, 0, T1, T0) // cmp x13, x12
	branch(a, 0x54000000 | CC[.Ltu], .A64_B19, l) // b.lo
}

a64_br_state_byte_set :: proc(a: ^Asm, off: u32, l: Label) {
	ldst(a, 0x39400000, T0, S, off, 1) // ldrb w12, [state, #off]
	branch(a, 0x35000000 | T0, .A64_B19, l) // cbnz
}

a64_br_byte_clear :: proc(a: ^Asm, addr, mask: int, l: Label, nonzero: bool) {
	load_imp(a, T0, addr)
	emit32(a, 0x39400000 | T0 << 5 | T0) // ldrb w12, [x12]
	if mask < 0 {
		branch(a, (nonzero ? 0x35000000 : 0x34000000) | T0, .A64_B19, l) // cbnz, cbz
		return
	}
	load_imp(a, T1, mask)
	rrr(a, 0x6a00001f, 0, T0, T1) // tst w12, w13
	branch(a, 0x54000000 | CC[nonzero ? .Ne : .Eq], .A64_B19, l)
}

// The immr and imms fields of a 32-bit logical immediate: one run of ones.
@(private = "file")
logical :: proc(v: u32) -> u32 {
	lo := u32(intrinsics.count_trailing_zeros(v))
	n := u32(intrinsics.count_trailing_zeros(~(v >> lo)))
	assert(v != 0 && n < 32 && v >> lo == 1 << n - 1, "native: logical immediate")
	return (32 - lo) % 32 << 16 | (n - 1) << 10
}

// logical for any v that is one run of ones, or one but for one of zeros; ok
// false for the others.
@(private = "file")
logical_run :: proc(v: u32) -> (f: u32, ok: bool) {
	if v == 0 || v == max(u32) {return 0, false}
	if x := v >> u32(intrinsics.count_trailing_zeros(v)); x & (x + 1) == 0 {return logical(v), true}
	z := ~v
	lo := u32(intrinsics.count_trailing_zeros(z))
	if x := z >> lo; x & (x + 1) != 0 {return 0, false}
	n := u32(intrinsics.count_ones(z)) // zeros at lo ..< lo + n; the ones start at lo + n
	return (32 - (lo + n)) % 32 << 16 | (32 - n - 1) << 10, true
}

// A = (A & mask) << by, mask below 2^k ones.
a64_mask_shl :: proc(a: ^Asm, r: Reg, mask, by: u32) {
	d := A64_REG[r]
	emit32(a, 0x53000000 | (32 - by) << 16 | (u32(intrinsics.count_ones(mask)) - 1) << 10 | d << 5 | d) // ubfiz
}

// w12 = the RAM offset of the guest address in A, rounded down to align;
// to far when it is not RAM.
@(private = "file")
ram_index :: proc(a: ^Asm, far: Label, align: u32 = 1) {
	r := a.ram
	emit32(a, 0x7200001f | logical(r.outside) | A64_REG[.A] << 5) // tst wA, #outside
	branch(a, 0x54000000 | CC[.Ne], .A64_B19, far)
	emit32(a, 0x12000000 | logical((r.size - 1) &~ (align - 1)) | A64_REG[.A] << 5 | T0) // and w12, wA, #mask
}

// B64 and B128 copy into the field at s.off, through x13 or q0.
a64_load :: proc(a: ^Asm, s: Slow, far: Label) {
	ram_index(a, far)
	load_at(a, s)
}

// The load from [x23, x12].
@(private = "file")
load_at :: proc(a: ^Asm, s: Slow) {
	OPS :: [Width][2]u32 {
		.B8   = {0x38606800, 0x38e06800}, // ldrb, ldrsb w
		.B16  = {0x78606800, 0x78e06800}, // ldrh, ldrsh w
		.B32  = {0xb8606800, 0xb8606800}, // ldr w
		.B64  = {},
		.B128 = {},
	}
	ops := OPS
	switch s.w {
	case .B8, .B16, .B32:
		rrr(a, ops[s.w][1 if s.signed else 0], A64_REG[.A], RAM, T0) // [x23, x12]
	case .B64:
		rrr(a, 0xf8606800, T1, RAM, T0) // ldr x13, [x23, x12]
		ldst(a, 0xf9000000, T1, S, s.off, 8)
	case .B128:
		rrr(a, 0x3ce06800, 0, RAM, T0) // ldr q0, [x23, x12]
		a64_vec_ldst(a, .V0, s.off, true, s.base)
	}
}

// To guarded when a guard is set, to far when the address is not RAM or
// its page byte is set.
a64_store :: proc(a: ^Asm, s: Slow, far, guarded: Label) {
	store_index(a, 1, far, guarded)
	store_at(a, s)
}

// w12 = the RAM offset of the guest address in A, rounded down to align;
// to guarded when a guard is set, to far when the address is not RAM or
// its page byte is set.
@(private = "file")
store_index :: proc(a: ^Asm, align: u32, far, guarded: Label) {
	r := a.ram
	for g in r.guards {
		load_imp(a, T1, imp(a, g.addr))
		emit32(a, 0x39400000 | T1 << 5 | T1) // ldrb w13, [x13]
		emit32(a, 0x7200001f | logical(u32(g.mask)) | T1 << 5) // tst w13, #mask
		branch(a, 0x54000000 | CC[.Ne], .A64_B19, guarded)
	}
	ram_index(a, far, align)
	emit32(a, 0x53007c00 | r.page_shift << 16 | T0 << 5 | T1) // lsr w13, w12, #page_shift
	rrr(a, 0x38606800, T1, PAGES, T1) // ldrb w13, [x24, x13]
	branch(a, 0x35000000 | T1, .A64_B19, far) // cbnz
}

// The unaligned access s at the guest address in A, of the word or
// doubleword it rounds down to, at RAM offset x12: as a64_store, to far
// off the fast path and to guarded when a guard is set.
a64_unaligned :: proc(a: ^Asm, s: Slow, far, guarded: Label) {
	wide, _, _, store := unal_shape(s.unal)
	align := u32(8 if wide else 4)
	if store {
		store_index(a, align, far, guarded)
	} else {
		ram_index(a, far, align)
	}
	merge_at(a, s)
}

// The merge of the unaligned access s with the word or doubleword at
// [x23, x12], A the guest address: the count goes in w11 (C), the source
// shifts into place in x13 or x10 (the memory or B, the register's field),
// and eor, and, eor keep the other's bytes outside a mask of ones shifted
// as far in x16, as mem.LWL and the rest do.
@(private = "file")
merge_at :: proc(a: ^Asm, s: Slow) {
	wide, left, from_top, store := unal_shape(s.unal)
	ra, rb, rc := A64_REG[.A], A64_REG[.B], A64_REG[.C]
	sf := u32(0x80000000) if wide else 0
	size := u32(0x40000000) if wide else 0 // x for w in a load or store
	emit32(a, 0x531d7000 | ra << 5 | rc) // lsl w11, wA, #3
	if from_top {
		rrr(a, 0x4b000000, rc, ZR, rc) // neg w11, w11
		emit32(a, 0x11000000 | u32(56 if wide else 24) << 10 | rc << 5 | rc) // add w11, w11, #top
	}
	rrr(a, 0xb8606800 | size, T1, RAM, T0) // ldr x13, [x23, x12]
	ldst(a, 0xf9400000, rb, S, s.off, 8) // ldr x10, [x19, off]
	src, dst := u32(T1), rb
	if store {src, dst = rb, T1}
	sh := u32(0x1ac02000 if left else 0x1ac02400) | sf // lslv or lsrv
	rrr(a, sh, src, src, rc)
	emit32(a, 0x12800000 | sf | IP0) // movn x16, #0
	rrr(a, sh, IP0, IP0, rc)
	rrr(a, 0x4a000000 | sf, src, src, dst) // eor
	rrr(a, 0x0a000000 | sf, src, src, IP0) // and
	rrr(a, 0x4a000000 | sf, src, src, dst)
	if store {
		rrr(a, 0xb8206800 | size, src, RAM, T0) // str x, [x23, x12]
		return
	}
	if s.unal == .LWR {
		// The word's sign extends only with all four bytes loaded.
		part := new_label(a)
		emit32(a, 0x7200001f | logical(0x18) | rc << 5) // tst w11, #0x18
		branch(a, 0x54000000 | CC[.Ne], .A64_B19, part)
		emit32(a, 0x93407c00 | src << 5 | src) // sxtw
		ldst(a, 0xf9000000, src, S, s.off, 8)
		a64_return(a)
		bind(a, part)
		ldst(a, 0xb9000000, src, S, s.off, 4) // str w
		return
	}
	if !wide {emit32(a, 0x93407c00 | src << 5 | src)} // sxtw
	ldst(a, 0xf9000000, src, S, s.off, 8)
}

// The store to [x23, x12]. B64 and B128 copy the field at s.off (or zero)
// through x13 or q0.
@(private = "file")
store_at :: proc(a: ^Asm, s: Slow) {
	OPS :: [Width]u32 {
		.B8   = 0x38206800, // strb
		.B16  = 0x78206800, // strh
		.B32  = 0xb8206800, // str w
		.B64  = 0xf8206800, // str x
		.B128 = 0x3ca06800, // str q
	}
	ops := OPS
	src := A64_REG[.B]
	switch s.w {
	case .B8, .B16, .B32:
	case .B64:
		src = ZR
		if !s.zero {
			src = T1
			ldst(a, 0xf9400000, T1, S, s.off, 8)
		}
	case .B128:
		src = 0
		if s.zero {
			emit32(a, 0x6f00e400) // movi v0.2d, #0
		} else {
			a64_vec_ldst(a, .V0, s.off, false, s.base)
		}
	}
	rrr(a, ops[s.w], src, RAM, T0) // [x23, x12]
}

// The load or store s at byte C of the window: its address less x23 plus
// C makes the index in x12.
a64_window :: proc(a: ^Asm, s: Slow) {
	load_imp(a, T0, imp(a, a.ram.window))
	rrr(a, 0xcb000000, T0, T0, RAM) // sub x12, x12, x23
	if s.unal != .None {
		// An unaligned access rounds C down.
		wide, _, _, _ := unal_shape(s.unal)
		rc := A64_REG[.C]
		emit32(a, 0x12000000 | logical(~u32(7 if wide else 3)) | rc << 5 | rc) // and w11, w11, #mask
	}
	rrr(a, 0x8b000000, T0, T0, A64_REG[.C]) // add x12, x12, x11
	if s.unal != .None {
		merge_at(a, s)
	} else if s.store {
		store_at(a, s)
	} else {
		load_at(a, s)
	}
}

a64_call_label :: proc(a: ^Asm, l: Label) {
	branch(a, 0x94000000, .A64_B26, l) // bl
}

a64_return :: proc(a: ^Asm) {
	emit32(a, 0xd65f03c0) // ret
}

// A slow routine's call into the runtime keeps the link register on the stack.
a64_slow_frame :: proc(a: ^Asm, enter: bool) {
	emit32(a, 0xa9bf7bfd if enter else 0xa8c17bfd) // stp x29, x30, [sp, #-16]! / ldp x29, x30, [sp], #16
}

// ---------------------------------------------------------------- the EE's (recomp/r5900)

a64_state_zero :: proc(a: ^Asm, off: u32) {
	ldst(a, 0xb9000000, ZR, S, off, 4)
}

// arm64, state fields of a function that caches none: the 64-bit one at off =
// src sign-extended, or v, or the 64-bit one at from.
a64_store_sx :: proc(a: ^Asm, off: u32, src: Reg) {
	emit32(a, 0x93407c00 | A64_REG[src] << 5 | T0) // sxtw x12, w
	ldst(a, 0xf9000000, T0, S, off, 8)
}

a64_store_imm64 :: proc(a: ^Asm, off: u32, v: i32) {
	t := u32(ZR)
	switch {
	case v == 0:
	case v > 0:
		movw(a, T0, u32(v))
		t = T0
	case:
		n := ~u32(v) // movn, and movk of the high half where it is not ones
		emit32(a, 0x92800000 | (n & 0xffff) << 5 | T0)
		if n >> 16 != 0 {emit32(a, 0xf2a00000 | u32(v) >> 16 << 5 | T0)}
		t = T0
	}
	ldst(a, 0xf9000000, t, S, off, 8)
}

a64_copy64 :: proc(a: ^Asm, off, from: u32) {
	ldst(a, 0xf9400000, T0, S, from, 8)
	ldst(a, 0xf9000000, T0, S, off, 8)
}

// arm64: the f32 field at off into lane 0 of v, or it into the field.
a64_f32_ldst :: proc(a: ^Asm, v: Vreg, off: u32, store: bool) {
	ldst(a, 0xbd000000 if store else 0xbd400000, u32(v), S, off, 4)
}

a64_f32_get :: proc(a: ^Asm, r: Reg, v: Vreg) {emit32(a, 0x1e260000 | u32(v) << 5 | A64_REG[r])} // fmov w, s
a64_f32_put :: proc(a: ^Asm, v: Vreg, r: Reg) {emit32(a, 0x1e270000 | A64_REG[r] << 5 | u32(v))} // fmov s, w

// arm64: V2 = V0 op V1 of f32s as the host rounds, then to far where that may
// not be the PS2's (ps2/cpu fspecial): for .Fadd and .Fsub where the result
// is below 2^-100 or has exponent 255, for .Fmul and .Fdiv where it or an
// operand, whose fields are at x and y too, has exponent 0 or 255. An operand
// of exponent 255 makes a host result of exponent 255, or 0 as a divisor. A
// denormal one, which the PS2 reads as 0, does not move a sum of 2^-100 or
// more: the other operand is then 2^-101 or more, with half a last bit past
// every denormal. Uses A, B and C.
a64_f32_op :: proc(a: ^Asm, op: Vop, x, y: u32, far: Label) {
	OPS := #partial [Vop]u32{.Fadd = 0x1e202800, .Fsub = 0x1e203800, .Fmul = 0x1e200800, .Fdiv = 0x1e201800}
	A, B, C := A64_REG[.A], A64_REG[.B], A64_REG[.C]
	rrr(a, OPS[op], 2, 0, 1)
	if op == .Fadd || op == .Fsub {
		a64_f32_get(a, .C, .V2)
		emit32(a, 0x53000000 | 23 << 16 | 30 << 10 | C << 5 | C) // ubfx w11, w11, #23, #8
		emit32(a, 0x51000000 | 27 << 10 | C << 5 | C) // sub w11, w11, #27
		a64_br_cmp_imm(a, .Geu, .C, 255 - 27, far)
		return
	}
	EXP :: u32(0x7f800000)
	ccmp :: proc(a: ^Asm, n: u32) {emit32(a, 0x7a400800 | 1 << 12 | n << 5 | 4)} // ccmp wn, #0, #4, ne: Z stays set
	ldst(a, 0xb9400000, A, S, x, 4)
	emit32(a, 0x7200001f | logical(EXP) | A << 5) // tst w9, #EXP
	if y != x {
		ldst(a, 0xb9400000, B, S, y, 4)
		emit32(a, 0x12000000 | logical(EXP) | B << 5 | B) // and w10, w10, #EXP
		ccmp(a, B)
	}
	a64_f32_get(a, .C, .V2)
	emit32(a, 0x11400000 | 0x800 << 10 | C << 5 | C) // add w11, w11, #0x800000: bits 24-30 are 0 for 0 and 255
	emit32(a, 0x12000000 | logical(0x7f000000) | C << 5 | C) // and w11, w11, #0x7f000000
	ccmp(a, C)
	branch(a, 0x54000000 | CC[.Eq], .A64_B19, far)
}

// arm64: r = ps2/cpu fkey of the f32 bits in r: 0 for exponent 0, else the
// magnitude, negated when the sign is set. Uses C.
a64_f32_key :: proc(a: ^Asm, r: Reg) {
	d, c := A64_REG[r], A64_REG[.C]
	emit32(a, 0x12000000 | logical(0x7fffffff) | d << 5 | c) // and w11, w, #0x7fffffff
	emit32(a, 0x7200001f | logical(0x7f800000) | d << 5) // tst w, #EXP
	emit32(a, 0x1a800000 | ZR << 16 | 1 << 12 | c << 5 | c) // csel w11, w11, wzr, ne
	emit32(a, 0x7100001f | d << 5) // cmp w, #0
	emit32(a, 0x5a800400 | c << 16 | 0xa << 12 | c << 5 | d) // cneg w, w11, lt (csneg w, w11, w11, ge)
}

// arm64: bit at of the state field at off = A's bit 0. Uses B.
a64_state_bit :: proc(a: ^Asm, off, at: u32) {
	ldst(a, 0xb9400000, A64_REG[.B], S, off, 4)
	emit32(a, 0x33000000 | (32 - at) % 32 << 16 | A64_REG[.A] << 5 | A64_REG[.B]) // bfi w10, w9, #at, #1
	ldst(a, 0xb9000000, A64_REG[.B], S, off, 4)
}
