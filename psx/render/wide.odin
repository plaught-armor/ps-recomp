// A picture wider than the console's, for screens wider than 4:3 (not a PS1
// feature): the frame buffers drawn again with `margin` console columns more
// on each side, so a wide screen is filled by showing more of the scene
// rather than by stretching the console's picture.
//
// VRAM has no room beside the buffers (texture pages start at column 320), so
// the wide buffers live in a target of their own, laid out as VRAM is and at
// the shown target's resolution. A draw whose drawing area lies in the frame
// buffers goes there too, moved `margin` columns right; an area spanning the
// buffer's width spans the wide one's. Only the draw offset moves with the
// corners, so whatever is worked out in packet positions (see-through, door
// cuts, door pictures) holds there unchanged. Flat 2D shapes covering the
// console's width (fades, bars, gradients) are stretched over the margins
// too; textured ones (menus, text boxes) keep their size, in the middle.
//
// A polygon the game marks (packet_margin) draws in the margins only.
//
// VRAM, which textures and the game read, is not touched. The game still
// culls to the console's width unless it widens its tests (wide_margin, and
// cpu.host_wide which follows it). The target is drawn in software, beside a Vulkan hi-res target too.
package psx_render

import "core:slice"

import gte "../gte"
import io "../io"

// The columns of the console's frame buffers: 0 ..< WIDE_COLS.
WIDE_COLS :: 320
// Most columns added on each side.
WIDE_MARGIN_MAX :: 128

@(private)
wide: struct {
	// Columns added on each side; 0 off.
	margin: i32,
	t:      Target,
}

// Columns added on each side of the picture; 0 when it is the console's.
wide_margin :: proc "contextless" () -> i32 {
	return wide.margin
}

// The wide target, while wide_margin is not 0.
wide_target :: proc() -> ^Target {
	return &wide.t
}

// Draw the wide picture with `margin` columns on each side, rounded down to a
// multiple of 4 (which keeps the dither's phase); 0 turns it off. Cheap when
// nothing changes; call between frames, not inside a pass.
wide_set :: proc(margin: i32) {
	m := clamp(margin, 0, WIDE_MARGIN_MAX) &~ 3
	shift := shown_target().shift
	if m == wide.margin && (m == 0 || wide.t.shift == shift) {
		return
	}
	assert(!io.events_frozen, "the wide target changed inside a pass")
	raster_sync()
	wide_drop()
	if m == 0 {
		return
	}
	w, h := i32(VRAM_W) << shift, i32(VRAM_H) << shift
	n := int(w * h)
	t := &wide.t
	t^ = {
		shift = shift,
		w = w,
		h = h,
		unit = 1 / f32(i32(1) << shift),
		ghost = {lo = {w, h}},
	}
	// At the console's resolution the target keeps VRAM's pixels, finer ones
	// the hi-res target's, as the rasterizer tells them apart by shift.
	if shift == 0 {
		t.pix = make([]u16, n)
		t.ghost.pix = make([]u16, n)
	} else {
		t.rgb = make([]u32, n)
		t.ghost.rgb = make([]u32, n)
		t.zbuf = make([]u32, n)
		slice.fill(t.zbuf, Z_EMPTY)
	}
	t.ghost.alpha, t.ghost.z = make([]u8, n), make([]f32, n)
	t.door = make([]u8, n)
	t.walk = make([]u16, n)
	wide.margin = m
	// Start from what the buffers hold.
	wide_mirror(0, 0, WIDE_COLS, VRAM_H)
}

@(private = "file")
wide_drop :: proc() {
	t := &wide.t
	delete(t.pix)
	delete(t.rgb)
	delete(t.ghost.pix)
	delete(t.ghost.rgb)
	delete(t.ghost.alpha)
	delete(t.ghost.z)
	delete(t.door)
	delete(t.walk)
	delete(t.zbuf)
	wide = {}
}

