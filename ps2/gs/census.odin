#+build !wasi
// GS_CENSUS=1: a census of what a GPU GS drawing into render attachments
// (in place of today's storage buffer) would have to do, printed in the
// stats lines (STATS=1). Off, it costs one branch per pass end, per new
// state, per CLUT load, copy, upload, readback, scanout and save; nothing
// per primitive.
//
// A pass's primitives are walked when it ends (census_pass), read back
// from the mapped vertex ring. A primitive reads its frame or depth
// buffer (a reader) when the attachment's value must be fetched for it:
// color for blending, DATE, FBMSK, partial alpha-test writes, OWN and ZFB;
// depth for a depth test that is not ALWAYS (depth is kept as u32, which
// no depth format holds exactly) or an alpha test that keeps depth. In
// barrier mode a reader whose box meets the box of the primitives drawn
// since the last barrier needs a barrier first; the primitive just before
// it is skipped when the two share an edge (strips and fans), whose
// pixels never meet. Barriers are counted greedily that way.
//
// Writebacks: cz.dirty holds the pages drawn into since their target's
// last writeback, each by the target hw.owner names. A read of local
// memory (texture, CLUT, copy source, readback), a write to it (copy
// destination, upload), a draw to a dirty page in another layout (view),
// scanout or a save writes back every target dirty on its pages; the
// counts are of those events and of the targets they write back, and of
// the pixels (at scale 1) written back: of the pages primitives drew
// (cz.drawn, the rows of their boxes) and of all dirty pages (a state's
// whole scissor).
//
// Loads: cz.stale holds the pages local memory changed under an attachment
// since it last held them: drawn pages written back by another target,
// uploads and copies. A primitive drawing or depth testing over stale pages
// loads them into its attachment, unless the target that wrote them back
// is its own. Pages never changed since the census began count as already
// held: a target's first draw loads nothing.
//
// Color readers split by what a fixed-function UNORM blend could do in
// their place (census_blend), and depth readers by whether a D24/D16 depth
// test holds their values exactly. Drawn pixels are each primitive's
// triangle area cut to its box; pass pixels are the box of all a pass
// draws, which a tiler loads and stores at the pass's ends.
package ps2_gs

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:mem"

census_on: bool

@(private)
Census_Why :: enum {Tex, Clut, Copy, Read, Upload, View, Scan, Save}

@(private)
Census_Box :: [4]i32 // x0, y0, x1, y1, inclusive

@(private)
CENSUS_EMPTY :: Census_Box{max(i32), max(i32), min(i32), min(i32)}

// Greedy barrier mode: b is the box drawn since the last barrier but for
// the last primitive, l.
@(private)
Census_Greedy :: struct {
	b, l: Census_Box,
	bars: u64,
}

@(private)
Census_Target :: struct {
	key, w, h: u32,
}

// The pass being walked.
@(private)
Census_Pass :: struct {
	all:      Census_Box,
	g, gc:    Census_Greedy, // all readers, color readers only
	prev:     [6][2]f32,
	nprev:    int,
	sidx:     u32,
	st:       Hw_State,
	zfb, z:   bool,
	prims:    u64,
}

@(private)
Census :: struct {
	dirty:                  Page_Set,
	p:                      Census_Pass, // the open pass, walked so far
	open:                   bool,
	verts:                  [dynamic]Hw_Vert,
	frames:                 u64,
	wb, wb_ev:              [Census_Why]u64,
	passes, prims:          u64,
	readers, readers_c:     u64,
	meet, bars, bars_c:     u64,
	bar_max, bar_c_max:     u64,
	deep, deep_prims:       u64,
	deep_bars, deep_bars_c: u64,
	zfb:                    u64,
	fpsm, zpsm:             [5]u64, // CT32/Z32, 24, 16, 16S, other
	tgt:                    [64]Census_Target,
	ntgt:                   int,
	tgt_sum, tgt_max:       u64,
	mib_sum, mib_max:       f64,
	drawn:                  Page_Set, // dirty pages a primitive's box rows cover
	vd:                     [GS_SLOTS]int, // each slot's vertices marked in drawn
	wb_px, wb_px_span:      [Census_Why]u64, // drawn pages; all dirty pages
	wb_size:                [4]u64, // targets written back with 1, 2-8, 9-64, more pages
	wb_pg_max:              u64,
	stale:                  Page_Set,
	stale_by:               [PAGES]u32, // the target that wrote the page back
	loads, load_px:         u64,
	blend:                  [Census_Blend]u64,
	pabe, date, own:        u64,
	msk_chan, msk_bit:      u64,
	afail:                  [4]u64, // partial alpha tests, by fail mode
	ff_exact, ff_round:     u64,
	readers_z, z_ff, z_32:  u64,
	z_afail:                u64,
	area, today:            f64, // drawn pixels; their bytes on the storage path
	pass_fb, pass_z:        f64,
}

