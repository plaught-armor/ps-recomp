// The GS in compute shaders: a consumer of the GS stream (gsstream.odin) in
// this process that draws every word as the software GS does, on any GPU
// with compute shaders. It is web/gs-gpu.js in Odin, with the same shaders
// (shaders/gsc); how it works is told there. In short:
//
// - Primitives gather in a batch, across state changes, while none reads or
//   writes a word another of the batch writes other than at its own pixel
//   (fits, word_fits). A batch is one dispatch.
// - The CPU bins a batch to 8x8 tiles, each a workgroup that loads its
//   pixels, runs its primitives in order and stores the pixels once.
// - Of a triangle the CPU looks at its box and tiles alone; its edges, area
//   and depth are made on the GPU ahead of the frame.
// - Uploads that miss the open batch's pages run ahead of it.
// - What samples or overlaps its own words is cut into steps of pixels that
//   do not wait for each other (feedback, ordered).
//
// This file is the CPU's half and knows no graphics API: it fills an arena
// of u32 words, a list of uniforms and a list of commands, and hands them
// over at gsc_submit (gsc_vulkan.odin).
package ps2_gs

import "core:fmt"
import "core:math"
import "core:mem"

GSC_ARENA :: 1 << 21 // words: a submission's records, at most
@(private = "file")
SLACK :: 1 << 17 + 2 * ORDER_PIXELS // room a primitive and a flush can take
@(private = "file")
ORDER_PIXELS :: 1 << 17 // pixels `ordered` schedules at once, two words each
GSC_UNIFORMS :: 4096 // dispatches a submission, at most, but its triangles' setup
GSC_UNIFORM_WORDS :: 64 // 256 bytes, the most a device may align them to
GSC_PICS :: 4 // pictures kept, each DISP_W x DISP_H words
@(private = "file")
TARGETS :: 8
@(private = "file")
SERIAL_PIXELS :: 1 << 14 // a serial dispatch draws at most, so none runs long
@(private = "file")
WORD_PIXELS :: 4096 // the largest sprite whose texels are followed one by one
@(private = "file")
Z_NONE :: 4

// A primitive's head, as the shader reads it.
@(private = "file")
P_TRI :: 1
@(private = "file")
P_SPRITE :: 2
@(private = "file")
P_FLAT :: 4
@(private = "file")
P_Z0 :: 8
@(private = "file")
P_LATE :: 16
@(private = "file")
P_COVER :: 32
@(private = "file")
P_ZEXACT :: 64
// What a triangle's setup needs of its state, beside them.
@(private = "file")
P_SWAP :: 128
@(private = "file")
P_USESZ :: 256
@(private = "file")
P_GOURAUD :: 512
@(private = "file")
P_ST :: 1024
@(private = "file")
P_UV :: 2048
@(private = "file")
P_FOG :: 4096
// Triangles are numbered from TRI_BASE, the place / 4 a record of the arena
// never has. The CPU writes a triangle's head: flags, state, box, CLUT and
// where its vertices are; gs-gpu-setup.wgsl makes the rest, TRI_WORDS.
@(private = "file")
TRI_BASE :: 1 << 19
#assert(GSC_ARENA / 4 <= TRI_BASE)
GSC_TRIS :: 1 << 16 // a submission
GSC_HEAD_WORDS :: 8
TRI_WORDS :: 48
@(private = "file")
SPRITE_WORDS :: 20
@(private = "file")
POINT_WORDS :: 12

// The bits of a 32-bit word a format holds: the low 24, the high 8.
@(private = "file")
LOW :: 1
@(private = "file")
HIGH :: 2

// STATE word 0's flags.
@(private = "file")
F_IIP :: 1 << 0
@(private = "file")
F_TME :: 1 << 1
@(private = "file")
F_FGE :: 1 << 2
@(private = "file")
F_FST :: 1 << 4
@(private = "file")
F_BILINEAR :: 1 << 17
@(private = "file")
F_FLAT :: 1 << 18

@(private)
Gsc_Pipe :: enum u8 {
	Raster, // the batch's own: Gsc_Key
	Serial,
	Ordered,
	Upload,
	Copy,
	Scanout,
	Pages, // no dispatch: pages to the snapshot, runs[x:][:y]
}

// What a batch's pipeline may have compiled in: the fields' values, the bits
// its states disagree on, and flags (Gsc_Flag's).
@(private)
Gsc_Key :: struct {
	a, b, da, db, flags: u32,
}

@(private)
Gsc_Cmd :: struct {
	pipe:    Gsc_Pipe,
	x, y:    u32, // workgroups
	uniform: u32, // the uniforms' index
	key:     Gsc_Key,
}

// A STATE slot: the producer's words with the packed fields in words 62 and
// 63, and what the batching asks of it.
@(private = "file")
State :: struct {
	s:       [64]u32,
	version: u32, // of the slot: what tells a kept copy of it
	epoch:   u32, // the submission whose arena holds it, at `at`
	at:      u32,
	batch:   u32, // the batch its texture is registered in
	a, b:    u32,
	uses_z, z_write, odd, tme, need_f, fine, indexed, fst: bool,
	fchan, zchan, tchan: u8,
	how:     u32, // P_LATE and P_COVER
	setup:   u32, // the flags of a triangle
	fbytes:  u8, // of a pixel's word, those a frame write changes
	levels:  u32,
	set:     ^Tex_Set, // nil until asked for
}

@(private = "file")
Clut :: struct {
	w:         [512]u32,
	epoch, at: u32,
}

// The blocks a texture can be sampled from, a word of blocks a page.
@(private = "file")
Tex_Set :: struct {
	pages: []u16,
	bits:  []u32,
}

@(private = "file")
Tex_Key :: [24]u32

@(private = "file")
Target :: struct {
	fbp, fbw: u32,
	zbp:      i32, // -1 none yet
}

@(private = "file")
Serial :: struct {
	p:     u32,
	state: u32, // in Gsc.kept
	kind:  Kind,
	known: bool, // the CPU can tell which words its pixels touch
	box:   Box,
}

// What `ordered` keeps between primitives.
@(private = "file")
Order :: struct {
	wrote, read: [VRAM_WORDS]u32, // a word's last step to do so: 12 bits, the run above
	run:         u32,
	prim, at:    [ORDER_PIXELS]u32,
	step:        [ORDER_PIXELS]u16,
	count:       [4098]u32,
	pages:       [PAGES]u32,
}

@(private = "file")
Box :: struct {
	x0, y0, x1, y1: i32,
}

@(private = "file")
Kind :: enum u8 {
	Point,
	Sprite,
	Tri,
}

@(private = "file")
Conflict :: enum u8 {
	None,
	Pages,
	Texture,
}

Gsc_Stats :: struct {
	batches, prims, pairs, dispatches, serial, ordered, steps, snaps, uploads, submits: u64,
}

Gsc :: struct {
	// Each record of a submission: written whole at submit.
	words:       []u32,
	at:          u32,
	epoch:       u32, // from 1
	uniforms:    []u32,
	n_uniform:   u32,
	heads:       []u32, // of the submission's triangles
	n_tri:       u32,
	tri_sent:    u32, // of them, set up by an earlier send
	cmds:        [dynamic]Gsc_Cmd,
	runs:        [dynamic][2]u32, // page, pages
	soft:        bool, // the device's f32 is not to be trusted
	states:      [GSS_STATES]State,
	cluts:       [GSS_CLUTS]Clut,

	// The open batch.
	batch:       u32, // its number, from 1
	page_id:     [PAGES]u32, // who draws in a page
	page_w:      [PAGES]u8, // channels written
	read_bits:   [PAGES]u32, // blocks sampled, a word a page
	read_chan:   [PAGES]u8,
	fine_bits:   [PAGES]u32,
	targets:     [TARGETS]Target,
	n_targets:   int,
	t:           u32, // the target the last primitive fits in
	n_prims:     int,
	sx, sy:      u32, // a tile's size, log2: 8x8, or 16x8 with a 16-bit buffer
	pairs:       [dynamic][2]u32, // tile (target, y, x), list entry
	tile_count:  []u32,
	tiles_used:  []u32,
	a, b, da, db: u32,
	fclass, zclass: i32,
	need_f, need_z, big, tri, snap, wordy: bool,
	conflict:    Conflict,
	// The last primitive that fit: one of the same state within its pages
	// fits as it did.
	last:        ^State,
	last_batch:  u32,
	last_box:    Box, // in pages of 64 x 32 pixels

	uploads:     [dynamic]u32, // the arena offsets of blocks to store ahead of it
	groups:      [dynamic]u32,
	upload_bits: [PAGES]u32,
	serials:     [dynamic]Serial,
	kept:        [dynamic]State, // the states of serials as they were
	serial_px:   i32,
	order:       ^Order, // nil until something needs it
	versions:    u32,

	// For gsc_word_fits: the batch that last wrote each word << 4 | the bytes.
	stamps:      []u32,
	us, vs:      [3 * 2048]i32,

	tex_sets:    map[Tex_Key]^Tex_Set,

	pic:         u32, // which picture the last SCANOUT filled
	pic_size:    [GSC_PICS][2]u32, // {0, 0}: the display was off
	frames:      u64, // FRAME records submitted
	stats:       Gsc_Stats,
	unknown:     bool,
	lost:        bool, // the device is: nothing more is drawn

	// The device's half. submit runs cmds in order and leaves the rest to
	// gsc_submit; readback brings the pages of a bitmap into shadow.
	submit:      proc(g: ^Gsc),
	readback:    proc(g: ^Gsc, pages: [^]u32, shadow: []u32),
	shadow:      []u32, // the producer's copy of local memory
}

// ------------------------------------------------------------------ tables

// A format's blocks: a block's size and a page's in pixels, log2; half: a
// page takes two of the buffer width's units; and each block's number in its
// page by its place there, row by row.
@(private = "file")
Layout :: struct {
	bx, by, px, py, half: u8,
	ok:                   bool,
	num:                  [32]u8,
}

// By format, 6 bits.
@(private = "file")
layouts: [64]Layout

// Where each pixel of a format's page lies in it, for the word tracking.
@(private = "file")
Places :: struct {
	word:         []u16,
	bytes:        []u8,
	px, py, half: u32,
}

@(private = "file")
places: [64]^Places

@(private = "file")
channels :: proc(psm: u32) -> u8 {
	switch psm {
	case PSMT8H, PSMT4HL, PSMT4HH: return HIGH
	case PSMCT24, PSMZ24: return LOW
	}
	return LOW | HIGH
}

