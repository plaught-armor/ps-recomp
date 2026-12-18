// VU0 microprograms from the EE: VCALLMS and VCALLMSR (through CMSAR0) on a
// two-pair program, run to its E bit in the interpreter.
//
//   0x40  IADDIU vi1, vi0, 5     VADD.xyzw vf3, vf1, vf2   (E bit)
//   0x48  NOP                    NOP                       (the E bit's delay slot)
//
// A second program writes every integer register through the lower
// interpreter: IADDIU vi<n>, vi0, n for n = 1..15, then IADDIU vi0, vi0, 7,
// which must leave vi0 zero.
//
// Then single macro ops on edge values: the clamped add and multiply
// family, flags into vf0, and MAX and MINI.
//
// Then a compiled VU0 program: VCALLMS runs it while micro memory holds
// its code, and the interpreter once a write changes that code.
//
// Last, micro memory writes after a program is compiled: each write path
// (the EE mapping, VIF MPG) moves its VU's micro generation, and on VU1 a
// write that changes the compiled code makes the next start miss it and
// interpret.
//
// Then the flag delay: a micro-mode FMAND, FCGET or FSAND sees the MAC, clip
// and status as they were after the pair four executed pairs back (a branch
// counts the pairs run, not their addresses), sticky status bits included
// (PCSX2 microVU's FSAND reads sFLAG.read). A new program starts with the
// flags as they are.
//
// Then VIF i-bits: a code with bit 31 runs, raises its VIF's INTC once and
// stalls the VIF; what follows, in that transfer or later ones, waits until
// FBRST.STC, then runs. With VIF_ERR.MII set an i-bit does nothing.
//
// Then the VIF's waiting words: a stall that leaves words in the middle of
// what waits, a code split across the stall and two transfers, the same
// words again from a copy of that state (as a snapshot restores it), and
// FBRST.RST in the middle.
//
// Last, the GIF paths: an XGKICK (PATH1) between two VIF1 DIRECT codes
// (PATH2) that split one packet waits for the second DIRECT to end the
// packet, then sends its own. A PATH3 IMAGE packet gives the GIF to a
// waiting XGKICK after its first 8-qword slice with GIF_MODE.IMT set, and
// only at its end without; an XGKICK that arrives mid-IMAGE goes in at once
// with IMT. A DIRECTHL stalls VIF1 until the IMAGE ends. GIF_CTRL.RST
// frees a held GIF, drops a waiting XGKICK and lets a held DIRECT in;
// FBRST.RST drops what a VIF holds.
//
// GIF_STAT shows who owns the GIF and who waits: a split DIRECT packet,
// an XGKICK queued behind it, a DIRECT held behind PATH3. MSKPATH3 holds a
// PATH3 packet that has not started (and its DMA's STR) until unmask, lets
// one in flight end, and GIF_MODE.M3R does the same; GIF_CTRL.RST clears
// the masks and finishes the held DMA. A busy GIF_STAT read again with
// nothing moved is a compat row.
//
// Then a GIF source chain with TTE set: the tags' upper halves stay out of
// PATH3, so the packet in the chain and one sent after it reach the GS. The
// same chain into scratchpad puts each whole tag ahead of its data.
//
// Then VU0's window onto VU1's registers, read and written by LQ and SQ.
//
// Then UNPACK against a reference model, the common shapes vif_unpack
// takes a fast loop for and some it does not, over the cycle settings,
// modes, signedness and TOPS-relative addresses; then random packets of
// every format against a full model, with the write mask and filling; then
// random packets pinned to the shapes whose fast loops games added.
//
// Then the XGKICK latch: the packet is read when the program stops or kicks
// again, not at the instruction, so a tag stored in the pair after the kick
// is the tag sent; a walk with no EOP inside VU1 memory sends nothing. Each
// case runs interpreted, as registered compiled code, and as native code
// from recomp/vu native_program (its pair count and store checks).
//
// Last, the branch VI delay: a conditional branch right after a pair that
// writes its VI reads it from before that write (tests/vu_programs DELAY).
//
//   odin run tests/vu -collection:ps=.
package main

import "core:fmt"
import "core:os"
import "core:slice"
import "ps:core"
import "ps:core/isa"
import "ps:ps2"
import "ps:ps2/dma"
import gif "ps:ps2/gif"
import gs "ps:ps2/gs"
import "ps:ps2/mem"
import "ps:ps2/vu"
import "ps:recomp/native"
import "ps:recomp/r5900"
import rvu "ps:recomp/vu"
import "ps:tests/vu_programs"

@(private = "file")
fail :: proc(what: string, args: ..any) -> ! {
	fmt.eprint("FAIL vu: ")
	fmt.eprintfln(what, ..args)
	os.exit(1)
}

@(private = "file")
put :: proc(addr, w: u32) {
	(^u32)(vu.vu_mem_addr(0x11000000 + addr))^ = w
}

@(private = "file")
run :: proc(name: string, call: proc()) {
	v := &vu.vu0
	v.vf[1].f = {1, 2, 3, 4}
	v.vf[2].f = {10, 20, 30, 40}
	v.vf[3] = {}
	v.vi[1] = 0
	v.tpc = 0
	call()
	if v.vf[3].f != {11, 22, 33, 44} {fail("%s: vf3 = %v", name, v.vf[3].f)}
	if v.vi[1] != 5 {fail("%s: vi1 = %d", name, v.vi[1])}
	if v.tpc != 0x50 {fail("%s: tpc = %04x, want 0050", name, v.tpc)}
}

// An E-bit NOP pair and its delay slot.
@(private = "file")
END_CODE := [4]u32{0x8000033c, 1 << 30 | 0x000002ff, 0x8000033c, 0x000002ff}

@(private = "file")
compiled_ran: bool

// MPG the pairs of code to micro address 0 of vif's VU.
@(private = "file")
mpg :: proc(vif: ^vu.Vif, code: []u32) {
	w := make([]u32, 2 + len(code), context.temp_allocator)
	w[1] = 0x4a << 24 | u32(len(code) / 2) << 16 // after a NOP, so code is 64-bit aligned
	copy(w[2:], code)
	vu.vif_feed(vif, ([^]u8)(raw_data(w))[:len(w) * 4])
}

@(private = "file")
vu0_compiled :: proc() {
	code := [4]u32{0x08 << 25 | 1 << 16 | 5, 1 << 30 | 0xf << 21 | 2 << 16 | 1 << 11 | 3 << 6 | 0x28, 0x8000033c, 0x000002ff}
	vu.vu0_register_ranges({{0x40, code[:]}}, proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
		compiled_ran = true
		return 0x50, .End
	})
	call := proc(want: bool, what: string) {
		compiled_ran = false
		vu.vu0.tpc = 0
		vu.vu_op(&vu.vu0, 0x4a000038 | (0x40 / 8) << 6) // VCALLMS
		if compiled_ran != want || vu.vu0.tpc != 0x50 {fail("%s: compiled ran %v, tpc %04x", what, compiled_ran, vu.vu0.tpc)}
	}
	call(true, "VU0 VCALLMS of the compiled code")
	put(0x48, 0x8000033d)
	call(false, "VU0 VCALLMS after a write to the compiled code")
	put(0x48, 0x8000033c)
	call(true, "VU0 VCALLMS of the compiled code again")
}

@(private = "file")
micro_writes :: proc() {
	g := vu.vu0_micro_gen
	_ = vu.vu_mem_addr(0x11000000)
	if vu.vu0_micro_gen == g {fail("VU0 micro write through the EE mapping kept generation %d", g)}
	g = vu.vu0_micro_gen
	mpg(&vu.vifs[0], END_CODE[:])
	if vu.vu0_micro_gen == g {fail("VU0 MPG kept generation %d", g)}

	vu.vu1_register(END_CODE[:], proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
		compiled_ran = true
		return 0x10, .End
	}) // the form generated before kept: every status bit
	start := proc(want: bool, what: string) {
		compiled_ran = false
		vu.vu1.tpc = 0
		vu.vu1_start(0)
		if compiled_ran != want || vu.vu1.tpc != 0x10 {fail("%s: compiled ran %v, tpc %04x", what, compiled_ran, vu.vu1.tpc)}
	}
	mpg(&vu.vifs[1], END_CODE[:])
	start(true, "VU1 MPG of the compiled code")
	(^u32)(vu.vu_mem_addr(0x11008008))^ = 0x8000033d
	start(false, "VU1 write through the EE mapping")
	mpg(&vu.vifs[1], END_CODE[:])
	start(true, "VU1 MPG of the compiled code again")
	changed := END_CODE
	changed[2] = 0x8000033d
	mpg(&vu.vifs[1], changed[:])
	start(false, "VU1 MPG of other code")
	mpg_wrap(&vu.vifs[0], vu.vu0.micro, "VU0")
	mpg_wrap(&vu.vifs[1], vu.vu1.micro, "VU1")
}

// An MPG of 3 pairs at the last pair of micro memory: the first pair lands
// at the end, the other two wrap to address 0.
@(private = "file")
mpg_wrap :: proc(vif: ^vu.Vif, micro: []u8, name: string) {
	code := [6]u32{0x11111111, 0x22222222, 0x33333333, 0x44444444, 0x55555555, 0x66666666}
	end := len(micro) - 8
	w: [8]u32
	w[1] = 0x4a << 24 | 3 << 16 | u32(end / 8) // after a NOP, so code is 64-bit aligned
	copy(w[2:], code[:])
	vu.vif_feed(vif, ([^]u8)(&w[0])[:len(w) * 4])
	m := ([^]u32)(raw_data(micro))[:len(micro) / 4]
	got := [6]u32{m[end / 4], m[end / 4 + 1], m[0], m[1], m[2], m[3]}
	if got != code {fail("%s MPG wrapping past the end of micro memory: %08x, want %08x", name, got, code)}
}

// The add and multiply family on infinities, NaNs and denormals, which
// the VU does not have: operands clamp first, so exponent 255 is the
// largest value and exponent 0 is zero, whatever the host would do.
@(private = "file")
clamped :: proc() {
	Case :: struct {
		name:     string,
		fn:       u32,
		s, t, d:  [4]u32,
		acc:      [4]u32,
	}
	NAN_P, NAN_N, INF_P, INF_N, MAX_P, MAX_N :: 0x7fffffff, 0xffffffff, 0x7f800000, 0xff800000, 0x7f7fffff, 0xff7fffff
	ONE, DENORM :: 0x3f800000, 0x00000001
	cases := [?]Case {
		// NaN x NaN: the largest value, the xor of the signs, either order
		{"VMUL", 0x2a, {NAN_P, NAN_N, NAN_N, NAN_P}, {NAN_N, NAN_P, NAN_N, NAN_P}, {MAX_N, MAX_N, MAX_P, MAX_P}, {}},
		// inf + -inf is max - max
		{"VADD", 0x28, {INF_P, INF_N, NAN_P, DENORM}, {INF_N, INF_P, ONE, ONE}, {0, 0, MAX_P, ONE}, {}},
		{"VSUB", 0x2c, {INF_P, NAN_N, DENORM, ONE}, {INF_P, ONE, DENORM, INF_P}, {0, MAX_N, 0, MAX_N}, {}},
		// a denormal is zero: 0 x inf, not NaN
		{"VMUL", 0x2a, {DENORM, INF_P, ONE, INF_N}, {INF_P, DENORM, NAN_N, ONE}, {0, 0, MAX_N, MAX_N}, {}},
		// max x max overflows before the add, so -max + it is +max, not 0;
		// the product of -max and max overflows too
		{"VMADD", 0x29, {MAX_P, NAN_P, MAX_N, ONE}, {MAX_P, MAX_N, MAX_P, ONE}, {MAX_P, MAX_N, MAX_N, 0}, {MAX_N, MAX_P, MAX_N, 0xbf800000}},
	}
	v := &vu.vu0
	for c in cases {
		v.vf[1].u, v.vf[2].u, v.vf[3], v.acc.u = c.s, c.t, {}, c.acc
		vu.vu_op(v, 0x4a000000 | 0xf << 21 | 2 << 16 | 1 << 11 | 3 << 6 | c.fn) // fd 3, fs 1, ft 2
		if v.vf[3].u != c.d {fail("%s %08x %08x: vf3 = %08x, want %08x", c.name, c.s, c.t, v.vf[3].u, c.d)}
	}
}

// The add and multiply family rounds as the PS2 does, not as IEEE: a
// product is the exact one rounded toward zero, a sum drops the smaller
// operand's bits below the larger one's last bit and then rounds toward
// zero, and VMADD and VMSUB round the product first. Star Ocean 3's key
// (VU0 micro code, MULi then ADDi per lane) is the first case: IEEE
// rounding gives 4b1ed5e8 in z, and the game's decompression fails.
@(private = "file")
rounding :: proc() {
	Case :: struct {
		name:    string,
		fn:      u32,
		s, t, d: [4]u32,
		acc:     [4]u32,
	}
	reply :: [4]u32{0xb063b75b, 0x8701ce82, 0x46fcc888, 0x793cc535}
	imul :: [4]u32{0x42fecccd, 0x43d80d3e, 0x43a0da10, 0x43546e14}
	iadd :: [4]u32{0x42546666, 0xc7f079b3, 0x43a02666, 0x42f23333}
	key :: [4]u32{0x42546666, 0xc7f079b3, 0x4b1ed5e7, 0x7d1ca47b}
	cases := [?]Case {
		{"VMADD", 0x29, reply, imul, key, iadd},
		{"VMSUB", 0x2d, reply ~ 0x80000000, imul, key, iadd},
		// 1 - 2^-24 stays 1 (the addend is below 1's last bit); 1 - 2^-23
		// is exact; 1 + 2^-23 - 1 cancels exactly; a same-sign sum rounds
		// toward zero
		{"VADD", 0x28, {0x3f800000, 0x3f800000, 0x3f800001, 0x3f800000}, {0xb3800000, 0xb4000000, 0xbf800000, 0x33ffffff}, {0x3f800000, 0x3f7ffffe, 0x34000000, 0x3f800000}, {}},
		{"VSUB", 0x2c, {0x3f800000, 0x3f800000, 0x3f800001, 0x3f800000}, {0x33800000, 0x34000000, 0x3f800000, 0xb3ffffff}, {0x3f800000, 0x3f7ffffe, 0x34000000, 0x3f800000}, {}},
		// below 2^-126 a zero of the product's sign; past the largest
		// finite value the largest; toward zero where nearest would round up
		{"VMUL", 0x2a, {0x00800000, 0x80800000, 0x7f7fffff, 0x3fffffff}, {0x3f000000, 0x3f7fffff, 0x3f800001, 0x3fffffff}, {0, 0x80000000, 0x7f7fffff, 0x407ffffe}, {}},
		// operands of all magnitudes
		{"VMUL", 0x2a, {0x2620a61a, 0xd27463d0, 0x9f7f4cca, 0xaefaba63}, {0x1f616737, 0x4ea38ac5, 0x22af2686, 0x2d992708}, {0x060d72c2, 0xe19c2007, 0x82aeabe9, 0x9d15ff9f}, {}},
		{"VADD", 0x28, {0x2620a61a, 0xd27463d0, 0x9f7f4cca, 0xaefaba63}, {0x1f616737, 0x4ea38ac5, 0x22af2686, 0x2d992708}, {0x2620a99f, 0xd2731cbb, 0x22ad27ed, 0xaed470a1}, {}},
		{"VMUL", 0x2a, {0x23dfb1b9, 0x369445ed, 0x27287913, 0x43146d59}, {0x1a8776be, 0x32fb695a, 0x26944422, 0xbf31b11d}, {0, 0x2a119d94, 0x0e4325ab, 0xc2ce0c95}, {}},
		{"VADD", 0x28, {0x23dfb1b9, 0x369445ed, 0x27287913, 0x43146d59}, {0x1a8776be, 0x32fb695a, 0x26944422, 0xbf31b11d}, {0x23dfb1da, 0x36954156, 0x27729b24, 0x4313bba8}, {}},
	}
	v := &vu.vu0
	for c in cases {
		v.vf[1].u, v.vf[2].u, v.vf[3], v.acc.u = c.s, c.t, {}, c.acc
		vu.vu_op(v, 0x4a000000 | 0xf << 21 | 2 << 16 | 1 << 11 | 3 << 6 | c.fn) // fd 3, fs 1, ft 2
		if v.vf[3].u != c.d {fail("%s %08x %08x: vf3 = %08x, want %08x", c.name, c.s, c.t, v.vf[3].u, c.d)}
	}
}

// DIV, RSQRT and the EFU clamp their operands as the add and multiply
// family does, so exponent 255 is a large number the host never sees as
// an infinity: no host NaN, whose sign differs between hosts (x64 sets
// it, arm64 does not), reaches Q or P. Each value is the hardware's, where
// exponent 255 is 2^128 times the mantissa.
@(private = "file")
div_efu :: proc() {
	INF_P, INF_N :: 0x7f800000, 0xff800000
	Case :: struct {
		name: string,
		w:    u32, // fs 1, ft 2, x lanes; ESUM reads all of vf1
		s, t: [4]u32,
		want: u32,
	}
	cases := [?]Case {
		// 2^128 / 2^128 = 1: the operands clamp to FMAX, and FMAX / FMAX is 1
		{"VDIV", 0x4a0003bc, {INF_P, 0, 0, 0}, {INF_P, 0, 0, 0}, 0x3f800000},
		// -2^128 / 2^128 = -1
		{"VDIV", 0x4a0003bc, {INF_N, 0, 0, 0}, {INF_P, 0, 0, 0}, 0xbf800000},
		// 2^128 / sqrt(2^128) = 2^64: FMAX / sqrt(FMAX) is 2^64 exactly, as
		// sqrt(FMAX) rounds to 2^64 (1 - 2^-24) and FMAX is 2^128 (1 - 2^-24)
		{"VRSQRT", 0x4a0003be, {INF_P, 0, 0, 0}, {INF_P, 0, 0, 0}, 0x5f800000},
		// ESUM: 2^128 - 2^128 + 0 + 0 = 0, as FMAX - FMAX
		{"ESUM", 0x8000077e, {INF_P, INF_N, 0, 0}, {}, 0},
	}
	for c in cases {
		v := c.name == "ESUM" ? &vu.vu1 : &vu.vu0 // the EFU is VU1's
		v.vf[1].u, v.vf[2].u, v.q, v.p = c.s, c.t, 1, 1
		if c.name == "ESUM" {vu.vu_op(v, c.w | 2 << 16 | 1 << 11)} else {vu.vu0_macro(c.w | 2 << 16 | 1 << 11)}
		got := transmute(u32)(c.name == "ESUM" ? v.p_next : v.q) // P waits for the EFU's latency
		if got != c.want {fail("%s %08x %08x: %08x, want %08x", c.name, c.s.x, c.t.x, got, c.want)}
	}
	vu.vu_drain(&vu.vu1) // land the ESUM, as an E bit would
}

// Flags of a macro op whose fd is vf0: MAC and status still update, vf0
// stays (0, 0, 0, 1). Status keeps a sticky bit set before the op (Z
// sticky, bit 6) and gains the S sticky bit; U and O clear, the rest stay.
@(private = "file")
flags :: proc() {
	v := &vu.vu0
	v.vf[1].f, v.vf[2].f = {1, -2, 0, 3}, {-1, 1, 0, 2}
	v.status, v.mac = 0x04c | 0x800, 0
	vu.vu_op(v, 0x4a000000 | 0xf << 21 | 2 << 16 | 1 << 11 | 0 << 6 | 0x28) // VADD.xyzw vf0, vf1, vf2
	if v.vf[0].f != {0, 0, 0, 1} {fail("VADD to vf0: vf0 = %v", v.vf[0].f)}
	// x = 0 (Z), y = -1 (S), z = 0 (Z), w = 5
	if v.mac != 0x4a {fail("VADD to vf0: mac = %02x, want 4a", v.mac)}
	if v.status != 0x8c3 {fail("VADD to vf0: status = %03x, want 8c3", v.status)}
}

// MAX and MINI on the raw words in sign and magnitude order: exponent 255
// is a large magnitude, denormals order as they are, -0 < +0. The result is
// the winning word unclamped, and MAC and status keep their old values. Each
// pair runs both ways round in the vector, broadcast and I forms.
@(private = "file")
minmax :: proc() {
	Pair :: struct {
		a, b, max, min: u32,
	}
	pairs := [?]Pair {
		{0x00000000, 0x80000000, 0x00000000, 0x80000000}, // +0, -0
		{0x80000000, 0x80000001, 0x80000000, 0x80000001}, // -0, -denormal
		{0x00000001, 0x00000000, 0x00000001, 0x00000000}, // denormal, +0
		{0x7f800000, 0x7f7fffff, 0x7f800000, 0x7f7fffff}, // inf, max
		{0x7fffffff, 0x7f800000, 0x7fffffff, 0x7f800000}, // NaN, inf
		{0xffffffff, 0xff800000, 0xff800000, 0xffffffff}, // -NaN, -inf
		{0xffc00000, 0x7fc00000, 0x7fc00000, 0xffc00000}, // -qNaN, qNaN
		{0xbf800000, 0x3f800000, 0x3f800000, 0xbf800000}, // -1, 1
		{0xc0000000, 0xbf800000, 0xbf800000, 0xc0000000}, // -2, -1
		{0x40000000, 0x3f800000, 0x40000000, 0x3f800000}, // 2, 1
		{0x807fffff, 0x80000000, 0x80000000, 0x807fffff}, // -denormal, -0
		{0x007fffff, 0x00800000, 0x00800000, 0x007fffff}, // denormal, smallest normal
	}
	MAC, STATUS :: 0x5a, 0x0c3
	NOISE :: 0x12345678
	v := &vu.vu0
	op :: proc(v: ^vu.Vu, dest, fd, fn: u32) {
		v.mac, v.status = MAC, STATUS
		vu.vu_op(v, 0x4a000000 | dest << 21 | 2 << 16 | 1 << 11 | fd << 6 | fn) // fs 1, ft 2
		if v.mac != MAC || v.status != STATUS {fail("fn %02x: mac %02x status %03x, want them kept", fn, v.mac, v.status)}
	}
	for p in pairs {
		for swap in 0 ..< 2 {
			a, b := swap == 0 ? p.a : p.b, swap == 0 ? p.b : p.a
			for is_max in 0 ..< 2 {
				want := is_max == 1 ? p.max : p.min
				name := is_max == 1 ? "MAX" : "MINI"
				check :: proc(form, name: string, a, b, want: u32) {
					got := vu.vu0.vf[3].u
					if got != {want, want, want, want} {fail("%s%s %08x %08x: vf3 = %08x, want %08x", name, form, a, b, got, want)}
				}
				v.vf[1].u, v.vf[2].u, v.vf[3] = {a, a, a, a}, {b, b, b, b}, {}
				op(v, 0xf, 3, is_max == 1 ? 0x2b : 0x2f)
				check("", name, a, b, want)
				for bc in u32(0) ..< 4 {
					v.vf[2].u, v.vf[3] = {NOISE, NOISE, NOISE, NOISE}, {}
					v.vf[2].u[bc] = b
					op(v, 0xf, 3, (is_max == 1 ? 0x10 : 0x14) | bc)
					check(".bc", name, a, b, want)
				}
				v.vf[3], v.i = {}, transmute(f32)b
				op(v, 0xf, 3, is_max == 1 ? 0x1d : 0x1f)
				check("i", name, a, b, want)
			}
		}
	}
	// dest .xz leaves y and w; fd 0 leaves vf0
	v.vf[1].u, v.vf[2].u = {1, 2, 3, 4}, {4, 3, 2, 1}
	v.vf[3].u = {NOISE, NOISE, NOISE, NOISE}
	op(v, 0xa, 3, 0x2b)
	if v.vf[3].u != {4, NOISE, 3, NOISE} {fail("MAX.xz: vf3 = %08x", v.vf[3].u)}
	op(v, 0xf, 0, 0x2f)
	if v.vf[0].f != {0, 0, 0, 1} {fail("MINI to vf0: vf0 = %v", v.vf[0].f)}
}

// IADDIU into each of vi1-vi15 and vi0, from 0x100.
@(private = "file")
all_vi :: proc() {
	BASE :: 0x100
	for n in u32(0) ..< 16 {
		it, imm := n == 15 ? 0 : n + 1, n == 15 ? 7 : n + 1
		put(BASE + n * 8, 0x08 << 25 | it << 16 | imm) // IADDIU vi<it>, vi0, imm
		put(BASE + n * 8 + 4, (n == 15 ? 1 << 30 : 0) | 0x000002ff) // NOP, E on the last
	}
	put(BASE + 16 * 8, 0x8000033c) // NOP
	put(BASE + 16 * 8 + 4, 0x000002ff) // NOP
	v := &vu.vu0
	for n in 1 ..< 16 {v.vi[n] = 0xffff}
	v.tpc = 0
	vu.vu_op(v, 0x4a000038 | (BASE / 8) << 6) // VCALLMS
	for n in 1 ..< 16 {
		if v.vi[n] != u16(n) {fail("IADDIU vi%d: vi%d = %d", n, n, v.vi[n])}
	}
	if v.vi[0] != 0 {fail("IADDIU vi0: vi0 = %d", v.vi[0])}
}

