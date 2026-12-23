// Native code for lowered functions: the steps emit.odin renders as Odin
// source, as machine code (options native_arch, native_out). Both run the
// same instructions in the same order, so a game can switch between them
// and compare.
//
// The machine is 32-bit; a guest register is its low and high words. The
// integer, MMI, FPU and COP0 instructions, the COP2 transfers, branches,
// links, calls, jumps and cycle charges are inline, or call the cpu helper
// that owns them: the MMI multiplies (PMULTW, PMULTUW, PMADDW, PMADDUW,
// PMSUBW, PMULTH, PMADDH, PMSUBH, PHMSBH), PDIVBW, PMFHL, and FPU
// arithmetic on special operands (cpu.fpu_slow). An instruction with no
// code here calls the runtime interpreter (ps2.exec_op); a VU0 macro op
// with none calls vu.macro.
// Runtime procedures and variables are imports by name; ps2/native.odin
// lists them.
package r5900

import "ps:core/coldsort"
import isa "../../ps2/r5900"
import "../native"
import "../vu"

// Field offsets in cpu.Cpu; the loader checks them.
@(private = "file")
CYCLES :: 0
@(private = "file")
NEXT_EVENT :: 8
@(private = "file")
R0 :: 32
@(private = "file")
GPR :: 16 // bytes per register slot; GPR n's low word is at gpr_off(n)
@(private = "file")
HI :: 544
@(private = "file")
LO :: 560
@(private = "file")
SA :: 576
@(private = "file")
FPR :: 580 // f[0], 4 bytes each
@(private = "file")
ACC :: 708
@(private = "file")
FCR31 :: 712
@(private = "file")
COP0 :: 716 // cop0[0], 4 bytes each
// x86-64 addresses the state through rbx = cpu.state + this bias (in the
// slot name, decimal): fields -0x8 to 0xf7, cycles, the header and the
// first 14 register slots, are in a one-byte displacement's reach, where a
// census of the NT blob's state accesses found the most
// (native.state_bias). Which GPRs those slots hold is isa.GPR_SLOT's
// choice.
@(private = "file")
STATE_SLOT :: "cpu.state+120"

// The offset in cpu.Cpu of GPR n's low word, in its slot (isa.GPR_SLOT).
@(private = "file")
gpr_off :: proc(n: $T) -> u32 {
	return R0 + GPR * u32(isa.gpr_slot[n & 31])
}

// The runtime procedures native code calls, as wasm32 calls them: the
// count of their i32 arguments and whether they return one. ps2's
// native_imports gives their types; tests/wasm_sigs checks they agree.
EE_SIGS := [?]native.Sig {
	{"ps2.rd8", 1, true},
	{"ps2.rd8s", 1, true},
	{"ps2.rd16", 1, true},
	{"ps2.rd16s", 1, true},
	{"ps2.rd32", 1, true},
	{"ps2.wr8", 2, false},
	{"ps2.wr16", 2, false},
	{"ps2.wr32", 2, false},
	{"cpu.call", 1, false},
	{"cpu.wasm_pend", 2, false}, // wasm32 only
	{"ps2.learned_entry", 1, true}, // wasm32 only
	{"cpu.jump_unknown", 2, false},
	{"cpu.bad_insn", 2, false},
	{"cpu.brk", 2, false},
	{"cpu.trap", 1, false},
	{"cpu.div", 3, false},
	{"cpu.divu", 3, false},
	{"cpu.plzcw", 3, false},
	{"cpu.pmultw", 3, false},
	{"cpu.pmultuw", 3, false},
	{"cpu.pmaddw", 3, false},
	{"cpu.pmadduw", 3, false},
	{"cpu.pmsubw", 3, false},
	{"cpu.pmulth", 3, false},
	{"cpu.pmaddh", 3, false},
	{"cpu.pmsubh", 3, false},
	{"cpu.phmsbh", 3, false},
	{"cpu.pdivbw", 2, false},
	{"cpu.pmfhl", 2, false},
	{"kernel.ei", 0, false},
	{"kernel.syscall", 1, false},
	{"kernel.trace_call", 1, false},
	{"kernel.run_events", 0, false},
	{"kernel.events_in_place", 1, true}, // wasm32 only
	{"kernel.sys_in_place", 1, true}, // wasm32 only
	{"ps2.mod_call_original", 0, false}, // mods blobs only
	{"ps2.learned_jr", 1, false}, // learned blobs only, not wasm32's
	{"ps2.learned_jr_to", 2, false}, // the same
	{"ps2.learned_left", 0, false}, // the same
	{"ps2.learned_goto", 2, false},
	{"ps2.spin_probe", 1, false},
	{"ps2.exec_op", 3, false},
	{"ps2.ld", 2, false},
	{"ps2.sd", 2, false},
	{"ps2.lq", 2, false},
	{"ps2.sq", 2, false},
	{"ps2.lqc2", 2, false},
	{"ps2.sqc2", 2, false},
	{"ps2.lwl", 2, false},
	{"ps2.lwr", 2, false},
	{"ps2.ldl", 2, false},
	{"ps2.ldr", 2, false},
	{"ps2.swl", 2, false},
	{"ps2.swr", 2, false},
	{"ps2.sdl", 2, false},
	{"ps2.sdr", 2, false},
	{"vu.macro", 1, false},
	{"vu.call_micro", 1, false},
	{"vu.ctrl_read", 1, true},
	{"vu.ctrl_write", 2, false},
	{"vu.upper", 1, false},
	{"vu.lower", 2, false},
	{"vu.pair", 3, false},
	{"vu.wait", 1, false},
	{"vu.branch_vi", 2, false},
	{"vu1.upper", 1, false},
	{"vu1.lower", 2, false},
	{"vu1.pair", 3, false},
	{"vu1.wait", 1, false},
	{"vu1.xgkick", 1, false},
	{"vu1.kick_store", 1, true},
	{"vu1.branch_vi", 2, false},
	{"ps2.bc_cond", 1, true},
	{"cpu.fpu_slow", 3, true},
	{"vu.efu", 2, true},
}

// Main RAM as the Odin fast path sees it (FAST_HELPERS fast): an address
// below 32 MiB. While WATCH is on (any byte of mem.watch_len set) every store
// calls, so the runtime sees it. A store into a page that holds learned
// code (mem.code_pages armed) calls too, so mem marks the page written.
@(private = "file", rodata)
RAM_GUARDS := [?]native.Guard{{"mem.watch_on", 0xff}}

native_ram :: proc() -> native.Ram {
	return {
		base = "mem.ram",
		outside = 0xfe000000,
		size = 32 << 20,
		pages = "mem.code_pages",
		page_shift = 12,
		guards = RAM_GUARDS[:],
		// The uncached mirror, 0x20000000 and 0x30000000 up, and the
		// scratchpad.
		mirror_mask = 0xee000000,
		mirror_bits = 0x20000000,
		window = "mem.spr",
		window_at = 0x70000000,
		window_size = 16 << 10,
	}
}

// An Asm for EE native code: native_ram's RAM and, on wasm32, the cycle
// count kept in a local (native.make_asm's cached64).
native_asm :: proc(arch: native.Arch) -> native.Asm {
	a := native.make_asm(arch, native_ram(), cached64 = CYCLES)
	native.state_bias(&a, STATE_SLOT)
	// x86-64 SysV: near entries for calls between EE functions, host
	// entries through the trampoline. Not Win64, whose callee-saved rsi,
	// rdi and xmm6-15 the trampoline does not hold.
	if arch == .X64_SysV {a.near_state = "cpu.state"}
	// x86-64 SysV: each function keeps its most used GPRs, all 64 bits of
	// them, in host registers (native_func, cache_choice).
	a.wide = arch == .X64_SysV
	// Linux x86-64: loads test no address, a non-RAM one faults into
	// core/fastmem_linux.odin's handler (Asm.fastmem).
	a.fastmem = arch == .X64_SysV && ODIN_OS == .Linux
	// wasm32 calls the runtime by these; every EE Asm (a disc's, learned
	// runs', mods') makes the same calls.
	a.sigs = EE_SIGS[:]
	return a
}

// dst = the low (or high) word of guest register n.
@(private = "file")
get :: proc(a: ^native.Asm, dst: native.Reg, n: u8, high := false) {
	if n == 0 {
		native.mov_imm(a, dst, 0)
	} else {
		native.state_load(a, dst, gpr_off(n) + (high ? 4 : 0))
	}
}

@(private = "file")
events :: proc(a: ^native.Asm) {
	skip := native.new_label(a)
	native.br_state64_below_field(a, CYCLES, NEXT_EVENT, skip)
	native.call_cold(a, "kernel.run_events") // rare: when an event is due
	native.bind(a, skip)
}

// The spin skip (ps2/spin.odin) at the backward branch at pc of a loop of
// fewer than SPIN_SPAN instructions: count ps2.spin_tick down, and at 0 call
// ps2.spin_probe with pc.
@(private = "file")
SPIN_SPAN :: 64

@(private = "file")
spin :: proc(a: ^native.Asm, pc: u32) {
	skip := native.new_label(a)
	native.imp_load(a, .A, "ps2.spin_tick")
	native.alu_imm(a, .Sub, .A, 1)
	native.imp_store(a, "ps2.spin_tick", .A)
	native.br_zero(a, .A, skip, nonzero = true)
	native.mov_imm(a, .A, pc)
	native.call_cold(a, "ps2.spin_probe", .A) // rare: once per spin_tick count
	native.bind(a, skip)
}

// Whether native code checks kernel.trace_on at each function entry: set
// by the caller when TRACE names EE functions (play's ee_trace), so a blob
// for an untraced run carries no check, and the blob's key says which
// (play's ee_key).
trace_entries: bool

// Whether the EE FPU's adds and multiplies are the console's to the
// last bit, each a call of cpu.fpu_slow (cpu.fpu_exact): set by the caller
// from FPU_EXACT, and in the blob's key as trace_entries is.
fpu_exact: bool

@(private = "file")
trace :: proc(a: ^native.Asm, entry: u32) {
	if !trace_entries {return}
	skip := native.new_label(a)
	native.br_byte_clear(a, "kernel.trace_on", "", skip)
	call_imm(a, "kernel.trace_call", entry)
	native.bind(a, skip)
}

// The state byte native code tests after each guest call
// (native.call_leave): cpu.state.unwinding, set while an interpreted
// `jr $ra` unwinds to an outer call (ps2 interp_call), so each native
// function between returns at once.
@(private = "file")
UNWINDING :: u32(16)

@(private = "file")
call_imm :: proc(a: ^native.Asm, name: string, v: u32) {
	native.mov_imm(a, .A, v)
	native.call(a, name, .A)
}

// The low (or high) word of guest register n = src; n is not zero.
@(private = "file")
put :: proc(a: ^native.Asm, n: u8, src: native.Reg, high := false) {
	native.state_store(a, gpr_off(n) + (high ? 4 : 0), src)
}

// Guest register n = src sign-extended; loses src.
@(private = "file")
put_sx :: proc(a: ^native.Asm, n: u8, src: native.Reg) {
	if a.arch == .Wasm32 {
		native.state64_set(a, gpr_off(n), src, true)
		return
	}
	if a.wide {
		native.state_store_sx(a, gpr_off(n), src)
		return
	}
	if a.arch == .Arm64 {
		native.a64_store_sx(a, gpr_off(n), src)
		return
	}
	put(a, n, src)
	native.alu_imm(a, .Sar, src, 31)
	put(a, n, src, high = true)
}

// Guest register n = src zero-extended; n is not zero. Changes src's high
// word on a wide Asm.
@(private = "file")
put_zx :: proc(a: ^native.Asm, n: u8, src: native.Reg) {
	if a.arch == .Wasm32 {
		native.state64_set(a, gpr_off(n), src, false)
		return
	}
	if a.wide {
		native.state_store_zx(a, gpr_off(n), src)
		return
	}
	put(a, n, src)
	native.state_store_imm(a, gpr_off(n) + 4, 0)
}

// Wide (native.Asm.wide): dst = guest register n's low doubleword.
@(private = "file")
get64 :: proc(a: ^native.Asm, dst: native.Reg, n: u8) {
	if n == 0 {
		native.mov_imm(a, dst, 0)
	} else {
		native.state_load64(a, dst, gpr_off(n))
	}
}

// Guest register n's low doubleword = v sign-extended; n is not zero.
@(private = "file")
put_imm :: proc(a: ^native.Asm, n: u8, v: i32) {
	if a.arch == .Wasm32 {
		native.state64_imm(a, gpr_off(n), i64(v))
		return
	}
	if a.wide {
		native.state_store_imm64(a, gpr_off(n), v)
		return
	}
	if a.arch == .Arm64 {
		native.a64_store_imm64(a, gpr_off(n), v)
		return
	}
	native.state_store_imm(a, gpr_off(n), u32(v))
	native.state_store_imm(a, gpr_off(n) + 4, u32(v >> 31))
}

// The low doublewords of LO and HI (unit 0) or the high ones (8) = their
// low words sign-extended. Uses A.
@(private = "file")
sx_lohi :: proc(a: ^native.Asm, unit: u32) {
	for at in ([2]u32{LO + unit, HI + unit}) {
		if a.arch == .Wasm32 {
			native.state64_copy(a, at, at, sign = true)
			continue
		}
		native.state_load(a, .A, at)
		native.alu_imm(a, .Sar, .A, 31)
		native.state_store(a, at + 4, .A)
	}
}

// The 64-bit state field at dst = the one at src. Uses A.
@(private = "file")
copy64 :: proc(a: ^native.Asm, dst, src: u32) {
	if a.arch == .Wasm32 {
		native.state64_copy(a, dst, src)
		return
	}
	if a.wide {
		native.state_load64(a, .A, src)
		native.state_store64(a, dst, .A)
		return
	}
	if a.arch == .Arm64 {
		native.a64_copy64(a, dst, src)
		return
	}
	native.state_load(a, .A, src)
	native.state_store(a, dst, .A)
	native.state_load(a, .A, src + 4)
	native.state_store(a, dst + 4, .A)
}

