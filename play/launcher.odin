#+build !wasi
// The desktop's and the Android app's host of the launcher (ps:launcher, whose
// state, steps and picture know no platform): the library, the settings files,
// the memory cards, the covers and the export behind it. launcher_step applies
// an Action and does what the launcher then asks of its host, but what needs
// the window (launcher_window.odin), so tests drive it with no display.
//
// A setting changed or cleared is saved to its scope's settings.tsv at once,
// and only as a value the runtime reads (PS1_CHOICES, PS2_CHOICES,
// GLOBAL_CHOICES); the run started reads it there itself (settings_apply), so
// the launcher never puts a setting in its environment. Each row says where its
// value comes from; a setting the environment sets is shown locked and cannot
// be changed.
//
// Export writes the selected disc's repository (export.odin) under
// <home>/ps-recomp-ports and shows where.
package play

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "ps:core"
import ui "ps:launcher"

// Characters Inter lacks: a Japanese title's.
@(private = "file", rodata)
JAPANESE := #load("../core/fonts/MPLUS1p-Regular.ttf")
@(private = "file")
japanese: sync.Once

Action :: ui.Action
Command :: ui.Command
Game :: ui.Game
launcher_select_row :: ui.select_row

// The launcher's own state, and behind it the library's.
Launcher :: struct {
	using state: ui.State,
	discs:       [dynamic]Library_Disc, // what about tells of
	forget:      Forget, // set by an add or a remove, until the window passes it on
	report:      bool, // show the last game's report, once the window sees it
	check:       bool, // check this phone, once the window sees it
	drop:        Drop_Tally, // the drop under way, or the last one
	dropping:    bool, // between launcher_drop_begin and launcher_drop_end
	settings:    core.Settings, // the selected disc's settings.tsv
	global:      core.Settings, // <data>/settings.tsv
	cover_seen:  int, // covers_got when the covers were last looked for
	// The library's strings; the selected disc's settings.
	lib_arena:   virtual.Arena,
	sel_arena:   virtual.Arena,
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

// The settings of every disc on Android, which has two of its own.
@(private = "file", rodata)
PERF_CHOICE := Setting_Choice{.Perf, "Phone speed", {"", "hints,cores,rate,spin", "hints,cores,rate,sustained", "off"}, {"default", "stay awake", "steady clock", "no help"}}

// Android's PS2 renderer: the compute GS where the phone draws right with it.
@(private = "file", rodata)
GSGPU_CHOICE := Setting_Choice{.Gsgpu, "PS2 graphics chip", {"", "1", "0"}, {"default (if it draws right)", "on", "off"}}

@(private = "file")
global_choices: [len(GLOBAL_CHOICES) + 2]Setting_Choice

// Android's own row in Options: check this phone (check_android.odin).
@(private = "file")
ROW_CHECK :: 1
// And the last game's report (report.odin), while there is one.
@(private = "file")
ROW_REPORT :: 2
@(private = "file", rodata)
ANDROID_ROWS := [?]ui.Row{{item = .Host, id = ROW_CHECK, label = "Check this phone"}, {item = .Host, id = ROW_REPORT, label = "Report on the last game"}}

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

// Load the library into l. False, after a message, without a data directory
// or when library.tsv cannot be written.
launcher_init :: proc(l: ^Launcher) -> bool {
	return launcher_reload(l, "")
}

launcher_destroy :: proc(l: ^Launcher) {
	// A fetch under way is left to end with the program, never waited on.
	covers_stop()
	ui.destroy(l)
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
	ui.renew(l)
	l.discs, l.games, l.about, l.icons, l.rows, l.card_lines = {}, {}, {}, {}, {}, {}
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
	launcher_tell(l)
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
	for d, k in l.discs {
		if d.id == l.discs[i].id && ui.pick(l, k) {
			return true
		}
	}
	return false
}

// Give the launcher what it shows of the discs, and the settings rows: after
// either changed. In the library's arena.
launcher_tell :: proc(l: ^Launcher) {
	alloc := virtual.arena_allocator(&l.lib_arena)
	l.about = make([]ui.Disc, len(l.discs), alloc)
	data, _ := core.data_dir(context.temp_allocator)
	for d, i in l.discs {
		dir, _ := filepath.join({data, "discs", d.id}, context.temp_allocator)
		played := os.exists(core.disc_path(dir, .Cards, context.temp_allocator))
		l.about[i] = {serial = d.info[.Serial], check = strings.clone(compat_text(d.compat, played), alloc), missing = d.missing, removable = launcher_removable(d)}
	}
	launcher_rows(l)
}

// Give the settings screen its rows.
@(private = "file")
launcher_rows :: proc(l: ^Launcher) {
	alloc := virtual.arena_allocator(&l.sel_arena)
	choices := launcher_choices(l)
	rows := make([]ui.Setting_Row, len(choices), alloc)
	for c, i in choices {
		value, from, locked := launcher_setting_value(l, c)
		rows[i] = {c.label, value, strings.clone(from, alloc), locked}
	}
	ui.set_rows(l, rows)
}

// What is known of a disc, in a player's words: how its automatic check
// (docs/compat.md) ended, and with none whether anybody played it. Empty for
// one that was played, as its memory cards tell: it needs no word.
compat_text :: proc(r: Row, played: bool) -> string {
	switch r[.Result] {
	case "":
		return "" if played else "Not tried yet"
	case "ok":
		return "Ran in the automatic check"
	case "fallback":
		return "Ran in the automatic check, but slower than it can"
	case "stalled":
		return "Showed nothing new in the automatic check"
	case "hang":
		return "Froze in the automatic check"
	case "spawn", "watch":
		return "The automatic check could not be made"
	}
	return "Stopped with an error in the automatic check"
}

// Set the picture size the launcher draws, at the display's dpi (0: a desktop).
launcher_resize :: proc(l: ^Launcher, w, h: int, dpi: f32 = 0) {
	ui.resize(l, w, h, dpi)
}

// The device whose buttons the foot shows. A phone with no pad in use is
// played by touch.
@(private = "file")
launcher_device :: proc() -> ui.Device {
	switch core.input_device() {
	case .PlayStation:
		return .PlayStation
	case .Xbox:
		return .Xbox
	case .Nintendo:
		return .Nintendo
	case .Keyboard:
	}
	return .Touch if ODIN_PLATFORM_SUBTARGET == .Android else .Keyboard
}

// Draw the launcher into px (ui.draw).
launcher_draw :: proc(l: ^Launcher, px: []u32) {
	sync.once_do(&japanese, proc() {
		if !ui.letters_add(JAPANESE) {
			fmt.eprintln("launcher: the Japanese font does not read")
		}
	})
	l.device, l.host, l.cover = launcher_device(), l, launcher_cover
	ui.draw(l, px)
}

// PAL vblanks until something on the picture moves or covers are to be looked
// for, -1 when nothing will (ui.next_frame).
launcher_next_frame :: proc(l: ^Launcher) -> int {
	next := ui.next_frame(l)
	if covers_busy() && l.screen == .List && l.popup == .None {
		// Look for covers the fetch thread keeps about twice a second.
		next = COVER_POLL if next < 0 else min(next, COVER_POLL)
	}
	return next
}

// Apply action a and do what it asks of the host. What is left for the window:
// Launch, Add, Export and Quit.
launcher_step :: proc(l: ^Launcher, a: Action) -> Command {
	launcher_covers(l)
	l.device = launcher_device()
	l.can = {.Settings, .All_Settings, .Export}
	when ODIN_PLATFORM_SUBTARGET == .Android {
		l.can += {.Pick}
		_, reported := report_last()
		l.extra = ANDROID_ROWS[:2 if reported else 1]
	}
	return launcher_do(l, ui.step(l, a))
}

// Do what command cmd asks, or give it back when it is the window's to do.
launcher_do :: proc(l: ^Launcher, cmd: Command) -> Command {
	switch cmd {
	case .None, .Quit, .Launch, .Add, .Export:
		return cmd
	case .Row:
		l.check ||= l.picked == ROW_CHECK
		l.report ||= l.picked == ROW_REPORT
	case .Restart, .Closed, .Continue:
		// Not asked here: no place is kept, and no panel is given.
	case .Select:
		launcher_select(l)
	case .Settings:
		launcher_rows(l)
	case .Change:
		change_setting(l, l.turn)
		launcher_rows(l)
	case .Clear:
		clear_setting(l)
		launcher_rows(l)
	case .Saves:
		launcher_cards(l)
	case .Remove:
		// A document (document.odin) is the player's to drop: its
		// file is not the app's to delete, and nothing else lets it go.
		path := l.discs[l.sel].info[.Path]
		document := strings.has_prefix(path, DOCUMENT_SCHEME)
		if !library_remove(path) || !launcher_reload(l, "") {
			ui.say(l, "Cannot write the library (see the terminal).", true)
		} else if document {
			l.forget = .Removed
		}
	}
	return .None
}

// Game i's kept cover, for its case (ui.State.cover).
@(private = "file")
launcher_cover :: proc(host: rawptr, i: int) -> (w, h: int, rgb: []u8) {
	l := (^Launcher)(host)
	if data, ok := core.data_dir(context.temp_allocator); ok {
		w, h, rgb, _ = cover_read(data, cover_id(l.games[i], l.discs[:]))
	}
	return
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

// Whether the list's Remove takes disc d out of the library: a missing
// disc, or a document (document.odin), the player's to drop, or on Android
// one found on the phone's shared storage (Scan.java), whose file stays.
launcher_removable :: proc(d: Library_Disc) -> bool {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if strings.has_prefix(d.info[.Path], "/storage/") {return true}
	}
	return d.missing || strings.has_prefix(d.info[.Path], DOCUMENT_SCHEME)
}

// Put what the selected disc's memory cards hold in card_lines: for each card
// its name, then its saves counted.
@(private = "file")
launcher_cards :: proc(l: ^Launcher) {
	dir, ok := core.disc_dir(l.discs[l.sel].id, context.temp_allocator)
	if !ok {
		return
	}
	alloc := virtual.arena_allocator(&l.sel_arena)
	ps2_disc := l.discs[l.sel].info[.System] == "ps2"
	l.card_lines = make([]string, 2, alloc)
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
		ui.say(l, "The export failed (see the terminal).", true)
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
		ui.say(l, "The export failed (see the terminal).", true)
		return
	}
	ui.say(l, fmt.tprintf("Exported to %s", dir))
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
	ui.say(l, drop_text(t^), t.failed || t.added + t.already == 0)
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
			ui.icon_forget(&l.icons[i])
		}
	}
}

// Load the selected disc's settings.
@(private = "file")
launcher_select :: proc(l: ^Launcher) {
	alloc := virtual.arena_allocator(&l.sel_arena)
	free_all(alloc)
	l.settings, l.global, l.rows = {}, {}, {}
	if len(l.discs) == 0 {
		return
	}
	if path, ok := core.settings_global_path(context.temp_allocator); ok {
		l.global = core.settings_load(path, alloc)
	}
	if dir, ok := core.disc_dir(l.discs[l.sel].id, context.temp_allocator); ok {
		l.settings = core.settings_load(core.disc_path(dir, .Settings, context.temp_allocator), alloc)
	}
	launcher_rows(l)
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
		ui.say(l, fmt.tprintf("Set by %s in the environment.", core.env_name(names[c.setting])))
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
		ui.say(l, "Cannot save the setting (see the terminal).", true)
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
		ui.say(l, "Not set here; nothing to clear.")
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
