// Odin code generation.
//
// Each function becomes `f_XXXXXXXX :: proc()` working on `cpu.state` (`c`).
// Control flow inside it is a `for { switch pc { ... } }` state machine
// whose cases are basic-block labels; straight-line code falls through.
// `jal` to a function in the same package is a direct host call, otherwise
// `cpu.call(addr)` dispatches through the runtime's table; after either, a
// set cpu.state.unwinding returns at once. `jr $ra` is a host return. Instructions are inline, or call the runtime procedure that
// owns them: `kernel.syscall`, `cpu.brk`, the MMI multiplies (PMULTW,
// PMULTUW, PMADDW, PMADDUW, PMSUBW, PMULTH, PMADDH, PMSUBH, PHMSBH),
// `cpu.pdivbw`, `cpu.pmfhl`, and `cpu.fpu_slow` for FPU arithmetic on
// special operands. None goes to the EE interpreter. An invalid word calls
// `cpu.bad_insn`, and a VU0 macro op that `vu.emit_macro` has no code for
// calls `vu.vu0_macro`.
package r5900

import "core:fmt"
import "ps:core/coldsort"
import "core:strings"
import isa "../../ps2/r5900"
import "../mips"
import "../vu"

Func :: mips.Func

Emitter :: struct {
	sb:     strings.Builder,
	refs:   ^mips.Set, // code addresses the program takes
	pkg_of: ^map[u32]int, // function entry -> package index
	hooked: ^mips.Set, // function entries a mod hooks: called through the table
	pkg:    int,
	cycles: int, // EE cycles charged per instruction (the EE runs at 294.912 MHz)
	quiet:  bool, // no per-function warnings
	slow:   ^map[string]int, // per op, the sites that call the interpreter
}

hexu :: proc(v: u32) -> string {
	return fmt.tprintf("0x%08x", v)
}

// GPR n's field in the emitted code, in its slot (isa.GPR_SLOT).
gpr_field :: proc(n: $T) -> string {
	return fmt.tprintf("c.r.slot[%d]", isa.gpr_slot[n & 31])
}

R64 :: proc(n: u8) -> string {
	return n == 0 ? "u64(0)" : fmt.tprintf("%s.d[0]", gpr_field(n))
}

R32 :: proc(n: u8) -> string {
	return n == 0 ? "u32(0)" : fmt.tprintf("u32(%s.d[0])", gpr_field(n))
}

S64 :: proc(n: u8) -> string {
	return n == 0 ? "i64(0)" : fmt.tprintf("i64(%s.d[0])", gpr_field(n))
}

set64 :: proc(out: ^[dynamic]string, n: u8, expr: string) {
	if n != 0 {append(out, fmt.tprintf("%s.d[0] = %s", gpr_field(n), expr))}
}

set32 :: proc(out: ^[dynamic]string, n: u8, expr: string) {
	if n != 0 {append(out, fmt.tprintf("%s.d[0] = sx32(%s)", gpr_field(n), expr))}
}

// VU0 control register n as vu.vu0_ctrl_read reads it (read), or the
// statement vu0_ctrl_write makes of it with %s the value, "" for none.
vu0_ctrl :: proc(n: u8, read: bool) -> string {
	switch n {
	case 0:      return read ? "u32(vu.vu0.vi[0])" : ""
	case 1 ..< 16:
		// a write lets a parked VU0 go on
		return read ? fmt.tprintf("u32(vu.vu0.vi[%d])", n) : fmt.tprintf("vu.vu0_ctrl_write(%d, %%s)", n)
	case 16:     return read ? "vu.vu0_ctrl_read(16)" : "vu.vu0_ctrl_write(16, %s)" // stale bits (vu0_status_stale)
	case 17:     return read ? "vu.vu0.mac" : ""
	case 18:     return read ? "vu.vu0.clip" : "vu.vu0.clip = %s & 0xffffff"
	case 20:     return read ? "vu.vu0.r" : "vu.vu0.r = %s & 0x7fffff"
	case 21:     return read ? "transmute(u32)vu.vu0.i" : "vu.vu0.i = transmute(f32)%s"
	case 22:     return read ? "transmute(u32)vu.vu0.q" : "vu.vu0.q = transmute(f32)%s"
	case 26:     return read ? "vu.vu0.tpc >> 3" : ""
	case 27:     return read ? "vu.vu0.cmsar" : "vu.vu0.cmsar = %s & 0xffff"
	case 29:     return read ? "u32(vu.vu0_parked)" : "" // VPU-STAT
	case 31:     return read ? "vu.vu1.cmsar" : ""
	}
	// the unused ones
	return read ? "u32(0)" : ""
}

addr_expr :: proc(i: Insn) -> string {
	off := sx16(i.imm)
	if i.rs == 0 {return hexu(u32(off))}
	if off == 0 {return R32(i.rs)}
	return fmt.tprintf("%s %s 0x%x", R32(i.rs), off > 0 ? "+" : "-", abs(off))
}

F :: proc(n: u8) -> string {return fmt.tprintf("c.f[%d].f", n)}

Trap_Cmp :: enum u8 {
	Lt,
	Ltu,
	Eq,
}

// A trap's test, as the interpreter's: rs against rt, or for TRAPI the
// sign-extended immediate, as doublewords; it traps when cmp holds, or with
// negate when it does not. ok is false for the TRAPI form that never traps.
trap_test :: proc(i: Insn) -> (cmp: Trap_Cmp, negate, by_imm, ok: bool) {
	#partial switch i.op {
	case .TGE:  return .Lt, true, false, true
	case .TGEU: return .Ltu, true, false, true
	case .TLT:  return .Lt, false, false, true
	case .TLTU: return .Ltu, false, false, true
	case .TEQ:  return .Eq, false, false, true
	case .TNE:  return .Eq, true, false, true
	case .TRAPI:
		switch i.rt {
		case 8:  return .Lt, true, true, true // TGEI
		case 9:  return .Ltu, true, true, true // TGEIU
		case 10: return .Lt, false, true, true // TLTI
		case 11: return .Ltu, false, true, true // TLTIU
		case 12: return .Eq, false, true, true // TEQI
		case 14: return .Eq, true, true, true // TNEI
		}
	}
	return
}

