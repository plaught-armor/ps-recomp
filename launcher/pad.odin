package launcher

import "core:math"

// The pictures of the touch controls (docs/look.md, The controllers). Where a
// button is and what answers is the host's own; this fills a w x h picture with
// one part of the pad.
Pad_Part :: enum u8 {
	Cross,
	Circle,
	Square,
	Triangle,
	Up,
	Right,
	Down,
	Left,
	L1,
	R1,
	L2,
	R2,
	L3,
	R3,
	Select,
	Start,
	Hollow, // behind the d-pad and the face buttons
	Ring, // a stick's
	Knob,
	Menu, // a small light with its word
	Body, // the pad's own, behind everything
}

Pad_Skin :: enum u8 {
	PS1, // light grey, else black
	Over, // over the picture: seen through
}

@(private = "file")
PAD_TEXT := #partial [Pad_Part]string {
	.L1     = "L1",
	.R1     = "R1",
	.L2     = "L2",
	.R2     = "R2",
	.L3     = "L3",
	.R3     = "R3",
	.Select = "SELECT",
	.Start  = "START",
	.Menu   = "MENU",
}

// What a button is made of: a grey pad's are dark; over the picture, where no
// grey body tells a PS1 disc's, they are grey themselves.
@(private = "file")
Look :: enum {
	PS2,
	PS1,
	PS1_Over,
}

// How large a button is in its picture, the rest its shadow and its ring.
PAD_ROOM :: 1.16

// Draw part into out, w x h of alpha, red, green, blue from the high bits, not
// multiplied. It is painted on black and on white, whose difference is what
// shows through, so every way of painting serves here too.
pad_art :: proc(out: []u32, w, h: int, part: Pad_Part, skin: bit_set[Pad_Skin], held: bool) {
	if w <= 0 || h <= 0 || len(out) < w * h {
		return
	}
	white := make([]u32, w * h, context.temp_allocator)
	for &p, i in out[:w * h] {
		p, white[i] = 0, 0xffffff
	}
	draw_part({out, w, h}, part, skin, held)
	draw_part({white, w, h}, part, skin, held)
	clear_picture(out, white, w * h)
	if .Over in skin && part != .Body {
		// Six tenths of it, and more of a button held.
		k: u32 = 218 if held else 154
		for &p in out[:w * h] {
			p = p & 0xffffff | (p >> 24 * k >> 8) << 24
		}
	}
}

// From the same picture painted on black and on white, that picture with its
// opacity, into black.
@(private)
clear_picture :: proc(black, white: []u32, n: int) {
	for i in 0 ..< n {
		b, w := black[i], white[i]
		// The channel that shows the most is the nearest.
		through := max(int(w >> 16 & 255) - int(b >> 16 & 255), int(w >> 8 & 255) - int(b >> 8 & 255), int(w & 255) - int(b & 255), 0)
		a := u32(255 - min(through, 255))
		c: u32
		if a > 0 {
			for shift in ([3]uint{16, 8, 0}) {
				c |= min(((b >> shift & 255) * 255 + a / 2) / a, 255) << shift
			}
		}
		black[i] = a << 24 | c
	}
}

