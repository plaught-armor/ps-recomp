// The software GS's specialised pixel procs (gs.PX_FAST) against the
// generic pixel, bit for bit on all of local memory (frame and Z): random
// contexts of each PX_FAST kind (its fog, alpha test and destination alpha
// test with it), and fully random ones that take the generic proc, each
// drawing random points, lines, triangles, strips, fans and sprites over
// random memory. Frame and Z buffers sit at random pages and widths,
// sometimes on the same pages, and spans cross page and block rows, so the
// rows the rasteriser seeks once per span are checked against the per-pixel
// seek too.
//
// Then a sprite whose spans cross 16x16 texture tiles mid-span, drawn
// again after its texture is uploaded anew and after TEX0 moves to another
// texture: each pixel is the texel fetch reads now, so no tile the texture
// cache kept for an earlier span, upload or texture is sampled.
//
// Then the fold of a flat texture's LOD (gs.probe_fold): contexts of five
// TEX1 classes, three flat and two not, drawn with the fold on and off, the
// same memory after both. Each class counts its pixels by LOD, those the
// fold took, and its LCM, FST, primitive kinds and texture formats, with
// floors.
//
// Then SCANMSK: points, a line, a triangle and a sprite drawn under
// SCANMSK 2 and 3, each pixel of the rows masked as before the draw and of
// the other rows as drawn under SCANMSK 0.
//
// Then ALPHA with A, B, C and D all 3, whose fields read as no blending in
// a PX_FAST row: the pixels drawn are black.
//
// `gs_pixel write <dir>` writes trials as .gss files (docs/gs-stream.md) in
// place of the test.
package main

import "core:c/libc"
import "core:fmt"
import "core:os"
import "ps:core"
import "ps:ps2/gs"

@(private = "file")
failed := 0

@(private = "file")
fail :: proc(msg: string, args: ..any) {
	fmt.eprintfln(msg, ..args)
	failed += 1
}

@(private = "file")
seed: u64 = 0x2545f4914f6cdd1d

// xorshift64*, fixed seed: the same trials every run.
@(private = "file")
rnd :: proc() -> u64 {
	seed ~= seed >> 12
	seed ~= seed << 25
	seed ~= seed >> 27
	return seed * 0x2545f4914f6cdd1d
}

@(private = "file")
rndn :: proc(n: u64) -> u64 {return rnd() % n}

// Whether a and b hold the same words. libc's memcmp, not ==: the runtime's
// compare that == and slice.equal call is built unoptimised with the test,
// and comparing all of local memory twice a trial was most of its time.
@(private = "file")
same :: proc(a, b: []u32) -> bool {
	assert(len(a) == len(b))
	return libc.memcmp(raw_data(a), raw_data(b), uint(len(a) * size_of(u32))) == 0
}

// The words of a that differ from b. A trial changes few blocks of local
// memory: a block of 1024 words equal in both is skipped whole, which an
// unoptimised build's per-word loop over all of it would not (most of the
// test's time).
@(private = "file")
changed_words :: proc(a, b: ^[1 << 20]u32) -> int {
	BLOCK :: 1024
	n := 0
	for c := 0; c < len(a); c += BLOCK {
		if same(a[c:][:BLOCK], b[c:][:BLOCK]) {continue}
		#no_bounds_check for k in c ..< c + BLOCK {n += int(a[k] != b[k])}
	}
	return n
}

@(private = "file")
PSMCT32, PSMCT24, PSMCT16, PSMCT16S :: 0x00, 0x01, 0x02, 0x0a

// Frame formats, and Z formats as ZBUF's PSM field.
@(private = "file")
FRAME_PSM := [?]u64{PSMCT32, PSMCT24, PSMCT16, PSMCT16S, 0x30, 0x31, 0x32, 0x3a}
@(private = "file")
Z_PSM := [?]u64{0x0, 0x1, 0x2, 0xa}

