// The launcher without a platform: its state and steps here, where a pointer
// falls in pointer.odin, its picture in draw.odin, and what it is drawn with in
// paint.odin, letters.odin, prompts.odin and icon.odin. A host (package play's
// window, or a web page through launcher/wasm) gives it the games, the time and
// each key, pointer and button; step applies one and says what the host must do
// next. What it looks like and says is docs/look.md; the module a page runs is
// docs/launcher-module.md.
//
// Nothing here may reach a file, a clock, a thread or a window, or import a
// package that does, and every picture must come out the same on every
// processor: no sine or cosine but angle.odin's.
//
// Two screens: the library, a memory card's grid with one item per game
// (the arrows move in two dimensions, Prev_Disc/Next_Disc pick a set's disc)
// showing its save icon or its case, the last item a blank disc to insert one,
// with the chosen game's title and what is known of it above it; and the
// settings, a list of rows, of the selected disc or of all discs (Scope).
package launcher

import "base:runtime"

Screen :: enum {
	List,
	Settings,
}

// Which settings file the settings screen edits.
Scope :: enum {
	Disc, // the selected disc's settings.tsv
	Global, // <data>/settings.tsv, for every disc
}

Action :: enum {
	None,
	Up,
	Down,
	Left,
	Right,
	Page_Up,
	Page_Down,
	Ok, // list: run the disc; settings: the next choice
	Launch, // run the disc from either screen
	Add, // add a disc through the file picker
	Back,
	Menu, // list: the disc's settings; settings: the other scope
	Remove, // list: take a missing disc out of the library; settings: clear
	Export, // list: export the disc to a repository of its own
	Prev_Disc, // list: a set's disc before the chosen one, round
	Next_Disc, // list: a set's disc after the chosen one, round
	Actions, // the action list (Popup), Options in the foot
	Saves, // list: what is on the disc's memory cards (Popup)
	Scroll_Up, // list: a finger drags the grid a row
	Scroll_Down,
	Quit,
}

// What is open over the screen: nothing, the action list (Options, or a long
// press), the question Remove asks first, or what is on the memory cards.
// While one is open, every action but Quit goes to it
// (popup_step): Up/Down move, Ok picks, Back closes.
Popup :: enum {
	None,
	Actions,
	Confirm,
	Saves,
}

// An action list's row; each picks an action step already does.
Popup_Item :: enum {
	Settings, // list: Menu
	All_Settings, // list: Menu, then Menu again for the all discs scope
	Export, // list: Export
	Remove, // list: Confirm first, when Remove would remove
	Clear, // settings: Remove
	Scope, // settings: Menu
	Library, // settings: Back
	Keep, // Confirm: close
	Remove_Yes, // Confirm: Remove
	Insert, // Add
	Close,
}

// The list's action list has only what can be done with the chosen disc
// (popup_items).
POPUP_SETTINGS := [?]Popup_Item{.Clear, .Scope, .Library}
// Keep first: the row a key's Ok picks at once removes nothing.
POPUP_CONFIRM := [?]Popup_Item{.Keep, .Remove_Yes}

@(private = "file")
POPUP_LABELS := [Popup_Item]string {
	.Settings     = "Settings",
	.All_Settings = "Settings for all discs",
	.Export       = "Export",
	.Remove       = "Remove this disc",
	.Clear        = "Clear this setting",
	.Scope        = "", // popup_label: the other scope
	.Library      = "Back to the library",
	.Keep         = "Keep",
	.Remove_Yes   = "Remove",
	.Insert       = "Insert a disc",
	.Close        = "Back",
}

// What the host does after a step.
Command :: enum u8 {
	None,
	Quit,
	Launch, // run the selected disc
	Add, // open the file picker
	Export, // export the selected disc
	Remove, // take the selected disc out of the library, and give the games again
	Select, // another disc is chosen: the host may load what it needs of it
	Settings, // the settings opened, or changed scope: give rows
	Change, // step setting `row` by `turn`, and give rows again
	Clear, // take setting `row` out of its scope, and give rows again
	Saves, // give card_lines
}

