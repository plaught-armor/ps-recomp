// VU code as native machine code, through the native package's Asm: the
// VU0 macro instructions for the EE recompiler (native_macro), and whole
// microprograms (native_program), with the semantics vu.odin gives them in
// Odin and the runtime's interpreter (ps2/vu/vu.odin) has.
//
// The code reaches a unit's registers through imports the runtime binds
// (ps2/native.odin): VU0's are named vu.*, VU1's vu1.*. A microprogram is a
// function with no arguments. It reads where to start from import
// <unit>.run_pc and the taken-branch budget from <unit>.run_budget, and
// leaves in run_pc the pc it stopped at, with bit 31 set when the program
// ended (Vu_Exit .End) or bit 30 when it parked in a loop that waits for
// the EE (.Park, VU0 only: wait_loops), else .Leave, and the budget left
// in run_budget. Between the two, a VU0 program with such a loop keeps in
// run_pc where its last taken jump landed, when that was the loop.
// Globals rather than arguments, as functions from the Asm take none, the
// same as the EE's.
//
// Only the Asm's operations are used, so every architecture it targets gets
// the same code.
package vu

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "../mips"
import "../native"

// The imports a unit's code uses.
@(private)
Imp :: enum u8 {
	Vf, // vf, then vi and the other registers at VU_VI and on
	Mem, // data memory
	Upper, // the interpreter: proc(uw: u32)
	Lower, // proc(lw, pc: u32)
	Pair, // proc(uw, lw, pc: u32)
	Wait, // a stall: proc(cycles: u32)
	Xgkick, // proc(addr: u16)
	Kick_Store, // proc(b: u32) -> u32: before a store to byte b while a kick is pending (kick_check)
	Top, // the unit's VIF TOP and ITOP
	Itop,
	Call_Micro, // VCALLMS: proc(addr: u32)
	Cmsar,
	Run_Pc,
	Run_Budget,
	Scratch, // SCRATCH_SIZE bytes, 16-byte aligned
	Branch_Vi, // proc(lw, pc: u32): the VIs a delayed branch compares, at Scratch (vu.vu0_branch_vi)
}

@(private, rodata)
IMPORTS := [Unit][Imp]string {
	.VU0 = {
		.Vf = "vu.vf",
		.Mem = "vu.mem",
		.Upper = "vu.upper",
		.Lower = "vu.lower",
		.Pair = "vu.pair",
		.Wait = "vu.wait",
		.Xgkick = "",
		.Kick_Store = "",
		.Top = "",
		.Itop = "vu.itop",
		.Call_Micro = "vu.call_micro",
		.Cmsar = "vu.cmsar",
		.Run_Pc = "vu.run_pc",
		.Run_Budget = "vu.run_budget",
		.Scratch = "vu.scratch",
		.Branch_Vi = "vu.branch_vi",
	},
	.VU1 = {
		.Vf = "vu1.vf",
		.Mem = "vu1.mem",
		.Upper = "vu1.upper",
		.Lower = "vu1.lower",
		.Pair = "vu1.pair",
		.Wait = "vu1.wait",
		.Xgkick = "vu1.xgkick",
		.Kick_Store = "vu1.kick_store",
		.Top = "vu1.top",
		.Itop = "vu1.itop",
		.Call_Micro = "",
		.Cmsar = "",
		.Run_Pc = "vu1.run_pc",
		.Run_Budget = "vu1.run_budget",
		.Scratch = "vu1.scratch",
		.Branch_Vi = "vu1.branch_vi",
	},
}

// The import of the runtime's lane masks, shared by both units. A
// microprogram's function takes it as its state, so the masks are reached
// through the state register; the macro ops reach them through the slot.
@(private = "file")
K :: "vu.k"

// Offsets in import vu.k.
@(private = "file")
VU_EXP, VU_SIGN, VU_MAX, VU_ABS, VU_ZERO, VU_DEST :: 0, 16, 32, 48, 64, 80
@(private = "file")
VU_ITOF, VU_FTOI, VU_BIG :: 336, 384, 432 // ITOF and FTOI rows for bc 1-3
@(private = "file")
VU_NORM :: 448
@(private = "file")
VU_23, VU_ONE, VU_MASK29, VU_ABS64, VU_TINY64 :: 464, 480, 496, 512, 528
@(private = "file")
VU_ITOF_BIAS, VU_ITOF_EDGE :: 544, 560 // ITOF's lane range test in a round_zero function

// The offsets of vi and the other registers from vf in vu.Vu, which
// ps2/native.odin asserts: they are reached through import vf, which a
// microprogram's code keeps in a register.
VU_VI :: 512
@(private = "file")
VU_ACC, VU_Q, VU_P, VU_I, VU_CLIP, VU_STATUS, VU_MAC :: 544, 560, 564, 568, 576, 580, 584
@(private = "file")
VU_Q_NEXT, VU_Q_AT, VU_P_NEXT, VU_P_AT, VU_Q_FLAGS, VU_PEND :: 624, 628, 632, 636, 640, 644
// As the runtime's VU_PEND_Q, VU_PEND_FLAGS and VU_PEND_P: the bits of
// Vu.pend.
@(private = "file")
PEND_Q, PEND_FLAGS, PEND_P :: 1, 2, 4
@(private = "file")
VU_VIH :: 648
@(private = "file")
VU_CYCLE, VU_KICK :: 664, 668
// A lazy flag writer's (Pair.lazy) Vu.mac_lazy and Vu.mac_raw, and the bits
// of mac_lazy past its dest, as the runtime's VU_LAZY_ON and VU_LAZY_STATUS:
// vu.vu_settle makes MAC, and status when LAZY_STATUS, from them.
@(private = "file")
VU_MAC_LAZY, VU_MAC_RAW :: 684, 688
@(private = "file")
LAZY_ON, LAZY_STATUS :: 0x100, 0x10

// A batch's area (wide_emit), vu.Vu wide, at VU_WIDE from vf as
// ps2/native.odin asserts: the remapped fields at 32 n, both lanes' copies
// (native.Wide_Mode); each lane's VI at W_SH + 32 lane; I at W_I; the
// stores waiting for the commit at W_Q, slot 2 j + lane for a lane's store
// j, its value and then its byte address at + 16; and lane 1's load bases
// the overlap checks read, 16 bits each, at W_CK; status and MAC at W_FL
// and W_FL + 4; the batches tried and committed, 32 bits each, at W_RUN
// and W_RUN + 4, which live on between batches. A vertex-major batch
// (wide2_emit) adds: Q, as field 56 (W_QL = 32 * 56), splat in each lane's
// 16 bytes; the saved lane-1 copies of the shifted fields, 16 bytes each,
// at W_SV; each lane's clip on entry (W_CLIN), CLIP judgment (W_J) and
// DIV I and D bits (W_QF), 32 bits each; the lane-1 exit's number at
// W_EXIT, 0 for none; MAC and status before the B pass at W_SFL + 4 and
// W_SFL; each lane's region cycles at W_CYC and the branches the region
// takes at W_TAKEN, added at the commit (a batch stores nothing outside
// the area). W_END: the area's size.
@(private = "file")
VU_WIDE :: 736
@(private = "file")
W_SH, W_I, W_Q, W_CK, W_FL, W_RUN :: 1120, 1184, 1200, 1712, 1776, 1784
@(private = "file")
W_QL, W_SV, W_CLIN, W_J, W_QF, W_EXIT, W_SFL, W_CYC, W_TAKEN, W_END :: 1792, 1824, 1952, 1960, 1968, 1976, 1980, 1988, 1996, 2048
// Q's field number in a batch's remap (W_QL).
@(private)
W_QFIELD :: 56
#assert(W_QL == 32 * W_QFIELD)
// The stores of an iteration a batch can queue, and its load bases.
@(private = "file")
WIDE_STORES, WIDE_BASES :: 8, 32

// The slot of import vf that a microprogram's register holds, on x86-64
// its address plus 544 (Asm.pin_bias): vf26 to vf31 and every field from
// VU_VI to VU_KICK (offsets 416 to 671) in a disp8's reach.
@(private = "file", rodata)
VF_PIN := [Unit]string {
	.VU0 = "vu.vf+544",
	.VU1 = "vu1.vf+544",
}
// Each flag's three older values (old_mac and the rest), as [Flag].
@(private = "file", rodata)
VU_OLD := [Flag]u32 {
	.Mac    = 588,
	.Status = 600,
	.Clip   = 612,
}
@(private = "file", rodata)
VU_NOW := [Flag]u32 {
	.Mac    = VU_MAC,
	.Status = VU_STATUS,
	.Clip   = VU_CLIP,
}

// The bytes of import scratch, and what they hold: a VF register before and
// after a hazard pair's upper op, and a quadword of data memory for ILW and
// ISW, and the VIs a fixed branch reads (fix_branches), it at SCR_VI and is
// at SCR_VI + 2. Offsets 0 and 2 hold vu.vi_branch's values.
SCRATCH_SIZE :: 64
@(private = "file")
SCR_SAVED, SCR_RESULT, SCR_QUAD, SCR_VI :: 0, 16, 32, 48

// Each unit's data memory size in quadwords, less one: the mask of an
// address in vi.
@(private = "file", rodata)
MEM_QUADS := [Unit]u32 {
	.VU0 = 0xff,
	.VU1 = 0x3ff,
}

// VCLIP (key 0x1f) of op w, as vu.vu_op runs it: the judgment of fs.xyz
// against +-|ft.w| shifted into clip. The interpreter compares host floats,
// with no denormal flush, which order as their magnitude bits do when
// neither is a NaN: a NaN |ft.w| or a NaN lane sets no bit, and a lane
// whose magnitude is above |ft.w|'s sets bit 2k when positive, 2k + 1 when
// negative. Uses A, B, C and LD, and keeps T.
@(private = "file")
clip :: proc(a: ^native.Asm, u: Unit, w: u32) -> bool {
	fs, ft := (w >> 11) & 31, (w >> 16) & 31
	vf := IMPORTS[u][.Vf]
	done := native.new_label(a)
	native.mov_imm(a, .LD, 0)
	// B = |ft.w| + 1: a magnitude above |ft.w| is at or above B.
	native.imp_load(a, .B, vf, vf_lane_at(a, ft, 3))
	native.alu_imm(a, .And, .B, 0x7fffffff)
	native.br_cmp_imm(a, .Geu, .B, 0x7f800001, done)
	native.alu_imm(a, .Add, .B, 1)
	for k in u32(0) ..< 3 {
		skip := native.new_label(a)
		native.imp_load(a, .A, vf, vf_lane_at(a, fs, k))
		native.mov(a, .C, .A)
		native.alu_imm(a, .And, .C, 0x7fffffff)
		native.br_cmp_imm(a, .Geu, .C, 0x7f800001, skip)
		native.set_cond(a, .Geu, .C, .B)
		native.br_zero(a, .C, skip)
		// (1 + sign) << 2k
		native.alu_imm(a, .Shr, .A, 31)
		native.alu_imm(a, .Add, .A, 1)
		if k != 0 {native.alu_imm(a, .Shl, .A, 2 * k)}
		native.alu(a, .Or, .LD, .A)
		native.bind(a, skip)
	}
	native.bind(a, done)
	// In a batch the lane's judgment waits at W_J for the clip ring's
	// shift (wide2_emit).
	if a.wm.vex {
		native.imp_store(a, vf, .LD, VU_WIDE + W_J + 4 * u32(max(a.wm.lane, 0)))
		return true
	}
	// v.clip = ((v.clip << 6) | f) & 0xffffff
	native.imp_load(a, .A, IMPORTS[u][.Vf], VU_CLIP)
	native.alu_imm(a, .Shl, .A, 6)
	native.alu(a, .Or, .A, .LD)
	native.alu_imm(a, .And, .A, 0xffffff)
	native.imp_store(a, IMPORTS[u][.Vf], .A, VU_CLIP)
	return true
}

// DIV (key 0x38), SQRT (0x39) and RSQRT (0x3a) of op w, as vu.vu_op runs
// them: Q at offset q (VU_Q in macro mode, the pending VU_Q_NEXT in micro
// mode), and with status, the I and D bits vu_div_bits gives: kept at
// VU_Q_FLAGS, as vu_op does, and with merge also set in status with their
// sticky bits at once (macro mode); in micro mode the pair after the Q wait
// reaches Q_FLAGS merges them (micro_pair).
// The results use the host's float divide and square root with its default
// rounding, as the runtime's f32 code does. Uses A, B, C, LD, V0 and V1,
// and keeps T, which can hold a branch condition across this op in a delay
// slot.
@(private = "file")
div :: proc(a: ^native.Asm, u: Unit, w, key: u32, status: bool, q: u32 = VU_Q, merge := true) -> bool {
	fs, fsf, ft, ftf := (w >> 11) & 31, (w >> 21) & 3, (w >> 16) & 31, (w >> 23) & 3
	native.imp_load(a, .A, IMPORTS[u][.Vf], vf_lane_at(a, fs, fsf))
	native.imp_load(a, .B, IMPORTS[u][.Vf], vf_lane_at(a, ft, ftf))
	// In a batch (wide2_emit) the lane's I and D bits wait at W_QF and its
	// Q, splat, in its half of W_QL, for the commit.
	lane := u32(max(a.wm.lane, 0))
	if status {
		// LD = the status bits.
		flags := native.new_label(a)
		native.mov_imm(a, .LD, 0)
		native.mov(a, .C, .B)
		native.alu_imm(a, .And, .C, 0x7fffffff)
		if key == 0x39 {
			// vu_div_flags(v, 1, t[ftf] < 0 ? 0 : 1): D where t < 0, so a
			// nonzero magnitude that is not a NaN, with the sign set; -0
			// and a negative NaN are not below 0.
			native.alu_imm(a, .Sub, .C, 1)
			native.br_cmp_imm(a, .Geu, .C, 0x7f800000, flags)
			native.mov(a, .LD, .B)
			native.alu_imm(a, .Shr, .LD, 31)
			native.alu_imm(a, .Shl, .LD, 5)
		} else {
			// vu_div_flags(v, s[fsf], t[ftf]): `if b == 0 {f = a == 0 ?
			// 0x10 : 0x20}`, where only +-0 equals 0: I for 0/0, D for x/0.
			native.br_zero(a, .C, flags, nonzero = true)
			// set_cond_imm takes C for the 0.
			native.mov(a, .LD, .A)
			native.alu_imm(a, .And, .LD, 0x7fffffff)
			native.set_cond_imm(a, .Eq, .LD, 0)
			native.alu_imm(a, .Shl, .LD, 4)
			native.mov_imm(a, .C, 0x20)
			native.alu(a, .Sub, .C, .LD)
			native.mov(a, .LD, .C)
		}
		native.bind(a, flags)
		native.imp_store(a, IMPORTS[u][.Vf], .LD, VU_WIDE + W_QF + 4 * lane if a.wm.vex else VU_Q_FLAGS)
		if merge && !a.wm.vex {status_merge(a, u, .LD)}
	}
	quotient(a, key)
	if a.wm.vex {
		if !status || q == VU_Q {a.wide_fail = true} // micro mode only
		for j in u32(0) ..< 4 {native.imp_store(a, IMPORTS[u][.Vf], .A, VU_WIDE + W_QL + 16 * lane + 4 * j)}
		return true
	}
	native.imp_store(a, IMPORTS[u][.Vf], .A, q)
	if q == VU_Q {native.imp_store(a, IMPORTS[u][.Vf], .A, VU_Q_NEXT)} // as vu0_macro leaves it, drained
	return true
}

// v.status = (v.status &~ 0x30) | f | f << 6, for the I and D bits f in
// r, as vu_q_flags. Uses C, and r.
@(private = "file")
status_merge :: proc(a: ^native.Asm, u: Unit, r: native.Reg) {
	native.imp_load(a, .C, IMPORTS[u][.Vf], VU_STATUS)
	native.alu_imm(a, .And, .C, ~u32(0x30))
	native.alu(a, .Or, .C, r)
	native.alu_imm(a, .Shl, r, 6)
	native.alu(a, .Or, .C, r)
	native.imp_store(a, IMPORTS[u][.Vf], .C, VU_STATUS)
}

// Where vi[n & 15] is from import vf: in a batch (native.Wide_Mode), its
// lane's copy (W_SH). A batch reads no VI outside a lane.
@(private = "file")
vi_at :: proc(a: ^native.Asm, n: u32) -> u32 {
	if !a.wm.vex {return VU_VI + 2 * (n & 15)}
	if a.wm.lane < 0 {a.wide_fail = true}
	return VU_WIDE + W_SH + 32 * u32(max(a.wm.lane, 0)) + 2 * (n & 15)
}

// Where I is from import vf: in a batch, its copy (W_I).
@(private = "file")
i_at :: proc(a: ^native.Asm) -> u32 {
	return VU_WIDE + W_I if a.wm.vex else VU_I
}

// Where word k of vf[f] is from import vf, for a scalar access: in a batch,
// a remapped field's copy in the lane's half. The backend remaps vector
// accesses only (native.Wide_Mode), so word 0 needs the copy's address too.
@(private = "file")
vf_lane_at :: proc(a: ^native.Asm, f, k: u32) -> u32 {
	if !a.wm.vex || a.wm.remap & (1 << f) == 0 {return 16 * f + 4 * k}
	if a.wm.lane < 0 || a.wm.ymm {
		a.wide_fail = true
		return 16 * f + 4 * k
	}
	return VU_WIDE + 32 * f + 16 * u32(a.wm.lane) + 4 * k
}

// Where the flag tests read clip from (old_clip[2]): in a batch, the
// lane's clip on entry (W_CLIN), which wide2_emit proves is the one.
@(private = "file")
clip_in_at :: proc(a: ^native.Asm) -> u32 {
	if !a.wm.vex {return VU_OLD[.Clip] + 8}
	if a.wm.lane < 0 {a.wide_fail = true}
	return VU_WIDE + W_CLIN + 4 * u32(max(a.wm.lane, 0))
}

// V1 = Q in every lane, an upper's Q source: in a batch, the lanes' copies
// (W_QL), remapped as field W_QFIELD.
@(private = "file")
q_source :: proc(a: ^native.Asm, u: Unit) {
	vf := IMPORTS[u][.Vf]
	if !a.wm.vex {
		native.vec_splat_load(a, .V1, vf, VU_Q)
		return
	}
	if a.wm.remap & (1 << W_QFIELD) == 0 {a.wide_fail = true}
	native.vec_load(a, .V1, 16 * W_QFIELD, vf)
}

// The lane bits of dest in a vec_signs mask: lane 0's and lane 1's in a
// batch's 256-bit mode.
@(private = "file")
dest_signs :: proc(a: ^native.Asm, dest: u32) -> u32 {
	return dest | dest << 4 if a.wm.ymm else dest
}

// dest's lanes in lane order, as a mask register holds them: x (dest bit
// 3) in bit 0 to w in bit 3, and the 256-bit mode's second lap in 4-7.
lane_signs :: proc(a: ^native.Asm, dest: u32) -> u32 {
	l := dest >> 3 & 1 | dest >> 1 & 2 | dest << 1 & 4 | dest << 3 & 8
	return l | l << 4 if a.wm.ymm else l
}

// The ternlog function of a sign put back: dst & mask | b, mask the sign
// bits (vec_tern).
TERN_SIGN_OR :: 0xec

// The kreg register holding the vu.k field at off with AVX-512, else -1:
// the AVX-512 forms take it only there.
evex_kreg :: proc(a: ^native.Asm, off: u32) -> int {
	if !native.vec_has_evex(a) {return -1}
	return native.vec_field_kreg(a, off, K)
}

// A batch's flags of an upper op (flags not .None), from A and B as op
// leaves them in the 256-bit mode: each lap's sign and zero lanes, lane 0's
// in bits 0-3 and lane 1's in 4-7. MAC and status Z and S take lap 1's, the
// lap that runs last; the sticky bits gather both laps'. They go to the
// batch's copies (W_FL), which its commit writes back. The flag shifts are
// left out: the batch's loop reads no flag (wide_plan), and the lap that
// leaves it, never in a batch, makes each shift again before a read past
// it. Any bits of a nibble or byte, v, give 1 as (v + 15) >> 4 and
// (v + 255) >> 8: set_cond_imm would take C. Uses A, B and C.
@(private = "file")
wide_flags :: proc(a: ^native.Asm, u: Unit, flags: Flags) {
	vf := IMPORTS[u][.Vf]
	native.alu_imm(a, .Shl, .A, 8)
	native.alu(a, .Or, .A, .B) // zeros in bits 0-7, signs in 8-15
	native.mov(a, .B, .A)
	native.alu_imm(a, .Shr, .B, 4)
	native.alu_imm(a, .And, .B, 0xf)
	native.mov(a, .C, .A)
	native.alu_imm(a, .Shr, .C, 8)
	native.alu_imm(a, .And, .C, 0xf0)
	native.alu(a, .Or, .C, .B)
	native.imp_store(a, vf, .C, VU_WIDE + W_FL + 4)
	if flags == .Mac {return}
	// status: lap 1's Z and S in bits 0-1
	native.mov(a, .C, .A)
	native.alu_imm(a, .Shr, .C, 12)
	native.alu_imm(a, .Add, .C, 15)
	native.alu_imm(a, .Shr, .C, 4)
	native.alu_imm(a, .Shl, .C, 1)
	native.mov(a, .B, .A)
	native.alu_imm(a, .Shr, .B, 4)
	native.alu_imm(a, .And, .B, 0xf)
	native.alu_imm(a, .Add, .B, 15)
	native.alu_imm(a, .Shr, .B, 4)
	native.alu(a, .Or, .C, .B)
	if flags == .Mac_Status {
		// sticky Z and S in bits 6-7, from either lap
		native.mov(a, .B, .A)
		native.alu_imm(a, .And, .B, 0xff)
		native.alu_imm(a, .Add, .B, 255)
		native.alu_imm(a, .Shr, .B, 8)
		native.alu_imm(a, .Shr, .A, 8)
		native.alu_imm(a, .Add, .A, 255)
		native.alu_imm(a, .Shr, .A, 8)
		native.alu_imm(a, .Shl, .A, 1)
		native.alu(a, .Or, .A, .B)
		native.alu_imm(a, .Shl, .A, 6)
		native.alu(a, .Or, .C, .A)
	}
	native.imp_load(a, .A, vf, VU_WIDE + W_FL)
	native.alu_imm(a, .And, .A, ~u32(0xf))
	native.alu(a, .Or, .A, .C)
	native.imp_store(a, vf, .A, VU_WIDE + W_FL)
}

// r = vi[n & 15] of unit u, zero-extended, or sign-extended with signed.
vi_get :: proc(a: ^native.Asm, u: Unit, r: native.Reg, n: u32, signed := false) {
	native.imp_load(a, r, IMPORTS[u][.Vf], vi_at(a, n), .B16, signed)
}

// vi[n & 15] of unit u = the low 16 bits of A.
vi_put :: proc(a: ^native.Asm, u: Unit, n: u32) {
	native.imp_store(a, IMPORTS[u][.Vf], .A, vi_at(a, n), .B16)
}

// Code for op w with fn 0x30-0x3b as vu.vu_op runs it, or false to leave
// it there: IADD, ISUB, IADDI, IAND, IOR and on VU0 VCALLMS and VCALLMSR.
// As there, an integer op is skipped on a 5-bit destination field of 0 and
// indexes with its low 4 bits, so a field of 16 writes vi[0]. Uses A, B
// and C.
@(private = "file")
int_op :: proc(a: ^native.Asm, u: Unit, w: u32) -> bool {
	ft, fs, fd := (w >> 16) & 31, (w >> 11) & 31, (w >> 6) & 31
	op: native.Alu
	switch w & 63 {
	case 0x30, 0x32: op = .Add
	case 0x31: op = .Sub
	case 0x34: op = .And
	case 0x35: op = .Or
	case 0x38:
		if u != .VU0 {return false}
		native.mov_imm(a, .A, ((w >> 6) & 0x7fff) * 8)
		native.call(a, IMPORTS[u][.Call_Micro], .A)
		return true
	case 0x39:
		if u != .VU0 {return false}
		native.imp_load(a, .A, IMPORTS[u][.Cmsar])
		native.alu_imm(a, .Shl, .A, 3)
		native.call(a, IMPORTS[u][.Call_Micro], .A)
		return true
	case: return false
	}
	if w & 63 == 0x32 {
		// IADDI: vi[ft] = vi[fs] + imm5, the fd field sign-extended
		if ft == 0 {return true}
		vi_get(a, u, .A, fs)
		native.alu_imm(a, .Add, .A, u32(i32(fd << 27) >> 27))
		vi_put(a, u, ft)
		return true
	}
	if fd == 0 {return true}
	vi_get(a, u, .A, fs)
	vi_get(a, u, .B, ft)
	native.alu(a, op, .A, .B)
	vi_put(a, u, fd)
	return true
}