// Guest register d = guest register s; d is not zero.
@(private = "file")
move :: proc(a: ^native.Asm, d, s: u8) {
	if d == s {return}
	if s == 0 {
		put_imm(a, d, 0)
		return
	}
	copy64(a, gpr_off(d), gpr_off(s))
}

// The ALU instructions on wasm32, each one i64 or i32 operation from field
// to field, as inline_op's cases for the other archs. false: not one.
@(private = "file")
wasm_alu :: proc(a: ^native.Asm, i: Insn) -> bool {
	Src :: native.Src64
	reg :: proc(n: u8) -> Src {return Src{imm = true} if n == 0 else Src{off = gpr_off(n)}}
	val :: proc(v: i64) -> Src {return Src{v = v, imm = true}}
	// d = s's low word sign-extended.
	low :: proc(a: ^native.Asm, d, s: u8) {
		if s == 0 {put_imm(a, d, 0)} else {native.state64_copy(a, gpr_off(d), gpr_off(s), sign = true)}
	}
	op: native.Op64
	d, x, y := i.rd, i.rs, reg(i.rt)
	word, invert: bool
	#partial switch i.op {
	case .SLL, .SRL, .SRA, .DSLL, .DSRL, .DSRA, .DSLL32, .DSRL32, .DSRA32:
		x, y = i.rt, val(i64(i.sa))
		#partial switch i.op {
		case .SLL, .DSLL, .DSLL32: op = .Shl
		case .SRL, .DSRL, .DSRL32: op = .Shr
		case: op = .Sar
		}
		word = i.op == .SLL || i.op == .SRL || i.op == .SRA
		if i.op == .DSLL32 || i.op == .DSRL32 || i.op == .DSRA32 {y.v += 32}
	case .SLLV, .SRLV, .SRAV, .DSLLV, .DSRLV, .DSRAV:
		x, y = i.rt, reg(i.rs)
		op = .Shl if i.op == .SLLV || i.op == .DSLLV else .Shr if i.op == .SRLV || i.op == .DSRLV else .Sar
		word = i.op == .SLLV || i.op == .SRLV || i.op == .SRAV
	case .ADD, .ADDU: op, word = .Add, true
	case .SUB, .SUBU: op, word = .Sub, true
	case .DADD, .DADDU: op = .Add
	case .DSUB, .DSUBU: op = .Sub
	case .AND: op = .And
	case .OR: op = .Or
	case .XOR: op = .Xor
	case .NOR: op, invert = .Or, true
	case .SLT: op = .Lt
	case .SLTU: op = .Ltu
	case .ADDI, .ADDIU: op, word, d, y = .Add, true, i.rt, val(i64(sx16(i.imm)))
	case .DADDI, .DADDIU: op, d, y = .Add, i.rt, val(i64(sx16(i.imm)))
	case .SLTI: op, d, y = .Lt, i.rt, val(i64(sx16(i.imm)))
	case .SLTIU: op, d, y = .Ltu, i.rt, val(i64(sx16(i.imm)))
	case .ANDI: op, d, y = .And, i.rt, val(i64(i.imm))
	case .ORI: op, d, y = .Or, i.rt, val(i64(i.imm))
	case .XORI: op, d, y = .Xor, i.rt, val(i64(i.imm))
	case .MOVZ, .MOVN:
		if i.rd == 0 {return true}
		if i.rt != 0 {
			native.state64_select(a, gpr_off(i.rd), reg(i.rs), gpr_off(i.rt), i.op == .MOVN)
		} else if i.op == .MOVZ {
			move(a, i.rd, i.rs)
		}
		return true
	case:
		return false
	}
	if d == 0 {return true}
	// A zero operand that leaves the other as it is.
	if y.imm && y.v == 0 && op <= .Sar && op != .And && !invert {
		if word {low(a, d, x)} else {move(a, d, x)}
		return true
	}
	if x == 0 && !y.imm && !invert && !word && (op == .Add || op == .Or || op == .Xor) {
		copy64(a, gpr_off(d), y.off)
		return true
	}
	if x == 0 && y.imm && (op == .Add || op == .Or || op == .Xor) && !invert {
		native.state64_imm(a, gpr_off(d), y.v)
		return true
	}
	native.state64_op(a, op, gpr_off(d), reg(x), y, word, invert)
	return true
}