// Where things go on a w x h picture, in pixels; docs/look.md has the sizes in
// points.
Layout :: struct {
	w, h:      int,
	u:         f32, // pixels in a point
	narrow:    bool, // a phone held upright: 3 columns
	large:     bool, // the larger letters: every desktop window
	// Letter sizes.
	body:      f32,
	small:     f32,
	title:     f32,
	foot:      f32,
	caption:   f32,
	heading:   f32,
	line:      int, // a line of small text's height
	margin:    int, // at the sides
	top:       int,
	wide_w:    int, // the width inside the margins
	list_y:    int, // the grid's top
	footer_y:  int, // the foot's buttons' top
	foot_h:    int,
	block:     int, // a grid item's side
	pitch:     int, // from one grid cell's left to the next's
	row_pitch: int, // from one grid row's top to the next's
	grid_x:    int, // the first item's left, the item centred in its cell
	cols:      int,
	grid_rows: int, // grid rows that fit
	set:       Rect, // the settings screen's panel
	set_y:     int, // its first row
	row_h:     int, // a settings row's height
	rows:      int, // settings rows that fit
}

// The grid's items in a row, on a window and on a phone held upright.
GRID_COLS :: 5
GRID_COLS_NARROW :: 3

// The points of a window (docs/look.md): a picture this size has a pixel a
// point, and a smaller one never fewer than LAYOUT_LEAST.
LAYOUT_LEAST :: 0.6

// The window is never made smaller.
LAYOUT_W :: 480
LAYOUT_H :: 360

// What a host can do. An item it cannot is left out.
Can :: enum {
	Pick, // choose a disc image with a file picker
	Settings,
	All_Settings, // settings for every disc
	Export,
}

// The device in use, which sets the buttons shown.
Device :: enum u8 {
	Keyboard,
	PlayStation,
	Xbox,
	Nintendo,
	Touch, // a finger: a PlayStation pad's shapes
}

// One list row: the title shown, its system (ps1 or ps2), the first disc's
// serial, the discs of the set as indices in disc order, and the one chosen to
// start (disc 1 until the player picks another).
Game :: struct {
	title:  string,
	system: string,
	serial: string,
	discs:  []int,
	disc:   int,
}

// What is shown of a disc.
Disc :: struct {
	serial:    string,
	check:     string, // how far a check of the game got, "" for nothing to say
	missing:   bool,
	removable: bool,
}

// A row of the settings screen: what it is called, the value that holds, where
// that comes from ("" for the default), and whether it is not to be changed.
Setting_Row :: struct {
	label, value, from: string,
	locked:             bool,
}

State :: struct {
	// The host's: what it can do, what there is, and a game's cover, w x h of
	// red, green, blue in temp memory.
	can:        bit_set[Can],
	device:     Device,
	games:      []Game, // the list's rows
	about:      []Disc, // the discs the games' indices are into
	icons:      []Save_Icon, // each game's save icon (icon.odin), over games
	rows:       []Setting_Row, // the settings screen's, of the disc or scope chosen
	card_lines: []string, // the Saves popup's
	cover:      proc(host: rawptr, game: int) -> (w, h: int, rgb: []u8),
	host:       rawptr,
	game:       int, // the selected row of games
	sel:        int, // the selected game's chosen disc, its index in about
	top:        int, // the list's first row shown
	screen:     Screen,
	popup:      Popup, // open over the screen
	popup_row:  int, // the popup's selected row, in popup_items
	row:        int, // the settings screen's selected row
	row_top:    int, // the settings screen's first row shown
	turn:       int, // which way Command.Change goes, -1 or 1
	scope:      Scope, // the settings screen's file
	insert:     bool, // the blank disc after the last game is selected, not the game
	vblank:     u64, // the time, in PAL vblanks: the host's clock, for PS1 icon frames
	turn_from:  u64, // when the selected item began to turn
	rest:       bool, // nobody has touched anything for a while: it stands still
	input_at:   u64, // when something last was, ms
	press:      Press, // a finger or the mouse (pointer.odin)
	toast:      string, // shown until the next action, in toast_buf
	toast_buf:  [256]u8,
	toast_bad:  bool, // it says something went wrong
	popup_buf:  [8]Popup_Item,
	layout:     Layout,
	dpi:        f32, // the display's, 0 on a desktop
	view:       View, // the picture kept between frames (draw.odin)
	// The icons' drawings and cases, made for the layout's block size: let
	// go when that changes, or the library is loaded again.
	icon_arena: runtime.Arena,
}