// One trial's register writes, replayed for each proc.
@(private = "file")
Reg_Write :: struct {
	reg: u8,
	v:   u64,
}
@(private = "file")
writes: [dynamic]Reg_Write

@(private = "file")
put :: proc(reg: u8, v: u64) {append(&writes, Reg_Write{reg, v})}

@(private = "file")
replay :: proc() {
	for h in core.snap_hooks {h.load(0)} // drop decoded textures of the memory replaced
	for w in writes {gs.gs_write(w.reg, w.v)}
}

// Local memory before a trial, and after its fast run.
@(private = "file")
before, after_fast: [1 << 20]u32

// TEX1 classes of the fold's trials. Flat: every LOD samples level 0 with
// MMAG's filter.
@(private = "file")
Fold_Class :: enum {
	Flat_Level0, // MMIN 0 or 1, MMAG the same filter
	Flat_Reserved, // MMIN 6 or 7 (bilinear at level 0), MMAG LINEAR
	Flat_Mxl0, // MMIN 2..5 with MXL 0, MMAG the same filter
	Filters_Differ, // level 0 at every LOD, but MMAG is the other filter
	Levels, // MMIN 2..5 with MXL 1..6
}

// What a fold trial's context and primitive were.
@(private = "file")
Fold_Trial :: struct {
	lcm, fst: bool,
	kind:     int, // 0 point, 1 line, 2 triangle, 3 sprite
	psm:      int, // index in TEX_PSM
}
@(private = "file")
fold_trial: Fold_Trial

@(private = "file")
TEX_PSM := [?]u64{PSMCT32, PSMCT24, PSMCT16, PSMCT16S, 0x13, 0x14, 0x1b, 0x24, 0x2c}

// TEX1 of a fold class: LCM and L at random, K small half the time so that
// LODs fall on both sides of 0.
@(private = "file")
fold_tex1 :: proc(cls: Fold_Class) -> u64 {
	mmin, mmag, mxl: u64
	bil :: proc(mmin: u64) -> u64 {return u64(mmin == 1 || mmin >= 4)}
	switch cls {
	case .Flat_Level0:
		mmin, mxl = rndn(2), rndn(7)
		mmag = bil(mmin)
	case .Flat_Reserved:
		mmin, mxl = 6 + rndn(2), rndn(7)
		mmag = 1
	case .Flat_Mxl0:
		mmin = 2 + rndn(4)
		mmag = bil(mmin)
	case .Filters_Differ:
		@(static, rodata) level0 := [?]u64{0, 1, 6, 7}
		if rndn(2) == 0 {
			mmin, mxl = level0[rndn(4)], rndn(7)
		} else {
			mmin = 2 + rndn(4)
		}
		mmag = 1 - bil(mmin)
	case .Levels:
		mmin, mxl, mmag = 2 + rndn(4), 1 + rndn(6), rndn(2)
	}
	k := rndn(2) == 0 ? rndn(49) - 24 : rnd()
	lcm := rndn(2)
	fold_trial.lcm = lcm != 0
	return lcm | mxl << 2 | mmag << 5 | mmin << 6 | rndn(4) << 19 | (k & 0xfff) << 32
}

