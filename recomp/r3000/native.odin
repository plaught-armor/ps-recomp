// Native code for lowered functions: the steps emit.odin renders as Odin
// source, as machine code (options native_arch, native_out). Both run the
// same instructions in the same order, so a game can switch between them
// and compare.
//
// Runtime procedures and variables are imports by name; psx/native
// lists them. A patch condition must name a bool variable there.
package r3000

import "base:runtime"
import "ps:core/coldsort"
import "../mips"
import "../native"

// Field offsets in cpu.Cpu; the loader checks them.
@(private = "file")
HI :: 128
@(private = "file")
LO :: 132
@(private = "file")
CYCLES :: 136

// A store calls cpu.sw (and the rest) while memory tracing watches or the
// cache is isolated (status bit 16, byte 2 bit 0 of cpu.cop0.sr).
@(private = "file", rodata)
RAM_GUARDS := [?]native.Guard{{"trace.watching", 0xff}, {"cpu.sr_isolate", 0x01}}

// RAM pages (psx/cpu/bus.odin RAM_PAGE_SHIFT).
PAGE_SHIFT :: 12

// PS1 main RAM as the bus decodes it (psx/cpu/bus.odin in_ram): 2 MiB
// mirrored below physical 0x800000. A store into a page armed for a
// checkpoint calls, so the runtime saves the page. The 1K scratchpad is
// the window, at 0x1f800000 and 0x9f800000 only, as the bus has it
// (SCRATCH_MASK); kseg1 and kseg2 go to the bus.
native_ram :: proc() -> native.Ram {
	return {
		base = "cpu.ram",
		outside = 0x1f800000,
		size = 2 * 1024 * 1024,
		pages = "cpu.ram_armed",
		page_shift = PAGE_SHIFT,
		guards = RAM_GUARDS[:],
		window = "cpu.scratch",
		window_mask = 0x7fffffff,
		window_at = 0x1f800000,
		window_size = 1024,
	}
}

// The guest registers native code keeps in host registers (state offset
// 4 * n): the most used in the code it was tuned on, v0, v1, a0 and s0.
@(rodata)
NATIVE_CACHED := [?]u32{4 * 2, 4 * 3, 4 * 4, 4 * 16}

// The runtime procedures native code calls, as wasm32 calls them: the
// count of their i32 arguments and whether they return one. psx/native's
// imports gives their types; tests/wasm_sigs checks they agree.
R3000_SIGS := [?]native.Sig {
	{"cpu.lb", 1, true},
	{"cpu.lh", 1, true},
	{"cpu.lw", 1, true},
	{"cpu.lbu", 1, true},
	{"cpu.lhu", 1, true},
	{"cpu.sb", 2, false},
	{"cpu.sh", 2, false},
	{"cpu.sw", 2, false},
	{"cpu.lwl", 2, true},
	{"cpu.lwr", 2, true},
	{"cpu.swl", 2, false},
	{"cpu.swr", 2, false},
	{"cpu.lw_u", 1, true},
	{"cpu.sw_u", 2, false},
	{"cpu.syscall", 1, false},
	{"cpu.brk", 2, false},
	{"cpu.mtc0", 2, false},
	{"cpu.rfe", 0, false},
	{"cpu.bad_insn", 2, false},
	{"cpu.call", 1, false},
	{"cpu.tail_call", 3, true},
	{"cpu.return_link", 2, true},
	{"cpu.call_back", 1, true},
	{"cpu.jump_unknown", 2, false},
	{"cpu.trace_block", 1, false},
	{"gte.gte_read", 1, true},
	{"gte.gte_write", 2, false},
	{"gte.gte_cmd", 1, false},
	{"gte.cmd_rtps", 1, false},
	{"gte.cmd_rtpt", 1, false},
	{"gte.cmd_mvmva", 1, false},
	{"io.run_events", 0, false},
	{"io.run_events_at", 1, false},
}

// An Asm for R3000 native code (a disc's, learned runs', mods'): native_ram's
// RAM, NATIVE_CACHED's registers, and on wasm32 the calls by R3000_SIGS.
native_asm :: proc(arch: native.Arch) -> native.Asm {
	a := native.make_asm(arch, native_ram(), NATIVE_CACHED[:])
	a.sigs = R3000_SIGS[:]
	a.ctx_only = true // the core calls a function as a Func_Proc
	return a
}

@(private = "file")
get :: proc(a: ^native.Asm, dst: native.Reg, n: u32) {
	if n == 0 {
		native.mov_imm(a, dst, 0)
	} else {
		native.state_load(a, dst, 4 * n)
	}
}

@(private = "file")
set :: proc(a: ^native.Asm, n: u32, src: native.Reg) {
	if n != 0 {
		native.state_store(a, 4 * n, src)
	}
}

// A = the address operand of load or store i.
@(private = "file")
address :: proc(a: ^native.Asm, i: Insn) {
	off := u32(sx16(i.imm))
	if i.rs == 0 {
		native.mov_imm(a, .A, off)
		return
	}
	native.state_load(a, .A, 4 * i.rs)
	if off != 0 {
		native.alu_imm(a, .Add, .A, off)
	}
}

// The events check of code that goes on at pc, or with reg at the one in T.
// A wasm32 build's gives that pc to the runtime: a state is taken there
// (psx/state.odin) though the code's own frames cannot be kept.
@(private = "file")
events :: proc(a: ^native.Asm, pc: u32, reg := false) {
	skip := native.new_label(a)
	native.br_state64_below(a, CYCLES, "cpu.next_event", skip)
	if a.arch == .Wasm32 {
		if reg {native.mov(a, .A, .T)} else {native.mov_imm(a, .A, pc)}
		native.call(a, "io.run_events_at", .A)
	} else {
		native.call(a, "io.run_events")
	}
	native.bind(a, skip)
}