// Let go of what l made. The host's own it lets go of itself.
destroy :: proc(l: ^State) {
	runtime.arena_destroy(&l.icon_arena)
	view_destroy(&l.view)
	l^ = {}
}

// The host put other games in l: nothing drawn of the old ones is right.
renew :: proc(l: ^State) {
	free_all(runtime.arena_allocator(&l.icon_arena))
	l.view.age += 1
}

// Give the settings screen its rows; they stay the host's.
set_rows :: proc(l: ^State, rows: []Setting_Row) {
	l.rows = rows
	l.row = clamp(l.row, 0, max(len(rows) - 1, 0))
	if l.layout.w > 0 {
		resize(l, l.layout.w, l.layout.h, l.dpi) // as many rows as there are
	}
}

// Point the row and the chosen disc at disc i. False when no game holds it.
pick :: proc(l: ^State, i: int) -> bool {
	for &g, r in l.games {
		for k, at in g.discs {
			if k == i {
				l.game, g.disc, l.sel, l.insert = r, at, k, false
				l.turn_from = l.vblank
				return true
			}
		}
	}
	return false
}

// Whether the blank disc is what the foot's buttons are for: selected, or alone.
inserting :: proc(l: ^State) -> bool {
	return l.insert || len(l.games) == 0
}

// The pixels in a point of a w x h picture: a phone's by its display's dpi, so
// that letters and buttons have the same size on every one (at least 320
// points across); a window's by its size.
point :: proc(w, h: int, dpi: f32) -> f32 {
	if dpi > 0 {
		return max(min(dpi / 160, f32(min(w, h)) / 320), 0.5)
	}
	return max(min(f32(w) / 1366, f32(h) / 768), LAYOUT_LEAST)
}

