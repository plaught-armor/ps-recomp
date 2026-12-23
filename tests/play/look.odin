// The launcher's look (docs/look.md): its letters, its pictures against small
// ones kept in tests/play/look, the contrast of its words, a frame drawn over
// the last against the same frame drawn whole, and every device's way through
// every screen with 0, 1, 7 and 60 games.
//
// The kept pictures are 48 cells wide, each cell the mean of its part of the
// picture, so letters and edges may differ by a rounding between processors and
// a thing moved, gone or in another colour may not. After a change that is
// meant, LOOK_WRITE=<directory> (with the project's prefix) writes them again:
// look at the pictures themselves first.
package main

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "ps:core"
import ui "ps:launcher"
import "ps:play"
import sdl "vendor:sdl2"

@(private = "file")
KEPT := #load_directory("look")
@(private = "file")
LOOK_W :: 48
// How far a cell's colour may be from the kept one, of 255.
@(private = "file")
LOOK_NEAR :: 7

@(private = "file")
TITLES := [?]string{"Windward Light", "Harbour Lights", "The Long Walk Home from the Lighthouse at the End of the Sea", "\u98a8\u306e\u3068\u3082\u3057\u3073", "\u00c9clair \u00e0 No\u00ebl", "Cinder Road", "\u041d\u043e\u0447\u043d\u043e\u0439 \u043f\u043e\u0435\u0437\u0434"}

// A launcher of n made-up games, PS2 and PS1 in turn, no cover but their cards;
// with 7 or more, game 2 is missing and game 3 has two discs.
@(private = "file")
look_launcher :: proc(l: ^play.Launcher, n, w, h: int, dpi: f32) {
	alloc := context.temp_allocator
	l.discs = make([dynamic]play.Library_Disc, n + 1, alloc)
	l.games = make([]play.Game, n, alloc)
	l.icons = make([]play.Save_Icon, n, alloc)
	for &d, i in l.discs {
		d.id = fmt.tprintf("SLUS-%05d.look", i)
		d.info[.System], d.info[.Path], d.info[.Serial] = "ps1" if i % 2 == 1 else "ps2", fmt.tprintf("/g/%d.iso", i), fmt.tprintf("SLUS-%05d", i)
	}
	for &g, i in l.games {
		g.title, g.system = TITLES[i % len(TITLES)], l.discs[i].info[.System]
		g.discs = make([]int, 1, alloc)
		g.discs[0] = i
		l.icons[i] = {kind = .Case, frames = 1}
	}
	if n >= 7 {
		l.discs[2].missing = true
		l.games[3].discs = make([]int, 2, alloc)
		l.games[3].discs[0], l.games[3].discs[1] = 3, n
	}
	play.launcher_tell(l)
	play.launcher_resize(l, w, h, dpi)
}

@(private = "file")
SIZES := [?]struct {
	name: string,
	w, h: int,
	dpi:  f32,
}{{"window", 1280, 720, 0}, {"phone", 1080, 2340, 420}, {"side", 2340, 1080, 420}, {"small", 480, 360, 0}}

test_look :: proc() {
	// The pictures a host asks for: the window's own size only says how many
	// points there are.
	for &s in SIZES {
		w, h, k := ui.picture_size(s.w, s.h, s.dpi)
		check("picture_size", k <= 1 && min(w, 854) >= min(s.w, 512), fmt.tprintf("%s: %d x %d", s.name, w, h))
		s.w, s.h, s.dpi = w, h, s.dpi * k
	}
	data, _ := filepath.join({tmp, "look_data"}, context.temp_allocator)
	old := core.env("DATA")
	os.set_env(core.env_name("DATA"), data)
	defer os.set_env(core.env_name("DATA"), old)
	// What the environment sets shows on the settings screen.
	names := core.SETTING_NAMES
	was: [len(core.Setting)]string
	for n, i in names {
		was[i] = strings.clone(core.env(n), context.temp_allocator)
		os.unset_env(core.env_name(n))
	}
	defer for n, i in names {
		if was[i] != "" {
			os.set_env(core.env_name(n), was[i])
		}
	}
	test_check_words()
	test_letters()
	test_look_pictures()
	test_look_contrast()
	test_look_moving()
	test_look_walk()
	test_look_monkey()
}

