// Touch controls for a phone: an on-screen pad, so a game made for a
// controller can be played with the thumbs, or the port's own buttons in its
// place (touch_layout.odin).
//
// SDL would turn a touch into a synthetic mouse event, and the mouse already
// means the port's own panel (mouse.odin), so that is switched off. SDL also
// rewrites a finger's position into the renderer's logical canvas, which
// changes shape with the picture and has nothing outside it. So the fingers
// are taken by an event filter, which sees them first, as fractions of the
// whole surface: the surface the pad is drawn on (pad_draw.odin), from the
// same layout (pad_layout).
//
// A finger put down off the pad is on the picture: dragged, it turns the
// camera as a mouse drag does, or with a stick in the port's layout and on
// the left of the screen it steers that; lifted where it went down, it is a
// tap, which the game takes (tap.odin).
package psx_host

import "base:runtime"
import "core:c"
import "core:math"
import "core:math/linalg"
import "core:sync"
import "ps:core"
import sdl "vendor:sdl2"
import cpu "../cpu"
import gpu "../gpu"

TOUCH_MAX_FINGERS :: 8
// Touches waiting for the game's thread: a finger's moves are merged, so
// this holds many presents' worth.
TOUCH_QUEUE :: 128
// How far a finger on the picture travels before it drags, of the screen's
// short side, and how long a still one may rest and still be a tap.
DRAG_SLOP :: 0.025
TAP_MS :: 400
// The mouse drag, in window pixels, that a finger crossing the screen's whole
// width is worth: half a turn at the default speed.
DRAG_WIDTH_PX :: 600
// The port's stick: the part of the screen's width a finger steers it in,
// its reach in the screen's short side, and the parts of that which hold
// still and from which it leans all the way. The game runs past a lean of
// its own (run_tilt, 0.7), so a push past about 0.55 of the reach runs.
STICK_SIDE :: 0.45
STICK_REACH :: 0.14
STICK_DEAD :: 0.15
STICK_FULL :: 0.72
// How far a drag goes for each d-pad step of a layout that swipes, of the
// short side, and the steps that may wait to be pressed.
SWIPE_STEP :: 0.075
SWIPE_QUEUE :: 8
// How far outside a button of the port's a finger still takes it, of the
// short side.
BUTTON_SLACK :: 0.025

Finger_Kind :: enum u8 {
	Down,
	Move,
	Up,
}

Touch_Event :: struct {
	kind: Finger_Kind,
	id:   i64,
	x, y: f32,
	ms:   u32,
}

// Filled on Android's UI thread, drained on the game's.
@(private)
touch_queue: struct {
	lock:   sync.Mutex,
	events: [TOUCH_QUEUE]Touch_Event,
	n:      int,
	// A touch did not fit: every finger is let go, so none sticks.
	lost:   bool,
}

Touch_Finger :: struct {
	id:   i64,
	down: bool,
	// Put down on the d-pad: it steers until lifted, however far it slides.
	dpad: bool,
	bits: u16,
	// Put down on a button of the port's layout, which it holds until lifted:
	// that button's action, if it has one.
	button: bool,
	action: u8,
	// A drag that steers the stick: `start` is the stick's middle, which
	// follows a finger that outruns its reach, and `tilt` where it leans.
	stick_side: bool,
	stick:      bool,
	tilt:       [2]f32,
	// Put down off the pad, on the picture: where and when, where it was last,
	// and whether it has moved far enough to be a drag.
	screen:   bool,
	dragging: bool,
	start:    [2]f32,
	last:     [2]f32,
	at:       u32,
	// A swipe's axis, once it has set off: 1 across, 2 up and down.
	axis:     u8,
	// Its screen is gone (touch_flush): it does nothing more until lifted.
	spent:    bool,
}

// The d-pad steps swipes asked for, pressed one after another so the game
// sees each (swipe_pump).
@(private)
swipes: struct {
	bits: [SWIPE_QUEUE]u16,
	n:    int,
	next: u64, // the present the next may be pressed at
}

// Where and when the last tap fell, in surface pixels: the pad marks it.
@(private)
tap_mark: struct {
	at: [2]f32,
	ms: u32,
}

@(private)
touch: [TOUCH_MAX_FINGERS]Touch_Finger