// Whether a draw under st goes into the wide picture too: its drawing area
// lies in the frame buffers' columns.
@(private)
wide_takes :: #force_inline proc(st: ^Draw_State) -> bool {
	return wide.margin > 0 && st.x1 >= 0 && st.x1 <= st.x2 && st.x2 < WIDE_COLS
}

// Draw state st as the wide target takes it.
@(private = "file")
wide_state :: proc(st: Draw_State) -> Draw_State {
	w := st
	if w.x1 > 0 {
		w.x1 += wide.margin
	}
	w.x2 += w.x2 == WIDE_COLS - 1 ? 2 * wide.margin : wide.margin
	w.off_x += wide.margin
	return w
}

@(private = "file")
wide_env :: proc(e: ^Plot_Env) -> Plot_Env {
	// A draw outside a walk is not queued: VRAM's draws the stream still
	// holds may write the texels it reads.
	if !raster.on && stream_live() {
		raster_sync()
	}
	w := e^
	w.st = wide_state(e.st)
	return w
}

@(private = "file")
wide_vertex :: #force_inline proc(v: Vertex, dx: i32) -> Vertex {
	w := v
	w.x += dx
	w.sx += dx * gte.SUB_PIXEL
	return w
}

// Whether a draw of mode m under st may be stretched over the margins when it
// covers the console's width: flat 2D drawing across the whole buffer. A
// polygon of the scene has every corner projected (m.persp); a 2D shape can
// still take a depth from one corner that falls on a projected vertex by
// chance. BOF4's moon scene cancels an additive full-screen quad with a
// subtractive one, and when only the subtractive one took a depth, the
// margins kept the additive one's colour.
@(private = "file")
wide_stretches :: #force_inline proc(m: ^Prim_Mode, st: ^Draw_State) -> bool {
	return !m.textured && !m.persp && st.x1 == 0 && st.x2 == WIDE_COLS - 1
}

// A polygon's wide copy: its corners vs, or for a world polygon its fan. With
// `margins` (the game keeps the polygon off the console's columns), only the
// margins take it: the drawing area is cut to the strip left of the console's
// columns and the one right of them, so what the polygon leaves of the 4:3
// picture's pixels is the 4:3 picture's own.
@(private)
wide_polygon :: proc(e: ^Plot_Env, m: ^Prim_Mode, vs: []Vertex, fan: []Vertex, margins := false) {
	w := wide_env(e)
	if !margins {
		wide_polygon_draw(&w, &e.st, m, vs, fan)
		return
	}
	left, right := w, w
	left.st.x2 = min(w.st.x2, wide.margin - 1)
	right.st.x1 = max(w.st.x1, wide.margin + WIDE_COLS)
	for strip in ([2]^Plot_Env{&left, &right}) {
		if strip.st.x1 <= strip.st.x2 {
			wide_polygon_draw(strip, &e.st, m, vs, fan)
		}
	}
}

// wide_polygon's draw under wide environment w, from the console's state st.
@(private = "file")
wide_polygon_draw :: proc(w: ^Plot_Env, st: ^Draw_State, m: ^Prim_Mode, vs: []Vertex, fan: []Vertex) {
	n := wide.margin
	if len(fan) > 0 {
		first := wide_vertex(fan[0], n)
		for k in 2 ..< len(fan) {
			draw_triangle(&wide.t, w, m, first, wide_vertex(fan[k - 1], n), wide_vertex(fan[k], n))
		}
		return
	}
	if wide_feedback(m, st, vs) {
		wide_feed(w, m, vs)
		return
	}
	lo, hi := max(i32), min(i32)
	for v in vs {
		lo, hi = min(lo, v.x - st.off_x), max(hi, v.x - st.off_x)
	}
	stretch := wide_stretches(m, st) && lo <= 0 && hi >= WIDE_COLS
	q: [4]Vertex
	for v, i in vs {
		dx := n
		if stretch {
			at := v.x - st.off_x
			dx = at <= 0 ? 0 : at >= WIDE_COLS ? 2 * n : n
		}
		q[i] = wide_vertex(v, dx)
	}
	draw_triangle(&wide.t, w, m, q[0], q[1], q[2])
	if len(vs) == 4 {
		draw_triangle(&wide.t, w, m, q[1], q[2], q[3])
	}
}