// Whatever a check of a game ended with is said in words, not in its own terms.
@(private = "file")
test_check_words :: proc() {
	name :: "check_words"
	check(name, play.compat_text({}, true) == "" && play.compat_text({}, false) == "Not tried yet", "a game with no check")
	for r in ([?]string{"ok", "fallback", "stalled", "hang", "spawn", "watch", "crash", "fatal", "exit"}) {
		row: play.Row
		row[.Result], row[.Frames] = r, "3600"
		says := play.compat_text(row, false)
		check(name, strings.contains(says, "utomatic check") && !strings.contains(says, "3600") && (r == "ok" || !strings.contains(says, r)), fmt.tprintf("%s: %s", r, says))
	}
}

// Every width cuts a string to at most that width, whole characters and an
// ellipsis; a character no font has takes a place and draws something.
@(private = "file")
test_letters :: proc() {
	name :: "letters"
	for str in ([?]string{"abcdefgh", "\u00e9\u00e8\u00ea\u00eb\u00e0\u00e2\u00ee\u00ef", "\u20ac\u20a4\u20b9\u20a9", "\u98a8\u306e\u3068\u3082\u3057\u3073", "\U0001f600a\U0001f601", ""}) {
		full := ui.letters_width(str, 20)
		for w := f32(0); w < full + 20; w += 7 {
			cut := ui.letters_fit(str, 20, w)
			ok := utf8.valid_string(cut)
			if full <= w {
				ok &&= cut == str
			} else if cut != "\u2026" {
				ok &&= ui.letters_width(cut, 20) <= w && strings.has_suffix(cut, "\u2026") && strings.has_prefix(str, strings.trim_right(cut[:len(cut) - 3], " "))
			}
			check(name, ok, fmt.tprintf("%q cut to %v: %q", str, w, cut))
		}
	}
	W, H :: 64, 40
	lit :: proc(str: string) -> (n: int) {
		px := make([]u32, W * H, context.temp_allocator)
		ui.paint_text({px, W, H}, str, 8, 30, 24, .White)
		for c in px {
			n += 1 if c & 255 > 128 else 0
		}
		return
	}
	// The hiragana "no" was once an empty space: its outline's flags are packed
	// as repeats.
	for str in ([?]string{"a", "\u00e9", "\u0416", "\u306e", "\u98a8", "\uff67", "\U0001f600", "\u0e01"}) {
		check(name, lit(str) > 20, fmt.tprintf("%q draws %d pixels", str, lit(str)))
	}
	check(name, lit(" ") == 0, "a space draws nothing")
}

// The picture as LOOK_W cells across, 3 bytes each.
@(private = "file")
look_small :: proc(px: []u32, w, h: int) -> []u8 {
	ch := LOOK_W * h / w
	out := make([]u8, LOOK_W * ch * 3, context.temp_allocator)
	for cy in 0 ..< ch {
		for cx in 0 ..< LOOK_W {
			sum: [3]int
			x0, x1, y0, y1 := cx * w / LOOK_W, (cx + 1) * w / LOOK_W, cy * h / ch, (cy + 1) * h / ch
			for y in y0 ..< y1 {
				for c in px[y * w:][x0:x1] {
					sum += {int(c >> 16 & 255), int(c >> 8 & 255), int(c & 255)}
				}
			}
			for v, i in sum {
				out[(cy * LOOK_W + cx) * 3 + i] = u8(v / ((x1 - x0) * (y1 - y0)))
			}
		}
	}
	return out
}

@(private = "file")
look_check :: proc(what, size: string, px: []u32, w, h: int) {
	name :: "look"
	file := fmt.tprintf("%s-%s.look", what, size)
	got := look_small(px, w, h)
	if dir := core.env("LOOK_WRITE"); dir != "" {
		path, _ := filepath.join({dir, file}, context.temp_allocator)
		check(name, os.write_entire_file(path, got) == nil, path)
		rgb := make([]u8, w * h * 3, context.temp_allocator)
		for c, i in px[:w * h] {
			rgb[3 * i], rgb[3 * i + 1], rgb[3 * i + 2] = u8(c >> 16), u8(c >> 8), u8(c)
		}
		_ = os.write_entire_file(strings.concatenate({path, ".ppm"}, context.temp_allocator), core.ppm_encode(w, h, rgb))
		return
	}
	for f in KEPT {
		if f.name != file {
			continue
		}
		worst, at := 0, 0
		for v, i in f.data {
			if d := abs(int(v) - int(got[i])) if i < len(got) else 255; d > worst {
				worst, at = d, i / 3
			}
		}
		check(name, len(f.data) == len(got) && worst <= LOOK_NEAR, fmt.tprintf("%s: %d off at cell %d, %d", file, worst, at % LOOK_W, at / LOOK_W))
		return
	}
	check(name, false, fmt.tprint("no kept picture", file))
}

