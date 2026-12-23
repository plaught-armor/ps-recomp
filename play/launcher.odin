#+build !wasi
// The launcher's state and where things are, apart from its picture
// (launcher_draw.odin) and the window (launcher_window.odin), so tests drive it
// with no display. What it looks like and says is docs/look.md. Every input source maps to an Action;
// launcher_step applies one and says what the window must do next.
//
// Two screens: the library, a memory card's grid with one item per game
// (games.odin; the arrows move in two dimensions, Prev_Disc/Next_Disc pick a
// set's disc) showing its save icon or its case (save_icon.odin), the last item
// a blank disc to insert one, with the chosen game's title and compatibility
// result above it; and the settings, a list of rows, of the selected disc or
// of all discs (Scope). A setting changed or cleared
// is saved to that scope's settings.tsv at once, and only as a value the
// runtime reads (PS1_CHOICES, PS2_CHOICES, GLOBAL_CHOICES); the run started
// reads it there itself (settings_apply), so the launcher never puts a
// setting in its environment. Each row says where its value comes from; a
// setting the environment sets is shown locked and cannot be changed.
//
// Export writes the selected disc's repository (export.odin) under
// <home>/ps-recomp-ports and shows where.
package play

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"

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
	Add, // Android: add a disc through the system picker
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
// (launcher_popup_step): Up/Down move, Ok picks, Back closes.
Popup :: enum {
	None,
	Actions,
	Confirm,
	Saves,
}

// An action list's row; each picks an action launcher_step already does.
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
	Insert, // Android: Add
	Close,
}

// The list's action list has only what can be done with the chosen disc
// (launcher_popup_items).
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

// What the window does after a step.
Command :: enum {
	None,
	Launch, // run the selected disc
	Add, // Android: open the system picker (launcher_window.odin)
	Export, // export the selected disc (launcher_export)
	Quit,
}

// A setting the settings screen offers: its name there, the values it may
// write ("" leaves it unset, for the runtime's default) and what each is
// called.
Setting_Choice :: struct {
	setting: core.Setting,
	label:   string,
	values:  []string,
	names:   []string,
}

@(rodata)
PS1_CHOICES := [?]Setting_Choice {
	{.Gpu, "Renderer", {"", "vk", "sw"}, {"default", "Vulkan", "software"}},
	{.Native, "Code", {"", "0"}, {"default (native)", "interpreted"}},
}

@(rodata)
PS2_CHOICES := [?]Setting_Choice {
	{.Sw, "Renderer", {"", "1"}, {"default (Vulkan)", "software"}},
	{.Scale, "Scale (Vulkan)", {"", "1", "2", "3", "4", "5", "6", "7", "8"}, {"default", "1x", "2x", "3x", "4x", "5x", "6x", "7x", "8x"}},
	{.Irx, "IOP modules", {"", "0"}, {"default (run)", "HLE"}},
	{.Native, "Code", {"", "0"}, {"default (native)", "interpreted"}},
}