// Columns a frame buffer drawn over itself may be off its own place: a blur or
// a haze moves it a few pixels, BOF4's encounter swirl up to 26 at its corners
// by its last step (the angle grows each step), so a wide one is not dropped
// from the margins half way through.
@(private = "file")
FEEDBACK_SLACK :: 32

// Columns a feedback quad's side may lie off the console's edge to count as
// at it. Kept tight: a quad away from the edge (a see-through shape's piece)
// must not get a strip across the margin. A mesh turning about the centre,
// the swirl, always has one corner of each side out past the edge.
@(private = "file")
FEEDBACK_EDGE :: 4

// Whether quad vs lays a frame buffer over itself, as a game does to blur or
// haze its last picture. Read from VRAM it can only cover the console's
// columns; read from the wide buffers, the margins too. At the console's
// resolution only, where the wide target holds VRAM's kind of pixel.
@(private = "file")
wide_feedback :: proc(m: ^Prim_Mode, st: ^Draw_State, vs: []Vertex) -> bool {
	if wide.t.shift != 0 || !m.textured || len(vs) != 4 || st.tp != 2 || st.tex_x >= WIDE_COLS || st.x1 != 0 || st.x2 != WIDE_COLS - 1 {
		return false
	}
	for v in vs {
		if abs(st.tex_x + v.u - (v.x - st.off_x)) > FEEDBACK_SLACK {
			return false
		}
	}
	return true
}

// Vertex v moved dx columns and dy rows.
@(private = "file")
wide_nudge :: #force_inline proc(v: Vertex, dx, dy: i32) -> Vertex {
	w := v
	w.x += dx
	w.y += dy
	w.sx += dx * gte.SUB_PIXEL
	w.sy += dy * gte.SUB_PIXEL
	return w
}

// Corner q of a quad's side p to q, shift columns on in the wide picture and
// run columns further along the side: the side's own line continued, where it
// is and what it reads. A turned mesh's sides lean, and a corner moved
// straight across would shear what the quad reads; a quad that copies the
// buffer onto itself reads its own place along any side.
@(private = "file")
wide_along :: proc(p, q: Vertex, shift, run: i32) -> Vertex {
	dx := q.x - p.x
	if abs(dx) < 8 {
		// Too upright to follow: straight across.
		r := wide_nudge(q, shift + run, 0)
		r.u += run
		return r
	}
	r := wide_nudge(q, shift + run, run * (q.y - p.y) / dx)
	r.u += run * (q.u - p.u) / dx
	r.v += run * (q.v - p.v) / dx
	return r
}

// A quad's top side p to q, reading the buffer's first row, or its bottom
// side, reading its last, lies off the drawing area's edge when the mesh
// turns, and the quad leaves the strip between them undrawn: it keeps a
// picture from long before, a line of the field along the swirl's bottom. The
// strip is drawn as the side's own row, repeated out to the edge.
@(private = "file")
wide_strip :: proc(w: ^Plot_Env, m: ^Prim_Mode, p, q: Vertex, bottom: bool) {
	st := &w.st
	edge := bottom ? st.y2 : st.y1
	last := st.y2 - st.y1
	to := edge
	vs := [2]Vertex{p, q}
	for i in 0 ..< 2 {
		v := vs[i]
		if (bottom ? last - v.v : v.v) > FEEDBACK_EDGE || abs(v.v - (v.y - st.y1)) > FEEDBACK_SLACK {
			return
		}
		to = bottom ? max(to, v.y) : min(to, v.y)
	}
	if (bottom ? min(p.y, q.y) >= edge : max(p.y, q.y) <= edge) {
		return
	}
	// A row past the edge: the area cuts it.
	to += bottom ? 1 : -1
	p2, q2 := wide_nudge(p, 0, to - p.y), wide_nudge(q, 0, to - q.y)
	if bottom {
		draw_triangle(&wide.t, w, m, p, q, p2)
		draw_triangle(&wide.t, w, m, q, p2, q2)
	} else {
		draw_triangle(&wide.t, w, m, p2, q2, p)
		draw_triangle(&wide.t, w, m, q2, p, q)
	}
}

