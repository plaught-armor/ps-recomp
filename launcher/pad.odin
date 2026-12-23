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
	Menu, // a small red light with its word
	Body, // the pad's own, behind everything
}

Pad_Skin :: enum u8 {
	PS1, // light grey, else black
	Over, // over the picture: seen through
	Under, // the word of Select and Start under it, as Menu's is, not over it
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
	.Menu   = "Menu",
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
	if .Over not_in skin || part == .Body {
		draw_part({out, w, h}, part, skin, held)
		draw_part({white, w, h}, part, skin, held)
		clear_picture(out, white, w * h)
		return
	}
	// The button seen through, a held one less, and what is on it nearly whole:
	// on a black bar or a bright sky it still reads. A black button on a black
	// bar needs more of itself than a grey one.
	draw_part({out, w, h}, part, skin, held, {.Body})
	draw_part({white, w, h}, part, skin, held, {.Body})
	clear_picture(out, white, w * h)
	ink := make([]u32, w * h, context.temp_allocator)
	for &p, i in ink {
		p, white[i] = 0, 0xffffff
	}
	draw_part({ink, w, h}, part, skin, held, {.Ink})
	draw_part({white, w, h}, part, skin, held, {.Ink})
	clear_picture(ink, white, w * h)
	k: u32 = 226 if held else 154 if .PS1 in skin else 190
	for &p, i in out[:w * h] {
		// One over the other, neither multiplied.
		a, over := p >> 24 * k >> 8, ink[i] >> 24 * 235 >> 8
		below := a * (255 - over) / 255
		if all := over + below; all > 0 {
			p = mix(p & 0xffffff, ink[i] & 0xffffff, over * 256 / all) | all << 24
		} else {
			p = 0
		}
	}
}

// What draw_part draws: the button, what is on it, or both.
@(private = "file")
Layer :: enum u8 {
	Body,
	Ink,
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
draw_part :: proc(cv: Canvas, part: Pad_Part, skin: bit_set[Pad_Skin], held: bool, layers: bit_set[Layer] = {.Body, .Ink}) {
	ps1 := .PS1 in skin
	look := Look.PS2
	if ps1 {
		look = .PS1 if .Over not_in skin else .PS1_Over
	}
	body, ink := .Body in layers, .Ink in layers
	w, h := f32(cv.w), f32(cv.h)
	cx, cy := w / 2, h / 2
	r := min(w, h) / 2 / PAD_ROOM
	switch part {
	case .Cross, .Circle, .Square, .Triangle:
		if body {
			button(cv, round_button(cx, cy, r), look, held)
		}
		if ink {
			FACES := [4]Face{.Cross, .Circle, .Square, .Triangle}
			k: f32 = 1.18 if held else 1
			y := cy + (r * PRESS if held else 0)
			if look == .PS1_Over {
				draw_symbol(cv, FACES[part], cx, y, r * 0.45 * k, max(r * 0.2, 3), under = true)
			}
			draw_symbol(cv, FACES[part], cx, y, r * 0.45 * k, max(r * 0.095, 1.5) * k * k)
		}
	case .Up, .Right, .Down, .Left:
		// A key that points at the middle of the four.
		DIRS := [4][2]f32{{0, -1}, {1, 0}, {0, 1}, {-1, 0}}
		dpad_key(cv, DIRS[int(part) - int(Pad_Part.Up)], look, held, layers)
	case .L1, .R1, .L2, .R2, .L3, .R3:
		bw, bh := w / PAD_ROOM, h / PAD_ROOM
		round := min(bh, bw) * 0.3
		if part == .L3 || part == .R3 {
			bw = min(bw, bh)
			bh, round = bw, bw / 2
		}
		if body {
			button(cv, {r = {int(cx - bw / 2 + 0.5), int(cy - bh / 2 + 0.5), int(bw), int(bh)}, round = round}, look, held)
		}
		if ink {
			word := PAD_TEXT[part]
			size := min(bh * 0.4, bw * 0.38) * (1.12 if held else 1)
			at := cy + size * 0.36 + (min(bw, bh) / 2 * PRESS if held else 0)
			paint_text(cv, word, cx - letters_width(word, size) / 2, int(at), size, .White if held else .Black if look == .PS1_Over else .Pad_Mark)
		}
	case .Select, .Start, .Menu:
		// A small button and its word.
		bw, bh := w / PAD_ROOM, h / PAD_ROOM
		word := PAD_TEXT[part]
		size := min(bh * 0.4, bw * 0.24)
		top, rest := cy - bh / 2, bh - size * 1.25
		mid, base := top + size * 1.25 + rest / 2, top + size * 0.85
		if .Under in skin || part == .Menu {
			mid, base = top + rest / 2, top + bh - size * 0.15
		}
		if ink {
			dark := look == .PS1
			paint_text(cv, word, cx - letters_width(word, size) / 2, int(base), size, (.Black if held else .Pad_Word_PS1) if dark else (.White if held else .Pad_Word), .Drop if .Over in skin else .None)
		}
		if !body {
			break
		}
		bar := min(rest * 0.62, bw * 0.3)
		#partial switch part {
		case .Start:
			// A small triangle that points right.
			t := bar * 0.62
			button(cv, {n = 3, p = {{cx - t * 0.8, mid - t}, {cx + t, mid}, {cx - t * 0.8, mid + t}, {}, {}}, round = t * 0.16}, look, held)
		case .Select:
			button(cv, {r = {int(cx - bar * 1.2), int(mid - bar / 2), int(bar * 2.4), int(bar)}, round = bar * 0.22}, look, held)
		case:
			// A small bar lit red, with a little of its light round it.
			b := Rect{int(cx - bar * 1.3), int(mid - bar * 0.3), int(bar * 2.6), max(int(bar * 0.6), 2)}
			if held {
				paint_light(cv, cx, mid, bar * 2.6, bar * 1.6, .Red, 0.6)
			} else {
				paint_light(cv, cx, mid, bar * 1.9, bar * 0.9, .Red, 0.35)
			}
			paint_box(cv, b, f32(b.h) / 2, .Red, .Red)
		}
	case .Hollow:
		if body {
			dish(cv, cx, cy, min(w, h) / 2 - 1, 0.11, 0.2)
		}
	case .Ring:
		if body {
			dish(cv, cx, cy, r, 0.3, 0.3)
		}
	case .Knob:
		if !body {
			break
		}
		// Rubber, a faint dish in it.
		d := int(2 * r + 0.5)
		b := Rect{int(cx - r + 0.5), int(cy - r + 0.5), d, d}
		paint_box_shadow(cv, b, r, r * 0.09, 0.4, max(int(r * 0.07), 1))
		paint_box(cv, b, r, .Stick, .Stick)
		for y in 0 ..< cv.h {
			for x in 0 ..< cv.w {
				t := math.hypot(f32(x) + 0.5 - cx, f32(y) + 0.5 - cy) / r
				if t > 0.6 && t < 1 {
					// Up from the dish to its lip, and down again.
					q := &cv.px[y * cv.w + x]
					q^ = mix(q^, u32(Color.Stick_Dish), u32(256 * (1 - abs(t - 0.8) / 0.2)))
				}
			}
		}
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

// How far a held button goes down, of half its least side.
@(private = "file")
PRESS :: 0.035

// A shallow well, `deep` black, its upper edge's shadow `edge` more.
@(private = "file")
dish :: proc(cv: Canvas, cx, cy, r, deep, edge: f32) {
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			fx, fy := f32(x) + 0.5 - cx, f32(y) + 0.5 - cy
			d := math.hypot(fx, fy) - r
			if d >= 0.5 {
				continue
			}
			// The shadow the edge throws, a little lower.
			t := clamp(1 + (math.hypot(fx, fy - r * 0.02) - r) / (r * 0.06), 0, 1)
			q := &cv.px[y * cv.w + x]
			q^ = mix(q^, 0, u32(min(0.5 - d, 1) * (deep + edge * t * t) * 256))
		}
	}
}

