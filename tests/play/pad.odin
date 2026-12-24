// The touch controls' places (launcher/place.odin) on phones and tablets held
// both ways: every part whole on the screen, clear of its neighbours, of a
// cutout and, upright, of the picture, and large enough for a finger; and what
// a finger there does (core/touch.odin).
package main

import "core:fmt"
import "core:math"
import "ps:core"
import ui "ps:launcher"
import "ps:play"

@(private = "file")
SCREENS := [?][2]f32{{320, 568}, {360, 640}, {375, 667}, {360, 740}, {393, 786}, {393, 852}, {412, 915}, {600, 960}, {680, 849}, {744, 1133}, {768, 1024}, {800, 1280}, {1024, 1366}}

test_pad :: proc() {
	test_pad_places()
	test_pad_touch()
	test_pad_left_only()
	test_report_clean()
}

@(private = "file")
test_pad_places :: proc() {
	name :: "pad_places"
	for s in SCREENS {
		for turned in ([?]bool{false, true}) {
			for cut in ([?]f32{0, 34, 59}) {
				for density in ([?]f32{1, 2.625}) {
					for sticks in ([?]bool{false, true}) {
						for size in ([?]f32{0.8, 1, 1.3}) {
							w, h := s.x * density, s.y * density
							inset := [4]f32{cut * density, 0, cut * density * 34 / 59, 0}
							if turned {
								w, h = h, w
								inset = {0, 0, 0, cut * density}
							}
							p := ui.pad_place(w, h, inset, density, size, sticks)
							places_check(name, fmt.tprintf("%v x %v, cut %v, size %v, sticks %v", w / density, h / density, cut, size, sticks), p, w, h, inset, density, sticks, size)
						}
					}
				}
			}
		}
	}
}

@(private = "file")
Spot :: struct {
	name:  string,
	at:    ui.Pad_Place,
	round: bool,
}

// How far apart two parts are; negative where they overlap.
@(private = "file")
apart :: proc(a, b: Spot) -> f32 {
	ra, rb := a.at.hw if a.round else 0, b.at.hw if b.round else 0
	ha, hb := [2]f32{a.at.hw, a.at.hh} - ra, [2]f32{b.at.hw, b.at.hh} - rb
	q := [2]f32{abs(a.at.x - b.at.x), abs(a.at.y - b.at.y)} - ha - hb
	return math.hypot(max(q.x, 0), max(q.y, 0)) + min(max(q.x, q.y), 0) - ra - rb
}

@(private = "file")
places_check :: proc(name, what: string, p: ui.Pad_Places, w, h: f32, inset: [4]f32, density: f32, sticks: bool, size: f32) {
	spots: [dynamic]Spot
	defer delete(spots)
	for at, part in p.at {
		if at.hw <= 0 || part >= .Up && part <= .Left {
			continue // the d-pad's keys point into each other: it is one below
		}
		round := part <= .Triangle || part == .L3 || part == .R3
		append(&spots, Spot{fmt.tprint(part), at, round})
		// What a finger can hit: the part and its slack.
		reach := 1.45 * at.hw if part <= .Triangle else min(at.hw, at.hh) + p.slack
		check(name, 2 * reach >= ui.PAD_TARGET * density - 0.01, fmt.tprintf("%s: %v is %.1f for a finger", what, part, 2 * reach / density))
	}
	append(&spots, Spot{"the d-pad", p.dpad, true}, Spot{"Analog", p.analog, false})
	check(name, min(p.analog.hw, p.analog.hh) + p.slack >= ui.PAD_TARGET * density / 2 - 0.01, fmt.tprintf("%s: ANALOG is too small for a finger", what))
	if sticks {
		append(&spots, Spot{"left stick", p.sticks[0], true}, Spot{"right stick", p.sticks[1], true})
	}
	check(name, sticks == (p.at[.L3].hw > 0) && sticks == (p.sticks[0].hw > 0), fmt.tprintf("%s: sticks", what))
	pic := Spot{"the picture", p.picture, false}
	strip := min(w / 2 - p.picture.hw - inset[1], w / 2 - p.picture.hw - inset[3]) / density
	for a, i in spots {
		check(
			name,
			a.at.x - a.at.hw >= inset[3] - 0.01 && a.at.x + a.at.hw <= w - inset[1] + 0.01 && a.at.y - a.at.hh >= inset[0] - 0.01 && a.at.y + a.at.hh <= h - inset[2] + 0.01,
			fmt.tprintf("%s: %s is off the screen: %v", what, a.name, a.at),
		)
		for b in spots[i + 1:] {
			d := apart(a, b) / density
			check(name, d >= 1, fmt.tprintf("%s: %s and %s are %.1f apart", what, a.name, b.name, d))
		}
		middle := a.name == "Select" || a.name == "Start" || a.name == "Menu" || a.name == "Analog"
		// Sideways a player who made them larger has them over it.
		if h > w || strip >= 130 && !middle && size <= 1 {
			check(name, apart(a, pic) >= 0, fmt.tprintf("%s: %s is %.1f into the picture", what, a.name, -apart(a, pic) / density))
		}
	}
	// The order of the rows.
	check(name, p.at[.L1].y < p.at[.Up].y && p.at[.L2].x < p.at[.L1].x && p.at[.R1].x < p.at[.R2].x && p.at[.Select].y > p.at[.Cross].y - p.at[.Cross].hh, fmt.tprintf("%s: rows", what))
}

