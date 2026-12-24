// Where the touch controls are when the player has not moved them, on a phone
// or a tablet held either way, as most emulators have them. Every host lays its
// pad out with this, and answers touches where it says.
//
// Upright, from the top: the game's picture, L2 L1 and R1 R2 under it, the d-pad
// and the four buttons, the two sticks right under them, and a row of Select,
// Menu and Start. Sideways: the shoulders in the upper corners, the d-pad and the
// buttons under them, the sticks right under those; Select and Start low in the
// middle. A thumb goes from a button to its stick without the hand moving. Beside a 4:3 picture the parts keep off it where the strips have room.
package launcher

import "core:math"

// A part's middle and half its size, in the screen's pixels.
Pad_Place :: struct {
	x, y, hw, hh: f32,
}

Pad_Places :: struct {
	at:            [Pad_Part]Pad_Place, // no size for a part that is not shown
	picture:       Pad_Place, // the game's, 4:3
	dpad:          Pad_Place, // the arms' reach
	sticks:        [2]Pad_Place, // the sticks at rest: the left's ring, the right's
	analog:        Pad_Place, // the PS1 pad's ANALOG, for a host that has it
	u:             f32, // pixels to one of the sizes below
	slack:         f32, // how far outside a part a finger still has it
}

// The smallest thing a finger has to hit, in points, its slack counted.
PAD_TARGET :: 44

// The sizes, in points on a phone 393 across.
@(private = "file")
SHOULDER :: [2]f32{41, 23}
@(private = "file")
FACE :: 78 // the four buttons, from their middle to their edge
@(private = "file")
FACE_AT :: 50 // a button's middle
@(private = "file")
CROSS :: 72
@(private = "file")
SMALL :: [2]f32{35, 13} // Select, Start
@(private = "file")
STICK :: 52
@(private = "file")
STICK_LEAST :: 36
@(private = "file")
THUMB :: 20 // L3, R3
@(private = "file")
ANALOG :: 35 // half its width
@(private = "file")
NEAR :: 8 // from the d-pad's or the buttons' edge to the stick's ring

// The places on a screen of w by h pixels, `inset` (top, right, bottom, left) of
// them under a cutout or the system's bars. `density` is the pixels in a point
// (a CSS pixel's, 1/160 inch), 0 when it is not known; `size` what the player
// made of the controls, 1 as they are. Without `sticks` (a pad that has none)
// neither they nor L3 and R3 have a place.
pad_place :: proc(w, h: f32, inset: [4]f32 = {}, density: f32 = 0, size: f32 = 1, sticks := true) -> (p: Pad_Places) {
	if w <= 0 || h <= 0 {
		return
	}
	pt := density
	if pt <= 0 {
		// A phone's screen, or a window as large as one.
		pt = min(w, h) / 393 if min(w, h) > 500 else 1
	}
	u := clamp(min(w, h) / pt / 393, 0.9, 1.35) * clamp(size, 0.6, 1.6) * pt
	if h > w {
		upright(&p, w, h, inset, pt, u, sticks)
	} else {
		sideways(&p, w, h, inset, pt, u, sticks)
	}
	p.slack = max(10 * p.u, 10 * pt, PAD_TARGET * pt / 2 - p.at[.Select].hh)
	return
}

