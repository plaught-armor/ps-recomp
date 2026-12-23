// The GS stream (ps2/gs/gsstream.odin) says everything a consumer needs:
// random scenes drawn three ways end in the same local memory and the same
// pictures, word for word: by the software GS while it records; by a
// Gss_Player from that recording alone; and live, where the software GS
// draws nothing, a Gss_Player holds local memory, and the producer brings
// back only pages it reads. Live, every local-to-host transfer gives the
// bytes the software GS gave, and a sync at the end leaves the shadow equal
// to local memory. Scenes: sprites, triangles, lines and points under every
// test, blend, format and texture setting, textures read from the frame,
// CLUTs loaded from drawn memory, uploads, copies and readbacks between
// draws, snapshot loads, and frames shown. Floors on what the scenes reached (readbacks
// by cause, copies sent, masked uploads) keep them honest.
//
// gs_stream write <dir> [<held out dir>] writes the scenes as .gss files
// (docs/gs-stream.md) in place of the test, those of a seed range of their
// own to the second dir.
package main

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:hash/xxhash"
import "ps:core"
import "ps:ps2/gs"
import mem "ps:ps2/mem"

@(private = "file")
seed: u64 = 1

@(private = "file")
rnd :: proc() -> u64 {
	seed ~= seed >> 12
	seed ~= seed << 25
	seed ~= seed >> 27
	return seed * 0x2545f4914f6cdd1d
}
@(private = "file")
rndn :: proc(n: u64) -> u64 {return rnd() % n}
@(private = "file")
one_in :: proc(n: u64) -> bool {return rndn(n) == 0}
@(private = "file")
pick :: proc(a: []u64) -> u64 {return a[rndn(u64(len(a)))]}

@(private = "file")
put :: #force_inline proc(reg: u8, v: u64) {gs.gs_write(reg, v)}

@(private = "file")
Kind :: enum {
	Sprites,
	Gouraud,
	Perspective,
	Uv,
	Mipmaps,
	Lines_Points,
	Tests, // alpha, depth and destination alpha tests, every fail mode
	Blend,
	Formats, // any frame, Z and texture format
	Feedback, // textures over the frame's or the Z buffer's pages
	Clut_Drawn, // CLUTs from drawn memory
	Transfers, // uploads, copies and readbacks between draws
	Screen, // frames shown
	Mix,
}

@(private = "file")
FRAME_PSM := [?]u64{0x00, 0x01, 0x02, 0x0a, 0x30, 0x31, 0x32, 0x3a}
@(private = "file")
Z_PSM := [?]u64{0x0, 0x1, 0x2, 0xa}
@(private = "file")
TEX_PSM := [?]u64{0x00, 0x01, 0x02, 0x0a, 0x13, 0x14, 0x1b, 0x24, 0x2c}
@(private = "file")
UP_PSM := [?]u64{0x00, 0x01, 0x02, 0x0a, 0x13, 0x14, 0x1b, 0x24, 0x2c, 0x30, 0x31, 0x32, 0x3a}

// What local-to-host transfers of a scene read, in order.
@(private = "file")
host: [dynamic]u8

// Local memory that packs well: 4096 random words over and over, one word
// in 61 of them its own, so that no two pages are alike.
@(private = "file")
fill_vram :: proc() {
	base: [4096]u32
	for &w in base {w = u32(rnd())}
	for &w, i in gs.vram {
		w = base[i & 4095]
		if i % 61 == 0 {w ~= u32(i) * 0x9e3779b1}
	}
}

@(private = "file")
upload :: proc(bp, bw, psm, x, y, w, h: u64) {
	put(0x50, bp << 32 | bw << 48 | psm << 56)
	put(0x51, x << 32 | y << 48)
	put(0x52, w | h << 32)
	put(0x53, 0)
	n := int((w * h * u64(gs.psm_bits(u32(psm))) + 7) / 8)
	d := make([]u8, n, context.temp_allocator)
	flat := u8(rnd())
	noisy := !one_in(3)
	for &b, i in d {b = noisy ? u8(rnd()) : flat + u8(i >> 6)}
	if one_in(3) {
		// Packets of odd sizes, and now and then a transfer cut short.
		end := one_in(4) ? n / 2 : n
		for i := 0; i < end; {
			m := min(1 + int(rndn(400)), end - i)
			gs.gs_image(d[i:][:m])
			i += m
		}
	} else {
		gs.gs_image(d)
	}
}

@(private = "file")
copy_local :: proc(sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h: u64) {
	put(0x50, sbp | sbw << 16 | spsm << 24 | dbp << 32 | dbw << 48 | dpsm << 56)
	put(0x51, sx | sy << 16 | dx << 32 | dy << 48)
	put(0x52, w | h << 32)
	put(0x53, 2)
}

@(private = "file")
read_host :: proc(bp, bw, psm, x, y, w, h: u64) {
	put(0x50, bp | bw << 16 | psm << 24)
	put(0x51, x | y << 16)
	put(0x52, w | h << 32)
	put(0x53, 1)
	n := int((w * h * u64(gs.psm_bits(u32(psm))) + 7) / 8)
	at := len(host)
	resize(&host, at + n)
	gs.readback(host[at:][:n / 2])
	gs.readback(host[at + n / 2:][:n - n / 2])
}

