#+build !wasi
// The launcher's state and picture, apart from the window (launcher_window.odin)
// so tests drive it with no display. Every input source maps to an Action;
// launcher_step applies one and says what the window must do next.
//
// Two screens: the library list, one row per game (games.odin; Left/Right
// picks a set's disc), with the chosen disc's thumbnail and compatibility
// result beside it, and the settings, of the selected disc or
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
	Back,
	Menu, // list: the disc's settings; settings: the other scope
	Remove, // list: take a missing disc out of the library; settings: clear
	Export, // list: export the disc to a repository of its own
	Quit,
}

// What the window does after a step.
Command :: enum {
	None,
	Launch, // run the selected disc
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
}

// Where things go on a w x h picture: every size a multiple of the integer
// scale chosen from the picture size.
Layout :: struct {
	w, h:        int,
	scale:       int,
	line:        int, // a text line's height
	margin:      int,
	list_y:      int, // the first list row's top
	list_w:      int, // the list's width, from margin
	wide_w:      int, // the settings rows' width, from margin (no panel)
	rows:        int, // list rows that fit
	panel_x:     int, // the details panel's left edge
	footer_y:    int,
}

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

Launcher :: struct {
	discs:      [dynamic]Library_Disc,
	games:      []Game, // the list's rows (games.odin), over discs
	game:       int, // the selected row of games
	sel:        int, // the selected game's chosen disc, its index in discs
	top:        int, // the list's first row shown
	screen:     Screen,
	row:        int, // the settings screen's selected row
	row_top:    int, // the settings screen's first row shown
	drop:       Drop_Tally, // the drop under way, or the last one
	dropping:   bool, // between launcher_drop_begin and launcher_drop_end
	scope:      Scope, // the settings screen's file
	settings:   core.Settings, // the selected disc's settings.tsv
	global:     core.Settings, // <data>/settings.tsv
	thumb:      []u8, // the selected disc's thumbnail, nil without one
	toast:      string, // shown until the next action, in toast_buf
	toast_buf:  [256]u8,
	layout:     Layout,
	// The library's strings; the selected disc's settings and thumbnail.
	lib_arena:  virtual.Arena,
	sel_arena:  virtual.Arena,
}

// Load the library into l. False, after a message, without a data directory
// or when library.tsv cannot be written.
launcher_init :: proc(l: ^Launcher) -> bool {
	return launcher_reload(l, "")
}

launcher_destroy :: proc(l: ^Launcher) {
	virtual.arena_destroy(&l.lib_arena)
	virtual.arena_destroy(&l.sel_arena)
	l^ = {}
}

