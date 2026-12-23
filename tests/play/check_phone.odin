// The phone check (see main.odin's header).
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "ps:core"
import "ps:play"
import "ps:tests/capture"

@(private = "file")
shown, shown_stopped: int

@(private = "file")
check_file :: proc(name: string) -> string {
	path, _ := filepath.join({os.get_env(core.env_name("DATA"), context.temp_allocator), "check", name}, context.temp_allocator)
	return path
}

@(private = "file")
check_read :: proc(name: string) -> string {
	text, _ := os.read_entire_file(check_file(name), context.temp_allocator)
	return string(text)
}

// The app's next start, the scene under way having left this record ("" for
// none); the scene it plays now, -1 for the launcher.
@(private = "file")
check_next :: proc(scene: int, record: string, failure := "") -> int {
	if record != "" {_ = os.write_entire_file(check_file(fmt.tprintf("scene%d.tsv", scene)), transmute([]u8)record)}
	if failure != "" {play.check_failed(failure)}
	play.check_playing = false
	if !play.check_resume() {return -1}
	log, _ := os.lookup_env(core.env_name("PERF_LOG"), context.temp_allocator)
	base := filepath.base(log)
	n := -1
	for i in 0 ..< 100 {if base == fmt.tprintf("scene%d.tsv", i) {n = i}}
	return n
}

// A check goes on after every way a scene can end but the player's stop, and
// from a stop goes on where it was; the result says how each scene ended.
test_check :: proc() {
	name := "check"
	settings := [?]string{"PERF_FROM", "PERF_SECS", "PERF_TURNS", "PERF_LOG", "SW", "GSGPU"}
	defer {
		for s in settings {os.unset_env(core.env_name(s))}
		os.set_env(core.env_name("SW"), "1")
		core.back_relaunch, play.check_playing, play.check_disc = false, false, ""
		play.check_asset, play.check_show = nil, nil
	}
	play.check_show = proc(stopped: bool) {
		shown += 1
		if stopped {shown_stopped += 1}
	}
	check(name, !play.check_begin(), "a check without scenes began")
	play.check_asset = proc(name, path: string) -> bool {return os.write_entire_file(path, transmute([]u8)name) == nil}

	WHOLE :: "turn\thints,cores,vu1\nframes\t240\nrate\t59.90\nontime\t99.0\nwork\t9.00\np95\t10.00\nmax\t11.00\npart\tGPU 8.00\npart\tVU1 7.00\nturn\t*\nvblanks\t300\nend\tmeasured\n"
	NONE :: "turn\thints,cores,vu1\nframes\t0\nturn\t*\nvblanks\t9\nend\t%s\n"
	check(name, play.check_begin() && play.check_playing && strings.has_suffix(play.check_disc, "windward.iso"), "the first scene is not set to play")
	check(name, check_next(0, WHOLE) == 1, "no second scene after a measured one")
	// The player closes the app: shown, and nothing plays by itself.
	check(name, check_next(1, fmt.tprintf(NONE, "closed")) == -1 && shown == 1 && shown_stopped == 1, "a closed app did not stop the check")
	text := check_read("result.txt")
	check(name, strings.contains(text, "59.90 frames a second") && strings.contains(text, "the app was closed during it") && strings.contains(text, "Stopped at scene 2"), text)
	check(name, check_next(1, "") == -1 && shown == 1, "a stopped check went on by itself")
	// Asked to go on, it plays the same scene again.
	check(name, play.check_begin() && !os.exists(check_file("scene1.tsv")) && os.exists(check_file("scene0.tsv")), "a stopped check did not go on")
	check(name, check_next(1, fmt.tprintf(NONE, "skipped")) == 2, "no next scene after a skipped one")
	check(name, check_next(2, "") == 3, "no next scene after one that died")
	check(name, check_next(3, fmt.tprintf(NONE, "unknown"), "a fault") == 4, "no next scene after a failed one")
	check(name, check_next(4, WHOLE) == -1 && shown == 2 && shown_stopped == 1, "the last scene did not end the check")
	text = check_read("result.txt")
	for want in ([?]string{"skipped by the player", "ended without a record", "failed: a fault", "ended early (unknown) after 9 fields"}) {
		check(name, strings.contains(text, want), fmt.tprintf("no %q in\n%s", want, text))
	}
	check(name, !os.exists(check_file("plan")), "a finished check left its plan")
	// A plan of another version starts from the beginning.
	_ = os.write_entire_file(check_file("plan"), transmute([]u8)string("6 1 0"))
	check(name, !play.check_resume(), "another version's plan was followed")
}

// A recorded run: its turns, there and back, are one row block each, it ends
// by itself when their time is up, and one ended before that says why.
test_perf_record :: proc() {
	name := "perf_record"
	self, _ := os.get_executable_path(context.temp_allocator)
	iso, _ := filepath.join({tmp, "perf.iso"}, context.temp_allocator)
	log, _ := filepath.join({tmp, "perf.tsv"}, context.temp_allocator)
	_ = os.write_entire_file(iso, ps2_show_disc())
	set :: proc(n, v: string) {os.set_env(core.env_name(n), v)}
	set("PERF_LOG", log)
	set("PERF_FROM", "5")
	set("PERF_SECS", "0.2")
	set("PERF_TURNS", "off;hints;off")
	set("PACE", "60")
	frames := os.get_env(core.env_name("FRAMES"), context.temp_allocator)
	defer {
		for n in ([?]string{"PERF_LOG", "PERF_FROM", "PERF_SECS", "PERF_TURNS", "PACE"}) {os.unset_env(core.env_name(n))}
		set("FRAMES", frames)
	}
	play_it :: proc(name, self, iso, log: string) -> string {
		_ = os.remove(log)
		_, _, errs, err := capture.exec({command = {self, iso}}, context.temp_allocator)
		text, rerr := os.read_entire_file(log, context.temp_allocator)
		check(name, err == nil && rerr == nil, fmt.tprintf("no record, stderr:\n%s", errs))
		return string(text)
	}
	os.unset_env(core.env_name("FRAMES"))
	t := time.tick_now()
	text := play_it(name, self, iso, log)
	check(name, strings.count(text, "turn\toff\n") == 1 && strings.count(text, "turn\thints\n") == 1 && strings.count(text, "\nrate\t") == 2 && strings.contains(text, "end\tmeasured\n"), text)
	check(name, time.tick_since(t) < 30 * time.Second, "the record's time did not end the run")
	set("FRAMES", "3")
	text = play_it(name, self, iso, log)
	check(name, strings.contains(text, "end\tframes\n") && !strings.contains(text, "rate\t") && strings.contains(text, "vblanks\t"), text)
}
