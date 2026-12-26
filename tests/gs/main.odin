// Headless draw skip: with a flipping display, a draw into a buffer the
// display has shown is skipped and a draw into any other buffer runs; a
// textured draw whose TEX0 TBP0 lies in a shown buffer latches the skip off,
// so later draws into shown buffers run, and so does a local copy whose
// rectangle reaches a shown buffer from base 0; a held display skips
// nothing; display_reset clears the latch and a snapshot load does not; and
// nothing is skipped while replays is set.
// Fast-forward (hurry.odin): most frames are left out, each picture shown is a
// whole frame and never an older one, a buffer drawn once is drawn, and normal
// speed shows every frame again; the same for a game that copies each picture into
// the one buffer it shows; a game that draws straight into it, or that reads
// local memory back, has every frame drawn.
// SIGNAL and LABEL: their IDs read back from SIGLBLID, which the EE can also
// write; a SIGNAL masked in IMR sets CSR without interrupting, and an IMR
// write that unmasks a CSR event still set interrupts then, once.
// Feedback: a context sampling the page it draws into reads its own draws
// across a same-value register write.
// Alpha test NEVER: only AFAIL ZB_ONLY writes depth.
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"
import "ps:core"
import "ps:ps2"
import "ps:ps2/gs"
import "ps:ps2/mem"

@(private = "file")
failed := 0

@(private = "file")
fail :: proc(msg: string, args: ..any) {
	fmt.eprintfln(msg, ..args)
	failed += 1
}

// Buffers in pages (2048 words; blocks are pages * 32), 64x64 PSMCT32.
@(private = "file")
A, B, C, D, Z :: 0x20, 0x40, 0x60, 0x80, 0x100

// Show page p on read circuit 1 at one vblank.
@(private = "file")
vblank :: proc(p: u64) {
	(^u64)(&mem.gsregs[0x00])^ = 1 // PMODE: circuit 1
	(^u64)(&mem.gsregs[0x70])^ = p | 1 << 9 // DISPFB1: FBP, FBW 1, PSMCT32
	(^u64)(&mem.gsregs[0x80])^ = 63 << 32 | 63 << 44 // DISPLAY1: 64x64
	_, _ = gs.scanout()
}

// Fill a 16x16 sprite at the origin of page p with colour col, textured
// from block tbp when tbp >= 0.
@(private = "file")
sprite :: proc(p: u64, col: u64, tbp := -1) {
	gs.gs_write(0x4c, p | 1 << 16) // FRAME_1: FBP, FBW 1, PSMCT32
	gs.gs_write(0x4e, Z | 1 << 32) // ZBUF_1: ZMSK
	gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR_1: 0..63
	gs.gs_write(0x18, 0) // XYZOFFSET_1
	gs.gs_write(0x1a, 1) // PRMODECONT: attributes from PRIM
	prim: u64 = 6 | 1 << 8 // SPRITE, FST (UV)
	if tbp >= 0 {
		gs.gs_write(0x06, u64(tbp) | 1 << 14 | 6 << 26 | 6 << 30 | 1 << 35) // TEX0_1: 64x64, DECAL
		prim |= 1 << 4
	}
	gs.gs_write(0x00, prim)
	gs.gs_write(0x01, col)
	gs.gs_write(0x05, 0)
	gs.gs_write(0x05, 16 << 4 | (16 << 4) << 16)
}

// Local copy of 8x8 pixels at row sy of the 64-wide PSMCT32 buffer at
// block 0 to page C.
@(private = "file")
copy_rows :: proc(sy: u64) {
	gs.gs_write(0x50, 0 | 1 << 16 | (C * 32) << 32 | 1 << 48) // BITBLTBUF: SBP 0, DBP C
	gs.gs_write(0x51, sy << 16) // TRXPOS: SSAY
	gs.gs_write(0x52, 8 | 8 << 32) // TRXREG: 8x8
	gs.gs_write(0x53, 2) // TRXDIR: local copy
}