// Set the picture size the launcher draws, at the display's dpi (0: a desktop,
// where the picture's size alone sets the points).
resize :: proc(l: ^State, w, h: int, dpi: f32 = 0) {
	lo: Layout
	u := point(w, h, dpi)
	lo.w, lo.h, lo.u, l.dpi = w, h, u, dpi
	wp, hp := f32(w) / u, f32(h) / u // in points
	px :: proc(u, v: f32) -> int {return int(v * u + 0.5)}
	lo.narrow = wp < 600
	lo.large = !lo.narrow && hp >= 560
	low := hp < 480 // a phone on its side
	margin, top, bottom: f32 = 22, 22, 22
	if lo.large {
		margin, top, bottom = 56, 34, 34
		lo.body, lo.small, lo.title, lo.foot, lo.caption, lo.heading = 20, 20, 38, 22, 18, 26
	} else {
		lo.body, lo.small, lo.title, lo.foot, lo.caption, lo.heading = 17, 14, 24, 18, 14, 22
		if low {
			top, bottom = 10, 6
		}
	}
	// The header: the title's 2 lines and the details under them, on a narrow
	// picture 2 lines too.
	header := top + 2 * lo.title * 1.15 + lo.small * 1.35 * (2 if lo.narrow else 1)
	list := header + (8 if low else 14)
	foot := hp - bottom - 48
	for v in ([?]^f32{&lo.body, &lo.small, &lo.title, &lo.foot, &lo.caption, &lo.heading}) {
		v^ *= u
	}
	lo.line = int(lo.small * 1.35 + 0.5)
	lo.margin, lo.top = px(u, margin), px(u, top)
	lo.wide_w = max(w - 2 * lo.margin, 1)
	lo.list_y, lo.footer_y, lo.foot_h = px(u, list), px(u, foot), px(u, 48)

	// The grid. A case point is `k` points; a cell is 4/3 of 100 of them high.
	lo.cols = GRID_COLS_NARROW if lo.narrow else GRID_COLS
	pitch := (wp - 20) / f32(lo.cols) if lo.narrow else min((wp - 2 * margin) / f32(lo.cols), 192 if lo.large else 170)
	CELL :: f32(400) / 3
	base, gap: f32 = 1, 12
	if lo.large {
		base, gap = 1.5, 32
	}
	base = min(base, pitch / CASE_BLOCK)
	k := base
	room := foot - 10 - list + gap
	rows := max(int(room / (CELL * k + gap)), 1)
	want := (len(l.games) + lo.cols) / lo.cols // the blank disc counted
	if lo.large {
		want = min(want, 3)
	}
	// Smaller cases show more rows of a library that needs them.
	for rows < want {
		less := (room / f32(rows + 1) - gap) / CELL
		if less < 0.68 * base {
			break
		}
		k, rows = min(k, less), rows + 1
	}
	k = max(min(k, (foot - 10 - list) / CELL), 0.25)
	lo.grid_rows = rows
	lo.block = max(px(u, CASE_BLOCK * k), 8)
	lo.pitch = max(px(u, pitch), 1)
	lo.row_pitch = px(u, CELL * k + gap)
	lo.grid_x = (w - lo.cols * lo.pitch) / 2 + (lo.pitch - lo.block) / 2

	// The settings: a panel with a heading and the game under it, then rows.
	lo.row_h = px(u, 48)
	head := px(u, 18) + int(lo.heading * 1.25 + lo.small * 1.6)
	most := lo.footer_y - px(u, 10) - lo.top
	lo.rows = max((most - head - px(u, 18)) / lo.row_h, 1)
	n := min(lo.rows, max(len(l.rows), 1))
	lo.set.w = min(px(u, 640), w - 2 * px(u, 22))
	lo.set.h = head + n * lo.row_h + px(u, 18)
	lo.set.x, lo.set.y = (w - lo.set.w) / 2, lo.top + (most - lo.set.h) / 2
	lo.set_y = lo.set.y + head

	if lo.block != l.layout.block {
		// Each icon is drawn again at the new size, each case made again.
		free_all(runtime.arena_allocator(&l.icon_arena))
		for &icon in l.icons {
			icon_forget(&icon)
		}
	}
	l.layout = lo
	keep_visible(l)
}

