// WebAssembly encoding of the operations in asm.odin: finish returns one
// module rather than machine code.
//
// The module imports env.memory (the runtime's linear memory, shared, as
// play.wasm's is for its band Workers: ps2/gs/band_wasm.odin; any maximum
// up to 4 GiB matches the import), env.table
// (its function table), one immutable i32 global env.s<k> per import slot k
// (the slot's address or value; for a procedure, its index in the table)
// and env.base, the table index the module's functions start at: the
// element section puts generated function k at base + k, and a Blob_Func's
// offset is k. Odin procedures are called with call_indirect through their
// slot's global, the context last, as the Odin calling convention on
// wasm32 passes it.
//
// A generated function has type (pc, ctx: i32) -> (), or (ctx: i32) -> ()
// under Asm.ctx_only, where the pc is a plain local. The Regs, the cached
// fields and the Vregs are locals. Wasm has no goto, so the operations
// record items (code, label binds, branches) and the function is laid out
// when it is done (wasm_finalize): a forward branch's label becomes the end
// of a block, a backward one's the start of a loop, and a label whose
// constructs cannot nest is reached through a dispatch loop at the top of
// the function, which a br_table on a local enters at the label's region.
//
// The shared slow routines become functions of type (a, b: i32) -> i64:
// they do the access in place when they can and else return 1 in the high
// half, and the caller then makes the runtime call itself, since only the
// caller holds the cached fields.
package native

import "core:fmt"
import "core:slice"
import "ps:core/coldsort"

// Function layout state, Asm.wa.
@(private)
Wasm :: struct {
	items:   [dynamic]Wasm_Item, // of the open function
	mark:    int, // a.code before it is not in an item yet
	at_item: map[Label]int, // the Bind item of each label bound in the open function
	calls:   [dynamic]Wasm_Fix, // call targets in a.code, of the open function
	fixes:   [dynamic]Wasm_Fix, // call targets in out
	out:     [dynamic]u8, // the function bodies, locals and code
	bodies:  [dynamic]Wasm_Body,
	types:   [dynamic]Wasm_Type,
	open:    bool, // a function is being emitted and not laid out yet
	ctx_only: bool, // the open function's Asm.ctx_only at its func_begin
	n_funcs: int,
	st:      int, // import index of the open function's state
	// The last local.set in a.code, [set_lo, set_hi), for wa_local's
	// set-get fusion; set_hi is -1 when there is none.
	set_lo:  int,
	set_hi:  int,
	stats:   Wasm_Stats,
	// The shared in-line call routine (inline_call), placed at finish
	// after the slow routines when a function called it.
	call:     Wasm_Call,
	call_at:  Label,
	has_call: bool,
	// The shared in-place jump routine (inline_jump), placed after it.
	jump:     Wasm_Call,
	jump_at:  Label,
	has_jump: bool,
	// The shared far routine of ps2_mul's product (wasm_ps2.odin), placed
	// after it.
	far_at:   Label,
	has_far:  bool,
	// The open function's locals past the fixed ones (wa_new_local), and
	// the constants and lane masks it keeps in some (wasm_ps2.odin); 0 is
	// no local.
	locals:   [dynamic]u8, // their types
	consts:   bit_set[Wasm_Const],
	const_at: [Wasm_Const]int,
	dest_at:  [16]int,
	mirror:   Mirror, // the open function's; base "" none
	mirror_k: int, // base's import index
	mir:      Wasm_Mirror,
	touched:  [dynamic]Mirror_Range, // mirror_touch's, of the next call
	has_touched: bool,
	syncs:    [dynamic]Mirror_Range, // of the Sync items, lo ..< hi each
	fields:   [FIELDS_MAX]Wasm_Field, // the open function's (wasm_field.odin)
	n_fields: int,
	keep_fields: bool, // the call being emitted leaves them alone
	shared_math: bool, // the open function calls the ps2_* routines (Asm.shared_math)
	math:     [Wasm_Math]Label, // the routines' labels; bound when math_used
	math_used: bit_set[Wasm_Math],
	routine:  bool, // a ps2_* routine is being emitted
	fpu:      [Wasm_Fpu]Label, // fpu_op's rare paths, as math
	fpu_used: bit_set[Wasm_Fpu],
}

// The fields of import base that a function keeps in wasm locals from its
// start to its end, rather than in memory (mirror_begin): base's first
// MIRROR_SIZE bytes, 16-byte fields below word_at and at vecs, halfwords at
// halves ..< halves + 32, 32-bit words elsewhere, each always read and
// written as that, though a 16-byte field's lanes can be read and written
// too. scratch: an import whose 16-byte fields at 0, 16 and 32, and word at
// 32, no code outside the function reads: they get locals and no memory.
// calls: the runtime procedures whose use of the fields is known, for the
// rest every field goes to memory before the call and comes back after.
Mirror :: struct {
	base, scratch: string,
	halves:        u32,
	word_at:       u32,
	vecs:          [2]u32,
	calls:         []Mirror_Call,
}
Mirror_Call :: struct {
	name:   string,
	ranges: []Mirror_Range,
}
Mirror_Range :: struct {
	lo, hi: u32,
}
MIRROR_SIZE :: 736

// The local of each field used so far, 0 none, by offset / 4 (a halfword's
// by its own place past them), and whether the function writes it.
@(private)
Wasm_Mirror :: struct {
	at:      [MIRROR_SIZE / 4]int,
	half:    [16]int,
	dirty:   [MIRROR_SIZE / 4]bool,
	half_dirty: bit_set[0 ..< 16],
	scratch: [3]int,
	scratch_word: int,
}

// What the shared in-line call routine checks and keeps: a guest CPU's
// FLAT runner fields (the r5900 backend's). The routine, of type
// (t, link, ctx: i32) -> i32, calls the generated function at guest
// address t in place when the runner's entry checks pass, and returns 1
// when it came back to link as the runner's own return would; 0 when it
// left: with the call's exit set (exit_call) when a check failed, or with
// the callee's own exit and its frame given to pend.
Wasm_Call :: struct {
	state:                  string, // import: the CPU state
	cycles:                 u32, // state offset: the u64 cycle count
	sp:                     u32, // state offset: the stack pointer's low word
	next_event:             string, // import: the u64 cycles of the next event
	events:                 string, // runtime procedure (back) -> go on: the due events run in place, else 0 (left to the runner), or ""
	mod_on:                 string, // import: a byte, set while a mod is in play
	depth:                  string, // import: the u32 in-line call depth
	max_depth:              u32,
	table, text_lo:         string, // imports: the call table (wa_table_slot)
	exit:                   string, // import: the exit record, reason at 0
	exit_pc, exit_arg:      u32,
	exit_call, exit_return: u32, // its reasons
	pend:                   string, // runtime procedure (link, sp): a frame left
	resolve:                string, // runtime procedure (t) -> fn, or "": native code at t the call table holds none for, else 0
	pending:                string, // import: the u32 count of frames left; a fast return needs 0
	fast, returns:          string, // imports: u64 counters of calls and returns made
	exit_none:              u32, // the exit reason of a jump left to the runner (inline_jump)
	jumps:                  string, // import: the u64 counter of jumps made in place
	fall:                   [4]string, // imports: u64 counters of calls left for events, a mod, the depth, no code
}

// The generated functions' sizes, for recomp's report. A branch through
// the dispatch (a label the layout demoted) is a br_table round trip.
Wasm_Stats :: struct {
	bodies:              int,
	max_bytes, max_func: int, // the largest body and its function index
	max_arms, arms_func: int, // the most dispatch regions and its function index
	branches, via:       int, // all branches, and those through the dispatch
	tees:                int, // local.set, local.get pairs fused to local.tee
}

@(private)
Wasm_Item :: struct {
	kind:   Wasm_Item_Kind,
	label:  Label,
	lo, hi: int, // a.code range: Code's bytes, or Br_If's condition
}

@(private)
Wasm_Item_Kind :: enum u8 {
	Code,
	Bind,
	Br,
	Br_If,
	Sync_Out, // the mirrored fields of Wasm.syncs[lo:hi] to memory
	Sync_In, // and from it
	Fields_Out, // the field locals written to the state
	Fields_In, // and all from it
}

// A 5-byte function index field at `at`, to be the index label is bound to.
@(private)
Wasm_Fix :: struct {
	at:    int,
	label: Label,
}

@(private)
Wasm_Body :: struct {
	lo, hi: int, // in out
	type:   int,
}

@(private)
Wasm_Type :: struct {
	params: [5]u8,
	n:      u8,
	result: u8, // 0: none
}

// Locals of a generated function: the parameters, then 12 i32, 3 i64 and
// 6 v128.
@(private = "file")
L_PC :: 0
@(private = "file")
L_CTX :: 1 // 0 under Asm.ctx_only, where L_PC is the first i32 local

// The context's local.
@(private = "file")
wa_ctx :: #force_inline proc(a: ^Asm) -> int {return 0 if a.ctx_only else L_CTX}
@(private = "file")
L_REG :: 2 // A, B, C, T, LD
@(private = "file")
L_CACHE :: 7 // CACHE_MAX
@(private = "file")
L_D :: 11 // the dispatch region
@(private)
L_T0 :: 12
@(private = "file")
L_T1 :: 13
@(private = "file")
L_ACC :: 14 // mac64's sum
@(private = "file")
L_W :: 15
@(private)
L_C64 :: 16 // Asm.cached64
@(private)
L_V :: 17 // V0 to V4
@(private)
L_VT :: 22
@(private = "file")
L_NEW :: 23 // the first of wa_new_local's

// A new local of type t in the open function.
@(private)
wa_new_local :: proc(a: ^Asm, t: u8) -> int {
	append(&a.wa.locals, t)
	return L_NEW + len(a.wa.locals) - 1
}

// Locals of a slow routine: a and b, then 3 i32, 2 i64 and 1 v128.
@(private = "file")
S_A :: 0
@(private = "file")
S_B :: 1
@(private = "file")
S_C :: 2
@(private = "file")
S_T :: 3
@(private = "file")
S_U :: 4
@(private = "file")
S_W :: 5
@(private = "file")
S_X :: 6

@(private)
I32 :: 0x7f
@(private)
I64 :: 0x7e
@(private)
V128 :: 0x7b
@(private)
VOID :: 0x40

// Scalar opcodes.
@(private = "file")
OP_UNREACHABLE :: 0x00
@(private = "file")
OP_BLOCK :: 0x02
@(private = "file")
OP_LOOP :: 0x03
@(private)
OP_IF :: 0x04
@(private)
OP_ELSE :: 0x05
@(private)
OP_END :: 0x0b
@(private = "file")
OP_BR :: 0x0c
@(private = "file")
OP_BR_IF :: 0x0d
@(private = "file")
OP_BR_TABLE :: 0x0e
@(private)
OP_RETURN :: 0x0f
@(private = "file")
OP_CALL :: 0x10
@(private = "file")
OP_CALL_INDIRECT :: 0x11
@(private = "file")
OP_SELECT :: 0x1b
@(private)
I32_LOAD :: 0x28
@(private)
I64_LOAD :: 0x29
@(private = "file")
I32_LOAD8_S :: 0x2c
@(private = "file")
I32_LOAD8_U :: 0x2d
@(private = "file")
I32_LOAD16_S :: 0x2e
@(private)
I32_LOAD16_U :: 0x2f
@(private = "file")
I64_LOAD32_U :: 0x35
@(private)
I32_STORE :: 0x36
@(private)
I64_STORE :: 0x37
@(private = "file")
I32_STORE8 :: 0x3a
@(private)
I32_STORE16 :: 0x3b
@(private = "file")
I64_STORE32 :: 0x3e
@(private)
I32_EQZ :: 0x45
@(private)
I32_EQ :: 0x46
@(private)
I32_LT_U :: 0x49
@(private = "file")
I32_NE :: 0x47
@(private)
I32_GE_U :: 0x4f
@(private)
I32_OR :: 0x72
@(private = "file")
I64_LT_U :: 0x54
@(private = "file")
F32_LT :: 0x5d
@(private = "file")
I32_CLZ :: 0x67
@(private)
I32_ADD :: 0x6a
@(private)
I32_SUB :: 0x6b
@(private)
I32_AND :: 0x71
@(private)
I32_SHL :: 0x74
@(private = "file")
I32_SHR_U :: 0x76
@(private)
I32_XOR :: 0x73
@(private = "file")
I64_ADD :: 0x7c
@(private = "file")
I64_SUB :: 0x7d
@(private = "file")
I64_MUL :: 0x7e
@(private)
I64_AND :: 0x83
@(private)
I64_OR :: 0x84
@(private)
I64_XOR :: 0x85
@(private)
I64_SHL :: 0x86
@(private = "file")
I64_SHR_S :: 0x87
@(private)
I64_SHR_U :: 0x88
@(private)
I32_WRAP :: 0xa7
@(private)
I64_EXTEND_S :: 0xac
@(private)
I64_EXTEND_U :: 0xad
@(private = "file")
F32_CONVERT_S :: 0xb2
@(private)
I32_REINTERPRET :: 0xbc
@(private)
F32_REINTERPRET :: 0xbe