@(private = "file")
FORMATS := [?]u32{PSMCT32, PSMCT24, PSMCT16, PSMCT16S, PSMT8, PSMT4, PSMT8H, PSMT4HL, PSMT4HH, PSMZ32, PSMZ24, PSMZ16, PSMZ16S}

// The word of a pixel, by the swizzles of mem.odin.
@(private = "file")
word_of :: proc(psm, bw, x, y: u32) -> (w: u32, unit: u32, up: u32) {
	switch psm {
	case PSMCT16, PSMCT16S, PSMZ16, PSMZ16S:
		a := addr16(psm, 0, bw, x, y)
		return a >> 1, a, 1
	case PSMT8:
		a := addr8(0, bw, x, y)
		return a >> 2, a, 2
	case PSMT4:
		a := addr4(0, bw, x, y)
		return a >> 3, a, 3
	case PSMZ32, PSMZ24: return addr32(psm, 0, bw, x, y), 0, 0
	}
	return addr32(PSMCT32, 0, bw, x, y), 0, 0
}

@(private = "file")
tables_init :: proc() {
	if layouts[0].ok {return}
	for psm in FORMATS {
		l := &layouts[psm]
		switch psm {
		case PSMCT16, PSMCT16S, PSMZ16, PSMZ16S: l^ = {bx = 4, by = 3, px = 6, py = 6}
		case PSMT8: l^ = {bx = 4, by = 4, px = 7, py = 6, half = 1}
		case PSMT4: l^ = {bx = 5, by = 4, px = 7, py = 7, half = 1}
		case: l^ = {bx = 3, by = 3, px = 6, py = 5}
		}
		l.ok = true
		wide := u32(1) << (l.px - l.bx)
		for i in u32(0) ..< 32 {
			w, _, _ := word_of(psm, 1 << l.half, (i % wide) << l.bx, (i / wide) << l.by)
			l.num[i] = u8(w >> 6)
		}
	}
}

@(private = "file")
places_of :: proc(psm: u32) -> ^Places {
	if places[psm] != nil {return places[psm]}
	l := &layouts[psm]
	t := new(Places)
	t.px, t.py, t.half = u32(l.px), u32(l.py), u32(l.half)
	w, h := u32(1) << l.px, u32(1) << l.py
	t.word, t.bytes = make([]u16, w * h), make([]u8, w * h)
	for y in 0 ..< h {
		for x in 0 ..< w {
			at, unit, up := word_of(psm, 1 << l.half, x, y)
			k := y << l.px | x
			t.word[k] = u16(at)
			switch {
			case channels(psm) == HIGH: t.bytes[k] = 8
			case up == 0: t.bytes[k] = channels(psm) == LOW ? 7 : 15
			case up == 1: t.bytes[k] = 3 << ((unit & 1) * 2)
			case up == 2: t.bytes[k] = 1 << (unit & 3)
			case: t.bytes[k] = 1 << ((unit & 7) >> 1)
			}
		}
	}
	places[psm] = t
	return t
}

// Sets the bits of the blocks holding pixels x0..x1, y0..y1 inclusive of a
// buffer. Blocks past local memory's end wrap.
@(private = "file")
rect_blocks :: proc(out: ^[PAGES]u32, psm, bp, bw: u32, x0, y0, x1, y1: i32) #no_bounds_check {
	l := &layouts[psm & 63]
	if psm > 63 || !l.ok || x1 < x0 || y1 < y0 {return}
	kx, ky := l.px - l.bx, l.py - l.by
	cx, cy := u32(1) << kx - 1, u32(1) << ky - 1
	w := bw >> l.half
	for y := u32(y0) >> l.by; y <= u32(y1) >> l.by; y += 1 {
		row := bp + (y >> ky) * w * 32
		for x := u32(x0) >> l.bx; x <= u32(x1) >> l.bx; x += 1 {
			b := (row + (x >> kx) * 32 + u32(l.num[(y & cy) << kx | x & cx])) & 16383
			out[b >> 5] |= 1 << (b & 31)
		}
	}
}

// ------------------------------------------------------------------- state

@(private = "file")
state_set :: proc(st: ^State, w: []u32, version: u32) #no_bounds_check {
	mem.copy_non_overlapping(&st.s, raw_data(w), 64 * 4)
	s := &st.s
	st.epoch, st.batch, st.set = 0, 0, nil
	st.version = version
	f := s[0]
	fc: u32
	switch s[3] {
	case PSMCT32: fc = 0
	case PSMCT24: fc = 1
	case PSMCT16: fc = 2
	case PSMCT16S: fc = 3
	case PSMZ32: fc = 4
	case PSMZ24: fc = 5
	case PSMZ16: fc = 6
	case PSMZ16S: fc = 7
	case: fc = 8
	}
	fb24 := fc == 1 || fc == 5
	zte := f & 256 != 0
	ztst := zte && s[15] >= 2 ? s[15] - 1 : 0
	zwr := zte && f & (1 << 15) != 0
	st.uses_z = ztst != 0 || zwr
	zc := u32(Z_NONE)
	if st.uses_z {
		switch s[7] {
		case PSMZ32: zc = 0
		case PSMZ24: zc = 1
		case PSMZ16: zc = 2
		case PSMZ16S: zc = 3
		}
	}
	st.z_write = zwr && zc != Z_NONE
	st.odd = fc == 8 || (st.uses_z && zc == Z_NONE) || s[1] & 31 != 0 || s[6] & 31 != 0
	if fc == 8 {fc = 2}
	fmsk := fb24 ? s[5] & 0xffffff : fc & 2 != 0 ? s[5] & 0xffff : s[5]
	ate := f & 32 != 0 && s[12] != 1
	ba, bb, bc, bd := min(s[16], 2), min(s[17], 2), min(s[18], 2), min(s[19], 2)
	abe := f & 8 != 0 && !(ba == bb && bd == 0) // else Cs as it is
	v: [Gsc_Field]u32
	v[.FPSM], v[.ZPSM], v[.ZTST], v[.ZWR] = fc, zc, ztst, u32(zwr)
	if ate {v[.ATE], v[.ATST], v[.AFAIL] = 1, s[12], s[14]}
	if f & 64 != 0 {v[.DATE], v[.DATM] = 1, f >> 7 & 1}
	if abe {
		v[.ABE], v[.PABE] = 1, f >> 10 & 1
		v[.BA], v[.BB], v[.BC], v[.BD] = ba, bb, bc, bd
	}
	v[.FBA] = u32(f & (1 << 11) != 0 && !fb24)
	v[.CLAMP] = u32(!abe || f & (1 << 12) != 0)
	v[.FMSK] = u32(fmsk != 0)
	v[.FGE] = f >> 2 & 1
	v[.SCAN] = s[21] >= 2 ? s[21] : 0
	st.tme = f & F_TME != 0
	st.fst = f & F_FST != 0
	st.need_f = fb24 || fmsk != 0 || f & (1 << 13) != 0
	// Whether a pixel is drawn is known without its colour, and whether that
	// then hides all under it: gs-gpu-raster.wgsl's `pend`.
	st.how = v[.ATE] != 0 || v[.DATE] != 0 ? 0 : P_LATE | (abe || fmsk != 0 ? 0 : P_COVER)
	st.setup = P_TRI | st.how | (st.uses_z ? P_USESZ : 0) | (f & F_IIP != 0 ? P_GOURAUD : 0) | (f & F_FGE != 0 ? P_FOG : 0) | (!st.tme ? 0 : st.fst ? P_UV : P_ST)
	switch {
	case fb24: st.fchan = LOW
	case fc == 0 || fc == 4: st.fchan = (s[5] >> 24 != 0xff ? HIGH : 0) | (s[5] & 0xffffff != 0xffffff ? LOW : 0)
	case: st.fchan = LOW | HIGH
	}
	st.zchan = !st.z_write ? 0 : zc == 1 ? LOW : LOW | HIGH
	st.fine = st.tme && s[61] != 0
	st.fbytes = 15
	if fc & 2 == 0 {
		st.fbytes = 0
		for i in u32(0) ..< 4 {if s[5] >> (8 * i) & 255 != 255 {st.fbytes |= 1 << i}}
		if fb24 {st.fbytes &= 7}
	}
	if st.tme {
		tc := u32(9)
		switch s[24] {
		case PSMCT32: tc = 0
		case PSMCT24: tc = 1
		case PSMCT16: tc = 2
		case PSMCT16S: tc = 3
		case PSMT8: tc = 4
		case PSMT4: tc = 5
		case PSMT8H: tc = 6
		case PSMT4HL: tc = 7
		case PSMT4HH: tc = 8
		}
		c16 := tc >= 4 && s[28] != 0
		flat := f & F_FLAT != 0
		st.indexed = tc >= 4
		st.levels = flat || s[39] < 2 || s[39] > 5 ? 0 : min(s[38], 6)
		st.tchan = channels(s[24])
		v[.TME], v[.TPSM], v[.TFX], v[.TCC], v[.CPSM] = 1, tc, s[27], f >> 16 & 1, u32(c16)
		v[.AEM] = u32(f & (1 << 19) != 0 && (c16 || (tc >= 1 && tc <= 3)))
		v[.WMS], v[.WMT], v[.FST], v[.FLAT], v[.BILINEAR] = s[30], s[31], u32(st.fst), u32(flat), f >> 17 & 1
		if !flat {v[.MMIN], v[.LCM] = s[39], f >> 20 & 1}
	}
	w: [2]u32
	for n, k in v {w[gsc_fields[k][0]] |= n << gsc_fields[k][1]}
	s[62], s[63] = w[0], w[1]
	st.a, st.b = w[0], w[1]
}

@(private = "file")
state_at :: #force_inline proc(g: ^Gsc, st: ^State) -> u32 #no_bounds_check {
	if st.epoch != g.epoch {
		st.epoch, st.at = g.epoch, g.at
		mem.copy_non_overlapping(&g.words[g.at], &st.s, 64 * 4)
		g.at += 64
	}
	return st.at
}

@(private = "file")
clut_at :: #force_inline proc(g: ^Gsc, c: ^Clut) -> u32 #no_bounds_check {
	if c.epoch != g.epoch {
		c.epoch, c.at = g.epoch, g.at
		mem.copy_non_overlapping(&g.words[g.at], &c.w, 512 * 4)
		g.at += 512
	}
	return c.at
}

// --------------------------------------------------------------- recording

