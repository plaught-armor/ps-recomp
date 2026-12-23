// The VU1 microprograms of an EE program's .vutext compiled to Odin, as
// <out>/vu1/code.odin, and captured VU0 microprograms as <out>/vu0/code.odin.
//
// .vutext holds whole programs, each a run of VIF MPG chunks loading
// consecutive micro memory from address 0. A program becomes one proc with a
// switch case per instruction pair, so it can be entered at any pair:
// straight-line pairs fall through, a branch inlines its delay slot and
// re-dispatches. Pairs keep the interpreter's semantics (the runtime's
// vu/vu.odin): the common ops are specialized, the rest call back into it.
// Whatever does not fit (a branch or E bit in a delay slot, code running past
// the program) returns to the interpreter at that pair.
//
// Microcode the EE builds from VIF MPG packets in data has no .vutext; the
// vu0_capture and vu1_capture options name VU0_CAPTURE and VU1_CAPTURE files
// recorded from a run (the runtime's vu/capture.odin). VU0 microcode comes
// only from a capture. Each captured entry into each captured micro
// image becomes a program holding only the pairs reachable from that entry:
// fallthrough and branch targets, stopping at a JR/JALR (whose captured
// targets are entries of their own) and after an E bit. Its code is
// registered as ranges of micro memory, which the runtime compares against
// the live micro memory before running it; a pair no program covers runs in
// the interpreter.
//
// On VU1, MAC flags are computed only where a later FMAND/FMEQ/FMOR or an
// exit can see them, and on either unit each pair shifts only the older
// flag values that a later read or an exit can see (program.odin). VU1
// status is computed the same way, but only when some VU1 program reads it
// (FSEQ, FSAND or FSOR, which compiled code reads in old_status[2] as the
// interpreter does; program.odin reads_status): nothing else on the
// gate discs reads it, and the runtime makes a compat row of any read that
// comes after such code (vu1_status_read). Its sticky bits keep every
// write, so then every upper op before a
// read or an exit computes it. VU0 status is the same, with VU0's
// programs' reads: an EE CFC2 of it after code that dropped it is a compat
// row too (vu0_status_read).
//
// The same upper ops, and the register-only lower ops, also serve the EE
// recompiler as VU0 macro instructions (emit_macro), where CFC2 can read MAC
// and status at any time, so both are always computed.
//
// Which programs there are, and what is known of their pairs, is
// program.odin's; this file writes them as Odin.
package vu

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "../mips"

// Each unit's data memory size, for mq.
@(private = "file", rodata)
MEM := [Unit]string {
	.VU0 = "vu.VU0_MEM",
	.VU1 = "vu.VU1_MEM",
}

// -define:VU_CLAMP_ELIDE=false clamps every operand, as the interpreter.
VU_CLAMP_ELIDE :: #config(VU_CLAMP_ELIDE, true)

// What straight-line code knows of the VF registers. lanes: the lanes of
// each (dest bits: x 8, y 4, z 2, w 1) holding a value clamp4 leaves alone;
// an operand read only from those lanes skips its clamp4. clamped: the
// local c<r>_<n> of the case body holding clamp4(vf[r].f), n, or 0; a
// later operand vf[r] reads it instead of clamping again.
@(private = "file")
Known :: struct {
	lanes:   [32]u8,
	clamped: [32]int,
	n:       int, // the locals declared, for unique names
	nested:  bool, // in a block, whose locals the case body cannot see
}

// The lanes every pair entered from a jump, a call or a resume knows: vf0
// is always (0, 0, 0, 1). native.odin's lanes start from it too.
@(private)
KNOWN_NONE :: [32]u8{0 = 15}

// Forget all but vf0 and the locals' names.
@(private = "file")
forget :: proc(known: ^Known) {
	known.lanes = KNOWN_NONE
	known.clamped = {}
}

// vf[r]'s dest lanes were written: no longer known, nor clamped in a local.
@(private = "file")
overwrite :: proc(known: ^Known, r, dest: u32) {
	if known == nil {return}
	known.lanes[r] &~= u8(dest)
	known.clamped[r] = 0
}

@(private = "file")
lanes :: proc(dest: u32) -> [4]bool {
	return {dest & 8 != 0, dest & 4 != 0, dest & 2 != 0, dest & 1 != 0}
}

// Which flags an upper op computes: none, MAC (VU1 micro mode, where it is
// live), MAC and status (macro mode, VU0 micro mode, VU1 where status is
// live), or MAC and status bits 0-3 alone, without the sticky bits (VU1
// where status is live and only STATUS_LOW is kept).
@(private)
Flags :: enum u8 {None, Mac, Mac_Status, Mac_Status_Low}