// Count i, a site that calls the interpreter, in slow: by op, or a VU0 macro
// op by its function as recomp/vu counts a VU1 upper one. The keys outlive
// the temp allocator, which each function frees.
count_slow :: proc(slow: ^map[string]int, i: Insn) {
	key: string
	fn := i.w & 63
	switch {
	case i.op != .VU0:
		key = fmt.tprint(i.op)
	case fn & 0x3c != 0x3c:
		key = fmt.tprintf("VU0 %02x", fn)
	case:
		key = fmt.tprintf("VU0 special %02x", ((i.w >> 4) & 0x7c) | (i.w & 3))
	}
	if key not_in slow {slow[strings.clone(key)] = 0}
	slow[key] += 1
}

// Odin statements for a non-control-transfer instruction; slow when they
// call the interpreter.
emit_op :: proc(i: Insn, out: ^[dynamic]string) -> (slow: bool) {
	rs, rt, rd, sa := i.rs, i.rt, i.rd, i.sa
	imm := i.imm
	simm := sx16(imm)
	fs, ft, fd := rd, rt, sa // COP1 field names
	if emit_mmi(i, out) {return}
	switch i.op {
	case .SLL:
		if i.w == 0 {return} // nop
		set32(out, rd, fmt.tprintf("%s << %d", R32(rt), sa))
	case .SRL:  set32(out, rd, fmt.tprintf("%s >> %d", R32(rt), sa))
	case .SRA:  set32(out, rd, fmt.tprintf("u32(i32(%s) >> %d)", R32(rt), sa))
	case .SLLV: set32(out, rd, fmt.tprintf("%s << (%s & 31)", R32(rt), R32(rs)))
	case .SRLV: set32(out, rd, fmt.tprintf("%s >> (%s & 31)", R32(rt), R32(rs)))
	case .SRAV: set32(out, rd, fmt.tprintf("u32(i32(%s) >> (%s & 31))", R32(rt), R32(rs)))
	case .DSLLV: set64(out, rd, fmt.tprintf("%s << (%s & 63)", R64(rt), R32(rs)))
	case .DSRLV: set64(out, rd, fmt.tprintf("%s >> (%s & 63)", R64(rt), R32(rs)))
	case .DSRAV: set64(out, rd, fmt.tprintf("u64(%s >> (%s & 63))", S64(rt), R32(rs)))
	case .DSLL:   set64(out, rd, fmt.tprintf("%s << %d", R64(rt), sa))
	case .DSRL:   set64(out, rd, fmt.tprintf("%s >> %d", R64(rt), sa))
	case .DSRA:   set64(out, rd, fmt.tprintf("u64(%s >> %d)", S64(rt), sa))
	case .DSLL32: set64(out, rd, fmt.tprintf("%s << %d", R64(rt), sa + 32))
	case .DSRL32: set64(out, rd, fmt.tprintf("%s >> %d", R64(rt), sa + 32))
	case .DSRA32: set64(out, rd, fmt.tprintf("u64(%s >> %d)", S64(rt), sa + 32))
	case .MOVZ:
		if rd != 0 {append(out, fmt.tprintf("if %s == 0 {{%s.d[0] = %s}}", R64(rt), gpr_field(rd), R64(rs)))}
	case .MOVN:
		if rd != 0 {append(out, fmt.tprintf("if %s != 0 {{%s.d[0] = %s}}", R64(rt), gpr_field(rd), R64(rs)))}
	case .MFHI: set64(out, rd, "c.hi.d[0]")
	case .MFLO: set64(out, rd, "c.lo.d[0]")
	case .MFSA: set64(out, rd, "u64(c.sa >> 3)")
	case .MTHI: append(out, fmt.tprintf("c.hi.d[0] = %s", R64(rs)))
	case .MTLO: append(out, fmt.tprintf("c.lo.d[0] = %s", R64(rs)))
	case .MTHI1: append(out, fmt.tprintf("c.hi.d[1] = %s", R64(rs)))
	case .MTLO1: append(out, fmt.tprintf("c.lo.d[1] = %s", R64(rs)))
	case .MTC0:
		if rd == 9 { // Count: cop0[9] is its base (cpu.count_write)
			append(out, fmt.tprintf("c.cop0[9] = u32(c.cycles) - %s", R32(rt)))
		} else if rd == 25 {
			append(out, fmt.tprintf("cpu.perf_write(c, %s, %s)", hexu(i.w), R32(rt)))
		} else {
			append(out, fmt.tprintf("c.cop0[%d] = %s", rd, R32(rt)))
		}
	case .ERET: // lower returns after it; leave ERL if set, else EXL
		append(out, "if c.cop0[12] & 4 != 0 {c.cop0[12] &~= 4} else {c.cop0[12] &~= 2}")
	case .CFC1: set64(out, rt, fmt.tprintf("sx32(%s)", rd < 16 ? "0x2e30" : fmt.tprintf("c.fcr31 | %s", hexu(isa.FCR31_ONES))))
	case .CTC1: if rd == 31 {append(out, fmt.tprintf("c.fcr31 = %s & %s", R32(rt), hexu(isa.FCR31_WRITE)))}
	case .MFHI1: set64(out, rd, "c.hi.d[1]")
	case .MFLO1: set64(out, rd, "c.lo.d[1]")
	case .MULT, .MULTU, .MULT1, .MULTU1, .MADD, .MADDU, .MADD1, .MADDU1:
		// cpu.mult, cpu.multu and cpu.madd
		unit := i.op == .MULT1 || i.op == .MULTU1 || i.op == .MADD1 || i.op == .MADDU1 ? 1 : 0
		p := fmt.tprintf("u64(%s) * u64(%s)", R32(rs), R32(rt))
		if i.op == .MULT || i.op == .MULT1 || i.op == .MADD || i.op == .MADD1 {
			p = fmt.tprintf("u64(i64(i32(%s)) * i64(i32(%s)))", R32(rs), R32(rt))
		}
		if i.op == .MADD || i.op == .MADDU || i.op == .MADD1 || i.op == .MADDU1 {
			p = fmt.tprintf("(c.hi.d[%d] << 32 | c.lo.d[%d] & 0xffffffff) + %s", unit, unit, p)
		}
		append(out, fmt.tprintf("mulw(%s, %d)", p, unit))
		set64(out, rd, fmt.tprintf("c.lo.d[%d]", unit))
	// cpu.div, cpu.divu and cpu.plzcw
	case .DIV:   append(out, fmt.tprintf("divw(%s, %s, 0)", R32(rs), R32(rt)))
	case .DIVU:  append(out, fmt.tprintf("divuw(%s, %s, 0)", R32(rs), R32(rt)))
	case .DIV1:  append(out, fmt.tprintf("divw(%s, %s, 1)", R32(rs), R32(rt)))
	case .DIVU1: append(out, fmt.tprintf("divuw(%s, %s, 1)", R32(rs), R32(rt)))
	case .PLZCW:
		// the high doubleword of rd stays
		if rd != 0 {append(out, fmt.tprintf("%s.d[0] = plzw(%s) | plzw(u32(%s >> 32)) << 32", gpr_field(rd), R32(rs), R64(rs)))}
	case .QMFC2:
		if rt != 0 {append(out, fmt.tprintf("%s.q = vu.vu0.vf[%d].q", gpr_field(rt), rd))}
	case .QMTC2:
		if rd != 0 {append(out, fmt.tprintf("vu.vu0.vf[%d].q = %s.q", rd, gpr_field(rt)))}
	// vu.vu0_ctrl_read and vu0_ctrl_write, by register; a write to
	// CMSAR1 starts VU1 and stays a call
	case .CFC2:  set32(out, rt, vu0_ctrl(rd, true))
	case .CTC2:
		if rd == 31 {
			append(out, fmt.tprintf("vu.vu0_ctrl_write(%d, %s)", rd, R32(rt)))
		} else if f := vu0_ctrl(rd, false); f != "" {
			append(out, fmt.tprintf(f, R32(rt)))
		}
	case .VU0:
		if code, ok := vu.emit_macro(i.w); !ok {
			append(out, fmt.tprintf("vu.vu0_macro(%s)", hexu(i.w)))
			slow = true
		} else if code != "" {
			append(out, code)
		}
	case .ADD, .ADDU:
		if rt == 0 {set32(out, rd, R32(rs))} else if rs == 0 {set32(out, rd, R32(rt))} else {
			set32(out, rd, fmt.tprintf("%s + %s", R32(rs), R32(rt)))
		}
	case .SUB, .SUBU: set32(out, rd, fmt.tprintf("%s - %s", R32(rs), R32(rt)))
	case .DADD, .DADDU:
		if rt == 0 {set64(out, rd, R64(rs))} else if rs == 0 {set64(out, rd, R64(rt))} else {
			set64(out, rd, fmt.tprintf("%s + %s", R64(rs), R64(rt)))
		}
	case .DSUB, .DSUBU: set64(out, rd, fmt.tprintf("%s - %s", R64(rs), R64(rt)))
	case .AND: set64(out, rd, fmt.tprintf("%s & %s", R64(rs), R64(rt)))
	case .OR:
		if rt == 0 {set64(out, rd, R64(rs))} else if rs == 0 {set64(out, rd, R64(rt))} else {
			set64(out, rd, fmt.tprintf("%s | %s", R64(rs), R64(rt)))
		}
	case .XOR: set64(out, rd, fmt.tprintf("%s ~ %s", R64(rs), R64(rt)))
	case .NOR: set64(out, rd, fmt.tprintf("~(%s | %s)", R64(rs), R64(rt)))
	case .SLT:  set64(out, rd, fmt.tprintf("%s < %s ? 1 : 0", S64(rs), S64(rt)))
	case .SLTU: set64(out, rd, fmt.tprintf("%s < %s ? 1 : 0", R64(rs), R64(rt)))
	case .ADDI, .ADDIU:
		if rs == 0 {set64(out, rt, fmt.tprintf("0x%x", u64(i64(simm))))} else {
			set32(out, rt, fmt.tprintf("%s + %s", R32(rs), hexu(u32(simm))))
		}
	case .DADDI, .DADDIU:
		set64(out, rt, fmt.tprintf("%s + 0x%x", R64(rs), u64(i64(simm))))
	case .SLTI:  set64(out, rt, fmt.tprintf("%s < %d ? 1 : 0", S64(rs), simm))
	case .SLTIU: set64(out, rt, fmt.tprintf("%s < 0x%x ? 1 : 0", R64(rs), u64(i64(simm))))
	case .ANDI: set64(out, rt, fmt.tprintf("%s & 0x%x", R64(rs), imm))
	case .ORI:  set64(out, rt, rs == 0 ? fmt.tprintf("u64(0x%x)", imm) : fmt.tprintf("%s | 0x%x", R64(rs), imm))
	case .XORI: set64(out, rt, fmt.tprintf("%s ~ 0x%x", R64(rs), imm))
	case .LUI:  set64(out, rt, fmt.tprintf("0x%x", u64(i64(i32(u32(imm) << 16)))))
	case .LB:  set64(out, rt, fmt.tprintf("u64(i64(i8(rd8(%s))))", addr_expr(i)))
	case .LBU: set64(out, rt, fmt.tprintf("u64(rd8(%s))", addr_expr(i)))
	case .LH:  set64(out, rt, fmt.tprintf("u64(i64(i16(rd16(%s))))", addr_expr(i)))
	case .LHU: set64(out, rt, fmt.tprintf("u64(rd16(%s))", addr_expr(i)))
	case .LW:  set64(out, rt, fmt.tprintf("sx32(rd32(%s))", addr_expr(i)))
	case .LWU: set64(out, rt, fmt.tprintf("u64(rd32(%s))", addr_expr(i)))
	case .LD:  set64(out, rt, fmt.tprintf("rd64(%s)", addr_expr(i)))
	case .LQ:
		if rt != 0 {append(out, fmt.tprintf("%s.q = rd128(%s)", gpr_field(rt), addr_expr(i)))}
	case .SB: append(out, fmt.tprintf("wr8(%s, u8(%s))", addr_expr(i), R64(rt)))
	case .SH: append(out, fmt.tprintf("wr16(%s, u16(%s))", addr_expr(i), R64(rt)))
	case .SW: append(out, fmt.tprintf("wr32(%s, %s)", addr_expr(i), R32(rt)))
	case .SD: append(out, fmt.tprintf("wr64(%s, %s)", addr_expr(i), R64(rt)))
	case .SQ: append(out, fmt.tprintf("wr128(%s, %s)", addr_expr(i), rt == 0 ? "u128(0)" : fmt.tprintf("%s.q", gpr_field(rt))))
	case .LWC1: append(out, fmt.tprintf("c.f[%d].u = rd32(%s)", rt, addr_expr(i)))
	case .SWC1: append(out, fmt.tprintf("wr32(%s, c.f[%d].u)", addr_expr(i), rt))
	// vu.vu0_set_vf: VF0 stays, the read still happens (it may be I/O)
	case .LQC2: append(out, rt == 0 ? fmt.tprintf("_ = rd128(%s)", addr_expr(i)) : fmt.tprintf("vu.vu0.vf[%d].q = rd128(%s)", rt, addr_expr(i)))
	case .SQC2: append(out, fmt.tprintf("wr128(%s, vu.vu0.vf[%d].q)", addr_expr(i), rt))
	// mem.LWL and the rest, by their FAST_HELPERS copies lwl and the rest
	case .LWL, .LWR, .LDL, .LDR:
		if rt != 0 {append(out, fmt.tprintf("%s.d[0] = %s(%s, %s)", gpr_field(rt), strings.to_lower(fmt.tprint(i.op), context.temp_allocator), addr_expr(i), R64(rt)))}
	case .SWL, .SWR, .SDL, .SDR:
		append(out, fmt.tprintf("%s(%s, %s)", strings.to_lower(fmt.tprint(i.op), context.temp_allocator), addr_expr(i), R64(rt)))
	// No TLB: nothing, as the interpreter.
	case .SYNC, .CACHE, .PREF, .TLBR, .TLBWI, .TLBWR, .TLBP:
	case .TGE, .TGEU, .TLT, .TLTU, .TEQ, .TNE, .TRAPI:
		cmp, negate, by_imm, ok := trap_test(i)
		if !ok {return}
		x, y: string
		if cmp == .Lt {
			x, y = S64(rs), by_imm ? fmt.tprintf("i64(%d)", simm) : S64(rt)
		} else {
			x, y = R64(rs), by_imm ? fmt.tprintf("u64(0x%x)", u64(i64(simm))) : R64(rt)
		}
		op := cmp == .Eq ? (negate ? "!=" : "==") : (negate ? ">=" : "<")
		append(out, fmt.tprintf("if %s %s %s {{cpu.trap(%s)}}", x, op, y, hexu(i.pc)))
	case .MFC1: set64(out, rt, fmt.tprintf("sx32(c.f[%d].u)", fs))
	case .MTC1: append(out, fmt.tprintf("c.f[%d].u = %s", fs, R32(rt)))
	case .MOV_S: append(out, fmt.tprintf("c.f[%d] = c.f[%d]", fd, fs))
	case .NEG_S: append(out, fmt.tprintf("c.f[%d].u = c.f[%d].u ~ 0x80000000", fd, fs))
	case .ABS_S: append(out, fmt.tprintf("c.f[%d].u = c.f[%d].u & 0x7fffffff", fd, fs))
	case .ADD_S: append(out, fmt.tprintf("%s = fadd(%s, %s)", F(fd), F(fs), F(ft)))
	case .SUB_S: append(out, fmt.tprintf("%s = fsub(%s, %s)", F(fd), F(fs), F(ft)))
	case .MUL_S: append(out, fmt.tprintf("%s = fmul(%s, %s)", F(fd), F(fs), F(ft)))
	case .DIV_S: append(out, fmt.tprintf("%s = fpdiv(%s, %s)", F(fd), F(fs), F(ft)))
	case .SQRT_S: append(out, fmt.tprintf("%s = fsqrt(%s)", F(fd), F(ft)))
	case .RSQRT_S: append(out, fmt.tprintf("%s = fprsqrt(%s, %s)", F(fd), F(fs), F(ft)))
	case .MADD_S: append(out, fmt.tprintf("%s = fmadd(c.acc.f, fmul(%s, %s))", F(fd), F(fs), F(ft)))
	case .MSUB_S: append(out, fmt.tprintf("%s = fmsub(c.acc.f, fmul(%s, %s))", F(fd), F(fs), F(ft)))
	case .MULA_S: append(out, fmt.tprintf("c.acc.f = fmul(%s, %s)", F(fs), F(ft)))
	case .ADDA_S: append(out, fmt.tprintf("c.acc.f = fadd(%s, %s)", F(fs), F(ft)))
	case .SUBA_S: append(out, fmt.tprintf("c.acc.f = fsub(%s, %s)", F(fs), F(ft)))
	case .MADDA_S: append(out, fmt.tprintf("c.acc.f = fmadd(c.acc.f, fmul(%s, %s))", F(fs), F(ft)))
	case .MSUBA_S: append(out, fmt.tprintf("c.acc.f = fmsub(c.acc.f, fmul(%s, %s))", F(fs), F(ft)))
	case .MAX_S: append(out, fmt.tprintf("c.f[%d].u = cpu.ee_max(c.f[%d].u, c.f[%d].u)", fd, fs, ft))
	case .MIN_S: append(out, fmt.tprintf("c.f[%d].u = cpu.ee_min(c.f[%d].u, c.f[%d].u)", fd, fs, ft))
	case .C_F_S:  append(out, "c.fcr31 &= ~u32(0x800000)")
	case .C_EQ_S: append(out, fmt.tprintf("fcond(fkey(%s) == fkey(%s))", F(fs), F(ft)))
	case .C_LT_S: append(out, fmt.tprintf("fcond(fkey(%s) < fkey(%s))", F(fs), F(ft)))
	case .C_LE_S: append(out, fmt.tprintf("fcond(fkey(%s) <= fkey(%s))", F(fs), F(ft)))
	case .CVT_S_W: append(out, fmt.tprintf("%s = fcvts(c.f[%d].i)", F(fd), fs))
	case .CVT_W_S: append(out, fmt.tprintf("c.f[%d].i = fcvtw(%s)", fd, F(fs)))
	case .INVALID:
		append(out, fmt.tprintf("cpu.bad_insn(%s, %s)", hexu(i.pc), hexu(i.w)))
		return true
	case .SYSCALL:
		append(out, fmt.tprintf("kernel.syscall(%s)", hexu(i.pc)))
	case .BREAK:
		append(out, fmt.tprintf("cpu.brk(%s, %s)", hexu(i.pc), hexu(i.w)))
	case .J, .JAL, .JR, .JALR, .BEQ, .BNE, .BLEZ, .BGTZ, .BEQL, .BNEL, .BLEZL, .BGTZL,
	     .BLTZ, .BGEZ, .BLTZL, .BGEZL, .BLTZAL, .BGEZAL, .BLTZALL, .BGEZALL,
	     .BC0F, .BC0T, .BC0FL, .BC0TL, .BC1F, .BC1T, .BC1FL, .BC1TL, .BC2F, .BC2T, .BC2FL, .BC2TL:
		panic("control transfer in emit_op")
	case .MTSA, .MTSAB, .MTSAH,
	     .PMFHL, .PMTHL,
	     .PSLLH, .PSRLH, .PSRAH, .PSLLW, .PSRLW, .PSRAW,
	     .PADDW, .PSUBW, .PCGTW, .PMAXW, .PADDH, .PSUBH, .PCGTH, .PMAXH, .PADDB, .PSUBB, .PCGTB,
	     .PADDSW, .PSUBSW, .PEXTLW, .PPACW, .PADDSH, .PSUBSH, .PEXTLH, .PPACH, .PADDSB, .PSUBSB,
	     .PEXTLB, .PPACB, .PEXT5, .PPAC5,
	     .PABSW, .PCEQW, .PMINW, .PADSBH, .PABSH, .PCEQH, .PMINH, .PCEQB, .PADDUW, .PSUBUW, .PEXTUW,
	     .PADDUH, .PSUBUH, .PEXTUH, .PADDUB, .PSUBUB, .PEXTUB, .QFSRV,
	     .PMADDW, .PSLLVW, .PSRLVW, .PMSUBW, .PMFHI, .PMFLO, .PINTH, .PMULTW, .PDIVW, .PCPYLD,
	     .PMADDH, .PHMADH, .PAND, .PXOR, .PMSUBH, .PHMSBH, .PEXEH, .PREVH, .PMULTH, .PDIVBW, .PEXEW, .PROT3W,
	     .PMADDUW, .PSRAVW, .PMTHI, .PMTLO, .PINTEH, .PMULTUW, .PDIVUW, .PCPYUD, .POR, .PNOR, .PEXCH, .PCPYH, .PEXCW,
	     .MFC0, .EI, .DI:
		panic("MMI in emit_op") // emit_mmi takes them
	}
	return
}

