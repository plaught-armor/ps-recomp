#+build !wasi
#+build !wasm32
// "Check this phone", from the library: plays a few fixed scenes for some
// seconds each and shows what the phone gave them, as text the player may
// share. The scenes are the free game and stress scenes from
// tests/homebrew, in the APK's assets/check.
//
// A game's process ends with it (core.exit), so each scene is a run of the
// app: <data>/check/plan says which are left, and the app starts again after
// each (core.back_relaunch). Whatever ends a scene, the check goes on with
// the next one, and the result says why it ended: its record names a quit
// (core.perf_why), and one without a record died. Only the player stops a
// check, by Back's "Stop" or by closing the app: what there is so far is shown
// then, with the offer to go on where it stopped (check_begin).
//
// Only Android's app has the scenes and the relaunch (check_android.odin);
// the rest is built everywhere, for tests/play.
package play

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "ps:core"

@(private = "file")
Scene :: struct {
	name:  string,
	disc:  string, // in assets/check
	from:  int, // recorded from this vblank on
	secs:  f64, // each turn, its settling not counted (PERF_SECS)
	turns: string, // PERF_TURNS
}

// The settings a turn may name, as the result shows them.
@(private = "file")
Label :: struct {
	turn, name: string,
}
@(private = "file", rodata)
LABELS := [?]Label {
	{HELPS + ",novu1", "one thread"},
	{HELPS + ",vu1", "VU1 on its own thread"},
	{"off,vu1", "no help"},
	{"hints,vu1", "hints"},
	{"cores,vu1", "big cores"},
	{HELPS + ",spin,vu1", "hints, big cores, awake"},
}

// What the player gets (core.PERF_DEFAULT); the window's rate stays asked for.
@(private = "file")
HELPS :: "hints,cores"
@(private = "file")
ONE :: HELPS + ",novu1"
@(private = "file")
TWO :: HELPS + ",vu1"

// All drawn by the graphics chip, as players' games are: under two minutes
// in all. The settings of a scene take turns, there and back, so the clock's
// drift and the heat fall on them alike (core/perf.odin).
@(private = "file", rodata)
SCENES := [?]Scene {
	{"Free game", "windward.iso", 200, 3, ONE + ";" + TWO + ";" + TWO + ";" + ONE},
	{"Triangles", "tris.iso", 60, 3, ONE + ";" + TWO + ";" + TWO + ";" + ONE},
	{"Fill", "fill.iso", 60, 4, TWO},
	{"Render to texture", "rtt.iso", 60, 4, TWO},
	{"Triangles, the helps", "tris.iso", 60, 2.5, "off,vu1;hints,vu1;hints,vu1;off,vu1;cores,vu1;cores,vu1;off,vu1;" + TWO + ";" + TWO + ";off,vu1;" + HELPS + ",spin,vu1;" + HELPS + ",spin,vu1;off,vu1"},
}

// A stopped check older than this starts from the beginning.
@(private = "file")
STOPPED_KEPT :: 60 * 60 // seconds

// A scene is being played: a failure is the result's, not a dialog's.
check_playing: bool
// The disc of the scene to play next, set by check_begin and check_resume.
check_disc: string
// Its name, for the loading screen.
check_name: string

// The app's own (check_android.odin): puts a scene's disc at path, and shows
// <data>/check/result.txt, offering to go on with a stopped check.
check_asset: proc(name, path: string) -> bool
check_show: proc(stopped: bool)

@(private = "file")
Plan_State :: enum {
	Ready, // the next scene is to be played
	Started, // it was started
	Stopped, // the player stopped the check before it
}

@(private = "file")
Plan :: struct {
	next:  int, // the scene
	state: Plan_State,
	at:    i64, // when this was written, in seconds
}

@(private = "file")
check_path :: proc(name: string) -> (path: string, ok: bool) {
	data := core.data_dir(context.temp_allocator) or_return
	path, _ = filepath.join({data, "check", name}, context.temp_allocator)
	return path, true
}

@(private = "file")
scene_path :: proc(i: int, suffix: string) -> string {
	path, _ := check_path(fmt.tprintf("scene%d.%s", i, suffix))
	return path
}

// The plan file is "v2 NEXT STATE TIME".
@(private = "file")
plan_write :: proc(next: int, state: Plan_State) -> bool {
	path := check_path("plan") or_return
	text := fmt.tprintf("v2 %d %d %d", next, int(state), time.to_unix_seconds(time.now()))
	return core.write_file_atomic(path, transmute([]u8)text) == nil
}

// ok is false with no plan, or one that cannot be gone on with: another
// version's, or damaged.
@(private = "file")
plan_read :: proc() -> (p: Plan, ok: bool) {
	path := check_path("plan") or_return
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return}
	f := strings.fields(string(text), context.temp_allocator)
	if len(f) == 4 && f[0] == "v2" {
		next, ok1 := strconv.parse_int(f[1])
		state, ok2 := strconv.parse_int(f[2])
		at, ok3 := strconv.parse_i64(f[3])
		if ok1 && ok2 && ok3 && next >= 0 && next < len(SCENES) && state >= 0 && state < len(Plan_State) {
			return {next, Plan_State(state), at}, true
		}
	}
	_ = os.remove(path)
	return
}

