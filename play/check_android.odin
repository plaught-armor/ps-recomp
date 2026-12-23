#+build linux:android
// "Check this phone", from the library: plays a few fixed scenes for some
// seconds each and shows what the phone gave them, as text the player may
// share. The scenes are the free game and stress scenes from
// tests/homebrew, in the APK's assets/check.
//
// A game's process ends with it (core.exit), so each scene is a run of the
// app: <data>/check/plan says which are left, and the app starts again after
// each (core.back_relaunch). A scene that ends without its record
// (core.perf_end) died; the next start says so in the result and goes on
// with the next scene, once: a second one ends the check. The scenes' first
// run compiles them, outside the time measured.
package play

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "ps:core"
import sdl "vendor:sdl2"

// The message that has the activity show <data>/check/result.txt
// (PlayActivity.RESULT).
ANDROID_RESULT :: 0x8004

@(private = "file")
Scene :: struct {
	name:         string,
	disc:         string, // in assets/check
	perf:         string, // PS_PERF, "" for the player's own setting
	from, frames: int, // recorded from and to these vblanks
	chip:         bool, // drawn by the graphics chip (PS_GSGPU=auto), else in software
}

// Most are 5 s after 2 s to settle: under two minutes in all. Software and
// the graphics chip take turns, so heat is shared between them.
@(private = "file", rodata)
SCENES := [?]Scene {
	{"Free game", "windward.iso", "", 240, 660, false},
	{"Free game, graphics chip", "windward.iso", "", 240, 660, true},
	{"Triangles", "tris.iso", "", 120, 420, false},
	{"Triangles, graphics chip", "tris.iso", "", 120, 420, true},
	{"Triangles, no help", "tris.iso", "off", 120, 420, false},
	{"Triangles, stay awake", "tris.iso", "hints,cores,rate,spin", 120, 420, false},
	{"Fill", "fill.iso", "", 120, 420, false},
	{"Fill, graphics chip", "fill.iso", "", 120, 420, true},
	{"Render to texture", "rtt.iso", "", 120, 420, false},
	{"Render to texture, graphics chip", "rtt.iso", "", 120, 420, true},
}

// The scenes that may die before the check ends.
@(private = "file")
DEATHS_MAX :: 2

// A scene is being played: a failure is the result's, not a dialog's.
check_playing: bool

@(private = "file")
Plan :: struct {
	next:   int, // the scene to play
	state:  int, // 1: it was started
	deaths: int,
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

@(private = "file")
plan_write :: proc(p: Plan) -> bool {
	path := check_path("plan") or_return
	return core.write_file_atomic(path, transmute([]u8)fmt.tprintf("%d %d %d", p.next, p.state, p.deaths)) == nil
}

// Start a check: the scenes' discs put in <data>/check, old records dropped
// and the first scene set to play (android_disc). False without the scenes.
check_begin :: proc() -> bool {
	dir, ok := check_path("")
	if !ok {
		return false
	}
	if err := os.make_directory_all(dir); err != nil && !os.is_dir(dir) {
		fmt.eprintln("check: cannot make", dir, err)
		return false
	}
	for s, i in SCENES {
		_ = os.remove(scene_path(i, "tsv"))
		_ = os.remove(scene_path(i, "err"))
		path, _ := check_path(s.disc)
		if !asset_copy(fmt.tprintf("check/%s", s.disc), path) {
			return false
		}
	}
	return plan_write({}) && check_play({})
}

// The app starts: go on with a check under way. Whether a scene is set to
// play (android_disc).
check_resume :: proc() -> bool {
	path := check_path("plan") or_return
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return false
	}
	f := strings.fields(string(text), context.temp_allocator)
	p: Plan
	if len(f) == 3 {
		p = {strconv.parse_int(f[0]) or_else len(SCENES), strconv.parse_int(f[1]) or_else 0, strconv.parse_int(f[2]) or_else 0}
	} else {
		p.next = len(SCENES)
	}
	stopped := false
	if p.state == 1 && p.next >= 0 && p.next < len(SCENES) {
		// A run that failed also wrote what it had recorded (core.exit).
		rows, done := scene_read(p.next)
		if !done || os.exists(scene_path(p.next, "err")) {
			p.deaths += 1
		} else if n := strconv.parse_int(row(rows, "frames")) or_else 0; n < (SCENES[p.next].frames - SCENES[p.next].from) / 2 {
			// The player left it by Back.
			stopped = true
		}
		p.next, p.state = p.next + 1, 0
	}
	if stopped || p.next < 0 || p.next >= len(SCENES) || p.deaths >= DEATHS_MAX {
		_ = os.remove(path)
		check_result()
		return false
	}
	return check_play(p)
}

