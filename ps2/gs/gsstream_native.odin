#+build !wasm32
// The GS stream away from the web: recording it beside the software GS
// (tests/gs_stream writes the files a consumer is checked against), and
// Gss_Player, a consumer made of the software GS's own rasteriser that
// draws from the records alone, which checks that they say enough.
package ps2_gs

import "core:fmt"
import "core:math/bits"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "ps:core"

// Records the stream from now on, the software GS drawing as before.
// vram0 is local memory as the first record finds it.
gss_record_start :: proc(vram0: ^[VRAM_WORDS]u32) {
	gss_make()
	vram0^ = vram
	gss_on = true
}

// Ends the recording: the stream and the pictures shown, good until the
// next start. vram is what a consumer must end up with.
gss_record_end :: proc() -> (stream: []u32, pics: []Gss_Pic) {
	if gss.any_dirty {gss_uploads()}
	gss_close()
	gss_on = false
	return gss.out[:], gss.pics[:]
}

// A .gss file's words after the magic, in order (docs/gs-stream.md).
gss_file :: proc(vram0, vram1: []u32, stream: []u32, pics: []Gss_Pic, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u32, allocator)
	append(&b, 0x31535347, VRAM_WORDS)
	append(&b, ..vram0)
	append(&b, u32(len(stream)))
	append(&b, ..stream)
	append(&b, ..vram1)
	append(&b, u32(len(pics)))
	for p in pics {
		append(&b, p.w, p.h)
		append(&b, ..p.px)
	}
	return slice.to_bytes(b[:])
}

// A consumer with local memory of its own.
Gss_Player :: struct {
	vram:    [VRAM_WORDS]u32,
	states:  [GSS_STATES]Ctx,
	cluts:   [GSS_CLUTS][512]u32,
	pics:    [dynamic]Gss_Pic,
	rb_done: u32,
	bad:     int, // records it could not make sense of
	readbacks: int,
}

@(private = "file")
live_player: ^Gss_Player

// Streams to p, in place, from now on (gss_live with no ring): the software
// GS draws nothing, and p runs the records at each READBACK, FRAME and
// gss_local_flush.
gss_live_local :: proc(p: ^Gss_Player) {
	gss_make()
	live_player = p
	mem.zero(p, size_of(p^))
	gss.consume = proc() {
		gss_play(live_player, gss.out[:], vram[:])
		clear(&gss.out)
	}
	gss_go()
}

// Runs what is left, and stops streaming. vram is still the shadow.
gss_live_local_end :: proc() {
	if gss.any_dirty {gss_uploads()}
	gss_close()
	gss.consume()
	gss_on, gss_live = false, false
}

// The context of a STATE record's words, as decode_ctx makes one.
@(private = "file")
gss_ctx :: proc(s: []u32) -> (c: Ctx) {
	f :: proc(s: []u32, i: u32) -> bool {return s[0] & (1 << i) != 0}
	c.iip, c.tme, c.fge, c.abe, c.fst = f(s, 0), f(s, 1), f(s, 2), f(s, 3), f(s, 4)
	c.ate, c.date, c.datm, c.zte, c.zmsk = f(s, 5), f(s, 6), f(s, 7), f(s, 8), f(s, 9)
	c.pabe, c.fba, c.colclamp, c.dst_read, c.z_read, c.z_write = f(s, 10), f(s, 11), f(s, 12), f(s, 13), f(s, 14), f(s, 15)
	c.fbp, c.fbw, c.fpsm, c.fbmsk, c.fmsk, c.zbp, c.zpsm = s[1], s[2], s[3], s[4], s[5], s[6], s[7]
	c.sx0, c.sx1, c.sy0, c.sy1 = i32(s[8]), i32(s[9]), i32(s[10]), i32(s[11])
	c.atst, c.aref, c.afail, c.ztst = s[12], s[13], s[14], s[15]
	c.a, c.b, c.c, c.d, c.fix, c.scan = s[16], s[17], s[18], s[19], s[20], s[21]
	c.fogcol = {i32(s[22] & 0xff), i32(s[22] >> 8 & 0xff), i32(s[22] >> 16 & 0xff)}
	c.frow, c.zrow = row_init(c.fpsm), row_init(c.zpsm)
	if c.tme {
		t := &c.tex
		t.tcc, t.bilinear, t.flat, t.aem, t.lcm = f(s, 16), f(s, 17), f(s, 18), f(s, 19), f(s, 20)
		t.psm, t.w, t.h, t.tfx, t.cpsm, t.csa = s[24], s[25], s[26], s[27], s[28], s[29]
		t.wms, t.wmt, t.minu, t.maxu, t.minv, t.maxv = s[30], s[31], s[32], s[33], s[34], s[35]
		t.ta0, t.ta1, t.mxl, t.mmin, t.l, t.k = s[36], s[37], s[38], s[39], s[40], i32(s[41])
		for i in 0 ..< 7 {t.mtbp[i], t.mtbw[i] = s[42 + i], s[49 + i]}
		t.tbp, t.tbw = t.mtbp[0], t.mtbw[0]
		tex_wrap(t)
	}
	c.px, c.row, c.srow = px_pick(&c)
	c.tex.tc = &tc_main
	return
}