// Start a check: the scenes' discs put in <data>/check, old records dropped
// and the first scene set to play (check_disc); or go on with one the player
// stopped a while ago. False without the scenes.
check_begin :: proc() -> bool {
	if p, ok := plan_read(); ok && p.state == .Stopped && time.to_unix_seconds(time.now()) - p.at < STOPPED_KEPT {
		return check_play(p.next)
	}
	dir, ok := check_path("")
	if !ok || check_asset == nil {return false}
	if err := core.make_dir_all(dir); err != nil && !os.is_dir(dir) {
		fmt.eprintln("check: cannot make", dir, err)
		return false
	}
	for s, i in SCENES {
		_ = os.remove(scene_path(i, "tsv"))
		_ = os.remove(scene_path(i, "err"))
		path, _ := check_path(s.disc)
		if !check_asset(fmt.tprintf("check/%s", s.disc), path) {return false}
	}
	return check_play(0)
}

// The app starts: go on with a check under way. Whether a scene is set to
// play (check_disc).
check_resume :: proc() -> bool {
	p, ok := plan_read()
	if !ok || p.state == .Stopped {return false}
	next := p.next
	if p.state == .Started {
		rows, _ := scene_read(next)
		why := row(rows, "end")
		if why == "back" || why == "closed" {
			// The player's doing. The scene is played again, unless its
			// time was up already.
			_ = plan_write(next, .Stopped)
			check_result(next, true)
			return false
		}
		// Measured, skipped, failed or dead: the next scene, each played
		// once, so the check always ends.
		next += 1
	}
	if next >= len(SCENES) {
		if path, has := check_path("plan"); has {_ = os.remove(path)}
		check_result(len(SCENES), false)
		return false
	}
	return check_play(next)
}

// Set scene i to play, marked started before it is.
@(private = "file")
check_play :: proc(i: int) -> bool {
	s := SCENES[i]
	path := check_path(s.disc) or_return
	// Its record from before the check was stopped.
	_ = os.remove(scene_path(i, "tsv"))
	_ = os.remove(scene_path(i, "err"))
	plan_write(i, .Started) or_return
	set :: proc(name, value: string) {_ = os.set_env(core.env_name(name), value)}
	set("PERF_FROM", fmt.tprint(s.from))
	set("PERF_SECS", fmt.tprint(s.secs))
	set("PERF_TURNS", s.turns)
	set("PERF_LOG", scene_path(i, "tsv"))
	// Named renderers on every phone, whatever the player's settings, so
	// results compare.
	set("SW", "0")
	set("GSGPU", "auto")
	core.back_relaunch = true
	check_playing = true
	check_disc, check_name = strings.clone(path), s.name
	fmt.eprintfln("check: scene %d of %d, %s", i + 1, len(SCENES), s.name)
	return true
}

// A scene's run failed with reason: kept for the result (game_failed).
check_failed :: proc(reason: string) {
	p, ok := plan_read()
	if !ok {return}
	_ = core.write_file_atomic(scene_path(p.next, "err"), transmute([]u8)reason)
}

@(private = "file")
scene_read :: proc(i: int) -> (rows: string, ok: bool) {
	text, err := os.read_entire_file(scene_path(i, "tsv"), context.temp_allocator)
	return string(text), err == nil
}

// The rows of a record's next "turn" (core.perf_end), rest moved past them.
@(private = "file")
turn_rows :: proc(rest: ^string) -> (spec, rows: string, ok: bool) {
	MARK :: "turn\t"
	if !strings.has_prefix(rest^, MARK) {return}
	text := rest^[len(MARK):]
	n := strings.index(text, "\n" + MARK)
	block := text if n < 0 else text[:n + 1]
	rest^ = "" if n < 0 else text[n + 1:]
	nl := strings.index_byte(block, '\n')
	if nl < 0 {return}
	return block[:nl], block[nl + 1:], true
}

// The value of the first row of that name, "" with none.
@(private = "file")
row :: proc(rows, name: string) -> string {
	rest := rows
	for line in strings.split_lines_iterator(&rest) {
		n, tab, v := strings.partition(line, "\t")
		if tab != "" && n == name {return v}
	}
	return ""
}

// Every value of that name, joined.
@(private = "file")
row_all :: proc(rows, name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	rest := rows
	for line in strings.split_lines_iterator(&rest) {
		n, tab, v := strings.partition(line, "\t")
		if tab == "" || n != name {continue}
		if strings.builder_len(b) > 0 {strings.write_string(&b, ", ")}
		strings.write_string(&b, v)
	}
	return strings.to_string(b)
}

