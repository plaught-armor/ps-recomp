// x86-64 encoding of the operations in asm.odin, for System V and Windows.
//
// rbx holds the guest state address plus Asm.rbx_bias and r12 the context
// pointer; T and LD live in r13d and r14d, which both ABIs keep across
// calls. With guest RAM, r15 holds its address and rbp that of its page
// bytes; in a function with a pinned import, r15 holds that import's
// address plus Asm.pin_bias instead, which both ABIs keep across calls too. A, B and C are
// eax, r10d and r11d: none is an argument register in either ABI, so moving
// arguments never overwrites one. rcx and rdx are temporaries inside one
// operation. The cached state fields live in esi, edi, r8d and r9d (on a
// wide Asm, the EE's on System V, 64-bit fields whole in rsi, rdi, r8 and
// r9), which only the cache moves touch: a call's arguments overwrite them after they
// are written back. Windows keeps rsi and rdi across calls, so a function
// with cached fields saves them.
package native

import "core:slice"

@(private = "file", rodata)
X64_REG := [Reg]u8{
	.A  = 0,
	.B  = 10,
	.C  = 11,
	.T  = 13,
	.LD = 14,
}

@(private = "file", rodata)
X64_CACHE := [CACHE_MAX]u8{6, 7, 8, 9}

@(private = "file")
RCX :: 1
@(private = "file")
RDX :: 2
@(private = "file")
RBX :: 3
@(private = "file")
RBP :: 5
@(private = "file")
R12 :: 12
@(private = "file")
R15 :: 15
// Asm.kreg[n] is in xmm(XMM_K + n).
@(private = "file")
XMM_K :: 12

@(private = "file", rodata)
SYSV_ARGS := [4]u8{7, 6, 2, 1} // rdi rsi rdx rcx
@(private = "file", rodata)
WIN_ARGS := [4]u8{1, 2, 8, 9} // rcx rdx r8 r9

// Prologue pushes four registers (six with RAM, and two more on Windows with
// cached fields) onto a stack that was 8 off alignment; this keeps calls
// aligned and, on Windows, reserves the 32-byte shadow area.
@(private = "file")
frame :: proc(a: ^Asm) -> u8 {
	return 40 if a.arch == .X64_Win else 8
}

@(private = "file")
rex :: proc(a: ^Asm, w: bool, r, b: u8) {
	v := u8(0x40)
	if w {v |= 8}
	if r >= 8 {v |= 4}
	if b >= 8 {v |= 1}
	if v != 0x40 {emit8(a, v)}
}

// An opcode of one byte, or two (0x0f xx).
@(private = "file")
opcode :: proc(a: ^Asm, op: u32) {
	if op > 0xff {emit8(a, u8(op >> 8))}
	emit8(a, u8(op))
}

// op with register operands; `reg` may be an opcode extension digit.
@(private = "file")
op_rr :: proc(a: ^Asm, w: bool, op: u32, reg, rm: u8) {
	rex(a, w, reg, rm)
	opcode(a, op)
	emit8(a, 0xc0 | (reg & 7) << 3 | rm & 7)
}

// op with a register and [base + off], the state at rbx by default; base
// is not rsp or r12, which need a SIB byte. rbx points Asm.rbx_bias past
// the state and r15 Asm.pin_bias past the pinned import, so the
// displacement is off less the bias.
@(private = "file")
op_state :: proc(a: ^Asm, w: bool, op: u32, reg: u8, off: u32, base: u8 = RBX) {
	d := state_disp(a, off, base)
	rex(a, w, reg, base)
	opcode(a, op)
	modrm_disp(a, reg, base, d)
}

// op_state's displacement of the field at off from base.
@(private = "file")
state_disp :: proc(a: ^Asm, off: u32, base: u8) -> i64 {
	assert(base & 7 != 4, "native: state base register")
	d := i64(off)
	if base == RBX {d -= i64(a.rbx_bias)}
	if base == R15 {
		assert(a.pin != "", "native: r15 as a field base with no pinned import")
		d -= i64(a.pin_bias)
	}
	return d
}

// The ModRM byte of reg and [base + d], and d, in 8 bits where it fits.
@(private = "file")
modrm_disp :: proc(a: ^Asm, reg, base: u8, d: i64) {
	if d >= -128 && d < 128 {
		emit8(a, 0x40 | (reg & 7) << 3 | base & 7, u8(i8(d)))
	} else {
		emit8(a, 0x80 | (reg & 7) << 3 | base & 7)
		emit32(a, u32(i32(d)))
	}
}

// A VEX prefix: pp the implied prefix (0 none, 1 0x66, 2 0xf3, 3 0xf2), m
// the opcode map (1 0x0f, 2 0x0f38, 3 0x0f3a), nds the extra source
// register, l the 256-bit form. An index register, where the operand has
// one, is below 8. The two-byte form where it can encode the op.
@(private = "file")
vex :: proc(a: ^Asm, pp, m: u8, w: bool, reg, nds, rm: u8, l: bool) {
	r := u8(0) if reg >= 8 else 0x80
	ll := u8(4) if l else 0
	if m == 1 && !w && rm < 8 {
		emit8(a, 0xc5, r | (~nds & 15) << 3 | ll | pp)
		return
	}
	b := u8(0) if rm >= 8 else 0x20
	ww := u8(0x80) if w else 0
	emit8(a, 0xc4, r | 0x40 | b | m, ww | (~nds & 15) << 3 | ll | pp)
}

// The legacy prefix byte of each VEX pp.
@(private = "file", rodata)
PP := [4]u8{0, 0x66, 0xf3, 0xf2}

// op's VEX map and last byte: op is 0x0fxx, 0x0f38xx or 0x0f3axx.
@(private = "file")
vex_map :: proc(op: u32) -> (m, b: u8) {
	switch op >> 8 {
	case 0x0f:
		return 1, u8(op)
	case 0x0f38:
		return 2, u8(op)
	case 0x0f3a:
		return 3, u8(op)
	}
	panic("native: VEX opcode")
}

// The ops of one source, whose VEX form has no extra source register.
@(private = "file")
vex_unary :: proc(op: u32) -> bool {
	switch op {
	case 0x0f6f, 0x0f7f, 0x0f70, 0x0f5b, 0x0f5a, 0x0f50, 0x0f6e, 0x0f7e, 0x0f3818, 0x0f385a, 0x0f3a00:
		return true
	}
	return false
}

// A vector op of reg and register rm: legacy SSE (the prefix pp as vex
// takes it, then rex and the op), or with Asm.wm.vex its VEX form, 256-bit
// with wm.ymm unless l says (0 128-bit, 1 256-bit). nds is the VEX extra
// source: by default reg for an op of two operands, none for one of one.
// reg may be an opcode digit, and reg or rm a general register (movd,
// movmskps). force: the VEX form outside a batch too, 128-bit there.
@(private = "file")
vop :: proc(a: ^Asm, pp: u8, op: u32, reg, rm: u8, nds := -1, w := false, l := -1, force := false) {
	if !a.wm.vex && !force {
		if pp != 0 {emit8(a, PP[pp])}
		op_rr(a, w, op, reg, rm)
		return
	}
	m, b := vex_map(op)
	n := u8(nds) if nds >= 0 else 0 if vex_unary(op) else reg
	vex(a, pp, m, w, reg, n, rm, a.wm.ymm if l < 0 else l == 1)
	emit8(a, b, 0xc0 | (reg & 7) << 3 | rm & 7)
}

// vop with the field at off from base as rm, as op_state addresses it.
@(private = "file")
vop_mem :: proc(a: ^Asm, pp: u8, op: u32, reg: u8, off: u32, base: u8, nds := -1, l := -1, force := false) {
	if !a.wm.vex && !force {
		if pp != 0 {emit8(a, PP[pp])}
		op_state(a, false, op, reg, off, base)
		return
	}
	d := state_disp(a, off, base)
	m, b := vex_map(op)
	n := u8(nds) if nds >= 0 else 0 if vex_unary(op) else reg
	vex(a, pp, m, false, reg, n, base, a.wm.ymm if l < 0 else l == 1)
	emit8(a, b)
	modrm_disp(a, reg, base, d)
}

// A shift of v by n, op 0x0f71 (16-bit lanes) or 0x0f72 (32-bit), digit
// 6 left, 2 right, 4 right arithmetic.
@(private = "file")
shift_imm :: proc(a: ^Asm, op: u32, digit: u8, v: Vreg, n: u8) {
	vop(a, 1, op, digit, u8(v), nds = int(v))
	emit8(a, n)
}

// The offset from r15 of a batch's copy of the pinned import's field at
// off (Wide_Mode.remap), its lane's half outside the 256-bit mode; -1 for
// a field with none, or a base not r15.
@(private = "file")
wide_at :: proc(a: ^Asm, off: u32, reg: u8) -> i64 {
	n := off / 16
	if !a.wm.vex || reg != R15 || off % 16 != 0 || n >= 64 || a.wm.remap & (1 << n) == 0 {return -1}
	at := a.wm.wide + 32 * n
	if !a.wm.ymm {
		assert(a.wm.lane >= 0, "native: a remapped field outside a lane")
		at += 16 * u32(a.wm.lane)
	}
	return i64(at)
}

// An op with no form in a batch's VEX code (Wide_Mode) drops the batch.
@(private = "file")
wide_none :: proc(a: ^Asm) {
	if a.wm.vex {a.wide_fail = true}
}

// A batch's start (Wide_Mode): each kreg's constant in both 128-bit halves,
// vinserti128 k, k, k, 1. With wm.vex already set.
x64_wide_begin :: proc(a: ^Asm) {
	for n in 0 ..< a.kregs {
		k := XMM_K + u8(n)
		vop(a, 1, 0x0f3a38, k, k, nds = int(k), l = 1)
		emit8(a, 1)
	}
}

// A batch's end: vzeroupper, after which legacy SSE code runs at no
// transition cost. The kregs keep their low halves.
x64_wide_end :: proc(a: ^Asm) {
	emit8(a, 0xc5, 0xf8, 0x77)
}

// op with a register and import slot k, [rip + disp32]; the displacement
// must end the instruction.
@(private = "file")
op_imp :: proc(a: ^Asm, w: bool, op: u32, reg: u8, k: int) {
	rex(a, w, reg, 0)
	opcode(a, op)
	emit8(a, (reg & 7) << 3 | 5)
	append(&a.imp_refs, Fixup{at = len(a.code), target = k, kind = .Rel32})
	emit32(a, 0)
}

// Group-1 instruction (digit d) with an immediate, short form when it fits.
@(private = "file")
op_imm :: proc(a: ^Asm, d, rm: u8, v: u32) {
	if i32(v) >= -128 && i32(v) < 128 {
		op_rr(a, false, 0x83, d, rm)
		emit8(a, u8(v))
	} else {
		op_rr(a, false, 0x81, d, rm)
		emit32(a, v)
	}
}

// jcc to l, or jmp when cc < 0: the rel32 form, which finish shortens to
// rel8 where the target is in its reach (x64_relax).
@(private = "file")
jump :: proc(a: ^Asm, cc: int, l: Label) {
	if cc < 0 {
		emit8(a, 0xe9)
	} else {
		emit8(a, 0x0f, 0x80 | u8(cc))
	}
	append(&a.jumps, Fixup{at = len(a.code), target = int(l), kind = .X64_Jmp if cc < 0 else .X64_Jcc})
	emit32(a, 0)
}

@(private = "file", rodata)
CC := [Cond]u8{
	.Eq  = 0x4,
	.Ne  = 0x5,
	.Lt  = 0xc,
	.Ge  = 0xd,
	.Le  = 0xe,
	.Gt  = 0xf,
	.Ltu = 0x2,
	.Geu = 0x3,
}