// The scene draws only what no rounding shows in: sprites a texel a pixel,
// sampled mid-texel, points, and flat, untextured lines and triangles at
// depth 0 (scenes TAME_SEEDS and up).
@(private = "file")
tame: bool

// Where a scene draws, and what it samples.
@(private = "file")
Env :: struct {
	kind:         Kind,
	n:            u64, // context
	fbp, fbw, fpsm: u64, // pages
	zbp, zpsm:    u64,
	x0, y0, x1, y1: u64, // scissor
	ox, oy:       u64,
	tw, th:       u64, // log2
	tme, fst:     bool,
}

@(private = "file")
frame_regs :: proc(e: ^Env) {
	n := u8(e.n)
	any_fmt := e.kind == .Formats || e.kind == .Mix && one_in(3)
	e.fbw = 1 + rndn(8)
	e.fbp = rndn(96)
	e.zbp = 128 + rndn(64)
	if e.kind == .Mix && one_in(6) {
		e.fbp, e.zbp = rndn(512), rndn(512)
	}
	if one_in(20) {e.zbp = e.fbp}
	e.fpsm = any_fmt ? pick(FRAME_PSM[:]) : one_in(3) ? 0x02 : one_in(4) ? 0x01 : 0
	e.zpsm = any_fmt ? pick(Z_PSM[:]) : one_in(2) ? 0 : 1
	msk: u64
	if one_in(6) {msk = pick([]u64{0xff000000, 0x00ffffff, 0xf8f8f8f8, rnd() & 0xffffffff, 0xffffffff})}
	put(0x4c + n, e.fbp | e.fbw << 16 | e.fpsm << 24 | msk << 32)
	put(0x4e + n, e.zbp | e.zpsm << 24 | u64(one_in(3)) << 32)
	w := e.fbw * 64
	e.x0, e.y0 = one_in(2) ? 0 : rndn(min(w, 64)), one_in(2) ? 0 : rndn(48)
	e.x1, e.y1 = min(e.x0 + 8 + rndn(w), w - 1 + (one_in(12) ? 70 : 0)), e.y0 + 8 + rndn(200)
	if e.x1 < e.x0 {e.x1 = e.x0}
	put(0x40 + n, e.x0 | e.x1 << 16 | e.y0 << 32 | e.y1 << 48)
	e.ox, e.oy = 1024 * 16 + rndn(2) * 8, 1024 * 16 + rndn(2) * 8
	put(0x18 + n, e.ox | e.oy << 32)
	put(0x1a, one_in(8) ? 0 : 1)
	put(0x1b, rnd() & 0x378 | e.n << 9)
	put(0x22, one_in(20) ? 2 + rndn(2) : 0)
	test_regs(e)
}

@(private = "file")
test_regs :: proc(e: ^Env) {
	n := u8(e.n)
	test: u64 = 1 << 16 | (one_in(2) ? 1 : 2) << 17 // ZTE, ALWAYS or GEQUAL
	if e.kind == .Tests || e.kind == .Mix {
		test = rnd() & 0x7fff | rndn(256) << 4 & 0xff0 | 1 << 16 | rndn(4) << 17
		if one_in(8) {test &~= 1 << 16}
		if !one_in(12) && test >> 17 & 3 == 0 {test |= 1 << 17}
	}
	put(0x47 + n, test)
	bl := e.kind == .Blend || e.kind == .Mix || e.kind == .Tests && one_in(2)
	alpha := bl ? rnd() & 0xff | rndn(256) << 32 : 0x44 | 0x80 << 32 // else Cs As + Cd (1 - As)
	// A, B, C and D all 3 is colour 0 to `pixel`, but pxfast.odin's px_pick
	// takes it for no blending (its 0xff). D = 2 is colour 0 to both.
	if alpha & 0xff == 0xff {alpha &~= 0x40}
	put(0x42 + n, alpha)
	put(0x49, u64(bl && one_in(4)))
	put(0x4a + n, u64(one_in(8)))
	put(0x46, u64(!(bl && one_in(3))))
	put(0x45, 0)
	put(0x3d, rnd() & 0xffffff)
	put(0x3b, rnd() & 0xff | rndn(2) << 15 | (rnd() & 0xff) << 32)
}