gsc_make :: proc() -> ^Gsc {
	tables_init()
	g := new(Gsc)
	g.words = make([]u32, GSC_ARENA)
	g.uniforms = make([]u32, (GSC_UNIFORMS + 1) * GSC_UNIFORM_WORDS)
	g.heads = make([]u32, GSC_TRIS * GSC_HEAD_WORDS)
	g.tile_count = make([]u32, TARGETS << 16)
	g.tiles_used = make([]u32, TARGETS << 16)
	g.stamps = make([]u32, VRAM_WORDS)
	g.cmds.allocator, g.runs.allocator, g.pairs.allocator = context.allocator, context.allocator, context.allocator
	g.uploads.allocator, g.groups.allocator, g.serials.allocator = context.allocator, context.allocator, context.allocator
	g.kept.allocator = context.allocator
	g.tex_sets.allocator = context.allocator
	g.epoch = 1
	batch_reset(g)
	return g
}

gsc_free :: proc(g: ^Gsc) {
	delete(g.words)
	delete(g.uniforms)
	delete(g.heads)
	delete(g.tile_count)
	delete(g.tiles_used)
	delete(g.stamps)
	delete(g.cmds)
	delete(g.runs)
	delete(g.pairs)
	delete(g.uploads)
	delete(g.groups)
	delete(g.serials)
	delete(g.kept)
	if g.order != nil {free(g.order)}
	tex_sets_drop(g)
	delete(g.tex_sets)
	free(g)
}

// Records a dispatch and returns its uniforms, words 0..7 of them set: U's
// first, count, zero, y0, y1, a, b, c. v follows at 8.
@(private)
gsc_dispatch :: proc(g: ^Gsc, pipe: Gsc_Pipe, x, y, first, count: u32, a: u32 = 0, b: u32 = 0, y0: u32 = 0, y1: u32 = 0, key: Gsc_Key = {}) -> [^]u32 #no_bounds_check {
	if g.n_uniform == GSC_UNIFORMS {send(g)}
	u := raw_data(g.uniforms[g.n_uniform * GSC_UNIFORM_WORDS:])
	u[0], u[1], u[2], u[3], u[4], u[5], u[6], u[7] = first, count, 0, y0, y1, a, b, 0
	append(&g.cmds, Gsc_Cmd{pipe, x, y, g.n_uniform, key})
	g.n_uniform += 1
	g.stats.dispatches += 1
	return u
}

// Sends everything recorded to the GPU.
gsc_submit :: proc(g: ^Gsc) {
	flush(g)
	send(g)
	g.at, g.n_tri, g.tri_sent = 0, 0, 0
	g.epoch += 1
	if g.epoch == 0 { // 0 marks a state in no arena
		g.epoch = 1
		for &s in g.states {s.epoch = 0}
		for &c in g.cluts {c.epoch = 0}
	}
}

// The same, but the arena's records stay for what follows.
@(private = "file")
send :: proc(g: ^Gsc) {
	if len(g.cmds) > 0 {
		if n := g.n_tri - g.tri_sent; n > 0 { // the setup's uniforms: words 0 and 1 of the last
			u := g.uniforms[g.n_uniform * GSC_UNIFORM_WORDS:]
			u[0], u[1] = g.tri_sent, n
			g.n_uniform += 1
			g.stats.dispatches += 1
		}
		g.submit(g)
		g.tri_sent = g.n_tri
		g.stats.submits += 1
	}
	clear(&g.cmds)
	clear(&g.runs)
	g.n_uniform = 0
}

// The room one more primitive or record needs, plus the lists of a flush.
@(private = "file")
room :: #force_inline proc(g: ^Gsc, words: u32) {
	align(g)
	if g.at + u32(len(g.pairs)) * 5 + u32(len(g.uploads)) + words + SLACK > GSC_ARENA || g.n_uniform > GSC_UNIFORMS - 256 || g.n_tri > GSC_TRIS - 64 {gsc_submit(g)}
}

// Records are read four words at a time.
@(private = "file")
align :: #force_inline proc(g: ^Gsc) {g.at = (g.at + 3) &~ 3}

@(private = "file")
batch_reset :: proc(g: ^Gsc) {
	g.batch += 1
	if g.batch >= 1 << 28 { // the stamps' room for it
		g.batch = 1
		mem.zero_slice(g.stamps)
		for &s in g.states {s.batch = 0}
	}
	g.page_id, g.page_w, g.read_bits, g.read_chan = 0, 0, 0, 0
	g.n_targets, g.n_prims = 0, 0
	clear(&g.pairs)
	g.a, g.b, g.da, g.db = 0, 0, 0, 0
	g.fclass, g.zclass = -1, -1
	g.need_f, g.need_z, g.big, g.tri, g.snap, g.wordy = false, false, false, false, false, false
	g.last = nil
}

// What goes ahead of the open batch: its uploads, then the serial list.
@(private = "file")
flush_before :: proc(g: ^Gsc) #no_bounds_check {
	if len(g.uploads) > 0 {
		append(&g.groups, u32(len(g.uploads)))
		from := u32(0)
		for to in g.groups {
			if to > from {
				n := to - from
				mem.copy_non_overlapping(&g.words[g.at], &g.uploads[from], int(n) * 4)
				gsc_dispatch(g, .Upload, n, 1, g.at, n)
				g.at += n
			}
			from = to
		}
		clear(&g.uploads)
		clear(&g.groups)
		g.upload_bits = 0
	}
	align(g)
	if len(g.serials) > 0 {flush_serial(g)}
}

// Ends the open batch: what goes ahead of it, then its primitives, each
// tile's in their order.
@(private = "file")
flush :: proc(g: ^Gsc) #no_bounds_check {
	flush_before(g)
	if g.n_prims == 0 {return}
	w, count, used, pairs := raw_data(g.words), raw_data(g.tile_count), raw_data(g.tiles_used), g.pairs[:]
	n := u32(0)
	for p in pairs {
		if count[p[0]] == 0 {
			used[n] = p[0]
			n += 1
		}
		count[p[0]] += 1
	}
	first := g.at
	list := first + n * 4
	for t, i in used[:n] {
		r := w[first + u32(i) * 4:]
		tg := &g.targets[t >> 16]
		c := count[t]
		r[0] = t & 255 | (t >> 8 & 255) << 16
		r[1] = list
		r[2] = c
		r[3] = tg.fbp >> 5 | u32(max(tg.zbp, 0)) >> 5 << 9 | tg.fbw << 18
		count[t] = list // where its next primitive goes
		list += c
	}
	for p in pairs {
		c := &count[p[0]]
		w[c^] = p[1]
		c^ += 1
	}
	for t in used[:n] {count[t] = 0}
	g.at = list
	align(g)
	if n == 0 { // triangles between the pixels
		batch_reset(g)
		return
	}
	if g.wordy {
		g.snap = true
		snap_pages(g, &g.read_bits)
	}
	if g.snap {g.need_f = true} // for the pixel's own word
	zc := g.zclass < 0 ? Z_NONE : u32(g.zclass)
	zs := gsc_fields[.ZPSM][1]
	a := g.a &~ (7 << zs) | zc << zs
	fl :: proc(f: Gsc_Flag, on: bool) -> u32 {return u32(on) << u32(f)}
	da := g.da &~ 0x3f
	key := Gsc_Key {
		a &~ da, g.b &~ g.db, da, g.db,
		fl(.SOFT, g.soft) | fl(.BIGTRI, g.big) | fl(.HAS_TRI, g.tri) | fl(.SNAP, g.snap) | fl(.NEEDF, g.need_f) | fl(.NEEDZ, g.need_z) | fl(.WIDE, g.sx == 4),
	}
	for i := u32(0); i < n; i += 65535 {
		gsc_dispatch(g, .Raster, min(n - i, 65535), 1, first + 4 * i, n, a, u32(g.need_f) | u32(g.need_z) << 1, key = key)
	}
	g.stats.batches += 1
	g.stats.prims += u64(g.n_prims)
	g.stats.pairs += u64(len(pairs))
	batch_reset(g)
}

// Draws the listed primitives, whose pixels may reach each other's words, as
// if one pixel after another: `ordered` where the CPU can tell which words
// each pixel touches, else one invocation.
@(private = "file")
flush_serial :: proc(g: ^Gsc) {
	l := g.serials[:]
	for i := 0; i < len(l); {
		n := i
		for n < len(l) && l[n].known {n += 1}
		if n > i {ordered(g, l[i:n])}
		for i = n; i < len(l) && !l[i].known; i += 1 {serially(g, &l[i])}
	}
	clear(&g.serials)
	clear(&g.kept)
	g.serial_px = 0
}

@(private = "file")
serially :: proc(g: ^Gsc, s: ^Serial) {
	first := g.at
	g.words[first] = s.p
	g.at += 4
	b := s.box
	g.stats.serial += u64((b.x1 - b.x0 + 1) * (b.y1 - b.y0 + 1))
	rows := max(1, SERIAL_PIXELS / (b.x1 - b.x0 + 1))
	for y := b.y0; y <= b.y1; y += rows {gsc_dispatch(g, .Serial, 1, 1, first, 1, g.kept[s.state].a, 0, u32(y), u32(min(y + rows - 1, b.y1)))}
}