// The settings of every disc: each system's, each named for its system.
@(rodata)
GLOBAL_CHOICES := [?]Setting_Choice {
	{.Gpu, "PS1 renderer", {"", "vk", "sw"}, {"default", "Vulkan", "software"}},
	{.Sw, "PS2 renderer", {"", "1"}, {"default (Vulkan)", "software"}},
	{.Scale, "PS2 scale", {"", "1", "2", "3", "4", "5", "6", "7", "8"}, {"default", "1x", "2x", "3x", "4x", "5x", "6x", "7x", "8x"}},
	{.Irx, "PS2 IOP modules", {"", "0"}, {"default (run)", "HLE"}},
	{.Native, "Code", {"", "0"}, {"default (native)", "interpreted"}},
	{.Covers, "Download covers", {"", "0"}, {"default (on)", "off"}},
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

// What the paths of one drop did, from its first path to its last: the
// discs new to the library, those already there, the files skipped as not
// disc images, whether the library could not be written, and the first new
// disc's index in the library (-1 before one).
Drop_Tally :: struct {
	added, already, skipped: int,
	failed:                  bool,
	first:                   int,
}

// Why the documents (document.odin) left out of library.tsv are to be let
// go: the activity drops their documents.tsv rows and URI grants, and
// their copies, asking first for a disc the player removed
// (launcher_window.odin's ANDROID_FORGET).
Forget :: enum {
	None,
	Superseded, // an add replaced a row, as a copy replaces its source
	Removed, // the player removed a disc
}

Launcher :: struct {
	discs:      [dynamic]Library_Disc,
	forget:     Forget, // set by an add or a remove, until the window passes it on
	games:      []Game, // the list's rows (games.odin), over discs
	game:       int, // the selected row of games
	sel:        int, // the selected game's chosen disc, its index in discs
	top:        int, // the list's first row shown
	screen:     Screen,
	popup:      Popup, // open over the screen
	popup_row:  int, // the popup's selected row, in launcher_popup_items
	row:        int, // the settings screen's selected row
	row_top:    int, // the settings screen's first row shown
	drop:       Drop_Tally, // the drop under way, or the last one
	dropping:   bool, // between launcher_drop_begin and launcher_drop_end
	scope:      Scope, // the settings screen's file
	settings:   core.Settings, // the selected disc's settings.tsv
	global:     core.Settings, // <data>/settings.tsv
	cover_seen: int, // covers_got when the covers were last looked for
	icons:      []Save_Icon, // each game's save icon (save_icon.odin), over games
	insert:     bool, // the blank disc after the last game is selected, not the game
	vblank:     u64, // the time, in PAL vblanks: the window's clock, for PS1 icon frames
	turn_from:  u64, // when the selected item began to turn
	rest:       bool, // nobody has touched anything for a while: it stands still
	toast:      string, // shown until the next action, in toast_buf
	toast_buf:  [256]u8,
	toast_bad:  bool, // it says something went wrong
	popup_buf:  [8]Popup_Item,
	card_lines: [4]string, // the Saves popup's, in sel_arena
	layout:     Layout,
	dpi:        f32, // the display's, 0 on a desktop
	view:       View, // the picture kept between frames (launcher_draw.odin)
	// The library's strings; the selected disc's settings.
	lib_arena:  virtual.Arena,
	sel_arena:  virtual.Arena,
	// The icons' drawings and cases, made for the layout's block size: let
	// go when that changes, or the library is loaded again.
	icon_arena: virtual.Arena,
}

// Load the library into l. False, after a message, without a data directory
// or when library.tsv cannot be written.
launcher_init :: proc(l: ^Launcher) -> bool {
	return launcher_reload(l, "")
}

launcher_destroy :: proc(l: ^Launcher) {
	// A fetch under way is left to end with the program, never waited on.
	covers_stop()
	virtual.arena_destroy(&l.lib_arena)
	virtual.arena_destroy(&l.sel_arena)
	virtual.arena_destroy(&l.icon_arena)
	view_destroy(&l.view)
	l^ = {}
}

// Load the library again and select the disc at path (spelled any way:
// matched as library.tsv keeps it), else the row selected before, now kept
// within the list. False as launcher_init.
launcher_reload :: proc(l: ^Launcher, path: string) -> bool {
	keep := library_path(path) if path != "" else ""
	free_all(virtual.arena_allocator(&l.lib_arena))
	free_all(virtual.arena_allocator(&l.icon_arena))
	l.discs, l.games, l.icons = {}, {}, {}
	l.view.age += 1
	discs, ok := library_load(virtual.arena_allocator(&l.lib_arena))
	if !ok {
		return false
	}
	l.discs = discs
	l.games = library_games(l.discs[:], virtual.arena_allocator(&l.lib_arena))
	l.icons = make([]Save_Icon, len(l.games), virtual.arena_allocator(&l.lib_arena))
	if data, has_data := core.data_dir(context.temp_allocator); has_data {
		for g, i in l.games {
			l.icons[i] = game_icon(data, g, l.discs[:], virtual.arena_allocator(&l.lib_arena))
		}
		global: core.Settings
		if gpath, gok := core.settings_global_path(context.temp_allocator); gok {
			global = core.settings_load(gpath, context.temp_allocator)
		}
		covers_start(data, l.games, l.discs[:], global, l.icons, l.game)
		l.cover_seen = covers_got()
	}
	l.game = clamp(l.game, 0, max(len(l.games) - 1, 0))
	if len(l.games) > 0 {
		l.sel = l.games[l.game].discs[l.games[l.game].disc]
	}
	for d, i in l.discs {
		if keep != "" && d.info[.Path] == keep {
			launcher_pick(l, i)
		}
	}
	if len(l.discs) == 0 || l.discs[l.sel].missing {
		l.screen = .List
	}
	launcher_select(l)
	if len(l.games) == 0 {
		l.popup = .None
	}
	// How many games there are sets how large they are.
	if l.layout.w > 0 {
		launcher_resize(l, l.layout.w, l.layout.h, l.dpi)
	}
	return true
}

// Whether the blank disc is what the foot's buttons are for: selected, or alone.
launcher_inserting :: proc(l: ^Launcher) -> bool {
	return l.insert || len(l.games) == 0
}

// Select library disc i: its game's row, that disc chosen (an image of
// the same disc id stands for it). Then load its settings.
launcher_select_disc :: proc(l: ^Launcher, i: int) {
	if launcher_pick(l, i) {
		launcher_select(l)
	}
}

// Point the row and the chosen disc at library disc i, without loading
// anything. False when no game holds its disc id.
@(private = "file")
launcher_pick :: proc(l: ^Launcher, i: int) -> bool {
	if i < 0 || i >= len(l.discs) {
		return false
	}
	for &g, r in l.games {
		for k, at in g.discs {
			if l.discs[k].id == l.discs[i].id {
				l.game, g.disc, l.sel, l.insert = r, at, k, false
				l.turn_from = l.vblank
				return true
			}
		}
	}
	return false
}

// The window is never made smaller.
LAYOUT_W :: 480
LAYOUT_H :: 360

// The pixels in a point of a w x h picture: a phone's by its display's dpi, so
// that letters and buttons have the same size on every one (at least 320
// points across); a window's by its size.
launcher_point :: proc(w, h: int, dpi: f32) -> f32 {
	if dpi > 0 {
		return max(min(dpi / 160, f32(min(w, h)) / 320), 0.5)
	}
	return max(min(f32(w) / 1366, f32(h) / 768), LAYOUT_LEAST)
}

// Set the picture size the launcher draws, at the display's dpi (0: a desktop,
// where the picture's size alone sets the points).
launcher_resize :: proc(l: ^Launcher, w, h: int, dpi: f32 = 0) {
	lo: Layout
	u := launcher_point(w, h, dpi)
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
	n := min(lo.rows, max(len(launcher_choices(l)), 1))
	lo.set.w = min(px(u, 640), w - 2 * px(u, 22))
	lo.set.h = head + n * lo.row_h + px(u, 18)
	lo.set.x, lo.set.y = (w - lo.set.w) / 2, lo.top + (most - lo.set.h) / 2
	lo.set_y = lo.set.y + head

	if lo.block != l.layout.block {
		// Each icon is drawn again at the new size, each case made again.
		free_all(virtual.arena_allocator(&l.icon_arena))
		for &icon in l.icons {
			icon_forget(&icon)
		}
	}
	l.layout = lo
	keep_visible(l)
}

// The choices the settings screen offers in its scope.
launcher_choices :: proc(l: ^Launcher) -> []Setting_Choice {
	if len(l.discs) == 0 {
		return nil
	}
	if l.scope == .Global {
		return GLOBAL_CHOICES[:]
	}
	return PS2_CHOICES[:] if l.discs[l.sel].info[.System] == "ps2" else PS1_CHOICES[:]
}

// Apply action a.
launcher_step :: proc(l: ^Launcher, a: Action) -> Command {
	launcher_covers(l)
	if a == .None {
		return .None
	}
	l.toast, l.toast_bad = "", false
	if a == .Quit {
		return .Quit
	}
	if l.popup != .None {
		return launcher_popup_step(l, a)
	}
	if a == .Add {
		return .Add
	}
	if a == .Scroll_Up || a == .Scroll_Down {
		launcher_scroll(l, -1 if a == .Scroll_Up else 1)
		return .None
	}
	if l.screen == .List && launcher_inserting(l) {
		#partial switch a {
		case .Ok, .Launch:
			when ODIN_PLATFORM_SUBTARGET == .Android {
				return .Add
			}
			launcher_toast(l, INSERT_HOW)
			return .None
		case .Menu, .Remove, .Export, .Prev_Disc, .Next_Disc, .Actions, .Saves:
			return .None
		}
	}
	if len(l.discs) == 0 {
		return .None
	}
	if a == .Actions {
		l.popup, l.popup_row = .Actions, 0
		return .None
	}
	d := &l.discs[l.sel]
	if a == .Saves && l.screen == .List {
		l.popup, l.popup_row = .Saves, 0
		launcher_cards(l)
		return .None
	}
	if a == .Launch || (a == .Ok && l.screen == .List) {
		if d.missing {
			launcher_toast(l, MISSING_TEXT, true)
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
				launcher_select(l)
			}
		case .Menu:
			if d.missing {
				launcher_toast(l, MISSING_TEXT, true)
			} else {
				l.screen, l.row, l.row_top, l.scope = .Settings, 0, 0, .Disc
				launcher_resize(l, l.layout.w, l.layout.h, l.dpi)
			}
		case .Remove:
			// A document (document.odin) is the player's to drop: its
			// file is not the app's to delete, and nothing else lets it go.
			document := strings.has_prefix(d.info[.Path], DOCUMENT_SCHEME)
			if !launcher_removable(d^) {
				launcher_toast(l, "Only a missing disc can be removed.")
			} else if !library_remove(d.info[.Path]) || !launcher_reload(l, "") {
				launcher_toast(l, "Cannot write the library (see the terminal).", true)
			} else if document {
				l.forget = .Removed
			}
		case .Export:
			if d.missing {
				launcher_toast(l, MISSING_TEXT, true)
			} else {
				return .Export
			}
		}
		if move != 0 {
			launcher_move(l, move)
		}
	case .Settings:
		n := len(launcher_choices(l))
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
			change_setting(l, -1)
		case .Right, .Ok:
			change_setting(l, 1)
		case .Remove:
			clear_setting(l)
		case .Menu:
			l.scope = .Global if l.scope == .Disc else .Disc
			l.row, l.row_top = 0, 0
			launcher_resize(l, l.layout.w, l.layout.h, l.dpi)
		case .Back:
			l.screen = .List
		}
		keep_visible(l)
	}
	return .None
}