// UNPACK on VIF1 against a reference: each shape the fast path takes and a
// few it leaves to the general loop, signed and unsigned, in modes 0, 1 and
// 2 (row writeback), at cycle settings with and without skipped quadwords,
// from an address whose writes wrap past the end of VU1 memory and from a
// TOPS-relative one.
unpacks :: proc() {
	v := &vu.vifs[1]
	saved := v^
	Shape :: struct {
		code:   u32, // VN << 2 | VL
		vn, vl: u32,
	}
	shapes := [?]Shape{{0xc, 3, 0}, {0x8, 2, 0}, {0xd, 3, 1}, {0xe, 3, 2}, {0x9, 2, 1}, {0x6, 1, 2}, {0x0, 0, 0}}
	cycles := [?][2]u32{{4, 4}, {4, 2}, {1, 1}, {3, 1}} // CL, WL
	imms := [?]u32{0x3fc, 0x8010}
	seed: u32 = 0x1234567
	row := [4]u32{0x01000000, 0xfffffff0, 7, 0x80000000}
	for sh in shapes {
		for cy in cycles {
			for mode in u32(0) ..= 2 {
				for unsigned in u32(0) ..= 1 {
					for imm0 in imms {
						NUM :: 7
						imm := imm0 | unsigned << 14
						words: [NUM * 4]u32
						for &w in words {
							seed = seed * 1103515245 + 12345
							w = seed ~ seed << 13
						}
						nw := (NUM * (32 >> sh.vl) * (sh.vn + 1) + 31) / 32
						v.tops = 0x200
						for &b, k in vu.vu1_mem {b = u8(k * 7)}
						want: [vu.VU1_MEM / 16][4]u32
						copy(([^]u8)(&want)[:vu.VU1_MEM], vu.vu1_mem[:])
						wrow := row
						addr := imm & 0x3ff + (imm & 0x8000 != 0 ? v.tops : 0)
						cyc: u32 = 0
						elem := u32(32) >> sh.vl
						for i in u32(0) ..< NUM {
							val: [4]u32
							for c in u32(0) ..= sh.vn {
								bit := i * elem * (sh.vn + 1) + c * elem
								x := (words[bit / 32] >> (bit % 32)) & (elem == 32 ? 0xffffffff : (1 << elem) - 1)
								if unsigned == 0 && elem < 32 && x >> (elem - 1) != 0 {x |= ~u32(0) << elem}
								val[c] = x
							}
							switch sh.vn {
							case 0: val = val[0]
							case 1: val = {val[0], val[1], val[0], val[1]}
							}
							if mode != 0 {val += wrow}
							if mode == 2 {wrow = val}
							want[addr & 0x3ff] = val
							addr += 1
							cyc += 1
							if cyc == cy[1] {
								addr += cy[0] - cy[1]
								cyc = 0
							}
						}
						feed(v, 0x01000000 | cy[1] << 8 | cy[0], 0x05000000 | mode, 0x30000000, row[0], row[1], row[2], row[3])
						code := make([dynamic]u32, context.temp_allocator)
						append(&code, (0x60 | sh.code) << 24 | NUM << 16 | imm)
						append(&code, ..words[:nw])
						feed(v, ..code[:])
						got := (^[vu.VU1_MEM / 16][4]u32)(&vu.vu1_mem[0])
						for q in 0 ..< vu.VU1_MEM / 16 {
							if got[q] != want[q] {
								fail("UNPACK %x imm %x CL %d WL %d mode %d: qword %x = %x, want %x", sh.code, imm, cy[0], cy[1], mode, q, got[q], want[q])
							}
						}
						if v.row != wrow {fail("UNPACK %x imm %x CL %d WL %d mode %d: row %x, want %x", sh.code, imm, cy[0], cy[1], mode, v.row, wrow)}
					}
				}
			}
		}
	}
	v.cl, v.wl, v.mode, v.row, v.tops = saved.cl, saved.wl, saved.mode, saved.row, saved.tops
}

// UNPACK on VIF1 against a full reference over random packets: every
// format (V4-5 included), the write mask, signedness, modes 0, 1 and 2,
// cycle settings that skip quadwords and ones that fill (WL > CL), random
// MASK, ROW and COL, and addresses that wrap or are TOPS-relative. Each
// packet's VU1 memory and ROW must match the model's. With pins, each case
// takes the next pinned shape (code with the mask bit, MODE, unsigned) and a
// cycle setting with no filling, so a shape vif_unpack sends to a fast loop
// runs that loop on every case.
Unpack_Pin :: struct {
	code, mode, unsigned: u32,
}

@(private = "file")
unpacks_random :: proc(pins: []Unpack_Pin = nil, cases := 6000) {
	v := &vu.vifs[1]
	saved := v^
	codes := [?]u32{0x0, 0x1, 0x2, 0x4, 0x5, 0x6, 0x8, 0x9, 0xa, 0xc, 0xd, 0xe, 0xf} // VN << 2 | VL
	seed: u32 = 0x2468ace
	next :: proc(seed: ^u32) -> u32 {
		seed^ = seed^ * 1103515245 + 12345
		return seed^ ~ seed^ << 13 ~ seed^ >> 17
	}
	want: [vu.VU1_MEM / 16][4]u32
	for case_ in 0 ..< cases {
		code := codes[next(&seed) % len(codes)] | (next(&seed) & 1 != 0 ? 0x10 : 0)
		cl, wl := next(&seed) % 6 + 1, next(&seed) % 6 + 1
		mode := next(&seed) % 3
		unsigned := next(&seed) & 1
		if len(pins) != 0 {
			p := pins[case_ % len(pins)]
			code, mode, unsigned = p.code, p.mode, p.unsigned
			wl = wl % cl + 1
		}
		vn, vl := code >> 2 & 3, code & 3
		mask := next(&seed)
		row := [4]u32{next(&seed), next(&seed), next(&seed), next(&seed)}
		col := [4]u32{next(&seed), next(&seed), next(&seed), next(&seed)}
		num := case_ % 50 == 0 ? 256 : next(&seed) % 40 + 1
		imm := next(&seed) & 0x83ff | unsigned << 14
		srcs := wl <= cl ? num : num / wl * cl + min(num % wl, cl)
		bits := vl == 3 ? 16 : (32 >> vl) * (vn + 1)
		words := make([]u32, (srcs * bits + 31) / 32, context.temp_allocator)
		for &w in words {w = next(&seed)}

		v.tops = 0x200
		for &b, k in vu.vu1_mem {b = u8(u32(k) * 7 + u32(case_))}
		copy(([^]u8)(&want)[:vu.VU1_MEM], vu.vu1_mem[:])
		wrow := row
		addr := imm & 0x3ff + (imm & 0x8000 != 0 ? v.tops : 0)
		cyc, sidx: u32
		elem := u32(32) >> vl
		for _ in 0 ..< num {
			filling := wl > cl && cyc >= cl
			val: [4]u32
			if !filling {
				bit := sidx * bits
				if vl == 3 {
					h := words[bit / 32] >> (bit % 32) & 0xffff
					val = {(h & 0x1f) << 3, (h >> 5 & 0x1f) << 3, (h >> 10 & 0x1f) << 3, (h >> 15) << 7}
				} else {
					for c in 0 ..= vn {
						b := bit + c * elem
						x := words[b / 32] >> (b % 32) & (elem == 32 ? 0xffffffff : (1 << elem) - 1)
						if unsigned == 0 && elem < 32 && x >> (elem - 1) != 0 {x |= ~u32(0) << elem}
						val[c] = x
					}
					switch vn {
					case 0: val = val[0]
					case 1: val = {val[0], val[1], val[0], val[1]}
					}
				}
				sidx += 1
			}
			mc := min(cyc, 3)
			q := &want[addr & 0x3ff]
			for c in u32(0) ..< 4 {
				sel := code & 0x10 != 0 ? mask >> (mc * 8 + c * 2) & 3 : 0
				if filling && sel == 0 {sel = 1}
				switch sel {
				case 0:
					x := val[c]
					if mode != 0 {x += wrow[c]}
					if mode == 2 {wrow[c] = x}
					q[c] = x
				case 1: q[c] = wrow[c]
				case 2: q[c] = col[mc]
				}
			}
			addr += 1
			cyc += 1
			if cyc == wl {
				if wl <= cl {addr += cl - wl}
				cyc = 0
			}
		}

		feed(v, 0x01000000 | wl << 8 | cl, 0x05000000 | mode, 0x20000000, mask)
		feed(v, 0x30000000, row[0], row[1], row[2], row[3], 0x31000000, col[0], col[1], col[2], col[3])
		packet := make([dynamic]u32, context.temp_allocator)
		append(&packet, (0x60 | code) << 24 | (num & 0xff) << 16 | imm)
		append(&packet, ..words)
		feed(v, ..packet[:])
		got := (^[vu.VU1_MEM / 16][4]u32)(&vu.vu1_mem[0])
		for qw in 0 ..< vu.VU1_MEM / 16 {
			if got[qw] != want[qw] {
				fail("UNPACK case %d %x imm %x num %d CL %d WL %d mode %d mask %08x: qword %x = %x, want %x", case_, code, imm, num, cl, wl, mode, mask, qw, got[qw], want[qw])
			}
		}
		if v.row != wrow {fail("UNPACK case %d %x CL %d WL %d mode %d mask %08x: row %x, want %x", case_, code, cl, wl, mode, mask, v.row, wrow)}
		free_all(context.temp_allocator)
	}
	v.cl, v.wl, v.mode, v.mask, v.row, v.col, v.tops = saved.cl, saved.wl, saved.mode, saved.mask, saved.row, saved.col, saved.tops
}

@(private = "file")
feed :: proc(vif: ^vu.Vif, code: ..u32) {
	w := code
	vu.vif_feed(vif, ([^]u8)(raw_data(w))[:len(w) * 4])
}

// Each pair as lower, upper.
@(private = "file")
put_pairs :: proc(addr: u32, pairs: ..[2]u32) {
	for p, k in pairs {
		put(addr + u32(k) * 8, p[0])
		put(addr + u32(k) * 8 + 4, p[1])
	}
}

// Q latency: DIV and SQRT write Q 7 pairs after issue, RSQRT 13. A read
// before then sees the old Q; a second DIV, SQRT or RSQRT, or WAITQ, lands
// the pending Q first; the E-bit end drains it; VU0 macro mode sees it at
// once. MULq vf<n>, vf2 with vf2 all ones reads Q into vf<n>.
@(private = "file")
q_latency :: proc() {
	NOP_L :: 0x8000033c
	NOP_U :: 0x000002ff
	E :: 1 << 30
	DIV :: 0x40 << 25 | 0b0011 << 21 | 1 << 16 | 0x3bc // DIV Q, vf0w, vf1x: 1 / 2
	SQRT :: 0x40 << 25 | 0b0100 << 21 | 1 << 16 | 0x3bd // SQRT Q, vf1y: sqrt 4
	RSQRT :: 0x40 << 25 | 0b1111 << 21 | 1 << 16 | 0x3be // RSQRT Q, vf0w, vf1w: 1 / sqrt 16
	WAITQ :: 0x40 << 25 | 0x3bf
	mulq :: proc(d: u32) -> u32 {return 0xf << 21 | 2 << 11 | d << 6 | 0x1c}
	v := &vu.vu0
	call := proc(v: ^vu.Vu, addr: u32) {
		v.vf[1].f, v.vf[2].f = {2, 4, 8, 16}, {1, 1, 1, 1}
		for r in 3 ..< 16 {v.vf[r] = {}}
		v.q, v.pend = 3, 0
		v.status = 0
		vu.vu_op(v, 0x4a000038 | (addr / 8) << 6) // VCALLMS
	}
	nops :: [2]u32{NOP_L, NOP_U}
	put_pairs(0x600, {DIV, mulq(3)}, {NOP_L, mulq(4)}, nops, nops, nops, nops, {NOP_L, mulq(5)}, {NOP_L, mulq(6)}, {RSQRT, mulq(7)},
		nops, nops, nops, nops, nops, nops, nops, nops, nops, nops, nops, {NOP_L, mulq(8)}, {NOP_L, mulq(9)},
		{SQRT, mulq(10)}, {DIV, mulq(11)}, {WAITQ, mulq(12)}, {RSQRT, mulq(13) | E}, {NOP_L, mulq(14)})
	call(v, 0x600)
	// The issuing pair and DIV +1 and +6 see 3, DIV +7 sees 1/2; RSQRT +12
	// still 1/2, +13 1/4; the DIV after the SQRT lands its 2; WAITQ lands
	// the DIV's 1/2 for the MULq beside it; the RSQRT before the E bit is
	// not seen by its delay slot, then lands at the end.
	want := [?]struct {
		r: int,
		q: f32,
	}{{3, 3}, {4, 3}, {5, 3}, {6, 0.5}, {7, 0.5}, {8, 0.5}, {9, 0.25}, {10, 0.25}, {11, 2}, {12, 0.5}, {13, 0.5}, {14, 0.5}}
	for w in want {if v.vf[w.r].f.x != w.q {fail("Q latency: vf%d.x = %v, want %v", w.r, v.vf[w.r].f.x, w.q)}}
	if v.q != 0.25 || v.pend != 0 {fail("Q latency: Q %v pend %d at the end, want 0.25 0", v.q, v.pend)}

	// B over a pair into the window: the pairs run count, so pair 7 is
	// DIV +6 and pair 8 DIV +7.
	B_2 :: 0x20 << 25 | 2 // B +2
	put_pairs(0x700, {DIV, NOP_U}, {B_2, NOP_U}, nops, {NOP_L, mulq(3)}, nops, nops, nops, {NOP_L, mulq(4)}, {NOP_L, mulq(5) | E}, nops)
	call(v, 0x700)
	if v.vf[3].f.x != 0 || v.vf[4].f.x != 3 || v.vf[5].f.x != 0.5 {fail("Q latency over a branch: vf3 %v vf4 %v vf5 %v, want 0 3 0.5", v.vf[3].f.x, v.vf[4].f.x, v.vf[5].f.x)}

	// A macro VDIV is seen by the next macro op.
	v.vf[1].f.x, v.vf[2].f.x, v.q = 1, 4, 3
	vu.vu0_macro(0x4a0003bc | 2 << 16 | 1 << 11) // VDIV Q, vf1x, vf2x
	if v.q != 0.25 || v.pend != 0 {fail("macro VDIV: Q %v pend %d, want 0.25 0", v.q, v.pend)}
}

// Stalls and the FDIV and EFU timing (PCSX2 microVU: Analyze.inl
// analyzeQreg/analyzePreg, Compile.inl mVUincCycles). A WAITQ, DIV, SQRT or
// RSQRT waits for a pending Q, a WAITP or EFU op for P to be one cycle from
// landing, and each stall cycle ages the late flags as a pair does. Status
// I and D of a DIV or SQRT are set by the first pair to start, after its
// stall, once 4 cycles are left: the third pair after issue (RSQRT the
// ninth), so FSAND
// reads D and sticky D alike, 4 pairs late, at +7 (+13); or at the E-bit
// end. P lands each EFU op's latency after issue.
@(private = "file")
stalls :: proc() {
	NOP_L :: 0x8000033c
	NOP_U :: 0x000002ff
	E :: 1 << 30
	sp :: proc(key, dest, ft, fs: u32) -> u32 {return 0x40 << 25 | dest << 21 | ft << 16 | fs << 11 | (key & 0x7c) << 4 | 0x3c | key & 3}
	add :: proc(d, s, t: u32) -> u32 {return 0xf << 21 | t << 16 | s << 11 | d << 6 | 0x28} // VADD.xyzw
	fmand :: proc(t: u32) -> u32 {return 0x1a << 25 | t << 16 | 2 << 11} // FMAND vi<t>, vi2
	fsand :: proc(t, imm: u32) -> u32 {return 0x16 << 25 | (imm & 0x800) << 10 | t << 16 | imm & 0x7ff}
	mfp :: proc(t: u32) -> u32 {return sp(0x64, 0xf, t, 0)}
	DIV_0 :: 0x40 << 25 | 0b0011 << 21 | 5 << 16 | 0x3bc // DIV Q, vf0w, vf5x: 1 / 0, D
	RSQRT_0 :: 0x40 << 25 | 0b0011 << 21 | 5 << 16 | 0x3be // RSQRT Q, vf0w, vf5x: 1 / sqrt 0, D
	DIV_2 :: 0x40 << 25 | 0b0011 << 21 | 6 << 16 | 0x3bc // DIV Q, vf0w, vf6x: 1 / 2
	WAITQ :: 0x40 << 25 | 0x3bf
	nops :: [2]u32{NOP_L, NOP_U}
	end :: [2]u32{NOP_L, NOP_U | E}
	// VU0 from addr with vf1 + vf2 negative (MAC 0xf0), vf5 0, vf6.x 2.
	call := proc(addr: u32) {
		v := &vu.vu0
		v.vf[1].f, v.vf[2].f = {-1, -2, -3, -4}, {}
		for r in 3 ..< 32 {v.vf[r] = {}}
		v.vf[6].f = {2, 2, 2, 2}
		v.vi = {}
		v.vi[2] = 0xffff
		v.mac, v.status, v.clip = 0, 0, 0
		v.old_mac, v.old_status, v.old_clip = {}, {}, {}
		v.q, v.pend = 3, 0
		vu.vu_op(v, 0x4a000038 | (addr / 8) << 6) // VCALLMS
	}
	v := &vu.vu0

	// DIV, an ADD that changes MAC, a WAITQ for the 5 cycles left, then
	// FMAND: the stall ages MAC past the 4-pair delay, so it sees the ADD's.
	put_pairs(0x900, {DIV_2, NOP_U}, {NOP_L, add(3, 1, 2)}, {WAITQ, NOP_U}, {fmand(4), NOP_U}, end, nops)
	call(0x900)
	if v.vi[4] != 0xf0 || v.q != 0.5 {fail("WAITQ stall: FMAND %x Q %v, want f0 0.5", v.vi[4], v.q)}
	// Without the WAITQ it is two pairs after the ADD, and does not.
	put_pairs(0x900, {DIV_2, NOP_U}, {NOP_L, add(3, 1, 2)}, nops, {fmand(4), NOP_U}, end, nops)
	call(0x900)
	if v.vi[4] != 0 {fail("no stall: FMAND %x, want 0", v.vi[4])}

	// DIV by 0: D and sticky D, both read 4 pairs late, from DIV +7. The
	// pair at +3 sets them; an FSAND there sees neither.
	put_pairs(0xa00, {DIV_0, NOP_U}, {fsand(3, 0x800), NOP_U}, {fsand(4, 0x800), NOP_U}, {fsand(5, 0x800), NOP_U}, nops, nops,
		{fsand(6, 0x820), NOP_U}, {fsand(7, 0x820), NOP_U}, end, nops)
	call(0xa00)
	got := [5]u16{v.vi[3], v.vi[4], v.vi[5], v.vi[6], v.vi[7]}
	if got != ([5]u16{0, 0, 0, 0, 0x820}) {fail("DIV D timing: +1 +2 +3 DS, +6 +7 D|DS = %x, want 0 0 0 0 820", got)}
	// RSQRT: D and sticky D from +13.
	put_pairs(0xa00, {RSQRT_0, NOP_U}, nops, nops, nops, nops, nops, nops, nops, {fsand(3, 0x800), NOP_U}, {fsand(4, 0x800), NOP_U},
		nops, nops, {fsand(5, 0x820), NOP_U}, {fsand(6, 0x820), NOP_U}, end, nops)
	call(0xa00)
	got4 := [4]u16{v.vi[3], v.vi[4], v.vi[5], v.vi[6]}
	if got4 != ([4]u16{0, 0, 0, 0x820}) {fail("RSQRT D timing: +8 +9 DS, +12 +13 D|DS = %x, want 0 0 0 820", got4)}
	// Q's wait reaches 4 inside a WAITQ's stall: the WAITQ pair sets D once
	// the flags it starts with are taken, so D and sticky D read from +5.
	put_pairs(0xa00, {DIV_0, NOP_U}, {WAITQ, NOP_U}, {fsand(3, 0x800), NOP_U}, nops, {fsand(4, 0x820), NOP_U}, {fsand(5, 0x820), NOP_U}, end, nops)
	call(0xa00)
	got3 := [3]u16{v.vi[3], v.vi[4], v.vi[5]}
	if got3 != ([3]u16{0, 0, 0x820}) {fail("WAITQ stall D timing: +2 DS, +4 +5 D|DS = %x, want 0 0 820", got3)}
	// The E bit's end sets them.
	put_pairs(0xa00, {DIV_0, NOP_U | E}, nops)
	call(0xa00)
	if v.status & 0x830 != 0x820 || v.pend != 0 {fail("DIV D at the end: status %x pend %d, want 820 0", v.status, v.pend)}
	// Back-to-back: the second DIV's stall sets the first's D, its own
	// clears it, leaving only the sticky bit. The FSAND 4 pairs after the
	// second DIV sees the sticky bit its stall set.
	put_pairs(0xa00, {DIV_0, NOP_U}, {DIV_2, NOP_U}, nops, nops, nops, {fsand(3, 0x800), NOP_U}, end, nops)
	call(0xa00)
	if v.vi[3] != 0x800 || v.status & 0x830 != 0x800 || v.q != 0.5 {fail("back-to-back DIV: DS %x status %x Q %v, want 800 800 0.5", v.vi[3], v.status & 0x830, v.q)}

	// A loop of three runs: each DIV after the first stalls 3 cycles to
	// land the one before, 1 / 2, 1 / 4 and 1 / 8 as the ADD in its pair
	// doubles vf6; ADDq sums Q three times a run: 3 3 3, 1/2 x3, 1/4 x3.
	// The IBNE reads vi1 from before the IADDI (the branch VI delay), so
	// it counts from 2 to 0, leaving vi1 -1; the IADDIU is out of its
	// reach.
	ADDQ :: 0xf << 21 | 3 << 11 | 3 << 6 | 0x20 // ADDq.xyzw vf3, vf3, Q
	put_pairs(0xb00, {0x08 << 25 | 1 << 16 | 2, NOP_U}, nops, nops, {DIV_2, add(6, 6, 6)}, {0x40 << 25 | 1 << 16 | 1 << 11 | 0x1f << 6 | 0x32, ADDQ},
		{0x29 << 25 | 1 << 16 | 0x7fd, ADDQ}, {NOP_L, ADDQ}, {NOP_L, 0xf << 21 | 5 << 6 | 0x1c | E}, nops)
	call(0xb00)
	if v.vf[3].f.x != 11.25 || v.vf[5].f.w != 0.25 || v.q != 0.125 || v.vi[1] != 0xffff {fail("Q loop: sum %v MULq %v Q %v vi1 %x, want 11.25 0.25 0.125 ffff", v.vf[3].f.x, v.vf[5].f.w, v.q, v.vi[1])}

	// VU1's EFU: each op, then MFP at issue + latency - 1 (the old P) and
	// + latency (the new).
	u := &vu.vu1
	call1 := proc(code: []u32) {
		u := &vu.vu1
		u.vf[1].f = {2, 3, 4, 5}
		u.vf[8].f, u.vf[9].f = {-1, -2, -3, -4}, {}
		for r in 3 ..< 8 {u.vf[r] = {}}
		u.vi = {}
		u.vi[2] = 0xffff
		u.mac, u.old_mac = 0, {}
		u.p, u.pend = 1, 0
		mpg(&vu.vifs[1], code)
		vu.vu1_start(0)
	}
	LATENCY := [?][2]u32{{0x70, 11}, {0x71, 18}, {0x72, 18}, {0x73, 24}, {0x74, 54}, {0x75, 54}, {0x76, 12}, {0x78, 12}, {0x79, 18}, {0x7a, 12}, {0x7c, 29}, {0x7d, 54}, {0x7e, 44}}
	for l in LATENCY {
		code := make([dynamic]u32, context.temp_allocator)
		append(&code, sp(l[0], 0b1110, 0, 1), NOP_U)
		for _ in 0 ..< l[1] - 2 {append(&code, NOP_L, NOP_U)}
		append(&code, mfp(3), NOP_U, mfp(4), NOP_U, NOP_L, NOP_U | E, NOP_L, NOP_U)
		call1(code[:])
		if u.vf[3].f.x != 1 || u.vf[4].f.x != u.p || u.p == 1 || u.pend != 0 {
			fail("EFU %x latency %d: P at -1 %v, at it %v, end %v", l[0], l[1], u.vf[3].f.x, u.vf[4].f.x, u.p)
		}
	}
	ESQRT :: 0x40 << 25 | 1 << 11 | 0x7bc // ESQRT P, vf1x: sqrt 2
	ERCPR :: 0x40 << 25 | 1 << 11 | 0x7be // ERCPR P, vf1x: 1 / 2
	// WAITP after an ADD that changes MAC: 9 stall cycles (12 less the 2
	// pairs run, less 1), so FMAND after it sees the ADD's, and P has landed.
	code := [?]u32{ESQRT, NOP_U, NOP_L, add(7, 8, 9), sp(0x7b, 0, 0, 0), NOP_U, fmand(4), NOP_U, mfp(5), NOP_U, NOP_L, NOP_U | E, NOP_L, NOP_U}
	call1(code[:])
	if u.vi[4] != 0xf0 || u.vf[5].f.x != f32(1.4142135) {fail("WAITP stall: FMAND %x P %v, want f0 1.4142135", u.vi[4], u.vf[5].f.x)}
	// An EFU op lands the one before it; one pending at the E bit lands at
	// the end.
	code2 := [?]u32{ESQRT, NOP_U, ERCPR, NOP_U, mfp(6), NOP_U, NOP_L, NOP_U | E, NOP_L, NOP_U}
	call1(code2[:])
	if u.vf[6].f.x != f32(1.4142135) || u.p != 0.5 || u.pend != 0 {fail("EFU after EFU: MFP %v P %v pend %d, want 1.4142135 0.5 0", u.vf[6].f.x, u.p, u.pend)}
}