// Code for i in place of the interpreter's, or false to leave it there.
// Uses A, B, C and LD; T holds a branch condition across a delay slot.
@(private = "file")
inline_op :: proc(a: ^native.Asm, i: Insn) -> bool {
	rs, rt, rd, sa := i.rs, i.rt, i.rd, u32(i.sa)
	simm := u32(sx16(i.imm))
	simm_hi := u32(i32(simm) >> 31)
	imm := u32(i.imm)
	// rd = op(rs, rt) on each word
	logic :: proc(a: ^native.Asm, op: native.Alu, d, s, t: u8, invert := false) {
		if a.wide {
			get64(a, .A, s)
			if t == 0 {
				native.mov_imm(a, .B, 0)
				native.alu64(a, op, .A, .B)
			} else {
				native.state_alu64(a, op, .A, gpr_off(t))
			}
			if invert {native.not64(a, .A)}
			native.state_store64(a, gpr_off(d), .A)
			return
		}
		for high in ([2]bool{false, true}) {
			get(a, .A, s, high)
			get(a, .B, t, high)
			native.alu(a, op, .A, .B)
			if invert {native.not(a, .A)}
			put(a, d, .A, high)
		}
	}
	// d = s + (B, LD) as doublewords, or s - (B, LD)
	add64 :: proc(a: ^native.Asm, d, s: u8, sub: bool) {
		get(a, .A, s)
		if sub {
			native.mov(a, .C, .A)
			native.set_cond(a, .Ltu, .C, .B) // borrow
			native.alu(a, .Sub, .A, .B)
		} else {
			native.alu(a, .Add, .A, .B)
			native.mov(a, .C, .A)
			native.set_cond(a, .Ltu, .C, .B) // carry
		}
		put(a, d, .A)
		get(a, .A, s, high = true)
		native.alu(a, .Sub if sub else .Add, .A, .LD)
		native.alu(a, .Sub if sub else .Add, .A, .C)
		put(a, d, .A, high = true)
	}
	// A = s < (B, LD) as doublewords, signed or not, 1 or 0
	less64_cond :: proc(a: ^native.Asm, s: u8, signed: bool) {
		get(a, .A, s, high = true)
		native.mov(a, .C, .A)
		native.set_cond(a, .Lt if signed else .Ltu, .C, .LD)
		native.set_cond(a, .Eq, .A, .LD)
		get(a, .LD, s)
		native.set_cond(a, .Ltu, .LD, .B)
		native.alu(a, .And, .A, .LD)
		native.alu(a, .Or, .A, .C)
	}
	// d = s < (B, LD) as doublewords, signed or not
	less64 :: proc(a: ^native.Asm, d, s: u8, signed: bool) {
		less64_cond(a, s, signed)
		put_zx(a, d, .A)
	}
	// Wide: d = s < (rt's register t, or v when t is zero) as doublewords,
	// signed or not
	less64_wide :: proc(a: ^native.Asm, d, s, t: u8, v: i32, signed: bool) {
		get64(a, .B, s)
		if t == 0 {
			native.cond64_imm(a, .Lt if signed else .Ltu, .A, .B, v)
		} else {
			native.cond64(a, .Lt if signed else .Ltu, .A, .B, gpr_off(t))
		}
		native.state_store64(a, gpr_off(d), .A) // 0 or 1, from a cleared A
	}
	// Wide: d = s's low doubleword op v (an add of v sign-extended or a
	// shift by v)
	op64_imm :: proc(a: ^native.Asm, op: native.Alu, d, s: u8, v: i32) {
		get64(a, .A, s)
		native.alu64_imm(a, op, .A, v)
		native.state_store64(a, gpr_off(d), .A)
	}
	if a.arch == .Wasm32 && wasm_alu(a, i) {return true}
	#partial switch i.op {
	case .SLL, .SRL, .SRA:
		if rd == 0 {return true}
		get(a, .A, rt)
		if sa != 0 {native.alu_imm(a, .Shl if i.op == .SLL else .Shr if i.op == .SRL else .Sar, .A, sa)}
		put_sx(a, rd, .A)
	case .SLLV, .SRLV, .SRAV:
		if rd == 0 {return true}
		get(a, .A, rt)
		get(a, .B, rs)
		native.alu(a, .Shl if i.op == .SLLV else .Shr if i.op == .SRLV else .Sar, .A, .B)
		put_sx(a, rd, .A)
	case .ADD, .ADDU, .SUB, .SUBU:
		if rd == 0 {return true}
		get(a, .A, rs)
		get(a, .B, rt)
		native.alu(a, .Add if i.op == .ADD || i.op == .ADDU else .Sub, .A, .B)
		put_sx(a, rd, .A)
	case .ADDI, .ADDIU:
		if rt == 0 {return true}
		// li: from $zero, rt is the immediate (no add, no overflow)
		if rs == 0 {
			put_imm(a, rt, i32(simm))
			return true
		}
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		put_sx(a, rt, .A)
	case .LUI:
		if rt == 0 {return true}
		put_imm(a, rt, i32(imm << 16))
	case .AND:
		if rd == 0 {return true}
		logic(a, .And, rd, rs, rt)
	case .OR:
		if rd == 0 {return true}
		if rt == 0 {
			move(a, rd, rs)
		} else if rs == 0 {
			move(a, rd, rt)
		} else {
			logic(a, .Or, rd, rs, rt)
		}
	case .XOR:
		if rd == 0 {return true}
		logic(a, .Xor, rd, rs, rt)
	case .NOR:
		if rd == 0 {return true}
		logic(a, .Or, rd, rs, rt, invert = true)
	case .ANDI:
		if rt == 0 {return true}
		get(a, .A, rs)
		native.alu_imm(a, .And, .A, imm)
		put_zx(a, rt, .A)
	case .ORI, .XORI:
		if rt == 0 {return true}
		// from $zero, rt is the zero-extended immediate
		if rs == 0 {
			put_imm(a, rt, i32(imm))
			return true
		}
		if a.wide {
			if imm == 0 {
				move(a, rt, rs)
			} else {
				op64_imm(a, .Or if i.op == .ORI else .Xor, rt, rs, i32(imm))
			}
			return true
		}
		get(a, .A, rs)
		if imm != 0 {native.alu_imm(a, .Or if i.op == .ORI else .Xor, .A, imm)}
		put(a, rt, .A)
		if rs != rt {
			get(a, .A, rs, high = true)
			put(a, rt, .A, high = true)
		}
	case .DADD, .DADDU, .DSUB, .DSUBU:
		if rd == 0 {return true}
		sub := i.op == .DSUB || i.op == .DSUBU
		if rt == 0 {
			move(a, rd, rs)
		} else if rs == 0 && !sub {
			move(a, rd, rt)
		} else if a.wide {
			get64(a, .A, rs)
			native.state_alu64(a, .Sub if sub else .Add, .A, gpr_off(rt))
			native.state_store64(a, gpr_off(rd), .A)
		} else {
			get(a, .B, rt)
			get(a, .LD, rt, high = true)
			add64(a, rd, rs, sub)
		}
	case .DADDI, .DADDIU:
		if rt == 0 {return true}
		if rs == 0 {
			put_imm(a, rt, i32(simm))
		} else if simm == 0 {
			move(a, rt, rs)
		} else if a.wide {
			op64_imm(a, .Add, rt, rs, i32(simm))
		} else {
			native.mov_imm(a, .B, simm)
			native.mov_imm(a, .LD, simm_hi)
			add64(a, rt, rs, false)
		}
	case .SLT, .SLTU:
		if rd == 0 {return true}
		if a.wide {
			less64_wide(a, rd, rs, rt, 0, i.op == .SLT)
			return true
		}
		get(a, .B, rt)
		get(a, .LD, rt, high = true)
		less64(a, rd, rs, i.op == .SLT)
	case .SLTI, .SLTIU:
		if rt == 0 {return true}
		if a.wide {
			less64_wide(a, rt, rs, 0, i32(simm), i.op == .SLTI)
			return true
		}
		native.mov_imm(a, .B, simm)
		native.mov_imm(a, .LD, simm_hi)
		less64(a, rt, rs, i.op == .SLTI)
	case .DSLL, .DSRL, .DSRA:
		if rd == 0 {return true}
		if sa == 0 {
			move(a, rd, rt)
			return true
		}
		if a.wide {
			op64_imm(a, .Shl if i.op == .DSLL else .Shr if i.op == .DSRL else .Sar, rd, rt, i32(sa))
			return true
		}
		get(a, .A, rt)
		get(a, .B, rt, high = true)
		if i.op == .DSLL {
			// hi = hi << sa | lo >> (32 - sa); lo <<= sa
			native.mov(a, .C, .A)
			native.alu_imm(a, .Shr, .C, 32 - sa)
			native.alu_imm(a, .Shl, .B, sa)
			native.alu(a, .Or, .B, .C)
			native.alu_imm(a, .Shl, .A, sa)
		} else {
			// lo = lo >> sa | hi << (32 - sa); hi >>= sa
			native.mov(a, .C, .B)
			native.alu_imm(a, .Shl, .C, 32 - sa)
			native.alu_imm(a, .Shr, .A, sa)
			native.alu(a, .Or, .A, .C)
			native.alu_imm(a, .Shr if i.op == .DSRL else .Sar, .B, sa)
		}
		put(a, rd, .A)
		put(a, rd, .B, high = true)
	case .DSLL32:
		if rd == 0 {return true}
		if a.wide {
			op64_imm(a, .Shl, rd, rt, i32(32 + sa))
			return true
		}
		get(a, .A, rt)
		if sa != 0 {native.alu_imm(a, .Shl, .A, sa)}
		put(a, rd, .A, high = true)
		native.state_store_imm(a, gpr_off(rd), 0)
	case .DSRL32, .DSRA32:
		if rd == 0 {return true}
		if a.wide {
			op64_imm(a, .Shr if i.op == .DSRL32 else .Sar, rd, rt, i32(32 + sa))
			return true
		}
		get(a, .A, rt, high = true)
		native.mov(a, .B, .A)
		if i.op == .DSRL32 {
			if sa != 0 {native.alu_imm(a, .Shr, .A, sa)}
			put(a, rd, .A)
			native.state_store_imm(a, gpr_off(rd) + 4, 0)
		} else {
			if sa != 0 {native.alu_imm(a, .Sar, .A, sa)}
			native.alu_imm(a, .Sar, .B, 31)
			put(a, rd, .A)
			put(a, rd, .B, high = true)
		}
	case .DSLLV, .DSRLV, .DSRAV:
		if rd == 0 {return true}
		// (B, A) = rt shifted by C = rs & 63. Under 32, the word crossing
		// over is shifted by 1 then by ~C & 31 = 31 - C, so C = 0 moves
		// nothing across without a branch.
		get(a, .A, rt)
		get(a, .B, rt, high = true)
		get(a, .C, rs)
		big, done := native.new_label(a), native.new_label(a)
		native.mov(a, .LD, .C)
		native.alu_imm(a, .And, .LD, 32)
		native.br_zero(a, .LD, big, nonzero = true)
		if i.op == .DSLLV {
			native.mov(a, .LD, .A)
			native.alu_imm(a, .Shr, .LD, 1)
			native.alu(a, .Shl, .A, .C)
			native.alu(a, .Shl, .B, .C)
			native.not(a, .C)
			native.alu(a, .Shr, .LD, .C)
		} else {
			native.mov(a, .LD, .B)
			native.alu_imm(a, .Shl, .LD, 1)
			native.alu(a, .Shr, .A, .C)
			native.alu(a, .Shr if i.op == .DSRLV else .Sar, .B, .C)
			native.not(a, .C)
			native.alu(a, .Shl, .LD, .C)
		}
		native.alu(a, .Or, .B if i.op == .DSLLV else .A, .LD)
		native.jmp(a, done)
		// 32 or more: one word shifted by C & 31 (the hardware's count),
		// the other zero or the sign.
		native.bind(a, big)
		if i.op == .DSLLV {
			native.mov(a, .B, .A)
			native.alu(a, .Shl, .B, .C)
			native.mov_imm(a, .A, 0)
		} else {
			native.mov(a, .A, .B)
			native.alu(a, .Shr if i.op == .DSRLV else .Sar, .A, .C)
			if i.op == .DSRLV {
				native.mov_imm(a, .B, 0)
			} else {
				native.alu_imm(a, .Sar, .B, 31)
			}
		}
		native.bind(a, done)
		put(a, rd, .A)
		put(a, rd, .B, high = true)
	case .MOVZ, .MOVN:
		if rd == 0 {return true}
		skip := native.new_label(a)
		if a.wide {
			get64(a, .A, rt)
			native.cond64_imm(a, .Ne, .B, .A, 0)
			native.br_zero(a, .B, skip, nonzero = i.op == .MOVZ)
		} else {
			get(a, .A, rt)
			get(a, .B, rt, high = true)
			native.alu(a, .Or, .A, .B)
			native.br_zero(a, .A, skip, nonzero = i.op == .MOVZ)
		}
		move(a, rd, rs)
		native.bind(a, skip)
	case .MFHI, .MFLO, .MFHI1, .MFLO1:
		// The 1 forms read the second pipeline's halves of HI and LO.
		if rd == 0 {return true}
		unit: u32 = 8 if i.op == .MFHI1 || i.op == .MFLO1 else 0
		copy64(a, gpr_off(rd), (HI if i.op == .MFHI || i.op == .MFHI1 else LO) + unit)
	case .MTHI, .MTLO, .MTHI1, .MTLO1:
		unit: u32 = 8 if i.op == .MTHI1 || i.op == .MTLO1 else 0
		at := (HI if i.op == .MTHI || i.op == .MTHI1 else LO) + unit
		if rs == 0 {
			native.state_store_imm(a, at, 0)
			native.state_store_imm(a, at + 4, 0)
		} else {
			copy64(a, at, gpr_off(rs))
		}
	case .MULT, .MULTU, .MULT1, .MULTU1:
		// MULT1 and MULTU1 use the second pipeline's halves of LO and HI.
		unit: u32 = 8 if i.op == .MULT1 || i.op == .MULTU1 else 0
		get(a, .A, rs)
		get(a, .B, rt)
		native.mul_wide(a, i.op == .MULT || i.op == .MULT1, LO + unit, HI + unit, .A, .B)
		sx_lohi(a, unit)
		if rd != 0 {copy64(a, gpr_off(rd), LO + unit)}
	case .MADD, .MADDU, .MADD1, .MADDU1:
		// cpu.madd: hi:lo (low words) + the product, each half sign-extended.
		unit: u32 = 8 if i.op == .MADD1 || i.op == .MADDU1 else 0
		get(a, .A, rs)
		get(a, .B, rt)
		native.state_load(a, .C, LO + unit)
		native.state_load(a, .LD, HI + unit)
		native.mul_wide(a, i.op == .MADD || i.op == .MADD1, LO + unit, HI + unit, .A, .B)
		native.state_load(a, .A, LO + unit)
		native.alu(a, .Add, .A, .C)
		native.state_store(a, LO + unit, .A)
		native.set_cond(a, .Ltu, .A, .C) // the carry
		native.state_load(a, .B, HI + unit)
		native.alu(a, .Add, .B, .LD)
		native.alu(a, .Add, .B, .A)
		native.state_store(a, HI + unit, .B)
		sx_lohi(a, unit)
		if rd != 0 {copy64(a, gpr_off(rd), LO + unit)}
	case .PLZCW:
		// As cpu.plzcw: each word of rs's low doubleword, inverted when
		// negative, has its leading zeros less one; 0 and -1 give 31 as
		// clz's 32 does. The high doubleword of rd stays.
		if rd != 0 {
			get(a, .A, rs)
			get(a, .B, rs, high = true)
			for k in u32(0) ..< 2 {
				r: native.Reg = .A if k == 0 else .B
				native.mov(a, .C, r)
				native.alu_imm(a, .Sar, .C, 31)
				native.alu(a, .Xor, r, .C)
				native.clz(a, r)
				native.alu_imm(a, .Sub, r, 1)
			}
			native.state_store(a, gpr_off(rd), .A)
			native.state_store(a, gpr_off(rd) + 4, .B)
		}
	case .DIV, .DIVU, .DIV1, .DIVU1:
		// As cpu.div and cpu.divu; DIV1 and DIVU1 use the second pipeline's
		// halves of LO and HI.
		unit: u32 = 8 if i.op == .DIV1 || i.op == .DIVU1 else 0
		get(a, .A, rs)
		get(a, .B, rt)
		native.divide(a, i.op == .DIV || i.op == .DIV1, LO + unit, HI + unit)
		sx_lohi(a, unit)
	case .LB, .LBU, .LH, .LHU, .LW, .LWU:
		if rt == 0 {return true} // no access, as emit_op
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		// A wide Asm's load extends to 64 bits itself, straight into rt
		// (load_field). LW's sign counts only there: the narrow slow
		// routines stay as they were.
		w: native.Width
		slow: string
		#partial switch i.op {
		case .LB:  w, slow = .B8, "ps2.rd8s"
		case .LBU: w, slow = .B8, "ps2.rd8"
		case .LH:  w, slow = .B16, "ps2.rd16s"
		case .LHU: w, slow = .B16, "ps2.rd16"
		case:      w, slow = .B32, "ps2.rd32"
		}
		if a.wide {
			signed := i.op == .LB || i.op == .LH || i.op == .LW
			native.load_field(a, w, signed, slow, gpr_off(rt))
		} else if i.op == .LB || i.op == .LH || i.op == .LW {
			native.load(a, w, i.op != .LW, slow)
			put_sx(a, rt, .A)
		} else {
			native.load(a, w, false, slow)
			put_zx(a, rt, .A)
		}
	case .LWC1:
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		native.load(a, .B32, false, "ps2.rd32")
		native.state_store(a, FPR + 4 * u32(rt), .A)
	case .SB, .SH, .SW, .SWC1:
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		if i.op == .SWC1 {
			native.state_load(a, .B, FPR + 4 * u32(rt))
		} else {
			get(a, .B, rt)
		}
		#partial switch i.op {
		case .SB: native.store(a, .B8, "ps2.wr8")
		case .SH: native.store(a, .B16, "ps2.wr16")
		case:     native.store(a, .B32, "ps2.wr32")
		}
	case .LD, .LQ, .SD, .SQ:
		if rt == 0 && (i.op == .LD || i.op == .LQ) {return true}
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		// A quadword access ignores the address's low four bits.
		w: native.Width = i.op == .LQ || i.op == .SQ ? .B128 : .B64
		if w == .B128 {native.alu_imm(a, .And, .A, ~u32(15))}
		#partial switch i.op {
		case .LD: native.load_state(a, w, gpr_off(rt), u32(rt), "ps2.ld")
		case .LQ: native.load_state(a, w, gpr_off(rt), u32(rt), "ps2.lq")
		case .SD: native.store_state(a, w, gpr_off(rt), u32(rt), "ps2.sd", rt == 0)
		case:     native.store_state(a, w, gpr_off(rt), u32(rt), "ps2.sq", rt == 0)
		}
	case .LWL, .LWR, .LDL, .LDR, .SWL, .SWR, .SDL, .SDR:
		// The aligned word or doubleword, read and merged (and written) in
		// place when it is RAM, else the runtime's mem procedure as emit_op
		// calls it, so MMIO and the watch see what the Odin code does.
		load := i.op == .LWL || i.op == .LWR || i.op == .LDL || i.op == .LDR
		if rt == 0 && load {return true} // no access, as emit_op
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		#partial switch i.op {
		case .LWL: native.unaligned(a, .LWL, gpr_off(rt), u32(rt), "ps2.lwl")
		case .LWR: native.unaligned(a, .LWR, gpr_off(rt), u32(rt), "ps2.lwr")
		case .LDL: native.unaligned(a, .LDL, gpr_off(rt), u32(rt), "ps2.ldl")
		case .LDR: native.unaligned(a, .LDR, gpr_off(rt), u32(rt), "ps2.ldr")
		case .SWL: native.unaligned(a, .SWL, gpr_off(rt), u32(rt), "ps2.swl")
		case .SWR: native.unaligned(a, .SWR, gpr_off(rt), u32(rt), "ps2.swr")
		case .SDL: native.unaligned(a, .SDL, gpr_off(rt), u32(rt), "ps2.sdl")
		case:      native.unaligned(a, .SDR, gpr_off(rt), u32(rt), "ps2.sdr")
		}
	case .QMFC2:
		if rt == 0 {return true}
		native.vec_load(a, .V0, 16 * u32(rd), "vu.vf")
		native.vec_store(a, gpr_off(rt), .V0)
	case .QMTC2:
		// vf0 is fixed.
		if rd == 0 {return true}
		native.vec_load(a, .V0, gpr_off(rt))
		native.vec_store(a, 16 * u32(rd), .V0, "vu.vf")
	case .CFC2:
		// As vu.vu0_ctrl_read, by register
		if rt == 0 {return true}
		if rd < 16 {
			vu.vi_get(a, .VU0, .A, u32(rd))
		} else if rd == 29 || rd == 16 {
			// VPU-STAT: whether VU0 is parked; status, a compat row when
			// compiled VU0 code left a bit of it stale
			native.mov_imm(a, .A, u32(rd))
			native.call(a, "vu.ctrl_read", .A)
		} else if f, ok := vu0_ctrl(rd, true); ok {
			native.imp_load(a, .A, f)
			if rd == 26 {native.alu_imm(a, .Shr, .A, 3)}
		} else {
			native.mov_imm(a, .A, 0)
		}
		put_sx(a, rt, .A)
	case .CTC2:
		// As vu.vu0_ctrl_write, by register; a write to CMSAR1 starts VU1
		// and one to vi1-vi15 lets a parked VU0 go on, and one to status
		// ends its stale bits: they stay calls.
		if rd == 31 || rd != 0 && rd <= 16 {
			get(a, .B, rt)
			native.mov_imm(a, .A, u32(rd))
			native.call(a, "vu.ctrl_write", .A, .B)
		} else if f, ok := vu0_ctrl(rd, false); ok {
			get(a, .A, rt)
			switch rd {
			case 18: native.alu_imm(a, .And, .A, 0xffffff)
			case 20: native.alu_imm(a, .And, .A, 0x7fffff)
			case 27: native.alu_imm(a, .And, .A, 0xffff)
			}
			native.imp_store(a, f, .A)
		}
	case .LQC2, .SQC2:
		// VF registers live in the VU, 16 bytes each from import vu.vf;
		// vf0 is fixed, but a store writes what it holds.
		if rt == 0 && i.op == .LQC2 {return true}
		get(a, .A, rs)
		if simm != 0 {native.alu_imm(a, .Add, .A, simm)}
		native.alu_imm(a, .And, .A, ~u32(15))
		if i.op == .LQC2 {
			native.load_state(a, .B128, 16 * u32(rt), u32(rt), "ps2.lqc2", base = "vu.vf")
		} else {
			native.store_state(a, .B128, 16 * u32(rt), u32(rt), "ps2.sqc2", base = "vu.vf")
		}
	case .MFC1:
		if rt == 0 {return true}
		native.state_load(a, .A, FPR + 4 * u32(rd))
		put_sx(a, rt, .A)
	case .MTC1:
		get(a, .A, rt)
		native.state_store(a, FPR + 4 * u32(rd), .A)
	case .MOV_S, .NEG_S, .ABS_S, .CVT_S_W, .CVT_W_S, .ADD_S, .SUB_S, .MUL_S, .DIV_S, .SQRT_S, .RSQRT_S,
	     .ADDA_S, .SUBA_S, .MULA_S, .MADD_S, .MSUB_S, .MADDA_S, .MSUBA_S,
	     .MAX_S, .MIN_S, .C_EQ_S, .C_LT_S, .C_LE_S:
		// COP1: fs = rd, ft = rt, fd = sa.
		fs, ft, fd := FPR + 4 * u32(rd), FPR + 4 * u32(rt), FPR + 4 * sa
		#partial switch i.op {
		case .MOV_S, .NEG_S, .ABS_S, .CVT_S_W:
			native.state_load(a, .A, fs)
			#partial switch i.op {
			case .NEG_S: native.alu_imm(a, .Xor, .A, 0x80000000)
			case .ABS_S: native.alu_imm(a, .And, .A, 0x7fffffff)
			case .CVT_S_W: native.int_to_float(a, .A)
			}
			native.state_store(a, fd, .A)
		case .CVT_W_S:
			// cpu.cvt_w: out of range or NaN is the i32 limit on the
			// side of the sign, where float_to_int gives 0x80000000 for
			// NaN and for out of range (arm64: a negative one only).
			native.state_load(a, .A, fs)
			native.mov(a, .B, .A)
			native.float_to_int(a, .A)
			native.mov(a, .LD, .A)
			native.set_cond_imm(a, .Eq, .LD, 0x80000000)
			native.alu_imm(a, .Shr, .B, 31)
			native.alu_imm(a, .Xor, .B, 1)
			native.alu(a, .And, .LD, .B)
			native.alu(a, .Sub, .A, .LD) // 0x7fffffff for a positive one
			native.state_store(a, fd, .A)
		case .SQRT_S:
			native.state_load(a, .A, ft)
			fpu_root(a)
			native.state_store(a, fd, .A)
		case .RSQRT_S:
			// cpu.fpu_rsqrt: a zero ft gives +-FMAX with the sign of fs,
			// any other fs / the root of ft as cpu.fpu_div. The root of
			// a nonzero exponent never has exponent 0, so the divide
			// needs no zero check.
			calc, done := native.new_label(a), native.new_label(a)
			native.state_load(a, .A, ft)
			native.mov(a, .C, .A)
			native.alu_imm(a, .And, .C, 0x7f800000)
			native.br_zero(a, .C, calc, nonzero = true)
			native.state_load(a, .A, fs)
			native.alu_imm(a, .And, .A, 0x80000000)
			native.alu_imm(a, .Or, .A, 0x7fffffff) // FMAX
			native.jmp(a, done)
			native.bind(a, calc)
			fpu_root(a)
			native.mov(a, .B, .A)
			native.state_load(a, .A, fs)
			fpu_calc(a, .Fdiv, .Div)
			native.bind(a, done)
			native.state_store(a, fd, .A)
		case .ADD_S: fpu_arith(a, .Fadd, .Add, fd, fs, ft)
		case .SUB_S: fpu_arith(a, .Fsub, .Sub, fd, fs, ft)
		case .MUL_S: fpu_arith(a, .Fmul, .Mul, fd, fs, ft)
		case .DIV_S: fpu_arith(a, .Fdiv, .Div, fd, fs, ft)
		case .ADDA_S: fpu_arith(a, .Fadd, .Add, ACC, fs, ft)
		case .SUBA_S: fpu_arith(a, .Fsub, .Sub, ACC, fs, ft)
		case .MULA_S: fpu_arith(a, .Fmul, .Mul, ACC, fs, ft)
		case .MADD_S, .MSUB_S, .MADDA_S, .MSUBA_S:
			// to = ACC +- fs * ft, each step rounded as its own operation
			if a.arch == .Arm64 && !fpu_exact {
				native.a64_f32_ldst(a, .V0, fs, false)
				native.a64_f32_ldst(a, .V1, ft, false)
				fpu_arm(a, .Fmul, .Mul, fs, ft)
				native.vec_copy(a, .V1, .V2)
				native.a64_f32_ldst(a, .V0, ACC, false)
				add := i.op == .MADD_S || i.op == .MADDA_S
				fpu_arm(a, .Fadd if add else .Fsub, .Madd if add else .Msub)
				native.a64_f32_ldst(a, .V2, fd if i.op == .MADD_S || i.op == .MSUB_S else ACC, true)
				return true
			}
			native.state_load(a, .A, fs)
			native.state_load(a, .B, ft)
			fpu_calc(a, .Fmul, .Mul)
			native.mov(a, .B, .A)
			native.state_load(a, .A, ACC)
			if i.op == .MADD_S || i.op == .MADDA_S {
				fpu_calc(a, .Fadd, .Madd)
			} else {
				fpu_calc(a, .Fsub, .Msub)
			}
			native.state_store(a, fd if i.op == .MADD_S || i.op == .MSUB_S else ACC, .A)
		case .MAX_S, .MIN_S:
			// cpu.ee_max, cpu.ee_min: fd = fs when fs >= ft (MAX) or <=
			// (MIN) as signed words, the other way round when both are
			// negative, else ft
			pick_ft, done := native.new_label(a), native.new_label(a)
			native.state_load(a, .A, fs)
			native.state_load(a, .B, ft)
			native.mov(a, .C, .A)
			native.alu(a, .And, .C, .B)
			native.alu_imm(a, .Shr, .C, 31)
			native.set_cond(a, .Ge if i.op == .MAX_S else .Le, .A, .B)
			native.alu(a, .Xor, .A, .C)
			native.br_zero(a, .A, pick_ft)
			native.state_load(a, .A, fs)
			native.jmp(a, done)
			native.bind(a, pick_ft)
			native.state_load(a, .A, ft)
			native.bind(a, done)
			native.state_store(a, fd, .A)
		case .C_EQ_S: fpu_compare(a, .Eq, fs, ft)
		case .C_LT_S: fpu_compare(a, .Lt, fs, ft)
		case .C_LE_S: fpu_compare(a, .Le, fs, ft)
		}
	case .MTSA:
		// SA = rs's low 4 bits, a byte count, kept as a bit count
		get(a, .A, rs)
		native.alu_imm(a, .And, .A, 15)
		native.alu_imm(a, .Shl, .A, 3)
		native.state_store(a, SA, .A)
	case .MFSA:
		// rd's low doubleword = SA in bytes; the high one stays
		if rd == 0 {return true}
		native.state_load(a, .A, SA)
		native.alu_imm(a, .Shr, .A, 3)
		native.state_store(a, gpr_off(rd), .A)
		native.state_store_imm(a, gpr_off(rd) + 4, 0)
	case .MTSAB, .MTSAH:
		// SA = (rs ^ imm) in bytes (MTSAB) or halfwords, as a bit count
		get(a, .A, rs)
		if imm != 0 {native.alu_imm(a, .Xor, .A, imm)}
		native.alu_imm(a, .And, .A, 15 if i.op == .MTSAB else 7)
		native.alu_imm(a, .Shl, .A, 3 if i.op == .MTSAB else 4)
		native.state_store(a, SA, .A)
	case .PADDH, .PSUBW, .PSUBB, .PMAXH, .PMINH, .PCGTH, .POR, .PNOR, .PAND, .PXOR, .PEXTLB, .PEXTUB,
	     .PEXTLH, .PEXTLW, .PEXTUW, .PCPYLD, .PCPYUD, .PPACB, .PPACH, .PCPYH, .PADDSH, .PADDUB, .PADDW,
	     .PADDUW, .PSUBH, .PADDB, .PCEQH, .PEXTUH, .PADDSB, .PSUBSB, .PSUBSH, .PADDSW, .PSUBSW, .PADDUH,
	     .PSUBUH, .PSUBUB, .PSUBUW, .PCGTB, .PCGTW, .PCEQB, .PCEQW, .PMAXW, .PMINW, .PPACW:
		if rd == 0 {return true}
		// rd = x op y, lane-wise, with the operands in the interpreter's order
		v: native.Vop
		x, y := rs, rt
		#partial switch i.op {
		case .PADDH: v = .Add16
		case .PSUBW: v = .Sub32
		case .PSUBB: v = .Sub8
		case .PMAXH: v = .Max16
		case .PMINH: v = .Min16
		case .PCGTH: v = .Gt16
		case .POR: v = .Or
		case .PNOR: v = .Nor
		case .PAND: v = .And
		case .PXOR: v = .Xor
		case .PEXTLB: v, x, y = .Zip_Lo8, rt, rs
		case .PEXTUB: v, x, y = .Zip_Hi8, rt, rs
		case .PEXTLH: v, x, y = .Zip_Lo16, rt, rs
		case .PEXTLW: v, x, y = .Zip_Lo32, rt, rs
		case .PEXTUW: v, x, y = .Zip_Hi32, rt, rs
		case .PCPYLD: v, x, y = .Zip_Lo64, rt, rs
		case .PCPYUD: v = .Zip_Hi64
		case .PPACB: v, x, y = .Even8, rt, rs
		case .PPACH: v, x, y = .Even16, rt, rs
		case .PCPYH: v, x, y = .Dup16, rt, rt
		case .PADDSH: v = .Adds16
		case .PADDUB: v = .Addu8
		case .PADDW: v = .Add32
		case .PADDUW: v = .Addu32
		case .PSUBH: v = .Sub16
		case .PADDB: v = .Add8
		case .PCEQH: v = .Eq16
		case .PEXTUH: v, x, y = .Zip_Hi16, rt, rs
		case .PADDSB: v = .Adds8
		case .PSUBSB: v = .Subs8
		case .PSUBSH: v = .Subs16
		case .PADDSW: v = .Adds32
		case .PSUBSW: v = .Subs32
		case .PADDUH: v = .Addu16
		case .PSUBUH: v = .Subu16
		case .PSUBUB: v = .Subu8
		case .PSUBUW: v = .Subu32
		case .PCGTB: v = .Gt8
		case .PCGTW: v = .Gt32
		case .PCEQB: v = .Eq8
		case .PCEQW: v = .Eq32
		case .PMAXW: v = .Max32
		case .PMINW: v = .Min32
		case .PPACW: v, x, y = .Even32, rt, rs
		}
		native.vec_load(a, .V0, gpr_off(x))
		native.vec_load(a, .V1, gpr_off(y))
		native.vec_op(a, v, .V0, .V1)
		native.vec_store(a, gpr_off(rd), .V0)
	case .PSLLH, .PSRLH, .PSRAH:
		if rd == 0 {return true}
		native.vec_load(a, .V0, gpr_off(rt))
		native.vec_shift16(a, .Shl if i.op == .PSLLH else .Shr if i.op == .PSRLH else .Sar, .V0, sa & 15)
		native.vec_store(a, gpr_off(rd), .V0)
	case .PSLLW, .PSRLW, .PSRAW:
		if rd == 0 {return true}
		native.vec_load(a, .V0, gpr_off(rt))
		native.vec_shift32(a, .Shl if i.op == .PSLLW else .Shr if i.op == .PSRLW else .Sar, .V0, sa)
		native.vec_store(a, gpr_off(rd), .V0)
	case .PABSH, .PABSW:
		if rd == 0 {return true}
		native.vec_load(a, .V1, gpr_off(rt))
		native.vec_op(a, .Abs16 if i.op == .PABSH else .Abs32, .V0, .V1)
		native.vec_store(a, gpr_off(rd), .V0)
	case .PEXEH, .PREVH, .PEXCH, .PEXEW, .PROT3W, .PEXCW:
		if rd == 0 {return true}
		// rd's lanes = rt's in the order the interpreter lists them
		native.vec_load(a, .V0, gpr_off(rt))
		#partial switch i.op {
		case .PEXEH: native.vec_shuf16(a, .V1, .V0, {2, 1, 0, 3})
		case .PREVH: native.vec_shuf16(a, .V1, .V0, {3, 2, 1, 0})
		case .PEXCH: native.vec_shuf16(a, .V1, .V0, {0, 2, 1, 3})
		case .PEXEW: native.vec_shuf32(a, .V1, .V0, {2, 1, 0, 3})
		case .PROT3W: native.vec_shuf32(a, .V1, .V0, {1, 2, 0, 3})
		case .PEXCW: native.vec_shuf32(a, .V1, .V0, {0, 2, 1, 3})
		}
		native.vec_store(a, gpr_off(rd), .V1)
	case .PINTH, .PINTEH:
		if rd == 0 {return true}
		// PINTH: rt's halfwords 0-3 interleaved with rs's 4-7, moved down
		// by a doubleword zip. PINTEH: rt's even halfwords in the low half
		// of each word, rs's in the high.
		native.vec_load(a, .V0, gpr_off(rt))
		native.vec_load(a, .V1, gpr_off(rs))
		if i.op == .PINTH {
			native.vec_op(a, .Zip_Hi64, .V1, .V1)
			native.vec_op(a, .Zip_Lo16, .V0, .V1)
		} else {
			native.vec_shift32(a, .Shl, .V0, 16)
			native.vec_shift32(a, .Shr, .V0, 16)
			native.vec_shift32(a, .Shl, .V1, 16)
			native.vec_op(a, .Or, .V0, .V1)
		}
		native.vec_store(a, gpr_off(rd), .V0)
	case .PSLLVW, .PSRLVW, .PSRAVW:
		if rd == 0 {return true}
		// The low word of each doubleword of rt shifted by that of rs (the
		// host masks the count to 5 bits as the guest does), sign-extended.
		for k in u32(0) ..< 2 {
			off := 8 * k
			if rt == 0 {native.mov_imm(a, .A, 0)} else {native.state_load(a, .A, gpr_off(rt) + off)}
			if rs == 0 {native.mov_imm(a, .B, 0)} else {native.state_load(a, .B, gpr_off(rs) + off)}
			native.alu(a, .Shl if i.op == .PSLLVW else .Shr if i.op == .PSRLVW else .Sar, .A, .B)
			native.state_store(a, gpr_off(rd) + off, .A)
			native.alu_imm(a, .Sar, .A, 31)
			native.state_store(a, gpr_off(rd) + off + 4, .A)
		}
	case .PEXT5, .PPAC5:
		if rd == 0 {return true}
		// Each field of rt's words (bit, width) isolated by a shift up and
		// one down, moved to its place and ORed into V1.
		Field :: struct {from, n, to: u32}
		EXT :: [4]Field{{0, 5, 3}, {5, 5, 11}, {10, 5, 19}, {15, 1, 31}}
		PAC :: [4]Field{{3, 5, 0}, {11, 5, 5}, {19, 5, 10}, {31, 1, 15}}
		native.vec_load(a, .V0, gpr_off(rt))
		for f, k in (EXT if i.op == .PEXT5 else PAC) {
			t: native.Vreg = .V1 if k == 0 else .V4
			native.vec_copy(a, t, .V0)
			native.vec_shift32(a, .Shl, t, 32 - f.from - f.n)
			native.vec_shift32(a, .Shr, t, 32 - f.n)
			native.vec_shift32(a, .Shl, t, f.to)
			if k != 0 {native.vec_op(a, .Or, .V1, .V4)}
		}
		native.vec_store(a, gpr_off(rd), .V1)
	case .PADSBH:
		if rd == 0 {return true}
		// rs - rt in the low doubleword, rs + rt in the high
		native.vec_load(a, .V0, gpr_off(rs))
		native.vec_load(a, .V1, gpr_off(rt))
		native.vec_copy(a, .V4, .V0)
		native.vec_op(a, .Sub16, .V0, .V1)
		native.vec_op(a, .Add16, .V4, .V1)
		native.vec_op(a, .Zip_Hi64, .V4, .V4)
		native.vec_op(a, .Zip_Lo64, .V0, .V4)
		native.vec_store(a, gpr_off(rd), .V0)
	case .PHMADH:
		// As the interpreter: the sums v in rd, and the product of the odd
		// halfwords alone, a, with them in LO = {v0, a0, v2, a2} and
		// HI = {v1, a1, v3, a3}, which are written when rd is 0 too. The
		// odd halfwords moved down by a word shift give a.
		native.vec_load(a, .V0, gpr_off(rs))
		native.vec_load(a, .V1, gpr_off(rt))
		native.vec_copy(a, .V4, .V0)
		native.vec_shift32(a, .Shr, .V4, 16)
		native.vec_op(a, .Madd16, .V0, .V1)
		native.vec_shift32(a, .Shr, .V1, 16)
		native.vec_op(a, .Madd16, .V4, .V1)
		if rd != 0 {native.vec_store(a, gpr_off(rd), .V0)}
		native.vec_copy(a, .V1, .V0)
		native.vec_op(a, .Zip_Lo32, .V1, .V4) // v0, a0, v1, a1
		native.vec_op(a, .Zip_Hi32, .V0, .V4) // v2, a2, v3, a3
		native.vec_copy(a, .V4, .V1)
		native.vec_op(a, .Zip_Lo64, .V4, .V0)
		native.vec_op(a, .Zip_Hi64, .V1, .V0)
		native.vec_store(a, LO, .V4)
		native.vec_store(a, HI, .V1)
	case .PMFHI, .PMFLO:
		if rd == 0 {return true}
		native.vec_load(a, .V0, HI if i.op == .PMFHI else LO)
		native.vec_store(a, gpr_off(rd), .V0)
	case .PMTHI, .PMTLO:
		native.vec_load(a, .V0, gpr_off(rs))
		native.vec_store(a, HI if i.op == .PMTHI else LO, .V0)
	case .PMTHL:
		// rs's words to LO's and HI's even words, alternately
		for k in u32(0) ..< 4 {
			native.state_load(a, .A, gpr_off(rs) + 4 * k)
			native.state_store(a, (HI if k & 1 != 0 else LO) + 8 * (k >> 1), .A)
		}
	case .PMFHL:
		if rd == 0 {return true}
		if sa > 1 {
			// SLW, LH, SH and the zero of any other sa: cpu.pmfhl
			native.mov_imm(a, .A, u32(rd))
			native.mov_imm(a, .B, sa)
			native.call(a, "cpu.pmfhl", .A, .B)
			return true
		}
		// LW and UW: LO's and HI's even (or odd) words, alternately
		for k in u32(0) ..< 4 {
			native.state_load(a, .A, (HI if k & 1 != 0 else LO) + 8 * (k >> 1) + 4 * sa)
			native.state_store(a, gpr_off(rd) + 4 * k, .A)
		}
	case .PDIVW, .PDIVUW:
		// As cpu.div and cpu.divu on the low word of each doubleword, into
		// that doubleword of LO and HI
		for k in u32(0) ..< 2 {
			for r in ([2]struct {dst: native.Reg, n: u8}{{.A, rs}, {.B, rt}}) {
				if r.n == 0 {native.mov_imm(a, r.dst, 0)} else {native.state_load(a, r.dst, gpr_off(r.n) + 8 * k)}
			}
			native.divide(a, i.op == .PDIVW, LO + 8 * k, HI + 8 * k)
			sx_lohi(a, 8 * k)
		}
	case .PMULTW, .PMULTUW, .PMADDW, .PMADDUW, .PMSUBW, .PMULTH, .PMADDH, .PMSUBH, .PHMSBH:
		// the cpu helper, as emit_mmi calls it
		name: string
		#partial switch i.op {
		case .PMULTW:  name = "cpu.pmultw"
		case .PMULTUW: name = "cpu.pmultuw"
		case .PMADDW:  name = "cpu.pmaddw"
		case .PMADDUW: name = "cpu.pmadduw"
		case .PMSUBW:  name = "cpu.pmsubw"
		case .PMULTH:  name = "cpu.pmulth"
		case .PMADDH:  name = "cpu.pmaddh"
		case .PMSUBH:  name = "cpu.pmsubh"
		case:          name = "cpu.phmsbh"
		}
		native.mov_imm(a, .A, u32(rd))
		native.mov_imm(a, .B, u32(rs))
		native.mov_imm(a, .C, u32(rt))
		native.call(a, name, .A, .B, .C)
	case .PDIVBW:
		native.mov_imm(a, .A, u32(rs))
		native.mov_imm(a, .B, u32(rt))
		native.call(a, "cpu.pdivbw", .A, .B)
	case .QFSRV:
		if rd == 0 {return true}
		// rd = the 128 bits at bit SA of rs:rt, as the interpreter's u128
		// shifts give: rs for SA = 128, 0 above. A shift by whole bytes,
		// 128 too, is a funnel. Any other, which only a state file
		// from before MTSA counted bytes can hold, takes for lane k
		// words q + k and q + k + 1 of rs:rt, from SA = 32q + r; the
		// second is shifted by 1 then by ~r & 31 = 31 - r, so r = 0 moves
		// nothing across without a branch.
		bits, zero, done := native.new_label(a), native.new_label(a), native.new_label(a)
		native.state_load(a, .A, SA)
		native.br_cmp_imm(a, .Geu, .A, 129, zero)
		native.mov(a, .C, .A)
		native.alu_imm(a, .And, .C, 7)
		native.br_zero(a, .C, bits, nonzero = true)
		native.alu_imm(a, .Shr, .A, 3)
		native.vec_funnel8(a, gpr_off(rd), gpr_off(rt), gpr_off(rs), "ps2.funnel")
		native.jmp(a, done)
		native.bind(a, bits)
		native.vec_load(a, .V0, gpr_off(rt))
		native.vec_store(a, 0, .V0, "ps2.funnel")
		native.vec_load(a, .V0, gpr_off(rs))
		native.vec_store(a, 16, .V0, "ps2.funnel")
		native.mov(a, .LD, .A)
		native.alu_imm(a, .And, .LD, 31)
		native.mov(a, .C, .LD)
		native.not(a, .C)
		// V1 = words q to q + 3, V2 = words q + 1 to q + 4; q <= 3, so
		// they end within the 32 bytes.
		native.alu_imm(a, .Shr, .A, 5)
		native.alu_imm(a, .Shl, .A, 2)
		native.vec_ldst_at(a, .V1, "ps2.funnel", false)
		native.alu_imm(a, .Add, .A, 4)
		native.vec_ldst_at(a, .V2, "ps2.funnel", false)
		native.vec_store(a, 0, .V1, "ps2.funnel")
		native.vec_store(a, 16, .V2, "ps2.funnel")
		for k in u32(0) ..< 4 {
			native.imp_load(a, .A, "ps2.funnel", 4 * k)
			native.imp_load(a, .B, "ps2.funnel", 16 + 4 * k)
			native.alu(a, .Shr, .A, .LD)
			native.alu_imm(a, .Shl, .B, 1)
			native.alu(a, .Shl, .B, .C)
			native.alu(a, .Or, .A, .B)
			native.state_store(a, gpr_off(rd) + 4 * k, .A)
		}
		native.jmp(a, done)
		native.bind(a, zero)
		for k in u32(0) ..< 4 {native.state_store_imm(a, gpr_off(rd) + 4 * k, 0)}
		native.bind(a, done)
	case .MFC0:
		if rt == 0 {return true}
		if rd == 25 {return false} // the performance counters
		if rd == 15 {
			native.mov_imm(a, .A, 0x2e20) // PRId, as the interpreter
		} else {
			if rd == 9 {
				// Count: what a loop reads here is not in the state the spin
				// probe compares.
				native.mov_imm(a, .A, 1) // cpu.SPIN_SIDE
				native.imp_store(a, "cpu.spin_dirty", .A)
			}
			native.state_load(a, .A, CYCLES if rd == 9 else COP0 + 4 * u32(rd))
			if rd == 9 { // less its base (cpu.count_read)
				native.state_load(a, .B, COP0 + 4 * 9)
				native.alu(a, .Sub, .A, .B)
			}
		}
		put_sx(a, rt, .A)
	case .DI:
		native.state_load(a, .A, COP0 + 4 * 12)
		native.alu_imm(a, .And, .A, ~u32(0x10000))
		native.state_store(a, COP0 + 4 * 12, .A)
	case .MTC0:
		if rd == 25 {return false} // the performance counters
		get(a, .A, rt)
		if rd == 9 {
			// Count: the base moves (cpu.count_write) with the cycles, so on
			// every pass of a loop.
			native.state_load(a, .B, CYCLES)
			native.alu(a, .Sub, .B, .A)
			native.state_store(a, COP0 + 4 * 9, .B)
			native.mov_imm(a, .A, 1) // cpu.SPIN_SIDE
			native.imp_store(a, "cpu.spin_dirty", .A)
		} else {
			native.state_store(a, COP0 + 4 * u32(rd), .A)
		}
	case .ERET:
		// lower returns after it; leave ERL if set, else EXL
		erl, done := native.new_label(a), native.new_label(a)
		native.state_load(a, .A, COP0 + 4 * 12)
		native.mov(a, .B, .A)
		native.alu_imm(a, .And, .B, 4)
		native.br_zero(a, .B, erl, nonzero = true)
		native.alu_imm(a, .And, .A, ~u32(2))
		native.jmp(a, done)
		native.bind(a, erl)
		native.alu_imm(a, .And, .A, ~u32(4))
		native.bind(a, done)
		native.state_store(a, COP0 + 4 * 12, .A)
	case .CFC1:
		if rt == 0 {return true}
		if rd < 16 {
			native.mov_imm(a, .A, 0x2e30)
		} else {
			native.state_load(a, .A, FCR31)
			native.alu_imm(a, .Or, .A, isa.FCR31_ONES)
		}
		put_sx(a, rt, .A)
	case .CTC1:
		if rd != 31 {return true}
		get(a, .A, rt)
		native.alu_imm(a, .And, .A, isa.FCR31_WRITE)
		native.state_store(a, FCR31, .A)
	case .C_F_S:
		native.state_load(a, .A, FCR31)
		native.alu_imm(a, .And, .A, ~u32(0x800000)) // FCR31_C
		native.state_store(a, FCR31, .A)
	case .EI:
		native.call(a, "kernel.ei")
	case .SYSCALL:
		call_imm(a, "kernel.syscall", i.pc)
	case .BREAK:
		native.mov_imm(a, .A, i.pc)
		native.mov_imm(a, .B, i.w)
		native.call(a, "cpu.brk", .A, .B)
	case .TGE, .TGEU, .TLT, .TLTU, .TEQ, .TNE, .TRAPI:
		cmp, negate, by_imm, ok := trap_test(i)
		if !ok {return true}
		// (B, LD) = rt or the immediate; A = cmp, then cpu.trap unless it
		// says no. Nothing is written on the way.
		if by_imm {
			native.mov_imm(a, .B, simm)
			native.mov_imm(a, .LD, simm_hi)
		} else {
			get(a, .B, rt)
			get(a, .LD, rt, high = true)
		}
		if cmp == .Eq {
			get(a, .A, rs)
			native.alu(a, .Xor, .A, .B)
			get(a, .C, rs, high = true)
			native.alu(a, .Xor, .C, .LD)
			native.alu(a, .Or, .A, .C)
			native.set_cond_imm(a, .Eq, .A, 0)
		} else {
			less64_cond(a, rs, cmp == .Lt)
		}
		if negate {native.alu_imm(a, .Xor, .A, 1)}
		skip := native.new_label(a)
		native.br_zero(a, .A, skip)
		call_imm(a, "cpu.trap", i.pc)
		native.bind(a, skip)
	// No TLB: nothing, as the interpreter.
	case .SYNC, .CACHE, .PREF, .TLBR, .TLBWI, .TLBWR, .TLBP:
	case:
		return false
	}
	return true
}

