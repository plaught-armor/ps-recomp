package launcher

import "core:math"

// The loading room (docs/look.md): seven cubes of glass that turn slowly in a
// dark blue light, and under them what is being done. The work comes first, so
// a host draws it as seldom as it likes: what shows depends only on the time.
Room :: struct {
	on:       bool,
	step:     string, // what is being done
	title:    string, // to which game
	detail:   string,
	note:     string,
	progress: f32, // 0 to 1, below 0 when it is not known
	buttons:  [2]Room_Button,
	chosen:   int, // of those buttons, -1 none until one is moved to
	still:    bool, // the cubes stand
	ms:       u64, // the time they are drawn at
	at:       int, // the words' top, as last drawn
	key:      u64, // what the last frame's words were drawn from
	back:     []u32, // the light and the words, w by h
	w, h:     int,
	box:      Rect, // where the cubes were
}

Room_Button :: struct {
	id:    int,
	label: string,
}

@(private = "file")
Cube :: struct {
	x, y, side: f32, // points from the middle, and its edge
	turn:       f32, // seconds a turn takes, below 0 the other way
	lean, from: f32, // degrees: seen from above, and where it starts
}

@(private = "file", rodata)
CUBES := [?]Cube {
	{0, 0, 92, 26, 24, 20},
	{-104, -78, 34, -19, 32, 50},
	{98, -96, 42, 22, 18, 10},
	{122, 34, 26, -14, 36, 70},
	{-118, 48, 44, 32, 20, 35},
	{-34, 112, 24, 17, 30, 0},
	{62, 104, 32, -24, 26, 60},
}

// Milliseconds between two pictures of the room at the most often.
ROOM_PACE :: 40

// Give the room what it says; its strings stay the host's.
room_show :: proc(l: ^State, r: Room) {
	was := l.room
	l.room = r
	l.room.back, l.room.w, l.room.h, l.room.box = was.back, was.w, was.h, was.box
	l.room.key = 0
	if was.on && r.on {
		l.room.chosen = min(was.chosen, max(room_count(r) - 1, 0))
	}
	l.view.onto = nil
}

@(private = "file")
room_count :: proc(r: Room) -> (n: int) {
	for b in r.buttons {
		n += 1 if b.label != "" else 0
	}
	return
}

// Where its buttons are, in buf.
room_buttons :: proc(l: ^State, buf: []Rect) -> []Rect {
	lo := l.layout
	n := room_count(l.room)
	h := pt(lo, 48)
	y := lo.h - l.inset[2] - pt(lo, 34 if lo.large else 14) - h
	w := min(pt(lo, 300), (lo.w - 2 * lo.margin - (n - 1) * pt(lo, 12)) / max(n, 1))
	x := (lo.w - n * w - (n - 1) * pt(lo, 12)) / 2
	for i in 0 ..< n {
		buf[i] = {x + i * (w + pt(lo, 12)), y, w, h}
	}
	return buf[:n]
}

@(private)
room_step :: proc(l: ^State, a: Action) -> Command {
	n := room_count(l.room)
	if n == 0 {
		return .None
	}
	#partial switch a {
	case .Left, .Up:
		l.room.chosen, l.room.key = (l.room.chosen + n - 1) % n, 0
	case .Right, .Down:
		l.room.chosen, l.room.key = (l.room.chosen + 1) % n, 0
	case .Ok:
		if l.room.chosen < 0 {
			break
		}
		l.picked, l.turn = l.room.buttons[l.room.chosen].id, 0
		return .Row
	}
	return .None
}