// Q, P and status I and D read at every distance from their issue and
// after a stall at every distance (vu_programs.qp_programs), on VU1 in the
// interpreter from a fixed state: a hash of each program's vf, vi, Q, P,
// MAC and status must be the one the countdown timing gave (main 20a209f,
// before Q and P landed at their cycles). A mismatch prints the table.
@(private = "file")
qp_faithful :: proc() {
	// Hashes from main 20a209f, which ticked q_wait/p_wait down each pair.
	WANT := []u64{
		0xa2d807d0139a427f, 0xbce94e42b91bc5cb, 0xbce94e42b91bc5cb, 0xbce94e42b91bc5cb,
		0x030ed270c9b8fdab, 0x030ed270c9b8fdab, 0x030ed270c9b8fdab, 0x030ed270c9b8fdab,
		0x030ed270c9b8fdab, 0xd43a84e687a21a38, 0x9dd01d918bb40f2d, 0x90009480daa435f5,
		0xad49feb95095e90b, 0xad49feb95095e90b, 0xad49feb95095e90b, 0xad49feb95095e90b,
		0xad49feb95095e90b, 0xad49feb95095e90b, 0xad49feb95095e90b, 0xad49feb95095e90b,
		0xad49feb95095e90b, 0xad49feb95095e90b, 0xad49feb95095e90b, 0xad49feb95095e90b,
		0xad49feb95095e90b, 0xad49feb95095e90b, 0xaaaba556bdf88762, 0xef56e2d8d78ae1db,
		0xf37c3769fba1431f, 0x2ec1d6ea53e88762, 0xb23c51f890688762, 0x2ec1d6ea53e88762,
		0xb23c51f890688762, 0x2ec1d6ea53e88762, 0xb23c51f890688762, 0x2ec1d6ea53e88762,
		0xb23c51f890688762, 0x2ec1d6ea53e88762, 0xb23c51f890688762, 0x2ec1d6ea53e88762,
		0xb23c51f890688762, 0x2ec1d6ea53e88762, 0xb23c51f890688762, 0x2ec1d6ea53e88762,
		0xb23c51f890688762, 0x2ec1d6ea53e88762, 0xb23c51f890688762, 0x2ec1d6ea53e88762,
		0xb23c51f890688762, 0x2ec1d6ea53e88762, 0xb23c51f890688762, 0x8e7262f318e88762,
		0x0c71af7e4b688762, 0x8e7262f318e88762, 0x0c71af7e4b688762,
	}
	u := &vu.vu1
	progs := vu_programs.qp_programs()
	got := make([]u64, len(progs), context.temp_allocator)
	for w, k in progs {
		vu.vu_drain(u)
		u.vf[0].f = {0, 0, 0, 1}
		for r in 1 ..< 32 {u.vf[r].f = {f32(r) - 7.5, f32(r) * 0.25, -f32(r), f32(r) + 1}}
		u.vf[1].f.x = 0 // DIV vf0.w / vf1.x: D; SQRT and RSQRT of vf1.y and vf1.w: neither
		u.vf[1].f.y = -4 // SQRT of a negative: I
		u.vi = {}
		u.vi[2] = 0xffff
		u.mac, u.status, u.clip = 0, 0, 0
		u.old_mac, u.old_status, u.old_clip = {}, {}, {}
		u.q, u.p = 3, 5
		mpg(&vu.vifs[1], w)
		vu.vu1_start(0)
		h := u64(0xcbf29ce484222325)
		mix :: proc(h: ^u64, x: u32) {h^ = (h^ ~ u64(x)) * 0x100000001b3}
		for r in 0 ..< 32 {for l in 0 ..< 4 {mix(&h, u.vf[r].u[l])}}
		for r in 0 ..< 16 {mix(&h, u32(u.vi[r]))}
		mix(&h, transmute(u32)u.q)
		mix(&h, transmute(u32)u.p)
		mix(&h, u.mac)
		mix(&h, u.status)
		got[k] = h
	}
	if !slice.equal(got, WANT[:]) {
		fmt.eprintln("qp_faithful got:")
		for h in got {fmt.eprintf("0x%016x, ", h)}
		fmt.eprintln()
		fail("Q and P timing: %d programs, %d hashes wanted, the table above differs", len(got), len(WANT))
	}
}

@(private = "file")
flag_delay :: proc() {
	NOP_L :: 0x8000033c
	NOP_U :: 0x000002ff
	E :: 1 << 30
	ADD_3_1_2 :: 0xf << 21 | 2 << 16 | 1 << 11 | 3 << 6 | 0x28 // VADD.xyzw vf3, vf1, vf2
	CLIP_1_2 :: 0xe << 21 | 2 << 16 | 1 << 11 | 0x1ff // VCLIPw.xyz vf1, vf2
	fmand :: proc(t: u32) -> u32 {return 0x1a << 25 | t << 16 | 2 << 11} // FMAND vi<t>, vi2
	fcget :: proc(t: u32) -> u32 {return 0x1c << 25 | t << 16}
	fsand :: proc(t: u32) -> u32 {return 0x16 << 25 | t << 16 | 0x82} // FSAND vi<t>, S | SS
	v := &vu.vu0
	call := proc(v: ^vu.Vu, addr: u32) {
		v.vf[1].f = {-1, -2, -3, -4}
		v.vf[2].f = {0, 0, 0, 0.5}
		v.vi = {}
		v.vi[2] = 0xffff
		v.mac, v.status, v.clip = 0, 0, 0
		vu.vu_op(v, 0x4a000038 | (addr / 8) << 6) // VCALLMS
	}
	// The ADD sets the four sign bits of MAC (0xf0) and status S and SS; the
	// CLIP sets the three minus bits (0x2a). The FSAND two pairs after the
	// ADD sees neither S nor the sticky SS (both 4 pairs late); the one in the
	// delay slot after the E bit, seven after, sees both.
	put_pairs(0x200, {NOP_L, ADD_3_1_2}, {fmand(1), NOP_U}, {fsand(3), CLIP_1_2}, {fmand(4), NOP_U}, {fmand(5), NOP_U}, {fcget(6), NOP_U}, {fcget(7), NOP_U | E}, {fsand(8), NOP_U})
	call(v, 0x200)
	want := [?][2]u16{{1, 0}, {3, 0}, {4, 0}, {5, 0xf0}, {6, 0}, {7, 0x2a}, {8, 0x82}}
	for w in want {if v.vi[w[0]] != w[1] {fail("flag delay: vi%d = %x, want %x", w[0], v.vi[w[0]], w[1])}}

	// FSSET with an FMAC in the same pair keeps the FMAC's non-sticky bits:
	// the SUB sets Z (and sticky ZS, which FSSET replaces with D); the FSAND
	// four pairs later sees Z | sticky D.
	SUB_3_0_0 :: 0xf << 21 | 3 << 6 | 0x2c // VSUB.xyzw vf3, vf0, vf0
	FSSET_D :: 0x15 << 25 | 1 << 21 // FSSET 0x800
	FSAND_ALL :: 0x16 << 25 | 1 << 21 | 10 << 16 | 0x7ff // FSAND vi10, 0xfff
	put_pairs(0x280, {FSSET_D, SUB_3_0_0}, {NOP_L, NOP_U}, {NOP_L, NOP_U}, {NOP_L, NOP_U}, {FSAND_ALL, NOP_U}, {NOP_L, NOP_U | E}, {NOP_L, NOP_U})
	call(v, 0x280)
	if v.vi[10] != 0x801 {fail("FSSET with an FMAC: vi10 = %x, want 801", v.vi[10])}

	// FCSET with a CLIP in the same pair: FCSET wins, also when its value
	// equals the clip before the pair. The FCGET four pairs on sees 0x15.
	FCSET_15 :: 0x11 << 25 | 0x15 // FCSET 0x15
	put_pairs(0x300, {FCSET_15, NOP_U}, {FCSET_15, CLIP_1_2}, {NOP_L, NOP_U}, {NOP_L, NOP_U}, {NOP_L, NOP_U}, {fcget(11), NOP_U}, {NOP_L, NOP_U | E}, {NOP_L, NOP_U})
	call(v, 0x300)
	if v.vi[11] != 0x15 {fail("FCSET with a CLIP: vi11 = %x, want 15", v.vi[11])}

	// B over a pair: the FMAND after it is the third pair run after the ADD.
	B_2 :: 0x20 << 25 | 2 // B +2
	put_pairs(0x300, {NOP_L, ADD_3_1_2}, {B_2, NOP_U}, {NOP_L, NOP_U}, {fmand(9), NOP_U}, {fmand(4), NOP_U}, {fmand(5), NOP_U | E}, {NOP_L, NOP_U})
	call(v, 0x300)
	if v.vi[9] != 0 || v.vi[4] != 0 || v.vi[5] != 0xf0 {fail("flag delay over a branch: vi9 %x vi4 %x vi5 %x, want 0 0 f0", v.vi[9], v.vi[4], v.vi[5])}

	// A new program sees the flags the last one (or the EE) left at once.
	put_pairs(0x400, {fmand(1), NOP_U | E}, {NOP_L, NOP_U})
	v.mac = 0x1234
	v.vi[1], v.vi[2] = 0, 0xffff
	vu.vu_op(v, 0x4a000038 | (0x400 / 8) << 6)
	if v.vi[1] != 0x1234 {fail("flag delay at a program's start: vi1 = %x, want 1234", v.vi[1])}

	// The upper and the lower writing one VF: the upper's write stands and
	// the lower's is dropped whole (PCSX2 mVUsetCycles), here a MOVE.x of
	// another value and an LQI, which still bumps vi5.
	MOVE_X_3_2 :: 0x40 << 25 | 0b1000 << 21 | 3 << 16 | 2 << 11 | 0x33c // MOVE.x vf3, vf2
	LQI_3_5 :: 0x40 << 25 | 0xf << 21 | 3 << 16 | 5 << 11 | 0x37c // LQI.xyzw vf3, (vi5++)
	put_pairs(0x480, {MOVE_X_3_2, ADD_3_1_2}, {LQI_3_5, ADD_3_1_2}, {NOP_L, NOP_U | E}, {NOP_L, NOP_U})
	call(v, 0x480)
	if v.vf[3].f != {-1, -2, -3, -3.5} || v.vi[5] != 1 {fail("upper and lower writing one VF: vf3 %v vi5 %d, want [-1, -2, -3, -3.5] 1", v.vf[3].f, v.vi[5])}

	// VU1 delays its MAC too.
	vu.vu1.vf[1].f = {-1, -2, -3, -4}
	vu.vu1.vf[2] = {}
	vu.vu1.vi = {}
	vu.vu1.vi[2] = 0xffff
	vu.vu1.mac = 0
	code := [?]u32{NOP_L, ADD_3_1_2, fmand(4), NOP_U, NOP_L, NOP_U, fmand(3), NOP_U, fmand(5), NOP_U | E, NOP_L, NOP_U}
	mpg(&vu.vifs[1], code[:])
	vu.vu1_start(0)
	if vu.vu1.vi[4] != 0 || vu.vu1.vi[3] != 0 || vu.vu1.vi[5] != 0xf0 {fail("VU1 flag delay: vi4 %x vi3 %x vi5 %x, want 0 0 f0", vu.vu1.vi[4], vu.vu1.vi[3], vu.vu1.vi[5])}
}

@(private = "file")
ibit :: proc() {
	v := &vu.vifs[1]
	stat := mem.hw_reg(vu.VIF0_STAT + 0x400)
	mem.intc_stat = 0
	// STCYCL with the i-bit, then BASE 5, ITOPS 7.
	feed(v, 0x81000404, 0x03000005, 0x04000007)
	if v.cl != 4 || v.wl != 4 {fail("i-bit STCYCL did not run: cl %d wl %d", v.cl, v.wl)}
	if v.base != 0 || v.itops != 0 {fail("VIF1 ran past its i-bit: base %d itops %d", v.base, v.itops)}
	if !v.stalled || stat^ & (vu.VIF_STAT_VIS | vu.VIF_STAT_INT) != vu.VIF_STAT_VIS | vu.VIF_STAT_INT {fail("i-bit: stalled %v STAT %x", v.stalled, stat^)}
	if mem.intc_stat != 1 << 5 {fail("i-bit raised INTC %x, want VIF1's", mem.intc_stat)}
	// VIF1_CODE holds the code that stalled, which an interrupt handler reads.
	code := mem.hw_reg(vu.VIF0_CODE + 0x400)
	if code^ != 0x81000404 {fail("i-bit: VIF1_CODE %08x, want 81000404", code^)}
	// A later transfer waits too; MODE 1.
	mem.intc_stat = 0
	feed(v, 0x05000001)
	if v.mode != 0 || mem.intc_stat != 0 {fail("a stalled VIF1 ran a transfer: mode %d INTC %x", v.mode, mem.intc_stat)}
	vu.vif_fbrst(1, 8)
	if v.stalled || stat^ & vu.VIF_STAT_STALL != 0 {fail("STC: stalled %v STAT %x", v.stalled, stat^)}
	if v.base != 5 || v.itops != 7 || v.mode != 1 {fail("STC: base %d itops %d mode %d, want 5 7 1", v.base, v.itops, v.mode)}
	if mem.intc_stat != 0 || len(v.hold) != 0 {fail("STC: INTC %x, %d bytes left", mem.intc_stat, len(v.hold))}
	if code^ != 0x05000001 {fail("STC: VIF1_CODE %08x, want the last code run, 05000001", code^)}

	// VIF0 raises its own INTC; with MII it neither raises nor stalls.
	feed(&vu.vifs[0], 0x80000000)
	if !vu.vifs[0].stalled || mem.intc_stat != 1 << 4 {fail("VIF0 i-bit: stalled %v INTC %x", vu.vifs[0].stalled, mem.intc_stat)}
	vu.vif_fbrst(0, 8)
	mem.intc_stat = 0
	mem.hw_reg(vu.VIF0_ERR + 0x400)^ = vu.VIF_ERR_MII
	feed(v, 0x83000009, 0x05000000)
	if v.stalled || mem.intc_stat != 0 || v.base != 9 || v.mode != 0 {fail("MII i-bit: stalled %v INTC %x base %d mode %d", v.stalled, mem.intc_stat, v.base, v.mode)}
	mem.hw_reg(vu.VIF0_ERR + 0x400)^ = 0
	v.cl, v.wl, v.base, v.itops = 1, 1, 0, 0
	mem.intc_stat, mem.intc_pending = 0, 0
}

// VIF1 holds BASE 1, BASE 2 (both with the i-bit), BASE 3 and the first
// word of an STMASK after an i-bit NOP: each STC runs on to the next stall,
// so what waits starts inside hold. A second transfer brings the
// STMASK's word and BASE 7. From a copy of the state after the first STC,
// the same steps end the same way. FBRST.RST with words waiting drops them:
// what waits after it starts at its own first word.
@(private = "file")
vif_head :: proc() {
	v := &vu.vifs[1]
	stc :: proc() {vu.vif_fbrst(1, 8)}
	steps :: proc(v: ^vu.Vif, from: string) {
		stc() // BASE 2, stalls again
		if v.base != 2 || !v.stalled {fail("VIF head (%s): second STC: base %d stalled %v, want 2 true", from, v.base, v.stalled)}
		feed(v, 0xaaaaaaaa, 0x03000007) // the STMASK's word, BASE 7: waits
		if v.mask != 0 || v.base != 2 {fail("VIF head (%s): stalled VIF1 ran a transfer: mask %x base %d", from, v.mask, v.base)}
		stc() // BASE 3, STMASK, BASE 7
		if v.stalled || v.base != 7 || v.mask != 0xaaaaaaaa {fail("VIF head (%s): third STC: stalled %v base %d mask %x, want false 7 aaaaaaaa", from, v.stalled, v.base, v.mask)}
		if len(v.hold) != 0 {fail("VIF head (%s): %d bytes held after all ran", from, len(v.hold))}
	}
	mem.intc_stat = 0
	feed(v, 0x80000000, 0x83000001, 0x83000002, 0x03000003, 0x20000000)
	if !v.stalled || v.base != 0 {fail("VIF head: i-bit NOP: stalled %v base %d", v.stalled, v.base)}
	stc() // BASE 1, stalls with BASE 2 on waiting
	if v.base != 1 || !v.stalled || len(v.hold) == 0 {fail("VIF head: first STC: base %d stalled %v, %d bytes held, want 1 true >0", v.base, v.stalled, len(v.hold))}
	saved, saved_bytes := v^, slice.clone(v.hold[:])
	steps(v, "fed")
	v.mask = 0
	v^ = saved
	v.hold = {}
	append(&v.hold, ..saved_bytes)
	steps(v, "copy")

	v.mask = 0
	feed(v, 0x80000000, 0x83000001, 0x03000002, 0x03000003)
	stc() // BASE 1, stalls with words waiting past head
	if len(v.hold) == 0 {fail("VIF head: before RST: nothing held")}
	vu.vif_fbrst(1, 1)
	if len(v.hold) != 0 {fail("VIF head: RST left %d bytes held", len(v.hold))}
	feed(v, 0x80000000, 0x03000009)
	stc()
	if v.base != 9 || len(v.hold) != 0 {fail("VIF head: after RST: base %d, %d bytes held, want 9 0", v.base, len(v.hold))}
	v.base, v.mask = 0, 0
	mem.intc_stat, mem.intc_pending = 0, 0
	delete(saved_bytes)
}

// One A+D qword: data to GS register reg.
@(private = "file")
gif_ad :: proc(reg: u8, data: u32) -> [4]u32 {return {data, 0, u32(reg), 0}}

// A PACKED GIFtag of nloop A+D qwords, with EOP.
@(private = "file")
gif_tag :: proc(nloop: u32) -> [4]u32 {return {nloop | 1 << 15, 1 << 28, 0xe, 0}}

@(private = "file")
gif_paths :: proc() {
	tag, ad40, ad41, ad42 := gif_tag(2), gif_ad(0x40, 0x1111), gif_ad(0x41, 0x2222), gif_ad(0x42, 0x3333)
	gs.state.regs[0x40], gs.state.regs[0x41], gs.state.regs[0x42] = 0, 0, 0
	// DIRECT 2: the tag and the first of its two A+D qwords.
	feed(&vu.vifs[1], 0x50000002, tag[0], tag[1], tag[2], tag[3], ad40[0], ad40[1], ad40[2], ad40[3])
	kick := [2][4]u32{gif_tag(1), ad41}
	copy(vu.vu1_mem[:32], ([^]u8)(&kick)[:32])
	vu.vu1_xgkick(0)
	vu.vu1_kick_flush()
	if gs.state.regs[0x41] != 0 {fail("XGKICK inside a split DIRECT packet went in before the packet's end")}
	feed(&vu.vifs[1], 0x50000001, ad42[0], ad42[1], ad42[2], ad42[3])
	r := gs.state.regs
	if r[0x40] != 0x1111 || r[0x41] != 0x2222 || r[0x42] != 0x3333 {
		fail("XGKICK inside a split DIRECT packet: GS 40 %x 41 %x 42 %x, want 1111 2222 3333", r[0x40], r[0x41], r[0x42])
	}
	gif_slices(true)
	gif_slices(false)
	gif_directhl()
	gif_rst()
	gif_stat_bits()
	gif_packed_cut()
	gif_packed_p3_stop()
	gif_mask()
	gif_mask_rst()
	gif_guard()
}

// What each host-to-local transfer carried: its bytes, and GS register
// 0x41 (written by the test's XGKICK) when it came.
@(private = "file")
Gif_Image :: struct {
	bytes: int,
	r41:   u64,
}

@(private = "file")
gif_images: [dynamic]Gif_Image

@(private = "file")
gif_image_log :: proc(d: []u8) {append(&gif_images, Gif_Image{len(d), gs.state.regs[0x41]})}

// An IMAGE GIFtag of nloop qwords, with EOP, then the image qwords.
@(private = "file")
gif_image :: proc(nloop: u32) -> []u8 {
	b := make([]u8, 16 * (1 + int(nloop)), context.temp_allocator)
	w := ([^]u32)(raw_data(b))
	w[0], w[1] = nloop | 1 << 15, 2 << 26
	return b
}

// Put the XGKICK packet (A+D 0x2222 to 0x41) in VU1 memory and kick it.
@(private = "file")
gif_kick :: proc() {
	kick := [2][4]u32{gif_tag(1), gif_ad(0x41, 0x2222)}
	copy(vu.vu1_mem[:32], ([^]u8)(&kick)[:32])
	vu.vu1_xgkick(0)
	vu.vu1_kick_flush()
}

@(private = "file")
gif_clear :: proc() {
	gs.state.regs[0x40], gs.state.regs[0x41], gs.state.regs[0x42] = 0, 0, 0
	mem.hw_reg(0x3010)^ = 0 // GIF_MODE
	gif.gif_mskpath3(false)
	clear(&gif_images)
}

// PATH3 holds the GIF in an open PACKED tag, so an XGKICK waits; the next
// PATH3 feed ends that tag and sends a 32-qword IMAGE, which with IMT
// stops after 8 qwords for the XGKICK.
@(private = "file")
gif_slices :: proc(imt: bool) {
	gif_clear()
	gs.state.transfer = gif_image_log
	defer gs.state.transfer = nil
	if imt {mem.hw_reg(0x3010)^ = 4}
	open := [2][4]u32{{1, 1 << 28, 0xe, 0}, gif_ad(0x40, 0x1111)} // no EOP
	gif.gif_feed(2, ([^]u8)(&open)[:32])
	gif_kick()
	if gs.state.regs[0x41] != 0 {fail("XGKICK went in while PATH3 held the GIF (imt %v)", imt)}
	gif.gif_feed(2, gif_image(32))
	g := gif_images[:]
	if gs.state.regs[0x41] != 0x2222 {fail("XGKICK still waits after PATH3's packet (imt %v)", imt)}
	if imt {
		if len(g) != 2 || g[0] != {128, 0} || g[1] != {384, 0x2222} {fail("IMT slice: transfers %v, want 128 bytes before the XGKICK and 384 after", g)}
	} else if len(g) != 1 || g[0] != {512, 0} {
		fail("no IMT: transfers %v, want 512 bytes before the XGKICK", g)
	}
	// IMT: an XGKICK during an IMAGE fed in two parts goes in between them.
	if !imt {return}
	gif_clear()
	mem.hw_reg(0x3010)^ = 4
	img := gif_image(32)
	gif.gif_feed(2, img[:256])
	gif_kick()
	if gs.state.regs[0x41] != 0x2222 {fail("IMT: XGKICK between two parts of an IMAGE waited")}
	gif.gif_feed(2, img[256:])
	if len(gif_images) != 2 || gif_images[1] != {272, 0x2222} {fail("IMT: IMAGE's second part %v", gif_images[:])}
}

// A DIRECTHL during a PATH3 IMAGE stalls VIF1, IMT or not, and goes in
// once the IMAGE ends.
@(private = "file")
gif_directhl :: proc() {
	gif_clear()
	mem.hw_reg(0x3010)^ = 4
	img := gif_image(32)
	gif.gif_feed(2, img[:256])
	tag, ad42 := gif_tag(1), gif_ad(0x42, 0x3333)
	feed(&vu.vifs[1], 0x51000002, tag[0], tag[1], tag[2], tag[3], ad42[0], ad42[1], ad42[2], ad42[3])
	if gs.state.regs[0x42] != 0 || !vu.vifs[1].gif_wait {fail("DIRECTHL during a PATH3 IMAGE: GS 42 %x, VIF1 waiting %v", gs.state.regs[0x42], vu.vifs[1].gif_wait)}
	gif.gif_feed(2, img[256:])
	if gs.state.regs[0x42] != 0x3333 || vu.vifs[1].gif_wait {fail("DIRECTHL after the IMAGE: GS 42 %x, VIF1 waiting %v", gs.state.regs[0x42], vu.vifs[1].gif_wait)}
	gif_clear()
}