// SIMD opcodes, after the 0xfd prefix.
@(private)
V_LOAD :: 0x00
@(private = "file")
V_LOAD32_SPLAT :: 0x09
@(private)
V_STORE :: 0x0b
@(private = "file")
V_SHUFFLE :: 0x0d
@(private)
V_I32_SPLAT :: 0x11
@(private = "file")
V_F32_LT :: 0x43
@(private = "file")
V_NOT :: 0x4d
@(private)
V_AND :: 0x4e
@(private = "file")
V_ANDNOT :: 0x4f
@(private)
V_OR :: 0x50
@(private)
V_XOR :: 0x51
@(private)
V_BITSELECT :: 0x52
@(private = "file")
V_I16_SUB_SAT_S :: 0x92
@(private = "file")
V_I16_MAX_S :: 0x98
@(private = "file")
V_I32_LT_U :: 0x3a
@(private = "file")
V_I32_GT_U :: 0x3c
@(private = "file")
V_I32_ABS :: 0xa0
@(private = "file")
V_I32_BITMASK :: 0xa4
@(private = "file")
V_I32_SHR_S :: 0xac
@(private)
V_I32_ADD :: 0xae
@(private)
V_I32_SUB :: 0xb1
@(private)
V_TRUNC_SAT :: 0xf8
@(private = "file")
V_F64_LT :: 0x49
@(private)
V_F64_MUL :: 0xf2
@(private = "file")
V_DEMOTE :: 0x5e
@(private)
V_PROMOTE :: 0x5f
@(private = "file")
V_CONVERT :: 0xfa

@(private = "file", rodata)
ALU_OP := [Alu]u8 {
	.Add = 0x6a,
	.Sub = 0x6b,
	.And = 0x71,
	.Or  = 0x72,
	.Xor = 0x73,
	.Shl = 0x74,
	.Shr = 0x76,
	.Sar = 0x75,
}

@(private = "file", rodata)
COND_OP := [Cond]u8 {
	.Eq  = 0x46,
	.Ne  = 0x47,
	.Lt  = 0x48,
	.Ge  = 0x4e,
	.Le  = 0x4c,
	.Gt  = 0x4a,
	.Ltu = 0x49,
	.Geu = 0x4f,
}

// The vector ops that are one SIMD instruction on dst and src; 0: not one.
@(private = "file", rodata)
VOP_SIMPLE := [Vop]u32 {
	.Or       = V_OR,
	.Add16    = 0x8e,
	.Sub32    = V_I32_SUB,
	.Max16    = V_I16_MAX_S,
	.Min16    = 0x96,
	.Gt16     = 0x31,
	.Nor      = 0,
	.Zip_Lo8  = 0,
	.Zip_Hi8  = 0,
	.Zip_Lo64 = 0,
	.Zip_Hi64 = 0,
	.Zip_Lo16 = 0,
	.Even8    = 0,
	.Even16   = 0,
	.And      = V_AND,
	.Andn     = 0,
	.Eq32     = 0x37,
	.Fadd     = 0xe4,
	.Fsub     = 0xe5,
	.Fmul     = 0xe6,
	.Fdiv     = 0xe7,
	.Itof     = 0,
	.Ftoi     = 0,
	.Gt32     = 0x3b,
	.Xor      = V_XOR,
	.Sub8     = 0x71,
	.Zip_Lo32 = 0,
	.Zip_Hi32 = 0,
	.Dup16    = 0,
	.Adds16   = 0x8f,
	.Addu8    = 0x70,
	.Add32    = V_I32_ADD,
	.Addu32   = 0,
	.Madd16   = 0xba,
	.Sub16    = 0x91,
	.Add8     = 0x6e,
	.Eq16     = 0x2d,
	.Zip_Hi16 = 0,
	.Adds8    = 0x6f,
	.Subs8    = 0x72,
	.Subs16   = V_I16_SUB_SAT_S,
	.Addu16   = 0x90,
	.Subu8    = 0x73,
	.Subu16   = 0x93,
	.Subu32   = 0,
	.Adds32   = 0,
	.Subs32   = 0,
	.Gt8      = 0x27,
	.Eq8      = 0x23,
	.Max32    = 0xb8,
	.Min32    = 0xb6,
	.Abs16    = 0,
	.Abs32    = 0,
	.Even32   = 0,
	.Min32p   = 0,
	.Widen_Lo = 0,
	.Widen_Hi = 0,
	.Narrow   = 0,
	.Fmul64   = V_F64_MUL,
	.Lt64f    = V_F64_LT,
	.Andf     = V_AND,
	.Orf      = V_OR,
	.Xorf     = V_XOR,
}

// ---------------------------------------------------------------- encoding

// The bytes wa_uleb writes for v.
@(private = "file")
wa_uleb_len :: proc(v: u64) -> int {
	n := 1
	for rest := v >> 7; rest != 0; rest >>= 7 {n += 1}
	return n
}

@(private)
wa_uleb :: proc(buf: ^[dynamic]u8, v: u64) {
	v := v
	for {
		b := u8(v & 0x7f)
		v >>= 7
		if v == 0 {
			append(buf, b)
			return
		}
		append(buf, b | 0x80)
	}
}

@(private = "file")
wa_sleb :: proc(buf: ^[dynamic]u8, v: i64) {
	v := v
	for {
		b := u8(v & 0x7f)
		v >>= 7
		if (v == 0 && b & 0x40 == 0) || (v == -1 && b & 0x40 != 0) {
			append(buf, b)
			return
		}
		append(buf, b | 0x80)
	}
}

@(private)
wa_local :: proc(a: ^Asm, op: u8, l: int) {
	w := &a.wa
	// local.set l right before, in the same item (w.mark), and local.get l
	// now: local.tee l leaves the same stack and local. A label bound or a
	// branch since moves w.mark past it, any other op moves len(a.code).
	if op == 0x20 && w.set_hi == len(a.code) && w.mark <= w.set_lo && a.code[w.set_lo] == 0x21 {
		k := w.set_lo + 1
		v := u64(0)
		for sh := u32(0);; sh += 7 {
			b := a.code[k]
			k += 1
			v |= u64(b & 0x7f) << sh
			if b & 0x80 == 0 {break}
		}
		if v == u64(l) {
			a.code[w.set_lo] = 0x22
			w.set_hi = -1
			w.stats.tees += 1
			return
		}
	}
	lo := len(a.code)
	emit8(a, op)
	wa_uleb(&a.code, u64(l))
	if op == 0x21 {w.set_lo, w.set_hi = lo, len(a.code)} else {w.set_hi = -1}
}

@(private)
wa_get :: proc(a: ^Asm, l: int) {wa_local(a, 0x20, l)}
@(private)
wa_set :: proc(a: ^Asm, l: int) {wa_local(a, 0x21, l)}
@(private)
wa_tee :: proc(a: ^Asm, l: int) {wa_local(a, 0x22, l)}
@(private)
wa_global :: proc(a: ^Asm, k: int) {wa_local(a, 0x23, k)}

@(private)
wa_reg :: proc(r: Reg) -> int {return L_REG + int(r)}
@(private)
wa_vreg :: proc(v: Vreg) -> int {return L_V + int(v)}

@(private)
wa_i32 :: proc(a: ^Asm, v: u32) {
	emit8(a, 0x41)
	wa_sleb(&a.code, i64(i32(v)))
}

@(private)
wa_i64 :: proc(a: ^Asm, v: i64) {
	emit8(a, 0x42)
	wa_sleb(&a.code, v)
}

// A load or store: its memarg, the alignment's log2 and the offset.
@(private)
wa_mem :: proc(a: ^Asm, op: u8, align: u32, off: u32) {
	emit8(a, op)
	wa_uleb(&a.code, u64(align))
	wa_uleb(&a.code, u64(off))
}

@(private)
wa_simd :: proc(a: ^Asm, op: u32) {
	emit8(a, 0xfd)
	wa_uleb(&a.code, u64(op))
}

@(private)
wa_simd_mem :: proc(a: ^Asm, op: u32, align: u32, off: u32) {
	wa_simd(a, op)
	wa_uleb(&a.code, u64(align))
	wa_uleb(&a.code, u64(off))
}

@(private)
wa_shuffle :: proc(a: ^Asm, lanes: [16]u8) {
	wa_simd(a, V_SHUFFLE)
	lanes := lanes
	emit8(a, ..lanes[:])
}

@(private)
wa_splat :: proc(a: ^Asm, v: u32) {
	wa_i32(a, v)
	wa_simd(a, V_I32_SPLAT)
}

// The state field at off of the open function's state.
@(private = "file")
wa_state :: proc(a: ^Asm) {wa_global(a, a.wa.st)}

// A call to the function label l is bound to: a 5-byte slot, written as the
// bound index's shortest uleb in wasm_finish.
@(private)
wa_call_label :: proc(a: ^Asm, l: Label) {
	emit8(a, OP_CALL)
	append(&a.wa.calls, Wasm_Fix{len(a.code), l})
	emit8(a, 0x80, 0x80, 0x80, 0x80, 0x00)
}

@(private = "file")
wa_type :: proc(a: ^Asm, params: []u8, result: u8) -> int {
	assert(len(params) <= 5, "native: wasm32 type arity")
	t := Wasm_Type{n = u8(len(params)), result = result}
	copy(t.params[:], params)
	for u, k in a.wa.types {
		if u == t {return k}
	}
	append(&a.wa.types, t)
	return len(a.wa.types) - 1
}

// ---------------------------------------------------------------- items

// The code since the last item becomes one.
@(private)
wa_flush :: proc(a: ^Asm) {
	w := &a.wa
	if len(a.code) > w.mark {
		append(&w.items, Wasm_Item{kind = .Code, lo = w.mark, hi = len(a.code)})
		w.mark = len(a.code)
	}
}

// A conditional branch to l on the i32 the code since wa_flush pushed.
@(private = "file")
wa_br_if :: proc(a: ^Asm, l: Label) {
	w := &a.wa
	append(&w.items, Wasm_Item{kind = .Br_If, label = l, lo = w.mark, hi = len(a.code)})
	w.mark = len(a.code)
}

wasm_bind :: proc(a: ^Asm, l: Label) {
	assert(a.wa.open, "native: wasm32 bind outside a function")
	w := &a.wa
	wa_flush(a)
	a.labels[l] = -2 // bound; branches resolve when the function is laid out
	w.at_item[l] = len(w.items)
	append(&w.items, Wasm_Item{kind = .Bind, label = l})
}

wasm_jmp :: proc(a: ^Asm, l: Label) {
	wa_flush(a)
	append(&a.wa.items, Wasm_Item{kind = .Br, label = l})
}