// Emit the upper op, or nothing and slow when it is not specialized.
// known, when not nil, is updated for the registers written and elides
// clamps of operands it covers.
@(private = "file")
emit_upper :: proc(sb: ^strings.Builder, uw: u32, flags: Flags, known: ^Known) -> (slow: bool) {
	dest := (uw >> 21) & 15
	ft, fs, fd := (uw >> 16) & 31, (uw >> 11) & 31, (uw >> 6) & 31
	fn := uw & 63
	bc := uw & 3
	Op :: enum {Add, Sub, Madd, Msub, Max, Mini, Mul}
	OPS := [Op]string {
		.Add  = "vadd(s, %s)",
		.Sub  = "vadd(s, -%s)",
		.Madd = "vadd(v.acc.f, vmul(s, %s))",
		.Msub = "vadd(v.acc.f, -vmul(s, %s))",
		.Max  = "vmax",
		.Mini = "vmin",
		.Mul  = "vmul(s, %s)",
	}
	BC := [4]string{"sp(t.x)", "sp(t.y)", "sp(t.z)", "sp(t.w)"}
	// Write r to fd (or ACC), with the flags asked for. The add and
	// multiply family clamps its operands as the interpreter's vu_op does,
	// except the lanes read (sl of fs, tl of ft) known clamped, and clamps
	// each other operand once per case body.
	arith :: proc(sb: ^strings.Builder, expr: string, dst: string, dest, fs, ft, sl, tl: u32, flags: Flags, known: ^Known) {
		if dst == "" && flags == .None {return}
		operand :: proc(sb: ^strings.Builder, known: ^Known, r, l: u32) -> string {
			if known == nil {return fmt.tprintf("clamp4(vf[%d].f)", r)}
			if u32(known.lanes[r]) & l == l {return fmt.tprintf("vf[%d].f", r)}
			if known.clamped[r] == 0 {
				if known.nested {return fmt.tprintf("clamp4(vf[%d].f)", r)}
				known.n += 1
				known.clamped[r] = known.n
				fmt.sbprintfln(sb, "\t\t\tc%d_%d := clamp4(vf[%d].f)", r, known.n, r)
			}
			return fmt.tprintf("c%d_%d", r, known.clamped[r])
		}
		e, _ := strings.replace_all(expr, "v.q", "fclamp(v.q)", context.temp_allocator)
		e, _ = strings.replace_all(e, "v.i", "fclamp(v.i)", context.temp_allocator)
		s := operand(sb, known, fs, sl)
		t := strings.contains(expr, "t") ? operand(sb, known, ft, tl) : ""
		fmt.sbprintf(sb, "\t\t\t{{s := %s; ", s)
		if t != "" {fmt.sbprintf(sb, "t := %s; ", t)}
		fmt.sbprintf(sb, "x := clamp4(%s); ", e)
		if flags != .None {fmt.sbprintf(sb, "v.mac = mac4(x, 0x%x); ", dest)}
		if flags == .Mac_Status {fmt.sbprintf(sb, "put_status(v); ")}
		if flags == .Mac_Status_Low {fmt.sbprintf(sb, "put_status_low(v); ")}
		store(sb, dst, dest)
		end_block(sb)
	}
	// fd's dest lanes now hold a clamp4 result.
	wrote :: proc(known: ^Known, fd, dest: u32) {
		if known == nil || fd == 0 {return}
		known.lanes[fd] |= u8(dest)
		known.clamped[fd] = 0
	}
	vfd := fd == 0 ? "" : fmt.tprintf("vf[%d]", fd)
	if fn < 0x3c {
		op: Op
		b: string
		switch fn {
		case 0x00 ..= 0x1b:
			op = Op(fn >> 2)
			b = BC[bc]
		case 0x1c: op, b = .Mul, "sp(v.q)"
		case 0x1d: op, b = .Max, "sp(v.i)"
		case 0x1e: op, b = .Mul, "sp(v.i)"
		case 0x1f: op, b = .Mini, "sp(v.i)"
		case 0x20: op, b = .Add, "sp(v.q)"
		case 0x21: op, b = .Madd, "sp(v.q)"
		case 0x22: op, b = .Add, "sp(v.i)"
		case 0x23: op, b = .Madd, "sp(v.i)"
		case 0x24: op, b = .Sub, "sp(v.q)"
		case 0x25: op, b = .Msub, "sp(v.q)"
		case 0x26: op, b = .Sub, "sp(v.i)"
		case 0x27: op, b = .Msub, "sp(v.i)"
		case 0x28: op, b = .Add, "t"
		case 0x29: op, b = .Madd, "t"
		case 0x2a: op, b = .Mul, "t"
		case 0x2b: op, b = .Max, "t"
		case 0x2c: op, b = .Sub, "t"
		case 0x2d: op, b = .Msub, "t"
		case 0x2e: // OPMSUB
			arith(sb, "vadd(v.acc.f, -vmul([4]f32{s.y, s.z, s.x, 0}, [4]f32{t.z, t.x, t.y, 0}))", vfd, 0xe, fs, ft, 0xe, 0xe, flags, known)
			wrote(known, fd, 0xe)
			return
		case 0x2f: op, b = .Mini, "t"
		case: return true
		}
		if op == .Max || op == .Mini {
			// The raw words, unclamped, and no flags: vmax in VU_HELPERS.
			// Each lane is one of the operands' lanes, so it is known when
			// both are.
			if vfd == "" {return}
			if known != nil {
				kt: u8 = 0 // v.i is never known
				if b == "t" {kt = known.lanes[ft]} else if fn < 0x1c && known.lanes[ft] & (8 >> bc) != 0 {kt = 15}
				k := u8(dest) & known.lanes[fs] & kt
				overwrite(known, fd, dest)
				known.lanes[fd] |= k
			}
			fmt.sbprintf(sb, "\t\t\t{{s := vf[%d].u; ", fs)
			if b != "sp(v.i)" {fmt.sbprintf(sb, "t := vf[%d].u; ", ft)}
			if b == "sp(v.i)" {b = "spu(transmute(u32)v.i)"}
			if strings.has_prefix(b, "sp(") {b = strings.concatenate({"spu(", b[3:]}, context.temp_allocator)}
			fmt.sbprintf(sb, "x := %s(s, %s); ", OPS[op], b)
			store(sb, vfd, dest, "u")
			end_block(sb)
			return
		}
		tl: u32 = b == "t" ? dest : 0
		if fn < 0x1c {tl = 8 >> bc}
		arith(sb, fmt.tprintf(OPS[op], b), vfd, dest, fs, ft, dest, tl, flags, known)
		wrote(known, fd, dest)
		return
	}
	sp := ((uw >> 4) & 0x7c) | (uw & 3)
	acc :: "v.acc"
	op: Op
	b: string
	switch sp {
	case 0x00 ..= 0x0f:
		op = Op(sp >> 2)
		b = BC[bc]
	case 0x10 ..= 0x13: // ITOF
		if ft == 0 {return}
		SCALE := [4]string{"1", "1.0 / 16", "1.0 / 4096", "1.0 / 32768"}
		fmt.sbprintf(sb, "\t\t\t{{s := vf[%d].i; x := clamp4([4]f32{{f32(s.x), f32(s.y), f32(s.z), f32(s.w)}} * sp(%s)); ",
			fs, SCALE[bc])
		store(sb, fmt.tprintf("vf[%d]", ft), dest)
		end_block(sb)
		wrote(known, ft, dest)
		return
	case 0x14 ..= 0x17: // FTOI
		if ft == 0 || dest == 0 {return}
		SCALE := [4]string{"1", "16", "4096", "32768"}
		fmt.sbprintf(sb, "\t\t\t{{s := vf[%d].f; ", fs)
		for on, k in lanes(dest) {
			if on {fmt.sbprintf(sb, "vf[%d].i[%d] = cvt_w(s[%d] * %s); ", ft, k, k, SCALE[bc])}
		}
		end_block(sb)
		overwrite(known, ft, dest)
		return
	case 0x18 ..= 0x1b: op, b = .Mul, BC[bc]
	case 0x1c: op, b = .Mul, "sp(v.q)"
	case 0x1d: // ABS
		if ft == 0 {return}
		fmt.sbprintf(sb, "\t\t\t{{s := vf[%d].f; x := clamp4([4]f32{{abs(s.x), abs(s.y), abs(s.z), abs(s.w)}}); ", fs)
		store(sb, fmt.tprintf("vf[%d]", ft), dest)
		end_block(sb)
		wrote(known, ft, dest)
		return
	case 0x1e: op, b = .Mul, "sp(v.i)"
	case 0x1f: // CLIP
		fmt.sbprintfln(sb, "\t\t\tclip(v, vf[%d].f, vf[%d].f)", fs, ft)
		return
	case 0x20: op, b = .Add, "sp(v.q)"
	case 0x21: op, b = .Madd, "sp(v.q)"
	case 0x22: op, b = .Add, "sp(v.i)"
	case 0x23: op, b = .Madd, "sp(v.i)"
	case 0x24: op, b = .Sub, "sp(v.q)"
	case 0x25: op, b = .Msub, "sp(v.q)"
	case 0x26: op, b = .Sub, "sp(v.i)"
	case 0x27: op, b = .Msub, "sp(v.i)"
	case 0x28: op, b = .Add, "t"
	case 0x29: op, b = .Madd, "t"
	case 0x2a: op, b = .Mul, "t"
	case 0x2c: op, b = .Sub, "t"
	case 0x2d: op, b = .Msub, "t"
	case 0x2e: // OPMULA
		arith(sb, "vmul([4]f32{s.y, s.z, s.x, 0}, [4]f32{t.z, t.x, t.y, 0})", acc, 0xe, fs, ft, 0xe, 0xe, flags, known)
		return
	case 0x2f: return // NOP
	case: return true
	}
	tl: u32 = b == "t" ? dest : 0
	if sp < 0x10 || (sp >= 0x18 && sp < 0x1c) {tl = 8 >> bc}
	arith(sb, fmt.tprintf(OPS[op], b), acc, dest, fs, ft, dest, tl, flags, known)
	return
}

// VU0 macro instruction w (COP2 with CO set) as one statement for the EE
// recompiler, with the semantics of the interpreter's vu_op: a block binding
// VU0 as `v`, `vf` or `vi`, a call, or "" for an op that does nothing. ok is
// false, with no code, for the ops left to the interpreter (the lower ops
// that touch P, R or other registers). The
// code needs VU_HELPERS and MACRO_HELPERS in its package and the runtime's
// vu as `vu`.
emit_macro :: proc(w: u32) -> (code: string, ok: bool) {
	sb := strings.builder_make(context.temp_allocator)
	fn := w & 63
	sp := ((w >> 4) & 0x7c) | (w & 3)
	bind := "v := &vu.vu0; vf := &v.vf; "
	flags := ""
	switch {
	case fn < 0x30 || (fn >= 0x3c && sp < 0x30):
		if emit_upper(&sb, w, .Mac_Status, nil) {return}
		// Z, S, U and O written whole: no longer stale after a VU0 program
		// whose code did not keep them (vu.vu0_status_stale).
		if strings.contains(strings.to_string(sb), "put_status(v)") {flags = "vu.vu0_status_stale &~= 0xf; "}
	case fn == 0x38: return fmt.tprintf("vu.vu0_call_micro(0x%x)", ((w >> 6) & 0x7fff) * 8), true // VCALLMS
	case fn == 0x39: return "vu.vu0_call_micro(vu.vu0.cmsar * 8)", true // VCALLMSR
	case fn < 0x3c:
		if fn > 0x35 || fn == 0x33 {return} // no op
		bind = "vi := &vu.vu0.vi; "
	case sp == 0x30 || sp == 0x31 || sp == 0x3b: // VMOVE, VMR32, VWAITQ
		bind = "vf := &vu.vu0.vf; "
	case sp == 0x3c || sp == 0x3d: // VMTIR, VMFIR
		bind = "vf := &vu.vu0.vf; vi := &vu.vu0.vi; "
	case sp == 0x38 || sp == 0x3a: // VDIV, VRSQRT
		flags = fmt.tprintf("div_flags(v, vf[%d].f[%d], vf[%d].f[%d]); ", (w >> 11) & 31, (w >> 21) & 3, (w >> 16) & 31, (w >> 23) & 3)
	case sp == 0x39: // VSQRT
		flags = fmt.tprintf("div_flags(v, 1, vf[%d].f[%d] < 0 ? 0 : 1); ", (w >> 16) & 31, (w >> 23) & 3)
	case sp >= 0x34 && sp <= 0x37, sp == 0x3e, sp == 0x3f: // VLQI, VSQI, VLQD, VSQD, VILWR, VISWR
		// VLQI with ft 0 or no dest lanes and VSQI with none never touch vf
		bind = "v := &vu.vu0; vf := &v.vf; vi := &v.vi; _ = vf; "
	case:
		return
	}
	if fn >= 0x30 && (fn < 0x3c || sp >= 0x30) {
		// The micro lower word (opcode 0x40) has the same fields. Its
		// fallback calls VU0's micro-mode interpreter, never right for a
		// macro op.
		if emit_lower(&sb, (w & 0x1ffffff) | 0x40 << 25, PC_MACRO, "vu.VU0_MEM", "v.q") {return "", false}
	}
	body := strings.trim_space(strings.to_string(sb))
	if body == "" {return "", true}
	return fmt.tprintf("{{%s%s%s}}", bind, flags, body), true
}