// GIF_CTRL.RST while PATH3 is inside a packet, an XGKICK waits and VIF1
// holds a DIRECT: the XGKICK is dropped, the DIRECT goes in, and PATH3's
// next qword is a tag. Then VIF1's FBRST.RST while it holds a DIRECT: the
// DIRECT and the code after it are dropped, and the end of PATH3's packet
// lets nothing in. Last, VIF0's FBRST.RST drops a code waiting out an
// i-bit stall.
@(private = "file")
gif_rst :: proc() {
	gif_clear()
	held := [2][4]u32{{2 | 1 << 15, 1 << 28, 0xe, 0}, gif_ad(0x40, 0x1111)} // 2 loops, 1 sent
	tag, ad42 := gif_tag(1), gif_ad(0x42, 0x3333)
	gif.gif_feed(2, ([^]u8)(&held)[:32])
	gif_kick()
	feed(&vu.vifs[1], 0x50000002, tag[0], tag[1], tag[2], tag[3], ad42[0], ad42[1], ad42[2], ad42[3])
	if gs.state.regs[0x42] != 0 || !vu.vifs[1].gif_wait {fail("DIRECT while PATH3 holds the GIF: GS 42 %x, VIF1 waiting %v", gs.state.regs[0x42], vu.vifs[1].gif_wait)}
	gif.gif_reset()
	r := gs.state.regs
	if r[0x41] != 0 || r[0x42] != 0x3333 || vu.vifs[1].gif_wait {
		fail("GIF_CTRL.RST: GS 41 %x 42 %x, VIF1 waiting %v, want 0 3333 false", r[0x41], r[0x42], vu.vifs[1].gif_wait)
	}
	pkt := [2][4]u32{gif_tag(1), gif_ad(0x40, 0x4444)}
	gif.gif_feed(2, ([^]u8)(&pkt)[:32])
	if gs.state.regs[0x40] != 0x4444 {fail("GIF_CTRL.RST: PATH3 did not start again on a tag: GS 40 %x", gs.state.regs[0x40])}

	gif_clear()
	gif.gif_feed(2, ([^]u8)(&held)[:32])
	feed(&vu.vifs[1], 0x50000002, tag[0], tag[1], tag[2], tag[3], ad42[0], ad42[1], ad42[2], ad42[3], 0x01000404)
	cl := vu.vifs[1].cl
	vu.vif_fbrst(1, 1)
	if len(vu.vifs[1].hold) != 0 || vu.vifs[1].gif_wait {fail("VIF1 FBRST.RST: %d bytes held, waiting %v", len(vu.vifs[1].hold), vu.vifs[1].gif_wait)}
	end := gif_ad(0x41, 0x5555)
	gif.gif_feed(2, ([^]u8)(&end)[:16])
	r = gs.state.regs
	if r[0x41] != 0x5555 || r[0x42] != 0 || vu.vifs[1].cl != cl {
		fail("VIF1 FBRST.RST: GS 41 %x 42 %x, CL %d, want 5555 0 %d", r[0x41], r[0x42], vu.vifs[1].cl, cl)
	}

	cl = vu.vifs[0].cl
	feed(&vu.vifs[0], 0x80000000, 0x01000404) // NOP with the i-bit, then STCYCL 4,4
	if !vu.vifs[0].stalled {fail("VIF0 i-bit did not stall")}
	vu.vif_fbrst(0, 1)
	vu.vif_fbrst(0, 8)
	stat := mem.hw_reg(vu.VIF0_STAT)^
	if vu.vifs[0].stalled || len(vu.vifs[0].hold) != 0 || stat & vu.VIF_STAT_STALL != 0 || vu.vifs[0].cl != cl {
		fail("VIF0 FBRST.RST: stalled %v, %d bytes held, STAT %x, CL %d, want CL %d", vu.vifs[0].stalled, len(vu.vifs[0].hold), stat, vu.vifs[0].cl, cl)
	}
	mem.intc_stat, mem.intc_pending = 0, 0
	gif_clear()
}

// Each GS write the GIF made, in order, for the PACKED checks below.
@(private = "file")
Gs_Write :: struct {
	reg: u8,
	v:   u64,
}

@(private = "file")
gs_writes: [dynamic]Gs_Write

@(private = "file")
gs_write_log :: proc(reg: u8, v: u64) {append(&gs_writes, Gs_Write{reg, v})}

// A PACKED packet of 43 qwords: a tag with PRE (PRIM 5) of nloop 3 and nreg
// 3 (ST, RGBAQ, XYZF2), its 9 qwords, then a tag with EOP of nloop 2 and
// nreg 16 (encoded 0) whose list has A+D, NOP and every pack, its 32 qwords.
// The data is pseudo-random, but each A+D goes to SCISSOR_1/2 or ALPHA_1.
@(private = "file")
gif_packed_packet :: proc() -> []u8 {
	regs2 := [16]u8{0x0, 0xe, 0xf, 0x2, 0x1, 0x4, 0x5, 0x3, 0xa, 0x0, 0xe, 0xf, 0x6, 0x8, 0xe, 0x5}
	b := make([]u8, 16 * 43, context.temp_allocator)
	w := ([^]u64)(raw_data(b))
	x := u64(0x9e3779b97f4a7c15)
	for i in 0 ..< 43 {
		x = x * 6364136223846793005 + 1442695040888963407
		lo := x
		x = x * 6364136223846793005 + 1442695040888963407
		w[2 * i], w[2 * i + 1] = lo, x
		if i >= 11 && regs2[(i - 11) % 16] == 0xe {w[2 * i + 1] = 0x40 + u64(i % 3)}
	}
	w[0], w[1] = 3 | 1 << 46 | 5 << 47 | 3 << 60, 0x412
	w[20], w[21] = 2 | 1 << 15, 0
	for r, k in regs2 {w[21] |= u64(r) << (4 * uint(k))}
	return b
}

// The PACKED packet fed whole gives the GS writes today's gif_run gives
// (count and hash from a7c6344), and fed in two parts cut at each qword it
// gives the same writes: a tag cut mid-loop resumes at its register, reg 0
// or past it, also in an nreg 16 tag.
@(private = "file")
gif_packed_cut :: proc() {
	gif_clear()
	gs.state.write = gs_write_log
	defer gs.state.write = nil
	pkt := gif_packed_packet()
	clear(&gs_writes)
	gif.gif_feed(2, pkt)
	whole := slice.clone(gs_writes[:], context.temp_allocator)
	h := u64(0xcbf29ce484222325)
	for g in whole {
		e := transmute([16]u8)[2]u64{u64(g.reg), g.v}
		for b in e {h = (h ~ u64(b)) * 0x100000001b3}
	}
	if len(whole) != 38 || h != 0xb8fca93563be4837 {fail("PACKED packet: %d GS writes, hash %x, want 38 and today's gif_run's", len(whole), h)}
	for cut in 1 ..< 43 {
		clear(&gs_writes)
		gif.gif_feed(2, pkt[:16 * cut])
		gif.gif_feed(2, pkt[16 * cut:])
		got := gs_writes[:]
		for g, k in whole {
			if k >= len(got) || got[k] != g {fail("PACKED packet cut at qword %d: GS write %d is %v, want %v (%d writes)", cut, k, k < len(got) ? got[k] : Gs_Write{}, g, len(got))}
		}
		if len(got) != len(whole) {fail("PACKED packet cut at qword %d: %d GS writes, want %d", cut, len(got), len(whole))}
	}
	gif_clear()
}

// PATH3 holds the GIF in an open packet and an XGKICK waits: the packet's
// last tag runs its PACKED data to EOP, then the XGKICK goes in, then the
// A+D packet behind it on PATH3.
@(private = "file")
gif_packed_p3_stop :: proc() {
	gif_clear()
	gs.state.write = gs_write_log
	defer gs.state.write = nil
	clear(&gs_writes)
	open := [2][4]u32{{1, 1 << 28, 0xe, 0}, gif_ad(0x40, 0x1111)} // no EOP
	gif.gif_feed(2, ([^]u8)(&open)[:32])
	gif_kick()
	rest := [7][4]u32 {
		{2 | 1 << 15, 2 << 28, 0x51, 0}, // nloop 2, EOP, nreg 2: RGBAQ, XYZ2
		{1, 2, 3, 4},
		{5, 6, 7, 0},
		{8, 9, 10, 11},
		{12, 13, 14, 0},
		gif_tag(1),
		gif_ad(0x42, 0x3333),
	}
	gif.gif_feed(2, ([^]u8)(&rest)[:16 * len(rest)])
	want := [7]u8{0x40, gs.GS_RGBAQ, gs.GS_XYZ2, gs.GS_RGBAQ, gs.GS_XYZ2, 0x41, 0x42}
	got := gs_writes[:]
	ok := len(got) == len(want)
	for g, k in got {ok = ok && k < len(want) && g.reg == want[k]}
	if !ok {fail("PATH3 PACKED to EOP with an XGKICK waiting: GS writes %v, want registers %v", got, want)}
	gif_clear()
}

// GIF_STAT bits as named, for the checks below.
@(private = "file")
M3R, M3P, P3Q, P2Q, P1Q, OPH :: 1, 2, 1 << 6, 1 << 7, 1 << 8, 1 << 9

@(private = "file")
apath :: proc(p: u32) -> u32 {return p << 10 | OPH}

@(private = "file")
fqc :: proc(n: u32) -> u32 {return n << 24}

// GIF_STAT while a DIRECT holds the GIF in a split packet (APATH 2), with
// an XGKICK queued behind it (P1Q), then while PATH3 holds it in an open
// packet and VIF1 holds a DIRECT (APATH 3, P2Q). Idle, it reads 0.
@(private = "file")
gif_stat_bits :: proc() {
	gif_clear()
	tag, ad40, ad41, ad42 := gif_tag(2), gif_ad(0x40, 0x1111), gif_ad(0x41, 0x2222), gif_ad(0x42, 0x3333)
	feed(&vu.vifs[1], 0x50000002, tag[0], tag[1], tag[2], tag[3], ad40[0], ad40[1], ad40[2], ad40[3])
	if s := gif.gif_stat(0); s != apath(2) {fail("GIF_STAT in a split DIRECT packet %x, want %x", s, apath(2))}
	gif_kick()
	if s := gif.gif_stat(0); s != apath(2) | P1Q {fail("GIF_STAT with an XGKICK queued %x, want %x", s, apath(2) | P1Q)}
	feed(&vu.vifs[1], 0x50000001, ad42[0], ad42[1], ad42[2], ad42[3])
	if s := gif.gif_stat(0); s != 0 || gs.state.regs[0x41] != 0x2222 {fail("GIF_STAT after the DIRECT and XGKICK %x, GS 41 %x", s, gs.state.regs[0x41])}

	held := [2][4]u32{{2 | 1 << 15, 1 << 28, 0xe, 0}, ad40} // 2 loops, 1 sent
	gif.gif_feed(2, ([^]u8)(&held)[:32])
	t1 := gif_tag(1)
	feed(&vu.vifs[1], 0x50000002, t1[0], t1[1], t1[2], t1[3], ad41[0], ad41[1], ad41[2], ad41[3])
	if s := gif.gif_stat(0); s != apath(3) | P2Q {fail("GIF_STAT with a DIRECT held behind PATH3 %x, want %x", s, apath(3) | P2Q)}
	gif.gif_feed(2, ([^]u8)(&ad42)[:16])
	if s := gif.gif_stat(0); s != 0 || vu.vifs[1].gif_wait {fail("GIF_STAT after PATH3's packet %x, VIF1 waiting %v", s, vu.vifs[1].gif_wait)}
	gif_clear()
}

// Start a GIF DMA (normal mode) of an A+D packet of `loops` qwords, each
// writing data to GS register reg, as dma_start does; returns whether STR
// stays set.
@(private = "file")
gif_dma :: proc(reg: u8, data: u32, loops: u32 = 1) -> bool {
	if mem.ram == nil {mem.mem_init()}
	pkt: [GIF_BIG + 1][4]u32
	pkt[0] = gif_tag(loops)
	for i in 1 ..= loops {pkt[i] = gif_ad(reg, data)}
	n := int(loops + 1) * 16
	copy(mem.ram[0x2000:][:n], ([^]u8)(&pkt)[:n])
	mem.dma_reg(mem.DMA_GIF, 0x00)^ = 0x101 // STR, normal
	mem.dma_reg(mem.DMA_GIF, 0x10)^ = 0x2000
	mem.dma_reg(mem.DMA_GIF, 0x20)^ = loops + 1
	dma.dma_gif()
	if !gif.gif_dma_hold() {mem.dma_finish(mem.DMA_GIF)}
	return mem.dma_reg(mem.DMA_GIF, 0x00)^ & 0x100 != 0
}

// Loops in a GIF DMA packet bigger than the 16-qword GIF FIFO.
@(private = "file")
GIF_BIG :: 20

// MSKPATH3 before a PATH3 packet: a packet that fits the GIF FIFO waits
// (M3P, P3Q, FQC 2) and its DMA finishes; MSKPATH3 off runs it. A bigger
// one waits with STR set (FQC 16), and MSKPATH3 off runs it and finishes
// the channel.
// MSKPATH3 inside a packet: the packet runs to its EOP, and the next waits.
// GIF_MODE.M3R masks it the same with MSKPATH3 off.
@(private = "file")
gif_mask :: proc() {
	gif_clear()
	feed(&vu.vifs[1], 0x06008000) // MSKPATH3 on
	if gif_dma(0x40, 0x1111) || gs.state.regs[0x40] != 0 {fail("masked small PATH3: STR %v, GS 40 %x, want STR clear and 0", mem.dma_reg(mem.DMA_GIF, 0)^ & 0x100 != 0, gs.state.regs[0x40])}
	if s := gif.gif_stat(0); s != M3P | P3Q | fqc(2) {fail("GIF_STAT with masked PATH3 waiting %x, want %x", s, M3P | P3Q | fqc(2))}
	feed(&vu.vifs[1], 0x06000000) // MSKPATH3 off
	if gs.state.regs[0x40] != 0x1111 || gif.gif_stat(0) != 0 {fail("MSKPATH3 off: GS 40 %x, GIF_STAT %x, want 1111 and 0", gs.state.regs[0x40], gif.gif_stat(0))}

	gif_clear()
	feed(&vu.vifs[1], 0x06008000)
	if !gif_dma(0x40, 0x1111, GIF_BIG) || gs.state.regs[0x40] != 0 {fail("masked PATH3: STR %v, GS 40 %x, want STR set and 0", mem.dma_reg(mem.DMA_GIF, 0)^ & 0x100 != 0, gs.state.regs[0x40])}
	if s := gif.gif_stat(0); s != M3P | P3Q | fqc(16) {fail("GIF_STAT with a big masked PATH3 waiting %x, want %x", s, M3P | P3Q | fqc(16))}
	feed(&vu.vifs[1], 0x06000000)
	if gs.state.regs[0x40] != 0x1111 || mem.dma_reg(mem.DMA_GIF, 0)^ & 0x100 != 0 || gif.gif_stat(0) != 0 {
		fail("MSKPATH3 off: GS 40 %x, CHCR %x, GIF_STAT %x, want 1111, STR clear, 0", gs.state.regs[0x40], mem.dma_reg(mem.DMA_GIF, 0)^, gif.gif_stat(0))
	}

	// VIF1 FBRST.RST lifts MSKPATH3: the held packet runs, the channel finishes.
	gif_clear()
	feed(&vu.vifs[1], 0x06008000)
	if !gif_dma(0x40, 0x5555, GIF_BIG) {fail("VIF1 RST: masked big GIF DMA did not hold STR")}
	vu.vif_fbrst(1, 1)
	if gs.state.regs[0x40] != 0x5555 || mem.dma_reg(mem.DMA_GIF, 0)^ & 0x100 != 0 || gif.gif_stat(0) != 0 {
		fail("VIF1 RST: GS 40 %x, CHCR %x, GIF_STAT %x, want 5555, STR clear, 0", gs.state.regs[0x40], mem.dma_reg(mem.DMA_GIF, 0)^, gif.gif_stat(0))
	}
	mem.dmac_stat = 0

	gif_clear()
	open := [2][4]u32{{2 | 1 << 15, 1 << 28, 0xe, 0}, gif_ad(0x40, 0x1111)} // 2 loops, 1 sent
	gif.gif_feed(2, ([^]u8)(&open)[:32])
	feed(&vu.vifs[1], 0x06008000)
	if s := gif.gif_stat(0); s != M3P | apath(3) {fail("MSKPATH3 inside a packet: GIF_STAT %x, want %x", s, M3P | apath(3))}
	rest := [3][4]u32{gif_ad(0x41, 0x2222), gif_tag(1), gif_ad(0x42, 0x3333)}
	gif.gif_feed(2, ([^]u8)(&rest)[:48])
	r := gs.state.regs
	if r[0x41] != 0x2222 || r[0x42] != 0 {fail("MSKPATH3 inside a packet: GS 41 %x 42 %x, want 2222 0", r[0x41], r[0x42])}
	mem.hw_reg(0x3010)^ = 1 // GIF_MODE.M3R
	gif.gif_mask_changed()
	feed(&vu.vifs[1], 0x06000000)
	if s := gif.gif_stat(0); s != M3R | P3Q | fqc(2) || gs.state.regs[0x42] != 0 {fail("GIF_MODE.M3R: GIF_STAT %x, GS 42 %x, want %x and 0", s, gs.state.regs[0x42], M3R | P3Q | fqc(2))}
	mem.hw_reg(0x3010)^ = 0
	gif.gif_mask_changed()
	if s := gif.gif_stat(0); s != 0 || gs.state.regs[0x42] != 0x3333 {fail("GIF_MODE.M3R off: GIF_STAT %x, GS 42 %x, want 0 and 3333", s, gs.state.regs[0x42])}
	gif_clear()
}

// GIF_CTRL.RST with MSKPATH3 and M3R set and a masked GIF DMA held: the
// packet is dropped, the channel finishes, the masks clear, and the next
// PATH3 packet goes in.
@(private = "file")
gif_mask_rst :: proc() {
	gif_clear()
	feed(&vu.vifs[1], 0x06008000)
	mem.hw_reg(0x3010)^ = 1
	gif.gif_mask_changed()
	if !gif_dma(0x40, 0x1111, GIF_BIG) {fail("GIF_CTRL.RST: masked GIF DMA did not hold STR")}
	gif.gif_reset()
	if mem.dma_reg(mem.DMA_GIF, 0)^ & 0x100 != 0 || mem.hw_reg(0x3010)^ != 0 || gif.gif_stat(0) != 0 || gs.state.regs[0x40] != 0 {
		fail("GIF_CTRL.RST with masks: CHCR %x, GIF_MODE %x, GIF_STAT %x, GS 40 %x", mem.dma_reg(mem.DMA_GIF, 0)^, mem.hw_reg(0x3010)^, gif.gif_stat(0), gs.state.regs[0x40])
	}
	if gif_dma(0x40, 0x4444) || gs.state.regs[0x40] != 0x4444 {fail("GIF_CTRL.RST: PATH3 still masked, GS 40 %x", gs.state.regs[0x40])}
	mem.dmac_stat = 0
	gif_clear()
}

// A busy GIF_STAT read again with nothing fed in between is one compat row
// by the reader's return address, and reads the honest value; a feed in
// between, or an idle GIF, is no row.
@(private = "file")
gif_guard :: proc() {
	row :: proc(ra: u32) -> u64 {return core.compat.calls[{.Gif_Stat_Busy, ra, 0}].n}
	gif_clear()
	open := [2][4]u32{{4 | 1 << 15, 1 << 28, 0xe, 0}, gif_ad(0x40, 0x1111)} // 4 loops, 1 sent
	gif.gif_feed(2, ([^]u8)(&open)[:32])
	gif.gif_stat(0x1000)
	if row(0x1000) != 0 {fail("guard: a first busy GIF_STAT read was a compat row")}
	if s := gif.gif_stat(0x1000); s != apath(3) || row(0x1000) != 1 {fail("guard: busy read with no progress: GIF_STAT %x, row %d, want %x and 1", s, row(0x1000), apath(3))}
	ad := gif_ad(0x41, 0x2222)
	for _ in 0 ..< 2 {
		gif.gif_feed(2, ([^]u8)(&ad)[:16])
		gif.gif_stat(0x2000)
	}
	if row(0x2000) != 0 {fail("guard: a busy read after a feed was a compat row")}
	gif.gif_feed(2, ([^]u8)(&ad)[:16]) // the packet's last loop
	gif.gif_stat(0x3000)
	gif.gif_stat(0x3000)
	if row(0x3000) != 0 {fail("guard: an idle GIF_STAT read was a compat row")}
	gif_clear()
}

// A GIF chain with CHCR.TTE: cnt with a nonzero upper half, then end. Then a
// normal transfer whose packet must start on a tag. Then the chain into
// scratchpad, which takes the tags whole.
@(private = "file")
gif_tte :: proc() {
	if mem.ram == nil {mem.mem_init()}
	gs.state.regs[0x40], gs.state.regs[0x41] = 0, 0
	pkt := [2][4]u32{gif_tag(1), gif_ad(0x40, 0x1111)}
	mem.wr64(0x1000, 1 << 28 | 2) // cnt, 2 qwords
	mem.wr64(0x1008, 0x0102030405060708)
	copy(mem.ram[0x1010:][:32], ([^]u8)(&pkt)[:32])
	mem.wr64(0x1030, 7 << 28) // end, no data
	mem.wr64(0x1038, 0x1112131415161718)
	mem.dma_reg(mem.DMA_GIF, 0x00)^ = 0x145 // STR, TTE, chain
	mem.dma_reg(mem.DMA_GIF, 0x20)^ = 0
	mem.dma_reg(mem.DMA_GIF, 0x30)^ = 0x1000
	dma.dma_gif()
	pkt = {gif_tag(1), gif_ad(0x41, 0x2222)}
	copy(mem.ram[0x2000:][:32], ([^]u8)(&pkt)[:32])
	mem.dma_reg(mem.DMA_GIF, 0x00)^ = 0x101 // STR, normal
	mem.dma_reg(mem.DMA_GIF, 0x10)^ = 0x2000
	mem.dma_reg(mem.DMA_GIF, 0x20)^ = 2
	dma.dma_gif()
	r := gs.state.regs
	if r[0x40] != 0x1111 || r[0x41] != 0x2222 {fail("GIF chain with TTE: GS 40 %x 41 %x, want 1111 2222", r[0x40], r[0x41])}
	// The same chain into scratchpad: each whole tag goes ahead of its data.
	mem.spr^ = {}
	mem.dma_reg(mem.DMA_TO_SPR, 0x00)^ = 0x145
	mem.dma_reg(mem.DMA_TO_SPR, 0x20)^ = 0
	mem.dma_reg(mem.DMA_TO_SPR, 0x30)^ = 0x1000
	mem.dma_reg(mem.DMA_TO_SPR, 0x80)^ = 0
	dma.dma_to_spr()
	if !slice.equal(mem.spr[:64], mem.ram[0x1000:][:64]) || mem.dma_reg(mem.DMA_TO_SPR, 0x80)^ != 64 {
		fail("toSPR chain with TTE: SADR %x, want the 4 quadwords at 1000 and 40", mem.dma_reg(mem.DMA_TO_SPR, 0x80)^)
	}
}

// fromSPR in interleave mode, as one game sends a column of an image: 6
// quadwords in blocks of TQWC 2, skipping SQWC 3 of memory after each, so
// rows of 2 at 0x3000, 0x3050 and 0x30a0 with the gaps left as they were,
// and MADR past the last skip; the scratchpad read straight through. TQWC 0
// sends all of QWC as one block, skipping once.
@(private = "file")
spr_interleave :: proc() {
	if mem.ram == nil {mem.mem_init()}
	defer mem.hw_reg(0xe030)^ = 0
	for i in 0 ..< 6 {mem.spr[i * 16] = u8(0x10 + i)}
	start :: proc(sqwc, qwc: u32) {
		mem.hw_reg(0xe030)^ = sqwc
		for i in 0 ..< 0x100 {mem.ram[0x3000 + i] = 0xee}
		mem.dma_reg(mem.DMA_FROM_SPR, 0x00)^ = 0x108 // STR, interleave
		mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^ = 0x3000
		mem.dma_reg(mem.DMA_FROM_SPR, 0x20)^ = qwc
		mem.dma_reg(mem.DMA_FROM_SPR, 0x80)^ = 0
		dma.dma_from_spr()
	}
	start(2 << 16 | 3, 6)
	want := [?]u8{0x10, 0x11, 0xee, 0xee, 0xee, 0x12, 0x13, 0xee, 0xee, 0xee, 0x14, 0x15, 0xee}
	for w, i in want {
		if mem.ram[0x3000 + i * 16] != w {fail("fromSPR interleave: qword %d at %x is %x, want %x", i, 0x3000 + i * 16, mem.ram[0x3000 + i * 16], w)}
	}
	madr, sadr := mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^, mem.dma_reg(mem.DMA_FROM_SPR, 0x80)^
	if madr != 0x30f0 || sadr != 0x60 || mem.dma_reg(mem.DMA_FROM_SPR, 0x20)^ != 0 {
		fail("fromSPR interleave: MADR %x SADR %x, want 30f0 60, QWC 0", madr, sadr)
	}
	start(3, 4)
	for i in 0 ..< 4 {
		if mem.ram[0x3000 + i * 16] != u8(0x10 + i) {fail("fromSPR interleave TQWC 0: qword %d is %x, want %x", i, mem.ram[0x3000 + i * 16], 0x10 + i)}
	}
	if mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^ != 0x3070 {fail("fromSPR interleave TQWC 0: MADR %x, want 3070", mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^)}
}