x64_prologue :: proc(a: ^Asm, state: int) {
	pushes := 4
	emit8(a, 0x53, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56) // push rbx r12 r13 r14
	if a.ram.base != "" || a.pin != "" {
		emit8(a, 0x41, 0x57, 0x55) // push r15 rbp
		pushes += 2
	}
	if win_cache(a) {
		emit8(a, 0x56, 0x57) // push rsi rdi
		pushes += 2
	}
	// The return address, the pushes and the frame: calls from the body
	// find rsp 16-aligned.
	assert((8 + 8 * pushes + int(frame(a))) % 16 == 0, "native: prologue leaves rsp unaligned")
	emit8(a, 0x48, 0x83, 0xec, frame(a)) // sub rsp, frame
	args := SYSV_ARGS if a.arch == .X64_SysV else WIN_ARGS
	op_rr(a, true, 0x89, args[0], R12) // mov r12, ctx
	op_imp(a, true, 0x8b, RBX, state) // mov rbx, [state]
	if a.pin != "" {
		assert((a.pin_bias == 0) == (a.pin_slot == ""), "native: pin bias without its slot")
		op_imp(a, true, 0x8b, R15, imp(a, a.pin_slot if a.pin_bias != 0 else a.pin)) // mov r15, [pin]
	} else if a.ram.base != "" {
		// RAM's address as is: op_ram indexes r15 with no displacement
		assert(a.pin_bias == 0, "native: a pin bias on RAM's register")
		op_imp(a, true, 0x8b, R15, imp(a, a.ram.base))
		op_imp(a, true, 0x8b, RBP, imp(a, a.ram.pages))
	}
	if a.round_zero {
		// MXCSR_RN put back at each exit is a constant: a debug build traps
		// (ud2) at an entry that finds the host's MXCSR is not it.
		when ODIN_DEBUG {x64_mxcsr_check(a)}
		x64_mxcsr(a, MXCSR_RZ)
	}
	x64_kreg_load(a)
}

// The registers of Asm.kreg from the state: at each entry, and after each
// call, which may change them (SysV's vector registers are all
// caller-saved).
@(private = "file")
x64_kreg_load :: proc(a: ^Asm) {
	for n in 0 ..< a.kregs {
		if a.wm.vex {
			vop_mem(a, 1, 0x0f385a, XMM_K + u8(n), a.kreg[n], RBX, l = 1) // vbroadcasti128, both halves
			continue
		}
		emit8(a, 0xf3)
		op_state(a, false, 0x0f6f, XMM_K + u8(n), a.kreg[n]) // movdqu
	}
}

// Trap unless MXCSR is MXCSR_RN but for its sticky exception flags (bits
// 0-5, which host code sets and nothing reads): sub rsp, 8; stmxcsr
// [rsp]; and dword [rsp], ~0x3f; cmp dword [rsp], MXCSR_RN; lea rsp,
// [rsp + 8] (keeps the flags); je over; ud2.
x64_mxcsr_check :: proc(a: ^Asm) {
	emit8(a, 0x48, 0x83, 0xec, 0x08)
	emit8(a, 0x0f, 0xae, 0x1c, 0x24)
	emit8(a, 0x81, 0x24, 0x24)
	emit32(a, 0xffff_ffc0)
	emit8(a, 0x81, 0x3c, 0x24)
	emit32(a, MXCSR_RN)
	emit8(a, 0x48, 0x8d, 0x64, 0x24, 0x08)
	emit8(a, 0x74, 0x02, 0x0f, 0x0b)
}

// The trampoline every host entry of a near function calls (Asm.near_state),
// emitted once per Asm. A host entry is `call tramp; ret` with its near
// entry right after, so [rsp] here is the ret's address and the near entry
// is one past it. The trampoline does the prologue's invariant part, calls
// the near entry and returns to that ret, which returns to the host: each
// return goes where its call came from (the return stack predicts both).
// rsp: 16-aligned here (the host's call and this call), 16-aligned after
// the four pushes, and the near entry's call leaves it 8 off, as a
// function's entry finds it.
x64_tramp :: proc(a: ^Asm, state: int) {
	emit8(a, 0x53, 0x41, 0x54, 0x41, 0x57, 0x55) // push rbx r12 r15 rbp
	op_rr(a, true, 0x89, SYSV_ARGS[0], R12) // mov r12, ctx
	op_imp(a, true, 0x8b, RBX, state) // mov rbx, [state]
	op_imp(a, true, 0x8b, R15, imp(a, a.ram.base))
	op_imp(a, true, 0x8b, RBP, imp(a, a.ram.pages))
	emit8(a, 0x48, 0x8b, 0x44, 0x24, 0x20) // mov rax, [rsp + 32]: the ret
	emit8(a, 0x48, 0xff, 0xc0) // inc rax: the near entry
	emit8(a, 0xff, 0xd0) // call rax
	emit8(a, 0x5d, 0x41, 0x5f, 0x41, 0x5c, 0x5b) // pop rbp r15 r12 rbx
	emit8(a, 0xc3)
	a.dx = 0
}

// A near function's entry: the host entry (call tramp; ret), then the near
// entry, which pushes the callee-saved registers the body changes beyond
// the trampoline's, r13 and r14, and rax to keep rsp 16-aligned. Returns
// the near entry's offset.
x64_near_entry :: proc(a: ^Asm) -> int {
	assert(a.has_tramp, "native: a near entry without the trampoline")
	emit8(a, 0xe8)
	append(&a.jumps, Fixup{at = len(a.code), target = int(a.tramp), kind = .Rel32})
	emit32(a, 0)
	emit8(a, 0xc3)
	at := len(a.code)
	// The return address and three pushes: calls from the body find rsp
	// 16-aligned.
	#assert((8 + 8 * 3) % 16 == 0)
	emit8(a, 0x41, 0x55, 0x41, 0x56, 0x50) // push r13 r14 rax
	a.dx = 0
	return at
}

x64_epilogue :: proc(a: ^Asm, ret := true) {
	if a.near_fn {
		emit8(a, 0x59, 0x41, 0x5e, 0x41, 0x5d) // pop rcx r14 r13
		if ret {emit8(a, 0xc3)}
		return
	}
	if a.round_zero && a.near == 0 {x64_mxcsr(a, MXCSR_RN)}
	emit8(a, 0x48, 0x83, 0xc4, frame(a)) // add rsp, frame
	if win_cache(a) {
		emit8(a, 0x5f, 0x5e) // pop rdi rsi
	}
	if a.ram.base != "" || a.pin != "" {
		emit8(a, 0x5d, 0x41, 0x5f) // pop rbp r15
	}
	emit8(a, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5b) // pop r14 r13 r12 rbx
	if ret {emit8(a, 0xc3)}
}

@(private = "file")
win_cache :: proc(a: ^Asm) -> bool {
	return a.arch == .X64_Win && len(a.cached) > 0
}

x64_cache_sync :: proc(a: ^Asm, k: int, off: u32, store: bool) {
	op_state(a, false, 0x89 if store else 0x8b, X64_CACHE[k], off)
}

// r = cached field k, or (to_cache) the field = r.
x64_cache_mov :: proc(a: ^Asm, r: Reg, k: int, to_cache: bool) {
	if to_cache {
		op_rr(a, false, 0x89, X64_REG[r], X64_CACHE[k])
	} else {
		op_rr(a, false, 0x89, X64_CACHE[k], X64_REG[r])
	}
}

x64_cache_imm :: proc(a: ^Asm, k: int, v: u32) {
	mov_imm_raw(a, X64_CACHE[k], v)
}

// ---- wide (Asm.wide): each cached field is a 64-bit one, whole in its
// register.

// Every cached field to the state (store) or from it, in place: a call of
// the set's stub (x64_cache_stubs) is shorter in many, but on gt4w costs
// more cycles than its bytes save (card 99).
x64_wide_sync :: proc(a: ^Asm, store: bool) {
	for off, k in a.cached {x64_cache_sync64(a, k, off, store)}
}

x64_cache_sync64 :: proc(a: ^Asm, k: int, off: u32, store: bool) {
	op_state(a, true, 0x89 if store else 0x8b, X64_CACHE[k], off)
}

// dst = the low (or, high, the high) word of cached field k.
x64_wide_load :: proc(a: ^Asm, dst: Reg, k: int, high: bool) {
	c, d := X64_CACHE[k], X64_REG[dst]
	if !high {
		op_rr(a, false, 0x89, c, d) // mov dst, ek
		return
	}
	op_rr(a, true, 0x89, c, d) // mov rdst, rk
	op_rr(a, true, 0xc1, 5, d) // shr rdst, 32
	emit8(a, 32)
}

// Cached field k's low (or, high, high) word = the value in ecx; the other
// word stays.
@(private = "file")
wide_store_rcx :: proc(a: ^Asm, k: int, high: bool) {
	c := X64_CACHE[k]
	if high {
		op_rr(a, false, 0x89, c, c) // mov ek, ek: clears the high word
		op_rr(a, true, 0xc1, 4, RCX) // shl rcx, 32
		emit8(a, 32)
	} else {
		op_rr(a, true, 0xc1, 5, c) // shr rk, 32
		emit8(a, 32)
		op_rr(a, true, 0xc1, 4, c) // shl rk, 32
		emit8(a, 32)
	}
	op_rr(a, true, 0x09, RCX, c) // or rk, rcx
}

// Cached 64-bit field k = src whole.
x64_wide_take :: proc(a: ^Asm, k: int, src: Reg) {
	op_rr(a, true, 0x89, X64_REG[src], X64_CACHE[k]) // mov rk, src
}

// The low (or, high, high) word of cached field k = src, through rcx.
x64_wide_store :: proc(a: ^Asm, k: int, src: Reg, high: bool) {
	op_rr(a, false, 0x89, X64_REG[src], RCX) // mov ecx, src
	wide_store_rcx(a, k, high)
}

x64_wide_store_imm :: proc(a: ^Asm, k: int, v: u32, high: bool) {
	if v == 0 {
		c := X64_CACHE[k]
		if high {
			op_rr(a, false, 0x89, c, c)
		} else {
			op_rr(a, true, 0xc1, 5, c)
			emit8(a, 32)
			op_rr(a, true, 0xc1, 4, c)
			emit8(a, 32)
		}
		return
	}
	mov_imm_raw(a, RCX, v)
	wide_store_rcx(a, k, high)
}

// op (0x8b mov r, field; 0x89 mov field, r; or an alu r, field form) on r
// and the 64-bit state field at off, cached or not.
x64_field64 :: proc(a: ^Asm, op: u32, r: Reg, off: u32) {
	k, high := cache_find(a, off)
	assert(!high, "native: 64-bit field at a cached one's high word")
	if k < 0 {
		op_state(a, true, op, X64_REG[r], off)
	} else if op == 0x89 {
		op_rr(a, true, 0x89, X64_REG[r], X64_CACHE[k]) // mov rk, r
	} else {
		op_rr(a, true, op, X64_REG[r], X64_CACHE[k]) // r op= rk
	}
}

// The 64-bit state field at off = the low word of r sign-extended (signed)
// or zero-extended: into a cached field's register in one movsxd or mov,
// else through r, whose high word changes.
x64_field_ext :: proc(a: ^Asm, off: u32, r: Reg, signed: bool) {
	k, high := cache_find(a, off)
	assert(!high, "native: 64-bit field at a cached one's high word")
	if k >= 0 {
		if signed {
			op_rr(a, true, 0x63, X64_CACHE[k], X64_REG[r]) // movsxd rk, r32
		} else {
			op_rr(a, false, 0x89, X64_REG[r], X64_CACHE[k]) // mov rk32, r32
		}
		return
	}
	if signed {x64_sx64(a, r)} else {x64_zx64(a, r)}
	op_state(a, true, 0x89, X64_REG[r], off)
}

// The 64-bit state field at off = v sign-extended.
x64_field_imm64 :: proc(a: ^Asm, off: u32, v: i32) {
	k, high := cache_find(a, off)
	assert(!high, "native: 64-bit field at a cached one's high word")
	if k < 0 {
		op_state(a, true, 0xc7, 0, off) // mov qword [rbx + off], imm32
		emit32(a, u32(v))
		return
	}
	c := X64_CACHE[k]
	if v >= 0 {
		mov_imm_raw(a, c, u32(v)) // zero-extends
	} else {
		op_rr(a, true, 0xc7, 0, c) // mov rk, imm32
		emit32(a, u32(v))
	}
}

// The reg, r/m form of a 64-bit alu op (ALU_OP's are r/m, reg).
x64_alu64_op :: proc(op: Alu) -> u32 {
	assert(op <= .Xor, "native: 64-bit alu op")
	return ALU_OP[op] + 2
}

x64_alu64 :: proc(a: ^Asm, op: Alu, dst, src: Reg) {
	assert(op <= .Xor, "native: 64-bit alu op")
	op_rr(a, true, ALU_OP[op], X64_REG[src], X64_REG[dst])
}

x64_alu64_imm :: proc(a: ^Asm, op: Alu, dst: Reg, v: i32) {
	d := X64_REG[dst]
	if op >= .Shl {
		assert(v >= 0 && v < 64, "native: 64-bit shift count")
		op_rr(a, true, 0xc1, ALU_DIGIT[op], d)
		emit8(a, u8(v))
	} else if v >= -128 && v < 128 {
		op_rr(a, true, 0x83, ALU_DIGIT[op], d)
		emit8(a, u8(i8(v)))
	} else {
		op_rr(a, true, 0x81, ALU_DIGIT[op], d)
		emit32(a, u32(v))
	}
}

