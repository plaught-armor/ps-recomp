// The report on a game, for a player to share when something went wrong: what
// it is, the phone, the settings, how fast it ran second by second
// (core/report.odin) and what the player printed. Kept in <data>/report/last.txt,
// written again every REPORT_EVERY while the game runs and as it ends, so one
// the phone closed has its report too. Nothing is sent: Android's app shows the
// text, and the player shares it (PlayActivity).
//
// It names the game, but none of the player's folders (report_clean).
//
// Android keeps one always; elsewhere REPORT=1 does.
#+build !wasi
#+build !wasm32
package play

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "ps:core"

@(private = "file")
REPORT_EVERY :: 10 * time.Second

@(private = "file")
report: struct {
	lock:  sync.Mutex, // one writer at a time
	path:  string,
	game:  string, // the line that names it
	disc:  string, // its image
	set:   string, // the line of its settings
}

// What the player printed, its first lines and its last (stderr_android.odin);
// nil where a terminal has it.
report_log: proc(allocator := context.temp_allocator) -> string

// Where the last game's report is; ok false with none.
report_last :: proc() -> (path: string, ok: bool) {
	data := core.data_dir(context.temp_allocator) or_return
	path, _ = filepath.join({data, "report", "last.txt"}, context.temp_allocator)
	return path, os.exists(path)
}

// A game starts: keep its report from now on.
report_begin :: proc(disc, system, serial: string) {
	if check_playing || compat_child() || ODIN_PLATFORM_SUBTARGET != .Android && core.env("REPORT") != "1" {return}
	path, _ := report_last()
	if path == "" {return}
	if err := core.make_dir_all(filepath.dir(path)); err != nil && !os.is_dir(filepath.dir(path)) {
		fmt.eprintln("report: cannot make", filepath.dir(path), err)
		return
	}
	title, n := disc_name(image_name(disc))
	report.path = strings.clone(path)
	report.disc = strings.clone(disc)
	report.game = fmt.aprintf("%s%s, %s, %s", title if title != "" else "A game", fmt.tprintf(", disc %d", n) if n > 1 else "", system, serial if serial != "" else "no serial")
	b := strings.builder_make()
	fmt.sbprint(&b, "Settings")
	names := core.SETTING_NAMES
	for k in names {
		if v := core.env(k); v != "" {fmt.sbprintf(&b, " %s=%s", k, v)}
	}
	if strings.builder_len(b) == len("Settings") {fmt.sbprint(&b, " as they come")}
	report.set = strings.to_string(b)
	core.report_on = true
	core.report_hook = report_end
	if thread.create_and_start(report_keep, self_cleanup = true) == nil {fmt.eprintln("report: no thread; it is written as the game ends")}
}

@(private = "file")
report_keep :: proc() {
	for {
		time.sleep(REPORT_EVERY)
		_ = report_write("the game was running")
		free_all(context.temp_allocator)
	}
}

// The process ends (core.exit).
@(private = "file")
report_end :: proc(code: int, reason: string) {
	_ = report_write("it was left" if code == 0 else fmt.tprintf("an error: %s", reason) if reason != "" else "an error")
}

// Write the report as it is now; how says what the game was doing. Any thread.
report_write :: proc(how: string) -> bool {
	if report.path == "" {return false}
	sync.guard(&report.lock)
	text := report_make(how)
	// Not synced to storage, which would hold up a game reading its disc.
	tmp := fmt.tprintf("%s%s", report.path, core.ATOMIC_TMP)
	if os.write_entire_file(tmp, transmute([]u8)text) != nil || os.rename(tmp, report.path) != nil {
		fmt.eprintln("report: cannot write", report.path)
		return false
	}
	return true
}

@(private = "file")
report_make :: proc(how: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	y, m, d := time.date(time.now())
	fmt.sbprintfln(&b, "ps-recomp report, %d-%02d-%02d", y, int(m), d)
	fmt.sbprintfln(&b, "Game %s", report.game)
	fmt.sbprintfln(&b, "When this was written: %s", how)
	check_facts(&b)
	fmt.sbprintln(&b, report.set)
	// The memory it has, of the phone's.
	if text, err := os.read_entire_file("/proc/self/status", context.temp_allocator); err == nil {
		rest := string(text)
		fmt.sbprint(&b, "Memory")
		for line in strings.split_lines_iterator(&rest) {
			for k in ([?]string{"VmHWM:", "VmRSS:", "VmSwap:"}) {
				if strings.has_prefix(line, k) {fmt.sbprintf(&b, " %s %s", k[2:len(k) - 1], strings.trim_space(line[len(k):]))}
			}
		}
		fmt.sbprintln(&b)
	}
	fmt.sbprintln(&b)
	strings.write_string(&b, core.report_text())
	if report_log != nil {
		data, _ := core.data_dir(context.temp_allocator)
		fmt.sbprintf(&b, "\nLog\n%s\n", report_clean(report_log(), report.disc, data))
	}
	return strings.to_string(b)
}

// The text without the player's folders: disc's own is "...", the app's "app:",
// and a line's rest from any other path of the phone's storage on is dropped.
report_clean :: proc(text, disc, data: string, allocator := context.temp_allocator) -> string {
	out := text
	if data != "" {out, _ = strings.replace_all(out, data, "app:", context.temp_allocator)}
	if dir := filepath.dir(disc); len(dir) > 1 {out, _ = strings.replace_all(out, strings.concatenate({dir, "/"}, context.temp_allocator), ".../", context.temp_allocator)}
	b := strings.builder_make(allocator)
	for line in strings.split_lines_iterator(&out) {
		cut := len(line)
		for root in ([?]string{"/storage/", "/sdcard", "/mnt/", "/home/", "content://", "/Users/"}) {
			if at := strings.index(line, root); at >= 0 {cut = min(cut, at)}
		}
		if strings.builder_len(b) > 0 {strings.write_byte(&b, '\n')}
		strings.write_string(&b, line[:cut])
		if cut < len(line) {strings.write_string(&b, "(a file)")}
	}
	return strings.to_string(b)
}