wasm_br_zero :: proc(a: ^Asm, r: Reg, l: Label, nonzero: bool) {
	wa_flush(a)
	wa_get(a, wa_reg(r))
	if !nonzero {emit8(a, I32_EQZ)}
	wa_br_if(a, l)
}

wasm_br_cmp_imm :: proc(a: ^Asm, c: Cond, r: Reg, v: u32, l: Label) {
	wa_flush(a)
	wa_get(a, wa_reg(r))
	wa_i32(a, v)
	emit8(a, COND_OP[c])
	wa_br_if(a, l)
}

wasm_br_cmp :: proc(a: ^Asm, c: Cond, r1, r2: Reg, l: Label) {
	wa_flush(a)
	wa_get(a, wa_reg(r1))
	wa_get(a, wa_reg(r2))
	emit8(a, COND_OP[c])
	wa_br_if(a, l)
}

wasm_br_state64_below :: proc(a: ^Asm, off: u32, limit: int, l: Label) {
	wa_flush(a)
	wa_push64(a, off)
	wa_global(a, limit)
	wa_mem(a, I64_LOAD, 3, 0)
	emit8(a, I64_LT_U)
	wa_br_if(a, l)
}

wasm_br_state64_below_field :: proc(a: ^Asm, off, limit: u32, l: Label) {
	wa_flush(a)
	wa_push64(a, off)
	wa_state(a)
	wa_mem(a, I64_LOAD, 3, limit)
	emit8(a, I64_LT_U)
	wa_br_if(a, l)
}

wasm_br_byte_clear :: proc(a: ^Asm, addr: int, mask: int, l: Label) {
	wa_flush(a)
	wa_global(a, addr)
	wa_mem(a, I32_LOAD8_U, 0, 0)
	if mask >= 0 {
		wa_global(a, mask)
		emit8(a, I32_AND)
	}
	emit8(a, I32_EQZ)
	wa_br_if(a, l)
}

// ---------------------------------------------------------------- functions

wasm_func_begin :: proc(a: ^Asm, state: string) -> int {
	w := &a.wa
	if w.open {wasm_finalize(a)}
	a.state = state
	w.st = imp(a, state)
	a.epilogue = new_label(a)
	idx := w.n_funcs
	w.n_funcs += 1
	w.open = true
	w.ctx_only = a.ctx_only
	w.mark = len(a.code)
	w.set_hi = -1
	w.mirror = a.mirror
	if a.mirror.base != "" {w.mirror_k = imp(a, a.mirror.base)}
	w.shared_math = a.shared_math
	wa_fields_begin(a)
	cache_sync(a, false)
	return idx
}

// The function's end. Code may still follow it (a shared lookup, as the
// r5900 backend places after func_end): the function is laid out at the
// next func_begin or at finish.
wasm_func_end :: proc(a: ^Asm) {
	assert(a.wa.open, "native: wasm32 func_end outside a function")
	bind(a, a.epilogue)
	wasm_ret(a)
}

wasm_ret :: proc(a: ^Asm) {
	cache_sync(a, true)
	mir_sync(a, MIRROR_ALL[:], .Sync_Out)
	emit8(a, OP_RETURN)
}

wasm_cache_sync :: proc(a: ^Asm, k: int, off: u32, store: bool) {
	if store {
		wa_state(a)
		wa_get(a, L_CACHE + k)
		wa_mem(a, I32_STORE, 2, off)
	} else {
		wa_state(a)
		wa_mem(a, I32_LOAD, 2, off)
		wa_set(a, L_CACHE + k)
	}
}

wasm_cache64_sync :: proc(a: ^Asm, store: bool) {
	wa_state(a)
	if store {
		wa_get(a, L_C64)
		wa_mem(a, I64_STORE, 3, a.cached64)
	} else {
		wa_mem(a, I64_LOAD, 3, a.cached64)
		wa_set(a, L_C64)
	}
}

// r = the cached 64-bit field's low half, or its high one.
wasm_cache64_load :: proc(a: ^Asm, r: Reg, high: bool) {
	wa_get(a, L_C64)
	if high {
		wa_i64(a, 32)
		emit8(a, I64_SHR_U)
	}
	emit8(a, I32_WRAP)
	wa_set(a, wa_reg(r))
}

wasm_cache_mov :: proc(a: ^Asm, r: Reg, k: int, to_cache: bool) {
	if to_cache {
		wa_get(a, wa_reg(r))
		wa_set(a, L_CACHE + k)
	} else {
		wa_get(a, L_CACHE + k)
		wa_set(a, wa_reg(r))
	}
}

wasm_cache_imm :: proc(a: ^Asm, k: int, v: u32) {
	wa_i32(a, v)
	wa_set(a, L_CACHE + k)
}

// ---------------------------------------------------------------- scalar

wasm_state_load :: proc(a: ^Asm, dst: Reg, off: u32) {
	if wa_field_load32(a, dst, off) {return}
	wa_state(a)
	wa_mem(a, I32_LOAD, 2, off)
	wa_set(a, wa_reg(dst))
}

wasm_state_store :: proc(a: ^Asm, off: u32, src: Reg) {
	if wa_field_store32(a, off, src) {return}
	wa_state(a)
	wa_get(a, wa_reg(src))
	wa_mem(a, I32_STORE, 2, off)
}

wasm_state64_cond :: proc(a: ^Asm, c: Cond, dst: Reg, x, y: u32, zero: bool) {
	wa_push64(a, x)
	if zero {wa_i64(a, 0)} else {wa_push64(a, y)}
	emit8(a, COND_OP[c] + 0x0b) // the i64 compare: each sits 0x0b past its i32 one
	wa_set(a, wa_reg(dst))
}

wasm_state_add64 :: proc(a: ^Asm, off, v: u32, sub: bool) {
	if off == a.cached64 {
		wa_get(a, L_C64)
		wa_i64(a, i64(v))
		emit8(a, I64_SUB if sub else I64_ADD)
		wa_set(a, L_C64)
		return
	}
	wa_state(a)
	wa_state(a)
	wa_mem(a, I64_LOAD, 3, off)
	wa_i64(a, i64(v))
	emit8(a, I64_SUB if sub else I64_ADD)
	wa_mem(a, I64_STORE, 3, off)
}

wasm_entry_pc :: proc(a: ^Asm, dst: Reg) {
	assert(!a.ctx_only, "native: entry_pc in a ctx_only function")
	wa_get(a, L_PC)
	wa_set(a, wa_reg(dst))
}

wasm_mov_imm :: proc(a: ^Asm, dst: Reg, v: u32) {
	wa_i32(a, v)
	wa_set(a, wa_reg(dst))
}

wasm_mov :: proc(a: ^Asm, dst, src: Reg) {
	wa_get(a, wa_reg(src))
	wa_set(a, wa_reg(dst))
}

wasm_alu :: proc(a: ^Asm, op: Alu, dst, src: Reg) {
	wa_get(a, wa_reg(dst))
	wa_get(a, wa_reg(src))
	emit8(a, ALU_OP[op])
	wa_set(a, wa_reg(dst))
}

wasm_alu_imm :: proc(a: ^Asm, op: Alu, dst: Reg, v: u32) {
	wa_get(a, wa_reg(dst))
	wa_i32(a, v)
	emit8(a, ALU_OP[op])
	wa_set(a, wa_reg(dst))
}

wasm_clz :: proc(a: ^Asm, dst: Reg) {
	wa_get(a, wa_reg(dst))
	emit8(a, I32_CLZ)
	wa_set(a, wa_reg(dst))
}

wasm_not :: proc(a: ^Asm, dst: Reg) {
	wasm_alu_imm(a, .Xor, dst, 0xffffffff)
}

wasm_set_cond :: proc(a: ^Asm, c: Cond, dst, src: Reg) {
	wa_get(a, wa_reg(dst))
	wa_get(a, wa_reg(src))
	emit8(a, COND_OP[c])
	wa_set(a, wa_reg(dst))
}

wasm_imp_ldst :: proc(a: ^Asm, r: Reg, base: string, store: bool, off: u32, w: Width, signed: bool) {
	assert(w == .B32 || w == .B16, "native: imp_load width")
	if mir_imp_ldst(a, r, base, store, off, w, signed) {return}
	wa_global(a, imp(a, base))
	if store {
		wa_get(a, wa_reg(r))
		wa_mem(a, I32_STORE if w == .B32 else I32_STORE16, 2 if w == .B32 else 1, off)
		return
	}
	op := u8(I32_LOAD)
	if w == .B16 {op = I32_LOAD16_S if signed else I32_LOAD16_U}
	wa_mem(a, op, 2 if w == .B32 else 1, off)
	wa_set(a, wa_reg(r))
}

// ---------------------------------------------------------------- floats

wasm_float_op :: proc(a: ^Asm, op: Vop, dst, src: Reg) {
	OPS :: [4]u8{0x92, 0x93, 0x94, 0x95} // f32 add, sub, mul, div
	ops := OPS
	k := 0
	#partial switch op {
	case .Fadd:
		k = 0
	case .Fsub:
		k = 1
	case .Fmul:
		k = 2
	case .Fdiv:
		k = 3
	case:
		panic("native: float_op")
	}
	wa_get(a, wa_reg(dst))
	emit8(a, F32_REINTERPRET)
	wa_get(a, wa_reg(src))
	emit8(a, F32_REINTERPRET)
	emit8(a, ops[k])
	emit8(a, I32_REINTERPRET)
	wa_set(a, wa_reg(dst))
}

wasm_float_sqrt :: proc(a: ^Asm, r: Reg) {
	wa_get(a, wa_reg(r))
	emit8(a, F32_REINTERPRET, 0x91, I32_REINTERPRET) // f32.sqrt
	wa_set(a, wa_reg(r))
}

// cpu.cvt_s: f64.convert_i32_s, the low 29 mantissa bits cleared,
// f32.demote_f64.
wasm_int_to_float :: proc(a: ^Asm, r: Reg) {
	wa_get(a, wa_reg(r))
	emit8(a, 0xb7, 0xbd) // f64.convert_i32_s, i64.reinterpret_f64
	wa_i64(a, -0x2000_0000)
	emit8(a, I64_AND, 0xbf, 0xb6, I32_REINTERPRET) // f64.reinterpret_i64, f32.demote_f64
	wa_set(a, wa_reg(r))
}

// trunc_sat, but 0x80000000 for NaN and at or above 2^31, as cvttss2si.
wasm_float_to_int :: proc(a: ^Asm, r: Reg) {
	wa_get(a, wa_reg(r))
	emit8(a, F32_REINTERPRET, 0xfc, 0x00) // i32.trunc_sat_f32_s
	wa_i32(a, 0x80000000)
	wa_get(a, wa_reg(r))
	emit8(a, F32_REINTERPRET)
	emit8(a, 0x43, 0x00, 0x00, 0x00, 0x4f) // f32.const 2^31
	emit8(a, F32_LT, OP_SELECT)
	wa_set(a, wa_reg(r))
}

// ---------------------------------------------------------------- vectors

wasm_vec_ldst :: proc(a: ^Asm, v: Vreg, off: u32, store: bool, base: string) {
	if l := mir_vec(a, base, off, store); l != 0 {
		wa_get(a, wa_vreg(v) if store else l)
		wa_set(a, l if store else wa_vreg(v))
		return
	}
	assert(base != "" || wa_field_at(a, off) == nil, "native: a vector access of a field in a local")
	wa_global(a, a.wa.st if base == "" else imp(a, base))
	if store {
		wa_get(a, wa_vreg(v))
		wa_simd_mem(a, V_STORE, 4, off)
	} else {
		wa_simd_mem(a, V_LOAD, 4, off)
		wa_set(a, wa_vreg(v))
	}
}

wasm_vec_copy :: proc(a: ^Asm, dst, src: Vreg) {
	wa_get(a, wa_vreg(src))
	wa_set(a, wa_vreg(dst))
}