// Show A then B (a flip) after a display reset.
@(private = "file")
flip :: proc() {
	gs.display_reset()
	vblank(A)
	vblank(B)
}

@(private = "file")
px :: proc(p: u32) -> u32 {return gs.read_raw(0, p * 32, 1, 4, 4)}

// n frames of a game that draws its own number into C, then C into the buffer it
// does not show, and flips (flips false: draws into what it shows). They must be shown whole,
// in order; how many were.
@(private = "file")
hurried :: proc(name: string, n: int, flips := true) -> (seen: int) {
	@(static) frame: u64 = 0x1000
	last: u32
	for i in 0 ..< n {
		frame += 1
		at := u64(frame & 1 != 0 ? A : B) if flips else A
		if flips {sprite(C, frame)}
		if i == n / 2 && flips {
			sprite(D, frame)
			if u64(px(D)) != frame {fail("%s: a buffer drawn once was left out", name)}
		}
		if flips {sprite(at, 0, C * 32)} else {sprite(at, frame)}
		gs.hurry_flip(0, at | 1 << 9)
		vblank(at)
		if gs.scan_fresh {
			seen += 1
			got := gs.screen[4 * gs.DISP_W + 4] & 0xffffff
			if got != u32(frame) || got <= last {fail("%s: frame %x shows %x, after %x", name, frame, got, last)}
			last = got
		}
		time.sleep(time.Millisecond)
	}
	return
}

// n frames of a game that shows A alone, as Okami does: a frame takes two vblanks,
// half of it in each, in X or Y by turns, and is copied into A while the next one
// is drawn, its lower half by way of another buffer. What A holds must be both
// halves of one frame at each vblank, in order; how many were.
@(private = "file")
copied :: proc(name: string, n: int) -> (seen: int) {
	X, Y, E :: 0xa0, 0xa2, 0xa4
	@(static) frame: u64 = 0x5000
	@(static) shown: u32
	for i in 0 ..< n {
		frame += 1
		from, to: u64 = X, Y
		if frame & 1 != 0 {from, to = Y, X}
		sprite(A, 0, int(from) * 32)
		sprite(E, 0, int(from + 1) * 32)
		sprite(A + 1, 0, E * 32)
		sprite(to, frame)
		if i == n / 2 {
			sprite(D, frame)
			if u64(px(D)) != frame {fail("%s: a buffer drawn once was left out", name)}
		}
		for half in 0 ..< 2 {
			if half == 1 {sprite(to + 1, frame)}
			vblank(A)
			got, low := px(A), px(A + 1)
			if i > 0 && (got != low || got < shown || u64(got) >= frame) {fail("%s: frame %x shows %x and %x, after %x", name, frame, got, low, shown)}
			if got != shown {seen += 1}
			shown = got
			time.sleep(time.Millisecond)
		}
	}
	return
}

@(private = "file")
hurry_test :: proc() {
	sprite(D, 0)
	gs.skip_readout, gs.skip_wanted = false, false
	if n := hurried("normal speed", 20); n != 20 {fail("normal speed: %d frames of 20 shown", n)}
	gs.hurry_set(true)
	f0, w0 := gs.hurry_counts()
	n := hurried("fast-forward", 300)
	f1, w1 := gs.hurry_counts()
	if n < 3 || n > 100 || f1 - f0 < 290 || w1 - w0 > 100 {fail("fast-forward: %d shown, %d drawn, of %d", n, w1 - w0, f1 - f0)}
	gs.hurry_set(false)
	hurried("slowing down", 10)
	if n := hurried("normal speed again", 20); n != 20 {fail("normal speed again: %d frames of 20 shown", n)}
	gs.hurry_set(true)
	copied("copies", 20)
	f0, w0 = gs.hurry_counts()
	n = copied("copies", 300)
	f1, w1 = gs.hurry_counts()
	if n < 3 || n > 60 || n != w1 - w0 || f1 - f0 != 300 {fail("copies: %d shown, %d drawn, of %d", n, w1 - w0, f1 - f0)}
	gs.hurry_set(false)
	copied("copies slowing down", 10)
	if n := copied("copies at normal speed again", 20); n != 20 {fail("copies at normal speed again: %d frames of 20 shown", n)}
	gs.hurry_set(true)
	hurried("no flips", 10, flips = false)
	if n := hurried("no flips", 20, flips = false); n != 20 {fail("no flips: %d frames of 20 shown", n)}
	b: [16]u8
	gs.readback(b[:])
	hurried("read back", 10)
	if n := hurried("read back", 60); n != 60 {fail("read back: %d frames of 60 shown", n)}
	gs.hurry_set(false)
	hurried("off", 10)
	for p in ([?]u64{A, B, C, D}) {sprite(p, 0)}
	gs.skip_readout, gs.skip_wanted = true, true
}