// The operations of import cpu.fpu_slow, as cpu.Fpu_Op numbers them
// (tests/ee_native checks).
Fpu_Op :: enum u32 {Add, Sub, Mul, Div, Sqrt, Madd, Msub, Exact_Add, Exact_Sub, Exact_Mul, Exact_Madd, Exact_Msub}

// A = cpu.fpu_sqrt of the f32 bits in A: exponent 0 gives +0, and 255,
// which the EE reads as a number, the root of |A| / 4 with the exponent
// one higher. Any other root is sqrtss of |A|: the f64 root rounded to f32
// is the f32 root, as 53 >= 2 * 24 + 2. Neither the operand nor the root
// is denormal, so FTZ and DAZ don't matter, but this relies on the host's
// default round to nearest, as fpu_calc does. Uses C.
@(private = "file")
fpu_root :: proc(a: ^native.Asm) {
	zero, root, done := native.new_label(a), native.new_label(a), native.new_label(a)
	native.alu_imm(a, .And, .A, 0x7fffffff)
	native.mov(a, .C, .A)
	native.alu_imm(a, .And, .C, 0x7f800000)
	native.br_zero(a, .C, zero)
	native.br_cmp_imm(a, .Ne, .C, 0x7f800000, root)
	native.alu_imm(a, .Sub, .A, 0x01000000)
	native.float_sqrt(a, .A)
	native.alu_imm(a, .Add, .A, 0x00800000)
	native.jmp(a, done)
	native.bind(a, root)
	native.float_sqrt(a, .A)
	native.jmp(a, done)
	native.bind(a, zero)
	native.mov(a, .A, .C)
	native.bind(a, done)
}

