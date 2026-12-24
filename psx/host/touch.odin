// The port's side of the touch pad (core/touch.odin): its own buttons in the
// pad's place (touch_layout.odin), and what a finger off the pad does.
//
// A finger put down off the pad is on the picture: dragged, it turns the
// camera as a mouse drag does, or with a stick in the port's layout and on
// the left of the screen it steers that; lifted where it went down, it is a
// tap, which the game takes (tap.odin).
package psx_host

import "core:math/linalg"
import "ps:core"
import sdl "vendor:sdl2"
import cpu "../cpu"
import gpu "../gpu"

// The mouse drag, in window pixels, that a finger crossing the screen's whole
// width is worth: half a turn at the default speed.
DRAG_WIDTH_PX :: 600
// The port's stick: the part of the screen's width a finger steers it in. The
// game runs past a lean of its own (run_tilt, 0.7), so a push past about 0.55
// of the reach (core.TOUCH_STICK_REACH) runs.
STICK_SIDE :: 0.45
// How far a drag goes for each d-pad step of a layout that swipes, of the
// short side, and the steps that may wait to be pressed.
SWIPE_STEP :: 0.075
SWIPE_QUEUE :: 8
// How far outside a button of the port's a finger still takes it, of the
// short side.
BUTTON_SLACK :: 0.025

// The d-pad steps swipes asked for, pressed one after another so the game
// sees each (swipe_pump).
@(private)
swipes: struct {
	bits: [SWIPE_QUEUE]u16,
	n:    int,
	next: u64, // the present the next may be pressed at
}

// Apply the touches waiting (poll_events).
@(private)
touch_pump :: proc() {
	pad_mode_follow()
	w, h := pad_output_size()
	core.touch_pump(w, h, cpu.presents)
	swipe_pump()
}

// The presents a pad has been digital that was analog.
@(private = "file")
digital_for := DIGITAL_HOLD
// How long that is before its right stick goes: a game may set the mode again
// and again, or drop it for a moment while it loads.
@(private = "file")
DIGITAL_HOLD :: 60

// The console's pad on the screen has both sticks while the game has it in
// analog mode, else the left one, which is the d-pad then (pad_buttons), and
// ANALOG while the game leaves the mode to the player.
@(private = "file")
pad_mode_follow :: proc() {
	if pad_mode == nil || touch_custom.on || core.touch_own {
		return
	}
	analog, locked := pad_mode(0)
	core.touch_analog = nil if locked else pressed
	pressed :: proc() {
		pad_analog_press()
		digital_for = DIGITAL_HOLD // at once: the player asked
	}
	digital_for = 0 if analog else digital_for + 1
	if analog || digital_for > DIGITAL_HOLD {
		core.touch_sticks_set(true, left_only = !analog)
	}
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

// What the pad tells the port (core.touch_port).
@(private)
touch_port :: proc(call: core.Touch_Call, l: core.Pad_Layout, f: ^core.Touch_Finger, p: [2]f32) -> bool {
	switch call {
	case .Down:
		if !touch_custom.on {
			return false
		}
		custom_down(l, f, p)
		return true
	case .Press:
		// The player has the controls: a tap's walk ends.
		taps.stopped = true
	case .Drag:
		return touch_drag(l, f, p)
	case .Tap:
		touch_tap(l, p)
	}
	return false
}

// A finger put down on the port's layout: one of its buttons, its cross, or
// neither, which leaves it to the picture.
@(private)
custom_down :: proc(l: core.Pad_Layout, f: ^core.Touch_Finger, p: [2]f32) {
	layout := &touch_custom.layout
	if i, ok := custom_hit(l, p); ok {
		c := layout.controls[i]
		f.button, f.bits, f.action = true, pad_set(c.bits), c.action
		if c.action != 0 {
			touch_custom.action = c.action
		}
		return
	}
	if layout.move == .Cross && core.pad_on_dpad(l, p.x, p.y) {
		f.dpad = true
		f.bits = core.pad_dpad_bits(l, p.x, p.y)
		return
	}
	if layout.move == .Stick && p.x < STICK_SIDE * l.w {
		f.stick_side = .Left
	}
}

// The centre and half size of a control of the port's, in surface pixels;
// false for one on an inset not shown.
@(private)
control_place :: proc(l: core.Pad_Layout, c: Touch_Control) -> (centre, half: [2]f32, ok: bool) {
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
custom_hit :: proc(l: core.Pad_Layout, p: [2]f32) -> (index: int, ok: bool) {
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
canvas_on_surface :: proc(l: core.Pad_Layout) -> (scale: f32, corner: [2]f32) {
	r, k := core.pad_picture(l, canvas_width(), WINDOW_H)
	return k, {f32(r.x), f32(r.y)}
}

// A swipe moved to `p`: a d-pad step for each SWIPE_STEP along its axis.
@(private)
swipe_drag :: proc(l: core.Pad_Layout, f: ^core.Touch_Finger, p: [2]f32) {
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
pan_drag :: proc(l: core.Pad_Layout, f: ^core.Touch_Finger, p: [2]f32) {
	scale, corner := canvas_on_surface(l)
	g := touch_custom.gesture.? or_else Touch_Gesture{zoom = 1}
	move := p - f.last
	middle := p
	for &o in core.touch_fingers {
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

// A finger on the picture dragged to `p`: a swipe, a pan, the camera, or
// (false) the stick, which the pad steers.
@(private)
touch_drag :: proc(l: core.Pad_Layout, f: ^core.Touch_Finger, p: [2]f32) -> bool {
	if touch_custom.on && touch_custom.layout.swipe && f.stick == .None {
		swipe_drag(l, f, p)
		return true
	}
	if touch_custom.on && touch_custom.layout.pan {
		pan_drag(l, f, p)
		return true
	}
	if f.stick != .None {
		return false
	}
	mouse_drag_add((p - f.last) / l.w * DRAG_WIDTH_PX)
	f.last = p
	return true
}

// The pad's sticks, or the left one of a port's layout that has it: x right
// and y down, as host.sticks.
@(private)
touch_tilt :: proc() -> (left, right: [2]f32) {
	if !touch_custom.on {
		if !core.touch_sticks {return}
		return core.touch_tilts()
	}
	if touch_custom.layout.move == .Stick {
		left, _ = core.touch_tilts()
	}
	return
}

// Whether a finger holds a button of the port's with `action`.
touch_holds_action :: proc(action: u8) -> bool {
	for f in core.touch_fingers {
		if f.down && f.action == action {
			return true
		}
	}
	return false
}

// A tap at surface pixel `p`: where that is on the game's screen, out of the
// letterboxed canvas and past its sides' extra columns (logical_size_sync).
@(private)
touch_tap :: proc(l: core.Pad_Layout, p: [2]f32) {
	if touch_custom.on && touch_custom.layout.tap_bits != 0 {
		core.touch_mark = {p, sdl.GetTicks()}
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
	core.touch_mark = {p, sdl.GetTicks()}
	tap_put(at * {f32(gpu.display.w) / WINDOW_W, f32(gpu.display.h) / WINDOW_H})
}

// Spend the fingers now down: the screen they were put on is gone, and none
// is to hold a button, walk or tap on the next one.
touch_flush :: proc() {
	core.touch_flush()
}
