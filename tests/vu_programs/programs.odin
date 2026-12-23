// The VU microprograms that tests/vu_micro (through the generated Odin)
// and tests/vu_native (through the native backend) run against the
// interpreter; tests/vu_micro says what each one checks.
package vu_programs

import "core:fmt"
import "core:math/rand"
import "ps:core"
import ps2_vu "ps:ps2/vu"
import "ps:recomp/vu"

// VU1's registers at random, from rnd for VF, I, Q and P: a VU0 program
// reaches them through its window (ps2/vu vu0_window_load), so a VU0 trial
// starts both from the same VU1 and checks it after with vu1_same.
vu1_random :: proc(rnd: proc() -> u32) -> ps2_vu.Vu {
	u := ps2_vu.vu1
	u.vf[0].f = {0, 0, 0, 1}
	for k in 1 ..< 32 {for l in 0 ..< 4 {u.vf[k].u[l] = rnd()}}
	u.vi[0] = 0
	for k in 1 ..< 16 {u.vi[k] = u16(rand.uint32())}
	u.r = rand.uint32() & 0x7fffff
	u.i, u.q, u.p = transmute(f32)rnd(), transmute(f32)rnd(), transmute(f32)rnd()
	u.status, u.mac, u.clip = rand.uint32() & 0xfff, rand.uint32() & 0xffff, rand.uint32() & 0xffffff
	u.tpc = rand.uint32() & 0x7ff
	return u
}

// Whether a and b hold the VU1 registers a VU0 window store can write.
vu1_same :: proc(a, b: ^ps2_vu.Vu) -> bool {
	ps2_vu.vu_settle(a) // a reader, as the runtime's: lazy flags settle first
	ps2_vu.vu_settle(b)
	for k in 0 ..< 32 {if a.vf[k].u != b.vf[k].u {return false}}
	return a.vi == b.vi && a.r == b.r && transmute(u32)a.i == transmute(u32)b.i && transmute(u32)a.q == transmute(u32)b.q &&
		transmute(u32)a.p == transmute(u32)b.p && a.status == b.status && a.mac == b.mac && a.clip == b.clip && a.tpc == b.tpc
}

// Pair halves: lower word first, as in micro memory.
NOP_L :: 0x8000033c
NOP_U :: 0x000002ff
E_BIT :: 1 << 30
FMAND_1_2 :: 0x1a << 25 | 1 << 16 | 2 << 11 // FMAND vi1, vi2

// Upper ops, dest xyzw: fd, fs, ft in their fields.
upper :: proc "contextless" (fn, fd, fs, ft: u32) -> u32 {return 15 << 21 | ft << 16 | fs << 11 | fd << 6 | fn}
upper_sp :: proc "contextless" (sp, dest, ft, fs: u32) -> u32 {return dest << 21 | ft << 16 | fs << 11 | (sp >> 2) << 6 | 0x3c | sp & 3}

// Lower ops: opcode 0x40 specials by their sp number, and the others by
// opcode, with dest (or DIV's field selects), ft, fs and imm11 in place.
lower_sp :: proc "contextless" (sp, dest, ft, fs: u32) -> u32 {
	return 0x40 << 25 | dest << 21 | ft << 16 | fs << 11 | (sp >> 2) << 6 | 0x3c | sp & 3
}
lower_op :: proc "contextless" (op, dest, ft, fs, imm: u32) -> u32 {return op << 25 | dest << 21 | ft << 16 | fs << 11 | imm}


// FSEQ, FSSET, FSAND, FSOR into vi t, imm12 split as the encoding splits it.
FSEQ :: 0x14
FSSET :: 0x15
FSAND :: 0x16
FSOR :: 0x17
fs_op :: proc "contextless" (op, t, imm12: u32) -> u32 {return op << 25 | (imm12 >> 11) << 21 | t << 16 | imm12 & 0x7ff}

// The status reads (FSEQ, FSAND, FSOR) in words, outside I-bit pairs. On
// VU1 a program with one computes status (recomp/vu reads_status).
status_reads :: proc(words: []u32) -> (n: int) {
	for k := 0; k + 1 < len(words); k += 2 {
		op := words[k] >> 25
		if words[k + 1] & (1 << 31) == 0 && (op == FSEQ || op == FSAND || op == FSOR) {n += 1}
	}
	return
}

// The status bits compiled code of unit for words keeps (recomp/vu
// status_kept): those for its reads.
status_kept :: proc(words: []u32, unit: vu.Unit) -> u32 {
	return vu.status_kept(vu.words_reads_status(words))
}

// The pairs in words the compiled code leaves to the interpreter (vu_pair),
// outside I-bit pairs: FSSET, and FCSET beside a CLIP.
slow_pairs :: proc(words: []u32) -> (n: int) {
	for k := 0; k + 1 < len(words); k += 2 {
		op := words[k] >> 25
		if words[k + 1] & (1 << 31) != 0 {continue}
		if op == FSSET || op == FCSET && words[k + 1] & 0x7ff == 0x1ff {n += 1}
	}
	return
}

Prog :: struct {
	words:   []u32,
	unit:    vu.Unit,
	entries: []u32, // compiled as a captured image entered at these
	pcs:     []u32, // where the trials start
	leaves:  []u32, // where trials start that must leave at once
}