// V0 = its dest lanes, V1's in the others. Loses V2.
@(private = "file")
merge_dest :: proc(a: ^native.Asm, dest: u32) {
	if native.vec_has_op3(a, .Or) {
		// one vblendps: dest's x (bit 8) is lane 0, its w (bit 1) lane 3
		lanes := u8(dest >> 3 & 1 | dest >> 1 & 2 | dest << 1 & 4 | dest << 3 & 8)
		native.vec_blend32(a, .V0, .V1, .V0, lanes)
		return
	}
	native.vec_load(a, .V2, VU_DEST + 16 * dest, K)
	native.vec_op(a, .And, .V0, .V2)
	native.vec_op(a, .Andn, .V2, .V1)
	native.vec_op(a, .Or, .V0, .V2)
}

// vf[ft] = A in its dest lanes (MFIR, MFP), the old value in the others,
// with one 16-byte store. A store per lane made the next 16-byte load of
// vf[ft] fail store forwarding and wait for the stores to retire. A goes
// through the scratch quadword: a 4-byte store and a 4-byte load from the
// same address forward. Loses V0, V1 and V2.
@(private = "file")
vf_put_gpr :: proc(a: ^native.Asm, u: Unit, ft, dest: u32) {
	vf, scratch := IMPORTS[u][.Vf], IMPORTS[u][.Scratch]
	native.imp_store(a, scratch, .A, SCR_QUAD)
	native.vec_splat_load(a, .V0, scratch, SCR_QUAD)
	if dest != 15 {
		native.vec_load(a, .V1, 16 * ft, vf)
		merge_dest(a, dest)
	}
	native.vec_store(a, 16 * ft, .V0, vf)
}

// Before a VU1 store to byte A of data memory: while an XGKICK is pending
// (vu.Vu kick), the runtime's vu1_kick_store, which keeps the quadword if
// the GIF has already read it and gives A back. Loses B, C and the vector
// registers when it calls.
@(private = "file")
kick_check :: proc(a: ^native.Asm, u: Unit) {
	if u != .VU1 || !kick_timed || wide_direct {return}
	vf := IMPORTS[u][.Vf]
	skip := native.new_label(a)
	native.imp_load(a, .C, vf, VU_KICK)
	native.br_zero(a, .C, skip)
	// The call reads Vu.cycle with the pairs counted since the last flush
	// (cycle_pend), which go back out after it: the path that skips the
	// call has not added them. Not cycle_add: off x86-64 it uses A, which
	// holds the store's address here, so this goes through C.
	if cycle_pend != 0 {
		native.imp_load(a, .C, vf, VU_CYCLE)
		native.alu_imm(a, .Add, .C, cycle_pend)
		native.imp_store(a, vf, .C, VU_CYCLE)
	}
	// vu1_kick_store does integer work only (no rounding float op), so
	// MXCSR stays as the span sets it.
	native.call_no_float(a, IMPORTS[u][.Kick_Store], .A)
	if cycle_pend != 0 {
		native.imp_load(a, .C, vf, VU_CYCLE)
		native.alu_imm(a, .Sub, .C, cycle_pend)
		native.imp_store(a, vf, .C, VU_CYCLE)
	}
	native.bind(a, skip)
}

// The pairs a program's code has counted (counted) since it last added them
// to Vu.cycle: micro_wait_pair counts a pair at compile time, and cycle_flush
// adds the count before a call that reads Vu.cycle (XGKICK, the
// interpreter's lower op and pair, which store) and before each leave, so
// the code leaves with Vu.cycle exact. kick_check adds it around its call.
// A label keeps the count its fallthrough brings (native_program's carry):
// a jump to it adds its own count less that one, and the dispatch's entry
// to it takes that one off Vu.cycle first, so every path into the label
// has the same count pending. vu_wait's stall cycles add to Vu.cycle at
// once, in any order with these.
@(private = "file")
cycle_pend: u32
// The carry labels' dispatch entries native_program has emitted.
@(private = "file")
carry_stubs: int
// The delayed branches native_program has emitted, and those of them
// fixed (fix_branches).
@(private = "file")
delayed_branches, fixed_branches: int
// The conditional branches native_program has emitted, and those of them
// that compare after the delay slot and jump on the host flags
// (branch_on_flags).
@(private = "file")
cond_branches, flag_branches: int
// The flag shift copies native_program's pairs demand, and those of them
// left out as dead (Track.same).
@(private = "file")
shift_copies, shift_elided: int
// The program native_program emits has a lazy flag writer (Pair.lazy):
// each other flag writer clears Vu.mac_lazy, so that only an E-bit end
// leaves it set. And the flag writers it has emitted, and those lazy.
@(private = "file")
lazy_flags: bool
@(private = "file")
flag_writers, lazy_writers: int

// What compiled code knows of the VU state past the code emitted so far,
// on the one path that reaches it: native_program starts it over at each
// label, and each call of the runtime's forgets it.
//
// same[f] bit k: old_<f>[k] holds the value its shift copy would store,
// the newest for k 0 and old_<f>[k - 1] above, so the copy is dead. A
// shift moves the bits as its copies move the values, a write of the
// newest clears bit 0, and every other store of the flags is a call's.
@(private = "file")
Track :: struct {
	lanes: [32]u8, // the lanes of each VF register known clamped, as op's known
	same:  [Flag]u8,
}

// Forgets all t knows, after a call of the runtime's.
@(private = "file")
forget :: proc(t: ^Track) {
	if t != nil {t^ = {lanes = KNOWN_NONE}}
}

// t's lanes for op, or nil.
@(private = "file")
lanes :: proc(t: ^Track) -> ^[32]u8 {
	return nil if t == nil else &t.lanes
}

// The same bits (Track) after a shift that runs the copies in c (bit k:
// the copy into old[k]) from same bits e. A copy left out as dead counts
// as run: it would store the value already there.
@(private = "file")
same_after :: proc(e, c: u8) -> u8 {
	r := (c | e) & 1
	for k in u8(1) ..= 2 {
		ek, ej := e >> k & 1, e >> (k - 1) & 1
		ck, cj := c >> k & 1, c >> (k - 1) & 1
		bit: u8
		switch {
		case ck != 0 && cj != 0: bit = ej // both copied: old[k - 1] against its own source
		case ck != 0: bit = 1 // old[k] took old[k - 1], which stayed
		case cj != 0: bit = ek & ej // old[k] stayed, old[k - 1] took its source
		case: bit = ek
		}
		r |= bit << k
	}
	return r
}

// A delayed branch (delay_pairs) whose four pairs before it run in a line:
// none an E-bit pair, left out, or a JR, B or other branch that always
// jumps, the first no delay slot of a branch before it, and none after
// the first, nor the branch, entered other than by falling through. A
// conditional branch may sit in the window when the pair after its delay
// slot is the only one it reaches by falling through, and it jumps out:
// the site is then reached only with every such branch not taken, which
// keeps Vu.vih in the interpreter. The runtime's vi_branch then looks
// back over exactly those pairs, so compiled code works out at compile
// time where its walk ends: on the pair before the branch (the current
// value), or before the oldest write it takes, whose old value it saves
// into scratch just before that pair. The walk stops two pairs after a
// branch (vu_after_slot), so it never takes a branch or its delay slot,
// and a save comes after every branch of its window: the windows of two
// fixed branches may share pairs, and each reads its scratch before the
// next one's save. Per pair: fixed for the branch, which reads saved[k]
// at SCR_VI + 2k instead of calling vu.vi_branch; save[k], the VI to
// store at SCR_VI + 2k before the pair runs (0: none); no_label for the
// three pairs after the first and the branch, which take no dispatch
// label, so a run cannot start inside; fall for a window branch's
// fall-through, whose label the dispatch does not know. A window branch's
// delay slot, which the branch runs itself, takes no code of its own.
@(private)
Fix :: struct {
	fixed, no_label, fall: bool,
	saved:           [2]bool,
	save:            [2]u8,
}

// The Fix of each pair (temp allocator); fixed alone as delay_pairs takes
// it. labelled: every pair takes a label (no entries), so none is fixed.
@(private = "file")
fix_branches :: proc(pairs: []Pair, ext: []bool, target, delayed: []bool, entries: []u32, mask: u32, labelled: bool) -> (fix: []Fix, fixed: []bool) {
	fix = make([]Fix, len(pairs), context.temp_allocator)
	fixed = make([]bool, len(pairs), context.temp_allocator)
	if labelled {return}
	in_ext :: proc(ext: []bool, i: int) -> bool {return ext == nil || ext[i]}
	is_branch :: proc(p: Pair) -> bool {return !p.ibit && p.branch != .None}
	// The dispatch targets (dispatch_targets) a run reaches other than by
	// falling through a conditional branch: the entries, every jump's
	// target, and the pair after an E-bit pair or a branch that always
	// jumps, which a link or the next program returns to.
	entered := make([]bool, len(pairs), context.temp_allocator)
	for pc in entries {
		if int(pc / 8) < len(pairs) {entered[pc / 8] = true}
	}
	for p, i in pairs {
		if !is_branch(p) && !p.ebit {continue}
		if !is_branch(p) || p.branch != .Cond {entered[(i + 2) % len(pairs)] = true}
		if is_branch(p) && p.branch != .Reg {
			t := int(branch_target(p.lw, u32(i) * 8, mask) / 8)
			if t < len(pairs) {entered[t] = true}
		}
	}
	// As the runtime's vu_after_slot, for pair j: ok false past the start.
	after_slot :: proc(pairs: []Pair, j: int) -> (after, ok: bool) {
		if j < 2 {return false, false}
		p := pairs[j - 2]
		if p.ibit {return false, true}
		switch p.lw >> 25 {
		case 0x20, 0x21, 0x24, 0x25, 0x28, 0x29, 0x2c ..= 0x2f: return true, true
		}
		return false, true
	}
	// Where vi_branch's walk for vi[n] at branch i ends, as it walks:
	// the pair whose old value it reads, or -1 for the current value.
	walk :: proc(pairs: []Pair, i: int, n: u32) -> (from: int, ok: bool) {
		from = -1
		if n == 0 {return from, true}
		if after, known := after_slot(pairs, i); after || !known {return from, known}
		for k in 0 ..< 4 {
			j := i - 1 - k
			e := vih_entry(pairs[j].uw, pairs[j].lw)
			if e & VIH_WRITE != 0 && (e >> 16) & 15 == n {
				if e & VIH_FLAGS != 0 {break}
				from = j
			} else if k == 0 {
				break
			}
			after := after_slot(pairs, j) or_return
			if after {break}
		}
		return from, true
	}
	outer: for p, i in pairs {
		if !delayed[i] || i < 4 || !in_ext(ext, i) || p.ibit || p.branch != .Cond || leave_pair(pairs, i) {continue}
		// The first pair is no delay slot of a branch before the window.
		if i > 4 && (is_branch(pairs[i - 5]) || pairs[i - 5].ebit) {continue}
		for j in i - 4 ..< i {
			q := pairs[j]
			if !in_ext(ext, j) || q.ebit || leave_pair(pairs, j) {continue outer}
			// A conditional branch, its delay slot in the window and no
			// branch itself.
			if is_branch(q) && (q.branch != .Cond || j == i - 1 || is_branch(pairs[j + 1])) {continue outer}
			// After the first, a pair no run enters but by falling
			// through: a dispatch target there is then the fall-through
			// of a conditional branch at j - 2, which is in the window
			// (not i - 5, refused above), so every such branch jumps out
			// and the site is reached only with all of them not taken.
			if j > i - 4 && entered[j] {continue outer}
		}
		if entered[i] {continue}
		it, is := (p.lw >> 16) & 15, (p.lw >> 11) & 15
		if p.lw >> 25 >= 0x2c {it = 0} // IBLTZ and on read only is
		from_it := walk(pairs, i, it) or_continue
		from_is := walk(pairs, i, is) or_continue
		fix[i].fixed, fixed[i] = true, true
		for j in i - 3 ..= i {
			fix[j].no_label = true
			fix[j].fall = target[j]
		}
		froms := [2]int{from_it, from_is}
		for from, k in froms {
			if from < 0 {continue}
			// The walk stops two pairs after a branch (after_slot): a save
			// runs in a pair's own code, never in a branch or its delay
			// slot, and after every branch of the window.
			assert(!is_branch(pairs[from]) && !is_branch(pairs[from - 1]), "vu: a fixed branch saves at a branch or its delay slot")
			assert(fix[from].save[k] == 0, "vu: two fixed branches save at one pair")
			fix[i].saved[k] = true
			fix[from].save[k] = u8(k == 0 ? it : is)
		}
	}
	return
}

// Add n, maybe negative, to Vu.cycle. Uses A, except on x86-64.
@(private = "file")
cycle_add :: proc(a: ^native.Asm, u: Unit, n: i64) {
	if n == 0 {return}
	assert(n > i64(min(i32)) && n <= i64(max(i32)))
	native.imp_add_imm(a, IMPORTS[u][.Vf], VU_CYCLE, i32(n))
}

// Add cycle_pend to Vu.cycle. Uses A, except on x86-64.
@(private = "file")
cycle_flush :: proc(a: ^native.Asm, u: Unit) {
	cycle_add(a, u, i64(cycle_pend))
	cycle_pend = 0
}

// Whether the program being compiled counts its pairs in Vu.cycle
// (cycle_pend): on VU1 when it can kick (kick_timed), and on either unit
// when it issues a DIV-family or EFU op (has_q, has_p), whose Q and P land
// at a cycle (vu.vu_q_issue, vu.vu_p_issue). Set by native_program.
@(private = "file")
counted: bool
@(private = "file")
has_q, has_p: bool
// The Q and P waits the pair being compiled runs its ops with, after its
// stall (stall_waits), for the readers that land a pending value
// (land_pending, set_due). Set by micro_wait_pair.
@(private = "file")
pair_mid: Waits

// r = the cycle now (Vu.cycle and cycle_pend) plus extra, less the cycle at
// offset at of vu.Vu: reached, as vu.vu_reached, when not negative as an
// i32. Uses t.
@(private = "file")
cycle_since :: proc(a: ^native.Asm, u: Unit, r, t: native.Reg, at, extra: u32) {
	vf := IMPORTS[u][.Vf]
	native.imp_load(a, r, vf, VU_CYCLE)
	native.imp_load(a, t, vf, at)
	native.alu(a, .Sub, r, t)
	if cycle_pend + extra != 0 {native.alu_imm(a, .Add, r, cycle_pend + extra)}
}

// Vu.pend &~= bit. Uses C.
@(private = "file")
pend_clear :: proc(a: ^native.Asm, u: Unit, bit: u32) {
	vf := IMPORTS[u][.Vf]
	native.imp_load(a, .C, vf, VU_PEND)
	native.alu_imm(a, .And, .C, ~bit)
	native.imp_store(a, vf, .C, VU_PEND)
}

// Before an op that reads Q (q) or P (!q), as vu.vu_resolve lands it: the
// pending value at next moves to its register once its cycle is reached.
// The pair's waits (pair_mid) decide at compile time where they can: none
// pending or reached (bit 0) is the only one that can land, so a set
// without it emits nothing and a set of only it needs no cycle compare.
// Uses A, B and C, and keeps T.
@(private = "file")
land_pending :: proc(a: ^native.Asm, u: Unit, q: bool) {
	if !(has_q if q else has_p) || a.wm.vex {return} // a batch keeps its lanes' Q at W_QL
	m := pair_mid.q if q else pair_mid.p
	if m & 1 == 0 {return}
	vf := IMPORTS[u][.Vf]
	bit, at, next, reg := u32(PEND_Q), u32(VU_Q_AT), u32(VU_Q_NEXT), u32(VU_Q)
	if !q {bit, at, next, reg = PEND_P, VU_P_AT, VU_P_NEXT, VU_P}
	skip := native.new_label(a)
	native.imp_load(a, .C, vf, VU_PEND)
	native.alu_imm(a, .And, .C, bit)
	native.br_zero(a, .C, skip)
	if m != 1 {
		cycle_since(a, u, .A, .B, at, 0)
		native.br_cmp_imm(a, .Lt, .A, 0, skip)
	}
	native.imp_load(a, .A, vf, next)
	native.imp_store(a, vf, .A, reg)
	pend_clear(a, u, bit)
	native.bind(a, skip)
}

// At a loop's park, as vu.vu_settled: go to stay unless nothing is
// pending, or I and D have landed and Q and P are due by the next pair's
// cycle, which then land. Vu.cycle is carry short of now, and the pairs
// are all added (cycle_pend 0). Uses A, B and LD, and keeps T.
@(private = "file")
park_settle :: proc(a: ^native.Asm, u: Unit, carry: u32, stay: native.Label) {
	assert(cycle_pend == 0)
	vf := IMPORTS[u][.Vf]
	settled := native.new_label(a)
	native.imp_load(a, .A, vf, VU_PEND)
	native.br_zero(a, .A, settled)
	native.mov(a, .B, .A)
	native.alu_imm(a, .And, .B, PEND_FLAGS)
	native.br_zero(a, .B, stay, nonzero = true)
	// For each of Q and P pending: stay unless reached by now + 1.
	due :: proc(a: ^native.Asm, vf: string, bit, at, carry: u32, stay: native.Label) {
		skip := native.new_label(a)
		native.mov(a, .B, .A)
		native.alu_imm(a, .And, .B, bit)
		native.br_zero(a, .B, skip)
		native.imp_load(a, .B, vf, VU_CYCLE)
		native.imp_load(a, .LD, vf, at)
		native.alu(a, .Sub, .B, .LD)
		native.alu_imm(a, .Add, .B, carry + 1)
		native.br_cmp_imm(a, .Lt, .B, 0, stay)
		native.bind(a, skip)
	}
	// Land each of Q and P pending.
	put :: proc(a: ^native.Asm, vf: string, bit, next, reg: u32) {
		skip := native.new_label(a)
		native.mov(a, .B, .A)
		native.alu_imm(a, .And, .B, bit)
		native.br_zero(a, .B, skip)
		native.imp_load(a, .B, vf, next)
		native.imp_store(a, vf, .B, reg)
		native.bind(a, skip)
	}
	if has_q {due(a, vf, PEND_Q, VU_Q_AT, carry, stay)}
	if has_p {due(a, vf, PEND_P, VU_P_AT, carry, stay)}
	if has_q {put(a, vf, PEND_Q, VU_Q_NEXT, VU_Q)}
	if has_p {put(a, vf, PEND_P, VU_P_NEXT, VU_P)}
	native.mov_imm(a, .A, 0)
	native.imp_store(a, vf, .A, VU_PEND)
	native.bind(a, settled)
}

// Whether upper word uw reads Q: MULq, ADDq, MADDq, SUBq, MSUBq and their
// ACC forms, as vu.vu_op's cq.
@(private)
upper_reads_q :: proc(uw: u32) -> bool {
	fn := uw & 63
	if fn & 0x3c == 0x3c {fn = ((uw >> 4) & 0x7c) | (uw & 3)}
	switch fn {
	case 0x1c, 0x20, 0x21, 0x24, 0x25: return true
	}
	return false
}

// The quadword of data memory at byte A to the dest lanes of vf[r] (a
// load, not vf0), or the dest lanes of vf[r] to it (a store). Reads A and
// uses B, C and V0-V2.
@(private = "file")
quad :: proc(a: ^native.Asm, u: Unit, store: bool, dest, r: u32) {
	vf, mem := IMPORTS[u][.Vf], IMPORTS[u][.Mem]
	if store && dest != 0 {
		if wide_queue(a, u, true, r) {return}
		kick_check(a, u)
		native.vec_load(a, .V0, 16 * r, vf)
		if dest != 15 {
			native.vec_ldst_at(a, .V1, mem, false)
			merge_dest(a, dest)
		}
		native.vec_ldst_at(a, .V0, mem, true)
	} else if !store && r != 0 && dest != 0 {
		native.vec_ldst_at(a, .V0, mem, false)
		if dest != 15 {
			native.vec_load(a, .V1, 16 * r, vf)
			merge_dest(a, dest)
		}
		native.vec_store(a, 16 * r, .V0, vf)
	}
}

// LQI (key 0x34), SQI (0x35), LQD (0x36) and SQD (0x37) of op w, as
// vu.vu_op runs them: the quadword at (vi[r] & MEM_QUADS) * 16 of data
// memory, for r = fs & 15 (a load) or ft & 15 (a store). The D forms
// decrement vi[r] first, even vi[0]; the I forms increment it after, not
// vi[0]. A load writes the dest lanes of vf[ft], not vf0; a store the dest
// lanes of the quadword from vf[fs]. vi[0] is 0 after. Uses A, B, C and
// V0-V2.
@(private = "file")
lq_sq :: proc(a: ^native.Asm, u: Unit, w, key, pc: u32) {
	dest, ft, fs := (w >> 21) & 15, (w >> 16) & 31, (w >> 11) & 31
	store := key & 1 != 0
	r := (ft if store else fs) & 15
	lw := (w & 0x1ffffff) | 0x40 << 25
	vi_get(a, u, .A, r)
	if key >= 0x36 {native.alu_imm(a, .Sub, .A, 1)}
	win := window_begin(a, u)
	if key >= 0x36 && r != 0 {vi_put(a, u, r)}
	native.alu_imm(a, .And, .A, MEM_QUADS[u])
	native.alu_imm(a, .Shl, .A, 4)
	quad(a, u, store, dest, fs if store else ft)
	// vi[r] is unchanged by quad, which loses B.
	if key < 0x36 && r != 0 {
		vi_get(a, u, .A, r)
		native.alu_imm(a, .Add, .A, 1)
		vi_put(a, u, r)
	}
	native.mov_imm(a, .C, 0)
	native.imp_store(a, IMPORTS[u][.Vf], .C, vi_at(a, 0), .B16)
	window_end(a, win, lw, pc)
}

// Where a VU0 load or store goes, with its quadword address in A and
// nothing written yet. An address with bit 0x400 set reaches VU1's
// registers (the runtime's vu0_window_load), which only the interpreter
// maps, so there the op is a call of VU0's lower interpreter: a test of
// A's bit, to a call that window_end puts after the op's own code. Even a
// vi0 base is tested, as an integer op with a field of 16 writes vi[0].
// Other units go on. Uses C.
@(private = "file")
Window :: struct {
	call:   native.Label,
	tested: bool,
}

@(private = "file")
window_begin :: proc(a: ^native.Asm, u: Unit) -> Window {
	if u != .VU0 {return {}}
	win := Window{native.new_label(a), true}
	native.mov(a, .C, .A)
	native.alu_imm(a, .And, .C, VU0_WINDOW)
	native.br_zero(a, .C, win.call, nonzero = true)
	return win
}

@(private = "file")
window_end :: proc(a: ^native.Asm, win: Window, lw, pc: u32) {
	if !win.tested {return}
	done := native.new_label(a)
	native.jmp(a, done)
	native.bind(a, win.call)
	window_call(a, lw, pc)
	native.bind(a, done)
}

// vu.vu0_lower of lower op lw at pc, PC_MACRO for a macro op: pc names
// the reader if the op reads VU1 status through the window.
@(private = "file")
window_call :: proc(a: ^native.Asm, lw, pc: u32) {
	native.mov_imm(a, .A, lw)
	native.mov_imm(a, .B, pc)
	native.call(a, IMPORTS[.VU0][.Lower], .A, .B)
}

