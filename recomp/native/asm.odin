// Native code for recompiled functions: a small register machine that the
// console backends target, encoded for x86-64 (System V and Windows) and
// arm64. One Asm holds a whole program's code plus its import table.
//
// Code is position independent. It reaches the runtime only through the
// import table, placed after the code: one 8-byte slot per name, which the
// loader fills with an address (a variable or an Odin procedure) or a value.
// Each function is an Odin `proc()`: it gets the context pointer in the
// first argument register, keeps it, and passes it as the last argument of
// every runtime procedure it calls (the Odin calling convention).
//
// Up to CACHE_MAX state fields (Asm.cached) live in host registers for the
// whole of a function: the state_* operations on one use its register. A
// function reads them in at its start and writes them back at its end and
// around every call, since a called procedure may read or change the state
// and may change the registers. On wasm32 one 64-bit field (Asm.cached64)
// is also kept, in an i64 local, the same way.
package native

import "core:fmt"
import "core:strconv"
import "core:strings"
import "ps:core/isa"

Arch :: enum u32 {
	X64_SysV = 1,
	X64_Win  = 2,
	Arm64    = 3,
	Wasm32   = 4, // a WebAssembly module, wasm.odin
}

parse_arch :: proc(s: string) -> (Arch, bool) {
	switch s {
	case "x64_sysv":
		return .X64_SysV, true
	case "x64_win":
		return .X64_Win, true
	case "arm64":
		return .Arm64, true
	case "wasm32":
		return .Wasm32, true
	}
	return {}, false
}

// The arch named s, or false after a message naming who asked.
arch_of :: proc(who, s: string) -> (Arch, bool) {
	a, ok := parse_arch(s)
	if !ok {
		fmt.eprintfln("%s: no native backend for arch %s; give x64_sysv, x64_win, arm64 or wasm32", who, s)
	}
	return a, ok
}

// Virtual registers, 32-bit. A, B and C are scratch: a call loses them.
// T and LD keep their values across calls.
Reg :: enum u8 {
	A,
	B,
	C,
	T,
	LD,
}

// 32-bit comparisons; the U ones are unsigned.
Cond :: enum u8 {
	Eq,
	Ne,
	Lt,
	Ge,
	Le,
	Gt,
	Ltu,
	Geu,
}

Alu :: enum u8 {
	Add,
	Sub,
	And,
	Or,
	Xor,
	Shl,
	Shr,
	Sar,
}

// How mac64 takes its product into the sum.
Mac :: enum u8 {
	Set, // starts it
	Add,
	Sub,
}

// 128-bit registers for vector operations on 16-byte state fields; a call
// does not keep them.
Vreg :: enum u8 {
	V0,
	V1,
	V2,
	V3,
	V4,
}

// Lane-wise operations: dst = dst op src.
Vop :: enum u8 {
	Or,
	Add16,
	Sub32,
	Max16, // signed
	Min16, // signed
	Gt16, // signed: all ones in each lane where dst > src
	Nor, // uses V2 on x64
	Zip_Lo8, // bytes 0-7 of dst and src interleaved, dst's first
	Zip_Hi8, // bytes 8-15 likewise
	Zip_Lo64, // doubleword 0 of dst, then of src
	Zip_Hi64, // doubleword 1 of dst, then of src
	Zip_Lo16, // halfwords 0-3 of dst and src interleaved, dst's first
	Even8, // the even bytes of dst, then of src; uses V2
	Even16, // the even halfwords of dst, then of src; loses src
	And,
	Andn, // src and not dst
	Eq32, // all ones in each 32-bit lane where dst == src
	Fadd, // f32 lanes, rounded to nearest
	Fsub,
	Fmul,
	Fdiv,
	Itof, // dst = the i32 lanes of src as f32, rounded to nearest
	// dst = the f32 lanes of src truncated to i32. Out of range or NaN: x64
	// gives 0x80000000, arm64 the nearest i32 and 0 for NaN.
	Ftoi,
	Gt32, // signed: all ones in each 32-bit lane where dst > src
	Xor,
	Sub8,
	Zip_Lo32, // words 0-1 of dst and src interleaved, dst's first
	Zip_Hi32, // words 2-3 likewise
	// dst = halfword 0 of src in halfwords 0-3, halfword 4 in halfwords 4-7
	Dup16,
	Adds16, // signed, saturating
	Addu8, // unsigned, saturating
	Add32,
	Addu32, // unsigned, saturating; uses V2 and V3 on x64
	// dword k = the signed products of halfwords 2k and 2k + 1 added,
	// wrapping; uses V2 and V3 on arm64
	Madd16,
	Sub16,
	Add8,
	Eq16, // all ones in each 16-bit lane where dst == src
	Zip_Hi16, // halfwords 4-7 likewise
	Adds8, // signed, saturating
	Subs8, // signed, saturating
	Subs16, // signed, saturating
	Addu16, // unsigned, saturating
	Subu8, // unsigned, saturating
	Subu16, // unsigned, saturating
	Subu32, // unsigned, saturating; uses V2 and V3 on x64
	Adds32, // signed, saturating; uses V2 and V3 and loses src on x64
	Subs32, // signed, saturating; uses V2 and V3 and loses src on x64
	Gt8, // signed: all ones in each byte where dst > src
	Eq8, // all ones in each byte where dst == src
	Max32, // signed; uses V2 on x64
	Min32, // signed; uses V2 on x64
	Abs16, // dst = the halfwords of src, absolute and saturating; dst is not src
	Abs32, // dst = the words of src, absolute and saturating; uses V2 on x64
	Even32, // words 0 and 2 of dst, then of src
	// signed, for dst lanes in 0 ..= 0x7fffffff and src lanes that are not
	// NaN as f32: x64's minps then orders the words as smin does, and a NaN
	// dst lane gives src's
	Min32p,
	// dst = the f32 lanes 0-1 (Widen_Lo) or 2-3 (Widen_Hi) of src as two
	// f64 lanes, exact
	Widen_Lo,
	Widen_Hi,
	// dst = f32 lanes of dst's two f64 lanes, then src's, rounded to
	// nearest; dst is not src, and src is lost on x64
	Narrow,
	Fmul64, // f64 lanes, rounded to nearest
	Lt64f, // all ones in each 64-bit lane where dst < src as f64
	// the bits of And, Or and Xor; x64 takes the float forms (andps, orps,
	// xorps), a byte shorter, for a value an f32 op made or takes
	Andf,
	Orf,
	Xorf,
}

Label :: distinct i32

@(private)
Fixup :: struct {
	at:     int, // where the field is
	target: int, // label or import index
	kind:   Fixup_Kind,
}

// Code at or past `at` (an offset before x64_relax) moved back `delta`
// bytes in all; Asm.moves is in order of at.
@(private)
Move :: struct {
	at, delta: int,
}

// Where an offset taken while emitting is in finish's code: x64_relax
// moved the code after it back.
code_offset :: proc(a: ^Asm, off: int) -> int {
	lo, hi := 0, len(a.moves)
	for lo < hi {
		mid := (lo + hi) / 2
		if a.moves[mid].at <= off {lo = mid + 1} else {hi = mid}
	}
	return off if lo == 0 else off - a.moves[lo - 1].delta
}

@(private)
Fixup_Kind :: enum u8 {
	Rel32, // x86-64: 32-bit displacement from the end of the field
	X64_Jmp, // x86-64: a jmp rel32's field (e9), Rel32 unless x64_relax shortens it
	X64_Jcc, // x86-64: a jcc rel32's field (0f 8x), likewise
	Rel8, // x86-64: 8-bit displacement from the end of the field (x64_relax)
	A64_B26, // arm64 b/bl
	A64_B19, // arm64 b.cond/cbz
	A64_Adrp, // arm64 adrp + ldr pair at `at`
}

Asm :: struct {
	arch:      Arch,
	// wasm32: the fields the functions begun from here keep in locals
	// (mirror_begin), and whether they call one routine for each PS2 float
	// op rather than hold it inline (wasm_ps2.odin).
	mirror:      Mirror,
	shared_math: bool,
	fields:      [FIELDS_MAX]Wasm_Field, // field_locals', of the functions begun from here
	n_fields:    int,
	// x86-64: the vector ISA its code may use (core/isa host), in the
	// blob header; None on the other archs. Every op has an SSE2 form.
	isa:       isa.Isa,
	code:      [dynamic]u8,
	labels:    [dynamic]int, // code offset, -1 while unbound
	jumps:     [dynamic]Fixup, // to labels
	imp_refs:  [dynamic]Fixup, // to import slots
	imports:   [dynamic]string,
	imp_index: map[string]int,
	epilogue:  Label, // of the function being emitted
	leave:     Label, // its epilogue past the write-back of the cached fields
	ram:       Ram,
	cold:      [dynamic]Cold, // of the function being emitted
	// x86-64 SysV, Linux (core.FASTMEM's host): a load in RAM's fast path
	// tests no address; a non-RAM one faults (core/fastmem.odin), and
	// faults lists each such load for the blob's fault table.
	fastmem:   bool,
	faults:    [dynamic]Fault_Site,
	slow:      [dynamic]Slow,
	shared:    [dynamic]Shared, // x86-64 SysV: call_shared's routines
	routines:  int, // where finish starts the slow routines, before x64_relax
	// x86-64: the entries into the shared routines that pass a charge
	// (Slow_Entry), one per routine and charge, and their labels by the
	// routine's index in slow and the charge.
	slow_entry: [dynamic]Slow_Entry,
	entry_index: map[[3]u32]Label,
	slow_pop:  bool, // x86-64: the routine being emitted has a charge on the stack
	cached:    []u32, // state field offsets, at most CACHE_MAX
	// x86-64 SysV (wide, the EE's): each cached field is a 64-bit one with
	// its low word at the offset, held whole in its register, and the
	// fields are per function (set_cached, into set_buf). A function's set
	// of them is sets[set_cur] (0: none). cache_sync moves them in place; a
	// shared slow routine finds the set its entry pushed (Slow_Entry) in the
	// stub arrays at set_store and set_load, one stub per 32 bytes.
	wide:      bool,
	set_buf:   [CACHE_MAX]u32,
	sets:      [dynamic]Cache_Set,
	set_index: map[[CACHE_MAX + 2]u32]int,
	set_cur:   int,
	set_store: Label,
	set_load:  Label,
	slow_set:  bool, // x86-64: the routine being emitted has an entry with a set
	cached64:  u32, // wasm32: a 64-bit state field's offset, NO_CACHE64 none
	state:     string, // import: the state of the function being emitted
	// import: one whose address the function being emitted keeps in a
	// host register, x86-64's RAM register, for vec_load, vec_store,
	// imp_load, imp_store and vec_ldst_at through it. Set only around a
	// function that makes no RAM access, whose slot nothing changes while
	// it runs.
	pin:       string,
	// arm64: with pin, a second import held so (pin_second), for the same
	// accesses.
	pin2:      string,
	// arm64: which fields of pin its last stores left in registers
	// (arm64_vu.odin). Nothing past a label or a call.
	vf:        Vf_Cache,
	cold_arg:  u32, // the arg of the out_of_line body being emitted
	// x86-64: the register holds pin's address plus pin_bias, from the
	// slot pin_slot, "<pin>+<bias>" (state_bias's form), which puts more
	// of the import's fields in a disp8's reach. 0 and "": none. Set with
	// pin by pin_import; RAM's register never has a bias.
	pin_slot:  string,
	pin_bias:  u32,
	// A guest access's runtime call runs with the 64-bit state field at
	// charge_at raised by charge, undone after it (access_call): the
	// cycles of the instructions since the counter was last charged, the
	// access's own included, which the caller sets before each access.
	// The fast path in place does not touch the counter. 0: none.
	charge:    u32,
	charge_at: u32,
	// The runtime procedures call may name, with their signatures: wasm32
	// declares each call's type from them (x64 and arm64 do not read them).
	sigs:      []Sig,
	sig_index: map[string]int,
	// wasm32: a generated function has type (ctx: i32) -> (), an Odin
	// proc(), and takes no entry pc (entry_pc is then unavailable).
	ctx_only:  bool,
	// x86-64 and arm64 (FPCR, a64_fpcr): the function being emitted runs its
	// float code with MXCSR at MXCSR_RZ (func_begin's round_zero): set at each entry, MXCSR_RN put
	// back at each exit, around each call out of the function, and inside
	// each near region (near_begin).
	round_zero: bool,
	// x86-64: labels of the MXCSR_RN and MXCSR_RZ words finish puts after
	// the code, which x64_mxcsr loads MXCSR from (has_mxcsr: made).
	mxcsr:      [2]Label,
	has_mxcsr:  bool,
	// x86-64 SysV: the state fields at these offsets (kregs of them), which
	// nothing stores while the function runs, held in vector registers no
	// Vreg names (func_begin's consts): loaded at each entry and after each
	// call, and a vec_load of one is a register copy. arm64: a round_zero
	// function's A64_VU_CONSTS.
	kreg:       [8]u32,
	kregs:      int,
	// arm64: imports whose addresses are in x14 and x15 for the code of one VU
	// macro op (a64_lend).
	lent:       [2]string,
	near:       int, // the near regions open
	// x86-64: 1 + the import whose address rdx holds, 0 when none is known.
	// An import access through rdx loads its slot only when dx names
	// another import. Whatever else writes rdx sets 0: a call, mul_wide,
	// mac64, mac64_wrap, div_wide, store_index, merge_at and store_at. So
	// do bind, as a jump can reach a label with another rdx, and the start
	// of each function, entry and slow routine (align_code).
	dx:         int,
	// x86-64: rbx holds the address of state import bias_state plus bias,
	// which puts more of its hot fields in a disp8's reach (state_bias);
	// the prologue loads it from import bias_slot, whose name the loader
	// reads as the state's address plus the bias. rbx_bias is the bias of
	// the function being emitted: 0 for any other state.
	bias_state: string,
	bias_slot:  string,
	bias:       u32,
	rbx_bias:   u32,
	// x86-64 SysV: functions of state import near_state ("": none) have a
	// near entry (func_near), which call_func and tail_func reach with the
	// prologue's invariant part already done: rbx, r12, r15 and rbp as the
	// trampoline (tramp) set them, which a host entry calls. near_fn: the
	// function being emitted is one; near_at: its near entry.
	near_state: string,
	tramp:      Label,
	has_tramp:  bool,
	near_fn:    bool,
	near_at:    int,
	// x86-64: where align_code's padding starts, in order; and after
	// finish, how its jump shortening moved the code (code_offset).
	aligns:     [dynamic]int,
	moves:      [dynamic]Move,
	// x86-64: the vector mode of the code being emitted, which a batch of
	// recomp/vu's loops sets (Wide_Mode); wide_fail, set by an op with no
	// form in it, drops the batch, which its emitter cuts off the code.
	wm:        Wide_Mode,
	wide_fail: bool,
	wa:        Wasm, // wasm32 only
}

