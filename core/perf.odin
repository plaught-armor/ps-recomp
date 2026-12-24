// A record of what a run got, for "Check this phone" (play/check.odin), and
// the calls a game's threads make of the host's helps (perf_android.odin;
// other hosts need none: perf_wait sleeps).
//
// PERF_LOG=<file> records the run from vblank PERF_FROM on, for PERF_SECS
// seconds, else to the end, and writes it as the run ends (perf_end).
// PERF_TURNS splits it: a list of settings separated by ";", each a PERF
// list, that take turns of PERF_SECS each, the first PERF_SETTLE of every one
// not counted. Naming a setting twice, A;B;B;A, evens out what drifts over
// the run, as a phone's clock does; the two halves are one row of the record.
// A console takes the words of a turn that are its own through perf_turn_hook.
//
// A slow run reaches PERF_FROM late, so PERF_FROM_MAX bounds the wait: every
// run that is left alone is measured, however slow, in a known time.
#+build !wasm32
package core

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:time"
import "ps:core/coldsort"

// A turn's start that is not counted: clocks and queues settle.
@(private = "file")
PERF_SETTLE :: time.Second

// The longest a recorded run waits for vblank PERF_FROM.
@(private = "file")
PERF_FROM_MAX :: 4 * time.Second

@(private)
MAX_CPUS :: 64

// What one setting got, over all its turns.
@(private = "file")
Perf_Run :: struct {
	spec:   string,
	work:   [dynamic]f32, // ms, each frame
	late:   int, // frames past their time
	secs:   f64,
	cores:  [MAX_CPUS]int, // frames the game's thread ended on each core
	clocks: [2]int, // the sum of its core's clock in MHz, and the readings
	limit:  int, // the lowest clock the phone allowed that core, MHz
	parts:  [dynamic]Perf_Part,
}

@(private = "file")
Perf_Part :: struct {
	name: string,
	ms:   f64,
}

@(private = "file")
rec: struct {
	path:     string, // PERF_LOG, "" for no record
	from:     u64,
	secs:     time.Duration,
	turns:    []string,
	turn:     int, // under way
	runs:     [dynamic]Perf_Run,
	seen:     u64, // vblanks
	first:    time.Tick, // the first one's time
	turned:   time.Tick, // when the turn began
	open:     bool, // the turn is being counted
	began:    time.Tick, // since then
	last:     time.Tick,
	marks:    [dynamic]Perf_Part, // the parts' totals then
	readings: int,
	heat:     [2]i32, // the thermal status, first and worst
	room:     [2]f32, // the thermal headroom, first and last
	gaps:     int, // times the game stood still (perf_gap)
	gap_s:    f64,
	ready_s:  f64, // from the app's start to the game's
	why:      string,
}

// When the app started (play/main_android.odin), so a record says how long
// the game took to be ready.
perf_launched: time.Tick

// Called as a turn begins, with its setting, on the game's thread.
perf_turn_hook: proc(spec: string)

// Called at a turn's start and end: add each part's time since the run
// started (perf_part). nil records none.
perf_parts_hook: proc()

// Read the settings. The game's own thread calls it, before it makes any
// other, with the window it plays in.
perf_init :: proc() {
	perf_help_init()
	if path := env("PERF_LOG"); path != "" {
		rec.path = strings.clone(path)
		rec.from = strconv.parse_u64(env("PERF_FROM")) or_else 0
		rec.secs = time.Duration((strconv.parse_f64(env("PERF_SECS")) or_else 0) * f64(time.Second))
		if spec := env("PERF_TURNS"); spec != "" && rec.secs > 0 {
			rec.turns = strings.split(strings.clone(spec), ";")
		} else {
			rec.turns = make([]string, 1)
			rec.turns[0] = strings.clone(env("PERF"))
		}
		if perf_launched != {} {rec.ready_s = time.duration_seconds(time.tick_since(perf_launched))}
	}
	perf_thread()
}