// A = cpu.fdiv(A, B) for key 0x38, math.sqrt(abs(B)) unclamped for 0x39
// (vu_op's VSQRT), cpu.frsqrt(A, B) for 0x3a, from the operands clamped as
// those take them, rounded to nearest as the host's (float_div_rn,
// float_sqrt_rn). Uses C, LD and V0-V3.
@(private = "file")
quotient :: proc(a: ^native.Asm, key: u32) {
	if key != 0x39 {native.fclamp_gpr(a, .A, .C)}
	native.fclamp_gpr(a, .B, .C)
	store, fmax := native.new_label(a), native.new_label(a)
	switch key {
	case 0x38:
		// cpu.fdiv: a divisor of exponent 0 gives +-FMAX with the sign of
		// a ^ b, else fclamp(a / b).
		native.mov(a, .C, .B)
		native.alu_imm(a, .And, .C, 0x7f800000)
		native.mov(a, .LD, .A)
		native.alu(a, .Xor, .LD, .B)
		native.br_zero(a, .C, fmax)
		native.float_div_rn(a, clamp = true)
	case 0x39:
		// math.sqrt(abs(ct[ftf])), the root not clamped
		native.mov(a, .A, .B)
		native.alu_imm(a, .And, .A, 0x7fffffff)
		native.float_sqrt_rn(a)
		native.jmp(a, store)
	case 0x3a:
		// cpu.frsqrt: s = sqrt(|b|); s of exponent 0 gives +-FMAX with
		// the sign of a, else fclamp(a / s). a waits in LD.
		native.mov(a, .LD, .A)
		native.mov(a, .A, .B)
		native.alu_imm(a, .And, .A, 0x7fffffff)
		native.float_sqrt_rn(a)
		native.mov(a, .B, .A)
		native.mov(a, .C, .B)
		native.alu_imm(a, .And, .C, 0x7f800000)
		native.mov(a, .A, .LD)
		native.br_zero(a, .C, fmax)
		native.float_div_rn(a, clamp = true)
	}
	native.jmp(a, store)
	native.bind(a, fmax) // the sign in LD
	native.mov(a, .A, .LD)
	native.alu_imm(a, .And, .A, 0x80000000)
	native.alu_imm(a, .Or, .A, 0x7f7fffff)
	native.bind(a, store)
}

// The import of the EFU's sin, atan and exp, shared by both units:
// proc(key, x: u32) -> u32.
@(private = "file")
EFU :: "vu.efu"

// EFU op key (0x70-0x7e, not WAITP) of lw, as vu.vu_op runs it: P from the
// clamped fs lanes, written at once, no flags. The arithmetic is inline, in
// the interpreter's order; sin, atan and exp come from import vu.efu. Uses
// A, B, C and LD, and keeps T.
@(private = "file")
efu :: proc(a: ^native.Asm, u: Unit, lw, key: u32) {
	native.near_begin(a) // rounded to nearest, as the host's
	defer native.near_end(a)
	fs, fsf := (lw >> 11) & 31, (lw >> 21) & 3
	lane :: proc(a: ^native.Asm, u: Unit, r: native.Reg, fs, k: u32) {
		native.imp_load(a, r, IMPORTS[u][.Vf], 16 * fs + 4 * k)
		native.fclamp_gpr(a, r, .C)
	}
	switch key {
	case 0x70 ..= 0x73: // s.x * s.x + s.y * s.y + s.z * s.z
		lane(a, u, .A, fs, 0)
		native.float_op(a, .Fmul, .A, .A)
		for k in u32(1) ..< 3 {
			lane(a, u, .B, fs, k)
			native.float_op(a, .Fmul, .B, .B)
			native.float_op(a, .Fadd, .A, .B)
		}
	case 0x76: // s.x + s.y + s.z + s.w
		lane(a, u, .A, fs, 0)
		for k in u32(1) ..< 4 {
			lane(a, u, .B, fs, k)
			native.float_op(a, .Fadd, .A, .B)
		}
	case 0x74, 0x75: // EATANxy, EATANxz: fdiv(s.y or s.z, s.x)
		lane(a, u, .A, fs, key == 0x74 ? 1 : 2)
		lane(a, u, .B, fs, 0)
		quotient(a, 0x38)
	case:
		lane(a, u, .A, fs, fsf)
	}
	switch key {
	case 0x70, 0x76: // ESADD, ESUM
		native.fclamp_gpr(a, .A, .C)
	case 0x71, 0x73, 0x79, 0x7a: // ERSADD, ERLENG, ERSQRT, ERCPR: of 1
		native.mov(a, .B, .A)
		native.mov_imm(a, .A, 0x3f800000)
		quotient(a, key == 0x71 || key == 0x7a ? 0x38 : 0x3a)
	case 0x72: // ELENG: no abs, the sum is not negative
		native.float_sqrt(a, .A)
	case 0x78: // ESQRT
		native.alu_imm(a, .And, .A, 0x7fffffff)
		native.float_sqrt(a, .A)
	case 0x74, 0x75, 0x7c ..= 0x7e: // EATANxy, EATANxz, ESIN, EATAN, EEXP
		native.mov(a, .B, .A)
		native.mov_imm(a, .A, key)
		native.call(a, EFU, .A, .B)
	}
	native.imp_store(a, IMPORTS[u][.Vf], .A, VU_P_NEXT) // P lands after the op's latency
}

// Code for VU0 macro op w as vu.vu_op runs it, or false to leave it there.
// MAC and status are always computed: CFC2 can read them at any time.
native_macro :: proc(a: ^native.Asm, w: u32) -> bool {
	return op(a, .VU0, w, .Mac_Status, pc = PC_MACRO, macro = true)
}

// Code for op w of unit u as vu.vu_op runs it, or false to leave it there:
// moves, waits, the float upper ops of the VF registers and ACC with their
// broadcast, Q and I forms, and ITOF, FTOI and ABS. Results clamp and set
// the flags asked for as vu_put_flags does, and the add and multiply
// operands clamp first as vu_op's do. MAX and MINI order the raw words by
// sign and magnitude and write the winner as it is, as ps2/vu vmax and
// vmin. ITOF, FTOI, ABS, MAX and MINI set no flags. MFIR, the quadword
// loads and stores of lq_sq, DIV, SQRT and RSQRT (status only with
// Mac_Status) and, through int_op, the integer ops and VCALLMS too. w is a
// macro op, or a micro upper word or a lower word of opcode 0x40, whose
// fields are the same. Uses A, B, C, LD and V0-V4, and keeps T. known,
// when not nil, holds the lanes of each VF register known clamped, as
// vu.odin's Known.lanes: an operand read only from those lanes skips its
// clamp, and the lanes op writes are updated.
@(private = "file")
op :: proc(a: ^native.Asm, u: Unit, w: u32, flags: Flags, known: ^[32]u8 = nil, pc: u32 = PC_MACRO, macro := false, lazy := false) -> bool {
	Kind :: enum u8 {Add, Sub, Mul, Madd, Msub, Max, Mini, Opmul, Opmsub, Move, Mr32, Nop, Itof, Ftoi, Abs}
	Src :: enum u8 {Vec, Bc, Q, I}
	dest, ft, fs, fd, bc := (w >> 21) & 15, (w >> 16) & 31, (w >> 11) & 31, (w >> 6) & 31, w & 3
	fn := w & 63
	upper := fn < 0x3c
	key := upper ? fn : ((w >> 4) & 0x7c) | bc
	if upper && fn >= 0x30 {return int_op(a, u, w)}
	vf := IMPORTS[u][.Vf]
	kind: Kind
	src := Src.Vec
	switch key {
	case 0x00 ..= 0x03: kind, src = .Add, .Bc
	case 0x04 ..= 0x07: kind, src = .Sub, .Bc
	case 0x08 ..= 0x0b: kind, src = .Madd, .Bc
	case 0x0c ..= 0x0f: kind, src = .Msub, .Bc
	case 0x10 ..= 0x13: kind, src = upper ? Kind.Max : Kind.Itof, .Bc
	case 0x14 ..= 0x17: kind, src = upper ? Kind.Mini : Kind.Ftoi, .Bc
	case 0x18 ..= 0x1b: kind, src = .Mul, .Bc
	case 0x1c: kind, src = .Mul, .Q
	case 0x1d: kind, src = upper ? Kind.Max : Kind.Abs, .I
	case 0x1e: kind, src = .Mul, .I
	case 0x1f: if !upper {return clip(a, u, w)}; kind, src = .Mini, .I
	case 0x20: kind, src = .Add, .Q
	case 0x21: kind, src = .Madd, .Q
	case 0x22: kind, src = .Add, .I
	case 0x23: kind, src = .Madd, .I
	case 0x24: kind, src = .Sub, .Q
	case 0x25: kind, src = .Msub, .Q
	case 0x26: kind, src = .Sub, .I
	case 0x27: kind, src = .Msub, .I
	case 0x28: kind = .Add
	case 0x29: kind = .Madd
	case 0x2a: kind = .Mul
	case 0x2b: if !upper {return false}; kind = .Max
	case 0x2c: kind = .Sub
	case 0x2d: kind = .Msub
	case 0x2e: kind = upper ? .Opmsub : .Opmul
	case 0x2f: kind = upper ? Kind.Mini : Kind.Nop // NOP
	case 0x30: kind = .Move
	case 0x31: kind = .Mr32
	case 0x34 ..= 0x37:
		lq_sq(a, u, w, key, pc)
		return true
	case 0x38 ..= 0x3a: return div(a, u, w, key, flags == .Mac_Status)
	case 0x3b: kind = .Nop // WAITQ
	case 0x3d:
		// MFIR: vf[ft] = vi[fs & 15] sign-extended, in the dest lanes
		if ft == 0 || dest == 0 {return true}
		vi_get(a, u, .A, fs, signed = true)
		vf_put_gpr(a, u, ft, dest)
		return true
	case: return false
	}
	// The dest lanes of V0 into the field at off from import base; loses V1
	// and V2.
	put :: proc(a: ^native.Asm, off: u32, base: string, dest: u32) {
		if dest == 0 {return}
		if dest != 15 {
			native.vec_load(a, .V1, off, base)
			merge_dest(a, dest)
		}
		native.vec_store(a, off, .V0, base)
	}
	// vclamp of x: an infinite or NaN lane to the largest finite value of
	// its sign, a denormal one to zero of its sign. Works on the magnitude:
	// exponent 0 is a magnitude below the smallest normal, and Min32p takes
	// exponent 255 to the largest finite value. In a round_zero function
	// outside a near region Min32p (minps) reads x with DAZ (MXCSR_RZ) and
	// so gives a denormal lane as zero, and the exponent-zero mask is left
	// out: 4 ALU ops in place of 7, the same bits (tests/vu_native
	// MACC_GUARD, tests/vu_rz den_pair). The sign and largest-finite masks
	// are the ops' operands (vec_op_field), not loads. Loses t1, t2 and t3.
	// With AVX-512 and the masks in kregs a round_zero clamp is 3 ops: the
	// magnitude's min, then the sign back in by one ternlog.
	clamp :: proc(a: ^native.Asm, x, t1, t2, t3: native.Vreg) {
		if round_zero(a) {
			if sign := evex_kreg(a, VU_SIGN); sign >= 0 && evex_kreg(a, VU_MAX) >= 0 {
				native.vec_op_field3(a, .Andf, t1, x, t3, VU_ABS, K)
				native.vec_op_field(a, .Min32p, t1, t3, VU_MAX, K)
				native.vec_tern(a, x, t1, sign, TERN_SIGN_OR)
				return
			}
		}
		native.vec_op_field3(a, .Andf, t1, x, t3, VU_SIGN, K)
		native.vec_op(a, .Xorf, x, t1) // the magnitude
		if round_zero(a) {
			native.vec_op_field(a, .Min32p, x, t3, VU_MAX, K)
			native.vec_op(a, .Orf, x, t1)
			return
		}
		native.vec_load(a, t2, VU_NORM, K)
		native.vec_op(a, .Gt32, t2, x) // exponent zero
		native.vec_op_field(a, .Min32p, x, t3, VU_MAX, K)
		native.vec_op(a, .Andf, t2, x)
		native.vec_op(a, .Xorf, x, t2)
		native.vec_op(a, .Orf, x, t1)
	}
	// The rare path of a round_zero sum: clamp V0.
	clamp_sum :: proc(a: ^native.Asm) {clamp(a, .V0, .V1, .V2, .V3)}
	// Whether lanes l of vf[r] are known clamped.
	sure :: proc(known: ^[32]u8, r, l: u32) -> bool {return known != nil && u32(known[r]) & l == l}
	// vf[r]'s dest lanes now hold a clamped value, or unknown with clamped
	// false.
	wrote :: proc(known: ^[32]u8, r, dest: u32, clamped: bool) {
		if known == nil || r == 0 {return}
		known[r] &~= u8(dest)
		if clamped {known[r] |= u8(dest)}
	}
	switch kind {
	case .Nop:
		return true
	case .Itof:
		// No clamp: an i32 times 1, 2^-4, 2^-12 or 2^-15 is never infinite,
		// NaN or denormal.
		if ft == 0 {return true}
		native.vec_load(a, .V1, 16 * fs, vf)
		if round_zero(a) && native.vec_has_evex(a) {
			// One op with embedded round to nearest: no lane test, no
			// MXCSR switch.
			native.vec_itof_rn(a, .V0, .V1)
		} else if round_zero(a) {
			// The conversion rounds to nearest, but cvtdq2ps is exact in any
			// rounding for a lane in -2^24 ..= 2^24: only a dest lane outside
			// -2^24 ..< 2^24 takes the near path. i + 0x81000000 is i + 2^24
			// with its top bit flipped, so as signed it is above 0x81ffffff
			// just where i + 2^24, unsigned, is 2^25 or more.
			if native.vec_has_op3(a, .Add32) {
				native.vec_op_field3(a, .Add32, .V2, .V1, .V3, VU_ITOF_BIAS, K)
				native.vec_op_field3(a, .Gt32, .V2, .V2, .V3, VU_ITOF_EDGE, K)
			} else {
				native.vec_load(a, .V2, VU_ITOF_BIAS, K)
				native.vec_op(a, .Add32, .V2, .V1)
				native.vec_load(a, .V3, VU_ITOF_EDGE, K)
				native.vec_op(a, .Gt32, .V2, .V3)
			}
			native.vec_signs(a, .C, .V2)
			native.alu_imm(a, .And, .C, dest_signs(a, dest))
			far, done := native.out_of_line(a, itof_near)
			native.br_zero(a, .C, far, nonzero = true)
			native.vec_op(a, .Itof, .V0, .V1)
			native.bind(a, done)
		} else {
			native.vec_op(a, .Itof, .V0, .V1) // rounds to nearest here
		}
		// Exact in any rounding: an integer f32 times a power of two no
		// smaller than 2^-15 is a normal f32 or zero.
		if bc != 0 {
			native.vec_load(a, .V1, VU_ITOF + 16 * (bc - 1), K)
			native.vec_op(a, .Fmul, .V0, .V1)
		}
		put(a, 16 * ft, vf, dest)
		wrote(known, ft, dest, true)
		return true
	case .Ftoi:
		// cvt_w of the raw lanes times the scale: |x| >= 2^31, infinite or
		// NaN saturates by sign.
		if ft == 0 || dest == 0 {return true}
		native.vec_load(a, .V0, 16 * fs, vf)
		if bc != 0 {
			native.vec_load(a, .V1, VU_FTOI + 16 * (bc - 1), K)
			native.vec_op(a, .Fmul, .V0, .V1)
		}
		native.vec_op(a, .Ftoi, .V1, .V0)
		if native.vec_has_op3(a, .Andn) {
			// cvttps2dq gives 0x80000000 out of range, NaN and infinity
			// included, and an in-range lane of x >= 0 has its sign
			// clear: where r's sign is set and x's is not, r ^ -1 is
			// 0x7fffffff. The same bits as the select below.
			native.vec_op3(a, .Andn, .V2, .V0, .V1) // r &~ x
			native.vec_shift32(a, .Sar, .V2, 31)
			native.vec_op3(a, .Xor, .V0, .V1, .V2)
			put(a, 16 * ft, vf, dest)
			wrote(known, ft, dest, false)
			return true
		}
		native.vec_load(a, .V2, VU_ABS, K)
		native.vec_op(a, .And, .V2, .V0)
		native.vec_load(a, .V3, VU_BIG, K)
		native.vec_op(a, .Gt32, .V2, .V3) // out of range
		native.vec_load(a, .V3, VU_SIGN, K)
		native.vec_op(a, .And, .V3, .V0)
		native.vec_load(a, .V4, VU_ZERO, K)
		native.vec_op(a, .Eq32, .V4, .V3) // sign clear
		native.vec_load(a, .V3, VU_SIGN, K)
		native.vec_op(a, .Xor, .V3, .V4) // 0x7fffffff or 0x80000000
		native.vec_op(a, .And, .V3, .V2)
		native.vec_op(a, .Andn, .V2, .V1)
		native.vec_op(a, .Or, .V2, .V3)
		native.vec_copy(a, .V0, .V2)
		put(a, 16 * ft, vf, dest)
		wrote(known, ft, dest, false)
		return true
	case .Abs:
		if ft == 0 {return true}
		native.vec_load(a, .V0, 16 * fs, vf)
		native.vec_load(a, .V1, VU_ABS, K)
		native.vec_op(a, .And, .V0, .V1)
		clamp(a, .V0, .V1, .V2, .V3)
		put(a, 16 * ft, vf, dest)
		wrote(known, ft, dest, true)
		return true
	case .Max, .Mini:
		if fd == 0 || dest == 0 {return true}
		native.vec_load(a, .V0, 16 * fs, vf)
		switch src {
		case .Vec:
			native.vec_load(a, .V1, 16 * ft, vf)
		case .Bc:
			native.vec_load(a, .V2, 16 * ft, vf)
			native.vec_shuf32(a, .V1, .V2, u8(bc))
		case .Q:
			q_source(a, u)
		case .I:
			native.vec_splat_load(a, .V1, IMPORTS[u][.Vf], i_at(a))
		}
		// The order key of each word: x ^ 0x7fffffff where x < 0, so
		// signed lanes compare as sign and magnitude.
		key :: proc(a: ^native.Asm, dst, x: native.Vreg) {
			native.vec_load(a, dst, VU_ZERO, K)
			native.vec_op(a, .Gt32, dst, x)
			native.vec_load(a, .V4, VU_ABS, K)
			native.vec_op(a, .And, dst, .V4)
			native.vec_op(a, .Xor, dst, x)
		}
		key(a, .V2, .V0)
		key(a, .V3, .V1)
		// Where the mask is set fs wins, else t.
		if kind == .Max {
			native.vec_op(a, .Gt32, .V2, .V3)
		} else {
			native.vec_op(a, .Gt32, .V3, .V2)
			native.vec_copy(a, .V2, .V3)
		}
		native.vec_op(a, .And, .V0, .V2)
		native.vec_op(a, .Andn, .V2, .V1)
		native.vec_op(a, .Or, .V0, .V2)
		put(a, 16 * fd, vf, dest)
		// Each lane is one of the operands', so known when both are; I
		// never is.
		if known != nil {
			kt: u8
			#partial switch src {
			case .Vec: kt = known[ft]
			case .Bc: if known[ft] & (8 >> bc) != 0 {kt = 15}
			}
			k := u8(dest) & known[fs] & kt
			wrote(known, fd, dest, false)
			known[fd] |= k
		}
		return true
	case .Move, .Mr32:
		// Bits as they are, no flags.
		if ft == 0 {return true}
		if kind == .Move {
			native.vec_load(a, .V0, 16 * fs, vf)
		} else {
			native.vec_load(a, .V1, 16 * fs, vf)
			native.vec_shuf32(a, .V0, .V1, {1, 2, 3, 0})
		}
		put(a, 16 * ft, vf, dest)
		return true
	case .Opmul, .Opmsub:
		// fs.yzx * ft.zxy
		dest = 0xe
		native.vec_load(a, .V2, 16 * fs, vf)
		native.vec_shuf32(a, .V0, .V2, {1, 2, 0, 3})
		native.vec_load(a, .V2, 16 * ft, vf)
		native.vec_shuf32(a, .V1, .V2, {2, 0, 1, 3})
		if !sure(known, fs, 0xe) {clamp(a, .V0, .V2, .V3, .V4)}
		if !sure(known, ft, 0xe) {clamp(a, .V1, .V2, .V3, .V4)}
		if kind == .Opmsub {product(a, dest)} else {ps2_mul(a)}
	case .Add, .Sub, .Mul, .Madd, .Msub:
		native.vec_load(a, .V0, 16 * fs, vf)
		switch src {
		case .Vec:
			native.vec_load(a, .V1, 16 * ft, vf)
		case .Bc:
			native.vec_load(a, .V2, 16 * ft, vf)
			native.vec_shuf32(a, .V1, .V2, u8(bc))
		case .Q:
			q_source(a, u)
		case .I:
			native.vec_splat_load(a, .V1, IMPORTS[u][.Vf], i_at(a))
		}
		// The lanes read: dest of fs, and of ft, or its bc lane; Q and I are
		// never known.
		if !sure(known, fs, dest) {clamp(a, .V0, .V2, .V3, .V4)}
		if src > .Bc || !sure(known, ft, dest if src == .Vec else 8 >> bc) {clamp(a, .V1, .V2, .V3, .V4)}
		#partial switch kind {
		case .Add:
			ps2_add(a)
		case .Sub:
			native.vec_load(a, .V2, VU_SIGN, K)
			native.vec_op(a, .Xor, .V1, .V2)
			ps2_add(a)
		case .Mul:
			ps2_mul(a)
		case:
			product(a, dest)
		}
	}
	if kind == .Madd || kind == .Msub || kind == .Opmsub {
		// acc + or - the product, rounded on its own first
		if kind != .Madd {
			native.vec_load(a, .V1, VU_SIGN, K)
			native.vec_op(a, .Xor, .V0, .V1)
		}
		native.vec_load(a, .V1, VU_ACC, vf)
		ps2_add(a)
	}
	// In a round_zero function outside a near region, addps and mulps of
	// clamped operands give the clamped value: round toward zero saturates
	// at FMAX, and FTZ flushes every result below 2^-126 to a zero of its
	// sign, exact or not (tests/vu_rz, measured on Zen 4). ACC is clamped
	// too. What is left is the sum of a product from product's rare path,
	// which can be infinite; C says whether it ran (ps2_add and the ACC load
	// keep C).
	if !round_zero(a) {
		clamp(a, .V0, .V1, .V2, .V3)
	} else if kind == .Madd || kind == .Msub || kind == .Opmsub {
		far, done := native.out_of_line(a, clamp_sum)
		native.br_zero(a, .C, far, nonzero = true)
		native.bind(a, done)
	}
	// Lazy (Pair.lazy), not in a batch, which commits MAC whole: the value
	// MAC comes from, and what vu.vu_settle needs to make the flags.
	lazy_mac := lazy && flags != .None && !a.wm.vex
	if lazy_mac {
		native.vec_store(a, VU_MAC_RAW, .V0, vf)
		native.mov_imm(a, .C, dest | LAZY_ON | (flags == .Mac_Status_Low ? LAZY_STATUS : 0))
		native.imp_store(a, vf, .C, VU_MAC_LAZY)
	} else if flags != .None {
		// MAC: zero lanes in bits 0-3, signs in 4-7, of the dest lanes
		native.vec_load(a, .V1, VU_ABS, K)
		native.vec_op(a, .And, .V1, .V0)
		native.vec_load(a, .V2, VU_ZERO, K)
		native.vec_op(a, .Eq32, .V1, .V2)
		native.vec_signs(a, .B, .V1)
		native.alu_imm(a, .And, .B, dest_signs(a, dest))
		native.vec_copy(a, .V1, .V0)
		native.vec_signs(a, .A, .V1)
		native.alu_imm(a, .And, .A, dest_signs(a, dest))
	}
	if kind == .Add || kind == .Sub || kind == .Mul || kind == .Madd || kind == .Msub {
		if !upper {
			put(a, VU_ACC, vf, dest)
		} else if fd != 0 {
			put(a, 16 * fd, vf, dest)
			wrote(known, fd, dest, true)
		}
	} else if kind == .Opmul {
		put(a, VU_ACC, vf, dest)
	} else if fd != 0 {
		put(a, 16 * fd, vf, dest)
		wrote(known, fd, dest, true)
	}
	if flags == .None || lazy_mac {return true}
	if a.wm.ymm {
		wide_flags(a, u, flags)
		return true
	}
	native.mov(a, .C, .A)
	native.alu_imm(a, .Shl, .C, 4)
	native.alu(a, .Or, .C, .B)
	native.imp_store(a, IMPORTS[u][.Vf], .C, VU_MAC)
	if lazy_flags && !a.wm.vex {
		native.mov_imm(a, .C, 0)
		native.imp_store(a, vf, .C, VU_MAC_LAZY)
	}
	if flags == .Mac {return true}
	// status: Z and S in bits 0-1, sticky in 6-7 (not with .Mac_Status_Low)
	native.set_cond_imm(a, .Ne, .A, 0)
	native.alu_imm(a, .Shl, .A, 1)
	native.set_cond_imm(a, .Ne, .B, 0)
	native.alu(a, .Or, .B, .A)
	if flags == .Mac_Status {
		native.mov(a, .A, .B)
		native.alu_imm(a, .Shl, .A, 6)
		native.alu(a, .Or, .B, .A)
	}
	native.imp_load(a, .A, IMPORTS[u][.Vf], VU_STATUS)
	native.alu_imm(a, .And, .A, ~u32(0xf))
	native.alu(a, .Or, .A, .B)
	native.imp_store(a, IMPORTS[u][.Vf], .A, VU_STATUS)
	if macro {
		// A macro op writes Z, S, U and O whole: no longer stale after a
		// VU0 program whose code did not keep them (vu.vu0_status_stale).
		native.imp_load(a, .A, "vu.status_stale")
		native.alu_imm(a, .And, .A, ~u32(STATUS_LOW))
		native.imp_store(a, "vu.status_stale", .A)
	}
	return true
}