x64_not64 :: proc(a: ^Asm, r: Reg) {
	op_rr(a, true, 0xf7, 2, X64_REG[r])
}

// movsxd r, r32
x64_sx64 :: proc(a: ^Asm, r: Reg) {
	op_rr(a, true, 0x63, X64_REG[r], X64_REG[r])
}

// mov r32, r32: clears the high word.
x64_zx64 :: proc(a: ^Asm, r: Reg) {
	op_rr(a, false, 0x89, X64_REG[r], X64_REG[r])
}

// dst = 1 when x c (imm: v; else the 64-bit field at off), else 0. dst is
// cleared before the compare, since xor sets the flags.
x64_cond64 :: proc(a: ^Asm, c: Cond, dst, x: Reg, off: u32, v: i32, imm: bool) {
	d, r := X64_REG[dst], X64_REG[x]
	op_rr(a, false, 0x31, d, d) // xor dst, dst
	if imm {
		if v == 0 {
			op_rr(a, true, 0x85, r, r) // test rx, rx: the flags of cmp rx, 0
		} else if v >= -128 && v < 128 {
			op_rr(a, true, 0x83, 7, r) // cmp rx, imm8
			emit8(a, u8(i8(v)))
		} else {
			op_rr(a, true, 0x81, 7, r) // cmp rx, imm32
			emit32(a, u32(v))
		}
	} else {
		x64_field64(a, 0x3b, x, off) // cmp rx, field
	}
	op_rr(a, false, 0x0f90 | u32(CC[c]), 0, d) // setcc dst8
}

// In a shared slow routine whose entries push a set (Asm.slow_set): the
// call of the stub of the set in the word the entry pushed, [rsp], which
// stores the caller's cached fields (store) or loads them. Uses rcx and rdx.
x64_slow_set_call :: proc(a: ^Asm, store: bool) {
	emit8(a, 0x8b, 0x0c, 0x24) // mov ecx, [rsp]
	emit8(a, 0xc1, 0xe9, SET_SHIFT) // shr ecx, SET_SHIFT: the set
	emit8(a, 0xc1, 0xe1, 5) // shl ecx, 5: 32 bytes a stub
	emit8(a, 0x48, 0x8d, 0x15) // lea rdx, [rip + stubs]
	append(&a.jumps, Fixup{at = len(a.code), target = int(a.set_store if store else a.set_load), kind = .Rel32})
	emit32(a, 0)
	emit8(a, 0x48, 0x01, 0xd1) // add rcx, rdx
	emit8(a, 0xff, 0xd1) // call rcx
	a.dx = 0
}

// A call of the stub at l (Cache_Set's store_at or load_at), which moves
// only the cached registers: MXCSR, rcx and rdx stay.
x64_call_stub :: proc(a: ^Asm, l: Label) {
	emit8(a, 0xe8)
	append(&a.jumps, Fixup{at = len(a.code), target = int(l), kind = .Rel32})
	emit32(a, 0)
}

// The stubs of Asm.sets: the stores, one per 32 bytes from set_store, then
// the loads from set_load. Set 0's are a bare ret.
x64_cache_stubs :: proc(a: ^Asm) {
	#assert(4 * 7 + 1 <= 32)
	for store in ([2]bool{true, false}) {
		bind(a, a.set_store if store else a.set_load)
		for s in a.sets {
			at := len(a.code)
			if s.n > 0 {bind(a, s.store_at if store else s.load_at)}
			a.rbx_bias = s.bias
			for k in 0 ..< s.n {x64_cache_sync64(a, k, s.offs[k], store)}
			emit8(a, 0xc3)
			for len(a.code) < at + 32 {emit8(a, 0xcc)}
		}
	}
}

x64_state_load :: proc(a: ^Asm, dst: Reg, off: u32) {
	op_state(a, false, 0x8b, X64_REG[dst], off)
}

x64_state_store :: proc(a: ^Asm, off: u32, src: Reg) {
	op_state(a, false, 0x89, X64_REG[src], off)
}

// dst is cleared before the compare, since xor sets the flags; rcx holds x.
x64_state64_cond :: proc(a: ^Asm, c: Cond, dst: Reg, x, y: u32, zero: bool) {
	d := X64_REG[dst]
	op_rr(a, false, 0x31, d, d) // xor dst, dst
	// A wide Asm's cached fields compare in their registers.
	kx, ky := cache_index(a, x), -1 if zero else cache_index(a, y)
	if a.wide && zero && kx >= 0 {
		op_rr(a, true, 0x85, X64_CACHE[kx], X64_CACHE[kx]) // test rkx, rkx
	} else if a.wide && kx >= 0 && ky >= 0 {
		op_rr(a, true, 0x39, X64_CACHE[ky], X64_CACHE[kx]) // cmp rkx, rky
	} else if a.wide && kx >= 0 {
		op_state(a, true, 0x3b, X64_CACHE[kx], y) // cmp rkx, [rbx + y]
	} else if a.wide && ky >= 0 {
		op_state(a, true, 0x8b, RCX, x) // mov rcx, [rbx + x]
		op_rr(a, true, 0x39, X64_CACHE[ky], RCX) // cmp rcx, rky
	} else if zero {
		op_state(a, true, 0x83, 7, x) // cmp qword [rbx + x], 0
		emit8(a, 0)
	} else {
		op_state(a, true, 0x8b, RCX, x) // mov rcx, [rbx + x]
		op_state(a, true, 0x3b, RCX, y) // cmp rcx, [rbx + y]
	}
	op_rr(a, false, 0x0f90 | u32(CC[c]), 0, d) // setcc dst8
}

x64_state_store_imm :: proc(a: ^Asm, off: u32, v: u32) {
	op_state(a, false, 0xc7, 0, off)
	emit32(a, v)
}

// A wide Asm's (the EE's) v under 128 takes the sign-extended imm8 form;
// the others keep imm32, so their code stays as it was.
x64_state_add64 :: proc(a: ^Asm, off: u32, v: u32, sub: bool) {
	assert(v < 1 << 31, "native: add64 immediate")
	if a.wide && v < 128 {
		op_state(a, true, 0x83, 5 if sub else 0, off) // sub or add qword [rbx + off], imm8
		emit8(a, u8(v))
		return
	}
	op_state(a, true, 0x81, 5 if sub else 0, off) // sub or add qword [rbx + off], imm32
	emit32(a, v)
}

x64_mov_imm :: proc(a: ^Asm, dst: Reg, v: u32) {
	mov_imm_raw(a, X64_REG[dst], v)
}

@(private = "file")
mov_imm_raw :: proc(a: ^Asm, r: u8, v: u32) {
	if v == 0 {
		op_rr(a, false, 0x31, r, r)
		return
	}
	rex(a, false, 0, r)
	emit8(a, 0xb8 | r & 7)
	emit32(a, v)
}

x64_mov :: proc(a: ^Asm, dst, src: Reg) {
	op_rr(a, false, 0x89, X64_REG[src], X64_REG[dst])
}

@(private = "file", rodata)
ALU_OP := [Alu]u32{
	.Add = 0x01,
	.Sub = 0x29,
	.And = 0x21,
	.Or  = 0x09,
	.Xor = 0x31,
	.Shl = 4, // shifts: digit of d3 / c1
	.Shr = 5,
	.Sar = 7,
}

@(private = "file", rodata)
ALU_DIGIT := [Alu]u8{
	.Add = 0,
	.Sub = 5,
	.And = 4,
	.Or  = 1,
	.Xor = 6,
	.Shl = 4,
	.Shr = 5,
	.Sar = 7,
}

x64_alu :: proc(a: ^Asm, op: Alu, dst, src: Reg) {
	switch op {
	case .Add, .Sub, .And, .Or, .Xor:
		op_rr(a, false, ALU_OP[op], X64_REG[src], X64_REG[dst])
	case .Shl, .Shr, .Sar:
		op_rr(a, false, 0x89, X64_REG[src], RCX) // mov ecx, src
		op_rr(a, false, 0xd3, ALU_DIGIT[op], X64_REG[dst])
	}
}

x64_alu_imm :: proc(a: ^Asm, op: Alu, dst: Reg, v: u32) {
	switch op {
	case .Add, .Sub, .And, .Or, .Xor:
		op_imm(a, ALU_DIGIT[op], X64_REG[dst], v)
	case .Shl, .Shr, .Sar:
		assert(v < 32, "native: shift count")
		op_rr(a, false, 0xc1, ALU_DIGIT[op], X64_REG[dst])
		emit8(a, u8(v))
	}
}

// Without lzcnt, which baseline x86-64 lacks: 31 less the highest set bit,
// that taken as -1 for 0. Uses ecx.
x64_clz :: proc(a: ^Asm, dst: Reg) {
	d := X64_REG[dst]
	emit8(a, 0xb9, 0xff, 0xff, 0xff, 0xff) // mov ecx, -1
	op_rr(a, false, 0x0fbd, d, d) // bsr d, d
	op_rr(a, false, 0x0f44, d, RCX) // cmovz d, ecx
	op_rr(a, false, 0xf7, 3, d) // neg d
	op_imm(a, ALU_DIGIT[.Add], d, 31)
}

x64_not :: proc(a: ^Asm, dst: Reg) {
	op_rr(a, false, 0xf7, 2, X64_REG[dst])
}

// RDX = the address in import base, loaded from its slot unless rdx holds
// it already (Asm.dx).
@(private = "file")
x64_dx :: proc(a: ^Asm, base: string) -> u8 {
	k := imp(a, base)
	if a.dx != k + 1 {
		op_imp(a, true, 0x8b, RDX, k) // mov rdx, [slot]
		a.dx = k + 1
	}
	return RDX
}

// movdqu of the field at off: in the state, or from the address in import
// base, through r15 when it is the pinned import, else through rdx.
x64_vec_ldst :: proc(a: ^Asm, v: Vreg, off: u32, store: bool, base := "") {
	reg: u8 = RBX
	for n in 0 ..< a.kregs {
		if base != "" || a.kreg[n] != off {continue}
		assert(!store, "native: a store to a field held in a register")
		vop(a, 1, 0x0f6f, u8(v), XMM_K + u8(n)) // movdqa v, xmm
		return
	}
	if base != "" && base == a.pin {
		reg = R15
	} else if base != "" {
		reg = x64_dx(a, base)
	}
	op := u32(0x0f7f if store else 0x0f6f) // movdqu
	if w := wide_at(a, off, reg); w >= 0 {
		// a batch's copy: both lanes (256-bit), or this lane's half
		vop_mem(a, 2, op, u8(v), u32(w), R15)
		return
	}
	if a.wm.vex && reg == R15 && store && off < a.wm.wide {
		// a batch commits nothing to the pinned import before its checks
		a.wide_fail = true
		return
	}
	if a.wm.ymm {
		if store {
			a.wide_fail = true
			return
		}
		vop_mem(a, 1, 0x0f385a, u8(v), off, reg) // vbroadcasti128: the field in both lanes
		return
	}
	vop_mem(a, 2, op, u8(v), off, reg)
}

// Through rdx = buf and xmm0.
x64_vec_funnel8 :: proc(a: ^Asm, dst, lo, hi: u32, buf: int) {
	wide_none(a)
	op_imp(a, true, 0x8b, RDX, buf) // mov rdx, [slot]
	a.dx = buf + 1
	x64_vec_ldst(a, .V0, lo, false)
	emit8(a, 0xf3, 0x0f, 0x7f, 0x02) // movdqu [rdx], xmm0
	x64_vec_ldst(a, .V0, hi, false)
	emit8(a, 0xf3, 0x0f, 0x7f, 0x42, 0x10) // movdqu [rdx + 16], xmm0
	assert(X64_REG[.A] == 0, "native: funnel index register")
	emit8(a, 0xf3, 0x0f, 0x6f, 0x04, 0x02) // movdqu xmm0, [rdx + rax]
	x64_vec_ldst(a, .V0, dst, true)
}