// Whether two vertices lie at one place.
@(private = "file")
wide_same :: #force_inline proc(a, b: Vertex) -> bool {
	return a.x == b.x && a.y == b.y
}

// wide_polygon for a wide_feedback quad (corners top left, top right, bottom
// left, bottom right) under wide state w: itself, and beside whichever of its
// sides lies at the console's edge, a quad out to the wide picture's. A
// triangle (the GTE's fourth corner repeats the third) has no sides to follow,
// and its corners are swept straight across.
@(private = "file")
wide_feed :: proc(w: ^Plot_Env, m: ^Prim_Mode, vs: []Vertex) {
	n := wide.margin
	wm := m^
	wm.from_wide = true
	// The buffer read must be drawn, and these drawn before it changes again.
	raster_sync()
	defer raster_sync()
	off := w.st.off_x - n
	page := w.st.tex_x
	real := !(wide_same(vs[0], vs[1]) || wide_same(vs[2], vs[3]) || wide_same(vs[0], vs[2]) || wide_same(vs[1], vs[3]))
	quad :: proc(w: ^Plot_Env, m: ^Prim_Mode, a, b, c, d: Vertex, strips: bool) {
		draw_triangle(&wide.t, w, m, a, b, c)
		draw_triangle(&wide.t, w, m, b, c, d)
		if strips {
			wide_strip(w, m, a, b, false)
			wide_strip(w, m, c, d, true)
		}
	}
	// A column of VRAM is n further right in the wide buffers.
	w.st.tex_x = page + n
	quad(w, &wm, wide_vertex(vs[0], n), wide_vertex(vs[1], n), wide_vertex(vs[2], n), wide_vertex(vs[3], n), real)
	right := max(vs[1].x, vs[3].x) - off >= WIDE_COLS - FEEDBACK_EDGE
	left := min(vs[0].x, vs[2].x) - off <= FEEDBACK_EDGE
	if !real {
		if right {
			// Out to the far edge. A page's 256 columns end 255 - u past the
			// quad, short of the margin for one that already reads far along
			// its page: the page then moves right in whole 64-column steps, as
			// far as the lowest u allows, and u back by the same, so the
			// texels read stay the same ones.
			reach := n + WIDE_COLS - (vs[1].x - off)
			top, low := max(vs[1].u, vs[3].u), min(vs[1].u, vs[3].u)
			slide := min((max(top + reach - 255, 0) + 63) / 64 * 64, low / 64 * 64)
			d := min(reach, 255 - top + slide)
			w.st.tex_x = page + n + slide
			a, c := wide_vertex(vs[1], n), wide_vertex(vs[3], n)
			a.u, c.u = a.u - slide, c.u - slide
			b, e := wide_vertex(vs[1], n + d), wide_vertex(vs[3], n + d)
			b.u, e.u = b.u + d - slide, e.u + d - slide
			quad(w, &wm, a, b, c, e, false)
		}
		if left {
			// A texture coordinate cannot go below 0: the page stays, and the
			// side moved out reads n columns less than the side it meets.
			w.st.tex_x = page
			b, e := wide_vertex(vs[0], n), wide_vertex(vs[2], n)
			b.u, e.u = b.u + n, e.u + n
			quad(w, &wm, wide_vertex(vs[0], 0), b, wide_vertex(vs[2], 0), e, false)
		}
		return
	}
	if right {
		// Out to the far edge from the corner of the two that is the shorter of
		// it (the sides lean: the swirl's by 36 columns at the last step): the
		// quad runs on along its top and bottom sides, the other corner goes
		// past the edge, and the drawing area cuts it. A page's 256 columns end
		// 255 - u past the quad, short of the margin for one that already reads
		// far along its page (the swirl's, up to u 191): the page then moves
		// right in whole 64-column steps, as far as the lowest u allows, and u
		// back by the same, so the texels read stay the same ones. The texels
		// end with the wide buffer: what is left of the distance is stretched
		// over them.
		reach := n + WIDE_COLS - (min(vs[1].x, vs[3].x) - off) + 2
		if reach > 0 {
			b, e := wide_along(vs[0], vs[1], n, reach), wide_along(vs[2], vs[3], n, reach)
			low := min(vs[1].u, vs[3].u)
			slide := min((max(max(b.u, e.u) - 255, 0) + 63) / 64 * 64, low / 64 * 64)
			tex_x := page + n + slide
			w.st.tex_x = tex_x
			umax := min(255, WIDE_COLS + 2 * n - 1 - tex_x)
			a, c := wide_vertex(vs[1], n), wide_vertex(vs[3], n)
			a.u, c.u = a.u - slide, c.u - slide
			b.u, e.u = clamp(b.u - slide, 0, umax), clamp(e.u - slide, 0, umax)
			b.v, e.v = clamp(b.v, 0, 255), clamp(e.v, 0, 255)
			quad(w, &wm, a, b, c, e, true)
		}
	}
	if left {
		// The same out to the left edge: a texture coordinate cannot go below
		// 0, so the page moves left by as much as the far corners need (and the
		// wide buffer has), u forward by the same.
		reach := n + max(vs[0].x, vs[2].x) - off + 2
		if reach > 0 {
			b, e := wide_along(vs[1], vs[0], n, -reach), wide_along(vs[3], vs[2], n, -reach)
			top := max(max(vs[0].u, vs[2].u), max(b.u, e.u))
			slide := clamp(-min(b.u, e.u), 0, max(min(page + n, 255 - top), 0))
			w.st.tex_x = page + n - slide
			a, c := wide_vertex(vs[0], n), wide_vertex(vs[2], n)
			a.u, c.u = a.u + slide, c.u + slide
			b.u, e.u = clamp(b.u + slide, 0, 255), clamp(e.u + slide, 0, 255)
			b.v, e.v = clamp(b.v, 0, 255), clamp(e.v, 0, 255)
			quad(w, &wm, b, a, e, c, true)
		}
	}
}