@(private = "file")
upright :: proc(p: ^Pad_Places, w, h: f32, inset: [4]f32, pt, size: f32, sticks: bool) {
	// The two hands side by side.
	u := min(size, w / 2 / (2 * FACE + 8))
	top, bottom := inset[0], h - max(inset[2], 12 * pt)
	high := w * 3 / 4
	// Everything under the picture with the least between.
	NEED :: 10 + 2 * SHOULDER.y + 10 + 2 * FACE + 10 + 2 * SMALL.y
	need: f32 = NEED + (NEAR + 2 * STICK_LEAST if sticks else 12 + 2 * SMALL.y)
	room := bottom - top - high
	if need * u > room {
		u = room / need
	}
	// The picture gives way last.
	if least := min(0.86 * pt, u); u < least {
		u = least
		high = max(bottom - top - need * u, 0.3 * h)
		room = bottom - top - high
		u = min(u, room / need)
	}
	pw := min(w, high * 4 / 3)
	p.u = u
	p.picture = {w / 2, top + high / 2, pw / 2, high / 2}

	// What is left goes to the sticks first, then above and below the whole, so
	// that the thumbs' parts stay together.
	r: f32 = STICK_LEAST
	free := max(room / u - need, 0)
	if sticks {
		r += min(free / 2, STICK - STICK_LEAST)
		free -= 2 * (r - STICK_LEAST)
	}
	half := w / 2 / u
	// Each side's row of two, clear of the other's.
	sw := min(SHOULDER.x, (half - 14 - 8 - 6) / 4)
	y := top / u + high / u + 10 + min(free * 0.35, 90)
	shoulders(p, u, w, 14 + sw, 14 + 3 * sw + 8, y + SHOULDER.y, {sw, SHOULDER.y})
	y += 2 * SHOULDER.y + 10 + min(free * 0.12, 24) + FACE
	x := min(94, half - FACE - 3)
	hands(p, u, w, x, x, y, CROSS, FACE)
	y += FACE
	if !sticks {
		y += 12 + min(free * 0.12, 16) + SMALL.y
		put(p, .Select, w / 2 - 38 * u, y * u, SMALL * u)
		put(p, .Start, w / 2 + 38 * u, y * u, SMALL * u)
		put(p, .Menu, w / 2, bottom - SMALL.y * u, {30, SMALL.y} * u)
		p.analog = beside_menu(p^, pt, {ANALOG, SMALL.y} * u)
		return
	}
	y += NEAR + r
	at := x + 6
	p.sticks[0] = {at * u, y * u, r * u, r * u}
	p.sticks[1] = {w - at * u, y * u, r * u, r * u}
	row := y + r + 10 + min(free * 0.08, 12) + SMALL.y
	// Far enough that Menu has its whole target, the others' slack beside it,
	target := PAD_TARGET / 2 * pt / u
	// and clear of L3 and R3 where the player made them all larger.
	across := max(min(86, half - 2 * THUMB - 4 - SMALL.x - 6), target + max(10, 10 * pt / u, target - SMALL.y) + SMALL.x + 1)
	put(p, .Select, w / 2 - across * u, row * u, SMALL * u)
	put(p, .Menu, w / 2, row * u, {30, SMALL.y} * u)
	put(p, .Start, w / 2 + across * u, row * u, SMALL * u)
	p.analog = {w / 2, y * u, min(ANALOG, half - at - r - 4) * u, SMALL.y * u} // between the sticks
	// L3 and R3 outside the sticks, low, by the edge.
	out: f32 = THUMB + 4
	apart := r + THUMB + 9
	down := min(math.sqrt(max(apart * apart - (at - out) * (at - out), 0)), bottom / u - THUMB - y)
	put(p, .L3, out * u, (y + down) * u, THUMB * u)
	put(p, .R3, w - out * u, (y + down) * u, THUMB * u)
}