// toSPR and fromSPR with MADR above RAM, as PCSX2's SPRdmaGetAddr has it:
// from RAM_SIZE up to 0x10000000 reads give zeros and writes are dropped,
// and MADR and SADR move on as for RAM. A block that starts in RAM's last
// quadword keeps that quadword. Normal, interleave and chain (a ref tag)
// toSPR; normal fromSPR.
@(private = "file")
spr_high :: proc() {
	if mem.ram == nil {mem.mem_init()}
	defer mem.hw_reg(0xe030)^ = 0
	TOP :: mem.RAM_SIZE - 16
	for i in 0 ..< 16 {mem.ram[TOP + i] = u8(0x40 + i)}
	to_spr :: proc(chcr, madr, qwc, tadr: u32) {
		for &b in mem.spr[:64] {b = 0xee}
		mem.dma_reg(mem.DMA_TO_SPR, 0x00)^ = chcr
		mem.dma_reg(mem.DMA_TO_SPR, 0x10)^ = madr
		mem.dma_reg(mem.DMA_TO_SPR, 0x20)^ = qwc
		mem.dma_reg(mem.DMA_TO_SPR, 0x30)^ = tadr
		mem.dma_reg(mem.DMA_TO_SPR, 0x80)^ = 0
		dma.dma_to_spr()
	}
	zeros: [48]u8
	to_spr(0x101, TOP, 3, 0) // normal
	if !slice.equal(mem.spr[:16], mem.ram[TOP:][:16]) || !slice.equal(mem.spr[16:48], zeros[:32]) || mem.spr[48] != 0xee {
		fail("toSPR normal across RAM top: spr %x, want RAM's last quadword, 2 zero quadwords", mem.spr[:64])
	}
	if m, sa := mem.dma_reg(mem.DMA_TO_SPR, 0x10)^, mem.dma_reg(mem.DMA_TO_SPR, 0x80)^; m != TOP + 48 || sa != 48 {
		fail("toSPR normal across RAM top: MADR %x SADR %x, want %x 30", m, sa, TOP + 48)
	}
	mem.hw_reg(0xe030)^ = 1 << 16 | 1 // TQWC 1, SQWC 1
	to_spr(0x109, 0x0800_0000, 2, 0) // interleave
	if !slice.equal(mem.spr[:32], zeros[:32]) || mem.spr[32] != 0xee || mem.dma_reg(mem.DMA_TO_SPR, 0x10)^ != 0x0800_0040 {
		fail("toSPR interleave above RAM: spr %x MADR %x, want 2 zero quadwords, 8000040", mem.spr[:48], mem.dma_reg(mem.DMA_TO_SPR, 0x10)^)
	}
	mem.wr64(0x1000, 3 << 28 | 3) // ref, 3 quadwords
	mem.wr64(0x1008, u64(0x0400_0000))
	mem.wr64(0x1010, 7 << 28) // end, no data
	mem.wr64(0x1018, 0)
	to_spr(0x105, 0, 0, 0x1000) // chain
	if !slice.equal(mem.spr[:48], zeros[:]) || mem.spr[48] != 0xee || mem.dma_reg(mem.DMA_TO_SPR, 0x80)^ != 48 {
		fail("toSPR chain ref above RAM: spr %x SADR %x, want 3 zero quadwords, 30", mem.spr[:64], mem.dma_reg(mem.DMA_TO_SPR, 0x80)^)
	}
	for i in 0 ..< 48 {mem.spr[i] = u8(0x80 + i)}
	for i in 0 ..< 16 {mem.ram[TOP + i] = 0}
	mem.dma_reg(mem.DMA_FROM_SPR, 0x00)^ = 0x100 // STR, normal
	mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^ = TOP
	mem.dma_reg(mem.DMA_FROM_SPR, 0x20)^ = 3
	mem.dma_reg(mem.DMA_FROM_SPR, 0x80)^ = 0
	dma.dma_from_spr()
	if !slice.equal(mem.ram[TOP:][:16], mem.spr[:16]) {fail("fromSPR across RAM top: RAM's last quadword %x, want %x", mem.ram[TOP:][:16], mem.spr[:16])}
	if m, sa := mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^, mem.dma_reg(mem.DMA_FROM_SPR, 0x80)^; m != TOP + 48 || sa != 48 {
		fail("fromSPR across RAM top: MADR %x SADR %x, want %x 30", m, sa, TOP + 48)
	}
}

// The GIF draining an MFIFO ring of 16 quadwords at 0x100000 that fromSPR
// fills: the drain stops on an empty ring with STR set and MEIS raised, a
// cnt tag's data wraps at the ring's top mid-transfer, each fromSPR transfer
// restarts the drain, and an end tag finishes it.
@(private = "file")
mfifo :: proc() {
	if mem.ram == nil {mem.ram = make([]u8, mem.RAM_SIZE)}
	BASE :: 0x100000
	gif_chcr := mem.dma_reg(mem.DMA_GIF, 0x00)
	spr_madr := mem.dma_reg(mem.DMA_FROM_SPR, 0x10)
	mem.hw_reg(dma.D_RBOR)^, mem.hw_reg(dma.D_RBSR)^ = BASE, 0xf0
	mem.hw_reg(dma.D_CTRL)^ = 3 << 2 // MFD: GIF
	spr_madr^ = BASE + 0xe0
	mem.dma_reg(mem.DMA_GIF, 0x20)^, mem.dma_reg(mem.DMA_GIF, 0x30)^ = 0, BASE + 0xe0
	mem.dmac_stat = 0
	gs.state.regs[0x40], gs.state.regs[0x41], gs.state.regs[0x42] = 0, 0, 0
	defer {
		mem.hw_reg(dma.D_CTRL)^ = 0
		mem.dmac_stat = 0
	}
	gif_chcr^ = 0x105 // source chain, STR
	if !dma.mfifo_owns(mem.DMA_GIF) {fail("mfifo: GIF does not own the ring under MFD 3")}
	if dma.mfifo_start(mem.DMA_GIF) || mem.dmac_stat & dma.D_STAT_MEIS == 0 {
		fail("mfifo: the drain of an empty ring did not stop with MEIS (stat %08x)", mem.dmac_stat)
	}
	from_spr :: proc(qws: [][4]u32) {
		copy(mem.spr[:], slice.to_bytes(qws))
		mem.dma_reg(mem.DMA_FROM_SPR, 0x00)^ = 0x100
		mem.dma_reg(mem.DMA_FROM_SPR, 0x20)^ = u32(len(qws))
		mem.dma_reg(mem.DMA_FROM_SPR, 0x80)^ = 0
		dma.dma_from_spr()
	}
	// cnt of 3 at 0x1000e0: its data runs 0x1000f0, then 0x100000 and 0x100010.
	mem.dmac_stat = 0
	part1 := [?][4]u32{{3 | 1 << 28, 0, 0, 0}, gif_tag(2), gif_ad(0x40, 0x1111), gif_ad(0x41, 0x2222)}
	from_spr(part1[:])
	r := gs.state.regs
	if r[0x40] != 0x1111 || r[0x41] != 0x2222 {fail("mfifo: data wrapped mid-transfer: GS 40 %x 41 %x, want 1111 2222", r[0x40], r[0x41])}
	if spr_madr^ != BASE + 0x20 {fail("mfifo: fromSPR MADR %08x, want %08x", spr_madr^, BASE + 0x20)}
	if gif_chcr^ & 0x100 == 0 || mem.dmac_stat & dma.D_STAT_MEIS == 0 {
		fail("mfifo: drain ran dry at 0x100020 but CHCR %08x stat %08x", gif_chcr^, mem.dmac_stat)
	}
	// end of 2 at 0x100020: the chain ends and the channel finishes.
	mem.dmac_stat = 0
	part2 := [?][4]u32{{2 | 7 << 28, 0, 0, 0}, gif_tag(1), gif_ad(0x42, 0x3333)}
	from_spr(part2[:])
	if gs.state.regs[0x42] != 0x3333 {fail("mfifo: GS 42 %x after the end tag, want 3333", gs.state.regs[0x42])}
	if gif_chcr^ & 0x100 != 0 || mem.dmac_stat & (1 << mem.DMA_GIF) == 0 || mem.dmac_stat & dma.D_STAT_MEIS != 0 {
		fail("mfifo: end tag did not finish GIF: CHCR %08x stat %08x", gif_chcr^, mem.dmac_stat)
	}
}

// An MFIFO GIF drain that reaches its end tag with more PATH3 data held
// behind MSKPATH3 than the GIF FIFO takes keeps STR set, as a GIF DMA from
// memory does; MSKPATH3 off runs the packet and finishes the channel.
@(private = "file")
mfifo_hold :: proc() {
	gif_clear()
	BASE :: 0x100000
	gif_chcr := mem.dma_reg(mem.DMA_GIF, 0x00)
	mem.hw_reg(dma.D_RBOR)^, mem.hw_reg(dma.D_RBSR)^ = BASE, 0x3f0 // 64 quadwords
	mem.hw_reg(dma.D_CTRL)^ = 3 << 2
	defer {
		mem.hw_reg(dma.D_CTRL)^ = 0
		mem.dmac_stat = 0
		gif_clear()
	}
	// end of GIF_BIG + 1 at the ring's base, with its data behind it.
	pkt: [GIF_BIG + 2][4]u32
	pkt[0] = {(GIF_BIG + 1) | 7 << 28, 0, 0, 0}
	pkt[1] = gif_tag(GIF_BIG)
	for i in 2 ..< GIF_BIG + 2 {pkt[i] = gif_ad(0x40, 0x6666)}
	copy(mem.ram[BASE:][:size_of(pkt)], slice.to_bytes(pkt[:]))
	mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^ = BASE + size_of(pkt)
	mem.dma_reg(mem.DMA_GIF, 0x20)^, mem.dma_reg(mem.DMA_GIF, 0x30)^ = 0, BASE
	mem.dmac_stat = 0
	feed(&vu.vifs[1], 0x06008000) // MSKPATH3 on
	gif_chcr^ = 0x105
	if dma.mfifo_start(mem.DMA_GIF) || gs.state.regs[0x40] != 0 {
		fail("mfifo hold: masked big drain finished at once (GS 40 %x), want STR held", gs.state.regs[0x40])
	}
	if mem.dmac_stat & dma.D_STAT_MEIS != 0 {fail("mfifo hold: a drain that reached its end tag raised MEIS")}
	feed(&vu.vifs[1], 0x06000000) // MSKPATH3 off
	if gs.state.regs[0x40] != 0x6666 || gif_chcr^ & 0x100 != 0 || mem.dmac_stat & (1 << mem.DMA_GIF) == 0 {
		fail("mfifo hold: MSKPATH3 off: GS 40 %x, CHCR %08x, stat %08x, want 6666, STR clear, GIF done", gs.state.regs[0x40], gif_chcr^, mem.dmac_stat)
	}
}

// VU0's window onto VU1's registers: a VU0 LQ or SQ at a quadword address
// with bit 0x400 set reads and writes VU1's VF, VI and control registers,
// not VU0 memory, mirrored every 0x40 quadwords. The stores to VF0, VI0
// and status are dropped; R keeps 23 bits, a VI 16.
@(private = "file")
window :: proc() {
	v, u := &vu.vu0, &vu.vu1
	LQ :: proc(dest, ft, is, imm: u32) -> u32 {return 0x00 << 25 | dest << 21 | ft << 16 | is << 11 | (imm & 0x7ff)}
	SQ :: proc(dest, it, fs, imm: u32) -> u32 {return 0x01 << 25 | dest << 21 | it << 16 | fs << 11 | (imm & 0x7ff)}
	u.vf[5].u = {1, 2, 3, 4}
	u.vi[3], u.r, u.i, u.status, u.tpc = 0x1234, 0x123, 2.5, 0xabc, 0x2a8
	v.vi[1] = 0x400
	before := slice.clone(v.mem)
	defer delete(before)
	vu.vu0_lower(LQ(0xf, 3, 1, 5), 0)
	if v.vf[3].u != {1, 2, 3, 4} {fail("window LQ of vf5: %v", v.vf[3].u)}
	vu.vu0_lower(LQ(0xf, 3, 1, 0x47), 0) // mirror of slot 7
	if v.vf[3].u != u.vf[7].u {fail("window LQ of vf7's mirror: %v, want %v", v.vf[3].u, u.vf[7].u)}
	reads := [?][2]u32{{0x23, 0x1234}, {0x30, 0xabc}, {0x34, 0x3f800123}, {0x35, transmute(u32)f32(2.5)}, {0x3a, 0x2a8}, {0x39, 0}}
	for r in reads {
		vu.vu0_lower(LQ(0xf, 3, 1, r[0]), 0)
		if v.vf[3].u != {r[1], 0, 0, 0} {fail("window LQ of slot %02x: %v, want x %08x", r[0], v.vf[3].u, r[1])}
	}
	v.vf[6].u = {0x11117777, 0x22220001, 0x33330002, 0x44440003}
	want9 := u.vf[9].u
	want9.y, want9.z = 0x22220001, 0x33330002
	vu.vu0_lower(SQ(0b0110, 1, 6, 9), 0) // .yz to vf9
	if u.vf[9].u != want9 {fail("window SQ.yz to vf9: %v, want %v", u.vf[9].u, want9)}
	vu.vu0_lower(SQ(0xf, 1, 6, 0), 0)
	if u.vf[0].f != {0, 0, 0, 1} {fail("window SQ to vf0: %v", u.vf[0].f)}
	vu.vu0_lower(SQ(0x8, 1, 6, 0x24), 0)
	if u.vi[4] != 0x7777 {fail("window SQ.x to vi4: %04x", u.vi[4])}
	vu.vu0_lower(SQ(0x8, 1, 6, 0x20), 0)
	if u.vi[0] != 0 {fail("window SQ.x to vi0: %04x", u.vi[0])}
	vu.vu0_lower(SQ(0x8, 1, 6, 0x30), 0)
	if u.status != 0xabc {fail("window SQ.x to status: %03x", u.status)}
	vu.vu0_lower(SQ(0x8, 1, 6, 0x34), 0)
	if u.r != 0x117777 {fail("window SQ.x to R: %06x", u.r)}
	vu.vu0_lower(SQ(0x7, 1, 6, 0x35), 0) // no x: I stays
	if u.i != 2.5 {fail("window SQ.yzw to I: %v", u.i)}
	if !slice.equal(v.mem, before) {fail("window LQ or SQ touched VU0 memory")}
}

// tests/vu_programs DELAY at micro address 0, which the earlier tests are
// done with, then a jump into the middle of a window.
@(private = "file")
branch_delay :: proc() {
	v := &vu.vu0
	for w, k in vu_programs.DELAY {put(u32(k) * 4, w)}
	v.vi = {}
	v.status = 0
	vu.vu_op(v, 0x4a000038) // VCALLMS 0
	want := [16]u16{0, 6, 6, 4, 0, 10, 0, 7, 1, 1, 0xd0 / 8, 0, 3, 2, 1, 0}
	if v.vi != want {fail("branch VI delay: vi %v, want %v", v.vi, want)}
	// Started at 0x60, inside the window: the program's start ends the
	// look back, so the IBEQ compares vi5 from before 0x60, 8, against 7,
	// and is not taken.
	v.vi = {}
	v.vi[5], v.vi[7] = 8, 7
	vu.vu_op(v, 0x4a000038 | (0x60 / 8) << 6)
	if v.vi[5] != 10 || v.vi[6] != 1 {fail("branch VI delay from 0x60: vi5 %d vi6 %d, want 10 1", v.vi[5], v.vi[6])}
}

// A microprogram that waits for the EE parks (vu.vu0_call_micro): two
// loops of idle pairs, each ended by a CTC2 of 0 to the register it tests,
// then the E bit. A loop that writes state is no such wait.
@(private = "file")
park :: proc() {
	v := &vu.vu0
	NOP :: 0x8000033c
	UNOP :: 0x000002ff
	iaddiu :: proc(it, is, imm: u32) -> u32 {return 0x08 << 25 | it << 16 | is << 11 | imm}
	ibeq :: proc(it, is: u32, off: i32) -> u32 {return 0x28 << 25 | it << 16 | is << 11 | u32(off) & 0x7ff}
	b :: proc(off: i32) -> u32 {return 0x20 << 25 | u32(off) & 0x7ff}
	put_pairs(0x200,
		{iaddiu(1, 0, 1), UNOP},
		{iaddiu(2, 0, 1), UNOP},
		{ibeq(1, 0, 3), UNOP}, // 0x210: vi1 == 0 leaves for 0x230
		{NOP, UNOP},
		{b(-3), UNOP}, // back to 0x210
		{NOP, UNOP},
		{iaddiu(3, 0, 7), UNOP}, // 0x230
		{ibeq(2, 0, 3), UNOP}, // 0x238: vi2 == 0 leaves for 0x258
		{NOP, UNOP},
		{b(-3), UNOP}, // back to 0x238
		{NOP, UNOP},
		{iaddiu(4, 3, 2), 1 << 30 | UNOP}, // 0x258, E
		{NOP, UNOP},
	)
	stat :: proc() -> u32 {return vu.vu0_ctrl_read(29)}
	v.vi = {}
	vu.vu_op(v, 0x4a000038 | (0x200 / 8) << 6)
	if !vu.vu0_parked || stat() != 1 || v.tpc != 0x210 {fail("park: parked %v, VPU-STAT %d, tpc %04x; want true, 1, 0210", vu.vu0_parked, stat(), v.tpc)}
	if v.vi[1] != 1 || v.vi[2] != 1 || v.vi[3] != 0 {fail("park: vi1-3 %d %d %d at the first loop, want 1 1 0", v.vi[1], v.vi[2], v.vi[3])}

	// A write that does not end the loop: parked there again.
	vu.vu0_ctrl_write(5, 9)
	if !vu.vu0_parked || v.tpc != 0x210 || v.vi[3] != 0 {fail("park: after a CTC2 to vi5 parked %v, tpc %04x, vi3 %d", vu.vu0_parked, v.tpc, v.vi[3])}
	// Nothing but a CTC2 to vi1-vi15 lets it go on.
	vu.vu0_ctrl_write(16, v.status)
	_ = vu.vu0_ctrl_read(1)
	if !vu.vu0_parked || v.tpc != 0x210 || v.vi[3] != 0 {fail("park: went on with no CTC2 to an integer register: parked %v, tpc %04x, vi3 %d", vu.vu0_parked, v.tpc, v.vi[3])}

	// The parked program is state: it comes back with a copy of it, as a
	// snapshot's does, after another program ran to its end.
	saved, saved_parked := v^, vu.vu0_parked
	put_pairs(0x3c0, {NOP, 1 << 30 | UNOP}, {NOP, UNOP})
	vu.vu_op(v, 0x4a000038 | (0x3c0 / 8) << 6)
	if vu.vu0_parked || stat() != 0 || v.tpc != 0x3d0 {fail("park: a new program over a parked one: parked %v, VPU-STAT %d, tpc %04x", vu.vu0_parked, stat(), v.tpc)}
	v^, vu.vu0_parked = saved, saved_parked

	// vi1 = 0: on to the second loop.
	vu.vu0_ctrl_write(1, 0)
	if !vu.vu0_parked || stat() != 1 || v.tpc != 0x238 {fail("park: second loop: parked %v, VPU-STAT %d, tpc %04x; want true, 1, 0238", vu.vu0_parked, stat(), v.tpc)}
	if v.vi[3] != 7 || v.vi[4] != 0 {fail("park: vi3 %d vi4 %d at the second loop, want 7 0", v.vi[3], v.vi[4])}
	// vi2 = 0: on to the E bit.
	vu.vu0_ctrl_write(2, 0)
	if vu.vu0_parked || stat() != 0 || v.tpc != 0x268 {fail("park: end: parked %v, VPU-STAT %d, tpc %04x; want false, 0, 0268", vu.vu0_parked, stat(), v.tpc)}
	if v.vi[1] != 0 || v.vi[2] != 0 || v.vi[3] != 7 || v.vi[4] != 9 || v.vi[5] != 9 {fail("park: vi1-5 %d %d %d %d %d at the end, want 0 0 7 9 9", v.vi[1], v.vi[2], v.vi[3], v.vi[4], v.vi[5])}
	// Not parked: a CTC2 runs nothing.
	vu.vu0_ctrl_write(3, 1)
	if v.vi[4] != 9 || v.tpc != 0x268 {fail("park: a CTC2 with nothing parked ran code: vi4 %d, tpc %04x", v.vi[4], v.tpc)}

	// A loop that counts down writes state: it runs to its own end.
	put_pairs(0x300,
		{iaddiu(6, 0, 1000), UNOP},
		{0x09 << 25 | 6 << 16 | 6 << 11 | 1, UNOP}, // 0x308: ISUBIU vi6, vi6, 1
		{NOP, UNOP}, // the branch reads vi6 as written
		{NOP, UNOP},
		{0x29 << 25 | 0 << 16 | 6 << 11 | u32(-4 & 0x7ff), UNOP}, // 0x320: IBNE vi0, vi6, 0x308
		{NOP, UNOP},
		{NOP, 1 << 30 | UNOP},
		{NOP, UNOP},
	)
	vu.vu_op(v, 0x4a000038 | (0x300 / 8) << 6)
	if vu.vu0_parked || v.vi[6] != 0 || v.tpc != 0x340 {fail("park: counting loop: parked %v, vi6 %d, tpc %04x; want false, 0, 0340", vu.vu0_parked, v.vi[6], v.tpc)}

	// An endless loop that writes state is not a wait: it runs to the step
	// limit, as before.
	put_pairs(0x380,
		{iaddiu(7, 7, 1), UNOP}, // 0x380
		{b(-2), UNOP}, // back to 0x380
		{NOP, UNOP},
	)
	v.vi[7] = 0
	vu.vu_op(v, 0x4a000038 | (0x380 / 8) << 6)
	if vu.vu0_parked || stat() != 0 {fail("park: a loop that writes vi7 parked at %04x", v.tpc)}
	// 1 << 24 steps of three pairs a turn.
	if v.vi[7] != ((1 << 24) + 2) / 3 & 0xffff {fail("park: the loop that writes vi7 did not run to the limit: vi7 %d", v.vi[7])}
}

// VU1 data memory as 32-bit words.
@(private = "file")
vu1_words :: proc() -> [^]u32 {return ([^]u32)(raw_data(vu.vu1_mem[:]))}

// Each case of kick_latch as the interpreter runs it and as registered
// compiled code that makes the same calls and stores.
@(private = "file")
Kick_Case :: struct {
	name:     string,
	setup:    proc(),
	pairs:    [][2]u32,
	compiled: vu.Vu_Run,
	check:    proc(how: string),
}

@(private = "file")
KICK_NOP :: 0x8000033c
@(private = "file")
KICK_UNOP :: 0x000002ff
@(private = "file")
KICK_E :: 1 << 30 | KICK_UNOP

@(private = "file")
kick_xg :: proc(is: u32) -> u32 {return 0x800006fc | is << 11}
// ISW.x vi<it>, imm(vi<is>)
@(private = "file")
kick_isw :: proc(it, is, imm: u32) -> u32 {return 0x05 << 25 | 8 << 21 | it << 16 | is << 11 | imm}

// An ISW of v to qword q's x as compiled code stores it: the pending
// kick's check first.
@(private = "file")
kick_put :: proc(q: u32, v: u16) {vu1_words()[vu.vu1_kick_store(q * 16) / 4] = u32(v)}

// PATH1 is idle when a DIRECT goes straight in.
@(private = "file")
kick_path1_idle :: proc(name, how: string) {
	tag, ad := gif_tag(1), gif_ad(0x43, 0x4343)
	gs.state.regs[0x43] = 0
	feed(&vu.vifs[1], 0x50000002, tag[0], tag[1], tag[2], tag[3], ad[0], ad[1], ad[2], ad[3])
	if gs.state.regs[0x43] != 0x4343 || vu.vifs[1].gif_wait {fail("%s (%s): PATH1 kept the GIF, a DIRECT after it waits", name, how)}
	if vu.vu1.kick != 0 {fail("%s (%s): a kick is still latched after the program", name, how)}
}

