// A port's own controls on a touch screen: buttons placed by the screen's
// edges, a stick or a cross, in place of the console's pad. A port that knows
// what the game is doing gives each of its screens the buttons that screen
// takes (touch_layout_set); with none set the console's pad shows.
//
// TOUCH_UI=<w>x<h> shows them on a desktop, in a window of that size, and
// FINGER="<from>-<to>:<x>/<y>[><x2>/<y2>],..." puts a finger down at present
// `from`, moves it and lifts it at `to`, at fractions of the window: how the
// controls are tested without a phone.
package psx_host

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import "ps:core"
import cpu "../cpu"

TOUCH_CONTROLS :: 20

// The edges of the screen a control's place is measured from. Inset is the
// OSD inset, wherever it shows: the control draws nothing of its own.
Touch_Anchor :: enum u8 {
	Top_Left,
	Top_Right,
	Bottom_Left,
	Bottom_Right,
	Bottom, // the middle of the bottom edge
	Inset,
}

// An arrow or a sign, drawn in a button above its caption.
Touch_Glyph :: enum u8 {
	None,
	Up,
	Down,
	Left,
	Right,
	Back,
	Check,
	Close,
	Plus,
	Minus,
	Talk,
	Search,
	Fast,
	Sort,
	Eye,
}

Touch_Control :: struct {
	// The pad buttons a finger on it holds.
	bits:   u16,
	// Or 0, and an action of the port's own, told once a press
	// (touch_action_take).
	action: u8,
	anchor: Touch_Anchor,
	// Its centre, inward from the anchor, and its half size, in the screen's
	// short side. size.x == size.y is a circle, else a pill.
	at:     [2]f32,
	size:   [2]f32,
	// A circle's picture, if any: one the port gave (touch_icon_set), or a
	// sign. The label then captions it.
	icon:   u8,
	glyph:  Touch_Glyph,
	label:  string, // kept as given: a constant
}

// What moves: nothing, a stick that appears where a finger on the left of the
// screen goes down, or a cross at the bottom left.
Touch_Move :: enum u8 {
	None,
	Stick,
	Cross,
}

Touch_Layout :: struct {
	move:     Touch_Move,
	// The buttons a tap on the picture presses; with 0 the tap is the game's
	// (tap_take).
	tap_bits: u16,
	// A drag on the picture steps the d-pad, for a cursor, rather than
	// turning the camera.
	swipe:    bool,
	// Or it moves the port's own picture: drags and pinches are told
	// (touch_gesture_take).
	pan:      bool,
	n:        int,
	controls: [TOUCH_CONTROLS]Touch_Control,
}

// A touch screen's controls are shown and take its fingers.
touch_ui: bool

@(private)
touch_custom: struct {
	on:     bool,
	layout: Touch_Layout,
	// The window TOUCH_UI asks for.
	window: [2]i32,
	// The port's action pressed and not yet taken.
	action: u8,
	// Drags and pinches not yet taken.
	gesture: Maybe(Touch_Gesture),
}

// Show `l`, or with nil the console's pad. A finger already on a button holds
// it until lifted, whatever shows by then.
touch_layout_set :: proc(l: Maybe(Touch_Layout)) {
	next, on := l.?
	touch_custom.on = on
	touch_custom.layout = next
}

// The port's action pressed since the last call.
touch_action_take :: proc() -> (action: u8, ok: bool) {
	action, touch_custom.action = touch_custom.action, 0
	return action, action != 0
}

// A button picture of the port's: ARGB pixels, w by h.
Touch_Icon :: struct {
	w, h:   int,
	pixels: []u32,
}

// The pictures buttons may show, by a Touch_Control's icon; 0 is none.
TOUCH_ICONS :: 16

@(private)
touch_icons: [TOUCH_ICONS]Touch_Icon

// Give picture `id` (1 ..< TOUCH_ICONS): w by h ARGB pixels, copied.
touch_icon_set :: proc(id: u8, w, h: int, pixels: []u32) {
	if id == 0 || id >= TOUCH_ICONS || w <= 0 || h <= 0 || len(pixels) < w * h {
		return
	}
	delete(touch_icons[id].pixels)
	touch_icons[id] = {w, h, slice.clone(pixels[:w * h])}
	custom_forget()
}

// What fingers did to the picture of a layout that pans since the last call,
// in the 640 x 480 canvas's pixels: how far it was moved, the factor it was
// pinched by, and where the pinch was.
Touch_Gesture :: struct {
	pan:  [2]f32,
	zoom: f32,
	at:   [2]f32,
}

touch_gesture_take :: proc() -> (g: Touch_Gesture, ok: bool) {
	g, ok = touch_custom.gesture.?
	touch_custom.gesture = nil
	return
}

// Add a control to a layout; one past TOUCH_CONTROLS is dropped.
touch_add :: proc(l: ^Touch_Layout, c: Touch_Control) {
	if l.n < TOUCH_CONTROLS {
		l.controls[l.n] = c
		l.n += 1
	}
}

@(private)
Scripted_Finger :: struct {
	from, to: u64,
	a, b:     [2]f32,
}

@(private)
finger_script: [dynamic]Scripted_Finger

// TOUCH_UI and FINGER; touch screens are always on on a phone.
@(private)
touch_env :: proc() {
	touch_ui = ODIN_PLATFORM_SUBTARGET == .Android
	if spec := core.env("TOUCH_UI"); spec != "" {
		w, _, h := strings.partition(spec, "x")
		width, wok := strconv.parse_int(w)
		height, hok := strconv.parse_int(h)
		if wok && hok && width > 0 && height > 0 {
			touch_ui, touch_custom.window = true, {i32(width), i32(height)}
		}
	}
	if spec := core.env("FINGER"); spec != "" {
		parse_finger_script(spec)
	}
}

@(private = "file")
parse_finger_script :: proc(spec: string) {
	rest := spec
	for item in strings.split_iterator(&rest, ",") {
		when_, _, where_ := strings.partition(item, ":")
		from, _, to := strings.partition(when_, "-")
		a, moved, b := strings.partition(where_, ">")
		s: Scripted_Finger
		f, fok := strconv.parse_u64(from)
		t, tok := strconv.parse_u64(to)
		p, pok := parse_fraction(a)
		q, qok := p, pok
		if moved != "" {
			q, qok = parse_fraction(b)
		}
		if !fok || !tok || !pok || !qok || t <= f {
			fmt.eprintf("%sFINGER: bad entry %s\n", core.ENV_PREFIX, item)
			continue
		}
		s = {f, t, p, q}
		append(&finger_script, s)
	}
}

@(private = "file")
parse_fraction :: proc(s: string) -> (p: [2]f32, ok: bool) {
	x, _, y := strings.partition(s, "/")
	px := strconv.parse_f32(x) or_return
	py := strconv.parse_f32(y) or_return
	return {px, py}, true
}

// The scripted fingers' events due at this present.
@(private)
run_finger_script :: proc() {
	now := cpu.presents
	for s, i in finger_script {
		if now < s.from || now > s.to {
			continue
		}
		t := f32(now - s.from) / f32(s.to - s.from)
		p := s.a + (s.b - s.a) * t
		kind := now == s.from ? Finger_Kind.Down : now == s.to ? Finger_Kind.Up : Finger_Kind.Move
		finger_put(kind, i64(1000 + i), p, u32(now * 1000 / 60))
	}
}