// Registers of context n for PX_FAST[fi], or a random context for fi -1,
// and one primitive kind with its vertices. With fold, a texture-mapped
// context of that class, its texture of any format.
@(private = "file")
build :: proc(fi: int, fold: Maybe(Fold_Class) = nil) {
	clear(&writes)
	n := rndn(2)
	fast := fi >= 0
	f: gs.Px_Fast
	if fast {
		fs := gs.PX_FAST
		f = fs[fi]
	}

	fbp, fbw := rndn(512), 1 + rndn(16)
	fpsm := fast ? u64(f.fpsm) : FRAME_PSM[rndn(len(FRAME_PSM))]
	fbmsk: u64
	if fast ? f.fbmsk : rndn(4) == 0 {
		for fbmsk == 0 {fbmsk = rnd() & 0xffffffff}
	}
	put(0x4c + u8(n), fbp | fbw << 16 | fpsm << 24 | fbmsk << 32) // FRAME
	zbp := rndn(8) == 0 ? fbp : rndn(512)
	// A row that neither reads nor writes Z takes any Z format, and half
	// its trials the depth test off with any ZTST.
	z_off := fast && f.ztst == 1 && f.zmsk
	zpsm := fast && !z_off ? u64(f.zpsm & 0xf) : Z_PSM[rndn(len(Z_PSM))]
	zmsk := fast ? f.zmsk : rndn(2) == 0
	put(0x4e + u8(n), zbp | zpsm << 24 | u64(zmsk) << 32) // ZBUF
	w := fbw * 64
	x0, y0 := rndn(64), rndn(64)
	x1, y1 := min(x0 + rndn(w + 64), 2047), min(y0 + rndn(512), 2047)
	put(0x40 + u8(n), x0 | x1 << 16 | y0 << 32 | y1 << 48) // SCISSOR
	test: u64
	if fast {
		if f.atst != 1 {
			test = 1 | u64(f.atst) << 1 | rndn(256) << 4 | u64(f.afail) << 12 // ATE, the row's ATST and AFAIL
		} else if rndn(2) == 0 {
			test = 1 | 1 << 1 | rndn(256) << 4 | rndn(4) << 12 // ATE, ATST ALWAYS
		} else {
			test = rndn(8) << 1 | rndn(256) << 4 | rndn(4) << 12 // no ATE
		}
		test |= u64(f.date != 0) << 14 | u64(f.date == 2) << 15 // DATE, DATM
		test |= z_off && rndn(2) == 0 ? rndn(4) << 17 : 1 << 16 | u64(f.ztst) << 17
	} else {
		test = rnd() & 0x7ffff
	}
	put(0x47 + u8(n), test) // TEST
	al := rnd() & 0xff | rndn(256) << 32
	if fast && f.bl != 0xff {al = u64(f.bl) | rndn(256) << 32}
	put(0x42 + u8(n), al) // ALPHA
	put(0x49, fast ? 0 : rndn(2)) // PABE
	put(0x4a + u8(n), fast ? 0 : rndn(2)) // FBA
	put(0x46, fast ? 1 : rndn(2)) // COLCLAMP
	put(0x3d, rnd() & 0xffffff) // FOGCOL
	put(0x3b, rnd() & 0xff | rndn(2) << 15 | (rnd() & 0xff) << 32) // TEXA
	ox, oy := rndn(1024), rndn(1024)
	put(0x18 + u8(n), (ox << 4) | (oy << 4) << 32) // XYZOFFSET
	put(0x1a, 1) // PRMODECONT
	put(0x0a, rndn(256) << 56) // FOG: the vertex fog an XYZ2 keeps

	cls, folds := fold.?
	tme := fast ? f.tfx >= 0 : folds || rndn(2) == 0
	tw, th := 1 + rndn(8), 1 + rndn(8)
	if tme {
		@(static, rodata) tpsm := [?]u64{PSMCT32, PSMCT24, PSMCT16}
		tfx := fast ? u64(f.tfx) : rndn(4)
		tcc := fast ? f.tcc : rndn(2) == 0
		t0 := rndn(0x4000) | (1 + rndn(8)) << 14 | tw << 26 | th << 30
		if folds {
			// Any format, its CLUT loaded from random memory.
			fold_trial.psm = int(rndn(len(TEX_PSM)))
			t0 |= TEX_PSM[fold_trial.psm] << 20 | rndn(0x4000) << 37 | rndn(2) << 52 | rndn(32) << 56 | 1 << 61
			put(0x14 + u8(n), fold_tex1(cls)) // TEX1
		} else {
			t0 |= tpsm[rndn(len(tpsm))] << 20
			put(0x14 + u8(n), rnd() &~ u64(0x1c) | rndn(3) << 2) // TEX1: MXL 0..2
		}
		put(0x34 + u8(n), rnd()) // MIPTBP1
		put(0x36 + u8(n), rnd()) // MIPTBP2
		put(0x08 + u8(n), rnd() & 0xfff_ffff_ffff) // CLAMP
		put(0x06 + u8(n), t0 | u64(tcc) << 34 | tfx << 35) // TEX0
	}

	kind := rndn(7)
	fst := rndn(2) == 0
	fge := fast ? f.fge : rndn(2) == 0
	@(static, rodata) kinds := [7]int{0, 1, 1, 2, 2, 2, 3}
	fold_trial.fst, fold_trial.kind = fst, kinds[kind]
	prim := kind | rndn(2) << 3 | u64(tme) << 4 | u64(fge) << 5 | u64(fst) << 8 | n << 9
	if fast ? f.bl != 0xff : rndn(2) == 0 {prim |= 1 << 6} // ABE
	put(0x00, prim)

	@(static, rodata) need := [7]u64{1, 2, 2, 3, 3, 3, 2}
	nv := need[kind] * (1 + rndn(3)) + rndn(3)
	// Vertices round a centre in the scissor box, some outside it.
	cx, cy := x0 + rndn(x1 - x0 + 1), y0 + rndn(y1 - y0 + 1)
	size := 8 + rndn(kind == 6 ? 256 : 160)
	for _ in 0 ..< nv {
		q := transmute(u32)(0.5 + f32(rndn(1024)) / 512)
		put(0x01, rnd() & 0xffffffff | u64(q) << 32) // RGBAQ
		if fst {
			put(0x03, rndn(16 << tw) | rndn(16 << th) << 16) // UV
		} else {
			s := transmute(u32)(f32(rndn(1024)) / 512 - 0.25)
			t := transmute(u32)(f32(rndn(1024)) / 512 - 0.25)
			put(0x02, u64(s) | u64(t) << 32) // ST
		}
		x := (ox + cx) * 16 + rndn(size * 32) - size * 16
		y := (oy + cy) * 16 + rndn(size * 32) - size * 16
		if (fast && fge) || rndn(4) == 0 { // a fog row: a fog value on every vertex
			put(0x04, x | y << 16 | (rnd() & 0xffffff) << 32 | rndn(256) << 56) // XYZF2
		} else {
			put(0x05, x | y << 16 | (rnd() & 0xffffffff) << 32) // XYZ2
		}
	}
}