// The bytes of i8x16.shuffle for op; 0-15 are dst's and 16-31 src's. false:
// op is not a shuffle.
@(private = "file")
wa_vop_shuffle :: proc(op: Vop) -> (lanes: [16]u8, ok: bool) {
	#partial switch op {
	case .Zip_Lo8, .Zip_Hi8:
		at := u8(0 if op == .Zip_Lo8 else 8)
		for i in u8(0) ..< 8 {lanes[2 * i], lanes[2 * i + 1] = at + i, 16 + at + i}
	case .Zip_Lo64:
		for i in u8(0) ..< 8 {lanes[i], lanes[8 + i] = i, 16 + i}
	case .Zip_Hi64:
		for i in u8(0) ..< 8 {lanes[i], lanes[8 + i] = 8 + i, 24 + i}
	case .Zip_Lo16, .Zip_Hi16:
		at := u8(0 if op == .Zip_Lo16 else 4)
		for i in u8(0) ..< 4 {
			h := 2 * (at + i)
			lanes[4 * i], lanes[4 * i + 1] = h, h + 1
			lanes[4 * i + 2], lanes[4 * i + 3] = 16 + h, 17 + h
		}
	case .Zip_Lo32, .Zip_Hi32:
		at := u8(0 if op == .Zip_Lo32 else 2)
		for i in u8(0) ..< 2 {
			for j in u8(0) ..< 4 {
				lanes[8 * i + j] = 4 * (at + i) + j
				lanes[8 * i + 4 + j] = 16 + 4 * (at + i) + j
			}
		}
	case .Even8:
		for i in u8(0) ..< 16 {lanes[i] = 2 * i}
	case .Even16:
		for i in u8(0) ..< 8 {
			lanes[2 * i] = 4 * i
			lanes[2 * i + 1] = 4 * i + 1
		}
	case .Even32:
		for i in u8(0) ..< 4 {
			for j in u8(0) ..< 4 {lanes[4 * i + j] = 8 * i + j}
		}
	case:
		return {}, false
	}
	return lanes, true
}

wasm_vec_op :: proc(a: ^Asm, op: Vop, dst, src: Vreg) {
	d, s := wa_vreg(dst), wa_vreg(src)
	if code := VOP_SIMPLE[op]; code != 0 {
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, code)
		wa_set(a, d)
		return
	}
	if lanes, ok := wa_vop_shuffle(op); ok {
		wa_get(a, d)
		wa_get(a, s)
		wa_shuffle(a, lanes)
		wa_set(a, d)
		return
	}
	#partial switch op {
	case .Nor:
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, V_OR)
		wa_simd(a, V_NOT)
	case .Andn:
		wa_get(a, s)
		wa_get(a, d)
		wa_simd(a, V_ANDNOT)
	case .Itof:
		wa_get(a, s)
		wa_simd(a, V_CONVERT)
	case .Ftoi:
		// trunc_sat where src < 2^31, else 0x80000000 (NaN too), as cvttps2dq.
		wa_get(a, s)
		wa_simd(a, V_TRUNC_SAT)
		wa_splat(a, 0x80000000)
		wa_get(a, s)
		wa_splat(a, 0x4f000000)
		wa_simd(a, V_F32_LT)
		wa_simd(a, V_BITSELECT)
	case .Dup16:
		lanes: [16]u8
		for i in u8(0) ..< 4 {
			lanes[2 * i], lanes[2 * i + 1] = 0, 1
			lanes[8 + 2 * i], lanes[9 + 2 * i] = 8, 9
		}
		wa_get(a, s)
		wa_get(a, s)
		wa_shuffle(a, lanes)
	case .Addu32:
		// The sum, or all ones where it wrapped below dst.
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, V_I32_ADD)
		wa_tee(a, L_VT)
		wa_get(a, L_VT)
		wa_get(a, d)
		wa_simd(a, V_I32_LT_U)
		wa_simd(a, V_OR)
	case .Subu32:
		// The difference where dst > src, else 0.
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, V_I32_SUB)
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, V_I32_GT_U)
		wa_simd(a, V_AND)
	case .Adds32, .Subs32:
		// r = dst op src; where it overflowed (r's sign differs from dst's
		// and from src's for an add, from dst's and not src's for a
		// subtract), the limit on dst's side.
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, V_I32_ADD if op == .Adds32 else V_I32_SUB)
		wa_set(a, L_VT)
		wa_get(a, d)
		wa_i32(a, 31)
		wa_simd(a, V_I32_SHR_S)
		wa_splat(a, 0x7fffffff)
		wa_simd(a, V_XOR)
		wa_get(a, L_VT)
		wa_get(a, L_VT)
		wa_get(a, d)
		wa_simd(a, V_XOR)
		if op == .Adds32 {
			wa_get(a, L_VT)
			wa_get(a, s)
		} else {
			wa_get(a, d)
			wa_get(a, s)
		}
		wa_simd(a, V_XOR)
		wa_simd(a, V_AND)
		wa_i32(a, 31)
		wa_simd(a, V_I32_SHR_S)
		wa_simd(a, V_BITSELECT)
	case .Abs16:
		wa_splat(a, 0)
		wa_get(a, s)
		wa_simd(a, V_I16_SUB_SAT_S)
		wa_get(a, s)
		wa_simd(a, V_I16_MAX_S)
	case .Abs32:
		// abs leaves the least i32 as itself; adding its sign makes it the
		// largest.
		wa_get(a, s)
		wa_simd(a, V_I32_ABS)
		wa_tee(a, L_VT)
		wa_get(a, L_VT)
		wa_i32(a, 31)
		wa_simd(a, V_I32_SHR_S)
		wa_simd(a, V_I32_ADD)
	case .Widen_Lo:
		wa_get(a, s)
		wa_simd(a, V_PROMOTE)
	case .Widen_Hi:
		hi: [16]u8
		for i in u8(0) ..< 16 {hi[i] = (8 + i) & 15}
		wa_get(a, s)
		wa_get(a, s)
		wa_shuffle(a, hi)
		wa_simd(a, V_PROMOTE)
	case .Narrow:
		// demote zeroes lanes 2-3; the shuffle keeps lanes 0-1 of each.
		lo: [16]u8
		for i in u8(0) ..< 8 {lo[i], lo[8 + i] = i, 16 + i}
		wa_get(a, d)
		wa_simd(a, V_DEMOTE)
		wa_get(a, s)
		wa_simd(a, V_DEMOTE)
		wa_shuffle(a, lo)
	case .Min32p:
		wa_get(a, d)
		wa_get(a, s)
		wa_get(a, d)
		wa_get(a, s)
		wa_simd(a, V_F32_LT)
		wa_simd(a, V_BITSELECT)
	case:
		fmt.panicf("native: wasm32 vector op %v", op)
	}
	wa_set(a, d)
}

wasm_vec_shuf32 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	b: [16]u8
	for k in 0 ..< 4 {
		for j in u8(0) ..< 4 {b[4 * k + int(j)] = 4 * lanes[k] + j}
	}
	wa_get(a, wa_vreg(src))
	wa_get(a, wa_vreg(src))
	wa_shuffle(a, b)
	wa_set(a, wa_vreg(dst))
}

wasm_vec_shuf16 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	b: [16]u8
	for k in 0 ..< 4 {
		for j in u8(0) ..< 2 {
			b[2 * k + int(j)] = 2 * lanes[k] + j
			b[8 + 2 * k + int(j)] = 8 + 2 * lanes[k] + j
		}
	}
	wa_get(a, wa_vreg(src))
	wa_get(a, wa_vreg(src))
	wa_shuffle(a, b)
	wa_set(a, wa_vreg(dst))
}

wasm_vec_splat_load :: proc(a: ^Asm, dst: Vreg, base: string, off: u32) {
	if l := mir_word(a, base, off, false); l != 0 {
		wa_get(a, l)
		wa_simd(a, V_I32_SPLAT)
		wa_set(a, wa_vreg(dst))
		return
	}
	wa_global(a, imp(a, base))
	wa_simd_mem(a, V_LOAD32_SPLAT, 2, off)
	wa_set(a, wa_vreg(dst))
}

// Lane 0's sign in bit 3: the lanes reversed, then bitmask.
wasm_vec_signs :: proc(a: ^Asm, dst: Reg, v: Vreg) {
	b: [16]u8
	for k in u8(0) ..< 4 {
		for j in u8(0) ..< 4 {b[4 * k + j] = 4 * (3 - k) + j}
	}
	wa_get(a, wa_vreg(v))
	wa_get(a, wa_vreg(v))
	wa_shuffle(a, b)
	wa_simd(a, V_I32_BITMASK)
	wa_set(a, wa_reg(dst))
}

wasm_vec_shift16 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	OPS :: [3]u32{0x8b, 0x8d, 0x8c} // i16x8 shl, shr_u, shr_s
	wasm_vec_shift(a, OPS, op, v, n)
}

wasm_vec_shift32 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	OPS :: [3]u32{0xab, 0xad, 0xac} // i32x4 shl, shr_u, shr_s
	wasm_vec_shift(a, OPS, op, v, n)
}

@(private = "file")
wasm_vec_shift :: proc(a: ^Asm, ops: [3]u32, op: Alu, v: Vreg, n: u32) {
	k := 0
	#partial switch op {
	case .Shl:
		k = 0
	case .Shr:
		k = 1
	case .Sar:
		k = 2
	case:
		panic("native: vector shift")
	}
	wa_get(a, wa_vreg(v))
	wa_i32(a, n)
	wa_simd(a, ops[k])
	wa_set(a, wa_vreg(v))
}

// lo and hi side by side in buf, then the 16 bytes from byte A.
wasm_vec_funnel8 :: proc(a: ^Asm, dst, lo, hi: u32, buf: int) {
	wa_global(a, buf)
	wa_state(a)
	wa_simd_mem(a, V_LOAD, 4, lo)
	wa_simd_mem(a, V_STORE, 4, 0)
	wa_global(a, buf)
	wa_state(a)
	wa_simd_mem(a, V_LOAD, 4, hi)
	wa_simd_mem(a, V_STORE, 4, 16)
	wa_state(a)
	wa_global(a, buf)
	wa_get(a, wa_reg(.A))
	emit8(a, I32_ADD)
	wa_simd_mem(a, V_LOAD, 0, 0)
	wa_simd_mem(a, V_STORE, 4, dst)
}

wasm_vec_ldst_at :: proc(a: ^Asm, v: Vreg, base: int, store: bool) {
	wa_global(a, base)
	wa_get(a, wa_reg(.A))
	emit8(a, I32_ADD)
	if store {
		wa_get(a, wa_vreg(v))
		wa_simd_mem(a, V_STORE, 0, 0)
	} else {
		wa_simd_mem(a, V_LOAD, 0, 0)
		wa_set(a, wa_vreg(v))
	}
}

// ---------------------------------------------------------------- wide

// The 64-bit product in w; lo and hi get its halves and A the low one, as
// x64 leaves eax.
wasm_mul_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	ext := u8(I64_EXTEND_S if signed else I64_EXTEND_U)
	wa_get(a, wa_reg(x))
	emit8(a, ext)
	wa_get(a, wa_reg(y))
	emit8(a, ext)
	emit8(a, I64_MUL)
	wa_set(a, L_W)
	wa_state(a)
	wa_get(a, L_W)
	wa_mem(a, I64_STORE32, 2, lo)
	wa_state(a)
	wa_get(a, L_W)
	wa_i64(a, 32)
	emit8(a, I64_SHR_U)
	wa_mem(a, I64_STORE32, 2, hi)
	wa_get(a, L_W)
	emit8(a, I32_WRAP)
	wa_set(a, wa_reg(.A))
}

