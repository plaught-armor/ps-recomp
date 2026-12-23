// What the launcher and the loading room draw with, on an XRGB picture in
// memory: letters (core/letters.odin), panels, soft lights and shadows, and
// the round buttons, every edge a pixel soft. Colours and sizes are
// docs/look.md's; a size here is in pixels.
package launcher

import "core:math"
import "core:math/linalg"

// A picture, and the part of it that may be drawn on.
Canvas :: struct {
	px:   []u32,
	w, h: int,
}

Rect :: struct {
	x, y, w, h: int,
}

rect_has :: proc(r: Rect, x, y: int) -> bool {
	return x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h
}

// The part of r on the picture.
rect_clip :: proc(cv: Canvas, r: Rect) -> Rect {
	x0, y0 := clamp(r.x, 0, cv.w), clamp(r.y, 0, cv.h)
	return {x0, y0, clamp(r.x + r.w, x0, cv.w) - x0, clamp(r.y + r.h, y0, cv.h) - y0}
}

// c over d, a of 256.
mix :: #force_inline proc "contextless" (d, c: u32, a: u32) -> u32 {
	i := 256 - a
	rb := ((d & 0xff00ff) * i + (c & 0xff00ff) * a + 0x800080) >> 8 & 0xff00ff
	g := ((d & 0xff00) * i + (c & 0xff00) * a + 0x8000) >> 8 & 0xff00
	return rb | g
}

// t of the way from a to b, t 0..1.
ramp :: proc(a, b: Color, t: f32) -> u32 {
	return mix(u32(a), u32(b), u32(clamp(t, 0, 1) * 256))
}

// Fill r with c, alpha of it (0..1).
paint_fill :: proc(cv: Canvas, to: Rect, c: Color, alpha: f32 = 1) {
	r := rect_clip(cv, to)
	a := u32(clamp(alpha, 0, 1) * 256)
	for y in r.y ..< r.y + r.h {
		for &p in cv.px[y * cv.w + r.x:][:r.w] {
			p = mix(p, u32(c), a)
		}
	}
}

// How far (x, y) is outside r with corners of round; negative inside.
box_out :: proc(r: Rect, round, x, y: f32) -> f32 {
	half := [2]f32{f32(r.w), f32(r.h)} / 2
	q := linalg.abs([2]f32{x - f32(r.x) - half.x, y - f32(r.y) - half.y}) - half + round
	return linalg.length(linalg.max(q, [2]f32{})) + min(max(q.x, q.y), 0) - round
}

// r with corners of round, from top to bottom colour, alpha of it, and a line
// of edge_color, `edge` of it, `line` wide just inside its edge.
paint_box :: proc(cv: Canvas, r: Rect, round: f32, top, bottom: Color, alpha: f32 = 1, edge: f32 = 0, line: f32 = 1, edge_color: Color = .White) {
	v := rect_clip(cv, {r.x - 1, r.y - 1, r.w + 2, r.h + 2})
	near := int(round) + int(math.ceil(line)) + 2
	for y in v.y ..< v.y + v.h {
		c := ramp(top, bottom, f32(y - r.y) / f32(max(r.h - 1, 1)))
		inner := y >= r.y + near && y < r.y + r.h - near
		for x in v.x ..< v.x + v.w {
			p := &cv.px[y * cv.w + x]
			if inner && x >= r.x + near && x < r.x + r.w - near {
				p^ = mix(p^, c, u32(alpha * 256))
				continue
			}
			d := box_out(r, round, f32(x) + 0.5, f32(y) + 0.5)
			if d >= 0.5 {
				continue
			}
			p^ = mix(p^, c, u32(min(0.5 - d, 1) * alpha * 256))
			if edge > 0 {
				if e := max(d, -d - line); e < 0.5 {
					p^ = mix(p^, u32(edge_color), u32(min(0.5 - e, 1) * edge * 256))
				}
			}
		}
	}
}