main :: proc() {
	gs.state.write = gs.write
	hurry_test()
	gs.display_reset()
	gs.skip_readout = true
	gs.skip_wanted = true
	vblank(A)
	vblank(B) // a flip: A and B shown

	sprite(A, 0x11)
	if px(A) != 0 {fail("draw into shown buffer A ran while flipping: %x", px(A))}
	sprite(C, 0x22)
	if px(C) != 0x22 {fail("offscreen draw into C skipped: %x", px(C))}

	sprite(C, 0x33, A * 32) // reads shown buffer A: latch
	sprite(B, 0x44)
	if px(B) != 0x44 {fail("draw into shown buffer B skipped after the feedback latch: %x", px(B))}

	gs.display_reset()
	vblank(A)
	vblank(B)
	sprite(B, 0x55)
	if px(B) != 0x44 {fail("display_reset did not clear the latch: B %x", px(B))}

	for _ in 0 ..< 3 {vblank(B)} // held: no flip for 3 vblanks
	sprite(B, 0x66)
	if px(B) != 0x66 {fail("draw into a held screen skipped: %x", px(B))}

	gs.skip_wanted = false
	vblank(A)
	sprite(A, 0x77)
	if px(A) != 0x77 {fail("draw skipped with skip_wanted off: %x", px(A))}
	gs.skip_wanted = true

	// Rows 0..7 of base 0 (page 0) miss A; rows from A's first row reach it.
	flip()
	copy_rows(0)
	sprite(A, 0x88)
	if px(A) != 0x77 {fail("a copy outside the shown buffers latched: A %x", px(A))}
	copy_rows(A * 32) // page A starts at row A * 32 of a 1-page-wide buffer
	sprite(A, 0x99)
	if px(A) != 0x99 {fail("a base-0 copy reaching shown buffer A did not latch: A %x", px(A))}

	gs.gs_snap()
	for h in core.snap_hooks {h.load(0)}
	vblank(A)
	vblank(B)
	sprite(B, 0xaa)
	if px(B) != 0xaa {fail("a snapshot load cleared the latch: B %x", px(B))}

	gs.replays = true
	flip()
	sprite(A, 0xbb)
	if px(A) != 0xbb {fail("draw skipped with replays set: %x", px(A))}

	signal_test()
	snap_cur_test()
	strip_test()
	feedback_test()
	znever_test()

	if failed > 0 {os.exit(1)}
	fmt.println("ok gs")
}

