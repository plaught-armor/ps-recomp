#+build !wasi
// The launcher's state and picture, apart from the window (launcher_window.odin)
// so tests drive it with no display. Every input source maps to an Action;
// launcher_step applies one and says what the window must do next.
//
// Two screens: the library, a memory card's block grid with one block per
// game (games.odin; the arrows move in two dimensions, Prev_Disc/Next_Disc
// pick a set's disc) showing its save icon (save_icon.odin), with the chosen
// game's cover art (cover.odin) and compatibility result beside it, and the settings, a
// list of rows, of the selected disc or
// of all discs (Scope), across the whole width. A setting changed or cleared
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
import "core:unicode/utf8"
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
	Check, // Android: check this phone (check_android.odin)
	Back,
	Menu, // list: the disc's settings; settings: the other scope
	Remove, // list: take a missing disc out of the library; settings: clear
	Export, // list: export the disc to a repository of its own
	Prev_Disc, // list: a set's disc before the chosen one, round
	Next_Disc, // list: a set's disc after the chosen one, round
	Actions, // touch: a long press opens the action list (Popup)
	Quit,
}

// What is open over the screen: nothing, the action list a long press
// opens (a touch screen's route to what keys do), or the question Remove
// asks first. While one is open, every action but Quit goes to it
// (launcher_popup_step): Up/Down move, Ok picks, Back closes.
Popup :: enum {
	None,
	Actions,
	Confirm,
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
}

POPUP_LIST := [?]Popup_Item{.Settings, .All_Settings, .Export, .Remove}
POPUP_SETTINGS := [?]Popup_Item{.Clear, .Scope, .Library}
// Keep first: the row a key's Ok picks at once removes nothing.
POPUP_CONFIRM := [?]Popup_Item{.Keep, .Remove_Yes}

@(private = "file")
POPUP_LABELS := [Popup_Item]string {
	.Settings     = "Settings",
	.All_Settings = "Settings for all discs",
	.Export       = "Export",
	.Remove       = "Remove",
	.Clear        = "Clear this setting",
	.Scope        = "", // popup_label: the other scope
	.Library      = "Back to the library",
	.Keep         = "Keep",
	.Remove_Yes   = "Remove",
}

// What the window does after a step.
Command :: enum {
	None,
	Launch, // run the selected disc
	Add, // Android: open the system picker (launcher_window.odin)
	Check, // Android: check this phone (check_android.odin)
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

// The settings of every disc on Android, which has one of its own.
@(private = "file", rodata)
PERF_CHOICE := Setting_Choice{.Perf, "Phone speed", {"", "hints,cores,rate,spin", "hints,cores,rate,sustained", "off"}, {"default", "stay awake", "steady clock", "no help"}}

// Android's PS2 renderer: the compute GS where the phone draws right with it.
@(private = "file", rodata)
GSGPU_CHOICE := Setting_Choice{.Gsgpu, "PS2 graphics chip", {"", "1", "exact", "0"}, {"default (if it draws right)", "on", "on, exact", "off"}}

@(private = "file")
global_choices: [len(GLOBAL_CHOICES) + 2]Setting_Choice

// Where things go on a w x h picture: every size a multiple of the integer
// scale chosen from the picture size.
Layout :: struct {
	w, h:        int,
	scale:       int,
	line:        int, // a text line's height
	margin:      int,
	list_y:      int, // the grid's top, and the first settings row's
	wide_w:      int, // the grid's and the settings rows' width, from margin
	rows:        int, // settings rows that fit
	footer_y:    int,
	block:       int, // a grid item's side
	pitch:       int, // from one grid cell's left to the next's: wide_w split cols ways
	row_pitch:   int, // from one grid row's top to the next's
	grid_x:      int, // the first item's left, the item centred in its cell
	cols:        int, // grid items in a row: GRID_COLS, fewer when items at scale would not fit
	grid_rows:   int, // grid rows that fit
}

// The grid's items in a row at most: always on a window the picture size
// rule scales (LAYOUT_W), fewer on a narrow phone.
GRID_COLS :: 5

// A grid item's side at scale 1: a PS1 icon at 4x. The items float apart
// on the background as in the PS2 memory card browser, an item taking at
// most 7/10 of its cell's width so the selected one's glow has room.
@(private = "file")
BLOCK :: 64

// The settings screen's label column, in characters.
@(private = "file")
LABEL_W :: 16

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
	vblank:     u64, // the time, in PAL vblanks: the window's clock, for PS1 icon frames
	toast:      string, // shown until the next action, in toast_buf
	toast_buf:  [256]u8,
	layout:     Layout,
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
	return true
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
				l.game, g.disc, l.sel = r, at, k
				return true
			}
		}
	}
	return false
}

// The picture size each integer scale is a multiple of; the window is never
// made smaller.
LAYOUT_W :: 480
LAYOUT_H :: 360

// A glyph's height on a phone: big enough to read and to tap.
@(private = "file")
GLYPH_MM :: 2.5

// The characters the settings screen's value column keeps at least, which
// bounds a phone's scale.
@(private = "file")
VALUE_MIN :: 8