// Draw the room into px, l's size. v.damage has what changed.
@(private)
draw_room :: proc(l: ^State, px: []u32) {
	lo, r, v := l.layout, &l.room, &l.view
	fresh := v.onto != raw_data(px) || r.key == 0
	if r.w != lo.w || r.h != lo.h {
		delete(r.back)
		r.back, r.w, r.h, r.key, fresh = make([]u32, lo.w * lo.h), lo.w, lo.h, 0, true
	}
	cv := Canvas{px, lo.w, lo.h}
	u, cx, cy := room_middle(l)
	if fresh {
		back := Canvas{r.back, lo.w, lo.h}
		room_light(back, cy)
		room_words(l, back)
		copy(px, r.back)
		r.key, v.onto = 1, raw_data(px)
	}
	// The cubes over what is behind them, and only there.
	reach := 172 * u
	box := rect_clip(cv, {int(cx - reach), int(cy - reach), int(2 * reach), int(2 * reach)})
	if !fresh {
		for y in box.y ..< box.y + box.h {
			copy(px[y * lo.w + box.x:][:box.w], r.back[y * lo.w + box.x:][:box.w])
		}
	}
	r.box = box
	v.everything, v.damages, v.damage[0] = fresh, 1, box
	ms := r.ms if !r.still else 0
	for c in CUBES[1:] {
		room_cube(cv, cx + c.x * u, cy + c.y * u, c.side * u, c, ms)
	}
	room_cube(cv, cx, cy, CUBES[0].side * u, CUBES[0], ms)
}

// Where the cubes are, and how large a point of theirs is.
@(private = "file")
room_middle :: proc(l: ^State) -> (u, cx, cy: f32) {
	lo := l.layout
	cx, cy = f32(lo.w) / 2, f32(lo.h) * (0.4 if lo.h > lo.w else 0.37)
	// Clear of the words under them.
	u = min(lo.u * (1.35 if lo.large else 1), (cy - 4) / 168, f32(lo.w) / 330)
	return
}

@(private = "file")
room_light :: proc(cv: Canvas, cy: f32) {
	STOPS := [4]f32{0, 0.3, 0.62, 1}
	COLORS := [4]Color{.Room_0, .Room_1, .Room_2, .Room_3}
	w, h := f32(cv.w), f32(cv.h)
	rx, ry := w * 0.9, h * 0.52
	if w > h {
		rx, ry = w * 0.52, h * 0.9
	}
	part :: proc(c: Color, shift: uint) -> f32 {return f32(u32(c) >> shift & 255)}
	for y in 0 ..< cv.h {
		dy := (f32(y) + 0.5 - cy) / ry
		for x in 0 ..< cv.w {
			dx := (f32(x) + 0.5 - w / 2) / rx
			t := min(math.sqrt(dx * dx + dy * dy), 1)
			k := 0
			for k < 2 && t > STOPS[k + 1] {
				k += 1
			}
			a := (t - STOPS[k]) / (STOPS[k + 1] - STOPS[k])
			d := dither(x, y)
			c: u32
			for shift in ([3]uint{16, 8, 0}) {
				c |= u32(part(COLORS[k], shift) * (1 - a) + part(COLORS[k + 1], shift) * a + d) << shift
			}
			cv.px[y * cv.w + x] = c
		}
	}
}