// Through r15 when base is the pinned import, else rdx = the import's
// address.
x64_vec_ldst_at :: proc(a: ^Asm, v: Vreg, base: string, store: bool) {
	assert(X64_REG[.A] == 0 && u8(v) < 8, "native: vector index register")
	if a.wm.vex && (a.wm.ymm || base == a.pin) {
		// a batch: one lane's access, and none of a field it may hold apart
		a.wide_fail = true
		return
	}
	if a.wm.vex {
		x64_dx(a, base)
		vex(a, 2, 1, false, u8(v), 0, RDX, false)
		emit8(a, 0x7f if store else 0x6f, 0x04 | u8(v) << 3, 0x02) // vmovdqu [rdx + rax]
		return
	}
	if base == a.pin {
		// movdqu [r15 + rax - pin_bias]
		emit8(a, 0xf3, 0x41, 0x0f, 0x7f if store else 0x6f)
		d := -i64(a.pin_bias)
		switch {
		case d == 0:
			emit8(a, 0x04 | u8(v) << 3, 0x07)
		case d >= -128:
			emit8(a, 0x44 | u8(v) << 3, 0x07, u8(i8(d)))
		case:
			emit8(a, 0x84 | u8(v) << 3, 0x07)
			emit32(a, u32(i32(d)))
		}
		return
	}
	x64_dx(a, base)
	emit8(a, 0xf3, 0x0f, 0x7f if store else 0x6f, 0x04 | u8(v) << 3, 0x02) // movdqu [rdx + rax]
}

x64_vec_op :: proc(a: ^Asm, op: Vop, dst, src: Vreg) {
	OPS :: [Vop]u32 {
		.Or       = 0x0feb, // por
		.Add16    = 0x0ffd, // paddw
		.Sub32    = 0x0ffa, // psubd
		.Max16    = 0x0fee, // pmaxsw
		.Min16    = 0x0fea, // pminsw
		.Gt16     = 0x0f65, // pcmpgtw
		.Nor      = 0x0feb, // por, then pxor with all ones
		.Zip_Lo8  = 0x0f60, // punpcklbw
		.Zip_Hi8  = 0x0f68, // punpckhbw
		.Zip_Lo64 = 0x0f6c, // punpcklqdq
		.Zip_Hi64 = 0x0f6d, // punpckhqdq
		.Zip_Lo16 = 0x0f61, // punpcklwd
		.Even8    = 0x0f67, // packuswb, of the words masked to their low bytes
		.Even16   = 0x0f6b, // packssdw, of the dwords sign-extended from their low halves
		.And      = 0x0fdb, // pand
		.Andn     = 0x0fdf, // pandn
		.Eq32     = 0x0f76, // pcmpeqd
		.Fadd     = 0x0f58, // addps
		.Fsub     = 0x0f5c, // subps
		.Fmul     = 0x0f59, // mulps
		.Fdiv     = 0x0f5e, // divps
		.Itof     = 0x0f5b, // cvtdq2ps
		.Ftoi     = 0x0f5b, // cvttps2dq
		.Gt32     = 0x0f66, // pcmpgtd
		.Xor      = 0x0fef, // pxor
		.Sub8     = 0x0ff8, // psubb
		.Zip_Lo32 = 0x0f62, // punpckldq
		.Zip_Hi32 = 0x0f6a, // punpckhdq
		.Dup16    = 0x0f70, // pshuflw, then pshufhw, of lanes 0
		.Adds16   = 0x0fed, // paddsw
		.Addu8    = 0x0fdc, // paddusb
		.Add32    = 0x0ffe, // paddd
		.Addu32   = 0x0ffe, // paddd, then por of where the sum is below dst
		.Madd16   = 0x0ff5, // pmaddwd
		.Sub16    = 0x0ff9, // psubw
		.Add8     = 0x0ffc, // paddb
		.Eq16     = 0x0f75, // pcmpeqw
		.Zip_Hi16 = 0x0f69, // punpckhwd
		.Adds8    = 0x0fec, // paddsb
		.Subs8    = 0x0fe8, // psubsb
		.Subs16   = 0x0fe9, // psubsw
		.Addu16   = 0x0fdd, // paddusw
		.Subu8    = 0x0fd8, // psubusb
		.Subu16   = 0x0fd9, // psubusw
		.Subu32   = 0x0ffa, // psubd, then pand with where dst is above src
		.Adds32   = 0x0ffe, // paddd, then the saturated value where it overflowed
		.Subs32   = 0x0ffa, // psubd, likewise
		.Gt8      = 0x0f64, // pcmpgtb
		.Eq8      = 0x0f74, // pcmpeqb
		.Max32    = 0x0f66, // pcmpgtd, then a select
		.Min32    = 0x0f66, // pcmpgtd, then a select
		.Abs16    = 0x0fee, // pmaxsw of src and 0 - src, saturating
		.Abs32    = 0x0ffa, // psubd of the sign mask from src ^ it, then paddd of where that is negative
		.Even32   = 0x0fc6, // shufps 0x88
		.Min32p   = 0x0f5d, // minps
		.Widen_Lo = 0x0f5a, // cvtps2pd
		.Widen_Hi = 0x0f12, // movhlps, then cvtps2pd
		.Narrow   = 0x0f5a, // cvtpd2ps of each, then movlhps
		.Fmul64   = 0x0f59, // mulpd
		.Lt64f    = 0x0fc2, // cmppd 1
		.Andf     = 0x0f54, // andps
		.Orf      = 0x0f56, // orps
		.Xorf     = 0x0f57, // xorps
	}
	ops := OPS
	sse :: proc(a: ^Asm, op: u32, dst, src: Vreg, ps := false) {
		vop(a, 0 if ps else 1, op, u8(dst), u8(src))
	}
	if op == .Even8 {
		sse(a, 0x0f75, .V2, .V2) // pcmpeqw: all ones
		shift_imm(a, 0x0f71, 2, .V2, 8) // psrlw v2, 8
		sse(a, 0x0fdb, dst, .V2) // pand
		sse(a, 0x0fdb, src, .V2)
	}
	if op == .Even16 {
		for r in ([2]Vreg{dst, src}) {
			shift_imm(a, 0x0f72, 6, r, 16) // pslld r, 16
			shift_imm(a, 0x0f72, 4, r, 16) // psrad r, 16
		}
	}
	if op == .Dup16 {
		vop(a, 3, ops[op], u8(dst), u8(src)) // pshuflw
		emit8(a, 0)
		vop(a, 2, ops[op], u8(dst), u8(dst)) // pshufhw
		emit8(a, 0)
		return
	}
	if op == .Subu32 {
		// Unsigned above as signed after flipping the sign bits.
		sse(a, 0x0f76, .V3, .V3) // pcmpeqd: all ones
		shift_imm(a, 0x0f72, 6, .V3, 31) // pslld v3, 31
		x64_vec_copy(a, .V2, .V3)
		sse(a, 0x0fef, .V2, dst) // pxor
		sse(a, 0x0fef, .V3, src)
		sse(a, 0x0f66, .V2, .V3) // pcmpgtd
		sse(a, ops[op], dst, src)
		sse(a, 0x0fdb, dst, .V2) // pand
		return
	}
	if op == .Adds32 || op == .Subs32 {
		// Overflowed where the result's sign differs from dst's and src's
		// (add) or from dst's where src's does (subtract); the saturated
		// value is dst's sign mask ^ 0x7fffffff.
		x64_vec_copy(a, .V2, dst)
		sse(a, ops[op], dst, src)
		if op == .Adds32 {sse(a, 0x0fef, src, dst)} else {sse(a, 0x0fef, src, .V2)} // pxor
		x64_vec_copy(a, .V3, dst)
		sse(a, 0x0fef, .V3, .V2) // pxor
		sse(a, 0x0fdb, .V3, src) // pand
		shift_imm(a, 0x0f72, 4, .V3, 31) // psrad v3, 31
		shift_imm(a, 0x0f72, 4, .V2, 31) // psrad v2, 31
		sse(a, 0x0f76, src, src) // pcmpeqd: all ones
		shift_imm(a, 0x0f72, 2, src, 1) // psrld src, 1
		sse(a, 0x0fef, .V2, src) // pxor
		sse(a, 0x0fdb, .V2, .V3) // pand
		sse(a, 0x0fdf, .V3, dst) // pandn
		sse(a, 0x0feb, .V2, .V3) // por
		x64_vec_copy(a, dst, .V2)
		return
	}
	if op == .Max32 || op == .Min32 {
		// The mask of where dst wins, then dst & it | src &~ it.
		if op == .Max32 {
			x64_vec_copy(a, .V2, dst)
			sse(a, ops[op], .V2, src)
		} else {
			x64_vec_copy(a, .V2, src)
			sse(a, ops[op], .V2, dst)
		}
		sse(a, 0x0fdb, dst, .V2) // pand
		sse(a, 0x0fdf, .V2, src) // pandn
		sse(a, 0x0feb, dst, .V2) // por
		return
	}
	if op == .Abs16 {
		sse(a, 0x0fef, dst, dst) // pxor: 0
		sse(a, 0x0fe9, dst, src) // psubsw
		sse(a, ops[op], dst, src)
		return
	}
	if op == .Abs32 {
		// 0x80000000 comes out as itself, negative, and the paddd of
		// its sign mask makes it 0x7fffffff.
		x64_vec_copy(a, .V2, src)
		shift_imm(a, 0x0f72, 4, .V2, 31) // psrad v2, 31
		if dst != src {x64_vec_copy(a, dst, src)}
		sse(a, 0x0fef, dst, .V2) // pxor
		sse(a, ops[op], dst, .V2)
		x64_vec_copy(a, .V2, dst)
		shift_imm(a, 0x0f72, 4, .V2, 31) // psrad v2, 31
		sse(a, 0x0ffe, dst, .V2) // paddd
		return
	}
	if op == .Even32 {
		sse(a, ops[op], dst, src, ps = true)
		emit8(a, 0x88)
		return
	}
	if (op == .Widen_Lo || op == .Widen_Hi) && a.wm.ymm {
		// Each lane's f32 pair, quadwords 0 and 2 (Lo) or 1 and 3 (Hi), to
		// the low half, then widened: f64 lanes in lane order, two a lane.
		vop(a, 1, 0x0f3a00, u8(dst), u8(src), w = true) // vpermq
		emit8(a, 0xd8 if op == .Widen_Lo else 0xdd)
		sse(a, 0x0f5a, dst, dst, ps = true) // vcvtps2pd ymm, xmm
		return
	}
	if op == .Widen_Hi {
		sse(a, ops[op], dst, src, ps = true)
		sse(a, 0x0f5a, dst, dst, ps = true) // cvtps2pd
		return
	}
	if op == .Narrow && a.wm.ymm {
		// Widen's inverse: f32 pairs (lane 0 0-1, lane 1 0-1) from dst and
		// (lane 0 2-3, lane 1 2-3) from src, joined, then each lane's in
		// its half.
		sse(a, ops[op], dst, dst) // vcvtpd2ps xmm, ymm
		sse(a, ops[op], src, src)
		vop(a, 1, 0x0f3a18, u8(dst), u8(src), l = 1) // vinsertf128 dst, dst, src, 1
		emit8(a, 1)
		vop(a, 1, 0x0f3a00, u8(dst), u8(dst), w = true) // vpermq
		emit8(a, 0xd8)
		return
	}
	if op == .Narrow {
		sse(a, ops[op], dst, dst)
		sse(a, ops[op], src, src)
		sse(a, 0x0f16, dst, src, ps = true) // movlhps
		return
	}
	if op == .Lt64f {
		sse(a, ops[op], dst, src)
		emit8(a, 1)
		return
	}
	if op == .Addu32 {
		// Unsigned below as signed after flipping the sign bits.
		sse(a, 0x0f6f, .V2, dst) // movdqa
		sse(a, ops[op], dst, src)
		sse(a, 0x0f76, .V3, .V3) // pcmpeqd: all ones
		shift_imm(a, 0x0f72, 6, .V3, 31) // pslld v3, 31
		sse(a, 0x0fef, .V2, .V3) // pxor
		sse(a, 0x0fef, .V3, dst)
		sse(a, 0x0f66, .V2, .V3) // pcmpgtd
		sse(a, 0x0feb, dst, .V2) // por
		return
	}
	if op == .Ftoi {
		vop(a, 2, ops[op], u8(dst), u8(src)) // cvttps2dq
		return
	}
	sse(a, ops[op], dst, src, op == .Fadd || op == .Fsub || op == .Fmul || op == .Fdiv || op == .Itof || op == .Ftoi || op == .Min32p || op == .Widen_Lo || op == .Andf || op == .Orf || op == .Xorf)
	if op == .Nor {
		sse(a, 0x0f76, .V2, .V2) // pcmpeqd: all ones
		sse(a, 0x0fef, dst, .V2) // pxor
	}
}