@(private = "file")
call_imm :: proc(a: ^native.Asm, name: string, v: u32) {
	native.mov_imm(a, .A, v)
	native.call(a, name, .A)
}

// Field offsets in gte.Gte, through import gte.state; the loader checks
// them. V0-V2 are 6 bytes apart (xy, then z at 4).
@(private = "file")
GTE_RGBC :: 18
@(private = "file")
GTE_OTZ :: 22
@(private = "file")
GTE_IR :: 24
@(private = "file")
GTE_SXY :: 40
@(private = "file")
GTE_SZ :: 64
@(private = "file")
GTE_RGB :: 80
@(private = "file")
GTE_RES1 :: 92
@(private = "file")
GTE_MAC :: 96
@(private = "file")
GTE_LZCS :: 112
@(private = "file")
GTE_LZCR :: 116
@(private = "file")
GTE_ZSF3 :: 284
@(private = "file")
GTE_ZSF4 :: 288
@(private = "file")
GTE_FLAG :: 292

// Where control register r, 32-62, is in gte.Gte, and how it maps: a
// matrix field pair (16 bits each in the register), a field written as 16
// bits masked (H) or sign-extended, or a word.
@(private = "file")
Ctrl :: struct {
	off:  u32,
	kind: enum u8 {
		Word,
		Pair,
		Half, // H: written masked, read sign-extended
		Short, // a matrix's last field, DQA, ZSF3, ZSF4: written sign-extended
	},
}

@(private = "file")
gte_ctrl :: proc(r: u32) -> Ctrl {
	switch r {
	case 32 ..= 55:
		// RT, LLM and LCM at 120, 156 and 192, five registers each; TR,
		// BK and FC at 228, 240 and 252, three each.
		n := (r - 32) / 8
		k := (r - 32) % 8
		if k < 5 {return {120 + 36 * n + 8 * k, .Pair if k < 4 else .Short}}
		return {228 + 12 * n + 4 * (k - 5), .Word}
	case 58:
		return {272, .Half}
	case 59, 61, 62:
		return {264 + 4 * (r - 56), .Short}
	}
	return {264 + 4 * (r - 56), .Word} // OFX, OFY, DQB
}

// The proc for GTE command w but NCLIP, AVSZ3, AVSZ4 and MVMVA: RTPS and RTPT their own,
// as in the Odin output; the rest gte.gte_cmd.
@(private = "file")
gte_cmd_proc :: proc(w: u32) -> string {
	switch w & 0x3f {
	case 0x01:
		return "gte.cmd_rtps"
	case 0x30:
		return "gte.cmd_rtpt"
	}
	return "gte.gte_cmd"
}

// NCLIP, as gte.gte_cmd: MAC0 = SX0*SY1 + SX1*SY2 + SX2*SY0 - SX0*SY2 -
// SX1*SY0 - SX2*SY1, summed in 64 bits; FLAG = 0, or bit 16 for a sum above
// i32 (bit 15 below) with bit 31. Loses A, B and C.
@(private = "file")
nclip :: proc(a: ^native.Asm) {
	Term :: struct {
		x, y: u32, // SXY entries: SX of x times SY of y
		op:   native.Mac,
	}
	TERMS :: [6]Term{{0, 1, .Set}, {1, 2, .Add}, {2, 0, .Add}, {0, 2, .Sub}, {1, 0, .Sub}, {2, 1, .Sub}}
	for t in TERMS {
		native.imp_load(a, .B, "gte.state", GTE_SXY + 8 * t.x)
		native.imp_load(a, .C, "gte.state", GTE_SXY + 8 * t.y + 4)
		native.mac64(a, t.op, .B, .C)
	}
	native.mac64_split(a, .B)
	native.imp_store(a, "gte.state", .A, GTE_MAC)
	// The sum fits i32 when its high half is the low half's sign.
	store := native.new_label(a)
	native.mov(a, .C, .A)
	native.alu_imm(a, .Sar, .C, 31)
	native.alu(a, .Xor, .C, .B)
	native.mov_imm(a, .A, 0)
	native.br_zero(a, .C, store)
	native.mov_imm(a, .A, 0x80010000)
	native.br_cmp_imm(a, .Ge, .B, 0, store)
	native.mov_imm(a, .A, 0x80008000)
	native.bind(a, store)
	native.imp_store(a, "gte.state", .A, GTE_FLAG)
}

// FLAG |= bit. Loses C.
@(private = "file")
gte_flag :: proc(a: ^native.Asm, bit: u32) {
	native.imp_load(a, .C, "gte.state", GTE_FLAG)
	native.alu_imm(a, .Or, .C, bit)
	native.imp_store(a, "gte.state", .C, GTE_FLAG)
}

// MAC i's sum in A checked and wrapped to 44 bits, as gte.check_mac: FLAG
// bit 31 - i for a sum above, 28 - i below. Loses B and C.
@(private = "file")
mac_check :: proc(a: ^native.Asm, i: u32) {
	done, below := native.new_label(a), native.new_label(a)
	native.mac64_wrap(a, 44, .B)
	native.br_zero(a, .B, done)
	native.br_cmp_imm(a, .Lt, .B, 0, below)
	gte_flag(a, 1 << (31 - i))
	native.jmp(a, done)
	native.bind(a, below)
	gte_flag(a, 1 << (28 - i))
	native.bind(a, done)
}

// A = the checked sum in A shifted right by shift, its low 32 bits: MAC i
// as gte.set_mac takes it. Loses B and C.
@(private = "file")
mac_value :: proc(a: ^native.Asm, shift: u32) {
	native.mac64_split(a, .B)
	if shift != 0 {
		native.alu_imm(a, .Shr, .A, shift)
		native.alu_imm(a, .Shl, .B, 32 - shift)
		native.alu(a, .Or, .A, .B)
	}
}