wasm_div_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	div, rem := u8(0x6d), u8(0x6f) // i32.div_s, rem_s
	if !signed {div, rem = 0x6e, 0x70}
	wa_get(a, wa_reg(x))
	wa_get(a, wa_reg(y))
	emit8(a, div)
	wa_set(a, L_T0)
	wa_get(a, wa_reg(x))
	wa_get(a, wa_reg(y))
	emit8(a, rem)
	wa_set(a, L_T1)
	wa_state(a)
	wa_get(a, L_T0)
	wa_mem(a, I32_STORE, 2, lo)
	wa_state(a)
	wa_get(a, L_T1)
	wa_mem(a, I32_STORE, 2, hi)
	wa_get(a, L_T0)
	wa_set(a, wa_reg(.A))
}

// The sum lives in its own i64 local, and A gets its low half after each
// step. A write to A between steps does not reach the sum, as it does on
// x64; the backends start each sum with Set after one.
wasm_mac64 :: proc(a: ^Asm, op: Mac, x, y: Reg) {
	if op != .Set {wa_get(a, L_ACC)}
	wa_get(a, wa_reg(x))
	emit8(a, I64_EXTEND_S)
	wa_get(a, wa_reg(y))
	emit8(a, I64_EXTEND_S)
	emit8(a, I64_MUL)
	switch op {
	case .Set:
	case .Add:
		emit8(a, I64_ADD)
	case .Sub:
		emit8(a, I64_SUB)
	}
	wa_tee(a, L_ACC)
	emit8(a, I32_WRAP)
	wa_set(a, wa_reg(.A))
}

wasm_mac64_split :: proc(a: ^Asm, dst: Reg) {
	wa_get(a, L_ACC)
	wa_i64(a, 32)
	emit8(a, I64_SHR_S, I32_WRAP)
	wa_set(a, wa_reg(dst))
	wa_get(a, L_ACC)
	wa_i64(a, 0xffffffff)
	emit8(a, I64_AND)
	wa_tee(a, L_ACC)
	emit8(a, I32_WRAP)
	wa_set(a, wa_reg(.A))
}

wasm_mac64_wrap :: proc(a: ^Asm, n: u32, dst: Reg) {
	wa_get(a, L_ACC)
	wa_i64(a, i64(64 - n))
	emit8(a, I64_SHL)
	wa_i64(a, i64(64 - n))
	emit8(a, I64_SHR_S)
	wa_set(a, L_W)
	wa_get(a, L_ACC)
	wa_get(a, L_W)
	emit8(a, I64_SUB)
	wa_i64(a, i64(n))
	emit8(a, I64_SHR_S, I32_WRAP)
	wa_set(a, wa_reg(dst))
	wa_get(a, L_W)
	wa_tee(a, L_ACC)
	emit8(a, I32_WRAP)
	wa_set(a, wa_reg(.A))
}

// ---------------------------------------------------------------- calls

wasm_call :: proc(a: ^Asm, k: int, args: []Reg) {
	name := a.imports[k]
	if len(a.sig_index) == 0 {
		for s, i in a.sigs {a.sig_index[s.name] = i}
	}
	i, ok := a.sig_index[name]
	if !ok {fmt.panicf("native: wasm32 call of %s, which has no signature", name)}
	sig := a.sigs[i]
	if int(sig.args) != len(args) {
		fmt.panicf("native: wasm32 call of %s with %d arguments; its signature has %d", name, len(args), sig.args)
	}
	params := [5]u8{I32, I32, I32, I32, I32}
	t := wa_type(a, params[:sig.args + 1], I32 if sig.result else 0)
	touched := mir_touched(a, name)
	mir_sync(a, touched, .Sync_Out)
	for r in args {wa_get(a, wa_reg(r))}
	wa_get(a, wa_ctx(a))
	wa_global(a, k)
	emit8(a, OP_CALL_INDIRECT)
	wa_uleb(&a.code, u64(t))
	emit8(a, 0x00) // table 0
	if sig.result {wa_set(a, wa_reg(.A))}
	mir_sync(a, touched, .Sync_In)
}

// Local dst = the call table entry at the guest address in local t, 0 for
// none: the slice at import tk (data at 0, len at 4) holds one per word
// from the u32 at import lk. Out of range or misaligned is none; a nil
// slice has len 0. d and ok are scratch locals.
@(private = "file")
wa_table_slot :: proc(a: ^Asm, dst, t, d, ok, tk, lk: int) {
	wa_get(a, t) // d = t - lo
	wa_global(a, lk)
	wa_mem(a, I32_LOAD, 2, 0)
	emit8(a, I32_SUB)
	wa_set(a, d)
	wa_get(a, d) // ok = d < len << 2 && d & 3 == 0
	wa_global(a, tk)
	wa_mem(a, I32_LOAD, 2, 4)
	wa_i32(a, 2)
	emit8(a, I32_SHL, I32_LT_U)
	wa_get(a, d)
	wa_i32(a, 3)
	emit8(a, I32_AND, I32_EQZ, I32_AND)
	wa_set(a, ok)
	wa_global(a, tk) // ok ? data[d >> 2] : 0, loading data[0] when not
	wa_mem(a, I32_LOAD, 2, 0)
	wa_get(a, d)
	wa_i32(a, 0)
	wa_get(a, ok)
	emit8(a, OP_SELECT, I32_ADD)
	wa_mem(a, I32_LOAD, 2, 0)
	wa_i32(a, 0)
	wa_get(a, ok)
	emit8(a, OP_SELECT)
	wa_set(a, dst)
}

// The u64 at the address in import name += 1.
@(private = "file")
wasm_imp_inc64 :: proc(a: ^Asm, name: string) {
	k := imp(a, name)
	wa_global(a, k)
	wa_global(a, k)
	wa_mem(a, I64_LOAD, 3, 0)
	wa_i64(a, 1)
	emit8(a, I64_ADD)
	wa_mem(a, I64_STORE, 3, 0)
}

wasm_call_func :: proc(a: ^Asm, l: Label) {
	if !a.ctx_only {wa_i32(a, 0)}
	wa_get(a, wa_ctx(a))
	wa_call_label(a, l)
}

// The call of the guest function at t returning to link through the
// shared routine c describes (Wasm_Call): on its fast return go on at
// back with the cached fields reloaded, else return, the state written.
wasm_inline_call :: proc(a: ^Asm, c: Wasm_Call, t: Reg, link: u32, back: Label) {
	assert(!a.ctx_only, "native: wasm32 inline_call under ctx_only")
	w := &a.wa
	if !w.has_call {
		w.call = c
		w.call_at = new_label(a)
		w.has_call = true
	}
	assert(w.call == c, "native: wasm32 inline_call with two routines")
	cache_sync(a, true)
	wa_get(a, wa_reg(t))
	wa_i32(a, link)
	wa_get(a, wa_ctx(a))
	wa_call_label(a, w.call_at)
	emit8(a, I32_EQZ, OP_IF, VOID, OP_RETURN, OP_END)
	cache_sync(a, false)
	jmp(a, back)
}

// The jump to the guest address in t outside the function's blocks (a
// tail call, or a branch into another function's code) through the shared
// routine c describes: in place, as the runner would go on there, when
// native code is at t, no mod is in play and the in-line depth is under
// its cap, the code at t's way out being the function's own; else with
// the exit_none exit at t. Either way the function returns after it.
wasm_inline_jump :: proc(a: ^Asm, c: Wasm_Call, t: Reg) {
	assert(!a.ctx_only, "native: wasm32 inline_jump under ctx_only")
	w := &a.wa
	if !w.has_jump {
		w.jump = c
		w.jump_at = new_label(a)
		w.has_jump = true
	}
	assert(w.jump == c, "native: wasm32 inline_jump with two routines")
	cache_sync(a, true)
	wa_get(a, wa_reg(t))
	wa_get(a, wa_ctx(a))
	wa_call_label(a, w.jump_at)
	// The state is the code at t's (or the runner's to go on with): no
	// cached field goes back over it.
	emit8(a, OP_RETURN)
}

// The shared in-place jump routine's locals: its parameters, then 3 i32.
@(private = "file")
J_T :: 0
@(private = "file")
J_CTX :: 1
@(private = "file")
J_FN :: 2
@(private = "file")
J_D :: 3
@(private = "file")
J_OK :: 4

// The body of the shared in-place jump routine (inline_jump), of type
// (t, ctx: i32).
@(private = "file")
wasm_emit_jump :: proc(a: ^Asm, c: Wasm_Call) {
	dk, ek := imp(a, c.depth), imp(a, c.exit)
	emit8(a, OP_BLOCK, VOID) // the checks; a failed one leaves it
	wa_global(a, imp(a, c.mod_on))
	wa_mem(a, I32_LOAD8_U, 0, 0)
	emit8(a, OP_BR_IF, 0)
	wa_global(a, dk)
	wa_mem(a, I32_LOAD, 2, 0)
	wa_i32(a, c.max_depth)
	emit8(a, I32_GE_U, OP_BR_IF, 0)
	wa_table_slot(a, J_FN, J_T, J_D, J_OK, imp(a, c.table), imp(a, c.text_lo))
	if c.resolve != "" {
		wa_get(a, J_FN)
		emit8(a, I32_EQZ, OP_IF, VOID)
		wa_get(a, J_T)
		wa_get(a, J_CTX)
		wa_global(a, imp(a, c.resolve))
		emit8(a, OP_CALL_INDIRECT)
		wa_uleb(&a.code, u64(wa_type(a, {I32, I32}, I32)))
		emit8(a, 0x00)
		wa_set(a, J_FN)
		emit8(a, OP_END)
	}
	wa_get(a, J_FN)
	emit8(a, I32_EQZ, OP_BR_IF, 0)
	wa_imp_add32(a, dk, 1)
	wasm_imp_inc64(a, c.jumps)
	wa_get(a, J_T)
	wa_get(a, J_CTX)
	wa_get(a, J_FN)
	emit8(a, OP_CALL_INDIRECT)
	wa_uleb(&a.code, u64(wa_type(a, {I32, I32}, 0)))
	emit8(a, 0x00)
	wa_imp_add32(a, dk, 0xffffffff)
	emit8(a, OP_RETURN, OP_END)
	wa_global(a, ek) // left: the runner goes on at t
	wa_i32(a, c.exit_none)
	wa_mem(a, I32_STORE, 2, 0)
	wa_global(a, ek)
	wa_get(a, J_T)
	wa_mem(a, I32_STORE, 2, c.exit_pc)
	emit8(a, OP_END) // the function
}

// The shared in-line call routine's locals: its parameters, then 4 i32.
@(private = "file")
H_T :: 0
@(private = "file")
H_LINK :: 1
@(private = "file")
H_CTX :: 2
@(private = "file")
H_FN :: 3
@(private = "file")
H_D :: 4
@(private = "file")
H_OK :: 5
@(private = "file")
H_SP :: 6

// Leave the check block counting counter when the i32 on the stack is set
// (depth: the blocks out to it, 1 from the check block itself).
@(private = "file")
wa_call_fall :: proc(a: ^Asm, counter: string, depth: u8 = 1) {
	emit8(a, OP_IF, VOID)
	wasm_imp_inc64(a, counter)
	emit8(a, OP_BR, depth, OP_END)
}

// The u32 at the address in import k += v (a wrapping add).
@(private = "file")
wa_imp_add32 :: proc(a: ^Asm, k: int, v: u32, op: u8 = I32_ADD) {
	wa_global(a, k)
	wa_global(a, k)
	wa_mem(a, I32_LOAD, 2, 0)
	wa_i32(a, v)
	emit8(a, op)
	wa_mem(a, I32_STORE, 2, 0)
}