ADD :: 0x28
MAX :: 0x2b
MINI :: 0x2f
MAXbc :: 0x10
MINIi :: 0x1f
MULq :: 0x1c
MULi :: 0x1e
MSUBq :: 0x25
LQ :: 0x00
SQ :: 0x01
MOVE :: 0x30
MR32 :: 0x31
LQI :: 0x34
SQI :: 0x35
LQD :: 0x36
SQD :: 0x37
ILW :: 0x04
ISW :: 0x05
DIV :: 0x38
SQRT :: 0x39
RSQRT :: 0x3a
MTIR :: 0x3c
MFIR :: 0x3d
ILWR :: 0x3e
ISWR :: 0x3f
IADDIU :: 0x08
IADDI :: 0x32 // an IADD-family op, imm5 in the fd field
IBLTZ :: 0x2c
IBGEZ :: 0x2f
MFP :: 0x64
ESADD :: 0x70
ERSADD :: 0x71
ELENG :: 0x72
ERLENG :: 0x73
EATANxy :: 0x74
EATANxz :: 0x75
ESUM :: 0x76
ESQRT :: 0x78
ERSQRT :: 0x79
ERCPR :: 0x7a
ESIN :: 0x7c
EATAN :: 0x7d
EEXP :: 0x7e
XYZ :: 0b1110
PROGRAMS := [?][]u32 {
	// ADD sets MAC; MAX, MINI (each form) leave it for FMAND.
	{NOP_L, upper(ADD, 3, 1, 2), NOP_L, upper(MAX, 4, 1, 2), FMAND_1_2, NOP_U | E_BIT, NOP_L, NOP_U},
	{NOP_L, upper(ADD, 3, 1, 2), NOP_L, upper(MINI, 4, 1, 2), NOP_L, upper(MINIi, 5, 1, 0), FMAND_1_2, NOP_U | E_BIT, NOP_L, NOP_U},
	{NOP_L, upper(ADD, 3, 1, 2), NOP_L, upper(MAXbc | 2, 4, 1, 2), FMAND_1_2, NOP_U | E_BIT, NOP_L, NOP_U},
	// MAX writing the register ADD wrote.
	{NOP_L, upper(ADD, 3, 1, 2), NOP_L, upper(MAX, 3, 3, 1), FMAND_1_2, NOP_U | E_BIT, NOP_L, NOP_U},
	// The lower reads the upper's dest: DIV (vf3.y / vf3.z), SQRT,
	// MTIR, SQ and SQI, MOVE and MR32 into another register.
	{lower_sp(DIV, 0b1001, 3, 3), upper(MULq, 3, 1, 0), lower_sp(MTIR, 2, 5, 3), upper(MULi, 3, 2, 0), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	{lower_sp(SQRT, 0b0100, 4, 0), upper(ADD, 4, 1, 2), lower_op(SQ, 0b1011, 6, 4, 0x13), upper(MSUBq, 4, 2, 0), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	{lower_sp(SQI, 0b1111, 7, 5), upper(MULq, 5, 5, 0), lower_sp(MOVE, 0b0110, 9, 5), upper(ADD, 5, 1, 5), lower_sp(MR32, 0b1111, 10, 5), upper(MULi, 5, 5, 0), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	// The lower writes the upper's dest: MOVE of the register onto
	// itself, LQI, LQ of x and z. The upper wins each whole (PCSX2
	// mVUsetCycles); LQI still bumps its vi. Each result is read by the
	// next upper, and the last is left at the end.
	{lower_sp(MOVE, 0b1111, 3, 3), upper(MULi, 3, 3, 0), lower_sp(LQI, 0b1111, 3, 6), upper(MSUBq, 3, 3, 0), lower_op(LQ, 0b1010, 3, 4, 0x7f5), upper(ADD, 3, 1, 2), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	// Hazard pairs in an E-bit pair and its successor, one case.
	{NOP_L, upper(ADD, 3, 1, 2), lower_sp(DIV, 0b0110, 1, 3), upper(MULq, 3, 3, 0) | E_BIT, lower_sp(MTIR, 3, 4, 3), upper(ADD, 3, 3, 1)},
	// The EFU's vector ops (dest xyz, or xyzw for ESUM), each read back
	// by MFP into its own register, part (xz) or whole.
	{
		lower_sp(MFP, 0b0101, 3, 0), NOP_U,
		lower_sp(ESADD, XYZ, 0, 1), NOP_U, lower_sp(MFP, 0b1010, 4, 0), NOP_U,
		lower_sp(ERSADD, XYZ, 0, 2), NOP_U, lower_sp(MFP, 0b1111, 5, 0), NOP_U,
		lower_sp(ELENG, XYZ, 0, 3), NOP_U, lower_sp(MFP, 0b1010, 6, 0), NOP_U,
		lower_sp(ERLENG, XYZ, 0, 4), NOP_U, lower_sp(MFP, 0b1111, 7, 0), NOP_U,
		lower_sp(EATANxy, 0b1100, 0, 5), NOP_U, lower_sp(MFP, 0b1010, 8, 0), NOP_U,
		lower_sp(EATANxz, 0b1010, 0, 6), NOP_U, lower_sp(MFP, 0b1111, 9, 0), NOP_U,
		lower_sp(ESUM, 0b1111, 0, 7), NOP_U, lower_sp(MFP, 0b1010, 10, 0), NOP_U,
		NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	// The scalar ops, on field x, y, z and w in turn (fsf in DIV's fs
	// select bits).
	{
		lower_sp(ESQRT, 0b0000, 0, 1), NOP_U, lower_sp(MFP, 0b1010, 3, 0), NOP_U,
		lower_sp(ERSQRT, 0b0001, 0, 2), NOP_U, lower_sp(MFP, 0b1111, 4, 0), NOP_U,
		lower_sp(ERCPR, 0b0010, 0, 3), NOP_U, lower_sp(MFP, 0b1010, 5, 0), NOP_U,
		lower_sp(ESIN, 0b0011, 0, 4), NOP_U, lower_sp(MFP, 0b1111, 6, 0), NOP_U,
		lower_sp(EATAN, 0b0001, 0, 5), NOP_U, lower_sp(MFP, 0b1010, 7, 0), NOP_U,
		lower_sp(EEXP, 0b0010, 0, 6), NOP_U, lower_sp(MFP, 0b1111, 8, 0), NOP_U,
		NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	// Hazard pairs: ESIN reads vf3.y from before the ADD that writes it;
	// MFP writes yw of vf3, which the MULi beside it writes too.
	{
		NOP_L, upper(ADD, 3, 1, 2), lower_sp(ESIN, 0b0001, 0, 3), upper(ADD, 3, 3, 1),
		lower_sp(MFP, 0b0101, 3, 0), upper(MULi, 3, 3, 0), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	// ILWR and ISWR on each field. vi4 = 0x7fff is the last quadword
	// of either VU's memory; one more wraps it to the first. vi6 is
	// random, so wraps too. ILWR.xyzw keeps w; ILWR to vi0 does nothing.
	{
		lower_op(IADDIU, 0xf, 4, 0, 0x7ff), NOP_U, lower_sp(ISWR, 0b1000, 3, 4), NOP_U,
		lower_sp(ILWR, 0b0100, 5, 4), NOP_U, lower_sp(ISWR, 0b0101, 7, 6), NOP_U,
		lower_op(0x40, 0, 4, 4, 1 << 6 | IADDI), NOP_U, lower_sp(ISWR, 0b0010, 11, 4), NOP_U,
		lower_sp(ILWR, 0b0010, 8, 4), NOP_U, lower_sp(ILWR, 0b1000, 10, 4), NOP_U,
		lower_sp(ILWR, 0b0001, 9, 6), NOP_U, lower_sp(ILWR, 0b1111, 12, 6), NOP_U,
		lower_sp(ILWR, 0b1111, 0, 6), NOP_U, NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	// vi3 = -1 and vi4 = 0x7fff through MFIR (sign-extended into xw of
	// vf3, yz of vf4) and IBLTZ and IBGEZ: on vi3 IBLTZ is taken and
	// IBGEZ is not, on vi4 the reverse. An IADDIU in each delay slot
	// always runs; the one after runs only when the branch is not taken.
	{
		lower_op(0x40, 0, 3, 0, 0x1f << 6 | IADDI), NOP_U, lower_op(IADDIU, 0xf, 4, 0, 0x7ff), NOP_U,
		lower_sp(MFIR, 0b1001, 3, 3), NOP_U,
		lower_op(IBLTZ, 0, 0, 3, 2), NOP_U, lower_op(IADDIU, 0, 5, 0, 1), NOP_U, lower_op(IADDIU, 0, 6, 0, 1), NOP_U,
		lower_op(IBGEZ, 0, 0, 3, 2), NOP_U, lower_op(IADDIU, 0, 7, 0, 1), NOP_U, lower_op(IADDIU, 0, 8, 0, 1), NOP_U,
		lower_op(IBLTZ, 0, 0, 4, 2), NOP_U, lower_op(IADDIU, 0, 9, 0, 1), NOP_U, lower_op(IADDIU, 0, 10, 0, 1), NOP_U,
		lower_op(IBGEZ, 0, 0, 4, 2), NOP_U, lower_op(IADDIU, 0, 11, 0, 1), NOP_U, lower_op(IADDIU, 0, 12, 0, 1), NOP_U,
		lower_sp(MFIR, 0b0110, 4, 4), NOP_U, NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	// MFIR and MFP with each dest mask, over the random old value: MFIR
	// vf<d> = vi<d>, MFP vf<15 + d> = P, for d in 1 to 15. The compiled ops
	// merge the dest lanes into the old quadword and store it whole.
	{
		lower_sp(MFIR, 1, 1, 1), NOP_U, lower_sp(MFIR, 2, 2, 2), NOP_U, lower_sp(MFIR, 3, 3, 3), NOP_U,
		lower_sp(MFIR, 4, 4, 4), NOP_U, lower_sp(MFIR, 5, 5, 5), NOP_U, lower_sp(MFIR, 6, 6, 6), NOP_U,
		lower_sp(MFIR, 7, 7, 7), NOP_U, lower_sp(MFIR, 8, 8, 8), NOP_U, lower_sp(MFIR, 9, 9, 9), NOP_U,
		lower_sp(MFIR, 10, 10, 10), NOP_U, lower_sp(MFIR, 11, 11, 11), NOP_U, lower_sp(MFIR, 12, 12, 12), NOP_U,
		lower_sp(MFIR, 13, 13, 13), NOP_U, lower_sp(MFIR, 14, 14, 14), NOP_U, lower_sp(MFIR, 15, 15, 15), NOP_U,
		lower_sp(MFP, 1, 16, 0), NOP_U, lower_sp(MFP, 2, 17, 0), NOP_U, lower_sp(MFP, 3, 18, 0), NOP_U,
		lower_sp(MFP, 4, 19, 0), NOP_U, lower_sp(MFP, 5, 20, 0), NOP_U, lower_sp(MFP, 6, 21, 0), NOP_U,
		lower_sp(MFP, 7, 22, 0), NOP_U, lower_sp(MFP, 8, 23, 0), NOP_U, lower_sp(MFP, 9, 24, 0), NOP_U,
		lower_sp(MFP, 10, 25, 0), NOP_U, lower_sp(MFP, 11, 26, 0), NOP_U, lower_sp(MFP, 12, 27, 0), NOP_U,
		lower_sp(MFP, 13, 28, 0), NOP_U, lower_sp(MFP, 14, 29, 0), NOP_U, lower_sp(MFP, 15, 30, 0), NOP_U,
		NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
}
// The DIV family's status bits. DIV vf1.x / vf0.x (I or D) with ADD; SQRT
// vf1.y with MULq, then RSQRT vf2.z / vf0.y (I or D) with MAX, which
// leaves status; DIV vf3.z / vf0.y with an E-bit MULq, after the ADD that
// writes vf3. Then DIV vf1.x / vf0.x (D, or I) with Q's wait reaching four
// inside the stall of the op after it, a DIV and a WAITQ, which then take
// its I and D before a DIV vf0.w / vf1.x (neither, but for vf1.x 0)
// replaces them: the end status keeps only the sticky bit, which a late
// merge would miss. Each runs on VU0 as it is, and on VU1 after an FSAND
// (status_first), so compiled VU1 code computes status there too.
PROGRAMS_DIV := [?][]u32 {
	{lower_sp(DIV, 0, 0, 1), upper(ADD, 3, 1, 2), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	{lower_sp(SQRT, 0b0100, 1, 0), upper(MULq, 3, 1, 0), lower_sp(RSQRT, 0b0110, 0, 2), upper(MAX, 4, 1, 2), NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	{NOP_L, upper(ADD, 3, 1, 2), lower_sp(DIV, 0b0110, 0, 3), upper(MULq, 3, 3, 0) | E_BIT, NOP_L, upper(ADD, 3, 3, 1)},
	{lower_sp(DIV, 0, 0, 1), NOP_U, lower_sp(DIV, 0b0011, 1, 0), NOP_U, NOP_L, NOP_U | E_BIT, NOP_L, NOP_U},
	{lower_sp(DIV, 0, 0, 1), NOP_U, lower_sp(WAITQ, 0, 0, 0), NOP_U, lower_sp(DIV, 0b0011, 1, 0), NOP_U | E_BIT, NOP_L, NOP_U},
}

// words after an FSAND into vi9, which makes compiled VU1 code compute
// status (recomp/vu reads_status).
status_first :: proc(words: []u32) -> []u32 {
	x := make([]u32, len(words) + 2)
	x[0], x[1] = fs_op(FSAND, 9, 0xfff), NOP_U
	copy(x[2:], words)
	return x
}

// Status I and D falling due in a compiled pair (recomp/vu set_due), on
// both units, with status reads around them. DIV vf1.x / vf0.x (I or D)
// with Q's wait reaching four at DIV +3, whose ADD writes status in the
// same pair, an FSAND after it and one two pairs later. The same DIV with
// FSANDs at DIV +3, +4 and +5. RSQRT vf2.z / vf0.y (I or D) with MAX, then
// a WAITQ with an ADD that stalls through four and takes the bits, an
// FSAND, and a DIV vf0.w / vf1.x with an ADD, read by an FSAND.
DIV_DUE := [?][]u32 {
	{
		lower_sp(DIV, 0, 0, 1), NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, upper(ADD, 3, 1, 2),
		fs_op(FSAND, 1, 0xfff), NOP_U, NOP_L, NOP_U, fs_op(FSAND, 2, 0xfff), NOP_U, NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	{
		lower_sp(DIV, 0, 0, 1), NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, fs_op(FSAND, 1, 0xfff), NOP_U,
		fs_op(FSAND, 2, 0xfff), NOP_U, fs_op(FSAND, 4, 0xfff), NOP_U, NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
	{
		lower_sp(RSQRT, 0b0110, 0, 2), upper(MAX, 4, 1, 2), NOP_L, NOP_U, lower_sp(WAITQ, 0, 0, 0), upper(ADD, 3, 1, 2),
		fs_op(FSAND, 1, 0xfff), NOP_U, lower_sp(DIV, 0b0011, 1, 0), upper(ADD, 5, 1, 2), fs_op(FSAND, 2, 0xfff), NOP_U,
		NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
}

// VU0 only.
PROGRAMS_VU0 := [?][]u32 {
	// The window onto VU1's registers (ps2/vu vu0_window_load), at
	// addresses with bit 0x400 set. LQ from vi0 - 0x3fb (0xfc05, slot 5:
	// VU1's vf5) and SQ to vi0 - 0x3f9 (vf7).
	// Through vi5 = 0x421, VU1's vi1: ILWR, then ISWR. Through vi6 = 0x434:
	// LQ of R, SQ.x to I, SQ to Q, SQ to P, LQ of status, TPC and the unused
	// slot 57. Through vi8 = 0x430: SQI to status, dropped, SQD back to it,
	// LQD of VU1's vi15. Through vi10 = 0x400: SQ to vf0, dropped, SQ.yz to
	// vf1 and LQ at vi10 + 0x47, a mirror of vf7. Last LQ, SQ, ILW and ISW
	// through the random vi3, vi4, vi12 and vi14, in the window or not.
	{
		lower_op(LQ, 0xf, 3, 0, 0x405), NOP_U, lower_op(SQ, 0xf, 0, 4, 0x407), NOP_U,
		lower_op(IADDIU, 0, 5, 0, 0x421), NOP_U, lower_sp(ILWR, 0b1000, 7, 5), NOP_U, lower_sp(ISWR, 0b1000, 9, 5), NOP_U,
		lower_op(IADDIU, 0, 6, 0, 0x434), NOP_U, lower_op(LQ, 0xf, 10, 6, 0), NOP_U, lower_op(SQ, 0b1000, 6, 11, 1), NOP_U,
		lower_op(SQ, 0xf, 6, 12, 2), NOP_U, lower_op(SQ, 0xf, 6, 21, 3), NOP_U, lower_op(LQ, 0xf, 19, 6, 0x7fc), NOP_U,
		lower_op(LQ, 0xf, 20, 6, 6), NOP_U, lower_op(LQ, 0xf, 22, 6, 5), NOP_U,
		lower_op(IADDIU, 0, 8, 0, 0x430), NOP_U, lower_sp(SQI, 0xf, 8, 13), NOP_U, lower_sp(SQD, 0xf, 8, 14), NOP_U,
		lower_sp(LQD, 0xf, 15, 8), NOP_U,
		lower_op(IADDIU, 0, 10, 0, 0x400), NOP_U, lower_op(SQ, 0xf, 10, 1, 0), NOP_U, lower_op(SQ, 0b0110, 10, 2, 1), NOP_U,
		lower_op(LQ, 0xf, 16, 10, 0x47), NOP_U,
		lower_op(LQ, 0xf, 17, 3, 0), NOP_U, lower_op(SQ, 0xf, 4, 18, 0), NOP_U,
		lower_op(ILW, 0b0100, 11, 12, 0), NOP_U, lower_op(ISW, 0b1001, 13, 14, 0), NOP_U,
		NOP_L, NOP_U | E_BIT, NOP_L, NOP_U,
	},
}
// Clamp elision. Clamped results (ADD, MUL, ITOF, and MAX of two) feed
// later operands; MOVE.xy and FTOI make lanes unclamped again. The loop
// back to 0x10 runs four times, as its IBNE reads vi1 from before the
// IADDI (the branch VI delay); 0x48 is a second entry, a label the elision
// must keep.
MUL :: 0x2a
MADD :: 0x29
ADDx :: 0x00
ADDw :: 0x03
ITOF0 :: 0x10
FTOI0 :: 0x14
OPMULA :: 0x2e
IBNE :: 0x29
ELIDE := []u32 {
	lower_op(IADDIU, 0, 1, 0, 3), upper(ADD, 3, 1, 2),
	NOP_L, upper(MUL, 4, 3, 3),
	NOP_L, upper(ADDx, 5, 4, 3), // 0x10, the loop
	lower_sp(MOVE, 0b0110, 4, 5), upper(MUL, 6, 5, 5),
	lower_sp(MOVE, 0b1100, 6, 20), upper(MAX, 7, 5, 0),
	lower_op(0x40, 0, 1, 1, 0x1f << 6 | IADDI), upper_sp(FTOI0, 15, 5, 7),
	lower_op(IBNE, 0, 1, 0, 0x7fb), upper(MUL, 8, 7, 5),
	lower_sp(MOVE, 15, 14, 9), upper(ADD, 9, 6, 4),
	NOP_L, upper_sp(ITOF0, 15, 10, 11),
	NOP_L, upper(ADDw, 12, 10, 10), // 0x48, the second entry
	NOP_L, upper_sp(OPMULA, XYZ, 10, 12),
	NOP_L, upper(MADD, 13, 12, 10) | E_BIT,
	NOP_L, NOP_U,
}
ELIDE_ENTRIES := []u32{0, 0x48}
ELIDE_PCS := []u32{0, 0x48, 0x50}
ELIDE_LEAVES := []u32{0x08, 0x50}
AT_0 := []u32{0}

// Late flags: a flag read sees the flags after the pair four back. vi15 =
// 0x7fff masks MAC; MUL writes a MAC other than ADD's. Each read lands at
// another depth behind the writes, so each sees another value.
CLIP :: 0x1f
B :: 0x20
fmand :: proc "contextless" (t: u32) -> u32 {return 0x1a << 25 | t << 16 | 15 << 11}
fcget :: proc "contextless" (t: u32) -> u32 {return 0x1c << 25 | t << 16}
VI15 :: 0x08 << 25 | 0xf << 21 | 15 << 16 | 0x7ff // IADDIU vi15, vi0, 0x7fff
FCAND_ALL :: 0x12 << 25 | 0xfff // FCAND vi1, 0xfff
// MAC written in pairs 0 and 1, read in pairs 1 to 6.
LATE_MAC := []u32 {
	VI15, upper(ADD, 3, 1, 2),
	fmand(3), upper(MUL, 4, 1, 2),
	fmand(4), NOP_U,
	fmand(5), NOP_U,
	fmand(6), NOP_U,
	fmand(7), NOP_U,
	fmand(8), NOP_U | E_BIT,
	NOP_L, NOP_U,
}
// Clip written by the CLIPs in pairs 0 and 1, read beside them first.
LATE_CLIP := []u32 {
	fcget(3), upper_sp(CLIP, XYZ, 2, 1),
	fcget(4), upper_sp(CLIP, XYZ, 1, 2),
	fcget(5), NOP_U,
	fcget(6), NOP_U,
	FCAND_ALL, NOP_U,
	fcget(7), NOP_U,
	fcget(8), NOP_U | E_BIT,
	NOP_L, NOP_U,
}
// A branch over pair 4 into the window: the delay counts the pairs run,
// so the target's read sees pair 0's MAC, which only the shift in the
// delay slot moves to where it reads (the fall-through reads nothing).
LATE_BRANCH := []u32 {
	VI15, upper(ADD, 3, 1, 2),
	NOP_L, NOP_U,
	lower_op(B, 0, 0, 0, 2), upper(MUL, 4, 1, 2),
	fmand(3), NOP_U,
	NOP_L, upper(ADD, 5, 1, 1),
	fmand(5), NOP_U,
	fmand(6), NOP_U,
	fmand(7), NOP_U,
	fmand(8), NOP_U | E_BIT,
	NOP_L, NOP_U,
}
// Entries inside the window, between the writes and the reads: the run
// starts with every older value equal to the newest.
LATE_MAC_PCS := []u32{0, 0x08, 0x10, 0x18}
LATE_CLIP_PCS := []u32{0, 0x08, 0x10, 0x20}
LATE_BRANCH_PCS := []u32{0, 0x18, 0x20, 0x28}
// A B's delay slot whose fall-through reads MAC. From 0 the B at pair 2
// jumps to pair 6, whose reads need what the slot shifts; the fall-through
// at pair 4 needs another depth, which only a run that enters the slot
// another way needs: from 0x58 the B at pair 12 jumps into the slot.
LATE_BRANCH_FALL := []u32 {
	VI15, upper(ADD, 3, 1, 2),
	NOP_L, upper(MUL, 4, 1, 2),
	lower_op(B, 0, 0, 0, 3), upper(ADD, 5, 1, 1),
	NOP_L, NOP_U,
	fmand(3), NOP_U | E_BIT,
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	fmand(5), NOP_U,
	fmand(6), NOP_U,
	fmand(7), NOP_U | E_BIT,
	NOP_L, NOP_U,
	VI15, upper(ADD, 3, 1, 2),
	lower_op(B, 0, 0, 0, 0x7f6), upper(MUL, 4, 1, 2),
	NOP_L, upper(ADD, 5, 1, 1),
}
LATE_BRANCH_FALL_PCS := []u32{0, 0x18, 0x30, 0x58}

// Q latency: DIV and SQRT write Q 7 pairs after issue, RSQRT 13; MULq
// vf<n>, vf2 reads it. DIV vf0.w / vf1.x, SQRT vf1.y, RSQRT vf0.w / vf1.w.
WAITQ :: 0x3b
Q_DIV := lower_sp(DIV, 0b0011, 1, 0)
Q_SQRT := lower_sp(SQRT, 0b0100, 1, 0)
Q_RSQRT := lower_sp(RSQRT, 0b1111, 1, 0)
mulq :: proc "contextless" (fd: u32) -> u32 {return upper(MULq, fd, 2, 0)}
// Reads in the issuing pair, at DIV +1, +6 and +7, at RSQRT +12 and +13,
// with a DIV that lands the SQRT before it, a WAITQ that lands the DIV,
// and an RSQRT left pending at the E bit.
Q_LAT := []u32 {
	Q_DIV, mulq(3),
	NOP_L, mulq(4),
	NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U,
	NOP_L, mulq(5),
	NOP_L, mulq(6), // 0x38
	Q_RSQRT, mulq(7),
	NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U,
	NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U, NOP_L, NOP_U,
	NOP_L, mulq(8),
	NOP_L, mulq(9),
	Q_SQRT, mulq(10),
	Q_DIV, mulq(11), // 0xb8
	lower_sp(WAITQ, 0, 0, 0), mulq(12),
	Q_RSQRT, mulq(13) | E_BIT,
	NOP_L, mulq(14),
}
// A branch over pair 3 into the window: the target's reads are the pairs
// run, so pair 7 is DIV +6 and pair 8 DIV +7.
Q_BRANCH := []u32 {
	Q_DIV, NOP_U,
	lower_op(B, 0, 0, 0, 2), NOP_U,
	NOP_L, mulq(3),
	NOP_L, mulq(4),
	NOP_L, mulq(5), // 0x20
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	NOP_L, mulq(6),
	NOP_L, mulq(7) | E_BIT,
	NOP_L, mulq(8),
}
// A loop whose DIV issues with the last iteration's pending. Its IBNE
// reads vi1 from before the IADDI, and on the first run from before the
// IADDIU too (the branch VI delay).
Q_LOOP := []u32 {
	lower_op(IADDIU, 0, 1, 0, 3), NOP_U,
	Q_DIV, mulq(3), // 0x08, the loop
	lower_op(0x40, 0, 1, 1, 0x1f << 6 | IADDI), mulq(4),
	lower_op(IBNE, 0, 1, 0, 0x7fd), mulq(5),
	NOP_L, mulq(6),
	NOP_L, mulq(7) | E_BIT,
	NOP_L, NOP_U,
}
Q_LAT_PCS := []u32{0, 0x08, 0x38, 0xb8}
Q_BRANCH_PCS := []u32{0, 0x10, 0x20}

// Stalls: WAITQ, and a Q op issued while Q is pending, stall until Q lands,
// and the late flags age through the stall. ADD's MAC, written at DIV +1,
// is four pairs back once WAITQ has stalled to DIV +7, so FMAND sees it.
// The end status holds D and I, set by the pair after Q's wait drops to
// four, here inside the WAITQ's stall (no FSAND: a status read is left to
// the interpreter). The last DIV is left
// pending at the E bit.
WAITP :: 0x7b
Q_STALL := []u32 {
	VI15, NOP_U,
	Q_DIV, NOP_U,
	NOP_L, upper(ADD, 3, 1, 2),
	lower_sp(WAITQ, 0, 0, 0), NOP_U,
	fmand(4), mulq(5), // 0x20
	NOP_L, NOP_U,
	Q_RSQRT, NOP_U,
	Q_DIV, NOP_U, // stalls on the RSQRT
	NOP_L, mulq(6), // 0x40
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	NOP_L, mulq(7) | E_BIT,
	NOP_L, NOP_U,
}
// Status reads. SUB sets Z, and sticky Z, on every lane; ADD then clears
// Z but not the sticky bit. A read sees status, sticky bits included, as
// it was four pairs back (vu_lower; PCSX2 microVU's sFLAG.read), so the
// FSAND one pair after the SUB sees none of it and the one four after it
// sees Z and sticky Z. Compiled VU1
// code computes status here, exact at each read (a pair it leaves to the
// interpreter) and at the E bit; from 0x10 and 0x28 every older status is
// the newest.
SUB :: 0x2c
FS_READ := []u32 {
	NOP_L, upper(SUB, 3, 1, 1),
	fs_op(FSAND, 1, 0xfff), NOP_U,
	NOP_L, upper(ADD, 4, 1, 2),
	NOP_L, NOP_U,
	fs_op(FSAND, 5, 0xfff), NOP_U, // 0x20
	fs_op(FSEQ, 6, 0), NOP_U,
	NOP_L, upper(SUB, 7, 2, 2),
	fs_op(FSOR, 8, 0xf3f), NOP_U,
	NOP_L, upper(ADD, 9, 2, 1) | E_BIT, // 0x40
	NOP_L, NOP_U,
}
FS_READ_PCS := []u32{0, 0x10, 0x28}

// A sticky read of an op whose status the next op writes over: SUB sets
// Z, and sticky Z, on every lane; the ADD right after clears Z but not the
// sticky bit, which the FSAND five pairs on must see. With every status
// bit kept, an upper op that writes MAC does not end the demand on status
// (recomp/vu analyze), so the SUB's status is computed.
FS_STICKY := []u32 {
	NOP_L, upper(SUB, 3, 1, 1),
	NOP_L, upper(ADD, 4, 1, 2),
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	NOP_L, NOP_U, // 0x20
	fs_op(FSAND, 1, 0xfc0), NOP_U,
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}

// Reads of S, and Z and S, alone (FSAND 0x002, 0x003), after chains of
// upper ops, some with part of the dest: compiled VU1 code keeps only
// status bits 0-3 (recomp/vu STATUS_LOW), which the last upper op that
// writes MAC as a read sees sets whole, so the upper ops between are left
// without status; each read must see what the interpreter's does.
FS_LOW := []u32 {
	NOP_L, upper(SUB, 3, 1, 1),
	NOP_L, upper(ADD, 4, 1, 2),
	fs_op(FSAND, 1, 0x002), NOP_U,
	NOP_L, upper(MUL, 5, 2, 2) &~ (0b0111 << 21), // 0x18, x alone
	NOP_L, upper(SUB, 6, 2, 1),
	fs_op(FSAND, 2, 0x002), NOP_U, // 0x28
	NOP_L, upper(ADD, 7, 1, 3) &~ (0b1000 << 21), // yzw
	NOP_L, NOP_U,
	fs_op(FSAND, 5, 0x003), NOP_U, // 0x40
	NOP_L, upper(MUL, 8, 1, 2),
	fs_op(FSAND, 10, 0x002), upper(ADD, 9, 2, 3) | E_BIT, // 0x50
	NOP_L, NOP_U,
}
FS_LOW_PCS := []u32{0, 0x18, 0x30}

// FSSET in the pair of a SUB that sets Z: the FSAND four pairs after sees
// the SUB's Z with FSSET's sticky D (vu_pair keeps the upper's bits).
FSSET_PAIR := []u32 {
	fs_op(FSSET, 0, 0x800), upper(SUB, 3, 1, 1),
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	fs_op(FSAND, 1, 0xfff), NOP_U, // 0x20
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}
FSSET_PAIR_PCS := []u32{0, 0x20}

// Status reads of each kind (all bits, sticky bits, Z and S alone, FSEQ
// and FSOR over all) at 0-4 pairs after the upper ops that set status,
// and an FSSET of sticky bits with FSANDs at 1-4 pairs after (STEP 48:
// 0xc78, 0xc48): compiled code reads old_status[2] as the interpreter
// does, sticky bits included.
FS_DEPTH := []u32 {
	NOP_L, upper(SUB, 3, 1, 1),
	fs_op(FSAND, 1, 0xfff), upper(ADD, 4, 1, 2),
	fs_op(FSEQ, 2, 0x041), NOP_U,
	fs_op(FSOR, 3, 0x0f0), upper(SUB, 5, 2, 2), // 0x18
	fs_op(FSAND, 4, 0x002), NOP_U,
	fs_op(FSSET, 0, 0x400), upper(MUL, 6, 1, 2), // 0x28
	fs_op(FSAND, 5, 0xc78), NOP_U,
	fs_op(FSAND, 6, 0xc48), NOP_U,
	fs_op(FSOR, 7, 0x03f), NOP_U, // 0x40
	fs_op(FSAND, 8, 0xc78), NOP_U,
	fs_op(FSEQ, 9, 0x041), NOP_U,
	fs_op(FSAND, 10, 0xfff), NOP_U | E_BIT,
	NOP_L, NOP_U,
}
FS_DEPTH_PCS := []u32{0, 0x18, 0x28, 0x40}

// FCSET twice with the same value, the second beside a CLIP: FCSET wins, so
// the FCGET four pairs after the CLIP sees 0x15 (vu_pair).
FCSET :: 0x11
FCSET_PAIR := []u32 {
	FCSET << 25 | 0x15, NOP_U,
	FCSET << 25 | 0x15, upper_sp(CLIP, XYZ, 2, 1),
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	fcget(3), NOP_U, // 0x28
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}
FCSET_PAIR_PCS := []u32{0, 0x08}

// WAITP, an EFU op issued while P is pending, and MFP after each.
P_STALL := []u32 {
	lower_sp(ESQRT, 0, 0, 1), NOP_U,
	NOP_L, upper(ADD, 3, 1, 2),
	lower_sp(WAITP, 0, 0, 0), NOP_U,
	lower_sp(MFP, 0b1111, 4, 0), NOP_U,
	lower_sp(ERCPR, 0, 0, 2), NOP_U, // 0x20
	lower_sp(ESQRT, 0, 0, 3), NOP_U, // stalls on the ERCPR
	lower_sp(MFP, 0b1111, 5, 0), NOP_U,
	lower_sp(ERCPR, 0, 0, 4), NOP_U | E_BIT, // pending at the E bit
	NOP_L, NOP_U,
}
Q_STALL_PCS := []u32{0, 0x18, 0x38}
P_STALL_PCS := []u32{0, 0x10, 0x28}

// The branch VI delay (ps2/vu vi_branch). Each part's branch skips the
// pair after its delay slot when taken; vi3 counts the delay slots run.
//   0x38: IADDIU vi1 += 1, then IBNE vi1, vi2 (6): taken on the old 5.
//   0x58: three IADDIU vi5 += 1 from 7, then IBEQ vi5, vi7 (7): taken on
//         the value before the first, at a jump target.
//   0x88: FSAND vi9, then IADDIU vi9 += 1, then IBNE vi9, vi0: the FSAND
//         ends the look back at its 0, so not taken; vi8 = 1.
//   0xb0: vi10 = 0xd0 / 8, then JR vi10: JR reads the new value; the old
//         one, set at the start, would run the pair at 0xc8, which sets
//         vi11. Entered past the start, the target is still 0xd0.
//   0xd0: vi12 = 1, then B over a pair whose delay slot adds 1, then
//         IADDIU vi12 += 1 and IBNE vi12, vi13 (2): the jump starts a
//         block, so the slot's write is not looked back to: not taken on
//         2; vi14 = 1.
IBEQ :: 0x28
JR :: 0x24
DELAY := []u32 {
	lower_op(IADDIU, 0, 1, 0, 5), NOP_U,
	lower_op(IADDIU, 0, 2, 0, 6), NOP_U,
	lower_op(IADDIU, 0, 5, 0, 7), NOP_U,
	lower_op(IADDIU, 0, 7, 0, 7), NOP_U,
	lower_op(IADDIU, 0, 9, 0, 3), NOP_U,
	lower_op(IADDIU, 0, 13, 0, 2), NOP_U,
	lower_op(IADDIU, 0, 10, 0, 0xd0 / 8 - 1), NOP_U,
	lower_op(IADDIU, 0, 1, 1, 1), NOP_U, // 0x38
	lower_op(IBNE, 0, 1, 2, 2), NOP_U,
	lower_op(IADDIU, 0, 3, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 4, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U, // 0x58
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U,
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U,
	lower_op(IBEQ, 0, 5, 7, 2), NOP_U,
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 6, 0, 1), NOP_U,
	fs_op(FSAND, 9, 0), NOP_U, // 0x88
	lower_op(IADDIU, 0, 9, 9, 1), NOP_U,
	lower_op(IBNE, 0, 9, 0, 2), NOP_U,
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 8, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 10, 0, 0xd0 / 8), NOP_U, // 0xb0
	lower_op(JR, 0, 0, 10, 0), NOP_U,
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 11, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 12, 0, 1), NOP_U, // 0xd0
	lower_op(B, 0, 0, 0, 2), NOP_U,
	lower_op(IADDIU, 0, 12, 12, 1), NOP_U,
	lower_op(IADDIU, 0, 12, 12, 5), NOP_U,
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 12, 12, 1), NOP_U,
	lower_op(IBNE, 0, 12, 13, 2), NOP_U,
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 14, 0, 1), NOP_U,
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}
// Entries at each part, and inside the first two windows.
DELAY_PCS := []u32{0, 0x38, 0x48, 0x58, 0x60, 0x88, 0xb0, 0xd0, 0xf8}

// Branches whose delay slot writes a VI (recomp/vu on_flags). Each part's
// branch skips the pair after its slot when taken; vi3 counts the slots.
//   0x30: IBNE vi1, vi2 (5, 6), slot IADDIU vi3: no source, so compiled
//         code compares after the slot on the flags; taken, vi4 stays.
//   0x48: IBGEZ vi1 (5), the same slot: taken, vi8 stays.
//   0x60: IBNE vi5, vi6 (5, 5), slot IADDIU vi5 += 1: the branch reads
//         the 5 from before its slot, so not taken (the 6 after would
//         take it); vi9 = 1.
//   0x78: IBGEZ vi7 (0), slot ISUBIU vi7 -= 1: taken on the 0 (not on
//         the -1 after); vi10 stays.
SLOT_VI := []u32 {
	lower_op(IADDIU, 0, 1, 0, 5), NOP_U,
	lower_op(IADDIU, 0, 2, 0, 6), NOP_U,
	lower_op(IADDIU, 0, 5, 0, 5), NOP_U,
	lower_op(IADDIU, 0, 6, 0, 5), NOP_U,
	lower_op(IADDIU, 0, 7, 0, 0), NOP_U,
	NOP_L, NOP_U,
	lower_op(IBNE, 0, 1, 2, 2), NOP_U, // 0x30
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 4, 0, 1), NOP_U,
	lower_op(IBGEZ, 0, 0, 1, 2), NOP_U, // 0x48
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 8, 0, 1), NOP_U,
	lower_op(IBNE, 0, 5, 6, 2), NOP_U, // 0x60
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U,
	lower_op(IADDIU, 0, 9, 0, 1), NOP_U,
	lower_op(IBGEZ, 0, 0, 7, 2), NOP_U, // 0x78
	lower_op(ISUBIU, 0, 7, 7, 1), NOP_U,
	lower_op(IADDIU, 0, 10, 0, 1), NOP_U,
	NOP_L, NOP_U | E_BIT, // 0x90
	NOP_L, NOP_U,
}
// Entries at each part, which then reads the VIs it is entered with.
SLOT_VI_PCS := []u32{0, 0x30, 0x48, 0x60, 0x78}

// The branch VI delay worked out at compile time (recomp/vu
// fix_branches), entered at 0 only: the four pairs before each of the
// first four branches run in a line, the last's hold a jump target. Each
// branch picks a path the wrong value would not; vi3 counts delay slots.
//   0x40: IADDIU vi1 += 1, then IBNE vi1, vi2 (6): taken on the old 5;
//         vi4 = 1 if not.
//   0x80: two IADDIU vi5 += 1 from 7, then IBEQ vi5, vi6 (9): not taken
//         on the 7 before both; vi7 = 1.
//   0xb8: FSAND vi9 (0) after IADDIU vi9 += 1 from 3, then IBNE vi9,
//         vi0: the FSAND ends the look back, so not taken on its 0 (the 3
//         before the add would take it); vi8 = 1.
//   0x100: IADDIU vi10 += 1 right after a delay slot and again before
//         IBEQ vi10, vi11 (1): taken on the 1 before the first; vi7 += 2
//         if not.
//   0x140: IADDIU vi12 = 4 and += 1, then IBEQ vi12, vi13 (5), with a
//         jump target (0x130) between them: first not taken on the 2
//         from before; the IBEQ at 0x158 back to 0x130 (once: vi14 counts
//         the laps) runs the add again, and the branch, looking back to
//         the jump, is taken on 5. vi7 += 4 on each lap not taken there,
//         vi15 = 1 at the end.
FIX := []u32 {
	lower_op(IADDIU, 0, 1, 0, 5), NOP_U,
	lower_op(IADDIU, 0, 2, 0, 6), NOP_U,
	lower_op(IADDIU, 0, 12, 0, 2), NOP_U,
	lower_op(IADDIU, 0, 13, 0, 5), NOP_U,
	lower_op(IADDIU, 0, 14, 0, 0), NOP_U, // 0x20
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 9, 0, 3), NOP_U, // 0x30
	lower_op(IADDIU, 0, 1, 1, 1), NOP_U,
	lower_op(IBNE, 0, 1, 2, 2), NOP_U, // 0x40
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 4, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 5, 0, 7), NOP_U, // 0x58
	lower_op(IADDIU, 0, 6, 0, 9), NOP_U,
	lower_op(IADDIU, 0, 11, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U,
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U,
	lower_op(IBEQ, 0, 5, 6, 2), NOP_U, // 0x80
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 7, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 10, 0, 1), NOP_U, // 0x98
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 9, 9, 1), NOP_U,
	fs_op(FSAND, 9, 0), NOP_U,
	lower_op(IBNE, 0, 9, 0, 2), NOP_U, // 0xb8
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 8, 0, 1), NOP_U,
	lower_op(IBEQ, 0, 0, 0, 1), NOP_U, // 0xd0, to the pair after its slot
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 10, 10, 1), NOP_U, // 0xe0
	NOP_L, NOP_U,
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 10, 10, 1), NOP_U,
	lower_op(IBEQ, 0, 10, 11, 2), NOP_U, // 0x100
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 7, 7, 2), NOP_U,
	NOP_L, NOP_U, // 0x118
	lower_op(IADDIU, 0, 12, 0, 4), NOP_U,
	NOP_L, NOP_U,
	NOP_L, NOP_U, // 0x130
	lower_op(IADDIU, 0, 12, 12, 1), NOP_U,
	lower_op(IBEQ, 0, 12, 13, 4), NOP_U, // 0x140
	lower_op(IADDIU, 0, 14, 14, 1), NOP_U,
	lower_op(IADDIU, 0, 7, 7, 4), NOP_U,
	lower_op(IBEQ, 0, 14, 11, 0x7fa), NOP_U, // 0x158, to 0x130
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 15, 0, 1), NOP_U, // 0x168
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}

// IAND vi d = vi s & vi t.
iand :: proc "contextless" (d, s, t: u32) -> u32 {return lower_op(0x40, 0, t, s, d << 6 | 0x34)}

// An IBNE chain three pairs apart, as SotC's Vu1_89 has one: each branch
// after the first holds the one before and its delay slot in its window,
// so fix_branches works its VI delay out only on the path that falls
// through every branch there. Entered at 0, nine laps (the loop's IBNE
// sees vi14 before its add): lap L takes the first on L&1, the second on
// L&2 and the third on L&4, each a branch taken on some laps and not on
// the rest. The second and third read a VI the pair before them adds 1
// to, which they must not see: with it the second would be taken on
// every lap and the third too. Delay slots add 1, 2 and 4 to vi3; vi6
// counts the laps through all three.
FIX_CHAIN := []u32 {
	lower_op(IADDIU, 0, 14, 0, 0), NOP_U,
	lower_op(IADDIU, 0, 15, 0, 8), NOP_U,
	lower_op(IADDIU, 0, 13, 0, 1), NOP_U,
	lower_op(IADDIU, 0, 12, 0, 2), NOP_U,
	lower_op(IADDIU, 0, 11, 0, 4), NOP_U, // 0x20
	NOP_L, NOP_U,
	iand(8, 14, 13), NOP_U, // 0x30, the loop
	iand(9, 14, 12), NOP_U,
	iand(10, 14, 11), NOP_U, // 0x40
	NOP_L, NOP_U,
	NOP_L, NOP_U, // 0x50
	NOP_L, NOP_U,
	NOP_L, NOP_U, // 0x60
	lower_op(IBNE, 0, 8, 0, 8), NOP_U, // to 0xb0
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U, // 0x70
	lower_op(IADDIU, 0, 9, 9, 1), NOP_U,
	lower_op(IBNE, 0, 9, 0, 5), NOP_U, // 0x80, to 0xb0
	lower_op(IADDIU, 0, 3, 3, 2), NOP_U,
	lower_op(IADDIU, 0, 10, 10, 1), NOP_U, // 0x90
	lower_op(IBNE, 0, 10, 0, 2), NOP_U, // to 0xb0
	lower_op(IADDIU, 0, 3, 3, 4), NOP_U, // 0xa0
	lower_op(IADDIU, 0, 6, 6, 1), NOP_U,
	lower_op(IADDIU, 0, 14, 14, 1), NOP_U, // 0xb0
	lower_op(IBNE, 0, 14, 15, 0x7ee), NOP_U, // to 0x30
	NOP_L, NOP_U, // 0xc0
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}

// A branch whose window holds a jump target, which fix_branches must
// refuse: the IBEQ at 0x40 (taken on lap 3 alone) skips the IADDIU vi1 at
// 0x50 to the one at 0x58. The IBEQ vi1, vi13 (3) at 0x60 sees neither
// add on either path, so it sees the lap and is taken on lap 3 alone.
// Worked out as if it fell through, it would compare the vi1 saved at
// 0x50, last on lap 2, and not be taken. Entered at 0, seven laps (the
// loop's IBNE sees vi14 before its add); vi6 counts the laps the 0x60
// branch is not taken.
FIX_INTO := []u32 {
	lower_op(IADDIU, 0, 14, 0, 0), NOP_U,
	lower_op(IADDIU, 0, 15, 0, 6), NOP_U,
	lower_op(IADDIU, 0, 13, 0, 3), NOP_U,
	lower_op(IADDIU, 0, 1, 0, 0), NOP_U,
	NOP_L, NOP_U, // 0x20
	NOP_L, NOP_U,
	lower_op(IADDIU, 0, 1, 14, 0), NOP_U, // 0x30, the loop
	NOP_L, NOP_U,
	lower_op(IBEQ, 0, 14, 13, 2), NOP_U, // 0x40, to 0x58
	lower_op(IADDIU, 0, 3, 3, 1), NOP_U,
	lower_op(IADDIU, 0, 1, 1, 1), NOP_U, // 0x50
	lower_op(IADDIU, 0, 1, 1, 2), NOP_U,
	lower_op(IBEQ, 0, 1, 13, 2), NOP_U, // 0x60, to 0x78
	lower_op(IADDIU, 0, 5, 5, 1), NOP_U,
	lower_op(IADDIU, 0, 6, 6, 1), NOP_U, // 0x70
	lower_op(IADDIU, 0, 14, 14, 1), NOP_U,
	NOP_L, NOP_U, // 0x80
	lower_op(IBNE, 0, 14, 15, 0x7f4), NOP_U, // to 0x30
	NOP_L, NOP_U, // 0x90
	NOP_L, NOP_U | E_BIT,
	NOP_L, NOP_U,
}

// Round toward zero (recomp/vu round_zero_span): 27 add and mul ops to
// one each of DIV, ITOF and ESADD, so the span runs its add and mul in
// RZ and those three in round to nearest. MADD, MSUB and OPMSUB take the
// product's FLT_MAX check; random operands overflow it often. The WAITQ
// stalls on the DIV, a call out to vu.wait the host must take in round to
// nearest (tests/vu_native wait_check).
MSUB :: 0x2d
OPMSUB :: 0x2e
RZ_MIX := []u32 {
	lower_sp(DIV, 0b0110, 1, 2), upper(MUL, 3, 1, 2),
	lower_sp(WAITQ, 0, 0, 0), upper(ADD, 4, 3, 1),
	lower_sp(ESADD, XYZ, 0, 4), upper(MADD, 5, 4, 2),
	NOP_L, upper(MSUB, 6, 5, 3),
	NOP_L, upper(OPMSUB, 7, 6, 5),
	NOP_L, upper(SUB, 8, 7, 1),
	NOP_L, upper(MULq, 9, 8, 0),
	NOP_L, upper_sp(ITOF0, 15, 10, 11),
	NOP_L, upper(MUL, 12, 9, 10),
	NOP_L, upper(MADD, 13, 12, 4),
	NOP_L, upper(ADDx, 14, 13, 12),
	NOP_L, upper(MSUB, 15, 14, 2),
	NOP_L, upper(MULi, 16, 15, 0),
	NOP_L, upper(ADD, 17, 16, 3),
	NOP_L, upper(MADD, 18, 17, 9),
	NOP_L, upper(OPMSUB, 19, 18, 17),
	lower_sp(MFP, 0b1111, 20, 0), upper(MUL, 21, 19, 18),
	NOP_L, upper(SUB, 22, 21, 13),
	NOP_L, upper(MADD, 23, 22, 14),
	NOP_L, upper(MSUB, 24, 23, 15),
	NOP_L, upper(ADDw, 25, 24, 20),
	NOP_L, upper(MUL, 26, 25, 24),
	NOP_L, upper(MADD, 27, 26, 21),
	NOP_L, upper(OPMSUB, 28, 27, 26),
	NOP_L, upper(ADD, 29, 28, 22),
	NOP_L, upper(MSUB, 30, 29, 23),
	NOP_L, upper(MUL, 31, 30, 27) | E_BIT,
	NOP_L, NOP_U,
}

// round_zero_span's ratio, either side of 5 to 1: RZ_EDGE has 12 add and
// mul ops to two near ops (two ESADDs; ITOF is not one), 6 to 1, and runs
// in round toward zero; RZ_UNDER has 8 to the same two, 4 to 1, and stays
// at round to nearest (tests/vu_native round_zero_spans).
RZ_EDGE := []u32 {
	lower_sp(ESADD, XYZ, 0, 4), upper(ADD, 16, 3, 1),
	NOP_L, upper(MUL, 17, 16, 2),
	NOP_L, upper(MADD, 18, 17, 3),
	NOP_L, upper(SUB, 19, 18, 1),
	NOP_L, upper(MUL, 20, 19, 17),
	NOP_L, upper(ADDx, 21, 20, 18),
	lower_sp(ESADD, XYZ, 0, 5), upper_sp(ITOF0, 15, 10, 11),
	NOP_L, upper(MSUB, 22, 21, 10),
	NOP_L, upper(ADD, 23, 22, 4),
	NOP_L, upper(MUL, 24, 23, 22),
	NOP_L, upper(MADD, 25, 24, 21),
	NOP_L, upper(SUB, 26, 25, 23),
	NOP_L, upper(MUL, 27, 26, 25) | E_BIT,
	NOP_L, NOP_U,
}
RZ_UNDER := []u32 {
	lower_sp(ESADD, XYZ, 0, 4), upper(ADD, 16, 3, 1),
	NOP_L, upper(MUL, 17, 16, 2),
	NOP_L, upper(MADD, 18, 17, 3),
	NOP_L, upper(SUB, 19, 18, 1),
	lower_sp(ESADD, XYZ, 0, 5), upper_sp(ITOF0, 15, 10, 11),
	NOP_L, upper(MSUB, 22, 19, 10),
	NOP_L, upper(ADD, 23, 22, 4),
	NOP_L, upper(MUL, 24, 23, 22),
	NOP_L, upper(MADD, 25, 24, 17) | E_BIT,
	NOP_L, NOP_U,
}

// Q and P read at every distance from their issue, and after a stall at
// every distance (the FDIV unit's and EFU's latency, card 111). Each ends
// with an E bit:
// - DIV vf0.w / vf1.x (Q_DIV), SQRT and RSQRT, then MULq into vf<3 + d> at
//   each distance d up to the latency + 2, and an FSAND of status into a VI
//   beside each, so I and D are read at each distance; RSQRT's reads need
//   two programs, the second's FSANDs at the later distances.
// - The same DIV and RSQRT with a WAITQ at distance s (1 to the latency +
//   1) beside a MULq, then a MULq and FSANDs into vi3-vi7 at s + 1 to s + 5,
//   so the flags read after the stall age through it.
// - ESQRT and ESIN, then MFP into vf<3 + d> at each distance d up to the
//   latency + 2; ESIN's need two programs.
// - ESQRT with a WAITP at distance s (1 to 13) and an MFP after it, and
//   with an ERCPR at s, which lands the ESQRT's P, MFPs before and after it.
qp_programs :: proc() -> (progs: [dynamic][]u32) {
	end :: proc(w: ^[dynamic]u32) {append(w, NOP_L, NOP_U | E_BIT, NOP_L, NOP_U)}
	fsand :: proc "contextless" (t: u32) -> u32 {return fs_op(FSAND, t, 0xfff)}
	qs := [3]struct {
		op, lat: u32,
	}{{Q_DIV, 7}, {Q_SQRT, 7}, {Q_RSQRT, 13}}
	for q in qs {
		// FSANDs into vi3-vi15, thirteen distances a program.
		for first := u32(1); first <= q.lat + 2; first += 13 {
			w := make([dynamic]u32)
			append(&w, q.op, mulq(3))
			for d in 1 ..= q.lat + 2 {
				in_window := d >= first && d < first + 13
				append(&w, fsand(3 + d - first) if in_window else NOP_L, mulq(3 + d))
			}
			end(&w)
			append(&progs, w[:])
		}
		if q.op == Q_SQRT {continue}
		for s in 1 ..= q.lat + 1 {
			w := make([dynamic]u32)
			append(&w, q.op, NOP_U)
			for _ in 1 ..< s {append(&w, NOP_L, NOP_U)}
			append(&w, lower_sp(WAITQ, 0, 0, 0), mulq(3), fsand(3), mulq(4))
			for t in u32(4) ..= 7 {append(&w, fsand(t), NOP_U)}
			end(&w)
			append(&progs, w[:])
		}
	}
	ps := [2]struct {
		op, dest, lat: u32,
	}{{ESQRT, 0b0000, 12}, {ESIN, 0b0011, 29}}
	for p in ps {
		// MFP into vf3-vf30, twenty-eight distances a program.
		for first := u32(1); first <= p.lat + 2; first += 28 {
			w := make([dynamic]u32)
			append(&w, lower_sp(p.op, p.dest, 0, 1), NOP_U)
			for d in 1 ..= p.lat + 2 {
				in_window := d >= first && d < first + 28
				append(&w, lower_sp(MFP, 0b1111, 3 + d - first, 0) if in_window else NOP_L, NOP_U)
			}
			end(&w)
			append(&progs, w[:])
		}
	}
	for s in u32(1) ..= 13 {
		for second in ([2]u32{lower_sp(WAITP, 0, 0, 0), lower_sp(ERCPR, 0b0010, 0, 1)}) {
			w := make([dynamic]u32)
			append(&w, lower_sp(ESQRT, 0, 0, 1), NOP_U)
			for _ in 1 ..< s {append(&w, NOP_L, NOP_U)}
			append(&w, lower_sp(MFP, 0b1111, 3, 0), NOP_U, second, NOP_U, lower_sp(MFP, 0b1111, 4, 0), NOP_U)
			end(&w)
			append(&progs, w[:])
		}
	}
	return
}

// Every program, on each unit it runs on.
programs :: proc() -> (progs: [dynamic]Prog) {
	for w in qp_programs() {append(&progs, Prog{w, .VU1, nil, AT_0, nil}, Prog{w, .VU0, nil, AT_0, nil})}
	for w in PROGRAMS {append(&progs, Prog{w, .VU1, nil, AT_0, nil}, Prog{w, .VU0, nil, AT_0, nil})}
	for w in PROGRAMS_DIV {append(&progs, Prog{w, .VU0, nil, AT_0, nil}, Prog{status_first(w), .VU1, nil, AT_0, nil})}
	for w in DIV_DUE {append(&progs, Prog{w, .VU1, nil, AT_0, nil}, Prog{w, .VU0, nil, AT_0, nil})}
	append(&progs, Prog{RZ_MIX, .VU1, nil, AT_0, nil}, Prog{RZ_MIX, .VU0, nil, AT_0, nil})
	for w in ([2][]u32{RZ_EDGE, RZ_UNDER}) {append(&progs, Prog{w, .VU1, nil, AT_0, nil}, Prog{w, .VU0, nil, AT_0, nil})}
	for w in PROGRAMS_VU0 {append(&progs, Prog{w, .VU0, nil, AT_0, nil})}
	// The late-flag and Q programs, every pair labelled and as captured images
	// entered at each pc.
	late := [?]struct {
		words, pcs: []u32,
	}{{LATE_MAC, LATE_MAC_PCS}, {LATE_CLIP, LATE_CLIP_PCS}, {LATE_BRANCH, LATE_BRANCH_PCS}, {LATE_BRANCH_FALL, LATE_BRANCH_FALL_PCS}, {Q_LAT, Q_LAT_PCS}, {Q_BRANCH, Q_BRANCH_PCS}, {Q_LOOP, AT_0}, {Q_STALL, Q_STALL_PCS}, {P_STALL, P_STALL_PCS}, {FS_READ, FS_READ_PCS}, {FS_STICKY, AT_0}, {FS_LOW, FS_LOW_PCS}, {FSSET_PAIR, FSSET_PAIR_PCS}, {FS_DEPTH, FS_DEPTH_PCS}, {FCSET_PAIR, FCSET_PAIR_PCS}, {DELAY, DELAY_PCS}, {SLOT_VI, SLOT_VI_PCS}, {FIX, AT_0}, {FIX_CHAIN, AT_0}, {FIX_INTO, AT_0}}
	for l in late {
		for u in vu.Unit {append(&progs, Prog{l.words, u, nil, l.pcs, nil}, Prog{l.words, u, l.pcs, l.pcs, nil})}
	}
	for u in vu.Unit {
		captured := Prog{ELIDE, u, ELIDE_ENTRIES, ELIDE_ENTRIES, ELIDE_LEAVES}
		if !vu.VU_CLAMP_ELIDE {captured.pcs, captured.leaves = ELIDE_PCS, nil} // every pair labelled
		append(&progs, captured, Prog{ELIDE, u, nil, ELIDE_PCS, nil})
	}
	return
}

// The outside readers of VU1 status after compiled VU1 code that does not
// compute it (ps2/vu vu1_status_stale): words, a VU1 program with no
// status read, is registered compiled and runs from pc through vu1_start.
// Then a VU0 load through its window (slot 48, status), an EE macro VLQI
// the same way, and an FSAND in VU1 code the interpreter runs must each be
// a Vu1_Status compat row, which none is before the run. Rows counted
// before the call do not count. Says what fails on stderr; false then.
// Leaves VU1 status no longer stale.
stale_status :: proc(words: []u32, pc: u32) -> (ok: bool) {
	ok = true
	check :: proc(ok: ^bool, cond: bool, what: string) {
		if !cond {
			fmt.eprintfln("FAIL stale_status: %s", what)
			ok^ = false
		}
	}
	row :: proc(reader: ps2_vu.Vu_Status_Reader, pc: u32) -> u64 {return core.compat.calls[{.Vu1_Status, u32(reader), pc}].n}
	WINDOW_PC, FS_PC :: 0x10, 0x20
	lq := lower_op(0x00, 15, 1, 1, 0) // LQ vf1, 0(vi1)
	vlqi := 0x4a000000 | upper_sp(0x34, 15, 1, 1) // VLQI vf1, (vi1++)
	fsand := fs_op(FSAND, 3, 0xfc0) // FSAND vi3, the sticky bits
	window :: proc(w: u32) {
		ps2_vu.vu0.vi[1] = 0x430 // window slot 48, status
		if w >> 25 == 0x25 {ps2_vu.vu0_macro(w)} else {ps2_vu.vu0_lower(w, WINDOW_PC)}
	}

	w0, m0, f0 := row(.Window, WINDOW_PC), row(.Macro, 0), row(.Fs, FS_PC)
	ps2_vu.vu1_status_stale = 0
	window(lq)
	window(vlqi)
	ps2_vu.vu1_lower(fsand, FS_PC)
	check(&ok, row(.Window, WINDOW_PC) == w0 && row(.Macro, 0) == m0 && row(.Fs, FS_PC) == f0, "a status read before any compiled VU1 code is a row")

	micro := ([^]u32)(&ps2_vu.vu1.micro[0])[:len(ps2_vu.vu1.micro) / 4]
	for &m in micro {m = 0}
	copy(micro, words)
	ps2_vu.vu1_micro_touch()
	ps2_vu.vu1.pend = 0 // compiled code starts with none pending
	ps2_vu.vu1.vih = {}
	ps2_vu.vu1_start(pc)
	check(&ok, ps2_vu.vu1_status_stale == ps2_vu.VU_STATUS_ALL, "compiled VU1 code with no status read leaves some status bit not stale")
	window(lq)
	check(&ok, row(.Window, WINDOW_PC) == w0 + 1, "a VU0 window load of VU1 status is no row")
	window(vlqi)
	check(&ok, row(.Macro, 0) == m0 + 1, "an EE macro window load of VU1 status is no row")
	ps2_vu.vu1_lower(fsand, FS_PC)
	check(&ok, row(.Fs, FS_PC) == f0 + 1, "an interpreted FSAND of VU1 status is no row")
	window(lq)
	check(&ok, row(.Window, WINDOW_PC) == w0 + 2, "a second window load is not counted")
	ps2_vu.vu1_status_stale = 0
	return ok
}

// The outside readers of VU1 status after compiled VU1 code that keeps
// only status bits 0-3 (ps2/vu vu_status_kept): words, a VU1 program that
// reads those alone, is registered compiled, beside stale_status's program
// at most, and runs from pc through vu1_start. Then a VU0 window load of
// status and an interpreted FSAND of the sticky bits must each be a
// Vu1_Status compat row, an interpreted FSAND of S none. Says what fails
// on stderr; false then. Leaves VU1 status no longer stale.
stale_status_low :: proc(words: []u32, pc: u32) -> (ok: bool) {
	ok = true
	check :: proc(ok: ^bool, cond: bool, what: string) {
		if !cond {
			fmt.eprintfln("FAIL stale_status_low: %s", what)
			ok^ = false
		}
	}
	row :: proc(reader: ps2_vu.Vu_Status_Reader, pc: u32) -> u64 {return core.compat.calls[{.Vu1_Status, u32(reader), pc}].n}
	WINDOW_PC, S_PC, STICKY_PC :: 0x30, 0x38, 0x40
	lq := lower_op(0x00, 15, 1, 1, 0) // LQ vf1, 0(vi1)
	ps2_vu.vu1_status_stale = 0
	micro := ([^]u32)(&ps2_vu.vu1.micro[0])[:len(ps2_vu.vu1.micro) / 4]
	for &m in micro {m = 0}
	copy(micro, words)
	ps2_vu.vu1_micro_touch()
	ps2_vu.vu1.pend = 0 // compiled code starts with none pending
	ps2_vu.vu1.vih = {}
	ps2_vu.vu1_start(pc)
	check(&ok, ps2_vu.vu1_status_stale == ps2_vu.VU_STATUS_ALL &~ ps2_vu.VU_STATUS_LOW, "compiled VU1 code that reads S alone leaves other than the bits past 0-3 stale")
	ps2_vu.vu0.vi[1] = 0x430 // window slot 48, status
	ps2_vu.vu0_lower(lq, WINDOW_PC)
	check(&ok, row(.Window, WINDOW_PC) == 1, "a VU0 window load of VU1 status is no row")
	ps2_vu.vu1_lower(fs_op(FSAND, 3, 0x002), S_PC)
	check(&ok, row(.Fs, S_PC) == 0, "an interpreted FSAND of S is a row")
	ps2_vu.vu1_lower(fs_op(FSAND, 3, 0x0c0), STICKY_PC)
	check(&ok, row(.Fs, STICKY_PC) == 1, "an interpreted FSAND of the sticky bits is no row")
	ps2_vu.vu1_status_stale = 0
	return ok
}

// The readers of VU0 status after compiled VU0 code (ps2/vu
// vu0_status_stale): words, a VU0 program registered compiled with the
// status bits kept, runs from pc through vu0_call_micro. With kept 0, an
// EE CFC2 of status (vu0_ctrl_read 16) after it must be a Vu0_Status
// compat row, which it is not before the run; a macro op that writes MAC
// then ends bits 0-3 alone, so an interpreted FSAND of S is no row and one
// of the sticky bits is; a CTC2 of status ends the sticky
// ones, all it writes. With kept
// VU_STATUS_ALL (a program that reads every bit), no bit is stale and the
// CFC2 is no row. Rows counted before the call do not count. Says what
// fails on stderr; false then. Leaves VU0 status no longer stale.
stale_status_vu0 :: proc(words: []u32, pc: u32, kept: u32) -> (ok: bool) {
	ok = true
	check :: proc(ok: ^bool, cond: bool, what: string) {
		if !cond {
			fmt.eprintfln("FAIL stale_status_vu0: %s", what)
			ok^ = false
		}
	}
	row :: proc(reader: ps2_vu.Vu_Status_Reader, pc: u32) -> u64 {return core.compat.calls[{.Vu0_Status, u32(reader), pc}].n}
	S_PC, STICKY_PC :: 0x48, 0x50
	vadd := u32(0x4a000000) | 15 << 21 | 2 << 16 | 1 << 11 | 3 << 6 | 0x28 // VADD.xyzw vf3, vf1, vf2

	c0, s0, t0 := row(.Cfc2, 0), row(.Fs, S_PC), row(.Fs, STICKY_PC)
	ps2_vu.vu0_status_stale = 0
	_ = ps2_vu.vu0_ctrl_read(16)
	check(&ok, row(.Cfc2, 0) == c0, "a CFC2 of status before any compiled VU0 code is a row")

	micro := ([^]u32)(&ps2_vu.vu0.micro[0])[:len(ps2_vu.vu0.micro) / 4]
	for &m in micro {m = 0}
	copy(micro, words)
	ps2_vu.vu0_micro_touch()
	ps2_vu.vu0.pend = 0 // compiled code starts with none pending
	ps2_vu.vu0.vih = {}
	ps2_vu.vu0_call_micro(pc)
	want := ps2_vu.VU_STATUS_ALL &~ kept
	check(&ok, ps2_vu.vu0_status_stale == want, fmt.tprintf("compiled VU0 code that keeps status bits %03x leaves %03x stale, want %03x", kept, ps2_vu.vu0_status_stale, want))
	_ = ps2_vu.vu0_ctrl_read(16)
	if kept == ps2_vu.VU_STATUS_ALL {
		check(&ok, row(.Cfc2, 0) == c0, "a CFC2 of status after code that keeps it is a row")
		return ok
	}
	check(&ok, row(.Cfc2, 0) == c0 + 1, "a CFC2 of status after code that does not keep it is no row")
	ps2_vu.vu0_macro(vadd)
	check(&ok, ps2_vu.vu0_status_stale == want &~ ps2_vu.VU_STATUS_LOW, "a macro VADD leaves other than the bits past 0-3 stale")
	ps2_vu.vu0_lower(fs_op(FSAND, 3, 0x002), S_PC)
	check(&ok, row(.Fs, S_PC) == s0, "an interpreted FSAND of S after a macro VADD is a row")
	ps2_vu.vu0_lower(fs_op(FSAND, 3, 0x0c0), STICKY_PC)
	check(&ok, row(.Fs, STICKY_PC) == t0 + 1, "an interpreted FSAND of the sticky bits is no row")
	ps2_vu.vu0_ctrl_write(16, 0)
	check(&ok, ps2_vu.vu0_status_stale == want & 0x30, "a CTC2 of status leaves other than I and D stale")
	ps2_vu.vu0_status_stale = 0
	_ = ps2_vu.vu0_ctrl_read(16)
	check(&ok, row(.Cfc2, 0) == c0 + 1, "a CFC2 of status with no bit stale is a row")
	return ok
}

// Programs that wait for the EE, and loops that do not, in one image from
// address 0 (ps2/vu vu0_call_micro's park, recomp/vu wait_loops):
//   0x000: vi1 = vi2 = 1 under an ADD that changes MAC, then a loop of idle
//          pairs at 0x010 until vi1 == 0, vi3 = 7, a second at 0x038 until
//          vi2 == 0, then vi4 = vi3 + 2 and the E bit.
//   0x068: a program that ends at once.
//   0x078: a loop that counts vi6 down from 1000, then the E bit.
//   0x0b8: an endless loop that adds 1 to vi7.
//   0x0d0: a DIV, then an endless loop of two idle pairs at 0x0d8: Q is
//          still pending the second time round.
//   0x0e8: vi8 = 0, then a loop of idle pairs at 0x0f0 until vi8 == 0: its
//          IBEQ reads vi8 from before the write the first time round, so
//          the loop turns once and leaves for the E bit.
ISUBIU :: 0x09
PARK_LOOP_1 :: 0x010
PARK_LOOP_2 :: 0x038
PARK_END :: 0x068 // where the first program stops, and the second starts
PARK_COUNT :: 0x078
PARK_COUNT_END :: 0x0b8
PARK_BUSY :: 0x0b8
PARK_DIV :: 0x0d0
PARK_DIV_LOOP :: 0x0d8
PARK_LATE :: 0x0e8
PARK_LATE_LOOP :: 0x0f0
PARK_LATE_END :: 0x120

park_image :: proc() -> []u32 {
	w := make([dynamic]u32)
	back :: proc "contextless" (pairs: u32) -> u32 {return lower_op(B, 0, 0, 0, u32(-i32(pairs)) & 0x7ff)}
	append(&w, lower_op(IADDIU, 0, 1, 0, 1), upper(ADD, 1, 2, 3))
	append(&w, lower_op(IADDIU, 0, 2, 0, 1), NOP_U)
	append(&w, lower_op(IBEQ, 0, 1, 0, 3), NOP_U) // 0x010
	append(&w, NOP_L, NOP_U)
	append(&w, back(3), NOP_U)
	append(&w, NOP_L, NOP_U)
	append(&w, lower_op(IADDIU, 0, 3, 0, 7), NOP_U)
	append(&w, lower_op(IBEQ, 0, 2, 0, 3), NOP_U) // 0x038
	append(&w, NOP_L, NOP_U)
	append(&w, back(3), NOP_U)
	append(&w, NOP_L, NOP_U)
	append(&w, lower_op(IADDIU, 0, 4, 3, 2), NOP_U | E_BIT)
	append(&w, NOP_L, NOP_U)
	append(&w, NOP_L, NOP_U | E_BIT) // 0x068
	append(&w, NOP_L, NOP_U)
	append(&w, lower_op(IADDIU, 0, 6, 0, 1000), NOP_U) // 0x078
	append(&w, lower_op(ISUBIU, 0, 6, 6, 1), NOP_U)
	append(&w, NOP_L, NOP_U)
	append(&w, NOP_L, NOP_U)
	append(&w, lower_op(IBNE, 0, 0, 6, 0x7fc), NOP_U) // 0x098, to 0x080
	append(&w, NOP_L, NOP_U)
	append(&w, NOP_L, NOP_U | E_BIT)
	append(&w, NOP_L, NOP_U)
	append(&w, lower_op(IADDIU, 0, 7, 7, 1), NOP_U) // 0x0b8
	append(&w, back(2), NOP_U)
	append(&w, NOP_L, NOP_U)
	append(&w, lower_sp(DIV, 0, 2, 4), NOP_U) // 0x0d0
	append(&w, back(1), NOP_U) // 0x0d8
	append(&w, NOP_L, NOP_U)
	append(&w, lower_op(IADDIU, 0, 8, 0, 0), NOP_U) // 0x0e8
	append(&w, lower_op(IBEQ, 0, 8, 0, 3), NOP_U) // 0x0f0
	append(&w, NOP_L, NOP_U)
	append(&w, back(3), NOP_U)
	append(&w, NOP_L, NOP_U)
	append(&w, NOP_L, NOP_U | E_BIT) // 0x110
	append(&w, NOP_L, NOP_U)
	return w[:]
}