// The game's thread, once a vblank: what its work took, of the time a vblank
// lasts, and whether it ended after it was due.
perf_frame :: proc(work, field: time.Duration, late: bool) {
	perf_help_frame(work, field)
	report_frame(work, field, late)
	if rec.path == "" || rec.turn >= len(rec.turns) {return}
	now := time.tick_now()
	rec.seen += 1
	if rec.first == {} {
		rec.first = now
		perf_turn_begin(now)
	}
	if !rec.open {
		ready := time.tick_diff(rec.turned, now) >= PERF_SETTLE
		if rec.turn == 0 {ready = rec.seen >= rec.from || time.tick_diff(rec.first, now) >= PERF_FROM_MAX}
		if ready {
			if rec.turn == 0 {rec.heat, rec.room = perf_heat(), perf_room()}
			rec.open, rec.began, rec.last = true, now, now
			perf_totals(&rec.marks)
		}
		return
	}
	r := perf_run(rec.turns[rec.turn])
	append(&r.work, f32(time.duration_milliseconds(work)))
	rec.last = now
	if late {r.late += 1}
	when ODIN_OS == .Linux {
		cpu: u32
		if linux.getcpu(&cpu, nil) == .NONE && cpu < MAX_CPUS {
			r.cores[cpu] += 1
			// Files read a second, not once a frame.
			if len(r.work) % 60 == 0 {
				if mhz := cpu_mhz(int(cpu), "scaling_cur_freq"); mhz > 0 {
					r.clocks[0] += mhz
					r.clocks[1] += 1
				}
				if mhz := cpu_mhz(int(cpu), "scaling_max_freq"); mhz > 0 {r.limit = min(r.limit, mhz) if r.limit > 0 else mhz}
				rec.heat[1] = max(rec.heat[1], perf_heat()[0])
				rec.room[1] = perf_room()[0]
			}
		}
	}
	if rec.secs > 0 && time.tick_diff(rec.began, now) >= rec.secs {
		perf_turn_close()
		rec.turn += 1
		if rec.turn < len(rec.turns) {perf_turn_begin(now)}
	}
}

// Whether every turn has had its time: the run is over (frames_done).
perf_done :: proc() -> bool {
	return rec.path != "" && rec.secs > 0 && rec.turn >= len(rec.turns)
}

// The game stood still for d and its next frame is no measure: the player
// had Back's question up, or the app was away.
perf_gap :: proc(d: time.Duration) {
	report_away(d)
	if rec.path == "" {return}
	rec.gaps += 1
	rec.gap_s += time.duration_seconds(d)
	rec.first = time.tick_add(rec.first, d) if rec.first != {} else rec.first
	rec.turned = time.tick_add(rec.turned, d)
	rec.began = time.tick_add(rec.began, d)
}

// Whether the run is recorded, so a console times its parts for it.
perf_recording :: proc() -> bool {return rec.path != ""}

// Why the run ends, for the record: the first reason given stays.
perf_why :: proc(why: string) {
	if rec.path != "" && rec.why == "" {rec.why = strings.clone(why)}
}

@(private = "file")
adding: ^[dynamic]Perf_Part

// A part's time since the run started, from perf_parts_hook.
perf_part :: proc(name: string, ms: f64) {
	if adding != nil {append(adding, Perf_Part{strings.clone(name), ms})}
}

@(private = "file")
perf_totals :: proc(to: ^[dynamic]Perf_Part) {
	for p in to {delete(p.name)}
	clear(to)
	adding = to
	if perf_parts_hook != nil {perf_parts_hook()}
	adding = nil
}

@(private = "file")
perf_run :: proc(spec: string) -> ^Perf_Run {
	for &r in rec.runs {if r.spec == spec {return &r}}
	append(&rec.runs, Perf_Run{spec = spec, work = make([dynamic]f32, 0, 1024)})
	return &rec.runs[len(rec.runs) - 1]
}

@(private = "file")
perf_turn_begin :: proc(now: time.Tick) {
	rec.open, rec.turned = false, now
	if env("PERF_TURNS") == "" {return}
	perf_help_set(rec.turns[rec.turn])
	if perf_turn_hook != nil {perf_turn_hook(rec.turns[rec.turn])}
}

// Take the open turn's time and parts into its run.
@(private = "file")
perf_turn_close :: proc() {
	if !rec.open {return}
	rec.open = false
	r := perf_run(rec.turns[rec.turn])
	r.secs += time.duration_seconds(time.tick_diff(rec.began, rec.last))
	now: [dynamic]Perf_Part
	perf_totals(&now)
	defer delete(now)
	parts: for p in now {
		ms := p.ms
		for m in rec.marks {if m.name == p.name {ms -= m.ms}}
		for &q in r.parts {
			if q.name == p.name {
				q.ms += ms
				continue parts
			}
		}
		append(&r.parts, Perf_Part{p.name, ms})
	}
}