// Move the selection by move items: Left and Right one, Up and Down a row, a
// page the rows that show. The blank disc is the item after the last game, for a
// step that lands on it; a longer one stops at the last game.
@(private = "file")
launcher_move :: proc(l: ^Launcher, move: int) {
	n := len(l.games)
	at := n if launcher_inserting(l) else l.game
	to := at + move
	was := l.insert
	if n == 0 {
		return
	}
	l.insert = to == n || (at == n && to > n)
	if l.insert != was {
		l.turn_from = l.vblank
	}
	launcher_go(l, n - 1 if l.insert else to)
}

// Move the grid by rows under a finger, the selection with it when it would
// leave the picture.
@(private = "file")
launcher_scroll :: proc(l: ^Launcher, rows: int) {
	cols, shown := max(l.layout.cols, 1), max(l.layout.grid_rows, 1)
	last := max(grid_lines(l) - shown, 0)
	if l.screen != .List || l.popup != .None {
		return
	}
	l.top = clamp(l.top + rows, 0, last)
	at := len(l.games) if launcher_inserting(l) else l.game
	to := clamp(at / cols, l.top, l.top + shown - 1) * cols + at % cols
	if to != at {
		launcher_move(l, clamp(to, 0, len(l.games)) - at)
	}
}

// The grid's rows, the blank disc's included.
grid_lines :: proc(l: ^Launcher) -> int {
	cols := max(l.layout.cols, 1)
	return len(l.games) / cols + 1
}