// The loop cases: XGKICK, n NOPs, then L: ISW.x vi2, 0(vi8); IBNE vi8,
// vi9 back to L; IADDIU vi8, vi8, 1 in the delay slot; the E-bit pair.
@(private = "file")
kick_loop_pairs :: proc(n: int) -> [][2]u32 {
	p := make([dynamic][2]u32, context.temp_allocator)
	append(&p, [2]u32{kick_xg(1), KICK_UNOP})
	for _ in 0 ..< n {append(&p, [2]u32{KICK_NOP, KICK_UNOP})}
	append(&p, [2]u32{kick_isw(2, 8, 0), KICK_UNOP})
	append(&p, [2]u32{0x29 << 25 | 8 << 16 | 9 << 11 | u32(-2 & 0x7ff), KICK_UNOP})
	append(&p, [2]u32{0x08 << 25 | 8 << 16 | 8 << 11 | 1, KICK_UNOP})
	append(&p, [2]u32{KICK_NOP, KICK_E})
	append(&p, [2]u32{KICK_NOP, KICK_UNOP})
	return p[:]
}

@(private = "file")
kick_loop_setup :: proc() {
	w := vu1_words()
	w[0], w[1], w[2], w[3] = 3 | 1 << 15, 1 << 28, 0xe, 0 // NLOOP 3, EOP
	w[4], w[5], w[6], w[7] = 0x1111, 0, 0x41, 0
	w[8], w[9], w[10], w[11] = 0x2222, 0, 0x42, 0
	w[12], w[13], w[14], w[15] = 0x3333, 0, 0x43, 0
	vi := &vu.vu1.vi
	vi[1], vi[2], vi[8], vi[9] = 0, 0x5555, 1, 3
	gs.state.regs[0x41], gs.state.regs[0x42], gs.state.regs[0x43] = 0, 0, 0
}

@(private = "file")
kick_loop_compiled :: proc(n: int) -> (u32, vu.Vu_Exit) {
	vi, c := &vu.vu1.vi, &vu.vu1.cycle
	compiled_ran = true
	c^ += 1
	vu.vu1_xgkick(vi[1])
	c^ += u32(n)
	for j in u32(0) ..< 3 {
		c^ += 1
		kick_put(1 + j, vi[2])
		c^ += 2
	}
	vi[8] = 4
	c^ += 1
	return u32(n + 6) * 8, .End
}

@(private = "file")
kick_loop_check :: proc(n: int, how: string) {
	r := gs.state.regs
	for j in 0 ..< 3 {
		old := u64(0x1111 * (j + 1))
		want := 1 + n + 3 * j <= 3 + 2 * j ? 0x5555 : old
		if r[0x41 + j] != want {fail("XGKICK store in a loop, n %d (%s): GS %x %x, want %x", n, how, 0x41 + j, r[0x41 + j], want)}
	}
	kick_path1_idle("XGKICK store in a loop", how)
}

@(private = "file")
kick_latch :: proc() {
	cases := []Kick_Case {
		{
			name = "XGKICK in the E-bit pair, EOP stored in the next pair",
			setup = proc() {
				w := vu1_words()
				// A tag of one A+D qword, no EOP; what follows is no tag.
				w[0], w[1], w[2], w[3] = 1, 1 << 28, 0xe, 0
				w[4], w[5], w[6], w[7] = 0x2222, 0, 0x41, 0
				w[8], w[9], w[10], w[11] = 0x40, 0x40, 0x40, 0x80
				vu.vu1.vi[1], vu.vu1.vi[2] = 0, 0x8001
			},
			pairs = {{kick_xg(1), KICK_E}, {kick_isw(2, 1, 0), KICK_UNOP}},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				compiled_ran = true
				vu.vu1_xgkick(vu.vu1.vi[1])
				vu1_words()[0] = u32(vu.vu1.vi[2])
				return 0x10, .End
			},
			check = proc(how: string) {
				if gs.state.regs[0x41] != 0x2222 {fail("XGKICK with its EOP stored in the next pair (%s): GS 41 %x, want 2222 (read at the instruction, or never sent)", how, gs.state.regs[0x41])}
				kick_path1_idle("XGKICK with its EOP stored in the next pair", how)
			},
		},
		{
			name = "two XGKICKs in one program",
			setup = proc() {
				w := vu1_words()
				t := gif_tag(2)
				w[0], w[1], w[2], w[3] = t[0], t[1], t[2], t[3]
				w[4], w[5], w[6], w[7] = 0x1111, 0, 0x40, 0
				w[8], w[9], w[10], w[11] = 0x2222, 0, 0x41, 0
				w[16], w[17], w[18], w[19] = t[0], t[1], t[2], t[3]
				w[20], w[21], w[22], w[23] = 0x3333, 0, 0x41, 0
				w[24], w[25], w[26], w[27] = 0x4444, 0, 0x42, 0
				vu.vu1.vi[1], vu.vu1.vi[2], vu.vu1.vi[3], vu.vu1.vi[4], vu.vu1.vi[5] = 0, 4, 0x5555, 0x7777, 0x6666
			},
			pairs = {
				{kick_xg(1), KICK_UNOP},
				{kick_isw(3, 1, 1), KICK_UNOP}, // the first packet's 40: 5555
				{kick_xg(2), KICK_UNOP},
				{kick_isw(4, 1, 1), KICK_E}, // too late for the first packet
				{kick_isw(5, 2, 2), KICK_UNOP}, // the second packet's 42: 6666
			},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				w, vi := vu1_words(), &vu.vu1.vi
				compiled_ran = true
				vu.vu1_xgkick(vi[1])
				w[4] = u32(vi[3])
				vu.vu1_xgkick(vi[2])
				w[4] = u32(vi[4])
				w[24] = u32(vi[5])
				return 0x28, .End
			},
			check = proc(how: string) {
				r := gs.state.regs
				// 41 is written by both: the second packet's value shows the order.
				if r[0x40] != 0x5555 || r[0x41] != 0x3333 || r[0x42] != 0x6666 {
					fail("two XGKICKs in one program (%s): GS 40 %x 41 %x 42 %x, want 5555 3333 6666", how, r[0x40], r[0x41], r[0x42])
				}
				kick_path1_idle("two XGKICKs in one program", how)
			},
		},
		{
			name = "XGKICK walk with no EOP inside VU1 memory",
			setup = proc() {
				w := vu1_words()
				w[0], w[1], w[2], w[3] = 1, 1 << 28, 0xe, 0
				w[4], w[5], w[6], w[7] = 0x2222, 0, 0x41, 0
				w[8], w[9], w[10], w[11] = 0x40, 0x40, 0x40, 0x80 // 1025 qwords, no EOP
				vu.vu1.vi[1] = 0
			},
			pairs = {{kick_xg(1), KICK_E}, {KICK_NOP, KICK_UNOP}},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				compiled_ran = true
				vu.vu1_xgkick(vu.vu1.vi[1])
				return 0x10, .End
			},
			check = proc(how: string) {
				if gs.state.regs[0x41] != 0 {fail("XGKICK walk with no EOP (%s): GS 41 %x, the walk was fed", how, gs.state.regs[0x41])}
				kick_path1_idle("XGKICK walk with no EOP", how)
			},
		},
		// The GIF reads qword k of a kick in pair K at the start of pair
		// K+2+2k, before that pair's store (PCSX2 _vuTestPipes): a store in
		// K+1+2k is sent, one in K+2+2k is not. Each store here is two pairs
		// or more from that line.
		{
			name = "XGKICK read in time: EOP in, late stores out",
			setup = proc() {
				w := vu1_words()
				w[0], w[1], w[2], w[3] = 2, 1 << 28, 0xe, 0 // NLOOP 2, no EOP yet
				w[4], w[5], w[6], w[7] = 0x1111, 0, 0x41, 0 // q1, read at K+4
				w[8], w[9], w[10], w[11] = 0x2222, 0, 0x42, 0 // q2, read at K+6
				vi := &vu.vu1.vi
				vi[1], vi[2], vi[3], vi[4], vi[5] = 0, 0x8002, 0x8001, 0x3333, 0x5555
			},
			pairs = {
				{kick_xg(1), KICK_UNOP}, // K
				{kick_isw(2, 1, 0), KICK_UNOP}, // K+1: EOP into the tag, in
				{KICK_NOP, KICK_UNOP},
				{kick_isw(4, 1, 2), KICK_UNOP}, // K+3: q2's 42 data, in
				{kick_isw(3, 1, 0), KICK_UNOP}, // K+4: NLOOP 1 into the tag, out
				{KICK_NOP, KICK_UNOP},
				{kick_isw(5, 1, 1), KICK_E}, // K+6: q1's 41 data, out
				{KICK_NOP, KICK_UNOP},
			},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				vi, c := &vu.vu1.vi, &vu.vu1.cycle
				compiled_ran = true
				c^ += 1
				vu.vu1_xgkick(vi[1])
				c^ += 1
				kick_put(0, vi[2])
				c^ += 2
				kick_put(2, vi[4])
				c^ += 1
				kick_put(0, vi[3])
				c^ += 2
				kick_put(1, vi[5])
				c^ += 1
				return 0x40, .End
			},
			check = proc(how: string) {
				r := gs.state.regs
				if r[0x41] != 0x1111 || r[0x42] != 0x3333 {
					fail("XGKICK read in time (%s): GS 41 %x 42 %x, want 1111 3333", how, r[0x41], r[0x42])
				}
				kick_path1_idle("XGKICK read in time", how)
			},
		},
		{
			name = "XGKICK read in time across a WAITQ stall",
			setup = proc() {
				w := vu1_words()
				w[0], w[1], w[2], w[3] = 0x8002, 1 << 28, 0xe, 0
				w[4], w[5], w[6], w[7] = 0x1111, 0, 0x41, 0
				w[8], w[9], w[10], w[11] = 0x2222, 0, 0x42, 0 // q2, read at K+6
				vu.vu1.vi[1], vu.vu1.vi[4] = 0, 0x3333
			},
			pairs = {
				{kick_xg(1), KICK_UNOP}, // K
				{vu_programs.lower_sp(vu_programs.DIV, 0xf, 0, 0), KICK_UNOP}, // K+1: DIV Q, vf0w / vf0w
				{vu_programs.lower_sp(vu_programs.WAITQ, 0, 0, 0), KICK_UNOP}, // K+2, stalls to K+8
				{kick_isw(4, 1, 2), KICK_E}, // K+9: q2's 42 data, out; K+3 with no stall, in
				{KICK_NOP, KICK_UNOP},
			},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				c := &vu.vu1.cycle
				compiled_ran = true
				c^ += 1
				vu.vu1_xgkick(vu.vu1.vi[1])
				c^ += 2 + 6
				c^ += 1
				kick_put(2, vu.vu1.vi[4])
				c^ += 1
				return 0x28, .End
			},
			check = proc(how: string) {
				r := gs.state.regs
				if r[0x41] != 0x1111 || r[0x42] != 0x2222 {
					fail("XGKICK read in time across a WAITQ stall (%s): GS 41 %x 42 %x, want 1111 2222", how, r[0x41], r[0x42])
				}
				kick_path1_idle("XGKICK read in time across a WAITQ stall", how)
			},
		},
		// A store on each side of every read line: in at K+1+2k, out at
		// K+2+2k. Native code counts a pair late or early here, where the
		// other cases' stores have room.
		{
			name = "XGKICK read in time: a store either side of each line",
			setup = proc() {
				w := vu1_words()
				w[0], w[1], w[2], w[3] = 2, 1 << 28, 0xe, 0 // NLOOP 2, no EOP yet
				w[4], w[5], w[6], w[7] = 0x1111, 0, 0x41, 0 // q1, read at K+4
				w[8], w[9], w[10], w[11] = 0x2222, 0, 0x42, 0 // q2, read at K+6
				vi := &vu.vu1.vi
				vi[1], vi[2], vi[3], vi[4], vi[5], vi[6], vi[7] = 0, 0x8002, 0x8001, 0x3333, 0x5555, 0x6666, 0x7777
				gs.state.regs[0x41], gs.state.regs[0x42] = 0, 0
			},
			pairs = {
				{kick_xg(1), KICK_UNOP}, // K
				{kick_isw(2, 1, 0), KICK_UNOP}, // K+1: EOP into the tag, in
				{kick_isw(3, 1, 0), KICK_UNOP}, // K+2: NLOOP 1 into the tag, out
				{kick_isw(4, 1, 1), KICK_UNOP}, // K+3: q1's 41 data, in
				{kick_isw(5, 1, 1), KICK_UNOP}, // K+4: q1's 41 data, out
				{kick_isw(6, 1, 2), KICK_UNOP}, // K+5: q2's 42 data, in
				{kick_isw(7, 1, 2), KICK_E}, // K+6: q2's 42 data, out
				{KICK_NOP, KICK_UNOP},
			},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				vi, c := &vu.vu1.vi, &vu.vu1.cycle
				compiled_ran = true
				c^ += 1
				vu.vu1_xgkick(vi[1])
				q := [6]u32{0, 0, 1, 1, 2, 2}
				for r, k in q {
					c^ += 1
					kick_put(r, vi[k + 2])
				}
				c^ += 1
				return 0x40, .End
			},
			check = proc(how: string) {
				r := gs.state.regs
				if r[0x41] != 0x3333 || r[0x42] != 0x6666 {
					fail("XGKICK store either side (%s): GS 41 %x 42 %x, want 3333 6666", how, r[0x41], r[0x42])
				}
				kick_path1_idle("XGKICK store either side", how)
			},
		},
		// The same lines for a packet that wraps past the end of VU1
		// memory: tag at 1022, qwords 1023 and 0. Native code tests the read
		// window before it calls, wrap included.
		{
			name = "XGKICK read in time across the memory wrap",
			setup = proc() {
				w := vu1_words()
				w[4088], w[4089], w[4090], w[4091] = 2 | 1 << 15, 1 << 28, 0xe, 0 // q1022: NLOOP 2, EOP
				w[4092], w[4093], w[4094], w[4095] = 0x1111, 0, 0x41, 0 // q1023, read at K+4
				w[0], w[1], w[2], w[3] = 0x2222, 0, 0x42, 0 // q0, read at K+6
				vi := &vu.vu1.vi
				vi[1], vi[4], vi[5], vi[6], vi[7] = 1022, 0x3333, 0x5555, 0x6666, 0x7777
				gs.state.regs[0x41], gs.state.regs[0x42] = 0, 0
			},
			pairs = {
				{kick_xg(1), KICK_UNOP}, // K
				{KICK_NOP, KICK_UNOP},
				{KICK_NOP, KICK_UNOP},
				{kick_isw(4, 0, 1023), KICK_UNOP}, // K+3: q1023's 41 data, in
				{kick_isw(5, 0, 1023), KICK_UNOP}, // K+4: q1023's 41 data, out
				{kick_isw(6, 0, 0), KICK_UNOP}, // K+5: q0's 42 data, in
				{kick_isw(7, 0, 0), KICK_E}, // K+6: q0's 42 data, out
				{KICK_NOP, KICK_UNOP},
			},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				vi, c := &vu.vu1.vi, &vu.vu1.cycle
				compiled_ran = true
				c^ += 1
				vu.vu1_xgkick(vi[1])
				c^ += 2
				q := [4]u32{1023, 1023, 0, 0}
				for r, k in q {
					c^ += 1
					kick_put(r, vi[k + 4])
				}
				c^ += 1
				return 0x40, .End
			},
			check = proc(how: string) {
				r := gs.state.regs
				if r[0x41] != 0x3333 || r[0x42] != 0x6666 {
					fail("XGKICK store across the wrap (%s): GS 41 %x 42 %x, want 3333 6666", how, r[0x41], r[0x42])
				}
				kick_path1_idle("XGKICK store across the wrap", how)
			},
		},
		// A loop label after n pairs: its fallthrough's pairs stay pending
		// into it (the carry), and the branch back adds its own less them.
		// Visit j stores at 1+n+3j into qword 1+j, read at 3+2j: n = 1
		// lands q1 in, q2 on the line, q3 out by 1; n = 2 q1 on the line,
		// q2 out by 1; n = 3 q1 out by 1.
		{name = "XGKICK store in a loop, 1 pair before it", setup = kick_loop_setup, pairs = kick_loop_pairs(1), compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {return kick_loop_compiled(1)}, check = proc(how: string) {kick_loop_check(1, how)}},
		{name = "XGKICK store in a loop, 2 pairs before it", setup = kick_loop_setup, pairs = kick_loop_pairs(2), compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {return kick_loop_compiled(2)}, check = proc(how: string) {kick_loop_check(2, how)}},
		{name = "XGKICK store in a loop, 3 pairs before it", setup = kick_loop_setup, pairs = kick_loop_pairs(3), compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {return kick_loop_compiled(3)}, check = proc(how: string) {kick_loop_check(3, how)}},
		// A JR into a label its fallthrough reaches with a pair pending:
		// the dispatch's entry takes the pair off first. The store is the
		// 4th pair run (3), into q1, read at 3: in.
		{
			name = "XGKICK store after a JR into a carry label",
			setup = proc() {
				w := vu1_words()
				w[0], w[1], w[2], w[3] = 1 | 1 << 15, 1 << 28, 0xe, 0 // NLOOP 1, EOP
				w[4], w[5], w[6], w[7] = 0x1111, 0, 0x41, 0
				vi := &vu.vu1.vi
				vi[1], vi[2], vi[8], vi[10] = 0, 0x5555, 1, 4
				gs.state.regs[0x41] = 0
			},
			pairs = {
				{kick_xg(1), KICK_UNOP}, // 0
				{0x24 << 25 | 10 << 11, KICK_UNOP}, // 1: JR vi10, to 0x20
				{KICK_NOP, KICK_UNOP}, // 2: delay slot
				{KICK_NOP, KICK_UNOP}, // 3: falls into 4 with a pair pending
				{kick_isw(2, 8, 0), KICK_UNOP}, // 4: the label, run 4th
				{0x29 << 25 | u32(-2 & 0x7ff), KICK_UNOP}, // 5: IBNE vi0, vi0 back to 4, never taken
				{KICK_NOP, KICK_UNOP},
				{KICK_NOP, KICK_E},
				{KICK_NOP, KICK_UNOP},
			},
			compiled = proc(_: u32, _: ^int) -> (u32, vu.Vu_Exit) {
				c := &vu.vu1.cycle
				compiled_ran = true
				c^ += 1
				vu.vu1_xgkick(vu.vu1.vi[1])
				c^ += 3
				kick_put(1, vu.vu1.vi[2])
				c^ += 4
				return 0x48, .End
			},
			check = proc(how: string) {
				if r := gs.state.regs[0x41]; r != 0x5555 {fail("XGKICK store after a JR into a carry label (%s): GS 41 %x, want 5555", how, r)}
				kick_path1_idle("XGKICK store after a JR into a carry label", how)
			},
		},
	}
	// Every case's pairs as native code, one blob.
	codes := make([][]u32, len(cases), context.temp_allocator)
	a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
	spans := make([]native.Blob_Span, len(cases), context.temp_allocator)
	for c, n in cases {
		code := make([]u32, 2 * len(c.pairs), context.temp_allocator)
		for p, k in c.pairs {code[2 * k], code[2 * k + 1] = p[0], p[1]}
		if !rvu.kicks(code) {fail("%s: kicks misses the XGKICK", c.name)}
		codes[n] = code
		off := u32(rvu.native_program(&a, code, nil, []u32{0}, .VU1, 0, timed = true))
		ranges := make([]native.Blob_Range, 1, context.temp_allocator)
		ranges[0] = {0, code}
		spans[n] = {.Vu1, 0, off, ranges}
	}
	blob, err := core.native_load(native.make_blob(&a, nil, {}, spans), ps2.native_imports())
	if err != "" {fail("kick cases: native_load: %s", err)}
	for c, n in cases {
		code := codes[n]
		for how in ([]string{"interpreted", "compiled", "native"}) {
			if how == "native" && err != "" {continue}
			gif.gif_reset()
			gif_clear()
			for &b in vu.vu1_mem {b = 0}
			// Other code first, so what a compiled case registered is gone.
			mpg(&vu.vifs[1], END_CODE[:])
			if how == "compiled" {vu.vu1_register(code, c.compiled, 0)}
			if how == "native" {vu.vu_register_native(1, {{0, code}}, cast(vu.Vu_Native)rawptr(blob.base + uintptr(blob.spans[n].off)), 0)}
			mpg(&vu.vifs[1], code)
			c.setup()
			compiled_ran = false
			vu.vu1_start(0)
			if compiled_ran != (how == "compiled") {fail("%s (%s): compiled code ran %v", c.name, how, compiled_ran)}
			if how == "native" && vu.vu1.cycle == 0 {fail("%s (native): no pairs counted", c.name)}
			c.check(how)
		}
	}

	// A program that kicks and never ends stops at the step limit: the kick
	// is sent there.
	gif.gif_reset()
	gif_clear()
	for &b in vu.vu1_mem {b = 0}
	w := vu1_words()
	t := gif_tag(1)
	w[0], w[1], w[2], w[3] = t[0], t[1], t[2], t[3]
	w[4], w[5], w[6], w[7] = 0x2222, 0, 0x41, 0
	vu.vu1.vi[1] = 0
	loop := [?]u32{kick_xg(1), KICK_UNOP, 0x08 << 25 | 7 << 16 | 7 << 11 | 1, KICK_UNOP, 0x20 << 25 | u32(-2 & 0x7ff), KICK_UNOP, KICK_NOP, KICK_UNOP}
	mpg(&vu.vifs[1], loop[:])
	vu.vu1_start(0)
	if gs.state.regs[0x41] != 0x2222 {fail("XGKICK in a program stopped at the step limit: GS 41 %x, want 2222", gs.state.regs[0x41])}
	kick_path1_idle("XGKICK in a program stopped at the step limit", "interpreted")
}

// A counted VU1 loop that native code on x86-64 AVX2 runs two laps at a
// time (recomp/vu wide_plan): an LQ through vi2, a dest-masked ADD, a
// dest-masked SQ through vi3, vi1 counting down. Each setup runs
// interpreted, as SSE2 native code (no batch) and as the host ISA's
// (batched where it is AVX2 or wider), and every VF, VI, MAC, status (all
// kept) and byte of data memory must match, the loads zero, negative or
// positive by turns: stores far from the loads (the run-time check
// passes), stores to the quadword the next lap loads (the check fails:
// lap by lap), counts the second lap would end on (1, 2, odd 5), and a
// store base below the load base (the check wraps through 0x3ff). The
// loop ends in IBGTZ vi1, then in IBNE vi1, vi6 with vi6 -2: vi1 counts down
// through 0 and wraps, then in IBNE vi1, vi0.
@(private = "file")
wide_batch :: proc() {
	wide_batch_loop(0x2d << 25 | 1 << 11 | u32(-5 & 0x7ff), 0)
	wide_batch_loop(0x29 << 25 | 6 << 16 | 1 << 11 | u32(-5 & 0x7ff), 0xfffe)
	wide_batch_loop(0x29 << 25 | 1 << 11 | u32(-5 & 0x7ff), 0) // IBNE vi1, vi0
}

