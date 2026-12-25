// The touch pad's picture: the launcher's (ps:launcher pad_art, docs/look.md),
// at the screen's own pixels, where the layout the touches are tested against
// has its parts (pad_layout), so what shows is what answers. Built once per
// screen size, as textures of the SDL renderer the host draws with. The shapes
// a port's own controls are painted with are here too.
//
// The pad lies on the whole screen, over the picture and beside it, so the
// host drops the renderer's logical canvas while it is drawn: the pad does
// not move or resize with the picture.
package core

import "core:math"
import "core:math/linalg"
import "ps:launcher"
import sdl "vendor:sdl2"

Pad_Sprite :: struct {
	tex:  ^sdl.Texture,
	rect: sdl.Rect,
}

// The light grey pad of a PS1 disc, not a PS2 disc's black one. The host sets
// it before it draws.
pad_ps1: bool

// The pad's textures, for a surface of w x h pixels.
pad_art: struct {
	ren:  ^sdl.Renderer,
	// The places and the game's picture they were made for. A part that lies
	// on the picture is seen through.
	l:       Pad_Layout,
	picture: sdl.Rect,
	// The d-pad's keys (PAD_ARMS), at rest and held.
	arms: [4][2]Pad_Sprite,
	// The face buttons, the bars then the thumbs (Pad_Layout), at rest and
	// held.
	keys: [12][2]Pad_Sprite,
	// The menu's button, at rest and held.
	menu: [2]Pad_Sprite,
	fast: [2]Pad_Sprite, // in its place while fast-forwarded
	// The ring a tap on the picture leaves.
	mark: Pad_Sprite,
	// ANALOG, dark and lit, and each held.
	analog: [2][2]Pad_Sprite,
	// Each stick's ring, and its cap at rest and held; and a port's stick.
	sticks: [2]struct {
		ring: Pad_Sprite,
		cap:  [2]Pad_Sprite,
	},
	ring, knob: Pad_Sprite,
}

// A stick's cap, and how far it leans, in its ring's radius.
@(private = "file")
STICK_CAP :: 0.62
@(private = "file")
STICK_LEAN :: 0.42

// Real time a tap's ring takes to fade out.
@(private = "file")
TAP_MARK_MS :: 350

@(private = "file", rodata)
PAD_ARMS := [4]struct {
	button: Pad_Button,
	part:   launcher.Pad_Part,
	dir:    [2]f32,
}{{.Up, .Up, {0, -1}}, {.Right, .Right, {1, 0}}, {.Down, .Down, {0, 1}}, {.Left, .Left, {-1, 0}}}

// The pictures of Pad_Layout's face, bars and thumbs, as they are there.
@(private = "file", rodata)
PAD_PARTS := [12]launcher.Pad_Part{.Triangle, .Circle, .Cross, .Square, .L2, .L1, .R2, .R1, .Select, .Start, .L3, .R3}

// Colours, as red, green, blue, opacity.
PAD_INK :: [4]f32{1, 1, 1, 0.85}

// A port's buttons and its stick, as a phone game draws its own: dark wood
// in a gold ring over a soft shadow.
BTN_BODY :: [4]f32{0.13, 0.09, 0.06, 0.62}
BTN_BODY_HELD :: [4]f32{0.55, 0.40, 0.20, 0.85}
BTN_RING :: [4]f32{0.90, 0.75, 0.45, 0.90}
BTN_RING_HELD :: [4]f32{1.00, 0.92, 0.70, 1.00}
BTN_SHADE :: [4]f32{0, 0, 0, 0.30}
BTN_INK :: [4]f32{1.00, 0.95, 0.82, 0.96}
// Under words and pictures, which sit on the game's own picture when the
// button is faint.
BTN_DROP :: [4]f32{0, 0, 0, 0.60}

// A picture being painted: colours multiplied by their opacity.
Pad_Canvas :: struct {
	pix:  [][4]f32,
	w, h: int,
}

// A box with round corners (a circle, when `round` is its half size).
Pad_Box :: struct {
	c, half: [2]f32,
	round:   f32,
}

// Up to three line segments, `r` thick to each side.
Pad_Lines :: struct {
	seg: [3][2][2]f32,
	n:   int,
	r:   f32,
}