// What a fold class's trials held.
@(private = "file")
Fold_Count :: struct {
	trials, fast: int,
	lod:          [2]int, // pixels with LOD <= 0, > 0
	folded:       int, // pixels with LOD > 0 of a flat texture
	lcm, fst:     [2]int, // trials
	kind:         [4]int,
	psm:          [len(TEX_PSM)]int,
}

// Each class's contexts drawn with the fold on and off: the same local
// memory, word for word, and a flat texture exactly in the flat classes.
// Three trials in four take a textured PX_FAST row's context.
@(private = "file")
fold_trials :: proc() {
	TRIALS :: 240 // per class
	fs := gs.PX_FAST
	textured: [dynamic]int
	defer delete(textured)
	for f, i in fs {
		if f.tfx >= 0 {append(&textured, i)}
	}
	counts: [Fold_Class]Fold_Count
	for i in 0 ..< TRIALS * len(Fold_Class) {
		cls := Fold_Class(i % len(Fold_Class))
		fi := i % 4 == 3 ? -1 : textured[i / 4 * 3 % len(textured)]
		build(fi, cls)
		before = gs.vram

		gs.probe_fold(true)
		replay()
		after_fast = gs.vram
		flat := gs.probe_flat()
		if flat != (cls <= .Flat_Mxl0) {fail("fold trial %d (%v): flat %v", i, cls, flat)}

		gs.vram = before
		gs.probe_fold(false)
		replay()
		if gs.probe_flat() {fail("fold trial %d (%v): flat with the fold off", i, cls)}
		if !same(after_fast[:], gs.vram[:]) {
			for v, j in after_fast {
				if v != gs.vram[j] {
					fail("fold trial %d (%v, PX_FAST %d): word %x folded %08x, not folded %08x", i, cls, fi, j, v, gs.vram[j])
					break
				}
			}
		}

		// The LODs the pixels have with the fold off, then with it on: a
		// folded pixel's LOD was above 0 and is not.
		gs.vram = before
		gs.probe_tally(true)
		replay()
		off := gs.probe_lods
		gs.probe_fold(true)
		gs.probe_tally(true)
		replay()
		on := gs.probe_lods
		gs.probe_tally(false)
		if on[0] + on[1] != off[0] + off[1] {fail("fold trial %d (%v): %v pixels folded, %v not", i, cls, on, off)}

		c := &counts[cls]
		c.trials += 1
		c.fast += int(fi >= 0)
		c.lod += off
		c.folded += off[1] - on[1]
		c.lcm[int(fold_trial.lcm)] += 1
		c.fst[int(fold_trial.fst)] += 1
		c.kind[fold_trial.kind] += 1
		c.psm[fold_trial.psm] += 1
		if failed > 8 {break}
	}
	for c, cls in counts {
		fmt.printfln("fold %-14v trials %d (fast %d)  pixels LOD <= 0 %d, > 0 %d, folded %d  LCM %v FST %v kinds %v formats %v",
			cls, c.trials, c.fast, c.lod[0], c.lod[1], c.folded, c.lcm, c.fst, c.kind, c.psm)
		if c.trials < 200 {fail("fold %v: only %d trials", cls, c.trials)}
		if c.lod[0] < 100_000 || c.lod[1] < 100_000 {fail("fold %v: pixels by LOD %v", cls, c.lod)}
		// A flat class folds every pixel with LOD > 0; the others none.
		if c.folded != (cls <= .Flat_Mxl0 ? c.lod[1] : 0) {fail("fold %v: %d of %d pixels folded", cls, c.folded, c.lod[1])}
		for n in c.lcm {if n < 60 {fail("fold %v: LCM %v", cls, c.lcm)}}
		for n in c.fst {if n < 60 {fail("fold %v: FST %v", cls, c.fst)}}
		for n in c.kind {if n < 15 {fail("fold %v: kinds %v", cls, c.kind)}}
		for n in c.psm {if n < 8 {fail("fold %v: formats %v", cls, c.psm)}}
	}
}