// Apply action a.
step :: proc(l: ^State, a: Action) -> Command {
	if a == .None {
		return .None
	}
	l.toast, l.toast_bad = "", false
	if a == .Quit {
		return .Quit
	}
	if l.popup != .None {
		return popup_step(l, a)
	}
	if a == .Add {
		return .Add
	}
	if a == .Scroll_Up || a == .Scroll_Down {
		return scroll(l, -1 if a == .Scroll_Up else 1)
	}
	if l.screen == .List && inserting(l) {
		#partial switch a {
		case .Ok, .Launch:
			if .Pick in l.can {
				return .Add
			}
			say(l, INSERT_HOW)
			return .None
		case .Menu, .Remove, .Export, .Prev_Disc, .Next_Disc, .Actions, .Saves:
			return .None
		}
	}
	if len(l.about) == 0 {
		return .None
	}
	if a == .Actions {
		l.popup, l.popup_row = .Actions, 0
		return .None
	}
	d := &l.about[l.sel]
	if a == .Saves && l.screen == .List {
		l.popup, l.popup_row = .Saves, 0
		l.card_lines = nil
		return .Saves
	}
	if a == .Launch || (a == .Ok && l.screen == .List) {
		if d.missing {
			say(l, MISSING_TEXT, true)
			return .None
		}
		return .Launch
	}
	switch l.screen {
	case .List:
		move := 0
		cols := max(l.layout.cols, 1)
		#partial switch a {
		case .Up:
			move = -cols
		case .Down:
			move = cols
		case .Left:
			move = -1
		case .Right:
			move = 1
		case .Page_Up:
			move = -cols * max(l.layout.grid_rows, 1)
		case .Page_Down:
			move = cols * max(l.layout.grid_rows, 1)
		case .Prev_Disc, .Next_Disc:
			g := &l.games[l.game]
			if n := len(g.discs); n > 1 {
				g.disc = (g.disc + (1 if a == .Next_Disc else n - 1)) % n
				l.sel = g.discs[g.disc]
				keep_visible(l)
				return .Select
			}
		case .Menu:
			if d.missing {
				say(l, MISSING_TEXT, true)
			} else if .Settings in l.can {
				l.screen, l.row, l.row_top, l.scope = .Settings, 0, 0, .Disc
				return .Settings
			}
		case .Remove:
			if d.removable {
				return .Remove
			}
			say(l, "Only a missing disc can be removed.")
		case .Export:
			if d.missing {
				say(l, MISSING_TEXT, true)
			} else if .Export in l.can {
				return .Export
			}
		}
		if move != 0 {
			return move_by(l, move)
		}
	case .Settings:
		n := len(l.rows)
		if n == 0 && a != .Back && a != .Menu {
			return .None // none given
		}
		cmd := Command.None
		#partial switch a {
		case .Up:
			l.row = (l.row + n - 1) % n
		case .Down:
			l.row = (l.row + 1) % n
		case .Page_Up:
			l.row = max(l.row - l.layout.rows, 0)
		case .Page_Down:
			l.row = min(l.row + l.layout.rows, n - 1)
		case .Left:
			cmd, l.turn = .Change, -1
		case .Right, .Ok:
			cmd, l.turn = .Change, 1
		case .Remove:
			cmd = .Clear
		case .Menu:
			if .All_Settings in l.can {
				l.scope = .Global if l.scope == .Disc else .Disc
				l.row, l.row_top = 0, 0
				cmd = .Settings
			}
		case .Back:
			l.screen = .List
		}
		keep_visible(l)
		return cmd
	}
	return .None
}

// Move the selection by move items: Left and Right one, Up and Down a row, a
// page the rows that show. The blank disc is the item after the last game, for a
// step that lands on it; a longer one stops at the last game.
@(private = "file")
move_by :: proc(l: ^State, move: int) -> Command {
	n := len(l.games)
	at := n if inserting(l) else l.game
	to := at + move
	was := l.insert
	if n == 0 {
		return .None
	}
	l.insert = to == n || (at == n && to > n)
	if l.insert != was {
		l.turn_from = l.vblank
	}
	return go(l, n - 1 if l.insert else to)
}

// Move the grid by rows under a finger, the selection with it when it would
// leave the picture.
@(private = "file")
scroll :: proc(l: ^State, rows: int) -> Command {
	cols, shown := max(l.layout.cols, 1), max(l.layout.grid_rows, 1)
	last := max(grid_lines(l) - shown, 0)
	if l.screen != .List || l.popup != .None {
		return .None
	}
	l.top = clamp(l.top + rows, 0, last)
	at := len(l.games) if inserting(l) else l.game
	to := clamp(at / cols, l.top, l.top + shown - 1) * cols + at % cols
	if to != at {
		return move_by(l, clamp(to, 0, len(l.games)) - at)
	}
	return .None
}