// wide_batch with its loop ending in branch, vi1 started base above the
// count and vi6 at base.
@(private = "file")
wide_batch_loop :: proc(branch: u32, base: u16) {
	lq :: proc(dest, ft, is: u32, imm: i32) -> u32 {return dest << 21 | ft << 16 | is << 11 | u32(imm) & 0x7ff}
	sq :: proc(dest, fs, it: u32, imm: i32) -> u32 {return 0x01 << 25 | dest << 21 | it << 16 | fs << 11 | u32(imm) & 0x7ff}
	addiu :: proc(op, it, is, imm: u32) -> u32 {return op << 25 | it << 16 | is << 11 | imm}
	add :: proc(dest, fd, fs, ft: u32) -> u32 {return dest << 21 | ft << 16 | fs << 11 | fd << 6 | 0x28}
	pairs := [?][2]u32 {
		{lq(15, 1, 2, 0), KICK_UNOP}, // 0: LQ vf1, 0(vi2)
		{addiu(0x08, 2, 2, 1), add(0xa, 2, 1, 1)}, // 1: IADDIU vi2, vi2, 1 | ADD.xz vf2, vf1, vf1
		{addiu(0x09, 1, 1, 1), KICK_UNOP}, // 2: ISUBIU vi1, vi1, 1
		{sq(0xb, 2, 3, 0), KICK_UNOP}, // 3: SQ.xzw vf2, 0(vi3)
		{branch, KICK_UNOP}, // 4: IBGTZ vi1 or IBNE vi1, vi6, back to 0
		{addiu(0x08, 3, 3, 1), KICK_UNOP}, // 5: the delay slot: IADDIU vi3, vi3, 1
		{KICK_NOP, KICK_UNOP}, // 6-9: the flags age past the loop
		{KICK_NOP, KICK_UNOP},
		{KICK_NOP, KICK_UNOP},
		{KICK_NOP, KICK_UNOP},
		{0x16 << 25 | 4 << 16 | 1 << 21 | 0x7ff, KICK_UNOP}, // 10: FSAND vi4, 0xfff
		{0x1b << 25 | 5 << 16, KICK_UNOP}, // 11: FMOR vi5, vi0
		{KICK_NOP, KICK_E},
		{KICK_NOP, KICK_UNOP},
	}
	// A copy for the interpreter and one for each ISA, apart in a last pair
	// no run reaches: registered programs stay, and the first registered
	// of those matching the micro memory is the one that runs.
	codes: [3][]u32
	for &code, how in codes {
		code = make([]u32, 2 * len(pairs) + 2, context.temp_allocator)
		for p, k in pairs {code[2 * k], code[2 * k + 1] = p[0], p[1]}
		code[2 * len(pairs)], code[2 * len(pairs) + 1] = addiu(0x08, 0, 0, u32(how)), KICK_UNOP
	}
	host := isa.host()
	isas := [2]isa.Isa{.SSE2, host}
	x64 := ODIN_ARCH == .amd64
	fns: [2]vu.Vu_Native
	for i, n in isas {
		a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
		if x64 {a.isa = i}
		before := rvu.wide_count()
		code := codes[n + 1]
		off := u32(rvu.native_program(&a, code, nil, []u32{0}, .VU1, 0xfff))
		batched := rvu.wide_count() - before
		if want := 1 if x64 && i >= .AVX2 else 0; batched != want {fail("wide batch %x (%v): %d loops batched, want %d", branch, i, batched, want)}
		if x64 {a.isa = host} // the SSE2 code runs on the host too: the blob tag is what loads
		ranges := make([]native.Blob_Range, 1, context.temp_allocator)
		ranges[0] = {0, code}
		spans := []native.Blob_Span{{.Vu1, 0, off, ranges}}
		blob, err := core.native_load(native.make_blob(&a, nil, {}, spans), ps2.native_imports())
		if err != "" {fail("wide batch (%v): native_load: %s", i, err)}
		fns[n] = cast(vu.Vu_Native)rawptr(blob.base + uintptr(blob.spans[0].off))
	}
	Setup :: struct {
		count, load, store: u16,
	}
	setups := [?]Setup{{8, 0x10, 0x200}, {8, 0x10, 0x11}, {8, 0x10, 0x14}, {1, 0x10, 0x200}, {2, 0x10, 0x200}, {5, 0x10, 0x200}, {6, 0x3fc, 0x3fa}, {6, 0x3fd, 0x3fe}, {8, 0xf, 0x200}, {6, 0x3fe, 0x200}}
	State :: struct {
		vf:  [32]vu.Vf,
		vi:  [16]u16,
		mac, status: u32,
		mem: [16 << 10]u8,
	}
	got := new([3]State, context.temp_allocator)
	for s in setups {
		for how in 0 ..< 3 {
			for &b in vu.vu1_mem {b = 0}
			mpg(&vu.vifs[1], END_CODE[:])
			if how > 0 {vu.vu_register_native(1, {{0, codes[how]}}, fns[how - 1])}
			mpg(&vu.vifs[1], codes[how])
			w := vu1_words()
			for q in u32(0) ..< 1024 {
				// one lap negative, one zero, the rest positive: the sticky
				// bits come from one lap of a batch
				for l in u32(0) ..< 4 {
					x := f32(q) + 0.25 * f32(l)
					if q == 0x10 || q == 0x3fd {x = -x}
					if q == 0x3fe && l == 2 {x = 0}
					w[4 * q + l] = transmute(u32)x
				}
			}
			vu.vu1.vf = {}
			vu.vu1.vf[0].f = {0, 0, 0, 1}
			vu.vu1.vf[2].f = {-1, -2, -3, -4}
			vu.vu1.vi = {}
			vu.vu1.vi[1], vu.vu1.vi[2], vu.vu1.vi[3], vu.vu1.vi[6] = s.count + base, s.load, s.store, base
			vu.vu1.mac, vu.vu1.status, vu.vu1.mac_lazy = 0, 0, 0
			tally := (^[2]u32)(&vu.vu1.wide[vu.VU_WIDE_RUN])
			tally^ = {}
			vu.vu1_start(0)
			// Eight laps or more, stored far from the loads: a batch commits.
			if how == 2 && x64 && host >= .AVX2 && s.count >= 8 && s.store == 0x200 && tally[1] == 0 {fail("wide batch %x %v (native %v): batches tried and committed %v", branch, s, host, tally^)}
			got[how].vf, got[how].vi = vu.vu1.vf, vu.vu1.vi
			vu.vu_settle(&vu.vu1)
			got[how].mac, got[how].status = vu.vu1.mac, vu.vu1.status
			copy(got[how].mem[:], vu.vu1_mem[:])
		}
		for how in 1 ..< 3 {
			g, want := &got[how], &got[0]
			for r in 0 ..< 32 {if g.vf[r].u != want.vf[r].u {fail("wide batch %v (native %v): vf%d %x, want %x", s, isas[how - 1], r, g.vf[r].u, want.vf[r].u)}}
			if g.vi != want.vi {fail("wide batch %v (native %v): vi %v, want %v", s, isas[how - 1], g.vi, want.vi)}
			if g.mac != want.mac || g.status != want.status {fail("wide batch %v (native %v): MAC %x status %x, want %x %x", s, isas[how - 1], g.mac, g.status, want.mac, want.status)}
			for b, k in g.mem {if b != want.mem[k] {fail("wide batch %v (native %v): data byte %x %x, want %x", s, isas[how - 1], k, b, want.mem[k])}}
		}
	}
}

// sotc's Vu1_89 vertex loop (micro 0x1200-0x13b0, its exit at 0x13b8 made
// an E-bit end) batched two laps at a time with vertex-major lanes (the
// second batch form, recomp/vu wide2_plan): run interpreted, as SSE2 code
// (no batch) and as the host ISA's, over random matrices, vertices, clip
// histories, counts and cull budgets, every VF, VI, ACC, Q, clip, MAC,
// status, cycle and data byte must match. The vertices fall in and out of
// the frustum (the cull path, lanes that leave the batch on different
// paths), the w row gives DIV 0 now and then (status D), and the store
// base sits far from the loads, inside the next laps' loads (the run-time
// interval check fails) or below them. With tail, the loop without its
// cull path: the first branch is the branch back (an IBNE on the count,
// FCAND made a NOP), the batch form with no region.
@(private = "file")
wide_v89 :: proc(tail := false) {
	name := "tail" if tail else "v89"
	pairs := [?][2]u32 {
		{0x03e4c801, 0x01e0470b}, // 0x1200 SQ vf25, 1(vi4) | MADDw vf28
		{0x437f0000, 0x81f8a13c}, // 0x1208 I = 255 | ITOF0 vf24
		{0x10042003, 0x000002ff}, // 0x1210 IADDIU vi4, vi4, 3
		{0x8079033d, 0x000002ff}, // 0x1218 MR32.zw vf25, vf0
		{0x03e4c7ff, 0x000002ff}, // 0x1220 SQ vf24, -1(vi4)
		{0x800003bf, 0x01c0be9c}, // 0x1228 WAITQ | MULq.xyz vf26
		{0x01f22000, 0x01c0ce5c}, // 0x1230 LQ vf18, 0(vi4) | MULq.xyz vf25
		{0x8000033c, 0x00208abe}, // 0x1238 MULA.w
		{0x8000033c, 0x01dce1ff}, // 0x1240 CLIP vf28
		{0x01f52001, 0x0020eea1}, // 0x1248 the loop: LQ vf21, 1(vi4) | MADDq.w vf26
		{0x03e5a001, 0x01f209bc}, // 0x1250 SQ vf20, 1(vi5) | MULAx
		{0x800a57f2, 0x01f210bd}, // 0x1258 IADDI vi10, vi10, -1 | MADDAy
		{0x2403ffff, 0x01f218be}, // 0x1260 FCAND vi1, 0x3ffff | MADDAz
		{0x01f42002, 0x01e025cb}, // 0x1268 LQ vf20, 2(vi4) | MADDw vf23
		{0x03e5c800, 0x0020d69f}, // 0x1270 SQ vf25, 0(vi5) | MINIi.w vf26
		{0x10052803, 0x01f9a93e}, // 0x1278 IADDIU vi5, vi5, 3 | ITOF12 vf25, vf21
		{0x10042003, 0x01f229bc}, // 0x1280 IADDIU vi4, vi4, 3 | MULAx
		{0x81f703bc, 0x01f8a13c}, // 0x1288 DIV Q, vf0.w, vf23.w | ITOF0 vf24, vf20
		{0x80031ff2, 0x0020d690}, // 0x1290 IADDI vi3, vi3, -1 | MAXx.w vf26
		{0x03e4cffe, 0x01f230bd}, // 0x1298 SQ vf25, -2(vi4) | MADDAy
		{0x8079033d, 0x01f238be}, // 0x12a0 MR32.zw vf25, vf0 | MADDAz
		{0x03e4c7ff, 0x01e0470b}, // 0x12a8 SQ vf24, -1(vi4) | MADDw vf28
		{0x52010006, 0x01fbd17d}, // 0x12b0 IBNE vi1, vi0 -> 0x12e8 | FTOI4 vf27, vf26
		{0x01f22000, 0x00208abe}, // 0x12b8 LQ vf18, 0(vi4) | MULA.w
		{0x800003bf, 0x01c0be9c}, // 0x12c0 WAITQ | MULq.xyz vf26
		{0x520307ef, 0x01c0ce5c}, // 0x12c8 IBNE vi3, vi0 -> 0x1248 | MULq.xyz vf25
		{0x03e5dfff, 0x01dce1ff}, // 0x12d0 SQ vf27, -1(vi5) | CLIP vf28
		{0x4000001b, 0x000002ff}, // 0x12d8 B -> 0x13b8
		{0x8000033c, 0x000002ff}, // 0x12e0
		{0x8069dbfc, 0x000002ff}, // 0x12e8 the cull path: MTIR vi9, vf27.w
		{0x24020820, 0x000002ff}, // 0x12f0 FCAND vi1, 0x20820
		{0x8000033c, 0x000002ff}, // 0x12f8
		{0x0a2127fa, 0x01c0be9c}, // 0x1300 ISW.w vi1, -6(vi4) | MULq.xyz vf26
		{0x80024a75, 0x01c0ce5c}, // 0x1308 IOR vi9, vi9, vi2 | MULq.xyz vf25
		{0x5e005012, 0x000002ff}, // 0x1310 IBGEZ vi10 -> 0x13a8
		{0x803b4bfd, 0x000002ff}, // 0x1318 MFIR.w vf27, vi9
		{0x26ff7df7, 0x000002ff}, // 0x1320 FCOR vi1, ...
		{0x5201000f, 0x000002ff}, // 0x1328 IBNE vi1, vi0 -> 0x13a8
		{0x8000033c, 0x000002ff}, // 0x1330
		{0x26ffbefb, 0x000002ff}, // 0x1338 FCOR
		{0x5201000c, 0x000002ff}, // 0x1340 IBNE
		{0x8000033c, 0x000002ff}, // 0x1348
		{0x26ffdf7d, 0x000002ff}, // 0x1350 FCOR
		{0x52010009, 0x000002ff}, // 0x1358 IBNE
		{0x8000033c, 0x000002ff}, // 0x1360
		{0x26ffefbe, 0x000002ff}, // 0x1368 FCOR
		{0x52010006, 0x000002ff}, // 0x1370 IBNE
		{0x8000033c, 0x000002ff}, // 0x1378
		{0x26fdf7df, 0x000002ff}, // 0x1380 FCOR
		{0x52010003, 0x000002ff}, // 0x1388 IBNE
		{0x8000033c, 0x000002ff}, // 0x1390
		{0x0a222ffd, 0x000002ff}, // 0x1398 ISW.w vi2, -3(vi5)
		{0x10084001, 0x000002ff}, // 0x13a0 IADDIU vi8, vi8, 1
		{0x520307d3, 0x000002ff}, // 0x13a8 IBNE vi3, vi0 -> 0x1248
		{0x03e5dfff, 0x01dce1ff}, // 0x13b0 SQ vf27, -1(vi5) | CLIP vf28
		{KICK_NOP, KICK_E}, // 0x13b8: the end
		{KICK_NOP, KICK_UNOP},
	}
	ps := pairs[:]
	if tail {
		ps = make([][2]u32, 9 + 15 + 2, context.temp_allocator)
		copy(ps, pairs[:9 + 15])
		ps[9 + 3][0] = 0x8000033c // 0x1260: FCAND made a NOP
		ps[9 + 13][0] = 0x520307f2 // 0x12b0: IBNE vi3, vi0 -> 0x1248
		ps[9 + 15], ps[9 + 16] = {KICK_NOP, KICK_E}, {KICK_NOP, KICK_UNOP} // 0x12c0: the end
	}
	codes: [3][]u32
	for &code, how in codes {
		code = make([]u32, 2 * len(ps) + 2, context.temp_allocator)
		for p, k in ps {code[2 * k], code[2 * k + 1] = p[0], p[1]}
		code[2 * len(ps)], code[2 * len(ps) + 1] = 0x08 << 25 | u32(how), KICK_UNOP
	}
	host := isa.host()
	isas := [2]isa.Isa{.SSE2, host}
	x64 := ODIN_ARCH == .amd64
	fns: [2]vu.Vu_Native
	for i, n in isas {
		a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
		if x64 {a.isa = i}
		before := rvu.wide_count()
		p0, b0, _ := rvu.wide2_count()
		code := codes[n + 1]
		off := u32(rvu.native_program(&a, code, nil, []u32{0}, .VU1, 0xfff))
		batched := rvu.wide_count() - before
		planned, batched2, last := rvu.wide2_count()
		planned, batched2 = planned - p0, batched2 - b0
		// The first batch form never takes this loop (Q, clip); the second
		// plans it with AVX2's and batches it, region or none.
		vex := x64 && i >= .AVX2
		if batched != 0 {fail("wide %s (%v): %d loops batched by the first form", name, i, batched)}
		if want := 1 if vex else 0; planned != want {fail("wide %s (%v): %d loops planned, want %d", name, i, planned, want)}
		if want := 1 if vex else 0; batched2 != want {fail("wide %s (%v): %d loops batched, want %d (last refusal %s)", name, i, batched2, want, last)}
		if x64 {a.isa = host}
		ranges := make([]native.Blob_Range, 1, context.temp_allocator)
		ranges[0] = {0, code}
		spans := []native.Blob_Span{{.Vu1, 0, off, ranges}}
		blob, err := core.native_load(native.make_blob(&a, nil, {}, spans), ps2.native_imports())
		if err != "" {fail("wide %s (%v): native_load: %s", name, i, err)}
		fns[n] = cast(vu.Vu_Native)rawptr(blob.base + uintptr(blob.spans[0].off))
	}
	State :: struct {
		vf:                     [32]vu.Vf,
		vi:                     [16]u16,
		acc:                    vu.Vf,
		q:                      f32,
		clip, mac, status, cyc: u32,
		// the Q unit as the run leaves it, q_at counted from the start
		q_next:                 f32,
		q_at, q_flags, pend:    u32,
		mem:                    [16 << 10]u8,
	}
	got := new([3]State, context.temp_allocator)
	x := u64(0x9e3779b97f4a7c15)
	next :: proc(x: ^u64) -> u32 {
		x^ ~= x^ << 13
		x^ ~= x^ >> 7
		x^ ~= x^ << 17
		return u32(x^ >> 32)
	}
	unit :: proc(x: ^u64) -> f32 {return f32(next(x) & 0xffff) / 32768 - 1} // -1 to 1
	committed: [2]u32
	for t in 0 ..< 400 {
		seed := x
		// Each third trial stores inside the loads the next laps read (the
		// interval check fails); one in six below them.
		load := u16(0x10 + next(&x) % 0x40)
		store := u16(0x200 + next(&x) % 0x40)
		switch t % 6 {
		case 1, 4: store = load + u16(3 + next(&x) % 12)
		case 2: store = load - u16(1 + next(&x) % 4)
		}
		count := u16(1 + next(&x) % 24)
		budget := u16(i16(next(&x) % 16) - 4)
		clip := next(&x) & 0xffffff
		if t % 2 == 0 {clip = 0} // a clean start: the first laps take the main path
		for how in 0 ..< 3 {
			x = seed
			for &b in vu.vu1_mem {b = 0}
			mpg(&vu.vifs[1], END_CODE[:])
			if how > 0 {vu.vu_register_native(1, {{0, codes[how]}}, fns[how - 1])}
			mpg(&vu.vifs[1], codes[how])
			w := vu1_words()
			for q in u32(0) ..< 1024 {
				// position floats, texture and colour integers by turns
				switch q % 3 {
				case 0: for l in u32(0) ..< 4 {w[4 * q + l] = transmute(u32)(2 * unit(&x))}
				case: for l in u32(0) ..< 4 {w[4 * q + l] = next(&x) & 0xffff}
				}
			}
			vu.vu1.vf = {}
			vu.vu1.vf[0].f = {0, 0, 0, 1}
			for r in 1 ..< 32 {for l in 0 ..< 4 {vu.vu1.vf[r].f[l] = unit(&x)}}
			// the w rows: 1/w now and then 0 (status D), the clip w near 1
			vu.vu1.vf[4].f[3] = 0 if next(&x) % 8 == 0 else 1
			vu.vu1.vf[8].f[3] = 1
			vu.vu1.acc.f = {unit(&x), unit(&x), unit(&x), unit(&x)}
			vu.vu1.vi = {}
			vu.vu1.vi[2], vu.vu1.vi[3], vu.vu1.vi[4], vu.vu1.vi[5], vu.vu1.vi[10] = 0x8000, count, load, store, budget
			vu.vu1.q, vu.vu1.i = 0.5, 0
			vu.vu1.clip = clip
			vu.vu1.mac, vu.vu1.status, vu.vu1.mac_lazy = 0, 0, 0
			cyc := vu.vu1.cycle
			vu.vu1.q_next, vu.vu1.q_at, vu.vu1.q_flags, vu.vu1.pend = 0, cyc, 0, 0
			tally := (^[2]u32)(&vu.vu1.wide[vu.VU_WIDE_RUN])
			tally^ = {}
			vu.vu1_start(0)
			if how == 2 {committed += tally^}
			g := &got[how]
			g.vf, g.vi, g.acc, g.q, g.clip = vu.vu1.vf, vu.vu1.vi, vu.vu1.acc, vu.vu1.q, vu.vu1.clip
			g.q_next, g.q_at, g.q_flags, g.pend = vu.vu1.q_next, vu.vu1.q_at - cyc, vu.vu1.q_flags, vu.vu1.pend
			vu.vu_settle(&vu.vu1)
			g.mac, g.status, g.cyc = vu.vu1.mac, vu.vu1.status, vu.vu1.cycle - cyc
			copy(g.mem[:], vu.vu1_mem[:])
		}
		for how in 1 ..< 3 {
			g, want := &got[how], &got[0]
			s := [?]u16{load, store, count, budget}
			for r in 0 ..< 32 {if g.vf[r].u != want.vf[r].u {fail("wide %s %d %v clip %x (native %v): vf%d %x, want %x", name, t, s, clip, isas[how - 1], r, g.vf[r].u, want.vf[r].u)}}
			if g.vi != want.vi {fail("wide %s %d %v clip %x (native %v): vi %v, want %v", name, t, s, clip, isas[how - 1], g.vi, want.vi)}
			if g.acc.u != want.acc.u || transmute(u32)g.q != transmute(u32)want.q || g.clip != want.clip {fail("wide %s %d %v clip %x (native %v): ACC %x Q %x clip %x, want %x %x %x", name, t, s, clip, isas[how - 1], g.acc.u, transmute(u32)g.q, g.clip, want.acc.u, transmute(u32)want.q, want.clip)}
			if g.mac != want.mac || g.status != want.status {fail("wide %s %d %v clip %x (native %v): MAC %x status %x, want %x %x", name, t, s, clip, isas[how - 1], g.mac, g.status, want.mac, want.status)}
			if transmute(u32)g.q_next != transmute(u32)want.q_next || g.q_at != want.q_at || g.q_flags != want.q_flags || g.pend != want.pend {fail("wide %s %d %v clip %x (native %v): Q next %x at +%d flags %x pend %x, want %x +%d %x %x", name, t, s, clip, isas[how - 1], transmute(u32)g.q_next, g.q_at, g.q_flags, g.pend, transmute(u32)want.q_next, want.q_at, want.q_flags, want.pend)}
			if g.cyc != want.cyc {fail("wide %s %d %v clip %x (native %v): %d cycles, want %d", name, t, s, clip, isas[how - 1], g.cyc, want.cyc)}
			for b, k in g.mem {if b != want.mem[k] {fail("wide %s %d %v clip %x (native %v): data byte %x %x, want %x", name, t, s, clip, isas[how - 1], k, b, want.mem[k])}}
		}
	}
	// Batches ran and committed on the host's AVX2 code.
	if x64 && host >= .AVX2 && (committed[0] == 0 || committed[1] == 0) {fail("wide %s (native %v): batches tried and committed %v", name, host, committed)}
}

// A VU1 upper op whose flags only the E-bit end sees leaves them to
// vu.vu_settle (recomp/vu Pair.lazy). Each reader of VU1's MAC and status
// settles first: the window loads, the interpreter's upper op and pair
// that compiled code calls, and the next program's seed of the older
// flags. Each check fails without its reader's settle.
@(private = "file")
lazy_flags :: proc() {
	add :: proc(dest, fd, fs, ft: u32) -> u32 {return dest << 21 | ft << 16 | fs << 11 | fd << 6 | 0x28}
	// At 0: ADD.xyw vf2, vf1, vf1, then the E bit. At 0x100: FMAND vi5, vi6,
	// which reads MAC from before the program: the end's, seeded.
	prog := [?]u32{KICK_NOP, add(0xd, 2, 1, 1), KICK_NOP, KICK_E, KICK_NOP, KICK_UNOP}
	code := make([]u32, 64 + 6, context.temp_allocator)
	for k := 0; k < len(code); k += 2 {code[k], code[k + 1] = KICK_NOP, KICK_UNOP}
	copy(code, prog[:])
	code[64], code[67] = 0x1a << 25 | 5 << 16 | 6 << 11, KICK_E
	start :: proc() {
		vu.vu1.vf[1].f = {1, 0, 3, 0}
		vu.vu1.vf[1].u.w = 0x80000000 // -0: zero and sign
		vu.vu1.mac, vu.vu1.status, vu.vu1.vi[6] = 0, 0, 0xffff
		vu.vu1_start(0)
	}
	// The interpreter's flags, before the native code is registered.
	mpg(&vu.vifs[1], code)
	start()
	if vu.vu1.mac_lazy != 0 {fail("lazy flags: the interpreter left mac_lazy %x", vu.vu1.mac_lazy)}
	mac, status := vu.vu1.mac, vu.vu1.status & vu.VU_STATUS_LOW
	if mac != 0x15 || status != 3 {fail("lazy flags: interpreter MAC %02x status %x, want 15 3", mac, status)}
	a := r5900.native_asm(native.Arch(core.NATIVE_ARCH))
	when ODIN_ARCH == .amd64 {a.isa = isa.host()}
	off := u32(rvu.native_program(&a, prog[:], nil, []u32{0}, .VU1, vu.VU_STATUS_LOW))
	ranges := make([]native.Blob_Range, 1, context.temp_allocator)
	ranges[0] = {0, prog[:]}
	spans := []native.Blob_Span{{.Vu1, 0, off, ranges}}
	blob, err := core.native_load(native.make_blob(&a, nil, {}, spans), ps2.native_imports())
	if err != "" {fail("lazy flags: native_load: %s", err)}
	vu.vu_register_native(1, {{0, prog[:]}}, cast(vu.Vu_Native)rawptr(blob.base + uintptr(blob.spans[0].off)), vu.VU_STATUS_LOW)
	mpg(&vu.vifs[1], code)
	lazy := proc(what: string) {
		start()
		if vu.vu1.mac_lazy == 0 {fail("lazy flags (%s): the compiled ADD set MAC %02x, want it left to make", what, vu.vu1.mac)}
	}
	lazy("window")
	if q := vu.vu0_window_load(49, vu.VU_PC_MACRO); q.x != mac {fail("lazy flags: window MAC %02x, want %02x", q.x, mac)}
	if q := vu.vu0_window_load(48, vu.VU_PC_MACRO); q.x & vu.VU_STATUS_LOW != status {fail("lazy flags: window status %x, want %x", q.x, status)}
	// ADD.xyzw vf3, vf0, vf0 in the interpreter: MAC 0e, which a settle
	// after it would overwrite.
	lazy("upper")
	vu.vu1_upper(add(0xf, 3, 0, 0))
	if q := vu.vu0_window_load(49, vu.VU_PC_MACRO); q.x != 0x0e {fail("lazy flags: MAC %02x after the interpreter's upper op, want 0e", q.x)}
	lazy("pair")
	vu.vu1_pair(add(0xf, 3, 0, 0), KICK_NOP, 0)
	if q := vu.vu0_window_load(49, vu.VU_PC_MACRO); q.x != 0x0e {fail("lazy flags: MAC %02x after the interpreter's pair, want 0e", q.x)}
	lazy("seed")
	vu.vu1_start(0x100)
	if vu.vu1.vi[5] != u16(mac) {fail("lazy flags: FMAND in the next program read %02x, want %02x", vu.vu1.vi[5], mac)}
}

