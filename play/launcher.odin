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
	Back,
	Menu, // list: the disc's settings; settings: the other scope
	Remove, // list: take a missing disc out of the library; settings: clear
	Export, // list: export the disc to a repository of its own
	Prev_Disc, // list: a set's disc before the chosen one, round
	Next_Disc, // list: a set's disc after the chosen one, round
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
	{.Covers, "Download covers", {"", "0"}, {"default (on)", "off"}},
}

// Where things go on a w x h picture: every size a multiple of the integer
// scale chosen from the picture size.
Layout :: struct {
	w, h:        int,
	scale:       int,
	line:        int, // a text line's height in the pixel font (settings, toasts)
	em:          int, // the header's big text, in sans (sans.odin): pixels an em
	em_small:    int, // its small text, the headings' and the footer's
	line_big:    int, // their lines' heights
	line_small:  int,
	margin:      int,
	list_y:      int, // the grid's top, and the first settings row's
	wide_w:      int, // the grid's and the settings rows' width, from margin
	rows:        int, // settings rows that fit
	set_pitch:   int, // from one settings row's top to the next's: two lines, for a finger
	footer_y:    int, // the footer's buttons' top
	footer_h:    int, // and their height
	block:       int, // a grid item's side
	pitch:       int, // from one grid cell's left to the next's: wide_w split GRID_COLS ways
	row_pitch:   int, // from one grid row's top to the next's
	grid_x:      int, // the first item's left, the item centred in its cell
	cols:        int, // grid items in a row: GRID_COLS
	grid_rows:   int, // grid rows of games that fit, no heading among them
	grid_h:      int, // the grid's height, from list_y to a line above the footer
	head:        int, // a section heading's row: its height
}

// A row of the grid (launcher_set_games): a section's heading, count 0, or
// up to GRID_COLS of its games from first; heads counts the headings above
// it, system is its section's.
Grid_Row :: struct {
	first, count: int,
	heads:        int,
	system:       string,
}

// The grid's items in a row, whatever the window's width.
GRID_COLS :: 5

// A grid item's side at scale 1. The items fill their cells as in the PS2
// memory card browser, an item taking at most 9/10 of its cell's width;
// at 480x360 a heading and 3 rows of them fit the grid.
@(private = "file")
BLOCK :: 78

// The settings screen's label column, in characters.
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
	grid:       []Grid_Row, // the grid's rows, over games
	grid_row:   []int, // each game's row in grid
	game:       int, // the selected row of games
	sel:        int, // the selected game's chosen disc, its index in discs
	top:        int, // the grid's first row shown
	screen:     Screen,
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
	// The pointer (launcher_pointer.odin): the mouse's picture point while
	// it is on the window, what a click or tap pressed until its release,
	// the finger down, and how far a drag has scrolled the grid past top.
	mouse:      Maybe([2]int),
	press:      Target,
	touch:      Maybe(Touch),
	scroll:     int, // pixels, under row_pitch
	// The input device that last sent input, and the last controller's
	// kind: the footer's labels (launcher_footer.odin).
	device:     Input_Device,
	pad:        Pad_Kind,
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
	l.discs, l.games, l.icons, l.grid, l.grid_row = {}, {}, {}, {}, {}
	discs, ok := library_load(virtual.arena_allocator(&l.lib_arena))
	if !ok {
		return false
	}
	l.discs = discs
	launcher_set_games(l, library_games(l.discs[:], virtual.arena_allocator(&l.lib_arena)))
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

// Make games the list's, laid out in the grid's rows: each run of one
// system's games (library_games sorts them so) a section, its heading's row
// and then its games, GRID_COLS to a row, the next section on a new row.
// The rows live in the library's arena.
launcher_set_games :: proc(l: ^Launcher, games: []Game) {
	alloc := virtual.arena_allocator(&l.lib_arena)
	grid := make([dynamic]Grid_Row, 0, len(games) / GRID_COLS + 8, alloc)
	l.games, l.grid_row = games, make([]int, len(games), alloc)
	heads := 0
	for i := 0; i < len(games); {
		end := i + 1
		for end < len(games) && games[end].system == games[i].system {
			end += 1
		}
		append(&grid, Grid_Row{first = i, heads = heads, system = games[i].system})
		heads += 1
		for at := i; at < end; at += GRID_COLS {
			for k in at ..< min(at + GRID_COLS, end) {
				l.grid_row[k] = len(grid)
			}
			append(&grid, Grid_Row{first = at, count = min(GRID_COLS, end - at), heads = heads, system = games[i].system})
		}
		i = end
	}
	l.grid = grid[:]
}