// V0 = V0 * V1 as the PS2 multiplies, as ps2/vu ps2_mul: the exact
// product, in f64 lanes, with its low 29 bits cleared, so rounded toward
// zero to 24 bits; below 2^-126 a zero of its sign; past the largest
// finite value infinite, which the caller's clamp makes the largest.
// Operands not infinite, NaN or denormal. Uses V0-V4.
// In a round_zero function (Asm.round_zero) outside a near region, mulps
// is all of that (tests/vu_rz): rounded toward zero, with FTZ, and past the
// largest finite value the largest.
@(private = "file")
ps2_mul :: proc(a: ^native.Asm) {
	if round_zero(a) {
		native.vec_op(a, .Fmul, .V0, .V1)
		return
	}
	native.vec_op(a, .Widen_Lo, .V2, .V0)
	native.vec_op(a, .Widen_Lo, .V3, .V1)
	native.vec_op(a, .Fmul64, .V2, .V3)
	native.vec_op(a, .Widen_Hi, .V3, .V0)
	native.vec_op(a, .Widen_Hi, .V4, .V1)
	native.vec_op(a, .Fmul64, .V3, .V4)
	native.vec_load(a, .V4, VU_MASK29, K)
	native.vec_op(a, .And, .V2, .V4)
	native.vec_op(a, .And, .V3, .V4)
	// p &~ (|p| < 2^-126, without the sign), lanes 0-1 into V0, 2-3 into V1
	native.vec_load(a, .V4, VU_ABS64, K)
	native.vec_op3(a, .And, .V0, .V2, .V4)
	native.vec_load(a, .V1, VU_TINY64, K)
	native.vec_op(a, .Lt64f, .V0, .V1)
	native.vec_op(a, .And, .V0, .V4)
	native.vec_op(a, .Andn, .V0, .V2)
	native.vec_op3(a, .And, .V1, .V3, .V4)
	native.vec_load(a, .V2, VU_TINY64, K)
	native.vec_op(a, .Lt64f, .V1, .V2)
	native.vec_op(a, .And, .V1, .V4)
	native.vec_op(a, .Andn, .V1, .V3)
	native.vec_op(a, .Narrow, .V0, .V1)
}

// V0 = V0 * V1 as ps2_mul, as the product an add takes next (MADD, MSUB,
// OPMSUB): where ps2_mul's is infinite the sum stays infinite, so the
// largest after the clamp. In a round_zero function mulps rounds a product
// from past the largest finite value and one from [FMAX, 2^128) both to
// FMAX, where ps2_mul gives infinity and FMAX: a vector with a dest lane
// of magnitude FMAX takes ps2_mul's product, rounded to nearest, instead.
// Uses C and V0-V4. In a round_zero function C is left nonzero where that
// vector took ps2_mul's product, which can be infinite: op clamps the sum
// there, and only there.
@(private = "file")
product :: proc(a: ^native.Asm, dest: u32) {
	if !round_zero(a) {
		ps2_mul(a)
		return
	}
	native.vec_copy(a, .V2, .V0)
	native.vec_op(a, .Fmul, .V0, .V1)
	if max := evex_kreg(a, VU_MAX); max >= 0 {
		// with AVX-512 the compare writes a mask register, lane 0 in bit 0
		native.vec_op_field3(a, .Andf, .V3, .V0, .V4, VU_ABS, K)
		native.vec_cmp_k(a, 1, .Eq32, .V3, max)
		native.vec_kmov(a, .C, 1)
		native.alu_imm(a, .And, .C, lane_signs(a, dest))
	} else {
		if native.vec_has_op3(a, .Eq32) {
			native.vec_op_field3(a, .Andf, .V3, .V0, .V4, VU_ABS, K)
			native.vec_op_field3(a, .Eq32, .V3, .V3, .V4, VU_MAX, K)
		} else {
			native.vec_load(a, .V3, VU_ABS, K)
			native.vec_op(a, .And, .V3, .V0)
			native.vec_load(a, .V4, VU_MAX, K)
			native.vec_op(a, .Eq32, .V3, .V4)
		}
		native.vec_signs(a, .C, .V3) // in dest's bit order, as MAC's
		native.alu_imm(a, .And, .C, dest_signs(a, dest))
	}
	far, done := native.out_of_line(a, product_near)
	native.br_zero(a, .C, far, nonzero = true)
	native.bind(a, done)
}

// ITOF's rare path in a round_zero function: V0 = the i32 lanes of V1 as
// f32, rounded to nearest.
@(private = "file")
itof_near :: proc(a: ^native.Asm) {
	native.near_begin(a)
	native.vec_op(a, .Itof, .V0, .V1)
	native.near_end(a)
}

// product's rare path: V0 = V2 * V1 again, as ps2_mul in round to nearest.
@(private = "file")
product_near :: proc(a: ^native.Asm) {
	native.vec_copy(a, .V0, .V2)
	native.near_begin(a)
	ps2_mul(a)
	native.near_end(a)
}

// Whether float code emitted here runs with MXCSR in round toward zero,
// FTZ (native.Asm.round_zero), as native_program's spans that
// take it do.
@(private = "file")
round_zero :: proc(a: ^native.Asm) -> bool {return a.round_zero && a.near == 0}

// V0 = V0 + V1 as the PS2 adds, as ps2/vu ps2_add: the smaller operand
// (by magnitude) cut to the larger's last mantissa bit, then the sum
// rounded toward zero. In f32 lanes: the cut sum rounded to nearest, r,
// and its exact error, e (Fast2Sum, as |big| >= |small|); where e is not
// zero and its sign is not r's, r is one past the sum away from zero, and
// its bits less one are the sum rounded toward zero. Past the largest
// finite value r is infinite or the largest, which the caller's clamp
// makes the largest; below 2^-126 the sum is exact, so denormal, which the
// clamp makes zero. Operands not infinite, NaN or denormal, except that an
// infinite V0 (a product) gives an infinite or the largest. Uses V0-V4.
// On x86-64 SysV a call of one routine its sites share (call_shared), as
// inline it was about 143 bytes a site: the call keeps MXCSR, so the
// routine of the site's rounding runs in it, and the kregs, so it reads
// VU_ABS from its register. Uses rdx there too.
@(private = "file")
ps2_add :: proc(a: ^native.Asm) {
	rz := round_zero(a)
	if a.arch == .X64_SysV {
		native.call_shared(a, add_rz if rz else add_near, host = false)
		return
	}
	add_body(a, rz)
}

// ps2_add's shared routines, in round toward zero (rz) and to nearest.
@(private = "file")
add_rz :: proc(a: ^native.Asm, done: native.Label) {add_body(a, true)}

@(private = "file")
add_near :: proc(a: ^native.Asm, done: native.Label) {add_body(a, false)}

// ps2_add's code, for the rounding rz says.
@(private = "file")
add_body :: proc(a: ^native.Asm, rz: bool) {
	if rz {
		add_cut_rz(a)
		return
	}
	// The exponent fields in place (V2 of V0, V3 of V1), and where V1's
	// field is the larger (V4). big in V0, small in V1: swapped there. By
	// field, not by magnitude as ps2/vu ps2_add, with the same cut: where
	// the fields differ the larger field is the larger magnitude, so both
	// pick the same big; where they are equal d is 0 and neither operand is
	// cut, so the sum is the same in either order (and Fast2Sum below needs
	// only big's exponent at least small's).
	native.vec_op_field3(a, .Andf, .V2, .V0, .V4, VU_EXP, K)
	native.vec_op_field3(a, .Andf, .V3, .V1, .V4, VU_EXP, K)
	native.vec_op3(a, .Gt32, .V4, .V3, .V2)
	// V2 = d << 23, d the fields' difference: (x ^ -1) - -1 is -x
	native.vec_op(a, .Sub32, .V2, .V3)
	native.vec_op(a, .Xor, .V2, .V4)
	native.vec_op(a, .Sub32, .V2, .V4)
	native.vec_op3(a, .Xor, .V3, .V0, .V1)
	native.vec_op(a, .And, .V3, .V4)
	native.vec_op(a, .Xor, .V0, .V3)
	native.vec_op(a, .Xor, .V1, .V3)
	// small &= -(1 << d), or to its sign where d > 23. 1 << d is the i32 of
	// the f32 with exponent d.
	native.vec_load(a, .V3, VU_23, K)
	native.vec_copy(a, .V4, .V2)
	native.vec_shift32(a, .Shr, .V4, 23)
	native.vec_op(a, .Gt32, .V4, .V3)
	native.vec_load(a, .V3, VU_ONE, K)
	native.vec_op(a, .Add32, .V2, .V3)
	native.vec_op(a, .Ftoi, .V3, .V2)
	native.vec_op(a, .Xor, .V2, .V2)
	native.vec_op(a, .Sub32, .V2, .V3)
	native.vec_op(a, .And, .V1, .V2)
	native.vec_op_field(a, .Andf, .V4, .V2, VU_ABS, K)
	native.vec_op(a, .Andn, .V4, .V1)
	if rz {
		// addps rounds the cut sum toward zero (tests/vu_rz)
		native.vec_op(a, .Fadd, .V0, .V4)
		return
	}
	// r = big + small in V1, e = small - (r - big) in V4
	native.vec_op3(a, .Fadd, .V1, .V0, .V4)
	native.vec_op3(a, .Fsub, .V2, .V1, .V0)
	native.vec_op(a, .Fsub, .V4, .V2)
	// r - 1 where e's sign is not r's and e is not zero
	native.vec_op3(a, .Xor, .V2, .V4, .V1)
	native.vec_shift32(a, .Sar, .V2, 31)
	native.vec_op_field3(a, .Andf, .V3, .V4, .V0, VU_ABS, K)
	native.vec_op(a, .Xor, .V0, .V0)
	native.vec_op(a, .Eq32, .V3, .V0)
	native.vec_op(a, .Andn, .V3, .V2)
	native.vec_op(a, .Add32, .V1, .V3)
	native.vec_copy(a, .V0, .V1)
}

// ps2_add in round toward zero, 24 ops: each operand cut where its exponent
// field is the smaller, then addps. The cut of x, under RZ: |x| + C - C,
// C the f32 of the other operand's field (2^E with no mantissa), then x's
// sign put back. Where x's field is below C's, |x| < C, so |x| + C stays in
// C's binade and rounds toward zero to a multiple of C's last mantissa bit,
// big's: the bits below it go (all of them where the fields differ by more
// than 23: then the sum is C, and x is cut to its sign); taking C back off
// is exact (Sterbenz). x64 only (round_zero): the vec_op_field temps are
// live registers, which only arm64 and wasm would load through. Where x's field is not the smaller C is 0 and x stays, -0
// too (the cut is of |x|, the sign put back after). An infinite V0 (a
// product) makes V1's C FMAX (minps): |x| + FMAX rounds to a multiple of
// 2^104 or saturates, and inf + the cut V1 is inf as before. The cut sum
// is ps2/vu ps2_add's, as add_body's int cut (tests/vu_native ADD_CUT).
// With AVX-512 and the largest-finite and sign masks in kregs, 20 ops:
// the compares write mask registers, the and with a compare and the min
// take them as zeroing masks, and each sign goes back in by one ternlog.
@(private = "file")
add_cut_rz :: proc(a: ^native.Asm) {
	// V2 = V0's field, V3 = V1's; V4 = V0's C (V1's field where larger)
	native.vec_op_field3(a, .Andf, .V2, .V0, .V4, VU_EXP, K)
	native.vec_op_field3(a, .Andf, .V3, .V1, .V4, VU_EXP, K)
	if max, sign := evex_kreg(a, VU_MAX), evex_kreg(a, VU_SIGN); max >= 0 && sign >= 0 {
		native.vec_cmp_k(a, 1, .Gt32, .V3, int(native.Vreg.V2))
		native.vec_op_kz(a, .And, .V4, .V3, int(native.Vreg.V3), 1)
		native.vec_cmp_k(a, 2, .Gt32, .V2, int(native.Vreg.V3))
		native.vec_op_kz(a, .Min32p, .V2, .V2, max, 2)
		native.vec_op_field3(a, .Andf, .V3, .V0, .V1, VU_ABS, K)
		native.vec_op(a, .Fadd, .V3, .V4)
		native.vec_op(a, .Fsub, .V3, .V4)
		native.vec_tern(a, .V0, .V3, sign, TERN_SIGN_OR)
		native.vec_op_field3(a, .Andf, .V4, .V1, .V3, VU_ABS, K)
		native.vec_op(a, .Fadd, .V4, .V2)
		native.vec_op(a, .Fsub, .V4, .V2)
		native.vec_tern(a, .V1, .V4, sign, TERN_SIGN_OR)
		native.vec_op(a, .Fadd, .V0, .V1)
		return
	}
	native.vec_op3(a, .Gt32, .V4, .V3, .V2)
	native.vec_op(a, .And, .V4, .V3)
	// V2 = V1's C: V0's field where larger, FMAX at most
	native.vec_op(a, .Gt32, .V2, .V3)
	native.vec_op(a, .And, .V2, .V0)
	native.vec_op_field(a, .Andf, .V2, .V3, VU_EXP, K)
	native.vec_op_field(a, .Min32p, .V2, .V3, VU_MAX, K)
	// V0 = sign | (|V0| + C - C), then V1 likewise
	native.vec_op_field3(a, .Andf, .V3, .V0, .V1, VU_ABS, K)
	native.vec_op(a, .Fadd, .V3, .V4)
	native.vec_op(a, .Fsub, .V3, .V4)
	native.vec_op_field(a, .Andf, .V0, .V4, VU_SIGN, K)
	native.vec_op(a, .Or, .V0, .V3)
	native.vec_op_field3(a, .Andf, .V4, .V1, .V3, VU_ABS, K)
	native.vec_op(a, .Fadd, .V4, .V2)
	native.vec_op(a, .Fsub, .V4, .V2)
	native.vec_op_field(a, .Andf, .V1, .V3, VU_SIGN, K)
	native.vec_op(a, .Or, .V1, .V4)
	native.vec_op(a, .Fadd, .V0, .V1)
}

// ---------------------------------------------------------------- micro mode

// A = the byte address in data memory of quadword vi[n] + off, as mq wraps
// it; on VU0, with window_begin's test.
@(private = "file")
quad_addr :: proc(a: ^native.Asm, u: Unit, n, off: u32) -> Window {
	vi_get(a, u, .A, n)
	if off != 0 {native.alu_imm(a, .Add, .A, off)}
	win := window_begin(a, u)
	native.alu_imm(a, .And, .A, MEM_QUADS[u])
	native.alu_imm(a, .Shl, .A, 4)
	return win
}

// ILW and ILWR (store false) from the quadword at byte A: vi[it] = the
// last dest lane, through the scratch quadword, as A cannot index a lane.
// ISW and ISWR: the dest lanes = vi[it], vi[it] spread to every lane of a
// register (through one scratch word) and merged with the quadword as SQ
// does. Not by storing words into a scratch copy of the quadword and
// loading it whole: that load cannot take its bytes from the stores
// before it, and waited for them (NT's VU1 programs, card 89). Uses A, B,
// C and V0-V2.
@(private = "file")
ilw_isw :: proc(a: ^native.Asm, u: Unit, store: bool, dest, it: u32) {
	scratch, mem := IMPORTS[u][.Scratch], IMPORTS[u][.Mem]
	if dest == 0 || (!store && it == 0) {return}
	if !store {
		native.vec_ldst_at(a, .V0, mem, false)
		native.vec_store(a, SCR_QUAD, .V0, scratch)
		k := u32(3)
		for dest & (8 >> k) == 0 {k -= 1}
		native.imp_load(a, .A, scratch, SCR_QUAD + 4 * k)
		vi_put(a, u, it)
		return
	}
	if wide_queue(a, u, false, it) {return}
	kick_check(a, u)
	vi_get(a, u, .B, it)
	isw_put(a, u, dest)
}

// ISW's store of B to the dest lanes of the quadword at byte A, the rest
// of ilw_isw's. Uses C and V0-V2.
@(private = "file")
isw_put :: proc(a: ^native.Asm, u: Unit, dest: u32) {
	scratch, mem := IMPORTS[u][.Scratch], IMPORTS[u][.Mem]
	native.imp_store(a, scratch, .B, SCR_QUAD)
	native.vec_splat_load(a, .V0, scratch, SCR_QUAD)
	if dest != 15 {
		native.vec_ldst_at(a, .V1, mem, false)
		merge_dest(a, dest)
	}
	native.vec_ldst_at(a, .V0, mem, true)
}

// A store in a batch (native.Wide_Mode) waits for the batch's commit
// (wide_emit) in its lane's next slot: the byte address A, and vf[r] (vec)
// or vi[r] as a word. false outside a batch. Reads A; uses B and V0.
@(private = "file")
wide_queue :: proc(a: ^native.Asm, u: Unit, vec: bool, r: u32) -> bool {
	if !a.wm.vex || wide_direct {return false}
	if a.wm.lane < 0 || wide_stores[a.wm.lane] >= WIDE_STORES {
		a.wide_fail = true
		return true
	}
	vf := IMPORTS[u][.Vf]
	lane := u32(a.wm.lane)
	at := VU_WIDE + W_Q + 32 * (2 * wide_stores[lane] + lane)
	wide_stores[lane] += 1
	native.imp_store(a, vf, .A, at + 16)
	if vec {
		native.vec_load(a, .V0, 16 * r, vf)
		native.vec_store(a, at, .V0, vf)
	} else {
		vi_get(a, u, .B, r)
		native.imp_store(a, vf, .B, at)
	}
	return true
}

// The stores each lane of the batch being emitted has queued (wide_queue).
@(private = "file")
wide_stores: [2]u32

// A vertex-major batch (wide2_emit) being emitted: its stores go straight
// to data memory, in the order its checks proved safe, with no XGKICK
// pending (checked on entry).
@(private = "file")
wide_direct: bool

// vi[it] = A c imm as 0 or 1, for the flag tests. Loses A and C.
@(private = "file")
vi_test :: proc(a: ^native.Asm, u: Unit, it: u32, c: native.Cond, imm: u32) {
	native.set_cond_imm(a, c, .A, imm)
	vi_put(a, u, it)
}