@(private = "file")
tex_regs :: proc(e: ^Env) {
	n := u8(e.n)
	psm := e.kind == .Clut_Drawn ? pick([]u64{0x13, 0x14, 0x1b, 0x24, 0x2c}) : pick(TEX_PSM[:])
	e.tw, e.th = 3 + rndn(6), 3 + rndn(6)
	tbw := max(u64(1) << e.tw >> 6, 1)
	if psm == 0x13 || psm == 0x14 {tbw = max(tbw, 2)}
	if one_in(8) {tbw = 1 + rndn(16)}
	tbp := (256 + rndn(200)) * 32 + (one_in(4) ? rndn(32) : 0)
	feed := e.kind == .Feedback || e.kind == .Mix && one_in(5)
	if feed {
		tbp = (one_in(4) ? e.zbp : e.fbp) * 32
		tbw = e.fbw
		if one_in(2) {psm = one_in(4) && e.zbp * 32 == tbp ? 0x30 | e.zpsm : e.fpsm}
		if one_in(4) {tbp += 32 * rndn(8)}
		tbp &= 0x3fff
	}
	cbp := (460 + rndn(40)) * 32 + rndn(32)
	drawn_clut := e.kind == .Clut_Drawn || e.kind == .Mix && one_in(8)
	if drawn_clut {cbp = (e.fbp * 32 + rndn(64)) & 0x3fff}
	cpsm := pick([]u64{0, 0, 2, 0xa})
	csm := u64(one_in(5))
	put(0x1c, rndn(16) + 1 | rndn(4) << 6 | rndn(64) << 12) // TEXCLUT
	mip := e.kind == .Mipmaps || e.kind == .Mix && one_in(3)
	mmag := rndn(2)
	mmin := mip ? rndn(8) : mmag
	mxl := mip ? 1 + rndn(6) : 0
	k := mip && one_in(3) ? rnd() & 0xfff : (rndn(64) - 32) & 0xfff
	if !mip {k = 0}
	put(0x14 + n, u64(one_in(3)) | mxl << 2 | mmag << 5 | mmin << 6 | rndn(4) << 19 | k << 32)
	m1, m2: u64
	for i in u64(0) ..< 3 {
		m1 |= ((256 + rndn(200)) * 32 | max(tbw >> (i + 1), 1) << 14) << (20 * i)
		m2 |= ((256 + rndn(200)) * 32 | max(tbw >> (i + 4), 1) << 14) << (20 * i)
	}
	put(0x34 + n, m1)
	put(0x36 + n, m2)
	cl: u64
	if one_in(3) {
		cl = rnd() & 0xf
		lo, hi := rndn(1 << e.tw), rndn(1 << e.tw)
		cl |= min(lo, hi) << 4 | max(lo, hi) << 14
		lo, hi = rndn(1 << e.th), rndn(1 << e.th)
		cl |= min(lo, hi) << 24 | max(lo, hi) << 34
	} else if one_in(2) {cl = 5}
	put(0x08 + n, cl)
	t0 := tbp | tbw << 14 | psm << 20 | e.tw << 26 | e.th << 30 | rndn(2) << 34 | (one_in(3) ? rndn(4) : 0) << 35
	t0 |= cbp << 37 | cpsm << 51 | csm << 55 | (one_in(3) ? rndn(32) : 0) << 56 | (one_in(6) ? rndn(8) : 1) << 61
	put(0x06 + n, t0)
	if one_in(10) {put(0x16 + n, t0)} // TEX2
}

@(private = "file")
prims :: proc(e: ^Env) {
	fan := pick([]u64{3, 4, 5})
	kind: u64
	#partial switch e.kind {
	case .Sprites: kind = 6
	case .Lines_Points: kind = rndn(3)
	case .Gouraud, .Perspective, .Uv, .Mipmaps: kind = fan
	case: kind = one_in(8) ? rndn(3) : one_in(2) ? 6 : fan
	}
	e.tme = one_in(2)
	e.fst = one_in(2)
	#partial switch e.kind {
	case .Perspective, .Mipmaps: e.tme, e.fst = true, false
	case .Uv: e.tme, e.fst = true, true
	case .Gouraud: e.tme = false
	case .Feedback, .Clut_Drawn: e.tme = true
	}
	if tame {
		if e.kind == .Perspective || e.kind == .Uv || e.kind == .Mipmaps || e.tme {kind = 6}
		e.fst = true
	}
	iip := !tame && (e.kind == .Gouraud || one_in(2))
	abe := e.kind == .Blend || one_in(3)
	fge := one_in(4) && !(tame && kind != 0 && kind != 6)
	put(0x00, kind | u64(iip) << 3 | u64(e.tme) << 4 | u64(fge) << 5 | u64(abe) << 6 | u64(e.fst) << 8 | e.n << 9)
	@(static, rodata) need := [7]u64{1, 2, 2, 3, 3, 3, 2}
	nv := need[kind] * (1 + rndn(6)) + (kind == 1 || kind == 3 || kind == 6 ? 0 : rndn(3))
	flat_z, flat_q := one_in(2), one_in(3)
	z := rnd() & 0xffffffff
	q0 := 0.25 + f32(rndn(1024)) / 128
	size := 16 + rndn(one_in(4) ? 256 : 96)
	whole := one_in(2) || tame && kind == 6 // on whole pixels
	if tame {flat_z = flat_z || kind != 6 && kind != 0}
	if tame && kind >= 3 && kind <= 5 {z = 0}
	cx, cy := e.x0 + rndn(e.x1 - e.x0 + 1), e.y0 + rndn(e.y1 - e.y0 + 1)
	bx, by, bu, bv: u64
	for i in 0 ..< nv {
		q := flat_q ? q0 : q0 * (0.7 + f32(rndn(1024)) / 1024)
		put(0x01, rnd() & 0xffffffff | u64(transmute(u32)q) << 32)
		x := clamp(i64((cx * 16) + rndn(size * 16)) - i64(size * 8), -8192, 40000)
		y := clamp(i64((cy * 16) + rndn(size * 16)) - i64(size * 8), -8192, 40000)
		if whole {x, y = x &~ 15, y &~ 15}
		px, py := u64(i64(e.ox) + x) & 0xffff, u64(i64(e.oy) + y) & 0xffff
		u, v := rndn(16 << e.tw), rndn(16 << e.th)
		if tame && kind == 6 && i & 1 == 0 {
			// Clear of the 14 bits a coordinate has, whichever way the
			// sprite runs from here.
			u, v = 4096 + rndn(256) * 16 + 8, 4096 + rndn(256) * 16 + 8
		}
		if kind == 6 && i & 1 == 1 && whole && (tame || one_in(2)) {
			// One texel a pixel, sampled mid-texel: what most 2D draws do.
			u, v = (bu + (px - bx)) & 0x3fff, (bv + (py - by)) & 0x3fff
		} else if whole {
			u, v = u &~ 15 | 8, v &~ 15 | 8
		}
		bx, by, bu, bv = px, py, u, v
		if e.fst {
			put(0x03, u & 0x3fff | (v & 0x3fff) << 16)
		} else {
			s, t := f32(u) / f32(u64(16) << e.tw) * q, f32(v) / f32(u64(16) << e.th) * q
			put(0x02, u64(transmute(u32)s) | u64(transmute(u32)t) << 32)
		}
		if !flat_z {z = one_in(2) ? rnd() & 0xffffffff : rnd() & 0xffffff}
		if fge || one_in(4) {
			put(0x04, px | py << 16 | (z & 0xffffff) << 32 | rndn(256) << 56)
		} else {
			put(one_in(30) ? 0x0d : 0x05, px | py << 16 | z << 32)
		}
	}
}