// Lane-parallel MMI instructions as inline SIMD expressions; the rest go to
// the interpreter. Operands are read into s and t first because rd may alias
// either.
emit_mmi :: proc(i: Insn, out: ^[dynamic]string) -> bool {
	bin :: proc(view, op: string) -> string {return fmt.tprintf("s.%s %s t.%s", view, op, view)}
	call :: proc(f, view: string) -> string {return fmt.tprintf("intrinsics.%s(s.%s, t.%s)", f, view, view)}
	splat :: proc(n: int, v: u8) -> string {
		sb := strings.builder_make(context.temp_allocator)
		for k in 0 ..< n {fmt.sbprintf(&sb, "%s%d", k == 0 ? "" : ", ", v)}
		return strings.to_string(sb)
	}
	// Indices into the 2n-lane concatenation of t then s.
	shuffle :: proc(view: string, idx: []int) -> string {
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "intrinsics.simd_shuffle(t.%s, s.%s", view, view)
		for k in idx {fmt.sbprintf(&sb, ", %d", k)}
		fmt.sbprint(&sb, ")")
		return strings.to_string(sb)
	}
	interleave :: proc(n, base: int) -> []int {
		idx := make([]int, n, context.temp_allocator)
		for k in 0 ..< n / 2 {idx[2 * k], idx[2 * k + 1] = base + k, n + base + k}
		return idx
	}
	// rt's lanes in the order idx gives them
	perm :: proc(view: string, idx: []int) -> string {
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, "intrinsics.simd_shuffle(t.%s, t.%s", view, view)
		for k in idx {fmt.sbprintf(&sb, ", %d", k)}
		fmt.sbprint(&sb, ")")
		return strings.to_string(sb)
	}
	// each word of rt, masked by m, then shifted left (or right) by n
	field :: proc(m: u32, n: u8, right := false) -> string {
		return fmt.tprintf("intrinsics.simd_%s(t.vw & #simd[4]u32{{%d, %d, %d, %d}}, #simd[4]u32{{%s}})", right ? "shr" : "shl", m, m, m, m, splat(4, n))
	}
	evens :: proc(n: int) -> []int {
		idx := make([]int, n, context.temp_allocator)
		for k in 0 ..< n {idx[k] = 2 * k}
		return idx
	}
	view, expr: string
	sh := i.sa & 15
	#partial switch i.op {
	case .MTSA:
		append(out, fmt.tprintf("c.sa = (%s & 15) * 8", R32(i.rs)))
		return true
	case .MTSAB:
		append(out, fmt.tprintf("c.sa = ((%s ~ %d) & 15) * 8", R32(i.rs), u32(i.imm) & 15))
		return true
	case .MTSAH:
		append(out, fmt.tprintf("c.sa = ((%s ~ %d) & 7) * 16", R32(i.rs), u32(i.imm) & 7))
		return true
	case .MFC0:
		src := i.rd == 9 ? "u32(c.cycles) - c.cop0[9]" : i.rd == 15 ? "u32(0x2e20)" : i.rd == 25 ? fmt.tprintf("cpu.perf_read(c, %s)", hexu(i.w)) : fmt.tprintf("c.cop0[%d]", i.rd)
		if i.rt != 0 {append(out, fmt.tprintf("%s.d[0] = sx32(%s)", gpr_field(i.rt), src))}
		return true
	case .DI:
		append(out, "c.cop0[12] &~= 0x10000")
		return true
	case .EI:
		append(out, "kernel.ei()")
		return true
	case .PADDW: view, expr = "vw", bin("vw", "+")
	case .PSUBW: view, expr = "vw", bin("vw", "-")
	case .PADDH: view, expr = "vh", bin("vh", "+")
	case .PSUBH: view, expr = "vh", bin("vh", "-")
	case .PADDB: view, expr = "vb", bin("vb", "+")
	case .PSUBB: view, expr = "vb", bin("vb", "-")
	case .PADDUB: view, expr = "vb", call("simd_saturating_add", "vb")
	case .PADDSH: view, expr = "vh", call("simd_saturating_add", "vh")
	case .PADDUW: view, expr = "vw", call("simd_saturating_add", "vw")
	case .PADDSB: view, expr = "vsb", call("simd_saturating_add", "vsb")
	case .PSUBSB: view, expr = "vsb", call("simd_saturating_sub", "vsb")
	case .PSUBSH: view, expr = "vh", call("simd_saturating_sub", "vh")
	case .PADDSW: view, expr = "vsw", call("simd_saturating_add", "vsw")
	case .PSUBSW: view, expr = "vsw", call("simd_saturating_sub", "vsw")
	case .PADDUH: view, expr = "vuh", call("simd_saturating_add", "vuh")
	case .PSUBUH: view, expr = "vuh", call("simd_saturating_sub", "vuh")
	case .PSUBUB: view, expr = "vb", call("simd_saturating_sub", "vb")
	case .PSUBUW: view, expr = "vw", call("simd_saturating_sub", "vw")
	case .PMAXW: view, expr = "vsw", call("simd_max", "vsw")
	case .PMINW: view, expr = "vsw", call("simd_min", "vsw")
	case .PCGTB: view, expr = "vb", call("simd_lanes_gt", "vsb")
	case .PCGTW: view, expr = "vw", call("simd_lanes_gt", "vsw")
	case .PCEQB: view, expr = "vb", call("simd_lanes_eq", "vb")
	case .PCEQW: view, expr = "vw", call("simd_lanes_eq", "vw")
	// |rt| saturating: the larger of rt and 0 - rt saturated
	case .PABSH: view, expr = "vh", "intrinsics.simd_max(t.vh, intrinsics.simd_saturating_sub(#simd[8]i16{}, t.vh))"
	case .PABSW: view, expr = "vsw", "intrinsics.simd_max(t.vsw, intrinsics.simd_saturating_sub(#simd[4]i32{}, t.vsw))"
	case .PMAXH: view, expr = "vh", call("simd_max", "vh")
	case .PMINH: view, expr = "vh", call("simd_min", "vh")
	case .PCGTH: view, expr = "vuh", call("simd_lanes_gt", "vh") // u16 lanes already
	case .PCEQH: view, expr = "vuh", call("simd_lanes_eq", "vh")
	case .PSLLH: view, expr = "vuh", fmt.tprintf("intrinsics.simd_shl(t.vuh, #simd[8]u16{{%s}})", splat(8, sh))
	case .PSRLH: view, expr = "vuh", fmt.tprintf("intrinsics.simd_shr(t.vuh, #simd[8]u16{{%s}})", splat(8, sh))
	case .PSRAH: view, expr = "vh", fmt.tprintf("intrinsics.simd_shr(t.vh, #simd[8]u16{{%s}})", splat(8, sh))
	case .PSLLW: view, expr = "vw", fmt.tprintf("intrinsics.simd_shl(t.vw, #simd[4]u32{{%s}})", splat(4, u8(i.sa)))
	case .PSRLW: view, expr = "vw", fmt.tprintf("intrinsics.simd_shr(t.vw, #simd[4]u32{{%s}})", splat(4, u8(i.sa)))
	case .PSRAW:
		view = "vw"
		expr = fmt.tprintf("transmute(#simd[4]u32)intrinsics.simd_shr(transmute(#simd[4]i32)t.vw, #simd[4]u32{{%s}})", splat(4, u8(i.sa)))
	// The low word of each doubleword of rt shifted by that of rs, sign-extended
	case .PSLLVW: view, expr = "d", "{sx32(t.w[0] << (s.w[0] & 31)), sx32(t.w[2] << (s.w[2] & 31))}"
	case .PSRLVW: view, expr = "d", "{sx32(t.w[0] >> (s.w[0] & 31)), sx32(t.w[2] >> (s.w[2] & 31))}"
	case .PSRAVW: view, expr = "d", "{sx32(u32(t.sw[0] >> (s.w[0] & 31))), sx32(u32(t.sw[2] >> (s.w[2] & 31)))}"
	// 1-5-5-5 colors to 8-bit channels and back, each field moved in place
	case .PEXT5:
		view = "vw"
		expr = fmt.tprintf("%s | %s | %s | %s", field(0x1f, 3), field(0x3e0, 6), field(0x7c00, 9), field(0x8000, 16))
	case .PPAC5:
		view = "vw"
		expr = fmt.tprintf("%s | %s | %s | %s", field(0xf8, 3, true), field(0xf800, 6, true), field(0xf80000, 9, true), field(0x80000000, 16, true))
	// rs - rt in halfwords 0-3, rs + rt in 4-7
	case .PADSBH: view, expr = "vuh", "intrinsics.simd_shuffle(s.vuh - t.vuh, s.vuh + t.vuh, 0, 1, 2, 3, 12, 13, 14, 15)"
	case .PHMADH:
		// As the interpreter: LO and HI are written when rd is 0 too.
		rd := i.rd == 0 ? "" : fmt.tprintf("; %s.w = {{c.lo.w[0], c.hi.w[0], c.lo.w[2], c.hi.w[2]}}", gpr_field(i.rd))
		append(out, fmt.tprintf("{{s, t := %s, %s; for k in 0 ..< 4 {{a := i32(s.sh[2 * k + 1]) * i32(t.sh[2 * k + 1]); v := a + i32(s.sh[2 * k]) * i32(t.sh[2 * k]); h := (k & 1) != 0 ? &c.hi : &c.lo; h.sw[k &~ 1], h.sw[k | 1] = v, a}}%s}}", gpr_field(i.rs), gpr_field(i.rt), rd))
		return true
	// HI and LO moves; PMTHL and PMFHL's LW and UW move words, the rest
	// of PMFHL is cpu.pmfhl
	case .PMFHI, .PMFLO:
		if i.rd != 0 {append(out, fmt.tprintf("%s = c.%s", gpr_field(i.rd), i.op == .PMFHI ? "hi" : "lo"))}
		return true
	case .PMTHI, .PMTLO:
		append(out, fmt.tprintf("c.%s = %s", i.op == .PMTHI ? "hi" : "lo", gpr_field(i.rs)))
		return true
	case .PMTHL:
		append(out, fmt.tprintf("{{s := %s; c.lo.w[0], c.hi.w[0], c.lo.w[2], c.hi.w[2] = s.w[0], s.w[1], s.w[2], s.w[3]}}", gpr_field(i.rs)))
		return true
	case .PMFHL:
		switch {
		case i.rd == 0:
		case i.sa <= 1:
			append(out, fmt.tprintf("%s.w = {{c.lo.w[%d], c.hi.w[%d], c.lo.w[%d], c.hi.w[%d]}}", gpr_field(i.rd), i.sa, i.sa, i.sa + 2, i.sa + 2))
		case:
			append(out, fmt.tprintf("cpu.pmfhl(%d, %d)", i.rd, i.sa))
		}
		return true
	// The multiplies and divides: LO and HI are written when rd is 0 too.
	case .PDIVW, .PDIVUW:
		f := i.op == .PDIVW ? "div" : "divu"
		append(out, fmt.tprintf("{{s, t := %s, %s; cpu.%s(s.w[0], t.w[0], 0); cpu.%s(s.w[2], t.w[2], 1)}}", gpr_field(i.rs), gpr_field(i.rt), f, f))
		return true
	case .PDIVBW:
		append(out, fmt.tprintf("cpu.pdivbw(%d, %d)", i.rs, i.rt))
		return true
	case .PMULTW, .PMULTUW, .PMADDW, .PMADDUW, .PMSUBW, .PMULTH, .PMADDH, .PMSUBH, .PHMSBH:
		append(out, fmt.tprintf("cpu.%s(%d, %d, %d)", strings.to_lower(fmt.tprint(i.op), context.temp_allocator), i.rd, i.rs, i.rt))
		return true
	case .PAND:  view, expr = "q", bin("q", "&")
	case .POR:   view, expr = "q", bin("q", "|")
	case .PXOR:  view, expr = "q", bin("q", "~")
	case .PNOR:  view, expr = "q", "~(s.q | t.q)"
	case .PCPYLD: view, expr = "d", "{t.d[0], s.d[0]}"
	case .PCPYUD: view, expr = "d", "{s.d[1], t.d[1]}"
	case .PEXTLB: view, expr = "vb", shuffle("vb", interleave(16, 0))
	case .PEXTUB: view, expr = "vb", shuffle("vb", interleave(16, 8))
	case .PEXTLW: view, expr = "vw", shuffle("vw", interleave(4, 0))
	case .PEXTUW: view, expr = "vw", shuffle("vw", interleave(4, 2))
	case .PEXTLH: view, expr = "vuh", shuffle("vuh", interleave(8, 0))
	case .PEXTUH: view, expr = "vuh", shuffle("vuh", interleave(8, 4))
	case .PPACB:  view, expr = "vb", shuffle("vb", evens(16))
	case .PPACH:  view, expr = "vuh", shuffle("vuh", evens(8))
	case .PCPYH:  view, expr = "vuh", "intrinsics.simd_shuffle(t.vuh, t.vuh, 0, 0, 0, 0, 4, 4, 4, 4)"
	case .PPACW:  view, expr = "vw", shuffle("vw", evens(4))
	case .PINTH:  view, expr = "vuh", shuffle("vuh", {0, 12, 1, 13, 2, 14, 3, 15})
	case .PINTEH: view, expr = "vuh", shuffle("vuh", {0, 8, 2, 10, 4, 12, 6, 14})
	case .PEXEH:  view, expr = "vuh", perm("vuh", {2, 1, 0, 3, 6, 5, 4, 7})
	case .PREVH:  view, expr = "vuh", perm("vuh", {3, 2, 1, 0, 7, 6, 5, 4})
	case .PEXCH:  view, expr = "vuh", perm("vuh", {0, 2, 1, 3, 4, 6, 5, 7})
	case .PEXEW:  view, expr = "vw", perm("vw", {2, 1, 0, 3})
	case .PROT3W: view, expr = "vw", perm("vw", {1, 2, 0, 3})
	case .PEXCW:  view, expr = "vw", perm("vw", {0, 2, 1, 3})
	case .QFSRV:  view, expr = "q", "c.sa == 0 ? t.q : (t.q >> c.sa) | (s.q << (128 - c.sa))"
	case: return false
	}
	if i.rd == 0 {return true}
	#partial switch i.op {
	case .PSLLH, .PSRLH, .PSRAH, .PSLLW, .PSRLW, .PSRAW, .PCPYH, .PABSH, .PABSW,
	     .PEXEH, .PREVH, .PEXCH, .PEXEW, .PROT3W, .PEXCW, .PEXT5, .PPAC5:
		// shifts by sa, PCPYH, the absolute values, the permutes and the
		// color packs read rt only
		append(out, fmt.tprintf("{{t := %s; %s.%s = %s}}", gpr_field(i.rt), gpr_field(i.rd), view, expr))
	case:
		append(out, fmt.tprintf("{{s, t := %s, %s; %s.%s = %s}}", gpr_field(i.rs), gpr_field(i.rt), gpr_field(i.rd), view, expr))
	}
	return true
}