@(private)
wide_rect :: proc(e: ^Plot_Env, m: ^Prim_Mode, x, y, w, h, r, g, b, u, v: i32) {
	env := wide_env(e)
	x, w := x, w
	at := x - e.st.off_x
	if wide_stretches(m, &e.st) && at <= 0 && at + w >= WIDE_COLS {
		w += 2 * wide.margin
	} else {
		x += wide.margin
	}
	rect_issue(&wide.t, &env, m, x, y, w, h, r, g, b, u, v)
}

@(private)
wide_line :: proc(e: ^Plot_Env, m: ^Prim_Mode, a, b: Vertex) {
	w := wide_env(e)
	line_issue(&wide.t, &w, m, wide_vertex(a, wide.margin), wide_vertex(b, wide.margin))
}

// A fill (GP0 02) of VRAM area x, y, w x h: across a buffer's whole width it
// fills the margins too.
@(private)
wide_fill :: proc(x, y, w, h: i32, c: u16) {
	if wide.margin == 0 || x >= WIDE_COLS {
		return
	}
	f := Fill{x = x + wide.margin, y = y, w = min(x + w, WIDE_COLS) - x, h = h, c = c}
	if x == 0 && w >= WIDE_COLS {
		f.x, f.w = 0, WIDE_COLS + 2 * wide.margin
	}
	fill_target(&f, &wide.t)
}