// Close a one-line block of "stmt; " statements without the last "; ",
// which -strict-style rejects.
@(private = "file")
end_block :: proc(sb: ^strings.Builder) {
	if strings.has_suffix(strings.to_string(sb^), "; ") {resize(&sb.buf, len(sb.buf) - 2)}
	fmt.sbprintln(sb, "}")
}

// Store the dest lanes of x into dst's field ("" discards).
@(private = "file")
store :: proc(sb: ^strings.Builder, dst: string, dest: u32, field := "f") {
	if dst == "" {return}
	if dest == 15 {
		fmt.sbprintf(sb, "%s.%s = x", dst, field)
		return
	}
	for on, k in lanes(dest) {
		if on {fmt.sbprintf(sb, "%s.%s[%d] = x[%d]; ", dst, field, k, k)}
	}
}

// The unit emit_lower's interpreter fallback calls, from its mem.
@(private = "file", thread_local)
lower_unit: int

// The bit of a VU0 quadword address that reaches VU1's registers, the
// runtime's vu.VU0_WINDOW.
VU0_WINDOW :: 0x400
// The pc a macro op's window load passes vu.vu0_lower: ps2/vu VU_PC_MACRO.
PC_MACRO :: max(u32)

// For a lower op lw that loads or stores data memory, the VI register
// its address comes from and the offset added to it, -1 for the
// decrementing LQD and SQD.
@(private = "file")
vu0_mem_base :: proc(lw: u32) -> (n: u32, off: u16, ok: bool) {
	it, is := (lw >> 16) & 15, (lw >> 11) & 15
	imm11 := u16(i16(u16(lw & 0x7ff) << 5) >> 5)
	switch lw >> 25 {
	case 0x00, 0x04, 0x05: return is, imm11, true // LQ, ILW, ISW
	case 0x01: return it, imm11, true // SQ
	case 0x40:
		if lw & 0x3c != 0x3c {return}
		switch ((lw >> 4) & 0x7c) | (lw & 3) {
		case 0x34, 0x3e, 0x3f: return is, 0, true // LQI, ILWR, ISWR
		case 0x35: return it, 0, true // SQI
		case 0x36: return is, 0xffff, true // LQD
		case 0x37: return it, 0xffff, true // SQD
		}
	}
	return
}

// Emit a non-branch lower op. mem names the VU's data memory size for mq.
@(private = "file")
// The quadword helper a store of emit_lower's unit calls: mqs on VU1, for
// a pending XGKICK, else mq.
mq_store :: proc() -> string {return lower_unit == 1 && kick_timed ? "mqs" : "mq"}