// The integer scale for a w x h picture: the most LAYOUT_W x LAYOUT_H fits
// times; with the display's dpi (a phone, where that rule draws letters a
// millimetre high), the scale that draws a glyph GLYPH_MM high instead,
// at most what keeps VALUE_MIN characters in the value column.
launcher_scale :: proc(w, h: int, dpi: f32) -> int {
	s := max(1, min(w / LAYOUT_W, h / LAYOUT_H))
	if dpi <= 0 {
		return s
	}
	want := int(dpi * GLYPH_MM / 25.4) / core.FONT_GLYPH
	// wide_w (w less two margins of 8s) holds the label column, a space and
	// VALUE_MIN characters of 8s.
	fit := w / (16 + core.FONT_GLYPH * (LABEL_W + 1 + VALUE_MIN))
	return max(s, min(want, fit))
}

// Set the picture size the launcher draws, at the display's dpi (0: the
// picture size rule alone, as on a desktop).
launcher_resize :: proc(l: ^Launcher, w, h: int, dpi: f32 = 0) {
	s := launcher_scale(w, h, dpi)
	lo := l.layout
	lo.w, lo.h, lo.scale = w, h, s
	lo.line = (core.FONT_GLYPH + 2) * s
	lo.margin = 8 * s
	// The header: the selected game's title on 2 lines and its details line
	// under them, then a line's space.
	lo.list_y = lo.margin + 4 * lo.line
	lo.wide_w = max(w - 2 * lo.margin, 0)
	lo.footer_y = h - lo.margin - lo.line
	lo.rows = max((lo.footer_y - lo.line - lo.list_y) / lo.line, 1)
	// An item's full size is BLOCK * s; on a window the picture size rule
	// scales, wide_w is at least 464s, so GRID_COLS of them.
	lo.cols = clamp(lo.wide_w / (BLOCK * s), 1, GRID_COLS)
	lo.pitch = max(lo.wide_w / lo.cols, 1)
	lo.block = max(min(BLOCK * s, lo.pitch * 7 / 10), 1)
	// A wide window spaces the rows less than the cells, to keep 3 rows.
	gap := min(lo.pitch - lo.block, lo.block / 2)
	lo.row_pitch = lo.block + gap
	lo.grid_x = lo.margin + (lo.pitch - lo.block) / 2
	lo.grid_rows = max((lo.footer_y - lo.line - lo.list_y + gap) / lo.row_pitch, 1)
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
		when ODIN_PLATFORM_SUBTARGET == .Android {
			copy(global_choices[:], GLOBAL_CHOICES[:])
			global_choices[len(GLOBAL_CHOICES)] = PERF_CHOICE
			global_choices[len(GLOBAL_CHOICES) + 1] = GSGPU_CHOICE
			return global_choices[:]
		} else {
			return GLOBAL_CHOICES[:]
		}
	}
	return PS2_CHOICES[:] if l.discs[l.sel].info[.System] == "ps2" else PS1_CHOICES[:]
}

// Apply action a.
launcher_step :: proc(l: ^Launcher, a: Action) -> Command {
	launcher_covers(l)
	if a == .None {
		return .None
	}
	l.toast = ""
	if a == .Quit {
		return .Quit
	}
	if l.popup != .None {
		return launcher_popup_step(l, a)
	}
	if a == .Add {
		return .Add
	}
	if a == .Check {
		return .Check
	}
	if len(l.discs) == 0 {
		return .None
	}
	if a == .Actions {
		l.popup, l.popup_row = .Actions, 0
		return .None
	}
	d := &l.discs[l.sel]
	if a == .Launch || (a == .Ok && l.screen == .List) {
		if d.missing {
			launcher_toast(l, "This disc image is missing; Delete or Y removes it.")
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
				launcher_toast(l, "This disc image is missing; Delete or Y removes it.")
			} else {
				l.screen, l.row, l.row_top, l.scope = .Settings, 0, 0, .Disc
			}
		case .Remove:
			// A document (document.odin) is the player's to drop: its
			// file is not the app's to delete, and nothing else lets it go.
			document := strings.has_prefix(d.info[.Path], DOCUMENT_SCHEME)
			if !launcher_removable(d^) {
				launcher_toast(l, "Only a missing disc can be removed.")
			} else if !library_remove(d.info[.Path]) || !launcher_reload(l, "") {
				launcher_toast(l, "Cannot write the library (see the terminal).")
			} else if document {
				l.forget = .Removed
			}
		case .Export:
			if d.missing {
				launcher_toast(l, "This disc image is missing; Delete or Y removes it.")
			} else {
				return .Export
			}
		}
		if move != 0 {
			launcher_select_row(l, l.game + move)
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
		case .Back:
			l.screen = .List
		}
		keep_visible(l)
	}
	return .None
}

// What the controller's Y does: on the list, export the selected disc, or
// remove it when its image is missing; on the settings screen, clear.
launcher_y :: proc(l: ^Launcher) -> Action {
	if l.screen == .List && len(l.discs) > 0 && !l.discs[l.sel].missing {
		return .Export
	}
	return .Remove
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
		return POPUP_SETTINGS[:] if l.screen == .Settings else POPUP_LIST[:]
	case .Confirm:
		return POPUP_CONFIRM[:]
	}
	return nil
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
	case .Keep:
	}
	return .None
}