// Colour c in an ellipse rx by ry round (cx, cy): `middle` of it there, `half`
// at `at` of the way out, none at its edge.
paint_light :: proc(cv: Canvas, cx, cy, rx, ry: f32, c: Color, middle: f32, half: f32 = -1, at: f32 = 0.5) #no_bounds_check {
	if rx <= 0 || ry <= 0 {
		return
	}
	half := middle * (1 - at) if half < 0 else half
	assert(len(cv.px) >= cv.w * cv.h)
	v := rect_clip(cv, {int(cx - rx), int(cy - ry), int(2 * rx) + 2, int(2 * ry) + 2})
	for y in v.y ..< v.y + v.h {
		dy := (f32(y) + 0.5 - cy) / ry
		for x in v.x ..< v.x + v.w {
			dx := (f32(x) + 0.5 - cx) / rx
			d2 := dx * dx + dy * dy
			if d2 >= 1 {
				continue
			}
			d := math.sqrt(d2)
			a := middle + (half - middle) * d / at if d < at else half * (1 - d) / (1 - at)
			// A step's rounding hidden by a dot pattern: a wide light has none
			// of the rings 256 steps make.
			n := a * 256 + dither(x, y)
			p := &cv.px[y * cv.w + x]
			p^ = mix(p^, u32(c), u32(clamp(n, 0, 256)))
		}
	}
}

// 0 to 1, a different one for each pixel of a 4 x 4 square.
dither :: #force_inline proc "contextless" (x, y: int) -> f32 {
	@(static, rodata)
	BAYER := [16]u8{0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5}
	return (f32(BAYER[(y & 3) * 4 + x & 3]) + 0.5) / 16
}

// A button of black plastic in r (scene.odin), u pixels a point, d of its points
// lower when pressed. How much higher than r's its top's middle is, in pixels.
paint_button :: proc(cv: Canvas, r: Rect, u: f32, d: f32 = 0) -> (up: f32) {
	HIGH :: 8
	// Room for its shadow.
	m := int(9 * u) + 1
	w, h := r.w + 2 * m, r.h + 2 * m
	t := target_make(w, h)
	half := [2]f32{f32(r.w), f32(r.h)} / 2 / u
	e := Eye{far = 3200, sn = LOW_SIN, cs = LOW_COS, k = u, mid = {f32(w) / 2, f32(h) / 2 + HIGH * u * LOW_SIN / 2}}
	slab_draw(&t, e, {half.x, half.y / LOW_COS - HIGH * 0.18}, HIGH, d, KEY_BLACK)
	paint_picture(cv, t.px, w, r.x - m, r.y - m, high = h)
	return (HIGH / 2 - d) * u * LOW_SIN
}

// Lines from point to point, `thick` wide with round ends.
paint_lines :: proc(cv: Canvas, seg: [][2][2]f32, thick: f32, c: Color, alpha: f32 = 1) {
	if len(seg) == 0 {
		return
	}
	lo, hi := seg[0][0], seg[0][0]
	for s in seg {
		for p in s {
			lo, hi = linalg.min(lo, p), linalg.max(hi, p)
		}
	}
	m := thick / 2 + 1
	v := rect_clip(cv, {int(lo.x - m), int(lo.y - m), int(hi.x - lo.x + 2 * m) + 2, int(hi.y - lo.y + 2 * m) + 2})
	for y in v.y ..< v.y + v.h {
		for x in v.x ..< v.x + v.w {
			p := [2]f32{f32(x) + 0.5, f32(y) + 0.5}
			d := max(f32)
			for s in seg {
				ab := s[1] - s[0]
				t := clamp(linalg.dot(p - s[0], ab) / max(linalg.dot(ab, ab), 1e-6), 0, 1)
				d = min(d, linalg.length(p - s[0] - ab * t))
			}
			if d -= thick / 2; d < 0.5 {
				q := &cv.px[y * cv.w + x]
				q^ = mix(q^, u32(c), u32(min(0.5 - d, 1) * alpha * 256))
			}
		}
	}
}

