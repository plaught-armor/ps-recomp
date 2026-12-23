// launcher.wasm: the launcher (package launcher) for a web page, which gives it
// the games and what is pressed and gets a picture. Every export is described
// in docs/launcher-module.md. It imports nothing. tests/launcher builds the same
// file into a native program, and the two must give the same bytes.
package launcher_wasm

import "base:runtime"
import "core:strconv"
import "core:strings"
import ui "ps:launcher"

WASM :: ODIN_ARCH == .wasm32

@(private = "file")
Cover :: struct {
	w, h: int,
	rgb:  []u8,
}

@(private = "file")
l: ui.State
@(private = "file")
given: [dynamic]u8 // what the page writes (input)
// The games and all they hold, and each panel's words, let go when others come.
@(private = "file")
library_arena, rows_arena, cards_arena, temp_arena: runtime.Arena
@(private = "file")
covers: []Cover
@(private = "file")
keys: []string // the page's name for each game
@(private = "file")
px, rgba: []u32
@(private = "file")
changed: [len(ui.View{}.damage)][4]i32
@(private = "file")
now: u64
@(private = "file")
fault_text: [256]u8

@(private = "file")
setup :: proc "contextless" () -> (c: runtime.Context) {
	c = runtime.default_context()
	when WASM {
		context = c
		c.allocator = runtime.default_wasm_allocator()
		// There is no default one without a system.
		c.temp_allocator = runtime.arena_allocator(&temp_arena)
		c.assertion_failure_proc = proc(prefix, message: string, at: runtime.Source_Code_Location) -> ! {
			n := copy(fault_text[:], at.file_path)
			n += copy(fault_text[n:], ":")
			n += len(strconv.write_int(fault_text[n:len(fault_text) - 1], i64(at.line), 10))
			for t in ([?]string{" ", prefix, " ", message}) {
				n += copy(fault_text[n:len(fault_text) - 1], t)
			}
			fault_text[n] = 0
			runtime.trap()
		}
	}
	return
}

// What went wrong when a call trapped, ended by a 0.
@(export = WASM)
fault :: proc "c" () -> rawptr {
	return &fault_text
}

@(private = "file")
took :: proc(n: i32) -> string {
	return string(given[:clamp(int(n), 0, len(given))])
}

@(private = "file")
field :: proc(line: ^string) -> string {
	f, _ := strings.split_iterator(line, "\t")
	return f
}

@(private = "file")
clear_arena :: proc(a: ^runtime.Arena) -> runtime.Allocator {
	free_all(runtime.arena_allocator(a))
	return runtime.arena_allocator(a)
}

@(export = WASM)
init :: proc "c" (flags: i32) {
	context = setup()
	@(static) started: bool
	if !started {
		started = true
		when WASM {
			#force_no_inline runtime._startup_runtime()
		}
		temp_arena.backing_allocator = context.allocator
		library_arena.backing_allocator = context.allocator
		rows_arena.backing_allocator = context.allocator
		cards_arena.backing_allocator = context.allocator
	}
	ui.destroy(&l)
	l.icon_arena.backing_allocator = context.allocator
	l.can = {}
	for f, i in ([?]ui.Can{.Pick, .Settings, .All_Settings, .Export}) {
		if flags >> uint(i) & 1 != 0 {
			l.can += {f}
		}
	}
	l.cover = proc(host: rawptr, i: int) -> (w, h: int, rgb: []u8) {
		if i < len(covers) {
			return covers[i].w, covers[i].h, covers[i].rgb
		}
		return
	}
	free_games()
}

@(private = "file")
free_games :: proc() {
	for c in covers {
		delete(c.rgb)
	}
	l.games, l.about, l.icons, covers, keys = nil, nil, nil, nil, nil
	free_all(runtime.arena_allocator(&library_arena))
}

@(export = WASM)
input :: proc "c" (n: i32) -> rawptr {
	context = setup()
	resize(&given, max(int(n), 1))
	return raw_data(given)
}

@(export = WASM)
font :: proc "c" (n: i32) -> i32 {
	context = setup()
	l.view.age += 1
	kept := make([]u8, n)
	copy(kept, took(n))
	return 1 if ui.letters_add(kept) else 0
}

@(export = WASM)
needs_font :: proc "c" () -> i32 {
	context = setup()
	// Asked before anything is drawn too.
	for g in l.games {
		_ = ui.letters_width(g.title, 16)
	}
	return 1 if ui.letters_lacking() else 0
}

@(export = WASM)
size :: proc "c" (w, h: i32, dpi: f32) {
	context = setup()
	delete(px)
	delete(rgba)
	px, rgba = make([]u32, w * h), make([]u32, w * h)
	l.view.onto = nil
	ui.resize(&l, int(w), int(h), dpi)
	free_all(context.temp_allocator)
}

@(export = WASM)
device :: proc "c" (d: i32) {
	l.device = ui.Device(clamp(d, 0, i32(max(ui.Device))))
}