// Set n target pixels of the wide target from column x of row to black.
@(private = "file")
wide_clear :: proc(row, x, n: i32) {
	t := &wide.t
	if t.shift == 0 {
		slice.zero(t.pix[row * t.w + x:][:n])
	} else {
		slice.zero(t.rgb[row * t.w + x:][:n])
	}
}

// Copy VRAM's pixels x, y, w x h that lie in the frame buffers' columns into
// the wide target, as an upload puts them there; rows across a buffer's whole
// width clear the margins beside them.
@(private)
wide_mirror :: proc(x, y, w, h: i32) #no_bounds_check {
	if wide.margin == 0 {
		return
	}
	x0, x1 := clamp(x, 0, WIDE_COLS), clamp(x + w, 0, WIDE_COLS)
	y0, y1 := clamp(y, 0, VRAM_H), clamp(y + h, 0, VRAM_H)
	if x0 >= x1 || y0 >= y1 {
		return
	}
	t := &wide.t
	k := t.shift
	n := wide.margin
	for row in y0 << k ..< y1 << k {
		src := vram[(row >> k) * VRAM_W:]
		at := row * t.w + n << k
		for col in x0 << k ..< x1 << k {
			if k == 0 {
				t.pix[at + col] = src[col]
			} else {
				t.rgb[at + col] = hi_pixel(src[col >> k])
			}
		}
		if x0 == 0 && x1 == WIDE_COLS {
			wide_clear(row, 0, n << k)
			wide_clear(row, (n + WIDE_COLS) << k, n << k)
		}
	}
}

// move_image's copy, for a destination in the frame buffers' columns: from the
// wide buffers when the source is theirs, margins and all across the whole
// width, else from VRAM. Call before VRAM is moved.
@(private)
wide_move :: proc(sx, sy, dx, dy, w, h: i32) #no_bounds_check {
	if wide.margin == 0 || dx >= WIDE_COLS {
		return
	}
	t := &wide.t
	k := t.shift
	n := wide.margin
	dw := min(dx + w, WIDE_COLS) - dx
	whole := dx == 0 && dw == WIDE_COLS
	if sx + dw <= WIDE_COLS {
		from, to, count := (sx + n) << k, (dx + n) << k, dw << k
		if whole && sx == 0 {
			from, to, count = 0, 0, (WIDE_COLS + 2 * n) << k
		}
		for y in 0 ..< h << k {
			s := ((sy << k + y) & (t.h - 1)) * t.w + from
			d := ((dy << k + y) & (t.h - 1)) * t.w + to
			if k == 0 {
				copy(t.pix[d:][:count], t.pix[s:][:count])
			} else {
				copy(t.rgb[d:][:count], t.rgb[s:][:count])
			}
		}
		return
	}
	for y in 0 ..< h << k {
		src := vram[((sy + y >> k) & (VRAM_H - 1)) * VRAM_W:]
		row := (dy << k + y) & (t.h - 1)
		at := row * t.w + (dx + n) << k
		for x in 0 ..< dw << k {
			c := src[(sx + x >> k) & (VRAM_W - 1)]
			if k == 0 {
				t.pix[at + x] = c
			} else {
				t.rgb[at + x] = hi_pixel(c)
			}
		}
		if whole {
			wide_clear(row, 0, n << k)
			wide_clear(row, (n + WIDE_COLS) << k, n << k)
		}
	}
}

// Whether a copy is a grab the wide buffers serve: from the frame buffer being
// drawn, starting left of the console's right edge, into texture memory. An
// effect that draws itself with a picture of what is behind it (a see-through
// monster) copies a box around itself this way. `sx` is the source column as
// the command gives it, signed; a box wholly right of the console's columns
// cannot be told from a copy between textures.
@(private)
wide_grabs :: #force_inline proc(sx, sy, dx: i32) -> bool {
	return wide_takes(&gpu) && dx >= WIDE_COLS && sx < WIDE_COLS && sy >= gpu.y1 && sy <= gpu.y2
}

