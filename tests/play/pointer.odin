// The launcher's mouse and touch (play/launcher_pointer.odin), from SDL
// events made here (see main.odin's header).
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "ps:core"
import "ps:play"
import sdl "vendor:sdl2"

@(private = "file")
W :: 480
@(private = "file")
H :: 360

// An SDL mouse event at window point (x, y), from mouse which (0, or the
// touch's synthesized mouse).
@(private = "file")
mouse :: proc(t: sdl.EventType, x, y: int, button: u8 = sdl.BUTTON_LEFT, which: u32 = 0) -> (e: sdl.Event) {
	if t == .MOUSEMOTION {
		e.motion = {type = t, which = which, x = i32(x), y = i32(y)}
	} else {
		e.button = {type = t, which = which, button = button, clicks = 1, x = i32(x), y = i32(y)}
	}
	return
}

// An SDL finger event at window point (x, y) of a W x H window.
@(private = "file")
finger :: proc(t: sdl.EventType, x, y: int, id: i64 = 1) -> (e: sdl.Event) {
	e.tfinger = {type = t, fingerId = sdl.FingerID(id), x = (f32(x) + 0.5) / W, y = (f32(y) + 0.5) / H}
	return
}

// Event e on a W x H window showing a W x H picture: its action, None for
// an event the launcher ignores.
@(private = "file")
send :: proc(l: ^play.Launcher, e: sdl.Event) -> play.Action {
	p, ok := play.launcher_pointer_event(e, W, H, W, H)
	return play.launcher_pointer(l, p) if ok else .None
}

// A left click (press and release) or a tap at (x, y): its actions.
@(private = "file")
click :: proc(l: ^play.Launcher, x, y: int) -> [2]play.Action {
	return {send(l, mouse(.MOUSEBUTTONDOWN, x, y)), send(l, mouse(.MOUSEBUTTONUP, x, y))}
}

@(private = "file")
tap :: proc(l: ^play.Launcher, x, y: int) -> [2]play.Action {
	return {send(l, finger(.FINGERDOWN, x, y)), send(l, finger(.FINGERUP, x, y))}
}

// A block's centre on the grid as shown.
@(private = "file")
block_xy :: proc(l: ^play.Launcher, i: int) -> (x, y: int) {
	r := l.grid_row[i]
	y, _ = play.row_shown(l, r)
	return l.layout.grid_x + (i - l.grid[r].first) * l.layout.pitch + l.layout.block / 2, y + l.layout.block / 2
}

// The footer button doing a, as launcher_buttons places it; false when none.
@(private = "file")
button_xy :: proc(l: ^play.Launcher, a: play.Action) -> (x, y: int, ok: bool) {
	b, n := play.launcher_buttons(l)
	for i in 0 ..< n {
		if b[i].action == a {
			return b[i].box_x + b[i].box_w / 2, b[i].box_y + b[i].box_h / 2, true
		}
	}
	return
}