// A blend in fixed function on a UNORM target: None reads no Cd, Exact is
// bit-exact, Round and Round_As (C is As) round where the GS truncates the
// >>7 product, Shader needs the target read in the shader.
@(private)
Census_Blend :: enum {None, Exact, Round, Round_As, Shader}

@(private)
CENSUS_NONE :: max(u32) // stale_by: no target wrote the page

@(private)
cz: Census

@(private)
CENSUS_DEEP :: 32 // primitives in a deep pass

// Write back every target dirty on span's pages (alias: only those laid
// out other than key).
@(private)
census_wb :: proc(why: Census_Why, span: [2]u32, key: u32 = 0, alias := false) {
	census_catchup()
	s := Span_Walk{span[0] % PAGES, span[1]}
	hit := false
	for s.n > 0 {
		w, m := span_next(&s)
		for d := cz.dirty[w] & m; d != 0; d &= d - 1 {
			bit := u64(intrinsics.count_trailing_zeros(d))
			if cz.dirty[w] & (1 << bit) == 0 {continue} // written back with an earlier page's target
			k := hw.owner[w * 64 + u32(bit)]
			if alias && k == key {continue}
			n, all := census_flush(k)
			pw, ph := page_dims(k >> 20)
			cz.wb[why] += 1
			cz.wb_px[why] += n * u64(pw * ph)
			cz.wb_px_span[why] += all * u64(pw * ph)
			if n != 0 {cz.wb_size[n <= 1 ? 0 : n <= 8 ? 1 : n <= 64 ? 2 : 3] += 1}
			cz.wb_pg_max = max(cz.wb_pg_max, n)
			hit = true
		}
	}
	if hit {cz.wb_ev[why] += 1}
}

// Write back target key: its pages are clean, and those drawn stale for
// every other target. Returns how many pages were drawn, and dirty.
@(private)
census_flush :: proc(key: u32) -> (n, all: u64) {
	for p in u32(0) ..< PAGES {
		bit := u64(1) << (p % 64)
		if hw.owner[p] != key || cz.dirty[p / 64] & bit == 0 {continue}
		cz.dirty[p / 64] &~= bit
		all += 1
		if cz.drawn[p / 64] & bit == 0 {continue}
		cz.drawn[p / 64] &~= bit
		cz.stale[p / 64] |= bit
		cz.stale_by[p] = key
		n += 1
	}
	// pages_mark_owner skips a state drawing into the buffers it marked last
	// (own_ok): drop that so the next draw marks the written-back pages
	// again. Marking hw.dirty and hw.owner again sets what they already hold.
	hw.own_ok = false
	return
}

// Walk the slot's primitives gathered since the last call, into the open
// pass (opened here when none is). The vertex ring is mapped device
// memory, slow to read in place: it is copied once.
@(private)
census_catchup :: proc() {
	sl := &hw.slots[hw.cur]
	n := sl.nverts - cz.vd[hw.cur]
	if n < 3 {return}
	resize(&cz.verts, n)
	mem.copy(raw_data(cz.verts), &([^]Hw_Vert)(sl.verts.ptr)[cz.vd[hw.cur]], n * size_of(Hw_Vert))
	if !cz.open {
		cz.p = {all = CENSUS_EMPTY, sidx = max(u32)}
		cz.p.g = {b = CENSUS_EMPTY, l = CENSUS_EMPTY}
		cz.p.gc = cz.p.g
		cz.open = true
	}
	i := 0
	for _ in 0 ..< n { 	// each turn takes 3 or 6 vertices
		if i + 3 > n {break}
		k := census_prim_len(cz.verts[i:n])
		census_prim(&cz.p, cz.verts[i:i + k], ([^]Hw_State)(sl.states.ptr))
		i += k
	}
	cz.vd[hw.cur] += i
}