// A button of the pad: its centre and half size, in output pixels. A round
// one has hw == hh.
Pad_Button :: struct {
	bit:    u16,
	cx, cy: f32,
	hw, hh: f32,
}

// Where the pad's parts are on a screen of w x h pixels.
Pad_Layout :: struct {
	w, h:       f32,
	// The d-pad: its centre, and how far its arms reach.
	dx, dy, dr: f32,
	// Triangle, circle, cross, square.
	face:       [4]Pad_Button,
	// L2, L1, R2, R1, Select, Start.
	bars:       [6]Pad_Button,
}

pad_layout :: proc(w, h: i32) -> (l: Pad_Layout) {
	l.w, l.h = f32(w), f32(h)
	// Everything is sized from the screen's short side (its height, held
	// sideways), so a longer phone only moves the two hands apart.
	u := f32(min(w, h))
	l.dx, l.dy, l.dr = 0.28 * u, l.h - 0.25 * u, 0.19 * u
	fx, fy := l.w - 0.31 * u, l.h - 0.27 * u
	r, o := 0.078 * u, 0.14 * u
	l.face = {
		{PAD_TRIANGLE, fx, fy - o, r, r},
		{PAD_CIRCLE, fx + o, fy, r, r},
		{PAD_CROSS, fx, fy + o, r, r},
		{PAD_SQUARE, fx - o, fy, r, r},
	}
	sw, sh := 0.11 * u, 0.05 * u
	mw, mh := 0.095 * u, 0.0375 * u
	// Select and Start sit at the bottom, between the two hands; a screen too
	// narrow for them side by side there (a tablet nearer square) stacks them.
	y := l.h - 0.075 * u
	slct, strt := [2]f32{l.w / 2 - 0.13 * u, y}, [2]f32{l.w / 2 + 0.13 * u, y}
	if l.w < 1.65 * u {
		slct, strt = {l.w / 2, y - 0.11 * u}, {l.w / 2, y}
	}
	l.bars = {
		{PAD_L2, 0.2 * u, 0.085 * u, sw, sh},
		{PAD_L1, 0.2 * u, 0.215 * u, sw, sh},
		{PAD_R2, l.w - 0.2 * u, 0.085 * u, sw, sh},
		{PAD_R1, l.w - 0.2 * u, 0.215 * u, sw, sh},
		{PAD_SELECT, slct.x, slct.y, mw, mh},
		{PAD_START, strt.x, strt.y, mw, mh},
	}
	return
}

// Whether a finger put down here takes the d-pad.
pad_on_dpad :: proc(l: Pad_Layout, x, y: f32) -> bool {
	return math.hypot(x - l.dx, y - l.dy) <= 1.35 * l.dr
}

// The directions a finger steering the d-pad holds: the arm it points to,
// two of them within 15 degrees of a diagonal, none at the middle.
pad_dpad_bits :: proc(l: Pad_Layout, x, y: f32) -> (bits: u16) {
	vx, vy := x - l.dx, y - l.dy
	d := math.hypot(vx, vy)
	if d < 0.16 * l.dr {
		return 0
	}
	// Half the distance is cos 60: each arm takes 120 degrees, and
	// neighbours share 30.
	if vx > d / 2 {bits |= PAD_RIGHT}
	if vx < -d / 2 {bits |= PAD_LEFT}
	if vy > d / 2 {bits |= PAD_DOWN}
	if vy < -d / 2 {bits |= PAD_UP}
	return
}

// The button a finger here holds, or 0: the nearest face button in reach, or
// the shoulder, Select or Start it is on or just beside.
pad_button_bits :: proc(l: Pad_Layout, x, y: f32) -> (bit: u16) {
	best := max(f32)
	for b in l.face {
		d := math.hypot(x - b.cx, y - b.cy)
		if d <= 1.45 * b.hw && d < best {
			best, bit = d, b.bit
		}
	}
	slack := 0.025 * min(l.w, l.h)
	for b in l.bars {
		// How far outside the bar's own edges.
		ox, oy := max(abs(x - b.cx) - b.hw, 0), max(abs(y - b.cy) - b.hh, 0)
		d := math.hypot(ox, oy)
		if ox <= slack && oy <= slack && d < best {
			best, bit = d, b.bit
		}
	}
	return
}

// Take the touches for the pad. Before the first event.
touch_init :: proc() {
	sdl.SetHint(sdl.HINT_TOUCH_MOUSE_EVENTS, "0")
	sdl.SetEventFilter(touch_filter, nil)
}