// A grab's columns from the wide buffers (wide_grabs), after VRAM is moved. A
// game culling to the wide picture asks for boxes off the console's screen,
// where VRAM has texture pages (left of column 0 it wraps round to the last
// ones), which showed as noise in the margins: the columns past the console's
// take the margins instead, and what lies past a margin its outermost column.
// The console's own screen never shows what samples them. In a pass that
// leaves VRAM undrawn (hi_only) the console's columns come from here too.
@(private)
wide_grab :: proc(sx, sy, dx, dy, w, h: i32) #no_bounds_check {
	whole := hi_only.on
	if !whole && sx >= 0 && sx + w <= WIDE_COLS {
		return
	}
	raster_sync()
	t := &wide.t
	k := t.shift
	last := WIDE_COLS + 2 * wide.margin - 1
	for y in 0 ..< h {
		from := (((sy + y) & (VRAM_H - 1)) << k) * t.w
		to := vram_row(dy + y)
		for x in 0 ..< w {
			at := sx + x
			if !whole && at >= 0 && at < WIDE_COLS {
				continue
			}
			col := from + clamp(at + wide.margin, 0, last) << k
			vram[to + ((dx + x) & (VRAM_W - 1))] = k == 0 ? t.pix[col] : lo_pixel(t.rgb[col])
		}
	}
}

// Lay the wide target's ghost layer over it (gpu_ghost_flush).
@(private)
wide_ghost_flush :: proc() {
	if wide.margin == 0 {
		return
	}
	raster_sync_ghosts()
	g := &wide.t.ghost
	if g.lo.x >= g.hi.x || g.lo.y >= g.hi.y {
		return
	}
	if wide.t.shift == 0 {
		raster_wait()
		ghost_rows(u16, &wide.t, g.lo.y, g.hi.y, g.lo.x, g.hi.x)
	} else {
		raster_parallel(proc(band, bands: i32, data: rawptr) {
				t := (^Target)(data)
				y0, y1 := band_run(t.ghost.lo.y, t.ghost.hi.y, band, bands)
				ghost_rows(u32, t, y0, y1, t.ghost.lo.x, t.ghost.hi.x)
			}, &wide.t)
	}
	g.lo, g.hi = {wide.t.w, wide.t.h}, {0, 0}
}

// lay_picture's copy for the wide target, under the draw state it takes.
@(private)
wide_lay :: proc(p: ^Lay, door: u8, outside: Maybe(u8)) {
	if !wide_takes(&gpu) {
		return
	}
	saved := gpu
	gpu = wide_state(gpu)
	picture_lay(&wide.t, p, door, outside)
	gpu = saved
}

// A frozen-time pass draws into the wide buffers too: keep them over it.
wide_pass_save :: proc(p: ^Pass) {
	clear(&p.wide)
	if wide.margin == 0 {
		return
	}
	raster_sync()
	for row in 0 ..< VRAM_H << wide.t.shift {
		append(&p.wide, ..wide_row(i32(row)))
	}
}

wide_pass_restore :: proc(p: ^Pass) {
	if wide.margin == 0 || len(p.wide) == 0 {
		return
	}
	raster_sync()
	rows := i32(VRAM_H) << wide.t.shift
	n := len(wide_row(0))
	if len(p.wide) != int(rows) * n {
		return
	}
	for row in 0 ..< rows {
		copy(wide_row(row), p.wide[int(row) * n:][:n])
	}
}

// The bytes of target row `row` that the wide buffers cover.
@(private = "file")
wide_row :: proc(row: i32) -> []u8 {
	t := &wide.t
	n := (WIDE_COLS + 2 * wide.margin) << t.shift
	if t.shift == 0 {
		return slice.to_bytes(t.pix[row * t.w:][:n])
	}
	return slice.to_bytes(t.rgb[row * t.w:][:n])
}
