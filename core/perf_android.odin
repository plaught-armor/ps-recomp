#+build linux:android
// What an app can ask of a phone that a game's threads need, and a record of
// what a run got. A phone's clock governor sees a thread that works 8 ms and
// sleeps 8 as half idle, and answers with a lower clock or a small core: the
// same work then takes twice as long and the frame is late. Each help has a
// name in the PERF setting, a comma-separated list; unset is PERF_DEFAULT,
// "off" none:
//
//   hints      a performance hint session (ADPF, Android 13): the game's
//              threads, the time a frame may take and the time each took
//   cores      the game's threads run on the big cores only
//   spin       the end of a frame's wait is spent awake (PERF_SPIN), so the
//              thread neither oversleeps nor leaves its core
//   sustained  the window asks for a clock the phone can hold for long
//   rate       the window tells the display the game's rate
//
// PERF_LOG=<file> records the run from vblank PERF_FROM on (perf_end), for
// "Check this phone" (play/check_android.odin).
package core

import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:time"
import sdl "vendor:sdl2"
import "ps:core/coldsort"

@(private = "file")
Perf_Help :: enum {
	Hints,
	Cores,
	Spin,
	Sustained,
	Rate,
}

@(private = "file")
PERF_NAMES := [Perf_Help]string {
	.Hints     = "hints",
	.Cores     = "cores",
	.Spin      = "spin",
	.Sustained = "sustained",
	.Rate      = "rate",
}

@(private = "file")
PERF_DEFAULT :: "hints,cores,rate"

// How long before a frame is due the wait stays awake, with spin on.
@(private = "file")
PERF_SPIN :: 2 * time.Millisecond

// The message the activity sets the window's helps by (PlayActivity.WINDOW):
// bit 0 a sustained clock, bit 1 the frame rate.
ANDROID_WINDOW :: 0x8003

// Threads a session takes: the game, its GPU's, the bands' and the sound's.
@(private = "file")
PERF_THREADS :: 24

// Frames a record keeps, about 2 minutes.
@(private = "file")
PERF_FRAMES :: 8192

@(private = "file")
MAX_CPUS :: 64

@(private = "file")
Hint_Manager :: distinct rawptr
@(private = "file")
Hint_Session :: distinct rawptr
@(private = "file")
Thermal_Manager :: distinct rawptr

// libandroid's functions, newer than the oldest Android the app installs on:
// looked up by name, nil where the phone has none.
@(private = "file")
api: struct {
	hint_manager:  proc "c" () -> Hint_Manager,
	hint_session:  proc "c" (m: Hint_Manager, tids: [^]i32, n: c.size_t, target_ns: i64) -> Hint_Session,
	hint_target:   proc "c" (s: Hint_Session, ns: i64) -> c.int,
	hint_actual:   proc "c" (s: Hint_Session, ns: i64) -> c.int,
	hint_close:    proc "c" (s: Hint_Session),
	thermal:       proc "c" () -> Thermal_Manager,
	thermal_state: proc "c" (m: Thermal_Manager) -> i32,
	thermal_room:  proc "c" (m: Thermal_Manager, seconds: c.int) -> f32,
}

@(private = "file")
perf: struct {
	on:       bit_set[Perf_Help],
	ready:    bool,
	lock:     sync.Mutex,
	tids:     [PERF_THREADS]i32,
	n:        int,
	dirty:    bool, // tids changed since the session was made
	manager:  Hint_Manager,
	session:  Hint_Session,
	refused:  bool, // the phone gives no session: asked once
	target:   time.Duration,
	thermal:  Thermal_Manager,
	big:      [MAX_CPUS / 8]u8, // the big cores, a bit each
	has_big:  bool,
	log:      string, // PERF_LOG, "" for no record
	from:     u64,
	frames:   u64, // vblanks seen
	work:     []f32, // ms, each recorded frame
	kept:     int,
	late:     int, // frames past their time
	began:    time.Tick,
	ended:    time.Tick,
	cores:    [MAX_CPUS]int, // frames the game's thread ended on each core
	clocks:   [2]int, // the sum of its core's clock in MHz, and the readings
	heat:     [2]i32, // the thermal status, first and worst
	room:     [2]f32, // the thermal headroom, first and last
	parts:    [dynamic]Perf_Part,
	ready_s:  f64, // from the app's start to the game's
}

