package launcher

import "core:math"

// The pictures of the touch controls (docs/look.md, The touch controls): each a
// small model of matte plastic (scene.odin), black for a PS2 disc and grey for a
// PS1 one. Where a button is and what answers is the host's own; this fills a
// w x h picture with one part of the pad, to be shown larger, smoothed.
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
	Hollow, // nothing any more
	Ring, // a stick's
	Knob,
	Menu,
	Body, // the plain dark ground beside or below the picture
	Analog, // the PS1 pad's ANALOG, its lamp dark
	Analog_On, // and lit
	Fast, // Menu's place while fast-forwarded: two arrows
}

Pad_Skin :: enum u8 {
	PS1, // grey, else black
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
	.Analog = "ANALOG",
	.Analog_On = "ANALOG",
}

// How large a part's picture is of the part: the rest is its shadow.
PAD_ROOM :: 1.4

// The pixels a part is drawn at for each of the screen's, whose short side is
// `side`: as many as a console of its time had.
pad_scale :: proc(side: f32, ps1: bool) -> f32 {
	return min((400 if ps1 else 560) / max(side, 1), 1)
}

// From the upper left, and a little from the right: how all plastic is lit.
@(private)
PLASTIC :: Lamps {
	ambient = 0.4,
	dir     = {{-0.4206, -0.5508, 0.7210}, {0.8321, 0.3328, 0.4438}},
	dir_k   = {0.62, 0.2},
}

// How low the viewer is: 20 degrees.
@(private)
LOW_SIN :: 0.34202
@(private)
LOW_COS :: 0.93969