@(private = "file")
draw_part :: proc(cv: Canvas, part: Pad_Part, skin: bit_set[Pad_Skin], held: bool) {
	ps1 := .PS1 in skin
	look := Look.PS2 if !ps1 else .PS1_Over if .Over in skin else .PS1
	w, h := f32(cv.w), f32(cv.h)
	cx, cy := w / 2, h / 2
	r := min(w, h) / 2 / PAD_ROOM
	line := max(r * 0.05, 1)
	switch part {
	case .Cross, .Circle, .Square, .Triangle:
		button(cv, round_button(cx, cy, r), look, held)
		FACES := [4]Face{.Cross, .Circle, .Square, .Triangle}
		k: f32 = 1.12 if held else 1
		if ps1 && .Over in skin {
			draw_symbol(cv, FACES[part], cx, cy, r * 0.47 * k, max(r * 0.2, 3), under = true)
		}
		draw_symbol(cv, FACES[part], cx, cy, r * 0.47 * k, max(r * 0.105, 1.5) * k)
	case .Up, .Right, .Down, .Left:
		// A key that points at the middle of the four.
		DIRS := [4][2]f32{{0, -1}, {1, 0}, {0, 1}, {-1, 0}}
		d := DIRS[int(part) - int(Pad_Part.Up)]
		dpad_key(cv, d, look, held)
	case .L1, .R1, .L2, .R2, .L3, .R3, .Select, .Start, .Menu:
		bw, bh := w / PAD_ROOM, h / PAD_ROOM
		if part == .L3 || part == .R3 {
			bw, bh = min(bw, bh), min(bw, bh)
		}
		small := part == .Select || part == .Start || part == .Menu
		b := Rect{int(cx - bw / 2 + 0.5), int(cy - bh / 2 + 0.5), int(bw), int(bh)}
		round := min(bh * 0.3, bw * 0.3)
		word := PAD_TEXT[part]
		ink := Color.Pad_Word
		if small {
			// The word above, the button under it.
			size := min(bh * 0.4, bw * 0.24)
			if ps1 && .Over not_in skin {
				ink = .Pad_Word_PS1
			}
			tw := letters_width(word, size, true)
			paint_text(cv, word, cx - tw / 2, b.y + int(size * 0.85), size, ink, .None if ink == .Pad_Word_PS1 else .Drop, bold = true)
			b.y += int(size * 1.25)
			b.h -= int(size * 1.25)
			mid := f32(b.y) + f32(b.h) / 2
			bar := min(f32(b.h) * 0.62, bw * 0.3)
			#partial switch part {
			case .Start:
				// A small triangle that points right.
				t := bar * 0.62
				button(cv, {n = 3, p = {{cx - t * 0.8, mid - t}, {cx + t, mid}, {cx - t * 0.8, mid + t}, {}, {}}, round = t * 0.16}, look, held)
			case .Select:
				button(cv, {r = {int(cx - bar * 1.2), int(mid - bar / 2), int(bar * 2.4), int(bar)}, round = bar * 0.22}, look, held)
			case:
				button(cv, round_button(cx, mid, bar * 0.6), look, held)
				paint_light(cv, cx, mid, bar * 0.45, bar * 0.45, .Triangle, 1, 0.75 if held else 0.45, 0.45)
			}
			return
		}
		button(cv, {r = b, round = bh / 2 if part == .L3 || part == .R3 else round}, look, held)
		size := min(bh * 0.42, bw * 0.4)
		paint_text(cv, word, cx - letters_width(word, size, true) / 2, int(cy + size * 0.36), size, .Pad_Word_PS1 if look == .PS1_Over && !held else .White if held else .Pad_Word, .None if look == .PS1_Over && !held else .Drop, bold = true)
	case .Hollow:
		// The light its lower edge catches, then the hollow.
		r = min(w, h) / 2 - 2
		paint_ring(cv, cx, cy + 1, r - 0.5, max(r * 0.02, 1), .White, 0.56 if ps1 else 0.17)
		paint_light(cv, cx, cy, r, r, .Black, 0.16 if ps1 else 0.42, 0.22 if ps1 else 0.5, 0.94)
	case .Ring:
		paint_light(cv, cx, cy, r, r, .Black, 0.35, 0.45, 0.94)
		paint_ring(cv, cx, cy, r - line, max(r * 0.03, 1.5), .White, 0.5)
	case .Knob:
		button(cv, round_button(cx, cy, r), look, false)
		paint_ring(cv, cx, cy, r * 0.72, max(r * 0.05, 1), .White, 0.16)
	case .Body:
		BLACK := [3]Color{.Pad_0, .Pad_1, .Pad_2}
		GREY := [3]Color{.Pad_0_PS1, .Pad_1_PS1, .Pad_2_PS1}
		c := GREY if ps1 else BLACK
		mid: f32 = 0.45 if ps1 else 0.4
		for y in 0 ..< cv.h {
			t := (f32(y) + 0.5) / h
			a := ramp(c[0], c[1], t / mid) if t < mid else ramp(c[1], c[2], (t - mid) / (1 - mid))
			for &p in cv.px[y * cv.w:][:cv.w] {
				p = a
			}
		}
		paint_fill(cv, {0, 0, cv.w, max(int(h * 0.003), 1)}, .White, 0.5 if ps1 else 0.12)
	}
}

// A box with round corners, or a convex outline of n points with them.
@(private = "file")
Shape :: struct {
	r:     Rect,
	p:     [5][2]f32,
	n:     int,
	round: f32,
}

// How far (x, y) is outside s; negative inside.
@(private = "file")
shape_out :: proc(s: Shape, x, y: f32) -> f32 {
	if s.n == 0 {
		return box_out(s.r, s.round, x, y)
	}
	at := [2]f32{x, y}
	d, inside := max(f32), true
	for i in 0 ..< s.n {
		a, b := s.p[i], s.p[(i + 1) % s.n]
		e, v := b - a, at - a
		t := clamp((v.x * e.x + v.y * e.y) / max(e.x * e.x + e.y * e.y, 1e-6), 0, 1)
		q := v - e * t
		d = min(d, q.x * q.x + q.y * q.y)
		inside &&= e.x * v.y - e.y * v.x >= 0
	}
	d = math.sqrt(d)
	return (-d if inside else d) - s.round
}