// x86-64 (AVX2): how vector code is encoded in a batch, two iterations of
// a loop run as one (recomp/vu). vex: VEX encodings, 128-bit but for ymm,
// where each 128-bit half of a register is one iteration's vector (lane).
// remap bit n: the pinned import's field at 16 n is a batch's copy, both
// lanes', at wide + 32 n from that import; outside ymm an access of one
// takes lane's half. An op with no form sets Asm.wide_fail, as does a
// store to the pinned import below wide, which a batch makes only after
// its checks pass.
Wide_Mode :: struct {
	vex:   bool,
	ymm:   bool,
	lane:  i8, // -1 none
	remap: u64,
	wide:  u32,
}

// x86-64: functions of a state import address it through rbx = its
// address plus a bias (Asm.bias). slot names both, "<import>+<bias>" with
// the bias in decimal, as the loader reads it (core.native_load); a
// constant, it outlives the Asm.
state_bias :: proc(a: ^Asm, slot: string) {
	i := strings.last_index_byte(slot, '+')
	assert(i > 0, "native: state bias slot")
	bias, ok := strconv.parse_uint(slot[i + 1:], 10)
	assert(ok && bias > 0 && bias < 0x8000_0000, "native: state bias")
	a.bias_state = slot[:i]
	a.bias_slot = slot
	a.bias = u32(bias)
}

// Asm.pin from slot: an import's name, "" for none, or on x86-64
// "<import>+<bias>" with the bias in decimal, as state_bias reads it; the
// other hosts pin the import as is. A constant, it outlives the Asm.
pin_import :: proc(a: ^Asm, slot: string) {
	a.pin, a.pin_slot, a.pin_bias = slot, "", 0
	a.pin2, a.vf = "", {}
	i := strings.last_index_byte(slot, '+')
	if i < 0 {return}
	a.pin = slot[:i]
	if a.arch != .X64_SysV && a.arch != .X64_Win {return}
	bias, ok := strconv.parse_uint(slot[i + 1:], 10)
	assert(i > 0 && ok && bias > 0 && bias < 0x8000_0000, "native: pin bias")
	a.pin_slot, a.pin_bias = slot, u32(bias)
}

// Asm.pin2, after pin_import: nothing off arm64.
pin_second :: proc(a: ^Asm, name: string) {
	assert(a.pin != "", "native: a second pin alone")
	if a.arch == .Arm64 {a.pin2 = name}
}

// The import slot the x86-64 prologue loads rbx from for a function of
// state, with the function's bias set.
@(private = "file")
x64_state_slot :: proc(a: ^Asm, state: string) -> int {
	if a.bias != 0 && state == a.bias_state {
		a.rbx_bias = a.bias
		return imp(a, a.bias_slot)
	}
	a.rbx_bias = 0
	return imp(a, state)
}

// MXCSR as the host runs: round to nearest, every exception masked.
MXCSR_RN :: 0x1f80
// MXCSR in a round_zero function: round toward zero, with denormal results
// flushed to zero (FTZ) and denormal sources read as a zero of their sign
// (DAZ, bit 6): recomp/vu's clamp leaves its denormal lanes to minps, which
// then gives them as that zero. ACC, which MADD adds as it is, is never
// denormal: every writer of it clamps (ps2/vu put_acc, recomp/vu's results).
MXCSR_RZ :: MXCSR_RN | 0x6000 | 0x8000 | 0x40

// A runtime procedure's signature: n 32-bit arguments then the context, and
// a 32-bit result or none.
Sig :: struct {
	name:   string,
	args:   u8,
	result: bool,
}

// The out-of-line end of a load that left RAM's fast path at far: a host
// call of the shared routine slow, then back to done. func_end
// places these after the epilogue so the fast path falls through.
@(private)
Cold :: struct {
	far, done, slow: Label,
	body:            proc(a: ^Asm), // set: emitted at far instead of a call of slow
	wm:              Wide_Mode, // the branch's, a body's too
	arg:             u32, // Asm.cold_arg for body
	vf:              Vf_Cache, // the branch's, which done has again
	calls:           bool, // body calls out, so vf is loaded again after it
}

// A fastmem load (Asm.fastmem): its instruction at code offset site, as
// emitted, the end of its sequence at done, and slow, the routine the
// checked form's cold path calls; a fault at site calls slow and goes on
// at done, as that cold path does.
@(private)
Fault_Site :: struct {
	site, done: int,
	slow:       Label,
}

// x86-64 SysV: a routine call_shared emits once per Asm for every call
// of body under the same entry state, which finish places after the slow
// routines. Every one keeps the state rbx points into and its bias (state,
// bias): finish emits it after the last function, whose state may not be
// the site's: a body reads an import's field through rbx only where that
// import is the state (an EE function's VU0 macro op reads vu.k through
// rdx, and its routine read it through rbx without the site's state).
// Every one keeps the site's kregs too (kregs, kreg): the call leaves them
// in their registers, so a body reads a constant from one; a host one
// reloads them after its host call. Only a host-calling one (host) keeps
// the MXCSR swap its host call makes (swap).
@(private)
Shared :: struct {
	body:  proc(a: ^Asm, done: Label),
	host:  bool,
	swap:  bool,
	state: string,
	bias:  u32,
	kregs: int,
	kreg:  [8]u32,
	at:    Label,
}

// A shared routine that does a load (signed: sign-extended) or store of
// width w off RAM's fast path: in the RAM mirror or window in place, else
// by calling import slow with A, and B for a narrow store; finish places
// them after the last function. A store one does the whole store, fast
// path too. A B64 or B128 one is for guest register n, the state field at
// off (zero: a store of 0), and calls slow with A and n. An unal one does
// the whole unaligned access, fast path too.
@(private)
Slow :: struct {
	at:     Label,
	slow:   string,
	store:  bool,
	w:      Width,
	signed: bool,
	wide:   bool, // a load on a wide Asm: all 64 bits of A, extended as signed says
	off:    u32,
	n:      u32,
	zero:   bool,
	base:   string, // import: the address off counts from, else the state
	unal:   Unal,
	state:  string, // wasm32: the state import its B64 and B128 fields are in
	charge: u32, // Asm.charge at the access, for the runtime call
	bias:   u32, // x86-64: Asm.rbx_bias of the functions that call it
	dst:    int, // x86-64 wide load (load_field): 1 + the cached field whose register takes the value; 0: A
}

// x86-64: a call into the shared routine slow[body] that passes charge. One
// with a charge pushes it and jumps into the routine, which reads it on the
// stack around its runtime call and pops it on return; the fast path in
// place does not touch the counter. A routine no charged entry reaches
// keeps no stack slot, and its entries are the routine itself.
@(private)
Slow_Entry :: struct {
	body:   int,
	charge: u32,
	set:    int, // Asm.set_cur of the functions that call it: pushed above the charge's bits
	at:     Label,
}

// The charge's bits in what a Slow_Entry pushes; the set is above them.
@(private)
SET_SHIFT :: 17

// The most sets (Asm.sets, set 0 among them) a Slow_Entry's push can name:
// a function begun past them caches nothing (cache_set).
SETS_MAX :: 1 << (31 - SET_SHIFT)

// x86-64 SysV wide: a function's cached 64-bit fields (Asm.sets), the n
// first offs, as the functions of rbx bias bias name them, and its store
// and load stubs (x64_cache_stubs) for call_cold.
@(private)
Cache_Set :: struct {
	offs:            [CACHE_MAX]u32,
	n:               int,
	bias:            u32,
	store_at, load_at: Label,
}

// Guest RAM that load and store reach in place, without calling the bus
// procedure, when an access is plain RAM. With no base every access calls.
Ram :: struct {
	base:       string, // import: the address of the RAM bytes
	outside:    u32, // an address is RAM when none of these bits is set
	size:       u32, // a power of two: the RAM offset is address & (size - 1)
	pages:      string, // import: one byte per page; a store into a page whose byte is set calls
	page_shift: u32,
	guards:     []Guard, // a store calls while any is set
	// Off the fast path, before calling: an address with address &
	// mirror_mask == mirror_bits is RAM too, at address & (size - 1) (mask
	// 0: no mirror), and one whose access lies whole in [window_at,
	// window_at + window_size) once masked with window_mask (0: unmasked)
	// is the byte that far into the memory at import window ("": none).
	mirror_mask: u32,
	mirror_bits: u32,
	window:      string,
	window_mask: u32,
	window_at:   u32,
	window_size: u32,
}

// Import `addr` is the address of a byte, set when byte & mask is not zero.
Guard :: struct {
	addr: string,
	mask: u8,
}

// B64 and B128 are only for load_state and store_state.
Width :: enum u8 {
	B8,
	B16,
	B32,
	B64,
	B128,
}

// The unaligned accesses of unaligned, as mem.LWL and the rest do them.
Unal :: enum u8 {
	None,
	LWL,
	LWR,
	LDL,
	LDR,
	SWL,
	SWR,
	SDL,
	SDR,
}

// How unaligned access op merges: over a doubleword (wide) or a word, the
// source (the memory for a load, the register for a store) shifted left or
// right by the shift count into the other, under a mask of ones shifted the
// same way. The count is 8 times the address's low bits, or with from_top
// 56 (24 for a word) less that.
@(private)
unal_shape :: proc(op: Unal) -> (wide, left, from_top, store: bool) {
	assert(op != .None, "native: unaligned op")
	wide = op == .LDL || op == .LDR || op == .SDL || op == .SDR
	from_top = op == .LWL || op == .LDL || op == .SWL || op == .SDL
	store = op >= .SWL
	return wide, from_top != store, from_top, store
}

CACHE_MAX :: 4

// cached64 is kept on wasm32 only (it has a local for it; the hosts have
// no register to spare), so the other archs' code does not depend on it.
// None is NO_CACHE64, not 0: the field may lead the state (the EE's cycles).
make_asm :: proc(arch: Arch, ram := Ram{}, cached: []u32 = nil, cached64: u32 = NO_CACHE64) -> Asm {
	assert(len(cached) <= CACHE_MAX, "native: too many cached fields")
	x64 := arch == .X64_SysV || arch == .X64_Win
	return {arch = arch, isa = isa.host() if x64 else .None, ram = ram, cached = cached, cached64 = cached64 if arch == .Wasm32 else NO_CACHE64}
}

NO_CACHE64 :: max(u32)

// Whether the 32-bit field at off is a half of the cached 64-bit one.
@(private)
in_cached64 :: proc(a: ^Asm, off: u32) -> bool {
	return a.cached64 != NO_CACHE64 && (off == a.cached64 || off == a.cached64 + 4)
}

// Index of the cached field at state offset off, or -1: on a wide Asm, of
// the 64-bit one off is the low (or, high, the high) word of.
@(private)
cache_find :: proc(a: ^Asm, off: u32) -> (k: int, high: bool) {
	for c, i in a.cached {
		if c == off {return i, false}
		if a.wide && c + 4 == off {return i, true}
	}
	return -1, false
}