@(private = "file")
menus, analogs: int

@(private = "file")
test_pad_touch :: proc() {
	name :: "pad_touch"
	was := core.touch_sticks
	core.touch_sticks = true
	defer core.touch_sticks = was
	check(name, core.pad_layout(1080, 2340).menu == {}, "no MENU where nothing is behind it")
	core.touch_menu = proc() {menus += 1}
	defer core.touch_menu = nil
	core.touch_analog = proc() {analogs += 1}
	defer core.touch_analog = nil
	now: u64
	put :: proc(kind: core.Finger_Kind, id: i64, p: [2]f32, w, h: i32, now: ^u64) {
		core.finger_put(kind, id, p / {f32(w), f32(h)}, u32(now^ * 17))
		now^ += 1
		core.touch_pump(w, h, now^)
	}
	for s in ([?][2]i32{{1080, 2340}, {2340, 1080}, {720, 1280}, {1536, 2048}}) {
		w, h := s.x, s.y
		l := core.pad_layout(w, h)
		core.touch_release()
		// Each button under its middle.
		keys: [12]core.Pad_Key
		copy(keys[:4], l.face[:])
		copy(keys[4:], l.bars[:])
		copy(keys[10:], l.thumbs[:])
		for k in keys {
			put(.Down, 1, {k.cx, k.cy}, w, h, &now)
			check(name, core.touch_held() == {k.button}, fmt.tprintf("%d x %d: %v holds %v", w, h, k.button, core.touch_held()))
			put(.Up, 1, {k.cx, k.cy}, w, h, &now)
		}
		// MENU: 44 points for a finger, on its lift, with no button held and no
		// stick leaned; slid off it, nothing.
		m := l.menu
		u := f32(min(w, h)) / 393
		menus = 0
		for off in ([?][2]f32{{}, {0, min(22 * u, m[3] + l.slack) - 1}, {22 * u, 0}, {-22 * u, 0}}) {
			at := m.xy + off
			if core.pad_button_bits(l, at.x, at.y) != {} {
				continue
			}
			was := menus
			put(.Down, 3, at, w, h, &now)
			check(name, core.touch_held() == {} && menus == was, fmt.tprintf("%d x %d: MENU waits for the lift", w, h))
			put(.Up, 3, at, w, h, &now)
			check(name, menus == was + 1, fmt.tprintf("%d x %d: MENU at %v", w, h, off))
		}
		// ANALOG acts on the lift too, and not as MENU.
		if a := l.analog; true {
			was_menu, was := menus, analogs
			put(.Down, 3, a.xy, w, h, &now)
			check(name, core.touch_held() == {} && analogs == was, "ANALOG waits for the lift")
			put(.Up, 3, a.xy, w, h, &now)
			check(name, analogs == was + 1 && menus == was_menu, fmt.tprintf("%d x %d: ANALOG", w, h))
		}
		check(name, menus >= 3, fmt.tprintf("%d x %d: MENU answered %d times", w, h, menus))
		was := menus
		put(.Down, 3, m.xy, w, h, &now)
		put(.Move, 3, {f32(w) / 2, f32(h) / 2}, w, h, &now)
		left, right := core.touch_tilts()
		put(.Up, 3, {f32(w) / 2, f32(h) / 2}, w, h, &now)
		check(name, menus == was && left == {} && right == {}, fmt.tprintf("%d x %d: slid off MENU", w, h))
		// A stick from its middle, its edge and well beside it, both at once,
		// while a button is held.
		put(.Down, 9, {l.face[2].cx, l.face[2].cy}, w, h, &now)
		reach := core.TOUCH_STICK_REACH * f32(min(w, h))
		for off in ([?]f32{0, 0.9, 1.3}) {
			a, b := l.sticks[0].xy + {off * l.sticks[0].z, 0}, l.sticks[1].xy - {off * l.sticks[1].z, 0}
			if off > 1 {
				// Up from the ring, clear of L3 and R3.
				a, b = l.sticks[0].xy - {0.8 * l.sticks[0].z, -0.9 * l.sticks[0].z}, l.sticks[1].xy + {0.8 * l.sticks[1].z, 0.9 * l.sticks[1].z}
				if core.pad_button_bits(l, a.x, a.y) != {} {
					continue
				}
			}
			put(.Down, 1, a, w, h, &now)
			put(.Down, 2, b, w, h, &now)
			left, right := core.touch_tilts()
			check(name, left == {} && right == {}, fmt.tprintf("%d x %d: a finger put down leans nothing", w, h))
			put(.Move, 1, a - {0, reach}, w, h, &now)
			put(.Move, 2, b + {reach, 0}, w, h, &now)
			left, right = core.touch_tilts()
			check(name, left.y < -0.99 && abs(left.x) < 0.01 && right.x > 0.99 && abs(right.y) < 0.01, fmt.tprintf("%d x %d: from %v the sticks lean %v %v", w, h, off, left, right))
			for f in core.touch_fingers {
				check(name, !f.down || f.stick == .None || f.near, "a finger round a stick leans that one")
			}
			check(name, .Cross in core.touch_held(), "the button stays held")
			put(.Up, 1, a, w, h, &now)
			put(.Up, 2, b, w, h, &now)
		}
		put(.Up, 9, {}, w, h, &now)
		// The d-pad: a slide round it, a diagonal among them.
		d := [2]f32{l.dx, l.dy}
		put(.Down, 1, d - {0, 0.7 * l.dr}, w, h, &now)
		check(name, core.touch_held() == {.Up}, "up")
		put(.Move, 1, d + {0.5, -0.5} * l.dr, w, h, &now)
		check(name, core.touch_held() == {.Up, .Right}, "up and right")
		put(.Move, 1, d + {3, 0} * l.dr, w, h, &now)
		check(name, core.touch_held() == {.Right}, "right, slid far off")
		put(.Up, 1, d, w, h, &now)
		check(name, core.touch_held() == {}, "let go")
	}
}