// IR i's value from MAC i in A, as gte.set_ir: held to 0 (lm) or -0x8000,
// and to 0x7fff, with FLAG bit 25 - i; stored only when store. Loses C.
@(private = "file")
ir_set :: proc(a: ^native.Asm, i: u32, lm, store: bool) {
	lo: u32 = 0 if lm else 0xffff8000
	done, held, low := native.new_label(a), native.new_label(a), native.new_label(a)
	native.br_cmp_imm(a, .Lt, .A, lo, low)
	native.br_cmp_imm(a, .Le, .A, 0x7fff, done)
	native.mov_imm(a, .A, 0x7fff)
	native.jmp(a, held)
	native.bind(a, low)
	native.mov_imm(a, .A, lo)
	native.bind(a, held)
	gte_flag(a, 1 << (25 - i))
	native.bind(a, done)
	if store {native.imp_store(a, "gte.state", .A, GTE_IR + 4 * i)}
}

// MVMVA for command word w, as gte.cmd_mvmva, its fields fixed: MAC1-3 =
// M * V + (T << 12), each sum checked after every addition, then IR1-3
// from MAC (saturated), FLAG from 0. M is RT, LLM, LCM or (mx 3) a garbage
// matrix of R << 4, IR0 and RT entries; V is V0-V2 or IR1-3; T is TR, BK,
// none, or FC as hardware gets it wrong (cv 2: the FC term with the first
// column, its IR saturated unlimited, then the other two columns alone).
// The rows' MAC go out first and IR after, as V may be IR. Loses A, B and C.
@(private = "file")
mvmva :: proc(a: ^native.Asm, w: u32) {
	GTE_RT :: 120
	GTE_TR :: 228
	MATRIX :: [4]u32{GTE_RT, GTE_RT + 36, GTE_RT + 72, 0}
	TRANS :: [4]u32{GTE_TR, GTE_TR + 12, GTE_TR + 24, 0}
	mx, v, cv := (w >> 17) & 3, (w >> 15) & 3, (w >> 13) & 3
	shift: u32 = ((w >> 19) & 1) * 12
	lm := (w >> 10) & 1 != 0
	matrices, trans := MATRIX, TRANS
	// B = M[row][col].
	entry :: proc(a: ^native.Asm, base, mx, row, col: u32) {
		switch {
		case mx != 3:
			native.imp_load(a, .B, "gte.state", base + 12 * row + 4 * col)
		case row == 0 && col < 2:
			// R << 4, negated in the first column
			native.imp_load(a, .B, "gte.state", GTE_RGBC, .B16)
			native.alu_imm(a, .And, .B, 0xff)
			native.alu_imm(a, .Shl, .B, 4)
			if col == 0 {
				native.mov_imm(a, .C, 0)
				native.alu(a, .Sub, .C, .B)
				native.mov(a, .B, .C)
			}
		case row == 0:
			native.imp_load(a, .B, "gte.state", GTE_IR)
		case:
			// RT13 along row 1, RT22 along row 2
			native.imp_load(a, .B, "gte.state", GTE_RT + 8 if row == 1 else GTE_RT + 16)
		}
	}
	// C = V[col].
	vec :: proc(a: ^native.Asm, v, col: u32) {
		if v == 3 {
			native.imp_load(a, .C, "gte.state", GTE_IR + 4 * (col + 1))
		} else {
			native.imp_load(a, .C, "gte.state", 6 * v + 2 * col, .B16, true)
		}
	}
	// A = T[row] << 12 (t not 0) plus M[row][col] * V[col] for col in from
	// ..< to, checked after each addition; with whole, a full row as
	// gte.mac_sum, its first term checked even without T.
	sum :: proc(a: ^native.Asm, base, mx, v, row, t, from, to: u32, whole: bool) {
		if t != 0 {
			native.imp_load(a, .B, "gte.state", t + 4 * row)
			native.mov_imm(a, .C, 0x1000)
			native.mac64(a, .Set, .B, .C)
		}
		for col in from ..< to {
			entry(a, base, mx, row, col)
			vec(a, v, col)
			native.mac64(a, .Set if t == 0 && col == from else .Add, .B, .C)
			if whole || t != 0 || col != from {mac_check(a, row + 1)}
		}
	}
	native.mov_imm(a, .A, 0)
	native.imp_store(a, "gte.state", .A, GTE_FLAG)
	for row in u32(0) ..< 3 {
		if cv == 2 {
			sum(a, matrices[mx], mx, v, row, trans[cv], 0, 1, false)
			mac_value(a, shift)
			ir_set(a, row + 1, false, false)
			sum(a, matrices[mx], mx, v, row, 0, 1, 3, false)
		} else {
			sum(a, matrices[mx], mx, v, row, trans[cv], 0, 3, true)
		}
		mac_value(a, shift)
		native.imp_store(a, "gte.state", .A, GTE_MAC + 4 * (row + 1))
	}
	for row in u32(1) ..= 3 {
		native.imp_load(a, .A, "gte.state", GTE_MAC + 4 * row)
		ir_set(a, row, lm, true)
	}
	// FLAG bit 31 for any error bit, as gte.flag_sum.
	done := native.new_label(a)
	native.imp_load(a, .C, "gte.state", GTE_FLAG)
	native.mov(a, .B, .C)
	native.alu_imm(a, .And, .B, 0x7f87e000)
	native.br_zero(a, .B, done)
	native.alu_imm(a, .Or, .C, 0x80000000)
	native.imp_store(a, "gte.state", .C, GTE_FLAG)
	native.bind(a, done)
}