// The grid's rows, the blank disc's included.
grid_lines :: proc(l: ^State) -> int {
	cols := max(l.layout.cols, 1)
	return len(l.games) / cols + 1
}

// What a controller's Y and X do (a PlayStation pad's triangle and square):
// on the list Options and Saves; on the settings screen clear, and the other
// scope.
pad_y :: proc(l: ^State) -> Action {
	return .Actions if l.screen == .List else .Remove
}

pad_x :: proc(l: ^State) -> Action {
	return .Saves if l.screen == .List else .Menu
}

// The open popup's rows, none when no popup is open.
popup_items :: proc(l: ^State) -> []Popup_Item {
	switch l.popup {
	case .None:
		return nil
	case .Actions:
		if l.screen == .Settings {
			return POPUP_SETTINGS[:]
		}
	case .Confirm:
		return POPUP_CONFIRM[:]
	case .Saves:
		l.popup_buf[0] = .Close
		return l.popup_buf[:1]
	}
	// The chosen disc's: a missing one can only go.
	n := 0
	put :: proc(l: ^State, n: ^int, i: Popup_Item) {
		l.popup_buf[n^] = i
		n^ += 1
	}
	if len(l.about) > 0 {
		d := l.about[l.sel]
		if !d.missing {
			if .Settings in l.can {
				put(l, &n, .Settings)
			}
			if .All_Settings in l.can {
				put(l, &n, .All_Settings)
			}
			if .Export in l.can {
				put(l, &n, .Export)
			}
		}
		if d.removable {
			put(l, &n, .Remove)
		}
	}
	if .Pick in l.can {
		put(l, &n, .Insert)
	}
	put(l, &n, .Close)
	return l.popup_buf[:n]
}

// Apply action a to the open popup.
@(private = "file")
popup_step :: proc(l: ^State, a: Action) -> Command {
	items := popup_items(l)
	assert(len(items) > 0, "an open popup has rows")
	#partial switch a {
	case .Up:
		l.popup_row = (l.popup_row + len(items) - 1) % len(items)
	case .Down:
		l.popup_row = (l.popup_row + 1) % len(items)
	case .Back:
		l.popup = .None
	case .Ok:
		item := items[clamp(l.popup_row, 0, len(items) - 1)]
		l.popup = .None
		return popup_pick(l, item)
	}
	return .None
}

// Do what row item picks, the popup closed: the action step does
// for its keys, but Remove, which asks first when it would remove.
@(private = "file")
popup_pick :: proc(l: ^State, item: Popup_Item) -> Command {
	switch item {
	case .Settings:
		return step(l, .Menu)
	case .All_Settings:
		// A missing disc's Menu toasts and stays on the list.
		cmd := step(l, .Menu)
		if l.screen == .Settings {
			cmd = step(l, .Menu)
		}
		return cmd
	case .Export:
		return step(l, .Export)
	case .Remove:
		if len(l.about) > 0 && l.about[l.sel].removable {
			l.popup, l.popup_row = .Confirm, 0
			return .None
		}
		return step(l, .Remove) // its toast says why not
	case .Clear, .Remove_Yes:
		return step(l, .Remove)
	case .Scope:
		return step(l, .Menu)
	case .Library:
		return step(l, .Back)
	case .Insert:
		return .Add
	case .Keep, .Close:
	}
	return .None
}

// Row item's text.
popup_label :: proc(l: ^State, item: Popup_Item) -> string {
	if item == .Scope {
		return "Settings for all discs" if l.scope == .Disc else "Settings for this disc"
	}
	return POPUP_LABELS[item]
}

// The popup's words over its rows: a heading, the game or what else it is for,
// and lines of text, in temp memory.
popup_words :: proc(l: ^State) -> (heading, of: string, lines: []string) {
	if len(l.games) == 0 {
		return
	}
	of = l.games[l.game].title
	switch l.popup {
	case .None:
	case .Actions:
		heading = "Options"
		if l.screen == .Settings && l.row < len(l.rows) {
			heading, of = l.rows[l.row].label, "All discs" if l.scope == .Global else of
		}
	case .Confirm:
		heading = "Remove this disc?"
		lines = make([]string, 1, context.temp_allocator)
		lines[0] = "Its saves are kept." if l.about[l.sel].missing else "The disc image and the saves are kept."
	case .Saves:
		heading = "Saves"
		lines = l.card_lines
	}
	return
}