branch_cond :: proc(i: Insn) -> string {
	rs, rt := i.rs, i.rt
	#partial switch i.op {
	case .BEQ, .BEQL:
		if rs == rt {return "true"}
		return fmt.tprintf("%s == %s", R64(rs), R64(rt))
	case .BNE, .BNEL:     return fmt.tprintf("%s != %s", R64(rs), R64(rt))
	case .BLEZ, .BLEZL:   return fmt.tprintf("%s <= 0", S64(rs))
	case .BGTZ, .BGTZL:   return fmt.tprintf("%s > 0", S64(rs))
	case .BLTZ, .BLTZL, .BLTZAL, .BLTZALL: return fmt.tprintf("%s < 0", S64(rs))
	case .BGEZ, .BGEZL, .BGEZAL, .BGEZALL:
		if rs == 0 {return "true"}
		return fmt.tprintf("%s >= 0", S64(rs))
	case .BC1F, .BC1FL: return "c.fcr31 & 0x800000 == 0"
	case .BC1T, .BC1TL: return "c.fcr31 & 0x800000 != 0"
	}
	// COP0/COP2 condition lines
	return fmt.tprintf("ps2.bc_cond(%s)", hexu(i.w))
}

// Labels other than the entry whose address the program takes: function
// pointers into code the discovery merged into a preceding function. Only
// those f has code at: discover also labels the word after a labelled delay
// slot, which after f's last instruction is f.end, the entry of the next
// function (or, where none starts there, no function's: interpreted).
interior_entries :: proc(e: ^Emitter, f: ^Func) -> []u32 {
	out := make([dynamic]u32, context.temp_allocator)
	for l in f.labels {
		if l != f.entry && l in e.refs^ && l in f.insns {append(&out, l)}
	}
	sort_u32(out[:])
	return out[:]
}