// AVSZ3 (SZ1-3, scale ZSF3) or AVSZ4 (SZ0-3, ZSF4), as gte.gte_cmd: MAC0 =
// the scale times the sum (SZ unsigned, the scale signed), in 64 bits; OTZ = MAC0 >> 12 held to 0-0xffff.
// FLAG = bit 16 for a sum above i32 (bit 15 below), bit 18 for OTZ held,
// with bit 31 for either. Loses A, B and C.
@(private = "file")
avsz :: proc(a: ^native.Asm, scale: u32, first: u32) {
	native.imp_load(a, .B, "gte.state", scale)
	for k in first ..< 4 {
		native.imp_load(a, .C, "gte.state", GTE_SZ + 4 * k)
		native.mac64(a, .Set if k == first else .Add, .B, .C)
	}
	native.mac64_split(a, .B)
	// SZ is unsigned: the scale << 32 more for each with bit 31 set.
	for k in first ..< 4 {
		next := native.new_label(a)
		native.imp_load(a, .C, "gte.state", GTE_SZ + 4 * k)
		native.br_cmp_imm(a, .Ge, .C, 0, next)
		native.imp_load(a, .C, "gte.state", scale)
		native.alu(a, .Add, .B, .C)
		native.bind(a, next)
	}
	native.imp_store(a, "gte.state", .A, GTE_MAC)
	// The sum fits i32 when its high half is the low half's sign.
	fits, otz, held, store := native.new_label(a), native.new_label(a), native.new_label(a), native.new_label(a)
	native.mov(a, .C, .A)
	native.alu_imm(a, .Sar, .C, 31)
	native.alu(a, .Xor, .C, .B)
	native.br_zero(a, .C, fits)
	native.mov_imm(a, .C, 0x80010000)
	native.br_cmp_imm(a, .Ge, .B, 0, otz)
	native.mov_imm(a, .C, 0x80008000)
	native.jmp(a, otz)
	native.bind(a, fits)
	native.mov_imm(a, .C, 0)
	native.bind(a, otz)
	// Below 0 holds at 0; at 1 << 28 or above, at 0xffff.
	low := native.new_label(a)
	native.br_cmp_imm(a, .Lt, .B, 0, low)
	native.br_zero(a, .B, held, true)
	native.br_cmp_imm(a, .Geu, .A, 0x10000000, held)
	native.alu_imm(a, .Shr, .A, 12)
	native.jmp(a, store)
	native.bind(a, low)
	native.mov_imm(a, .A, 0)
	native.alu_imm(a, .Or, .C, 0x80040000)
	native.jmp(a, store)
	native.bind(a, held)
	native.mov_imm(a, .A, 0xffff)
	native.alu_imm(a, .Or, .C, 0x80040000)
	native.bind(a, store)
	native.imp_store(a, "gte.state", .A, GTE_OTZ, .B16)
	native.imp_store(a, "gte.state", .C, GTE_FLAG)
}

// A = GTE register r (control registers as 32-63), as gte.gte_read: a
// field load, or for IRGB and ORGB the IR1-3 packed. Loses B and C.
@(private = "file")
gte_get :: proc(a: ^native.Asm, r: u32) {
	switch r {
	case 0, 2, 4:
		native.imp_load(a, .A, "gte.state", 6 * (r / 2))
	case 1, 3, 5:
		native.imp_load(a, .A, "gte.state", 6 * (r / 2) + 4, .B16, true)
	case 6:
		native.imp_load(a, .A, "gte.state", GTE_RGBC)
	case 7:
		native.imp_load(a, .A, "gte.state", GTE_OTZ, .B16)
	case 8 ..= 11:
		native.imp_load(a, .A, "gte.state", GTE_IR + 4 * (r - 8))
	case 12 ..= 15:
		// SXY2 for SXYP. The low 16 bits of x and of y, packed.
		pair_get(a, GTE_SXY + 8 * (min(r, 14) - 12))
	case 16 ..= 19:
		native.imp_load(a, .A, "gte.state", GTE_SZ + 4 * (r - 16))
	case 20 ..= 22:
		native.imp_load(a, .A, "gte.state", GTE_RGB + 4 * (r - 20))
	case 23:
		native.imp_load(a, .A, "gte.state", GTE_RES1)
	case 24 ..= 27:
		native.imp_load(a, .A, "gte.state", GTE_MAC + 4 * (r - 24))
	case 28, 29:
		// IR1-3, each >> 7 and held to 0-31, five bits apiece.
		native.mov_imm(a, .A, 0)
		for k in u32(0) ..< 3 {
			low, done := native.new_label(a), native.new_label(a)
			native.imp_load(a, .C, "gte.state", GTE_IR + 4 * (k + 1))
			native.alu_imm(a, .Sar, .C, 7)
			native.br_cmp_imm(a, .Ge, .C, 0, low)
			native.mov_imm(a, .C, 0)
			native.bind(a, low)
			native.br_cmp_imm(a, .Le, .C, 0x1f, done)
			native.mov_imm(a, .C, 0x1f)
			native.bind(a, done)
			if k > 0 {native.alu_imm(a, .Shl, .C, 5 * k)}
			native.alu(a, .Or, .A, .C)
		}
	case 30:
		native.imp_load(a, .A, "gte.state", GTE_LZCS)
	case 31:
		native.imp_load(a, .A, "gte.state", GTE_LZCR)
	case 63:
		native.imp_load(a, .A, "gte.state", GTE_FLAG)
	case:
		c := gte_ctrl(r)
		switch c.kind {
		case .Pair:
			pair_get(a, c.off)
		case .Half:
			native.imp_load(a, .A, "gte.state", c.off, .B16, true)
		case .Word, .Short:
			native.imp_load(a, .A, "gte.state", c.off)
		}
	}
}

// A = the low 16 bits of the i32 fields at off and off + 4, packed.
@(private = "file")
pair_get :: proc(a: ^native.Asm, off: u32) {
	native.imp_load(a, .A, "gte.state", off)
	native.alu_imm(a, .And, .A, 0xffff)
	native.imp_load(a, .C, "gte.state", off + 4)
	native.alu_imm(a, .Shl, .C, 16)
	native.alu(a, .Or, .A, .C)
}