@(private = "file")
moves :: proc(e: ^Env) {
	near :: proc(e: ^Env) -> u64 {return one_in(3) ? e.fbp * 32 : one_in(3) ? e.zbp * 32 : one_in(2) ? (256 + rndn(200)) * 32 + rndn(32) : (460 + rndn(40)) * 32 + rndn(32)}
	x, y, w, h := rndn(100), rndn(100), 1 + rndn(100), 1 + rndn(60)
	if one_in(3) {x, y, w, h = x &~ 15, y &~ 15, w + 15 &~ 15, h + 15 &~ 15}
	switch rndn(6) {
	case 0 ..< 3:
		psm := pick(UP_PSM[:])
		upload(near(e), 1 + rndn(8), psm, x, y, w, h)
	case 3, 4:
		s, d := pick(UP_PSM[:]), pick(UP_PSM[:])
		if !one_in(4) {d = s}
		if one_in(3) {s, d = e.fpsm, e.fpsm}
		copy_local(near(e), one_in(2) ? e.fbw : 1 + rndn(8), s, near(e), 1 + rndn(8), d, x, y, rndn(100), rndn(100), w, h)
	case 5:
		read_host(near(e), one_in(2) ? e.fbw : 1 + rndn(8), one_in(2) ? e.fpsm : pick(UP_PSM[:]), x, y, w, h)
	}
}

@(private = "file")
show :: proc(e: ^Env) {
	circ := u32(rndn(2))
	dbx, dby := one_in(3) ? rndn(40) : 0, one_in(3) ? rndn(40) : 0
	w, h := 64 * e.fbw, 32 + rndn(200)
	magh := rndn(4)
	set :: proc(off: u32, v: u64) {(^u64)(&mem.gsregs[off])^ = v}
	set(0x00, one_in(12) ? 0 : circ == 0 ? 1 : 2)
	set(0x20, one_in(4) ? 3 : 0)
	set(0x70 + circ * 0x20, e.fbp | e.fbw << 9 | (e.fpsm & 0x1f) << 15 | dbx << 32 | dby << 43)
	set(0x80 + circ * 0x20, magh << 23 | (w * (magh + 1) - 1) << 32 | (h - 1) << 44)
	set(0xe0, rnd() & 0xffffff)
	gs.scanout()
}

// Scene s, the same register writes every time.
@(private = "file")
scene :: proc(kind: Kind, s: u64) {
	seed = 0x9e3779b97f4a7c15 * (s + 1) ~ u64(kind) << 40
	tame = s >= TAME_SEEDS && s < HELD_SEEDS || s >= HELD_SEEDS + TAME_SEEDS
	for _ in 0 ..< 4 {rnd()}
	e := Env{kind = kind}
	for c in 0 ..< 3 + rndn(6) {
		e.n = rndn(2)
		if c == 0 || !one_in(3) || kind != .Feedback {frame_regs(&e)}
		for _ in 0 ..< 1 + rndn(4) {
			tex_regs(&e)
			if one_in(3) {test_regs(&e)}
			for _ in 0 ..< 1 + rndn(5) {prims(&e)}
			if kind == .Transfers || kind == .Mix && one_in(3) {moves(&e)}
		}
		if kind == .Screen || kind == .Mix && one_in(3) {show(&e)}
		free_all(context.temp_allocator)
	}
}