// Grid row r's top, from the first row's: a row of games takes row_pitch,
// a heading head.
row_y :: proc(l: ^Launcher, r: int) -> int {
	h := l.grid[r].heads
	return (r - h) * l.layout.row_pitch + h * l.layout.head
}

// The last row the grid's top comes to: the first from which every row to
// the last fits.
@(private = "file")
grid_last_top :: proc(l: ^Launcher) -> int {
	t := len(l.grid) - 1
	end := row_y(l, t) + l.layout.block
	for t > 0 && end - row_y(l, t - 1) <= l.layout.grid_h {
		t -= 1
	}
	return t
}

// How far the grid scrolls at most: to grid_last_top's row, so a drag stops
// where the keys do.
@(private)
grid_most :: proc(l: ^Launcher) -> int {
	if len(l.grid) == 0 {
		return 0
	}
	return row_y(l, grid_last_top(l))
}

// The grid row at scroll offset at (row_y's measure) and how far into it.
row_at_y :: proc(l: ^Launcher, at: int) -> (r, into: int) {
	for r + 1 < len(l.grid) && row_y(l, r + 1) <= at {
		r += 1
	}
	return r, at - row_y(l, r)
}

// Where grid row r's top is on the picture, and whether it is drawn: from
// row l.top, l.scroll pixels up, each row whose block (a heading's text)
// fits above the grid's bottom, or in part while a drag scrolls; the top
// row always, in part when the grid is shorter than a block.
row_shown :: proc(l: ^Launcher, r: int) -> (y: int, shown: bool) {
	lo := l.layout
	if r < l.top || r >= len(l.grid) {
		return
	}
	y = lo.list_y + row_y(l, r) - row_y(l, l.top) - l.scroll
	need := lo.head if l.grid[r].count == 0 else lo.block
	return y, y < lo.list_y + lo.grid_h && (l.scroll > 0 || r == l.top || y + need <= lo.list_y + lo.grid_h)
}

// The game a step up (dir -1) or down (1) from game i comes to: the one in
// its column in the next row of games, past a section's heading, or that
// row's last when it is shorter; past the grid's first row the first game,
// past its last the last.
grid_step :: proc(l: ^Launcher, i, dir: int) -> int {
	if i < 0 || i >= len(l.grid_row) {
		return i
	}
	r := l.grid_row[i]
	c := i - l.grid[r].first
	n := r + dir
	for n >= 0 && n < len(l.grid) && l.grid[n].count == 0 {
		n += dir
	}
	if n < 0 {
		return 0
	}
	if n >= len(l.grid) {
		return len(l.games) - 1
	}
	return l.grid[n].first + min(c, l.grid[n].count - 1)
}