// Each screen at a window's and a phone's size.
@(private = "file")
test_look_pictures :: proc() {
	core.input.device, core.input.device_fixed = .Keyboard, true
	defer core.input.device_fixed = false
	for s in SIZES[:2] {
		px := make([]u32, s.w * s.h, context.temp_allocator)
		core.input.device = .Keyboard if s.dpi == 0 else .PlayStation
		for n in ([?]int{0, 1, 7, 60}) {
			l: play.Launcher
			defer play.launcher_destroy(&l)
			look_launcher(&l, n, s.w, s.h, s.dpi)
			l.vblank = 75 // the case at the end of its swing
			play.launcher_draw(&l, px)
			look_check(fmt.tprintf("games%d", n), s.name, px, s.w, s.h)
			if n != 7 {
				continue
			}
			_ = play.launcher_step(&l, .Saves)
			play.launcher_draw(&l, px)
			look_check("saves", s.name, px, s.w, s.h)
			_ = play.launcher_step(&l, .Back)
			play.launcher_select_row(&l, 2)
			_ = play.launcher_step(&l, .Ok) // missing: says so
			play.launcher_draw(&l, px)
			look_check("missing", s.name, px, s.w, s.h)
			_ = play.launcher_step(&l, .Actions)
			_ = play.launcher_step(&l, .Ok) // Remove asks
			play.launcher_draw(&l, px)
			look_check("remove", s.name, px, s.w, s.h)
			_ = play.launcher_step(&l, .Back)
			play.launcher_select_row(&l, 0)
			_ = play.launcher_step(&l, .Menu)
			_ = play.launcher_step(&l, .Down)
			play.launcher_draw(&l, px)
			look_check("settings", s.name, px, s.w, s.h)
			_ = play.launcher_step(&l, .Actions)
			play.launcher_draw(&l, px)
			look_check("options", s.name, px, s.w, s.h)
		}
	}
}