// A context that samples the page it draws into, with a write of the value
// TEST holds between its draws (no new context since the gate on ctx_gen):
// the software texture cache must not keep a tile the context's own draw
// rewrote. Page F, 64x32: tile 0 (x 0..15) is c0, tile 1 (x 16..31) c1.
// A1 samples tile 1 into tile 2, A2 tile 0 into tile 1, then B samples
// tile 1 into tile 3, which holds c0 now. Covered by tc_resolve's bypass of
// a level whose pages the context writes; without it the cache gives c1.
@(private = "file")
feedback_test :: proc() {
	F :: 0xc0
	C0, C1 :: u32(0x0000aa), u32(0x00bb00)
	gs.skip_wanted = false
	defer gs.skip_wanted = true
	gs.gs_write(0x4c, F | 1 << 16) // FRAME_1: FBP, FBW 1, PSMCT32
	gs.gs_write(0x4e, Z | 1 << 32) // ZBUF_1: ZMSK
	gs.gs_write(0x40, 63 << 16 | 31 << 48) // SCISSOR_1: 64x32
	gs.gs_write(0x18, 0) // XYZOFFSET_1
	gs.gs_write(0x1a, 1) // PRMODECONT: attributes from PRIM
	gs.gs_write(0x47, 0) // TEST_1
	// Sprite from (x, 0) to (x + 16, 16), UV from (u, 0) when textured.
	spr :: proc(prim, x, u: u64, col: u32) {
		gs.gs_write(0x00, prim)
		gs.gs_write(0x01, u64(col))
		gs.gs_write(0x03, u << 4) // UV
		gs.gs_write(0x05, x << 4)
		gs.gs_write(0x03, (u + 16) << 4 | (16 << 4) << 16)
		gs.gs_write(0x05, (x + 16) << 4 | (16 << 4) << 16)
	}
	FLAT, TEX :: u64(6 | 1 << 8), u64(6 | 1 << 8 | 1 << 4) // SPRITE, FST; + TME
	spr(FLAT, 0, 0, C0)
	spr(FLAT, 16, 0, C1)
	// TEX0_1: page F, TBW 1, PSMCT32, 64x32, TCC, DECAL.
	gs.gs_write(0x06, F * 32 | 1 << 14 | 6 << 26 | 5 << 30 | 1 << 34 | 1 << 35)
	spr(TEX, 32, 16, 0) // A1: tile 1 into tile 2
	spr(TEX, 16, 0, 0) // A2: tile 0 into tile 1
	gs.gs_write(0x47, gs.state.regs[0x47]) // TEST_1: the value it holds
	spr(TEX, 48, 16, 0) // B: tile 1 into tile 3
	got := [3]u32{gs.read_raw(0, F * 32, 1, 40, 8), gs.read_raw(0, F * 32, 1, 24, 8), gs.read_raw(0, F * 32, 1, 56, 8)}
	if got[0] & 0xffffff != C1 || got[1] & 0xffffff != C0 {fail("feedback setup: tile 2 %x tile 1 %x", got[0], got[1])}
	if got[2] & 0xffffff != C0 {fail("feedback after a same-value TEST: tile 3 %x, want %x (the draw rewrote tile 1)", got[2], C0)}
}

// An alpha test of NEVER fails every pixel, so its fail mode alone decides
// the writes: KEEP, FB_ONLY and RGB_ONLY leave the depth buffer as it is,
// ZB_ONLY writes it. Per AFAIL a sprite with ZTST ALWAYS sets depth 0x55
// at page Z, then a sprite with ATE, ATST NEVER, ZTE on and ZMSK off draws
// depth 0x1234 over it.
@(private = "file")
znever_test :: proc() {
	FR :: 0xe0
	gs.skip_wanted = false
	defer gs.skip_wanted = true
	gs.gs_write(0x4c, FR | 1 << 16) // FRAME_1: FBP, FBW 1, PSMCT32
	gs.gs_write(0x4e, Z) // ZBUF_1: PSMZ32, ZMSK off
	gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR_1: 0..63
	gs.gs_write(0x18, 0) // XYZOFFSET_1
	gs.gs_write(0x1a, 1) // PRMODECONT: attributes from PRIM
	spr :: proc(z: u64) {
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80102030)
		gs.gs_write(0x05, z << 32)
		gs.gs_write(0x05, 16 << 4 | (16 << 4) << 16 | z << 32)
	}
	ZTE_ALWAYS :: 1 << 16 | 1 << 17
	for afail in u64(0) ..< 4 {
		gs.gs_write(0x47, ZTE_ALWAYS) // TEST_1
		spr(0x55)
		gs.gs_write(0x47, ZTE_ALWAYS | 1 | afail << 12) // TEST_1: ATE, ATST NEVER, AFAIL
		spr(0x1234)
		want := afail == 2 ? u32(0x1234) : u32(0x55)
		if got := gs.read_raw(0x30, Z * 32, 1, 4, 4); got != want {
			fail("ATST NEVER, AFAIL %d: depth %x, want %x", afail, got, want)
		}
	}
	gs.gs_write(0x47, 0)
}

