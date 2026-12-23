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
	at:         [3]f32, // points from the middle
	side:       f32,
	turn, lean: f32, // where it starts, radians
}

@(private = "file", rodata)
CUBES := [?]Cube {
	{{0, 0, -20}, 128, 0.6, 0.45},
	{{-118, -150, -190}, 82, 0.9, 0.2},
	{{128, -118, -260}, 92, 0.2, 1},
	{{-128, 128, -150}, 66, 0.6, 1.2},
	{{120, 146, -90}, 72, 1, 0.4},
	{{14, -228, -340}, 98, 0.35, 0.35},
	{{-30, 236, -330}, 84, 1.2, 0.9},
}

// How far they reach from the middle as they turn, in points.
@(private = "file")
REACH :: [2]f32{176, 236}
// How far off the viewer is.
@(private = "file")
ROOM_FAR :: 900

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
	rx, ry := REACH.x * u, REACH.y * u
	box := rect_clip(cv, {int(cx - rx), int(cy - ry), int(2 * rx), int(2 * ry)})
	if !fresh {
		for y in box.y ..< box.y + box.h {
			copy(px[y * lo.w + box.x:][:box.w], r.back[y * lo.w + box.x:][:box.w])
		}
	}
	r.box = box
	v.everything, v.damages, v.damage[0] = fresh, 1, box
	// Light is added to light, so it does not matter which cube is nearer.
	t, _ := target_on(cv)
	t.clip = box
	e := Eye{far = ROOM_FAR, cs = 1, k = u, mid = {cx, cy}}
	sides, edges := mesh_make(), mesh_make()
	for c, i in CUBES {
		room_cube(&sides, &edges, c, i, r.ms if !r.still else 0)
	}
	mesh_draw(&t, sides, {tex = stuff(.Glass), unlit = true, blend = .Add, col = 255}, e, {})
	mesh_draw(&t, edges, {unlit = true, blend = .Add, col = {120, 165, 255}, even = true}, e, {})
}

// Where the cubes are, and how large a point of theirs is.
@(private = "file")
room_middle :: proc(l: ^State) -> (u, cx, cy: f32) {
	lo := l.layout
	top, words := f32(l.inset[0]) + 4 * lo.u, room_top(l)
	cx, cy = f32(lo.w) / 2, max(f32(lo.h) * 0.44, 0)
	// Clear of the words under them.
	u = min(lo.u * (1.25 if lo.large else 1.1), (words - top) / 2 / REACH.y, f32(lo.w) / 2 / REACH.x)
	cy = clamp(cy, top + REACH.y * u, words - REACH.y * u)
	return
}

// The words' top: four fifths down, or as high as they need over the buttons.
@(private = "file")
room_top :: proc(l: ^State) -> f32 {
	lo, r := l.layout, &l.room
	lines: f32 = 1.75 if r.title != "" else 0
	lines += 1.4 if r.progress >= 0 else 0
	for t in ([?]string{r.detail, r.note}) {
		rest := t
		for n := 0; rest != "" && n < 3; n += 1 {
			_, rest = title_line(rest, lo.small, room_wide(lo))
			lines += 1.6
		}
	}
	size := room_size(lo)
	buf: [2]Rect
	end := f32(lo.h - l.inset[2]) - 14 * lo.u
	if b := room_buttons(l, buf[:]); len(b) > 0 {
		end = f32(b[0].y) - 10 * lo.u
	}
	return min(f32(lo.h) * 0.8 - size, end - size * 1.4 - lines * lo.small)
}

@(private = "file")
room_size :: proc(lo: Layout) -> f32 {
	return (26 if lo.large else 20) * lo.u
}

@(private = "file")
room_wide :: proc(lo: Layout) -> f32 {
	return min(f32(lo.w - 2 * lo.margin), 560 * lo.u)
}

// Smoke in a dark blue light.
@(private = "file")
room_light :: proc(cv: Canvas, cy: f32) {
	t, e := target_on(cv)
	NX, NY :: 12, 16
	m := mesh_make()
	w, h := f32(cv.w), f32(cv.h)
	for y in 0 ..= NY {
		for x in 0 ..= NX {
			p := [2]f32{f32(x) / NX, f32(y) / NY}
			// As wide as it is high on a wide picture.
			d := [2]f32{(p.x - 0.5) * 1.6 * max(w / h * 0.75, 1), (p.y - cy / h) * 1.75}
			q := max(1 - math.sqrt(d.x * d.x + d.y * d.y), 0)
			append(&m.v, Vert{{p.x * w, p.y * h, 0}, {}, {p.x * 0.75 * max(w / h, 1), p.y * 0.75}, q * q * 1.9, 1})
		}
	}
	for y in 0 ..< NY {
		for x in 0 ..< NX {
			i := i32(y * (NX + 1) + x)
			append(&m.t, i, i + 1, i + NX + 2, i, i + NX + 2, i + NX + 1)
		}
	}
	mesh_draw(&t, m, {tex = stuff(.Night), unlit = true, col = {60, 112, 255}}, e, {})
	for &p in cv.px {
		p &= 0xffffff
	}
}