@(private = "file")
Perf_Part :: struct {
	name: string,
	ms:   f64,
}

// When the app started (play/main_android.odin), so a record says how long
// the game took to be ready.
perf_launched: time.Tick

// Read PERF and PERF_LOG. The game's own thread calls it, before it makes
// any other, with the window it plays in.
perf_init :: proc() {
	spec, set := env_lookup("PERF")
	if !set || spec == "" {spec = PERF_DEFAULT}
	names := PERF_NAMES
	for part in strings.split(spec, ",", context.temp_allocator) {
		word := strings.trim_space(part)
		found := word == "off" || word == ""
		for name, h in names {
			if name == word {
				perf.on += {h}
				found = true
			}
		}
		if !found {fmt.eprintfln("perf: %s: no help named %q", env_name("PERF"), word)}
	}
	if lib, ok := dynlib.load_library("libandroid.so", false, context.temp_allocator); ok {
		api.hint_manager = auto_cast symbol(lib, "APerformanceHint_getManager")
		api.hint_session = auto_cast symbol(lib, "APerformanceHint_createSession")
		api.hint_target = auto_cast symbol(lib, "APerformanceHint_updateTargetWorkDuration")
		api.hint_actual = auto_cast symbol(lib, "APerformanceHint_reportActualWorkDuration")
		api.hint_close = auto_cast symbol(lib, "APerformanceHint_closeSession")
		api.thermal = auto_cast symbol(lib, "AThermal_acquireManager")
		api.thermal_state = auto_cast symbol(lib, "AThermal_getCurrentThermalStatus")
		api.thermal_room = auto_cast symbol(lib, "AThermal_getThermalHeadroom")
	}
	if api.hint_manager != nil && api.hint_session != nil && api.hint_actual != nil && api.hint_close != nil {
		perf.manager = api.hint_manager()
	}
	if api.thermal != nil && api.thermal_state != nil {perf.thermal = api.thermal()}
	perf.has_big = big_cores(&perf.big)
	flags: i32
	if .Sustained in perf.on {flags |= 1}
	if .Rate in perf.on {flags |= 2}
	if flags != 0 && sdl.AndroidSendMessage(ANDROID_WINDOW, flags) != 0 {
		fmt.eprintln("perf: cannot ask the window's helps:", sdl.GetError())
	}
	fmt.eprintfln("perf: %v; hint sessions %s, big cores %s", perf.on, "yes" if perf.manager != nil else "no", mask_text(perf.big) if perf.has_big else "unknown")
	if perf.log = strings.clone(env("PERF_LOG")); perf.log != "" {
		perf.from = strconv.parse_u64(env("PERF_FROM")) or_else 0
		perf.work = make([]f32, PERF_FRAMES)
	}
	perf.ready_s = time.duration_seconds(time.tick_since(perf_launched))
	perf.ready = true
	perf_thread()
}

// A thread the game waits on each frame says so as it starts: it joins the
// hint session and, with cores, the big cores.
perf_thread :: proc() {
	if !perf.ready {return}
	tid := i32(linux.gettid())
	if .Cores in perf.on && perf.has_big {
		if _, err := linux.sched_setaffinity(0, size_of(perf.big), &perf.big); err != .NONE {
			fmt.eprintfln("perf: thread %d keeps every core: %v", tid, err)
		}
	}
	sync.guard(&perf.lock)
	if perf.n == PERF_THREADS {return}
	perf.tids[perf.n] = tid
	perf.n += 1
	perf.dirty = true
}