// Row item's text.
@(private = "file")
popup_label :: proc(l: ^Launcher, item: Popup_Item) -> string {
	if item == .Scope {
		return "Settings for all discs" if l.scope == .Disc else "Settings for this disc"
	}
	return POPUP_LABELS[item]
}

// The popup's title: the question, the setting's name, or the game's.
@(private = "file")
popup_title :: proc(l: ^Launcher) -> string {
	if len(l.discs) == 0 {
		return ""
	}
	g := l.games[l.game]
	if l.popup == .Confirm {
		return fmt.tprintf("Remove %s from the library?", g.title)
	}
	if choices := launcher_choices(l); l.screen == .Settings && l.row < len(choices) {
		return choices[l.row].label
	}
	return g.title
}

// The popup's box, centred: a title line, then a row per item, each 2
// lines high for a finger, all chars characters wide at most.
@(private = "file")
Popup_Box :: struct {
	x, y, w, h:     int,
	item_y, item_h: int,
	chars:          int,
}

@(private = "file")
popup_box :: proc(l: ^Launcher) -> Popup_Box {
	lo := l.layout
	step := core.FONT_GLYPH * lo.scale
	items := launcher_popup_items(l)
	chars := utf8.rune_count_in_string(popup_title(l))
	for item in items {
		chars = max(chars, len(popup_label(l, item)))
	}
	b: Popup_Box
	b.chars = clamp(chars, 1, max(lo.wide_w / step - 2, 1))
	b.w = (b.chars + 2) * step
	b.item_h = 2 * lo.line
	b.h = 2 * lo.line + len(items) * b.item_h + lo.line / 2
	b.x, b.y = (lo.w - b.w) / 2, max((lo.h - b.h) / 2, 0)
	b.item_y = b.y + 2 * lo.line
	return b
}

// The open popup's row at picture point (x, y), or -1: no popup, or a
// point off its rows.
launcher_popup_at :: proc(l: ^Launcher, x, y: int) -> int {
	items := launcher_popup_items(l)
	b := popup_box(l)
	if len(items) == 0 || x < b.x || x >= b.x + b.w || y < b.item_y {
		return -1
	}
	i := (y - b.item_y) / b.item_h
	return i if i < len(items) else -1
}