// VIF1's TOPS is 10 bits. An MSCAL copies TOPS to TOP, which XTOP reads,
// then swaps TOPS between BASE and BASE + OFFSET; a sum past 0x3ff wraps.
@(private = "file")
tops_wrap :: proc() {
	v := &vu.vifs[1]
	code := [4]u32{0x40 << 25 | 1 << 16 | 0x6bc, 1 << 30 | 0x000002ff, 0x8000033c, 0x000002ff} // XTOP vi1 + E
	mpg(v, code[:])
	Case :: struct {
		base, ofst: u32,
		top:        [3]u32, // at each of three MSCALs
	}
	cases := [?]Case{{0x1ba, 0x246, {0x1ba, 0, 0x1ba}}, {0x300, 0x200, {0x300, 0x100, 0x300}}, {0x100, 0x080, {0x100, 0x180, 0x100}}}
	for c in cases {
		feed(v, 0x03000000 | c.base, 0x02000000 | c.ofst) // BASE, OFFSET
		for want, k in c.top {
			vu.vu1.vi[1] = 0xffff
			feed(v, 0x14000000) // MSCAL 0
			next := c.top[(k + 1) % 2]
			if v.top != want || v.tops != next || vu.vu1.vi[1] != u16(want) {
				fail("BASE %x OFFSET %x, MSCAL %d: TOP %x, TOPS %x, XTOP %x; want %x, %x, %x", c.base, c.ofst, k + 1, v.top, v.tops, vu.vu1.vi[1], want, next, want)
			}
		}
	}
	feed(v, 0x03000000, 0x02000000)
}

// VIF1 DMA from guest memory in place (dma.vif_walk). VIF codes used below.
@(private = "file")
V_NOP, V_IBIT, V_STMASK, V_STROW :: u32(0), u32(1) << 31, u32(0x20000000), u32(0x30000000)
@(private = "file")
v_base :: proc(n: u32) -> u32 {return 0x03000000 | n}
@(private = "file")
v_offset :: proc(n: u32) -> u32 {return 0x02000000 | n}

// Words at a in RAM.
@(private = "file")
vwords :: proc(a: u32, w: ..u32) {
	for x, i in w {(^u32)(&mem.ram[a + u32(i) * 4])^ = x}
}

// A source-chain tag at t: ID, QWC, address (ref/next), and its upper words
// (VIF codes under TTE).
@(private = "file")
vtag :: proc(t, id, n, w2, w3: u32, ref: u32 = 0) {vwords(t, id << 28 | n, ref, w2, w3)}

// Start VIF1 on the chain at t (STR, TTE, chain, to the VIF) with a clear VIF.
@(private = "file")
vchain :: proc(t: u32) {
	if mem.ram == nil {mem.mem_init()}
	v := &vu.vifs[1]
	v.base, v.ofst, v.mask, v.row = 0, 0, 0, {}
	mem.dma_reg(mem.DMA_VIF1, 0x00)^ = 0x145
	mem.dma_reg(mem.DMA_VIF1, 0x20)^ = 0
	mem.dma_reg(mem.DMA_VIF1, 0x30)^ = t
	dma.dma_vif(mem.DMA_VIF1)
}

// VIF1 channel registers: STR, MADR, QWC, TADR.
@(private = "file")
vregs :: proc() -> (str: bool, madr, qwc, tadr: u32) {
	return mem.dma_reg(mem.DMA_VIF1, 0x00)^ & 0x100 != 0, mem.dma_reg(mem.DMA_VIF1, 0x10)^, mem.dma_reg(mem.DMA_VIF1, 0x20)^, mem.dma_reg(mem.DMA_VIF1, 0x30)^
}

// The i-bit chain at 0x4000: cnt of 2 with BASE 1, NOP+i, BASE 2, BASE 3 in
// its first quadword and OFFSET 5 in its second, then end.
@(private = "file")
vchain_ibit :: proc() {
	vtag(0x4000, 1, 2, V_NOP, V_NOP)
	vwords(0x4010, v_base(1), V_IBIT, v_base(2), v_base(3))
	vwords(0x4020, v_offset(5), V_NOP, V_NOP, V_NOP)
	vtag(0x4030, 7, 0, V_NOP, V_NOP)
	vchain(0x4000)
}

// At the i-bit stall: STR still set, MADR and QWC past the quadword it
// stopped in, the VIF holding that quadword's last 2 words.
@(private = "file")
vcheck_ibit_stall :: proc(what: string) {
	v := &vu.vifs[1]
	str, madr, qwc, tadr := vregs()
	if !v.stalled || v.base != 1 || len(v.hold) != 8 || !str || madr != 0x4020 || qwc != 1 || tadr != 0x4030 {
		fail("%s: stalled %v base %d held %d STR %v MADR %x QWC %d TADR %x, want true 1 8 true 4020 1 4030", what, v.stalled, v.base, len(v.hold), str, madr, qwc, tadr)
	}
}

// After STC: the held words ran, then the channel walked on to its end.
@(private = "file")
vcheck_ibit_done :: proc(what: string) {
	v := &vu.vifs[1]
	str, madr, qwc, _ := vregs()
	if v.stalled || v.base != 3 || v.ofst != 5 || len(v.hold) != 0 || str || madr != 0x4040 || qwc != 0 {
		fail("%s: stalled %v base %d ofst %d held %d STR %v MADR %x QWC %d, want false 3 5 0 false 4040 0", what, v.stalled, v.base, v.ofst, len(v.hold), str, madr, qwc)
	}
}

// VIF1 DMA runs from RAM in place and stops with the VIF: an i-bit in the
// data keeps STR set with MADR/QWC at the first quadword not taken, and STC
// runs the held words and walks the chain on. An i-bit on the last data
// still ends the channel. A stall in a tag's words keeps the code after it;
// with only the code held, its argument is read in place from the next
// data, as with a ref tag whose data is elsewhere; a command split with
// arguments on both sides is copied (vif_hold_copies). A DIRECT waiting on
// PATH3 walks on when the GIF frees. FBRST.RST mid-stall ends the channel.
@(private = "file")
vif_dma :: proc() {
	v := &vu.vifs[1]
	vchain_ibit()
	vcheck_ibit_stall("VIF1 DMA i-bit in data")
	vu.vif_fbrst(1, 8)
	vcheck_ibit_done("VIF1 DMA i-bit then STC")

	vtag(0x4700, 7, 1, V_NOP, V_NOP) // the i-bit on the chain's last data
	vwords(0x4710, v_base(1), V_IBIT, v_base(2), V_NOP)
	vchain(0x4700)
	str, madr, qwc, _ := vregs()
	if !v.stalled || str || madr != 0x4720 || qwc != 0 || len(v.hold) != 8 {fail("VIF1 DMA i-bit on the last data: stalled %v STR %v MADR %x QWC %d held %d, want true false 4720 0 8", v.stalled, str, madr, qwc, len(v.hold))}
	vu.vif_fbrst(1, 8)
	if v.base != 2 || len(v.hold) != 0 {fail("VIF1 DMA i-bit on the last data, STC: base %d held %d, want 2 0", v.base, len(v.hold))}

	vtag(0x4800, 7, 2, V_NOP, V_NOP) // end tag, i-bit mid-data; STR off, on, STC
	vwords(0x4810, v_base(4), V_IBIT, v_base(5), V_NOP)
	vwords(0x4820, v_offset(6), V_NOP, V_NOP, V_NOP)
	vchain(0x4800)
	chcr := mem.dma_reg(mem.DMA_VIF1, 0x00)
	chcr^ &~= 0x100
	chcr^ |= 0x100
	dma.dma_vif(mem.DMA_VIF1)
	vu.vif_fbrst(1, 8)
	str, madr, qwc, _ = vregs()
	if v.stalled || v.base != 5 || v.ofst != 6 || str || madr != 0x4830 || qwc != 0 {fail("VIF1 DMA restarted with QWC set after an end tag, STC: stalled %v base %d ofst %d STR %v MADR %x QWC %d, want false 5 6 false 4830 0 (data sent once)", v.stalled, v.base, v.ofst, str, madr, qwc)}

	copies := vu.vif_hold_copies
	vtag(0x4100, 1, 1, V_IBIT, V_STMASK) // stall on tag word 0, STMASK in word 1, its mask in the data
	vwords(0x4110, 0x12345678, v_base(8), V_NOP, V_NOP)
	vtag(0x4120, 7, 0, V_NOP, V_NOP)
	vchain(0x4100)
	str, madr, qwc, _ = vregs()
	if !v.stalled || !str || madr != 0x4110 || qwc != 1 || len(v.hold) != 4 || v.mask != 0 {fail("VIF1 DMA i-bit in a tag: stalled %v STR %v MADR %x QWC %d held %d mask %x, want true true 4110 1 4 0", v.stalled, str, madr, qwc, len(v.hold), v.mask)}
	vu.vif_fbrst(1, 8)
	str, _, _, _ = vregs()
	if v.mask != 0x12345678 || v.base != 8 || str || vu.vif_hold_copies != copies {fail("VIF1 DMA i-bit in a tag, STC: mask %x base %d STR %v copies %d, want 12345678 8 false %d", v.mask, v.base, str, vu.vif_hold_copies, copies)}

	vtag(0x4200, 3, 1, V_NOP, V_STMASK, 0x4300) // ref: STMASK in the tag, its mask at 4300
	vwords(0x4300, 0x0badf00d, v_base(9), V_NOP, V_NOP)
	vtag(0x4210, 7, 0, V_NOP, V_NOP)
	vchain(0x4200)
	str, _, _, _ = vregs()
	if v.mask != 0x0badf00d || v.base != 9 || str || len(v.hold) != 0 || vu.vif_hold_copies != copies {fail("VIF1 DMA ref with its code in the tag: mask %x base %d STR %v held %d copies %d, want badf00d 9 false 0 %d", v.mask, v.base, str, len(v.hold), vu.vif_hold_copies, copies)}

	vtag(0x4400, 3, 1, V_STROW, 0x11, 0x4500) // ref: STROW and its first row word in the tag
	vwords(0x4500, 0x22, 0x33, 0x44, v_base(10))
	vtag(0x4410, 7, 0, V_NOP, V_NOP)
	vchain(0x4400)
	str, _, _, _ = vregs()
	if v.row != {0x11, 0x22, 0x33, 0x44} || v.base != 10 || str || vu.vif_hold_copies != copies + 1 {fail("VIF1 DMA STROW split across a ref: row %v base %d STR %v copies %d, want 11 22 33 44, 10 false %d", v.row, v.base, str, vu.vif_hold_copies, copies + 1)}

	gif_clear()
	held := [2][4]u32{{2 | 1 << 15, 1 << 28, 0xe, 0}, gif_ad(0x40, 0x1111)} // PATH3: 2 loops, 1 sent
	gif.gif_feed(2, ([^]u8)(&held)[:32])
	tag, ad42 := gif_tag(1), gif_ad(0x42, 0x3333)
	vtag(0x4600, 1, 3, V_NOP, 0x50000002) // DIRECT 2
	vwords(0x4610, ..tag[:])
	vwords(0x4620, ..ad42[:])
	vwords(0x4630, v_base(11), V_NOP, V_NOP, V_NOP)
	vtag(0x4640, 7, 0, V_NOP, V_NOP)
	vchain(0x4600)
	str, madr, qwc, _ = vregs()
	if gs.state.regs[0x42] != 0 || !v.gif_wait || !str || madr != 0x4610 || qwc != 3 {fail("VIF1 DMA DIRECT while PATH3 holds the GIF: GS 42 %x waiting %v STR %v MADR %x QWC %d, want 0 true true 4610 3", gs.state.regs[0x42], v.gif_wait, str, madr, qwc)}
	end := gif_ad(0x41, 0x5555)
	gif.gif_feed(2, ([^]u8)(&end)[:16])
	str, _, _, _ = vregs()
	if gs.state.regs[0x42] != 0x3333 || v.gif_wait || v.base != 11 || str {fail("VIF1 DMA DIRECT after PATH3 ends: GS 42 %x waiting %v base %d STR %v, want 3333 false 11 false", gs.state.regs[0x42], v.gif_wait, v.base, str)}
	gif_clear()

	vchain_ibit()
	vu.vif_fbrst(1, 1)
	str, _, _, _ = vregs()
	if v.stalled || len(v.hold) != 0 || str || v.base != 1 {fail("VIF1 FBRST.RST mid-stall: stalled %v held %d STR %v base %d, want false 0 false 1", v.stalled, len(v.hold), str, v.base)}
	mem.intc_stat, mem.intc_pending = 0, 0
}

// One DIRECT 3 split across two VIF1 chains, each ended by an end tag whose
// upper words carry two of its data words: the first chain feeds the GIF
// its tag and first A+D (GS 40), with the 2 words short of a quadword held;
// the second feeds the last A+D (GS 41), and the BASE after it runs. No
// copy into hold (vif_hold_copies). With the DIRECT's i-bit set, VIF1
// stalls after its last data, and STC runs the BASE. With PATH3 data queued
// behind MSKPATH3 the split DIRECT is copied whole as before, with the same
// GS writes, and the PATH3 packet runs once the mask lifts.
@(private = "file")
vif_dma_direct_split :: proc() {
	v := &vu.vifs[1]
	t, a, b := gif_tag(2), gif_ad(0x40, 0x1111), gif_ad(0x41, 0x2222)
	for c in 0 ..< 3 {
		gif_clear()
		code := u32(0x50000003) | (c == 1 ? V_IBIT : 0)
		queued := [2][4]u32{gif_tag(1), gif_ad(0x42, 0x3333)}
		if c == 2 {
			gif.gif_mskpath3(true)
			gif.gif_feed(2, ([^]u8)(&queued)[:32])
		}
		copies := vu.vif_hold_copies
		vtag(0x4900, 1, 1, V_NOP, code)
		vwords(0x4910, ..t[:])
		vtag(0x4920, 7, 1, a[0], a[1])
		vwords(0x4930, a[2], a[3], b[0], b[1])
		vchain(0x4900)
		r := &gs.state.regs
		if c != 2 && (r[0x40] != 0x1111 || r[0x41] != 0 || v.direct_left != 4 || len(v.hold) != 8) {
			fail("VIF1 DMA DIRECT split (%d), first chain: GS 40 %x 41 %x, %d words owed, %d bytes held, want 1111 0 4 8", c, r[0x40], r[0x41], v.direct_left, len(v.hold))
		}
		vtag(0x4a00, 7, 1, b[2], b[3])
		vwords(0x4a10, v_base(12), V_NOP, V_NOP, V_NOP)
		vchain(0x4a00)
		if c == 1 {
			if !v.stalled || v.base == 12 || r[0x41] != 0x2222 {fail("VIF1 DMA DIRECT split, i-bit: stalled %v base %d GS 41 %x, want true, not 12, 2222", v.stalled, v.base, r[0x41])}
			vu.vif_fbrst(1, 8)
			mem.intc_stat, mem.intc_pending = 0, 0
		}
		str, _, _, _ := vregs()
		want_copies := copies + (c == 2 ? 1 : 0)
		if r[0x40] != 0x1111 || r[0x41] != 0x2222 || v.base != 12 || str || v.stalled || v.direct_left != 0 || len(v.hold) != 0 || vu.vif_hold_copies != want_copies {
			fail("VIF1 DMA DIRECT split (%d): GS 40 %x 41 %x base %d STR %v stalled %v owed %d held %d copies %d, want 1111 2222 12 false false 0 0 %d", c, r[0x40], r[0x41], v.base, str, v.stalled, v.direct_left, len(v.hold), vu.vif_hold_copies, want_copies)
		}
		if c == 2 {
			if r[0x42] != 0 {fail("VIF1 DMA DIRECT split behind a masked PATH3: GS 42 %x before the mask lifts", r[0x42])}
			gif.gif_mskpath3(false)
			if r[0x42] != 0x3333 {fail("VIF1 DMA DIRECT split behind a masked PATH3: GS 42 %x after the mask lifts, want 3333", r[0x42])}
		}
	}
	gif_clear()
}

// A save state mid-stall brings back the stalled channel and what the VIF
// held: after the load, STC ends the transfer as it did after the save.
// Run in the snapshot coroutine (native) or inline (FLAT), last.
@(private = "file")
vif_dma_snap :: proc(_: rawptr) {
	context.allocator = core.emu_allocator()
	v := &vu.vifs[1]
	delete(v.hold)
	v.hold = make([dynamic]u8, 0, 64) // emulated state: in the snapshot heap
	@(static) snap: core.Snapshot
	@(static) loaded: bool
	vchain_ibit()
	core.snap_op, core.snap_target = .Save, &snap
	core.snap_yield()
	vcheck_ibit_stall(loaded ? "VIF1 DMA stall after a load" : "VIF1 DMA stall after a save")
	vu.vif_fbrst(1, 8)
	vcheck_ibit_done(loaded ? "VIF1 DMA STC after a load" : "VIF1 DMA STC after a save")
	if !loaded {
		loaded = true
		core.snap_op = .Load
		core.snap_yield()
		when core.FLAT { // the load returns here, with the stall back
			vcheck_ibit_stall("VIF1 DMA stall after a load")
			vu.vif_fbrst(1, 8)
			vcheck_ibit_done("VIF1 DMA STC after a load")
		}
	}
	mem.intc_stat, mem.intc_pending = 0, 0
	fmt.println("vu: ok")
	os.exit(0)
}

main :: proc() {
	core.snap_init(1 << 24)
	mem.hw_snap()
	dma.dma_snap()
	gif.gif_snap()
	vu.vif_snap()
	vu.vu_init()
	vu.vif_dma_hook = dma.vif_dma
	put(0x40, 0x08 << 25 | 1 << 16 | 5) // IADDIU vi1, vi0, 5
	put(0x44, 1 << 30 | 0xf << 21 | 2 << 16 | 1 << 11 | 3 << 6 | 0x28) // VADD.xyzw vf3, vf1, vf2 + E
	put(0x48, 0x8000033c) // NOP
	put(0x4c, 0x000002ff) // NOP

	run("VCALLMS", proc() {vu.vu_op(&vu.vu0, 0x4a000038 | (0x40 / 8) << 6)})
	run("VCALLMSR", proc() {
		vu.vu0.cmsar = 0x40 / 8
		vu.vu_op(&vu.vu0, 0x4a000039)
	})
	all_vi()
	clamped()
	rounding()
	div_efu()
	flags()
	minmax()
	vu0_compiled()
	micro_writes()
	flag_delay()
	q_latency()
	stalls()
	qp_faithful()
	ibit()
	vif_head()
	tops_wrap()
	unpacks()
	unpacks_random()
	// The shapes games sent to the general loop until they had fast loops:
	// S-8 unsigned; V3-32, V2-16, V2-8 and V3-8 in MODE 2; V2-32 and V3-32
	// under the write mask; V2-16 signed in MODE 1 (sotc); S-32 in MODE 0,
	// V3-16 in MODE 1 (jak), V2-32 in MODE 1 (nt) and MODE 2 (gt4w).
	unpacks_random([]Unpack_Pin{
		{0x02, 0, 1}, {0x08, 2, 0}, {0x08, 2, 1}, {0x05, 2, 0}, {0x06, 2, 0}, {0x0a, 2, 0},
		{0x14, 0, 0}, {0x14, 0, 1}, {0x18, 0, 0}, {0x18, 0, 1}, {0x05, 1, 0},
		{0x00, 0, 0}, {0x00, 0, 1}, {0x09, 1, 0}, {0x09, 1, 1}, {0x04, 1, 0}, {0x04, 2, 1},
	}, 1700)
	gif_paths()
	gif_tte()
	vif_dma()
	vif_dma_direct_split()
	spr_interleave()
	spr_high()
	mfifo()
	mfifo_hold()
	window()
	kick_latch()
	wide_batch()
	wide_v89()
	wide_v89(tail = true)
	lazy_flags()
	branch_delay()
	park()
	gif_bulk()
	when core.FLAT {
		vif_dma_snap(nil)
	} else {
		context.allocator = core.emu_allocator()
		core.co_allocator = context.allocator
		core.snap_run(core.co_create(vif_dma_snap, nil))
	}
}

// A PACKED tag of 1700 loops of ST, RGBAQ and XYZ2 (5100 qwords, more than
// one GS thread entry holds), pseudo-random data.
@(private = "file")
gif_long_packet :: proc() -> []u8 {
	n := 1 + 3 * 1700
	b := make([]u8, 16 * n, context.temp_allocator)
	w := ([^]u64)(raw_data(b))
	x := u64(0x2545f4914f6cdd1d)
	for i in 1 ..< n {
		x = x * 6364136223846793005 + 1442695040888963407
		w[2 * i] = x
		x = x * 6364136223846793005 + 1442695040888963407
		w[2 * i + 1] = x
	}
	w[0], w[1] = 1700 | 1 << 15 | 3 << 60, 0x512
	return b
}

// With the GS thread, PACKED data goes over whole and is decoded there
// (gs_packed): the same GS writes as the in-thread decode, also cut at each
// qword and past a thread entry's size, and the front still sees SIGNAL,
// FINISH and LABEL written by A+D inside such data.
@(private = "file")
gif_bulk :: proc() {
	gif_clear()
	gs.state.write = gs_write_log
	defer gs.state.write = nil
	pkts := [2][]u8{gif_packed_packet(), gif_long_packet()}
	want: [2][]Gs_Write
	for pkt, k in pkts {
		clear(&gs_writes)
		gif.gif_feed(2, pkt)
		want[k] = slice.clone(gs_writes[:], context.temp_allocator)
	}
	if !gs.gst_start() {fail("GIF bulk: cannot start the GS thread")}
	check :: proc(what: string, cut: int, want: []Gs_Write) {
		gs.gst_join(.Probe)
		got := gs_writes[:]
		for g, k in want {
			if k >= len(got) || got[k] != g {fail("GIF bulk, %s cut at qword %d: GS write %d is %v, want %v (%d writes)", what, cut, k, k < len(got) ? got[k] : Gs_Write{}, g, len(got))}
		}
		if len(got) != len(want) {fail("GIF bulk, %s cut at qword %d: %d GS writes, want %d", what, cut, len(got), len(want))}
	}
	spans := gs.gst_stats.spans
	for cut in 1 ..< 43 {
		clear(&gs_writes)
		gif.gif_feed(2, pkts[0][:16 * cut])
		gif.gif_feed(2, pkts[0][16 * cut:])
		check("PACKED packet", cut, want[0])
	}
	for cut in ([]int{1, 2, 4097, 4099}) {
		clear(&gs_writes)
		gif.gif_feed(2, pkts[1][:16 * cut])
		gif.gif_feed(2, pkts[1][16 * cut:])
		check("long PACKED tag", cut, want[1])
	}
	if gs.gst_stats.spans == spans {fail("GIF bulk: no PACKED data went to the GS thread whole")}

	// RGBAQ, then A+D to SIGNAL, LABEL and FINISH, unread by the GS thread
	// yet: the EE sees them when the feed returns.
	gs.gst_join(.Probe)
	mem.gs_csr, mem.gs_imr = 0, 0xff00
	gs.state.siglbl = 0
	sig := [5][4]u32 {
		{4 | 1 << 15, 2 << 28, 0xe1, 0}, // nloop 4, EOP, nreg 2: RGBAQ, A+D
		{1, 2, 3, 4},
		{0x1234, 0xffff, u32(gs.GS_SIGNAL), 0},
		{5, 6, 7, 8},
		{0x5678, 0xffffffff, u32(gs.GS_LABEL), 0},
	}
	fin := [4][4]u32{{9, 10, 11, 12}, {0, 0, u32(gs.GS_FINISH), 0}, {13, 14, 15, 16}, {0, 0, 0x40, 0}}
	gif.gif_feed(2, ([^]u8)(&sig)[:16 * len(sig)])
	gif.gif_feed(2, ([^]u8)(&fin)[:16 * len(fin)])
	if mem.gs_csr & 3 != 3 || gs.state.siglbl != 0x5678_00001234 {
		fail("GIF bulk: A+D SIGNAL, LABEL and FINISH inside PACKED data gave CSR %x SIGLBLID %x, want 3 and 567800001234", mem.gs_csr, gs.state.siglbl)
	}
	gs.gst_join(.Probe)
	mem.gs_csr, mem.gs_imr = 0, 0
	gif_clear()
	gs.gst_on = false // the tests after this one write the GS in-thread; the idle thread stays
}