// The GS's snapshot regions, as a save state takes them.
@(private = "file")
snap_parts: [dynamic][]u8

@(private = "file")
snap_saved: [dynamic][]u8

// RGBAQ and ST written, a snapshot saved, both written again, the snapshot
// loaded, then the vertex kicks: the sprite carries the saved RGBAQ and ST.
// Page T has texels 16..31 of rows 16..31 set; the saved ST and Q sample
// there at pixel (4, 4), the overwritten ones outside, and a saved RGBA of
// 0x80 per channel leaves the texel as it is (MODULATE).
@(private = "file")
snap_cur_test :: proc() {
	T, D :: 0x80, 0xa0
	TEXEL :: 0x80402010
	f :: proc(x: f32) -> u64 {return u64(transmute(u32)x)}
	gs.gs_write(0x4c, T | 1 << 16) // FRAME_1: page T
	gs.gs_write(0x4e, Z | 1 << 32) // ZBUF_1: ZMSK
	gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR_1: 0..63
	gs.gs_write(0x18, 0) // XYZOFFSET_1
	gs.gs_write(0x1a, 1) // PRMODECONT
	gs.gs_write(0x00, 6) // SPRITE
	gs.gs_write(0x01, TEXEL)
	gs.gs_write(0x05, 16 << 4 | (16 << 4) << 16)
	gs.gs_write(0x05, 32 << 4 | (32 << 4) << 16)

	gs.gs_write(0x4c, D | 1 << 16) // FRAME_1: page D
	gs.gs_write(0x06, T * 32 | 1 << 14 | 6 << 26 | 6 << 30 | 1 << 34) // TEX0_1: 64x64, TCC, MODULATE
	gs.gs_write(0x00, 6 | 1 << 4) // SPRITE, TME, STQ
	gs.gs_write(0x01, 0x80808080 | f(1) << 32) // RGBAQ, Q 1
	gs.gs_write(0x02, f(0.3) | f(0.3) << 32) // ST: texel 19.2
	clear(&snap_parts)
	clear(&snap_saved)
	gs.snap_regions(proc(b: []u8, _: string, _: ^runtime.Type_Info) {append(&snap_parts, b)})
	for b in snap_parts {append(&snap_saved, slice.clone(b, context.temp_allocator))}
	gs.gs_write(0x01, 0x40404040 | f(0.5) << 32)
	gs.gs_write(0x02, f(0.75) | f(0.75) << 32)
	for b, i in snap_parts {copy(b, snap_saved[i])}
	gs.gs_write(0x05, 0)
	gs.gs_write(0x02, f(0.4) | f(0.4) << 32)
	gs.gs_write(0x05, 16 << 4 | (16 << 4) << 16)
	if got := px(D); got != TEXEL {fail("vertex after a snapshot load lost the saved RGBAQ or ST: %x, want %x", got, u32(TEXEL))}
}