// Start a host-to-local transfer of w x h PSMCT32 pixels to (0, 0) of the
// buffer at block bp, width bw; gs.transfer then takes its data.
@(private = "file")
upload_start :: proc(bp, bw, w, h: u64) {
	gs.gs_write(0x50, bp << 32 | bw << 48) // BITBLTBUF: DBP, DBW, DPSM CT32
	gs.gs_write(0x51, 0) // TRXPOS
	gs.gs_write(0x52, w | h << 32) // TRXREG
	gs.gs_write(0x53, 0) // TRXDIR: host to local
}

@(private = "file")
TILE_FBP :: 100 // the tile trials' frame page

@(private = "file")
SCAN_FBP :: 110 // the SCANMSK trials' frame page

// Primitive kind (PRIM 0 points, 1 line, 3 triangle, 6 sprite) over the
// 64x64 frame at SCAN_FBP, flat and untextured: points on the diagonal.
@(private = "file")
scan_draw :: proc(kind: u64) {
	gs.gs_write(0x00, kind) // PRIM
	gs.gs_write(0x01, 0x80000000 | (kind + 1) * 0x203040) // RGBAQ
	xy :: proc(x, y: u64) {gs.gs_write(0x05, x << 4 | (y << 4) << 16)} // XYZ2
	switch kind & 7 {
	case 0:
		for i in u64(0) ..< 64 {xy(i, i)}
	case 1:
		xy(0, 0)
		xy(60, 63)
	case 3:
		xy(0, 0)
		xy(64, 8)
		xy(8, 64)
	case 6:
		xy(0, 0)
		xy(64, 64)
	}
}