@(private)
cache_index :: proc(a: ^Asm, off: u32) -> int {
	k, _ := cache_find(a, off)
	return k
}

// x86-64 SysV wide (Asm.wide): the 64-bit state fields at offs (at most
// CACHE_MAX, each a multiple of 8, sorted) are the cached ones of the
// functions begun from here until the next call; nil: none. A function's
// slow routines are emitted at finish, so the last function's call is nil.
set_cached :: proc(a: ^Asm, offs: []u32) {
	assert(a.wide && len(offs) <= CACHE_MAX, "native: set_cached")
	for off, k in offs {
		assert(off % 8 == 0 && (k == 0 || offs[k - 1] < off), "native: cached field offsets")
	}
	n := copy(a.set_buf[:], offs)
	a.cached = a.set_buf[:n] if n > 0 else nil
	a.set_cur = 0
}

// The index in Asm.sets of the cached fields with the rbx bias, added on
// first use: set 0 is none, so a slow routine's entries pass 0 for none.
@(private = "file")
cache_set :: proc(a: ^Asm) -> int {
	if len(a.cached) == 0 {return 0}
	if len(a.sets) == 0 {
		a.set_store, a.set_load = new_label(a), new_label(a)
		append(&a.sets, Cache_Set{})
	}
	s := Cache_Set{n = len(a.cached), bias = a.rbx_bias}
	copy(s.offs[:], a.cached)
	key: [CACHE_MAX + 2]u32
	copy(key[:], s.offs[:])
	key[CACHE_MAX], key[CACHE_MAX + 1] = u32(s.n), s.bias
	if k, ok := a.set_index[key]; ok {return k}
	if len(a.sets) >= SETS_MAX {
		// A slow entry's push has no bits for another set: this function
		// caches nothing, as one with no field worth a register.
		a.cached = nil
		return 0
	}
	s.store_at, s.load_at = new_label(a), new_label(a)
	append(&a.sets, s)
	k := len(a.sets) - 1
	a.set_index[key] = k
	return k
}

// Wide: the cached fields overlapping the size bytes at state offset off go
// to the state (store), for an access of those bytes in place, or come
// back from it, after one that wrote them.
@(private = "file")
cache_spill :: proc(a: ^Asm, off, size: u32, store: bool) {
	if !a.wide {return}
	for c, k in a.cached {
		if c + 8 > off && c < off + size {x64_cache_sync64(a, k, c, store)}
	}
}

// Write every cached field back to the state, or read them all in.
@(private)
cache_sync :: proc(a: ^Asm, store: bool) {
	if a.wide {
		if len(a.cached) > 0 {x64_wide_sync(a, store)}
		return
	}
	for off, k in a.cached {
		switch a.arch {
		case .X64_SysV, .X64_Win:
			x64_cache_sync(a, k, off, store)
		case .Arm64:
			a64_cache_sync(a, k, off, store)
		case .Wasm32:
			wasm_cache_sync(a, k, off, store)
		}
	}
	if a.cached64 != NO_CACHE64 {wasm_cache64_sync(a, store)}
	if a.arch == .Wasm32 {wa_fields_sync(a, store)}
}

// Index of an import slot, added on first use.
imp :: proc(a: ^Asm, name: string) -> int {
	if k, ok := a.imp_index[name]; ok {
		return k
	}
	k := len(a.imports)
	append(&a.imports, name)
	a.imp_index[name] = k
	return k
}

new_label :: proc(a: ^Asm) -> Label {
	append(&a.labels, -1)
	return Label(len(a.labels) - 1)
}

bind :: proc(a: ^Asm, l: Label) {
	assert(a.labels[l] == -1, "native: label bound twice")
	a.dx = 0
	if a.arch == .Wasm32 {
		wasm_bind(a, l)
		return
	}
	a.labels[l] = len(a.code)
	a.vf = {}
}

// bind, of a label every branch to which leaves what the registers hold of
// the pinned import (Asm.vf) as it is here: out_of_line's done, or a jump
// over code that stores no 16-byte field and calls nothing.
bind_keep :: proc(a: ^Asm, l: Label) {
	vf := a.vf
	bind(a, l)
	a.vf = vf
}

@(private)
emit8 :: proc(a: ^Asm, b: ..u8) {
	append(&a.code, ..b)
}

@(private)
emit32 :: proc(a: ^Asm, v: u32) {
	append(&a.code, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

@(private)
put32 :: proc(a: ^Asm, at: int, v: u32) {
	a.code[at] = u8(v)
	a.code[at + 1] = u8(v >> 8)
	a.code[at + 2] = u8(v >> 16)
	a.code[at + 3] = u8(v >> 24)
}

@(private)
get32 :: proc(a: ^Asm, at: int) -> u32 {
	return u32(a.code[at]) | u32(a.code[at + 1]) << 8 | u32(a.code[at + 2]) << 16 | u32(a.code[at + 3]) << 24
}

// ---------------------------------------------------------------- operations

// Start a function; returns its code offset. `state` names the import
// holding the address of the guest register file, kept in a fixed host
// register for the state_* operations. A vec_load or vec_store through
// import state uses that register too, rather than reading the slot.
// With round_zero (not wasm32), the function's float code runs with MXCSR
// at MXCSR_RZ, arm64's FPCR as a64_fpcr's, but for its near regions and its
// calls out (Asm.round_zero).
//
// consts: at most four state fields (offsets, each a multiple of 16) the
// function reads often and nothing stores while it runs. x86-64 SysV holds
// them in registers (Asm.kreg); Win64's spare vector registers are
// callee-saved, and wasm32 has no spare, so there they are plain fields. On
// arm64 a round_zero function gives the A64_VU_CONSTS that arm64_vu.odin
// names, and any other's are plain fields.
func_begin :: proc(a: ^Asm, state: string, round_zero := false, consts: []u32 = nil) -> int {
	assert(!round_zero || a.arch != .Wasm32, "native: round_zero on wasm32")
	assert(len(consts) <= 4 || a.arch == .Arm64 && round_zero, "native: too many consts")
	if a.arch == .Wasm32 {return wasm_func_begin(a, state)}
	a.round_zero = round_zero
	a.kregs = 0
	assert(a.arch != .Arm64 || !round_zero || len(consts) == A64_VU_CONSTS, "native: arm64's constants")
	if a.arch == .X64_SysV || a.arch == .Arm64 && round_zero {
		for off, n in consts {
			assert(off % 16 == 0, "native: const offset")
			a.kreg[n] = off
		}
		a.kregs = len(consts)
	}
	// A near function's entries leave rbx, r12, r15 and rbp to the
	// trampoline, which holds them for every function of near_state: one
	// with MXCSR, kreg or pin set at its entry could not share it.
	a.near_fn = a.near_state != "" && state == a.near_state
	if a.near_fn {
		assert(a.arch == .X64_SysV, "native: a near entry off x86-64 SysV")
		assert(!round_zero && a.kregs == 0 && a.pin == "" && a.ram.base != "", "native: a near function with per-function entry state")
		if !a.has_tramp {
			align_code(a)
			a.tramp = new_label(a)
			a.has_tramp = true
			bind(a, a.tramp)
			x64_tramp(a, x64_state_slot(a, state))
		}
	}
	align_code(a)
	at := len(a.code)
	a.near_at = at
	a.epilogue = new_label(a)
	a.leave = new_label(a)
	a.state = state
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_state := x64_state_slot(a, state)
		if a.wide {a.set_cur = cache_set(a)}
		if a.near_fn {
			a.near_at = x64_near_entry(a)
		} else {
			x64_prologue(a, x64_state)
		}
	case .Arm64:
		a64_prologue(a, imp(a, state))
	case .Wasm32:
		panic("native: wasm32")
	}
	cache_sync(a, false)
	return at
}

// dst = the guest pc the function was entered at (wasm32 only, where one
// function has every entry of a guest function: its pc parameter).
entry_pc :: proc(a: ^Asm, dst: Reg) {
	assert(a.arch == .Wasm32, "native: entry_pc off wasm32")
	wasm_entry_pc(a, dst)
}

// The entry of the function func_begin last started that call_func and
// tail_func take: its near entry (Asm.near_state), else func_begin's
// result. Host callers take func_begin's result, never this.
func_near :: proc(a: ^Asm) -> int {
	return a.near_at
}

// Bind l to off, a func_near result, for call_func.
bind_at :: proc(a: ^Asm, l: Label, off: int) {
	assert(a.labels[l] == -1, "native: label bound twice")
	a.labels[l] = off
}

// Another entry into the function being emitted, which shares its
// epilogue: its body jumps into the function's code. Returns its offset.
func_entry :: proc(a: ^Asm, state: string) -> int {
	assert(state == a.state, "native: an entry with another state")
	assert(a.arch != .Wasm32, "native: a second entry on wasm32")
	align_code(a)
	at := len(a.code)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_state := x64_state_slot(a, state)
		// By the state, as func_begin chose, not by Asm.near_fn: interior
		// entries come after func_end, and each jumps into a near body,
		// whose near exits need the near entry's frame.
		if a.near_state != "" && state == a.near_state {
			x64_near_entry(a)
		} else {
			x64_prologue(a, x64_state)
		}
	case .Arm64:
		a64_prologue(a, imp(a, state))
	case .Wasm32:
		panic("native: wasm32")
	}
	cache_sync(a, false)
	return at
}

// Functions and slow routines start 16-byte aligned (arm64 needs 4). Each
// is an entry, which no import address in rdx reaches (Asm.dx).
@(private = "file")
align_code :: proc(a: ^Asm) {
	a.dx = 0
	if a.arch == .X64_SysV || a.arch == .X64_Win {append(&a.aligns, len(a.code))}
	for len(a.code) % 16 != 0 {
		if a.arch == .Arm64 {
			emit32(a, 0xd503201f) // nop
		} else {
			emit8(a, 0xcc)
		}
	}
}

// The end of the function: its epilogue. With left (not wasm32), the path
// a call_leave takes out of the function calls import left first, with no
// argument, in a second copy of the epilogue after the first: the return
// that is no leave runs none of it.
func_end :: proc(a: ^Asm, left := "") {
	if a.arch == .Wasm32 {
		wasm_func_end(a)
		return
	}
	bind(a, a.epilogue)
	cache_sync(a, true)
	if left == "" {bind(a, a.leave)}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_epilogue(a)
	case .Arm64:
		a64_epilogue(a)
	case .Wasm32:
		panic("native: wasm32")
	}
	if left != "" {
		bind(a, a.leave)
		switch a.arch {
		case .X64_SysV, .X64_Win:
			// MXCSR_RN once, for the call and the exit both
			if a.round_zero {x64_mxcsr(a, MXCSR_RN)}
			a.near += 1
			x64_call(a, imp(a, left), nil)
			x64_epilogue(a)
			a.near -= 1
		case .Arm64:
			a64_call(a, imp(a, left), nil)
			a64_epilogue(a)
		case .Wasm32:
			panic("native: wasm32")
		}
	}
	for c in a.cold {
		bind(a, c.far)
		if c.body != nil {
			a.wm, a.cold_arg = c.wm, c.arg
			c.body(a)
			a64_vf_reload(a, c.vf if c.calls else {})
			a.wm, a.vf = {}, {}
			jmp(a, c.done)
			continue
		}
		switch a.arch {
		case .X64_SysV, .X64_Win:
			x64_call_label(a, c.slow)
		case .Arm64:
			a64_call_label(a, c.slow)
		case .Wasm32:
			panic("native: wasm32")
		}
		jmp(a, c.done)
	}
	clear(&a.cold)
	assert(a.near == 0, "native: a near region left open")
	a.near_fn = false
	a.round_zero = false
	a.kregs = 0
}

// From near_begin to its near_end, a round_zero function's float code
// rounds to nearest as the host's does (MXCSR_RN); elsewhere these emit
// nothing. Regions nest, and no jump enters one from outside it.
near_begin :: proc(a: ^Asm) {
	if !a.round_zero {return}
	if a.near == 0 {
		if a.arch == .Arm64 {a64_fpcr(a, false)} else {x64_mxcsr(a, MXCSR_RN)}
	}
	a.near += 1
}

near_end :: proc(a: ^Asm) {
	if !a.round_zero {return}
	assert(a.near > 0, "native: near_end without near_begin")
	a.near -= 1
	if a.near == 0 {
		if a.arch == .Arm64 {a64_fpcr(a, true)} else {x64_mxcsr(a, MXCSR_RZ)}
	}
}

// Return from the function.
ret :: proc(a: ^Asm) {
	// A function with fields in locals writes them back in one place.
	if a.arch == .Wasm32 && a.wa.n_fields == 0 {
		wasm_ret(a)
		return
	}
	jmp(a, a.epilogue)
}