// The rows of pages a primitive drew (hw.dirty holds a state's whole
// scissor, which writes back far more than a target drew).
@(private)
census_drawn :: proc(st: ^Hw_State, f: bit_set[Hw_Flag; u32], b: Census_Box) {
	if b[3] < b[1] || b[2] < b[0] {return}
	lo, hi := u32(b[1]), u32(b[3])
	census_draw(page_span(st.fpsm, st.fbp, st.fbw, lo, hi), layout_key(st.fpsm, st.fbp, st.fbw), true)
	if .ZTE in f {
		census_draw(page_span(st.zpsm, st.zbp, st.fbw, lo, hi), layout_key(st.zpsm, st.zbp, st.fbw), .ZMSK not_in f)
	}
}

// An upload or copy changed span's pages in local memory.
@(private)
census_stale :: proc(span: [2]u32) {
	census_catchup()
	pages_mark(&cz.stale, span)
	for i in 0 ..< span[1] {cz.stale_by[(span[0] + i) % PAGES] = CENSUS_NONE}
}

// Target key draws over span (writes: not only tests it): it loads the
// pages stale for it into its attachment, and then holds them.
@(private)
census_draw :: proc(span: [2]u32, key: u32, writes: bool) {
	pw, ph := page_dims(key >> 20)
	s := Span_Walk{span[0] % PAGES, span[1]}
	n: u64
	for s.n > 0 {
		w, m := span_next(&s)
		if writes {cz.drawn[w] |= m}
		for d := cz.stale[w] & m; d != 0; d &= d - 1 {
			if cz.stale_by[w * 64 + u32(intrinsics.count_trailing_zeros(d))] != key {n += 1}
		}
		cz.stale[w] &~= m
	}
	if n != 0 {cz.loads += 1}
	cz.load_px += n * u64(pw * ph)
}

// A new state: the texture it reads and a draw over pages of another
// layout. OWN reads its own target, a texture pack's replacement no local
// memory.
@(private)
census_state :: proc(st: ^Hw_State, levels: [][2]u32, fb, z: [2]u32) {
	if st.flags & OWN_FLAG == 0 && st.flags & (1 << PACK_SHIFT) == 0 {
		for l in levels {census_wb(.Tex, l)}
	}
	fk, zk := layout_key(st.fpsm, st.fbp, st.fbw), layout_key(st.zpsm, st.zbp, st.fbw)
	census_wb(.View, fb, fk, true)
	if z[1] != 0 {census_wb(.View, z, zk, true)}
}

// A frame's end: its scanout, and the targets it drew into.
@(private)
census_frame :: proc(psm, fbp, fbw, dby: u32, h: int) {
	if h > 0 {census_wb(.Scan, page_span(psm, fbp, fbw, dby, dby + u32(h) - 1))}
	mib: f64
	for t in cz.tgt[:cz.ntgt] {mib += f64(t.w) * f64(t.h) * 4 * 9 / (1 << 20)}
	cz.frames += 1
	cz.tgt_sum += u64(cz.ntgt)
	cz.tgt_max = max(cz.tgt_max, u64(cz.ntgt))
	cz.mib_sum += mib
	cz.mib_max = max(cz.mib_max, mib)
	cz.ntgt = 0
}

@(private)
census_target :: proc(key, w, h: u32) {
	for &t in cz.tgt[:cz.ntgt] {
		if t.key == key {
			t.w, t.h = max(t.w, w), max(t.h, h)
			return
		}
	}
	if cz.ntgt < len(cz.tgt) {
		cz.tgt[cz.ntgt] = {key, w, h}
		cz.ntgt += 1
	}
}

@(private)
census_psm :: proc(psm: u32) -> int {
	switch psm & 0xf {
	case 0: return 0
	case 1: return 1
	case 2: return 2
	case 0xa: return 3
	}
	return 4
}

// The open pass ends: walk its primitives.
@(private)
census_pass :: proc() {
	census_catchup()
	if !cz.open {return}
	cz.open = false
	p := &cz.p
	cz.passes += 1
	cz.bars += p.g.bars
	cz.bars_c += p.gc.bars
	cz.bar_max = max(cz.bar_max, p.g.bars)
	cz.bar_c_max = max(cz.bar_c_max, p.gc.bars)
	if p.prims >= CENSUS_DEEP {
		cz.deep += 1
		cz.deep_prims += p.prims
		cz.deep_bars += p.g.bars
		cz.deep_bars_c += p.gc.bars
	}
	if p.zfb {cz.zfb += 1}
	if a := census_box_px(p.all); a > 0 {
		cz.pass_fb += a
		if p.z {cz.pass_z += a}
	}
}

@(private)
census_box_px :: proc(b: Census_Box) -> f64 {
	if b[2] < b[0] || b[3] < b[1] {return 0}
	return f64(b[2] - b[0] + 1) * f64(b[3] - b[1] + 1)
}

