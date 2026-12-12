// The launcher's proportional font: Fira Sans Medium's printable ASCII
// outlines (sans.bin, baked by tools/sans/bake.py; SIL Open Font License,
// sans_OFL.txt), filled at any size with antialiased edges. One 9 KB file
// serves every scale, where a bitmap font would need a picture per size.
package play

import "core:encoding/endian"
import "core:math"
import "core:strings"

@(private = "file")
SANS := #load("sans.bin")

@(private = "file")
SANS_FIRST :: 32

@(private = "file")
SANS_COUNT :: 95

// The file's header: "SANS", units per em, ascender, descender, count.
@(private = "file")
SANS_HEAD :: 12

@(private = "file")
u16_at :: proc(o: int) -> int {
	v, _ := endian.get_u16(SANS[o:], .Little)
	return int(v)
}

@(private = "file")
i16_at :: proc(o: int) -> int {
	v, _ := endian.get_i16(SANS[o:], .Little)
	return int(v)
}

// The record of character c's glyph, '?' standing for one outside
// printable ASCII.
@(private = "file")
sans_glyph :: proc(c: rune) -> int {
	k := int(c) - SANS_FIRST if c >= SANS_FIRST && int(c) < SANS_FIRST + SANS_COUNT else '?' - SANS_FIRST
	v, _ := endian.get_u32(SANS[SANS_HEAD + 4 * k:], .Little)
	return int(v)
}

// Font units to pixels at em pixels an em.
@(private = "file")
sans_scale :: proc(em: int) -> f32 {
	return f32(em) / f32(u16_at(4))
}

// A line of text em pixels an em: its baseline below the line's top and the
// line's height, both whole pixels.
sans_line :: proc(em: int) -> (ascent, height: int) {
	k := sans_scale(em)
	ascent = int(math.ceil(f32(i16_at(6)) * k))
	return ascent, ascent + int(math.ceil(f32(-i16_at(8)) * k))
}

// How wide text is drawn em pixels an em, in whole pixels.
sans_width :: proc(text: string, em: int) -> int {
	k := sans_scale(em)
	w: f32
	for c in text {
		w += f32(u16_at(sans_glyph(c))) * k
	}
	return int(math.ceil(w))
}

// The longest start of text, cut at a space, that fits w pixels em pixels
// an em, and the rest after that space; all of text when it fits, and when
// no space fits, as many characters as do.
sans_break :: proc(text: string, em, w: int) -> (first, rest: string) {
	if sans_width(text, em) <= w {
		return text, ""
	}
	cut := -1
	for c, i in text {
		if c == ' ' && sans_width(text[:i], em) <= w {
			cut = i
		}
	}
	if cut > 0 {
		return text[:cut], strings.trim_left(text[cut:], " ")
	}
	end := 0
	for _, i in text {
		if i > 0 && sans_width(text[:i], em) > w {
			break
		}
		end = i
	}
	return text[:end], text[end:]
}

// text cut to fit w pixels em pixels an em, "..." ending it when cut.
sans_fit :: proc(text: string, em, w: int) -> string {
	if sans_width(text, em) <= w {
		return text
	}
	dots := sans_width("...", em)
	end := 0
	for _, i in text {
		if sans_width(text[:i], em) + dots > w {
			break
		}
		end = i
	}
	return strings.concatenate({strings.trim_right(text[:end], " "), "..."}, context.temp_allocator)
}

// Draw text into px (stride pixels a row) em pixels an em, its line's top
// left at x, y, in colour (RGB), blended over what is there by each pixel's
// coverage, clipped to px. Its width in whole pixels.
sans_draw :: proc(px: []u32, stride, x, y: int, text: string, em: int, color: u32) -> int {
	if stride <= 0 || em <= 0 {
		return 0
	}
	k := sans_scale(em)
	ascent, _ := sans_line(em)
	pen := f32(x)
	for c in text {
		g := sans_glyph(c)
		glyph_fill(px, stride, g, pen, f32(y + ascent), k, color)
		pen += f32(u16_at(g)) * k
	}
	return int(math.ceil(pen)) - x
}

// Fill glyph record g's outline, scaled by k, its origin at ox, base (y
// down), into px.
@(private = "file")
glyph_fill :: proc(px: []u32, stride, g: int, ox, base, k: f32, color: u32) {
	contours := u16_at(g + 2)
	if contours == 0 {
		return
	}
	// Its box, from every point: a curve stays inside its control points.
	x0, y0, x1, y1 := f32(1e9), f32(1e9), f32(-1e9), f32(-1e9)
	at := g + 4
	for _ in 0 ..< contours {
		n := u16_at(at)
		at += 2
		for _ in 0 ..< n {
			p := glyph_point(at, ox, base, k)
			x0, y0, x1, y1 = min(x0, p.x), min(y0, p.y), max(x1, p.x), max(y1, p.y)
			at += 4
		}
	}
	r := Raster {
		x = int(math.floor(x0)),
		y = int(math.floor(y0)),
	}
	r.w = int(math.ceil(x1)) - r.x + 2
	r.h = int(math.ceil(y1)) - r.y + 1
	r.acc = make([]f32, r.w * r.h + 2, context.temp_allocator)
	at = g + 4
	for _ in 0 ..< contours {
		n := u16_at(at)
		at += 2
		contour_fill(&r, at, n, ox, base, k)
		at += 4 * n
	}
	rows := len(px) / stride
	for py in 0 ..< r.h {
		sy := r.y + py
		if sy < 0 || sy >= rows {
			continue
		}
		sum: f32
		for qx in 0 ..< r.w {
			sum += r.acc[py * r.w + qx]
			a := min(abs(sum), 1)
			sx := r.x + qx
			if a < 1.0 / 255 || sx < 0 || sx >= stride {
				continue
			}
			o := sy * stride + sx
			px[o] = blend(px[o], color, a)
		}
	}
}