// Show message t until the next action, cut to fit toast_buf.
say :: proc(l: ^State, t: string, bad := false) {
	n := copy(l.toast_buf[:], t)
	// Not inside a character's bytes.
	for n < len(t) && n > 0 && t[n] & 0xc0 == 0x80 {
		n -= 1
	}
	l.toast, l.toast_bad = string(l.toast_buf[:n]), bad
}

// Select list row i, kept within the list, with the disc its game has
// chosen.
select_row :: proc(l: ^State, row: int) -> Command {
	if l.insert {
		l.insert, l.turn_from = false, l.vblank
	}
	return go(l, row)
}

@(private = "file")
go :: proc(l: ^State, row: int) -> (cmd: Command) {
	i := clamp(row, 0, max(len(l.games) - 1, 0))
	if i != l.game && i < len(l.games) {
		l.game, l.turn_from = i, l.vblank
		l.sel = l.games[i].discs[l.games[i].disc]
		cmd = .Select
	}
	keep_visible(l)
	return
}

// The settings row at picture point (x, y), or -1; -1 on the list screen.
row_at :: proc(l: ^State, x, y: int) -> int {
	lo := l.layout
	if l.screen != .Settings || x < lo.set.x || x >= lo.set.x + lo.set.w || y < lo.set_y {
		return -1
	}
	r := (y - lo.set_y) / lo.row_h
	if r >= lo.rows {
		return -1
	}
	return l.row_top + r if l.row_top + r < len(l.rows) else -1
}

// The game whose grid block holds picture point (x, y) on the list screen,
// or -1: on the settings screen, between blocks, or past the last game.
block_at :: proc(l: ^State, x, y: int) -> int {
	i := grid_at(l, x, y)
	return i if i < len(l.games) else -1
}

// Whether picture point (x, y) is on the blank disc.
insert_at :: proc(l: ^State, x, y: int) -> bool {
	return grid_at(l, x, y) == len(l.games)
}

@(private = "file")
grid_at :: proc(l: ^State, x, y: int) -> int {
	lo := l.layout
	if l.screen != .List || lo.pitch <= 0 || lo.row_pitch <= 0 || x < lo.grid_x || y < lo.list_y {
		return -1
	}
	c, r := (x - lo.grid_x) / lo.pitch, (y - lo.list_y) / lo.row_pitch
	if c >= lo.cols || r >= lo.grid_rows || (x - lo.grid_x) % lo.pitch >= lo.block || (y - lo.list_y) % lo.row_pitch >= lo.block {
		return -1
	}
	return (l.top + r) * lo.cols + c
}

// The top left of grid item i's block, which shows.
grid_cell :: proc(l: ^State, i: int) -> (x, y: int) {
	lo := l.layout
	return lo.grid_x + i % lo.cols * lo.pitch, lo.list_y + (i / lo.cols - l.top) * lo.row_pitch
}

// Whether item i moves: the selected one turns, a PS1 icon plays its frames.
moves :: proc(l: ^State, i: int) -> bool {
	if i >= len(l.icons) || l.icons[i].kind == .None || l.rest {
		return false
	}
	if i == l.game && !l.insert {
		return true
	}
	return icon_pace(l.icons[i].frames) > 0 && l.icons[i].kind == .PS1
}