// The i32 fields at off and off + 4 = the sign-extended low and high 16
// bits of v. Loses v and C.
@(private = "file")
pair_put :: proc(a: ^native.Asm, off: u32, v: native.Reg) {
	native.mov(a, .C, v)
	native.alu_imm(a, .Shl, .C, 16)
	native.alu_imm(a, .Sar, .C, 16)
	native.imp_store(a, "gte.state", .C, off)
	native.alu_imm(a, .Sar, v, 16)
	native.imp_store(a, "gte.state", v, off + 4)
}

// GTE register r = v (A or B), as gte.gte_write: field stores, SXYP's push
// of the FIFO and LZCS's count among them. A rotation or translation
// register calls gte.gte_write while gte.gte_matrix_filter is set. Loses A,
// B and C.
@(private = "file")
gte_put :: proc(a: ^native.Asm, r: u32, v: native.Reg) {
	switch r {
	case 0, 2, 4:
		native.imp_store(a, "gte.state", v, 6 * (r / 2))
	case 1, 3, 5:
		native.imp_store(a, "gte.state", v, 6 * (r / 2) + 4, .B16)
	case 6:
		native.imp_store(a, "gte.state", v, GTE_RGBC)
	case 7:
		native.imp_store(a, "gte.state", v, GTE_OTZ, .B16)
	case 8 ..= 11:
		native.alu_imm(a, .Shl, v, 16)
		native.alu_imm(a, .Sar, v, 16)
		native.imp_store(a, "gte.state", v, GTE_IR + 4 * (r - 8))
	case 12 ..= 14:
		// x and y, each the sign-extended 16 bits.
		pair_put(a, GTE_SXY + 8 * (r - 12), v)
	case 15:
		// SXY0 = SXY1, SXY1 = SXY2, then SXY2 as for 14.
		for off in u32(0) ..< 4 {
			native.imp_load(a, .C, "gte.state", GTE_SXY + 4 * off + 8)
			native.imp_store(a, "gte.state", .C, GTE_SXY + 4 * off)
		}
		pair_put(a, GTE_SXY + 16, v)
	case 16 ..= 19:
		native.alu_imm(a, .And, v, 0xffff)
		native.imp_store(a, "gte.state", v, GTE_SZ + 4 * (r - 16))
	case 20 ..= 22:
		native.imp_store(a, "gte.state", v, GTE_RGB + 4 * (r - 20))
	case 23:
		native.imp_store(a, "gte.state", v, GTE_RES1)
	case 24 ..= 27:
		native.imp_store(a, "gte.state", v, GTE_MAC + 4 * (r - 24))
	case 28:
		// IR1-3 = five bits apiece << 7.
		for k in u32(0) ..< 3 {
			native.mov(a, .C, v)
			if k > 0 {native.alu_imm(a, .Shr, .C, 5 * k)}
			native.alu_imm(a, .And, .C, 0x1f)
			native.alu_imm(a, .Shl, .C, 7)
			native.imp_store(a, "gte.state", .C, GTE_IR + 4 * (k + 1))
		}
	case 29, 31:
	// read-only
	case 30:
		// LZCR: the leading bits equal to the sign bit.
		native.imp_store(a, "gte.state", v, GTE_LZCS)
		native.mov(a, .C, v)
		native.alu_imm(a, .Sar, .C, 31)
		native.alu(a, .Xor, .C, v)
		native.clz(a, .C)
		native.imp_store(a, "gte.state", .C, GTE_LZCR)
	case 63:
		// Bit 31 is set when any of bits 13-18 and 23-30 is.
		store := native.new_label(a)
		native.alu_imm(a, .And, v, 0x7ffff000)
		native.mov(a, .C, v)
		native.alu_imm(a, .And, .C, 0x7f87e000)
		native.br_zero(a, .C, store)
		native.alu_imm(a, .Or, v, 0x80000000)
		native.bind(a, store)
		native.imp_store(a, "gte.state", v, GTE_FLAG)
	case:
		done := native.new_label(a)
		if r <= 39 {
			// The filter's address, both halves, is not zero: the call.
			other: native.Reg = .A if v == .B else .B
			inline := native.new_label(a)
			native.imp_load(a, .C, "gte.matrix_filter")
			native.imp_load(a, other, "gte.matrix_filter", 4)
			native.alu(a, .Or, .C, other)
			native.br_zero(a, .C, inline)
			if v != .B {native.mov(a, .B, v)}
			native.mov_imm(a, .A, r)
			native.call(a, "gte.gte_write", .A, .B)
			native.jmp(a, done)
			native.bind(a, inline)
		}
		c := gte_ctrl(r)
		switch c.kind {
		case .Pair:
			pair_put(a, c.off, v)
		case .Half:
			native.alu_imm(a, .And, v, 0xffff)
			native.imp_store(a, "gte.state", v, c.off)
		case .Short:
			native.alu_imm(a, .Shl, v, 16)
			native.alu_imm(a, .Sar, v, 16)
			native.imp_store(a, "gte.state", v, c.off)
		case .Word:
			native.imp_store(a, "gte.state", v, c.off)
		}
		native.bind(a, done)
	}
}

@(private = "file")
bad :: proc(a: ^native.Asm, i: Insn) {
	native.mov_imm(a, .A, i.pc)
	native.mov_imm(a, .B, i.w)
	native.call(a, "cpu.bad_insn", .A, .B)
}