// Load the library again and select the disc at path (spelled any way:
// matched as library.tsv keeps it), else the row selected before, now kept
// within the list. False as launcher_init.
launcher_reload :: proc(l: ^Launcher, path: string) -> bool {
	keep := library_path(path) if path != "" else ""
	free_all(virtual.arena_allocator(&l.lib_arena))
	l.discs, l.games = {}, {}
	discs, ok := library_load(virtual.arena_allocator(&l.lib_arena))
	if !ok {
		return false
	}
	l.discs = discs
	l.games = library_games(l.discs[:], virtual.arena_allocator(&l.lib_arena))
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

// Set the picture size the launcher draws.
launcher_resize :: proc(l: ^Launcher, w, h: int) {
	s := max(1, min(w / LAYOUT_W, h / LAYOUT_H))
	lo := l.layout
	lo.w, lo.h, lo.scale = w, h, s
	lo.line = (core.FONT_GLYPH + 2) * s
	lo.margin = 8 * s
	lo.list_y = lo.margin + 2 * lo.line
	lo.panel_x = w - lo.margin - core.THUMB_W * s
	lo.list_w = max(lo.panel_x - 2 * lo.margin, 0)
	lo.wide_w = max(w - 2 * lo.margin, 0)
	lo.footer_y = h - lo.margin - lo.line
	lo.rows = max((lo.footer_y - lo.line - lo.list_y) / lo.line, 1)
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
	if a == .None {
		return .None
	}
	l.toast = ""
	if a == .Quit {
		return .Quit
	}
	if len(l.discs) == 0 {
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
		#partial switch a {
		case .Up:
			move = -1
		case .Down:
			move = 1
		case .Page_Up:
			move = -l.layout.rows
		case .Page_Down:
			move = l.layout.rows
		case .Left, .Right:
			// Another disc of the set: the next or the one before, round.
			g := &l.games[l.game]
			if n := len(g.discs); n > 1 {
				g.disc = (g.disc + (1 if a == .Right else n - 1)) % n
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
			if !d.missing {
				launcher_toast(l, "Only a missing disc can be removed.")
			} else if !library_remove(d.info[.Path]) || !launcher_reload(l, "") {
				launcher_toast(l, "Cannot write the library (see the terminal).")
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
	if err := os.make_directory_all(root); err != nil && !(err == .Exist && os.is_dir(root)) {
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

// The list row (on the list screen) or settings row at picture point
// (x, y), or -1.
launcher_row_at :: proc(l: ^Launcher, x, y: int) -> int {
	lo := l.layout
	w := lo.wide_w if l.screen == .Settings else lo.list_w
	if x < lo.margin || x >= lo.margin + w || y < lo.list_y {
		return -1
	}
	r := (y - lo.list_y) / lo.line
	if r >= lo.rows {
		return -1
	}
	if l.screen == .Settings {
		return l.row_top + r if l.row_top + r < len(launcher_choices(l)) else -1
	}
	if l.top + r >= len(l.games) {
		return -1
	}
	return l.top + r
}

// Load the selected disc's settings and thumbnail.
@(private = "file")
launcher_select :: proc(l: ^Launcher) {
	alloc := virtual.arena_allocator(&l.sel_arena)
	free_all(alloc)
	l.settings, l.global, l.thumb = {}, {}, nil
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
	l.thumb = core.thumb_load(core.disc_path(dir, .Thumb, context.temp_allocator), alloc)
}

// Scroll the list and the settings rows so each one's selected row shows.
@(private = "file")
keep_visible :: proc(l: ^Launcher) {
	rows := max(l.layout.rows, 1)
	l.top = clamp(l.top, max(l.game - rows + 1, 0), l.game)
	l.top = clamp(l.top, 0, max(len(l.games) - rows, 0))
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

// Colors, 0xRRGGBB.
@(private = "file")
Color :: enum u32 {
	Back      = 0x14181e,
	Text      = 0xd8d8d8,
	Dim       = 0x80868e,
	Select    = 0x2c4c70,
	Missing   = 0xd07070,
	Toast     = 0x703030,
	Thumb_Off = 0x262c34,
}

// Draw the launcher into px, an XRGB picture l.layout.w by l.layout.h.
launcher_draw :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	if len(px) < lo.w * lo.h {
		return
	}
	fill(px, lo.w, 0, 0, lo.w, lo.h, .Back)
	m, s, line := lo.margin, lo.scale, lo.line
	chars := lo.list_w / (core.FONT_GLYPH * s)
	if len(l.discs) == 0 {
		text(px, lo, m, lo.list_y, "The library is empty: drop a disc image here.", .Text, chars)
	} else {
		d := l.discs[l.sel]
		switch l.screen {
		case .List:
			text(px, lo, m, m, fmt.tprintf("Library: %d game%s", len(l.games), "" if len(l.games) == 1 else "s"), .Dim, chars)
			for i in l.top ..< min(l.top + lo.rows, len(l.games)) {
				ry := lo.list_y + (i - l.top) * line
				if i == l.game {
					fill(px, lo.w, m, ry - s, lo.list_w, line, .Select)
				}
				// The title, and at the row's end its system and, for a
				// set, the disc chosen of how many.
				g := l.games[i]
				tag := game_tag(g)
				tc := utf8.rune_count_in_string(tag)
				room := max(chars - 2 - tc, 0)
				text(px, lo, m + s, ry, launcher_fit(g.title, room), .Missing if l.discs[g.discs[g.disc]].missing else .Text, room)
				text(px, lo, m + s + (chars - 1 - tc) * core.FONT_GLYPH * s, ry, tag, .Dim, tc)
			}
			keys := "Enter/A play  Tab/X settings  X/Y export  Del/Y remove"
			if len(l.games[l.game].discs) > 1 {
				keys = "Enter/A play  Left/Right disc  Tab/X settings  X/Y export  Del/Y remove"
			}
			text(px, lo, m, lo.footer_y, keys, .Dim, lo.w / (core.FONT_GLYPH * s) - 2)
		case .Settings:
			g := l.games[l.game]
			title := g.title
			if l.scope == .Global {
				title = "all discs"
			} else if len(g.discs) > 1 {
				title = fmt.tprintf("%s, disc %d", g.title, g.disc + 1)
			}
			// The rows take the panel's width too, so a value and where it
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
			text(px, lo, m, lo.footer_y, fmt.tprintf("Left/Right set  Del/Y clear  Tab/X %s  Esc/B back", other), .Dim, lo.w / (core.FONT_GLYPH * s) - 2)
		}
		if l.screen == .List {
			draw_details(l, px, l.games[l.game], d)
		}
	}
	if l.toast != "" {
		ty := lo.footer_y - line - s
		fill(px, lo.w, 0, ty - s, lo.w, line + s, .Toast)
		text(px, lo, m, ty, l.toast, .Text, lo.w / (core.FONT_GLYPH * s) - 2)
	}
}

// A list row's end: the system, and for a set the disc chosen of how many
// ("PS1  Disc 1/3").
@(private = "file")
game_tag :: proc(g: Game) -> string {
	sys := "PS2" if g.system == "ps2" else "PS1"
	if len(g.discs) > 1 {
		return fmt.tprintf("Disc %d/%d  %s", g.disc + 1, len(g.discs), sys)
	}
	return sys
}

// The details panel: the thumbnail, then what the library knows of game g's
// chosen disc d.
@(private = "file")
draw_details :: proc(l: ^Launcher, px: []u32, g: Game, d: Library_Disc) {
	lo := l.layout
	s, x0, top := lo.scale, lo.panel_x, lo.list_y
	if x0 < lo.margin {
		return
	}
	tw, th := core.THUMB_W * s, core.THUMB_H * s
	if l.thumb == nil {
		fill(px, lo.w, x0, top, tw, th, .Thumb_Off)
	} else {
		for py in 0 ..< min(th, lo.h - top) {
			row := (py / s) * core.THUMB_W
			for qx in 0 ..< tw {
				o := (row + qx / s) * 3
				px[(top + py) * lo.w + x0 + qx] = u32(l.thumb[o]) << 16 | u32(l.thumb[o + 1]) << 8 | u32(l.thumb[o + 2])
			}
		}
	}
	chars := tw / (core.FONT_GLYPH * s)
	lines := [?]string {
		g.title,
		fmt.tprintf("Disc %d of %d", g.disc + 1, len(g.discs)) if len(g.discs) > 1 else "",
		fmt.tprintf("%s  %s", d.info[.System], d.info[.Serial] if d.info[.Serial] != "" else d.id),
		compat_text(d.compat),
		"missing" if d.missing else "",
	}
	ly := top + th + lo.line
	for t in lines {
		if t != "" {
			text(px, lo, x0, ly, t, .Missing if t == "missing" else .Text, chars)
			ly += lo.line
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