// dst = 32-bit field at offset `off` of the guest state.
state_load :: proc(a: ^Asm, dst: Reg, off: u32) {
	k, high := cache_find(a, off)
	if a.wide && k >= 0 {
		x64_wide_load(a, dst, k, high)
		return
	}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		if k >= 0 {x64_cache_mov(a, dst, k, false)} else {x64_state_load(a, dst, off)}
	case .Arm64:
		if k >= 0 {a64_cache_mov(a, dst, k, false)} else {a64_state_load(a, dst, off)}
	case .Wasm32:
		switch {
		case k >= 0: wasm_cache_mov(a, dst, k, false)
		case in_cached64(a, off): wasm_cache64_load(a, dst, off == a.cached64 + 4)
		case: wasm_state_load(a, dst, off)
		}
	}
}

state_store :: proc(a: ^Asm, off: u32, src: Reg) {
	assert(!in_cached64(a, off), "native: 32-bit store into the cached 64-bit field")
	k, high := cache_find(a, off)
	if a.wide && k >= 0 {
		x64_wide_store(a, k, src, high)
		return
	}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		if k >= 0 {x64_cache_mov(a, src, k, true)} else {x64_state_store(a, off, src)}
	case .Arm64:
		if k >= 0 {a64_cache_mov(a, src, k, true)} else {a64_state_store(a, off, src)}
	case .Wasm32:
		if k >= 0 {wasm_cache_mov(a, src, k, true)} else {wasm_state_store(a, off, src)}
	}
}

// dst = 1 when the 64-bit state field at x, signed, is c the one at y (or
// 0, with zero), else 0. Neither field may be cached but on a wide Asm, whose
// cached fields are 64-bit ones. Changes no other Reg.
state64_cond :: proc(a: ^Asm, c: Cond, dst: Reg, x, y: u32, zero := false) {
	uncached :: proc(a: ^Asm, off: u32) -> bool {
		return cache_index(a, off) < 0 && cache_index(a, off + 4) < 0 && !in_cached64(a, off) && !in_cached64(a, off + 4)
	}
	assert(a.wide || (uncached(a, x) && (zero || uncached(a, y))), "native: 64-bit compare of a cached field")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_state64_cond(a, c, dst, x, y, zero)
	case .Arm64:
		a64_state64_cond(a, c, dst, x, y, zero)
	case .Wasm32:
		wasm_state64_cond(a, c, dst, x, y, zero)
	}
}

// The 32-bit state field at off = v. May change C.
state_store_imm :: proc(a: ^Asm, off: u32, v: u32) {
	assert(!in_cached64(a, off), "native: 32-bit store into the cached 64-bit field")
	k, high := cache_find(a, off)
	if a.wide && k >= 0 {
		x64_wide_store_imm(a, k, v, high)
		return
	}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		if k >= 0 {x64_cache_imm(a, k, v)} else {x64_state_store_imm(a, off, v)}
	case .Arm64:
		if k >= 0 {
			a64_cache_imm(a, k, v)
		} else if v == 0 {
			a64_state_zero(a, off)
		} else {
			a64_mov_imm(a, .C, v)
			a64_state_store(a, off, .C)
		}
	case .Wasm32:
		if k >= 0 {
			wasm_cache_imm(a, k, v)
		} else {
			wasm_mov_imm(a, .C, v)
			wasm_state_store(a, off, .C)
		}
	}
}

// The 64-bit field at `off` of the guest state += v (sub: -= v); not a
// cached 32-bit one (the cached 64-bit one is fine).
state_add64 :: proc(a: ^Asm, off: u32, v: u32, sub := false) {
	assert(cache_index(a, off) < 0 && cache_index(a, off + 4) < 0, "native: add64 of a cached field")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_state_add64(a, off, v, sub)
	case .Arm64:
		a64_state_add64(a, off, v, sub)
	case .Wasm32:
		wasm_state_add64(a, off, v, sub)
	}
}

// ---------------------------------------------------------------- 64-bit
//
// A wide Asm's (x86-64 SysV, Asm.wide) operations on whole 64-bit state
// fields, cached (set_cached) or not, and on 64-bit Regs. Outside these a
// Reg's high word is undefined: the 32-bit operations take its low word, and
// state_store_zx and sx64 make 64 bits of one.

// dst = the 64-bit state field at off.
state_load64 :: proc(a: ^Asm, dst: Reg, off: u32) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_field64(a, 0x8b, dst, off)
}

// The 64-bit state field at off = src.
state_store64 :: proc(a: ^Asm, off: u32, src: Reg) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_field64(a, 0x89, src, off)
}

// The 64-bit state field at off = the low word of src zero-extended.
// Changes src's high word.
state_store_zx :: proc(a: ^Asm, off: u32, src: Reg) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_field_ext(a, off, src, false)
}

// The 64-bit state field at off = the low word of src sign-extended.
// Changes src's high word.
state_store_sx :: proc(a: ^Asm, off: u32, src: Reg) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_field_ext(a, off, src, true)
}

// The 64-bit state field at off = v sign-extended.
state_store_imm64 :: proc(a: ^Asm, off: u32, v: i32) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_field_imm64(a, off, v)
}

// dst = dst op the 64-bit state field at off: Add, Sub, And, Or or Xor.
state_alu64 :: proc(a: ^Asm, op: Alu, dst: Reg, off: u32) {
	assert(a.wide && op <= .Xor, "native: 64-bit state alu")
	x64_field64(a, x64_alu64_op(op), dst, off)
}

// dst = dst op src as 64 bits: Add, Sub, And, Or or Xor.
alu64 :: proc(a: ^Asm, op: Alu, dst, src: Reg) {
	assert(a.wide && op <= .Xor, "native: 64-bit alu")
	x64_alu64(a, op, dst, src)
}

// dst = dst op v as 64 bits, v sign-extended (Add, Sub, And, Or or Xor), or
// dst shifted by v, under 64 (Shl, Shr or Sar).
alu64_imm :: proc(a: ^Asm, op: Alu, dst: Reg, v: i32) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_alu64_imm(a, op, dst, v)
}

// r = ~r as 64 bits.
not64 :: proc(a: ^Asm, r: Reg) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_not64(a, r)
}

// r = its low word sign-extended.
sx64 :: proc(a: ^Asm, r: Reg) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	x64_sx64(a, r)
}

// r = its low word sign-extended (signed) or zero-extended.
@(private = "file")
ext64 :: proc(a: ^Asm, r: Reg, signed: bool) {
	assert(a.wide, "native: 64-bit operation off a wide Asm")
	if signed {
		x64_sx64(a, r)
	} else {
		x64_zx64(a, r)
	}
}

// dst = 1 when x c the 64-bit state field at off, else 0; dst is not x.
cond64 :: proc(a: ^Asm, c: Cond, dst, x: Reg, off: u32) {
	assert(a.wide && dst != x, "native: cond64")
	x64_cond64(a, c, dst, x, off, 0, false)
}

// dst = 1 when x c v sign-extended, as 64 bits, else 0; dst is not x.
cond64_imm :: proc(a: ^Asm, c: Cond, dst, x: Reg, v: i32) {
	assert(a.wide && dst != x, "native: cond64")
	x64_cond64(a, c, dst, x, 0, v, true)
}

// call, for the runtime call of a guest access: with v, the counter at
// a.charge_at goes up by v for the call (Asm.charge).
access_call :: proc(a: ^Asm, v: u32, name: string, args: ..Reg) {
	if v != 0 {state_add64(a, a.charge_at, v)}
	call(a, name, ..args)
	if v != 0 {state_add64(a, a.charge_at, v, sub = true)}
}

mov_imm :: proc(a: ^Asm, dst: Reg, v: u32) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_mov_imm(a, dst, v)
	case .Arm64:
		a64_mov_imm(a, dst, v)
	case .Wasm32:
		wasm_mov_imm(a, dst, v)
	}
}

mov :: proc(a: ^Asm, dst, src: Reg) {
	if dst == src {
		return
	}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_mov(a, dst, src)
	case .Arm64:
		a64_mov(a, dst, src)
	case .Wasm32:
		wasm_mov(a, dst, src)
	}
}

// dst = dst op src. Shift counts use their low 5 bits.
alu :: proc(a: ^Asm, op: Alu, dst, src: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_alu(a, op, dst, src)
	case .Arm64:
		a64_alu(a, op, dst, src)
	case .Wasm32:
		wasm_alu(a, op, dst, src)
	}
}

// dst = dst op v; shifts take v < 32.
alu_imm :: proc(a: ^Asm, op: Alu, dst: Reg, v: u32) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_alu_imm(a, op, dst, v)
	case .Arm64:
		a64_alu_imm(a, op, dst, v)
	case .Wasm32:
		wasm_alu_imm(a, op, dst, v)
	}
}

// dst = the leading zero bits of dst, 32 for 0
clz :: proc(a: ^Asm, dst: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_clz(a, dst)
	case .Arm64:
		a64_clz(a, dst)
	case .Wasm32:
		wasm_clz(a, dst)
	}
}

// dst = ~dst
not :: proc(a: ^Asm, dst: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_not(a, dst)
	case .Arm64:
		a64_not(a, dst)
	case .Wasm32:
		wasm_not(a, dst)
	}
}

// dst = dst cond src ? 1 : 0
set_cond :: proc(a: ^Asm, c: Cond, dst, src: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_set_cond(a, c, dst, src)
	case .Arm64:
		a64_set_cond(a, c, dst, src)
	case .Wasm32:
		wasm_set_cond(a, c, dst, src)
	}
}

// dst = dst cond v ? 1 : 0
set_cond_imm :: proc(a: ^Asm, c: Cond, dst: Reg, v: u32) {
	mov_imm(a, .C, v)
	set_cond(a, c, dst, .C)
}

// dst = the 16-byte state field at off, a multiple of 16 and no cached one;
// with base, the field at off from the address in import `base`.
vec_load :: proc(a: ^Asm, dst: Vreg, off: u32, base := "") {
	base := base
	if base == a.state {base = ""}
	if base == "" {
		vec_check(a, off)
		cache_spill(a, off, 16, true)
	}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_ldst(a, dst, off, false, base)
	case .Arm64:
		a64_vec_ldst(a, dst, off, false, base)
	case .Wasm32:
		wasm_vec_ldst(a, dst, off, false, base)
	}
}

vec_store :: proc(a: ^Asm, off: u32, src: Vreg, base := "") {
	base := base
	if base == a.state {base = ""}
	if base == "" {vec_check(a, off)}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_ldst(a, src, off, true, base)
	case .Arm64:
		a64_vec_ldst(a, src, off, true, base)
	case .Wasm32:
		wasm_vec_ldst(a, src, off, true, base)
	}
	if base == "" {cache_spill(a, off, 16, false)}
}

// A batch's start and end (Wide_Mode, x86-64 with AVX2): wide_begin with
// a.wm.vex set copies each kreg to both halves; wide_end clears the upper
// halves for the legacy SSE code after it.
wide_begin :: proc(a: ^Asm) {
	assert((a.arch == .X64_SysV || a.arch == .X64_Win) && a.wm.vex, "native: a batch is x86-64 VEX code")
	x64_wide_begin(a)
}

wide_end :: proc(a: ^Asm) {
	assert(a.arch == .X64_SysV || a.arch == .X64_Win, "native: a batch is x86-64 code")
	x64_wide_end(a)
}

// Where the code of the function being emitted stood (mark), for cut to
// take back all emitted since: a batch dropped for an op with no form in
// it (Asm.wide_fail) or a loop its emitter refuses part way. Only what an
// x86-64 VU function's code adds is kept here; a cut asserts the rest did
// not grow.
Mark :: struct {
	code, labels, jumps, imp_refs, cold, aligns, faults: int,
	slow, slow_entry, shared, sets:                       int,
	dx, near:                                             int,
	has_mxcsr:                                            bool,
	mxcsr:                                                [2]Label,
}

mark :: proc(a: ^Asm) -> Mark {
	assert(a.arch == .X64_SysV || a.arch == .X64_Win, "native: a mark is x86-64's")
	return {
		code = len(a.code), labels = len(a.labels), jumps = len(a.jumps), imp_refs = len(a.imp_refs),
		cold = len(a.cold), aligns = len(a.aligns), faults = len(a.faults),
		slow = len(a.slow), slow_entry = len(a.slow_entry), shared = len(a.shared), sets = len(a.sets),
		dx = a.dx, near = a.near, has_mxcsr = a.has_mxcsr, mxcsr = a.mxcsr,
	}
}

// Back to m: the code, labels and fixups since dropped, the vector mode
// cleared. Labels made since are gone: none may be used after.
cut :: proc(a: ^Asm, m: Mark) {
	assert(len(a.slow) == m.slow && len(a.slow_entry) == m.slow_entry && len(a.shared) == m.shared && len(a.sets) == m.sets, "native: a cut past a shared routine")
	resize(&a.code, m.code)
	resize(&a.labels, m.labels)
	resize(&a.jumps, m.jumps)
	resize(&a.imp_refs, m.imp_refs)
	resize(&a.cold, m.cold)
	resize(&a.aligns, m.aligns)
	resize(&a.faults, m.faults)
	a.dx, a.near, a.has_mxcsr, a.mxcsr = m.dx, m.near, m.has_mxcsr, m.mxcsr
	a.wm, a.wide_fail = {}, false
}