emit_lower :: proc(sb: ^strings.Builder, lw, pc: u32, mem: string, q := "v.q_next", window := true) -> (slow: bool) {
	lower_unit = mem == MEM[.VU0] ? 0 : 1
	dest := (lw >> 21) & 15
	ft, fs, fd := (lw >> 16) & 31, (lw >> 11) & 31, (lw >> 6) & 31
	it, is := ft & 15, fs & 15
	fsf := (lw >> 21) & 3
	imm11 := u16(i16(u16(lw & 0x7ff) << 5) >> 5)
	imm15 := u16(((lw >> 10) & 0x7800) | (lw & 0x7ff))
	imm12 := ((lw >> 10) & 0x800) | (lw & 0x7ff)
	imm24 := lw & 0xffffff
	L := lanes(dest)
	// Lane k of src to lane k of dst for the dest lanes; all four as one
	// whole-array copy.
	copy_lanes :: proc(sb: ^strings.Builder, L: [4]bool, dst, src: string) {
		if L == {true, true, true, true} {
			fmt.sbprintf(sb, "%s = %s; ", dst, src)
			return
		}
		for on, k in L {
			if on {fmt.sbprintf(sb, "%s[%d] = %s[%d]; ", dst, k, src, k)}
		}
	}
	// ILW and ILWR at address addr: the last dest lane wins.
	ilw :: proc(sb: ^strings.Builder, L: [4]bool, it: u32, addr, mem: string) {
		if it == 0 || L == {} {return}
		k := 3
		for !L[k] {k -= 1}
		fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(mq(v, %s, %s)[%d])", it, addr, mem, k)
	}
	// ISW and ISWR at address addr.
	isw :: proc(sb: ^strings.Builder, L: [4]bool, it: u32, addr, mem: string) {
		if L == {} {return}
		fmt.sbprintf(sb, "\t\t\t{{q := %s(v, %s, %s); x := u32(vi[%d]); ", mq_store(), addr, mem, it)
		for on, k in L {
			if on {fmt.sbprintf(sb, "q[%d] = x; ", k)}
		}
		end_block(sb)
	}
	efu :: proc(sb: ^strings.Builder, fs: u32, p: string) {
		fmt.sbprintfln(sb, "\t\t\t{{s := clamp4(vf[%d].f); v.p_next = %s}", fs, p)
	}
	interp :: proc(sb: ^strings.Builder, lw, pc: u32) -> bool {
		fmt.sbprintfln(sb, "\t\t\tvu.vu%d_lower(0x%08x, 0x%04x)", lower_unit, lw, pc)
		return true
	}
	// A VU0 address with bit 0x400 set reaches VU1's registers (the
	// runtime's vu0_window_load), which the interpreter maps: tested before
	// the op touches anything. Even a vi0 base is tested, as an integer op
	// with a field of 16 writes vi[0].
	if n, off, ok := vu0_mem_base(lw); ok && window && lower_unit == 0 {
		fast := strings.builder_make(context.temp_allocator)
		slow = emit_lower(&fast, lw, pc, mem, q, false)
		if strings.builder_len(fast) != 0 {
			fmt.sbprintfln(sb, "\t\t\tif (vi[%d] + 0x%x) & 0x%x != 0 {{vu.vu0_lower(0x%08x, 0x%04x)}} else {{", n, off, VU0_WINDOW, lw, pc)
			strings.write_string(sb, strings.to_string(fast))
			fmt.sbprintln(sb, "\t\t\t}")
		}
		return
	}
	// XTOP and XGKICK exist only on VU1: VU0's interpreter stops on them.
	if lower_unit == 0 && lw >> 25 == 0x40 && lw & 0x3c == 0x3c {
		switch ((lw >> 4) & 0x7c) | (lw & 3) {
		case 0x68, 0x6c: return interp(sb, lw, pc)
		}
	}
	switch lw >> 25 {
	case 0x00: // LQ
		if ft == 0 || dest == 0 {return}
		fmt.sbprintf(sb, "\t\t\t{{q := mq(v, vi[%d] + 0x%x, %s); ", is, imm11, mem)
		copy_lanes(sb, L, fmt.tprintf("vf[%d].u", ft), "q^")
		end_block(sb)
	case 0x01: // SQ
		if dest == 0 {return}
		fmt.sbprintf(sb, "\t\t\t{{q := %s(v, vi[%d] + 0x%x, %s); ", mq_store(), it, imm11, mem)
		copy_lanes(sb, L, "q^", fmt.tprintf("vf[%d].u", fs))
		end_block(sb)
	case 0x04: ilw(sb, L, it, fmt.tprintf("vi[%d] + 0x%x", is, imm11), mem) // ILW
	case 0x05: isw(sb, L, it, fmt.tprintf("vi[%d] + 0x%x", is, imm11), mem) // ISW
	case 0x08: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] + 0x%x", it, is, imm15)} // IADDIU
	case 0x09: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] - 0x%x", it, is, imm15)} // ISUBIU
	// The flag reads see the flags four pairs late (program.odin), in
	// old_clip[2] and old_mac[2].
	case 0x10: fmt.sbprintfln(sb, "\t\t\tvi[1] = u16(v.old_clip[2] & 0xffffff == 0x%x)", imm24) // FCEQ
	case 0x11: fmt.sbprintfln(sb, "\t\t\tv.clip = 0x%x", imm24) // FCSET
	case 0x12: fmt.sbprintfln(sb, "\t\t\tvi[1] = u16(v.old_clip[2] & 0x%x != 0)", imm24) // FCAND
	case 0x13: fmt.sbprintfln(sb, "\t\t\tvi[1] = u16((v.old_clip[2] | 0x%x) & 0xffffff == 0xffffff)", imm24) // FCOR
	// Status the same, in old_status[2], sticky bits included.
	case 0x14: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(v.old_status[2] & 0xfff == 0x%x)", it, imm12)} // FSEQ
	case 0x16: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(v.old_status[2] & 0x%x)", it, imm12)} // FSAND
	case 0x17: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16((v.old_status[2] | 0x%x) & 0xfff == 0xfff)", it, imm12)} // FSOR
	case 0x18: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(v.old_mac[2] & 0xffff == u32(vi[%d]))", it, is)} // FMEQ
	case 0x1a: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(v.old_mac[2]) & vi[%d]", it, is)} // FMAND
	case 0x1b: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16((v.old_mac[2] | u32(vi[%d])) & 0xffff == 0xffff)", it, is)} // FMOR
	case 0x1c: if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(v.old_clip[2] & 0xfff)", it)} // FCGET
	case 0x40:
		if lw & 63 < 0x3c {
			switch lw & 63 {
			case 0x30: if fd != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] + vi[%d]", fd & 15, fs & 15, ft & 15)}
			case 0x31: if fd != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] - vi[%d]", fd & 15, fs & 15, ft & 15)}
			case 0x32: // IADDI: imm5 in the fd field
				imm := u16(i16(i8(u8(fd) << 3) >> 3))
				if ft != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] + 0x%x", ft & 15, fs & 15, imm)}
			case 0x34: if fd != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] & vi[%d]", fd & 15, fs & 15, ft & 15)}
			case 0x35: if fd != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = vi[%d] | vi[%d]", fd & 15, fs & 15, ft & 15)}
			case: return interp(sb, lw, pc)
			}
			return
		}
		switch ((lw >> 4) & 0x7c) | (lw & 3) {
		case 0x30: // MOVE
			if ft == 0 || dest == 0 {return}
			fmt.sbprintf(sb, "\t\t\t{{r := vf[%d].u; ", fs)
			copy_lanes(sb, L, fmt.tprintf("vf[%d].u", ft), "r")
			end_block(sb)
		case 0x31: // MR32
			if ft == 0 || dest == 0 {return}
			fmt.sbprintf(sb, "\t\t\t{{r := vf[%d].u; ", fs)
			for on, k in L {
				if on {fmt.sbprintf(sb, "vf[%d].u[%d] = r[%d]; ", ft, k, (k + 1) & 3)}
			}
			end_block(sb)
		case 0x34, 0x36: // LQI, LQD
			fmt.sbprint(sb, "\t\t\t{")
			if lw & 3 == 2 {fmt.sbprintf(sb, "vi[%d] -= 1; ", is)}
			if ft != 0 && dest != 0 {
				fmt.sbprintf(sb, "q := mq(v, vi[%d], %s); ", is, mem)
				copy_lanes(sb, L, fmt.tprintf("vf[%d].u", ft), "q^")
			}
			if lw & 3 == 0 && is != 0 {fmt.sbprintf(sb, "vi[%d] += 1; ", is)}
			fmt.sbprintln(sb, "vi[0] = 0}")
		case 0x35, 0x37: // SQI, SQD
			fmt.sbprint(sb, "\t\t\t{")
			if lw & 3 == 3 {fmt.sbprintf(sb, "vi[%d] -= 1; ", it)}
			if dest != 0 {
				fmt.sbprintf(sb, "q := %s(v, vi[%d], %s); ", mq_store(), it, mem)
				copy_lanes(sb, L, "q^", fmt.tprintf("vf[%d].u", fs))
			}
			if lw & 3 == 1 && it != 0 {fmt.sbprintf(sb, "vi[%d] += 1; ", it)}
			fmt.sbprintln(sb, "vi[0] = 0}")
		case 0x38: // DIV
			fmt.sbprintfln(sb, "\t\t\t%s = fdiv(vf[%d].f[%d], vf[%d].f[%d])", q, fs, (lw >> 21) & 3, ft, (lw >> 23) & 3)
			if q == "v.q" {fmt.sbprintln(sb, "\t\t\tv.q_next = v.q")} // as vu0_macro leaves it, drained
		case 0x39: // SQRT
			fmt.sbprintfln(sb, "\t\t\t%s = math.sqrt(abs(fclamp(vf[%d].f[%d])))", q, ft, (lw >> 23) & 3)
			if q == "v.q" {fmt.sbprintln(sb, "\t\t\tv.q_next = v.q")} // as vu0_macro leaves it, drained
		case 0x3a: // RSQRT
			fmt.sbprintfln(sb, "\t\t\t%s = frsqrt(vf[%d].f[%d], vf[%d].f[%d])", q, fs, (lw >> 21) & 3, ft, (lw >> 23) & 3)
			if q == "v.q" {fmt.sbprintln(sb, "\t\t\tv.q_next = v.q")} // as vu0_macro leaves it, drained
		case 0x3b, 0x7b: // WAITQ, WAITP
		case 0x3c: // MTIR
			if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(vf[%d].u[%d])", it, fs, (lw >> 21) & 3)}
		case 0x3d: // MFIR
			if ft == 0 || dest == 0 {return}
			fmt.sbprintf(sb, "\t\t\t{{x := u32(i32(i16(vi[%d]))); ", is)
			for on, k in L {
				if on {fmt.sbprintf(sb, "vf[%d].u[%d] = x; ", ft, k)}
			}
			end_block(sb)
		case 0x68, 0x69: // XTOP (VU1 only), XITOP: from the VU's own VIF
			// Only VIF MSCAL sets TOP and ITOP, before it runs the program
			// synchronously, so they hold for the whole run.
			vif := mem == "vu.VU1_MEM" ? 1 : 0
			assert(vif == 1 || lw & 3 == 1, "vu: XTOP exists only on VU1")
			if it != 0 {fmt.sbprintfln(sb, "\t\t\tvi[%d] = u16(vu.vifs[%d].%s)", it, vif, lw & 3 == 0 ? "top" : "itop")}
		case 0x3e: ilw(sb, L, it, fmt.tprintf("vi[%d]", is), mem) // ILWR
		case 0x3f: isw(sb, L, it, fmt.tprintf("vi[%d]", is), mem) // ISWR
		case 0x6c: fmt.sbprintfln(sb, "\t\t\tvu.vu1_xgkick(vi[%d])", is) // XGKICK
		case 0x64: // MFP: no flags, clamped as the interpreter's put_raw
			if ft == 0 || dest == 0 {return}
			fmt.sbprint(sb, "\t\t\t{p := fclamp(v.p); ")
			for on, k in L {
				if on {fmt.sbprintf(sb, "vf[%d].f[%d] = p; ", ft, k)}
			}
			end_block(sb)
		// The EFU, as the interpreter: the pending P, its wait set by
		// emit_wait_pair, the operand clamped, the sums in the same order.
		case 0x70: efu(sb, fs, "fclamp(s.x * s.x + s.y * s.y + s.z * s.z)") // ESADD
		case 0x71: efu(sb, fs, "fdiv(1, s.x * s.x + s.y * s.y + s.z * s.z)") // ERSADD
		case 0x72: efu(sb, fs, "math.sqrt(s.x * s.x + s.y * s.y + s.z * s.z)") // ELENG
		case 0x73: efu(sb, fs, "frsqrt(1, s.x * s.x + s.y * s.y + s.z * s.z)") // ERLENG
		case 0x74: efu(sb, fs, "math.atan(fdiv(s.y, s.x))") // EATANxy
		case 0x75: efu(sb, fs, "math.atan(fdiv(s.z, s.x))") // EATANxz
		case 0x76: efu(sb, fs, "fclamp(s.x + s.y + s.z + s.w)") // ESUM
		case 0x78: efu(sb, fs, fmt.tprintf("math.sqrt(abs(s[%d]))", fsf)) // ESQRT
		case 0x79: efu(sb, fs, fmt.tprintf("frsqrt(1, s[%d])", fsf)) // ERSQRT
		case 0x7a: efu(sb, fs, fmt.tprintf("fdiv(1, s[%d])", fsf)) // ERCPR
		case 0x7c: efu(sb, fs, fmt.tprintf("math.sin(s[%d])", fsf)) // ESIN
		case 0x7d: efu(sb, fs, fmt.tprintf("math.atan(s[%d])", fsf)) // EATAN
		case 0x7e: efu(sb, fs, fmt.tprintf("fclamp(math.exp(-s[%d]))", fsf)) // EEXP
		case: return interp(sb, lw, pc)
		}
	case: return interp(sb, lw, pc)
	}
	return
}