// Code for non-branch lower op lw at pc as vu.odin's emit_lower writes it,
// else a call of the interpreter's. A DIV-family op keeps its I and D bits
// at VU_Q_FLAGS. Uses A, B, C, LD and V0-V4, and keeps T. Counts a call of the interpreter's in slow, as emit_pair.
// t, when not nil, loses the lanes lw can write, or all it knows with a
// call.
@(private = "file")
micro_lower :: proc(a: ^native.Asm, u: Unit, lw, pc: u32, slow: ^map[string]int, t: ^Track) {
	dest := (lw >> 21) & 15
	ft, fs := (lw >> 16) & 31, (lw >> 11) & 31
	it, is := ft & 15, fs & 15
	imm11 := u32(i32(lw << 21) >> 21)
	imm15 := ((lw >> 10) & 0x7800) | (lw & 0x7ff)
	imm24 := lw & 0xffffff
	imm12 := ((lw >> 10) & 0x800) | (lw & 0x7ff)
	key := ((lw >> 4) & 0x7c) | (lw & 3)
	interp :: proc(a: ^native.Asm, u: Unit, lw, pc: u32, slow: ^map[string]int, t: ^Track) {
		forget(t)
		if a.wm.vex {a.wide_fail = true} // a batch calls no interpreter
		fn := lw & 63
		switch {
		case lw >> 25 != 0x40:
			count_slow(slow, fmt.tprintf("lower %02x", lw >> 25))
		case fn < 0x3c:
			count_slow(slow, fmt.tprintf("lower 40 %02x", fn))
		case:
			count_slow(slow, fmt.tprintf("lower 40 special %02x", ((lw >> 4) & 0x7c) | (lw & 3)))
		}
		cycle_flush(a, u)
		native.mov_imm(a, .A, lw)
		native.mov_imm(a, .B, pc)
		native.call(a, IMPORTS[u][.Lower], .A, .B)
	}
	vf := IMPORTS[u][.Vf]
	if t != nil && ft != 0 && lower_writes_vf(lw) {t.lanes[ft] &~= u8(dest)}
	switch lw >> 25 {
	case 0x00: // LQ
		if ft == 0 || dest == 0 {return}
		win := quad_addr(a, u, is, imm11)
		quad(a, u, false, dest, ft)
		window_end(a, win, lw, pc)
	case 0x01: // SQ
		if dest == 0 {return}
		win := quad_addr(a, u, it, imm11)
		quad(a, u, true, dest, fs)
		window_end(a, win, lw, pc)
	case 0x04, 0x05: // ILW, ISW
		if dest == 0 || (lw >> 25 == 0x04 && it == 0) {return}
		win := quad_addr(a, u, is, imm11)
		ilw_isw(a, u, lw >> 25 == 0x05, dest, it)
		window_end(a, win, lw, pc)
	case 0x08, 0x09: // IADDIU, ISUBIU
		if it == 0 {return}
		vi_get(a, u, .A, is)
		native.alu_imm(a, native.Alu.Add if lw >> 25 == 0x08 else native.Alu.Sub, .A, imm15)
		vi_put(a, u, it)
	// The flag reads see the flags four pairs late (program.odin), in
	// old_clip[2], old_status[2] and old_mac[2].
	case 0x10: // FCEQ
		native.imp_load(a, .A, vf, clip_in_at(a))
		native.alu_imm(a, .And, .A, 0xffffff)
		vi_test(a, u, 1, .Eq, imm24)
	case 0x11: // FCSET
		native.mov_imm(a, .A, imm24)
		native.imp_store(a, vf, .A, VU_CLIP)
	case 0x12: // FCAND
		native.imp_load(a, .A, vf, clip_in_at(a))
		native.alu_imm(a, .And, .A, imm24)
		vi_test(a, u, 1, .Ne, 0)
	case 0x13: // FCOR
		native.imp_load(a, .A, vf, clip_in_at(a))
		native.alu_imm(a, .Or, .A, imm24)
		native.alu_imm(a, .And, .A, 0xffffff)
		vi_test(a, u, 1, .Eq, 0xffffff)
	// Status the same, in old_status[2], sticky bits included: compiled code
	// keeps it exact there for every bit its unit's programs read
	// (reads_status), as FSEQ and FSOR read them all.
	case 0x14: // FSEQ
		if it == 0 {return}
		native.imp_load(a, .A, vf, VU_OLD[.Status] + 8)
		native.alu_imm(a, .And, .A, 0xfff)
		vi_test(a, u, it, .Eq, imm12)
	case 0x16: // FSAND
		if it == 0 {return}
		native.imp_load(a, .A, vf, VU_OLD[.Status] + 8)
		native.alu_imm(a, .And, .A, imm12)
		vi_put(a, u, it)
	case 0x17: // FSOR
		if it == 0 {return}
		native.imp_load(a, .A, vf, VU_OLD[.Status] + 8)
		native.alu_imm(a, .Or, .A, imm12)
		native.alu_imm(a, .And, .A, 0xfff)
		vi_test(a, u, it, .Eq, 0xfff)
	case 0x18: // FMEQ
		if it == 0 {return}
		native.imp_load(a, .A, vf, VU_OLD[.Mac] + 8)
		native.alu_imm(a, .And, .A, 0xffff)
		vi_get(a, u, .B, is)
		native.set_cond(a, .Eq, .A, .B)
		vi_put(a, u, it)
	case 0x1a, 0x1b: // FMAND, FMOR
		if it == 0 {return}
		native.imp_load(a, .A, vf, VU_OLD[.Mac] + 8)
		vi_get(a, u, .B, is)
		if lw >> 25 == 0x1a {
			native.alu(a, .And, .A, .B)
			vi_put(a, u, it)
		} else {
			native.alu(a, .Or, .A, .B)
			native.alu_imm(a, .And, .A, 0xffff)
			vi_test(a, u, it, .Eq, 0xffff)
		}
	case 0x1c: // FCGET
		if it == 0 {return}
		native.imp_load(a, .A, vf, clip_in_at(a))
		native.alu_imm(a, .And, .A, 0xfff)
		vi_put(a, u, it)
	case 0x40:
		if lw & 63 < 0x3c {
			switch lw & 63 {
			case 0x30, 0x31, 0x32, 0x34, 0x35: if int_op(a, u, lw) {return}
			}
			interp(a, u, lw, pc, slow, t)
			return
		}
		switch key {
		case 0x30, 0x31, 0x34 ..= 0x37, 0x3b, 0x3d, 0x7b: // MOVE, MR32, LQI-SQD, WAITQ, MFIR, WAITP
			if key != 0x7b && !op(a, u, lw, .None, pc = pc) {interp(a, u, lw, pc, slow, t)}
		case 0x38 ..= 0x3a: // DIV, SQRT, RSQRT: the pending Q lands first
			land_pending(a, u, true)
			div(a, u, lw, key, true, VU_Q_NEXT, false)
		case 0x3c: // MTIR
			if it == 0 {return}
			native.imp_load(a, .A, vf, vf_lane_at(a, fs, (lw >> 21) & 3))
			vi_put(a, u, it)
		case 0x3e, 0x3f: // ILWR, ISWR
			if dest == 0 || (key == 0x3e && it == 0) {return}
			win := quad_addr(a, u, is, 0)
			ilw_isw(a, u, key == 0x3f, dest, it)
			window_end(a, win, lw, pc)
		case 0x64: // MFP: no flags, clamped
			if ft == 0 || dest == 0 {return}
			land_pending(a, u, false)
			native.imp_load(a, .A, vf, VU_P)
			native.fclamp_gpr(a, .A, .C)
			vf_put_gpr(a, u, ft, dest)
		case 0x68, 0x69: // XTOP (VU1 only), XITOP: as emit_lower
			if u == .VU0 && key == 0x68 {
				interp(a, u, lw, pc, slow, t)
				return
			}
			if it == 0 {return}
			native.imp_load(a, .A, IMPORTS[u][Imp.Top if key == 0x68 else Imp.Itop])
			vi_put(a, u, it)
		case 0x6c: // XGKICK (VU1 only)
			if u == .VU0 {
				interp(a, u, lw, pc, slow, t)
				return
			}
			cycle_flush(a, u)
			vi_get(a, u, .A, is)
			if t != nil {t.same = {}} // the lanes stay: the kick writes no VF
			native.call(a, IMPORTS[u][.Xgkick], .A)
		case 0x70 ..= 0x76, 0x78 ..= 0x7a, 0x7c ..= 0x7e: // the EFU
			efu(a, u, lw, key)
		case: interp(a, u, lw, pc, slow, t)
		}
	case: interp(a, u, lw, pc, slow, t)
	}
}

// The upper op of pair p, as emit_pair's: inline when op lowers it, else a
// call of the interpreter's. Upper words with fn 0x30-0x3b, or special
// keys from 0x30, are not upper ops: op would take them for integer or
// lower ones. t's lanes as op's known; a call forgets all t knows.
@(private = "file")
micro_upper :: proc(a: ^native.Asm, u: Unit, p: Pair, slow: ^map[string]int, t: ^Track) {
	flags := p.flags // analyze's
	fn := p.uw & 63
	inline := fn < 0x30 || (fn >= 0x3c && ((p.uw >> 4) & 0x7c) | (p.uw & 3) < 0x30)
	if upper_reads_q(p.uw) {land_pending(a, u, true)}
	if inline && op(a, u, p.uw, flags, lanes(t), lazy = p.lazy) {return}
	forget(t)
	if a.wm.vex {a.wide_fail = true} // a batch calls no interpreter
	if fn & 0x3c != 0x3c {
		count_slow(slow, fmt.tprintf("upper %02x", fn))
	} else {
		count_slow(slow, fmt.tprintf("upper special %02x", ((p.uw >> 4) & 0x7c) | (p.uw & 3)))
	}
	native.mov_imm(a, .A, p.uw)
	native.call(a, IMPORTS[u][.Upper], .A)
}

// Pair p at pc, without its branch, as emit_pair orders its halves. Uses
// A, B, C, LD and V0-V4, and keeps T. t, when not nil, tracks what is
// known past it (Track), and due sets status I and D due from the FDIV
// unit after the flag shift, as emit_pair's.
@(private = "file")
micro_pair :: proc(a: ^native.Asm, u: Unit, p: Pair, pc: u32, slow: ^map[string]int, t: ^Track, due: bool) {
	vf, scratch := IMPORTS[u][.Vf], IMPORTS[u][.Scratch]
	// The flag shift, after a flag-reading lower and before the rest, as
	// emit_pair's: without the copies t knows are dead. The newest of each
	// flag the pair can write then differs from old[0] as far as t knows:
	// MAC and status from a MAC-writing upper, clip from CLIP or FCSET,
	// status from I and D due (set_due) or a DIV-family op (VU0's merge).
	// A call that writes any flag forgets t.
	shift :: proc(a: ^native.Asm, u: Unit, p: Pair, t: ^Track, due: bool) {
		vf := IMPORTS[u][.Vf]
		writes: bit_set[Flag]
		if upper_writes_mac(p.uw) {writes += {.Mac, .Status}}
		if p.uw & 0x7ff == 0x1ff {writes += {.Clip}} // CLIP
		if !p.ibit && p.lw >> 25 == 0x11 {writes += {.Clip}} // FCSET
		if !p.ibit && p.lw >> 25 == 0x40 && p.lw & 0x3c == 0x3c {
			switch ((p.lw >> 4) & 0x7c) | (p.lw & 3) {
			case 0x38 ..= 0x3a: writes += {.Status}
			}
		}
		if due {writes += {.Status}}
		for f in Flag {
			o := p.out[f]
			same := t.same[f] if t != nil else 0
			for k := 2; k >= 0; k -= 1 {
				if o & (2 << u32(k)) == 0 {continue}
				shift_copies += 1
				if same & (1 << u32(k)) != 0 {
					shift_elided += 1
					continue
				}
				native.imp_load(a, .A, vf, k == 0 ? VU_NOW[f] : VU_OLD[f] + 4 * u32(k - 1))
				native.imp_store(a, vf, .A, VU_OLD[f] + 4 * u32(k))
			}
			if t != nil {
				t.same[f] = same_after(same, o >> 1 & 7)
				if f in writes {t.same[f] &~= 1}
			}
		}
	}
	// vu.vu_land's I and D: merge q_flags into status if they are pending
	// and the cycle has reached VU_Q_FLAGS before Q's, and clear the bit.
	// The pair's Q waits (pair_mid) all at or below Q_FLAGS need no
	// cycle compare.
	set_due :: proc(a: ^native.Asm, u: Unit, due: bool) {
		if !due {return}
		vf := IMPORTS[u][.Vf]
		none := native.new_label(a)
		native.imp_load(a, .C, vf, VU_PEND)
		native.alu_imm(a, .And, .C, PEND_FLAGS)
		native.br_zero(a, .C, none)
		if pair_mid.q >> (Q_FLAGS + 1) != 0 {
			cycle_since(a, u, .A, .B, VU_Q_AT, Q_FLAGS)
			native.br_cmp_imm(a, .Lt, .A, 0, none)
		}
		pend_clear(a, u, PEND_FLAGS)
		native.imp_load(a, .A, vf, VU_Q_FLAGS)
		status_merge(a, u, .A)
		native.bind(a, none)
	}
	if p.mode != .Slow && p.mode != .Lower_First {
		shift(a, u, p, t, due)
		set_due(a, u, due)
	}
	if p.ibit { // the upper still reads the old I
		micro_upper(a, u, p, slow, t)
		native.mov_imm(a, .A, p.lw)
		native.imp_store(a, vf, .A, VU_I)
		return
	}
	if p.mode == .Slow {
		count_slow(slow, "pair")
		forget(t)
		cycle_flush(a, u)
		native.mov_imm(a, .A, p.uw)
		native.mov_imm(a, .B, p.lw)
		native.mov_imm(a, .C, pc)
		native.call(a, IMPORTS[u][.Pair], .A, .B, .C)
		return
	}
	switch p.mode {
	case .Serial:
		micro_upper(a, u, p, slow, t)
		if p.branch == .None {micro_lower(a, u, p.lw, pc, slow, t)}
	case .Lower_First:
		micro_lower(a, u, p.lw, pc, slow, t) // reads MAC or clip, writes only VI
		shift(a, u, p, t, due)
		set_due(a, u, due)
		micro_upper(a, u, p, slow, t)
	case .Hazard:
		// As vu_pair: the lower reads the upper's dest from before the
		// upper, and the upper's write stands over the lower's whole, when
		// the upper writes any field.
		ud := upper_dest(p.uw)
		native.vec_load(a, .V0, 16 * ud, vf)
		native.vec_store(a, SCR_SAVED, .V0, scratch)
		micro_upper(a, u, p, slow, t)
		native.vec_load(a, .V0, 16 * ud, vf)
		native.vec_store(a, SCR_RESULT, .V0, scratch)
		native.vec_load(a, .V0, SCR_SAVED, scratch)
		native.vec_store(a, 16 * ud, .V0, vf)
		micro_lower(a, u, p.lw, pc, slow, t)
		if (p.uw >> 21) & 15 != 0 {
			native.vec_load(a, .V0, SCR_RESULT, scratch)
			native.vec_store(a, 16 * ud, .V0, vf)
		}
		if t != nil && ud != 0 {t.lanes[ud] = 0} // either half's value
	case .Slow:
	}
}

// micro_pair with the Q and P waits around it, from those it starts with,
// w, as emit_wait_pair. Uses A besides, and keeps T.
@(private = "file")
micro_wait_pair :: proc(a: ^native.Asm, u: Unit, p: Pair, pc: u32, slow: ^map[string]int, t: ^Track, w: Waits) {
	vf := IMPORTS[u][.Vf]
	// The pair's cycle, as emit_wait_pair counts it, added later
	// (cycle_flush).
	if counted {cycle_pend += 1}
	slow_pair := p.mode == .Slow && !p.ibit
	mid, stalls := stall_waits(p, w)
	pair_mid = mid
	if !slow_pair && stalls &~ 1 != 0 {
		// The stall, as vu_before: vu_wait until Q's cycle, or until one
		// cycle before P's, while it is pending.
		skip := native.new_label(a)
		if stalls & (stalls - 1) == 0 {
			native.mov_imm(a, .A, u32(intrinsics.count_trailing_zeros(stalls)))
		} else {
			q := q_waits(p)
			native.imp_load(a, .C, vf, VU_PEND)
			native.alu_imm(a, .And, .C, PEND_Q if q else PEND_P)
			native.br_zero(a, .C, skip)
			// A = at - now (- 1 for P): the cycles to stall, if above 0.
			native.imp_load(a, .A, vf, VU_Q_AT if q else VU_P_AT)
			native.imp_load(a, .B, vf, VU_CYCLE)
			native.alu(a, .Sub, .A, .B)
			if n := cycle_pend + (0 if q else 1); n != 0 {native.alu_imm(a, .Sub, .A, n)}
			native.br_cmp_imm(a, .Le, .A, 0, skip)
		}
		if t != nil {t.same = {}} // vu_wait shifts every flag, the lanes stay
		native.call(a, IMPORTS[u][.Wait], .A)
		native.bind(a, skip)
	}
	if !slow_pair && p_issue(p) != 0 && has_p {
		// An EFU op lands the pending P before it starts its own, as
		// vu_before: the stall has left at most one cycle.
		none := native.new_label(a)
		native.imp_load(a, .C, vf, VU_PEND)
		native.alu_imm(a, .And, .C, PEND_P)
		native.br_zero(a, .C, none)
		native.imp_load(a, .A, vf, VU_P_NEXT)
		native.imp_store(a, vf, .A, VU_P)
		pend_clear(a, u, PEND_P)
		native.bind(a, none)
	}
	micro_pair(a, u, p, pc, slow, t, !slow_pair && q_due(p, w))
	if slow_pair {return}
	// An issue starts its value's wait, as vu.vu_q_issue and vu_p_issue
	// (div and efu have stored the value and I and D): it lands lat cycles
	// on. Nothing runs per pair after that: its readers land it.
	issue :: proc(a: ^native.Asm, u: Unit, at, bits, lat: u32) {
		vf := IMPORTS[u][.Vf]
		native.imp_load(a, .A, vf, VU_CYCLE)
		native.alu_imm(a, .Add, .A, cycle_pend + lat)
		native.imp_store(a, vf, .A, at)
		native.imp_load(a, .A, vf, VU_PEND)
		native.alu_imm(a, .Or, .A, bits)
		native.imp_store(a, vf, .A, VU_PEND)
	}
	if l := q_issue(p); l != 0 {issue(a, u, VU_Q_AT, PEND_Q | PEND_FLAGS, l)}
	if l := p_issue(p); l != 0 {issue(a, u, VU_P_AT, PEND_P, l)}
}

// T = whether branch lw is taken, as 0 or 1, or for JR and JALR its
// target; then the link register. As emit_branch: a delayed branch
// (delay_pairs) reads its VIs through vu.vi_branch, unless it is fixed
// (fix_branches): then it reads vi[it] from SCR_VI when saved[0], vi[is]
// from SCR_VI + 2 when saved[1], and the current value otherwise.
@(private = "file")
micro_branch :: proc(a: ^native.Asm, u: Unit, lw, pc, mask: u32, delayed: bool, saved: [2]bool) {
	it, is := (lw >> 16) & 15, (lw >> 11) & 15
	op := lw >> 25
	get := proc(a: ^native.Asm, u: Unit, r: native.Reg, n: u32, delayed, saved: bool, signed := false) {
		off := u32(0 if r == .A else 2)
		if delayed {
			native.imp_load(a, r, IMPORTS[u][.Scratch], off, .B16, signed)
		} else if saved {
			native.imp_load(a, r, IMPORTS[u][.Scratch], SCR_VI + off, .B16, signed)
		} else {
			vi_get(a, u, r, n, signed)
		}
	}
	if delayed && op >= 0x28 {
		native.mov_imm(a, .A, lw)
		native.mov_imm(a, .B, pc)
		// vu.vi_branch does integer work only (no rounding float op), so
		// MXCSR stays as the span sets it.
		native.call_no_float(a, IMPORTS[u][.Branch_Vi], .A, .B)
	}
	switch op {
	case 0x28, 0x29: // IBEQ, IBNE
		get(a, u, .A, it, delayed, saved[0])
		get(a, u, .B, is, delayed, saved[1])
		native.set_cond(a, native.Cond.Eq if lw >> 25 == 0x28 else native.Cond.Ne, .A, .B)
		native.mov(a, .T, .A)
	case 0x2c ..= 0x2f: // IBLTZ, IBGTZ, IBLEZ, IBGEZ
		CONDS := [4]native.Cond{.Lt, .Gt, .Le, .Ge}
		if delayed {
			native.imp_load(a, .A, IMPORTS[u][.Scratch], 2, .B16, true)
		} else if saved[1] {
			native.imp_load(a, .A, IMPORTS[u][.Scratch], SCR_VI + 2, .B16, true)
		} else {
			vi_get(a, u, .A, is, signed = true)
		}
		native.set_cond_imm(a, CONDS[(lw >> 25) - 0x2c], .A, 0)
		native.mov(a, .T, .A)
	case 0x24, 0x25: // JR, JALR
		vi_get(a, u, .A, is)
		native.alu_imm(a, .Shl, .A, 3)
		native.alu_imm(a, .And, .A, mask)
		native.mov(a, .T, .A)
	}
	if (lw >> 25 == 0x21 || lw >> 25 == 0x25) && it != 0 {
		native.mov_imm(a, .A, ((pc + 16) / 8) & 0xffff)
		vi_put(a, u, it)
	}
}

// Whether the lower op of pair p can write vi[it] or vi[is] (as the
// interpreter indexes, by the low 4 bits, vi[0] too): vih_entry's writers,
// the link of BAL and JALR, and XTOP and XITOP.
@(private = "file")
pair_writes_vi :: proc(p: Pair, it, is: u32) -> bool {
	if p.uw & (1 << 31) != 0 {return false} // I bit: the lower word is a float
	lw := p.lw
	hit :: proc(n, it, is: u32) -> bool {return n & 15 == it || n & 15 == is}
	if e := vih_entry(p.uw, lw); e & VIH_WRITE != 0 && hit(e >> 16, it, is) {return true}
	switch lw >> 25 {
	case 0x21, 0x25: return hit(lw >> 16, it, is) // BAL, JALR
	case 0x40:
		if lw & 0x3c == 0x3c {
			k := ((lw >> 4) & 0x7c) | (lw & 3)
			if k == 0x68 || k == 0x69 {return hit(lw >> 16, it, is)} // XTOP, XITOP
		}
	}
	return false
}

// Whether conditional branch i compares its VIs after its delay slot and
// jumps on the host flags (branch_on_flags) instead of holding the
// condition in T across the slot: when it reads them as they are (not
// through vu.vi_branch, nor fixed from SCR_VI) and the slot, compiled
// here, writes neither. On console a branch reads its VIs as they are at
// its own pair, so a slot that writes one keeps the T path.
@(private = "file")
on_flags :: proc(pairs: []Pair, ext: []bool, i: int, delayed: bool, saved: [2]bool) -> bool {
	p := pairs[i]
	switch p.lw >> 25 {
	case 0x28, 0x29, 0x2c ..= 0x2f:
	case: return false
	}
	if delayed || saved[0] || saved[1] {return false}
	if i + 1 >= len(pairs) || (ext != nil && !ext[i + 1]) {return false}
	it, is := (p.lw >> 16) & 15, (p.lw >> 11) & 15
	if p.lw >> 25 >= 0x2c {it = is} // IBLTZ and on read only is
	return !pair_writes_vi(pairs[i + 1], it, is)
}

// Go to not_taken unless branch lw (on_flags) is taken: a compare of its
// VIs and a jump on the flags, no setcc. Uses A and B.
@(private = "file")
branch_on_flags :: proc(a: ^native.Asm, u: Unit, lw: u32, not_taken: native.Label) {
	it, is := (lw >> 16) & 15, (lw >> 11) & 15
	switch op := lw >> 25; op {
	case 0x28, 0x29: // IBEQ, IBNE
		vi_get(a, u, .A, it)
		vi_get(a, u, .B, is)
		native.br_cmp(a, native.Cond.Ne if op == 0x28 else native.Cond.Eq, .A, .B, not_taken)
	case 0x2c ..= 0x2f: // IBLTZ, IBGTZ, IBLEZ, IBGEZ
		NOT_TAKEN := [4]native.Cond{.Ge, .Le, .Gt, .Lt}
		vi_get(a, u, .A, is, signed = true)
		native.br_cmp_imm(a, NOT_TAKEN[op - 0x2c], .A, 0, not_taken)
	case:
		panic("vu: branch_on_flags of a branch with no VI condition")
	}
}

// The constants a span reads most, held in registers where the target has
// them to spare (native.func_begin's consts): clamp's, in Jak's hottest VU
// spans about 2 in 3 of their 16-byte loads from the state, and those spans
// make one call for each 7 to 67 such loads, so every span holds them.
@(private = "file", rodata)
SPAN_CONSTS := [4]u32{VU_MAX, VU_SIGN, VU_NORM, VU_ABS}

// Whether a span of pairs (those ext marks) runs in round toward zero
// (native.func_begin's round_zero): on x86-64 only, where its adds and
// multiplies are then addps and mulps of the cut operands (ps2_add,
// ps2_mul), when they outnumber the ops that need the host's rounding
// back, each an MXCSR load either side (near_begin: the EFU; XGKICK's
// call), 5 to 1. ITOF is not one: it loads MXCSR only for a dest lane
// outside -2^24 ..< 2^24 (op), about 1 lane in 50 in Jak and SO3. DIV,
// SQRT and RSQRT round by integer ops there (float_div_rn), with no MXCSR
// load. Since an RZ add or mul dropped its result clamp and takes a 4-op
// operand clamp, the break-even sits below the 8 to 1 it once was: in Jak,
// its VU1 spans 56, 169 and 57, at 6.9, 5.8 and 7.6 to 1 and nearly every
// near op alone, ran about 0.7 ms a frame faster forced to RZ.
@(private = "file")
round_zero_span :: proc(arch: native.Arch, pairs: []Pair, ext: []bool) -> bool {
	if arch != .X64_SysV && arch != .X64_Win {return false}
	add_mul, near := 0, 0
	for p, i in pairs {
		if ext != nil && !ext[i] {continue}
		fn := p.uw & 63
		key := fn < 0x3c ? fn : ((p.uw >> 4) & 0x7c) | (p.uw & 3)
		if fn < 0x30 || (fn >= 0x3c && key < 0x30) {
			switch key {
			case 0x00 ..= 0x0f, 0x18 ..= 0x1c, 0x1e, 0x20 ..= 0x2a, 0x2c ..= 0x2e: add_mul += 1 // ADD SUB MADD MSUB MUL OPMULA OPMSUB, all forms
			}
		}
		if p.ibit || p.lw >> 25 != 0x40 || p.lw & 63 < 0x3c {continue}
		switch ((p.lw >> 4) & 0x7c) | (p.lw & 3) {
		case 0x6c, 0x70 ..= 0x7a, 0x7c ..= 0x7e: near += 1
		}
	}
	return add_mul > 0 && add_mul >= 5 * near
}

// The keys outlive the temp allocator, which each program frees.
@(private = "file")
count_slow :: proc(slow: ^map[string]int, key: string) {
	if slow == nil {return}
	if key not_in slow {slow[strings.clone(key)] = 0}
	slow[key] += 1
}

// ---------------------------------------------------------------- batches