@(private = "file")
room_words :: proc(l: ^State, cv: Canvas) {
	lo, r := l.layout, &l.room
	size := room_size(lo)
	small := lo.small
	room := f32(lo.w - 2 * lo.margin)
	middle :: proc(cv: Canvas, str: string, y: int, size, room: f32, c: Color) {
		s := letters_fit(str, size, room)
		x, d := (f32(cv.w) - letters_width(s, size)) / 2, 2 if size >= 13 else 1
		paint_text(cv, s, x + f32(d), y + d, size, .Room_Shadow)
		paint_text(cv, s, x, y, size, c)
	}
	y := room_top(l) + size
	r.at = int(y - size)
	middle(cv, r.step, int(y), size, room, .Room_Text)
	if r.title != "" {
		y += small * 1.75
		middle(cv, r.title, int(y), small, room, .Room_Title)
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
			line, rest = title_line(rest, small, room_wide(lo))
			y += small * 1.6
			middle(cv, line, int(y), small, room, .Room_Title)
		}
	}
	buf: [2]Rect
	for b, i in room_buttons(l, buf[:]) {
		up := paint_button(cv, b, lo.u, 4 if b == l.pushed else 0)
		label := letters_fit(r.buttons[i].label, lo.body, f32(b.w - pt(lo, 20)))
		paint_text(cv, label, f32(b.x) + (f32(b.w) - letters_width(label, lo.body)) / 2, b.y + b.h / 2 + int(lo.body * 0.36 - up), lo.body, .Title if i == r.chosen else .Text)
	}
}

// A cube of glass at ms, the i-th: its six sides, each lighter the more it faces
// the light, and a strip along each side's edges.
@(private = "file")
room_cube :: proc(sides, edges: ^Mesh, c: Cube, i: int, ms: u64) {
	// Whole turns taken off before they would cost an f32 its small numbers.
	angle :: proc(from: f32, ms: u64, speed: f64) -> f32 {
		a := f64(ms) / 1000 * speed / (2 * math.PI)
		return from + f32((a - f64(i64(a))) * 2 * math.PI)
	}
	s, co := sin_cos(angle(c.turn, ms, 0.2 + 0.03 * f64(i)))
	ls, lc := sin_cos(angle(c.lean, ms, 0.17))
	turned :: proc(v: [3]f32, s, co, ls, lc: f32) -> [3]f32 {
		x, z := v.x * co + v.z * s, v.z * co - v.x * s
		return {x, v.y * lc - z * ls, v.y * ls + z * lc}
	}
	@(static, rodata)
	AXES := [6][3][3]f32 {
		{{0, 0, 1}, {1, 0, 0}, {0, 1, 0}},
		{{0, 0, -1}, {-1, 0, 0}, {0, 1, 0}},
		{{1, 0, 0}, {0, 0, -1}, {0, 1, 0}},
		{{-1, 0, 0}, {0, 0, 1}, {0, 1, 0}},
		{{0, 1, 0}, {1, 0, 0}, {0, 0, -1}},
		{{0, -1, 0}, {1, 0, 0}, {0, 0, 1}},
	}
	for f in AXES {
		n := turned(f[0], s, co, ls, lc)
		away := n.z < 0
		light := max(n.x * -0.4 + n.y * -0.7 + n.z * 0.6, 0) / 1.005
		on :: proc(f: [3][3]f32, u, v, half: f32) -> [3]f32 {
			return (f[0] + f[1] * u + f[2] * v) * half
		}
		CORNERS := [4][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, 1}}
		at := i32(len(sides.v))
		for q in CORNERS {
			// What it mirrors, by the way its corner leans.
			r := turned(unit(f[0] + (f[1] * q.x + f[2] * q.y) * 0.5), s, co, ls, lc)
			append(&sides.v, Vert{turned(on(f, q.x, q.y, c.side / 2), s, co, ls, lc) + c.at, n, {r.x * 0.45 + 0.5, r.y * 0.45 + 0.5}, (0.26 if away else 0.5) + light * 0.5, 1})
		}
		append(&sides.t, at, at + 1, at + 2, at, at + 2, at + 3)
		B :: 0.94
		STRIPS := [4][4]f32{{-1, -1, 1, -B}, {-1, B, 1, 1}, {-1, -B, -B, B}, {B, -B, 1, B}}
		for q in STRIPS {
			p: [4][3]f32
			for v, k in ([4][2]f32{{q[0], q[1]}, {q[2], q[1]}, {q[2], q[3]}, {q[0], q[3]}}) {
				p[k] = turned(on(f, v.x, v.y, c.side / 2), s, co, ls, lc) + c.at
			}
			mesh_face(edges, p, n, 0.14 if away else 0.36)
		}
	}
}

@(private)
room_destroy :: proc(r: ^Room) {
	delete(r.back)
	r^ = {}
}