// Draws primitives pixel by pixel in the GS's order, as many pixels at once
// as do not wait for each other. A pixel that touches a word an earlier one
// writes goes in a later step than it; a texel nobody earlier wrote comes
// from a copy of memory made first, so what overwrites it later need not
// wait. Each step is a dispatch over its pixels: gs-gpu-ordered.wgsl.
@(private = "file")
ordered :: proc(g: ^Gsc, list: []Serial) #no_bounds_check {
	if g.order == nil {g.order = new(Order, g.serials.allocator)}
	o := g.order
	Run :: struct {
		n, steps, tag, top, a: u32,
	}
	begin :: proc(o: ^Order, r: ^Run) {
		o.run += 1
		if o.run == 1 << 20 {
			mem.zero(&o.wrote, size_of(o.wrote))
			mem.zero(&o.read, size_of(o.read))
			o.run = 1
		}
		r.tag, r.n, r.steps = o.run << 12, 0, 0
		o.pages = 0
	}
	end :: proc(g: ^Gsc, o: ^Order, r: ^Run) #no_bounds_check {
		n := r.n
		if n == 0 {return}
		if g.at + 2 * n > GSC_ARENA {
			send(g) // the lists after `top` are done with
			g.at = r.top
		}
		snap_pages(g, &o.pages)
		from := &o.count // each step's first pixel, once summed
		mem.zero(from, int(r.steps + 2) * 4)
		for s in o.step[:n] {from[s] += 1}
		sum := u32(0)
		for &c in from[:r.steps + 1] {sum, c = sum + c, sum}
		w := raw_data(g.words[g.at:])
		for s, i in o.step[:n] {
			k := from[s]
			from[s] += 1
			w[2 * k], w[2 * k + 1] = o.prim[i], o.at[i]
		}
		base := g.at
		g.at += 2 * n
		align(g)
		first := u32(0)
		for k in 1 ..= r.steps { // from[k] is now where step k ends
			m := from[k] - first
			gsc_dispatch(g, .Ordered, (m + 63) / 64, 1, base + 2 * first, m, r.a)
			first = from[k]
		}
		g.stats.ordered += u64(n)
		g.stats.steps += u64(r.steps)
	}
	M :: VRAM_WORDS - 1
	r := Run{top = g.at, a = g.kept[list[0].state].a}
	begin(o, &r)
	for &e in list {
		st := &g.kept[e.state]
		s := &st.s
		F := places_of(s[3])
		Z := st.uses_z ? places_of(s[7]) : nil
		T := st.tme ? places_of(s[24]) : nil
		tx := texels_make(g, st, e.p, e.kind)
		scan := s[21] >= 2 ? s[21] - 2 : 2
		for y := u32(e.box.y0); y <= u32(e.box.y1); y += 1 {
			if y & 1 == scan {continue}
			for x := u32(e.box.x0); x <= u32(e.box.x1); x += 1 {
				uv: [4][2]i32
				taps := texels(&tx, x, y, &uv)
				if taps < 0 {continue}
				if r.n == ORDER_PIXELS || r.steps > 4000 {
					end(g, o, &r)
					begin(o, &r)
				}
				tag := r.tag
				place :: #force_inline proc(t: ^Places, bp, bw, x, y: u32) -> u32 #no_bounds_check {
					in_page := (y & (1 << t.py - 1)) << t.px | x & (1 << t.px - 1)
					return (bp * 64 + ((y >> t.py) * bw + x >> t.px) * 2048 + u32(t.word[in_page])) & M
				}
				// Steps are taken as those of this run, 0 for an older mark.
				since :: #force_inline proc(mark, tag: u32) -> u32 {return mark > tag ? mark - tag : 0}
				f := place(F, s[1], s[2], x, y)
				step := max(since(o.wrote[f], tag), since(o.read[f], tag))
				z := u32(0)
				if Z != nil {
					z = place(Z, s[6], s[2], x, y)
					step = max(step, since(o.wrote[z], tag), since(o.read[z], tag))
				}
				live := u32(0)
				at: [4]u32
				for k in 0 ..< taps {
					t := place(T, s[42], s[49] >> T.half, u32(uv[k].x), u32(uv[k].y))
					at[k] = t
					if o.wrote[t] > tag {
						live |= 1 << u32(k)
						step = max(step, o.wrote[t] - tag)
					} else {
						o.pages[t >> 11] = 1
					}
				}
				step += 1
				mark := tag + step
				for k in 0 ..< taps {
					if live >> u32(k) & 1 != 0 && o.read[at[k]] < mark {o.read[at[k]] = mark}
				}
				o.wrote[f] = mark
				if Z != nil {o.wrote[z] = mark}
				r.steps = max(r.steps, step)
				o.prim[r.n], o.at[r.n], o.step[r.n] = e.p, x | y << 11 | live << 22, u16(step)
				r.n += 1
			}
		}
	}
	end(g, o, &r)
}

// Finds the texels the primitive at p samples at a pixel, by the shader's
// arithmetic.
@(private = "file")
Texels :: struct {
	st:    ^State,
	w:     [^]u32,
	kind:  Kind,
	inv:   f64,
	ex, ey, from, k: [3]i64,
}

@(private = "file")
texels_make :: proc(g: ^Gsc, st: ^State, p: u32, kind: Kind) -> (t: Texels) #no_bounds_check {
	w := raw_data(g.words[p:])
	t.st, t.w, t.kind = st, w, kind
	if kind != .Tri {return}
	for i in 0 ..< 3 {
		t.ex[i], t.ey[i] = -i64(i32(w[9 + 2 * i])), i64(i32(w[8 + 2 * i]))
		t.from[i] = i64(i32(w[5 + i]))
		t.k[i] = i64(u64(w[36 + i]) << 32 | u64(w[14 + i]))
	}
	t.inv = math.ldexp(f64(u64(w[17]) << 32 | u64(w[18])), int(i32(w[19])))
	return
}

// How many texels, their coordinates in out in the shader's order; 0 without
// a texture, -1 where the primitive does not draw.
@(private = "file")
texels :: proc(t: ^Texels, x, y: u32, out: ^[4][2]i32) -> int #no_bounds_check {
	st, w := t.st, t.w
	s := &st.s
	f := ([^]f32)(w)
	u, v: f32
	q := f32(1)
	size := [2]f32{f32(s[25]), f32(s[26])}
	switch t.kind {
	case .Tri:
		l: [3]f32
		for i in 0 ..< 3 {
			at := t.ex[i] * i64(x) + t.ey[i] * i64(y)
			if at < t.from[i] {return -1}
			l[i] = f32(f64(at * 16 + t.k[i]) * t.inv)
		}
		if !st.tme {return 0}
		u = f[26] * l[0] + f[28] * l[1] + f[30] * l[2]
		v = f[27] * l[0] + f[29] * l[1] + f[31] * l[2]
		if !st.fst {q = f[32] * l[0] + f[33] * l[1] + f[34] * l[2]}
	case .Point:
		if !st.tme {return 0}
		u, v = f[8], f[9]
		if !st.fst {q = f[10]}
	case .Sprite:
		if !st.tme {return 0}
		u = f[12] + f[13] * ((f32(x) - f[8]) / f[9])
		v = f[14] + f[15] * ((f32(y) - f[10]) / f[11])
		if !st.fst {q = f[16]}
	}
	if !st.fst {
		if q == 0 {q = 1}
		u, v = u / q * size.x, v / q * size.y
	}
	bil := s[0] & F_BILINEAR != 0
	if s[0] & F_FLAT == 0 {
		lod := i32(s[41]) << 19
		if s[0] & (1 << 20) == 0 {
			lod += clamp(i32(127 << 23) - i32(transmute(u32)q & 0x7fffffff), -(16 << 23), 16 << 23) << s[40]
		}
		if lod > 0 {bil = s[39] == 1 || s[39] >= 4}
	}
	if !bil {
		out[0] = {wrap_one(floor_i32(u), s[30], s[25], s[32], s[33]), wrap_one(floor_i32(v), s[31], s[26], s[34], s[35])}
		return 1
	}
	a, b := floor_i32(u - 0.5 + 0.001953125), floor_i32(v - 0.5 + 0.001953125)
	x0, x1 := wrap_one(a, s[30], s[25], s[32], s[33]), wrap_one(a + 1, s[30], s[25], s[32], s[33])
	y0, y1 := wrap_one(b, s[31], s[26], s[34], s[35]), wrap_one(b + 1, s[31], s[26], s[34], s[35])
	out^ = {{x0, y0}, {x1, y0}, {x0, y1}, {x1, y1}}
	return 4
}

// The floor of u, INT_MIN where it is no i32, as on x86.
@(private = "file")
floor_i32 :: #force_inline proc(u: f32) -> i32 {
	return u >= -2147483648 && u < 2147483648 ? i32(floor_f32(u)) : min(i32)
}

// ------------------------------------------------------------- the stream

// Runs records w.
gsc_exec :: proc(g: ^Gsc, w: []u32) #no_bounds_check {
	for at := 0; at < len(w); {
		h := w[at]
		n := int(h >> 8)
		if n == 0 || at + n > len(w) {
			fmt.eprintfln("gsc: record of %d words at %d of %d", n, at, len(w))
			return
		}
		r := w[at:][:n]
		at += n
		switch Gss_Op(h & 255) {
		case .Pad:
		case .State:
			g.versions += 1
			state_set(&g.states[r[1] & 63], r[2:], g.versions)
		case .Clut:
			c := &g.cluts[r[1] & 15]
			mem.copy_non_overlapping(&c.w, &r[2], 512 * 4)
			c.epoch = 0
		case .Draw: exec_draw(g, r)
		case .Upload: exec_upload(g, r)
		case .Copy: exec_copy(g, r)
		case .Scanout: exec_scanout(g, r)
		case .Readback: g.readback(g, &r[1], g.shadow)
		case .Frame:
			gsc_submit(g)
			g.frames += 1
		case:
			if !g.unknown {fmt.eprintln("gsc: unknown record", h & 255)}
			g.unknown = true
		}
	}
}

@(private = "file")
exec_upload :: proc(g: ^Gsc, w: []u32) #no_bounds_check {
	n := w[1]
	room(g, n * 130)
	r := raw_data(w[2:])
	for _ in 0 ..< n {
		b := r[0] & 16383
		p, m := b >> 5, u32(1) << (b & 31)
		// It runs ahead of the open batch, unless that draws in the block's
		// page or samples the block.
		if g.page_id[p] != 0 || g.read_bits[p] & m != 0 || len(g.serials) > 0 {flush(g)}
		if g.upload_bits[p] & m != 0 {
			append(&g.groups, u32(len(g.uploads)))
			g.upload_bits = 0
		}
		g.upload_bits[p] |= m
		append(&g.uploads, g.at)
		mem.copy_non_overlapping(&g.words[g.at], r, 129 * 4)
		g.at += 129
		r = r[129:]
	}
	g.stats.uploads += u64(n)
}

@(private = "file")
exec_copy :: proc(g: ^Gsc, w: []u32) {
	flush(g)
	room(g, 0)
	dpsm, dx, dy, cw, ch := w[6], w[9], w[10], w[11], w[12]
	if dpsm > 63 || !layouts[dpsm].ok || cw == 0 || ch == 0 {return}
	l := &layouts[dpsm]
	bw, bh := u32(1) << l.bx, u32(1) << l.by
	nx := min((dx % bw + cw + bw - 1) / bw, 2048 / bw)
	ny := min((dy % bh + ch + bh - 1) / bh, 2048 / bh)
	u := gsc_dispatch(g, .Copy, nx, ny, 0, 0)
	for v, i in ([12]u32{w[1], w[2], w[3], w[7] | w[8] << 16, w[4], w[5], dpsm, dx | dy << 16, cw, ch, bw, bh}) {u[8 + i] = v}
}