// A button's body: matte plastic, all but flat, with a thin dark edge and a
// small soft shadow. Held, it is darker, lower, and has no shadow.
@(private = "file")
button :: proc(cv: Canvas, s: Shape, look: Look, held: bool) {
	s := s
	lo, hi := shape_box(s)
	h := hi.y - lo.y
	least := min(hi.x - lo.x, h)
	line := max(least * 0.018, 1)
	down := max(least / 2 * PRESS, 1)
	if held {
		s.r.y += int(down + 0.5)
		for &p in s.p {
			p.y += f32(int(down + 0.5))
		}
	}
	COLORS := [Look][3]Color {
		.PS2      = {.Key, .Key_Low, .Key_Held},
		.PS1      = {.Key_PS1, .Key_Low_PS1, .Key_Held_PS1},
		.PS1_Over = {.Key_Grey, .Key_Low_Grey, .Key_Held_Grey},
	}
	c := COLORS[look]
	soft := max(least * 0.045, 1.5)
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			fx, fy := f32(x) + 0.5, f32(y) + 0.5
			q := &cv.px[y * cv.w + x]
			d := shape_out(s, fx, fy)
			if !held && d > -line {
				if t := clamp(0.5 - shape_out(s, fx, fy - 1.5 * line) / (2 * soft), 0, 1); t > 0 {
					q^ = mix(q^, 0, u32(t * t * (3 - 2 * t) * 0.33 * 256))
				}
			}
			if d >= 0.5 {
				continue
			}
			body := u32(c[2]) if held else ramp(c[0], c[1], (fy - lo.y) / h)
			q^ = mix(q^, body, u32(min(0.5 - d, 1) * 256))
			if e := d + line; e > -0.5 {
				q^ = mix(q^, 0, u32(clamp(e + 0.5, 0, 1) * 0.5 * min(0.5 - d, 1) * 256))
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
dpad_key :: proc(cv: Canvas, d: [2]f32, look: Look, held: bool, layers: bit_set[Layer]) {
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
	if .Body in layers {
		button(cv, s, look, held)
	}
	if .Ink not_in layers {
		return
	}
	// A small full arrow.
	at := c + d * long * 0.42
	if held {
		at.y += min(long, wide) * PRESS
	}
	size := wide * (0.34 if held else 0.29)
	o := Shape{n = 3}
	o.p = {at - d * size * 0.7 - side * size, at + d * size * 0.9, at - d * size * 0.7 + side * size, {}, {}}
	if e := (o.p[1] - o.p[0]).x * (o.p[2] - o.p[0]).y - (o.p[1] - o.p[0]).y * (o.p[2] - o.p[0]).x; e < 0 {
		o.p[0], o.p[2] = o.p[2], o.p[0]
	}
	ink := Color.White if held else .Black if look == .PS1_Over else .Pad_Mark
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			if e := shape_out(o, f32(x) + 0.5, f32(y) + 0.5); e < 0.5 {
				q := &cv.px[y * cv.w + x]
				q^ = mix(q^, u32(ink), u32(min(0.5 - e, 1) * 256))
			}
		}
	}
}