// Write the record, NAME<TAB>value rows, when there is one (exit): a "turn"
// row and its rows for each setting, then those of the whole run.
perf_end :: proc() {
	if rec.path == "" {return}
	path := rec.path
	if rec.turn < len(rec.turns) {perf_turn_close()}
	rec.path = ""
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	for &r in rec.runs {
		n := len(r.work)
		fmt.sbprintfln(&b, "turn\t%s", r.spec)
		fmt.sbprintfln(&b, "frames\t%d", n)
		if n == 0 || r.secs <= 0 {continue}
		work := r.work[:]
		sum: f64
		for w in work {sum += f64(w)}
		coldsort.sort(work)
		fmt.sbprintfln(&b, "rate\t%.2f", f64(n) / r.secs)
		fmt.sbprintfln(&b, "ontime\t%.1f", 100 * f64(n - r.late) / f64(n))
		fmt.sbprintfln(&b, "work\t%.2f", sum / f64(n))
		fmt.sbprintfln(&b, "p95\t%.2f", work[n * 95 / 100])
		fmt.sbprintfln(&b, "max\t%.2f", work[n - 1])
		for k, i in r.cores {
			if k > 0 {fmt.sbprintfln(&b, "core\t%d %.0f%% %d", i, 100 * f64(k) / f64(n), cpu_mhz(i, "cpuinfo_max_freq"))}
		}
		if r.clocks[1] > 0 {fmt.sbprintfln(&b, "mhz\t%d", r.clocks[0] / r.clocks[1])}
		if r.limit > 0 {fmt.sbprintfln(&b, "limit\t%d", r.limit)}
		for p in r.parts {fmt.sbprintfln(&b, "part\t%s %.2f", p.name, p.ms / f64(n))}
	}
	fmt.sbprintln(&b, "turn\t*")
	fmt.sbprintfln(&b, "vblanks\t%d", rec.seen)
	fmt.sbprintfln(&b, "end\t%s", rec.why if rec.why != "" else "unknown")
	if rec.gaps > 0 {fmt.sbprintfln(&b, "away\t%d %.1f", rec.gaps, rec.gap_s)}
	fmt.sbprintfln(&b, "heat\t%d %d", rec.heat[0], rec.heat[1])
	fmt.sbprintfln(&b, "room\t%.2f %.2f", rec.room[0], rec.room[1])
	fmt.sbprintfln(&b, "helps\t%s", perf_help_text())
	fmt.sbprintfln(&b, "ready\t%.1f", rec.ready_s)
	fmt.sbprintfln(&b, "session\t%s", "yes" if perf_help_session() else "no")
	if err := write_file_atomic(path, b.buf[:]); err != nil {fmt.eprintln("perf: cannot write", path, err)}
}

// A core's clock in MHz as the kernel's file gives it, 0 when it is not
// ours to read.
@(private)
cpu_mhz :: proc(cpu: int, file: string) -> int {
	path := fmt.tprintf("/sys/devices/system/cpu/cpu%d/cpufreq/%s", cpu, file)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return 0}
	return (strconv.parse_int(strings.trim_space(string(data))) or_else 0) / 1000
}

// The clock of the core this thread is on, in MHz; 0 unknown.
@(private)
perf_core_mhz :: proc() -> int {
	when ODIN_OS == .Linux {
		cpu: u32
		if linux.getcpu(&cpu, nil) == .NONE {return cpu_mhz(int(cpu), "scaling_cur_freq")}
	}
	return 0
}

// The cores with each one's fastest clock, as "4x1704 4x2367 1x2914 MHz".
perf_cores_text :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	last, run := -1, 0
	for i in 0 ..= MAX_CPUS {
		mhz := cpu_mhz(i, "cpuinfo_max_freq") if i < MAX_CPUS else 0
		if mhz != last && run > 0 {fmt.sbprintf(&b, "%dx%d ", run, last)}
		if mhz != last {last, run = mhz, 0}
		if mhz == 0 {break}
		run += 1
	}
	return fmt.tprintf("%sMHz", strings.to_string(b)) if strings.builder_len(b) > 0 else "clocks not shown"
}

when ODIN_PLATFORM_SUBTARGET != .Android {
	perf_thread :: proc() {}
	perf_thread_end :: proc() {}
	perf_wait :: proc(due: time.Tick) {
		if d := time.tick_diff(time.tick_now(), due); d > 0 {time.sleep(d)}
	}
	@(private)
	perf_help_init :: proc() {}
	@(private)
	perf_help_set :: proc(spec: string) {}
	@(private)
	perf_help_frame :: proc(work, field: time.Duration) {}
	@(private)
	perf_help_text :: proc() -> string {return "none"}
	@(private)
	perf_help_session :: proc() -> bool {return false}
	@(private)
	perf_heat :: proc() -> [2]i32 {return -1}
	@(private)
	perf_room :: proc() -> [2]f32 {return -1}
}