// A thread that ends leaves the session: a session with a thread that is
// gone is refused whole.
perf_thread_end :: proc() {
	tid := i32(linux.gettid())
	sync.guard(&perf.lock)
	for i in 0 ..< perf.n {
		if perf.tids[i] == tid {
			perf.n -= 1
			perf.tids[i] = perf.tids[perf.n]
			perf.dirty = true
			return
		}
	}
}

// The game's thread, once a vblank: what its work took, of the time a vblank
// lasts, and whether it ended after it was due.
perf_frame :: proc(work, field: time.Duration, late: bool) {
	if !perf.ready {return}
	if .Hints in perf.on {perf_session(work, field)}
	perf.frames += 1
	if perf.log == "" || perf.frames < perf.from {return}
	perf.ended = time.tick_now()
	if perf.kept == 0 && perf.began == {} {
		perf.began = perf.ended
		perf.heat = perf_heat()
		perf.room = perf_room()
		return
	}
	if perf.kept == len(perf.work) {return}
	perf.work[perf.kept] = f32(time.duration_milliseconds(work))
	perf.kept += 1
	if late {perf.late += 1}
	cpu: u32
	if linux.getcpu(&cpu, nil) == .NONE && cpu < MAX_CPUS {
		perf.cores[cpu] += 1
		// A file read a second, not one a frame.
		if perf.kept % 60 == 0 {
			if mhz := cpu_mhz(int(cpu), "scaling_cur_freq"); mhz > 0 {
				perf.clocks[0] += mhz
				perf.clocks[1] += 1
			}
			perf.heat[1] = max(perf.heat[1], perf_heat()[0])
			perf.room[1] = perf_room()[0]
		}
	}
}

// The session, made again when the threads or the vblank's length changed.
// Its target is four fifths of a vblank: at the whole of one the phone holds
// the clock at which frames only just miss.
@(private = "file")
perf_session :: proc(work, field: time.Duration) {
	if perf.manager == nil || perf.refused {return}
	sync.guard(&perf.lock)
	target := field * 4 / 5
	if perf.dirty || perf.session == nil {
		if perf.session != nil {api.hint_close(perf.session)}
		perf.session = api.hint_session(perf.manager, &perf.tids[0], c.size_t(perf.n), i64(target))
		perf.dirty, perf.target = false, target
		if perf.session == nil {
			perf.refused = true
			fmt.eprintfln("perf: the phone gave no hint session for %d threads", perf.n)
			return
		}
		fmt.eprintfln("perf: hint session, %d threads, target %.2f ms", perf.n, time.duration_milliseconds(target))
	} else if target != perf.target && api.hint_target != nil {
		api.hint_target(perf.session, i64(target))
		perf.target = target
	}
	if work > 0 {api.hint_actual(perf.session, i64(work))}
}

// Wait until due. With spin, the last PERF_SPIN awake.
perf_wait :: proc(due: time.Tick) {
	d := time.tick_diff(time.tick_now(), due)
	if .Spin not_in perf.on {
		if d > 0 {time.sleep(d)}
		return
	}
	if d > PERF_SPIN {time.sleep(d - PERF_SPIN)}
	for time.tick_diff(time.tick_now(), due) > 0 {spin_pause(0)}
}

// Whether the run is recorded, so a console times its parts for it.
perf_recording :: proc() -> bool {return perf.log != ""}

// The vblanks recorded.
perf_kept :: proc() -> int {return perf.kept}

// A part of a recorded frame's time, by name: a console adds its own before
// it quits.
perf_part :: proc(name: string, ms: f64) {
	append(&perf.parts, Perf_Part{strings.clone(name), ms})
}