// What the controller's Y and X do (a PlayStation pad's triangle and square):
// on the list Options and Saves; on the settings screen clear, and the other
// scope.
launcher_y :: proc(l: ^Launcher) -> Action {
	return .Actions if l.screen == .List else .Remove
}

launcher_x :: proc(l: ^Launcher) -> Action {
	return .Saves if l.screen == .List else .Menu
}

// Whether the list's Remove takes disc d out of the library: a missing
// disc, or a document (document.odin), the player's to drop.
launcher_removable :: proc(d: Library_Disc) -> bool {
	return d.missing || strings.has_prefix(d.info[.Path], DOCUMENT_SCHEME)
}

// The open popup's rows, none when no popup is open.
launcher_popup_items :: proc(l: ^Launcher) -> []Popup_Item {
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
	put :: proc(l: ^Launcher, n: ^int, i: Popup_Item) {
		l.popup_buf[n^] = i
		n^ += 1
	}
	if len(l.discs) > 0 {
		d := l.discs[l.sel]
		if !d.missing {
			put(l, &n, .Settings)
			put(l, &n, .All_Settings)
			put(l, &n, .Export)
		}
		if launcher_removable(d) {
			put(l, &n, .Remove)
		}
	}
	when ODIN_PLATFORM_SUBTARGET == .Android {
		put(l, &n, .Insert)
	}
	put(l, &n, .Close)
	return l.popup_buf[:n]
}

// Apply action a to the open popup.
@(private = "file")
launcher_popup_step :: proc(l: ^Launcher, a: Action) -> Command {
	items := launcher_popup_items(l)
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
		return launcher_popup_pick(l, item)
	}
	return .None
}