// Go to l when the f32 bits in r have exponent 0 or 255 and are not +-0, as
// cpu.fspecial; uses C.
//
// A wide Asm (x86-64 SysV) tests 2t, t the bits less the sign, in place of
// t, with no mask: add C, C drops the sign and sets ZF when t is 0, as the
// and's test did. With x = t - 0x00800000 (mod 2^32), 2t - 0x01000000 is
// 2x (mod 2^32). For t >= 0x00800000, x is at most 0x7f7fffff, so 2x does
// not wrap and x >= 0x7f000000 when 2x >= 0xfe000000. For t below it, x is
// 0xff800000 or more and 2x (mod 2^32) 0xff000000 or more: both special.
@(private = "file")
br_fspecial :: proc(a: ^native.Asm, r: native.Reg, l: native.Label) {
	ok := native.new_label(a)
	native.mov(a, .C, r)
	if a.wide {
		native.br_double_zero(a, .C, ok)
		native.alu_imm(a, .Sub, .C, 0x01000000)
		native.br_cmp_imm(a, .Geu, .C, 0xfe000000, l)
		native.bind(a, ok)
		return
	}
	native.alu_imm(a, .And, .C, 0x7fffffff)
	native.br_zero(a, .C, ok)
	native.alu_imm(a, .Sub, .C, 0x00800000)
	native.br_cmp_imm(a, .Geu, .C, 0x7f000000, l)
	native.bind(a, ok)
}