// A wide Asm's cached 64-bit fields a vector access may touch: cache_spill
// writes them back for it and reads them in after.
@(private = "file")
vec_check :: proc(a: ^Asm, off: u32) {
	assert(off % 16 == 0, "native: vector state offset")
	if a.wide {return}
	for k in u32(0) ..< 4 {
		assert(cache_index(a, off + 4 * k) < 0 && !in_cached64(a, off + 4 * k), "native: vector of a cached field")
	}
}

vec_op :: proc(a: ^Asm, op: Vop, dst, src: Vreg) {
	assert(op != .Even8 || (dst != .V2 && src != .V2), "native: Even8 of V2")
	SCRATCH :: bit_set[Vreg]{.V2, .V3}
	USES_SCRATCH :: bit_set[Vop]{.Addu32, .Madd16, .Subu32, .Adds32, .Subs32, .Max32, .Min32, .Abs32}
	assert(op not_in USES_SCRATCH || (dst not_in SCRATCH && src not_in SCRATCH), "native: vector op of V2 or V3")
	assert(op != .Abs16 || dst != src, "native: Abs16 in place")
	assert(op != .Narrow || dst != src, "native: Narrow in place")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_op(a, op, dst, src)
	case .Arm64:
		a64_vec_op(a, op, dst, src)
	case .Wasm32:
		wasm_vec_op(a, op, dst, src)
	}
}

// dst = dst op the 16-byte field at off, which vec_load would load; op is
// Andf, Orf, Xorf or Min32p. x86-64 takes the field as the op's operand: its
// kreg, or memory, which must be 16-byte aligned (a legacy SSE operand);
// elsewhere the field is loaded into tmp first.
vec_op_field :: proc(a: ^Asm, op: Vop, dst, tmp: Vreg, off: u32, base := "") {
	assert(op == .Andf || op == .Orf || op == .Xorf || op == .Min32p, "native: vec_op_field op")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		base := base
		if base == a.state {base = ""}
		if base == "" {
			vec_check(a, off)
			cache_spill(a, off, 16, true)
		}
		x64_vec_op_field(a, op, dst, off, base)
	case .Arm64, .Wasm32:
		vec_load(a, tmp, off, base)
		vec_op(a, op, dst, tmp)
	}
}

// Whether the AVX-512 forms below apply: x86-64 with AVX-512 (AVX-512VL
// for the 128 and 256-bit forms). Each takes registers by number: a
// Vreg's, or a kreg's from vec_field_kreg. In the 256-bit mode a mask
// register's bits 4-7 are the second lap's lanes.
vec_has_evex :: proc(a: ^Asm) -> bool {
	return (a.arch == .X64_SysV || a.arch == .X64_Win) && a.isa == .AVX512
}

// The register number of the kreg that holds the field at off from base,
// or -1 for a field in none.
vec_field_kreg :: proc(a: ^Asm, off: u32, base := "") -> int {
	assert(vec_has_evex(a), "native: vec_field_kreg")
	base := base
	if base == a.state {base = ""}
	r := x64_field_kreg(a, off, base)
	if r >= 0 {
		vec_check(a, off)
		cache_spill(a, off, 16, true)
	}
	return r
}

// dst = the bitwise function imm of dst, b and c, as vpternlogd: bit
// dst << 2 | b << 1 | c of imm.
vec_tern :: proc(a: ^Asm, dst: Vreg, b: Vreg, c: int, imm: u8) {
	assert(vec_has_evex(a) && c >= 0, "native: vec_tern")
	x64_vec_tern(a, u8(dst), u8(b), u8(c), imm)
}

// Mask register k (1-7) = the lanes where x op y, Gt32 or Eq32.
vec_cmp_k :: proc(a: ^Asm, k: u8, op: Vop, x: Vreg, y: int) {
	assert(vec_has_evex(a) && y >= 0 && k > 0, "native: vec_cmp_k")
	x64_vec_cmp_k(a, k, op, u8(x), u8(y))
}

// dst = x op y, And or Min32p, in mask register k's lanes, zero in the
// others.
vec_op_kz :: proc(a: ^Asm, op: Vop, dst, x: Vreg, y: int, k: u8) {
	assert(vec_has_evex(a) && y >= 0 && k > 0, "native: vec_op_kz")
	x64_vec_op_kz(a, op, u8(dst), u8(x), u8(y), k)
}

// dst = the i32 lanes of x as f32, rounded to nearest whatever MXCSR's
// rounding (vcvtdq2ps {rn-sae}).
vec_itof_rn :: proc(a: ^Asm, dst, x: Vreg) {
	assert(vec_has_evex(a), "native: vec_itof_rn")
	x64_itof_rn(a, u8(dst), u8(x))
}

// dst = mask register k's bits, lane 0 in bit 0.
vec_kmov :: proc(a: ^Asm, dst: Reg, k: u8) {
	assert(vec_has_evex(a) && k > 0, "native: vec_kmov")
	x64_kmov_gpr(a, dst, k)
}

// dst = x op y: on x86-64 with AVX2 one VEX op where it has one
// (x64_has_op3), else a copy and vec_op, the same code as before. dst is
// not y unless it is x.
vec_op3 :: proc(a: ^Asm, op: Vop, dst, x, y: Vreg) {
	if dst == x {
		vec_op(a, op, dst, y)
		return
	}
	assert(dst != y, "native: vec_op3 into its second operand")
	if (a.arch == .X64_SysV || a.arch == .X64_Win) && x64_has_op3(a, op) {
		x64_vec_op3(a, op, dst, x, y)
		return
	}
	vec_copy(a, dst, x)
	vec_op(a, op, dst, y)
}

// dst's 32-bit lane k = y's where bit k of lanes is set, else x's: one VEX
// vblendps, so only where vec_has_op3 is true (of any op).
vec_blend32 :: proc(a: ^Asm, dst, x, y: Vreg, lanes: u8) {
	assert(vec_has_op3(a, .Or), "native: vec_blend32 without VEX")
	x64_vec_blend32(a, dst, x, y, lanes)
}

// dst = each 32-bit lane of x shifted left by y's lane, 0 for a count of 32
// or more: one VEX vpsllvd, so only on x86-64 with AVX2. dst may be y.
vec_shlv32 :: proc(a: ^Asm, dst, x, y: Vreg) {
	assert((a.arch == .X64_SysV || a.arch == .X64_Win) && a.isa >= .AVX2, "native: vec_shlv32 without AVX2")
	x64_vec_shlv32(a, dst, x, y)
}

// Whether vec_op3 and vec_op_field3 make op one VEX op: x86-64 with AVX2.
vec_has_op3 :: proc(a: ^Asm, op: Vop) -> bool {
	return (a.arch == .X64_SysV || a.arch == .X64_Win) && x64_has_op3(a, op)
}

// dst = x op the 16-byte field at off, as vec_op3 and vec_op_field: one VEX
// op on x86-64 with AVX2 (any op vec_has_op3 takes), else a copy and
// vec_op_field (its ops only). dst is not tmp.
vec_op_field3 :: proc(a: ^Asm, op: Vop, dst, x, tmp: Vreg, off: u32, base := "") {
	assert(dst != tmp && x != tmp, "native: vec_op_field3 tmp")
	if vec_has_op3(a, op) {
		base := base
		if base == a.state {base = ""}
		if base == "" {
			vec_check(a, off)
			cache_spill(a, off, 16, true)
		}
		x64_vec_op_field(a, op, dst, off, base, x = int(x))
		return
	}
	if dst != x {vec_copy(a, dst, x)}
	vec_op_field(a, op, dst, tmp, off, base)
}

// dst = dst op src, Fadd, Fsub, Fmul or Fdiv, on the f32 bits in two
// registers, rounded to nearest; uses V0 and V1.
float_op :: proc(a: ^Asm, op: Vop, dst, src: Reg) {
	assert(op == .Fadd || op == .Fsub || op == .Fmul || op == .Fdiv, "native: float_op")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_float_op(a, op, dst, src)
	case .Arm64:
		a64_float_op(a, op, dst, src)
	case .Wasm32:
		wasm_float_op(a, op, dst, src)
	}
}

// r = the square root of the f32 bits in r, rounded to nearest; uses V0.
float_sqrt :: proc(a: ^Asm, r: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_float_sqrt(a, r)
	case .Arm64:
		a64_float_sqrt(a, r)
	case .Wasm32:
		wasm_float_sqrt(a, r)
	}
}

// Whether float_div_rn and float_sqrt_rn round by integer ops here: on
// x86-64 in a round_zero function outside every near region, where MXCSR
// rounds toward zero.
@(private = "file")
rn_by_bits :: proc(a: ^Asm) -> bool {
	return (a.arch == .X64_SysV || a.arch == .X64_Win) && a.round_zero && a.near == 0
}

// A = A / B on f32 bits, rounded to nearest as float_op's Fdiv, in any
// rounding state: where MXCSR rounds toward zero (rn_by_bits), as the
// divide in f64 rounded to f32 by integer ops, with no MXCSR load. The f64
// quotient of two f32 values is never an f32 midpoint, and truncated to 53
// bits stays on the side of each midpoint the exact one is on, so the
// result is the correctly rounded one. On AVX-512 the hot path is instead
// one vdivss with embedded round to nearest. A result with exponent 0 or 255 is
// redone out of line as float_op in a near region: f32 denormals round
// at a coarser step, and NaN, infinity and zero need no rounding.
// With clamp, A is then clamped as fclamp_gpr does, on the redone path
// only where integer ops round: the hot path's exponent is 1..254.
// Uses B, C and V0-V3.
float_div_rn :: proc(a: ^Asm, clamp := false) {
	assert(!vu_arm(a), "native: arm64 divides in vu_quotient")
	if !rn_by_bits(a) {
		float_op(a, .Fdiv, .A, .B)
		if clamp {fclamp_gpr(a, .A, .C)}
		return
	}
	far, done := out_of_line(a, clamp ? div_near_clamp : x64_div_near)
	x64_float_rn(a, far, div = true)
	bind(a, done)
}

// float_div_rn's rare path with clamp.
@(private = "file")
div_near_clamp :: proc(a: ^Asm) {
	x64_div_near(a)
	fclamp_gpr(a, .A, .C)
}

// r = the f32 bits in r clamped as the VU's cpu.fclamp: exponent 255 to
// +-FMAX, exponent 0 to +-0. Uses t.
fclamp_gpr :: proc(a: ^Asm, r, t: Reg) {
	zero, done := new_label(a), new_label(a)
	mov(a, t, r)
	alu_imm(a, .And, t, 0x7f800000)
	br_zero(a, t, zero)
	br_cmp_imm(a, .Ne, t, 0x7f800000, done)
	alu_imm(a, .And, r, 0x80000000)
	alu_imm(a, .Or, r, 0x7f7fffff)
	jmp(a, done)
	bind(a, zero)
	alu_imm(a, .And, r, 0x80000000)
	bind(a, done)
}

// A = the square root of the f32 bits in A, rounded to nearest as
// float_sqrt, as float_div_rn rounds: sqrtsd's root of an f32 value is
// never an f32 midpoint either. Uses C, V0 and V2.
float_sqrt_rn :: proc(a: ^Asm) {
	assert(!vu_arm(a), "native: arm64's root is in vu_quotient")
	if !rn_by_bits(a) {
		float_sqrt(a, .A)
		return
	}
	far, done := out_of_line(a, x64_sqrt_near)
	x64_float_rn(a, far, div = false)
	bind(a, done)
}

// r = the f32 bits of the i32 in r, rounded toward zero as cpu.cvt_s;
// uses V0.
int_to_float :: proc(a: ^Asm, r: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_int_to_float(a, r)
	case .Arm64:
		a64_int_to_float(a, r)
	case .Wasm32:
		wasm_int_to_float(a, r)
	}
}

// r = the i32 of the f32 bits in r, rounded toward zero; NaN gives
// 0x80000000, and so does out of range, except on arm64, where a positive
// one gives 0x7fffffff. Uses V0.
float_to_int :: proc(a: ^Asm, r: Reg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_float_to_int(a, r)
	case .Arm64:
		a64_float_to_int(a, r)
	case .Wasm32:
		wasm_float_to_int(a, r)
	}
}

// dst = src.
vec_copy :: proc(a: ^Asm, dst, src: Vreg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_copy(a, dst, src)
	case .Arm64:
		a64_vec_copy(a, dst, src)
	case .Wasm32:
		wasm_vec_copy(a, dst, src)
	}
}