// Page G: a Gouraud triangle strip; page H: a textured UV strip sampling G,
// a Gouraud STQ fan and a fogged Gouraud line strip. Every vertex after a
// strip's or fan's first primitive draws with queue entries the vertex queue
// shifted, so a shift that drops, misplaces or mixes up a piece changes the
// pixels. The hashes are main's (a7c6344) output. Then the same draws with a
// snapshot saved after the UV strip's second vertex, a sprite drawn elsewhere
// over the queue and the snapshot loaded: the same hashes.
@(private = "file")
strip_test :: proc() {
	G, H, J :: 0xc0, 0xe0, 0x120
	HASH_G :: 0x20b36145
	HASH_H :: 0xc849a2b6
	if g, h := strip_draw(false); g != HASH_G || h != HASH_H {
		fail("strip, fan and line strip: hashes %x %x, want %x %x", g, h, u32(HASH_G), u32(HASH_H))
	}
	if g, h := strip_draw(true); g != HASH_G || h != HASH_H {
		fail("strip with a snapshot loaded mid-strip: hashes %x %x, want %x %x", g, h, u32(HASH_G), u32(HASH_H))
	}

	strip_draw :: proc(snap: bool) -> (g, h: u32) {
		f :: proc(x: f32) -> u64 {return u64(transmute(u32)x)}
		xy :: proc(x, y: u64) -> u64 {return x << 4 | (y << 4) << 16}
		frame :: proc(p: u64) {
			gs.gs_write(0x4c, p | 1 << 16) // FRAME_1: FBW 1, PSMCT32
			gs.gs_write(0x00, 6) // SPRITE: clear the page
			gs.gs_write(0x01, 0)
			gs.gs_write(0x05, 0)
			gs.gs_write(0x05, xy(64, 64))
		}
		gs.gs_write(0x4e, Z | 1 << 32) // ZBUF_1: ZMSK
		gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR_1: 0..63
		gs.gs_write(0x18, 0) // XYZOFFSET_1
		gs.gs_write(0x1a, 1) // PRMODECONT
		gs.gs_write(0x3d, 0x00ff00ff) // FOGCOL

		frame(G)
		gs.gs_write(0x00, 4 | 1 << 3) // TRISTRIP, IIP
		@(static, rodata) gc := [4]u64{0xff0000ff, 0xff00ff00, 0xffff0000, 0xff808080}
		@(static, rodata) gv := [4][2]u64{{0, 0}, {64, 0}, {0, 64}, {64, 64}}
		for v, i in gv {
			gs.gs_write(0x01, gc[i])
			gs.gs_write(0x05, xy(v[0], v[1]))
		}

		frame(H)
		gs.gs_write(0x06, G * 32 | 1 << 14 | 6 << 26 | 6 << 30 | 1 << 35) // TEX0_1: page G, 64x64, DECAL
		gs.gs_write(0x00, 4 | 1 << 4 | 1 << 8) // TRISTRIP, TME, FST
		@(static, rodata) uv := [5][2]u64{{8, 4}, {60, 2}, {3, 50}, {40, 30}, {10, 63}}
		@(static, rodata) sv := [5][2]u64{{0, 0}, {40, 0}, {0, 24}, {48, 20}, {8, 40}}
		for v, i in sv {
			gs.gs_write(0x03, uv[i][0] << 4 | (uv[i][1] << 4) << 16) // UV
			gs.gs_write(0x05, xy(v[0], v[1]))
			if !(snap && i == 1) {continue}
			clear(&snap_parts)
			clear(&snap_saved)
			gs.snap_regions(proc(b: []u8, _: string, _: ^runtime.Type_Info) {append(&snap_parts, b)})
			for b in snap_parts {append(&snap_saved, slice.clone(b, context.temp_allocator))}
			regs, q := gs.state.regs, gs.state.q // core.snap_add's part of the GS
			gs.gs_write(0x4c, J | 1 << 16)
			gs.gs_write(0x00, 6)
			gs.gs_write(0x01, 0xffffffff)
			gs.gs_write(0x05, xy(1, 1))
			gs.gs_write(0x05, xy(9, 9))
			for b, k in snap_parts {copy(b, snap_saved[k])}
			gs.state.regs, gs.state.q = regs, q
			for hook in core.snap_hooks {hook.load(0)}
		}

		gs.gs_write(0x06, G * 32 | 1 << 14 | 6 << 26 | 6 << 30) // TEX0_1: page G, MODULATE
		gs.gs_write(0x00, 5 | 1 << 3 | 1 << 4) // TRIFAN, IIP, TME, STQ
		@(static, rodata) fv := [5][2]u64{{48, 48}, {63, 40}, {56, 63}, {36, 60}, {30, 44}}
		@(static, rodata) fst := [5][3]f32{{0.5, 0.5, 1}, {0.9, 0.2, 2}, {0.6, 0.95, 0.5}, {0.1, 0.8, 1.5}, {0.3, 0.3, 1}}
		for v, i in fv {
			gs.gs_write(0x01, gc[i % 4] | f(fst[i][2]) << 32) // RGBAQ
			gs.gs_write(0x02, f(fst[i][0] * fst[i][2]) | f(fst[i][1] * fst[i][2]) << 32) // ST
			gs.gs_write(0x05, xy(v[0], v[1]))
		}

		gs.gs_write(0x00, 2 | 1 << 3 | 1 << 5) // LINESTRIP, IIP, FGE
		@(static, rodata) lv := [5][2]u64{{2, 60}, {20, 34}, {30, 62}, {50, 8}, {62, 30}}
		for v, i in lv {
			gs.gs_write(0x01, gc[(i + 1) % 4])
			gs.gs_write(0x04, xy(v[0], v[1]) | u64(i * 60) << 56) // XYZF2: fog
		}
		return strip_hash(G), strip_hash(H)
	}

	strip_hash :: proc(p: u32) -> u32 {
		hash := u32(2166136261)
		for y in u32(0) ..< 64 {
			for x in u32(0) ..< 64 {hash = (hash ~ gs.read_raw(0, p * 32, 1, x, y)) * 16777619}
		}
		return hash
	}
}