// Scroll the grid no further than grid_most: the first row shown the
// lowest whose rows to the last fill the grid.
grid_clamp :: proc(l: ^Launcher) {
	if len(l.grid) == 0 {
		l.top = 0
		return
	}
	l.top = clamp(l.top, 0, grid_last_top(l))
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

// The header's big and small text at scale 1, pixels an em.
TITLE_EM :: 14
TEXT_EM :: 11
LAYOUT_H :: 360

// Set the picture size the launcher draws.
launcher_resize :: proc(l: ^Launcher, w, h: int) {
	s := max(1, min(w / LAYOUT_W, h / LAYOUT_H))
	lo := l.layout
	lo.w, lo.h, lo.scale = w, h, s
	lo.line = (core.FONT_GLYPH + 2) * s
	lo.margin = 8 * s
	lo.em, lo.em_small = TITLE_EM * s, TEXT_EM * s
	_, lo.line_big = sans_line(lo.em)
	_, lo.line_small = sans_line(lo.em_small)
	// The header: the selected game's title on 2 big lines and its details
	// line under them, then a little space.
	lo.list_y = lo.margin + 2 * lo.line_big + lo.line_small + 2 * s
	lo.wide_w = max(w - 2 * lo.margin, 0)
	lo.footer_h = lo.line_small + 4 * s
	lo.footer_y = h - lo.margin - lo.footer_h
	bottom := lo.footer_y - 2 * s
	lo.set_pitch = 2 * lo.line
	lo.rows = max((bottom - lo.list_y) / lo.set_pitch, 1)
	lo.cols = GRID_COLS
	lo.pitch = max(lo.wide_w / GRID_COLS, 1)
	lo.grid_h = max(bottom - lo.list_y, 0)
	lo.head = lo.line_small + 2 * s
	// Items fill their cells, rows close together, as the PS2 browser's.
	lo.block = max(min(BLOCK * s, lo.pitch * 9 / 10), 1)
	gap := min(lo.pitch - lo.block, lo.block / 8)
	lo.row_pitch = lo.block + gap
	lo.grid_x = lo.margin + (lo.pitch - lo.block) / 2
	lo.grid_rows = max((lo.grid_h + gap) / lo.row_pitch, 1)
	if lo.block != l.layout.block {
		// Each icon is drawn again at the new size, each case made again.
		free_all(virtual.arena_allocator(&l.icon_arena))
		for &icon in l.icons {
			icon_forget(&icon)
		}
	}
	l.layout = lo
	// A drag under way ends here: its scroll was in the old rows.
	l.touch, l.scroll = nil, 0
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
		case .Up, .Down, .Page_Up, .Page_Down:
			// By rows of games, across the sections' headings.
			n := 1 if a == .Up || a == .Down else max(l.layout.grid_rows, 1)
			to := l.game
			for _ in 0 ..< n {
				to = grid_step(l, to, -1 if a == .Up || a == .Page_Up else 1)
			}
			launcher_select_row(l, to)
		case .Left:
			move = -1
		case .Right:
			move = 1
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

// The settings row at picture point (x, y), or -1; -1 on the list screen.
launcher_row_at :: proc(l: ^Launcher, x, y: int) -> int {
	lo := l.layout
	if l.screen != .Settings || x < lo.margin || x >= lo.margin + lo.wide_w || y < lo.list_y {
		return -1
	}
	r := (y - lo.list_y) / lo.set_pitch
	if r >= lo.rows {
		return -1
	}
	return l.row_top + r if l.row_top + r < len(launcher_choices(l)) else -1
}

// The game whose grid block holds picture point (x, y) on the list screen,
// or -1: on the settings screen, between blocks, past a row's last game, on
// a section's heading, on a row not drawn (row_shown), or above the grid or
// below it (a block a drag shows in part there included).
launcher_block_at :: proc(l: ^Launcher, x, y: int) -> int {
	lo := l.layout
	if l.screen != .List || len(l.grid) == 0 || lo.pitch <= 0 || x < lo.grid_x || y < lo.list_y || y >= lo.list_y + lo.grid_h {
		return -1
	}
	r, into := row_at_y(l, y - lo.list_y + row_y(l, l.top) + l.scroll)
	c := (x - lo.grid_x) / lo.pitch
	if _, shown := row_shown(l, r); !shown || c >= l.grid[r].count || (x - lo.grid_x) % lo.pitch >= lo.block || into >= lo.block {
		return -1
	}
	return l.grid[r].first + c
}

// PAL vblanks from l.vblank until a PS1 icon on the grid shows its next
// frame or the selected PS2 icon its next spin step, -1 when none animates:
// the window redraws then.
launcher_next_frame :: proc(l: ^Launcher) -> int {
	if l.screen != .List {
		return -1
	}
	next := -1
	for r in l.top ..< len(l.grid) {
		if _, shown := row_shown(l, r); !shown {
			break
		}
		for i in l.grid[r].first ..< min(l.grid[r].first + l.grid[r].count, len(l.icons)) {
			next = icon_next(l, i, next)
		}
	}
	if covers_busy() {
		// Look for covers the fetch thread keeps about twice a second.
		next = COVER_POLL if next < 0 else min(next, COVER_POLL)
	}
	return next
}

// The sooner of soonest and the PAL vblanks until game i's item next changes,
// soonest while it does not animate (-1 for none yet).
@(private = "file")
icon_next :: proc(l: ^Launcher, i, soonest: int) -> int {
	per := icon_pace(l.icons[i].frames) if l.icons[i].kind == .PS1 else 0
	if l.icons[i].kind != .None && i == l.game {
		// Every frame pace is a multiple of the spin's.
		per = SPIN_VBLANKS
	}
	if per <= 0 {
		return soonest
	}
	n := int(per - l.vblank % per)
	return n if soonest < 0 else min(soonest, n)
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
	// The selected game's row shows, a section's first row with its
	// heading when both fit, and the grid's rows fill it to the last.
	if l.game >= 0 && l.game < len(l.grid_row) {
		r := l.grid_row[l.game]
		want := r
		if r > 0 && l.grid[r - 1].count == 0 && row_y(l, r) + l.layout.block - row_y(l, r - 1) <= l.layout.grid_h {
			want = r - 1
		}
		l.top = min(l.top, want)
		for l.top < want && row_y(l, r) + l.layout.block - row_y(l, l.top) > l.layout.grid_h {
			l.top += 1
		}
	}
	grid_clamp(l)
	l.row_top = clamp(l.row_top, max(l.row - rows + 1, 0), l.row)
	l.row_top = clamp(l.row_top, 0, max(len(launcher_choices(l)) - rows, 0))
}

// The characters the settings screen's value column holds.
launcher_value_chars :: proc(l: ^Launcher) -> int {
	// The < and a space before it; a space, the > and a character's margin
	// after it (launcher_arrows).
	return l.layout.wide_w / (core.FONT_GLYPH * l.layout.scale) - 5 - LABEL_W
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
	Hover     = 0x1e2c3c, // a settings row under the mouse
	Button    = 0x2a2e38, // a footer button
	Press     = 0x4a78a8, // one pressed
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

// How much white the selected item's glow adds at its centre, of 255; an
// item under the pointer's, and one pressed.
@(private = "file")
GLOW :: 150
@(private = "file")
HOVER_GLOW :: GLOW / 3
@(private = "file")
PRESS_GLOW :: GLOW * 2 / 3

// Draw the launcher into px, an XRGB picture l.layout.w by l.layout.h.
launcher_draw :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	if len(px) < lo.w * lo.h {
		return
	}
	m, s, line := lo.margin, lo.scale, lo.line
	if len(l.discs) == 0 {
		gradient(px, lo.w, lo.h)
		_ = shadow_text(px, lo, m, lo.list_y, sans_fit("The library is empty: drop a disc image here.", lo.em, lo.wide_w), lo.em, u32(Color.White))
	} else {
		d := l.discs[l.sel]
		switch l.screen {
		case .List:
			gradient(px, lo.w, lo.h)
			draw_header(l, px, l.games[l.game], d)
			draw_grid(l, px)
			if l.scroll > 0 {
				// A drag shows a row in part above the grid and one below:
				// the background again over what they draw past it.
				bottom := lo.list_y + lo.grid_h
				gradient(px, lo.w, lo.h, 0, lo.list_y)
				gradient(px, lo.w, lo.h, bottom, lo.h)
				draw_header(l, px, l.games[l.game], d)
			}
			draw_buttons(l, px)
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
			hover := launcher_hover(l)
			step := core.FONT_GLYPH * s
			less, more := launcher_arrows(l)
			for i in l.row_top ..< min(l.row_top + lo.rows, len(choices)) {
				ry := lo.list_y + (i - l.row_top) * lo.set_pitch
				// The row's text in the middle of its fill, a pixel row
				// between fills.
				ty := ry + (lo.set_pitch - s - step) / 2
				if i == l.row {
					fill(px, lo.w, m, ry, lo.wide_w, lo.set_pitch - s, .Select)
				} else if hover.kind == .Row && hover.index == i {
					fill(px, lo.w, m, ry, lo.wide_w, lo.set_pitch - s, .Hover)
				}
				t, locked := launcher_setting_text(l, choices[i])
				text(px, lo, m + s, ty, choices[i].label, .Text, min(LABEL_W, wide - 1))
				text(px, lo, less + 2 * step, ty, launcher_fit(t, vc), .Dim if locked else .Text, vc)
				if i == l.row && !locked {
					text(px, lo, less, ty, "<", arrow_color(l, hover, .Less), 1)
					text(px, lo, more, ty, ">", arrow_color(l, hover, .More), 1)
				}
			}
			draw_buttons(l, px)
		}
	}
	if l.toast != "" {
		ty := lo.footer_y - line - s
		fill(px, lo.w, 0, ty - s, lo.w, line + s, .Toast)
		text(px, lo, m, ty, l.toast, .Text, lo.w / (core.FONT_GLYPH * s) - 2)
	}
}

// The grid's rows drawn (row_shown), from l.top: each section's heading,
// its system's name with a rule after it, and the blocks, the selected
// one's glow under them.
@(private = "file")
draw_grid :: proc(l: ^Launcher, px: []u32) {
	lo := l.layout
	// The glows first, the items over them, a neighbour's too: the
	// selected item's (its icon.sys background's colour, a PS2 icon with
	// one), then a smaller, weaker one under the pointer (stronger while
	// pressed) on an item that is not selected.
	hover := launcher_hover(l)
	for t, k in ([3]Target{{kind = .Block, index = l.game}, hover, l.press}) {
		if t.kind != .Block || t.index < 0 || t.index >= len(l.grid_row) || (k > 0 && t.index == l.game) {
			continue
		}
		r := l.grid_row[t.index]
		gy, shown := row_shown(l, r)
		if !shown {
			continue
		}
		gx := lo.grid_x + (t.index - l.grid[r].first) * lo.pitch
		cx, cy := gx + lo.block / 2, gy + lo.block / 2
		if k > 0 {
			glow(px, lo, cx, cy, lo.block * 5 / 8, HOVER_GLOW if k == 1 else PRESS_GLOW)
		} else if t.index < len(l.icons) && l.icons[t.index].back.alpha > 0 {
			glow(px, lo, cx, cy, lo.block * 3 / 4, tint = back_tint(l.icons[t.index].back))
		} else {
			glow(px, lo, cx, cy, lo.block * 3 / 4)
		}
	}
	for r in l.top ..< len(l.grid) {
		y, shown := row_shown(l, r)
		if !shown {
			break
		}
		g := l.grid[r]
		if g.count == 0 {
			ty := y + (lo.head - lo.line_small) / 2
			rx := lo.margin + shadow_text(px, lo, lo.margin, ty, system_heading(g.system), lo.em_small, u32(Color.Text)) + lo.em_small / 2
			fill(px, lo.w, rx, ty + lo.line_small / 2, max(lo.margin + lo.wide_w - rx, 0), lo.scale, .Dim)
			continue
		}
		for k in 0 ..< g.count {
			draw_block(l, px, g.first + k, lo.grid_x + k * lo.pitch, y)
		}
	}
}

// A grid section's heading: its system's name.
@(private = "file")
system_heading :: proc(system: string) -> string {
	switch system {
	case "ps2":
		return "PlayStation 2"
	case "ps1":
		return "PlayStation"
	}
	return strings.to_upper(system, context.temp_allocator)
}

// The colour of a selected icon's glow on its icon.sys background: the
// corners' mean, made as bright as it goes (its strongest channel 255), so
// a dark blue glows blue.
@(private = "file")
back_tint :: proc(back: Icon_Back) -> u32 {
	sum: [3]u32
	for c in back.col {
		for k in 0 ..< 3 {
			sum[k] += c >> u32(16 - 8 * k) & 255
		}
	}
	top := max(sum[0], sum[1], sum[2], 1)
	out: u32
	for k in 0 ..< 3 {
		out |= sum[k] * 255 / top << u32(16 - 8 * k)
	}
	return out
}

// The selected settings row's < or >: yellow under the mouse or pressed.
@(private = "file")
arrow_color :: proc(l: ^Launcher, hover: Target, kind: Target_Kind) -> Color {
	return .Title if hover.kind == kind || l.press.kind == kind else .Text
}

// The header, as the PS2 browser's, in sans: top left the library's glyph,
// "Library" and its games by system in white; top right game g's title in
// yellow on up to 2 lines, and under it one smaller line of disc d's
// serial, its place in the set, its compat result, and "missing" for a
// missing disc, in red.
@(private = "file")
draw_header :: proc(l: ^Launcher, px: []u32, g: Game, d: Library_Disc) {
	lo := l.layout
	m, s := lo.margin, lo.scale
	side := lo.line_big + lo.line_small
	library_glyph(px, lo, m, m, side)
	tx := m + side + 4 * s
	left := shadow_text(px, lo, tx, m, "Library", lo.em, u32(Color.White))
	left = max(left, shadow_text(px, lo, tx, m + lo.line_big, systems_line(l.games), lo.em_small, u32(Color.White)))
	right := m + lo.wide_w
	tw := max(right - (tx + left + 2 * lo.em_small), 1)
	first, rest := sans_break(strings.trim_space(g.title), lo.em, tw)
	y := m
	for t in ([2]string{first, sans_fit(rest, lo.em, tw)}) {
		if t != "" {
			_ = shadow_text(px, lo, right - sans_width(t, lo.em), y, t, lo.em, u32(Color.Title))
			y += lo.line_big
		}
	}
	y = max(y, m + lo.line_big)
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
	details := sans_fit(strings.join(parts[:n], "  ", context.temp_allocator), lo.em_small, tw)
	_ = shadow_text(px, lo, right - sans_width(details, lo.em_small), y, details, lo.em_small, u32(Color.Missing if d.missing else Color.White))
}

// The library's glyph, a side by side square at (x, y): three cases
// standing on a shelf, PS2 blue and PS1 grey.
@(private = "file")
library_glyph :: proc(px: []u32, lo: Layout, x, y, side: int) {
	s := lo.scale
	w := max((side - 4 * s) / 4, s)
	shelf := max(side / 10, s)
	for k in 0 ..< 3 {
		h := side - shelf - (side / 8 if k == 1 else 0)
		cx := x + s + k * (w + w / 3 + s)
		fill(px, lo.w, cx + s, y + side - shelf - h + s, w, h, .Shadow)
		fill(px, lo.w, cx, y + side - shelf - h, w, h, .Spine_PS1 if k == 1 else .Spine_PS2)
		// A label band across each spine.
		fill(px, lo.w, cx, y + side - shelf - h + h / 5, w, max(h / 8, s), .White)
	}
	fill(px, lo.w, x, y + side - shelf, side, shelf, .White)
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

// Fill px, a picture w by h, with the list's background: Light at the top
// left to Dark at the bottom right, a pixel's colour set by x + y, so each
// row is a run of one ramp. Only rows y0 to y1 when given.
@(private = "file")
gradient :: proc(px: []u32, w, h: int, y0 := 0, y1 := max(int)) {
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
	for y in max(y0, 0) ..< min(y1, h) {
		copy(px[y * w:][:w], ramp[y:][:w])
	}
}

// Add tint (white unless given) to px within r of (cx, cy), peak of it
// (of 255) at the centre, fading to none at r: the selected item's glow,
// and a weaker one under the pointer.
@(private = "file")
glow :: proc(px: []u32, lo: Layout, cx, cy, r: int, peak: f32 = GLOW, tint: u32 = 0xffffff) {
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
			add := t * t * peak / 255
			c := px[y * lo.w + x]
			out: u32
			for sh in ([?]u32{0, 8, 16}) {
				out |= min((c >> sh & 255) + u32(add * f32(tint >> sh & 255) + 0.5), 255) << sh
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
			step = icon_rock(l.vblank)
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

// Fill the rectangle (x, y, w, h) of a picture stride pixels wide, clipped.
fill :: proc(px: []u32, stride, x, y, w, h: int, c: Color) {
	rows := len(px) / stride
	for ry in max(y, 0) ..< min(y + h, rows) {
		for rx in max(x, 0) ..< min(x + w, stride) {
			px[ry * stride + rx] = u32(c)
		}
	}
}