// A ring round (cx, cy), r to the middle of its line.
paint_ring :: proc(cv: Canvas, cx, cy, r, thick: f32, c: Color, alpha: f32 = 1) {
	m := r + thick
	v := rect_clip(cv, {int(cx - m), int(cy - m), int(2 * m) + 2, int(2 * m) + 2})
	for y in v.y ..< v.y + v.h {
		for x in v.x ..< v.x + v.w {
			d := abs(math.hypot(f32(x) + 0.5 - cx, f32(y) + 0.5 - cy) - r) - thick / 2
			if d < 0.5 {
				q := &cv.px[y * cv.w + x]
				q^ = mix(q^, u32(c), u32(min(0.5 - d, 1) * alpha * 256))
			}
		}
	}
}

// How a line of text is drawn over what is behind it.
Text_Shadow :: enum u8 {
	None,
	Drop, // a hard shadow down and to the right, as the consoles' menus have
}

@(private = "file")
Text_Ink :: struct {
	cv:   Canvas,
	c, a: u32,
}

// Draw str, its letters size pixels an em, the pen at x and the baseline at y.
// Where the pen ends.
paint_text :: proc(cv: Canvas, str: string, x: f32, y: int, size: f32, c: Color, shadow := Text_Shadow.None, bold := false, alpha: f32 = 1) -> f32 {
	if str == "" {
		return x
	}
	if shadow == .Drop {
		// Twice, so that no gap shows between it and the letters.
		d := 2 if size >= 13 else 1
		if d > 1 {
			paint_letters(cv, str, x + 1, y + d, size, .Shadow, bold, alpha * 0.63)
		}
		paint_letters(cv, str, x + f32(d), y + d, size, .Shadow, bold, alpha)
	}
	return paint_letters(cv, str, x, y, size, c, bold, alpha)
}

@(private = "file")
paint_letters :: proc(cv: Canvas, str: string, x: f32, y: int, size: f32, c: Color, bold: bool, alpha: f32) -> f32 {
	ink := Text_Ink{cv, u32(c), u32(alpha * 256)}
	return letters_draw(str, x, y, size, bold, &ink, proc(user: rawptr, l: Letter, x, y: int) {
		t := (^Text_Ink)(user)
		for ly in max(y, 0) ..< min(y + l.h, t.cv.h) {
			for lx in max(x, 0) ..< min(x + l.w, t.cv.w) {
				if v := u32(l.cover[(ly - y) * l.w + lx - x]); v != 0 {
					p := &t.cv.px[ly * t.cv.w + lx]
					p^ = mix(p^, t.c, (v + v >> 7) * t.a >> 8)
				}
			}
		}
	})
}

// Draw a picture, `side` wide and as high or `high`, whose colours are multiplied by their alpha, at
// (x, y), dimmed to `bright` of itself, but not inside `off`.
paint_picture :: proc(cv: Canvas, src: []u32, side, x, y: int, bright: f32 = 1, off := Rect{}, high := 0) #no_bounds_check {
	h := high if high > 0 else side
	assert(len(src) >= side * h && len(cv.px) >= cv.w * cv.h)
	v := rect_clip(cv, {x, y, side, h})
	b := u32(bright * 256)
	for py in v.y ..< v.y + v.h {
		row := src[(py - y) * side:][:side]
		for qx in v.x ..< v.x + v.w {
			c := row[qx - x]
			a := c >> 24
			if a == 0 || (off.w > 0 && rect_has(off, qx, py)) {
				continue
			}
			p := &cv.px[py * cv.w + qx]
			if b != 256 {
				c = ((c & 0xff00ff) * b >> 8 & 0xff00ff) | ((c & 0xff00) * b >> 8 & 0xff00)
			}
			if a == 255 {
				p^ = c & 0xffffff
				continue
			}
			i := 256 - (a + a >> 7)
			d := p^
			p^ = (((d & 0xff00ff) * i >> 8 & 0xff00ff) + (c & 0xff00ff)) | (((d & 0xff00) * i >> 8 & 0xff00) + (c & 0xff00))
		}
	}
}