// Whether the mouse has acted as a finger (SDL_MOUSE_TOUCH_EVENTS=1); its
// presses then belong to the touch pad, not to the mouse's bindings.
@(private)
touch_from_mouse: bool

// Keep a finger's event for the pad, and out of SDL's queue.
@(private)
touch_filter :: proc "c" (_: rawptr, ev: ^sdl.Event) -> c.int {
	kind: Finger_Kind
	#partial switch ev.type {
	case .FINGERDOWN:
		kind = .Down
	case .FINGERMOTION:
		kind = .Move
	case .FINGERUP:
		kind = .Up
	case:
		return 1
	}
	context = runtime.default_context()
	f := ev.tfinger
	// SDL_MOUSE_TOUCH_EVENTS=1 (a mouse, or a remote desktop's taps, standing
	// in for a finger): each such touch has a mouse press as its twin, which
	// SDL queues after this touch. mouse_button drops the twin from then on,
	// so a tap does not press the mouse's own buttons too.
	if f.touchId == sdl.MOUSE_TOUCH_ID {
		touch_from_mouse = true
	}
	finger_put(kind, i64(f.fingerId), {f.x, f.y}, f.timestamp)
	return 0
}

// A finger at `p`, as fractions of the surface, for the game's thread.
@(private)
finger_put :: proc(kind: Finger_Kind, id: i64, p: [2]f32, ms: u32) {
	touch_push({kind, id, p.x, p.y, ms})
}

@(private)
touch_push :: proc(e: Touch_Event) {
	sync.mutex_guard(&touch_queue.lock)
	q := &touch_queue
	if e.kind == .Move {
		#reverse for &last in q.events[:q.n] {
			if last.id != e.id {
				continue
			}
			if last.kind == .Move {
				last = e
				return
			}
			break
		}
	}
	if q.n == TOUCH_QUEUE {
		q.lost = true
		return
	}
	q.events[q.n] = e
	q.n += 1
}

// Apply the touches waiting (poll_events).
touch_pump :: proc() {
	events: [TOUCH_QUEUE]Touch_Event
	n: int
	lost: bool
	{
		sync.mutex_guard(&touch_queue.lock)
		n, lost = touch_queue.n, touch_queue.lost
		copy(events[:n], touch_queue.events[:n])
		touch_queue.n, touch_queue.lost = 0, false
	}
	if n > 0 {
		l := pad_layout(pad_output_size())
		for e in events[:n] {
			touch_apply(l, e)
		}
	}
	if lost {
		touch = {}
	}
	swipe_pump()
}

@(private)
swipe_pump :: proc() {
	if swipes.n == 0 || cpu.presents < swipes.next {
		return
	}
	press_for(swipes.bits[0], TAP_HOLD)
	core.device_used(.PlayStation)
	copy(swipes.bits[:], swipes.bits[1:swipes.n])
	swipes.n -= 1
	swipes.next = cpu.presents + TAP_HOLD + TAP_HOLD / 2
}

@(private)
touch_apply :: proc(l: Pad_Layout, e: Touch_Event) {
	// The finger's slot, or a free one.
	slot, free := -1, -1
	for f, i in touch {
		if !f.down {
			free = i
		} else if f.id == e.id {
			slot = i
		}
	}
	x, y := e.x * l.w, e.y * l.h
	switch e.kind {
	case .Down:
		if slot < 0 {
			slot = free
		}
		if slot < 0 {
			return
		}
		f := &touch[slot]
		f^ = {id = e.id, down = true}
		if touch_custom.on {
			custom_down(l, f, {x, y})
		} else {
			f.dpad = pad_on_dpad(l, x, y)
			f.bits = f.dpad ? pad_dpad_bits(l, x, y) : pad_button_bits(l, x, y)
		}
		if !f.dpad && !f.button && f.bits == 0 {
			f.screen, f.start, f.last, f.at = true, {x, y}, {x, y}, e.ms
			return
		}
		// The player has the controls: a tap's walk ends.
		taps.stopped = true
		if f.bits != 0 {
			// A tap shorter than a game tick still reaches the game.
			press_for(f.bits, TAP_HOLD)
			core.device_used(.PlayStation)
		}
	case .Move:
		if slot >= 0 && !touch[slot].spent {
			f := &touch[slot]
			if f.screen {
				touch_drag(l, f, {x, y})
				return
			}
			if f.dpad {
				f.bits = pad_dpad_bits(l, x, y)
			} else if !f.button {
				// The console's pad lets a thumb roll across its buttons.
				f.bits = pad_button_bits(l, x, y)
			}
			taps.stopped ||= f.bits != 0
		}
	case .Up:
		if slot >= 0 {
			f := touch[slot]
			touch[slot] = {}
			if f.screen && !f.dragging && e.ms - f.at <= TAP_MS {
				touch_tap(l, f.start)
			}
		}
	}
}