// Do what row item picks, the popup closed: the action launcher_step does
// for its keys, but Remove, which asks first when it would remove.
@(private = "file")
launcher_popup_pick :: proc(l: ^Launcher, item: Popup_Item) -> Command {
	switch item {
	case .Settings:
		return launcher_step(l, .Menu)
	case .All_Settings:
		// A missing disc's Menu toasts and stays on the list.
		cmd := launcher_step(l, .Menu)
		if l.screen == .Settings {
			cmd = launcher_step(l, .Menu)
		}
		return cmd
	case .Export:
		return launcher_step(l, .Export)
	case .Remove:
		if len(l.discs) > 0 && launcher_removable(l.discs[l.sel]) {
			l.popup, l.popup_row = .Confirm, 0
			return .None
		}
		return launcher_step(l, .Remove) // its toast says why not
	case .Clear, .Remove_Yes:
		return launcher_step(l, .Remove)
	case .Scope:
		return launcher_step(l, .Menu)
	case .Library:
		return launcher_step(l, .Back)
	case .Insert:
		return .Add
	case .Keep, .Close:
	}
	return .None
}

// Row item's text.
popup_label :: proc(l: ^Launcher, item: Popup_Item) -> string {
	if item == .Scope {
		return "Settings for all discs" if l.scope == .Disc else "Settings for this disc"
	}
	return POPUP_LABELS[item]
}

// The popup's words over its rows: a heading, the game or what else it is for,
// and lines of text, in temp memory.
popup_words :: proc(l: ^Launcher) -> (heading, of: string, lines: []string) {
	if len(l.games) == 0 {
		return
	}
	of = l.games[l.game].title
	switch l.popup {
	case .None:
	case .Actions:
		heading = "Options"
		if choices := launcher_choices(l); l.screen == .Settings && l.row < len(choices) {
			heading, of = choices[l.row].label, "All discs" if l.scope == .Global else of
		}
	case .Confirm:
		heading = "Remove this disc?"
		lines = make([]string, 1, context.temp_allocator)
		lines[0] = "Its saves are kept." if l.discs[l.sel].missing else "The disc image and the saves are kept."
	case .Saves:
		heading = "Saves"
		n := 0
		for n < len(l.card_lines) && l.card_lines[n] != "" {
			n += 1
		}
		lines = l.card_lines[:n]
	}
	return
}

// Put what the selected disc's memory cards hold in card_lines: for each card
// its name, then its saves counted.
@(private = "file")
launcher_cards :: proc(l: ^Launcher) {
	l.card_lines = {}
	dir, ok := core.disc_dir(l.discs[l.sel].id, context.temp_allocator)
	if !ok {
		return
	}
	alloc := virtual.arena_allocator(&l.sel_arena)
	ps2_disc := l.discs[l.sel].info[.System] == "ps2"
	for i in 0 ..< 2 {
		n := card_saves(core.disc_path(dir, .Cards, context.temp_allocator), ps2_disc, i)
		what := "No saves yet" if n == 0 else "1 save" if n == 1 else fmt.tprintf("%d saves", n)
		l.card_lines[i] = fmt.aprintf("Memory card %d\t%s", i + 1, what, allocator = alloc)
	}
}

// Export the selected disc (play --export) to a new directory in root, made
// if missing: the disc's title (else its serial, else its id) with every
// character but a letter, a digit, a space and `-_.()` made `_`, and " 2",
// " 3"... added while that name is taken. A toast gives the path, or says
// the export failed.
launcher_export :: proc(l: ^Launcher, root: string) {
	if len(l.discs) == 0 {
		return
	}
	d := l.discs[l.sel]
	if err := core.make_dir_all(root); err != nil && !(err == .Exist && os.is_dir(root)) {
		fmt.eprintln("play: cannot make", root, err)
		launcher_toast(l, "The export failed (see the terminal).", true)
		return
	}
	name := export_name(export_title(d.id, d.info))
	if name == "" {
		name = d.id
	}
	dir, _ := filepath.join({root, name}, context.temp_allocator)
	for n := 2; os.exists(dir); n += 1 {
		dir, _ = filepath.join({root, fmt.tprintf("%s %d", name, n)}, context.temp_allocator)
	}
	if export(d.info[.Path], dir) != 0 {
		launcher_toast(l, "The export failed (see the terminal).", true)
		return
	}
	launcher_toast(l, fmt.tprintf("Exported to %s", dir))
}