// Two laps of a counted VU1 loop run as one on x86-64 AVX2 (card 188): a
// conditional branch back to the loop's first pair whose laps hand on only
// VIs that each lap moves by a constant (inductions), and whose memory
// work a check before the commit proves lap 1's loads from lap 0's stores
// apart. The upper ops run both laps at once, a 256-bit register's halves
// (native.Wide_Mode); the lower ops one lap after the other, on each lap's
// copy of the VIs; stores wait in the batch's area (Vu.wide) until the
// checks pass, then run in program order, lap 0's first. Any check that
// fails, or a count that would end the loop inside the batch, runs the
// laps one at a time as before: the batch commits nothing until then.
//
// Why a loop is not batched, as counted in wide_refused.
@(private)
Wide_Refuse :: enum u8 {
	None,
	Pair, // a loop that is not one: no pair after its delay slot
	Ext, // a pair outside the captured image
	E_Bit, // an E bit, or a branch whose next pair leaves the program (leave_pair)
	Inner_Branch, // a branch inside the loop
	Mode, // a pair not run upper then lower (Mode.Serial)
	Flag_Old, // a pair after which a flag's older value than old_<flag>[0] can be seen (Pair.out)
	Flag_Read, // a pair that reads a flag (Pair.reads)
	Waits, // a pair that starts or waits on Q or P, or can stall
	Lap, // a loop that waits for the EE (Pair.lap)
	Fixed, // a pair in a branch fixed at compile time (fix_branches)
	Upper, // an upper op outside the batch's forms (Q, CLIP, integer ops)
	Lower, // a lower op outside them (XGKICK, the FDIV and EFU units, ...)
	Vi0, // a write of vi0
	Vf0, // a write of vf0
	Store_Load, // a load after a store in one lap
	Vf_Carried, // a lap reads a VF field an earlier lap wrote
	Vi_Carried, // a lap reads a VI an earlier lap wrote, not as an induction
	I_First, // an upper reads I before the lap's I bit sets it
	Count, // a branch VI is no induction of an entry VI, or both are constant
	Delayed, // the branch reads its VI through the VI delay
	Vih, // a pair enters itself into Vu.vih
	Raw, // lap 1 loads a quadword lap 0 always stores
	Range, // a load base's offsets span all of data memory
	Checks, // more load bases to check than WIDE_BASES
	Stores, // more stores than WIDE_STORES, or not those planned
	Emit, // an op with no form in a batch (Asm.wide_fail)
	Paths, // wide2_plan: a window too long, too many paths, or a branch leaving it
	Clip, // wide2_plan: a clip read too near the head, or not one CLIP last on each path
	Class, // wide2_plan: a comp with A and B writers, or B reads it cannot see
	Shift, // wide2_plan: a shifted comp or hoisted field read where the batch moved it
	Region, // wide2_plan: a region op the passes cannot order
}

// A VI's value as an entry VI plus a constant, mod 2^16: reg 0-15 the
// entry value of that VI, WIDE_CONST none (c alone), WIDE_UNKNOWN unknown.
@(private)
Wide_Sym :: struct {
	reg: i8,
	c:   i16,
}

@(private)
WIDE_CONST, WIDE_UNKNOWN :: 16, -1

// The VIs of a lap as the planner follows it: each one's value, those
// written (bit r) and those read before the lap wrote them (carried), and
// each one's writes so far (ver), which tells one base value from another.
@(private)
Wide_Vi :: struct {
	sym:     [16]Wide_Sym,
	written: u16,
	carried: u16,
	ver:     [16]u8,
}

@(private)
wide_vi_read :: proc(v: ^Wide_Vi, reg: u32) -> Wide_Sym {
	r := reg & 15
	if r == 0 {return {WIDE_CONST, 0}}
	if v.written & (1 << r) == 0 {v.carried |= 1 << r}
	return v.sym[r]
}

@(private)
wide_vi_write :: proc(v: ^Wide_Vi, reg: u32, s: Wide_Sym) {
	r := reg & 15
	v.written |= 1 << r
	v.ver[r] += 1
	v.sym[r] = s
}

// s plus c; unknown stays unknown.
@(private)
wide_add :: proc(s: Wide_Sym, c: i32) -> Wide_Sym {
	if s.reg == WIDE_UNKNOWN {return s}
	return {s.reg, i16(i32(s.c) + c)}
}

// The VF fields a half reads, lanes per field (16 n from vf: the VF
// registers, ACC at 34), the one it writes and its lanes, and whether it
// reads I.
@(private)
Wide_Rw :: struct {
	reads: [36]u8,
	write: u32, // 0xff none
	lanes: u8,
	i:     bool,
	// Full mode only (wide2_plan): Q and clip as read and written.
	q_read, q_write, clip_read, clip_write: bool,
}

@(private)
WIDE_ACC :: 34

// A write of lanes of field r: a merge (lanes not all) reads the rest,
// unless merge is false (wide2_plan: each lane keeps its own rest, and
// a later reader of the rest is checked as a reader of that comp).
@(private)
wide_write :: proc(rw: ^Wide_Rw, r, lanes: u32, merge := true) {
	if lanes == 0 {return}
	rw.write, rw.lanes = r, u8(lanes)
	if merge && lanes != 15 {rw.reads[r] |= u8(~lanes & 15)}
}

// What upper op uw reads and writes, or why a batch cannot run it.
// With full (wide2_plan) the Q forms read Q and CLIP reads fs.xyz and
// ft.w into clip.
@(private)
wide_upper :: proc(uw: u32, full := false) -> (rw: Wide_Rw, why: Wide_Refuse) {
	rw.write = 0xff
	dest, ft, fs, fd, bc := (uw >> 21) & 15, (uw >> 16) & 31, (uw >> 11) & 31, (uw >> 6) & 31, uw & 3
	fn := uw & 63
	special := fn >= 0x3c
	key := ((uw >> 4) & 0x7c) | bc if special else fn
	q := upper_reads_q(uw)
	if (!special && fn >= 0x30) || (special && key >= 0x30) || (q && !full) {return rw, .Upper}
	switch {
	case special && key == 0x2f: return // NOP
	case full && special && key == 0x1f: // CLIP
		rw.reads[fs] |= 0xe
		rw.reads[ft] |= 1
		rw.clip_read, rw.clip_write = true, true
		return
	case special && (key == 0x1f || key == 0x2b): return rw, .Upper // CLIP
	case special && ((key >= 0x10 && key <= 0x17) || key == 0x1d): // ITOF, FTOI, ABS
		rw.reads[fs] |= u8(dest)
		if ft != 0 {wide_write(&rw, ft, dest, !full)}
		return
	}
	op := key == 0x2e // OPMULA, OPMSUB
	lanes := u32(0xe) if op else dest
	rw.reads[fs] |= u8(15 if op else dest)
	switch {
	case q: rw.q_read = true
	case key <= 0x1b: rw.reads[ft] |= u8(8 >> bc) // the bc forms
	case key == 0x1d || key == 0x1e || key == 0x1f || key == 0x22 || key == 0x23 || key == 0x26 || key == 0x27: rw.i = true // the I forms
	case: rw.reads[ft] |= u8(15 if op else dest)
	}
	switch key {
	case 0x08 ..= 0x0f, 0x21, 0x23, 0x25, 0x27, 0x29, 0x2d: rw.reads[WIDE_ACC] |= u8(dest)
	case 0x2e: if !special {rw.reads[WIDE_ACC] |= 15}
	}
	to := WIDE_ACC if special else fd
	if to == 0 && lanes != 0 {return rw, .Vf0}
	wide_write(&rw, to, lanes, !full)
	return
}

// The kinds of data memory access a batch's lower op makes.
@(private)
Wide_Kind :: enum u8 {None, Load, Vec, Isw}

// A lower op's access: the base VI, its version (Wide_Vi.ver) and value,
// the quadword offset, and the dest lanes.
@(private)
Wide_Mem :: struct {
	kind: Wide_Kind,
	base: u8,
	ver:  u8,
	at:   Wide_Sym, // the base's value
	off:  i32,
	dest: u8,
}

// What lower op lw reads and writes, with its VIs followed in v, or why a
// batch cannot run it. As micro_lower and lq_sq skip ops. With full
// (wide2_plan) also DIV, SQRT, RSQRT, WAITQ, MFIR and the FC ops but FCSET.
@(private)
wide_lower :: proc(lw: u32, v: ^Wide_Vi, full := false) -> (rw: Wide_Rw, mem: Wide_Mem, why: Wide_Refuse) {
	rw.write = 0xff
	dest := (lw >> 21) & 15
	ft, fs, fd := (lw >> 16) & 31, (lw >> 11) & 31, (lw >> 6) & 31
	it, is := ft & 15, fs & 15
	imm11 := i32(lw << 21) >> 21
	key := ((lw >> 4) & 0x7c) | (lw & 3)
	access :: proc(v: ^Wide_Vi, kind: Wide_Kind, base: u32, off: i32, dest: u32) -> Wide_Mem {
		ver := v.ver[base & 15]
		return {kind, u8(base & 15), ver, wide_vi_read(v, base), off, u8(dest)}
	}
	vi_write :: proc(v: ^Wide_Vi, r: u32, s: Wide_Sym) -> Wide_Refuse {
		if r & 15 == 0 {return .Vi0}
		wide_vi_write(v, r, s)
		return .None
	}
	switch lw >> 25 {
	case 0x10, 0x12, 0x13, 0x1c: // FCEQ, FCAND, FCOR, FCGET
		if !full {return rw, {}, .Lower}
		rw.clip_read = true
		r := it if lw >> 25 == 0x1c else 1
		if r != 0 {why = vi_write(v, r, {WIDE_UNKNOWN, 0})}
		return
	case 0x00: // LQ
		if ft == 0 || dest == 0 {return}
		mem = access(v, .Load, is, imm11, dest)
		wide_write(&rw, ft, dest, !full)
	case 0x01: // SQ
		if dest == 0 {return}
		rw.reads[fs] |= u8(dest)
		mem = access(v, .Vec, it, imm11, dest)
	case 0x04: // ILW
		if dest == 0 || it == 0 {return}
		mem = access(v, .Load, is, imm11, dest)
		why = vi_write(v, it, {WIDE_UNKNOWN, 0})
	case 0x05: // ISW
		if dest == 0 {return}
		mem = access(v, .Isw, is, imm11, dest)
		wide_vi_read(v, it)
	case 0x08, 0x09: // IADDIU, ISUBIU
		if it == 0 {return}
		imm15 := i32(((lw >> 10) & 0x7800) | (lw & 0x7ff))
		why = vi_write(v, it, wide_add(wide_vi_read(v, is), imm15 if lw >> 25 == 0x08 else -imm15))
	case 0x40:
		if lw & 63 < 0x3c {
			switch lw & 63 {
			case 0x32: // IADDI
				if ft == 0 {return}
				why = vi_write(v, ft, wide_add(wide_vi_read(v, fs), i32(fd << 27) >> 27))
			case 0x30, 0x31, 0x34, 0x35: // IADD, ISUB, IAND, IOR
				if fd == 0 {return}
				x, y := wide_vi_read(v, fs), wide_vi_read(v, ft)
				s := Wide_Sym{WIDE_UNKNOWN, 0}
				switch {
				case lw & 63 == 0x30 && y.reg == WIDE_CONST: s = wide_add(x, i32(y.c))
				case lw & 63 == 0x30 && x.reg == WIDE_CONST: s = wide_add(y, i32(x.c))
				case lw & 63 == 0x31 && y.reg == WIDE_CONST: s = wide_add(x, -i32(y.c))
				case lw & 63 == 0x31 && x.reg == y.reg && x.reg != WIDE_UNKNOWN: s = {WIDE_CONST, x.c - y.c}
				}
				why = vi_write(v, fd, s)
			case: why = .Lower
			}
			return
		}
		switch {
		case full && key >= 0x38 && key <= 0x3a: // DIV, SQRT, RSQRT
			fsf, ftf := (lw >> 21) & 3, (lw >> 23) & 3
			if key != 0x39 {rw.reads[fs] |= u8(8 >> fsf)}
			rw.reads[ft] |= u8(8 >> ftf)
			rw.q_write = true
			return
		case full && key == 0x3b: return // WAITQ
		case full && key == 0x3d: // MFIR
			wide_vi_read(v, is)
			if ft != 0 {wide_write(&rw, ft, dest, !full)}
			return
		}
		switch key {
		case 0x30, 0x31: // MOVE, MR32
			if ft == 0 {return}
			rw.reads[fs] |= u8(15 if key == 0x31 else dest)
			wide_write(&rw, ft, dest, !full)
		case 0x34 ..= 0x37: // LQI, SQI, LQD, SQD
			store := key & 1 != 0
			r := (ft if store else fs) & 15
			down := key >= 0x36
			if down && r == 0 {return rw, {}, .Lower}
			ver := v.ver[r]
			s := wide_vi_read(v, r)
			if !store && ft != 0 && dest != 0 {
				mem = {.Load, u8(r), ver, s, -1 if down else 0, u8(dest)}
				wide_write(&rw, ft, dest, !full)
			} else if store && dest != 0 {
				mem = {.Vec, u8(r), ver, s, -1 if down else 0, u8(dest)}
				rw.reads[fs] |= u8(dest)
			}
			if r != 0 {wide_vi_write(v, r, wide_add(s, -1 if down else 1))}
		case 0x3c: // MTIR
			if it == 0 {return}
			rw.reads[fs] |= u8(8 >> ((lw >> 21) & 3))
			why = vi_write(v, it, {WIDE_UNKNOWN, 0})
		case 0x3e: // ILWR
			if dest == 0 || it == 0 {return}
			mem = access(v, .Load, is, 0, dest)
			why = vi_write(v, it, {WIDE_UNKNOWN, 0})
		case 0x3f: // ISWR
			if dest == 0 {return}
			mem = access(v, .Isw, is, 0, dest)
			wide_vi_read(v, it)
		case: why = .Lower
		}
	case: why = .Lower
	}
	return
}

// A store of lap 0, as the commit replays it: kind Vec or Isw, its dest
// lanes and its quadword's value.
@(private = "file")
Wide_Store :: struct {
	kind: Wide_Kind,
	dest: u8,
	at:   Wide_Sym,
}

// The loads of lap 1 from one base value (a VI between two writes):
// offsets lo to hi, the base's value, the pair of the first, where lap 1
// keeps the base for the checks (slot, -1 none).
@(private = "file")
Wide_Group :: struct {
	base, ver: u8,
	at:        Wide_Sym,
	lo, hi:    i32,
	pair:      int,
	slot:      i8,
}

// A loop a batch runs: pairs head to br (the branch) and br's delay slot;
// the fields the laps write (remap, as native.Wide_Mode's); the branch's
// VI, q, at q's entry value plus c0; each VI's step a lap (delta);
// whether a lap sets I, and whether a jump to head clears Vu.vih; flags:
// whether an upper op computes flags. checks: the store and group pairs
// tested at run time.
@(private = "file")
Wide_Plan :: struct {
	head, br:  int,
	remap:     u64,
	op:        u32,
	cond:      [2]Wide_Sym,
	delta:     [16]i16,
	has_i:     bool,
	vih_clear: bool,
	flags:     bool,
	stores:    [dynamic]Wide_Store,
	groups:    [dynamic]Wide_Group,
	checks:    [dynamic][2]int,
}

// The plan for the loop from pair head to the conditional VI branch at
// br (IBEQ, IBNE, IBLTZ, IBGTZ, IBLEZ or IBGEZ), or why it
// cannot be batched. In the temp allocator.
@(private = "file")
wide_plan :: proc(pairs: []Pair, ext: []bool, head, br: int, delayed, enter: []bool, fix: []Fix) -> (pl: Wide_Plan, why: Wide_Refuse) {
	if br + 1 >= len(pairs) || head > br || pairs[br].ibit {return pl, .Pair}
	switch pairs[br].lw >> 25 {
	case 0x28, 0x29, 0x2c ..= 0x2f:
	case: return pl, .Pair
	}
	if delayed[br] {return pl, .Delayed}
	pl.head, pl.br = head, br
	pl.vih_clear = delayed[head] || enter[head]
	ever: [36]u8
	// Each pair as a batch can run it, and the fields the laps write.
	for k in head ..= br + 1 {
		p := pairs[k]
		if ext != nil && !ext[k] {return pl, .Ext}
		if p.ebit || leave_pair(pairs, k) {return pl, .E_Bit}
		if p.mode != .Serial {return pl, .Mode}
		if p.lap != .None {return pl, .Lap}
		if fix[k] != {} {return pl, .Fixed}
		if p.stall || q_waits(p) || p_waits(p) || q_issue(p) != 0 || p_issue(p) != 0 || p.waits != WAITS_NONE {return pl, .Waits}
		for f in Flag {if p.reads[f] != 0 {return pl, .Flag_Read}}
		for f in Flag {if p.out[f] & ~(DEPTH_NOW | 2) != 0 {return pl, .Flag_Old}}
		if p.flags != .None {pl.flags = true}
		if !p.ibit && p.branch != .None && k != br {return pl, .Inner_Branch}
		if enter[k] {return pl, .Vih}
		ur := wide_upper(p.uw) or_return
		if ur.write != 0xff {ever[ur.write] |= ur.lanes}
		if p.ibit {pl.has_i = true}
		if p.ibit || k == br {continue}
		v: Wide_Vi
		lr, _ := wide_lower(p.lw, &v) or_return
		if lr.write != 0xff {ever[lr.write] |= lr.lanes}
	}
	for m, n in ever {if m != 0 {pl.remap |= 1 << u64(n)}}
	// Lap 0: what each half reads against what the lap has written.
	reads :: proc(rw: Wide_Rw, w, ever: ^[36]u8) -> bool {
		for m, n in rw.reads {if m & ~w[n] & ever[n] != 0 {return false}}
		if rw.write != 0xff {w[rw.write] |= rw.lanes}
		return true
	}
	v: Wide_Vi
	for r in 1 ..< 16 {v.sym[r] = {i8(r), 0}}
	w: [36]u8
	i_set, stored := false, false
	for k in head ..= br + 1 {
		p := pairs[k]
		ur, _ := wide_upper(p.uw)
		if ur.i && !i_set {return pl, .I_First}
		if !reads(ur, &w, &ever) {return pl, .Vf_Carried}
		if p.ibit {
			i_set = true
			continue
		}
		if k == br {
			// Operand 0 is is, operand 1 it (IBEQ and IBNE only).
			pl.op = p.lw >> 25
			pl.cond = {wide_vi_read(&v, (p.lw >> 11) & 15), {WIDE_CONST, 0}}
			if pl.op <= 0x29 {pl.cond[1] = wide_vi_read(&v, (p.lw >> 16) & 15)}
			for s in pl.cond {if s.reg < 1 || s.reg > WIDE_CONST {return pl, .Count}}
			if pl.op <= 0x29 && pl.cond[0].reg == WIDE_CONST && pl.cond[1].reg == WIDE_CONST {return pl, .Count}
			if pl.op > 0x29 && pl.cond[0].reg == WIDE_CONST {return pl, .Count}
			continue
		}
		lr, mem, _ := wide_lower(p.lw, &v)
		if !reads(lr, &w, &ever) {return pl, .Vf_Carried}
		switch mem.kind {
		case .None:
		case .Load: if stored {return pl, .Store_Load}
		case .Vec, .Isw:
			stored = true
			append(&pl.stores, Wide_Store{mem.kind, mem.dest, wide_add(mem.at, mem.off)})
		}
	}
	if len(pl.stores) > WIDE_STORES {return pl, .Stores}
	// The VIs a lap hands on: inductions only.
	start: [16]Wide_Sym
	for r in 1 ..< 16 {
		s := v.sym[r]
		switch {
		case s.reg == i8(r): pl.delta[r], start[r] = s.c, {i8(r), s.c}
		case v.carried & (1 << u32(r)) != 0: return pl, .Vi_Carried
		case: start[r] = {WIDE_UNKNOWN, 0}
		}
	}
	// Lap 1's loads, grouped by base value.
	v1 := Wide_Vi{sym = start, written = 0xffff}
	for k in head ..= br + 1 {
		p := pairs[k]
		if p.ibit || k == br {continue}
		_, mem, _ := wide_lower(p.lw, &v1)
		if mem.kind != .Load {continue}
		found := false
		for &g in pl.groups {
			if g.base != mem.base || g.ver != mem.ver {continue}
			g.lo, g.hi = min(g.lo, mem.off), max(g.hi, mem.off)
			found = true
		}
		if !found {append(&pl.groups, Wide_Group{mem.base, mem.ver, mem.at, mem.off, mem.off, k, -1})}
	}
	// Each group against each store of lap 0: apart at compile time, the
	// same quadword always, or a check at run time.
	slots := 0
	for &g, gi in pl.groups {
		if g.hi - g.lo >= 1023 {return pl, .Range}
		for s, j in pl.stores {
			if s.at.reg != WIDE_UNKNOWN && s.at.reg == g.at.reg {
				if (i32(s.at.c) - i32(g.at.c) - g.lo) & 0x3ff <= g.hi - g.lo {return pl, .Raw}
				continue
			}
			if g.slot < 0 {
				if slots >= WIDE_BASES {return pl, .Checks}
				g.slot = i8(slots)
				slots += 1
			}
			append(&pl.checks, [2]int{j, gi})
		}
	}
	return pl, .None
}

// What the batches of the programs being compiled came to: the loops
// batched and refused, and the checks and their bytes of code.
@(private = "file")
wide_refused: [Wide_Refuse]int
@(private = "file")
wide_batched, wide_checks, wide_check_bytes: int
@(private = "file")
wide2_refused: [Wide_Refuse]int
@(private = "file")
wide2_planned, wide2_batched: int
@(private = "file")
wide2_last: Wide_Refuse

// The loops wide2_plan planned so far, those wide2_emit batched, and why
// wide2_plan last refused one.
wide2_count :: proc() -> (planned, batched: int, last: string) {
	return wide2_planned, wide2_batched, fmt.tprint(wide2_last)
}

// The loops batched since native_programs last began, for tests/vu.
wide_count :: proc() -> int {return wide_batched}

// One more batch tried (at 0) or committed (at 4), at W_RUN.
@(private = "file")
wide_tally :: proc(a: ^native.Asm, u: Unit, at: u32) {
	vf := IMPORTS[u][.Vf]
	native.imp_load(a, .A, vf, VU_WIDE + W_RUN + at)
	native.alu_imm(a, .Add, .A, 1)
	native.imp_store(a, vf, .A, VU_WIDE + W_RUN + at)
}