// Colour b laid over a by t (0..1), channel by channel, as XRGB.
blend :: proc(a, b: u32, t: f32) -> u32 {
	out: u32
	for sh in ([3]u32{16, 8, 0}) {
		ca, cb := f32(a >> sh & 255), f32(b >> sh & 255)
		out |= u32(ca + (cb - ca) * t + 0.5) << sh
	}
	return out
}

// A glyph's coverage being summed: signed area by pixel, a row's sum up to
// a pixel its coverage (a font-rs style accumulation).
@(private = "file")
Raster :: struct {
	acc:        []f32,
	x, y, w, h: int,
}

// The point at at in pixels, and whether it is on the curve.
@(private = "file")
glyph_point :: proc(at: int, ox, base, k: f32) -> [2]f32 {
	return {ox + f32(i16_at(at)) * k, base - f32(i16_at(at + 2) >> 1) * k}
}

@(private = "file")
point_on :: proc(at: int) -> bool {
	return i16_at(at + 2) & 1 != 0
}

// Add a contour's n points from at: straight between points on the curve, a
// quadratic through each control point, two control points in a row the
// curve's point their middle.
@(private = "file")
contour_fill :: proc(r: ^Raster, at, n: int, ox, base, k: f32) {
	if n < 2 {
		return
	}
	s := 0
	for i in 0 ..< n {
		if point_on(at + 4 * i) {
			s = i
			break
		}
	}
	start := glyph_point(at + 4 * s, ox, base, k)
	cur, ctrl := start, [2]f32{}
	curved := false
	for i in 1 ..= n {
		q := at + 4 * ((s + i) % n)
		p := glyph_point(q, ox, base, k)
		if !point_on(q) {
			if curved {
				mid := (ctrl + p) / 2
				quad_fill(r, cur, ctrl, mid)
				cur = mid
			}
			ctrl, curved = p, true
			continue
		}
		if curved {
			quad_fill(r, cur, ctrl, p)
		} else {
			line_fill(r, cur, p)
		}
		cur, curved = p, false
	}
	if curved {
		quad_fill(r, cur, ctrl, start)
	}
}

// A quadratic from a through control c to b, as lines close enough to it.
@(private = "file")
quad_fill :: proc(r: ^Raster, a, c, b: [2]f32) {
	d := a - 2 * c + b
	n := 1 + int(math.sqrt(math.sqrt(3 * (d.x * d.x + d.y * d.y))))
	prev := a
	for i in 1 ..= n {
		t := f32(i) / f32(n)
		p := (1 - t) * (1 - t) * a + 2 * t * (1 - t) * c + t * t * b
		line_fill(r, prev, p)
		prev = p
	}
}

// Add the line from a to b: in each pixel row it crosses, its signed area
// to the right of it, spread over the pixels it passes.
@(private = "file")
line_fill :: proc(r: ^Raster, a, b: [2]f32) {
	p0, p1 := a - {f32(r.x), f32(r.y)}, b - {f32(r.x), f32(r.y)}
	if abs(p0.y - p1.y) < 1e-6 {
		return
	}
	dir := f32(1)
	if p0.y > p1.y {
		p0, p1, dir = p1, p0, -1
	}
	dxdy := (p1.x - p0.x) / (p1.y - p0.y)
	x := p0.x
	if p0.y < 0 {
		x -= p0.y * dxdy
	}
	for y in max(int(p0.y), 0) ..< min(int(math.ceil(p1.y)), r.h) {
		row := y * r.w
		dy := min(f32(y + 1), p1.y) - max(f32(y), p0.y)
		xnext := x + dxdy * dy
		d := dy * dir
		lo, hi := min(x, xnext), max(x, xnext)
		lo_f := math.floor(lo)
		lo_i := int(lo_f)
		hi_c := math.ceil(hi)
		hi_i := int(hi_c)
		if lo_i < 0 || hi_i >= r.w {
			x = xnext
			continue
		}
		if hi_i <= lo_i + 1 {
			xm := 0.5 * (x + xnext) - lo_f
			r.acc[row + lo_i] += d - d * xm
			r.acc[row + lo_i + 1] += d * xm
		} else {
			s := 1 / (hi - lo)
			lo_t := lo - lo_f
			a0 := 0.5 * s * (1 - lo_t) * (1 - lo_t)
			hi_t := hi - hi_c + 1
			am := 0.5 * s * hi_t * hi_t
			r.acc[row + lo_i] += d * a0
			if hi_i == lo_i + 2 {
				r.acc[row + lo_i + 1] += d * (1 - a0 - am)
			} else {
				a1 := s * (1.5 - lo_t)
				r.acc[row + lo_i + 1] += d * (a1 - a0)
				for xi in lo_i + 2 ..< hi_i - 1 {
					r.acc[row + xi] += d * s
				}
				a2 := a1 + f32(hi_i - lo_i - 3) * s
				r.acc[row + hi_i - 1] += d * (1 - a2 - am)
			}
			r.acc[row + hi_i] += d * am
		}
		x = xnext
	}
}