// Draw part into out, w x h of opacity, red, green, blue from the high bits, not
// multiplied.
pad_art :: proc(out: []u32, w, h: int, part: Pad_Part, skin: bit_set[Pad_Skin], held: bool) {
	if w <= 0 || h <= 0 || len(out) < w * h {
		return
	}
	n := w * h
	for &p in out[:n] {
		p = u32(Color.Ground) | 0xff000000 if part == .Body else 0
	}
	if part == .Body || part == .Hollow {
		return
	}
	ps1 := .PS1 in skin
	t := target_make(w, h, ps1)
	part_model(&t, part, held)
	// What is on it, painted on black and on white: the difference is what shows
	// through.
	ink, white := make([]u32, n, context.temp_allocator), make([]u32, n, context.temp_allocator)
	for &p in white {
		p = 0xffffff
	}
	part_ink({ink, w, h}, part, ps1, .Over in skin, held)
	part_ink({white, w, h}, part, ps1, .Over in skin, held)
	clear_picture(ink, white, n)
	// Over the picture the button is seen through, a held one less, and what is on
	// it nearly whole: on a black bar or a bright sky it still reads. A black
	// button on a black bar needs more of itself than a grey one.
	k, whole: u32 = 256, 256
	if .Over in skin {
		k, whole = 226 if held else 154 if ps1 else 190, 235
	}
	for y in 0 ..< h {
		for x in 0 ..< w {
			i := y * w + x
			c := t.px[i]
			a := c >> 24
			if a > 0 && a < 255 {
				c = min((c >> 16 & 255) * 255 / a, 255) << 16 | min((c >> 8 & 255) * 255 / a, 255) << 8 | min((c & 255) * 255 / a, 255)
			}
			a = a * k >> 8
			// One over the other, neither multiplied.
			over := ink[i] >> 24 * whole >> 8
			all := over + a * (255 - over) / 255
			if all == 0 {
				continue
			}
			c = mix(c & 0xffffff, ink[i] & 0xffffff, over * 256 / all)
			out[i] = all << 24 | (ps1_color(c, x, y) if ps1 else c)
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
Shape :: enum {
	Round,
	Key, // of the d-pad
	Slab,
	Ring,
	Cap,
}

// How a part's model fits its picture.
@(private = "file")
Fit :: struct {
	shape: Shape,
	k:     f32, // pixels a point of the model
	high:  f32, // points
	down:  f32, // how far it is pressed, points
	half:  [2]f32, // points
	mid:   [2]f32, // the model's middle in the picture
	dir:   [2]f32, // a d-pad key's own way
}

@(private = "file")
part_fit :: proc(w, h: int, part: Pad_Part, held: bool) -> (f: Fit) {
	half := [2]f32{f32(w), f32(h)} / 2 / PAD_ROOM
	r := min(half.x, half.y)
	switch part {
	case .Cross, .Circle, .Square, .Triangle, .L3, .R3:
		f = {shape = .Round, k = r / 24, high = 16.8, down = 8}
	case .Up, .Right, .Down, .Left:
		DIRS := [4][2]f32{{0, -1}, {1, 0}, {0, 1}, {-1, 0}}
		f = {shape = .Key, high = 13.4, down = 6, dir = DIRS[int(part) - int(Pad_Part.Up)]}
		long, wide := half.x, half.y
		if f.dir.x == 0 {
			long, wide = wide, long
		}
		f.k = min(long / 21, wide / 15)
	case .L1, .R1, .L2, .R2:
		f = {shape = .Slab, k = half.y / 20, high = 11, down = 6}
	case .Select, .Start, .Menu, .Analog, .Analog_On, .Fast:
		f = {shape = .Slab, k = half.y / 13, high = 8, down = 4.5}
	case .Ring:
		f = {shape = .Ring, k = r / 45, high = 3}
	case .Knob:
		f = {shape = .Cap, k = r / 30, high = 22}
	case .Hollow, .Body:
	}
	f.k = max(f.k, 0.01)
	f.half = half / f.k
	if !held {
		f.down = 0
	}
	// Its near side shows under it: the middle of all that shows is the
	// picture's.
	f.mid = {f32(w) / 2, f32(h) / 2 + (f.high * f.k * LOW_SIN / 2 if f.shape != .Ring else 0)}
	return
}

// A slab of plastic, b its half size and `high` up, d lower when held.
@(private)
slab_draw :: proc(t: ^Target, e: Eye, b: [2]f32, high, d: f32, col: [3]f32) {
	// Its corners cut, clockwise from the upper left.
	c := min(8, b.y * 0.6)
	q := c * 0.25
	p := [12][2]f32 {
		{-b.x + c, -b.y},
		{b.x - c, -b.y},
		{b.x - q, -b.y + q},
		{b.x, -b.y + c},
		{b.x, b.y - c},
		{b.x - q, b.y - q},
		{b.x - c, b.y},
		{-b.x + c, b.y},
		{-b.x + q, b.y - q},
		{-b.x, b.y - c},
		{-b.x, -b.y + c},
		{-b.x + q, -b.y + q},
	}
	solid_shadow(t, e, p[:], 1 - d / high / 2)
	m := mesh_make()
	mesh_solid(&m, p[:], {{0, 0, 0.5}, {0, high - 3 - d, 0.85}, {1.8, high - 0.4 - d, 1.2}, {5, high - d, 1}}, 1 / f32(44 if t.ps1 else 48))
	mesh_draw(t, m, {tex = stuff(.Key, t.ps1), col = col, shine = 0.15, broad = 11}, e, PLASTIC)
}

// A solid's shadow, down and to the right, `much` of it.
@(private = "file")
solid_shadow :: proc(t: ^Target, e: Eye, p: [][2]f32, much: f32) {
	for q in ([2][4]f32{{-3, 0.22, 3, 5}, {0, 0.3, 2, 4}}) {
		at := make([][2]f32, len(p), context.temp_allocator)
		for v, i in p {
			at[i] = v + q.zw
		}
		m := mesh_make()
		mesh_solid(&m, at, {{q.x - 1, 0.2, 1}, {q.x, 0.2, 1}}, 1, {q.y * much, q.y * much})
		mesh_draw(t, m, {unlit = true, blend = .Mix}, e, {})
	}
}

// A round thing's, r points across half.
@(private)
round_shadow :: proc(t: ^Target, e: Eye, r, much, right, down: f32, sides: int) {
	m := mesh_make()
	mesh_lathe(&m, right, down, 1, {{r * 1.22, 0.3, 1}, {r * 0.92, 0.3, 1}, {0, 0.3, 1}}, sides, 1, {0, much, much})
	mesh_draw(t, m, {unlit = true, blend = .Mix}, e, {})
}

// A round button of 24 points across half, d lower when held.
@(private)
round_draw :: proc(t: ^Target, e: Eye, d: f32, sides: int, col: [3]f32) {
	round_shadow(t, e, 24, 0.42 * (1 - d / 16), 3, 4, sides)
	m := mesh_make()
	mesh_lathe(&m, 0, 0, 1, {{24, 0, 0.45}, {24, 11 - d, 0.85}, {22.4, 14 - d, 1.2}, {19, 15.8 - d, 1.06}, {9.6, 16.6 - d, 1}, {0, 16.8 - d, 1}}, sides, 1 / f32(44 if t.ps1 else 48))
	mesh_draw(t, m, {tex = stuff(.Key, t.ps1), col = col, shine = 0.18, broad = 14}, e, PLASTIC)
}

// A black button's plastic.
@(private)
KEY_BLACK := [3]f32{60, 61, 66}

@(private = "file")
part_model :: proc(t: ^Target, part: Pad_Part, held: bool) {
	f := part_fit(t.w, t.h, part, held)
	e := Eye{far = 3200, sn = LOW_SIN, cs = LOW_COS, k = f.k, mid = f.mid}
	key, rubber := KEY_BLACK, [3]f32{56, 56, 60}
	uvk: f32 = 1.0 / 48
	sides := 28
	if t.ps1 {
		key, rubber, uvk, sides = 132, {104, 104, 108}, 1.0 / 44, 12
	}
	d := f.down
	m := mesh_make()
	tex := stuff(.Key, t.ps1)
	switch f.shape {
	case .Round:
		round_draw(t, e, d, sides, key)
	case .Key:
		// It points at the middle of the four.
		p := [8][2]f32{{-15, -18}, {-11, -21}, {11, -21}, {15, -18}, {15, 7}, {2, 21}, {-2, 21}, {-15, 7}}
		for &v in p {
			v = -f.dir * v.y + [2]f32{-f.dir.y, f.dir.x} * v.x
			v.y /= LOW_COS
		}
		solid_shadow(t, e, p[:], 1 - d / 12)
		mesh_solid(&m, p[:], {{0, 0, 0.5}, {0, 9 - d, 0.85}, {1.6, 12 - d, 1.2}, {5, 13.4 - d, 1}}, uvk)
		mesh_draw(t, m, {tex = tex, col = key, shine = 0.16, broad = 9}, e, PLASTIC)
	case .Slab:
		slab_draw(t, e, {f.half.x, f.half.y / LOW_COS - f.high * 0.18}, f.high, d, key)
	case .Ring:
		mesh_lathe(&m, 0, 0, 1, {{44, 0, 1}, {41, 0, 1}, {0, 0, 1}}, sides, 1, {0.5, 0.5, 0.5})
		mesh_draw(t, m, {unlit = true, col = {14, 14, 16}, blend = .Mix}, e, {})
		m = mesh_make()
		mesh_lathe(&m, 0, 0, 1, {{45, 0, 0.7}, {44, 3, 1.15}, {41, 3, 1}, {40, 0, 0.5}}, sides, uvk)
		mesh_draw(t, m, {tex = tex, col = key, shine = 0.14, broad = 10}, e, PLASTIC)
	case .Cap:
		round_shadow(t, e, 27, 0.45, 4, 7, sides)
		mesh_lathe(&m, 0, 0, 1, {{14, 3, 0.4}, {27, 9, 0.55}, {30, 14, 0.8}, {30, 19, 1.02}, {27.5, 22, 1.28}, {24, 21.4, 1.1}, {18, 19, 0.86}, {8, 17.6, 0.94}, {0, 17.4, 1}}, sides, uvk * 1.5)
		mesh_draw(t, m, {tex = stuff(.Rubber, t.ps1), col = rubber, shine = 0.2, broad = 7}, e, PLASTIC)
	}
}

// What is on a part's top.
@(private = "file")
part_ink :: proc(cv: Canvas, part: Pad_Part, ps1, over, held: bool) {
	f := part_fit(cv.w, cv.h, part, held)
	at := f.mid - {0, (f.high - f.down) * f.k * LOW_SIN}
	// A grey key seen through is as dark as a bar or as light as a sky: its marks
	// are light with a dark edge.
	edged := ps1 && over
	mark := Color.Pad_Ink if ps1 && !over else .White if held || ps1 else .Pad_Mark
	print :: proc(cv: Canvas, word: string, at: [2]f32, size: f32, mark: Color, edged: bool) {
		if edged {
			for d in ([?][2]f32{{-1, 0}, {1, 0}, {0, -1}, {0, 1}, {1, 1}}) {
				centred(cv, word, at.x + d.x, at.y + d.y, size, .Pad_Ink, true)
			}
		}
		centred(cv, word, at.x, at.y, size, mark, true)
	}
	word := PAD_TEXT[part]
	switch f.shape {
	case .Round:
		if word != "" {
			print(cv, word, at, 15 * f.k, mark, edged)
			break
		}
		FACES := [4]Face{.Cross, .Circle, .Square, .Triangle}
		face := FACES[part]
		half := 11 * f.k
		if ps1 {
			draw_symbol(cv, face, at.x, at.y, half, 5.2 * f.k, under = true)
		}
		draw_symbol(cv, face, at.x, at.y, half, max(2.6 * f.k, 1.2))
	case .Key:
		// A full arrow.
		o := at + f.dir * 7 * f.k * [2]f32{1, LOW_COS}
		side, s := [2]f32{-f.dir.y, f.dir.x}, 6 * f.k
		if edged {
			e := s + 2.6 * f.k
			paint_triangle(cv, {o + f.dir * e, o - f.dir * e * 0.75 + side * e, o - f.dir * e * 0.75 - side * e}, .Pad_Ink)
		}
		paint_triangle(cv, {o + f.dir * s, o - f.dir * s * 0.75 + side * s, o - f.dir * s * 0.75 - side * s}, mark)
	case .Slab:
		if part == .Fast {
			for x in ([2]f32{-3.4, 4.6}) {
				o, s := at + {x * f.k, 0}, 4.6 * f.k
				if edged {
					e := s + 1.6 * f.k
					paint_triangle(cv, {o + {e, 0}, o + {-e * 0.75, e}, o + {-e * 0.75, -e}}, .Pad_Ink)
				}
				paint_triangle(cv, {o + {s, 0}, o + {-s * 0.75, s}, o + {-s * 0.75, -s}}, mark)
			}
			break
		}
		size := (14.4 if part <= .R2 else 10.5) * f.k
		wide := 1.7 * f.half.x * f.k
		if part == .Analog || part == .Analog_On {
			// The lamp, then the word in what is left.
			r := 2.6 * f.k
			lamp := at - {f.half.x * f.k * 0.76, 0}
			paint_ring(cv, lamp.x, lamp.y, (r + 1.2 * f.k) / 2, r + 1.2 * f.k, .Pad_Ink)
			paint_ring(cv, lamp.x, lamp.y, r / 2, r, .Lamp if part == .Analog_On else .Lamp_Off)
			at.x += 3.6 * f.k
			wide -= 9 * f.k
		}
		size *= min(wide / max(letters_width(word, size, true), 1), 1)
		print(cv, word, at, size, mark, edged)
	case .Ring, .Cap:
	}
}

// A full triangle, its edges a pixel soft.
@(private = "file")
paint_triangle :: proc(cv: Canvas, of: [3][2]f32, c: Color) {
	p := of
	if (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x) < 0 {
		p[1], p[2] = p[2], p[1]
	}
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			d := max(f32)
			for i in 0 ..< 3 {
				a := p[i]
				e := p[(i + 1) % 3] - a
				d = min(d, (e.x * (f32(y) + 0.5 - a.y) - e.y * (f32(x) + 0.5 - a.x)) / max(math.sqrt(e.x * e.x + e.y * e.y), 1e-6))
			}
			if d > -0.5 {
				q := &cv.px[y * cv.w + x]
				q^ = mix(q^, u32(c), u32(min(d + 0.5, 1) * 256))
			}
		}
	}
}