// The batch of plan pl at its loop's first pair, its label head bound
// just before: two laps, or straight on to the pairs one lap at a time.
// Cut back to nothing when an op has no batch form.
@(private = "file")
wide_emit :: proc(a: ^native.Asm, u: Unit, pl: Wide_Plan, pairs: []Pair, head: native.Label) {
	vf, mem, budget := IMPORTS[u][.Vf], IMPORTS[u][.Mem], IMPORTS[u][.Run_Budget]
	m := native.mark(a)
	pend := cycle_pend
	serial := native.new_label(a)
	wide_tally(a, u, 0)
	// Both laps take the branch, nothing waits on a kick, vi0 is 0 and the
	// budget covers both jumps.
	if kick_timed {
		native.imp_load(a, .A, vf, VU_KICK)
		native.br_zero(a, .A, serial, nonzero = true)
	}
	vi_get(a, u, .A, 0)
	native.br_zero(a, .A, serial, nonzero = true)
	native.imp_load(a, .A, budget)
	native.br_cmp_imm(a, .Lt, .A, 3, serial)
	// Lap k's branch operand: its entry VI moved on by k laps, or a constant,
	// shifted up 16 so a 32-bit test sees the 16-bit VI.
	operand :: proc(a: ^native.Asm, u: Unit, r: native.Reg, delta: [16]i16, s: Wide_Sym, k: i32) {
		if s.reg == WIDE_CONST {
			native.mov_imm(a, r, u32(s.c) << 16)
			return
		}
		vi_get(a, u, r, u32(s.reg))
		if c := i32(s.c) + k * i32(delta[s.reg]); c != 0 {native.alu_imm(a, .Add, r, u32(c))}
		native.alu_imm(a, .Shl, r, 16)
	}
	// Both laps branch back: the lap that leaves the loop runs serially.
	NOT_TAKEN := [4]native.Cond{.Ge, .Le, .Gt, .Lt} // IBLTZ, IBGTZ, IBLEZ, IBGEZ
	for k in i32(0) ..< 2 {
		operand(a, u, .A, pl.delta, pl.cond[0], k)
		if pl.op <= 0x29 {
			operand(a, u, .B, pl.delta, pl.cond[1], k)
			native.alu(a, .Sub, .A, .B)
			native.br_zero(a, .A, serial, nonzero = pl.op == 0x28)
		} else {
			native.br_cmp_imm(a, NOT_TAKEN[pl.op - 0x2c], .A, 0, serial)
		}
	}
	// Each lap's VIs, lap 1's moved on by a lap, and the fields both write.
	native.vec_load(a, .V0, VU_VI, vf)
	native.vec_load(a, .V1, VU_VI + 16, vf)
	for lane in u32(0) ..< 2 {
		native.vec_store(a, VU_WIDE + W_SH + 32 * lane, .V0, vf)
		native.vec_store(a, VU_WIDE + W_SH + 32 * lane + 16, .V1, vf)
	}
	for d, r in pl.delta {
		if d == 0 {continue}
		native.imp_load(a, .A, vf, VU_WIDE + W_SH + 32 + 2 * u32(r), .B16)
		native.alu_imm(a, .Add, .A, u32(i32(d)))
		native.imp_store(a, vf, .A, VU_WIDE + W_SH + 32 + 2 * u32(r), .B16)
	}
	for n in u32(0) ..< 36 {
		if pl.remap & (1 << u64(n)) == 0 {continue}
		native.vec_load(a, .V0, 16 * n, vf)
		native.vec_store(a, VU_WIDE + 32 * n, .V0, vf)
		native.vec_store(a, VU_WIDE + 32 * n + 16, .V0, vf)
	}
	if pl.flags {
		native.imp_load(a, .A, vf, VU_STATUS)
		native.imp_store(a, vf, .A, VU_WIDE + W_FL)
		native.imp_load(a, .A, vf, VU_MAC)
		native.imp_store(a, vf, .A, VU_WIDE + W_FL + 4)
	}
	// The laps: each upper both at once, each lower lap 0's then lap 1's.
	a.wm = {vex = true, ymm = true, lane = -1, remap = pl.remap, wide = VU_WIDE}
	wide_stores = {}
	native.wide_begin(a)
	for k in pl.head ..= pl.br + 1 {
		p := pairs[k]
		a.wm.ymm, a.wm.lane = true, -1
		micro_upper(a, u, p, nil, nil)
		if p.ibit { // the upper still reads the old I
			native.mov_imm(a, .A, p.lw)
			native.imp_store(a, vf, .A, i_at(a))
			continue
		}
		if k == pl.br {continue}
		a.wm.ymm = false
		for lane in i8(0) ..< 2 {
			a.wm.lane = lane
			if lane == 1 {
				for g in pl.groups {
					if g.pair != k || g.slot < 0 {continue}
					vi_get(a, u, .A, u32(g.base))
					native.imp_store(a, vf, .A, VU_WIDE + W_CK + 2 * u32(g.slot), .B16)
				}
			}
			micro_lower(a, u, p.lw, u32(k) * 8, nil, nil)
		}
	}
	a.wm.ymm, a.wm.lane = true, -1
	native.wide_end(a)
	cycle_pend = pend // the laps count their pairs below, as two jumps
	why := Wide_Refuse.None
	switch {
	case a.wide_fail: why = .Emit
	case wide_stores[0] != u32(len(pl.stores)) || wide_stores[1] != u32(len(pl.stores)): why = .Stores
	}
	a.wm = {}
	if why != .None {
		native.cut(a, m)
		wide_refused[why] += 1
		return
	}
	// The checks: no store of lap 0 to a quadword lap 1 loaded.
	at := len(a.code)
	for c in pl.checks {
		g := pl.groups[c[1]]
		native.imp_load(a, .A, vf, VU_WIDE + W_Q + 64 * u32(c[0]) + 16)
		native.alu_imm(a, .Shr, .A, 4)
		native.imp_load(a, .B, vf, VU_WIDE + W_CK + 2 * u32(g.slot), .B16)
		native.alu(a, .Sub, .A, .B)
		if g.lo != 0 {native.alu_imm(a, .Sub, .A, u32(g.lo))}
		native.alu_imm(a, .And, .A, 0x3ff)
		native.br_cmp_imm(a, .Ltu, .A, u32(g.hi - g.lo + 1), serial)
	}
	wide_checks += len(pl.checks)
	wide_check_bytes += len(a.code) - at
	wide_tally(a, u, 4)
	// The commit: lap 1's fields, VIs and I, then the stores in order.
	for n in u32(0) ..< 36 {
		if pl.remap & (1 << u64(n)) == 0 {continue}
		native.vec_load(a, .V0, VU_WIDE + 32 * n + 16, vf)
		native.vec_store(a, 16 * n, .V0, vf)
	}
	native.vec_load(a, .V0, VU_WIDE + W_SH + 32, vf)
	native.vec_load(a, .V1, VU_WIDE + W_SH + 48, vf)
	native.vec_store(a, VU_VI, .V0, vf)
	native.vec_store(a, VU_VI + 16, .V1, vf)
	if pl.has_i {
		native.imp_load(a, .A, vf, VU_WIDE + W_I)
		native.imp_store(a, vf, .A, VU_I)
	}
	if pl.flags {
		native.imp_load(a, .A, vf, VU_WIDE + W_FL)
		native.imp_store(a, vf, .A, VU_STATUS)
		native.imp_load(a, .A, vf, VU_WIDE + W_FL + 4)
		native.imp_store(a, vf, .A, VU_MAC)
		if lazy_flags {
			native.mov_imm(a, .A, 0)
			native.imp_store(a, vf, .A, VU_MAC_LAZY)
		}
	}
	for lane in u32(0) ..< 2 {
		for s, j in pl.stores {
			slot := VU_WIDE + W_Q + 32 * (2 * u32(j) + lane)
			native.imp_load(a, .A, vf, slot + 16)
			if s.kind == .Isw {
				native.imp_load(a, .B, vf, slot)
				isw_put(a, u, u32(s.dest))
				continue
			}
			native.vec_load(a, .V0, slot, vf)
			if s.dest != 15 {
				native.vec_ldst_at(a, .V1, mem, false)
				merge_dest(a, u32(s.dest))
			}
			native.vec_ldst_at(a, .V0, mem, true)
		}
	}
	// The two jumps back, as the branch takes them.
	if pl.vih_clear {
		native.mov_imm(a, .A, 0)
		for off in u32(0) ..< 4 {native.imp_store(a, vf, .A, VU_VIH + 4 * off)}
	}
	if counted {cycle_add(a, u, 2 * i64(pl.br + 2 - pl.head))}
	native.imp_load(a, .A, budget)
	native.alu_imm(a, .Sub, .A, 2)
	native.imp_store(a, budget, .A)
	native.jmp(a, head)
	native.bind(a, serial)
	wide_batched += 1
}

// Lower lw with its imm11 (LQ, SQ, ILW, ISW) moved by d, or false when the
// sum leaves imm11's range.
@(private = "file")
wide2_imm :: proc(lw: u32, d: i32) -> (u32, bool) {
	n := (i32(lw << 21) >> 21) + d
	if n < -1024 || n > 1023 {return lw, false}
	return (lw & ~u32(0x7ff)) | (u32(n) & 0x7ff), true
}

// The width-2 batch of plan pl (wide2_plan) at the loop's head label:
// laps n and n + 1 at once in lanes 0 and 1, or the serial code when an
// entry check fails. This form runs plans with no region (pl.tail): the
// common part ends in the branch back to head.
@(private = "file")
wide2_emit :: proc(a: ^native.Asm, u: Unit, pl: Wide2_Plan, pairs: []Pair, head: native.Label, labels: map[u32]native.Label, carry: map[u32]u32, exit: native.Label, mask: u32) {
	vf, budget := IMPORTS[u][.Vf], IMPORTS[u][.Run_Budget]
	m := native.mark(a)
	pend := cycle_pend
	serial := native.new_label(a)
	wide_tally(a, u, 0)
	b0 := pl.b0
	flags := pl.flags_a || pl.flags_b || pl.div >= 0
	restore := pl.flags_a && pl.flags_b && !pl.flags_last_b
	// The fields the shift moves, each saved in W_SV.
	shifted: [36]bool
	n_shifted := 0
	for n in 0 ..< 36 {
		if pl.shift[n] == 0 {continue}
		shifted[n] = true
		n_shifted += 1
	}
	if n_shifted + int(pl.shift_q) > 8 {
		wide2_refused[.Shift] += 1
		wide2_last = .Shift
		return
	}
	// The branches back, each once; lane 1 leaving at backs[j] sets W_EXIT
	// to j + 1.
	backs := make([dynamic]int, 0, len(pl.paths), context.temp_allocator)
	for path in pl.paths {
		seen := false
		for b in backs {seen = seen || b == path.back}
		if !seen {append(&backs, path.back)}
	}

	// Entry: nothing waits on a kick or a pending Q, P or flags, vi0 is 0,
	// the budget covers every branch the laps take, lap 0 branches back (both
	// laps with no region), and the memory the checks name does not overlap.
	if kick_timed {
		native.imp_load(a, .A, vf, VU_KICK)
		native.br_zero(a, .A, serial, nonzero = true)
	}
	native.imp_load(a, .A, vf, VU_PEND)
	native.alu_imm(a, .And, .A, PEND_Q | PEND_FLAGS | PEND_P)
	native.br_zero(a, .A, serial, nonzero = true)
	vi_get(a, u, .A, 0)
	native.br_zero(a, .A, serial, nonzero = true)
	native.imp_load(a, .A, budget)
	native.br_cmp_imm(a, .Lt, .A, u32(2 * pl.max_taken + 1), serial)
	// Lap k's branch operand r: the entry VI moved on by k + 1 steps (no
	// write of it follows b0), shifted up 16 so a 32-bit test sees it.
	operand :: proc(a: ^native.Asm, u: Unit, to: native.Reg, delta: [16]i16, r: u32, k: i32) {
		if r == 0 {
			native.mov_imm(a, to, 0)
			return
		}
		vi_get(a, u, to, r)
		if c := (k + 1) * i32(delta[r]); c != 0 {native.alu_imm(a, .Add, to, u32(c))}
		native.alu_imm(a, .Shl, to, 16)
	}
	NOT_TAKEN := [4]native.Cond{.Ge, .Le, .Gt, .Lt} // IBLTZ, IBGTZ, IBLEZ, IBGEZ
	// With no region b0 is taken on both laps; with one, each branch back
	// is taken on lap 0 (lap 1 may leave the loop there).
	for back in backs {
		lw0 := pairs[back].lw
		op := lw0 >> 25
		for k in i32(0) ..< (2 if pl.tail else 1) {
			operand(a, u, .A, pl.delta, (lw0 >> 11) & 15, k)
			if op <= 0x29 {
				operand(a, u, .B, pl.delta, (lw0 >> 16) & 15, k)
				native.alu(a, .Sub, .A, .B)
				native.br_zero(a, .A, serial, nonzero = op == 0x28)
			} else {
				native.br_cmp_imm(a, NOT_TAKEN[op - 0x2c], .A, 0, serial)
			}
		}
	}
	for ci in 0 ..< pl.n_checks {
		c := pl.checks[ci]
		base :: proc(a: ^native.Asm, u: Unit, to: native.Reg, r: i8, lo: i32) {
			if r == WIDE_CONST {
				native.mov_imm(a, to, u32(lo))
				return
			}
			vi_get(a, u, to, u32(r))
			if lo != 0 {native.alu_imm(a, .Add, to, u32(lo))}
		}
		// Apart iff (Y - X) & 0x3ff > xhi - xlo and (X - Y) & 0x3ff > yhi - ylo,
		// X and Y the ranges' first quadwords.
		base(a, u, .A, c.y, c.ylo)
		base(a, u, .B, c.x, c.xlo)
		native.alu(a, .Sub, .A, .B)
		native.alu_imm(a, .And, .A, 0x3ff)
		native.br_cmp_imm(a, .Ltu, .A, u32(c.xhi - c.xlo + 1), serial)
		base(a, u, .A, c.x, c.xlo)
		base(a, u, .B, c.y, c.ylo)
		native.alu(a, .Sub, .A, .B)
		native.alu_imm(a, .And, .A, 0x3ff)
		native.br_cmp_imm(a, .Ltu, .A, u32(c.yhi - c.ylo + 1), serial)
	}

	// Copy in: each lane's VIs, lane 1's inductions a lap on; the fields
	// the lap writes; Q, I, and the flags.
	native.vec_load(a, .V0, VU_VI, vf)
	native.vec_load(a, .V1, VU_VI + 16, vf)
	for lane in u32(0) ..< 2 {
		native.vec_store(a, VU_WIDE + W_SH + 32 * lane, .V0, vf)
		native.vec_store(a, VU_WIDE + W_SH + 32 * lane + 16, .V1, vf)
	}
	for d, r in pl.delta {
		if d == 0 {continue}
		native.imp_load(a, .A, vf, VU_WIDE + W_SH + 32 + 2 * u32(r), .B16)
		native.alu_imm(a, .Add, .A, u32(i32(d)))
		native.imp_store(a, vf, .A, VU_WIDE + W_SH + 32 + 2 * u32(r), .B16)
	}
	for n in u32(0) ..< 36 {
		if pl.remap & (1 << u64(n)) == 0 {continue}
		native.vec_load(a, .V0, 16 * n, vf)
		native.vec_store(a, VU_WIDE + 32 * n, .V0, vf)
		native.vec_store(a, VU_WIDE + 32 * n + 16, .V0, vf)
	}
	native.vec_splat_load(a, .V0, vf, VU_Q)
	native.vec_store(a, VU_WIDE + W_QL, .V0, vf)
	native.vec_store(a, VU_WIDE + W_QL + 16, .V0, vf)
	native.imp_load(a, .A, vf, VU_I)
	native.imp_store(a, vf, .A, VU_WIDE + W_I)
	if flags {
		native.imp_load(a, .A, vf, VU_STATUS)
		native.imp_store(a, vf, .A, VU_WIDE + W_FL)
		native.imp_load(a, .A, vf, VU_MAC)
		native.imp_store(a, vf, .A, VU_WIDE + W_FL + 4)
	}
	if !pl.tail {
		native.mov_imm(a, .A, 0)
		native.imp_store(a, vf, .A, VU_WIDE + W_EXIT)
		for off in u32(0) ..< 3 {native.imp_store(a, vf, .A, VU_WIDE + W_CYC + 4 * off)}
		native.imp_load(a, .A, vf, VU_CLIP)
		native.imp_store(a, vf, .A, VU_WIDE + W_CLIN)
	}

	// One pass over the common part: the halves of class c, each upper both
	// lanes at once, each lower lane 0's then lane 1's, in the pair's order.
	pass :: proc(a: ^native.Asm, u: Unit, pl: Wide2_Plan, pairs: []Pair, c: Wide2_Class) {
		for k in pl.head ..< pl.head + pl.common {
			p := pairs[k]
			j := k - pl.head
			for h in 0 ..< 2 {
				upper := (h == 0) == (p.mode != .Lower_First)
				if pl.cls[j][0 if upper else 1] != c {continue}
				if upper {
					a.wm.ymm, a.wm.lane = true, -1
					micro_upper(a, u, p, nil, nil)
					continue
				}
				lw := p.lw
				if c == .B && pl.adj[j] != 0 {
					ok: bool
					lw, ok = wide2_imm(lw, pl.adj[j])
					if !ok {a.wide_fail = true}
				}
				a.wm.ymm = false
				for lane in i8(0) ..< 2 {
					a.wm.lane = lane
					micro_lower(a, u, lw, u32(k) * 8, nil, nil)
				}
			}
		}
		a.wm.ymm, a.wm.lane = true, -1
	}
	// A comp's word in lane l of field n; Q's entry is VU_Q.
	word :: proc(n, l, b: u32) -> u32 {return VU_WIDE + 32 * n + 16 * l + 4 * b}
	shift :: proc(a: ^native.Asm, vf: string, n: u32, lanes: u8, sv: u32, back: bool) {
		for b in u32(0) ..< 4 {
			if lanes & (8 >> b) == 0 {continue} // dest order: 8 is x
			if back {
				native.imp_load(a, .A, vf, sv + 4 * b)
				native.imp_store(a, vf, .A, word(n, 1, b))
				continue
			}
			native.imp_load(a, .A, vf, word(n, 1, b))
			native.imp_store(a, vf, .A, sv + 4 * b)
			native.imp_load(a, .A, vf, word(n, 0, b))
			native.imp_store(a, vf, .A, word(n, 1, b))
			native.imp_load(a, .A, vf, VU_Q if n == W_QFIELD else 16 * n + 4 * b)
			native.imp_store(a, vf, .A, word(n, 0, b))
		}
	}

	a.wm = {vex = true, ymm = true, lane = -1, remap = pl.remap | 1 << W_QFIELD, wide = VU_WIDE}
	wide_direct = true
	native.wide_begin(a)
	// The hoist: lane 0's load, into lane 1 before pass A reads it there.
	if pl.hoist >= 0 {
		lw, ok := wide2_imm(pairs[pl.hoist].lw, pl.hoist_adj)
		if !ok {a.wide_fail = true}
		a.wm.ymm, a.wm.lane = false, 1
		micro_lower(a, u, lw, u32(pl.hoist) * 8, nil, nil)
		a.wm.ymm, a.wm.lane = true, -1
	}
	pass(a, u, pl, pairs, .A)
	// The region's uppers, the same on every path, CLIP a lane at a time;
	// then lane 1's clip on entry, lane 0's after its CLIP.
	if !pl.tail {
		path := pl.paths[0]
		for j in 0 ..< path.n {
			p := pairs[path.pcs[j]]
			if p.uw & 0x7ff != 0x1ff {
				micro_upper(a, u, p, nil, nil)
				continue
			}
			a.wm.ymm = false
			for lane in i8(0) ..< 2 {
				a.wm.lane = lane
				micro_upper(a, u, p, nil, nil)
			}
			a.wm.ymm, a.wm.lane = true, -1
		}
		native.imp_load(a, .A, vf, VU_WIDE + W_CLIN)
		native.alu_imm(a, .Shl, .A, 6)
		native.imp_load(a, .B, vf, VU_WIDE + W_J)
		native.alu(a, .Or, .A, .B)
		native.alu_imm(a, .And, .A, 0xffffff)
		native.imp_store(a, vf, .A, VU_WIDE + W_CLIN + 4)
	}
	// The shift: lane 1's carried comps become lane 0's, lane 0's the entry
	// values; and the flags pass A leaves, when pass B's writers must not
	// have the last word.
	remap := a.wm.remap
	a.wm.remap, a.wm.ymm = 0, false
	if restore {
		native.imp_load(a, .A, vf, VU_WIDE + W_FL)
		native.imp_store(a, vf, .A, VU_WIDE + W_SFL)
		native.imp_load(a, .A, vf, VU_WIDE + W_FL + 4)
		native.imp_store(a, vf, .A, VU_WIDE + W_SFL + 4)
	}
	{
		i := u32(0)
		for n in u32(0) ..< 36 {
			if !shifted[n] {continue}
			shift(a, vf, n, pl.shift[n], VU_WIDE + W_SV + 16 * i, false)
			i += 1
		}
		if pl.shift_q {shift(a, vf, W_QFIELD, 15, VU_WIDE + W_SV + 16 * i, false)}
	}
	a.wm.remap, a.wm.ymm = remap, true
	pass(a, u, pl, pairs, .B)
	a.wm.remap, a.wm.ymm = 0, false
	{
		i := u32(0)
		for n in u32(0) ..< 36 {
			if !shifted[n] {continue}
			shift(a, vf, n, pl.shift[n], VU_WIDE + W_SV + 16 * i, true)
			i += 1
		}
		if pl.shift_q {shift(a, vf, W_QFIELD, 15, VU_WIDE + W_SV + 16 * i, true)}
	}
	if restore {
		native.imp_load(a, .A, vf, VU_WIDE + W_SFL + 4)
		native.imp_store(a, vf, .A, VU_WIDE + W_FL + 4)
		native.imp_load(a, .A, vf, VU_WIDE + W_FL)
		native.alu_imm(a, .And, .A, 0xfc0)
		native.imp_load(a, .B, vf, VU_WIDE + W_SFL)
		native.alu_imm(a, .And, .B, 0x3f)
		native.alu(a, .Or, .A, .B)
		native.imp_store(a, vf, .A, VU_WIDE + W_FL)
	}
	a.wm.remap, a.wm.ymm = remap, true
	if !pl.tail {
		wide2_region(a, u, pl, pairs, mask, backs[:])
		a.wm.ymm, a.wm.lane = true, -1
	}
	native.wide_end(a)
	cycle_pend = pend // the laps count their pairs below, as two jumps
	failed := a.wide_fail
	a.wm = {}
	wide_direct = false
	if failed {
		native.cut(a, m)
		wide2_refused[.Emit] += 1
		wide2_last = .Emit
		return
	}

	// The commit: lane 1's fields, VIs, Q and flags; the I and D flags each
	// lap's Q op landed, in order.
	for n in u32(0) ..< 36 {
		if pl.remap & (1 << u64(n)) == 0 {continue}
		native.vec_load(a, .V0, VU_WIDE + 32 * n + 16, vf)
		native.vec_store(a, 16 * n, .V0, vf)
	}
	native.vec_load(a, .V0, VU_WIDE + W_SH + 32, vf)
	native.vec_load(a, .V1, VU_WIDE + W_SH + 48, vf)
	native.vec_store(a, VU_VI, .V0, vf)
	native.vec_store(a, VU_VI + 16, .V1, vf)
	// The clip ring: lane 1's clip on entry, three pairs on; its CLIP's.
	if !pl.tail {
		native.imp_load(a, .A, vf, VU_WIDE + W_CLIN + 4)
		for off in u32(0) ..< 3 {native.imp_store(a, vf, .A, VU_OLD[.Clip] + 4 * off)}
		native.alu_imm(a, .Shl, .A, 6)
		native.imp_load(a, .B, vf, VU_WIDE + W_J + 4)
		native.alu(a, .Or, .A, .B)
		native.alu_imm(a, .And, .A, 0xffffff)
		native.imp_store(a, vf, .A, VU_CLIP)
		// The lanes' cycles, lane 1's Q op issued after lane 0's lap as
		// serial times it, and the branches taken.
		if counted {
			native.imp_load(a, .A, vf, VU_CYCLE)
			native.imp_load(a, .B, vf, VU_WIDE + W_CYC)
			native.alu(a, .Add, .A, .B)
			if pl.div >= 0 {
				native.mov(a, .B, .A)
				native.alu_imm(a, .Add, .B, pend + u32(pl.div) + 1 + q_issue(pairs[pl.head + pl.div]))
				native.imp_store(a, vf, .B, VU_Q_AT)
			}
			native.imp_load(a, .B, vf, VU_WIDE + W_CYC + 4)
			native.alu(a, .Add, .A, .B)
			native.imp_store(a, vf, .A, VU_CYCLE)
		}
		native.imp_load(a, .A, budget)
		native.imp_load(a, .B, vf, VU_WIDE + W_TAKEN)
		native.alu(a, .Sub, .A, .B)
		native.imp_store(a, budget, .A)
	}
	if flags {
		native.imp_load(a, .A, vf, VU_WIDE + W_FL + 4)
		native.imp_store(a, vf, .A, VU_MAC)
		native.imp_load(a, .A, vf, VU_WIDE + W_FL)
		if pl.div >= 0 {
			native.imp_load(a, .B, vf, VU_WIDE + W_QF)
			native.imp_load(a, .C, vf, VU_WIDE + W_QF + 4)
			native.alu_imm(a, .And, .A, ~u32(0x30))
			native.alu(a, .Or, .A, .C)
			native.alu(a, .Or, .B, .C)
			native.alu_imm(a, .Shl, .B, 6)
			native.alu(a, .Or, .A, .B)
		}
		native.imp_store(a, vf, .A, VU_STATUS)
		if lazy_flags && (pl.flags_a || pl.flags_b) {
			native.mov_imm(a, .A, 0)
			native.imp_store(a, vf, .A, VU_MAC_LAZY)
		}
	}
	if pl.div >= 0 {
		native.imp_load(a, .A, vf, VU_WIDE + W_QL + 16)
		native.imp_store(a, vf, .A, VU_Q)
		native.imp_store(a, vf, .A, VU_Q_NEXT)
		native.imp_load(a, .A, vf, VU_WIDE + W_QF + 4)
		native.imp_store(a, vf, .A, VU_Q_FLAGS)
	}
	wide_tally(a, u, 4)
	// Lane 1 left the loop: on at the pair after its branch back, as the
	// serial code goes there.
	if !pl.tail {
		back := native.new_label(a)
		native.imp_load(a, .A, vf, VU_WIDE + W_EXIT)
		native.br_zero(a, .A, back)
		for b, j in backs {
			next := native.new_label(a)
			native.br_cmp_imm(a, .Ne, .A, u32(j + 1), next)
			pc := u32(b) * 8 + 16
			if counted {cycle_add(a, u, i64(pend) - i64(carry[pc] or_else 0))}
			if l, ok := labels[pc]; ok {
				native.jmp(a, l)
			} else {
				native.mov_imm(a, .T, pc)
				native.jmp(a, exit)
			}
			native.bind(a, next)
		}
		native.bind(a, back)
	}
	// The jump back, as the branch takes it; with no region, both laps'
	// cycles and budget here, the region's lanes count their own.
	if pl.vih_clear {
		native.mov_imm(a, .A, 0)
		for off in u32(0) ..< 4 {native.imp_store(a, vf, .A, VU_VIH + 4 * off)}
	}
	if pl.tail {
		if counted {cycle_add(a, u, 2 * i64(pl.common))}
		native.imp_load(a, .A, budget)
		native.alu_imm(a, .Sub, .A, 2)
		native.imp_store(a, budget, .A)
	}
	native.jmp(a, head)
	native.bind(a, serial)
	wide2_batched += 1
}