x64_float_op :: proc(a: ^Asm, op: Vop, dst, src: Reg) {
	SS :: #partial [Vop]u32 {
		.Fadd = 0x0f58, // addss
		.Fsub = 0x0f5c, // subss
		.Fmul = 0x0f59, // mulss
		.Fdiv = 0x0f5e, // divss
	}
	ss := SS
	wide_none(a)
	emit8(a, 0x66)
	op_rr(a, false, 0x0f6e, u8(Vreg.V0), X64_REG[dst]) // movd
	emit8(a, 0x66)
	op_rr(a, false, 0x0f6e, u8(Vreg.V1), X64_REG[src])
	emit8(a, 0xf3)
	op_rr(a, false, ss[op], u8(Vreg.V0), u8(Vreg.V1))
	emit8(a, 0x66)
	op_rr(a, false, 0x0f7e, u8(Vreg.V0), X64_REG[dst]) // movd back
}

x64_float_sqrt :: proc(a: ^Asm, r: Reg) {
	wide_none(a)
	emit8(a, 0x66)
	op_rr(a, false, 0x0f6e, u8(Vreg.V0), X64_REG[r]) // movd
	emit8(a, 0xf3)
	op_rr(a, false, 0x0f51, u8(Vreg.V0), u8(Vreg.V0)) // sqrtss
	emit8(a, 0x66)
	op_rr(a, false, 0x0f7e, u8(Vreg.V0), X64_REG[r]) // movd back
}

// float_div_rn's and float_sqrt_rn's hot path, with MXCSR rounding toward
// zero: the f32 bits in A (and B for div) to V0 (V1), widened to V2 (V3),
// divided or square-rooted in f64, and the f64 bits rounded to f32 nearest
// in rax: plus half an f32 ulp (bit 28) and less the exponent rebias
// (1023 - 127) << 52 in one add of RN_ADD, then the low 29 bits dropped.
// No tie arises (float_div_rn), so none is broken to even. A quotient's
// sign is the xor of the operands' (B), not taken off rax: it is bit 34
// after the shift, past the 32 bits A keeps.
// A result whose f32 exponent is not 1..254, or a negative root, goes to
// far, with V0 and V1 still the operands. The rebias wraps an f64 exponent
// under 1023 - 127 (zero too) to 1152 or more, out of that range.
@(private)
x64_float_rn :: proc(a: ^Asm, far: Label, div: bool) {
	RN_ADD :: u64(0xc800_0000_1000_0000) // 2^28 - (1023 - 127) << 52, mod 2^64
	A, B, C := X64_REG[.A], X64_REG[.B], X64_REG[.C]
	V0, V1, V2, V3 := u8(Vreg.V0), u8(Vreg.V1), u8(Vreg.V2), u8(Vreg.V3)
	wide_none(a)
	if a.isa >= .AVX512 {
		x64_float_rn_sae(a, far, div)
		return
	}
	emit8(a, 0x66)
	op_rr(a, false, 0x0f6e, V0, A) // movd
	emit8(a, 0xf3)
	op_rr(a, false, 0x0f5a, V2, V0) // cvtss2sd
	if div {
		emit8(a, 0x66)
		op_rr(a, false, 0x0f6e, V1, B)
		emit8(a, 0xf3)
		op_rr(a, false, 0x0f5a, V3, V1)
		emit8(a, 0xf2)
		op_rr(a, false, 0x0f5e, V2, V3) // divsd
		op_rr(a, false, 0x31, A, B) // xor: the sign to B
		op_imm(a, 4, B, 0x80000000) // and
	} else {
		emit8(a, 0xf2)
		op_rr(a, false, 0x0f51, V2, V2) // sqrtsd
	}
	rex(a, true, 0, C)
	emit8(a, 0xb8 | C & 7) // mov rcx, imm64
	emit32(a, u32(RN_ADD & 0xffff_ffff))
	emit32(a, u32(RN_ADD >> 32))
	emit8(a, 0x66)
	op_rr(a, true, 0x0f7e, V2, A) // movq rax, xmm2
	op_rr(a, true, 0x01, C, A) // add
	op_rr(a, true, 0xc1, 5, A) // shr 29
	emit8(a, 29)
	// In range when the f32 exponent, now bits 23-33, is 1..254; a
	// quotient's sign bit, now bit 34, is masked off, a root's puts ecx
	// past the range too.
	op_rr(a, true, 0x89, A, C)
	op_rr(a, true, 0xc1, 5, C) // shr 23
	emit8(a, 23)
	if div {op_imm(a, 4, C, 0x7ff)} // and
	op_imm(a, 5, C, 1) // sub
	op_imm(a, 7, C, 254) // cmp
	jump(a, int(CC[.Geu]), far)
	// An in-range root is under 2^31 already.
	if div {op_rr(a, false, 0x09, B, A)} // or the sign in, bit 34 cleared
}

// dst = the i32 lanes of x as f32 rounded to nearest, whatever MXCSR's
// rounding: vcvtdq2ps zmm16, zmm(x) {rn-sae}, then vmovaps dst, xmm16
// (ymm16 in the 256-bit mode). Embedded rounding takes the 512-bit form;
// zmm16 has no legacy SSE alias, so the op leaves xmm0-15's upper state
// clean, and the move zeroes dst above its 128 (or 256) bits. A zero
// idiom then clears zmm16 itself: with its upper bits left nonzero, Zen 4
// ran sotc's main thread 1-2% slower, in code after the program's host
// calls that the op never touched (card 192).
x64_itof_rn :: proc(a: ^Asm, dst, x: u8) {
	assert(dst < 8 && x < 8, "native: x64_itof_rn register")
	// EVEX.512.0F.W0 5B /r, b set with L'L 00: {rn-sae}. P0: R set, X
	// set, B set, R' clear (reg 16), map 0F; P1: vvvv 1111, pp none; P2:
	// b and V' (inverted).
	emit8(a, 0x62, 0xe1, 0x7c, 0x18, 0x5b, 0xc0 | x)
	// EVEX.128 (256).0F.W0 28 /r: R set, X clear (rm 16), B set, R' set.
	emit8(a, 0x62, 0xb1, 0x7c, a.wm.ymm ? 0x28 : 0x08, 0x28, 0xc0 | dst << 3)
	// vpxord xmm16, xmm16, xmm16 (EVEX.128.66.0F.W0 EF): R and B set, X
	// and R' clear (reg and rm 16); vvvv 1111 and V' clear (inverted: 16),
	// pp 66.
	emit8(a, 0x62, 0xa1, 0x7d, 0x00, 0xef, 0xc0)
}

// x64_float_rn on AVX-512: vdivss or vsqrtss with embedded round to
// nearest ({rn-sae}) into V2, which overrides MXCSR's rounding toward
// zero for that one op; MXCSR's DAZ and FTZ still apply, as they do to
// the f64 path's cvtss2sd. The far path is taken on the same results, the
// ones with exponent 0 or 255, and redoes the op from V0 and V1, left as
// they were loaded.
@(private = "file")
x64_float_rn_sae :: proc(a: ^Asm, far: Label, div: bool) {
	A, B, C := X64_REG[.A], X64_REG[.B], X64_REG[.C]
	V0, V1, V2 := u8(Vreg.V0), u8(Vreg.V1), u8(Vreg.V2)
	assert(V0 < 8 && V1 < 8 && V2 < 8)
	emit8(a, 0x66)
	op_rr(a, false, 0x0f6e, V0, A) // movd
	if div {
		emit8(a, 0x66)
		op_rr(a, false, 0x0f6e, V1, B)
	}
	// EVEX.LIG.F3.0F.W0, b set with L'L 00: {rn-sae}. P0: R X B R' set
	// (inverted, all registers under 8), map 0F; P1: vvvv the inverted
	// first source, pp F3; P2: b and V' (inverted).
	emit8(a, 0x62)
	emit8(a, 0xf1)
	src1 := div ? V0 : V2 // sqrtss: the first source gives the upper lanes
	emit8(a, (~src1 & 15) << 3 | 0x06)
	emit8(a, 0x18)
	emit8(a, div ? 0x5e : 0x51) // vdivss / vsqrtss
	emit8(a, 0xc0 | V2 << 3 | (div ? V1 : V0))
	emit8(a, 0x66)
	op_rr(a, false, 0x0f7e, V2, A) // movd eax, xmm2
	op_rr(a, false, 0x89, A, C)
	op_rr(a, false, 0xc1, 5, C) // shr 23
	emit8(a, 23)
	if div {op_imm(a, 4, C, 0xff)} // and: the sign off
	op_imm(a, 5, C, 1) // sub
	op_imm(a, 7, C, 254) // cmp
	jump(a, int(CC[.Geu]), far)
}

// float_div_rn's rare path: A = V0 / V1 as divss rounds to nearest.
@(private)
x64_div_near :: proc(a: ^Asm) {
	near_begin(a)
	emit8(a, 0xf3)
	op_rr(a, false, 0x0f5e, u8(Vreg.V0), u8(Vreg.V1)) // divss
	emit8(a, 0x66)
	op_rr(a, false, 0x0f7e, u8(Vreg.V0), X64_REG[.A]) // movd
	near_end(a)
}

// float_sqrt_rn's rare path: A = the root of V0 as sqrtss rounds to nearest.
@(private)
x64_sqrt_near :: proc(a: ^Asm) {
	near_begin(a)
	emit8(a, 0xf3)
	op_rr(a, false, 0x0f51, u8(Vreg.V0), u8(Vreg.V0)) // sqrtss
	emit8(a, 0x66)
	op_rr(a, false, 0x0f7e, u8(Vreg.V0), X64_REG[.A]) // movd
	near_end(a)
}

// cpu.cvt_s: through xmm0 and the 64-bit r. Neither convert rounds, so
// MXCSR's rounding mode plays no part.
x64_int_to_float :: proc(a: ^Asm, r: Reg) {
	wide_none(a)
	v0, d := u8(Vreg.V0), X64_REG[r]
	emit8(a, 0xf2)
	op_rr(a, false, 0x0f2a, v0, d) // cvtsi2sd xmm0, r32
	emit8(a, 0x66)
	op_rr(a, true, 0x0f7e, v0, d) // movq r, xmm0
	x64_alu64_imm(a, .And, r, -0x2000_0000)
	emit8(a, 0x66)
	op_rr(a, true, 0x0f6e, v0, d) // movq xmm0, r
	emit8(a, 0xf2)
	op_rr(a, false, 0x0f5a, v0, v0) // cvtsd2ss
	emit8(a, 0x66)
	op_rr(a, false, 0x0f7e, v0, d) // movd r32, xmm0
}

x64_float_to_int :: proc(a: ^Asm, r: Reg) {
	wide_none(a)
	emit8(a, 0x66)
	op_rr(a, false, 0x0f6e, u8(Vreg.V0), X64_REG[r]) // movd
	emit8(a, 0xf3)
	op_rr(a, false, 0x0f2c, X64_REG[r], u8(Vreg.V0)) // cvttss2si
}

// dst = dst op the field at off (vec_op_field): its kreg, or the field in
// memory as x64_vec_ldst finds it; the ops have no 0x66 prefix.
// The ops of one instruction that x64_vec_op3 takes, and their prefixes:
// 0x66, or none for the ps ones.
@(private = "file", rodata)
OPS3 := #partial [Vop]u32 {
	.Or     = 0x0feb, // por
	.And    = 0x0fdb, // pand
	.Andn   = 0x0fdf, // pandn
	.Xor    = 0x0fef, // pxor
	.Eq32   = 0x0f76, // pcmpeqd
	.Gt32   = 0x0f66, // pcmpgtd
	.Add32  = 0x0ffe, // paddd
	.Sub32  = 0x0ffa, // psubd
	.Fadd   = 0x0f58, // addps
	.Fsub   = 0x0f5c, // subps
	.Fmul   = 0x0f59, // mulps
	.Fdiv   = 0x0f5e, // divps
	.Andf   = 0x0f54, // andps
	.Orf    = 0x0f56, // orps
	.Xorf   = 0x0f57, // xorps
	.Min32p = 0x0f5d, // minps
	.Subu16 = 0x0fd9, // psubusw
}
@(private = "file")
OPS3_PS :: bit_set[Vop]{.Fadd, .Fsub, .Fmul, .Fdiv, .Andf, .Orf, .Xorf, .Min32p}

// Whether x64_vec_op3 takes op: one of OPS3, on a CPU with AVX2 (Asm.isa)
// or in a batch's VEX code. SSE2 code keeps the copy and the 2-operand op.
x64_has_op3 :: proc(a: ^Asm, op: Vop) -> bool {
	return (a.wm.vex || a.isa >= .AVX2) && OPS3[op] != 0
}