// A = A op B on f32 bits, as cpu.fpu_add, fpu_sub, fpu_mul and fpu_div
// with a divisor of nonzero exponent: the host's result unless an operand
// or the result is special, then cpu.fpu_slow's, which a Mul has inline
// (fpu_mul_special) and an Add or Sub too when an operand or the result
// has exponent 255 (fpu_wide). Uses B, C and LD. On x86-64 SysV that
// special path is one routine per op that every site calls (call_shared).
// A Madd or Msub is the Add or Sub of a product in B, which it gives alone
// where that went past the largest value. With fpu_exact all but a Div is
// a call.
@(private = "file")
fpu_calc :: proc(a: ^native.Asm, v: native.Vop, op: Fpu_Op) {
	if fpu_exact {
		#partial switch op {
		case .Add: fpu_exact_call(a, .Exact_Add); return
		case .Sub: fpu_exact_call(a, .Exact_Sub); return
		case .Mul: fpu_exact_call(a, .Exact_Mul); return
		case .Madd: fpu_exact_call(a, .Exact_Madd); return
		case .Msub: fpu_exact_call(a, .Exact_Msub); return
		}
	}
	if a.arch == .Wasm32 {
		native.fpu_op(a, v, product = op == .Madd || op == .Msub)
		return
	}
	slow, done := native.new_label(a), native.new_label(a)
	native.mov(a, .LD, .A)
	native.float_op(a, v, .LD, .B)
	br_fspecial(a, .A, slow)
	br_fspecial(a, .B, slow)
	br_fspecial(a, .LD, slow)
	native.mov(a, .A, .LD)
	native.jmp(a, done)
	native.bind(a, slow)
	if a.arch == .X64_SysV {
		body: proc(a: ^native.Asm, done: native.Label)
		#partial switch op {
		case .Madd: body = fpu_rare_madd
		case .Msub: body = fpu_rare_msub
		case .Add: body = fpu_rare_add
		case .Sub: body = fpu_rare_sub
		case .Mul: body = fpu_rare_mul
		case .Div: body = fpu_rare_div
		case: panic("r5900: fpu_calc of a root or an exact operation")
		}
		native.call_shared(a, body, host = op != .Mul)
	} else {
		fpu_rare(a, op, done)
	}
	native.bind(a, done)
}

// arm64: V2 = V0 op V1 as fpu_calc, from the fields at fs and ft for a Mul or
// Div, whose divisor may have exponent 0 here. What the host's result may be
// wrong for (native.a64_f32_op), zeros among it, is out of line: fpu_calc's
// tests, and its path for what is special. Uses A, B, C and LD.
@(private = "file")
fpu_arm :: proc(a: ^native.Asm, v: native.Vop, op: Fpu_Op, fs: u32 = 0, ft: u32 = 0) {
	far, done := native.out_of_line(a, proc(a: ^native.Asm) {
		op := Fpu_Op(a.cold_arg)
		slow, done := native.new_label(a), native.new_label(a)
		native.a64_f32_get(a, .A, .V0)
		native.a64_f32_get(a, .B, .V1)
		native.a64_f32_get(a, .LD, .V2)
		if op == .Div {
			calc := native.new_label(a)
			native.mov(a, .C, .B)
			native.alu_imm(a, .And, .C, 0x7f800000)
			native.br_zero(a, .C, calc, nonzero = true)
			native.alu(a, .Xor, .A, .B)
			native.alu_imm(a, .And, .A, 0x80000000)
			native.alu_imm(a, .Or, .A, 0x7fffffff) // FMAX
			native.jmp(a, done)
			native.bind(a, calc)
		}
		br_fspecial(a, .A, slow)
		br_fspecial(a, .B, slow)
		br_fspecial(a, .LD, slow)
		native.mov(a, .A, .LD)
		native.jmp(a, done)
		native.bind(a, slow)
		fpu_rare(a, op, done)
		native.bind(a, done)
		native.a64_f32_put(a, .V2, .A)
	}, u32(op), calls = true)
	native.a64_f32_op(a, v, fs, ft, far)
	native.bind(a, done)
}

// A = cpu.fpu_slow of the exact op of A and B. Uses C.
@(private = "file")
fpu_exact_call :: proc(a: ^native.Asm, op: Fpu_Op) {
	native.mov_imm(a, .C, u32(op))
	native.call(a, "cpu.fpu_slow", .A, .B, .C)
}

@(private = "file")
fpu_rare_madd :: proc(a: ^native.Asm, done: native.Label) {fpu_rare(a, .Madd, done)}
@(private = "file")
fpu_rare_msub :: proc(a: ^native.Asm, done: native.Label) {fpu_rare(a, .Msub, done)}
@(private = "file")
fpu_rare_add :: proc(a: ^native.Asm, done: native.Label) {fpu_rare(a, .Add, done)}
@(private = "file")
fpu_rare_sub :: proc(a: ^native.Asm, done: native.Label) {fpu_rare(a, .Sub, done)}
@(private = "file")
fpu_rare_mul :: proc(a: ^native.Asm, done: native.Label) {fpu_rare(a, .Mul, done)}
@(private = "file")
fpu_rare_div :: proc(a: ^native.Asm, done: native.Label) {fpu_rare(a, .Div, done)}

// fpu_calc's path for a special operand or result, from A, B and the
// host's result in LD: A = cpu.fpu_slow's result, then on to done, or
// falling through to it.
@(private = "file")
fpu_rare :: proc(a: ^native.Asm, op: Fpu_Op, done: native.Label) {
	sub := op == .Sub || op == .Msub
	#partial switch op {
	case .Mul:
		fpu_mul_special(a, done)
		return
	case .Add, .Sub, .Madd, .Msub:
		if op == .Madd || op == .Msub {
			// A product of +-FMAX went past the largest value: it is the
			// result, whatever the accumulator holds.
			sum := native.new_label(a)
			native.mov(a, .C, .B)
			native.alu_imm(a, .And, .C, 0x7fffffff)
			native.br_cmp_imm(a, .Ne, .C, 0x7fffffff, sum)
			native.mov(a, .A, .B)
			if sub {native.alu_imm(a, .Xor, .A, 0x80000000)}
			native.jmp(a, done)
			native.bind(a, sum)
		}
		wide, call := native.new_label(a), native.new_label(a)
		for r in ([?]native.Reg{.A, .B, .LD}) {
			native.mov(a, .C, r)
			native.alu_imm(a, .And, .C, 0x7f800000)
			native.br_cmp_imm(a, .Eq, .C, 0x7f800000, wide)
		}
		native.jmp(a, call)
		native.bind(a, wide)
		fpu_wide(a, sub)
		native.jmp(a, done)
		native.bind(a, call)
	}
	native.mov_imm(a, .C, u32(op))
	native.call(a, "cpu.fpu_slow", .A, .B, .C)
}

// A = cpu.fpu_wide of A and B, B negated first for a Sub: the host sum of
// the halves, an operand of exponent 0 or 1 halved to +-0, then a sum of
// exponent 0 as it is, 255 as +-FMAX, else with the exponent put back.
// Uses B and C.
@(private = "file")
fpu_wide :: proc(a: ^native.Asm, sub: bool) {
	if sub {native.alu_imm(a, .Xor, .B, 0x80000000)}
	for r in ([?]native.Reg{.A, .B}) {
		tiny, next := native.new_label(a), native.new_label(a)
		native.mov(a, .C, r)
		native.alu_imm(a, .And, .C, 0x7f800000)
		native.br_cmp_imm(a, .Ltu, .C, 0x01000000, tiny)
		native.alu_imm(a, .Sub, r, 0x00800000)
		native.jmp(a, next)
		native.bind(a, tiny)
		native.alu_imm(a, .And, r, 0x80000000)
		native.bind(a, next)
	}
	native.float_op(a, .Fadd, .A, .B)
	done, fmax := native.new_label(a), native.new_label(a)
	native.mov(a, .C, .A)
	native.alu_imm(a, .And, .C, 0x7f800000)
	native.br_zero(a, .C, done)
	native.br_cmp_imm(a, .Eq, .C, 0x7f800000, fmax)
	native.alu_imm(a, .Add, .A, 0x00800000)
	native.jmp(a, done)
	native.bind(a, fmax)
	native.alu_imm(a, .Or, .A, 0x7fffffff) // FMAX
	native.bind(a, done)
}

// cpu.fpu_mul's special cases for A * B, the host's product in LD: +-0
// when an operand or LD has exponent 0; else, with B swapped into A when
// B has exponent 255, A = the product with A one exponent lower and the
// exponent put back, or +-FMAX from 2^129. Then on to done. Uses B, C and
// LD.
@(private = "file")
fpu_mul_special :: proc(a: ^native.Asm, done: native.Label) {
	zero, fmax, keep := native.new_label(a), native.new_label(a), native.new_label(a)
	for r in ([?]native.Reg{.A, .B, .LD}) {
		native.mov(a, .C, r)
		native.alu_imm(a, .And, .C, 0x7f800000)
		native.br_zero(a, .C, zero)
	}
	native.mov(a, .C, .B)
	native.alu_imm(a, .And, .C, 0x7f800000)
	native.br_cmp_imm(a, .Ne, .C, 0x7f800000, keep)
	native.mov(a, .C, .A)
	native.mov(a, .A, .B)
	native.mov(a, .B, .C)
	native.bind(a, keep)
	native.mov(a, .C, .A)
	native.alu(a, .Xor, .C, .B)
	native.alu_imm(a, .And, .C, 0x80000000)
	native.alu_imm(a, .Sub, .A, 0x00800000)
	native.float_op(a, .Fmul, .A, .B)
	native.mov(a, .LD, .A)
	native.alu_imm(a, .And, .LD, 0x7f800000)
	native.br_cmp_imm(a, .Eq, .LD, 0x7f800000, fmax)
	native.alu_imm(a, .Add, .A, 0x00800000)
	native.jmp(a, done)
	native.bind(a, fmax)
	native.mov(a, .A, .C)
	native.alu_imm(a, .Or, .A, 0x7fffffff) // FMAX
	native.jmp(a, done)
	native.bind(a, zero)
	native.alu(a, .Xor, .A, .B)
	native.alu_imm(a, .And, .A, 0x80000000)
	native.jmp(a, done)
}

// The f32 field at to = the one at fs op the one at ft, as fpu_calc; a
// Div by a divisor of exponent 0 gives +-FMAX with the sign of fs xor ft,
// as cpu.fpu_div.
@(private = "file")
fpu_arith :: proc(a: ^native.Asm, v: native.Vop, op: Fpu_Op, to, fs, ft: u32) {
	if a.arch == .Arm64 && (!fpu_exact || op == .Div) {
		native.a64_f32_ldst(a, .V0, fs, false)
		native.a64_f32_ldst(a, .V1, ft, false)
		fpu_arm(a, v, op, fs, ft)
		native.a64_f32_ldst(a, .V2, to, true)
		return
	}
	native.state_load(a, .A, fs)
	native.state_load(a, .B, ft)
	if op != .Div {
		fpu_calc(a, v, op)
	} else {
		calc, done := native.new_label(a), native.new_label(a)
		native.mov(a, .C, .B)
		native.alu_imm(a, .And, .C, 0x7f800000)
		native.br_zero(a, .C, calc, nonzero = true)
		native.alu(a, .Xor, .A, .B)
		native.alu_imm(a, .And, .A, 0x80000000)
		native.alu_imm(a, .Or, .A, 0x7fffffff) // FMAX
		native.jmp(a, done)
		native.bind(a, calc)
		fpu_calc(a, v, op)
		native.bind(a, done)
	}
	native.state_store(a, to, .A)
}

// r = cpu.fkey of the f32 bits in r: 0 for exponent 0, else the magnitude
// bits, negated when the sign is set. Uses C.
@(private = "file")
fkey :: proc(a: ^native.Asm, r: native.Reg) {
	if a.arch == .Arm64 {
		native.a64_f32_key(a, r)
		return
	}
	keep := native.new_label(a)
	native.mov(a, .C, r)
	native.alu_imm(a, .Sar, .C, 31)
	native.alu_imm(a, .And, r, 0x7fffffff)
	native.br_cmp_imm(a, .Geu, r, 0x00800000, keep)
	native.mov_imm(a, r, 0)
	native.bind(a, keep)
	native.alu(a, .Xor, r, .C)
	native.alu(a, .Sub, r, .C)
}