Pad_Shape :: union {
	Pad_Box,
	Pad_Lines,
}

// How far p is outside the box's rounded edge; negative inside.
box_distance :: proc(b: Pad_Box, p: [2]f32) -> f32 {
	q := linalg.abs(p - b.c) - b.half + b.round
	return linalg.length(linalg.max(q, [2]f32{})) + min(max(q.x, q.y), 0) - b.round
}

// How far p is outside a shape's edge; negative inside.
@(private = "file")
shape_distance :: proc(s: Pad_Shape, p: [2]f32) -> f32 {
	switch v in s {
	case Pad_Box:
		return box_distance(v, p)
	case Pad_Lines:
		d := max(f32)
		for i in 0 ..< v.n {
			a, ab := v.seg[i][0], v.seg[i][1] - v.seg[i][0]
			t := clamp(linalg.dot(p - a, ab) / linalg.dot(ab, ab), 0, 1)
			d = min(d, linalg.length(p - a - ab * t))
		}
		return d - v.r
	}
	return max(f32)
}

// A clear canvas a pixel wider than w x h on each side, and its middle.
canvas_make :: proc(w, h: f32) -> (cv: Pad_Canvas, mid: [2]f32) {
	cv.w, cv.h = int(math.ceil(w)) + 2, int(math.ceil(h)) + 2
	cv.pix = make([][4]f32, cv.w * cv.h)
	return cv, {f32(cv.w), f32(cv.h)} / 2
}

// Lay `color` over pixel i, `cover` of it.
canvas_put :: proc(cv: ^Pad_Canvas, i: int, color: [4]f32, cover: f32) {
	a := color.a * cover
	src := [4]f32{color.r * a, color.g * a, color.b * a, a}
	cv.pix[i] = src + cv.pix[i] * (1 - a)
}

// Paint a shape over the canvas, its edge a pixel soft: filled, or with
// `rim` only that band inside its edge, or with `stroke` a line along it.
canvas_paint :: proc(cv: ^Pad_Canvas, s: Pad_Shape, color: [4]f32, rim: f32 = 0, stroke: f32 = 0) {
	for y in 0 ..< cv.h {
		for x in 0 ..< cv.w {
			d := shape_distance(s, {f32(x) + 0.5, f32(y) + 0.5})
			if rim > 0 {
				d = max(d, -d - rim)
			}
			if stroke > 0 {
				d = abs(d) - stroke / 2
			}
			if d < 0.5 {
				canvas_put(cv, y * cv.w + x, color, min(0.5 - d, 1))
			}
		}
	}
}

// Paint `text` in the 8x8 font centred on `at`, capitals `height` pixels tall
// and no wider than `width`: the font's pixels, smoothed into round strokes.
canvas_text :: proc(cv: ^Pad_Canvas, text: string, at: [2]f32, height, width: f32, color: [4]f32) {
	COLS :: 8 * 8
	bits: [COLS * 8]u32
	for ch, i in transmute([]u8)text {
		font_glyph(bits[:], COLS, ch, i * 8, 0, 1)
	}
	// The ink's own bounds: the font's cells are padded unevenly.
	lo, hi := [2]int{COLS, 8}, [2]int{}
	for v, i in bits {
		if v != 0 {
			p := [2]int{i % COLS, i / COLS}
			lo, hi = linalg.min(lo, p), linalg.max(hi, p + 1)
		}
	}
	if hi.x <= lo.x {
		return
	}
	ink := [2]f32{f32(hi.x - lo.x), f32(hi.y - lo.y)}
	scale := min(height / ink.y, width / ink.x)
	corner := at - ink * scale / 2
	lit :: proc(bits: []u32, x, y: int) -> f32 {
		return x >= 0 && y >= 0 && x < COLS && y < 8 && bits[y * COLS + x] != 0 ? 1 : 0
	}
	for y in max(int(corner.y - scale), 0) ..< min(int(corner.y + (ink.y + 1) * scale), cv.h) {
		for x in max(int(corner.x - scale), 0) ..< min(int(corner.x + (ink.x + 1) * scale), cv.w) {
			// In font pixels, from the centre of the first.
			u := (f32(x) + 0.5 - corner.x) / scale + f32(lo.x) - 0.5
			v := (f32(y) + 0.5 - corner.y) / scale + f32(lo.y) - 0.5
			i, j := int(math.floor(u)), int(math.floor(v))
			fu, fv := u - f32(i), v - f32(j)
			s := math.lerp(
				math.lerp(lit(bits[:], i, j), lit(bits[:], i + 1, j), fu),
				math.lerp(lit(bits[:], i, j + 1), lit(bits[:], i + 1, j + 1), fu),
				fv,
			)
			cover := clamp((s - 0.5) * scale + 0.5, 0, 1)
			if cover > 0 {
				canvas_put(cv, y * cv.w + x, color, cover)
			}
		}
	}
}