@(private = "file")
exec_scanout :: proc(g: ^Gsc, w: []u32) {
	flush(g)
	room(g, 0)
	g.pic = (g.pic + 1) % GSC_PICS
	size := [2]u32{min(w[7], DISP_W), min(w[8], DISP_H)}
	if w[1] & 1 == 0 {size = 0}
	g.pic_size[g.pic] = size
	if size.x == 0 || size.y == 0 {return}
	u := gsc_dispatch(g, .Scanout, (size.x + 7) / 8, (size.y + 7) / 8, 0, 0, g.pic * DISP_W * DISP_H)
	for v, i in ([8]u32{w[2], w[3], w[4], 0, w[5], w[6], size.x, size.y}) {u[8 + i] = v}
}

// -------------------------------------------------------------- primitives

@(private = "file")
exec_draw :: proc(g: ^Gsc, w: []u32) #no_bounds_check {
	kind := w[1]
	st := &g.states[w[2] & 63]
	clut := st.tme && st.indexed ? &g.cluts[w[3] & 15] : nil
	n := int(w[4])
	per := kind == 0 ? 1 : kind == 3 ? 3 : 2
	r := raw_data(w[5:])
	for i := 0; i + per <= n; i += per {
		if kind == 1 {
			line(g, st, clut, r)
		} else if kind == 3 {
			triangle(g, st, clut, r)
		} else {
			room(g, 0)
			s := state_at(g, st)
			c := clut == nil ? 0 : clut_at(g, clut)
			if kind == 6 {
				sprite(g, st, s, c, r)
			} else {
				point(g, st, s, c, r, i32(r[0]) >> 4, i32(r[1]) >> 4)
			}
		}
		r = r[per * GSS_VERTEX:]
	}
}

// A triangle's vertices go to the arena as they are.
@(private = "file")
triangle :: proc(g: ^Gsc, st: ^State, clut: ^Clut, a: [^]u32) #no_bounds_check {
	S := &st.s
	ax, ay, bx, by, dx, dy := i32(a[0]), i32(a[1]), i32(a[10]), i32(a[11]), i32(a[20]), i32(a[21])
	// Its box first: most of what a game sends off screen ends here.
	box := Box {
		max((min(ax, bx, dx) + 15) >> 4, i32(S[8])), max((min(ay, by, dy) + 15) >> 4, i32(S[10])),
		min(max(ax, bx, dx) >> 4, i32(S[9])), min(max(ay, by, dy) >> 4, i32(S[11])),
	}
	if box.x0 > box.x1 || box.y0 > box.y1 {return}
	area := i64(bx - ax) * i64(dy - ay) - i64(by - ay) * i64(dx - ax)
	if area == 0 {return}
	room(g, 0)
	s := state_at(g, st)
	c := clut == nil ? 0 : clut_at(g, clut)
	from := g.at
	mem.copy_non_overlapping(&g.words[from], a, 3 * GSS_VERTEX * 4)
	g.at += 32
	p := TRI_BASE + g.n_tri
	g.n_tri += 1
	h := raw_data(head(g, p))
	h[0] = area < 0 ? st.setup | P_SWAP : st.setup
	h[1] = s
	h[2] = u32(box.x0) | u32(box.y0) << 16
	h[3] = u32(box.x1) | u32(box.y1) << 16
	h[4] = c
	h[5] = from
	if add(g, st, p, a, box, .Tri) && abs(area) >= 1 << 32 {g.big = true}
}

@(private = "file")
head :: #force_inline proc(g: ^Gsc, p: u32) -> []u32 {return g.heads[(p - TRI_BASE) * GSC_HEAD_WORDS:][:GSC_HEAD_WORDS]}

// A triangle's second and third vertex, in the order that goes round it the
// way the edges are tried in.
@(private = "file")
round :: #force_inline proc(a: [^]u32, h: u32) -> (b, d: [^]u32) {
	if h & P_SWAP != 0 {return a[20:], a[10:]}
	return a[10:], a[20:]
}

// The least ex y - ey x a pixel (x, y) inside the edge from (px, py) has.
@(private = "file")
edge_from :: #force_inline proc(px, py, ex, ey: i32) -> i64 {
	own := i64(ey < 0 || (ey == 0 && ex > 0) ? 0 : 1)
	return (own - i64(ey) * i64(px) + i64(ex) * i64(py) + 15) >> 4
}

// The whole record of triangle p, whose vertices are a, in the arena, as the
// setup shader makes it but for the plane of its depth: for the passes that
// draw it out of its batch. Its offset.
@(private = "file")
record :: proc(g: ^Gsc, p: u32, a: [^]u32) -> u32 #no_bounds_check {
	align(g)
	at := g.at
	g.at += TRI_WORDS
	h := head(g, p)
	b, d := round(a, h[0])
	w := raw_data(g.words[at:])
	w[1], w[2], w[3], w[4] = h[1], h[2], h[3], h[4]
	// The edge from p to q: 16 (ex y - ey x) + k at pixel (x, y).
	edge :: #force_inline proc(w: [^]u32, i: u32, p, q: [^]u32) -> i64 #no_bounds_check {
		px, py := i32(p[0]), i32(p[1])
		ex, ey := i32(q[0]) - px, i32(q[1]) - py
		k := i64(ey) * i64(px) - i64(ex) * i64(py)
		w[5 + i] = u32(i32(edge_from(px, py, ex, ey)))
		w[8 + 2 * i], w[9 + 2 * i] = u32(ex), u32(ey)
		w[14 + i] = u32(k)
		w[36 + i] = u32(k >> 32)
		return k
	}
	area := edge(w, 0, b, d) + edge(w, 1, d, a) + edge(w, 2, a, b)
	inv := transmute(u64)(256 / f64(area))
	w[17] = u32(inv >> 32) & 0xfffff | 0x100000
	w[18] = u32(inv)
	w[19] = u32(i32(inv >> 52 & 0x7ff) - 1075 - 8)
	o := h[0] & P_UV != 0 ? 7 : 4
	w[35] = 0
	for v, i in ([3][^]u32{a, b, d}) {
		w[20 + i], w[23 + i] = v[2], v[3]
		w[26 + 2 * i], w[27 + 2 * i] = v[o], v[o + 1]
		w[32 + i] = v[6]
		if h[0] & P_FOG != 0 {w[35] |= u32(transmute(f32)v[9]) << (8 * u32(i))}
	}
	flat := h[0] & P_GOURAUD == 0
	if flat {w[23] = a[23]}
	w[0] = h[0] | P_ZEXACT | (flat ? P_FLAT : 0) | (h[0] & P_USESZ == 0 ? P_Z0 : 0)
	return at
}

@(private = "file")
sprite :: proc(g: ^Gsc, st: ^State, s, c: u32, v: [^]u32) #no_bounds_check {
	S := &st.s
	x, y := [2]i32{i32(v[0]), i32(v[10])}, [2]i32{i32(v[1]), i32(v[11])}
	lx, hx, ly, hy := min(x[0], x[1]), max(x[0], x[1]), min(y[0], y[1]), max(y[0], y[1])
	if hx <= lx || hy <= ly {return}
	box := Box {
		max((lx + 15) >> 4, i32(S[8])), max((ly + 15) >> 4, i32(S[10])),
		min((hx + 15) >> 4 - 1, i32(S[9])), min((hy + 15) >> 4 - 1, i32(S[11])),
	}
	if box.x0 > box.x1 || box.y0 > box.y1 {return}
	p := g.at
	w := raw_data(g.words[p:])
	f := ([^]f32)(w)
	vf := ([^]f32)(v)
	w[0] = P_SPRITE | st.how
	w[1] = s
	w[2] = u32(box.x0) | u32(box.y0) << 16
	w[3] = u32(box.x1) | u32(box.y1) << 16
	w[4] = c
	w[5], w[6], w[7] = v[12], v[13], u32(vf[19])
	f[8], f[9] = f32(lx) / 16, f32(hx - lx) / 16
	f[10], f[11] = f32(ly) / 16, f32(hy - ly) / 16
	o := st.fst ? 7 : 4
	ua, ub, va, vb := vf[o], vf[o + 10], vf[o + 1], vf[o + 11]
	if x[0] > x[1] {ua, ub = ub, ua}
	if y[0] > y[1] {va, vb = vb, va}
	f[12], f[13], f[14], f[15] = ua, ub - ua, va, vb - va
	w[16] = v[16]
	g.at = p + SPRITE_WORDS
	add(g, st, p, v, box, .Sprite)
}

// v is the point's attributes; its colour is integral.
@(private = "file")
point :: proc(g: ^Gsc, st: ^State, s, c: u32, v: [^]u32, x, y: i32) #no_bounds_check {
	S := &st.s
	if x < i32(S[8]) || x > i32(S[9]) || y < i32(S[10]) || y > i32(S[11]) || x < 0 || y < 0 {return}
	p := g.at
	w := raw_data(g.words[p:])
	o := st.fst ? 7 : 4
	w[0], w[1] = st.how, s
	w[2] = u32(x) | u32(y) << 16
	w[3], w[4] = w[2], c
	w[5], w[6], w[7] = v[2], v[3], u32(transmute(f32)v[9])
	w[8], w[9], w[10] = v[o], v[o + 1], v[6]
	g.at = p + POINT_WORDS
	add(g, st, p, v, {x, y, x, y}, .Point)
}

// A line is its pixels, each a point: draw_line's arithmetic.
@(private = "file")
line :: proc(g: ^Gsc, st: ^State, clut: ^Clut, v: [^]u32) #no_bounds_check {
	a, b := ([^]f32)(v), ([^]f32)(v[10:])
	ax, ay := f32(i32(v[0])) / 16, f32(i32(v[1])) / 16
	bx, by := f32(i32(v[10])) / 16, f32(i32(v[11])) / 16
	za, dz := f64(v[2]), f64(v[12]) - f64(v[2])
	flat := st.s[0] & F_IIP == 0
	n := int(max(abs(bx - ax), abs(by - ay)))
	lerp :: #force_inline proc(p, q, f: f32) -> f32 {return p + (q - p) * f}
	q: [GSS_VERTEX]u32
	for i in 0 ..< n {
		f := f32(i) / f32(n)
		x, y := i32(math.floor(lerp(ax, bx, f))), i32(math.floor(lerp(ay, by, f)))
		q[2] = u32(min(za + dz * f64(f), 4294967295))
		q[3] = v[13]
		if !flat {
			q[3] = 0
			for k in u32(0) ..< 4 {
				q[3] |= u32(lerp(f32(v[3] >> (8 * k) & 255), f32(v[13] >> (8 * k) & 255), f) + 0.00390625) << (8 * k)
			}
		}
		for k in 4 ..< 10 {q[k] = transmute(u32)lerp(a[k], b[k], f)}
		room(g, 0)
		point(g, st, state_at(g, st), clut != nil ? clut_at(g, clut) : 0, raw_data(q[:]), x, y)
	}
}