// A 3D frame as a game draws one, at 640 x 448: a ground mesh of n x n
// cells and boxes over it, textured (PSMT8 and PSMT4 with CLUTs, mipmapped,
// STQ), lit by vertex colour, fogged, depth tested, then blended particles
// and a HUD of sprites. frames of them on two buffers, shown.
@(private = "file")
heavy :: proc(s: u64, cells, boxes, particles, frames: int, bilinear: u64) {
	seed = 0xd1342543de82ef95 * (s + 1)
	for _ in 0 ..< 4 {rnd()}
	FBW :: 10
	TEX :: u64(420 * 32)
	// Four PSMT8 128x128 textures with three more levels, a PSMT4 one, CLUTs.
	noise :: proc(bp, bw, psm, w, h: u64, s: u64) {
		put(0x50, bp << 32 | bw << 48 | psm << 56)
		put(0x51, 0)
		put(0x52, w | h << 32)
		put(0x53, 0)
		d := make([]u8, w * h / (psm == 0x14 ? 2 : 1), context.temp_allocator)
		for &b, i in d {
			x, y := u64(i) % w, u64(i) / w
			b = u8((x * s / 8 ~ y * 3) + rndn(24))
		}
		gs.gs_image(d)
	}
	for t in u64(0) ..< 4 {
		noise(TEX + t * 96, 2, 0x13, 128, 128, t + 1)
		noise(TEX + t * 96 + 64, 1, 0x13, 64, 64, t + 2)
		noise(TEX + t * 96 + 80, 1, 0x13, 32, 32, t + 3)
	}
	noise(TEX + 400, 2, 0x14, 128, 128, 7)
	for t in u64(0) ..< 5 {
		pal: [256]u32
		for &c, i in pal {c = u32(i) * 0x00010101 / 2 + u32(rndn(64)) << (8 * u32(t % 3)) & 0xffffff | 0x80000000}
		put(0x50, (TEX + 512 + t * 4) << 32 | 1 << 48)
		put(0x51, 0)
		put(0x52, 16 | 16 << 32)
		put(0x53, 0)
		gs.gs_image(slice.to_bytes(pal[:]))
	}
	tex :: proc(t: u64, bilinear: u64, t4 := false) {
		bp := t4 ? TEX + 400 : TEX + t * 96
		put(0x14, t4 ? bilinear << 5 | bilinear << 6 : 2 << 2 | bilinear << 5 | (bilinear != 0 ? 5 : 2) << 6 | (~u64(0) - 15) & 0xfff << 32)
		put(0x34, (bp + 64) | 1 << 14 | ((bp + 80) | 1 << 14) << 20)
		put(0x06, bp | 2 << 14 | (t4 ? 0x14 : 0x13) << 20 | 7 << 26 | 7 << 30 | 1 << 34 | (TEX + 512 + (t4 ? 4 : t) * 4) << 37 | 1 << 61)
	}
	V :: struct {
		x, y, z, q, u, v: f32,
		c:                u32,
		fog:              u32,
	}
	project :: proc(x, y, z, u, v: f32, light: f32) -> V {
		w := max(z, 1)
		l := clamp(light, 0, 1) * 128
		c := u32(l) | u32(l * 0.9) << 8 | u32(l * 0.8) << 16 | 0x80000000
		return {320 + x / w * 400, 200 - y / w * 400, 1 / w, 1 / w, u, v, c, u32(clamp(255 - w * 2, 0, 255))}
	}
	send :: proc(p: V, kick := true) {
		put(0x01, u64(p.c) | u64(transmute(u32)p.q) << 32)
		put(0x02, u64(transmute(u32)(p.u * p.q)) | u64(transmute(u32)(p.v * p.q)) << 32)
		x := u64(clamp(i64(p.x * 16) + 1728 * 16, 0, 0xffff))
		y := u64(clamp(i64(p.y * 16) + 1824 * 16, 0, 0xffff))
		put(kick ? 0x04 : 0x0c, x | y << 16 | u64(p.z * 0xfffff0) << 32 | u64(p.fog) << 56)
	}
	for f in 0 ..< frames {
		fb := u64(f & 1) * 140
		cam := f32(f) * 0.7
		put(0x4c, fb | FBW << 16)
		put(0x4e, 280 | 1 << 24)
		put(0x40, 639 << 16 | 447 << 48)
		put(0x18, 1728 * 16 | (1824 * 16) << 32)
		put(0x1a, 1)
		put(0x46, 1)
		put(0x49, 0)
		put(0x4a, 0)
		put(0x45, 0)
		put(0x22, 0)
		put(0x08, 0)
		put(0x3d, 0x604830)
		put(0x3b, 0x80 | 0x80 << 32)
		put(0x42, 0x44)
		put(0x47, 1 << 16 | 1 << 17) // clear: ALWAYS
		put(0x00, 6)
		put(0x01, 0x80604830)
		put(0x05, (1728 * 16) | (1824 * 16) << 16)
		put(0x05, (1728 + 640) * 16 | (1824 + 448) * 16 << 16)
		put(0x47, 1 << 16 | 2 << 17 | 1 | 5 << 1 | 0x40 << 4) // GEQUAL, alpha >= 0x40
		// Ground.
		tex(0, bilinear)
		at :: proc(i, j: int, cells: int, cam: f32) -> V {
			x := (f32(i) / f32(cells) - 0.5) * 120
			z := 2 + f32(j) / f32(cells) * 100
			y := -6 + 2 * math.sin(x * 0.3 + cam) * math.cos(z * 0.2)
			return project(x, y, z, x * 0.2, (z + cam) * 0.2, 0.6 + 0.4 * math.sin(x + z))
		}
		for j in 0 ..< cells {
			put(0x00, 4 | 1 << 3 | 1 << 4 | 1 << 5)
			if j * 4 / cells != (j - 1) * 4 / cells {tex(u64(j * 4 / cells), bilinear)}
			for i in 0 ..= cells {
				send(at(i, j + 1, cells, cam), true)
				send(at(i, j, cells, cam), true)
			}
		}
		// Boxes.
		for b in 0 ..< boxes {
			if b % 16 == 0 {tex(u64(b / 16) % 4, bilinear)}
			r := f32(b) * 2.399
			d := 8 + f32(b % 37) * 2
			cx, cz, h := math.sin(r + cam * 0.1) * d, 6 + d + math.cos(r) * 4, 1 + f32(b % 5) * 0.5
			for face in 0 ..< 4 {
				a0, a1 := r + f32(face) * math.PI / 2, r + f32(face + 1) * math.PI / 2
				put(0x00, 4 | 1 << 3 | 1 << 4 | 1 << 5)
				lit := 0.4 + 0.15 * f32(face)
				send(project(cx + math.cos(a0) * h, -5, cz + math.sin(a0) * h, 0, 0, lit))
				send(project(cx + math.cos(a1) * h, -5, cz + math.sin(a1) * h, 1, 0, lit))
				send(project(cx + math.cos(a0) * h, -5 + 2 * h, cz + math.sin(a0) * h, 0, 1, lit + 0.2))
				send(project(cx + math.cos(a1) * h, -5 + 2 * h, cz + math.sin(a1) * h, 1, 1, lit + 0.2))
			}
		}
		// Particles: blended sprites, depth tested, not written.
		tex(0, bilinear, true)
		put(0x4e, 280 | 1 << 24 | 1 << 32)
		put(0x42, 0x48) // Cs * As + Cd
		put(0x47, 1 << 16 | 2 << 17)
		put(0x00, 6 | 1 << 4 | 1 << 6 | 1 << 8)
		for _ in 0 ..< particles {
			x, y, w := rndn(640), rndn(448), 4 + rndn(28)
			put(0x01, rnd() & 0x3f3f3f | 0x40000000)
			z := rndn(0xffffff)
			put(0x03, 0)
			put(0x05, (1728 + x) * 16 | (1824 + y) * 16 << 16 | z << 32)
			put(0x03, 2048 | 2048 << 16)
			put(0x05, (1728 + x + w) * 16 | (1824 + y + w) * 16 << 16 | z << 32)
		}
		// HUD: text-like 16 x 16 cells, texel for pixel.
		put(0x42, 0x44)
		put(0x47, 1 << 16 | 1 << 17)
		put(0x14, 0)
		put(0x00, 6 | 1 << 4 | 1 << 6 | 1 << 8)
		for i in u64(0) ..< 80 {
			x, y, u, v := 16 + i % 40 * 15, 400 + i / 40 * 18, i % 8 * 16, i / 8 % 8 * 16
			put(0x01, 0x80808080)
			put(0x03, u * 16 + 8 | (v * 16 + 8) << 16)
			put(0x05, (1728 + x) * 16 | (1824 + y) * 16 << 16)
			put(0x03, (u + 16) * 16 + 8 | ((v + 16) * 16 + 8) << 16)
			put(0x05, (1728 + x + 16) * 16 | (1824 + y + 16) * 16 << 16)
		}
		(^u64)(&mem.gsregs[0x00])^ = 1
		(^u64)(&mem.gsregs[0x20])^ = 0
		(^u64)(&mem.gsregs[0x70])^ = fb | FBW << 9
		(^u64)(&mem.gsregs[0x80])^ = 3 << 23 | 2559 << 32 | 447 << 44
		gs.scanout()
		free_all(context.temp_allocator)
	}
}

