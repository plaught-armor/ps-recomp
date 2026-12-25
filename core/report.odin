// A record of the game under way that is always kept, for a player's report
// (play/report.odin): the last REPORT_SECONDS of it, a row a second, and the
// moments it stood still. The game's thread adds to it once a vblank
// (perf_frame); any thread may read it.
#+build !wasm32
package core

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

@(private = "file")
REPORT_SECONDS :: 600
// The last ones are told second by second, those before them ten at a time.
@(private = "file")
REPORT_CLOSE :: 60
@(private = "file")
REPORT_TEN :: 10
// The parts of a frame a console times (report_parts_hook).
REPORT_PARTS :: 14
// A frame this many times its length, and this long, is a stop the player sees.
@(private = "file")
REPORT_STOP :: 2.5
@(private = "file")
REPORT_STOP_MS :: 40
@(private = "file")
REPORT_STOPS :: 24

@(private = "file")
Report_Second :: struct {
	at:       f64, // when it ended, in seconds of play
	secs:     f64, // how long it was
	due:      f64, // the time its vblanks stand for, in seconds
	frames:   int,
	skipped:  int, // vblanks skipped through (report_skipping): in no other count but parts, work and gap
	skip_s:   f64, // how long that took
	late:     int,
	dry:      int, // times the sound ran out
	work:     f64, // ms, summed
	worst:    f64, // ms, the longest work
	gap:      f64, // ms, the longest from a frame to the next
	parts:    [REPORT_PARTS]f64, // ms, summed
	mhz:      int, // the clock of the game's core
	heat:     i32,
}

@(private = "file")
Report_Stop :: struct {
	at, ms: f64,
}

@(private = "file")
kept: struct {
	lock:    sync.Mutex,
	seconds: [REPORT_SECONDS]Report_Second,
	n:       int, // seconds in all; the last REPORT_SECONDS are kept
	now:     Report_Second, // the one under way
	stops:   [REPORT_STOPS]Report_Stop,
	stopped: int, // in all
	all:     Report_Second, // the whole run
	last:    time.Tick, // the last frame
	at:      f64, // seconds of play so far
	away:    int, // times the player was away
	away_s:  f64,
	dry:     int, // audio.stats.dry when last read
	parts:   [REPORT_PARTS]f64, // the parts' totals when last read
	fast_s:  f64, // seconds the player fast-forwarded, and the console's in them
	fast_due: f64,
}

// A console's own: the names of the parts of a frame it times, "" for none,
// and each one's time since the start in ms. nil times none.
report_parts_hook: proc() -> (names: [REPORT_PARTS]string, ms: [REPORT_PARTS]f64)

// A console's own lines on the whole run, nil none.
report_lines_hook: proc(b: ^strings.Builder)

// The game's thread, once a vblank (perf_frame).
@(private)
report_frame :: proc(work, field: time.Duration, late: bool) {
	if !report_on {return}
	now := time.tick_now()
	sync.guard(&kept.lock)
	if kept.last == {} {
		kept.last = now
		if report_parts_hook != nil {_, kept.parts = report_parts_hook()}
		return
	}
	gap := time.duration_milliseconds(time.tick_diff(kept.last, now))
	kept.last = now
	kept.at += gap / 1000
	s := &kept.now
	ms := time.duration_milliseconds(work)
	s.secs += gap / 1000
	if report_skipping {
		s.skipped += 1
		s.skip_s += gap / 1000
		if fast_on {
			kept.fast_s += gap / 1000
			kept.fast_due += time.duration_seconds(field) * FAST_MAX
		}
	} else {
		s.due += time.duration_seconds(field)
	}
	s.frames += 1
	s.late += 1 if late else 0
	s.work += ms
	s.worst = max(s.worst, ms)
	s.gap = max(s.gap, gap)
	if gap >= REPORT_STOP_MS && gap >= REPORT_STOP * time.duration_milliseconds(field) {
		kept.stops[kept.stopped % REPORT_STOPS] = {kept.at, gap}
		kept.stopped += 1
	}
	if s.secs < 1 {return}
	s.at = kept.at
	// Another reader may have started the count again.
	dry := audio.stats.dry
	s.dry = dry - kept.dry if dry >= kept.dry else dry
	kept.dry = dry
	if report_parts_hook != nil {
		_, parts := report_parts_hook()
		s.parts = parts - kept.parts
		kept.parts = parts
	}
	s.mhz = report_mhz()
	// The phone is asked now and then only: it is a call to another process.
	s.heat = perf_heat()[0] if kept.n % REPORT_TEN == 0 else kept.seconds[(kept.n - 1) % REPORT_SECONDS].heat
	report_add(&kept.all, s^)
	kept.seconds[kept.n % REPORT_SECONDS] = s^
	kept.n += 1
	s^ = {}
}