// FCR31's C bit = fkey(fs) c fkey(ft), as cpu.fcond.
@(private = "file")
fpu_compare :: proc(a: ^native.Asm, c: native.Cond, fs, ft: u32) {
	native.state_load(a, .A, fs)
	fkey(a, .A)
	native.state_load(a, .B, ft)
	fkey(a, .B)
	native.set_cond(a, c, .A, .B)
	if a.arch == .Arm64 {
		native.a64_state_bit(a, FCR31, 23)
		return
	}
	native.alu_imm(a, .Shl, .A, 23) // FCR31_C
	native.state_load(a, .B, FCR31)
	native.alu_imm(a, .And, .B, ~u32(0x800000))
	native.alu(a, .Or, .B, .A)
	native.state_store(a, FCR31, .B)
}

// The import holding VU0 control register n (16 up) as vu.vu0_ctrl_read
// reads it (read) or vu0_ctrl_write writes it, else false: the read-only
// ones on a write, and those that read as 0. The caller masks a write to
// the bits the register has and shifts TPC down to pairs; a write to
// CMSAR1 is its own.
@(private = "file")
vu0_ctrl :: proc(n: u8, read: bool) -> (string, bool) {
	switch n {
	case 16: return "vu.status", true
	case 17: return "vu.mac", read
	case 18: return "vu.clip", true
	case 20: return "vu.r", true
	case 21: return "vu.i", true
	case 22: return "vu.q", true
	case 26: return "vu.tpc", read
	case 27: return "vu.cmsar", true
	case 31: return "vu.cmsar1", read
	}
	return "", false
}

// Code for a non-control-transfer instruction, as emit_op; slow when it
// calls the interpreter.
@(private = "file")
op :: proc(a: ^native.Asm, i: Insn) -> (slow: bool) {
	if i.op == .SLL && i.w == 0 {return} // nop
	if i.op == .VU0 {
		// vu.vu0_macro, as emit_op calls it, for what native_macro leaves
		if vu.native_macro(a, i.w) {return}
		call_imm(a, "vu.macro", i.w)
		return true
	}
	if inline_op(a, i) {return}
	interp(a, i)
	return true
}

// Call the interpreter for i.
@(private = "file")
interp :: proc(a: ^native.Asm, i: Insn) {
	native.mov_imm(a, .A, i.pc)
	native.mov_imm(a, .B, i.w)
	if i.op == .INVALID {
		native.call(a, "cpu.bad_insn", .A, .B)
	} else {
		native.mov_imm(a, .C, u32(i.op))
		native.call(a, "ps2.exec_op", .A, .B, .C)
	}
}

// T = the condition of branch i, 1 or 0, from the words of its registers.
@(private = "file")
branch_cond :: proc(a: ^native.Asm, i: Insn) {
	if branch_always(i) {
		native.mov_imm(a, .T, 1)
		return
	}
	// T = rs c rt as signed doublewords, rt 0 for $zero; rs is not $zero
	// unless rt is, when the answer is c's of 0 with 0.
	cmp64 :: proc(a: ^native.Asm, c: native.Cond, rs, rt: u8) {
		if rs == 0 && rt == 0 {
			native.mov_imm(a, .T, 1 if c == .Eq || c == .Le else 0)
			return
		}
		native.state64_cond(a, c, .T, gpr_off(rs), gpr_off(rt), zero = rt == 0)
	}
	rs, rt := i.rs, i.rt
	#partial switch i.op {
	case .BEQ, .BEQL, .BNE, .BNEL:
		if rs == 0 {rs, rt = rt, rs} // equality is symmetric
		cmp64(a, .Eq if i.op == .BEQ || i.op == .BEQL else .Ne, rs, rt)
	case .BLEZ, .BLEZL:
		cmp64(a, .Le, rs, 0)
	case .BGTZ, .BGTZL:
		cmp64(a, .Gt, rs, 0)
	case .BLTZ, .BLTZL, .BLTZAL, .BLTZALL:
		// Wide: the sign of the doubleword, compared in place.
		if (a.wide || a.arch == .Wasm32) && rs != 0 {
			cmp64(a, .Lt, rs, 0)
			return
		}
		get(a, .T, rs, high = true)
		native.set_cond_imm(a, .Lt, .T, 0)
	case .BGEZ, .BGEZL, .BGEZAL, .BGEZALL:
		if (a.wide || a.arch == .Wasm32) && rs != 0 {
			cmp64(a, .Ge, rs, 0)
			return
		}
		get(a, .T, rs, high = true)
		native.set_cond_imm(a, .Ge, .T, 0)
	case .BC1F, .BC1FL, .BC1T, .BC1TL:
		native.state_load(a, .T, FCR31)
		native.alu_imm(a, .And, .T, 0x800000)
		native.set_cond_imm(a, .Eq if i.op == .BC1F || i.op == .BC1FL else .Ne, .T, 0)
	case:
		// COP0/COP2 condition lines
		call_imm(a, "ps2.bc_cond", i.w)
		native.mov(a, .T, .A)
	}
}

// Why wasm32 code left for the FLAT runner (ps2/interp_flat.odin), in
// cpu.native_exit: cpu.Native_Exit_Reason, whose values ps2/native.odin
// checks.
@(private = "file")
Exit :: enum u32 {
	None,   // go on at pc
	Events, // run the due events, then go on at pc (back: a backward jr's)
	Call,   // call pc, returning to arg
	Return, // `jr $ra` to pc
	Sys,    // the SYSCALL before pc
	Eret,   // ERET ran
}

// Field offsets in cpu.Native_Exit; the loader checks them.
@(private = "file")
EXIT_PC :: 4
@(private = "file")
EXIT_ARG :: 8
@(private = "file")
EXIT_BACK :: 12

// wasm32: leave for the FLAT runner with reason, pc in register pc, arg
// (Call) and back in B (Events). Each reason sets only the fields it uses.
@(private = "file")
exit :: proc(a: ^native.Asm, reason: Exit, pc := native.Reg.T, arg: u32 = 0) {
	native.mov_imm(a, .C, u32(reason))
	native.imp_store(a, "cpu.native_exit", .C)
	if reason != .Eret {native.imp_store(a, "cpu.native_exit", pc, EXIT_PC)}
	if reason == .Call {
		native.mov_imm(a, .C, arg)
		native.imp_store(a, "cpu.native_exit", .C, EXIT_ARG)
	}
	if reason == .Events {native.imp_store(a, "cpu.native_exit", .B, EXIT_BACK)}
	native.ret(a)
}

// The deepest in-line calls go, cpu.WASM_CALL_MAX: ps2/native.odin checks.
WASM_CALL_MAX :: 64

// wasm32: the shared routine of the in-line calls (native.inline_call):
// the FLAT runner's entry checks (no events due, no mods, native code at
// the target: in the call table, else learned code the runner would run
// there (ps2.learned_entry), under WASM_CALL_MAX deep) and its return
// check (a `jr $ra` to the link with the caller's sp, as flat_return
// makes, with no frame left from deeper in); a callee leaving any other
// way leaves its frame (cpu.wasm_pend).
@(private = "file")
WASM_CALL := native.Wasm_Call {
	state       = "cpu.state",
	cycles      = CYCLES,
	sp          = R0 + GPR * u32(isa.GPR_SLOT[29]),
	next_event  = "cpu.next_event",
	events      = "kernel.events_in_place",
	mod_on      = "cpu.mod_on",
	depth       = "cpu.wasm_depth",
	max_depth   = WASM_CALL_MAX,
	table       = "cpu.fn_table",
	text_lo     = "cpu.text_lo",
	exit        = "cpu.native_exit",
	exit_pc     = EXIT_PC,
	exit_arg    = EXIT_ARG,
	exit_call   = u32(Exit.Call),
	exit_return = u32(Exit.Return),
	pend        = "cpu.wasm_pend",
	resolve     = "ps2.learned_entry",
	pending     = "cpu.wasm_npending",
	fast        = "cpu.wasm_fast_calls",
	returns     = "cpu.flat_returns",
	exit_none   = u32(Exit.None),
	jumps       = "cpu.wasm_fast_jumps",
	fall        = {"cpu.wasm_fall_events", "cpu.wasm_fall_mod", "cpu.wasm_fall_depth", "cpu.wasm_fall_nil"},
}

// wasm32: when events are due, run them in place (back B), else leave to
// run them with pc t. Loses A.
@(private = "file")
events_exit :: proc(a: ^native.Asm, t: native.Reg) {
	skip := native.new_label(a)
	native.br_state64_below_field(a, CYCLES, NEXT_EVENT, skip)
	native.call(a, "kernel.events_in_place", .B)
	native.br_zero(a, .A, skip, nonzero = true)
	exit(a, .Events, t)
	native.bind(a, skip)
}

// wasm32: the SYSCALL at pc, run in place, else leave to run it (the
// block at pc + 4 goes on after either). Loses A and T.
@(private = "file")
sys_exit :: proc(a: ^native.Asm, pc: u32) {
	skip := native.new_label(a)
	native.mov_imm(a, .A, pc)
	native.call(a, "kernel.sys_in_place", .A)
	native.br_zero(a, .A, skip, nonzero = true)
	native.mov_imm(a, .T, pc + 4)
	exit(a, .Sys)
	native.bind(a, skip)
}

// pc = t from the instruction at pc: the block at t, or outside the
// function's blocks (jump_out; learned: ps2.learned_goto, which goes on in
// the function's run as the Goto_Reg miss and a static jump out of the
// words do, not in a fresh one whose `jr $ra` would take $ra as its own).
@(private = "file")
go :: proc(a: ^native.Asm, f: ^Func, labels: map[u32]native.Label, pc, t: u32, learned: bool) {
	if l, ok := labels[t]; ok {
		native.jmp(a, l)
		return
	}
	if a.arch == .Wasm32 {
		native.mov_imm(a, .T, t)
		native.inline_jump(a, WASM_CALL, .T)
		return
	}
	if learned {
		native.mov_imm(a, .A, pc)
		native.mov_imm(a, .B, t)
		native.call_leave(a, UNWINDING, "ps2.learned_goto", .A, .B)
		native.ret(a)
		return
	}
	native.mov_imm(a, .A, f.entry)
	native.mov_imm(a, .B, t)
	jump_out(a, learned)
}

// The tail call of cpu.jump_unknown with the function's entry in A and the
// address in B, then the return. A learned function tests cpu.state.unwinding
// after it as after a call: the code it ran may unwind to the function's
// own call (ps2 learned_left), which the plain return would not end.
@(private = "file")
jump_out :: proc(a: ^native.Asm, learned: bool) {
	if learned {
		native.call_leave(a, UNWINDING, "cpu.jump_unknown", .A, .B)
	} else {
		native.call(a, "cpu.jump_unknown", .A, .B)
	}
	native.ret(a)
}

// The guest registers a wide Asm's function keeps in host ones
// (native.set_cached): the CACHE_MAX the steps name most, but $zero and
// any a 128-bit access reaches (LQ, SQ, QMFC2, QMTC2, MMI), which would go
// through the state around each access, and any named no more often than
// the function has sync points (cache_syncs), each of which stores or
// loads every cached one. Counts, not costs: an operand in a loop counts
// once.
@(private = "file")
Cache_Choice :: struct {
	offs: [native.CACHE_MAX]u32,
	n:    int,
}

@(private = "file")
cache_choice :: proc(steps: []Step) -> (c: Cache_Choice) {
	count: [32]int
	vec: [32]bool
	syncs := 1 // the entry's loads
	for s in steps {
		i := s.i
		syncs += cache_syncs(s)
		#partial switch s.kind {
		case .Op:
			major := i.w >> 26
			if i.op == .LQ || i.op == .SQ || i.op == .QMFC2 || i.op == .QMTC2 {
				vec[i.rt] = true
				continue
			}
			if major == 0x1c { // MMI
				vec[i.rs], vec[i.rt], vec[i.rd] = true, true, true
				continue
			}
			count[i.rs] += 1
			count[i.rt] += 1
			if major == 0 {count[i.rd] += 1} // SPECIAL: rd is a register
		case .Branch:
			count[i.rs] += 1
			count[i.rt] += 1
		case .Link, .Jump_Reg:
			if s.n < 32 {count[s.n] += 1}
		}
	}
	// $zero is never picked; left counted, its count (every nop names it
	// three times) would be the bar the others must pass.
	count[0] = 0
	regs: [native.CACHE_MAX]u32
	for _ in 0 ..< native.CACHE_MAX {
		best := 0
		for r in 1 ..< 32 {
			if !vec[r] && count[r] > count[best] {best = r}
		}
		if best == 0 || count[best] <= syncs {break}
		regs[c.n] = u32(best)
		count[best] = 0
		c.n += 1
	}
	// set_cached wants the offsets sorted; GPR_SLOT does not keep register
	// order, so sort the offsets, not the registers.
	for r, k in regs[:c.n] {c.offs[k] = gpr_off(r)}
	coldsort.sort(c.offs[:c.n])
	return
}

// At most this many guest registers a wasm32 function keeps in locals.
WASM_EE_LOCALS :: #config(WASM_EE_LOCALS, 16)