// The canvas as a texture of pad_art.ren, to be drawn centred on (cx, cy); the
// canvas is freed. A sprite with no texture when SDL made none.
canvas_sprite :: proc(cv: Pad_Canvas, cx, cy: f32) -> (s: Pad_Sprite) {
	defer delete(cv.pix)
	argb := make([]u32, len(cv.pix))
	defer delete(argb)
	for v, i in cv.pix {
		if v.a <= 0 {
			continue
		}
		r, g, b := v.r / v.a, v.g / v.a, v.b / v.a
		argb[i] = u32(v.a * 255 + 0.5) << 24 | u32(r * 255 + 0.5) << 16 | u32(g * 255 + 0.5) << 8 | u32(b * 255 + 0.5)
	}
	return pixels_sprite(argb, cv.w, cv.h, cx, cy)
}

// The w x h pixels argb, their opacity not multiplied, as canvas_sprite.
@(private = "file")
pixels_sprite :: proc(argb: []u32, w, h: int, cx, cy: f32) -> (s: Pad_Sprite) {
	s.rect = {i32(math.round(cx - f32(w) / 2)), i32(math.round(cy - f32(h) / 2)), i32(w), i32(h)}
	s.tex = sdl.CreateTexture(pad_art.ren, .ARGB8888, .STATIC, s.rect.w, s.rect.h)
	if s.tex == nil {
		return
	}
	sdl.UpdateTexture(s.tex, nil, raw_data(argb), s.rect.w * 4)
	sdl.SetTextureBlendMode(s.tex, .BLEND)
	return
}

// One part of the pad, half.x by half.y from its middle (cx, cy) to its edges,
// drawn with as many pixels as a console had and shown larger.
@(private = "file")
part_sprite :: proc(part: launcher.Pad_Part, cx, cy: f32, half: [2]f32, over: bool, side: f32, held := false) -> (s: Pad_Sprite) {
	// Its shadow lies round it.
	at := 2 * half * launcher.PAD_ROOM
	k := launcher.pad_scale(side, pad_ps1)
	w, h := max(int(at.x * k + 0.5), 1), max(int(at.y * k + 0.5), 1)
	px := make([]u32, w * h)
	defer delete(px)
	skin: bit_set[launcher.Pad_Skin]
	if pad_ps1 {skin += {.PS1}}
	if over {skin += {.Over}}
	launcher.pad_art(px, w, h, part, skin, held)
	s = pixels_sprite(px, w, h, 0, 0)
	if s.tex != nil {
		sdl.SetTextureScaleMode(s.tex, .Linear)
	}
	s.rect = {i32(math.round(cx - at.x / 2)), i32(math.round(cy - at.y / 2)), i32(math.round(at.x)), i32(math.round(at.y))}
	return
}