// ----------------------------------------------------------------- hazards

// Puts the primitive at p, whose vertices are v and whose pixels lie in box,
// in the open batch, or in one of its own after it. False when it was drawn
// serially.
@(private = "file")
add :: proc(g: ^Gsc, st: ^State, p: u32, v: [^]u32, box: Box, kind: Kind) -> bool #no_bounds_check {
	// The case of most primitives.
	pg := Box{box.x0 >> 6, box.y0 >> 5, box.x1 >> 6, box.y1 >> 5}
	if g.last == st && g.last_batch == g.batch && pg.x0 >= g.last_box.x0 && pg.y0 >= g.last_box.y0 && pg.x1 <= g.last_box.x1 && pg.y1 <= g.last_box.y1 {
		enter(g, st, p, v, box, kind)
		return true
	}
	px := (box.x1 - box.x0 + 1) * (box.y1 - box.y0 + 1)
	words := kind == .Sprite && st.fine && !st.odd && st.levels == 0 && st.s[24] < 64 && layouts[st.s[24]].ok && px <= WORD_PIXELS
	if g.wordy {
		if words && word_fits(g, st, p, box) {
			enter(g, st, p, v, box, kind)
			return true
		}
		flush(g)
	}
	if !st.odd && fits(g, st, p, v, box, kind) {
		if len(g.serials) > 0 {flush(g)} // no batch is open: the uploads before them, then they
		enter(g, st, p, v, box, kind)
		return true
	}
	if words && g.conflict == .Texture {
		if g.n_prims > 0 {flush(g)}
		batch_reset(g)
		if word_fits(g, st, p, box) {
			if len(g.serials) > 0 {flush_before(g)}
			enter(g, st, p, v, box, kind)
			return true
		}
		batch_reset(g)
		if fits(g, st, p, v, box, kind) { // it met another's pages, not its own
			if len(g.serials) > 0 {flush_before(g)}
			enter(g, st, p, v, box, kind)
			return true
		}
	}
	if g.n_prims > 0 {
		flush(g)
		if !st.odd && fits(g, st, p, v, box, kind) {
			enter(g, st, p, v, box, kind)
			return true
		}
	}
	// It samples pages it draws in, or its own buffers overlap.
	how := How.Serial
	if !st.odd {
		texture := g.conflict == .Texture
		batch_reset(g)
		apart := own_pages(g, st, box)
		if texture && apart {
			how = feedback(g, st, p, v, box, kind)
		} else if strips_keep_order(g, st, p, v, box, kind) {
			strips(g, st, p, v, box, kind)
			return false
		}
		batch_reset(g)
	}
	if how != .Serial {
		flush(g) // the uploads and serial primitives before it
		if how == .Snap {
			b: [PAGES]u32
			sampled(g, st, &b, p, v, box, kind)
			snap_pages(g, &b)
		}
		g.t = 0
		g.targets[0] = {st.s[1], st.s[2], st.uses_z ? i32(st.s[6]) : -1}
		g.n_targets = 1
		enter(g, st, p, v, box, kind)
		g.big = kind == .Tri
		g.snap = how == .Snap
		flush(g)
		return false
	}
	// A dispatch of either kind has one frame class.
	if n := len(g.serials); n > 0 && (g.serial_px + px > ORDER_PIXELS || n >= 1024 || (g.kept[g.serials[0].state].a ~ st.a) & 7 != 0) {flush(g)}
	if n := len(g.kept); n == 0 || g.kept[n - 1].version != st.version {append(&g.kept, st^)}
	s := &st.s
	drawn :: proc(psm: u32) -> bool {return channels(psm) != HIGH && psm != PSMT8 && psm != PSMT4 && psm < 64 && layouts[psm].ok}
	known := drawn(s[3]) && (!st.uses_z || (s[7] >= PSMZ32 && drawn(s[7]))) && (!st.tme || (st.levels == 0 && s[24] < 64 && layouts[s[24]].ok))
	p := p
	if kind == .Tri {p = record(g, p, v)}
	append(&g.serials, Serial{p, u32(len(g.kept) - 1), kind, known, box})
	g.serial_px += px
	return false
}

@(private = "file")
frame_tall :: #force_inline proc(st: ^State) -> bool {return st.a & 2 != 0}
@(private = "file")
z_class :: #force_inline proc(st: ^State) -> i32 {return i32(st.a >> 3 & 7)}
#assert(int(Gsc_Field.FPSM) == 0)

// Whether each word the primitive draws in is one pixel's, in one buffer.
@(private = "file")
own_pages :: proc(g: ^Gsc, st: ^State, box: Box) -> bool {
	return pages_fit(g, st.s[1], st.s[2], frame_tall(st), 0, st.fchan, box) &&
		(!st.uses_z || pages_fit(g, st.s[6], st.s[2], z_class(st) >= 2, 1, st.zchan, box))
}

// Draws a primitive wider than its buffer as strips of the buffer's width,
// the rightmost first: pixel (x + width, y) is the pixel a page lower at x,
// and the GS, going down row by row, draws it before that.
@(private = "file")
strips :: proc(g: ^Gsc, st: ^State, p: u32, v: [^]u32, box: Box, kind: Kind) #no_bounds_check {
	wide := i32(st.s[2]) * 64
	for k := box.x1 / wide; k >= box.x0 / wide; k -= 1 {
		b := Box{max(box.x0, k * wide), box.y0, min(box.x1, (k + 1) * wide - 1), box.y1}
		// The last strips' batches may have been submitted, but the arena
		// is only so full: `room` left SLACK, and a buffer has at most 32.
		q: u32
		w: [^]u32
		if kind == .Tri {
			q = TRI_BASE + g.n_tri
			g.n_tri += 1
			w = raw_data(head(g, q))
			mem.copy_non_overlapping(w, raw_data(head(g, p)), GSC_HEAD_WORDS * 4)
		} else {
			align(g)
			q = g.at
			g.at += SPRITE_WORDS
			w = raw_data(g.words[q:])
			mem.copy_non_overlapping(w, &g.words[p], SPRITE_WORDS * 4)
		}
		w[2] = u32(b.x0) | u32(b.y0) << 16
		w[3] = u32(b.x1) | u32(b.y1) << 16
		if add(g, st, q, v, b, kind) && kind == .Tri {g.big = true}
	}
}

// Whether strips draws the same: the primitive crosses its buffer's width,
// and no word is reached but as that explains, so not round the end of
// memory, nor as frame and depth both, nor as its texture.
@(private = "file")
strips_keep_order :: proc(g: ^Gsc, st: ^State, p: u32, v: [^]u32, box: Box, kind: Kind) -> bool #no_bounds_check {
	bw := i32(st.s[2])
	if bw == 0 || box.x0 / (bw * 64) == box.x1 / (bw * 64) {return false}
	seen: [PAGES]u8
	mark :: proc(seen: ^[PAGES]u8, bp: u32, tall: bool, role: u8, bw: i32, box: Box) -> bool #no_bounds_check {
		sh: u32 = tall ? 6 : 5
		first, last := (box.y0 >> sh) * bw + box.x0 >> 6, (box.y1 >> sh) * bw + box.x1 >> 6
		if last - first >= PAGES {return false}
		for p in first ..= last {
			q := (bp >> 5 + u32(p)) & (PAGES - 1)
			if seen[q] != 0 && seen[q] != role {return false}
			seen[q] = role
		}
		return true
	}
	if !mark(&seen, st.s[1], frame_tall(st), 1, bw, box) {return false}
	if st.uses_z && !mark(&seen, st.s[6], z_class(st) >= 2, 2, bw, box) {return false}
	if st.tme {
		g.fine_bits = 0
		sampled(g, st, &g.fine_bits, p, v, box, kind)
		for b, q in g.fine_bits {if b != 0 && seen[q] != 0 {return false}}
	}
	return true
}

// Whether the primitive may join the open batch: the batch's formats are its
// own; each page it draws in is the same page of the same buffer to every
// other primitive drawing there, so that a word is one pixel's; it writes no
// page the batch samples; and it samples no page the batch or itself writes.
// Registers what it samples either way: a primitive that does not fit ends
// the batch.
@(private = "file")
fits :: proc(g: ^Gsc, st: ^State, p: u32, v: [^]u32, box: Box, kind: Kind) -> bool #no_bounds_check {
	t := joins(g, st)
	if t < 0 {return false}
	if st.tme {
		if !st.fine {
			if st.batch != g.batch {
				set := tex_set(g, st)
				for p, i in set.pages {
					if g.page_w[p] & st.tchan != 0 {
						g.conflict = .Texture
						return false
					}
					g.read_bits[p] |= set.bits[i]
					g.read_chan[p] |= st.tchan
				}
				st.batch = g.batch
			}
		} else {
			g.fine_bits = 0
			sampled(g, st, &g.fine_bits, p, v, box, kind)
			for b, p in g.fine_bits {
				if b == 0 {continue}
				if g.page_w[p] & st.tchan != 0 {
					g.conflict = .Texture
					return false
				}
				g.read_bits[p] |= b
				g.read_chan[p] |= st.tchan
			}
		}
	}
	if !takes(g, st, t, box) {return false}
	if !st.fine {
		g.last, g.last_batch = st, g.batch
		g.last_box = {box.x0 >> 6, box.y0 >> 5, box.x1 >> 6, box.y1 >> 5}
	}
	return true
}

// The target the open batch would draw st's primitives in, or -1.
@(private = "file")
joins :: proc(g: ^Gsc, st: ^State) -> int #no_bounds_check {
	g.conflict = .None
	if g.fclass >= 0 && g.fclass != i32(st.a & 7) {return -1}
	if st.uses_z {
		// A batch of 8x8 tiles takes no 16-bit depth.
		if g.zclass >= 0 ? g.zclass != z_class(st) : z_class(st) >= 2 && g.n_prims > 0 && g.sx == 3 {return -1}
	}
	for t, i in g.targets[:g.n_targets] {
		if t.fbp == st.s[1] && t.fbw == st.s[2] && (!st.uses_z || t.zbp < 0 || t.zbp == i32(st.s[6])) {return i}
	}
	return g.n_targets == TARGETS ? -1 : g.n_targets
}