// The word at A of a fused lwl/lwr or swl/swr pair (store: the value in B),
// which need not be aligned: in place when the word is inside one RAM page,
// as cpu.lw_u and cpu.sw_u do it, else by calling them. One page keeps it
// below the end of RAM and under the store's page check.
@(private = "file")
word_u :: proc(a: ^native.Asm, store: bool) {
	slow := "cpu.sw_u" if store else "cpu.lw_u"
	split, done := native.new_label(a), native.new_label(a)
	native.mov(a, .C, .A)
	native.alu_imm(a, .And, .C, (1 << PAGE_SHIFT) - 1)
	native.br_cmp_imm(a, .Geu, .C, (1 << PAGE_SHIFT) - 3, split)
	if store {
		native.store(a, .B32, slow)
	} else {
		native.load(a, .B32, false, slow)
	}
	native.jmp(a, done)
	native.bind(a, split)
	if store {
		native.access_call(a, a.charge, slow, .A, .B)
	} else {
		native.access_call(a, a.charge, slow, .A)
	}
	native.bind(a, done)
}

// A lone lwl, lwr, swl or swr, as cpu.lwl and the others do it: the aligned
// word through the lw path, the bytes merged, a store's word back through
// the sw path. With s the byte offset times 8 for lwr and swr, and 3 less
// the byte offset times 8 for lwl and swl, the bytes kept are
// ~(~0 << s) and the merged part is w << s for lwl and v << s for swr; lwr
// and swl shift right. A load's word ends in A. The address is made again
// after the load, which loses B and C: T and LD may be live, and the load
// has not changed rs.
@(private = "file")
word_part :: proc(a: ^native.Asm, i: Insn) {
	store := is_store_op(i.op)
	shift: native.Alu = .Shl if i.op == 0x22 || i.op == 0x2e else .Shr
	address(a, i)
	native.alu_imm(a, .And, .A, ~u32(3))
	native.load(a, .B32, false, "cpu.lw")
	native.mov(a, .B, .A)
	address(a, i)
	native.alu_imm(a, .And, .A, 3)
	if i.op == 0x22 || i.op == 0x2a {native.alu_imm(a, .Xor, .A, 3)}
	native.alu_imm(a, .Shl, .A, 3)
	if !store {native.alu(a, shift, .B, .A)}
	native.mov_imm(a, .C, 0xffffffff)
	native.alu(a, shift, .C, .A)
	native.not(a, .C)
	if store {
		native.alu(a, .And, .B, .C)
		get(a, .C, i.rt)
		native.alu(a, shift, .C, .A)
		native.alu(a, .Or, .B, .C)
		address(a, i)
		native.alu_imm(a, .And, .A, ~u32(3))
		native.store(a, .B32, "cpu.sw")
	} else {
		get(a, .A, i.rt)
		native.alu(a, .And, .A, .C)
		native.alu(a, .Or, .A, .B)
	}
}

// The instruction's result is in A: to its register, or to LD for a load
// whose slot instruction must still see the old value.
@(private = "file")
result :: proc(a: ^native.Asm, n: u32, ld: bool) {
	if ld {
		native.mov(a, .LD, .A)
	} else {
		set(a, n, .A)
	}
}