// Set scene p.next to play, marked started before it is.
@(private = "file")
check_play :: proc(p: Plan) -> bool {
	s := SCENES[p.next]
	if !plan_write({p.next, 1, p.deaths}) {
		return false
	}
	path := check_path(s.disc) or_return
	set :: proc(name, value: string) {_ = os.set_env(core.env_name(name), value)}
	set("FRAMES", fmt.tprint(s.frames))
	set("PERF_FROM", fmt.tprint(s.from))
	set("PERF_LOG", scene_path(p.next, "tsv"))
	// Named renderers on every phone, whatever the player's settings, so
	// results compare.
	set("SW", s.chip ? "0" : "1")
	set("GSGPU", s.chip ? "auto" : "0")
	if s.perf != "" {set("PERF", s.perf)}
	core.back_relaunch = true
	check_playing = true
	android_disc = strings.clone(path)
	fmt.eprintfln("check: scene %d of %d, %s", p.next + 1, len(SCENES), s.name)
	return true
}

// A scene's run failed with reason: kept for the result (game_failed).
check_failed :: proc(reason: string) {
	path := check_path("plan") or_else ""
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	i, _, _ := strings.partition(string(text), " ")
	n := strconv.parse_int(i) or_else 0
	_ = core.write_file_atomic(scene_path(n, "err"), transmute([]u8)reason)
}

@(private = "file")
scene_read :: proc(i: int) -> (rows: string, ok: bool) {
	text, err := os.read_entire_file(scene_path(i, "tsv"), context.temp_allocator)
	return string(text), err == nil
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

// Write result.txt and have the activity show it. It names the phone's
// model, its system and what was measured; no file, game or account of the
// player's.
@(private = "file")
check_result :: proc() {
	b := strings.builder_make(context.temp_allocator)
	device: string
	if path, ok := check_path("device.tsv"); ok {
		text, _ := os.read_entire_file(path, context.temp_allocator)
		device = string(text)
	}
	y, m, d := time.date(time.now())
	fmt.sbprintfln(&b, "ps-recomp phone check, %d-%02d-%02d", y, int(m), d)
	fmt.sbprintfln(&b, "App %s", row(device, "app"))
	fmt.sbprintfln(&b, "Phone %s, %s, Android %s", row(device, "model"), row(device, "chip"), row(device, "android"))
	fmt.sbprintfln(&b, "Cores %s", core.perf_cores_text())
	fmt.sbprintfln(&b, "Screen %s", row(device, "screen"))
	fmt.sbprintfln(&b, "Graphics %s", core.vk_facts_text if core.vk_facts_text != "" else "no Vulkan")
	fmt.sbprintfln(&b, "Page %d KiB, game mode %s", core.android_page_size() >> 10, row(device, "gamemode"))
	for s, i in SCENES {
		rows, ok := scene_read(i)
		fmt.sbprintfln(&b, "\n%s", s.name)
		if reason, err := os.read_entire_file(scene_path(i, "err"), context.temp_allocator); err == nil {
			fmt.sbprintfln(&b, "  stopped: %s", strings.trim_space(string(reason)))
			continue
		}
		if !ok {
			fmt.sbprintln(&b, "  no result")
			continue
		}
		if row(rows, "rate") == "" {
			fmt.sbprintln(&b, "  ended before it was measured")
			continue
		}
		fmt.sbprintfln(&b, "  %s%% on time, %s frames a second", row(rows, "ontime"), row(rows, "rate"))
		fmt.sbprintfln(&b, "  work %s ms a frame, 95%% within %s, worst %s", row(rows, "work"), row(rows, "p95"), row(rows, "max"))
		fmt.sbprintfln(&b, "  parts, ms: %s", row_all(rows, "part"))
		if s.chip && !strings.contains(row_all(rows, "part"), "GPU ") {
			fmt.sbprintln(&b, "  not drawn by the graphics chip: it cannot, or its test scenes came out wrong")
		}
		fmt.sbprintfln(&b, "  core, share, MHz: %s; clock seen %s", row_all(rows, "core"), row(rows, "mhz") if row(rows, "mhz") != "" else "not shown")
		fmt.sbprintfln(&b, "  heat %s, headroom %s, help %s, hint session %s, ready in %s s", row(rows, "heat"), row(rows, "room"), row(rows, "helps"), row(rows, "session"), row(rows, "ready"))
	}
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
	if sdl.AndroidSendMessage(ANDROID_RESULT, 0) != 0 {
		fmt.eprintln("check: the activity did not take the result:", sdl.GetError())
	}
}