@(private = "file")
takes :: proc(g: ^Gsc, st: ^State, t: int, box: Box) -> bool #no_bounds_check {
	if !pages_fit(g, st.s[1], st.s[2], frame_tall(st), u32(t * 2), st.fchan, box) {return false}
	if st.uses_z && !pages_fit(g, st.s[6], st.s[2], z_class(st) >= 2, u32(t * 2 + 1), st.zchan, box) {return false}
	if t == g.n_targets {
		g.targets[t] = {st.s[1], st.s[2], st.uses_z ? i32(st.s[6]) : -1}
		g.n_targets += 1
	} else if st.uses_z {
		g.targets[t].zbp = i32(st.s[6])
	}
	g.t = u32(t)
	return true
}

// Marks the pages of a buffer's pixels as drawn in by `role`, or finds one
// drawn in as another page, or sampled.
@(private = "file")
pages_fit :: proc(g: ^Gsc, bp, bw: u32, tall: bool, role: u32, chan: u8, box: Box) -> bool #no_bounds_check {
	sh: u32 = tall ? 6 : 5
	for py := u32(box.y0) >> sh; py <= u32(box.y1) >> sh; py += 1 {
		for px := u32(box.x0) >> 6; px <= u32(box.x1) >> 6; px += 1 {
			q := (bp >> 5 + py * bw + px) & (PAGES - 1)
			id := (role << 12 | py << 6 | px) + 1
			if g.page_id[q] == id {
				if g.page_w[q] & chan == chan {continue}
			} else if g.page_id[q] != 0 {
				g.conflict = .Pages
				return false
			}
			if !g.wordy && g.read_bits[q] != 0 && g.read_chan[q] & chan != 0 {
				g.conflict = .Texture
				return false
			}
			g.page_id[q] = id
			g.page_w[q] |= chan
		}
	}
	return true
}

// fits for a sprite that samples pages the batch draws in: whether no pixel
// samples a byte that a primitive of the batch, or an earlier pixel of its
// own, writes. Texels come from a snapshot taken before the batch, so
// writing what another sampled is no hazard; nor is a texel in the pixel's
// own word of a 32-bit frame, which the shader has at hand. This is what a
// channel shuffle, thousands of small sprites on their own frame's bytes,
// needs to be a few batches.
@(private = "file")
word_fits :: proc(g: ^Gsc, st: ^State, p: u32, box: Box) -> bool #no_bounds_check {
	t := joins(g, st)
	if t < 0 {return false}
	g.wordy = true
	if !takes(g, st, t, box) {return false}
	s := &st.s
	taps := sprite_texels(g, st, p, box)
	if taps == 0 {return false}
	stamps := raw_data(g.stamps)
	stamp := g.batch << 4
	F, T := places_of(s[3]), places_of(s[24])
	wide := !frame_tall(st)
	Z := st.z_write ? places_of(s[7]) : nil
	tbw := s[49] >> T.half
	M :: VRAM_WORDS - 1
	w := int(box.x1 - box.x0 + 1)
	j := 0
	for y := u32(box.y0); y <= u32(box.y1); y += 1 {
		frow := s[1] * 64 + (y >> F.py) * s[2] * 2048
		fin := (y & (1 << F.py - 1)) << F.px
		for i in 0 ..< w {
			x := u32(box.x0) + u32(i)
			at := fin | x & (1 << F.px - 1)
			own := (frow + (x >> F.px) * 2048 + u32(F.word[at])) & M
			for b in j ..< j + taps {
				v := u32(g.vs[b])
				trow, tin := s[42] * 64 + (v >> T.py) * tbw * 2048, (v & (1 << T.py - 1)) << T.px
				for a in i * taps ..< (i + 1) * taps {
					u := u32(g.us[a])
					k := tin | u & (1 << T.px - 1)
					r := (trow + (u >> T.px) * 2048 + u32(T.word[k])) & M
					if r == own && wide {continue}
					e := stamps[r] ~ stamp
					if e < 16 && e & u32(T.bytes[k]) != 0 {return false}
					g.read_bits[r >> 11] |= 1 << (r >> 6 & 31)
				}
			}
			e := stamps[own] ~ stamp
			stamps[own] = stamp | (e < 16 ? e : 0) | u32(F.bytes[at] & st.fbytes)
			if Z != nil {
				k := (y & (1 << Z.py - 1)) << Z.px | x & 63
				z := (s[6] * 64 + ((y >> Z.py) * s[2] + x >> Z.px) * 2048 + u32(Z.word[k])) & M
				stamps[z] = stamp | 15
			}
		}
		j += taps
	}
	return true
}

// One texel coordinate at level 0: gs-gpu-pixel.wgsl's wrap.
@(private = "file")
wrap_one :: #force_inline proc(i: i32, mode, size, mn, mx: u32) -> i32 {
	switch mode {
	case 0: return i & (i32(max(size, 1)) - 1)
	case 1: return min(max(i, 0), i32(max(size, 1)) - 1)
	case 2: return min(max(i, i32(mn)), i32(mx))
	}
	return i & i32(mn) | i32(mx)
}

// The texels of each column (g.us) and row (g.vs) of a sprite's pixels, as
// the shader finds them, wrapped: how many a pixel has on each axis, 0 when
// an axis leaves i32.
@(private = "file")
sprite_texels :: proc(g: ^Gsc, st: ^State, p: u32, box: Box) -> int #no_bounds_check {
	Axis :: struct {
		q:                   f32,
		fst, near, bil:      bool,
		size, mode, mn, mx:  u32,
	}
	s := &st.s
	f := ([^]f32)(raw_data(g.words[p:]))
	near, bil := filters(st)
	x := Axis {
		q    = f[16] == 0 ? 1 : f[16],
		fst  = st.fst,
		near = near,
		bil  = bil,
		size = s[25], mode = s[30], mn = s[32], mx = s[33],
	}
	y := x
	y.size, y.mode, y.mn, y.mx = s[26], s[31], s[34], s[35]
	axis :: proc(a: Axis, out: [^]i32, from, to: i32, f: [^]f32, left, width, c, dc: int) -> bool #no_bounds_check {
		n := 0
		for i in from ..= to {
			u := f[c] + f[dc] * ((f32(i) - f[left]) / f[width])
			if !a.fst {u = u / a.q * f32(a.size)}
			if !(u > -1e9 && u < 1e9) {return false}
			if a.near {
				out[n] = wrap_one(i32(math.floor(u)), a.mode, a.size, a.mn, a.mx)
				n += 1
			}
			if a.bil {
				b := i32(math.floor(u - 0.5 + 0.001953125))
				out[n], out[n + 1] = wrap_one(b, a.mode, a.size, a.mn, a.mx), wrap_one(b + 1, a.mode, a.size, a.mn, a.mx)
				n += 2
			}
		}
		return true
	}
	if !axis(x, raw_data(g.us[:]), box.x0, box.x1, f, 8, 9, 12, 13) || !axis(y, raw_data(g.vs[:]), box.y0, box.y1, f, 10, 11, 14, 15) {return 0}
	return int(x.near) + 2 * int(x.bil)
}

// Adds a primitive that fits to the batch, on each tile it can reach.
@(private = "file")
enter :: proc(g: ^Gsc, st: ^State, p: u32, v: [^]u32, box: Box, kind: Kind) #no_bounds_check {
	if g.n_prims == 0 {
		g.a, g.b = st.a, st.b
		// 8x8 tiles hold no whole block of a 16-bit buffer; 16x8 do.
		g.sx, g.sy = frame_tall(st) || (st.uses_z && z_class(st) >= 2) ? 4 : 3, 3
	}
	g.n_prims += 1
	g.da |= g.a ~ st.a
	g.db |= g.b ~ st.b
	g.fclass = i32(st.a & 7)
	if st.uses_z {g.zclass = z_class(st)}
	g.need_f ||= st.need_f
	g.need_z ||= st.uses_z
	g.tri ||= kind == .Tri
	sx, sy := g.sx, g.sy
	tx0, tx1, ty0, ty1 := box.x0 >> sx, box.x1 >> sx, box.y0 >> sy, box.y1 >> sy
	most := int((tx1 - tx0 + 1) * (ty1 - ty0 + 1))
	base := g.t << 16
	n := len(g.pairs)
	if n + most > cap(g.pairs) {reserve(&g.pairs, max(n + most, 2 * cap(g.pairs), 1 << 15))}
	out := raw_data(g.pairs)
	// An entry is the primitive's place and, for the pixels to look at first,
	// its box in the tile in eighths of it.
	entry := kind == .Tri ? p : p >> 2
	ux, uy := sx - 3, sy - 3
	left, right := (u32(box.x0) >> ux & 7) << 20, (u32(box.x1) >> ux & 7) << 26
	top, bottom := (u32(box.y0) >> uy & 7) << 23, (u32(box.y1) >> uy & 7) << 29
	if most == 1 { // most of a game's
		out[n] = {base | u32(ty0 << 8 | tx0), entry | left | top | right | bottom}
		(^mem.Raw_Dynamic_Array)(&g.pairs).len = n + 1
		return
	}
	// A large triangle: only the tiles no edge leaves outside, each edge
	// tried at the tile's corner furthest inside it.
	e, dx, dy: [3]i64
	if kind == .Tri && most > 3 {
		b, d := round(v, head(g, p)[0])
		c := [4][^]u32{b, d, v, b}
		for i in 0 ..< 3 {
			px, py := i32(c[i][0]), i32(c[i][1])
			ex, ey := i32(c[i + 1][0]) - px, i32(c[i + 1][1]) - py
			l := edge_from(px, py, ex, ey) - i64(max(ex, 0)) * (1 << sy - 1) + i64(min(ey, 0)) * (1 << sx - 1)
			dx[i], dy[i] = -i64(ey) << sx, i64(ex) << sy
			e[i] = dy[i] * i64(ty0) + dx[i] * i64(tx0) - l
		}
	}
	for ty in ty0 ..= ty1 {
		k := e
		row := entry | (ty == ty0 ? top : 0) | (ty == ty1 ? bottom : 7 << 29)
		for tx in tx0 ..= tx1 {
			if k[0] | k[1] | k[2] >= 0 {
				out[n] = {base | u32(ty << 8 | tx), row | (tx == tx0 ? left : 0) | (tx == tx1 ? right : 7 << 26)}
				n += 1
			}
			k += dx
		}
		e += dy
	}
	(^mem.Raw_Dynamic_Array)(&g.pairs).len = n
}

// ------------------------------------------------------------- the textures

@(private = "file")
tex_sets_drop :: proc(g: ^Gsc) {
	for _, s in g.tex_sets {
		delete(s.pages)
		delete(s.bits)
		free(s)
	}
	clear(&g.tex_sets)
	for &s in g.states {s.set = nil}
}