// The 64x64 frame at SCAN_FBP as it stands in gs.vram.
@(private = "file")
scan_grid :: proc(g: ^[64 * 64]u32) {
	for y in u32(0) ..< 64 {
		for x in u32(0) ..< 64 {g[y * 64 + x] = gs.read_raw(0, SCAN_FBP * 32, 1, x, y)}
	}
}

// Each kind of scan_draw under SCANMSK 0, then from the same memory under
// 2 and 3: a masked row (even under 2, odd under 3) is as before the draw,
// the others as under 0. The draw under 0 must change rows of both parities.
@(private = "file")
scan_trials :: proc() {
	for h in core.snap_hooks {h.load(0)}
	gs.gs_write(0x4c, SCAN_FBP | 1 << 16) // FRAME: width 64, CT32
	gs.gs_write(0x4e, 1 << 32) // ZBUF: masked
	gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR 0..63
	gs.gs_write(0x47, 1 << 16 | 1 << 17) // TEST: Z ALWAYS
	gs.gs_write(0x49, 0) // PABE off
	gs.gs_write(0x4a, 0) // FBA_1 off
	gs.gs_write(0x18, 0) // XYOFFSET
	gs.gs_write(0x1a, 1) // PRMODECONT: PRIM's attributes
	pre, full, got: [64 * 64]u32
	for kind in ([?]u64{0, 1, 3, 6}) {
		for &v in gs.vram[SCAN_FBP * 2048:][:2 * 2048] {v = u32(rnd())} // two pages
		before = gs.vram
		scan_grid(&pre)
		gs.gs_write(0x22, 0) // SCANMSK
		scan_draw(kind)
		scan_grid(&full)
		parity: [2]int
		for v, i in full {if v != pre[i] {parity[i / 64 & 1] += 1}}
		if parity[0] == 0 || parity[1] == 0 {fail("scan kind %d: rows changed by parity %v", kind, parity)}
		for m in u32(2) ..= 3 {
			gs.vram = before
			gs.gs_write(0x22, u64(m))
			scan_draw(kind)
			scan_grid(&got)
			for v, i in got {
				want := u32(i / 64) & 1 == m - 2 ? pre[i] : full[i]
				if v != want {
					fail("scan kind %d SCANMSK %d: pixel (%d, %d) %08x, want %08x", kind, m, i % 64, i / 64, v, want)
					break
				}
			}
		}
	}
	gs.gs_write(0x22, 0)
}

// scan_trials' sprite blended with ALPHA 0xff: RGB 0, and the source's
// alpha, on every pixel; with blending off, its colour.
@(private = "file")
blend_threes :: proc() {
	for h in core.snap_hooks {h.load(0)}
	gs.gs_write(0x4c, SCAN_FBP | 1 << 16) // FRAME: width 64, CT32
	gs.gs_write(0x4e, 1 << 32) // ZBUF: masked
	gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR 0..63
	gs.gs_write(0x47, 1 << 16 | 1 << 17) // TEST: Z ALWAYS
	gs.gs_write(0x1a, 1) // PRMODECONT: PRIM's attributes
	gs.gs_write(0x46, 1) // COLCLAMP
	gs.gs_write(0x42, 0xff | 0x80 << 32) // ALPHA
	got: [64 * 64]u32
	for prim in ([2]u64{6, 6 | 1 << 6}) {
		for &v in gs.vram[SCAN_FBP * 2048:][:2 * 2048] {v = u32(rnd())}
		scan_draw(prim)
		scan_grid(&got)
		want := u32(0x80000000 | (prim + 1) * 0x203040) & (prim == 6 ? 0xffffffff : 0xff000000)
		for v, i in got {
			if v != want {
				fail("ALPHA 0xff, PRIM %x: pixel (%d, %d) %08x, want %08x", prim, i % 64, i / 64, v, want)
				break
			}
		}
	}
}