emit_func :: proc(e: ^Emitter, f: ^Func) {
	sb := &e.sb
	if len(interior_entries(e, f)) > 0 {
		// Enterable at several addresses: the body takes the start pc.
		fmt.sbprintfln(sb, "f_%08x :: proc() {{f_%08x_at(%s)}}\n", f.entry, f.entry, hexu(f.entry))
		fmt.sbprintfln(sb, "f_%08x_at :: proc(start: u32) {{", f.entry)
		fmt.sbprintln(sb, "\tc := &cpu.state")
		fmt.sbprintfln(sb, "\tif kernel.trace_on {{kernel.trace_call(start)}}")
		fmt.sbprintln(sb, "\tif c.cycles >= cpu.state.next_event {kernel.run_events()}")
		fmt.sbprintln(sb, "\tpc := start")
	} else {
		fmt.sbprintfln(sb, "f_%08x :: proc() {{", f.entry)
		fmt.sbprintln(sb, "\tc := &cpu.state")
		fmt.sbprintfln(sb, "\tif kernel.trace_on {{kernel.trace_call(%s)}}", hexu(f.entry))
		fmt.sbprintln(sb, "\tif c.cycles >= cpu.state.next_event {kernel.run_events()}")
		fmt.sbprintfln(sb, "\tpc: u32 = %s", hexu(f.entry))
	}
	fmt.sbprintln(sb, "\tfor {")
	fmt.sbprintln(sb, "\t\tswitch pc {")

	body := make([dynamic]string, 0, 64, context.temp_allocator)
	close_case :: proc(sb: ^strings.Builder, body: ^[dynamic]string) {
		for s in body {
			fmt.sbprintfln(sb, "\t\t\t%s", s)
		}
		clear(body)
	}
	// Open Branch, Jump_Reg and If_Taken steps; each If_Taken indents its
	// statements one tab, except cycle charges.
	open := make([dynamic]Step_Kind, 0, 4, context.temp_allocator)
	depth := 0
	for s in lower(f, e.cycles, e.quiet, each = true) {
		tab := strings.repeat("\t", depth, context.temp_allocator)
		put :: proc(body: ^[dynamic]string, tab: string, line: string) {
			append(body, fmt.tprintf("%s%s", tab, line))
		}
		switch s.kind {
		case .Case:
			if s.check {append(&body, "fallthrough")}
			close_case(sb, &body)
			fmt.sbprintfln(sb, "\t\tcase %s:", hexu(s.target))
		case .Op:
			n := len(body)
			if emit_op(s.i, &body) {count_slow(e.slow, s.i)}
			for k in n ..< len(body) {body[k] = fmt.tprintf("%s%s", tab, body[k])}
		case .Cycles:
			append(&body, fmt.tprintf("c.cycles += %d", s.n))
		case .Return:
			put(&body, tab, "return")
		case .Goto:
			put(&body, tab, fmt.tprintf("pc = %s", hexu(s.target)))
			if s.check {put(&body, tab, "if c.cycles >= cpu.state.next_event {kernel.run_events()}")}
			put(&body, tab, "continue")
		case .Call:
			put(&body, tab, call_stmt(e, s.target))
			put(&body, tab, LEAVE)
		case .Branch:
			put(&body, tab, "{")
			put(&body, tab, fmt.tprintf("t := %s", branch_cond(s.i)))
			append(&open, s.kind)
		case .Link:
			put(&body, tab, fmt.tprintf("%s.d[0] = %s", gpr_field(s.n), hexu(s.target)))
		case .If_Taken:
			put(&body, tab, "if t {")
			append(&open, s.kind)
			depth += 1
		case .Jump_Reg:
			put(&body, tab, "{")
			put(&body, tab, fmt.tprintf("t := %s", R32(u8(s.n))))
			append(&open, s.kind)
		case .Call_Reg:
			put(&body, tab, fmt.tprintf("if t != %s {{", hexu(s.n)))
			put(&body, tab, "\tcpu.call(t)")
			put(&body, tab, fmt.tprintf("\t%s", LEAVE))
			put(&body, tab, "}")
		case .Leave:
			panic("Leave: lower's exact only")
		case .Goto_Reg:
			put(&body, tab, "pc = t")
			put(&body, tab, "if c.cycles >= cpu.state.next_event {kernel.run_events()}")
			put(&body, tab, "continue")
		case .End:
			if pop(&open) == .If_Taken {depth -= 1}
			put(&body, strings.repeat("\t", depth, context.temp_allocator), "}")
		}
	}
	close_case(sb, &body)
	fmt.sbprintln(sb, "\t\tcase:")
	// Jump to an address that is not a label: the jr target table missed it.
	fmt.sbprintfln(sb, "\t\t\tcpu.jump_unknown(%s, pc)", hexu(f.entry))
	fmt.sbprintln(sb, "\t\t\treturn")
	fmt.sbprintln(sb, "\t\t}")
	fmt.sbprintln(sb, "\t}")
	fmt.sbprintln(sb, "}")
	fmt.sbprintln(sb, "")
}

// After each guest call: an unwind past this function (cpu.state.unwinding, ps2
// interp_call) returns from it at once.
@(private = "file")
LEAVE :: "if cpu.state.unwinding {return}"

call_stmt :: proc(e: ^Emitter, t: u32) -> string {
	hooked := e.hooked != nil && t in e.hooked^
	if pkg, ok := e.pkg_of[t]; ok && pkg == e.pkg && !hooked {
		return fmt.tprintf("f_%08x()", t)
	}
	return fmt.tprintf("cpu.call(%s)", hexu(t))
}

sort_u32 :: proc(a: []u32) {
	// insertion is too slow for big functions; use the core sort
	coldsort.sort(a)
}