@(private = "file")
tex_set :: proc(g: ^Gsc, st: ^State) -> ^Tex_Set {
	if st.set != nil {return st.set}
	s := &st.s
	key: Tex_Key
	key[0], key[1], key[2], key[3], key[4], key[5] = s[24], s[25], s[26], st.levels, s[30], s[31]
	if s[30] >= 2 {key[6], key[7] = s[32], s[33]}
	if s[31] >= 2 {key[8], key[9] = s[34], s[35]}
	for i in 0 ..= st.levels {key[10 + i], key[17 + i] = s[42 + i], s[49 + i]}
	set, ok := g.tex_sets[key]
	if !ok {
		if len(g.tex_sets) >= 4096 {tex_sets_drop(g)}
		b: [PAGES]u32
		level_blocks(st, &b, {}, {}, true)
		n := 0
		for w in b {n += int(w != 0)}
		set = new(Tex_Set, g.tex_sets.allocator)
		set.pages, set.bits = make([]u16, n, g.tex_sets.allocator), make([]u32, n, g.tex_sets.allocator)
		n = 0
		for w, p in b {
			if w == 0 {continue}
			set.pages[n], set.bits[n] = u16(p), w
			n += 1
		}
		g.tex_sets[key] = set
	}
	st.set = set
	return set
}

// The texels an axis's wrap can reach from a..b (before the wrap).
@(private = "file")
wrap_reach :: proc(mode, size, mn, mx, n: u32, a, b: i32, whole: bool) -> (i32, i32) {
	s := i32(max(size >> n, 1))
	l, h := i32(mn >> n), i32(mx >> n)
	switch mode {
	case 0:
		if !whole && a >= 0 && b < s {return a, b}
		return 0, s - 1
	case 1:
		if whole {return 0, s - 1}
		return clamp(a, 0, s - 1), clamp(b, 0, s - 1)
	case 2:
		if whole {return min(l, h), h}
		return min(max(a, l), h), min(max(b, l), h)
	}
	return i32(mx), i32(mx | mn)
}

// The blocks of every level a sample at texels lo..hi of level 0 can reach,
// or, whole, whatever the coordinates.
@(private = "file")
level_blocks :: proc(st: ^State, out: ^[PAGES]u32, lo, hi: [2]f64, whole: bool) #no_bounds_check {
	s := &st.s
	for n in 0 ..= st.levels {
		k := 1 / f64(u32(1) << n)
		a, b: [2]i32
		if !whole {
			for i in 0 ..< 2 {
				a[i] = i32(math.floor(clamp(lo[i] * k, -1e9, 1e9))) - 1
				b[i] = i32(math.floor(clamp(hi[i] * k, -1e9, 1e9))) + 1
			}
		}
		x0, x1 := wrap_reach(s[30], s[25], s[32], s[33], n, a.x, b.x, whole)
		y0, y1 := wrap_reach(s[31], s[26], s[34], s[35], n, a.y, b.y, whole)
		rect_blocks(out, s[24], s[42 + n], s[49 + n], x0, y0, x1, y1)
	}
}

// The first and last texel, before the wrap, that a sprite's pixels i0..i1
// of an axis (0 x, 1 y) find: those of the two at its ends, each step from
// pixel to texel being monotonic. False past i32.
@(private = "file")
sprite_span :: proc(g: ^Gsc, st: ^State, p: u32, axis: int, i0, i1: i32) -> (lo, hi: i32, ok: bool) #no_bounds_check {
	f := ([^]f32)(raw_data(g.words[p:]))
	o := 2 * axis
	near, bil := filters(st)
	lo, hi = max(i32), min(i32)
	for i in ([2]i32{i0, i1}) {
		u := f[o + 12] + f[o + 13] * ((f32(i) - f[o + 8]) / f[o + 9])
		if !st.fst {u = u / (f[16] == 0 ? 1 : f[16]) * f32(st.s[25 + axis])}
		if !(u > -1e9 && u < 1e9) {return}
		if near {
			n := i32(floor_f32(u))
			lo, hi = min(lo, n), max(hi, n)
		}
		if bil {
			b := i32(floor_f32(u - 0.5 + 0.001953125))
			lo, hi = min(lo, b), max(hi, b + 1)
		}
	}
	return lo, hi, true
}

// Which filters a state's samples of level 0 may take: MMAG's, or MMIN's.
@(private = "file")
filters :: proc(st: ^State) -> (near, bil: bool) {
	flat := st.s[0] & F_FLAT != 0
	down := !flat && (st.s[39] == 1 || st.s[39] >= 4)
	b := st.s[0] & F_BILINEAR != 0
	return !b || (!flat && !down), b || down
}

// The blocks the primitive at p, of vertices v, samples: a sprite's from its
// corner pixels' texels, which the others lie between, any other's from its
// vertices' texel coordinates; every texel its texture has when Q changes sign over it.
@(private = "file")
sampled :: proc(g: ^Gsc, st: ^State, out: ^[PAGES]u32, p: u32, v: [^]u32, box: Box, kind: Kind) #no_bounds_check {
	if kind == .Sprite && st.levels == 0 {
		a, b, ok := sprite_span(g, st, p, 0, box.x0, box.x1)
		c, d, ok2 := sprite_span(g, st, p, 1, box.y0, box.y1)
		if ok && ok2 {
			s := &st.s
			a, b = wrap_reach(s[30], s[25], s[32], s[33], 0, a, b, false)
			c, d = wrap_reach(s[31], s[26], s[34], s[35], 0, c, d, false)
			rect_blocks(out, s[24], s[42], s[49], a, c, b, d)
			return
		}
	}
	n := kind == .Tri ? 3 : kind == .Sprite ? 2 : 1
	f := ([^]f32)(v)
	lo, hi: [2]f64 = max(f64), min(f64)
	sign := false
	for i in 0 ..< n {
		uv := [2]f64{f64(f[i * 10 + 7]), f64(f[i * 10 + 8])}
		if !st.fst {
			// A sprite's Q is its last vertex's.
			q := f64(f[(n == 2 ? 1 : i) * 10 + 6])
			size := [2]f64{f64(st.s[25]), f64(st.s[26])}
			uv = {f64(f[i * 10 + 4]), f64(f[i * 10 + 5])}
			if q == 0 && n != 3 {
				uv *= size
			} else {
				if q == 0 || q != q || (i > 0 && q < 0 != sign) {
					level_blocks(st, out, {}, {}, true)
					return
				}
				sign = q < 0
				uv = uv / q * size
			}
		}
		if uv.x != uv.x || uv.y != uv.y {
			level_blocks(st, out, {}, {}, true)
			return
		}
		lo = {min(lo.x, uv.x), min(lo.y, uv.y)}
		hi = {max(hi.x, uv.x), max(hi.y, uv.y)}
	}
	level_blocks(st, out, lo, hi, false)
}

@(private = "file")
How :: enum u8 {
	Serial, // pixel by pixel
	Live, // as any other
	Snap, // as any other, its texels from memory as it was
}

// How to draw a primitive that samples pages it draws in: Live when no pixel
// samples a word another writes, Snap when none samples a word an earlier
// one writes, so that memory as it was serves; else Serial.
@(private = "file")
feedback :: proc(g: ^Gsc, st: ^State, p: u32, v: [^]u32, box: Box, kind: Kind) -> How #no_bounds_check {
	tex, out: [PAGES]u32
	s := &st.s
	meet :: proc(a, b: ^[PAGES]u32) -> bool {
		for w, i in a {if w & b[i] != 0 {return true}}
		return false
	}
	sampled(g, st, &tex, p, v, box, kind)
	rect_blocks(&out, s[3], s[1], s[2], box.x0, box.y0, box.x1, box.y1)
	if st.z_write {rect_blocks(&out, s[7], s[6], s[2], box.x0, box.y0, box.x1, box.y1)}
	if !meet(&tex, &out) || kind == .Point {return .Live} // a point reads before it writes
	if kind == .Sprite && s[42] == s[1] && s[49] == s[2] && s[24] == s[3] && st.levels == 0 {
		z: [PAGES]u32
		if st.z_write {rect_blocks(&z, s[7], s[6], s[2], box.x0, box.y0, box.x1, box.y1)}
		if !meet(&tex, &z) {
			if how := sprite_order(g, st, p, box); how != .Serial {return how}
		}
	}
	return .Serial
}

// feedback for a sprite sampling its own frame, texel for pixel: its
// columns' and rows' texels each found as the shader finds them. Serial when
// it cannot tell.
@(private = "file")
sprite_order :: proc(g: ^Gsc, st: ^State, p: u32, box: Box) -> How #no_bounds_check {
	n := sprite_texels(g, st, p, box)
	if n == 0 {return .Serial}
	ends :: proc(t: [^]i32, i: i32, n: int) -> (lo, hi: i32) #no_bounds_check {
		e := t[int(i) * n:][:n]
		lo, hi = e[0], e[0]
		for x in e[1:] {lo, hi = min(lo, x), max(hi, x)}
		return
	}
	us, vs := raw_data(g.us[:]), raw_data(g.vs[:])
	own := true // every pixel's texel is its own
	right := true // no column's texels lie to its left, but off the sprite
	beside := true // every column's texels lie off the sprite's columns
	for i in 0 ..= box.x1 - box.x0 {
		lo, hi := ends(us, i, n)
		if hi >= i32(st.s[2]) * 64 {return .Serial} // texels past a row's end are others
		x := box.x0 + i
		if lo != x || hi != x {own = false}
		if lo < x && hi >= box.x0 {right = false}
		if lo <= box.x1 && hi >= box.x0 {beside = false}
	}
	below := true
	for i in 0 ..= box.y1 - box.y0 {
		lo, hi := ends(vs, i, n)
		y := box.y0 + i
		if lo != y || hi != y {own = false}
		if !(lo > y || hi < box.y0 || (lo == y && right)) {below = false}
	}
	if own {return .Live}
	return below || beside ? .Snap : .Serial
}

// Copies pages to the snapshot ahead of the next dispatch.
@(private = "file")
snap_pages :: proc(g: ^Gsc, b: ^[PAGES]u32) {
	at := u32(len(g.runs))
	for w, i in b {
		if w == 0 {continue}
		if n := u32(len(g.runs)); n > at && g.runs[n - 1][0] + g.runs[n - 1][1] == u32(i) {
			g.runs[n - 1][1] += 1
		} else {
			append(&g.runs, [2]u32{u32(i), 1})
		}
	}
	append(&g.cmds, Gsc_Cmd{pipe = .Pages, x = at, y = u32(len(g.runs)) - at})
	g.stats.snaps += 1
}