// dst = x op y in one VEX op (x64_has_op3).
x64_vec_op3 :: proc(a: ^Asm, op: Vop, dst, x, y: Vreg) {
	vop(a, 0 if op in OPS3_PS else 1, OPS3[op], u8(dst), u8(y), nds = int(x), force = true)
}

// vpsllvd dst, x, y: each 32-bit lane of x shifted left by y's (0 where 32
// or more).
x64_vec_shlv32 :: proc(a: ^Asm, dst, x, y: Vreg) {
	vop(a, 1, 0x0f3847, u8(dst), u8(y), nds = int(x), force = true)
}

// vblendps dst, x, y, lanes: the 4 bits for each 128-bit half.
x64_vec_blend32 :: proc(a: ^Asm, dst, x, y: Vreg, lanes: u8) {
	vop(a, 1, 0x0f3a0c, u8(dst), u8(y), nds = int(x), force = true)
	emit8(a, lanes & 15 | (lanes & 15) << 4)
}

// An EVEX.128 op in register form, EVEX.256 in the 256-bit mode: reg, the first source vvvv (-1 for
// none) and rm, all under 16; map 1 0F, 2 0F38, 3 0F3A; pp 0 none, 1 66,
// 2 F3, 3 F2; k the write mask (0 for none), z zeroing the lanes it
// leaves out.
@(private = "file")
evex_rr :: proc(a: ^Asm, m, pp: u8, opc: u8, reg: u8, vvvv: int, rm: u8, k: u8 = 0, z := false) {
	assert(reg < 16 && rm < 16 && vvvv < 16 && k < 8, "native: evex_rr register")
	v := u8(vvvv) if vvvv >= 0 else 0
	emit8(a, 0x62)
	// R X B R' inverted; X is rm's bit 4, R' reg's, both 0 here
	emit8(a, (~reg >> 3 & 1) << 7 | 1 << 6 | (~rm >> 3 & 1) << 5 | 1 << 4 | m)
	emit8(a, (~v & 15) << 3 | 1 << 2 | pp) // W0
	emit8(a, (z ? 0x80 : 0) | (a.wm.ymm ? 0x20 : 0) | 1 << 3 | k) // L'L, b 0, V' inverted
	emit8(a, opc)
	emit8(a, 0xc0 | (reg & 7) << 3 | rm & 7)
}

// dst = the bitwise function imm of dst, b and c (vpternlogd: imm's bit
// dst << 2 | b << 1 | c), registers by number.
x64_vec_tern :: proc(a: ^Asm, dst, b, c: u8, imm: u8) {
	evex_rr(a, 3, 1, 0x25, dst, int(b), c)
	emit8(a, imm)
}

// Mask register k = the lanes where x op y, op Gt32 or Eq32 (signed).
x64_vec_cmp_k :: proc(a: ^Asm, k: u8, op: Vop, x, y: u8) {
	assert(op == .Gt32 || op == .Eq32, "native: x64_vec_cmp_k op")
	evex_rr(a, 1, 1, 0x66 if op == .Gt32 else 0x76, k, int(x), y)
}

// dst = x op y in the lanes of mask register k, zero in the others; op
// And or Min32p.
x64_vec_op_kz :: proc(a: ^Asm, op: Vop, dst, x, y: u8, k: u8) {
	assert(op == .And || op == .Min32p, "native: x64_vec_op_kz op")
	if op == .And {
		evex_rr(a, 1, 1, 0xdb, dst, int(x), y, k, true) // vpandd
	} else {
		evex_rr(a, 1, 0, 0x5d, dst, int(x), y, k, true) // vminps
	}
}

// dst = mask register k's 16 bits (kmovw r32, k).
x64_kmov_gpr :: proc(a: ^Asm, dst: Reg, k: u8) {
	r := X64_REG[dst]
	emit8(a, 0xc5)
	emit8(a, (~r >> 3 & 1) << 7 | 0x78) // vvvv 1111, L0, pp none
	emit8(a, 0x93)
	emit8(a, 0xc0 | (r & 7) << 3 | k)
}

// The xmm register that holds the field at off (base "": the state), a
// kreg, or -1.
x64_field_kreg :: proc(a: ^Asm, off: u32, base: string) -> int {
	if base != "" {return -1}
	for n in 0 ..< a.kregs {
		if a.kreg[n] == off {return int(XMM_K) + n}
	}
	return -1
}

// dst = dst op the 16-byte field at off (vec_op_field). With x >= 0 dst =
// x op the field instead, in one VEX op (x64_has_op3).
x64_vec_op_field :: proc(a: ^Asm, op: Vop, dst: Vreg, off: u32, base: string, x := -1) {
	pp := u8(0 if op in OPS3_PS else 1)
	code, v := OPS3[op], x >= 0
	nds := x if v else -1
	for n in 0 ..< a.kregs {
		if base != "" || a.kreg[n] != off {continue}
		vop(a, pp, code, u8(dst), XMM_K + u8(n), nds = nds, force = v)
		return
	}
	reg: u8 = RBX
	if base != "" && base == a.pin {
		reg = R15
	} else if base != "" {
		reg = x64_dx(a, base)
	}
	if w := wide_at(a, off, reg); w >= 0 {
		vop_mem(a, pp, code, u8(dst), u32(w), R15, nds = nds)
		return
	}
	if a.wm.ymm {
		// the 16-byte field in both lanes of xmm5, which no Vreg names
		vop_mem(a, 1, 0x0f385a, 5, off, reg) // vbroadcasti128
		vop(a, pp, code, u8(dst), 5, nds = nds)
		return
	}
	vop_mem(a, pp, code, u8(dst), off, reg, nds = nds, force = v)
}

x64_vec_copy :: proc(a: ^Asm, dst, src: Vreg) {
	vop(a, 1, 0x0f6f, u8(dst), u8(src)) // movdqa
}

x64_vec_shuf32 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	vop(a, 1, 0x0f70, u8(dst), u8(src)) // pshufd
	emit8(a, lanes[0] | lanes[1] << 2 | lanes[2] << 4 | lanes[3] << 6)
}

x64_vec_shuf16 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	imm := lanes[0] | lanes[1] << 2 | lanes[2] << 4 | lanes[3] << 6
	vop(a, 3, 0x0f70, u8(dst), u8(src)) // pshuflw
	emit8(a, imm)
	vop(a, 2, 0x0f70, u8(dst), u8(dst)) // pshufhw
	emit8(a, imm)
}

// Through r15 when base is the pinned import, else rdx.
x64_vec_splat_load :: proc(a: ^Asm, dst: Vreg, base: string, off: u32) {
	reg: u8 = R15
	if base != a.pin {
		reg = x64_dx(a, base)
	}
	if a.wm.ymm {
		vop_mem(a, 1, 0x0f3818, u8(dst), off, reg) // vbroadcastss
		return
	}
	vop_mem(a, 1, 0x0f6e, u8(dst), off, reg) // movd
	x64_vec_shuf32(a, dst, dst, {0, 0, 0, 0})
}

// In the 256-bit mode (Wide_Mode.ymm) 8 bits: lane 0's 4, then lane 1's.
x64_vec_signs :: proc(a: ^Asm, dst: Reg, v: Vreg) {
	x64_vec_shuf32(a, v, v, {3, 2, 1, 0})
	vop(a, 0, 0x0f50, X64_REG[dst], u8(v)) // movmskps
}

// Through r15 when base is the pinned import, else rdx.
x64_imp_ldst :: proc(a: ^Asm, r: Reg, base: string, store: bool, off: u32, w: Width, signed: bool) {
	assert(w == .B16 || w == .B32, "native: import access width")
	reg: u8 = R15
	if base != a.pin {
		reg = x64_dx(a, base)
	}
	if store && reg == R15 && off < a.wm.wide {wide_none(a)} // a batch commits nothing early
	op: u32
	switch {
	case store:
		if w == .B16 {emit8(a, 0x66)}
		op = 0x89
	case w == .B16:
		op = 0x0fbf if signed else 0x0fb7 // movsx, movzx
	case:
		op = 0x8b
	}
	op_state(a, false, op, X64_REG[r], off, reg)
}

// add dword [import base + off], n: through r15 when base is the pinned
// import, else through rdx.
x64_imp_add_imm :: proc(a: ^Asm, base: string, off: u32, n: i32) {
	reg: u8 = R15
	if base != a.pin {
		reg = x64_dx(a, base)
	}
	if reg == R15 && off < a.wm.wide {wide_none(a)}
	if n >= -128 && n < 128 {
		op_state(a, false, 0x83, 0, off, reg)
		emit8(a, u8(i8(n)))
	} else {
		op_state(a, false, 0x81, 0, off, reg)
		emit32(a, u32(n))
	}
}

x64_vec_shift16 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	digit: u8 = 6 if op == .Shl else 2 if op == .Shr else 4 // psllw, psrlw, psraw
	shift_imm(a, 0x0f71, digit, v, u8(n))
}

x64_vec_shift32 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	digit: u8 = 6 if op == .Shl else 2 if op == .Shr else 4 // pslld, psrld, psrad
	shift_imm(a, 0x0f72, digit, v, u8(n))
}

x64_set_cond :: proc(a: ^Asm, c: Cond, dst, src: Reg) {
	d := X64_REG[dst]
	op_rr(a, false, 0x39, X64_REG[src], d) // cmp dst, src
	op_rr(a, false, 0x0f90 | u32(CC[c]), 0, d) // setcc dst8
	op_rr(a, false, 0x0fb6, d, d) // movzx dst, dst8
}

x64_mul_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	x, y := x, y
	if y == .A {x, y = y, x}
	mov(a, .A, x)
	a.dx = 0
	op_rr(a, false, 0xf7, 5 if signed else 4, X64_REG[y]) // edx:eax = eax * y
	op_state(a, false, 0x89, 0, lo)
	op_state(a, false, 0x89, RDX, hi)
}

x64_mac64 :: proc(a: ^Asm, op: Mac, x, y: Reg) {
	op_rr(a, true, 0x63, RCX, X64_REG[x]) // movsxd rcx, x
	a.dx = 0
	op_rr(a, true, 0x63, RDX, X64_REG[y]) // movsxd rdx, y
	op_rr(a, true, 0x0faf, RCX, RDX) // imul rcx, rdx
	switch op {
	case .Set:
		op_rr(a, true, 0x89, RCX, 0) // mov rax, rcx
	case .Add:
		op_rr(a, true, 0x01, RCX, 0) // add rax, rcx
	case .Sub:
		op_rr(a, true, 0x29, RCX, 0) // sub rax, rcx
	}
}

x64_mac64_split :: proc(a: ^Asm, dst: Reg) {
	op_rr(a, true, 0x89, 0, RCX) // mov rcx, rax
	op_rr(a, true, 0xc1, 7, RCX) // sar rcx, 32
	emit8(a, 32)
	op_rr(a, false, 0x89, RCX, X64_REG[dst]) // mov dst, ecx
	op_rr(a, false, 0x89, 0, 0) // mov eax, eax: the high half cleared
}

x64_mac64_wrap :: proc(a: ^Asm, n: u32, dst: Reg) {
	op_rr(a, true, 0x89, 0, RCX) // mov rcx, rax
	op_rr(a, true, 0xc1, 4, RCX) // shl rcx, 64 - n
	emit8(a, u8(64 - n))
	op_rr(a, true, 0xc1, 7, RCX) // sar rcx, 64 - n
	emit8(a, u8(64 - n))
	a.dx = 0
	op_rr(a, true, 0x89, 0, RDX) // mov rdx, rax
	op_rr(a, true, 0x29, RCX, RDX) // sub rdx, rcx
	op_rr(a, true, 0xc1, 7, RDX) // sar rdx, n
	emit8(a, u8(n))
	op_rr(a, false, 0x89, RDX, X64_REG[dst]) // mov dst, edx
	op_rr(a, true, 0x89, RCX, 0) // mov rax, rcx
}

x64_div_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	d := X64_REG[y]
	if y == .A {
		op_rr(a, false, 0x89, d, RCX) // mov ecx, eax
		d = RCX
	}
	a.dx = 0
	mov(a, .A, x)
	if signed {
		emit8(a, 0x99) // cdq
	} else {
		op_rr(a, false, 0x31, RDX, RDX) // xor edx, edx
	}
	op_rr(a, false, 0xf7, 7 if signed else 6, d) // eax, edx = edx:eax / d, % d
	op_state(a, false, 0x89, 0, lo)
	op_state(a, false, 0x89, RDX, hi)
}