// A PS1 pad in digital mode: the left stick alone, every other part where it is
// with both, nothing where the right one, L3 and R3 were.
@(private = "file")
test_pad_left_only :: proc() {
	name :: "pad_left_only"
	was, was_left := core.touch_sticks, core.touch_left_only
	defer core.touch_sticks, core.touch_left_only = was, was_left
	put :: proc(kind: core.Finger_Kind, id: i64, p: [2]f32, w, h: i32, now: ^u64) {
		core.finger_put(kind, id, p / {f32(w), f32(h)}, u32(now^ * 17))
		now^ += 1
		core.touch_pump(w, h, now^)
	}
	now: u64 = 1 << 20
	for s in ([?][2]i32{{1080, 2340}, {2340, 1080}}) {
		w, h := s.x, s.y
		core.touch_release()
		core.touch_sticks_set(true)
		both := core.pad_layout(w, h)
		// A finger on the left stick keeps it as the game changes the mode.
		put(.Down, 1, both.sticks[0].xy, w, h, &now)
		put(.Move, 1, both.sticks[0].xy + {400, 0}, w, h, &now)
		core.touch_sticks_set(true, left_only = true)
		left, right := core.touch_tilts()
		check(name, left.x > 0.99 && right == {}, fmt.tprintf("the left stick stays held: %v", left))
		put(.Up, 1, both.sticks[0].xy, w, h, &now)
		l := core.pad_layout(w, h)
		check(name, l.face == both.face && l.bars == both.bars && l.sticks[0] == both.sticks[0] && l.dr == both.dr && l.dx == both.dx && l.dy == both.dy, "the parts stay where they are")
		check(name, l.sticks[1] == {} && l.thumbs == {}, "no right stick, L3 or R3")
		put(.Down, 2, both.sticks[1].xy, w, h, &now)
		put(.Move, 2, both.sticks[1].xy + {200, 0}, w, h, &now)
		left, right = core.touch_tilts()
		check(name, left == {} && right == {}, "nothing leans where the right stick was")
		put(.Up, 2, both.sticks[1].xy, w, h, &now)
		for k in both.thumbs {
			put(.Down, 3, {k.cx, k.cy}, w, h, &now)
			check(name, core.touch_held() == {}, fmt.tprintf("%v is not there", k.button))
			put(.Up, 3, {k.cx, k.cy}, w, h, &now)
		}
		put(.Down, 4, {1, 1}, w, h, &now)
		check(name, core.touch_held() == {}, "a corner is no L3")
		put(.Up, 4, {1, 1}, w, h, &now)
	}
}

// A report's log names none of the player's folders.
@(private = "file")
test_report_clean :: proc() {
	name :: "report_clean"
	DISC :: "/storage/emulated/0/My Things/PS1/Crash (USA).cue"
	DATA :: "/data/user/0/org.psrecomp.play/files"
	for c in ([?][2]string{
		{"native: 49 functions from " + DATA + "/discs/ab12/native.bin, standalone", "native: 49 functions from app:/discs/ab12/native.bin, standalone"},
		{"cannot read " + DISC + ": gone", "cannot read .../Crash (USA).cue: gone"},
		{"seen /storage/1234-ABCD/Private/a b.iso twice", "seen (a file)"},
		{"open content://com.android.providers/document/primary%3ASecret failed", "open (a file)"},
		{"one\ntwo /sdcard/x\n\nthree", "one\ntwo (a file)\n\nthree"},
		{"", ""},
	}) {
		got := play.report_clean(c[0], DISC, DATA)
		check(name, got == c[1], fmt.tprintf("%q became %q, not %q", c[0], got, c[1]))
	}
}