// A 64x8 DECAL sprite over a CT32 frame of the bound 64x64 PSMCT32
// texture, nearest, repeat: pixel (x, y) reads texel ((u0 + x) mod 64,
// v0 + y), its spans crossing a tile every 16 pixels. PRIM and vertices
// only, so the context stays decoded.
@(private = "file")
tile_draw :: proc(u0, v0: u64) {
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: sprite, TME, FST
	gs.gs_write(0x03, u0 << 4 | v0 << 20) // UV
	gs.gs_write(0x05, 0) // XYZ2
	gs.gs_write(0x03, (u0 + 64) << 4 | (v0 + 8) << 20)
	gs.gs_write(0x05, (64 << 4) | (8 << 4) << 16)
}

@(private = "file")
tile_check :: proc(step: string, tex: ^[64 * 64]u32, u0, v0: u32) {
	for y in u32(0) ..< 8 {
		for x in u32(0) ..< 64 {
			got, want := gs.read_raw(0, TILE_FBP * 32, 1, x, y), tex[(v0 + y) * 64 + (u0 + x) % 64]
			if got != want {
				fail("tile trial %s: pixel (%d, %d) %08x, texel %08x", step, x, y, got, want)
				return
			}
		}
	}
}

// Sprites whose texels the texture cache keeps tile by tile, each drawn
// to start in the tile the one before ended in (tile_draw), after what
// changes that tile: a chunk of a transfer already under way, which writes
// no register (tc_write_rect alone), and TEX0 moved to texture B at the
// same texel coordinates (a new context, tc_ctx alone). Each pixel is the
// texel fetch reads now.
@(private = "file")
tile_trials :: proc() {
	TA, TB :: 0, 64 * 32 // texture blocks: pages 0 and 64
	for h in core.snap_hooks {h.load(0)}
	a, b: [64 * 64]u32
	for &w in a {w = u32(rnd())}
	for &w in b {w = u32(rnd())}
	words :: proc(t: ^[64 * 64]u32, y0, y1: int) -> []u8 {
		return ([^]u8)(&t[y0 * 64])[:(y1 - y0) * 64 * 4]
	}
	upload_start(TB, 1, 64, 64)
	gs.transfer(words(&b, 0, 64))
	upload_start(TA, 1, 64, 64)
	gs.transfer(words(&a, 0, 64))
	setup :: proc(tbp: u64) {
		gs.gs_write(0x4c, TILE_FBP | 1 << 16) // FRAME: width 64, CT32
		gs.gs_write(0x4e, 1 << 32) // ZBUF: masked
		gs.gs_write(0x40, 63 << 16 | 63 << 48) // SCISSOR 0..63
		gs.gs_write(0x47, 1 << 16 | 1 << 17) // TEST: Z ALWAYS
		gs.gs_write(0x49, 0) // PABE off
		gs.gs_write(0x4a, 0) // FBA_1 off: the random trials before leave it set
		gs.gs_write(0x18, 0) // XYZOFFSET
		gs.gs_write(0x08, 0) // CLAMP: repeat
		gs.gs_write(0x14, 0) // TEX1: nearest
		gs.gs_write(0x06, tbp | 1 << 14 | 6 << 26 | 6 << 30 | 1 << 34 | 1 << 35) // TEX0: 64x64 CT32, TCC, DECAL
	}
	setup(TA)
	tile_draw(0, 0) // ends in tile (3, 0)
	tile_check("texture A", &a, 0, 0)
	// Rows 0..15 of A anew, in two chunks, a draw after each.
	for &w in a[:16 * 64] {w = u32(rnd())}
	upload_start(TA, 1, 64, 16)
	gs.transfer(words(&a, 0, 8))
	tile_draw(48, 0) // ends in tile (2, 0)
	tile_check("A rows 0..7 anew", &a, 48, 0)
	gs.transfer(words(&a, 8, 16))
	tile_draw(32, 8) // ends in tile (1, 0)
	tile_check("A rows 8..15 anew, mid-transfer", &a, 32, 8)
	setup(TB)
	tile_draw(16, 0)
	tile_check("texture B", &b, 16, 0)
}