// Words are 4.5 to 1 or more against what is behind them, no shadow counted:
// the fog where the header and the foot are, the panels over the lightest cover
// there can be, and the plastic of the buttons.
@(private = "file")
test_look_contrast :: proc() {
	name :: "look_contrast"
	luma :: proc(c: u32) -> f32 {
		line :: proc(v: u32) -> f32 {
			s := f32(v & 255) / 255
			return s / 12.92 if s <= 0.03928 else math.pow((s + 0.055) / 1.055, 2.4)
		}
		return 0.2126 * line(c >> 16) + 0.7152 * line(c >> 8) + 0.0722 * line(c)
	}
	ratio :: proc(a: ui.Color, b: u32) -> f32 {
		x, y := luma(u32(a)), luma(b)
		return (max(x, y) + 0.05) / (min(x, y) + 0.05)
	}
	WORDS := [?]ui.Color{.Text, .Soft, .Title, .Bad}
	for s in SIZES {
		l: play.Launcher
		defer play.launcher_destroy(&l)
		look_launcher(&l, 7, s.w, s.h, s.dpi)
		px := make([]u32, s.w * s.h, context.temp_allocator)
		play.launcher_draw(&l, px)
		lo := l.layout
		lightest: u32
		for y in 0 ..< s.h {
			if y > lo.list_y - int(6 * lo.u) && y < lo.footer_y {
				continue
			}
			for c in l.view.back[y * s.w:][:s.w] {
				lightest = max(lightest, c & 255, c >> 16 & 255)
			}
		}
		for c in WORDS {
			r := ratio(c, lightest * 0x010101)
			check(name, r >= 4.5, fmt.tprintf("%v on the grey (%2x) at %s: %.2f", c, lightest, s.name, r))
		}
	}
	lightest :: proc(px: []u32, w: int, r: ui.Rect) -> (c: u32) {
		for y in r.y ..< r.y + r.h {
			for p in px[y * w + r.x:][:r.w] {
				c = max(c, p & 255, p >> 8 & 255, p >> 16 & 255)
			}
		}
		return c * 0x010101
	}
	W, H :: 400, 300
	l: play.Launcher
	defer play.launcher_destroy(&l)
	play.launcher_resize(&l, W, H)
	px := make([]u32, W * H, context.temp_allocator)
	slice.fill(px, 0xffffff)
	ui.draw_panel(l.layout, {px, W, H}, {0, 0, W, H})
	panel := lightest(px, W, {4, 4, W - 8, H - 8})
	// A chosen row is white at 12 % over it.
	row := ui.mix(panel, 0xffffff, 31)
	for c in WORDS {
		check(name, ratio(c, row) >= 4.5, fmt.tprintf("%v on a chosen row (%6x): %.2f", c, row, ratio(c, row)))
	}
	ui.paint_button({px, W, H}, {20, 20, 200, 60}, 1)
	key := lightest(px, W, {60, 30, 120, 30})
	for c in ([?]ui.Color{.Text, .Title}) {
		check(name, ratio(c, key) >= 4.5, fmt.tprintf("%v on a button (%6x): %.2f", c, key, ratio(c, key)))
	}
	// Inside the circle's ring, on the touch controls.
	for skin in ([?]bit_set[ui.Pad_Skin]{{}, {.PS1}}) {
		for held in ([?]bool{false, true}) {
			N :: 90
			art := make([]u32, N * N, context.temp_allocator)
			ui.pad_art(art, N, N, .Circle, skin, held)
			sum := 0
			for y in 40 ..< 50 {
				for p in art[y * N + 40:][:10] {
					sum += int(p >> 8 & 255)
				}
			}
			mean, ink := u32(sum / 100) * 0x010101, ui.Color.Pad_Ink if .PS1 in skin else .Pad_Mark
			check(name, ratio(ink, mean) >= 4.5, fmt.tprintf("%v on a touch button %v held %v (%6x): %.2f", ink, skin, held, mean, ratio(ink, mean)))
			if .PS1 in skin {
				continue // its shapes have a dark edge
			}
			// Letters as words, shapes 3 to 1: they are known by their form too.
			for c in ([?]ui.Color{.Text, .Xbox_A, .Xbox_B, .Xbox_X, .Xbox_Y}) {
				check(name, ratio(c, mean) >= 4.5, fmt.tprintf("%v on a round button (%6x): %.2f", c, mean, ratio(c, mean)))
			}
			for c in ([?]ui.Color{.Cross, .Circle, .Square, .Triangle}) {
				check(name, ratio(c, mean) >= 3, fmt.tprintf("%v on a round button (%6x): %.2f", c, mean, ratio(c, mean)))
			}
		}
	}
}

// A picture drawn frame over frame is the picture drawn whole, whatever moved
// or changed between; what it says it changed is all it changed; and at rest
// nothing asks to be drawn.
@(private = "file")
test_look_moving :: proc() {
	name :: "look_moving"
	for s in SIZES {
		a, b: play.Launcher
		defer play.launcher_destroy(&a)
		defer play.launcher_destroy(&b)
		one, two, last := make([]u32, s.w * s.h, context.temp_allocator), make([]u32, s.w * s.h, context.temp_allocator), make([]u32, s.w * s.h, context.temp_allocator)
		for l in ([?]^play.Launcher{&a, &b}) {
			look_launcher(l, 7, s.w, s.h, s.dpi)
			icon, _, _ := ui.ps1_icon(ps1_card(), context.temp_allocator)
			l.icons[1], l.icons[3] = icon, icon
			l.icons[3].model = new_clone(icon.model^, context.temp_allocator)
		}
		steps := [?]play.Action{.None, .None, .Right, .None, .Ok, .None, .Right, .None, .Actions, .None, .Back, .None, .Next_Disc, .None, .Down, .Right, .Right, .Right, .None, .Ok, .None, .Page_Up, .None}
		for act, i in steps {
			if act != .None {
				_ = play.launcher_step(&a, act)
				_ = play.launcher_step(&b, act)
			}
			a.vblank += 7
			b.vblank = a.vblank
			play.launcher_draw(&a, one)
			b.view.onto = nil
			play.launcher_draw(&b, two)
			check(name, slice.equal(one, two), fmt.tprintf("%s: frame %d after %v", s.name, i, act))
			if !a.view.everything {
				for r in a.view.damage[:a.view.damages] {
					for y in r.y ..< r.y + r.h {
						copy(last[y * s.w + r.x:][:r.w], one[y * s.w + r.x:][:r.w])
					}
				}
				check(name, slice.equal(one, last), fmt.tprintf("%s: changed outside what it said, frame %d", s.name, i))
			}
			copy(last, one)
		}
		play.launcher_select_row(&a, 0)
		check(name, play.launcher_next_frame(&a) == 1, "the selected case turns")
		a.rest = true
		check(name, play.launcher_next_frame(&a) == -1, "nothing moves at rest")
	}
}