// The body of the shared in-line call routine (Wasm_Call).
@(private = "file")
wasm_emit_call :: proc(a: ^Asm, c: Wasm_Call) {
	st, dk, ek := imp(a, c.state), imp(a, c.depth), imp(a, c.exit)
	emit8(a, OP_BLOCK, VOID) // the checks; a failed one leaves it
	wa_get(a, H_T) // a call to its own return address is no call
	wa_get(a, H_LINK)
	emit8(a, I32_EQ, OP_BR_IF, 0)
	wa_global(a, st)
	wa_mem(a, I64_LOAD, 3, c.cycles)
	wa_global(a, imp(a, c.next_event))
	wa_mem(a, I64_LOAD, 3, 0)
	emit8(a, I64_LT_U, I32_EQZ)
	if c.events != "" {
		emit8(a, OP_IF, VOID) // due: run them in place, else leave
		wa_i32(a, 0)
		wa_get(a, H_CTX)
		wa_global(a, imp(a, c.events))
		emit8(a, OP_CALL_INDIRECT)
		wa_uleb(&a.code, u64(wa_type(a, {I32, I32}, I32)))
		emit8(a, 0x00)
		emit8(a, I32_EQZ)
		wa_call_fall(a, c.fall[0], 2)
		emit8(a, OP_END)
	} else {
		wa_call_fall(a, c.fall[0])
	}
	wa_global(a, imp(a, c.mod_on))
	wa_mem(a, I32_LOAD8_U, 0, 0)
	wa_call_fall(a, c.fall[1])
	wa_global(a, dk)
	wa_mem(a, I32_LOAD, 2, 0)
	wa_i32(a, c.max_depth)
	emit8(a, I32_GE_U)
	wa_call_fall(a, c.fall[2])
	wa_table_slot(a, H_FN, H_T, H_D, H_OK, imp(a, c.table), imp(a, c.text_lo))
	if c.resolve != "" {
		wa_get(a, H_FN)
		emit8(a, I32_EQZ, OP_IF, VOID)
		wa_get(a, H_T)
		wa_get(a, H_CTX)
		wa_global(a, imp(a, c.resolve))
		emit8(a, OP_CALL_INDIRECT)
		wa_uleb(&a.code, u64(wa_type(a, {I32, I32}, I32)))
		emit8(a, 0x00)
		wa_set(a, H_FN)
		emit8(a, OP_END)
	}
	wa_get(a, H_FN)
	emit8(a, I32_EQZ)
	wa_call_fall(a, c.fall[3])
	wa_imp_add32(a, dk, 1)
	wasm_imp_inc64(a, c.fast)
	wa_global(a, st)
	wa_mem(a, I32_LOAD, 2, c.sp)
	wa_set(a, H_SP)
	wa_get(a, H_T)
	wa_get(a, H_CTX)
	wa_get(a, H_FN)
	emit8(a, OP_CALL_INDIRECT)
	wa_uleb(&a.code, u64(wa_type(a, {I32, I32}, 0)))
	emit8(a, 0x00)
	wa_imp_add32(a, dk, 0xffffffff)
	// A return to link with the caller's sp, and no frame left by a
	// callee deeper in: one that returned past its own link to this one
	// left its frame, which the runner pops only as an exit's unwind.
	emit8(a, OP_BLOCK, VOID)
	wa_global(a, imp(a, c.pending))
	wa_mem(a, I32_LOAD, 2, 0)
	emit8(a, OP_BR_IF, 0)
	wa_global(a, ek)
	wa_mem(a, I32_LOAD, 2, 0)
	wa_i32(a, c.exit_return)
	emit8(a, I32_NE, OP_BR_IF, 0)
	wa_global(a, ek)
	wa_mem(a, I32_LOAD, 2, c.exit_pc)
	wa_get(a, H_LINK)
	emit8(a, I32_NE, OP_BR_IF, 0)
	wa_global(a, st)
	wa_mem(a, I32_LOAD, 2, c.sp)
	wa_get(a, H_SP)
	emit8(a, I32_NE, OP_BR_IF, 0)
	wasm_imp_inc64(a, c.returns)
	wa_i32(a, 1)
	emit8(a, OP_RETURN, OP_END)
	wa_get(a, H_LINK) // left another way: the runner gets the frame
	wa_get(a, H_SP)
	wa_get(a, H_CTX)
	wa_global(a, imp(a, c.pend))
	emit8(a, OP_CALL_INDIRECT)
	wa_uleb(&a.code, u64(wa_type(a, {I32, I32, I32}, 0)))
	emit8(a, 0x00)
	wa_i32(a, 0)
	emit8(a, OP_RETURN, OP_END)
	wa_global(a, ek) // the call's exit, for the runner to make
	wa_i32(a, c.exit_call)
	wa_mem(a, I32_STORE, 2, 0)
	wa_global(a, ek)
	wa_get(a, H_T)
	wa_mem(a, I32_STORE, 2, c.exit_pc)
	wa_global(a, ek)
	wa_get(a, H_LINK)
	wa_mem(a, I32_STORE, 2, c.exit_arg)
	wa_i32(a, 0)
	emit8(a, OP_END) // the function
}

// ---------------------------------------------------------------- RAM

// The RAM address of guest address local l masked with mask.
@(private = "file")
wa_ram_at :: proc(a: ^Asm, l: int, mask: u32) {
	wa_global(a, imp(a, a.ram.base))
	wa_get(a, l)
	wa_i32(a, mask)
	emit8(a, I32_AND, I32_ADD)
}

// A, or a wide field, = the value at the address on the stack.
@(private = "file")
wa_load_at :: proc(a: ^Asm, s: Slow, base: int) {
	switch s.w {
	case .B8:
		emit8(a, I32_LOAD8_S if s.signed else I32_LOAD8_U, 0, 0)
	case .B16:
		emit8(a, I32_LOAD16_S if s.signed else I32_LOAD16_U, 1, 0)
	case .B32:
		emit8(a, I32_LOAD, 2, 0)
	case .B64:
		emit8(a, I64_LOAD, 3, 0)
		wa_mem(a, I64_STORE, 3, s.off)
	case .B128:
		wa_simd_mem(a, V_LOAD, 0, 0)
		wa_simd_mem(a, V_STORE, 4, s.off)
	}
	_ = base
}

// The state global a wide field of s is in.
@(private = "file")
wa_field :: proc(a: ^Asm, s: Slow) -> int {
	return imp(a, s.base) if s.base != "" else imp(a, s.state)
}

// The access the generated code makes off RAM's fast path: the slow routine
// s, then the runtime call when it returns its need.
@(private = "file")
wa_slow_seq :: proc(a: ^Asm, s: Slow) {
	s := s
	if s.w >= .B64 || s.unal != .None {s.state = a.state}
	field := s.w >= .B64 && s.base == ""
	if field && !s.zero && (s.store || s.unal != .None) {wa_field_spill(a, s.off, true)}
	// The routine only says whether the runtime call is needed: one for
	// every charge.
	key := s
	key.charge = 0
	at := slow_path(a, key)
	wa_get(a, wa_reg(.A))
	if s.store && s.w <= .B32 {wa_get(a, wa_reg(.B))} else {wa_i32(a, 0)}
	wa_call_label(a, at)
	wa_tee(a, L_W)
	emit8(a, I32_WRAP)
	wa_set(a, wa_reg(.A))
	wa_get(a, L_W)
	wa_i64(a, 32)
	emit8(a, I64_SHR_U, I32_WRAP)
	emit8(a, OP_IF, VOID)
	wa_runtime(a, s)
	emit8(a, OP_END)
	if field && !s.store {wa_field_spill(a, s.off, false)}
}

// The runtime call of slow routine s.
@(private = "file")
wa_runtime :: proc(a: ^Asm, s: Slow) {
	a.wa.keep_fields = true
	defer a.wa.keep_fields = false
	if s.w >= .B64 {
		mov_imm(a, .B, s.n)
		access_call(a, s.charge, s.slow, .A, .B)
	} else if s.store {
		access_call(a, s.charge, s.slow, .A, .B)
	} else {
		access_call(a, s.charge, s.slow, .A)
	}
}

wasm_load :: proc(a: ^Asm, s: Slow) {
	r := a.ram
	wa_get(a, wa_reg(.A))
	wa_i32(a, r.outside)
	emit8(a, I32_AND)
	emit8(a, OP_IF, VOID)
	field := s.w == .B64 && s.base == "" && wa_field_at(a, s.off) != nil
	if r.mirror_mask == 0 && r.window == "" {
		wa_runtime(a, s)
		if field {wa_field_spill(a, s.off, false)}
	} else {
		wa_slow_seq(a, s)
	}
	emit8(a, OP_ELSE)
	if s.w <= .B32 {
		wa_ram_at(a, wa_reg(.A), r.size - 1)
		wa_load_at(a, s, 0)
		wa_set(a, wa_reg(.A))
	} else if field {
		wa_ram_at(a, wa_reg(.A), r.size - 1)
		emit8(a, I64_LOAD, 3, 0)
		wa_set64_end(a, s.off)
	} else {
		wa_global(a, a.wa.st if s.base == "" else imp(a, s.base))
		wa_ram_at(a, wa_reg(.A), r.size - 1)
		wa_load_at(a, s, 0)
	}
	emit8(a, OP_END)
}

wasm_slow_call :: proc(a: ^Asm, s: Slow) {
	wa_slow_seq(a, s)
}

// ---------------------------------------------------------------- slow routines

// i64 a | 1 << 32: not done, call the runtime with a.
@(private = "file")
wa_need :: proc(a: ^Asm) {
	wa_get(a, S_A)
	emit8(a, I64_EXTEND_U)
	wa_i64(a, 1 << 32)
	emit8(a, I64_OR)
}

// The access of s at the address on the stack, from a slow routine, then
// its return; c is the address local for an unaligned access.
@(private = "file")
wa_slow_access :: proc(a: ^Asm, s: Slow) {
	if s.unal != .None {
		wa_unal(a, s)
		wa_i64(a, 0)
		emit8(a, OP_RETURN)
		return
	}
	if !s.store {
		if s.w <= .B32 {
			wa_load_at(a, s, 0)
			emit8(a, I64_EXTEND_U)
		} else {
			// The field's global under the address: the address goes to u.
			wa_set(a, S_U)
			wa_global(a, wa_field(a, s))
			wa_get(a, S_U)
			wa_load_at(a, s, 0)
			wa_i64(a, 0)
		}
		emit8(a, OP_RETURN)
		return
	}
	switch s.w {
	case .B8:
		wa_get(a, S_B)
		wa_mem(a, I32_STORE8, 0, 0)
	case .B16:
		wa_get(a, S_B)
		wa_mem(a, I32_STORE16, 1, 0)
	case .B32:
		wa_get(a, S_B)
		wa_mem(a, I32_STORE, 2, 0)
	case .B64:
		if s.zero {
			wa_i64(a, 0)
		} else {
			wa_global(a, wa_field(a, s))
			wa_mem(a, I64_LOAD, 3, s.off)
		}
		wa_mem(a, I64_STORE, 0, 0)
	case .B128:
		if s.zero {
			wa_splat(a, 0)
		} else {
			wa_global(a, wa_field(a, s))
			wa_simd_mem(a, V_LOAD, 4, s.off)
		}
		wa_simd_mem(a, V_STORE, 0, 0)
	}
	wa_i64(a, 0)
	emit8(a, OP_RETURN)
}