// Whether lower op lw can write a VF register (its ft). Lists the ops that
// cannot, so an op not listed counts as a writer.
@(private)
lower_writes_vf :: proc(lw: u32) -> bool {
	switch lw >> 25 {
	case 0x01, 0x04, 0x05, 0x08, 0x09, 0x10 ..= 0x18, 0x1a ..= 0x1c, 0x20 ..= 0x2f: return false
	case 0x40:
		if lw & 0x3c != 0x3c {return false}
		switch ((lw >> 4) & 0x7c) | (lw & 3) {
		case 0x35, 0x37 ..= 0x3c, 0x3e, 0x3f, 0x68, 0x69, 0x6c, 0x70 ..= 0x76, 0x78 ..= 0x7e: return false
		}
	}
	return true
}

@(private = "file", rodata)
FLAG_NAME := [Flag]string {
	.Mac    = "mac",
	.Status = "status",
	.Clip   = "clip",
}

// Emit pair p at pc, without its branch. Counts the halves that call the
// interpreter in slow, by opcode. known, when not nil, tracks the clamped
// lanes past it. due: Q, P, and status I and D can be due, landed once the
// flag shift has taken the status the pair starts with, as vu.vu_resolve;
// vu_pair does it for a Slow pair.
@(private = "file")
emit_pair :: proc(sb: ^strings.Builder, p: Pair, pc: u32, unit: Unit, slow: ^map[string]int, known: ^Known, due: bool) {
	// The keys outlive the temp allocator, which each program frees.
	count :: proc(slow: ^map[string]int, key: string) {
		if key not_in slow {slow[strings.clone(key)] = 0}
		slow[key] += 1
	}
	// The flags as analyze chose them (p.flags); a DIV-family lower, on
	// either unit, holds its bits in q_flags until the pair that sets them
	// (emit_wait_pair).
	upper :: proc(sb: ^strings.Builder, p: Pair, unit: Unit, slow: ^map[string]int, known: ^Known) {
		if !emit_upper(sb, p.uw, p.flags, known) {return}
		if known != nil {forget(known)}
		fmt.sbprintfln(sb, "\t\t\tvu.vu%d_upper(0x%08x)", int(unit), p.uw)
		fn := p.uw & 63
		if fn & 0x3c != 0x3c {
			count(slow, fmt.tprintf("upper %02x", fn))
		} else {
			count(slow, fmt.tprintf("upper special %02x", ((p.uw >> 4) & 0x7c) | (p.uw & 3)))
		}
	}
	lower :: proc(sb: ^strings.Builder, p: Pair, pc: u32, unit: Unit, slow: ^map[string]int, known: ^Known) {
		if !emit_lower(sb, p.lw, pc, MEM[unit]) {
			if lower_writes_vf(p.lw) {overwrite(known, (p.lw >> 16) & 31, (p.lw >> 21) & 15)}
			if q_issue(p) == 0 {return}
			// DIV and RSQRT fs.fsf / ft.ftf, SQRT ft.ftf, as emit_macro
			ft, fs := (p.lw >> 16) & 31, (p.lw >> 11) & 31
			if p.lw & 3 == 1 {
				fmt.sbprintfln(sb, "\t\t\tv.q_flags = div_bits(1, vf[%d].f[%d] < 0 ? 0 : 1)", ft, (p.lw >> 23) & 3)
			} else {
				fmt.sbprintfln(sb, "\t\t\tv.q_flags = div_bits(vf[%d].f[%d], vf[%d].f[%d])", fs, (p.lw >> 21) & 3, ft, (p.lw >> 23) & 3)
			}
			return
		}
		if known != nil {forget(known)}
		fn := p.lw & 63
		switch {
		case p.lw >> 25 != 0x40:
			count(slow, fmt.tprintf("lower %02x", p.lw >> 25))
		case fn < 0x3c:
			count(slow, fmt.tprintf("lower 40 %02x", fn))
		case:
			count(slow, fmt.tprintf("lower 40 special %02x", ((p.lw >> 4) & 0x7c) | (p.lw & 3)))
		}
	}
	// The flag shift, after a flag-reading lower and before the rest.
	shift :: proc(sb: ^strings.Builder, p: Pair) {
		for f in Flag {
			o, name := p.out[f], FLAG_NAME[f]
			if o & 8 != 0 {fmt.sbprintfln(sb, "\t\t\tv.old_%s[2] = v.old_%s[1]", name, name)}
			if o & 4 != 0 {fmt.sbprintfln(sb, "\t\t\tv.old_%s[1] = v.old_%s[0]", name, name)}
			if o & 2 != 0 {fmt.sbprintfln(sb, "\t\t\tv.old_%s[0] = v.%s", name, name)}
		}
	}
	set_due :: proc(sb: ^strings.Builder, due: bool) {
		if due {fmt.sbprintln(sb, "\t\t\tvu.vu_resolve(v)")}
	}
	if p.mode != .Slow && p.mode != .Lower_First {
		shift(sb, p)
		set_due(sb, due)
	}
	if p.ibit { // the upper still reads the old I
		upper(sb, p, unit, slow, known)
		fmt.sbprintfln(sb, "\t\t\tv.i = transmute(f32)u32(0x%08x)", p.lw)
		return
	}
	defer if known != nil {known.nested = false}
	switch p.mode {
	case .Serial:
		upper(sb, p, unit, slow, known)
		if p.branch == .None {lower(sb, p, pc, unit, slow, known)}
	case .Lower_First:
		lower(sb, p, pc, unit, slow, known) // reads MAC or clip, writes only VI
		shift(sb, p)
		set_due(sb, due)
		upper(sb, p, unit, slow, known)
	case .Hazard:
		// As vu_pair: the lower reads the upper's dest from before the
		// upper, and the upper's write stands over the lower's whole, when
		// the upper writes any field. A block, as an E-bit pair and its
		// successor share a case.
		ud := upper_dest(p.uw)
		fmt.sbprintln(sb, "\t\t\t{")
		if known != nil {known.nested = true}
		fmt.sbprintfln(sb, "\t\t\tsaved := vf[%d]", ud)
		upper(sb, p, unit, slow, known)
		fmt.sbprintfln(sb, "\t\t\tresult := vf[%d]", ud)
		fmt.sbprintfln(sb, "\t\t\tvf[%d] = saved", ud)
		lower(sb, p, pc, unit, slow, known)
		if (p.uw >> 21) & 15 != 0 {fmt.sbprintfln(sb, "\t\t\tvf[%d] = result", ud)} else {fmt.sbprintln(sb, "\t\t\t_ = result")}
		fmt.sbprintln(sb, "\t\t\t}")
		if ud != 0 {overwrite(known, ud, 15)} // either half's value
	case .Slow:
		fmt.sbprintfln(sb, "\t\t\tvu.vu%d_pair(0x%08x, 0x%08x, 0x%04x)", int(unit), p.uw, p.lw, pc)
		count(slow, "pair")
		if known != nil {forget(known)}
	}
}