// Runs records w on p. shadow is the producer's vram, which READBACKs
// fill; it may be this package's vram.
gss_play :: proc(p: ^Gss_Player, w: []u32, shadow: []u32) {
	// The rasteriser and the texture cache read vram and clut: p's take
	// their place while it draws.
	hold := new([VRAM_WORDS]u32, core.host_allocator if core.host_allocator.procedure != nil else context.allocator)
	defer free(hold, core.host_allocator if core.host_allocator.procedure != nil else context.allocator)
	hold^ = vram
	hold_clut, on := clut, gss_on
	live := raw_data(shadow) == raw_data(vram[:])
	gss_on = false
	vram = p.vram
	tc_drop_all(&tc_main)
	state_at, clut_at := max(u32), max(u32)
	for i := 0; i < len(w); {
		op, n := Gss_Op(w[i] & 0xff), int(w[i] >> 8)
		if n == 0 || i + n > len(w) {
			p.bad += 1
			break
		}
		r := w[i:][:n]
		i += n
		switch op {
		case .Pad:
		case .State:
			if n != 66 || r[1] >= GSS_STATES {p.bad += 1;continue}
			p.states[r[1]] = gss_ctx(r[2:])
			state_at = max(u32)
		case .Clut:
			if n != 514 || r[1] >= GSS_CLUTS {p.bad += 1;continue}
			copy(p.cluts[r[1]][:], r[2:])
			clut_at = max(u32)
		case .Draw:
			@(static, rodata) per := [7]int{1, 2, 0, 3, 0, 0, 2}
			kind, nv := r[1], int(r[4])
			if kind > 6 || per[kind] == 0 || nv % per[kind] != 0 || n != 5 + 10 * nv {p.bad += 1;continue}
			c := &p.states[r[2]]
			if state_at != r[2] {
				state_at = r[2]
				tc_ctx(&tc_main, c)
			}
			if clut_at != r[3] {
				clut_at = r[3]
				clut = p.cluts[r[3]]
				clut_gen += 1
				tc_ctx(&tc_main, c)
			}
			for v := 0; v < nv; v += per[kind] {
				q: [3]Vertex
				for &e, k in q[:per[kind]] {
					a := r[5 + 10 * (v + k):]
					e = {
						x   = f32(i32(a[0])) / 16,
						y   = f32(i32(a[1])) / 16,
						z   = f64(a[2]),
						c   = {f32(a[3] & 0xff), f32(a[3] >> 8 & 0xff), f32(a[3] >> 16 & 0xff), f32(a[3] >> 24)},
						s   = transmute(f32)a[4],
						t   = transmute(f32)a[5],
						q   = transmute(f32)a[6],
						u   = transmute(f32)a[7],
						v   = transmute(f32)a[8],
						fog = transmute(f32)a[9],
					}
				}
				tc_draw(&tc_main, c, u64(kind), &q)
				raster(c, u64(kind), &q)
			}
		case .Upload:
			if n != 2 + 129 * int(r[1]) {p.bad += 1;continue}
			for b in 0 ..< int(r[1]) {
				u := r[2 + 129 * b:]
				for k in 0 ..< 64 {
					a := &vram[int(u[0]) * 64 + k]
					a^ = a^ &~ u[65 + k] | u[1 + k] & u[65 + k]
				}
				pg := u[0] >> 5
				tc_main.pending[pg / 64] |= 1 << (pg % 64)
			}
			state_at = max(u32)
		case .Copy:
			a := r[1:]
			for y in 0 ..< a[11] {
				for x in 0 ..< a[10] {
					write_raw(a[5], a[3], a[4], (a[8] + x) & 2047, (a[9] + y) & 2047, read_raw(a[2], a[0], a[1], (a[6] + x) & 2047, (a[7] + y) & 2047))
				}
			}
			page_rect(a[5], a[3], a[4], a[8], a[9], a[8] + a[10], a[9] + a[11], &tc_main.pending)
			state_at = max(u32)
		case .Readback:
			p.readbacks += 1
			for m, k in r[1:17] {
				for b := m; b != 0; b &= b - 1 {
					pg := k * 32 + int(bits.count_trailing_zeros(b))
					copy(live ? hold[pg * 2048:][:2048] : shadow[pg * 2048:][:2048], vram[pg * 2048:][:2048])
				}
			}
			p.rb_done = r[17]
		case .Scanout:
			if r[1] & 1 != 0 {
				s := Scan_Rect{r[3], r[4], r[2], r[5], r[6], int(r[7]), int(r[8])}
				scan_fill(s)
				px := make([]u32, s.w * s.h)
				for y in 0 ..< s.h {copy(px[y * s.w:][:s.w], screen[y * DISP_W:])}
				append(&p.pics, Gss_Pic{r[7], r[8], px})
			}
		case .Frame:
		case: p.bad += 1
		}
	}
	p.vram = vram
	vram = hold^
	clut = hold_clut
	clut_gen += 1
	tc_drop_all(&tc_main)
	tc_ctx(&tc_main, &ctx_cur)
	scan_ok = false
	gss_on = on
}