// dst's 32-bit lane k = src's lane lanes[k]; dst is not src.
vec_shuf32 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	assert(dst != src, "native: shuffle in place")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_shuf32(a, dst, src, lanes)
	case .Arm64:
		a64_vec_shuf32(a, dst, src, lanes)
	case .Wasm32:
		wasm_vec_shuf32(a, dst, src, lanes)
	}
}

// dst's 16-bit lane k = src's lane lanes[k] and lane k + 4 = src's lane
// lanes[k] + 4; dst is not src.
vec_shuf16 :: proc(a: ^Asm, dst, src: Vreg, lanes: [4]u8) {
	assert(dst != src, "native: shuffle in place")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_shuf16(a, dst, src, lanes)
	case .Arm64:
		a64_vec_shuf16(a, dst, src, lanes)
	case .Wasm32:
		wasm_vec_shuf16(a, dst, src, lanes)
	}
}

// Every 32-bit lane of dst = the 4 bytes at off from the address in import
// base.
vec_splat_load :: proc(a: ^Asm, dst: Vreg, base: string, off: u32) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_splat_load(a, dst, base, off)
	case .Arm64:
		a64_vec_splat_load(a, dst, base, off)
	case .Wasm32:
		wasm_vec_splat_load(a, dst, base, off)
	}
}

// dst = the sign bits of v's 32-bit lanes, lane 0 in bit 3 to lane 3 in
// bit 0. Loses v.
vec_signs :: proc(a: ^Asm, dst: Reg, v: Vreg) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_signs(a, dst, v)
	case .Arm64:
		a64_vec_signs(a, dst, v)
	case .Wasm32:
		wasm_vec_signs(a, dst, v)
	}
}

// dst = the 4 bytes (w B32) or 2 (B16, extended as signed says) at off
// from the address in import base. off is a multiple of the width, or
// under 256.
imp_load :: proc(a: ^Asm, dst: Reg, base: string, off: u32 = 0, w := Width.B32, signed := false) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_imp_ldst(a, dst, base, false, off, w, signed)
	case .Arm64:
		a64_imp_ldst(a, dst, base, false, off, w, signed)
	case .Wasm32:
		wasm_imp_ldst(a, dst, base, false, off, w, signed)
	}
}

// The 4 bytes (w B32) or 2 (B16) at off from the address in import base =
// src. off is as for imp_load.
imp_store :: proc(a: ^Asm, base: string, src: Reg, off: u32 = 0, w := Width.B32) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_imp_ldst(a, src, base, true, off, w, false)
	case .Arm64:
		a64_imp_ldst(a, src, base, true, off, w, false)
	case .Wasm32:
		wasm_imp_ldst(a, src, base, true, off, w, false)
	}
}

// The 4 bytes at off from the address in import base += n, wrapping. On
// x86-64 one add to memory; elsewhere a load, add and store through A.
imp_add_imm :: proc(a: ^Asm, base: string, off: u32, n: i32) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_imp_add_imm(a, base, off, n)
	case .Arm64, .Wasm32:
		imp_load(a, .A, base, off)
		alu_imm(a, .Add if n > 0 else .Sub, .A, u32(abs(n)))
		imp_store(a, base, .A, off)
	}
}

// Each 16-bit lane of v shifted (Shl, Shr or Sar) by n < 16.
vec_shift16 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	assert(op == .Shl || op == .Shr || op == .Sar, "native: vector shift")
	assert(n < 16, "native: vector shift count")
	if n == 0 {return}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_shift16(a, op, v, n)
	case .Arm64:
		a64_vec_shift16(a, op, v, n)
	case .Wasm32:
		wasm_vec_shift16(a, op, v, n)
	}
}

// Each 32-bit lane of v shifted (Shl, Shr or Sar) by n < 32.
vec_shift32 :: proc(a: ^Asm, op: Alu, v: Vreg, n: u32) {
	assert(op == .Shl || op == .Shr || op == .Sar, "native: vector shift")
	assert(n < 32, "native: vector shift count")
	if n == 0 {return}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_shift32(a, op, v, n)
	case .Arm64:
		a64_vec_shift32(a, op, v, n)
	case .Wasm32:
		wasm_vec_shift32(a, op, v, n)
	}
}

// The 16-byte state field at dst = the 16 bytes from byte A (at most 16) of
// the 32 bytes lo then hi, two 16-byte state fields: a funnel shift by
// bytes. Import buf is 32 bytes of scratch to put them side by side. Uses
// V0.
vec_funnel8 :: proc(a: ^Asm, dst, lo, hi: u32, buf: string) {
	vec_check(a, dst)
	vec_check(a, lo)
	vec_check(a, hi)
	cache_spill(a, lo, 16, true)
	cache_spill(a, hi, 16, true)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_funnel8(a, dst, lo, hi, imp(a, buf))
	case .Arm64:
		a64_vec_funnel8(a, dst, lo, hi, imp(a, buf))
	case .Wasm32:
		wasm_vec_funnel8(a, dst, lo, hi, imp(a, buf))
	}
	cache_spill(a, dst, 16, false)
}

// v = the 16 bytes at byte A, zero-extended, from the address in import
// base, or with store those 16 bytes = v. Reads A and loses no other Reg.
vec_ldst_at :: proc(a: ^Asm, v: Vreg, base: string, store: bool) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_vec_ldst_at(a, v, base, store)
	case .Arm64:
		a64_vec_ldst_at(a, v, base, store)
	case .Wasm32:
		wasm_vec_ldst_at(a, v, imp(a, base), store)
	}
}

// 64-bit product of x and y (signed or not) into the guest state's fields
// at lo and hi, neither a cached one. Uses A and B.
mul_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	assert(cache_index(a, lo) < 0 && cache_index(a, hi) < 0, "native: product into a cached field")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_mul_wide(a, signed, lo, hi, x, y)
	case .Arm64:
		a64_mul_wide(a, signed, lo, hi, x, y)
	case .Wasm32:
		wasm_mul_wide(a, signed, lo, hi, x, y)
	}
}

// A, as a 64-bit sum, = the product of x and y (each a signed 32-bit
// value), or A plus or minus it: a sum of products past 32 bits, read with
// mac64_split. x and y are not A. Uses rcx and rdx on x64.
mac64 :: proc(a: ^Asm, op: Mac, x, y: Reg) {
	assert(x != .A && y != .A, "native: mac64 operand in the sum")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_mac64(a, op, x, y)
	case .Arm64:
		a64_mac64(a, op, x, y)
	case .Wasm32:
		wasm_mac64(a, op, x, y)
	}
}

// dst = the high 32 bits of mac64's sum in A, and A = its low 32 bits. dst
// is not A. Uses rcx on x64.
mac64_split :: proc(a: ^Asm, dst: Reg) {
	assert(dst != .A, "native: mac64_split into the sum")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_mac64_split(a, dst)
	case .Arm64:
		a64_mac64_split(a, dst)
	case .Wasm32:
		wasm_mac64_split(a, dst)
	}
}

// A's mac64 sum = itself wrapped to its low n bits (sign-extended from bit
// n - 1), and dst = what the wrap took off, in units of 1 << n: 0 when the
// sum fit, above 0 for a sum above, below 0 for one below. dst is not A; 0
// < n < 64. Uses rcx and rdx on x64, x12 and x13 on arm64.
mac64_wrap :: proc(a: ^Asm, n: u32, dst: Reg) {
	assert(dst != .A && 0 < n && n < 64, "native: mac64_wrap operands")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_mac64_wrap(a, n, dst)
	case .Arm64:
		a64_mac64_wrap(a, n, dst)
	case .Wasm32:
		wasm_mac64_wrap(a, n, dst)
	}
}

// Quotient and remainder of x by y (signed or not) into the guest state's
// fields at lo and hi, neither a cached one. y is not 0, nor -1 when x is
// the least i32 and signed: x64 traps on both. Uses A, and scratch outside
// the Regs: rcx and rdx on x64, x12 and x13 on arm64.
div_wide :: proc(a: ^Asm, signed: bool, lo, hi: u32, x, y: Reg) {
	assert(cache_index(a, lo) < 0 && cache_index(a, hi) < 0, "native: quotient into a cached field")
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_div_wide(a, signed, lo, hi, x, y)
	case .Arm64:
		a64_div_wide(a, signed, lo, hi, x, y)
	case .Wasm32:
		wasm_div_wide(a, signed, lo, hi, x, y)
	}
}

// The state's words at lo and hi = A / B and A % B (signed or not), as a
// MIPS DIV and DIVU leave them: by 0, hi is A and lo is -1 (signed: 1 when
// A < 0). Signed by -1, lo is -A and hi 0, which gives the least i32 for
// itself without the divide that traps on it. Uses A, B and C.
divide :: proc(a: ^Asm, signed: bool, lo, hi: u32) {
	zero, minus, done := new_label(a), new_label(a), new_label(a)
	br_zero(a, .B, zero)
	if signed {br_cmp_imm(a, .Eq, .B, 0xffffffff, minus)}
	div_wide(a, signed, lo, hi, .A, .B)
	jmp(a, done)
	if signed {
		bind(a, minus)
		mov_imm(a, .C, 0)
		alu(a, .Sub, .C, .A)
		state_store(a, lo, .C)
		state_store_imm(a, hi, 0)
		jmp(a, done)
	}
	bind(a, zero)
	state_store(a, hi, .A)
	if signed {
		// A >> 31 is 0 or -1; doubled and inverted, -1 or 1.
		alu_imm(a, .Sar, .A, 31)
		alu_imm(a, .Shl, .A, 1)
		not(a, .A)
		state_store(a, lo, .A)
	} else {
		state_store_imm(a, lo, 0xffffffff)
	}
	bind(a, done)
}

// Call the Odin procedure in import `name` with 32-bit arguments; a result
// comes back in A. The cached fields go to the state for it and come back
// after.
call :: proc(a: ^Asm, name: string, args: ..Reg) {
	call_leave(a, nil, name, ..args)
}

// call, of a procedure that runs no float op that rounds (moves and
// integer work only): in a round_zero function MXCSR stays MXCSR_RZ
// around it, with no swap to the host's and back.
call_no_float :: proc(a: ^Asm, name: string, args: ..Reg) {
	saved := a.round_zero
	a.round_zero = false
	call_leave(a, nil, name, ..args)
	a.round_zero = saved
}

// call, at a site rarely run (kernel.run_events, ps2.spin_probe): in a
// wide Asm on x86-64 SysV the cached fields go to the state and come back
// through calls of their set's stubs (x64_cache_stubs), 5 bytes each, in
// place of a mov of each field inline (4 or 7 bytes) either side.
call_cold :: proc(a: ^Asm, name: string, args: ..Reg) {
	if a.arch != .X64_SysV || !a.wide || a.set_cur == 0 {
		call(a, name, ..args)
		return
	}
	s := a.sets[a.set_cur]
	assert(s.n == len(a.cached) && s.bias == a.rbx_bias, "native: call_cold's set")
	assert(len(args) <= 3, "native: too many arguments")
	x64_call_stub(a, s.store_at)
	x64_call(a, imp(a, name), args)
	x64_call_stub(a, s.load_at)
}

// call; then, with leave given, when the state byte at offset leave is
// set, leave the function at once (call_after).
call_leave :: proc(a: ^Asm, leave: Maybe(u32), name: string, args: ..Reg) {
	assert(len(args) <= 3, "native: too many arguments")
	cache_sync(a, true)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_call(a, imp(a, name), args)
	case .Arm64:
		a64_call(a, imp(a, name), args)
	case .Wasm32:
		wasm_call(a, imp(a, name), args)
	}
	call_after(a, leave)
}

// wasm32 only: the call of the guest function at t returning to link,
// made in place through the shared routine c describes (Wasm_Call) when
// the FLAT runner's entry checks pass: its return to link goes on at back,
// any other way out of it, or a failed check, leaves the function with
// the exit set.
inline_call :: proc(a: ^Asm, c: Wasm_Call, t: Reg, link: u32, back: Label) {
	assert(a.arch == .Wasm32, "native: inline_call is wasm32's")
	wasm_inline_call(a, c, t, link, back)
}

// wasm32 only: the jump to the guest address in t outside the function's
// blocks, made in place through the shared routine c describes when native
// code is there (the runner's way on), else left with the exit; the
// function returns after it either way.
inline_jump :: proc(a: ^Asm, c: Wasm_Call, t: Reg) {
	assert(a.arch == .Wasm32, "native: inline_jump is wasm32's")
	wasm_inline_jump(a, c, t)
}

// Call the function at label l (bound with bind_at), passing the context
// as the runtime's call table does, so the callee's prologue is entered the
// same way. As call, the cached fields go to the state and come back after,
// and leave is call_leave's.
call_func :: proc(a: ^Asm, l: Label, leave: Maybe(u32) = nil) {
	cache_sync(a, true)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_call_func(a, l)
	case .Arm64:
		a64_call_func(a, l)
	case .Wasm32:
		wasm_call_func(a, l)
	}
	call_after(a, leave)
}