@(export = WASM)
library :: proc "c" (n: i32) {
	context = setup()
	was := strings.clone(keys[l.game], context.temp_allocator) if l.game < len(keys) else ""
	disc := l.games[l.game].disc if l.game < len(l.games) else 0
	ui.renew(&l)
	free_games()
	alloc := runtime.arena_allocator(&library_arena)
	str := strings.clone(took(n), alloc)
	games, discs := 0, 0
	for line in strings.split_lines(str, context.temp_allocator) {
		games += 1 if strings.has_prefix(line, "game\t") else 0
		discs += 1 if strings.has_prefix(line, "disc\t") else 0
	}
	l.games = make([]ui.Game, games, alloc)
	l.about = make([]ui.Disc, discs, alloc)
	l.icons = make([]ui.Save_Icon, games, alloc)
	covers, keys = make([]Cover, games, alloc), make([]string, games, alloc)
	index := make([]int, discs, alloc)
	g, d, first := -1, 0, 0
	rest := str
	for whole in strings.split_lines_iterator(&rest) {
		line := whole
		switch field(&line) {
		case "game":
			g, first = g + 1, d
			keys[g] = field(&line)
			l.games[g].title = field(&line)
			l.games[g].system = "ps1" if field(&line) == "ps1" else "ps2"
			l.icons[g] = {kind = .Case, frames = 1}
		case "disc":
			if g < 0 {
				continue
			}
			index[d] = d
			serial, check := field(&line), field(&line)
			flags, _ := strconv.parse_int(field(&line), 10)
			l.about[d] = {serial, check, flags & 1 != 0, flags & 2 != 0}
			d += 1
			l.games[g].discs = index[first:d]
		}
	}
	// A game with no disc has one of which nothing is known.
	@(static, rodata) none := [1]int{}
	for &e in l.games {
		if len(e.discs) == 0 {
			e.discs = none[:]
		}
	}
	if games > 0 && discs == 0 {
		l.about = make([]ui.Disc, 1, alloc)
	}
	l.game, l.insert = clamp(l.game, 0, max(games - 1, 0)), l.insert && games > 0
	for k, i in keys {
		if k == was && was != "" {
			l.game = i
			l.games[i].disc = min(disc, len(l.games[i].discs) - 1)
		}
	}
	l.sel = l.games[l.game].discs[l.games[l.game].disc] if games > 0 else 0
	if games == 0 {
		l.screen, l.popup = .List, .None
	}
	if l.layout.w > 0 {
		ui.resize(&l, l.layout.w, l.layout.h, l.dpi)
	}
	free_all(context.temp_allocator)
}

@(export = WASM)
choose :: proc "c" (game, disc: i32) {
	context = setup()
	if game >= 0 && int(game) < len(l.games) {
		g := l.games[game]
		ui.pick(&l, g.discs[clamp(int(disc), 0, len(g.discs) - 1)])
		ui.select_row(&l, int(game))
	}
}

@(export = WASM)
cover :: proc "c" (game, w, h: i32) {
	context = setup()
	if int(game) < 0 || int(game) >= len(covers) {
		return
	}
	c := &covers[game]
	delete(c.rgb)
	c^ = {}
	if n := int(w) * int(h) * 3; w > 0 && h > 0 && n <= len(given) {
		c^ = {int(w), int(h), make([]u8, n)}
		copy(c.rgb, given[:n])
	}
	l.icons[game].cover = c.rgb != nil
	ui.icon_forget(&l.icons[game])
	l.view.onto = nil
}

@(private = "file")
icon_give :: proc(game: i32, icon: ui.Save_Icon, ok: bool) -> i32 {
	if !ok {
		return 0
	}
	l.icons[game] = icon
	l.view.onto = nil
	return 1
}

@(export = WASM)
icon_ps1 :: proc "c" (game, n: i32) -> i32 {
	context = setup()
	if int(game) < 0 || int(game) >= len(l.icons) {
		return 0
	}
	b := transmute([]u8)took(n)
	alloc := runtime.arena_allocator(&library_arena)
	icon, found, _ := ui.ps1_icon(b, alloc)
	if !found {
		icon, found = ui.ps1_title_icon(b, alloc)
	}
	return icon_give(game, icon, found)
}

@(export = WASM)
icon_ps2 :: proc "c" (game, sys, ico: i32) -> i32 {
	context = setup()
	if int(game) < 0 || int(game) >= len(l.icons) || sys < 0 || ico < 0 || int(sys) + int(ico) > len(given) {
		return 0
	}
	light := ui.icon_sys_light(given[:sys]) if sys > 0 else ui.ICON_LIGHT_OBJECT
	icon, ok := ui.ps2_icon(given[sys:][:ico], light, runtime.arena_allocator(&library_arena))
	free_all(context.temp_allocator)
	return icon_give(game, icon, ok)
}