// Make the pad's textures for layout `l` with renderer `ren`, the game's
// picture at `picture`, unless they are made for that already. Returns whether
// they were made, and how many SDL failed to make.
pad_art_ready :: proc(ren: ^sdl.Renderer, l: Pad_Layout, picture: sdl.Rect) -> (built: bool, failed: int) {
	if pad_art.ren == ren && pad_art.l == l && pad_art.picture == picture {
		return
	}
	pad_art_destroy()
	pad_art.ren, pad_art.l, pad_art.picture = ren, l, picture
	u := min(l.w, l.h)
	on :: proc(p: sdl.Rect, x, y, hw, hh: f32) -> bool {
		return x + hw > f32(p.x) && x - hw < f32(p.x + p.w) && y + hh > f32(p.y) && y - hh < f32(p.y + p.h)
	}
	// The four keys of the d-pad look alike, as do the four buttons.
	cross_on := on(picture, l.dx, l.dy, l.dr, l.dr)
	face_on := false
	for b in l.face {
		face_on ||= on(picture, b.cx, b.cy, b.hw, b.hh)
	}
	r := l.dr
	for arm, i in PAD_ARMS {
		// Half of its length and of its width.
		long, wide := 0.45 * r, 0.33 * r
		half := [2]f32{long, wide} if arm.dir.x != 0 else {wide, long}
		at := [2]f32{l.dx, l.dy} + arm.dir * (r - long)
		for &s, held in pad_art.arms[i] {
			s = part_sprite(arm.part, at.x, at.y, half, cross_on, u, held == 1)
		}
	}
	for &pair, i in pad_art.keys {
		b := l.face[i] if i < 4 else l.bars[i - 4] if i < 10 else l.thumbs[i - 10]
		over := face_on if i < 4 else on(picture, b.cx, b.cy, b.hw, b.hh)
		for &s, held in pair {
			s = part_sprite(PAD_PARTS[i], b.cx, b.cy, {b.hw, b.hh}, over, u, held == 1)
		}
	}
	if m := l.menu; m != {} {
		for &s, held in pad_art.menu {
			s = part_sprite(.Menu, m[0], m[1], {m[2], m[3]}, on(picture, m[0], m[1], m[2], m[3]), u, held == 1)
		}
		for &s, held in pad_art.fast {
			s = part_sprite(.Fast, m[0], m[1], {m[2], m[3]}, on(picture, m[0], m[1], m[2], m[3]), u, held == 1)
		}
	}
	if a := l.analog; a != {} {
		for &pair, lit in pad_art.analog {
			for &s, held in pair {
				s = part_sprite(.Analog_On if lit == 1 else .Analog, a[0], a[1], {a[2], a[3]}, on(picture, a[0], a[1], a[2], a[3]), u, held == 1)
			}
		}
	}
	for &s, i in pad_art.sticks {
		at := l.sticks[i]
		if at.z <= 0 {
			continue
		}
		over := on(picture, at.x, at.y, at.z, at.z)
		s.ring = part_sprite(.Ring, at.x, at.y, at.z, over, u)
		for &c, held in s.cap {
			c = part_sprite(.Knob, at.x, at.y, STICK_CAP * at.z, over, u, held == 1)
		}
	}
	ring := 0.035 * u
	cv, mid := canvas_make(2 * ring, 2 * ring)
	canvas_paint(&cv, Pad_Box{mid, {ring, ring}, ring}, PAD_INK, rim = max(2, 0.2 * ring))
	pad_art.mark = canvas_sprite(cv, mid.x, mid.y)
	reach := TOUCH_STICK_REACH * u
	knob := 0.45 * reach
	cv, mid = canvas_make(2 * reach, 2 * reach)
	canvas_paint(&cv, Pad_Box{mid, {reach, reach}, reach}, {BTN_BODY.r, BTN_BODY.g, BTN_BODY.b, 0.4})
	canvas_paint(&cv, Pad_Box{mid, {reach, reach}, reach}, BTN_RING, rim = max(2, 0.03 * reach))
	pad_art.ring = canvas_sprite(cv, mid.x, mid.y)
	cv, mid = canvas_make(2 * knob, 2 * knob)
	canvas_paint(&cv, Pad_Box{mid, {knob, knob}, knob}, BTN_BODY_HELD)
	canvas_paint(&cv, Pad_Box{mid, {knob, knob}, knob}, BTN_RING, rim = max(2, 0.1 * knob))
	pad_art.knob = canvas_sprite(cv, mid.x, mid.y)
	for s in pad_sprites() {
		failed += 1 if s.tex == nil && s != {} else 0
	}
	return true, failed
}