// call_func then ret as one jump (not wasm32): the cached fields go to the
// state, this function's frame goes, and the function at label l returns
// to this one's caller. A loop of tail calls between functions keeps one
// host frame, and the caller's call_after sees an unwind.
tail_func :: proc(a: ^Asm, l: Label) {
	cache_sync(a, true)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_tail_func(a, l)
	case .Arm64:
		a64_tail_func(a, l)
	case .Wasm32:
		panic("native: tail_func on wasm32")
	}
}

// After a call: with leave given, when the state byte at that offset is
// set, go to the epilogue past its write-back of the cached fields, which
// the call already wrote and the callee may have changed since (an unwind
// across native code, ps2 interp_call). Then the cached fields come back.
@(private = "file")
call_after :: proc(a: ^Asm, leave: Maybe(u32)) {
	if off, ok := leave.?; ok {
		switch a.arch {
		case .X64_SysV, .X64_Win:
			x64_br_state_byte_set(a, off, a.leave)
		case .Arm64:
			a64_br_state_byte_set(a, off, a.leave)
		case .Wasm32:
			panic("native: call_leave on wasm32")
		}
	}
	cache_sync(a, false)
}

// A = the value at guest address A: read from RAM in place when it is
// there, else the result of import `slow` called with A. Narrow signed
// values are sign-extended. With wide (a wide Asm), all 64 bits of A hold
// the value, sign-extended when signed, B32 too, else zero-extended.
// Loses B and C.
load :: proc(a: ^Asm, w: Width, signed: bool, slow: string, wide := false) {
	assert(w <= .B32, "native: load width")
	assert(!wide || a.wide, "native: 64-bit load off a wide Asm")
	pin_check(a)
	if a.ram.base == "" {
		access_call(a, a.charge, slow, .A)
		if wide {ext64(a, .A, signed)}
		return
	}
	s := Slow{slow = slow, w = w, signed = signed, wide = wide, charge = a.charge}
	if a.arch == .Wasm32 {
		wasm_load(a, s)
		return
	}
	load_ram(a, s)
}

// Wide: the 64-bit state field at off = the value at guest address A, as
// load with wide gives it. A cached field's register takes the value
// itself, from RAM and from the slow routine (one per register), so no
// move through A follows. Loses A, B and C.
load_field :: proc(a: ^Asm, w: Width, signed: bool, slow: string, off: u32) {
	assert(w <= .B32 && a.wide, "native: load_field")
	k := cache_index(a, off)
	if k < 0 || a.ram.base == "" {
		load(a, w, signed, slow, true)
		state_store64(a, off, .A)
		return
	}
	pin_check(a)
	load_ram(a, Slow{slow = slow, w = w, signed = signed, wide = true, charge = a.charge, dst = k + 1})
}

// load's access of RAM in place, and the cold path into s's slow routine.
@(private = "file")
load_ram :: proc(a: ^Asm, s: Slow) {
	if a.fastmem {
		cold_check(a)
		x64_fastmem_load(a, s)
		return
	}
	far, done := new_label(a), new_label(a)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_load(a, s, far)
	case .Arm64:
		a64_load(a, s, far)
	case .Wasm32:
		panic("native: wasm32")
	}
	bind(a, done)
	cold_check(a)
	append(&a.cold, Cold{far = far, done = done, slow = slow_path(a, s)})
}

// Guest register n, the 8- or 16-byte (w B64 or B128) state field at off,
// = the value at guest address A, which a B128 caller aligns: copied from
// RAM in place when it is there, else import `slow` called with A and n
// does it. With base, the 16-byte field is at off from the address in
// import `base` instead. Loses A, B, C and V0.
load_state :: proc(a: ^Asm, w: Width, off, n: u32, slow: string, base := "") {
	wide_check(a, w, off, base)
	pin_check(a)
	if a.ram.base == "" {
		mov_imm(a, .B, n)
		access_call(a, a.charge, slow, .A, .B)
		return
	}
	s := Slow{slow = slow, w = w, off = off, n = n, base = base, charge = a.charge}
	if a.arch == .Wasm32 {
		wasm_load(a, s)
		return
	}
	cold_check(a)
	if a.fastmem {
		x64_fastmem_load(a, s)
		if base == "" {cache_spill(a, off, w == .B64 ? 8 : 16, false)}
		return
	}
	far, done := new_label(a), new_label(a)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_load(a, s, far)
	case .Arm64:
		a64_load(a, s, far)
	case .Wasm32:
		panic("native: wasm32")
	}
	bind(a, done)
	if base == "" {cache_spill(a, off, w == .B64 ? 8 : 16, false)}
	append(&a.cold, Cold{far = far, done = done, slow = slow_path(a, s)})
}

// Store the low bytes of B at guest address A: in place when the address
// is RAM and no guard or page byte is set, else through import `slow`
// called with A and B. Loses A, B and C. Nothing waits on a store, so it
// is a host call of a shared routine: inline, the guard and page checks
// made the code half again as large for no measured speed.
store :: proc(a: ^Asm, w: Width, slow: string) {
	pin_check(a)
	if a.ram.base == "" {
		access_call(a, a.charge, slow, .A, .B)
		return
	}
	assert(w <= .B32, "native: store width")
	s := Slow{slow = slow, store = true, w = w, charge = a.charge}
	if a.arch == .Wasm32 {
		wasm_slow_call(a, s)
		return
	}
	call_label(a, slow_path(a, s))
}

// The value at guest address A, which a B128 caller aligns, = guest
// register n, the 8- or 16-byte (w B64 or B128) state field at off, or 0
// with zero; import `slow` called with A and n does it off the fast path.
// base is as for load_state. Like store, a host call of a shared routine,
// one per register. Loses A, B, C and V0.
store_state :: proc(a: ^Asm, w: Width, off, n: u32, slow: string, zero := false, base := "") {
	wide_check(a, w, off, base)
	pin_check(a)
	if a.ram.base == "" {
		mov_imm(a, .B, n)
		access_call(a, a.charge, slow, .A, .B)
		return
	}
	s := Slow{slow = slow, store = true, w = w, off = off, n = n, zero = zero, base = base, charge = a.charge}
	if a.arch == .Wasm32 {
		wasm_slow_call(a, s)
		return
	}
	if base == "" && !zero {cache_spill(a, off, w == .B64 ? 8 : 16, true)}
	call_label(a, slow_path(a, s))
}

// Guest register n, the 8-byte state field at off, and the word or
// doubleword guest address A rounds down to merge as op does (mem.LWL and
// the rest). Like store_state, a host call of a shared routine, one per op
// and register: in place when the address is RAM (and, for a store, no
// guard or page byte is set), else import `slow` called with A and n does
// it. Loses A, B and C.
unaligned :: proc(a: ^Asm, op: Unal, off, n: u32, slow: string) {
	wide_check(a, .B64, off, "")
	pin_check(a)
	_, _, _, store := unal_shape(op)
	if a.ram.base == "" {
		mov_imm(a, .B, n)
		access_call(a, a.charge, slow, .A, .B)
		return
	}
	s := Slow{slow = slow, store = store, w = .B64, off = off, n = n, unal = op, charge = a.charge}
	if a.arch == .Wasm32 {
		wasm_slow_call(a, s)
		return
	}
	cache_spill(a, off, 8, true)
	call_label(a, slow_path(a, s))
	if !store {cache_spill(a, off, 8, false)}
}

// No RAM access in a function with a pinned import, which holds the RAM
// register.
@(private = "file")
pin_check :: proc(a: ^Asm) {
	assert(a.pin == "", "native: a RAM access with a pinned import")
}

@(private = "file")
wide_check :: proc(a: ^Asm, w: Width, off: u32, base: string) {
	assert(w >= .B64, "native: wide width")
	size := u32(8 if w == .B64 else 16)
	assert(off % size == 0, "native: wide state offset")
	if base != "" {
		assert(w == .B128 && off < 16 << 12, "native: wide field off a base")
		return
	}
	// A wide Asm's cached fields go to the state around it (cache_spill).
	if a.wide {return}
	for k := u32(0); k < size; k += 4 {
		assert(cache_index(a, off + k) < 0, "native: wide access to a cached field")
	}
}

@(private = "file")
call_label :: proc(a: ^Asm, l: Label) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_call_label(a, l)
	case .Arm64:
		a64_call_label(a, l)
	case .Wasm32:
		panic("native: wasm32")
	}
}

// A rare path out of line: code branches to far, body is emitted at the
// end of the function (where the hot path's straight run does not carry
// it), then jumps back to done, which the caller binds after the branch.
// body runs in the same register and rounding state as the branch, and finds
// arg in Asm.cold_arg. It stores no 16-byte field of the pinned import, and
// calls says it calls out, off x86-64.
out_of_line :: proc(a: ^Asm, body: proc(a: ^Asm), arg: u32 = 0, calls := false) -> (far, done: Label) {
	cold_check(a)
	far, done = new_label(a), new_label(a)
	append(&a.cold, Cold{far = far, done = done, body = body, wm = a.wm, arg = arg, vf = a.vf, calls = calls})
	return
}

// x86-64 SysV: a rare path shared by its sites: a call of the routine that
// runs body, which ends at done (bound before its return), in place of
// body inline. The call leaves MXCSR as it is, so body runs in the
// rounding of the site. A host body (one that makes a host call, call)
// runs with the cached registers saved on the stack instead of in the
// state, as no Asm.cached set is in force there: its callee must read and
// write no state field a function caches. The call loses rcx and rdx as a
// host call does; any call loses rdx (an import's address, Asm.dx), which
// a body that reads through an import sets.
call_shared :: proc(a: ^Asm, body: proc(a: ^Asm, done: Label), host: bool) {
	assert(a.arch == .X64_SysV, "native: call_shared is x86-64 SysV's")
	if a.wm.vex {
		// A batch (Wide_Mode) emits body in place, where its forms are
		// checked before the batch is kept.
		if host {
			a.wide_fail = true
			return
		}
		done := new_label(a)
		body(a, done)
		bind(a, done)
		return
	}
	key := Shared{body = body, host = host, state = a.state, bias = a.rbx_bias, kregs = a.kregs, kreg = a.kreg}
	if host {key.swap = a.round_zero && a.near == 0}
	at, found := Label(0), false
	for s in a.shared {
		k := key
		k.at = s.at
		if s == k {
			at, found = s.at, true
			break
		}
	}
	if !found {
		at = new_label(a)
		key.at = at
		append(&a.shared, key)
	}
	emit8(a, 0xe8) // call rel32
	append(&a.jumps, Fixup{at = len(a.code), target = int(at), kind = .Rel32})
	emit32(a, 0)
	a.dx = 0
}

// call_shared's routines. A host one saves the cached registers rsi, rdi,
// r8 and r9 and rcx too, for the 16-byte alignment of its host call.
@(private = "file")
emit_shared :: proc(a: ^Asm) {
	#assert(CACHE_MAX == 4) // x64.odin's X64_CACHE: rsi, rdi, r8, r9
	cached, rz, near, state, bias, kregs, kreg := a.cached, a.round_zero, a.near, a.state, a.rbx_bias, a.kregs, a.kreg
	for s in a.shared {
		bind(a, s.at)
		a.cached, a.round_zero, a.near, a.state, a.rbx_bias, a.kregs, a.kreg = nil, s.swap, 0, s.state, s.bias, s.kregs, s.kreg
		if s.host {emit8(a, 0x56, 0x57, 0x41, 0x50, 0x41, 0x51, 0x51)} // push rsi, rdi, r8, r9, rcx
		done := new_label(a)
		s.body(a, done)
		bind(a, done)
		if s.host {emit8(a, 0x59, 0x41, 0x59, 0x41, 0x58, 0x5f, 0x5e)} // pop rcx, r9, r8, rdi, rsi
		emit8(a, 0xc3) // ret
	}
	a.cached, a.round_zero, a.near, a.state, a.rbx_bias, a.kregs, a.kreg = cached, rz, near, state, bias, kregs, kreg
}

// A cold path is emitted at func_end, outside every near region, so it
// runs in the rounding of the function, not of a region: none starts in one.
@(private)
cold_check :: proc(a: ^Asm) {
	assert(!a.round_zero || a.near == 0, "native: a cold path in a near region")
}

// The label of the shared routine s describes, made on first use. On
// x86-64 routines differ only in the charge share one body, and the label
// is the entry that passes s.charge (Slow_Entry).
@(private)
slow_path :: proc(a: ^Asm, s: Slow) -> Label {
	x64 := a.arch == .X64_SysV || a.arch == .X64_Win
	key := s
	if x64 {
		key.charge = 0
		key.bias = a.rbx_bias
	}
	body := -1
	for t, i in a.slow {
		k := key
		k.at = t.at
		if t == k {
			body = i
			break
		}
	}
	if body < 0 {
		key.at = new_label(a)
		append(&a.slow, key)
		body = len(a.slow) - 1
	}
	if !x64 {return a.slow[body].at}
	ek := [3]u32{u32(body), s.charge, u32(a.set_cur)}
	if at, ok := a.entry_index[ek]; ok {return at}
	at := new_label(a)
	a.entry_index[ek] = at
	append(&a.slow_entry, Slow_Entry{body = body, charge = s.charge, set = a.set_cur, at = at})
	return at
}