// The region of plan pl in its batch, after the common part's passes and
// the shift back: lane 0's pairs, then lane 1's, each lane on its own path
// from b0 (as serial, delay slots in both arms), counting its cycles and
// the branches it takes. Lane 0 takes a branch back, as the entry proved;
// lane 1 may leave the loop at backs[j], setting W_EXIT to j + 1. Cycles
// and taken branches go to W_CYC and W_TAKEN for the commit.
@(private = "file")
wide2_region :: proc(a: ^native.Asm, u: Unit, pl: Wide2_Plan, pairs: []Pair, mask: u32, backs: []int) {
	vf := IMPORTS[u][.Vf]
	// Lane l's cycles: n more.
	count :: proc(a: ^native.Asm, u: Unit, l: i8, n: i64) {
		if counted && n != 0 {native.imp_add_imm(a, IMPORTS[u][.Vf], VU_WIDE + W_CYC + 4 * u32(l), i32(n))}
	}
	target :: proc(pairs: []Pair, k: int, mask: u32) -> int {return int(branch_target(pairs[k].lw, u32(k) * 8, mask) / 8)}
	in_region := make([]bool, len(pairs), context.temp_allocator)
	jumped := make([]bool, len(pairs), context.temp_allocator)
	last := pl.b0 + 1
	for path in pl.paths {
		for j in 0 ..< path.n {
			in_region[path.pcs[j]] = true
			last = max(last, int(path.pcs[j]))
		}
	}
	// The pairs in pc order bar delay slots, b0 first; the ones a branch jumps to.
	seq := make([dynamic]int, 0, W2_LEN, context.temp_allocator)
	append(&seq, pl.b0)
	for k in pl.b0 + 2 ..= last {
		if !in_region[k] || pairs[k - 1].branch == .Cond {continue}
		append(&seq, k)
		if pairs[k].branch == .Cond && target(pairs, k, mask) != pl.head {jumped[target(pairs, k, mask)] = true}
	}
	jumped[target(pairs, pl.b0, mask)] = true
	labels := make([]native.Label, len(pairs), context.temp_allocator)
	for lane in i8(0) ..< 2 {
		a.wm.ymm, a.wm.lane = false, lane
		if lane == 1 {
			// The VIs only the region writes start as lane 0's.
			for r in u32(1) ..< 16 {
				if pl.region_vi & (1 << r) == 0 {continue}
				native.imp_load(a, .A, vf, VU_WIDE + W_SH + 2 * r, .B16)
				native.imp_store(a, vf, .A, VU_WIDE + W_SH + 32 + 2 * r, .B16)
			}
		}
		for k in seq {if jumped[k] {labels[k] = native.new_label(a)}}
		done := native.new_label(a)
		c := i64(pl.common) // the lane's cycles not yet added
		for k in seq {
			p := pairs[k]
			if jumped[k] {
				count(a, u, lane, c)
				c = 0
				native.bind(a, labels[k])
			}
			if p.branch != .Cond {
				micro_lower(a, u, p.lw, u32(k) * 8, nil, nil)
				c += 1
				continue
			}
			// A branch; b0's pair and delay slot are the common part's.
			in_common := k == pl.b0
			if !in_common {c += 1}
			micro_branch(a, u, p.lw, u32(k) * 8, mask, false, {})
			nt := native.new_label(a)
			native.br_zero(a, .T, nt)
			t := target(pairs, k, mask)
			if !in_common {micro_lower(a, u, pairs[k + 1].lw, u32(k + 1) * 8, nil, nil)}
			count(a, u, lane, c + (0 if in_common else 1))
			native.imp_add_imm(a, vf, VU_WIDE + W_TAKEN, 1)
			native.jmp(a, done if t == pl.head else labels[t])
			native.bind(a, nt)
			if !in_common {
				micro_lower(a, u, pairs[k + 1].lw, u32(k + 1) * 8, nil, nil)
				c += 1
			}
			if t != pl.head {continue}
			if lane == 1 {
				count(a, u, lane, c)
				j := 0
				for b, bi in backs {if b == k {j = bi}}
				native.mov_imm(a, .A, u32(j + 1))
				native.imp_store(a, vf, .A, VU_WIDE + W_EXIT)
			}
			native.jmp(a, done)
			c = 0
		}
		native.bind(a, done)
	}
}

// The native function for a microprogram of unit u: words from micro
// address 0, compiling the pairs ext marks (nil: all) and entered at
// entries, as emit_program compiles it. Returns its code offset. The run
// ABI is this file's header's. Counts the halves that call the interpreter
// in slow, by opcode, when it is not nil. status: the status bits VU1
// keeps (status_kept); VU0 keeps them all. timed: VU1 counts its pairs and
// tests a pending kick before its stores, as when kicks holds.
native_program :: proc(a: ^native.Asm, words: []u32, ext: []bool, entries: []u32, u: Unit, status: u32, slow: ^map[string]int = nil, timed := true) -> int {
	mask := MASK[u]
	saved := kick_timed
	kick_timed = timed
	defer kick_timed = saved
	cycle_pend = 0
	pairs, target := analyze(words, ext, entries, u, status)
	has_q, has_p = false, false
	lazy_flags = false
	defer lazy_flags = false
	for p, i in pairs {
		if ext != nil && !ext[i] {continue}
		has_q ||= q_issue(p) != 0
		has_p ||= p_issue(p) != 0
		if p.flags == .None || .Mac not_in p.kills {continue}
		flag_writers += 1
		lazy_writers += int(p.lazy)
		lazy_flags ||= p.lazy
	}
	counted = (u == .VU1 && kick_timed) || has_q || has_p
	delayed, _ := delay_pairs(pairs, ext)
	in_ext :: proc(ext: []bool, i: int) -> bool {return ext == nil || ext[i]}
	run_pc := IMPORTS[u][.Run_Pc]
	// No EE fields are cached here: the code reaches no EE state, and its
	// state register holds K instead. That goes for wasm32's cached 64-bit
	// field (the EE's cycles, at offset 0) too: K's row 0 is VU_EXP.
	cached, cached64 := a.cached, a.cached64
	a.cached, a.cached64 = nil, native.NO_CACHE64
	defer a.cached, a.cached64 = cached, cached64
	// The runtime calls the function as a Vu_Native, an Odin proc(): on
	// wasm32 it has type (ctx) -> (), with no entry pc (Asm.ctx_only).
	ctx_only := a.ctx_only
	a.ctx_only = a.arch == .Wasm32
	defer a.ctx_only = ctx_only
	// The code makes no RAM access, so the vf import's address stays in
	// RAM's register: the slot never changes, and the interpreter calls
	// keep the register, callee-saved on every host.
	native.pin_import(a, VF_PIN[u])
	defer native.pin_import(a, "")
	assert(a.pin == IMPORTS[u][.Vf], "vu: pin slot of another import")
	// As emit_program: a pair reached only by falling through from one
	// whose known lanes are not KNOWN_NONE gets no label, and the dispatch
	// misses it, so the lanes carry into it. Without entries every pair
	// keeps its label. The jumps' targets are dispatch targets, labelled
	// up front; the others as the loop reaches them, the search after it.
	track := Track{lanes = KNOWN_NONE}
	k := VU_CLAMP_ELIDE && entries != nil ? &track : nil
	fix, fixed := fix_branches(pairs, ext, target, delayed, entries, mask, k == nil)
	_, enter := delay_pairs(pairs, ext, fixed)
	// The counted loops two laps can run at once (wide_plan).
	wide := make(map[int]Wide_Plan, context.temp_allocator)
	// The loops with branches inside that two laps can run at once (wide2_plan).
	wide2 := make(map[int]Wide2_Plan, context.temp_allocator)
	if u == .VU1 && (a.arch == .X64_SysV || a.arch == .X64_Win) && a.isa >= .AVX2 {
		for p, i in pairs {
			if !in_ext(ext, i) || p.ibit || p.branch != .Cond {continue}
			t := int(branch_target(p.lw, u32(i) * 8, mask) / 8)
			if t > i || t in wide {continue}
			if pl, why := wide_plan(pairs, ext, t, i, delayed, enter, fix); why == .None {
				wide[t] = pl
			} else {
				wide_refused[why] += 1
				if t in wide2 {continue}
				if pl2, why2 := wide2_plan(pairs, ext, t, mask, delayed, enter, fix); why2 == .None {
					wide2[t] = pl2
					wide2_planned += 1
				} else {
					wide2_refused[why2] += 1
					wide2_last = why2
				}
			}
		}
	}
	fell := false // the previous pair falls through
	at := native.func_begin(a, K, round_zero_span(a.arch, pairs, ext), SPAN_CONSTS[:])
	labels := make(map[u32]native.Label, context.temp_allocator)
	pcs := make([dynamic]u32, context.temp_allocator)
	for i in 0 ..< len(pairs) {
		if in_ext(ext, i) && (k == nil || target[i]) {labels[u32(i) * 8] = native.new_label(a)}
	}
	// The carry: the pairs counted on a label's fallthrough stay pending
	// into it (cycle_pend). A jump from before the label is emitted cannot
	// know that count, so a label any branch reaches forward (its target,
	// or the pair after a conditional one's delay slot) keeps none and
	// adds the fallthrough's pairs as before.
	fwd := make([]bool, len(pairs), context.temp_allocator)
	for p, i in pairs {
		if !in_ext(ext, i) || p.ibit || p.branch == .None || leave_pair(pairs, i) {continue}
		pc := u32(i) * 8
		op := p.lw >> 25
		if t := branch_target(p.lw, pc, mask); op != 0x24 && op != 0x25 && t > pc && int(t / 8) < len(pairs) {fwd[t / 8] = true}
		if op >= 0x28 && i + 2 < len(pairs) {fwd[i + 2] = true}
	}
	carry := make(map[u32]u32, context.temp_allocator)
	carry_at :: proc(carry: map[u32]u32, pc: u32) -> i64 {return i64(carry[pc] or_else 0)}
	dispatch, exit := native.new_label(a), native.new_label(a)
	// Leave with pc in run_pc, or with end, End.
	leave :: proc(a: ^native.Asm, exit: native.Label, pc: u32, end := false) {
		native.mov_imm(a, .T, pc | (0x80000000 if end else 0))
		native.jmp(a, exit)
	}
	goto :: proc(a: ^native.Asm, labels: map[u32]native.Label, exit: native.Label, pc: u32) {
		if l, ok := labels[pc]; ok {
			native.jmp(a, l)
		} else {
			leave(a, exit, pc)
		}
	}
	native.imp_load(a, .T, run_pc)
	native.jmp(a, dispatch)
	for p, i in pairs {
		if !in_ext(ext, i) {continue}
		pc := u32(i) * 8
		next := i + 1 < len(pairs) ? pairs[i + 1] : Pair{}
		// A fixed branch's window takes no dispatch label inside
		// (Fix.no_label): a window branch's fall-through binds its label
		// out of pcs, for the branch's not-taken path alone, and its delay
		// slot, run by the branch, is left out.
		if !fell && fix[i].no_label && !fix[i].fall {
			assert(i > 0 && !pairs[i - 1].ibit && pairs[i - 1].branch == .Cond, "vu: a fixed window entered other than through its branch")
			continue
		}
		if fix[i].fall {
			cycle_flush(a, u) // nothing: the code before ends with a jump
			native.bind(a, labels[pc])
			forget(&track)
		} else if !fell || k == nil || target[i] || (track.lanes == KNOWN_NONE && !fix[i].no_label) {
			if pc not_in labels {labels[pc] = native.new_label(a)}
			if fell && !fwd[i] {
				if cycle_pend != 0 {carry[pc] = cycle_pend}
			} else {
				cycle_flush(a, u) // the fallthrough's pairs
			}
			native.bind(a, labels[pc])
			append(&pcs, pc)
			forget(&track)
			// A batch leaves through labels, where track starts over too.
			if pl, ok := wide[i]; ok {wide_emit(a, u, pl, pairs, labels[pc])}
			if pl, ok := wide2[i]; ok {wide2_emit(a, u, pl, pairs, labels[pc], labels, carry, exit, mask)}
		}
		fell = false
		branch := !p.ibit && p.branch != .None
		switch {
		case leave_pair(pairs, i):
			cycle_flush(a, u)
			leave(a, exit, pc)
		case branch:
			op := p.lw >> 25
			micro_wait_pair(a, u, p, pc, slow, k, p.waits)
			if delayed[i] && op >= 0x28 {
				delayed_branches += 1
				fixed_branches += int(fix[i].fixed)
			}
			cond := op >= 0x28
			// A branch on the flags compares after its slot, so reads no T.
			flags := cond && on_flags(pairs, ext, i, delayed[i] && !fix[i].fixed, fix[i].saved)
			cond_branches += int(cond)
			flag_branches += int(flags)
			if !flags {micro_branch(a, u, p.lw, pc, mask, delayed[i] && !fix[i].fixed, fix[i].saved)}
			micro_wait_pair(a, u, next, pc + 8, slow, k, waits_after(p, p.waits))
			not_taken, go := native.new_label(a), native.new_label(a)
			reg := op == 0x24 || op == 0x25
			// Each path adds the pairs pending less the carry of the label
			// it jumps to (none: the dispatch, a leave, a forward label).
			pend := i64(cycle_pend)
			cycle_pend = 0
			carry_go := reg ? 0 : carry_at(carry, branch_target(p.lw, pc, mask))
			if flags {
				branch_on_flags(a, u, p.lw, not_taken)
			} else if cond {
				native.br_zero(a, .T, not_taken)
			}
			cycle_add(a, u, pend - carry_go)
			// As emit_program: the interpreter's jumps clear Vu.vih.
			t := int(branch_target(p.lw, pc, mask) / 8)
			if reg || (t < len(pairs) && (delayed[t] || enter[t])) {
				native.mov_imm(a, .A, 0)
				for off in u32(0) ..< 4 {native.imp_store(a, IMPORTS[u][.Vf], .A, VU_VIH + 4 * off)}
			}
			// A loop that waits for the EE (wait_loops), as emit_program:
			// park at its first pair when the jump before this one landed
			// there too and no Q or P is pending; any other jump of the
			// loop forgets the landing.
			switch p.lap {
			case .None:
			case .Back:
				lap := native.new_label(a)
				native.imp_load(a, .A, run_pc)
				native.br_cmp_imm(a, .Ne, .A, p.head | PARK_BIT, lap)
				if has_q || has_p {park_settle(a, u, u32(carry_go), lap)}
				cycle_add(a, u, carry_go)
				leave(a, exit, p.head | PARK_BIT)
				native.bind(a, lap)
				native.mov_imm(a, .A, p.head | PARK_BIT)
				native.imp_store(a, run_pc, .A)
			case .Exit:
				native.mov_imm(a, .A, 0)
				native.imp_store(a, run_pc, .A)
			}
			// The budget counts taken branches; out of it, leave at the
			// target.
			budget := IMPORTS[u][.Run_Budget]
			native.imp_load(a, .A, budget)
			native.alu_imm(a, .Sub, .A, 1)
			native.imp_store(a, budget, .A)
			native.br_cmp_imm(a, .Gt, .A, 0, go)
			cycle_add(a, u, carry_go)
			if reg {
				native.jmp(a, exit)
			} else {
				leave(a, exit, branch_target(p.lw, pc, mask))
			}
			native.bind(a, go)
			if reg {
				native.jmp(a, dispatch)
			} else {
				goto(a, labels, exit, branch_target(p.lw, pc, mask))
			}
			native.bind(a, not_taken)
			if cond {cycle_add(a, u, pend - carry_at(carry, (pc + 16) & mask))}
			if cond && p.lap == .Back { // out of the loop
				native.mov_imm(a, .A, 0)
				native.imp_store(a, run_pc, .A)
			}
			if cond {goto(a, labels, exit, (pc + 16) & mask)}
		case p.ebit:
			micro_wait_pair(a, u, p, pc, slow, k, p.waits)
			micro_wait_pair(a, u, next, pc + 8, slow, k, waits_after(p, p.waits))
			cycle_flush(a, u)
			leave(a, exit, (pc + 16) & mask, end = true)
		case:
			for n, s in fix[i].save { // fix_branches
				if n == 0 {continue}
				vi_get(a, u, .A, u32(n))
				native.imp_store(a, IMPORTS[u][.Scratch], .A, SCR_VI + 2 * u32(s), .B16)
			}
			if enter[i] { // delay_pairs: as emit_program
				vf := IMPORTS[u][.Vf]
				for off := u32(8); ; off -= 4 {
					native.imp_load(a, .A, vf, VU_VIH + off)
					native.imp_store(a, vf, .A, VU_VIH + off + 4)
					if off == 0 {break}
				}
				e := vih_entry(p.uw, p.lw)
				if e & VIH_WRITE != 0 {
					vi_get(a, u, .A, (e >> 16) & 15)
					native.alu_imm(a, .Or, .A, e)
				} else {
					native.mov_imm(a, .A, e)
				}
				native.imp_store(a, vf, .A, VU_VIH)
			}
			micro_wait_pair(a, u, p, pc, slow, k, p.waits)
			if i + 1 >= len(pairs) || !in_ext(ext, i + 1) {
				cycle_flush(a, u)
				leave(a, exit, (pc + 8) & mask)
			} else {
				fell = true
			}
		}
	}
	assert(cycle_pend == 0, "vu: counted pairs left unadded at the end")
	// The dispatch enters a carry label with Vu.cycle exact: take the
	// carry off first, as it is pending at the label.
	entry := labels
	if len(carry) > 0 {
		entry = make(map[u32]native.Label, len(labels), context.temp_allocator)
		for pc, l in labels {entry[pc] = l}
		native.jmp(a, dispatch)
		// The stubs go in pc order, not the map's, so the same programs
		// make the same bytes: each carry pc was set where it went into
		// pcs, which rises with the pair index.
		stubs := 0
		for pc in pcs {
			n := carry[pc] or_continue
			stub := native.new_label(a)
			native.bind(a, stub)
			cycle_add(a, u, -i64(n))
			native.jmp(a, labels[pc])
			entry[pc] = stub
			stubs += 1
		}
		assert(stubs == len(carry), "vu: a carry label is missing from pcs")
		carry_stubs += stubs
	}
	native.bind(a, dispatch)
	native.search(a, pcs[:], entry, exit) // a miss leaves at T
	native.bind(a, exit)
	native.imp_store(a, run_pc, .T)
	native.ret(a)
	native.func_end(a)
	return at
}

// The native functions of unit u's programs, the ones generate compiles
// to Odin, appended to a's code and to spans. Their ranges point into the
// programs' words, which stay allocated. status_all: VU1 code keeps
// every status bit whatever the programs read (reads_status), for code the runtime
// registers beside code compiled from another set of programs, whose
// reads this set's elision cannot foresee.
native_programs :: proc(a: ^native.Asm, img: mips.Image, capture: string, u: Unit, spans: ^[dynamic]native.Blob_Span, status_all := false) -> bool {
	if u == .VU0 && capture == "" {return true}
	progs := load_programs(img, capture, u) or_return
	carry_stubs = 0
	delayed_branches, fixed_branches = 0, 0
	cond_branches, flag_branches = 0, 0
	shift_copies, shift_elided = 0, 0
	flag_writers, lazy_writers = 0, 0
	wide_refused, wide_batched, wide_checks, wide_check_bytes = {}, 0, 0, 0
	wide2_refused, wide2_planned, wide2_batched = {}, 0, 0
	status := status_all ? STATUS_ALL : status_kept(reads_status(progs[:], u))
	timed := 0
	for p in progs {
		rs: []native.Blob_Range
		if p.ext == nil {
			rs = make([]native.Blob_Range, 1)
			rs[0] = {0, p.words[:]}
		} else {
			spans := ranges(p.ext)
			rs = make([]native.Blob_Range, len(spans))
			for s, k in spans {rs[k] = {u32(s[0]) * 8, p.words[s[0] * 2:s[1] * 2]}}
		}
		kick := u == .VU1 && kicks(p.words[:])
		timed += int(kick)
		off := native_program(a, p.words[:], p.ext, p.entries, u, status, timed = kick)
		append(spans, native.Blob_Span{u == .VU0 ? .Vu0 : .Vu1, 0, u32(off), rs})
		free_all(context.temp_allocator)
	}
	if u == .VU1 {fmt.eprintfln("vu1: %d of %d programs can XGKICK and count their pairs, %d dispatch entries carry pairs", timed, len(progs), carry_stubs)}
	if u == .VU1 {
		sb := strings.builder_make(context.temp_allocator)
		for n, why in wide_refused {if n != 0 {fmt.sbprintf(&sb, " %v=%d", why, n)}}
		fmt.eprintfln("vu1: wide: %d loops batched; refused:%s; %d checks, %d bytes of checks", wide_batched, strings.to_string(sb), wide_checks, wide_check_bytes)
		strings.builder_reset(&sb)
		for n, why in wide2_refused {if n != 0 {fmt.sbprintf(&sb, " %v=%d", why, n)}}
		fmt.eprintfln("vu1: wide2: %d loops planned; refused:%s", wide2_planned, strings.to_string(sb))
	}
	fmt.eprintfln("vu%d: %d delayed branches, %d of them fixed at compile time", int(u), delayed_branches, fixed_branches)
	fmt.eprintfln("vu%d: %d of %d conditional branches compare after the delay slot, on the flags", int(u), flag_branches, cond_branches)
	fmt.eprintfln("vu%d: %d flag shift copies, %d of them dead and left out", int(u), shift_copies, shift_elided)
	if u == .VU1 {fmt.eprintfln("vu1: %d of %d flag writers lazy, status kept %x", lazy_writers, flag_writers, status)}
	return true
}