// title as a directory name every system takes, in temp memory; leading and
// trailing spaces and dots dropped.
@(private = "file")
export_name :: proc(title: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in title {
		ok := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || strings.contains_rune(" -_.()", r)
		strings.write_rune(&b, r if ok else '_')
	}
	return strings.trim(strings.to_string(b), " .")
}

// Add the disc image at path, or each one in the directory at path, to the
// library (library_add: the file stays where it is), back on the list
// screen with the first disc new to the drop selected, else the image at
// path. Between launcher_drop_begin and launcher_drop_end every path counts
// toward one drop; otherwise path is a drop of its own. A toast says what
// the drop has done so far.
launcher_add :: proc(l: ^Launcher, path: string) {
	if !l.dropping {
		l.drop = {first = -1}
	}
	t := &l.drop
	before := len(l.discs)
	added, skipped, ok := library_add(path)
	// A document's add may have replaced another's row (library_add).
	if ok && strings.has_prefix(path, DOCUMENT_SCHEME) && l.forget == .None {
		l.forget = .Superseded
	}
	if !ok || !launcher_reload(l, path) {
		t.failed = true
	} else {
		l.screen = .List
		fresh := max(len(l.discs) - before, 0)
		t.added += fresh
		t.already += max(added - fresh, 0)
		// A path with nothing found in it is itself not a disc image.
		t.skipped += skipped if added + skipped > 0 else 1
		if fresh > 0 && t.first < 0 {
			t.first = before
		}
		if t.first >= 0 {
			launcher_select_disc(l, t.first)
		}
	}
	launcher_toast(l, drop_text(t^), t.failed || t.added + t.already == 0)
}

// A drop of several paths begins: they count as one. A drop begun before
// and never ended counts no more.
launcher_drop_begin :: proc(l: ^Launcher) {
	l.drop, l.dropping = {first = -1}, true
}

launcher_drop_end :: proc(l: ^Launcher) {
	l.dropping = false
}

// The toast for drop t: what its paths came to, by count.
@(private = "file")
drop_text :: proc(t: Drop_Tally) -> string {
	switch {
	case t.failed:
		return "Cannot write the library (see the terminal)."
	case t.already == 0 && t.skipped == 0:
		return fmt.tprintf("Added %d disc%s.", t.added, "" if t.added == 1 else "s")
	case t.added == 0 && t.skipped == 0:
		return "Already in the library."
	case t.added == 0 && t.already == 0:
		return "No disc image there (see the terminal)."
	}
	b := strings.builder_make(context.temp_allocator)
	sep := ""
	if t.added > 0 {
		fmt.sbprintf(&b, "Added %d disc%s", t.added, "" if t.added == 1 else "s")
		sep = ", "
	}
	if t.already > 0 {
		fmt.sbprintf(&b, "%s%d already in the library", sep, t.already)
		sep = ", "
	}
	if t.skipped > 0 {
		fmt.sbprintf(&b, "%s%d %s (see the terminal)", sep, t.skipped, "not a disc image" if t.skipped == 1 else "not disc images")
	}
	strings.write_byte(&b, '.')
	return strings.to_string(b)
}

// Show message t until the next action, cut to fit toast_buf.
launcher_toast :: proc(l: ^Launcher, t: string, bad := false) {
	n := copy(l.toast_buf[:], t)
	// Not inside a character's bytes.
	for n < len(t) && n > 0 && t[n] & 0xc0 == 0x80 {
		n -= 1
	}
	l.toast, l.toast_bad = string(l.toast_buf[:n]), bad
}

// Select list row i, kept within the list, with the disc its game has
// chosen.
launcher_select_row :: proc(l: ^Launcher, row: int) {
	if l.insert {
		l.insert, l.turn_from = false, l.vblank
	}
	launcher_go(l, row)
}

@(private = "file")
launcher_go :: proc(l: ^Launcher, row: int) {
	i := clamp(row, 0, max(len(l.games) - 1, 0))
	if i != l.game && i < len(l.games) {
		l.game, l.turn_from = i, l.vblank
		l.sel = l.games[i].discs[l.games[i].disc]
		launcher_select(l)
	}
	keep_visible(l)
}

// The settings row at picture point (x, y), or -1; -1 on the list screen.
launcher_row_at :: proc(l: ^Launcher, x, y: int) -> int {
	lo := l.layout
	if l.screen != .Settings || x < lo.set.x || x >= lo.set.x + lo.set.w || y < lo.set_y {
		return -1
	}
	r := (y - lo.set_y) / lo.row_h
	if r >= lo.rows {
		return -1
	}
	return l.row_top + r if l.row_top + r < len(launcher_choices(l)) else -1
}