// Emit a branch's condition into `tk` and its target into `tg`, plus the
// link register.
@(private = "file")
emit_branch :: proc(sb: ^strings.Builder, lw, pc, mask: u32, delayed: bool) {
	it, is := (lw >> 16) & 15, (lw >> 11) & 15
	a, b := fmt.tprintf("vi[%d]", it), fmt.tprintf("vi[%d]", is)
	if delayed { // delay_pairs
		a = fmt.tprintf("vu.vi_branch(v, %d, 0x%04x)", it, pc)
		b = fmt.tprintf("vu.vi_branch(v, %d, 0x%04x)", is, pc)
	}
	switch lw >> 25 {
	case 0x20, 0x21, 0x24, 0x25: fmt.sbprintln(sb, "\t\t\ttk := true")
	case 0x28: fmt.sbprintfln(sb, "\t\t\ttk := %s == %s", a, b)
	case 0x29: fmt.sbprintfln(sb, "\t\t\ttk := %s != %s", a, b)
	case 0x2c: fmt.sbprintfln(sb, "\t\t\ttk := i16(%s) < 0", b)
	case 0x2d: fmt.sbprintfln(sb, "\t\t\ttk := i16(%s) > 0", b)
	case 0x2e: fmt.sbprintfln(sb, "\t\t\ttk := i16(%s) <= 0", b)
	case 0x2f: fmt.sbprintfln(sb, "\t\t\ttk := i16(%s) >= 0", b)
	}
	switch lw >> 25 {
	case 0x24, 0x25: fmt.sbprintfln(sb, "\t\t\ttg := u32(vi[%d]) * 8 & 0x%x", is, mask)
	case: fmt.sbprintfln(sb, "\t\t\ttg: u32 = 0x%04x", branch_target(lw, pc, mask))
	}
	if (lw >> 25 == 0x21 || lw >> 25 == 0x25) && it != 0 {
		fmt.sbprintfln(sb, "\t\t\tvi[%d] = 0x%x", it, u16((pc + 16) / 8))
	}
}

// emit_pair, with the FDIV unit's and the EFU's latency around it for the
// waits it starts with, w (demand_waits), as the runtime's vu_before: a
// stall for a WAITQ, DIV-family op, WAITP or EFU op (vu.vu_wait shifts the
// flags), and an EFU op's landing of the pending P; in the pair, what is
// due lands (emit_pair); after it, an issue starts its wait, as
// vu.vu_q_issue and vu_p_issue. vu_pair runs all of it for a Slow pair.
// Plain where native_program specializes: this code is a test's.
@(private = "file")
emit_wait_pair :: proc(sb: ^strings.Builder, p: Pair, pc: u32, unit: Unit, slow: ^map[string]int, known: ^Known, w: Waits) {
	slow_pair := p.mode == .Slow && !p.ibit
	// The pair's cycle, as the interpreter counts it (vu_interp), for the
	// GIF's reads of a kicked packet (vu.vu1_kick_store) and the cycles Q
	// and P land at.
	if (unit == .VU1 && kick_timed) || emit_issues {fmt.sbprintln(sb, "\t\t\tv.cycle += 1")}
	_, stalls := stall_waits(p, w)
	if !slow_pair && stalls &~ 1 != 0 {
		known_stall := stalls & (stalls - 1) == 0
		s := intrinsics.count_trailing_zeros(stalls)
		switch {
		case known_stall: fmt.sbprintfln(sb, "\t\t\tvu.vu_wait(v, %d)", s)
		case q_waits(p): fmt.sbprintln(sb, "\t\t\tif v.pend & 1 != 0 && i32(v.q_at - v.cycle) > 0 {vu.vu_wait(v, v.q_at - v.cycle)}")
		case: fmt.sbprintln(sb, "\t\t\tif v.pend & 4 != 0 && i32(v.p_at - v.cycle) > 1 {vu.vu_wait(v, v.p_at - v.cycle - 1)}")
		}
	}
	if !slow_pair && p_issue(p) != 0 {
		fmt.sbprintln(sb, "\t\t\tif v.pend & 4 != 0 {v.p = v.p_next; v.pend &~= 4}")
	}
	emit_pair(sb, p, pc, unit, slow, known, !slow_pair && emit_issues)
	if slow_pair {return}
	if l := q_issue(p); l != 0 {fmt.sbprintfln(sb, "\t\t\tv.q_at = v.cycle + %d; v.pend |= 3", l)}
	if l := p_issue(p); l != 0 {fmt.sbprintfln(sb, "\t\t\tv.p_at = v.cycle + %d; v.pend |= 4", l)}
}

// Whether the program emit_program compiles issues a DIV-family or EFU op:
// its pairs count Vu.cycle and land what is due.
@(private = "file")
emit_issues: bool