// x86-64: the entries into slow[body] (Slow_Entry), then the routine.
@(private = "file")
emit_slow_entries :: proc(a: ^Asm, body: int) {
	s := a.slow[body]
	a.slow_pop, a.slow_set = false, false
	for e in a.slow_entry {
		if e.body != body {continue}
		if e.charge != 0 || e.set != 0 {a.slow_pop = true}
		if e.set != 0 {a.slow_set = true}
	}
	align_code(a)
	if !a.slow_pop {
		for e in a.slow_entry {
			if e.body == body {bind(a, e.at)}
		}
		emit_slow(a, s)
		return
	}
	last := -1
	for e, i in a.slow_entry {
		if e.body == body {last = i}
	}
	for e, i in a.slow_entry {
		if e.body != body {continue}
		bind(a, e.at)
		assert(e.charge < 1 << SET_SHIFT, "native: slow charge over the set's bits")
		x64_push_imm(a, e.charge | u32(e.set) << SET_SHIFT)
		if i != last {jmp(a, s.at)}
	}
	emit_slow(a, s, aligned = false)
	a.slow_pop, a.slow_set = false, false
}

// A shared slow routine: a host call into it left the stack 8 off
// alignment on x86-64 and the link register in use on arm64, so it keeps a
// frame of its own around the runtime call.
@(private = "file")
emit_slow :: proc(a: ^Asm, s: Slow, aligned := true) {
	if a.arch == .Wasm32 {
		wasm_emit_slow(a, s)
		return
	}
	if aligned {align_code(a)}
	bind(a, s.at)
	a.rbx_bias = s.bias
	far, guarded := new_label(a), new_label(a)
	if s.unal != .None {
		switch a.arch {
		case .X64_SysV, .X64_Win:
			x64_unaligned(a, s, far, guarded)
			x64_return(a)
		case .Arm64:
			a64_unaligned(a, s, far, guarded)
			a64_return(a)
		case .Wasm32:
			panic("native: wasm32")
		}
	} else if s.store {
		switch a.arch {
		case .X64_SysV, .X64_Win:
			x64_store(a, s, far, guarded)
			x64_return(a)
		case .Arm64:
			a64_store(a, s, far, guarded)
			a64_return(a)
		case .Wasm32:
			panic("native: wasm32")
		}
	}
	bind(a, far)
	r := a.ram
	if r.mirror_mask != 0 {
		// A load reads the RAM address in place; a store or an unaligned
		// access starts over with it, so the checks of RAM decide.
		next := new_label(a)
		mov(a, .C, .A)
		alu_imm(a, .And, .C, r.mirror_mask)
		br_cmp_imm(a, .Ne, .C, r.mirror_bits, next)
		alu_imm(a, .And, .A, r.size - 1)
		if s.store || s.unal != .None {
			jmp(a, s.at)
		} else {
			switch a.arch {
			case .X64_SysV, .X64_Win:
				x64_load(a, s, next)
				x64_return(a)
			case .Arm64:
				a64_load(a, s, next)
				a64_return(a)
			case .Wasm32:
				panic("native: wasm32")
			}
		}
		bind(a, next)
	}
	if r.window != "" {
		// An access running past the end calls, so the bus decides it.
		mov(a, .C, .A)
		if r.window_mask != 0 {alu_imm(a, .And, .C, r.window_mask)}
		alu_imm(a, .Sub, .C, r.window_at)
		br_cmp_imm(a, .Geu, .C, r.window_size - (u32(1) << u32(s.w)) + 1, guarded)
		switch a.arch {
		case .X64_SysV, .X64_Win:
			x64_window(a, s)
			x64_return(a)
		case .Arm64:
			a64_window(a, s)
			a64_return(a)
		case .Wasm32:
			panic("native: wasm32")
		}
	}
	bind(a, guarded)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		// The caller's cached fields go to the state for the runtime and
		// come back after it (x64_slow_set_call).
		if a.slow_set {x64_slow_set_call(a, true)}
		if a.slow_pop {x64_stack_charge(a, a.charge_at, false)}
		x64_slow_frame(a, true)
	case .Arm64:
		a64_slow_frame(a, true)
	case .Wasm32:
		panic("native: wasm32")
	}
	if s.w >= .B64 {
		mov_imm(a, .B, s.n)
		access_call(a, s.charge, s.slow, .A, .B)
	} else if s.store {
		access_call(a, s.charge, s.slow, .A, .B)
	} else {
		access_call(a, s.charge, s.slow, .A)
		if s.wide {ext64(a, .A, s.signed)}
	}
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_slow_frame(a, false)
		if a.slow_set {x64_slow_set_call(a, false)}
		// after the cached fields come back, so the loaded value is the
		// destination's
		if s.dst > 0 {
			assert(a.slow_set, "native: a cached destination with no set")
			x64_wide_take(a, s.dst - 1, .A)
		}
		if a.slow_pop {x64_stack_charge(a, a.charge_at, true)}
		x64_return(a)
	case .Arm64:
		a64_slow_frame(a, false)
		a64_return(a)
	case .Wasm32:
		panic("native: wasm32")
	}
}

jmp :: proc(a: ^Asm, l: Label) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_jmp(a, l)
	case .Arm64:
		a64_jmp(a, l)
	case .Wasm32:
		wasm_jmp(a, l)
	}
}

// Go to l when r is zero (or, with nonzero, when it is not).
br_zero :: proc(a: ^Asm, r: Reg, l: Label, nonzero := false) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_br_zero(a, r, l, nonzero)
	case .Arm64:
		a64_br_zero(a, r, l, nonzero)
	case .Wasm32:
		wasm_br_zero(a, r, l, nonzero)
	}
}

// r += r (32 bits), then go to l when r is 0: one add and its flags, no
// test. x86-64 only.
br_double_zero :: proc(a: ^Asm, r: Reg, l: Label) {
	assert(a.arch == .X64_SysV || a.arch == .X64_Win, "native: br_double_zero is x86-64")
	x64_br_double_zero(a, r, l)
}

// Go to l when r c v.
br_cmp_imm :: proc(a: ^Asm, c: Cond, r: Reg, v: u32, l: Label) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_br_cmp_imm(a, c, r, v, l)
	case .Arm64:
		a64_br_cmp_imm(a, c, r, v, l)
	case .Wasm32:
		wasm_br_cmp_imm(a, c, r, v, l)
	}
}

// Go to l when r1 c r2 (32 bits).
br_cmp :: proc(a: ^Asm, c: Cond, r1, r2: Reg, l: Label) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_br_cmp(a, c, r1, r2, l)
	case .Arm64:
		a64_br_cmp(a, c, r1, r2, l)
	case .Wasm32:
		wasm_br_cmp(a, c, r1, r2, l)
	}
}

// Go to l when the 64-bit state field at off is below the u64 at the
// address in import `limit`.
br_state64_below :: proc(a: ^Asm, off: u32, limit: string, l: Label) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_br_state64_below(a, off, imp(a, limit), l)
	case .Arm64:
		a64_br_state64_below(a, off, imp(a, limit), l)
	case .Wasm32:
		wasm_br_state64_below(a, off, imp(a, limit), l)
	}
}

// Go to l when the 64-bit state field at off is below the one at limit.
br_state64_below_field :: proc(a: ^Asm, off, limit: u32, l: Label) {
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_br_state64_below_field(a, off, limit, l)
	case .Arm64:
		a64_br_state64_below_field(a, off, limit, l)
	case .Wasm32:
		wasm_br_state64_below_field(a, off, limit, l)
	}
}

// Go to l when the byte at the address in import `addr`, masked with the
// value of import `mask` (or with 0xff when mask is ""), is zero; with
// nonzero (x64 and arm64), when it is not.
br_byte_clear :: proc(a: ^Asm, addr, mask: string, l: Label, nonzero := false) {
	m := mask == "" ? -1 : imp(a, mask)
	switch a.arch {
	case .X64_SysV, .X64_Win:
		x64_br_byte_clear(a, imp(a, addr), m, l, nonzero)
	case .Arm64:
		a64_br_byte_clear(a, imp(a, addr), m, l, nonzero)
	case .Wasm32:
		assert(!nonzero, "native: br_byte_clear nonzero on wasm32")
		wasm_br_byte_clear(a, imp(a, addr), m, l)
	}
}

// Binary search of the sorted pcs for t: a hit goes to its label, a miss
// to miss. Small ranges compare each pc in turn.
search :: proc(a: ^Asm, pcs: []u32, labels: map[u32]Label, miss: Label) {
	LINEAR :: 4
	Range :: struct {
		lo, hi: int,
		at:     Label, // bound where the range's code starts, or -1
	}
	todo: [dynamic]Range
	defer delete(todo)
	append(&todo, Range{0, len(pcs), -1})
	for len(todo) > 0 {
		r := pop(&todo)
		if r.at >= 0 {bind(a, r.at)}
		if r.hi - r.lo <= LINEAR {
			for pc in pcs[r.lo:r.hi] {br_cmp_imm(a, .Eq, .T, pc, labels[pc])}
			jmp(a, miss)
			continue
		}
		mid := (r.lo + r.hi) / 2
		low := new_label(a)
		br_cmp_imm(a, .Ltu, .T, pcs[mid], low)
		append(&todo, Range{r.lo, mid, low}, Range{mid, r.hi, -1})
	}
}

// ---------------------------------------------------------------- output

// Resolve the jumps, place the import table after the code and return the
// code; the import slots start at the returned offset. On x86-64 the code
// moves (x64_relax): offsets taken while emitting go through code_offset.
finish :: proc(a: ^Asm) -> (code: []u8, imports_at: int) {
	if a.arch == .Wasm32 {return wasm_finish(a), 0}
	a.routines = len(a.code)
	for s, i in a.slow {
		if a.arch == .Arm64 {
			emit_slow(a, s)
		} else {
			emit_slow_entries(a, i)
		}
	}
	if len(a.shared) > 0 {emit_shared(a)}
	if len(a.sets) > 0 {x64_cache_stubs(a)}
	if a.arch != .Arm64 {x64_relax(a)}
	for len(a.code) % 16 != 0 {
		emit8(a, 0)
	}
	if a.has_mxcsr {
		// x64_mxcsr's words: after x64_relax, which leaves them unbound and
		// moves the loads' Rel32 fields with the code.
		for v, k in ([2]u32{MXCSR_RN, MXCSR_RZ}) {
			bind(a, a.mxcsr[k])
			emit32(a, v)
		}
		for len(a.code) % 16 != 0 {
			emit8(a, 0)
		}
	}
	imports_at = len(a.code)
	for _ in a.imports {
		for _ in 0 ..< 8 {
			emit8(a, 0)
		}
	}
	for f in a.jumps {
		to := a.labels[f.target]
		if to < 0 {
			fmt.panicf("native: unbound label %d", f.target)
		}
		patch(a, f, to)
	}
	for f in a.imp_refs {
		patch(a, f, imports_at + 8 * f.target)
	}
	return a.code[:], imports_at
}

@(private)
patch :: proc(a: ^Asm, f: Fixup, to: int) {
	switch f.kind {
	case .Rel32, .X64_Jmp, .X64_Jcc:
		put32(a, f.at, u32(i32(to - (f.at + 4))))
	case .Rel8:
		d := to - (f.at + 1)
		assert(d >= -128 && d <= 127, "native: short jump out of range")
		a.code[f.at] = u8(i8(d))
	case .A64_B26:
		d := (to - f.at) / 4
		if d < -(1 << 25) || d >= 1 << 25 {
			fmt.panicf("native: branch out of range (+-128 MiB) at %d to %d, code %d bytes", f.at, to, len(a.code))
		}
		put32(a, f.at, get32(a, f.at) | u32(d) & 0x3ffffff)
	case .A64_B19:
		d := (to - f.at) / 4
		assert(d >= -(1 << 18) && d < 1 << 18, "native: branch out of range")
		put32(a, f.at, get32(a, f.at) | (u32(d) & 0x7ffff) << 5)
	case .A64_Adrp:
		// adrp at f.at, then an ldr whose 12-bit offset is in 8-byte units.
		pages := (to >> 12) - (f.at >> 12)
		assert(pages >= -(1 << 20) && pages < 1 << 20, "native: import out of range")
		p := u32(pages)
		put32(a, f.at, get32(a, f.at) | (p & 3) << 29 | (p >> 2 & 0x7ffff) << 5)
		put32(a, f.at + 4, get32(a, f.at + 4) | u32(to & 0xfff) / 8 << 10)
	}
}