// Every sprite pad_art holds.
@(private = "file")
pad_sprites :: proc() -> (all: [2 * (len(pad_art.keys) + len(pad_art.arms)) + 17]Pad_Sprite) {
	all[0], all[1], all[2] = pad_art.mark, pad_art.ring, pad_art.knob
	all[3], all[4] = pad_art.menu[0], pad_art.menu[1]
	all[5], all[6], all[7], all[8] = pad_art.analog[0][0], pad_art.analog[0][1], pad_art.analog[1][0], pad_art.analog[1][1]
	all[9], all[10] = pad_art.fast[0], pad_art.fast[1]
	n := 11
	for s in pad_art.sticks {
		all[n], all[n + 1], all[n + 2] = s.ring, s.cap[0], s.cap[1]
		n += 3
	}
	for pair in pad_art.keys {
		all[n], all[n + 1] = pair[0], pair[1]
		n += 2
	}
	for pair in pad_art.arms {
		all[n], all[n + 1] = pair[0], pair[1]
		n += 2
	}
	return
}

// Free the pad's textures (before its renderer goes).
pad_art_destroy :: proc() {
	for s in pad_sprites() {
		if s.tex != nil {
			sdl.DestroyTexture(s.tex)
		}
	}
	pad_art = {}
}

// `s` drawn where it was made, `opacity` of it.
pad_sprite_draw :: proc(s: Pad_Sprite, opacity: f32) {
	if s.tex == nil {return} // left out, or SDL made none
	rect := s.rect
	sdl.SetTextureAlphaMod(s.tex, u8(255 * clamp(opacity, 0, 1)))
	sdl.RenderCopy(pad_art.ren, s.tex, nil, &rect)
}

// `s` drawn centred on `at`.
pad_sprite_at :: proc(s: Pad_Sprite, at: [2]f32, opacity: f32) {
	s := s
	s.rect.x = i32(math.round(at.x - f32(s.rect.w) / 2))
	s.rect.y = i32(math.round(at.y - f32(s.rect.h) / 2))
	pad_sprite_draw(s, opacity)
}

// The d-pad, each arm lit while `held` holds it.
cross_draw :: proc(held: Buttons, opacity: f32) {
	for arm, i in PAD_ARMS {
		pad_sprite_draw(pad_art.arms[i][1 if arm.button in held else 0], opacity)
	}
}

// The console's pad, each part lit while `held` holds it (after
// pad_art_ready).
pad_draw :: proc(l: Pad_Layout, held: Buttons, opacity: f32) {
	cross_draw(held, opacity)
	for b, i in l.face {
		pad_sprite_draw(pad_art.keys[i][b.button in held ? 1 : 0], opacity)
	}
	for b, i in l.bars {
		pad_sprite_draw(pad_art.keys[len(l.face) + i][b.button in held ? 1 : 0], opacity)
	}
	menu, analog := 0, 0
	for f in touch_fingers {
		menu |= 1 if f.down && f.menu else 0
		analog |= 1 if f.down && f.analog else 0
	}
	pad_sprite_draw(pad_art.fast[menu] if fast_on else pad_art.menu[menu], opacity)
	pad_sprite_draw(pad_art.analog[1 if touch_sticks && !touch_left_only else 0][analog], opacity)
	if !touch_sticks {
		return
	}
	for b, i in l.thumbs {
		if b.hw <= 0 {continue}
		pad_sprite_draw(pad_art.keys[len(l.face) + len(l.bars) + i][b.button in held ? 1 : 0], opacity)
	}
	// A stick stands where it is, leaning with the finger that has it, or
	// under a finger put down far from it.
	for s, i in pad_art.sticks {
		if l.sticks[i].z <= 0 {continue}
		at, lean, held := l.sticks[i].xy, [2]f32{}, 0
		for f in touch_fingers {
			if f.down && int(f.stick) == i + 1 {
				held = 1
				lean = (f.last - f.start) / (TOUCH_STICK_REACH * min(l.w, l.h))
				at = f.start if !f.near else l.sticks[i].xy
			}
		}
		pad_sprite_at(s.ring, at, opacity)
		pad_sprite_at(s.cap[held], at + lean * STICK_LEAN * l.sticks[i].z, opacity)
	}
}

// The ring the last tap left, while it fades.
touch_mark_draw :: proc() {
	if age := sdl.GetTicks() - touch_mark.ms; touch_mark.ms != 0 && age < TAP_MARK_MS {
		pad_sprite_at(pad_art.mark, touch_mark.at, 1 - f32(age) / TAP_MARK_MS)
	}
}