@(private = "file")
emit_program :: proc(sb: ^strings.Builder, n: int, words: []u32, ext: []bool, entries: []u32, unit: Unit, status: u32, slow: ^map[string]int, timed: bool) {
	mask := MASK[unit]
	saved := kick_timed
	kick_timed = timed
	defer kick_timed = saved
	pairs, target := analyze(words, ext, entries, unit, status)
	delayed, enter := delay_pairs(pairs, ext)
	in_ext :: proc(ext: []bool, i: int) -> bool {return ext == nil || ext[i]}
	emit_issues = false
	for p, i in pairs {
		if in_ext(ext, i) && (q_issue(p) != 0 || p_issue(p) != 0) {emit_issues = true}
	}
	// A pair reached only by falling through from one whose known lanes
	// are not KNOWN_NONE gets no case label, so the lanes carry into it.
	// Without entries (emit_micro's default) every pair keeps its label.
	known := Known{lanes = KNOWN_NONE}
	k := VU_CLAMP_ELIDE && entries != nil ? &known : nil
	fell := false // the previous pair falls through, its fallthrough unwritten

	fmt.sbprintfln(sb, "run_%d :: proc(pc: u32, budget: ^int) -> (u32, vu.Vu_Exit) {{", n)
	fmt.sbprintfln(sb, "\tv := &vu.vu%d", int(unit))
	// Where the last taken jump landed, when that was the first pair of a
	// loop that waits for the EE (wait_loops).
	laps := false
	for p in pairs {laps ||= p.lap != .None}
	if laps {fmt.sbprintln(sb, "\tlap := ~u32(0)")}
	fmt.sbprintln(sb, "\tvf, vi := &v.vf, &v.vi")
	fmt.sbprintln(sb, "\t_, _ = vf, vi")
	fmt.sbprintln(sb, "\tpc := pc")
	fmt.sbprintln(sb, "\tfor {")
	fmt.sbprintln(sb, "\t\tswitch pc {")
	for p, i in pairs {
		if !in_ext(ext, i) {continue}
		pc := u32(i) * 8
		next := i + 1 < len(pairs) ? pairs[i + 1] : Pair{}
		if !fell || k == nil || target[i] || known.lanes == KNOWN_NONE {
			if fell {fmt.sbprintln(sb, "\t\t\tfallthrough")}
			fmt.sbprintfln(sb, "\t\tcase 0x%04x:", pc)
			forget(&known)
		}
		fell = false
		branch := !p.ibit && p.branch != .None
		switch {
		case leave_pair(pairs, i):
			fmt.sbprintfln(sb, "\t\t\treturn 0x%04x, .Leave", pc)
		case branch:
			emit_wait_pair(sb, p, pc, unit, slow, k, p.waits)
			emit_branch(sb, p.lw, pc, mask, delayed[i])
			emit_wait_pair(sb, next, pc + 8, unit, slow, k, waits_after(p, p.waits))
			fmt.sbprintln(sb, "\t\t\tif tk {")
			// The interpreter's jumps clear Vu.vih: where a delayed branch
			// can look back (delay_pairs).
			t := int(branch_target(p.lw, pc, mask) / 8)
			if p.branch == .Reg || (t < len(pairs) && (delayed[t] || enter[t])) {
				fmt.sbprintln(sb, "\t\t\t\tv.vih = {}")
			}
			// A loop that waits for the EE: park at its first pair when
			// the jump before this one landed there too and no Q or P is
			// pending (the interpreter's test, vu_interp); any other jump
			// of the loop forgets the landing.
			switch p.lap {
			case .None:
			case .Back:
				fmt.sbprintfln(sb, "\t\t\t\tif lap == 0x%04x && vu.vu_settled(v) {{return 0x%04x, .Park}", p.head, p.head)
				fmt.sbprintfln(sb, "\t\t\t\tlap = 0x%04x", p.head)
			case .Exit:
				fmt.sbprintln(sb, "\t\t\t\tlap = ~u32(0)")
			}
			fmt.sbprintln(sb, "\t\t\t\tbudget^ -= 1")
			fmt.sbprintln(sb, "\t\t\t\tif budget^ <= 0 {return tg, .Leave}")
			fmt.sbprintln(sb, "\t\t\t\tpc = tg")
			fmt.sbprintln(sb, "\t\t\t} else {")
			if p.lap == .Back {fmt.sbprintln(sb, "\t\t\t\tlap = ~u32(0)")}
			fmt.sbprintfln(sb, "\t\t\t\tpc = 0x%04x", (pc + 16) & mask)
			fmt.sbprintln(sb, "\t\t\t}")
			fmt.sbprintln(sb, "\t\t\tcontinue")
		case p.ebit:
			emit_wait_pair(sb, p, pc, unit, slow, k, p.waits)
			emit_wait_pair(sb, next, pc + 8, unit, slow, k, waits_after(p, p.waits))
			fmt.sbprintfln(sb, "\t\t\treturn 0x%04x, .End", (pc + 16) & mask)
		case:
			if enter[i] { // delay_pairs
				e := vih_entry(p.uw, p.lw)
				if e & VIH_WRITE != 0 {
					fmt.sbprintfln(sb, "\t\t\tv.vih = {{0x%x | u32(vi[%d]), v.vih[0], v.vih[1], v.vih[2]}", e, (e >> 16) & 15)
				} else {
					fmt.sbprintfln(sb, "\t\t\tv.vih = {{0x%x, v.vih[0], v.vih[1], v.vih[2]}", e)
				}
			}
			emit_wait_pair(sb, p, pc, unit, slow, k, p.waits)
			if i + 1 < len(pairs) && in_ext(ext, i + 1) {
				fell = true
			} else {
				fmt.sbprintfln(sb, "\t\t\treturn 0x%04x, .Leave", (pc + 8) & mask)
			}
		}
	}
	fmt.sbprintln(sb, "\t\tcase:")
	fmt.sbprintln(sb, "\t\t\treturn pc, .Leave")
	fmt.sbprintln(sb, "\t\t}")
	fmt.sbprintln(sb, "\t}")
	fmt.sbprintln(sb, "}\n")
}

// One microprogram for unit at micro address 0, compiled whole as run_<n>,
// as generate compiles a .vutext program (tests/vu_micro). The caller writes
// the package header and helpers, as emit_head. Counts the
// pair halves that call the interpreter in slow, by opcode. With entries, it
// is compiled as a captured image entered only there, eliding clamps as
// VU_CLAMP_ELIDE says. status: the status bits the unit keeps
// (status_kept). VU1 counts its pairs and tests a pending kick
// before its stores whether or not the program kicks, so tests/vu_micro
// compares the count.
emit_micro :: proc(n: int, words: []u32, unit: Unit, status: u32, slow: ^map[string]int, entries: []u32 = nil) -> string {
	sb := strings.builder_make()
	emit_program(&sb, n, words, nil, entries, unit, status, slow, timed = true)
	return strings.to_string(sb)
}

// The head of a unit's generated code: package vu0 or vu1, its imports, with
// the runtime's vu package at vu_import, and VU_HELPERS, with MACRO_HELPERS
// for VU0.
emit_head :: proc(sb: ^strings.Builder, unit: Unit, vu_import: string) {
	fmt.sbprintln(sb, "// Generated by ps-recomp. Do not edit.")
	fmt.sbprintfln(sb, "package vu%d\n", int(unit))
	fmt.sbprintln(sb, "import \"core:math\"")
	fmt.sbprintln(sb, "import \"core:simd\"")
	fmt.sbprintfln(sb, "import vu \"%s\"\n", vu_import)
	fmt.sbprintln(sb, VU_HELPERS)
	if unit == .VU0 {fmt.sbprintln(sb, MACRO_HELPERS)}
}

// Write out_dir/vu<unit>/code.odin (package vu0 or vu1); runtime is the ps2
// runtime's import path relative to out_dir. Returns the number of programs.
// Counts the pair halves that call the interpreter in slow, by opcode. VU0
// has programs only from a capture: without one it writes nothing.
generate :: proc(img: mips.Image, out_dir, runtime, capture: string, unit: Unit, slow: ^map[string]int) -> (programs: int, ok: bool) {
	if unit == .VU0 && capture == "" {return 0, true}
	progs := load_programs(img, capture, unit) or_return
	status := status_kept(reads_status(progs[:], unit))
	u := int(unit)
	sb := strings.builder_make()
	emit_head(&sb, unit, fmt.tprintf("%s/vu", mips.import_path(runtime, 1)))
	fmt.sbprintln(&sb, "register :: proc() {")
	for p, n in progs {
		if p.ext == nil {
			fmt.sbprintfln(&sb, "\tvu.vu1_register(code_%d[:], run_%d, 0x%03x)", n, n, status)
			continue
		}
		fmt.sbprintf(&sb, "\tvu.vu%d_register_ranges({{", u)
		for r, k in ranges(p.ext) {
			fmt.sbprintf(&sb, "%s{{0x%04x, code_%d_%d[:]}}", k == 0 ? "" : ", ", r[0] * 8, n, k)
		}
		fmt.sbprintfln(&sb, "}, run_%d, 0x%03x)", n, status)
	}
	fmt.sbprintln(&sb, "}\n")
	pairs := 0
	for p, n in progs {
		if p.ext == nil {
			emit_words(&sb, fmt.tprintf("code_%d", n), p.words[:])
			pairs += len(p.words) / 2
		}
		for r, k in ranges(p.ext) {
			emit_words(&sb, fmt.tprintf("code_%d_%d", n, k), p.words[r[0] * 2:r[1] * 2])
			pairs += r[1] - r[0]
		}
		emit_program(&sb, n, p.words[:], p.ext, p.entries, unit, status, slow, kicks(p.words[:]))
		free_all(context.temp_allocator)
	}
	dir, _ := filepath.join({out_dir, fmt.tprintf("vu%d", u)})
	os.make_directory(dir)
	path, _ := filepath.join({dir, "code.odin"})
	if err := os.write_entire_file(path, sb.buf[:]); err != nil {
		fmt.eprintln("cannot write", path, err)
		return
	}
	fmt.printfln("%d VU%d programs, %d pairs -> %s", len(progs), u, pairs, path)
	return len(progs), true
}

@(private = "file")
emit_words :: proc(sb: ^strings.Builder, name: string, words: []u32) {
	fmt.sbprintfln(sb, "@(rodata)\n%s := [%d]u32{{", name, len(words))
	for w, i in words {
		fmt.sbprintf(sb, i % 8 == 0 ? "\t0x%08x," : " 0x%08x,", w)
		if i % 8 == 7 || i == len(words) - 1 {fmt.sbprintln(sb)}
	}
	fmt.sbprintln(sb, "}\n")
}