// The game stood still for d and that is no fault: the player was away, or
// had Back's question up.
@(private)
report_away :: proc(d: time.Duration) {
	if !report_on {return}
	sync.guard(&kept.lock)
	kept.away += 1
	kept.away_s += time.duration_seconds(d)
	if kept.last != {} {kept.last = time.tick_add(kept.last, d)}
}

@(private = "file")
report_add :: proc(to: ^Report_Second, s: Report_Second) {
	to.at = s.at
	to.secs += s.secs
	to.due += s.due
	to.frames += s.frames
	to.skipped += s.skipped
	to.skip_s += s.skip_s
	to.late += s.late
	to.dry += s.dry
	to.work += s.work
	to.worst = max(to.worst, s.worst)
	to.gap = max(to.gap, s.gap)
	to.parts += s.parts
	to.mhz = max(to.mhz, s.mhz)
	to.heat = max(to.heat, s.heat)
}

// What the record holds, as text.
report_text :: proc(allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	sync.guard(&kept.lock)
	if kept.n == 0 {
		fmt.sbprintfln(&b, "Played %.1f s", kept.at)
		return strings.to_string(b)
	}
	names: [REPORT_PARTS]string
	if report_parts_hook != nil {names, _ = report_parts_hook()}
	fmt.sbprintfln(&b, "Played %s, away %d times for %.0f s", report_clock(kept.at), kept.away, kept.away_s)
	// Of the time that was not skipped through; none below a tenth of a second.
	speed :: proc(s: Report_Second) -> f64 {
		secs := s.secs - s.skip_s
		return 100 * s.due / secs if secs > 0.1 else 100
	}
	from := max(kept.n - REPORT_SECONDS, 0)
	close: Report_Second
	for i in max(kept.n - REPORT_CLOSE, 0) ..< kept.n {report_add(&close, kept.seconds[i % REPORT_SECONDS])}
	fmt.sbprintfln(&b, "Speed %.1f%% of the console's; the last minute %.1f%%", speed(kept.all), speed(close))
	if kept.all.skipped > 0 {fmt.sbprintfln(&b, "Skipped through loads and black screens: %.0f s of them in %.0f s", f64(kept.all.skipped) / 60, kept.all.skip_s)}
	fmt.sbprintfln(&b, "Late %.1f%% of the time; sound ran out %d times", 100 * f64(kept.all.late) / f64(max(kept.all.frames, 1)), kept.all.dry)
	fmt.sbprintf(&b, "Stood still %d times", kept.stopped)
	for i in max(kept.stopped - REPORT_STOPS, 0) ..< kept.stopped {
		s := kept.stops[i % REPORT_STOPS]
		fmt.sbprintf(&b, "%s %.0f ms at %s", ":" if i == max(kept.stopped - REPORT_STOPS, 0) else ",", s.ms, report_clock(s.at))
	}
	if kept.fast_s > 0 {fmt.sbprintf(&b, "\nFast-forwarded for %.0f s, at %.1f times the console's speed", kept.fast_s, kept.fast_due / kept.fast_s)}
	if report_lines_hook != nil {
		fmt.sbprintln(&b)
		report_lines_hook(&b)
	}
	fmt.sbprint(&b, "\n\nTime, speed %, skipped, late, work ms (worst), longest wait ms, sound out, MHz, heat")
	for n in names {if n != "" {fmt.sbprintf(&b, ", %s", n)}}
	fmt.sbprintln(&b)
	line :: proc(b: ^strings.Builder, s: Report_Second, names: [REPORT_PARTS]string) {
		n := f64(max(s.frames, 1))
		fmt.sbprintf(b, "%s %.0f %d %d %.1f (%.0f) %.0f %d %d %d", report_clock(s.at), speed(s), s.skipped, s.late, s.work / n, s.worst, s.gap, s.dry, s.mhz, s.heat)
		for name, i in names {if name != "" {fmt.sbprintf(b, " %.1f", s.parts[i] / n)}}
		fmt.sbprintln(b)
	}
	for i := from; i < kept.n; {
		s: Report_Second
		step := REPORT_TEN if i + REPORT_TEN <= kept.n - REPORT_CLOSE else 1
		for k in 0 ..< step {report_add(&s, kept.seconds[(i + k) % REPORT_SECONDS])}
		line(&b, s, names)
		i += step
	}
	return strings.to_string(b)
}

@(private = "file")
report_clock :: proc(at: f64) -> string {
	return fmt.tprintf("%d:%02d", int(at) / 60, int(at) % 60)
}

@(private = "file")
report_mhz :: proc() -> int {
	when ODIN_PLATFORM_SUBTARGET == .Android {
		return perf_core_mhz()
	} else {
		return 0
	}
}