@(private = "file")
mouse :: proc(kind: sdl.EventType, x, y: int, clicks := 1) -> (e: sdl.Event) {
	e.type = kind
	#partial switch kind {
	case .MOUSEMOTION:
		e.motion.x, e.motion.y, e.motion.state = i32(x), i32(y), sdl.BUTTON_LMASK
	case:
		e.button.button, e.button.x, e.button.y, e.button.clicks = sdl.BUTTON_LEFT, i32(x), i32(y), u8(clicks)
	}
	return
}

// Each device through every screen: the keyboard by its old keys and the new
// ones, a controller, and a finger (or the mouse) by the foot, the panels, the
// blank disc and a drag.
@(private = "file")
test_look_walk :: proc() {
	name :: "look_walk"
	key :: proc(k: sdl.Keycode) -> (e: sdl.Event) {
		e.type = .KEYDOWN
		e.key.keysym.sym = k
		return
	}
	pad :: proc(b: sdl.GameControllerButton) -> (e: sdl.Event) {
		e.type = .CONTROLLERBUTTONDOWN
		e.cbutton.button = u8(b)
		return
	}
	for s in SIZES {
		l: play.Launcher
		defer play.launcher_destroy(&l)
		look_launcher(&l, 7, s.w, s.h, s.dpi)
		w := play.Window {
			w = s.w,
			h = s.h,
		}
		px := make([]u32, s.w * s.h, context.temp_allocator)
		does :: proc(w: ^play.Window, l: ^play.Launcher, px: []u32, e: sdl.Event) -> play.Command {
			c := play.launcher_step(l, play.window_event(w, l, e))
			play.launcher_draw(l, px)
			return c
		}
		see :: proc(l: ^play.Launcher, size, what: string, ok: bool) {
			check(name, ok, fmt.tprintf("%s: %s: %v %v game %d insert %v", size, what, l.screen, l.popup, l.game, l.insert))
		}
		// The keys the footer named before, then the ones it names now.
		see(&l, s.name, "Return", does(&w, &l, px, key(.RETURN)) == .Launch)
		see(&l, s.name, "X", does(&w, &l, px, key(.X)) == .Export)
		does(&w, &l, px, key(.TAB))
		see(&l, s.name, "Tab", l.screen == .Settings && l.scope == .Disc)
		does(&w, &l, px, key(.TAB))
		see(&l, s.name, "Tab again", l.screen == .Settings && l.scope == .Global)
		does(&w, &l, px, key(.ESCAPE))
		see(&l, s.name, "Esc", l.screen == .List)
		does(&w, &l, px, key(.PAGEDOWN))
		see(&l, s.name, "Page Down", l.game > 0 && !l.insert)
		does(&w, &l, px, key(.PAGEUP))
		play.launcher_select_row(&l, 3)
		does(&w, &l, px, key(.RIGHTBRACKET))
		see(&l, s.name, "]", l.games[3].disc == 1)
		does(&w, &l, px, key(.LEFTBRACKET))
		see(&l, s.name, "[", l.games[3].disc == 0)
		does(&w, &l, px, key(.S))
		see(&l, s.name, "S", l.popup == .Actions)
		does(&w, &l, px, key(.BACKSPACE))
		does(&w, &l, px, key(.A))
		see(&l, s.name, "A", l.popup == .Saves && l.card_lines[0] == "Memory card 1\tNo saves yet")
		does(&w, &l, px, key(.RETURN))
		see(&l, s.name, "Return on Back", l.popup == .None)

		// A controller.
		see(&l, s.name, "pad A", does(&w, &l, px, pad(.A)) == .Launch)
		does(&w, &l, px, pad(.Y))
		see(&l, s.name, "pad Y", l.popup == .Actions)
		does(&w, &l, px, pad(.A))
		see(&l, s.name, "pad A on Settings", l.screen == .Settings && l.popup == .None)
		does(&w, &l, px, pad(.X))
		see(&l, s.name, "pad X in the settings", l.scope == .Global)
		does(&w, &l, px, pad(.B))
		does(&w, &l, px, pad(.X))
		see(&l, s.name, "pad X", l.popup == .Saves)
		does(&w, &l, px, pad(.B))
		see(&l, s.name, "pad B", l.popup == .None && l.screen == .List)
		w.held = .None

		// A finger: a game, then each button of the foot, by its middle.
		play.launcher_select_row(&l, 0)
		x, y := ui.grid_cell(&l, 1)
		b := l.layout.block
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, x + b / 2, y + b / 2))
		does(&w, &l, px, mouse(.MOUSEBUTTONUP, x + b / 2, y + b / 2))
		see(&l, s.name, "tap on a game", l.game == 1)
		see(&l, s.name, "double tap", does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, x + b / 2, y + b / 2, 2)) == .Launch)
		does(&w, &l, px, mouse(.MOUSEBUTTONUP, x + b / 2, y + b / 2))
		foot :: proc(l: ^play.Launcher, label: string) -> (x, y: int) {
			fb: [8]ui.Foot_Button
			buttons, _ := ui.foot_buttons(l, ui.foot_device(l), fb[:])
			for b in buttons {
				if b.hint.label == label {
					return b.r.x + b.r.w / 2, b.r.y + b.r.h / 2
				}
			}
			return -1, -1
		}
		fx, fy := foot(&l, "Play")
		does(&w, &l, px, mouse(.MOUSEBUTTONUP, 0, 0))
		up := slice.clone(px, context.temp_allocator)
		see(&l, s.name, "tap on Play", does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, fx, fy)) == .Launch)
		see(&l, s.name, "Play goes down", !slice.equal(px, up))
		does(&w, &l, px, mouse(.MOUSEBUTTONUP, fx, fy))
		see(&l, s.name, "and comes up", slice.equal(px, up))
		fx, fy = foot(&l, "Saves")
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, fx, fy))
		see(&l, s.name, "tap on Saves", l.popup == .Saves)
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, 1, 1))
		see(&l, s.name, "tap beside a panel", l.popup == .None)
		fx, fy = foot(&l, "Options")
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, fx, fy))
		see(&l, s.name, "tap on Options", l.popup == .Actions)
		box := ui.popup_box(&l)
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, box.r.x + 5, box.item_y + box.item_h / 2))
		see(&l, s.name, "tap on Settings", l.screen == .Settings)
		fx, fy = foot(&l, "All discs")
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, fx, fy))
		see(&l, s.name, "tap on All discs", l.scope == .Global)
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, l.layout.set.x + 9, l.layout.set_y + l.layout.row_h + 2))
		see(&l, s.name, "tap on a setting", l.row == 1)
		does(&w, &l, px, mouse(.MOUSEBUTTONUP, 0, 0))
		fx, fy = foot(&l, "Back")
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, fx, fy))
		see(&l, s.name, "tap on Back", l.screen == .List)

		// A drag scrolls, and is no tap where it ends or began.
		l.top = 0
		if ui.grid_lines(&l) > l.layout.grid_rows {
			step := l.layout.row_pitch / 2 + 1
			y0 := l.layout.list_y + 2 * step
			does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, 3, y0))
			does(&w, &l, px, mouse(.MOUSEMOTION, 3, y0 - step))
			see(&l, s.name, "a drag up", l.top == 1)
			does(&w, &l, px, mouse(.MOUSEMOTION, 3, y0 + step))
			does(&w, &l, px, mouse(.MOUSEBUTTONUP, 3, y0))
			see(&l, s.name, "a drag down", l.top == 0 && l.popup == .None)
		}
		// The blank disc, reached by arrow and by finger.
		play.launcher_select_row(&l, 6)
		does(&w, &l, px, key(.RIGHT))
		see(&l, s.name, "Right past the last game", l.insert && l.game == 6)
		does(&w, &l, px, key(.LEFT))
		see(&l, s.name, "Left again", !l.insert && l.game == 6)
		does(&w, &l, px, key(.RIGHT))
		does(&w, &l, px, key(.LEFT))
		does(&w, &l, px, key(.RIGHT))
		x, y = ui.grid_cell(&l, 7)
		does(&w, &l, px, mouse(.MOUSEBUTTONDOWN, x + b / 2, y + b / 2))
		c := does(&w, &l, px, mouse(.MOUSEBUTTONUP, x + b / 2, y + b / 2))
		when ODIN_PLATFORM_SUBTARGET == .Android {
			see(&l, s.name, "tap on the blank disc", c == .Add)
		} else {
			see(&l, s.name, "tap on the blank disc", c == .None && l.toast == ui.INSERT_HOW)
		}
	}
}