// Inline versions of the interpreter's helpers (ps2/vu/vu.odin,
// ps2/cpu/alu.odin): a call into ps2 is never inlined across modules.
VU_HELPERS :: `sp :: #force_inline proc "contextless" (x: f32) -> [4]f32 {return {x, x, x, x}}

// fclamp on all four lanes: infinities and NaNs become the largest
// finite value, denormals zero, keeping the sign.
clamp4 :: #force_inline proc "contextless" (r: [4]f32) -> [4]f32 {
	u := transmute(#simd[4]u32)r
	e := u & 0x7f800000
	sign := u & 0x80000000
	u = simd.select(simd.lanes_eq(e, 0), sign, u)
	u = simd.select(simd.lanes_eq(e, 0x7f800000), sign | 0x7f7fffff, u)
	return transmute([4]f32)u
}

// The PS2 FPU's add and multiply, as ps2/vu's ps2_add and ps2_mul: the
// exact result rounded toward zero, the smaller add operand cut to the
// larger's last mantissa bit first, a result below 2^-126 a signed zero.
rtz_f32 :: #force_inline proc "contextless" (d: f64) -> f32 {
	b := transmute(u64)d
	if (b >> 52) & 0x7ff < 1023 - 126 {return transmute(f32)(u32(b >> 32) & 0x80000000)}
	return f32(transmute(f64)(b &~ ((u64(1) << 29) - 1)))
}

ps2_mul :: #force_inline proc "contextless" (a, b: f32) -> f32 {return rtz_f32(f64(a) * f64(b))}

ps2_add :: #force_inline proc "contextless" (a, b: f32) -> f32 {
	ua, ub := transmute(u32)a, transmute(u32)b
	big, small := ua, ub
	if ub & 0x7fffffff > ua & 0x7fffffff {big, small = ub, ua}
	d := (big >> 23 & 0xff) - (small >> 23 & 0xff)
	if d >= 24 {small &= 0x80000000} else {small &~= (u32(1) << d) - 1}
	return rtz_f32(f64(transmute(f32)big) + f64(transmute(f32)small))
}

vadd :: #force_inline proc "contextless" (a, b: [4]f32) -> [4]f32 {
	return {ps2_add(a.x, b.x), ps2_add(a.y, b.y), ps2_add(a.z, b.z), ps2_add(a.w, b.w)}
}

vmul :: #force_inline proc "contextless" (a, b: [4]f32) -> [4]f32 {
	return {ps2_mul(a.x, b.x), ps2_mul(a.y, b.y), ps2_mul(a.z, b.z), ps2_mul(a.w, b.w)}
}

fclamp :: #force_inline proc "contextless" (x: f32) -> f32 {
	u := transmute(u32)x
	switch u & 0x7f800000 {
	case 0x7f800000: return transmute(f32)((u & 0x80000000) | 0x7f7fffff)
	case 0:          return transmute(f32)(u & 0x80000000)
	}
	return x
}

// fdiv and frsqrt clamp their operands first, as cpu.fdiv and cpu.frsqrt.
fdiv :: #force_inline proc "contextless" (a, b: f32) -> f32 {
	x, y := fclamp(a), fclamp(b)
	if transmute(u32)y & 0x7f800000 == 0 {
		sign := (transmute(u32)x ~ transmute(u32)y) & 0x80000000
		return transmute(f32)(sign | 0x7f7fffff)
	}
	return fclamp(x / y)
}

frsqrt :: #force_inline proc "contextless" (a, b: f32) -> f32 {
	x := fclamp(a)
	s := math.sqrt(abs(fclamp(b)))
	if transmute(u32)s & 0x7f800000 == 0 {
		return transmute(f32)((transmute(u32)x & 0x80000000) | 0x7f7fffff)
	}
	return fclamp(x / s)
}

cvt_w :: #force_inline proc "contextless" (x: f32) -> i32 {
	u := transmute(u32)x
	if u & 0x7f800000 >= 0x4f000000 {
		return u & 0x80000000 != 0 ? min(i32) : max(i32)
	}
	return i32(x)
}

spu :: #force_inline proc "contextless" (x: u32) -> [4]u32 {return {x, x, x, x}}

// MAX and MINI as the interpreter's vu_op (ps2/vu vmax): the raw words in
// sign and magnitude order.
vmax :: #force_inline proc "contextless" (a, b: [4]u32) -> [4]u32 {
	ka, kb := transmute(#simd[4]i32)a, transmute(#simd[4]i32)b
	neg := simd.lanes_lt(ka & kb, 0)
	return transmute([4]u32)simd.select(neg, simd.min(ka, kb), simd.max(ka, kb))
}
vmin :: #force_inline proc "contextless" (a, b: [4]u32) -> [4]u32 {
	ka, kb := transmute(#simd[4]i32)a, transmute(#simd[4]i32)b
	neg := simd.lanes_lt(ka & kb, 0)
	return transmute([4]u32)simd.select(neg, simd.max(ka, kb), simd.min(ka, kb))
}

// Quadword n of v's data memory of size bytes (vu.VU0_MEM or vu.VU1_MEM),
// wrapping. Unchecked: the generated code passes vu.vu0 with VU0_MEM and
// vu.vu1 with VU1_MEM, vu_init sets each mem to an array of exactly that
// size, and the mask keeps the quadword inside it whatever vi holds. size
// is not a $ parameter: with -use-separate-modules Odin puts a polymorphic
// instance in a module of its own, where the callers cannot inline it.
// For the same reason mq is here and not in the runtime's vu package.
mq :: #force_inline proc "contextless" (v: ^vu.Vu, n: u16, size: u32) -> ^[4]u32 #no_bounds_check {
	return (^[4]u32)(&v.mem[(u32(n) * 16) & (size - 1)])
}

// mq for a VU1 store: first, while an XGKICK is pending, keeps the
// quadword if the GIF has already read it (vu.vu1_kick_store).
mqs :: #force_inline proc(v: ^vu.Vu, n: u16, size: u32) -> ^[4]u32 #no_bounds_check {
	b := (u32(n) * 16) & (size - 1)
	if v.kick != 0 {vu.vu1_kick_store(b)}
	return (^[4]u32)(&v.mem[b])
}

// MAC Z/S bits of the dest lanes of x. mac4 and clip are unchecked: k
// only runs over the loop's constant range, inside the [4]f32.
mac4 :: #force_inline proc "contextless" (x: [4]f32, dest: u32) -> u32 #no_bounds_check {
	mac: u32 = 0
	for k in 0 ..< 4 {
		u := transmute(u32)x[k]
		bit := u32(8) >> u32(k)
		mac |= u32(u << 1 == 0) * bit | (u >> 31) * (bit << 4)
	}
	return mac & (dest | dest << 4)
}

clip :: #force_inline proc "contextless" (v: ^vu.Vu, s, t: [4]f32) #no_bounds_check {
	v.clip = ((v.clip << 6) | vu.vu_clip(transmute([4]u32)s, transmute(u32)t.w)) & 0xffffff
}

// Status from the MAC just written, as the interpreter's vu_put_flags: Z
// (bit 0) when any dest lane is zero, S (bit 1) when any is negative, each
// also sticky (bits 6 and 7); U and O (bits 2, 3) clear, the rest stay.
put_status :: #force_inline proc "contextless" (v: ^vu.Vu) {
	st := u32(v.mac & 0x0f != 0) | u32(v.mac & 0xf0 != 0) << 1
	v.status = (v.status &~ 0xf) | st | st << 6
}

// put_status without the sticky bits, for code that keeps only status bits
// 0-3 (recomp/vu status_kept).
put_status_low :: #force_inline proc "contextless" (v: ^vu.Vu) {
	st := u32(v.mac & 0x0f != 0) | u32(v.mac & 0xf0 != 0) << 1
	v.status = (v.status &~ 0xf) | st
}

// Status I (bit 4, 0/0) and D (bit 5, x/0) for a DIV-family op of a / b, as
// the interpreter's vu_div_bits. Micro code on either unit puts them in
// q_flags.
div_bits :: #force_inline proc "contextless" (a, b: f32) -> u32 {
	if b != 0 {return 0}
	return a == 0 ? 0x10 : 0x20
}
`

// The macro-mode helpers on top of VU_HELPERS.
MACRO_HELPERS :: `// div_bits in q_flags, as vu_op leaves them, and set at once in status,
// each also sticky (bits 10 and 11), as a macro op: vu0_macro drains the
// FDIV unit.
div_flags :: #force_inline proc "contextless" (v: ^vu.Vu, a, b: f32) {
	f := div_bits(a, b)
	v.q_flags = f
	v.status = (v.status &~ 0x30) | f | f << 6
}
`