// The mouse: hover frames a block, a click selects it, a click on the
// selected one plays, a press released elsewhere does nothing, the right
// button is Back, the wheel moves a row, a high-density window's points map
// to the picture's. A finger: a tap selects and a tap on the selected block
// plays, the mouse events SDL makes from it do nothing (one tap is one
// action), a drag scrolls the grid with the finger and snaps to a row,
// within the grid's rows, and selects nothing. On the settings screen a tap
// selects a row and a tap on it, or on its < or >, changes the setting. The
// footer's buttons fit the width at either scale for every input device,
// meet so a finger finds one, and each does its action. Their labels are
// the last input device's (key caps, a controller's own buttons by its
// kind, words alone for the mouse), switched by input, not by a controller
// connected.
test_launcher_pointer :: proc() {
	name :: "launcher_pointer"
	data, _ := filepath.join({tmp, "pointer_data"}, context.temp_allocator)
	old := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old)
	l: play.Launcher
	defer play.launcher_destroy(&l)
	GAMES :: 12
	l.discs = make([dynamic]play.Library_Disc, GAMES + 1, context.temp_allocator)
	for &d, i in l.discs {
		d.id = fmt.tprintf("SLUS-%05d.p", i)
		d.info[.System], d.info[.Path] = "ps1", fmt.tprintf("/g/%d.iso", i)
	}
	index := [GAMES + 1]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	games := make([]play.Game, GAMES, context.temp_allocator)
	for &g, i in games {
		g.title, g.system, g.discs = fmt.tprintf("Game %d", i), "ps1", index[i:][:1]
	}
	games[GAMES - 1].discs = index[GAMES - 1:]
	play.launcher_set_games(&l, games)
	play.launcher_resize(&l, W, H)
	px := make([]u32, W * H, context.temp_allocator)

	// The mouse.
	x3, y3 := block_xy(&l, 3)
	_ = send(&l, mouse(.MOUSEMOTION, x3, y3))
	hover := play.launcher_hover(&l)
	play.launcher_draw(&l, px)
	lo := l.layout
	// A soft glow under it, no frame: beside the block, brighter than with
	// the mouse away, and not white.
	gx, gy := x3 - lo.block / 2 - lo.scale, y3
	lit := px[gy * W + gx]
	_ = send(&l, mouse(.MOUSEMOTION, 0, H - 1))
	play.launcher_draw(&l, px)
	dark := px[gy * W + gx]
	check(name, hover == play.Target{kind = .Block, index = 3} && lit & 0xff > dark & 0xff && lit != 0xffffff, fmt.tprintf("hover glows under block 3: %v %6x %6x", hover, lit, dark))
	_ = send(&l, mouse(.MOUSEMOTION, x3, y3))
	check(name, click(&l, x3, y3) == [2]play.Action{.None, .None} && l.game == 3, fmt.tprint("a click selects:", l.game))
	check(name, click(&l, x3, y3) == [2]play.Action{.None, .Ok} && play.launcher_step(&l, .Ok) == .Launch, "a click on the selected block plays")
	x4, y4 := block_xy(&l, 4)
	x5, y5 := block_xy(&l, 5)
	check(name, send(&l, mouse(.MOUSEBUTTONDOWN, x4, y4)) == .None && l.press == play.Target{kind = .Block, index = 4} && send(&l, mouse(.MOUSEBUTTONUP, x5, y5)) == .None && l.game == 3 && l.press == play.Target{}, "a press released on another block does nothing")
	check(name, send(&l, mouse(.MOUSEBUTTONDOWN, x4, y4, sdl.BUTTON_RIGHT)) == .Back && send(&l, mouse(.MOUSEBUTTONUP, x4, y4, sdl.BUTTON_RIGHT)) == .None, "right click is Back, once")
	wheel :: proc(y: i32, which: u32 = 0) -> (e: sdl.Event) {
		e.wheel = {type = .MOUSEWHEEL, which = which, y = y}
		return
	}
	check(name, send(&l, wheel(1)) == .Up && send(&l, wheel(-2)) == .Down && send(&l, wheel(1, sdl.TOUCH_MOUSEID)) == .None, "the wheel")
	p, ok := play.launcher_pointer_event(mouse(.MOUSEMOTION, x4 / 2, y4 / 2), W / 2, H / 2, W, H)
	check(name, ok && abs(p.x - x4) <= 1 && abs(p.y - y4) <= 1, fmt.tprint("a high-density window's point:", p))
	leave: sdl.Event
	leave.window = {type = .WINDOWEVENT, event = .LEAVE}
	_ = send(&l, leave)
	check(name, play.launcher_hover(&l) == play.Target{}, "no hover once the mouse leaves")

	// A finger, with the mouse events SDL makes from it between its own.
	x6, y6 := block_xy(&l, 6)
	both :: proc(l: ^play.Launcher, x, y: int) -> (oks, others: int) {
		evs := [4]sdl.Event {
			finger(.FINGERDOWN, x, y),
			mouse(.MOUSEBUTTONDOWN, x, y, which = sdl.TOUCH_MOUSEID),
			finger(.FINGERUP, x, y),
			mouse(.MOUSEBUTTONUP, x, y, which = sdl.TOUCH_MOUSEID),
		}
		for e in evs {
			#partial switch send(l, e) {
			case .Ok:
				oks += 1
			case .None:
			case:
				others += 1
			}
		}
		return
	}
	oks, others := both(&l, x6, y6)
	check(name, oks == 0 && others == 0 && l.game == 6, fmt.tprint("a tap selects:", l.game, oks, others))
	oks, others = both(&l, x6, y6)
	check(name, oks == 1 && others == 0, fmt.tprintf("a tap on the selected block plays once: %d Ok, %d other", oks, others))
	_, synth := play.launcher_pointer_event(mouse(.MOUSEMOTION, x6, y6, which = sdl.TOUCH_MOUSEID), W, H, W, H)
	check(name, !synth, "a synthesized motion is no event")
	x7, y7 := block_xy(&l, 7)
	_ = send(&l, finger(.FINGERDOWN, x7, y7))
	_ = send(&l, finger(.FINGERMOTION, x7 + 2 * lo.line, y7))
	check(name, send(&l, finger(.FINGERUP, x7, y7)) == .None && l.game == 6 && l.top == 0, "a tap that drags selects nothing")
	// A second finger, while one is down, is ignored.
	_ = send(&l, finger(.FINGERDOWN, x7, y7))
	_ = send(&l, finger(.FINGERDOWN, x3, y3, 2))
	_ = send(&l, finger(.FINGERUP, x3, y3, 2))
	check(name, send(&l, finger(.FINGERUP, x7, y7)) == .None && l.game == 7, fmt.tprint("the first finger's tap, not the second's:", l.game))

	// A drag in a window with one grid row of three.
	play.launcher_resize(&l, W, 200)
	lo = l.layout
	play.launcher_select_row(&l, 0)
	check(name, lo.grid_rows == 1 && l.top == 0, fmt.tprint("one grid row:", lo.grid_rows))
	x0, y0 := block_xy(&l, 0)
	_ = send(&l, finger(.FINGERDOWN, x0, y0))
	_ = send(&l, finger(.FINGERMOTION, x0, y0 - lo.row_pitch / 3))
	drag := lo.row_pitch / 3
	dr, into := play.row_at_y(&l, drag)
	check(name, l.top == dr && l.scroll == into && l.press == play.Target{}, fmt.tprint("the rows follow the finger:", l.top, l.scroll))
	yd := lo.list_y + play.row_y(&l, l.grid_row[5]) - drag + 1
	check(name, (yd >= lo.list_y + lo.grid_h || play.launcher_block_at(&l, x0, yd) == 5) && play.launcher_block_at(&l, x0, lo.list_y + 1) == 0, fmt.tprint("a point maps through the drag:", drag, yd, lo.list_y, lo.grid_h, lo.head, lo.row_pitch, l.top, l.scroll, play.launcher_block_at(&l, x0, yd), play.launcher_block_at(&l, x0, lo.list_y + play.row_y(&l, l.grid_row[0]) - drag + 1)))
	play.launcher_draw(&l, px)
	check(name, px[lo.margin * W + lo.margin] != 0, "drawn mid-drag")
	_ = send(&l, finger(.FINGERMOTION, x0, y0 - lo.row_pitch * 2 / 3))
	check(name, send(&l, finger(.FINGERUP, x0, y0 - lo.row_pitch * 2 / 3)) == .None && l.top == 1 && l.scroll == 0 && l.game == 0, fmt.tprint("the drag snaps to the nearer row:", l.top, l.scroll, l.game))
	// A finger stays in the window: drag its full height, up then down.
	_ = send(&l, finger(.FINGERDOWN, x0, 199))
	_ = send(&l, finger(.FINGERMOTION, x0, 0))
	_, last := play.row_shown(&l, len(l.grid) - 1)
	check(name, l.top > 0 && l.scroll == 0 && last, fmt.tprint("the drag stops at the last row:", l.top, l.scroll))
	_ = send(&l, finger(.FINGERUP, x0, 0))
	_ = send(&l, finger(.FINGERDOWN, x0, 0))
	_ = send(&l, finger(.FINGERMOTION, x0, 199))
	_ = send(&l, finger(.FINGERUP, x0, 199))
	check(name, l.top == 0 && l.scroll == 0, fmt.tprint("and at the first:", l.top, l.scroll))
	play.launcher_resize(&l, W, H)
	lo = l.layout

	// The settings screen: PS1_CHOICES' two rows.
	play.launcher_select_row(&l, 0)
	_ = play.launcher_step(&l, .Menu)
	row_y :: proc(l: ^play.Launcher, r: int) -> int {
		return l.layout.list_y + r * l.layout.set_pitch + l.layout.set_pitch / 2
	}
	mid := lo.margin + lo.wide_w / 2
	check(name, l.screen == .Settings && tap(&l, mid, row_y(&l, 1)) == [2]play.Action{.None, .None} && l.row == 1, fmt.tprint("a tap selects a row:", l.row))
	before, _ := play.launcher_setting_text(&l, play.PS1_CHOICES[1])
	act := tap(&l, mid, row_y(&l, 1))
	_ = play.launcher_step(&l, act[1])
	after, _ := play.launcher_setting_text(&l, play.PS1_CHOICES[1])
	check(name, act == [2]play.Action{.None, .Ok} && before != after, fmt.tprintf("a tap on the selected row changes it: %v %q to %q", act, before, after))
	less, more := play.launcher_arrows(&l)
	check(name, tap(&l, less, row_y(&l, 1)) == [2]play.Action{.None, .Left} && click(&l, more, row_y(&l, 1)) == [2]play.Action{.None, .Right} && tap(&l, less, row_y(&l, 0)) == [2]play.Action{.None, .None} && l.row == 0, "< and > on the selected row only")

	// The footer's buttons.
	for s in 1 ..= 2 {
		for screen in play.Screen {
			for g in ([2]int{0, GAMES - 1}) {
				for dev in play.Input_Device {
				l.device, l.pad = dev, .PlayStation if s == 2 else .Xbox
				play.launcher_resize(&l, s * W, s * H)
				l.screen = .List
				play.launcher_select_row(&l, g)
				l.screen = screen
				lo = l.layout
				b, n := play.launcher_buttons(&l)
				fits := n > 0 && b[0].box_x >= lo.margin && b[n - 1].box_x + b[n - 1].box_w == lo.w - lo.margin
				for i in 0 ..< n {
					fits &&= b[i].box_x >= b[i].hit_x && b[i].box_x + b[i].box_w <= b[i].hit_x + b[i].hit_w && b[i].hit_h >= 2 * lo.line && b[i].hit_y + b[i].hit_h == lo.h
					if i > 0 {
						fits &&= b[i - 1].hit_x + b[i - 1].hit_w == b[i].hit_x && b[i - 1].box_x + b[i - 1].box_w < b[i].box_x
					}
				}
				check(name, fits, fmt.tprintf("scale %d %v game %d %v: %d buttons fit and meet", s, screen, g, dev, n))
				}
			}
		}
	}
	l.device = .Keys
	play.launcher_resize(&l, W, H)
	l.screen = .List
	play.launcher_select_row(&l, GAMES - 1)
	for a in ([?]play.Action{.Page_Up, .Page_Down, .Prev_Disc, .Next_Disc, .Ok, .Menu, .Export}) {
		bx, by, has := button_xy(&l, a)
		check(name, has && tap(&l, bx, by) == [2]play.Action{.None, a}, fmt.tprint("the list's button:", a))
	}
	_, _, has := button_xy(&l, .Remove)
	check(name, !has, "no remove for a disc that is there")
	bx, by, _ := button_xy(&l, .Menu)
	_ = send(&l, mouse(.MOUSEMOTION, bx, by))
	_ = send(&l, mouse(.MOUSEBUTTONDOWN, bx, by))
	play.launcher_draw(&l, px)
	check(name, has_color(px, W, bx - 4, by - 4, 8, 8, 0x4a78a8), "a pressed button's look")
	_ = play.launcher_step(&l, send(&l, mouse(.MOUSEBUTTONUP, bx, by)))
	for a in ([?]play.Action{.Page_Up, .Page_Down, .Remove, .Menu, .Launch, .Back}) {
		bx, by, has = button_xy(&l, a)
		check(name, l.screen == .Settings && has && click(&l, bx, by) == [2]play.Action{.None, a}, fmt.tprint("the settings' button:", a))
	}
	bx, by, _ = button_xy(&l, .Back)
	_ = play.launcher_step(&l, click(&l, bx, by)[1])
	check(name, l.screen == .List, "Back's button goes back")

	// The labels by input device, a game of one disc that is there: on the
	// list, then on the settings screen.
	play.launcher_select_row(&l, 0)
	Labels :: struct {
		device: play.Input_Device,
		pad:    play.Pad_Kind,
		list:   [5]string,
		set:    [6]string,
	}
	cases := [?]Labels {
			{.Keys, .Xbox, {"PgUp", "PgDn", "Enter", "Tab", "X"}, {"PgUp", "PgDn", "Del", "Tab", "", "Esc"}},
			{.Mouse, .Xbox, {}, {}},
			{.Pad, .Xbox, {"LT", "RT", "A", "X", "Y"}, {"LT", "RT", "Y", "X", "Menu", "B"}},
			{.Pad, .PlayStation, {"L2", "R2", "", "", ""}, {"L2", "R2", "", "", "Options", ""}},
			{.Pad, .Nintendo, {"ZL", "ZR", "A", "X", "Y"}, {"ZL", "ZR", "Y", "X", "+", "B"}},
	}
	for &c in cases {
		l.device, l.pad = c.device, c.pad
		for screen in play.Screen {
			l.screen = screen
			b, n := play.launcher_buttons(&l)
			want := c.list[:] if screen == .List else c.set[:]
			same := n == len(want)
			for k in 0 ..< min(n, len(want)) {
				// The mouse's buttons are words alone; the others' marks a
				// face button's round mark, or a cap or pill as wide as its
				// text needs, a word kept or dropped for room.
				face := c.device == .Pad && b[k].pad <= .Y
				same &&= b[k].mark == want[k] && (c.device != .Mouse || b[k].word != "")
				same &&= b[k].mark_w == l.layout.line_small if face else (b[k].mark_w == 0) == (want[k] == "")
			}
			check(name, same, fmt.tprintf("%v %v %v labels: %d buttons", c.device, c.pad, screen, n))
			play.launcher_draw(&l, px)
		}
	}
	l.screen = .List

	// The device switches on input: a key, a controller's button or its
	// stick past the dead zone, the mouse, a finger; not a controller
	// connected, nor a stick at rest.
	key: sdl.Event
	key.key = {type = .KEYDOWN}
	button: sdl.Event
	button.cbutton = {type = .CONTROLLERBUTTONDOWN, which = 77, button = u8(sdl.GameControllerButton.A)}
	added: sdl.Event
	added.cdevice = {type = .CONTROLLERDEVICEADDED, which = 0}
	still, moved: sdl.Event
	still.caxis = {type = .CONTROLLERAXISMOTION, which = 77, axis = u8(sdl.GameControllerAxis.LEFTX), value = 900}
	moved.caxis = {type = .CONTROLLERAXISMOTION, which = 77, axis = u8(sdl.GameControllerAxis.LEFTX), value = -30000}
	l.device, l.pad = .Keys, .Nintendo
	play.launcher_input_event(&l, added)
	play.launcher_input_event(&l, still)
	check(name, l.device == .Keys && l.pad == .Nintendo, "a controller connected, or its stick at rest, is not input")
	play.launcher_input_event(&l, button)
	check(name, l.device == .Pad && l.pad == .Xbox, fmt.tprint("a controller's button, of no kind SDL knows: an Xbox's:", l.device, l.pad))
	play.launcher_input_event(&l, mouse(.MOUSEMOTION, 10, 10))
	check(name, l.device == .Mouse, "the mouse")
	play.launcher_input_event(&l, moved)
	check(name, l.device == .Pad, "a stick past the dead zone")
	play.launcher_input_event(&l, finger(.FINGERDOWN, 10, 10))
	check(name, l.device == .Mouse, "a finger")
	play.launcher_input_event(&l, key)
	check(name, l.device == .Keys, "a key")
	kinds := [?]struct {
		t:    sdl.GameControllerType,
		kind: play.Pad_Kind,
	}{{.PS3, .PlayStation}, {.PS4, .PlayStation}, {.PS5, .PlayStation}, {.NINTENDO_SWITCH_PRO, .Nintendo}, {.XBOXONE, .Xbox}, {.XBOX360, .Xbox}, {.UNKNOWN, .Xbox}, {.VIRTUAL, .Xbox}}
	for k in kinds {
		check(name, play.pad_kind(k.t) == k.kind, fmt.tprint("controller type", k.t))
	}
}