@(private = "file")
room_words :: proc(l: ^State, cv: Canvas) {
	lo, r := l.layout, &l.room
	u, _, cy := room_middle(l)
	size := (26 if lo.large else 19) * lo.u
	small := lo.small
	room := f32(lo.w - 2 * lo.margin)
	middle :: proc(cv: Canvas, str: string, y: int, size, room: f32, c: Color, shadow: Text_Shadow) {
		s := letters_fit(str, size, room)
		paint_text(cv, s, (f32(cv.w) - letters_width(s, size)) / 2, y, size, c, shadow)
	}
	y := cy + 168 * u + size * 0.6
	r.at = int(y - size)
	middle(cv, r.step, int(y), size, room, .Room_Text, .Glow)
	if r.title != "" {
		y += small * 1.75
		middle(cv, r.title, int(y), small, room, .Room_Title, .None)
	}
	if r.progress >= 0 {
		y += small * 1.1
		w := min(pt(lo, 260), int(room))
		bar := Rect{(lo.w - w) / 2, int(y), w, max(pt(lo, 4), 2)}
		paint_box(cv, bar, f32(bar.h) / 2, .Black, .Black, 0.45)
		bar.w = max(int(f32(w) * clamp(r.progress, 0, 1)), bar.h)
		paint_box(cv, bar, f32(bar.h) / 2, .Room_Text, .Room_Title, 0.95)
		y += small * 0.3
	}
	for t in ([?]string{r.detail, r.note}) {
		rest := t
		for lines := 0; rest != "" && lines < 3; lines += 1 {
			line: string
			line, rest = title_line(rest, small, min(room, 560 * lo.u))
			y += small * 1.6
			middle(cv, line, int(y), small, room, .Room_Title, .None)
		}
	}
	buf: [2]Rect
	for b, i in room_buttons(l, buf[:]) {
		paint_button(cv, b, 3 * lo.u, lo.u, .Button)
		if i == r.chosen {
			paint_fill(cv, b, .White, 0.12)
			paint_fill(cv, {b.x, b.y, max(pt(lo, 3), 2), b.h}, .Title)
		}
		label := letters_fit(r.buttons[i].label, lo.body, f32(b.w - pt(lo, 20)))
		paint_text(cv, label, f32(b.x) + (f32(b.w) - letters_width(label, lo.body)) / 2, b.y + b.h / 2 + int(lo.body * 0.36), lo.body, .Text)
	}
}

// A cube of glass, its middle at (cx, cy) and its edges `side`, at ms:
// its three far faces, then its three near ones.
@(private = "file")
room_cube :: proc(cv: Canvas, cx, cy, side: f32, c: Cube, ms: u64) {
	whole := u64(abs(c.turn) * 1000)
	turns := f32(ms % whole) / (c.turn * 1000)
	s, co := sin_cos((turns + c.from / 360) * 2 * math.PI)
	ls, lc := sin_cos(c.lean * math.PI / 180)
	h := side / 2
	// A corner turned about the upright, then leaned to the eye: x, y and depth.
	at :: proc(v: [3]f32, s, co, ls, lc: f32) -> [3]f32 {
		x, z := v.x * co + v.z * s, v.z * co - v.x * s
		return {x, v.y * lc + z * ls, z * lc - v.y * ls}
	}
	@(static, rodata) FACES := [6][4][3]f32 {
		{{-1, -1, -1}, {1, -1, -1}, {1, 1, -1}, {-1, 1, -1}},
		{{1, -1, 1}, {-1, -1, 1}, {-1, 1, 1}, {1, 1, 1}},
		{{1, -1, -1}, {1, -1, 1}, {1, 1, 1}, {1, 1, -1}},
		{{-1, -1, 1}, {-1, -1, -1}, {-1, 1, -1}, {-1, 1, 1}},
		{{-1, -1, 1}, {1, -1, 1}, {1, -1, -1}, {-1, -1, -1}},
		{{-1, 1, -1}, {1, 1, -1}, {1, 1, 1}, {-1, 1, 1}},
	}
	for near in 0 ..< 2 {
		for f in FACES {
			p: [4][2]f32
			depth: f32
			for v, i in f {
				q := at(v * h, s, co, ls, lc)
				p[i] = {cx + q.x, cy + q.y}
				depth += q.z
			}
			if (depth < 0) != (near == 1) {
				continue
			}
			room_face(cv, p, 0.55 if near == 0 else 1)
		}
	}
}