// Code for a non-control-transfer instruction, as emit_op; false for one
// that is not an instruction (emit_op's cpu.bad_insn).
@(private = "file")
op :: proc(a: ^native.Asm, i: Insn, ld := false) -> bool {
	SHIFT :: [8]native.Alu{0 = .Shl, 2 = .Shr, 3 = .Sar, 4 = .Shl, 6 = .Shr, 7 = .Sar}
	op, rs, rt, rd := i.op, i.rs, i.rt, i.rd
	switch {
	case op == 0:
		switch i.fn {
		case 0, 2, 3:
			if rd == 0 {return true}
			shift := SHIFT
			get(a, .A, rt)
			if i.sa != 0 {native.alu_imm(a, shift[i.fn], .A, i.sa)}
			result(a, rd, ld)
		case 4, 6, 7:
			if rd == 0 {return true}
			shift := SHIFT
			get(a, .A, rt)
			get(a, .B, rs)
			native.alu(a, shift[i.fn], .A, .B)
			result(a, rd, ld)
		case 16, 18:
			if rd == 0 {return true}
			native.state_load(a, .A, HI if i.fn == 16 else LO)
			result(a, rd, ld)
		case 17, 19:
			get(a, .A, rs)
			native.state_store(a, HI if i.fn == 17 else LO, .A)
		case 24, 25:
			get(a, .A, rs)
			get(a, .B, rt)
			native.mul_wide(a, i.fn == 24, LO, HI, .A, .B)
		case 26, 27:
			get(a, .A, rs)
			get(a, .B, rt)
			native.divide(a, i.fn == 26, LO, HI)
		case 32, 33, 34, 35, 36, 37, 38, 39, 42, 43:
			if rd == 0 {return true}
			get(a, .A, rs)
			get(a, .B, rt)
			switch i.fn {
			case 32, 33:
				native.alu(a, .Add, .A, .B)
			case 34, 35:
				native.alu(a, .Sub, .A, .B)
			case 36:
				native.alu(a, .And, .A, .B)
			case 37:
				native.alu(a, .Or, .A, .B)
			case 38:
				native.alu(a, .Xor, .A, .B)
			case 39:
				native.alu(a, .Or, .A, .B)
				native.not(a, .A)
			case 42:
				native.set_cond(a, .Lt, .A, .B)
			case 43:
				native.set_cond(a, .Ltu, .A, .B)
			}
			result(a, rd, ld)
		case 12:
			native.mov_imm(a, .A, i.pc)
			native.access_call(a, a.charge, "cpu.syscall", .A)
		case 13:
			native.mov_imm(a, .A, i.pc)
			native.mov_imm(a, .B, i.w >> 6 & 0xfffff)
			native.call(a, "cpu.brk", .A, .B)
		case:
			return false
		}
	case op >= 8 && op <= 15:
		if rt == 0 {return true}
		if op == 15 {
			native.mov_imm(a, .A, i.imm << 16)
			result(a, rt, ld)
			return true
		}
		get(a, .A, rs)
		simm := u32(sx16(i.imm))
		switch op {
		case 8, 9:
			if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		case 10:
			native.set_cond_imm(a, .Lt, .A, simm)
		case 11:
			native.set_cond_imm(a, .Ltu, .A, simm)
		case 12:
			native.alu_imm(a, .And, .A, i.imm)
		case 13:
			native.alu_imm(a, .Or, .A, i.imm)
		case 14:
			native.alu_imm(a, .Xor, .A, i.imm)
		}
		result(a, rt, ld)
	case op == 16:
		switch {
		case rs == 0:
			// As cpu.mfc0: SR, Cause and EPC, PRId 2, the rest 0.
			switch rd {
			case 12 ..= 14:
				native.imp_load(a, .A, "cpu.cop0", 4 * (rd - 12))
			case 15:
				native.mov_imm(a, .A, 2)
			case:
				native.mov_imm(a, .A, 0)
			}
			result(a, rt, ld)
		case rs == 4:
			native.mov_imm(a, .A, rd)
			get(a, .B, rt)
			native.access_call(a, a.charge, "cpu.mtc0", .A, .B)
		case rs == 16 && i.fn == 16:
			native.call(a, "cpu.rfe")
		case:
			return false
		}
	case op == 18:
		switch {
		case rs == 0 || rs == 2:
			gte_get(a, rd if rs == 0 else rd + 32)
			result(a, rt, ld)
		case rs == 4 || rs == 6:
			get(a, .B, rt)
			gte_put(a, rd if rs == 4 else rd + 32, .B)
		case rs & 16 != 0 && i.w & 0x3f == 0x06:
			nclip(a)
		case rs & 16 != 0 && i.w & 0x3f == 0x2d:
			avsz(a, GTE_ZSF3, 1)
		case rs & 16 != 0 && i.w & 0x3f == 0x2e:
			avsz(a, GTE_ZSF4, 0)
		case rs & 16 != 0 && i.w & 0x3f == 0x12:
			mvmva(a, i.w)
		case rs & 16 != 0:
			call_imm(a, gte_cmd_proc(i.w), i.w & 0x1ffffff)
		case:
			return false
		}
	case is_load_op(op):
		LOADS :: [7]string{"cpu.lb", "cpu.lh", "", "cpu.lw", "cpu.lbu", "cpu.lhu", ""}
		WIDTHS :: [7]native.Width{.B8, .B16, .B32, .B32, .B8, .B16, .B32}
		loads, widths := LOADS, WIDTHS
		if op == 0x22 || op == 0x26 {
			if i.pair {
				address(a, i)
				word_u(a, false)
			} else {
				word_part(a, i)
			}
		} else {
			address(a, i)
			native.load(a, widths[op - 0x20], op < 0x24, loads[op - 0x20])
		}
		result(a, rt, ld)
	case is_store_op(op):
		if (op == 0x2a || op == 0x2e) && !i.pair {
			word_part(a, i)
			return true
		}
		address(a, i)
		get(a, .B, rt)
		switch op {
		case 0x28:
			native.store(a, .B8, "cpu.sb")
		case 0x29:
			native.store(a, .B16, "cpu.sh")
		case 0x2b:
			native.store(a, .B32, "cpu.sw")
		case:
			word_u(a, true)
		}
	case op == 0x32:
		address(a, i)
		native.load(a, .B32, false, "cpu.lw")
		gte_put(a, rt, .A)
	case op == 0x3a:
		gte_get(a, rt)
		native.mov(a, .B, .A)
		address(a, i)
		native.store(a, .B32, "cpu.sw")
	case:
		return false
	}
	return true
}

// T = the condition of branch i, 1 or 0.
@(private = "file")
branch_cond :: proc(a: ^native.Asm, i: Insn) {
	if branch_always(i) {
		native.mov_imm(a, .T, 1)
		return
	}
	get(a, .T, i.rs)
	switch i.op {
	case 4, 5:
		get(a, .B, i.rt)
		native.set_cond(a, .Eq if i.op == 4 else .Ne, .T, .B)
	case 6:
		native.set_cond_imm(a, .Le, .T, 0)
	case 7:
		native.set_cond_imm(a, .Gt, .T, 0)
	case:
		// REGIMM
		native.set_cond_imm(a, .Ge if i.rt & 1 != 0 else .Lt, .T, 0)
	}
}

// pc = t: the block at t, or outside the function's blocks.
@(private = "file")
go :: proc(a: ^native.Asm, f: ^Func, labels: map[u32]native.Label, t: u32) {
	if l, ok := labels[t]; ok {
		native.jmp(a, l)
		return
	}
	native.mov_imm(a, .A, f.start)
	native.mov_imm(a, .B, t)
	native.call(a, "cpu.jump_unknown", .A, .B)
	native.ret(a)
}

@(private = "file")
is_ident :: proc(s: string) -> bool {
	for ch in s {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '.':
		case:
			return false
		}
	}
	return s != ""
}