x64_call :: proc(a: ^Asm, k: int, args: []Reg) {
	regs := SYSV_ARGS if a.arch == .X64_SysV else WIN_ARGS
	for r, n in args {
		op_rr(a, false, 0x89, X64_REG[r], regs[n])
	}
	op_rr(a, true, 0x89, R12, regs[len(args)]) // the context, last
	rz := a.round_zero && a.near == 0
	if rz {x64_mxcsr(a, MXCSR_RN)} // the callee runs as the host does
	op_imp(a, false, 0xff, 2, k) // call [slot]
	a.dx = 0
	if rz {x64_mxcsr(a, MXCSR_RZ)}
	x64_kreg_load(a)
}

// MXCSR = v (MXCSR_RN or MXCSR_RZ), with no register free and the flags
// kept: ldmxcsr [rip + rel32] from the word finish puts after the code.
// 7 bytes and one instruction, where push imm32; ldmxcsr [rsp]; lea rsp,
// [rsp + 8] took 14 and three.
x64_mxcsr :: proc(a: ^Asm, v: u32) {
	assert(v == MXCSR_RN || v == MXCSR_RZ, "native: mxcsr value")
	if !a.has_mxcsr {
		a.mxcsr = {new_label(a), new_label(a)}
		a.has_mxcsr = true
	}
	emit8(a, 0x0f, 0xae, 0x15)
	append(&a.jumps, Fixup{at = len(a.code), target = int(a.mxcsr[0 if v == MXCSR_RN else 1]), kind = .Rel32})
	emit32(a, 0)
}

// x64_call's sequence with no arguments, to a label in the code.
// From a near function (Asm.near_fn), l is a near entry, which takes the
// context in r12 as it is.
x64_call_func :: proc(a: ^Asm, l: Label) {
	regs := SYSV_ARGS if a.arch == .X64_SysV else WIN_ARGS
	if !a.near_fn {op_rr(a, true, 0x89, R12, regs[0])} // the context
	x64_call_label(a, l)
}

// x64_call_func's tail form: the context goes in first, as the epilogue
// restores r12, then the frame goes and the jump leaves the return address
// on the stack for the callee. A near function's exit keeps rbx, r12, r15
// and rbp, and its jump goes to a near entry.
x64_tail_func :: proc(a: ^Asm, l: Label) {
	regs := SYSV_ARGS if a.arch == .X64_SysV else WIN_ARGS
	if !a.near_fn {op_rr(a, true, 0x89, R12, regs[0])} // the context
	x64_epilogue(a, ret = false)
	x64_jmp(a, l)
}

x64_jmp :: proc(a: ^Asm, l: Label) {
	jump(a, -1, l)
}

x64_br_zero :: proc(a: ^Asm, r: Reg, l: Label, nonzero: bool) {
	op_rr(a, false, 0x85, X64_REG[r], X64_REG[r])
	jump(a, 0x5 if nonzero else 0x4, l)
}

x64_br_double_zero :: proc(a: ^Asm, r: Reg, l: Label) {
	op_rr(a, false, 0x01, X64_REG[r], X64_REG[r]) // add r32, r32
	jump(a, 0x4, l) // jz
}

x64_br_cmp_imm :: proc(a: ^Asm, c: Cond, r: Reg, v: u32, l: Label) {
	op_imm(a, 7, X64_REG[r], v)
	jump(a, int(CC[c]), l)
}

x64_br_cmp :: proc(a: ^Asm, c: Cond, r1, r2: Reg, l: Label) {
	op_rr(a, false, 0x39, X64_REG[r2], X64_REG[r1]) // cmp r1, r2
	jump(a, int(CC[c]), l)
}

x64_br_state64_below :: proc(a: ^Asm, off: u32, limit: int, l: Label) {
	op_imp(a, true, 0x8b, RCX, limit) // mov rcx, [slot]
	emit8(a, 0x48, 0x8b, 0x09) // mov rcx, [rcx]
	op_state(a, true, 0x39, RCX, off) // cmp [rbx+off], rcx
	jump(a, 0x2, l) // jb
}

x64_br_state64_below_field :: proc(a: ^Asm, off, limit: u32, l: Label) {
	op_state(a, true, 0x8b, RCX, limit) // mov rcx, [rbx+limit]
	op_state(a, true, 0x39, RCX, off) // cmp [rbx+off], rcx
	jump(a, 0x2, l) // jb
}

x64_br_state_byte_set :: proc(a: ^Asm, off: u32, l: Label) {
	op_state(a, false, 0x80, 7, off) // cmp byte [rbx+off], 0
	emit8(a, 0)
	jump(a, 0x5, l) // jnz
}

x64_br_byte_clear :: proc(a: ^Asm, addr, mask: int, l: Label, nonzero: bool) {
	op_imp(a, true, 0x8b, RCX, addr) // mov rcx, [slot]
	emit8(a, 0x0f, 0xb6, 0x09) // movzx ecx, byte [rcx]
	if mask >= 0 {
		op_imp(a, false, 0x85, RCX, mask) // test [slot], ecx
	} else {
		emit8(a, 0x85, 0xc9) // test ecx, ecx
	}
	jump(a, nonzero ? 0x5 : 0x4, l) // jnz, jz
}

// To far when the guest address in A is not RAM.
@(private = "file")
br_outside :: proc(a: ^Asm, far: Label) {
	assert(X64_REG[.A] == 0, "native: test eax")
	emit8(a, 0xa9) // test eax, outside
	emit32(a, a.ram.outside)
	jump(a, 0x5, far) // jnz
}

// op with a register and RAM at [r15 + index]; w: 64-bit. pad: five bytes
// whatever op is, a one-byte op taking a zero disp8, so a fastmem site has
// room for the jmp rel32 core/fastmem_linux.odin fm_patch writes over it.
@(private = "file")
op_ram :: proc(a: ^Asm, op: u32, reg, index: u8, w := false, pad := false) {
	start := len(a.code)
	v := u8(0x41)
	if w {v |= 8}
	if reg >= 8 {v |= 4}
	if index >= 8 {v |= 2}
	emit8(a, v)
	opcode(a, op)
	disp8 := pad && op <= 0xff
	emit8(a, (reg & 7) << 3 | 4 | (0x40 if disp8 else 0), (index & 7) << 3 | R15 & 7)
	if disp8 {emit8(a, 0)}
	assert(!pad || len(a.code) - start == 5, "native: a fastmem load not five bytes")
}

// x64_load's load with no test of the address (Asm.fastmem): a fault site
// for the blob's table (Fault_Site), done after the whole sequence load_at
// emits. The slow routine a fault calls loses rdx, as the cold path's call
// does at its done.
@(private)
x64_fastmem_load :: proc(a: ^Asm, s: Slow) {
	assert(a.arch == .X64_SysV && mask_exact(a.ram), "native: fastmem off x86-64 SysV or with RAM mirrors")
	site := len(a.code)
	load_at(a, s, true)
	a.dx = 0
	append(&a.faults, Fault_Site{site = site, done = len(a.code), slow = slow_path(a, s)})
}

// B64 and B128 copy into the field at s.off, through rcx or xmm0.
x64_load :: proc(a: ^Asm, s: Slow, far: Label) {
	br_outside(a, far)
	if !mask_exact(a.ram) {
		emit8(a, 0x25) // and eax, size - 1
		emit32(a, a.ram.size - 1)
	}
	load_at(a, s)
}

// Whether an address br_outside lets by is its own RAM index, so the mask
// with size - 1 after it changes nothing: true when the outside bits and the
// index bits cover the word (PS2: 0xfe000000 and 32 MB), false when RAM has
// mirrors (PS1: 0x1f800000 and 2 MB). rax's high half is zero either way:
// every Asm op on a Reg writes its 32-bit form, which clears it.
@(private = "file")
mask_exact :: proc(r: Ram) -> bool {
	return r.outside | (r.size - 1) == 0xffffffff
}

// The load from [r15 + rax], into rax or, with s.dst, the cached field's
// register. pad: op_ram's, for a fastmem site.
@(private = "file")
load_at :: proc(a: ^Asm, s: Slow, pad := false) {
	OPS :: [Width][2]u32 {
		.B8   = {0x0fb6, 0x0fbe}, // movzx, movsx
		.B16  = {0x0fb7, 0x0fbf},
		.B32  = {0x8b, 0x8b},
		.B64  = {},
		.B128 = {},
	}
	ops := OPS
	ra := X64_REG[.A]
	d := X64_CACHE[s.dst - 1] if s.dst > 0 else ra
	assert(s.dst == 0 || (s.wide && s.w <= .B32), "native: a cached destination of a narrow load")
	switch s.w {
	case .B8, .B16:
		// The 32-bit forms zero the high word: only a wide signed one
		// needs REX.W (movsx rax).
		op_ram(a, ops[s.w][1 if s.signed else 0], d, ra, s.wide && s.signed, pad)
	case .B32:
		if s.wide && s.signed {
			op_ram(a, 0x63, d, ra, true, pad) // movsxd d, [r15 + rax]
		} else {
			op_ram(a, 0x8b, d, ra, false, pad)
		}
	case .B64:
		op_ram(a, 0x8b, RCX, ra, true, pad) // mov rcx, [r15 + rax]
		op_state(a, true, 0x89, RCX, s.off)
	case .B128:
		emit8(a, 0xf3)
		op_ram(a, 0x0f6f, 0, ra, false, pad) // movdqu xmm0, [r15 + rax]
		x64_vec_ldst(a, .V0, s.off, true, s.base)
	}
}

// The slow path needs A, so the offset goes in ecx. To guarded when a
// guard is set, to far when the address is not RAM or its page byte is set.
x64_store :: proc(a: ^Asm, s: Slow, far, guarded: Label) {
	store_index(a, a.ram.size - 1, far, guarded)
	store_at(a, s)
}

// ecx = the guest address in A masked; to guarded when a guard is set, to
// far when the address is not RAM or its page byte is set.
@(private = "file")
store_index :: proc(a: ^Asm, mask: u32, far, guarded: Label) {
	r := a.ram
	for g in r.guards {
		x64_dx(a, g.addr)
		emit8(a, 0xf6, 0x02, g.mask) // test byte [rdx], mask
		jump(a, 0x5, guarded) // jnz
	}
	br_outside(a, far)
	op_rr(a, false, 0x89, X64_REG[.A], RCX) // mov ecx, A
	if mask != r.size - 1 || !mask_exact(r) {
		op_imm(a, 4, RCX, mask) // and
	}
	a.dx = 0
	op_rr(a, false, 0x89, RCX, RDX) // mov edx, ecx
	op_rr(a, false, 0xc1, 5, RDX) // shr edx, page_shift
	emit8(a, u8(r.page_shift))
	emit8(a, 0x80, 0x7c, 0x15, 0x00, 0x00) // cmp byte [rbp + rdx], 0
	jump(a, 0x5, far) // jne
}

// The unaligned access s at the guest address in A, of the word or
// doubleword it rounds down to, at RAM index rcx: as store, to far off the
// fast path and to guarded when a guard is set.
x64_unaligned :: proc(a: ^Asm, s: Slow, far, guarded: Label) {
	wide, _, _, store := unal_shape(s.unal)
	mask := (a.ram.size - 1) &~ (7 if wide else 3)
	if store {
		store_index(a, mask, far, guarded)
	} else {
		br_outside(a, far)
		op_rr(a, false, 0x89, X64_REG[.A], RCX) // mov ecx, A
		op_imm(a, 4, RCX, mask) // and
	}
	merge_at(a, s)
}