// Thousands of random presses, taps, drags and new sizes: what is selected is
// always there and shows, and every picture draws.
@(private = "file")
test_look_monkey :: proc() {
	name :: "look_monkey"
	state := rand.create(20261223)
	context.random_generator = rand.default_random_generator(&state)
	keys := [?]sdl.Keycode{.UP, .DOWN, .LEFT, .RIGHT, .PAGEUP, .PAGEDOWN, .RETURN, .S, .A, .TAB, .ESCAPE, .X, .DELETE, .LEFTBRACKET, .RIGHTBRACKET}
	for n in ([?]int{0, 1, 7, 60}) {
		l: play.Launcher
		defer play.launcher_destroy(&l)
		look_launcher(&l, n, 480, 360, 0)
		for &d in l.discs {
			d.missing = false // a removal would load a library of files
		}
		play.launcher_tell(&l)
		w := play.Window{}
		px: []u32
		for i in 0 ..< 1500 {
			if i % 100 == 0 {
				s := SIZES[rand.int_max(len(SIZES))]
				f := 0.25 + 0.75 * rand.float32()
				w.w, w.h = max(int(f32(s.w) * f), 160), max(int(f32(s.h) * f), 120)
				play.launcher_resize(&l, w.w, w.h, s.dpi * f)
				px = make([]u32, w.w * w.h, context.temp_allocator)
			}
			e: sdl.Event
			x, y := rand.int_max(w.w), rand.int_max(w.h)
			switch rand.int_max(6) {
			case 0 ..= 2:
				e.type = .KEYDOWN
				e.key.keysym.sym = rand.choice(keys[:])
			case 3:
				e = mouse(.MOUSEBUTTONDOWN, x, y, 1 + rand.int_max(2))
			case 4:
				e = mouse(.MOUSEBUTTONUP, x, y)
			case 5:
				e = mouse(.MOUSEMOTION, x, y)
			}
			_ = play.launcher_step(&l, play.window_event(&w, &l, e))
			l.vblank += 3
			if i % 5 == 0 {
				play.launcher_draw(&l, px)
			}
			lo := l.layout
			at := n if n == 0 || l.insert else l.game
			ok := l.game >= 0 && l.game < max(n, 1) && at / lo.cols >= l.top && at / lo.cols < l.top + lo.grid_rows
			if l.screen == .Settings {
				rows := len(play.launcher_choices(&l))
				ok &&= l.row >= l.row_top && l.row < min(l.row_top + lo.rows, rows)
			}
			if l.popup != .None {
				ok &&= l.popup_row >= 0 && l.popup_row < len(ui.popup_items(&l))
			}
			if !ok {
				check(name, false, fmt.tprintf("%d games, event %d: %v %v game %d insert %v top %d row %d of %d, %d x %d", n, i, l.screen, l.popup, l.game, l.insert, l.top, l.row, l.row_top, w.w, w.h))
				break
			}
		}
	}
	check(name, true, "")
}