// Machine code for f into a; returns its code offset. exact: accesses see
// the cycles up to them (Step.seen); false for the IOP.
//
// The temp memory it takes is freed at its return: nothing temp outlives a
// function. Its compile's maps and lists are temp: lower's steps and what
// lower takes, the labels, pcs and ifs here, and the native backend's layout
// of the function before it (wasm_finalize, run from func_begin), each used
// up within; go, events and the switch code take none. Temp taken before
// the call is kept. Only the default temp allocator frees here; another
// keeps it all until its owner frees it.
native_func :: proc(a: ^native.Asm, f: ^Func, patches: []Patch, cycles: int, exact := true) -> u32 {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	steps := lower(f, patches, cycles, exact)
	a.charge_at = CYCLES
	defer a.charge = 0
	labels := make(map[u32]native.Label, context.temp_allocator)
	pcs := make([dynamic]u32, context.temp_allocator)
	for s in steps {
		if s.kind == .Case {
			labels[s.target] = native.new_label(a)
			append(&pcs, s.target)
		}
	}
	coldsort.sort(pcs[:])
	at := native.func_begin(a, "cpu.state")
	events(a, f.entry)
	go(a, f, labels, f.entry)
	// Open ifs: the label each one ends at, or -1 for a group (Branch,
	// Jump_Reg) that only scopes t.
	ifs := make([dynamic]native.Label, context.temp_allocator)
	// The block so far always leaves; else it ends like the Odin switch case,
	// which runs the case again (pc is still the block's own).
	leaves := true
	block := native.Label(-1)
	lookup := native.Label(-1)
	again :: proc(a: ^native.Asm, leaves: bool, block: native.Label) {
		if !leaves && block >= 0 {native.jmp(a, block)}
	}
	for s in steps {
		was := leaves
		leaves = false
		switch s.kind {
		case .Case:
			if !s.check {again(a, was, block)}
			block = labels[s.target]
			native.bind(a, block)
		case .Trace:
			skip := native.new_label(a)
			native.br_byte_clear(a, "trace.block_byte", "trace.block_bit", skip)
			call_imm(a, "cpu.trace_block", s.target)
			native.bind(a, skip)
		case .Op:
			a.charge = s.seen
			if !op(a, s.i) {bad(a, s.i)}
			a.charge = 0
		case .Load_Delay:
			a.charge = s.seen
			ok := op(a, s.i, ld = true)
			assert(ok, "native: load delay on a non-load")
			a.charge = s.slot_seen
			if !op(a, s.slot) {bad(a, s.slot)}
			a.charge = 0
			if s.check {set(a, s.i.rt, .LD)}
		case .Bad:
			bad(a, s.i)
		case .Cycles:
			native.state_add64(a, CYCLES, s.n)
		case .Return:
			native.ret(a)
			leaves = true
		case .Return_Link:
			// 1: a return; else on at the pc in A, as a Goto_Reg
			back := native.new_label(a)
			native.mov_imm(a, .A, f.start)
			native.mov_imm(a, .B, f.end)
			native.call(a, "cpu.return_link", .A, .B)
			native.br_cmp_imm(a, .Ne, .A, 1, back)
			native.ret(a)
			native.bind(a, back)
			native.mov(a, .T, .A)
			events(a, 0, reg = true)
			if lookup < 0 {lookup = native.new_label(a)}
			native.jmp(a, lookup)
			leaves = true
		case .Patch:
			if !is_ident(s.cond) {
				mips.fail("native: patch condition %q is not a variable", s.cond)
			}
			skip := native.new_label(a)
			native.br_byte_clear(a, s.cond, "", skip)
			append(&ifs, skip)
		case .Goto:
			if s.check {events(a, s.target)}
			go(a, f, labels, s.target)
			leaves = true
		case .Call:
			call_imm(a, "cpu.call", s.target)
		case .Call_Back:
			skip := native.new_label(a)
			call_imm(a, "cpu.call_back", s.target)
			native.br_cmp_imm(a, .Eq, .A, 0, skip)
			native.ret(a)
			native.bind(a, skip)
		case .Tail_Call:
			// 1: back at this function's return address, the Return
			// that follows; else on at the pc in A, as a Goto_Reg
			skip := native.new_label(a)
			native.mov_imm(a, .A, s.target)
			native.mov_imm(a, .B, f.start)
			native.mov_imm(a, .C, f.end | u32(s.check))
			native.call(a, "cpu.tail_call", .A, .B, .C)
			native.br_cmp_imm(a, .Eq, .A, 1, skip)
			native.mov(a, .T, .A)
			events(a, 0, reg = true)
			if lookup < 0 {lookup = native.new_label(a)}
			native.jmp(a, lookup)
			native.bind(a, skip)
		case .Branch:
			branch_cond(a, s.i)
			append(&ifs, -1)
		case .Link:
			if s.n != 0 {native.state_store_imm(a, 4 * s.n, s.target)}
		case .If_Taken:
			skip := native.new_label(a)
			native.br_zero(a, .T, skip)
			append(&ifs, skip)
		case .Call_If:
			skip := native.new_label(a)
			native.br_zero(a, .T, skip)
			call_imm(a, "cpu.call", s.target)
			native.bind(a, skip)
		case .Jump_Reg:
			get(a, .T, s.n)
			append(&ifs, -1)
		case .Call_Reg:
			// to the return address: no call (the interpreter's jalr)
			skip := native.new_label(a)
			native.mov(a, .B, .T)
			native.set_cond_imm(a, .Eq, .B, s.target)
			native.br_zero(a, .B, skip, nonzero = true)
			native.mov(a, .A, .T)
			native.call(a, "cpu.call", .A)
			native.bind(a, skip)
		case .Goto_Reg:
			events(a, 0, reg = true)
			if lookup < 0 {lookup = native.new_label(a)}
			native.jmp(a, lookup)
			leaves = true
		case .End:
			if l := pop(&ifs); l >= 0 {
				native.bind(a, l)
			} else {
				leaves = was
			}
		}
	}
	again(a, leaves, block)
	native.func_end(a)
	// One lookup of t among the case pcs, shared by every Goto_Reg.
	if lookup >= 0 {
		native.bind(a, lookup)
		miss := native.new_label(a)
		native.search(a, pcs[:], labels, miss)
		native.bind(a, miss)
		native.mov_imm(a, .A, f.start)
		native.mov(a, .B, .T)
		native.call(a, "cpu.jump_unknown", .A, .B)
		native.ret(a)
	}
	return u32(at)
}