// The merge of the unaligned access s with the word or doubleword at
// [r15 + rcx], A the guest address: the count goes in cl and the index in
// rax, the source shifts into place in rdx or r10 (the memory or B, the
// register's field), and xor, and, xor keep the other's bytes outside a
// mask of ones shifted as far in r11 (C), as mem.LWL and the rest do.
@(private = "file")
merge_at :: proc(a: ^Asm, s: Slow) {
	wide, left, from_top, store := unal_shape(s.unal)
	ra, rb, rc := X64_REG[.A], X64_REG[.B], X64_REG[.C]
	assert(ra == 0, "native: xchg rax")
	op_rr(a, false, 0xc1, 4, ra) // shl eax, 3
	emit8(a, 3)
	if from_top {
		op_rr(a, false, 0xf7, 3, ra) // neg eax
		op_imm(a, 0, ra, 56 if wide else 24) // add
	}
	emit8(a, 0x48, 0x91) // xchg rax, rcx
	a.dx = 0
	op_ram(a, 0x8b, RDX, ra, wide) // mov rdx, [r15 + rax]
	op_state(a, true, 0x8b, rb, s.off) // mov r10, [rbx + off]
	src, dst := u8(RDX), rb
	if store {src, dst = rb, RDX}
	sh := u8(4 if left else 5) // shl or shr by cl
	op_rr(a, wide, 0xd3, sh, src)
	op_rr(a, wide, 0x83, 1, rc) // or r11, -1
	emit8(a, 0xff)
	op_rr(a, wide, 0xd3, sh, rc)
	op_rr(a, wide, 0x31, dst, src) // xor src, dst
	op_rr(a, wide, 0x21, rc, src) // and src, r11
	op_rr(a, wide, 0x31, dst, src)
	if store {
		op_ram(a, 0x89, src, ra, wide) // mov [r15 + rax], src
		return
	}
	if s.unal == .LWR {
		// The word's sign extends only with all four bytes loaded.
		part := new_label(a)
		emit8(a, 0xf6, 0xc1, 0x18) // test cl, 0x18
		jump(a, 0x5, part) // jnz
		op_rr(a, true, 0x63, src, src) // movsxd
		op_state(a, true, 0x89, src, s.off)
		x64_return(a)
		bind(a, part)
		op_state(a, false, 0x89, src, s.off)
		return
	}
	if !wide {op_rr(a, true, 0x63, src, src)} // movsxd
	op_state(a, true, 0x89, src, s.off)
}

// The store to [r15 + rcx]. B64 and B128 copy the field at s.off (or zero)
// through rdx or xmm0.
@(private = "file")
store_at :: proc(a: ^Asm, s: Slow) {
	switch s.w {
	case .B8, .B16, .B32:
		src := X64_REG[.B]
		// Without a REX prefix, byte registers 4 to 7 would be ah to bh.
		assert(s.w != .B8 || src < 4 || src >= 8, "native: byte store register")
		if s.w == .B16 {emit8(a, 0x66)}
		op_ram(a, 0x88 if s.w == .B8 else 0x89, src, RCX)
	case .B64:
		a.dx = 0
		if s.zero {
			op_rr(a, false, 0x31, RDX, RDX) // xor edx, edx
		} else {
			op_state(a, true, 0x8b, RDX, s.off)
		}
		op_ram(a, 0x89, RDX, RCX, true) // mov [r15 + rcx], rdx
	case .B128:
		if s.zero {
			emit8(a, 0x66, 0x0f, 0xef, 0xc0) // pxor xmm0, xmm0
		} else {
			x64_vec_ldst(a, .V0, s.off, false, s.base)
		}
		emit8(a, 0xf3)
		op_ram(a, 0x0f7f, 0, RCX) // movdqu [r15 + rcx], xmm0
	}
}

// The load or store s at byte C of the window: its address less r15 plus
// C makes the index, rax for a load, rcx for a store or an unaligned
// access, which rounds C down.
x64_window :: proc(a: ^Asm, s: Slow) {
	index := RCX if s.store || s.unal != .None else X64_REG[.A]
	op_imp(a, true, 0x8b, index, imp(a, a.ram.window)) // mov index, [slot]
	op_rr(a, true, 0x29, R15, index) // sub index, r15
	if s.unal != .None {
		wide, _, _, _ := unal_shape(s.unal)
		op_imm(a, 4, X64_REG[.C], ~u32(7 if wide else 3)) // and r11d
	}
	op_rr(a, true, 0x01, X64_REG[.C], index) // add index, r11
	if s.unal != .None {
		merge_at(a, s)
	} else if s.store {
		store_at(a, s)
	} else {
		load_at(a, s)
	}
}

// A call to label l: a function of its own (call_func) or a shared slow
// routine, either of which runs with MXCSR as the host's.
x64_call_label :: proc(a: ^Asm, l: Label) {
	rz := a.round_zero && a.near == 0
	if rz {x64_mxcsr(a, MXCSR_RN)}
	emit8(a, 0xe8)
	append(&a.jumps, Fixup{at = len(a.code), target = int(l), kind = .Rel32})
	emit32(a, 0)
	a.dx = 0
	if rz {x64_mxcsr(a, MXCSR_RZ)}
	x64_kreg_load(a)
}

// A shared slow routine's return: past the charge its entry pushed
// (Asm.slow_pop) into rcx, which the routines lose anyway.
x64_return :: proc(a: ^Asm) {
	if a.slow_pop {emit8(a, 0x59)} // pop rcx
	emit8(a, 0xc3)
}

// A slow routine's call into the runtime: the return address left the
// stack 8 off alignment, as at a function's entry, so it takes the same
// frame, less the charge its entry pushed (Asm.slow_pop).
x64_slow_frame :: proc(a: ^Asm, enter: bool) {
	n := frame(a)
	if a.slow_pop {n -= 8}
	if n == 0 {return}
	emit8(a, 0x48, 0x83, 0xec if enter else 0xc4, n) // sub/add rsp, n
}

// An entry's push of the charge it passes into a shared slow routine.
x64_push_imm :: proc(a: ^Asm, v: u32) {
	assert(v < 1 << 31, "native: push immediate")
	if v < 0x80 {
		emit8(a, 0x6a, u8(v)) // push imm8
		return
	}
	emit8(a, 0x68) // push imm32
	emit32(a, v)
}

// The 64-bit state field at off raised (or lowered, sub) by the charge on
// top of the stack, through rcx.
x64_stack_charge :: proc(a: ^Asm, off: u32, sub: bool) {
	emit8(a, 0x8b, 0x0c, 0x24) // mov ecx, [rsp]
	if a.slow_set {op_imm(a, 4, RCX, 1 << SET_SHIFT - 1)} // and ecx: the set's bits go
	op_state(a, true, 0x29 if sub else 0x01, RCX, off) // sub/add [rbx + off], rcx
}

// Shortens each label jump whose target is in rel8 reach (jmp e9 rel32 to
// eb rel8, jcc 0f 8x rel32 to 7x rel8) and moves the code after it back,
// keeping align_code's 16-byte alignment. Every jump starts short; one out
// of reach goes long, and that repeats until none is out of reach: jumps
// only ever go long, so it ends. Labels, imports and the jumps left long
// move with the code; Asm.moves keeps the shift for code_offset.
// It also drops jumps that need not be there (x64_relax_drops).
@(private)
x64_relax :: proc(a: ^Asm) {
	n := len(a.jumps)
	short := make([]bool, n)
	defer delete(short)
	for f, i in a.jumps {
		short[i] = f.kind == .X64_Jmp || f.kind == .X64_Jcc
		assert(i == 0 || a.jumps[i - 1].at < f.at, "native: jumps out of order")
	}
	for p, i in a.aligns {
		assert(i == 0 || a.aligns[i - 1] <= p, "native: aligns out of order")
	}
	drop := x64_relax_drops(a)
	defer delete(drop)
	for d, i in drop {
		if d {short[i] = false}
	}
	// A jump's instruction: it starts before its field (e9, or 0f 8x) and
	// ends with it.
	start :: proc(f: Fixup) -> int {return f.at - (1 if f.kind == .X64_Jmp else 2)}
	// The moves for the current short set, merging jumps and aligns by
	// position: a short jump saves 3 (jmp) or 4 (jcc) bytes from its end;
	// an align's pad is what the new start needs, from its old end.
	// A dropped jmp saves all its 5 bytes.
	layout :: proc(a: ^Asm, short, drop: []bool) {
		clear(&a.moves)
		d, j, k := 0, 0, 0
		for j < len(a.jumps) || k < len(a.aligns) {
			if k == len(a.aligns) || j < len(a.jumps) && start(a.jumps[j]) < a.aligns[k] {
				f := a.jumps[j]
				if drop[j] {
					d += 5
					x64_move(a, f.at + 4, d)
				} else if short[j] {
					d += 3 if f.kind == .X64_Jmp else 4
					x64_move(a, f.at + 4, d)
				}
				j += 1
			} else {
				p := a.aligns[k]
				old := (16 - p % 16) % 16
				new := (16 - (p - d) % 16) % 16
				d += old - new
				x64_move(a, p + old, d)
				k += 1
			}
		}
	}
	for {
		layout(a, short, drop)
		changed := false
		m := 0
		for f, i in a.jumps {
			// The jumps' ends rise: one walk over the moves maps them all.
			from := x64_walk(a.moves[:], &m, f.at + 4)
			if !short[i] {continue}
			to := code_offset(a, a.labels[f.target])
			if a.labels[f.target] < 0 || to - from < -128 || to - from > 127 {
				short[i] = false
				changed = true
			}
		}
		if !changed {break}
	}
	// The code again, with the short jumps and the new pads.
	code := make([dynamic]u8, 0, len(a.code))
	at := 0 // in the old code
	j, k := 0, 0
	for j < len(a.jumps) || k < len(a.aligns) {
		if k == len(a.aligns) || j < len(a.jumps) && start(a.jumps[j]) < a.aligns[k] {
			f := &a.jumps[j]
			if drop[j] {
				s := start(f^)
				append(&code, ..a.code[at:s])
				at = s + 5
			} else if short[j] {
				s := start(f^)
				append(&code, ..a.code[at:s])
				op := u8(0xeb) if f.kind == .X64_Jmp else 0x70 | a.code[s + 1] & 0xf
				append(&code, op, 0)
				f.at = len(code) - 1
				f.kind = .Rel8
				at = s + (5 if op == 0xeb else 6)
			} else {
				f.at = code_offset(a, f.at)
			}
			j += 1
		} else {
			p := a.aligns[k]
			append(&code, ..a.code[at:p])
			for len(code) % 16 != 0 {append(&code, 0xcc)}
			at = p + (16 - p % 16) % 16
			k += 1
		}
	}
	append(&code, ..a.code[at:])
	assert(len(a.moves) == 0 || len(code) == len(a.code) - a.moves[len(a.moves) - 1].delta, "native: relaxed code size")
	for &l in a.labels {
		if l >= 0 {l = code_offset(a, l)}
	}
	for &f in a.imp_refs {f.at = code_offset(a, f.at)}
	delete(a.code)
	a.code = code
	kept := 0
	for f, i in a.jumps {
		if drop[i] {continue}
		a.jumps[kept] = f
		kept += 1
	}
	resize(&a.jumps, kept)
}

// The label jumps x64_relax drops, each a jmp (e9 rel32): one to its own
// end, and one right after a jcc to its end, the jcc then taking the jmp's
// target with its condition inverted (jcc L1; jmp L2; L1: is jncc L2). An
// align at the jmp's end, which could put a pad between, keeps it; so does
// a label at the jmp of a jcc's, as a jump there must still reach L2.
// The code_offset of an offset inside a dropped jmp is the code after it.
@(private = "file")
x64_relax_drops :: proc(a: ^Asm) -> []bool {
	drop := make([]bool, len(a.jumps))
	aligned :: proc(a: ^Asm, at: int) -> bool {
		_, found := slice.binary_search(a.aligns[:], at)
		return found
	}
	// The jmps after a jcc, by where they start: those a label is at stay.
	inverts := make(map[int]int)
	defer delete(inverts)
	for f, i in a.jumps {
		if f.kind != .X64_Jmp || aligned(a, f.at + 4) {continue}
		if a.labels[f.target] == f.at + 4 {
			drop[i] = true
			continue
		}
		if i == 0 {continue}
		c := a.jumps[i - 1]
		if c.kind == .X64_Jcc && c.at + 4 == f.at - 1 && a.labels[c.target] == f.at + 4 && !aligned(a, f.at - 1) {
			inverts[f.at - 1] = i
		}
	}
	for l in a.labels {
		if l >= 0 && l in inverts {delete_key(&inverts, l)}
	}
	for _, i in inverts {
		c := &a.jumps[i - 1]
		a.code[c.at - 1] ~= 1 // 0f 8x: x's low bit inverts the condition
		c.target = a.jumps[i].target
		drop[i] = true
	}
	return drop
}

// code_offset for offsets in rising order: m, from 0, carries the walk.
@(private = "file")
x64_walk :: #force_inline proc(moves: []Move, m: ^int, off: int) -> int {
	for m^ < len(moves) && moves[m^].at <= off {m^ += 1}
	return off if m^ == 0 else off - moves[m^ - 1].delta
}

// Appends a move at `at`, replacing one already there: the later delta
// counts both.
@(private = "file")
x64_move :: proc(a: ^Asm, at, delta: int) {
	if n := len(a.moves); n > 0 && a.moves[n - 1].at == at {
		a.moves[n - 1].delta = delta
		return
	}
	assert(len(a.moves) == 0 || a.moves[len(a.moves) - 1].at < at, "native: moves out of order")
	append(&a.moves, Move{at, delta})
}