// The px_force of gss_nudge: pixel, its interpolated arguments moved by a
// few units in the last place.
@(private = "file")
nudge: f32

@(private = "file")
px_nudged :: proc(c: ^Ctx, x, y: i32, zf: f64, col: [4]f32, u, v: f32, lod: i32, fogf: f32) {
	z, cc, uu, vv, l, fog := zf, col, u * (1 + nudge * 4e-7), v * (1 + nudge * 4e-7), lod, fogf
	for &k in cc {k = max(k + nudge * 4e-5, 0)}
	if nudge > 0 {
		z, fog = zf * (1 + 1e-14), min(fogf * (1 + 4e-7), 255)
	}
	if !c.fst && !c.tex.lcm && !c.tex.flat {l += i32(nudge * 8)}
	pixel(c, x, y, z, cc, uu, vv, l, fog)
}

// Contexts decoded from now on move every pixel's interpolated values up (1)
// or down (-1) by a rounding error or so, or not (0): a stream that draws
// the same either way does not depend on how a consumer's floats round.
gss_nudge :: proc(by: f32) {
	nudge = by
	px_force = by != 0 ? px_nudged : nil
	ctx_key = {~u64(0), ~u64(0)}
}

// One recorded case of a test, for the .gss files (tests/gs_stream):
// gss_case_begin before its register writes, gss_case_end after them, which
// writes dir/<class>_<name>.gss.
@(private = "file")
case_vram0: ^[VRAM_WORDS]u32

gss_case_begin :: proc() {
	if case_vram0 == nil {case_vram0 = new([VRAM_WORDS]u32)}
	gss_record_start(case_vram0)
}

// Whether the case plays back right on a Gss_Player.
gss_case_end :: proc(dir, name: string) -> bool {
	stream, pics := gss_record_end()
	@(static) p: ^Gss_Player
	if p == nil {p = new(Gss_Player)}
	run :: proc(p: ^Gss_Player, stream: []u32, pics: []Gss_Pic) -> bool {
		for q in p.pics {delete(q.px)}
		delete(p.pics)
		mem.zero(p, size_of(p^))
		p.vram = case_vram0^
		shadow := make([]u32, VRAM_WORDS)
		defer delete(shadow)
		gss_play(p, stream, shadow)
		if p.bad != 0 || p.vram != vram || len(p.pics) != len(pics) {return false}
		for q, i in p.pics {
			if q.w != pics[i].w || q.h != pics[i].h || !slice.equal(q.px, pics[i].px) {return false}
		}
		return true
	}
	ok := run(p, stream, pics)
	exact := true
	for by in ([2]f32{1, -1}) {
		gss_nudge(by)
		exact = exact && run(p, stream, pics)
	}
	gss_nudge(0)
	clean, _ := strings.replace_all(name, " ", "-", context.temp_allocator)
	path := fmt.tprintf("%s/%s_%s.gss", dir, exact ? "exact" : "interp", clean)
	b := gss_file(case_vram0[:], vram[:], stream, pics)
	defer delete(b)
	if err := os.write_entire_file(path, b); err != nil {
		fmt.eprintln("gss:", path, err)
		return false
	}
	if !ok {fmt.eprintln("gss: plays back wrong:", path)}
	return ok
}