// PAL vblanks from l.vblank until a PS1 icon on the grid shows its next
// frame or the selected PS2 icon its next spin step, -1 when none animates:
// the host draws again then.
next_frame :: proc(l: ^State) -> int {
	lo := l.layout
	// Under a popup the grid stands still.
	if l.screen != .List || l.popup != .None {
		return -1
	}
	first := l.top * lo.cols
	next := -1
	for i in first ..< min(first + lo.cols * lo.grid_rows, len(l.icons)) {
		per := icon_pace(l.icons[i].frames) if l.icons[i].kind == .PS1 else 0
		if l.rest {
			break
		}
		if l.icons[i].kind != .None && i == l.game && !l.insert {
			// Every frame pace is a multiple of the spin's.
			per = SPIN_VBLANKS
		}
		if per > 0 {
			n := int(per - l.vblank % per)
			next = n if next < 0 else min(next, n)
		}
	}
	return next
}

// Make game i's case for the layout's block size, in the icon arena: its kept
// cover on the front, its own shape about the system's, or with none a card
// standing in for it (draw_card). A PS1 case's front has the black strip of its
// hinge down its left.
case_make :: proc(l: ^State, i: int) {
	lo := l.layout
	g := l.games[i]
	icon := &l.icons[i]
	ps2_disc := g.system == "ps2"
	box := Case_Box {
		size  = CASE_PS2 if ps2_disc else CASE_PS1,
		left  = {u32(Color.Side_PS2), u32(Color.Side_PS2_Low)} if ps2_disc else {u32(Color.Hinge), u32(Color.Hinge)},
		right = {u32(Color.Side_PS2), u32(Color.Side_PS2_Low)} if ps2_disc else {u32(Color.Side_PS1), u32(Color.Side_PS1)},
		top   = u32(Color.Band_PS2 if ps2_disc else Color.Strip_PS1),
	}
	k := f32(lo.block) / CASE_BLOCK
	strip := 0 if ps2_disc else int(12 * k + 0.5)
	cw, ch: int
	rgb: []u8
	if icon.cover && l.cover != nil {
		cw, ch, rgb = l.cover(l.host, i)
		if rgb != nil && ps2_disc {
			// The cover's own shape, as tall as a case.
			box.size.x = clamp(box.size.y * f32(cw) / f32(ch), 60, 104)
		}
	}
	fw, fh := max(int(box.size.x * k + 0.5), 2), max(int(box.size.y * k + 0.5), 2)
	front := make([]u32, fw * fh, context.temp_allocator)
	cv := Canvas{front, fw, fh}
	if rgb != nil {
		pic := cover_fit(rgb, cw, ch, fw - strip, fh, context.temp_allocator)
		for y in 0 ..< fh {
			copy(front[y * fw + strip:][:fw - strip], pic[y * (fw - strip):][:fw - strip])
		}
	} else {
		draw_card(cv, g.title, ps2_disc, k)
	}
	paint_fill(cv, {0, 0, strip, fh}, .Strip_PS1)
	draw_case_edge(cv, k)
	icon.model = case_model(box, front, fw, fh, runtime.arena_allocator(&l.icon_arena))
}

// Scroll the list and the settings rows so each one's selected row shows.
@(private = "file")
keep_visible :: proc(l: ^State) {
	rows := max(l.layout.rows, 1)
	// l.top counts grid rows.
	cols, grid := max(l.layout.cols, 1), max(l.layout.grid_rows, 1)
	at := (len(l.games) if l.insert else l.game) / cols
	l.top = clamp(l.top, max(at - grid + 1, 0), at)
	l.top = clamp(l.top, 0, max(grid_lines(l) - grid, 0))
	l.row_top = clamp(l.row_top, max(l.row - rows + 1, 0), l.row)
	l.row_top = clamp(l.row_top, 0, max(len(l.rows) - rows, 0))
}

// What to do with the blank disc on a desktop, which has no file picker here.
INSERT_HOW :: "Drop a disc image (.cue, .iso or .bin), or a folder of them, on this window."
@(private = "file")
MISSING_TEXT :: "This disc image is missing. Options can remove it from your games."