// Its box, and how large it is.
@(private = "file")
shape_box :: proc(s: Shape) -> (lo, hi: [2]f32) {
	if s.n == 0 {
		return {f32(s.r.x), f32(s.r.y)}, {f32(s.r.x + s.r.w), f32(s.r.y + s.r.h)}
	}
	lo, hi = s.p[0], s.p[0]
	for i in 1 ..< s.n {
		p := s.p[i]
		lo, hi = {min(lo.x, p.x), min(lo.y, p.y)}, {max(hi.x, p.x), max(hi.y, p.y)}
	}
	return lo - s.round, hi + s.round
}

// A button's body: the light at its upper left, or when held a dark one lit
// from below with a light ring round it that a thumb does not hide.
@(private = "file")
button :: proc(cv: Canvas, s: Shape, look: Look, held: bool) {
	lo, hi := shape_box(s)
	w, h := hi.x - lo.x, hi.y - lo.y
	least := min(w, h)
	line := max(least * 0.03, 1)
	soft := max(least * 0.09, 2)
	LIGHT := [Look][3]Color {
		.PS2      = {.Key_0, .Key_1, .Key_2},
		.PS1      = {.Key_0_PS1, .Key_1_PS1, .Key_2_PS1},
		.PS1_Over = {.Pad_0_PS1, .Pad_1_PS1, .Pad_2_PS1},
	}
	c := LIGHT[look]
	edge: f32 = 0.8 if look == .PS2 else 0.4
	far := math.sqrt(w * w + h * h) * 0.72
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			fx, fy := f32(x) + 0.5, f32(y) + 0.5
			q := &cv.px[y * cv.w + x]
			d := shape_out(s, fx, fy)
			if held {
				// The ring.
				if e := abs(d - soft * 0.55) - soft * 0.45; e < 0.5 {
					q^ = mix(q^, 0xffffff, u32(min(0.5 - e, 1) * 0.88 * 256))
				}
			} else if e := shape_out(s, fx, fy - line * 1.5); e < soft {
				// The shadow, a little lower.
				t := clamp(1 - (e + soft) / (2 * soft), 0, 1)
				q^ = mix(q^, 0, u32(t * t * (3 - 2 * t) * 0.7 * 256))
			}
			if d >= 0.5 {
				continue
			}
			dx, dy := fx - lo.x - 0.36 * w, fy - lo.y - 0.26 * h
			if held {
				dx, dy = fx - lo.x - 0.5 * w, fy - lo.y - 1.05 * h
			}
			t := min(math.sqrt(dx * dx + dy * dy) / far, 1)
			body := ramp(c[0], c[1], t / 0.6) if t < 0.6 else ramp(c[1], c[2], (t - 0.6) / 0.4)
			if held {
				body = mix(body, 0, 100)
			}
			q^ = mix(q^, body, u32(min(0.5 - d, 1) * 256))
			// Its edge, and the light the top of it catches.
			if e := d + line; e > -0.5 {
				q^ = mix(q^, 0, u32(clamp(e + 0.5, 0, 1) * edge * min(0.5 - d, 1) * 256))
			} else if e = d + 2 * line; e > -0.5 && !held && fy < lo.y + h * 0.5 {
				q^ = mix(q^, 0xffffff, u32(clamp(e + 0.5, 0, 1) * 0.24 * (1 - (fy - lo.y) / (h * 0.5)) * 256))
			}
		}
	}
}

@(private = "file")
round_button :: proc(cx, cy, r: f32) -> Shape {
	return {r = {int(cx - r + 0.5), int(cy - r + 0.5), int(2 * r), int(2 * r)}, round = f32(int(2 * r)) / 2}
}

// One key of the d-pad, that points the other way than d: to the middle of the
// four. An arrow on it shows its own way.
@(private = "file")
dpad_key :: proc(cv: Canvas, d: [2]f32, look: Look, held: bool) {
	w, h := f32(cv.w), f32(cv.h)
	c := [2]f32{w, h} / 2
	// Along d and across it.
	long := (h if d.x == 0 else w) / 2 / PAD_ROOM
	wide := (w if d.x == 0 else h) / 2 / PAD_ROOM
	side := [2]f32{-d.y, d.x}
	round := min(long, wide) * 0.16
	a, b := long - round, wide - round
	// Its shoulders, then its point.
	neck := a - b * 0.95
	s := Shape{n = 5, round = round}
	s.p = {c + d * a - side * b, c + d * a + side * b, c - d * neck + side * b, c - d * a, c - d * neck - side * b}
	button(cv, s, look, held)
	tip := c + d * long * 0.62
	size := wide * 0.3
	mark := [2]f32{tip.x, tip.y}
	foot := mark - d * size
	paint_lines(cv, {{foot - side * size, mark}, {mark, foot + side * size}}, max(wide * 0.1, 1.5), .Black if look == .PS1_Over && !held else .White, 1 if held else 0.55)
}