// gs_pixel write <dir>: one trial of each PX_FAST row, 40 random contexts and
// four trials of each fold class as .gss files (docs/gs-stream.md).
@(private = "file")
write_cases :: proc(dir: string) -> ! {
	// Random memory that packs well: 4096 words over and over, one in 61
	// its own.
	for &v, i in gs.vram {
		v = i < 4096 ? u32(rnd()) : gs.vram[i & 4095]
		if i >= 4096 && i % 61 == 0 {v = u32(rnd())}
	}
	before = gs.vram
	ok := true
	one :: proc(dir, name: string, ok: ^bool) {
		gs.vram = before
		for h in core.snap_hooks {h.load(0)}
		gs.gss_case_begin()
		for w in writes {gs.gs_write(w.reg, w.v)}
		ok^ = gs.gss_case_end(dir, name) && ok^
	}
	for i in 0 ..< len(gs.PX_FAST) + 40 {
		build(i < len(gs.PX_FAST) ? i : -1)
		one(dir, fmt.tprintf("pixel %d", i), &ok)
	}
	for cls in Fold_Class {
		for i in 0 ..< 4 {
			build(-1, cls)
			one(dir, fmt.tprintf("pixel %v %d", cls, i), &ok)
		}
	}
	os.exit(ok ? 0 : 1)
}

main :: proc() {
	gs.state.write = gs.write
	gs.state.transfer = gs.transfer
	gs.gs_snap()
	for &v in gs.vram {v = u32(rnd())}

	if len(os.args) == 3 && os.args[1] == "write" {write_cases(os.args[2])}

	FAST :: len(gs.PX_FAST)
	TRIALS :: FAST * 150 // over 100 for each PX_FAST row
	// Per PX_FAST index, then random contexts. A trial's pixels are the
	// words its fast run changed; all of local memory is compared.
	trials, pixels: [FAST + 1]int
	random_fast := 0
	for i in 0 ..< TRIALS {
		fi := i % 4 == 3 ? -1 : (i / 4 * 3 + i % 4) % FAST // 3 in 4 fast
		build(fi)
		before = gs.vram

		gs.probe_generic(false)
		replay()
		got := gs.probe_fast()
		after_fast = gs.vram
		if fi >= 0 && got != fi {fail("trial %d: context of PX_FAST[%d] took proc %d", i, fi, got)}
		if fi < 0 && got >= 0 {random_fast += 1}
		changed := changed_words(&after_fast, &before)
		slot := fi >= 0 ? fi : FAST
		trials[slot] += 1
		pixels[slot] += changed

		gs.vram = before
		gs.probe_generic(true)
		replay()
		if gs.probe_fast() != -1 {fail("trial %d: generic run took a fast proc", i)}
		if !same(after_fast[:], gs.vram[:]) {
			for v, j in after_fast {
				if v != gs.vram[j] {
					fail("trial %d (PX_FAST %d): word %x fast %08x generic %08x", i, fi, j, v, gs.vram[j])
					break
				}
			}
		}
		if failed > 8 {break}
	}
	gs.probe_generic(false)
	tile_trials()
	fold_trials()
	scan_trials()
	blend_threes()

	total := 0
	for k in 0 ..= FAST {
		name := k < FAST ? fmt.tprintf("PX_FAST[%d]", k) : "random"
		fmt.printfln("%-11s trials %4d  pixels compared %8d", name, trials[k], pixels[k])
		total += pixels[k]
		if k < FAST && trials[k] < 100 {fail("%s: only %d trials", name, trials[k])}
		if trials[k] == 0 || pixels[k] == 0 {fail("%s: no pixels drawn", name)}
	}
	fmt.printfln("random contexts on a fast proc: %d; words changed: %d", random_fast, total)
	if total < 1_000_000 {fail("only %d words changed", total)}
	if failed > 0 {
		fmt.eprintfln("gs_pixel: %d failed", failed)
		os.exit(1)
	}
	fmt.println("gs_pixel: ok")
}