// The pixels a primitive draws: its triangles' area, at most its box.
@(private)
census_area :: proc(v: []Hw_Vert, box: Census_Box) -> f64 {
	a: f64
	for t := 0; t + 3 <= len(v); t += 3 {
		x1, y1 := f64(v[t + 1].x - v[t].x), f64(v[t + 1].y - v[t].y)
		x2, y2 := f64(v[t + 2].x - v[t].x), f64(v[t + 2].y - v[t].y)
		a += abs(x1 * y2 - x2 * y1) / 2
	}
	return min(a, census_box_px(box))
}

// Classify blend (A, B, C, D) for a fixed-function UNORM blend. The shader
// computes every Cs term exactly; the blend unit adds Cd times a factor of
// 0, 1, C or 1-C (C as SRC1 alpha or the blend constant). A C of Ad, or a
// FIX over 0x80 times Cd, has no such factor; a sum that can leave 0..255
// matches only under COLCLAMP, which the UNORM write does.
@(private)
census_blend :: proc(blend, fix: u32, clamp: bool) -> Census_Blend {
	a, b, c, d := blend & 3, blend >> 2 & 3, blend >> 4 & 3, blend >> 6 & 3
	if a == b {return d == 1 ? .Exact : .None}
	if c == 1 {return .Shader}
	kc := int(a == 1) - int(b == 1) // Cd's factor: kc * C + (d == Cd)
	if kc == 0 {
		if d != 1 {return .None}
		return clamp ? .Exact : .Shader
	}
	if c == 2 && fix > 0x80 {return .Shader}
	if kc == 1 && d == 1 {return .Shader} // Cd * (1 + C)
	// (A - B) * C + B stays between A and B: no clamp needed.
	if d != b && !clamp {return .Shader}
	return c == 0 ? .Round_As : .Round
}

// FBMSK keeps whole channels, which a color write mask can do.
@(private)
census_msk_chan :: proc(msk, psm: u32) -> bool {
	ch := psm_bits(psm) == 16 ? [4]u32{0xf8, 0xf800, 0xf8_0000, 0x8000_0000} : [4]u32{0xff, 0xff00, 0xff_0000, 0xff00_0000}
	for m in ch {
		if msk & m != 0 && msk & m != m {return false}
	}
	return true
}

// What a color reader needs, counted per cause; and whether fixed function
// could do it all, exactly or within rounding.
@(private)
census_color :: proc(st: ^Hw_State, f: bit_set[Hw_Flag; u32], part: bool) {
	bl := Census_Blend.None
	if .ABE in f {bl = census_blend(st.blend, st.fix, .COLCLAMP in f)}
	cz.blend[bl] += 1
	if .PABE in f && .ABE in f {cz.pabe += 1}
	if .DATE in f {cz.date += 1}
	own := st.flags & OWN_FLAG != 0
	if own {cz.own += 1}
	chan := true
	if st.fbmsk != 0 {
		chan = census_msk_chan(st.fbmsk, st.fpsm)
		if chan {cz.msk_chan += 1} else {cz.msk_bit += 1}
	}
	if part {cz.afail[st.afail & 3] += 1}
	ff := !(.PABE in f && .ABE in f) && !(.DATE in f) && !own && !(.ZFB in f) && chan && !(part && st.afail >= 2)
	if ff && bl <= .Exact {cz.ff_exact += 1}
	if ff && bl <= .Round_As {cz.ff_round += 1}
}

// Vertices of the primitive at v[0]: 6 for a sprite, point or line (two
// triangles sharing a diagonal, hw_draw), 3 for a triangle. A fan's two
// triangles read as one, which only joins their boxes.
@(private)
census_prim_len :: proc(v: []Hw_Vert) -> int {
	if len(v) < 6 {return 3}
	xy :: proc(a, b: Hw_Vert) -> bool {return a.x == b.x && a.y == b.y}
	if xy(v[3], v[1]) && xy(v[5], v[2]) || xy(v[3], v[0]) && xy(v[4], v[2]) {return 6}
	return 3
}