// A finger put down on the port's layout: one of its buttons, its cross, or
// neither, which leaves it to the picture.
@(private)
custom_down :: proc(l: Pad_Layout, f: ^Touch_Finger, p: [2]f32) {
	layout := &touch_custom.layout
	if i, ok := custom_hit(l, p); ok {
		c := layout.controls[i]
		f.button, f.bits, f.action = true, c.bits, c.action
		if c.action != 0 {
			touch_custom.action = c.action
		}
		return
	}
	if layout.move == .Cross && pad_on_dpad(l, p.x, p.y) {
		f.dpad = true
		f.bits = pad_dpad_bits(l, p.x, p.y)
		return
	}
	f.stick_side = layout.move == .Stick && p.x < STICK_SIDE * l.w
}

// The centre and half size of a control of the port's, in surface pixels;
// false for one on an inset not shown.
@(private)
control_place :: proc(l: Pad_Layout, c: Touch_Control) -> (centre, half: [2]f32, ok: bool) {
	u := min(l.w, l.h)
	at := c.at * u
	half, ok = c.size * u, true
	switch c.anchor {
	case .Top_Left:
		centre = at
	case .Top_Right:
		centre = {l.w - at.x, at.y}
	case .Bottom_Left:
		centre = {at.x, l.h - at.y}
	case .Bottom_Right:
		centre = {l.w - at.x, l.h - at.y}
	case .Bottom:
		centre = {l.w / 2 + at.x, l.h - at.y}
	case .Inset:
		if !osd_inset_shown {
			return {}, {}, false
		}
		r := inset_canvas_rect()
		scale, corner := canvas_on_surface(l)
		half = {f32(r.w), f32(r.h)} * scale / 2
		centre = corner + {f32(r.x), f32(r.y)} * scale + half
	}
	return
}

// The control of the port's a finger at `p` takes: the nearest in reach.
@(private)
custom_hit :: proc(l: Pad_Layout, p: [2]f32) -> (index: int, ok: bool) {
	slack := BUTTON_SLACK * min(l.w, l.h)
	best := slack
	for c, i in touch_custom.layout.controls[:touch_custom.layout.n] {
		centre, half := control_place(l, c) or_continue
		// How far outside the button's rounded edge.
		round := min(half.x, half.y)
		q := linalg.abs(p - centre) - half + round
		d := linalg.length(linalg.max(q, [2]f32{})) + min(max(q.x, q.y), 0) - round
		if d <= best {
			index, ok, best = i, true, d
		}
	}
	return
}

// Where the logical canvas lies on the surface, letterboxed: its pixels'
// size and its corner.
@(private)
canvas_on_surface :: proc(l: Pad_Layout) -> (scale: f32, corner: [2]f32) {
	cw := f32(canvas_width())
	scale = min(l.w / cw, l.h / WINDOW_H)
	corner = ([2]f32{l.w, l.h} - [2]f32{cw, WINDOW_H} * scale) / 2
	return
}

// A swipe moved to `p`: a d-pad step for each SWIPE_STEP along its axis.
@(private)
swipe_drag :: proc(l: Pad_Layout, f: ^Touch_Finger, p: [2]f32) {
	step := SWIPE_STEP * min(l.w, l.h)
	if f.axis == 0 {
		d := p - f.start
		f.axis = abs(d.x) > abs(d.y) ? 1 : 2
	}
	i := int(f.axis - 1)
	for abs(p[i] - f.last[i]) >= step {
		forward := p[i] > f.last[i]
		bit: u16 = i == 0 ? (forward ? PAD_RIGHT : PAD_LEFT) : (forward ? PAD_DOWN : PAD_UP)
		if swipes.n < SWIPE_QUEUE {
			swipes.bits[swipes.n] = bit
			swipes.n += 1
		}
		f.last[i] += forward ? step : -step
	}
}