@(private = "file")
turn_label :: proc(spec: string) -> string {
	labels := LABELS
	for l in labels {if l.turn == spec {return l.name}}
	return spec
}

// Why a scene has no numbers, or fewer than it was to have; "" when it has
// them all.
@(private = "file")
scene_end :: proc(rows: string, ok: bool) -> string {
	if !ok {return "ended without a record: the phone closed the app, or it crashed (see last stops)"}
	switch why := row(rows, "end"); why {
	case "measured":
		return ""
	case "skipped":
		return "skipped by the player"
	case "back":
		return "stopped by the player"
	case "closed":
		return "the app was closed during it"
	case:
		return fmt.tprintf("ended early (%s) after %s fields", why if why != "" else "no reason given", row(rows, "vblanks"))
	}
}

// The app's version and the phone's model, system, screen and graphics, a line
// each; other hosts have less to say.
check_facts :: proc(b: ^strings.Builder) {
	device: string
	if path, ok := check_path("device.tsv"); ok {
		text, _ := os.read_entire_file(path, context.temp_allocator)
		device = string(text)
	}
	fmt.sbprintfln(b, "App %s", row(device, "app"))
	fmt.sbprintfln(b, "Phone %s, %s, Android %s", row(device, "model"), row(device, "chip"), row(device, "android"))
	fmt.sbprintfln(b, "Cores %s", core.perf_cores_text())
	fmt.sbprintfln(b, "Screen %s", row(device, "screen"))
	fmt.sbprintfln(b, "Graphics %s", core.vk_facts_text if core.vk_facts_text != "" else "no Vulkan")
	when ODIN_PLATFORM_SUBTARGET == .Android {
		fmt.sbprintfln(b, "Page %d KiB, game mode %s", core.android_page_size() >> 10, row(device, "gamemode"))
	}
}

// Write result.txt, the scenes before next, and have it shown. It names the
// phone's model, its system and what was measured; no file, game or account
// of the player's.
@(private = "file")
check_result :: proc(next: int, stopped: bool) {
	b := strings.builder_make(context.temp_allocator)
	y, m, d := time.date(time.now())
	fmt.sbprintfln(&b, "ps-recomp phone check, %d-%02d-%02d", y, int(m), d)
	check_facts(&b)
	for s, i in SCENES {
		if i > next || i == next && !stopped {break}
		rows, ok := scene_read(i)
		fmt.sbprintfln(&b, "\n%s", s.name)
		if reason, err := os.read_entire_file(scene_path(i, "err"), context.temp_allocator); err == nil {
			fmt.sbprintfln(&b, "  failed: %s", strings.trim_space(string(reason)))
		}
		if why := scene_end(rows, ok); why != "" {fmt.sbprintfln(&b, "  %s", why)}
		if !ok {continue}
		rest := rows
		for spec, r in turn_rows(&rest) {
			if spec == "*" || row(r, "rate") == "" {continue}
			fmt.sbprintfln(&b, "  %s: %s%% on time, %s frames a second, %s frames", turn_label(spec), row(r, "ontime"), row(r, "rate"), row(r, "frames"))
			fmt.sbprintfln(&b, "    work %s ms a frame, 95%% within %s, worst %s", row(r, "work"), row(r, "p95"), row(r, "max"))
			fmt.sbprintfln(&b, "    parts, ms: %s", row_all(r, "part"))
			if !strings.contains(row_all(r, "part"), "GPU ") {
				fmt.sbprintln(&b, "    not drawn by the graphics chip: it cannot, or its test scenes came out wrong")
			}
			seen, limit := row(r, "mhz"), row(r, "limit")
			fmt.sbprintfln(&b, "    core, share, MHz: %s; clock seen %s, allowed %s", row_all(r, "core"), seen if seen != "" else "not shown", limit if limit != "" else "not shown")
		}
		if away := row(rows, "away"); away != "" {
			n, _, secs := strings.partition(away, " ")
			fmt.sbprintfln(&b, "  stood still %s times, %s s in all: the app was left, or Back asked", n, secs)
		}
		fmt.sbprintfln(&b, "  heat %s, headroom %s, hint session %s, ready in %s s", row(rows, "heat"), row(rows, "room"), row(rows, "session"), row(rows, "ready"))
	}
	if stopped {fmt.sbprintfln(&b, "\nStopped at scene %d of %d", next + 1, len(SCENES))}
	if path, ok := check_path("exits.tsv"); ok {
		text, err := os.read_entire_file(path, context.temp_allocator)
		fmt.sbprintfln(&b, "\nLast stops: %s", strings.trim_space(string(text)) if err == nil && len(text) > 0 else "none")
	}
	path, ok := check_path("result.txt")
	if !ok || core.write_file_atomic(path, b.buf[:]) != nil {
		fmt.eprintln("check: cannot write the result")
		return
	}
	fmt.eprintln(strings.to_string(b))
	if check_show != nil {check_show(stopped)}
}