// Write the record, NAME<TAB>value rows, when there is one (exit).
perf_end :: proc() {
	if perf.log == "" {return}
	path := perf.log
	perf.log = ""
	context.allocator = context.temp_allocator
	b := strings.builder_make()
	n := perf.kept
	secs := time.duration_seconds(time.tick_diff(perf.began, perf.ended))
	fmt.sbprintfln(&b, "frames\t%d", n)
	if n > 0 && secs > 0 {
		work := perf.work[:n]
		sum: f64
		for w in work {sum += f64(w)}
		coldsort.sort(work)
		fmt.sbprintfln(&b, "rate\t%.2f", f64(n) / secs)
		fmt.sbprintfln(&b, "ontime\t%.1f", 100 * f64(n - perf.late) / f64(n))
		fmt.sbprintfln(&b, "work\t%.2f", sum / f64(n))
		fmt.sbprintfln(&b, "p95\t%.2f", work[n * 95 / 100])
		fmt.sbprintfln(&b, "max\t%.2f", work[n - 1])
		for k, i in perf.cores {
			if k > 0 {fmt.sbprintfln(&b, "core\t%d %.0f%% %d", i, 100 * f64(k) / f64(n), cpu_mhz(i, "cpuinfo_max_freq"))}
		}
		if perf.clocks[1] > 0 {fmt.sbprintfln(&b, "mhz\t%d", perf.clocks[0] / perf.clocks[1])}
		for p in perf.parts {fmt.sbprintfln(&b, "part\t%s %.2f", p.name, p.ms)}
	}
	fmt.sbprintfln(&b, "heat\t%d %d", perf.heat[0], perf.heat[1])
	fmt.sbprintfln(&b, "room\t%.2f %.2f", perf.room[0], perf.room[1])
	names := PERF_NAMES
	helps := make([dynamic]string)
	for h in perf.on {append(&helps, names[h])}
	fmt.sbprintfln(&b, "helps\t%s", strings.join(helps[:], "+") if len(helps) > 0 else "none")
	fmt.sbprintfln(&b, "ready\t%.1f", perf.ready_s)
	fmt.sbprintfln(&b, "session\t%s", "yes" if perf.session != nil else "no")
	if err := write_file_atomic(path, b.buf[:]); err != nil {fmt.eprintln("perf: cannot write", path, err)}
}

// The thermal status now, 0 (none) to 6 (shutdown), twice; -1 unknown.
@(private = "file")
perf_heat :: proc() -> [2]i32 {
	return api.thermal_state(perf.thermal) if perf.thermal != nil else -1
}

// The thermal headroom now, 1 where the phone slows down, twice; -1 unknown
// (the phone answers NaN when asked too often).
@(private = "file")
perf_room :: proc() -> [2]f32 {
	if perf.thermal == nil || api.thermal_room == nil {return -1}
	r := api.thermal_room(perf.thermal, 0)
	return r if r == r else -1
}

@(private = "file")
symbol :: proc(lib: dynlib.Library, name: string) -> rawptr {
	p, _ := dynlib.symbol_address(lib, name, context.temp_allocator)
	return p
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

// The cores faster than the slowest cluster, a bit each; false when the
// kernel shows no clocks or all are alike.
@(private = "file")
big_cores :: proc(mask: ^[MAX_CPUS / 8]u8) -> bool {
	mhz: [MAX_CPUS]int
	n := 0
	for n < MAX_CPUS {
		mhz[n] = cpu_mhz(n, "cpuinfo_max_freq")
		if mhz[n] == 0 {break}
		n += 1
	}
	if n == 0 {return false}
	lo := mhz[0]
	for m in mhz[:n] {lo = min(lo, m)}
	any := false
	for m, i in mhz[:n] {
		if m > lo {
			mask[i / 8] |= 1 << uint(i % 8)
			any = true
		}
	}
	return any
}

@(private = "file")
mask_text :: proc(mask: [MAX_CPUS / 8]u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< MAX_CPUS {
		if mask[i / 8] & (1 << uint(i % 8)) != 0 {fmt.sbprintf(&b, "%d ", i)}
	}
	return strings.trim_space(strings.to_string(b))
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