// One face, its corners p: light at the first corner, clear in the middle and
// blue at the third, `most` of it, and its edges.
@(private = "file")
room_face :: proc(cv: Canvas, p: [4][2]f32, most: f32) #no_bounds_check {
	area: f32
	for i in 0 ..< 4 {
		q := p[(i + 1) & 3]
		area += p[i].x * q.y - q.x * p[i].y
	}
	lo, hi := p[0], p[0]
	for q in p {
		lo = {min(lo.x, q.x), min(lo.y, q.y)}
		hi = {max(hi.x, q.x), max(hi.y, q.y)}
	}
	if abs(area) > 2 {
		// How far along from the first corner to the third, as x and y add.
		ax, ay := p[1] - p[0], p[3] - p[0]
		det := ax.x * ay.y - ax.y * ay.x
		gx, gy := (ay.y - ax.y) / det / 2, (ax.x - ay.x) / det / 2
		y0, y1 := clamp(int(math.ceil(lo.y - 0.5)), 0, cv.h), clamp(int(math.ceil(hi.y - 0.5)), 0, cv.h)
		for y in y0 ..< y1 {
			// Where the row's middle meets the edges.
			fy := f32(y) + 0.5
			l, r := max(f32), min(f32)
			for i in 0 ..< 4 {
				a, b := p[i], p[(i + 1) & 3]
				if (a.y <= fy) != (b.y <= fy) {
					x := a.x + (b.x - a.x) * (fy - a.y) / (b.y - a.y)
					l, r = min(l, x), max(r, x)
				}
			}
			if l >= r {
				continue
			}
			x0, x1 := clamp(int(math.ceil(l - 0.5)), 0, cv.w), clamp(int(math.ceil(r - 0.5)), 0, cv.w)
			g := (f32(x0) + 0.5 - p[0].x) * gx + (fy - p[0].y) * gy
			// In whole steps of a 65536th: the same on every processor, and fast.
			at, by := int(g * 65536), int(gx * 65536)
			for &q in cv.px[y * cv.w + x0:][:max(x1 - x0, 0)] {
				k := clamp(at, 0, 65535)
				at += by
				c: u32
				a: int
				if k < 26214 {
					c, a = mix(0xdff1ff, 0x7fb2ff, u32(k * 256 / 26214)), 102 - 69 * k / 26214
				} else {
					c, a = mix(0x7fb2ff, 0x1c4bb0, u32((k - 26214) * 256 / 39322)), 33 + 51 * (k - 26214) / 39322
				}
				q = mix(q, c, u32(a) if most == 1 else u32(a * 9 / 16))
			}
		}
	}
	for i in 0 ..< 4 {
		room_edge(cv, p[i], p[(i + 1) & 3], 0.4 * most)
	}
}

// A line a pixel and a half wide from a to b, its cover spread over the pixels
// across it.
@(private = "file")
room_edge :: proc(cv: Canvas, a, b: [2]f32, alpha: f32) #no_bounds_check {
	a, b := a, b
	d := b - a
	upright := abs(d.y) > abs(d.x)
	if upright {
		a, b, d = a.yx, b.yx, d.yx
	}
	if a.x > b.x {
		a, b, d = b, a, -d
	}
	if d.x < 0.01 {
		return
	}
	slope := d.y / d.x
	wide := 0.75 * math.sqrt(1 + slope * slope)
	long, across := cv.h if upright else cv.w, cv.w if upright else cv.h
	for i in max(int(math.floor(a.x)), 0) ..< min(int(math.ceil(b.x)), long) {
		x := clamp(f32(i) + 0.5, a.x, b.x)
		part := min(f32(i) + 1, b.x) - max(f32(i), a.x)
		y := a.y + (x - a.x) * slope
		for j in max(int(math.floor(y - wide)), 0) ..< min(int(math.floor(y + wide)) + 1, across) {
			cover := min(f32(j) + 1, y + wide) - max(f32(j), y - wide)
			if cover <= 0 {
				continue
			}
			q := &cv.px[(i * cv.w + j) if upright else (j * cv.w + i)]
			q^ = mix(q^, 0xcfe6ff, u32(clamp(cover * part * alpha, 0, 1) * 256))
		}
	}
}

@(private)
room_destroy :: proc(r: ^Room) {
	delete(r.back)
	r^ = {}
}