// One primitive of the pass.
@(private)
census_prim :: proc(p: ^Census_Pass, v: []Hw_Vert, states: [^]Hw_State) {
	if idx := v[0].state & 0x3fff_ffff; idx != p.sidx {
		p.sidx = idx
		p.st = states[idx]
	}
	st := &p.st
	f := transmute(bit_set[Hw_Flag; u32])(st.flags & 0xffff | st.flags & (1 << u32(Hw_Flag.ZFB)))
	part := .ATE in f && st.atst >= 2
	rc := .ABE in f || .DATE in f || st.fbmsk != 0 || st.flags & OWN_FLAG != 0 || .ZFB in f || part && st.afail >= 2
	rz := .ZTE in f && st.ztst >= 2 || part && st.afail == 1
	box := census_box(v, st)
	census_drawn(st, f, box)
	adj := census_adj(p, v)
	p.prims += 1
	cz.prims += 1
	cz.fpsm[census_psm(st.fpsm)] += 1
	if .ZTE in f {cz.zpsm[census_psm(st.zpsm)] += 1}
	if rc || rz {
		cz.readers += 1
		if census_meet(box, p.all) {cz.meet += 1}
	}
	if rc {
		cz.readers_c += 1
		census_color(st, f, part)
	}
	if rz {
		cz.readers_z += 1
		z32 := .ZTE in f && st.ztst >= 2 && census_psm(st.zpsm) == 0
		if z32 {cz.z_32 += 1}
		if part && st.afail == 1 {cz.z_afail += 1}
		if !z32 && !(part && st.afail == 1) {cz.z_ff += 1}
	}
	if .ZTE in f {p.z = true}
	a := census_area(v, box)
	cz.area += a
	bytes := 4 + (rc ? 4 : 0) + (.ZTE in f && st.ztst >= 2 ? 4 : 0) + (.ZTE in f && .ZMSK not_in f ? 4 : 0)
	cz.today += a * f64(bytes)
	census_greedy(&p.g, box, rc || rz, adj)
	census_greedy(&p.gc, box, rc, adj)
	p.all = census_union(p.all, box)
	if .ZFB in f {p.zfb = true}
	if box[3] >= box[1] {
		census_target(layout_key(st.fpsm, st.fbp, st.fbw), st.fbw * 64, u32(box[3]) + 1)
		if .ZTE in f {census_target(layout_key(st.zpsm, st.zbp, st.fbw), st.fbw * 64, u32(box[3]) + 1)}
	}
}

// The GS pixels the primitive can cover, cut to its scissor.
@(private)
census_box :: proc(v: []Hw_Vert, st: ^Hw_State) -> Census_Box {
	lo, hi := [2]f32{max(f32), max(f32)}, [2]f32{-max(f32), -max(f32)}
	for &a in v {
		lo = {min(lo.x, a.x), min(lo.y, a.y)}
		hi = {max(hi.x, a.x), max(hi.y, a.y)}
	}
	b := Census_Box{i32(math.floor(lo.x)), i32(math.floor(lo.y)), i32(math.ceil(hi.x)) - 1, i32(math.ceil(hi.y)) - 1}
	return {max(b[0], i32(st.sx0)), max(b[1], i32(st.sy0)), min(b[2], i32(st.sx1)), min(b[3], i32(st.sy1))}
}

// The primitive shares an edge (two vertices) with the last one, and keeps
// its vertices as the last.
@(private)
census_adj :: proc(p: ^Census_Pass, v: []Hw_Vert) -> bool {
	shared := 0
	for &a in v {
		for q in p.prev[:p.nprev] {
			if a.x == q.x && a.y == q.y {
				shared += 1
				break
			}
		}
	}
	p.nprev = len(v)
	for &a, i in v {p.prev[i] = {a.x, a.y}}
	// A 6-vertex primitive repeats two of its vertices.
	return shared >= (len(v) == 6 ? 4 : 2)
}

@(private)
census_greedy :: proc(g: ^Census_Greedy, box: Census_Box, reader, adj: bool) {
	if reader && (census_meet(box, g.b) || !adj && census_meet(box, g.l)) {
		g.bars += 1
		g.b = CENSUS_EMPTY
	} else {
		g.b = census_union(g.b, g.l)
	}
	g.l = box
}

@(private)
census_meet :: proc(a, b: Census_Box) -> bool {
	return a[0] <= b[2] && b[0] <= a[2] && a[1] <= b[3] && b[1] <= a[3]
}

@(private)
census_union :: proc(a, b: Census_Box) -> Census_Box {
	return {min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3])}
}