@(private = "file")
signal_test :: proc() {
	CSR, IMR, SIGLBLID :: 0x12001000, 0x12001010, 0x12001080
	GS_LINE :: u32(1) << mem.INTC_GS
	mem.gs_csr, mem.intc_pending = 0, 0
	ps2.hw_write(IMR, 0xff00, 8) // all masked
	gs.gs_write(gs.GS_SIGNAL, 0xffffffff_00000005)
	if mem.gs_csr & 1 == 0 {fail("SIGNAL left CSR %x", mem.gs_csr)}
	if mem.intc_pending & GS_LINE != 0 {fail("masked SIGNAL interrupted")}
	gs.gs_write(gs.GS_LABEL, 0xffffffff_00000007)
	if got := ps2.hw_read(SIGLBLID, 8); got != 7 << 32 | 5 {fail("SIGLBLID %x, want 7_00000005", got)}
	gs.gs_write(gs.GS_SIGNAL, 0x000000f0_000000a3) // IDMSK: only bits 4-7
	if got := ps2.hw_read(SIGLBLID, 8); got != 7 << 32 | 0xa5 {fail("SIGNAL IDMSK gave %x, want 7_000000a5", got)}

	ps2.hw_write(IMR, 0xfe00, 8) // unmasks SIGNAL, still set
	if mem.intc_pending & GS_LINE == 0 {fail("unmasking a set SIGNAL did not interrupt")}
	mem.intc_pending = 0
	ps2.hw_write(IMR, 0xfe00, 8) // already unmasked
	if mem.intc_pending & GS_LINE != 0 {fail("a second unmasked IMR write interrupted again")}
	ps2.hw_write(IMR, 0xff00, 8)
	ps2.hw_write(CSR, 1, 8) // cleared before unmasking
	ps2.hw_write(IMR, 0xfe00, 8)
	if mem.intc_pending & GS_LINE != 0 {fail("unmasking a cleared SIGNAL interrupted")}

	ps2.hw_write(SIGLBLID, 0x1234, 8)
	if got := ps2.hw_read(SIGLBLID, 8); got != 0x1234 {fail("SIGLBLID write read back %x", got)}
	mem.gs_csr, mem.intc_pending, mem.gs_imr = 0, 0, 0x7f00
}