@(export = WASM)
settings :: proc "c" (n: i32) {
	context = setup()
	alloc := clear_arena(&rows_arena)
	str := strings.clone(took(n), alloc)
	rows := make([dynamic]ui.Setting_Row, alloc)
	for whole in strings.split_lines_iterator(&str) {
		line := whole
		label, value, from := field(&line), field(&line), field(&line)
		append(&rows, ui.Setting_Row{label, value, from, field(&line) == "1"})
	}
	ui.set_rows(&l, rows[:])
}

@(export = WASM)
saves :: proc "c" (n: i32) {
	context = setup()
	alloc := clear_arena(&cards_arena)
	str := strings.clone(took(n), alloc)
	l.card_lines = strings.split_lines(strings.trim_right(str, "\n"), alloc) if str != "" else nil
}

@(export = WASM)
notice :: proc "c" (n, bad: i32) {
	context = setup()
	ui.say(&l, took(n), bad != 0)
}

// The page's numbers for actions.
@(private = "file", rodata)
ACTIONS := [?]ui.Action{.None, .Up, .Down, .Left, .Right, .Page_Up, .Page_Down, .Ok, .Launch, .Add, .Back, .Menu, .Remove, .Export, .Prev_Disc, .Next_Disc, .Actions, .Saves, .Scroll_Up, .Scroll_Down}

@(private = "file")
do_action :: proc(a: ui.Action) -> i32 {
	cmd := ui.step(&l, a)
	free_all(context.temp_allocator)
	return i32(cmd)
}

@(export = WASM)
action :: proc "c" (a: i32) -> i32 {
	context = setup()
	l.input_at = now
	switch {
	case a == 20:
		return do_action(ui.pad_y(&l))
	case a == 21:
		return do_action(ui.pad_x(&l))
	case a > 0 && int(a) < len(ACTIONS):
		return do_action(ACTIONS[a])
	}
	return 0
}

@(export = WASM)
pointer :: proc "c" (kind: i32, x, y: f32, clicks: i32, ms: f64) -> i32 {
	context = setup()
	now = u64(max(ms, 0))
	l.input_at = now
	a: ui.Action
	switch kind {
	case 0:
		cmd: ui.Command
		a, cmd = ui.pointer_down(&l, int(x), int(y), int(clicks), now)
	case 1:
		a = ui.pointer_move(&l, int(x), int(y))
	case 2:
		a = ui.pointer_up(&l)
	case 3:
		l.press = {}
	}
	return do_action(a) if a != .None else 0
}

@(export = WASM)
tick :: proc "c" (ms: f64) -> i32 {
	context = setup()
	now = u64(max(ms, 0))
	ui.clock(&l, now)
	if ui.press_wait(&l, now) == 0 {
		return do_action(ui.press_long(&l))
	}
	return 0
}

@(export = WASM)
next :: proc "c" (ms: f64) -> i32 {
	context = setup()
	at := u64(max(ms, 0))
	wait := ui.press_wait(&l, at)
	if n := ui.next_frame(&l); n >= 0 {
		t := max(int((l.vblank + u64(n)) * ui.PAL_VBLANK_MS) - int(at), 1)
		wait = t if wait < 0 else min(wait, t)
	}
	return i32(wait)
}

@(export = WASM)
draw :: proc "c" (ms: f64) -> i32 {
	context = setup()
	if len(px) == 0 {
		return 0
	}
	now = u64(max(ms, 0))
	ui.clock(&l, now)
	ui.draw(&l, px)
	free_all(context.temp_allocator)
	if l.view.everything {
		changed[0] = {0, 0, i32(l.layout.w), i32(l.layout.h)}
		show(0, 0, l.layout.w, l.layout.h)
		return 1
	}
	n := 0
	for r in l.view.damage[:l.view.damages] {
		if r.w > 0 && r.h > 0 {
			changed[n] = {i32(r.x), i32(r.y), i32(r.w), i32(r.h)}
			n += 1
			show(r.x, r.y, r.w, r.h)
		}
	}
	return i32(n)
}

// Put a part of the picture in the order a canvas has: red, green, blue, 255.
@(private = "file")
show :: proc(x, y, w, h: int) #no_bounds_check {
	for r in y ..< y + h {
		from, to := px[r * l.layout.w + x:][:w], rgba[r * l.layout.w + x:][:w]
		for c, i in from {
			to[i] = 0xff000000 | c >> 16 & 0xff | c & 0xff00 | c << 16 & 0xff0000
		}
	}
}

@(export = WASM)
rects :: proc "c" () -> rawptr {
	return &changed
}

@(export = WASM)
pixels :: proc "c" () -> rawptr {
	return raw_data(rgba)
}

@(export = WASM)
get :: proc "c" (what: i32) -> i32 {
	switch what {
	case 0:
		return i32(l.game)
	case 1:
		return i32(l.games[l.game].disc) if l.game < len(l.games) else 0
	case 2:
		return 1 if l.insert || len(l.games) == 0 else 0
	case 3:
		return i32(l.row)
	case 4:
		return i32(l.turn)
	case 5:
		return i32(l.scope)
	case 6:
		return 1 if l.popup != .None || l.screen != .List else 0
	}
	return 0
}