// The merge of unaligned access s with the word or doubleword at the
// address on the stack, as merge_at in x64.odin: in i64, the register's
// field read as 32 bits for a word op, so a right shift brings in zeros.
@(private = "file")
wa_unal :: proc(a: ^Asm, s: Slow) {
	wide, left, from_top, store := unal_shape(s.unal)
	st := imp(a, s.state)
	wa_set(a, S_U)
	wa_get(a, S_U)
	if wide {wa_mem(a, I64_LOAD, 0, 0)} else {wa_mem(a, I64_LOAD32_U, 0, 0)}
	wa_set(a, S_W)
	wa_global(a, st)
	if wide {wa_mem(a, I64_LOAD, 3, s.off)} else {wa_mem(a, I64_LOAD32_U, 2, s.off)}
	wa_set(a, S_X)
	// t = 8 * the address's low bits, or the top count less that.
	if from_top {wa_i32(a, 56 if wide else 24)}
	wa_get(a, S_A)
	wa_i32(a, 7 if wide else 3)
	emit8(a, I32_AND)
	wa_i32(a, 3)
	emit8(a, I32_SHL)
	if from_top {emit8(a, I32_SUB)}
	wa_set(a, S_T)
	src, dst := S_W, S_X
	if store {src, dst = S_X, S_W}
	sh := u8(I64_SHL if left else I64_SHR_U)
	if store {
		wa_get(a, S_U)
	} else if s.unal != .LWR {
		wa_global(a, st)
	}
	// (((src sh t) ^ dst) & (mask sh t)) ^ dst
	wa_get(a, src)
	wa_get(a, S_T)
	emit8(a, I64_EXTEND_U, sh)
	wa_get(a, dst)
	emit8(a, I64_XOR)
	wa_i64(a, -1 if wide else 0xffffffff)
	wa_get(a, S_T)
	emit8(a, I64_EXTEND_U, sh, I64_AND)
	wa_get(a, dst)
	emit8(a, I64_XOR)
	if store {
		if wide {wa_mem(a, I64_STORE, 0, 0)} else {wa_mem(a, I64_STORE32, 0, 0)}
		return
	}
	if wide {
		wa_mem(a, I64_STORE, 3, s.off)
		return
	}
	if s.unal == .LWR {
		// The word's sign extends only with all four bytes loaded.
		// An arm sees nothing of the stack outside it: each pushes its own
		// operands.
		wa_set(a, S_W)
		wa_get(a, S_T)
		wa_i32(a, 0x18)
		emit8(a, I32_AND)
		emit8(a, OP_IF, VOID)
		wa_global(a, st)
		wa_get(a, S_W)
		wa_mem(a, I64_STORE32, 2, s.off)
		emit8(a, OP_ELSE)
		wa_global(a, st)
		wa_get(a, S_W)
		emit8(a, I32_WRAP, I64_EXTEND_S)
		wa_mem(a, I64_STORE, 3, s.off)
		emit8(a, OP_END)
		return
	}
	emit8(a, I32_WRAP, I64_EXTEND_S)
	wa_mem(a, I64_STORE, 3, s.off)
}

// The body of slow routine s, in a.code:
//
//	loop $top
//	  block $call
//	    block $far
//	      guards (to $call), outside and page checks (to $far): store, unal
//	      the access in place: store, unal
//	    end
//	    mirror: masked and in place (a load), or masked and again ($top)
//	    window: in place
//	  end
//	  return the need
//	end
wasm_emit_slow :: proc(a: ^Asm, s: Slow) {
	r := a.ram
	ustore := false
	if s.unal != .None {_, _, _, ustore = unal_shape(s.unal)}
	guarded := s.store || ustore
	inline := s.store || s.unal != .None
	emit8(a, OP_LOOP, VOID, OP_BLOCK, VOID, OP_BLOCK, VOID)
	mask := r.size - 1
	if s.unal != .None {
		wide, _, _, _ := unal_shape(s.unal)
		mask &~= 7 if wide else 3
	}
	if guarded {
		for g in r.guards {
			wa_global(a, imp(a, g.addr))
			wa_mem(a, I32_LOAD8_U, 0, 0)
			wa_i32(a, u32(g.mask))
			emit8(a, I32_AND, OP_BR_IF, 1)
		}
	}
	if inline {
		wa_get(a, S_A)
		wa_i32(a, r.outside)
		emit8(a, I32_AND, OP_BR_IF, 0)
	}
	if guarded {
		wa_global(a, imp(a, r.pages))
		wa_get(a, S_A)
		wa_i32(a, mask)
		emit8(a, I32_AND)
		wa_i32(a, r.page_shift)
		emit8(a, I32_SHR_U, I32_ADD)
		wa_mem(a, I32_LOAD8_U, 0, 0)
		emit8(a, OP_BR_IF, 0)
	}
	if inline {
		wa_ram_at(a, S_A, mask)
		wa_slow_access(a, s)
	}
	emit8(a, OP_END) // $far
	if r.mirror_mask != 0 {
		// A load reads the RAM address in place; a store or an unaligned
		// access starts over with it, so the checks of RAM decide.
		wa_get(a, S_A)
		wa_i32(a, r.mirror_mask)
		emit8(a, I32_AND)
		wa_i32(a, r.mirror_bits)
		emit8(a, I32_EQ, OP_IF, VOID)
		wa_get(a, S_A)
		wa_i32(a, r.size - 1)
		emit8(a, I32_AND)
		wa_set(a, S_A)
		if inline {
			emit8(a, OP_BR, 2)
		} else {
			wa_get(a, S_A)
			wa_i32(a, r.outside)
			emit8(a, I32_AND, I32_EQZ, OP_IF, VOID)
			wa_ram_at(a, S_A, r.size - 1)
			wa_slow_access(a, s)
			emit8(a, OP_END)
		}
		emit8(a, OP_END)
	}
	if r.window != "" {
		// An access running past the end calls, so the bus decides it.
		wa_get(a, S_A)
		if r.window_mask != 0 {
			wa_i32(a, r.window_mask)
			emit8(a, I32_AND)
		}
		wa_i32(a, r.window_at)
		emit8(a, I32_SUB)
		wa_tee(a, S_C)
		wa_i32(a, r.window_size - (u32(1) << u32(s.w)) + 1)
		emit8(a, I32_LT_U, OP_IF, VOID)
		wa_global(a, imp(a, r.window))
		wa_get(a, S_C)
		if s.unal != .None {
			wide, _, _, _ := unal_shape(s.unal)
			wa_i32(a, ~u32(7 if wide else 3))
			emit8(a, I32_AND)
		}
		emit8(a, I32_ADD)
		wa_slow_access(a, s)
		emit8(a, OP_END)
	}
	emit8(a, OP_END) // $call
	wa_need(a)
	emit8(a, OP_RETURN, OP_END, OP_UNREACHABLE, OP_END) // $top, the function
}

// ---------------------------------------------------------------- layout

// Lay out the open function from its items into out.
@(private)
wasm_finalize :: proc(a: ^Asm) {
	w := &a.wa
	assert(w.open, "native: wasm32 layout with no function")
	// Laid out at the next func_begin or at finish, after the caller may
	// have set Asm.ctx_only for another function: the type and locals are
	// the ones it began with.
	ctx_only := a.ctx_only
	a.ctx_only = w.ctx_only
	defer a.ctx_only = ctx_only
	wa_flush(a)
	items := w.items[:]
	n_items := len(items)

	Con :: struct {
		o, c:  int, // opens before item o, closes before item c
		label: Label,
		loop:  bool,
		dead:  bool,
	}
	Use :: struct {
		bind, fmin, bmax: int,
		block, loop:      int, // Con index, or -1
	}
	uses := make(map[Label]Use, context.temp_allocator)
	for it, i in items {
		if it.kind != .Br && it.kind != .Br_If {continue}
		b, ok := w.at_item[it.label]
		if !ok {fmt.panicf("native: wasm32 branch to label %d, not bound in its function", it.label)}
		u := uses[it.label] or_else Use{b, max(int), -1, -1, -1}
		if i < b {u.fmin = min(u.fmin, i)} else {u.bmax = max(u.bmax, i)}
		uses[it.label] = u
	}
	// Constructs in bind order, so the layout does not depend on the map's.
	cons := make([dynamic]Con, context.temp_allocator)
	for it in items {
		if it.kind != .Bind {continue}
		u, ok := &uses[it.label]
		if !ok {continue}
		if u.fmin < u.bind {
			u.block = len(cons)
			append(&cons, Con{o = u.fmin, c = u.bind, label = it.label})
		}
		if u.bmax > u.bind {
			u.loop = len(cons)
			append(&cons, Con{o = u.bind, c = u.bmax + 1, label = it.label, loop = true})
		}
	}
	demoted := make(map[Label]bool, context.temp_allocator)
	demote :: proc(cons: []Con, uses: map[Label]Use, demoted: ^map[Label]bool, l: Label) {
		demoted[l] = true
		u := uses[l]
		if u.block >= 0 {cons[u.block].dead = true}
		if u.loop >= 0 {cons[u.loop].dead = true}
	}
	order := make([]int, len(cons), context.temp_allocator)
	for &k, i in order {k = i}
	by_open :: proc(cons: []Con, order: []int) {
		context.user_ptr = raw_data(cons)
		coldsort.sort_by(order, proc(x, y: int) -> bool {
			cs := ([^]Con)(context.user_ptr)
			p, q := cs[x], cs[y]
			if p.o != q.o {return p.o < q.o}
			if p.c != q.c {return p.c > q.c}
			return x < y
		})
	}
	// One sweep in opening order makes the constructs nest: a block that
	// would cross the one it opens in opens before it instead, and a loop
	// that would ends with it; a loop that crosses a block makes the
	// block's label go through the dispatch.
	by_open(cons[:], order)
	stack := make([dynamic]int, context.temp_allocator)
	held := make([dynamic]int, context.temp_allocator)
	for x in order {
		X := &cons[x]
		if X.dead {continue}
		for len(stack) > 0 && (cons[stack[len(stack) - 1]].c <= X.o || cons[stack[len(stack) - 1]].dead) {
			pop(&stack)
		}
		clear(&held)
		for len(stack) > 0 {
			t := stack[len(stack) - 1]
			T := &cons[t]
			if T.dead {
				pop(&stack)
				continue
			}
			if T.c >= X.c {break}
			if !X.loop {
				X.o = T.o
				pop(&stack)
				append(&held, t)
			} else if T.loop {
				T.c = X.c
				pop(&stack)
				append(&held, t)
			} else {
				demote(cons[:], uses, &demoted, T.label)
				pop(&stack)
			}
		}
		if !X.loop {
			// X now holds what it was lifted over.
			append(&stack, x)
			#reverse for t in held {if !cons[t].dead {append(&stack, t)}}
		} else {
			// The extended loops hold X.
			#reverse for t in held {if !cons[t].dead {append(&stack, t)}}
			append(&stack, x)
		}
	}
	// A dispatch region starts at each demoted label; no construct may
	// span a start, so one that does is demoted too, until none does.
	starts := make([dynamic]int, context.temp_allocator)
	for {
		clear(&starts)
		append(&starts, 0)
		for it, i in items {
			if it.kind == .Bind && demoted[it.label] {append(&starts, i)}
		}
		changed := false
		for &c in cons {
			if c.dead {continue}
			// The first start after c.o.
			k, _ := slice.binary_search(starts[:], c.o + 1)
			for k < len(starts) && starts[k] <= c.o {k += 1}
			if k < len(starts) && starts[k] < c.c {
				demote(cons[:], uses, &demoted, c.label)
				changed = true
			}
		}
		if !changed {break}
	}
	n_regions := len(starts)
	region := proc(starts: []int, b: int) -> int {
		k, found := slice.binary_search(starts, b)
		assert(found, "native: wasm32 region")
		return k
	}

	// Emit.
	by_open(cons[:], order)
	body := &w.out
	lo := len(body)
	groups := 3
	for t, k in w.locals {groups += int(k == 0 || w.locals[k - 1] != t)}
	wa_uleb(body, u64(groups))
	append(body, 13 if a.ctx_only else 12, I32, 3, I64, 6, V128)
	for k := 0; k < len(w.locals); {
		n := 1
		for k + n < len(w.locals) && w.locals[k + n] == w.locals[k] {n += 1}
		wa_uleb(body, u64(n))
		append(body, w.locals[k])
		k += n
	}
	wa_const_init(w, body)
	wa_dest_init(w, body)
	mir_emit(w, body, MIRROR_ALL[:], false)
	if n_regions > 1 {
		append(body, OP_LOOP, VOID)
		for _ in 0 ..< n_regions {append(body, OP_BLOCK, VOID)}
		append(body, 0x20)
		wa_uleb(body, L_D)
		append(body, OP_BR_TABLE)
		wa_uleb(body, u64(n_regions))
		for k in 0 ..< n_regions {wa_uleb(body, u64(k))}
		wa_uleb(body, 0)
		append(body, OP_END) // region 0 starts
	}
	clear(&stack)
	next := 0 // in order
	k := 0 // the region
	ci := 0 // in w.calls
	for g in 0 ..= n_items {
		for len(stack) > 0 && cons[stack[len(stack) - 1]].c == g {
			append(body, OP_END)
			pop(&stack)
		}
		if k + 1 < n_regions && starts[k + 1] == g {
			assert(len(stack) == 0, "native: wasm32 construct across a region")
			append(body, OP_END)
			k += 1
		}
		for next < len(order) && cons[order[next]].o <= g {
			c := cons[order[next]]
			if !c.dead {
				assert(c.o == g, "native: wasm32 construct opened late")
				append(body, OP_LOOP if c.loop else OP_BLOCK, VOID)
				append(&stack, order[next])
			}
			next += 1
		}
		if g == n_items {break}
		it := items[g]
		switch it.kind {
		case .Code:
			at := len(body)
			append(body, ..a.code[it.lo:it.hi])
			for ci < len(w.calls) && w.calls[ci].at < it.hi {
				f := w.calls[ci]
				assert(f.at >= it.lo, "native: wasm32 call outside code")
				append(&w.fixes, Wasm_Fix{at + f.at - it.lo, f.label})
				ci += 1
			}
		case .Bind:
		case .Fields_Out, .Fields_In:
			wa_fields_emit(w, body, it.kind == .Fields_Out)
		case .Sync_Out, .Sync_In:
			mir_emit(w, body, w.syncs[it.lo:it.hi], it.kind == .Sync_Out)
		case .Br, .Br_If:
			if it.kind == .Br_If {append(body, ..a.code[it.lo:it.hi])}
			w.stats.branches += 1
			if demoted[it.label] {
				w.stats.via += 1
				r := region(starts[:], w.at_item[it.label])
				depth := len(stack) + n_regions - 1 - k
				if it.kind == .Br_If {
					append(body, OP_IF, VOID)
					depth += 1
				}
				append(body, 0x41)
				wa_sleb(body, i64(r))
				append(body, 0x21)
				wa_uleb(body, L_D)
				append(body, OP_BR)
				wa_uleb(body, u64(depth))
				if it.kind == .Br_If {append(body, OP_END)}
			} else {
				u := uses[it.label]
				target := u.block if g < u.bind else u.loop
				depth := -1
				#reverse for s, j in stack {
					if s == target {
						depth = len(stack) - 1 - j
						break
					}
				}
				assert(depth >= 0, "native: wasm32 branch out of its construct")
				append(body, OP_BR_IF if it.kind == .Br_If else OP_BR)
				wa_uleb(body, u64(depth))
			}
		}
	}
	assert(len(stack) == 0 && ci == len(w.calls), "native: wasm32 layout")
	if n_regions > 1 {append(body, OP_END)} // the dispatch loop
	append(body, OP_END)
	params := [2]u8{I32, I32}
	append(&w.bodies, Wasm_Body{lo, len(body), wa_type(a, params[:1 if a.ctx_only else 2], 0)})
	st := &w.stats
	fi := len(w.bodies) - 1
	st.bodies += 1
	if len(body) - lo > st.max_bytes {st.max_bytes, st.max_func = len(body) - lo, fi}
	if n_regions > st.max_arms {st.max_arms, st.arms_func = n_regions, fi}

	clear(&w.items)
	clear(&w.calls)
	clear(&w.at_item)
	clear(&w.locals)
	clear(&w.syncs)
	w.consts, w.dest_at = {}, {}
	w.mirror, w.mir = {}, {}
	clear(&a.code)
	w.mark = 0
	w.set_hi = -1
	w.open = false
}