// Draws a scene from the start state with seed s: random memory, or, one
// scene in eight, none.
@(private = "file")
begin :: proc(s: u64) {
	seed = s * 0x5851f42d4c957f2d + 0x14057b7ef767814f
	for _ in 0 ..< 4 {rnd()}
	regions_get()
	for b in regions {slice.zero(b)}
	if s % 8 != 7 {fill_vram()}
	for h in core.snap_hooks {h.load(0)}
	clear(&host)
}

HEAVY := [?]struct {
	name:                              string,
	cells, boxes, particles, frames:   int,
	bilinear:                          u64,
}{
	{"heavy-1000prims-nearest", 20, 50, 40, 1, 0},
	{"heavy-2300prims-bilinear", 32, 120, 100, 1, 1},
	{"heavy-6600prims-bilinear", 60, 250, 200, 1, 1},
	{"heavy-14000prims-bilinear", 90, 480, 300, 1, 1},
	{"heavy-2300prims-4frames", 32, 120, 100, 4, 1},
}

@(private = "file")
PER_KIND :: 20 // files a kind, one in four held out
@(private = "file")
PER_KIND_TAME :: 12
@(private = "file")
TAME_SEEDS :: 500_000
@(private = "file")
HELD_SEEDS :: 1_000_000

main :: proc() {
	gs.state.write = gs.write
	gs.state.transfer = gs.transfer
	gs.gs_snap()
	core.host_allocator = context.allocator
	when ODIN_ARCH == .wasm32 {ring_test()} else {native_test()}
}