@(private = "file")
draw_popup :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	b := popup_box(l)
	s := lo.scale
	step := core.FONT_GLYPH * s
	fill(px, lo.w, b.x - s, b.y - s, b.w + 2 * s, b.h + 2 * s, .Dim)
	fill(px, lo.w, b.x, b.y, b.w, b.h, .Card)
	text(px, lo, b.x + step, b.y + lo.line / 2, popup_title(l), .Dim, b.chars)
	for item, i in launcher_popup_items(l) {
		iy := b.item_y + i * b.item_h
		if i == l.popup_row {
			fill(px, lo.w, b.x, iy, b.w, b.item_h, .Select)
		}
		text(px, lo, b.x + step, iy + (b.item_h - step) / 2, popup_label(l, item), .Missing if item == .Remove_Yes else .Text, b.chars)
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
		launcher_toast(l, "The export failed (see the terminal).")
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
		launcher_toast(l, "The export failed (see the terminal).")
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
	launcher_toast(l, drop_text(t^))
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
launcher_toast :: proc(l: ^Launcher, t: string) {
	n := copy(l.toast_buf[:], t)
	l.toast = string(l.toast_buf[:n])
}

// Select list row i, kept within the list, with the disc its game has
// chosen.
launcher_select_row :: proc(l: ^Launcher, row: int) {
	i := clamp(row, 0, max(len(l.games) - 1, 0))
	if i != l.game && i < len(l.games) {
		l.game = i
		l.sel = l.games[i].discs[l.games[i].disc]
		launcher_select(l)
	}
}

// The settings row at picture point (x, y), or -1; -1 on the list screen.
launcher_row_at :: proc(l: ^Launcher, x, y: int) -> int {
	lo := l.layout
	if l.screen != .Settings || x < lo.margin || x >= lo.margin + lo.wide_w || y < lo.list_y {
		return -1
	}
	r := (y - lo.list_y) / lo.line
	if r >= lo.rows {
		return -1
	}
	return l.row_top + r if l.row_top + r < len(launcher_choices(l)) else -1
}

// The game whose grid block holds picture point (x, y) on the list screen,
// or -1: on the settings screen, between blocks, or past the last game.
launcher_block_at :: proc(l: ^Launcher, x, y: int) -> int {
	lo := l.layout
	if l.screen != .List || lo.pitch <= 0 || lo.row_pitch <= 0 || x < lo.grid_x || y < lo.list_y {
		return -1
	}
	c, r := (x - lo.grid_x) / lo.pitch, (y - lo.list_y) / lo.row_pitch
	if c >= lo.cols || r >= lo.grid_rows || (x - lo.grid_x) % lo.pitch >= lo.block || (y - lo.list_y) % lo.row_pitch >= lo.block {
		return -1
	}
	i := (l.top + r) * lo.cols + c
	return i if i < len(l.games) else -1
}

// PAL vblanks from l.vblank until a PS1 icon on the grid shows its next
// frame or the selected PS2 icon its next spin step, -1 when none animates:
// the window redraws then.
launcher_next_frame :: proc(l: ^Launcher) -> int {
	lo := l.layout
	if l.screen != .List {
		return -1
	}
	first := l.top * lo.cols
	next := -1
	for i in first ..< min(first + lo.cols * lo.grid_rows, len(l.icons)) {
		per := icon_pace(l.icons[i].frames) if l.icons[i].kind == .PS1 else 0
		if l.icons[i].kind != .None && i == l.game {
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

// Make game i's case for the layout's block size, in the icon arena: its
// kept cover on the front, its own aspect, or with none a card standing in
// for it (draw_card), a PS2 case's upright 5:7 or a PS1 jewel case's square.
@(private = "file")
case_make :: proc(l: ^Launcher, i: int) {
	lo := l.layout
	g := l.games[i]
	icon := &l.icons[i]
	spine := Color.Spine_PS2 if g.system == "ps2" else Color.Spine_PS1
	aspect := f32(5) / 7 if g.system == "ps2" else 1
	front: []u32
	fw, fh: int
	if data, ok := core.data_dir(context.temp_allocator); ok && icon.cover {
		if cw, ch, rgb, cok := cover_read(data, cover_id(g, l.discs[:])); cok {
			aspect = clamp(f32(cw) / f32(ch), 0.5, 1.5)
			fw, fh = case_front(aspect, lo.block)
			front = cover_fit(rgb, cw, ch, fw, fh, context.temp_allocator)
		}
	}
	if front == nil {
		fw, fh = case_front(aspect, lo.block)
		front = make([]u32, fw * fh, context.temp_allocator)
		face := lo
		face.w, face.h = fw, fh
		missing := l.discs[g.discs[g.disc]].missing
		draw_card(front, face, g.title, spine, 0, 0, fw, fh, .Missing if missing else .White)
		for &p in front {
			p |= 0xff000000
		}
	}
	icon.model = case_model(aspect, front, fw, fh, u32(spine), u32(Color.Card), virtual.arena_allocator(&l.icon_arena))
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
	at := l.game / cols
	l.top = clamp(l.top, max(at - grid + 1, 0), at)
	l.top = clamp(l.top, 0, max((len(l.games) + cols - 1) / cols - grid, 0))
	l.row_top = clamp(l.row_top, max(l.row - rows + 1, 0), l.row)
	l.row_top = clamp(l.row_top, 0, max(len(launcher_choices(l)) - rows, 0))
}

// The characters the settings screen's value column holds.
launcher_value_chars :: proc(l: ^Launcher) -> int {
	return l.layout.wide_w / (core.FONT_GLYPH * l.layout.scale) - 1 - LABEL_W
}

// str cut to n characters, its last three "..." when it is cut, so a cut
// shows. A character is a rune, as text draws it, and a cut falls between
// runes.
launcher_fit :: proc(str: string, n: int) -> string {
	if utf8.rune_count_in_string(str) <= n {
		return str
	}
	if n < 3 {
		return str[:rune_offset(str, max(n, 0))]
	}
	return strings.concatenate({str[:rune_offset(str, n - 3)], "..."}, context.temp_allocator)
}

// The byte offset of str's rune k, or len(str) when str has k runes or fewer.
@(private = "file")
rune_offset :: proc(str: string, k: int) -> int {
	i := 0
	for _, off in str {
		if i == k {
			return off
		}
		i += 1
	}
	return len(str)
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
		launcher_toast(l, "Cannot save the setting (see the terminal).")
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
launcher_setting_text :: proc(l: ^Launcher, c: Setting_Choice) -> (text: string, locked: bool) {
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
		return fmt.tprintf("%s (set by %s)", shown, core.env_name(names[c.setting])), true
	case .Global:
		return fmt.tprintf("%s (all discs)", shown), false
	case .Disc:
		return fmt.tprintf("%s (this disc)", shown), false
	case .Default:
	}
	return shown, false
}

// The launcher's colours. The list screen's background is a gradient from
// Light at the top left to Dark at the bottom right, as in the PS2 memory
// card browser, its text White over a Shadow; the settings screen keeps
// Back.
Color :: enum u32 {
	Back      = 0x14181e,
	Text      = 0xd8d8d8,
	Dim       = 0x80868e,
	Select    = 0x2c4c70,
	Missing   = 0xd07070,
	Toast     = 0x703030,
	Light     = 0xa8a8a0,
	Dark      = 0x303030,
	White     = 0xffffff,
	Title     = 0xf0d048,
	Shadow    = 0x18181a,
	Card      = 0x24262c, // a stand-in case (draw_card)
	Spine_PS1 = 0xb0b2ba, // its spine: PS1 grey
	Spine_PS2 = 0x1e3c9c, // PS2 blue
}

// The header's left lines, in characters: "Library: 999 games". The
// selected title takes the width right of them.
@(private = "file")
LIBRARY_W :: 18

// How much white the selected item's glow adds at its centre, of 255.
@(private = "file")
GLOW :: 150

// What an empty library says. On Android a tap there, or on the add
// button, opens the system picker (launcher_window.odin).
@(private = "file")
EMPTY_TEXT :: "The library is empty: tap to add a disc." when ODIN_PLATFORM_SUBTARGET == .Android else "The library is empty: drop a disc image here."

// Android's add button: a phone has no window to drop a file on.
@(private = "file")
ADD_TEXT :: "+ Add a disc"

// The add button's rectangle, left in the header under the library's 2
// lines and above the grid.
@(private = "file")
add_rect :: proc(lo: Layout) -> (x, y, w, h: int) {
	pad := 2 * lo.scale
	return lo.margin, lo.margin + 2 * lo.line + pad, len(ADD_TEXT) * core.FONT_GLYPH * lo.scale + 2 * pad, lo.line + pad
}

// Whether a tap at (x, y) adds a disc: on Android's list screen, the add
// button or anywhere on an empty library.
launcher_add_at :: proc(l: ^Launcher, x, y: int) -> bool {
	when ODIN_PLATFORM_SUBTARGET != .Android {
		return false
	}
	if l.screen != .List {
		return false
	}
	bx, by, bw, bh := add_rect(l.layout)
	return len(l.discs) == 0 || (x >= bx && x < bx + bw && y >= by && y < by + bh)
}

// Android's button that measures the phone, right of the add button; its
// short name where the whole one does not fit.
@(private = "file")
check_rect :: proc(lo: Layout) -> (text: string, x, y, w, h: int) {
	ax, ay, aw, ah := add_rect(lo)
	pad := 2 * lo.scale
	text, x, y, h = "Check this phone", ax + aw + pad, ay, ah
	w = len(text) * core.FONT_GLYPH * lo.scale + 2 * pad
	if x + w > lo.w - lo.margin {
		text = "Check"
		w = len(text) * core.FONT_GLYPH * lo.scale + 2 * pad
	}
	return
}

// Whether a tap at (x, y) checks the phone: on Android's list screen.
launcher_check_at :: proc(l: ^Launcher, x, y: int) -> bool {
	when ODIN_PLATFORM_SUBTARGET != .Android {
		return false
	}
	_, bx, by, bw, bh := check_rect(l.layout)
	return l.screen == .List && x >= bx && x < bx + bw && y >= by && y < by + bh
}

@(private = "file")
draw_add :: proc(px: []u32, lo: Layout) {
	x, y, w, h := add_rect(lo)
	pad := 2 * lo.scale
	fill(px, lo.w, x, y, w, h, .Select)
	label(px, lo, x + pad, y + pad / 2, ADD_TEXT, .White, len(ADD_TEXT), lo.scale)
	text: string
	text, x, y, w, h = check_rect(lo)
	fill(px, lo.w, x, y, w, h, .Select)
	label(px, lo, x + pad, y + pad / 2, text, .White, len(text), lo.scale)
}

// Draw the launcher into px, an XRGB picture l.layout.w by l.layout.h.
launcher_draw :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	if len(px) < lo.w * lo.h {
		return
	}
	m, s, line := lo.margin, lo.scale, lo.line
	if len(l.discs) == 0 {
		gradient(px, lo.w, lo.h)
		label(px, lo, m, lo.list_y, EMPTY_TEXT, .White, lo.wide_w / (core.FONT_GLYPH * s), s)
		when ODIN_PLATFORM_SUBTARGET == .Android {
			draw_add(px, lo)
		}
	} else {
		d := l.discs[l.sel]
		switch l.screen {
		case .List:
			gradient(px, lo.w, lo.h)
			draw_header(l, px, l.games[l.game], d)
			when ODIN_PLATFORM_SUBTARGET == .Android {
				draw_add(px, lo)
			}
			cell :: proc(lo: Layout, at: int) -> (x, y: int) {
				return lo.grid_x + at % lo.cols * lo.pitch, lo.list_y + at / lo.cols * lo.row_pitch
			}
			first := l.top * lo.cols
			last := min(first + lo.cols * lo.grid_rows, len(l.games))
			// The glow first: the items over it, a neighbour's too.
			if l.game >= first && l.game < last {
				gx, gy := cell(lo, l.game - first)
				glow(px, lo, gx + lo.block / 2, gy + lo.block / 2, lo.block * 3 / 4)
			}
			for i in first ..< last {
				x, y := cell(lo, i - first)
				draw_block(l, px, i, x, y)
			}
			keys := "Enter/A play  Tab/X settings  X/Y export  Del/Y remove"
			if len(l.games[l.game].discs) > 1 {
				// The narrowest window's width: the one key Y has here.
				keys = "Enter/A play  [ ]/L1 R1 disc  Tab/X settings  Del/Y remove" if d.missing else "Enter/A play  [ ]/L1 R1 disc  Tab/X settings  X/Y export"
			}
			// A phone is played by touch until a pad is used: a tap picks a
			// game, a double-tap plays it (MOUSEBUTTONDOWN clicks >= 2) and
			// a long press opens its action list (Popup).
			when ODIN_PLATFORM_SUBTARGET == .Android {
				if core.input_device() == .Keyboard {
					keys = "Double-tap a game to play  Hold it for more"
				}
			}
			label_right(px, lo, lo.footer_y, hints_fit(keys, lo.wide_w / (core.FONT_GLYPH * s)), .White, s)
		case .Settings:
			fill(px, lo.w, 0, 0, lo.w, lo.h, .Back)
			g := l.games[l.game]
			title := g.title
			if l.scope == .Global {
				title = "all discs"
			} else if len(g.discs) > 1 {
				title = fmt.tprintf("%s, disc %d", g.title, g.disc + 1)
			}
			// The rows take the window's width, so a value and where it
			// comes from fit in the smallest window.
			wide := lo.wide_w / (core.FONT_GLYPH * s)
			text(px, lo, m, m, fmt.tprintf("Settings: %s", title), .Dim, wide)
			choices := launcher_choices(l)
			vc := launcher_value_chars(l)
			for i in l.row_top ..< min(l.row_top + lo.rows, len(choices)) {
				ry := lo.list_y + (i - l.row_top) * line
				if i == l.row {
					fill(px, lo.w, m, ry - s, lo.wide_w, line, .Select)
				}
				t, locked := launcher_setting_text(l, choices[i])
				text(px, lo, m + s, ry, choices[i].label, .Text, min(LABEL_W, wide - 1))
				text(px, lo, m + s + LABEL_W * core.FONT_GLYPH * s, ry, launcher_fit(t, vc), .Dim if locked else .Text, vc)
			}
			other := "this disc" if l.scope == .Global else "all discs"
			keys := fmt.tprintf("Left/Right set  Del/Y clear  Tab/X %s  Esc/B back", other)
			when ODIN_PLATFORM_SUBTARGET == .Android {
				if core.input_device() == .Keyboard {
					keys = "Double-tap a setting to change it  Hold it for more"
				}
			}
			text(px, lo, m, lo.footer_y, keys, .Dim, lo.w / (core.FONT_GLYPH * s) - 2)
		}
	}
	if l.toast != "" {
		ty := lo.footer_y - line - s
		fill(px, lo.w, 0, ty - s, lo.w, line + s, .Toast)
		text(px, lo, m, ty, l.toast, .Text, lo.w / (core.FONT_GLYPH * s) - 2)
	}
	if l.popup != .None {
		draw_popup(l, px)
	}
}

// The header, as the PS2 browser's: the library and its games by system
// top left in white; game g's title top right in yellow on up to 2 lines,
// and under it one smaller line of disc d's serial, its place in the set,
// its compat result, and "missing" for a missing disc, in red.
@(private = "file")
draw_header :: proc(l: ^Launcher, px: []u32, g: Game, d: Library_Disc) {
	lo := l.layout
	m, s, line := lo.margin, lo.scale, lo.line
	small := max(s * 2 / 3, 1)
	label(px, lo, m, m, fmt.tprintf("Library: %d game%s", len(l.games), "" if len(l.games) == 1 else "s"), .White, LIBRARY_W, s)
	label(px, lo, m, m + line, systems_line(l.games), .White, LIBRARY_W * s / small, small)
	cols := max(lo.wide_w / (core.FONT_GLYPH * s) - LIBRARY_W - 1, 1)
	first, rest := title_lines(g.title, cols)
	label_right(px, lo, m, first, .Title, s, cols)
	if rest != "" {
		label_right(px, lo, m + line, rest, .Title, s, cols)
	}
	parts: [4]string
	n := 0
	parts[n], n = d.info[.Serial] if d.info[.Serial] != "" else d.id, n + 1
	if len(g.discs) > 1 {
		parts[n], n = fmt.tprintf("disc %d of %d", g.disc + 1, len(g.discs)), n + 1
	}
	parts[n], n = compat_text(d.compat), n + 1
	if d.missing {
		parts[n], n = "missing", n + 1
	}
	label_right(px, lo, m + line * (2 if rest != "" else 1), strings.join(parts[:n], "  ", context.temp_allocator), .Missing if d.missing else .White, small)
}

// The library's games counted by system, as "21 PS1, 12 PS2", the systems
// in the order first met, past the fourth left out.
@(private = "file")
systems_line :: proc(games: []Game) -> string {
	names: [4]string
	counts: [4]int
	n := 0
	for g in games {
		k := 0
		for k < n && names[k] != g.system {
			k += 1
		}
		if k == len(names) {
			continue
		}
		if k == n {
			names[k], n = g.system, n + 1
		}
		counts[k] += 1
	}
	parts: [4]string
	for k in 0 ..< n {
		parts[k] = fmt.tprintf("%d %s", counts[k], strings.to_upper(names[k], context.temp_allocator))
	}
	return strings.join(parts[:n], ", ", context.temp_allocator)
}

// title as 2 lines of at most cols characters, the first cut at its last
// space that fits (where the line ends without one), the second what is
// left: label cuts it where its line ends.
title_lines :: proc(title: string, cols: int) -> (first, rest: string) {
	t := strings.trim_space(title)
	if utf8.rune_count_in_string(t) <= cols {
		return t, ""
	}
	// The rune past the line counts: a space there ends a full line.
	cut := strings.last_index_byte(t[:rune_offset(t, cols + 1)], ' ')
	if cut <= 0 {
		cut = rune_offset(t, cols)
		return t[:cut], strings.trim_left(t[cut:], " ")
	}
	return t[:cut], strings.trim_left(t[cut + 1:], " ")
}

// Fill px, a picture w by h, with the list's background: Light at the top
// left to Dark at the bottom right, a pixel's colour set by x + y, so each
// row is a run of one ramp.
@(private = "file")
gradient :: proc(px: []u32, w, h: int) {
	steps := w + h - 1
	if w <= 0 || h <= 0 {
		return
	}
	ramp := make([]u32, steps, context.temp_allocator)
	a, b := u32(Color.Light), u32(Color.Dark)
	den := max(steps - 1, 1)
	for &c, i in ramp {
		for sh in ([?]u32{0, 8, 16}) {
			ca, cb := int(a >> sh & 255), int(b >> sh & 255)
			c |= u32(ca + (cb - ca) * i / den) << sh
		}
	}
	for y in 0 ..< h {
		copy(px[y * w:][:w], ramp[y:][:w])
	}
}

// Add white to px within r of (cx, cy), GLOW of it at the centre, fading
// to none at r: the selected item's glow.
@(private = "file")
glow :: proc(px: []u32, lo: Layout, cx, cy, r: int) {
	if r <= 0 {
		return
	}
	rr := f32(r * r)
	for y in max(cy - r, 0) ..< min(cy + r, lo.h) {
		for x in max(cx - r, 0) ..< min(cx + r, lo.w) {
			dx, dy := f32(x - cx), f32(y - cy)
			t := 1 - (dx * dx + dy * dy) / rr
			if t <= 0 {
				continue
			}
			add := u32(t * t * GLOW + 0.5)
			c := px[y * lo.w + x]
			out: u32
			for sh in ([?]u32{0, 8, 16}) {
				out |= min((c >> sh & 255) + add, 255) << sh
			}
			px[y * lo.w + x] = out
		}
	}
}

// Game i's grid item at (x, y), floating on the background: its model
// (save_icon.odin: its save icon, a PS1 one at its frame for l.vblank, else
// its case) clear around it, the selected one turning and the others front
// on; with no model (no data directory) a flat card standing in for its
// case (draw_card). A missing disc's item underlined red, a set's item
// with its disc count in the corner.
@(private = "file")
draw_block :: proc(l: ^Launcher, px: []u32, i, x, y: int) {
	lo := l.layout
	s, b := lo.scale, lo.block
	g := l.games[i]
	missing := l.discs[g.discs[g.disc]].missing
	if i < len(l.icons) && l.icons[i].kind == .Case && l.icons[i].model == nil {
		case_make(l, i)
	}
	if i < len(l.icons) && l.icons[i].model != nil {
		icon := &l.icons[i]
		step := 0
		if i == l.game {
			step = case_rock(l.vblank) if icon.kind == .Case else icon_spin(l.vblank)
		}
		icon_draw(icon, b, step, icon_frame(icon^, l.vblank), virtual.arena_allocator(&l.icon_arena))
		blit(px, lo, icon.px, b, b, x, y, b, b)
	} else {
		w, spine := b, Color.Spine_PS1
		if g.system == "ps2" {
			w, spine = max(b * 5 / 7, 1), .Spine_PS2
		}
		draw_card(px, lo, g.title, spine, x + (b - w) / 2, y, w, b, .Missing if missing else .White)
	}
	if missing {
		fill(px, lo.w, x, y + b - 2 * s, b, 2 * s, .Missing)
	}
	if n := len(g.discs); n > 1 {
		k := max(s / 2, 1)
		count := fmt.tprint(n)
		bw, bh := len(count) * core.FONT_GLYPH * k + 2 * k, (core.FONT_GLYPH + 2) * k
		bx, by := x + b - bw, y + b - bh - (2 * s if missing else 0)
		fill(px, lo.w, bx, by, bw, bh, .Back)
		for c, at in transmute([]u8)count {
			core.font_glyph(px, lo.w, c, bx + k + at * core.FONT_GLYPH * k, by + k, u32(Color.Text), k)
		}
	}
}

// The stand-in for a game with no cover, a w x h card at (x, y): the case's
// colour with a strip of the spine's colour down its left, and its title in
// colour c centred on the rest.
@(private = "file")
draw_card :: proc(px: []u32, lo: Layout, title: string, spine: Color, x, y, w, h: int, c: Color) {
	sw := max(h / 8, 1)
	fill(px, lo.w, x, y, w, h, .Card)
	fill(px, lo.w, x, y, sw, h, spine)
	pad := max(lo.scale, 1)
	block_title(px, lo, title, x + sw + pad, y + pad, w - sw - 2 * pad, h - 2 * pad, c)
}

// title in letters of half the scale (at least 1) wrapped at spaces to a
// w x h box at (x, y), each line centred and the lines centred down it, a
// word too long for a line cut where the line ends, the lines past the
// box's last left out.
@(private = "file")
block_title :: proc(px: []u32, lo: Layout, title: string, x, y, w, h: int, c: Color) {
	k := max(lo.scale / 2, 1)
	step := core.FONT_GLYPH * k
	cols, rows := w / step, h / (step + k)
	if cols <= 0 || rows <= 0 {
		return
	}
	lines := make([dynamic]string, 0, rows, context.temp_allocator)
	rest := strings.trim_space(title)
	// Each pass takes one line: the words that fit, else the start of a
	// word too long for a line.
	for len(rest) > 0 && len(lines) < rows {
		end, n := 0, 0
		for words := rest; len(words) > 0; {
			cut := strings.index_byte(words, ' ')
			word := words[:cut if cut >= 0 else len(words)]
			add := utf8.rune_count_in_string(word) + (1 if n > 0 else 0)
			if n + add > cols {
				break
			}
			n += add
			end = len(rest) - len(words) + len(word)
			words = strings.trim_left(words[len(word):], " ")
		}
		if end == 0 {
			end = rune_offset(rest, cols)
		}
		append(&lines, rest[:end])
		rest = strings.trim_left(rest[end:], " ")
	}
	ty := y + (h - len(lines) * (step + k) + k) / 2
	for line, li in lines {
		n := min(utf8.rune_count_in_string(line), cols)
		lx, ly := x + (w - n * step) / 2, ty + li * (step + k)
		at := 0
		for r in line {
			if at >= n {
				break
			}
			if r < 0x80 {
				core.font_glyph(px, lo.w, u8(r), lx + at * step + k, ly + k, u32(Color.Shadow), k)
				core.font_glyph(px, lo.w, u8(r), lx + at * step, ly, u32(c), k)
			}
			at += 1
		}
	}
}

// Draw a sw x sh ARGB picture scaled to dw x dh at (x, y), clear pixels
// left as they are, clipped to the picture.
@(private = "file")
blit :: proc(px: []u32, lo: Layout, src: []u32, sw, sh, x, y, dw, dh: int) {
	if dw <= 0 || dh <= 0 {
		return
	}
	for py in max(y, 0) ..< min(y + dh, lo.h) {
		row := (py - y) * sh / dh * sw
		for qx in max(x, 0) ..< min(x + dw, lo.w) {
			c := src[row + (qx - x) * sw / dw]
			if c >> 24 != 0 {
				px[py * lo.w + qx] = c & 0xffffff
			}
		}
	}
}

// One line for a compat.tsv row: its result and how far the run got.
@(private = "file")
compat_text :: proc(r: Row) -> string {
	if r[.Result] == "" {
		return "compat: not run"
	}
	if r[.Frames] == "" {
		return fmt.tprintf("compat: %s", r[.Result])
	}
	return fmt.tprintf("compat: %s at frame %s", r[.Result], r[.Frames])
}

// Draw str at (x, y), at most max_chars characters. A character is a rune;
// one outside printable ASCII takes its place and draws nothing.
@(private = "file")
text :: proc(px: []u32, lo: Layout, x, ty: int, str: string, c: Color, max_chars: int) {
	step := core.FONT_GLYPH * lo.scale
	i := 0
	for r in str {
		if i >= max_chars {
			break
		}
		if r < 0x80 {
			core.font_glyph(px, lo.w, u8(r), x + i * step, ty, u32(c), lo.scale)
		}
		i += 1
	}
}

// Draw str at (x, y) in glyphs of scale k over their shadow, at most
// max_chars characters: text on the list's background. A character is a
// rune; one outside printable ASCII takes its place and draws nothing.
@(private = "file")
label :: proc(px: []u32, lo: Layout, x, y: int, str: string, c: Color, max_chars, k: int) {
	step := core.FONT_GLYPH * k
	// The shadows first, so none falls on a glyph.
	for pass in 0 ..< 2 {
		d, col := k, Color.Shadow
		if pass == 1 {
			d, col = 0, c
		}
		i := 0
		for r in str {
			if i >= max_chars {
				break
			}
			if r < 0x80 {
				core.font_glyph(px, lo.w, u8(r), x + i * step + d, y + d, u32(col), k)
			}
			i += 1
		}
	}
}

// label for str ending at the right margin, at most max_chars characters
// (the window's width when -1).
@(private = "file")
label_right :: proc(px: []u32, lo: Layout, y: int, str: string, c: Color, k: int, max_chars := -1) {
	step := core.FONT_GLYPH * k
	most := lo.wide_w / step if max_chars < 0 else max_chars
	n := min(utf8.rune_count_in_string(str), most)
	label(px, lo, lo.w - lo.margin - n * step, y, str, c, n, k)
}

// The leading hints of keys (hints split by two spaces, ASCII) that fit in
// most characters, so a narrow window drops whole hints rather than cutting
// one; the first hint alone when even it does not fit.
hints_fit :: proc(keys: string, most: int) -> string {
	if len(keys) <= most {
		return keys
	}
	end := 0
	for i := strings.index(keys, "  "); i >= 0 && i <= most; {
		end = i
		next := strings.index(keys[i + 2:], "  ")
		if next < 0 {
			break
		}
		i += 2 + next
	}
	return keys[:end] if end > 0 else keys
}

// Fill the rectangle (x, y, w, h) of a picture stride pixels wide, clipped.
@(private = "file")
fill :: proc(px: []u32, stride, x, y, w, h: int, c: Color) {
	rows := len(px) / stride
	for ry in max(y, 0) ..< min(y + h, rows) {
		for rx in max(x, 0) ..< min(x + w, stride) {
			px[ry * stride + rx] = u32(c)
		}
	}
}