// The stats lines, per frame since the last, then a fresh count. The dirty
// pages carry over.
census_print :: proc() {
	if !census_on {return}
	f := f64(max(cz.frames, 1))
	fmt.eprintfln("stats: census/frame  passes %.1f  prims %.0f  readers %.0f color %.0f  meet %.0f  barriers %.1f color %.1f  max/pass %d color %d  deep (>=%d) passes %.1f prims %.0f barriers %.1f color %.1f  zfb passes %.2f",
		f64(cz.passes) / f, f64(cz.prims) / f, f64(cz.readers) / f, f64(cz.readers_c) / f, f64(cz.meet) / f,
		f64(cz.bars) / f, f64(cz.bars_c) / f, cz.bar_max, cz.bar_c_max, CENSUS_DEEP,
		f64(cz.deep) / f, f64(cz.deep_prims) / f, f64(cz.deep_bars) / f, f64(cz.deep_bars_c) / f, f64(cz.zfb) / f)
	fmt.eprint("stats: census writebacks/frame (events/targets)")
	for why in Census_Why {fmt.eprintf("  %v %.2f/%.2f", why, f64(cz.wb_ev[why]) / f, f64(cz.wb[why]) / f)}
	fmt.eprintfln("  targets %.1f max %d  MiB at s3 %.0f max %.0f", f64(cz.tgt_sum) / f, cz.tgt_max, cz.mib_sum / f, cz.mib_max)
	fmt.eprintfln("stats: census psm prims/frame  ct32 %.0f ct24 %.0f ct16 %.0f ct16s %.0f other %.0f  z32 %.0f z24 %.0f z16 %.0f z16s %.0f other %.0f",
		f64(cz.fpsm[0]) / f, f64(cz.fpsm[1]) / f, f64(cz.fpsm[2]) / f, f64(cz.fpsm[3]) / f, f64(cz.fpsm[4]) / f,
		f64(cz.zpsm[0]) / f, f64(cz.zpsm[1]) / f, f64(cz.zpsm[2]) / f, f64(cz.zpsm[3]) / f, f64(cz.zpsm[4]) / f)
	fmt.eprint("stats: census writeback kpx/frame (scale 1, drawn/scissor)")
	for why in Census_Why {fmt.eprintf("  %v %.1f/%.1f", why, f64(cz.wb_px[why]) / f / 1000, f64(cz.wb_px_span[why]) / f / 1000)}
	fmt.eprintfln("  targets by pages 1 %.1f 2-8 %.1f 9-64 %.1f >64 %.1f  max %d  loads %.2f kpx %.1f",
		f64(cz.wb_size[0]) / f, f64(cz.wb_size[1]) / f, f64(cz.wb_size[2]) / f, f64(cz.wb_size[3]) / f, cz.wb_pg_max,
		f64(cz.loads) / f, f64(cz.load_px) / f / 1000)
	fmt.eprintfln("stats: census color readers/frame  blend none %.0f exact %.0f round %.0f round-as %.0f shader %.0f  pabe %.0f date %.0f own %.0f  fbmsk chan %.0f bit %.0f  afail keep %.0f fb %.0f zb %.0f rgb %.0f  fixed exact %.0f round %.0f",
		f64(cz.blend[.None]) / f, f64(cz.blend[.Exact]) / f, f64(cz.blend[.Round]) / f, f64(cz.blend[.Round_As]) / f, f64(cz.blend[.Shader]) / f,
		f64(cz.pabe) / f, f64(cz.date) / f, f64(cz.own) / f, f64(cz.msk_chan) / f, f64(cz.msk_bit) / f,
		f64(cz.afail[0]) / f, f64(cz.afail[1]) / f, f64(cz.afail[2]) / f, f64(cz.afail[3]) / f, f64(cz.ff_exact) / f, f64(cz.ff_round) / f)
	fmt.eprintfln("stats: census depth readers/frame %.0f  fixed (z24/z16) %.0f  z32 %.0f  afail fb %.0f  drawn kpx %.1f  storage MB %.2f  pass kpx fb %.1f z %.1f",
		f64(cz.readers_z) / f, f64(cz.z_ff) / f, f64(cz.z_32) / f, f64(cz.z_afail) / f,
		cz.area / f / 1000, cz.today / f / 1e6, cz.pass_fb / f / 1000, cz.pass_z / f / 1000)
	dirty, drawn, vd, stale, stale_by, p, open, verts := cz.dirty, cz.drawn, cz.vd, cz.stale, cz.stale_by, cz.p, cz.open, cz.verts
	cz = {}
	cz.dirty, cz.drawn, cz.vd, cz.stale, cz.stale_by, cz.p, cz.open, cz.verts = dirty, drawn, vd, stale, stale_by, p, open, verts
}