// The game whose grid block holds picture point (x, y) on the list screen,
// or -1: on the settings screen, between blocks, or past the last game.
launcher_block_at :: proc(l: ^Launcher, x, y: int) -> int {
	i := grid_at(l, x, y)
	return i if i < len(l.games) else -1
}

// Whether picture point (x, y) is on the blank disc.
launcher_insert_at :: proc(l: ^Launcher, x, y: int) -> bool {
	return grid_at(l, x, y) == len(l.games)
}

@(private = "file")
grid_at :: proc(l: ^Launcher, x, y: int) -> int {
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
grid_cell :: proc(l: ^Launcher, i: int) -> (x, y: int) {
	lo := l.layout
	return lo.grid_x + i % lo.cols * lo.pitch, lo.list_y + (i / lo.cols - l.top) * lo.row_pitch
}

// Whether item i moves: the selected one turns, a PS1 icon plays its frames.
launcher_moves :: proc(l: ^Launcher, i: int) -> bool {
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
// the window redraws then.
launcher_next_frame :: proc(l: ^Launcher) -> int {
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
	if covers_busy() {
		// Look for covers the fetch thread keeps about twice a second.
		next = COVER_POLL if next < 0 else min(next, COVER_POLL)
	}
	return next
}

// PAL vblanks between looks for fetched covers while the fetch runs.
COVER_POLL :: 25

// Put the icons the fetch thread kept since the last look in place of the
// cases of the grid items with no save icon, and its covers on the others.
@(private = "file")
launcher_covers :: proc(l: ^Launcher) {
	got := covers_got()
	if got == l.cover_seen {
		return
	}
	l.cover_seen = got
	data, ok := core.data_dir(context.temp_allocator)
	if !ok {
		return
	}
	for g, i in l.games {
		if i >= len(l.icons) || l.icons[i].kind != .Case {
			continue
		}
		// A fetched icon takes the case's place; it is the library's, as
		// game_icon's are, its drawing the icon arena's.
		if icon := kept_icon(data, g, l.discs[:], virtual.arena_allocator(&l.lib_arena)); icon.kind != .None {
			l.icons[i] = icon
			continue
		}
		if !l.icons[i].cover && cover_kept(data, cover_id(g, l.discs[:])) {
			// The case is made again, with its cover, when next drawn; the
			// old one stays in the icon arena until the layout changes.
			l.icons[i].cover = true
			icon_forget(&l.icons[i])
		}
	}
}

// Make game i's case for the layout's block size, in the icon arena: its kept
// cover on the front, its own shape about the system's, or with none a card
// standing in for it (draw_card). A PS1 case's front has the black strip of its
// hinge down its left.
case_make :: proc(l: ^Launcher, i: int) {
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
	if data, ok := core.data_dir(context.temp_allocator); ok && icon.cover {
		w, h, b, cok := cover_read(data, cover_id(g, l.discs[:]))
		if cok {
			cw, ch, rgb = w, h, b
			if ps2_disc {
				// The cover's own shape, as tall as a case.
				box.size.x = clamp(box.size.y * f32(cw) / f32(ch), 60, 104)
			}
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
	icon.model = case_model(box, front, fw, fh, virtual.arena_allocator(&l.icon_arena))
}

// Load the selected disc's settings.
@(private = "file")
launcher_select :: proc(l: ^Launcher) {
	alloc := virtual.arena_allocator(&l.sel_arena)
	free_all(alloc)
	l.settings, l.global = {}, {}
	keep_visible(l)
	if len(l.discs) == 0 {
		return
	}
	if path, ok := core.settings_global_path(context.temp_allocator); ok {
		l.global = core.settings_load(path, alloc)
	}
	dir, ok := core.disc_dir(l.discs[l.sel].id, context.temp_allocator)
	if !ok {
		return
	}
	l.settings = core.settings_load(core.disc_path(dir, .Settings, context.temp_allocator), alloc)
}

// Scroll the list and the settings rows so each one's selected row shows.
@(private = "file")
keep_visible :: proc(l: ^Launcher) {
	rows := max(l.layout.rows, 1)
	// l.top counts grid rows.
	cols, grid := max(l.layout.cols, 1), max(l.layout.grid_rows, 1)
	at := (len(l.games) if l.insert else l.game) / cols
	l.top = clamp(l.top, max(at - grid + 1, 0), at)
	l.top = clamp(l.top, 0, max(grid_lines(l) - grid, 0))
	l.row_top = clamp(l.row_top, max(l.row - rows + 1, 0), l.row)
	l.row_top = clamp(l.row_top, 0, max(len(launcher_choices(l)) - rows, 0))
}

// The settings file of the settings screen's scope: its settings in l and
// its path. False when there is no data directory.
@(private = "file")
scope_settings :: proc(l: ^Launcher) -> (s: ^core.Settings, path: string, ok: bool) {
	if l.scope == .Global {
		path = core.settings_global_path(context.temp_allocator) or_return
		return &l.global, path, true
	}
	dir := core.disc_dir(l.discs[l.sel].id, context.temp_allocator) or_return
	return &l.settings, core.disc_path(dir, .Settings, context.temp_allocator), true
}

// What to do with the blank disc on a desktop, which has no file picker here.
INSERT_HOW :: "Drop a disc image (.cue, .iso or .bin), or a folder of them, on this window."
@(private = "file")
MISSING_TEXT :: "This disc image is missing. Options can remove it from your games."

// The selected choice, unless the environment sets it (then a toast).
@(private = "file")
unlocked_choice :: proc(l: ^Launcher) -> (c: Setting_Choice, ok: bool) {
	c = launcher_choices(l)[l.row]
	names := core.SETTING_NAMES
	if _, set := core.env_lookup(names[c.setting]); set {
		launcher_toast(l, fmt.tprintf("Set by %s in the environment.", core.env_name(names[c.setting])))
		return c, false
	}
	return c, true
}

// Save the scope's file holding value v ("" removes the row) for setting k.
@(private = "file")
save_setting :: proc(l: ^Launcher, k: core.Setting, v: string) {
	cur, path, ok := scope_settings(l)
	s: core.Settings
	if ok {
		s = cur^
	}
	if v == "" {
		s.set -= {k}
		s.value[k] = ""
	} else {
		s.set += {k}
		s.value[k] = v
	}
	if !ok || !core.settings_save(path, s) {
		launcher_toast(l, "Cannot save the setting (see the terminal).", true)
		return
	}
	cur^ = s
}

// Step the selected setting's choice by dir in the scope's file.
@(private = "file")
change_setting :: proc(l: ^Launcher, dir: int) {
	c, ok := unlocked_choice(l)
	if !ok {
		return
	}
	cur, _, _ := scope_settings(l)
	// A value the file holds that is not a choice steps from "".
	i := 0
	for v, k in c.values {
		if cur != nil && c.setting in cur.set && v == cur.value[c.setting] {
			i = k
		}
	}
	i = (i + dir + len(c.values)) % len(c.values)
	save_setting(l, c.setting, c.values[i])
}

// Take the selected setting out of the scope's file; with no row for it
// there, nothing is written.
@(private = "file")
clear_setting :: proc(l: ^Launcher) {
	c, ok := unlocked_choice(l)
	if !ok {
		return
	}
	cur, _, _ := scope_settings(l)
	if cur == nil || c.setting not_in cur.set {
		launcher_toast(l, "Not set here; nothing to clear.")
		return
	}
	save_setting(l, c.setting, "")
}

// What the settings screen shows for choice c in its scope: the value that
// holds and where it comes from, and whether the environment sets it. All
// discs' settings come from the environment, the global file or the default;
// a disc's from the environment, its own file, the global file or the
// default.
launcher_setting_value :: proc(l: ^Launcher, c: Setting_Choice) -> (text, where_: string, locked: bool) {
	names := core.SETTING_NAMES
	disc := l.settings if l.scope == .Disc else core.Settings{}
	value, from := core.settings_resolve(disc, l.global)
	v := value[c.setting]
	shown := v
	for cv, k in c.values {
		if cv == v {
			shown = c.names[k]
		}
	}
	switch from[c.setting] {
	case .Env:
		return shown, fmt.tprintf("set by %s", core.env_name(names[c.setting])), true
	case .Global:
		return shown, "all discs", false
	case .Disc:
		return shown, "this disc", false
	case .Default:
	}
	return shown, "", false
}

// launcher_setting_value in one line, as "8x (this disc)".
launcher_setting_text :: proc(l: ^Launcher, c: Setting_Choice) -> (text: string, locked: bool) {
	value, from, lock := launcher_setting_value(l, c)
	return value if from == "" else fmt.tprintf("%s (%s)", value, from), lock
}