// Scenes to the ring, in a wasm build: run.mjs holds the consumer, which
// draws them with its own GS and answers READBACKs. Each scene's memory and
// local-to-host bytes, brought back, against the software GS's. Then the
// consumer goes silent as lost, and the software GS draws again.
when ODIN_ARCH == .wasm32 {
	@(private = "file")
	ring_test :: proc() {
		RING_SCENES :: 3 // a kind
		if len(os.args) == 2 && os.args[1] == "none" {
			if gs.gss_live_start(1) || gs.gss_on {
				fmt.eprintln("FAIL streaming with no consumer")
				os.exit(1)
			}
			fmt.println("gs_stream ring: ok, no consumer, the software GS draws")
			return
		}
		mem_hash, host_hash: [len(Kind) * RING_SCENES]u64
		draw :: proc(n: int) -> (u64, u64) {
			k, s := Kind(n / RING_SCENES), u64(7000 + n)
			begin(s)
			scene(k, s)
			gs.gss_sync()
			return xxhash.XXH3_64_default(slice.to_bytes(gs.vram[:])), len(host) == 0 ? 0 : xxhash.XXH3_64_default(host[:])
		}
		for i in 0 ..< len(mem_hash) {mem_hash[i], host_hash[i] = draw(i)}
		if !gs.gss_live_start(1) {
			fmt.eprintln("FAIL the consumer did not attach")
			os.exit(1)
		}
		failed := 0
		for i in 0 ..< len(mem_hash) {
			m, h := draw(i)
			if m != mem_hash[i] || h != host_hash[i] {
				fmt.eprintfln("FAIL ring scene %d (%v): memory %v, host bytes %v", i, Kind(i / RING_SCENES), m == mem_hash[i], h == host_hash[i])
				failed += 1
			}
			if !gs.gss_live {
				fmt.eprintln("FAIL the consumer was lost at scene", i)
				os.exit(1)
			}
		}
		st := gs.gss_stats
		fmt.println("records", st.records)
		fmt.println("words", st.words, "waits", st.waits, "readbacks: host", st.rb_host, "clut", st.rb_clut, "copy", st.rb_copy)
		// The register write that tells run.mjs's consumer to go: a SCANOUT
		// with a background no scene shows.
		(^u64)(&mem.gsregs[0x00])^ = 0
		(^u64)(&mem.gsregs[0xe0])^ = 0xdead_0bad
		gs.scanout()
		for i := 0; i < 8 && gs.gss_live; i += 1 {gs.scanout()}
		if gs.gss_live || gs.gss_on {
			fmt.eprintln("FAIL the consumer is gone and the stream goes on")
			failed += 1
		}
		for i in 0 ..< 6 {
			m, h := draw(i)
			if m != mem_hash[i] || h != host_hash[i] {
				fmt.eprintfln("FAIL scene %d after the consumer was lost", i)
				failed += 1
			}
		}
		if failed > 0 {os.exit(1)}
		fmt.println("gs_stream ring: ok,", len(mem_hash), "scenes")
	}
}