// ---------------------------------------------------------------- module

@(private = "file")
wa_name :: proc(m: ^[dynamic]u8, s: string) {
	wa_uleb(m, u64(len(s)))
	append(m, s)
}

@(private = "file")
wa_section :: proc(m: ^[dynamic]u8, id: u8, body: []u8) {
	append(m, id)
	wa_uleb(m, u64(len(body)))
	append(m, ..body)
}

// a.code as the body of a routine of its own, of function type type, with n
// locals of value type local.
@(private = "file")
wasm_routine :: proc(a: ^Asm, n, local: u8, type: int) {
	w := &a.wa
	w.n_funcs += 1
	emit8(a, OP_END)
	lo := len(w.out)
	wa_uleb(&w.out, 1)
	append(&w.out, n, local)
	at := len(w.out)
	append(&w.out, ..a.code[:])
	for c in w.calls {append(&w.fixes, Wasm_Fix{at + c.at, c.label})}
	clear(&w.calls)
	append(&w.bodies, Wasm_Body{lo, len(w.out), type})
}

wasm_finish :: proc(a: ^Asm) -> []u8 {
	w := &a.wa
	if w.open {wasm_finalize(a)}
	n_gen := w.n_funcs
	slow_type := wa_type(a, {I32, I32}, I64)
	for s in a.slow {
		bind_at(a, s.at, w.n_funcs)
		w.n_funcs += 1
		clear(&a.code)
		w.set_hi = -1 // no fusion with the last routine's set
		wasm_emit_slow(a, s)
		lo := len(w.out)
		wa_uleb(&w.out, 3)
		append(&w.out, 3, I32, 2, I64, 1, V128)
		append(&w.out, ..a.code[:])
		append(&w.bodies, Wasm_Body{lo, len(w.out), slow_type})
	}
	if w.has_call {
		bind_at(a, w.call_at, w.n_funcs)
		w.n_funcs += 1
		clear(&a.code)
		w.set_hi = -1 // no fusion with the last routine's set
		wasm_emit_call(a, w.call)
		lo := len(w.out)
		wa_uleb(&w.out, 1)
		append(&w.out, 4, I32)
		append(&w.out, ..a.code[:])
		append(&w.bodies, Wasm_Body{lo, len(w.out), wa_type(a, {I32, I32, I32}, I32)})
	}
	if w.has_jump {
		bind_at(a, w.jump_at, w.n_funcs)
		w.n_funcs += 1
		clear(&a.code)
		w.set_hi = -1 // no fusion with the last routine's set
		wasm_emit_jump(a, w.jump)
		lo := len(w.out)
		wa_uleb(&w.out, 1)
		append(&w.out, 3, I32)
		append(&w.out, ..a.code[:])
		append(&w.bodies, Wasm_Body{lo, len(w.out), wa_type(a, {I32, I32}, 0)})
	}
	// The float routines (wasm_ps2.odin), of type (a, b: v128) -> v128, the
	// far one last, as the others call it.
	v2 := []u8{V128, V128}
	for op in Wasm_Math {
		if op not_in w.math_used {continue}
		bind_at(a, w.math[op], w.n_funcs)
		clear(&a.code)
		w.set_hi = -1 // no fusion with the last routine's set
		wa_emit_math(a, op)
		wasm_routine(a, 3, V128, wa_type(a, v2, V128))
	}
	if w.has_far {
		bind_at(a, w.far_at, w.n_funcs)
		clear(&a.code)
		w.set_hi = -1
		wa_emit_far(a)
		wasm_routine(a, 2, V128, wa_type(a, v2, V128))
	}
	// The EE FPU's (wasm_field.odin fpu_op), of type (a, b: i32) -> i32.
	for op in Wasm_Fpu {
		if op not_in w.fpu_used {continue}
		bind_at(a, w.fpu[op], w.n_funcs)
		clear(&a.code)
		w.set_hi = -1
		wa_emit_fpu(a, op)
		wasm_routine(a, 1, I64, wa_type(a, {I32, I32}, I32))
	}
	clear(&a.code)
	// Each call's 5-byte slot shrinks to its index's shortest uleb when the
	// code section is written: a body loses 5 - len per call it holds. The
	// fixes are in out's order, as the bodies are.
	idx := make([]u32, len(w.fixes), context.temp_allocator)
	shrink := make([]int, len(w.bodies), context.temp_allocator)
	{
		bi := 0
		for f, k in w.fixes {
			l := a.labels[f.label]
			if l < 0 {fmt.panicf("native: wasm32 call of unbound function label %d", f.label)}
			idx[k] = u32(l)
			for w.bodies[bi].hi <= f.at {bi += 1}
			assert(f.at >= w.bodies[bi].lo && f.at + 5 <= w.bodies[bi].hi, "native: wasm32 call outside its body")
			assert(k == 0 || w.fixes[k - 1].at + 5 <= f.at, "native: wasm32 calls out of order")
			shrink[bi] += 5 - wa_uleb_len(u64(l))
		}
	}

	m := make([dynamic]u8)
	append(&m, 0x00, 'a', 's', 'm', 0x01, 0x00, 0x00, 0x00)
	sec := make([dynamic]u8, context.temp_allocator)
	// Types.
	wa_uleb(&sec, u64(len(w.types)))
	for t in w.types {
		append(&sec, 0x60)
		wa_uleb(&sec, u64(t.n))
		t := t
		append(&sec, ..t.params[:t.n])
		if t.result != 0 {append(&sec, 1, t.result)} else {append(&sec, 0)}
	}
	wa_section(&m, 1, sec[:])
	// Imports: memory, table, the slots and base.
	clear(&sec)
	wa_uleb(&sec, u64(3 + len(a.imports)))
	wa_name(&sec, "env")
	wa_name(&sec, "memory")
	// Shared, minimum 0 pages, maximum 65536 (uleb 80 80 04).
	append(&sec, 0x02, 0x03, 0x00, 0x80, 0x80, 0x04)
	wa_name(&sec, "env")
	wa_name(&sec, "table")
	append(&sec, 0x01, 0x70, 0x00, 0x00)
	for _, k in a.imports {
		wa_name(&sec, "env")
		wa_name(&sec, fmt.tprintf("s%d", k))
		append(&sec, 0x03, I32, 0x00)
	}
	wa_name(&sec, "env")
	wa_name(&sec, "base")
	append(&sec, 0x03, I32, 0x00)
	wa_section(&m, 2, sec[:])
	// Functions.
	clear(&sec)
	wa_uleb(&sec, u64(len(w.bodies)))
	for b in w.bodies {wa_uleb(&sec, u64(b.type))}
	wa_section(&m, 3, sec[:])
	// Elements: the generated functions from base.
	clear(&sec)
	wa_uleb(&sec, 1)
	append(&sec, 0x00, 0x23)
	wa_uleb(&sec, u64(len(a.imports)))
	append(&sec, OP_END)
	wa_uleb(&sec, u64(n_gen))
	for k in 0 ..< n_gen {wa_uleb(&sec, u64(k))}
	wa_section(&m, 9, sec[:])
	// Code, straight into m: its size first, then the bodies, so the
	// largest section is copied once.
	size := wa_uleb_len(u64(len(w.bodies)))
	for b, i in w.bodies {
		n := b.hi - b.lo - shrink[i]
		size += wa_uleb_len(u64(n)) + n
	}
	reserve(&m, len(m) + 1 + wa_uleb_len(u64(size)) + size)
	append(&m, 10)
	wa_uleb(&m, u64(size))
	start := len(m)
	wa_uleb(&m, u64(len(w.bodies)))
	k := 0 // in w.fixes
	for b, i in w.bodies {
		wa_uleb(&m, u64(b.hi - b.lo - shrink[i]))
		at := b.lo
		for k < len(w.fixes) && w.fixes[k].at < b.hi {
			append(&m, ..w.out[at:w.fixes[k].at])
			wa_uleb(&m, u64(idx[k]))
			at = w.fixes[k].at + 5
			k += 1
		}
		append(&m, ..w.out[at:b.hi])
	}
	assert(k == len(w.fixes) && len(m) - start == size, "native: wasm32 code section size")
	return m[:]
}