// A finger of a panning layout moved to `p`: alone it moves the picture, with
// another on it the two pinch it.
@(private)
pan_drag :: proc(l: Pad_Layout, f: ^Touch_Finger, p: [2]f32) {
	scale, corner := canvas_on_surface(l)
	g := touch_custom.gesture.? or_else Touch_Gesture{zoom = 1}
	move := p - f.last
	middle := p
	for &o in touch {
		if !o.down || !o.screen || o.id == f.id {
			continue
		}
		before, after := linalg.length(f.last - o.last), linalg.length(p - o.last)
		if before > 1 && after > 1 {
			g.zoom *= after / before
		}
		move /= 2
		middle = (p + o.last) / 2
		o.dragging = true // a pinch's still finger is no tap
		break
	}
	g.pan += move / scale
	g.at = (middle - corner) / scale - {f32(canvas_4x3().x), 0}
	touch_custom.gesture = g
	f.last = p
}

// A finger on the picture moved to `p`.
@(private)
touch_drag :: proc(l: Pad_Layout, f: ^Touch_Finger, p: [2]f32) {
	u := min(l.w, l.h)
	if !f.dragging {
		if math.hypot(p.x - f.start.x, p.y - f.start.y) < DRAG_SLOP * u {
			return
		}
		f.dragging = true
		f.stick = f.stick_side
	}
	if touch_custom.on && touch_custom.layout.swipe && !f.stick {
		swipe_drag(l, f, p)
		return
	}
	if touch_custom.on && touch_custom.layout.pan {
		pan_drag(l, f, p)
		return
	}
	if f.stick {
		taps.stopped = true
		reach := STICK_REACH * u
		v := p - f.start
		if n := linalg.length(v); n > reach {
			v *= reach / n
			f.start = p - v
		}
		f.last = p
		lean := linalg.length(v) / reach
		tilt := clamp((lean - STICK_DEAD) / (STICK_FULL - STICK_DEAD), 0, 1)
		f.tilt = tilt == 0 ? {} : v / reach * (tilt / lean)
		return
	}
	mouse_drag_add((p - f.last) / l.w * DRAG_WIDTH_PX)
	f.last = p
}

// The stick of the port's layout: x right and y down, as host.sticks.
@(private)
touch_tilt :: proc() -> (tilt: [2]f32) {
	if !touch_custom.on || touch_custom.layout.move != .Stick {
		return
	}
	for f in touch {
		if f.down && f.stick {
			tilt = f.tilt
		}
	}
	return
}

// Whether a finger holds a button of the port's with `action`.
touch_holds_action :: proc(action: u8) -> bool {
	for f in touch {
		if f.down && f.action == action {
			return true
		}
	}
	return false
}

// A tap at surface pixel `p`: where that is on the game's screen, out of the
// letterboxed canvas and past its sides' extra columns (logical_size_sync).
@(private)
touch_tap :: proc(l: Pad_Layout, p: [2]f32) {
	if touch_custom.on && touch_custom.layout.tap_bits != 0 {
		tap_mark = {p, sdl.GetTicks()}
		press_for(touch_custom.layout.tap_bits, TAP_HOLD)
		core.device_used(.PlayStation)
		return
	}
	if gpu.display.w <= 0 || gpu.display.h <= 0 {
		return
	}
	scale, corner := canvas_on_surface(l)
	at := (p - corner) / scale
	at.x -= f32(canvas_4x3().x)
	tap_mark = {p, sdl.GetTicks()}
	tap_put(at * {f32(gpu.display.w) / WINDOW_W, f32(gpu.display.h) / WINDOW_H})
}

// Spend the fingers now down: the screen they were put on is gone, and none
// is to hold a button, walk or tap on the next one.
touch_flush :: proc() {
	for &f in touch {
		if f.down {
			f = {id = f.id, down = true, spent = true}
		}
	}
}

// Let every finger go (the app lost the screen: lifts there go unreported).
touch_release :: proc() {
	touch = {}
	sync.mutex_guard(&touch_queue.lock)
	touch_queue.n = 0
}

// The buttons the fingers hold, in the game's layout.
touch_held :: proc() -> (held: u16) {
	for f in touch {
		if f.down {
			held |= f.bits
		}
	}
	return
}