when ODIN_ARCH != .wasm32 {

@(private = "file")
native_test :: proc() {
	if len(os.args) >= 3 && os.args[1] == "write" {
		bad := 0
		out := proc(kind: Kind, s: u64, dir: string) -> bool {
			begin(s)
			gs.gss_case_begin()
			scene(kind, s)
			return gs.gss_case_end(dir, fmt.tprintf("%v_%d", kind, s))
		}
		for k in Kind {
			for j in u64(0) ..< PER_KIND + PER_KIND_TAME {
				i := j < PER_KIND ? j : TAME_SEEDS + j - PER_KIND
				if j % 4 != 3 {
					if !out(k, i, os.args[2]) {bad += 1}
				} else if len(os.args) == 4 {
					if !out(k, HELD_SEEDS + i, os.args[3]) {bad += 1}
				}
			}
		}
		for h, i in HEAVY {
			gs.vram = {}
			for f in core.snap_hooks {f.load(0)}
			gs.gss_case_begin()
			heavy(u64(i), h.cells, h.boxes, h.particles, h.frames, h.bilinear)
			if !gs.gss_case_end(os.args[2], h.name) {bad += 1}
			fmt.println(h.name, gs.gss_stats.prims, "primitives,", gs.gss_stats.words, "words")
		}
		os.exit(bad == 0 ? 0 : 1)
	}

	SCENES :: 16 // a kind
	failed := 0
	player := new(gs.Gss_Player)
	want := new([gs.VRAM_WORDS]u32)
	shadow := make([]u32, gs.VRAM_WORDS)
	total: type_of(gs.gss_stats)
	live_words, masked: u64
	add :: proc(t: ^type_of(gs.gss_stats)) {
		g := &gs.gss_stats
		for op in gs.Gss_Op {t.records[op] += g.records[op]}
		t.prims += g.prims
		t.blocks += g.blocks
		t.rb_host += g.rb_host
		t.rb_clut += g.rb_clut
		t.rb_copy += g.rb_copy
		t.rb_snap += g.rb_snap
	}
	for k in Kind {
		for i in u64(0) ..< SCENES {
			s := i % 4 == 3 ? TAME_SEEDS + 5000 + i : 5000 + i
			name := fmt.aprintf("%v %d", k, s)
			defer delete(name)
			begin(s)
			vram0 := new([gs.VRAM_WORDS]u32)
			defer free(vram0)
			gs.gss_record_start(vram0)
			scene(k, s)
			stream, pics := gs.gss_record_end()
			want^ = gs.vram
			want_host := slice.clone(host[:])
			defer delete(want_host)
			// From the recording alone.
			reset(player)
			player.vram = vram0^
			gs.gss_play(player, stream, shadow)
			if player.bad != 0 || player.vram != want^ || !same_pics(player.pics[:], pics) {
				fmt.eprintfln("FAIL %s: the recording plays back differently (%d bad records, %d of %d pictures)", name, player.bad, len(player.pics), len(pics))
				failed += 1
			}
			masked += masks(stream)
			kept := make([]gs.Gss_Pic, len(pics))
			for p, j in pics {kept[j] = {p.w, p.h, slice.clone(p.px)}}
			// Live.
			reset(player)
			begin(s)
			gs.gss_live_local(player)
			scene(k, s)
			gs.gss_sync()
			gs.gss_live_local_end()
			add(&total)
			if player.bad != 0 || player.vram != want^ || !same_pics(player.pics[:], kept) {
				fmt.eprintfln("FAIL %s: live, the consumer's memory or pictures differ", name)
				failed += 1
			}
			if gs.vram != want^ {
				fmt.eprintfln("FAIL %s: live, the shadow differs after a sync", name)
				failed += 1
			}
			if !slice.equal(host[:], want_host) {
				fmt.eprintfln("FAIL %s: live, a local-to-host transfer read other bytes", name)
				failed += 1
			}
			for p in kept {delete(p.px)}
			delete(kept)
			if failed > 8 {os.exit(1)}
		}
	}
	// A snapshot saved and loaded back in the middle of a live run.
	for i in u64(0) ..< 8 {
		s := 9000 + i
		half :: proc(s: u64) {
			begin(s)
			scene(.Mix, s)
		}
		half(s)
		scene(.Transfers, s + 1)
		want^ = gs.vram
		reset(player)
		begin(s)
		gs.gss_live_local(player)
		scene(.Mix, s)
		for q in core.snap_quiesce {q()}
		regions_get()
		saved := make([][]u8, len(regions))
		defer delete(saved)
		for b, j in regions {saved[j] = slice.clone(b)}
		scene(.Feedback, s + 2) // undone by the load
		for q in core.snap_quiesce {q()}
		for b, j in regions {
			copy(b, saved[j])
			delete(saved[j])
		}
		for h in core.snap_hooks {h.load(0)}
		scene(.Transfers, s + 1)
		gs.gss_live_local_end()
		add(&total)
		if player.vram != want^ {
			fmt.eprintfln("FAIL snapshot %d: the consumer's memory differs after a load", s)
			failed += 1
		}
	}
	fmt.println("records", total.records)
	fmt.println("primitives", total.prims, "blocks", total.blocks, "masked", masked, "readbacks: host", total.rb_host, "clut", total.rb_clut, "copy", total.rb_copy, "snap", total.rb_snap)
	floor :: proc(what: string, n, least: u64, failed: ^int) {
		if n >= least {return}
		fmt.eprintfln("FAIL only %d %s, under the floor of %d", n, what, least)
		failed^ += 1
	}
	floor("primitives", total.prims, 10_000, &failed)
	floor("copies sent", total.records[.Copy], 20, &failed)
	floor("masked upload blocks", masked, 500, &failed)
	floor("host readbacks", total.rb_host, 10, &failed)
	floor("CLUT readbacks", total.rb_clut, 40, &failed)
	floor("copy readbacks", total.rb_copy, 8, &failed)
	floor("snapshot readbacks", total.rb_snap, 8, &failed)
	floor("scanouts", total.records[.Scanout], 50, &failed)
	if failed > 0 {
		fmt.eprintfln("gs_stream: %d failed", failed)
		os.exit(1)
	}
	fmt.println("gs_stream: ok")
}

@(private = "file")
reset :: proc(p: ^gs.Gss_Player) {
	for q in p.pics {delete(q.px)}
	clear(&p.pics)
	p.vram = {}
	p.bad, p.readbacks = 0, 0
}

}

// The GS's saved state, as snapshots see it.
@(private = "file")
regions: [dynamic][]u8

@(private = "file")
regions_get :: proc() {
	clear(&regions)
	gs.snap_regions(proc(b: []u8, _: string, _: ^runtime.Type_Info) {append(&regions, b)})
	append(&regions, core_bytes(&gs.state.regs), core_bytes(&gs.state.q))
}

@(private = "file")
core_bytes :: proc(p: ^$T) -> []u8 {return ([^]u8)(p)[:size_of(T)]}

@(private = "file")
same_pics :: proc(a, b: []gs.Gss_Pic) -> bool {
	if len(a) != len(b) {return false}
	for p, i in a {
		if p.w != b[i].w || p.h != b[i].h || !slice.equal(p.px, b[i].px) {return false}
	}
	return true
}

// The UPLOAD blocks of a stream with a word not under a full mask.
@(private = "file")
masks :: proc(w: []u32) -> (n: u64) {
	for i := 0; i < len(w); i += int(w[i] >> 8) {
		if gs.Gss_Op(w[i] & 0xff) != .Upload {continue}
		outer: for b in 0 ..< int(w[i + 1]) {
			for m in w[i + 2 + 129 * b + 65:][:64] {
				if m != 0xffffffff {
					n += 1
					continue outer
				}
			}
		}
	}
	return
}