// The guest registers and FPRs a wasm32 function keeps in locals
// (native.field_locals), as cache_choice picks a wide Asm's, but counting
// what a step in a loop costs 8 times one outside it: the entry, each exit
// and each call store and load every one, so only a function that loops
// between them gains. $ra stays in the state, where the runtime reads it
// (ps2/bus.odin's GIF_STAT).
@(private = "file")
wasm_locals :: proc(a: ^native.Asm, steps: []Step) {
	WORDS :: 33 // FPRs and ACC
	at := make(map[u32]int, context.temp_allocator)
	for s, k in steps {if s.kind == .Case {at[s.target] = k}}
	weight := make([]int, len(steps), context.temp_allocator)
	for &w in weight {w = 1}
	last := make(map[int]int, context.temp_allocator) // a loop's end, by its start
	heads := make([dynamic]int, context.temp_allocator)
	for s, k in steps {
		if s.kind != .Goto {continue}
		h, ok := at[s.target]
		if !ok || h > k {continue}
		if h not_in last {append(&heads, h)}
		last[h] = k
	}
	if len(heads) == 0 {return}
	for h in heads {
		for k in h ..= last[h] {weight[k] = min(weight[k] * 8, 512)}
	}
	count: [32 + WORDS]int // the GPRs, then the FPRs and ACC
	vec: [32]bool
	syncs := 1
	for s, k in steps {
		i, w := s.i, weight[k]
		// An FPU op's rare path is a routine here, not a call (but
		// for fpu_exact's).
		if s.kind != .Op || i.w >> 26 != 0x11 || fpu_exact {syncs += w * cache_syncs(s)}
		#partial switch s.kind {
		case .Op:
			major := i.w >> 26
			#partial switch i.op {
			case .LQ, .SQ, .QMFC2, .QMTC2:
				vec[i.rt] = true
				count[i.rs] += w if i.op == .LQ || i.op == .SQ else 0
				continue
			case .LWC1, .SWC1:
				count[i.rs] += w
				count[32 + int(i.rt)] += w
				continue
			case .MFC1, .MTC1:
				count[i.rt] += w
				count[32 + int(i.rd)] += w
				continue
			case .MADD, .MADDU, .MADD1, .MADDU1, .MULT1, .MULTU1, .DIV1, .DIVU1, .MFHI1, .MFLO1, .MTHI1, .MTLO1, .PLZCW:
				count[i.rs] += w
				count[i.rt] += w
				count[i.rd] += w
				continue
			}
			if major == 0x1c {
				vec[i.rs], vec[i.rt], vec[i.rd] = true, true, true
				continue
			}
			if major == 0x11 { // COP1: fs, ft and fd
				if i.op == .CFC1 || i.op == .CTC1 {
					count[i.rt] += w
					continue
				}
				for n in ([3]int{int(i.rd), int(i.rt), int(i.sa)}) {count[32 + n] += w}
				#partial switch i.op {
				case .ADDA_S, .SUBA_S, .MULA_S, .MADD_S, .MSUB_S, .MADDA_S, .MSUBA_S: count[64] += w
				}
				continue
			}
			count[i.rs] += w
			count[i.rt] += w
			if major == 0 {count[i.rd] += w}
		case .Branch:
			count[i.rs] += w
			count[i.rt] += w
		case .Jump_Reg:
			if s.n < 32 {count[s.n] += w}
		}
	}
	count[0], count[31] = 0, 0
	wide, narrow: [dynamic; WASM_EE_LOCALS]u32
	for len(wide) + len(narrow) < WASM_EE_LOCALS {
		best := 0
		for n, r in count {
			if n > count[best] && (r >= 32 || !vec[r]) {best = r}
		}
		if best == 0 || count[best] <= 2 * syncs {break}
		count[best] = 0
		if best < 32 {append(&wide, gpr_off(best))} else {append(&narrow, FPR + 4 * u32(best - 32))}
	}
	native.field_locals(a, wide[:], narrow[:])
}

// The sync points of step s, as native_func emits it on a wide Asm: the
// calls (of guest functions and the host's), the exits and the due-events
// checks, around each of which the cached registers go to the state and
// back (native.cache_sync). The host calls are the ones op and inline_op
// make for the operation itself; ps2.exec_op's fallback is not counted.
@(private = "file")
cache_syncs :: proc(s: Step) -> int {
	#partial switch s.kind {
	case .Call, .Call_Reg, .Return, .Goto_Reg, .Leave:
		return 1
	case .Goto:
		return 1 if s.check else 0
	case .Op:
		i := s.i
		#partial switch i.op {
		case .SYSCALL, .BREAK, .EI, .VU0, .TGE, .TGEU, .TLT, .TLTU, .TEQ, .TNE, .TRAPI:
			return 1
		case .ADD_S, .SUB_S, .DIV_S, .ADDA_S, .SUBA_S, .RSQRT_S:
			return 1 // fpu_calc's cpu.fpu_slow
		case .MUL_S, .MULA_S:
			return 1 if fpu_exact else 0
		case .MADD_S, .MSUB_S, .MADDA_S, .MSUBA_S:
			return 1
		case .CFC2:
			return 1 if i.rd == 16 || i.rd == 29 else 0
		case .CTC2:
			return 1 if i.rd == 31 || i.rd != 0 && i.rd <= 16 else 0
		}
	}
	return 0
}

// Machine code for f into a: its entry, then one for each of entries (the
// interior ones the program takes the address of). Returns each entry's
// pc and code offset, f's first, in context.temp_allocator. Counts the
// sites that call the interpreter in slow, per op. funcs holds a label in
// a for the entry of each function a gets: f's is bound here, and a jal to
// one is a direct call, where cpu.call would look the same code up in its
// table and call it (nothing registers over the native functions after
// load_native). With mods (a mod's own code, mods_blob), a jal to
// MOD_ORIGINAL calls ps2.mod_call_original direct, where cpu.call would
// miss its table and reach it through the interpreter hook. With learned
// (learned_blob's code), each `jr $ra` calls ps2.learned_jr first, so one
// to another address than the function's own return address unwinds or
// jumps as the interpreter's does: static native code's never needs to.
// Where the delay slot may write $ra, the address is $ra as it was before
// the slot (ps2.learned_jr_to), as the interpreter reads it.
// And a learned function that leaves with cpu.state.unwinding set, after a call
// or a jump out of its words, calls ps2.learned_left before it returns: an
// unwind to its own call ends there. That call is past the epilogue, so a
// call that returns runs what it ran without it.
//
// On wasm32 the code is a step of the FLAT runner: one function, entered
// at the block of its pc parameter, that runs until the interpreter has
// work to do there (a call, a return, a SYSCALL, ERET, due events, a jump
// out of its blocks) and leaves with the reason (exit). Its entries are
// the interior ones and every block (lower's exact makes each one a place
// the runner goes on at), all at the function's offset (its index). A short
// backward Goto spins (ps2/spin.odin) as on x64. nil when lower cannot
// lower f for it: f is interpreted.
native_func :: proc(a: ^native.Asm, f: ^Func, entries: []u32, cycles: int, slow: ^map[string]int, funcs: map[u32]native.Label = nil, mods := false, learned := false) -> []native.Blob_Func {
	wasm := a.arch == .Wasm32
	steps := lower(f, cycles, quiet = true, exact = wasm, each = true, learned = learned, access_seen = true) // emit_func warned
	if steps == nil {return nil}
	// An access's runtime call sees the cycles still pending (Step.seen).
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
	fs := make([dynamic]native.Blob_Func, 0, 1 + len(entries), context.temp_allocator)
	if a.wide {
		set := cache_choice(steps)
		native.set_cached(a, set.offs[:set.n])
	}
	defer if a.wide {native.set_cached(a, nil)}
	if wasm && WASM_EE_LOCALS > 0 {wasm_locals(a, steps)}
	defer if wasm {native.field_locals(a, nil, nil)}
	at := u32(native.func_begin(a, "cpu.state"))
	append(&fs, native.Blob_Func{f.entry, at})
	lookup := native.Label(-1)
	if wasm {
		seen := make(map[u32]bool, context.temp_allocator)
		seen[f.entry] = true
		for e in entries {
			if e in seen {continue}
			seen[e] = true
			append(&fs, native.Blob_Func{e, at})
		}
		for s in steps {
			if s.kind != .Case || s.n == 0 || s.target in seen {continue}
			seen[s.target] = true
			append(&fs, native.Blob_Func{s.target, at})
		}
		// Every entry is a block. The runner enters at any pc in the
		// function's span (learned code: ps2 learned_search), so the code
		// finds the block of the pc it is entered at; a pc no block starts
		// at leaves with None there, with nothing run, and is interpreted.
		for b in fs {assert(b.addr in labels, "wasm32 entry without a block")}
		if len(fs) == 1 {
			// One entry: one compare, into its block on a hit.
			native.entry_pc(a, .T)
			native.br_cmp_imm(a, .Eq, .T, f.entry, labels[f.entry])
			exit(a, .None)
		} else {
			// t = the pc entered at, found among the blocks.
			native.entry_pc(a, .T)
			lookup = native.new_label(a)
			native.jmp(a, lookup)
		}
	} else {
		if l, ok := funcs[f.entry]; ok {native.bind_at(a, l, native.func_near(a))}
		trace(a, f.entry)
		events(a)
		go(a, f, labels, f.entry, f.entry, learned)
	}
	// Open ifs: the label each one ends at, or -1 for a group (Branch,
	// Jump_Reg) that only scopes t.
	ifs := make([dynamic]native.Label, context.temp_allocator)
	// The block so far always leaves; else it ends like the Odin switch case,
	// which runs the case again (pc is still the block's own).
	leaves := true
	block := native.Label(-1)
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
		case .Op:
			if wasm && s.i.op == .SYSCALL {
				sys_exit(a, s.i.pc)
			} else {
				a.charge = s.seen
				if op(a, s.i) {count_slow(slow, s.i)}
				a.charge = 0
			}
		case .Cycles:
			native.state_add64(a, CYCLES, s.n)
		case .Return:
			if wasm {
				exit(a, .Eret if s.check else .Return)
			} else {
				if learned && s.n != 0 && s.check {
					native.mov(a, .B, .T)
					native.mov_imm(a, .A, s.n)
					native.call(a, "ps2.learned_jr_to", .A, .B)
				} else if learned && s.n != 0 {
					call_imm(a, "ps2.learned_jr", s.n)
				}
				native.ret(a)
			}
			leaves = true
		case .Goto:
			if s.check {
				if wasm {
					native.mov_imm(a, .T, s.target)
					native.mov_imm(a, .B, 0)
					events_exit(a, .T)
				} else {
					events(a)
				}
				if s.n - s.target < SPIN_SPAN * 4 {spin(a, s.n)}
			}
			go(a, f, labels, s.n, s.target, learned)
			leaves = true
		case .Call:
			if wasm {
				native.mov_imm(a, .T, s.target)
				if back, ok := labels[s.n]; ok {
					native.inline_call(a, WASM_CALL, .T, s.n, back)
				} else {
					exit(a, .Call, .T, s.n)
				}
				leaves = true
			} else if mods && s.target == MOD_ORIGINAL {
				native.call_leave(a, UNWINDING, "ps2.mod_call_original")
			} else if learned && s.check {
				native.mov_imm(a, .A, s.n - 8)
				native.mov_imm(a, .B, s.target)
				native.call_leave(a, UNWINDING, "ps2.learned_goto", .A, .B)
			} else if l, ok := funcs[s.target]; ok && s.check {
				// a branch out of the function, its .Return next: one
				// host frame for a loop through two functions (FFX
				// 001087d4 nested 0x10000 calls, past the 8 MiB stack)
				native.tail_func(a, l)
			} else if ok {
				native.call_func(a, l, UNWINDING)
			} else {
				native.mov_imm(a, .A, s.target)
				native.call_leave(a, UNWINDING, "cpu.call", .A)
			}
		case .Branch:
			branch_cond(a, s.i)
			append(&ifs, -1)
		case .Link:
			if wasm {
				native.state64_imm(a, gpr_off(s.n), i64(s.target))
			} else if a.wide && s.target < 1 << 31 {
				put_imm(a, u8(s.n), i32(s.target))
			} else {
				native.state_store_imm(a, gpr_off(s.n), s.target)
				native.state_store_imm(a, gpr_off(s.n) + 4, 0)
			}
		case .If_Taken:
			skip := native.new_label(a)
			native.br_zero(a, .T, skip)
			append(&ifs, skip)
		case .Jump_Reg:
			get(a, .T, u8(s.n))
			append(&ifs, -1)
		case .Call_Reg:
			if wasm {
				// to the return address: no call (flat_resume's .Call;
				// the in-line call's routine leaves it to the runner)
				if back, ok := labels[s.n]; ok {
					native.inline_call(a, WASM_CALL, .T, s.n, back)
				} else {
					exit(a, .Call, .T, s.n)
				}
				leaves = true
			} else {
				// to the return address: no call (flat_loop's .Jalr)
				skip := native.new_label(a)
				native.mov(a, .B, .T)
				native.set_cond_imm(a, .Eq, .B, s.n)
				native.br_zero(a, .B, skip, nonzero = true)
				native.mov(a, .A, .T)
				native.call_leave(a, UNWINDING, "cpu.call", .A)
				native.bind(a, skip)
			}
		case .Leave:
			assert(wasm, "Leave: exact (wasm32) only")
			native.mov_imm(a, .T, s.target)
			exit(a, .None)
			leaves = true
		case .Goto_Reg:
			if wasm {
				// back: t <= the jr's pc, as flat_loop's .Jr sets it
				native.mov(a, .B, .T)
				native.set_cond_imm(a, .Ltu, .B, s.n + 1)
				events_exit(a, .T)
			} else {
				events(a)
			}
			// learned: the jr's pc in A for the miss's ps2.learned_goto
			// (search compares T alone)
			if learned && !wasm {native.mov_imm(a, .A, s.n)}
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
	native.func_end(a, "ps2.learned_left" if learned && a.arch != .Wasm32 else "")
	// One lookup of t among the case pcs, shared by every Goto_Reg (and on
	// wasm32 the entry).
	if lookup >= 0 {
		native.bind(a, lookup)
		miss := native.new_label(a)
		native.search(a, pcs[:], labels, miss)
		native.bind(a, miss)
		if wasm {
			native.inline_jump(a, WASM_CALL, .T)
		} else if learned {
			// A `jr` to code outside the function's words goes on in the
			// function's run, as interp_body's .Jr: a fresh call there
			// (cpu.jump_unknown) would take the $ra the jr set up (a GOAL
			// state's enter, Jak II 0033c3d4: new sp, $ra the
			// return-from-thread code) as the run's own, and its `jr $ra`
			// would return into this function on the switched stack.
			native.mov(a, .B, .T)
			native.call_leave(a, UNWINDING, "ps2.learned_goto", .A, .B)
			native.ret(a)
		} else {
			native.mov_imm(a, .A, f.entry)
			native.mov(a, .B, .T)
			jump_out(a, learned)
		}
	}
	// Interior entries share the body and its epilogue.
	for e in entries {
		if wasm {break}
		append(&fs, native.Blob_Func{e, u32(native.func_entry(a, "cpu.state"))})
		trace(a, e)
		events(a)
		native.jmp(a, labels[e])
	}
	return fs[:]
}