@(private = "file")
sideways :: proc(p: ^Pad_Places, w, h: f32, inset: [4]f32, pt, size: f32, sticks: bool) {
	// From the top: 12, a shoulder, 10 at least, the buttons, 8, a stick, 38.
	u := min(size, (h - inset[0] - inset[2]) / (323 if sticks else 256))
	p.u = u
	high := min(h, w * 3 / 4)
	p.picture = {w / 2, h / 2, high * 2 / 3, high / 2}
	bottom := h - inset[2]
	// The parts keep the same distance from both edges.
	edge := max(inset[1], inset[3], 8 * pt)
	room := (w / 2 - p.picture.hw - edge) / u
	c: f32 = 64
	x := edge / u + 16 + c
	sw: f32 = 31
	stick: f32 = 44
	fits := room >= 2 * 54
	if fits {
		c = min(c, room / 2 - 1)
		x = edge / u + min(room / 2, 16 + c)
		sw = min(sw, (room - 8) / 4)
	}
	cy := bottom / u - (198 if sticks else 130)
	// In the corners; on a tablet not out of a hand's reach.
	sy := max(inset[0] / u + 31, cy - c - (60 if sticks else 160) - 19)
	sx := max(x, edge / u + 2 * sw + 3)
	shoulders(p, u, w, sx - sw - 3, sx + sw + 3, sy, {sw, 19})
	hands(p, u, w, x, x, cy, c * 58 / 64, c)
	put(p, .Select, w / 2 - 38 * u, bottom - 23 * u, {33, 12} * u)
	put(p, .Start, w / 2 + 38 * u, bottom - 23 * u, {33, 12} * u)
	put(p, .Menu, w / 2, inset[0] + 20 * u, {29, 12} * u)
	p.analog = beside_menu(p^, pt, {ANALOG, 12} * u)
	if !sticks {
		return
	}
	at := x + 10
	if fits {
		at = min(at, edge / u + room - stick)
	}
	y := bottom / u - 82
	p.sticks[0] = {at * u, y * u, stick * u, stick * u}
	p.sticks[1] = {w - at * u, y * u, stick * u, stick * u}
	// In the lower corners, outside the sticks.
	t := max(at - 66, edge / u + 18)
	put(p, .L3, t * u, bottom - 24 * u, 18 * u)
	put(p, .R3, w - t * u, bottom - 24 * u, 18 * u)
}

// Right of MENU, far enough that each keeps a finger's whole target; under it
// where R1 is in the way.
@(private = "file")
beside_menu :: proc(p: Pad_Places, pt: f32, half: [2]f32) -> Pad_Place {
	m := p.at[.Menu]
	gap := max(12 * pt, 10 * p.u)
	x := m.x + m.hw + gap + half.x
	if b := p.at[.R1]; x + half.x + gap > b.x - b.hw && m.y + m.hh > b.y - b.hh - gap && m.y - m.hh < b.y + b.hh + gap {
		return {m.x, m.y + m.hh + gap + half.y, half.x, half.y}
	}
	return {x, m.y, half.x, half.y}
}

@(private = "file")
put :: proc(p: ^Pad_Places, part: Pad_Part, x, y: f32, half: [2]f32) {
	p.at[part] = {x, y, half.x, half.y}
}

// L2 at `outer` and L1 at `inner` from the left edge, R2 and R1 from the right.
@(private = "file")
shoulders :: proc(p: ^Pad_Places, u, w, outer, inner, y: f32, half: [2]f32) {
	put(p, .L2, outer * u, y * u, half * u)
	put(p, .L1, inner * u, y * u, half * u)
	put(p, .R1, w - inner * u, y * u, half * u)
	put(p, .R2, w - outer * u, y * u, half * u)
}

// The d-pad, r from its middle to its edge, and the four buttons, c.
@(private = "file")
hands :: proc(p: ^Pad_Places, u, w, left, right, y, r, c: f32) {
	p.dpad = {left * u, y * u, r * u, r * u}
	DIRS := [4][2]f32{{0, -1}, {1, 0}, {0, 1}, {-1, 0}}
	for part, i in ([4]Pad_Part{.Up, .Right, .Down, .Left}) {
		d := DIRS[i]
		// Half of an arm's length and of its width.
		long, wide := 0.45 * r, 0.33 * r
		put(p, part, (left + d.x * (r - long)) * u, (y + d.y * (r - long)) * u, ([2]f32{long, wide} if d.x != 0 else {wide, long}) * u)
	}
	k := c / FACE
	for part, i in ([4]Pad_Part{.Triangle, .Circle, .Cross, .Square}) {
		d := DIRS[i] * FACE_AT * k
		put(p, part, w - (right - d.x) * u, (y + d.y) * u, (FACE - FACE_AT) * k * u)
	}
}
