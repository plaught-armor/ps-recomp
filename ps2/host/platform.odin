// Host window: presents the GS read circuit each vblank and paces the game
// to its video mode, NTSC's 59.94 Hz or PAL's 50. platform_init sets kernel.vblank_hook, so a game's
// main calls it once after ps2.init and before running the ELF.
package ps2_host

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "ps:core/coldsort"
import "core:strconv"
import "core:strings"
import "core:time"
import sdl "vendor:sdl2"
import "ps:core"
import cpu "../cpu"
import gs "../gs"
import iop "../iop"
import kernel "../kernel"
import mem "../mem"
import vu "../vu"

@(private)
win: ^sdl.Window
@(private)
ren: ^sdl.Renderer
@(private)
tex: ^sdl.Texture
@(private)
tex_h: i32 // the texture's rows: TEX_H, or all of the screen's once a picture is taller
@(private)
TEX_H :: 512
@(private)
tex_stale: bool // the screen was filled since the texture's last upload
// VBLOG=lo-hi: one line per vblank while the presented frame count is in
// lo..hi: vblank, frame, scanout fresh, size and the EE cycle count (with
// VBLOG_HASH=1 also an EE RAM hash), then player 1's pad buttons and axis
// bytes (rx, ry, lx, ly), so two runs can be diffed per vblank.
@(private)
vblog: [2]int
@(private)
vblog_hash: bool
@(private)
hw: bool // the Vulkan GS draws and presents
// GSGPU=later: the host's GPU takes over once it is ready, and the band
// workers the software GS goes back to if it is lost.
@(private)
gpu_later: bool
@(private)
gpu_bands: int
@(private)
last: time.Tick
@(private = "file")
work_mark: time.Tick // the end of the last vblank's wait, for core.perf_frame
@(private)
audio_tick: time.Tick
// When the sections' clock started, for a recorded run (quit).
@(private = "file")
prof_t0: time.Tick
@(private = "file")
prof_c0: u64
@(private)
audio_speed := core.Audio_Speed{value = 1}
@(private)
audio_speed_total: f64
@(private)
audio_speed_samples: int
@(private)
pace := 60 // 60 for the video mode's own rate (pace_length), in proportion for others; 0 for unpaced
// PACE_FROM=<vblank>: a headless run is unpaced before this vblank and paced
// (PACE) from it on, so a timing window late in a run need not wait out the
// frames before it at the game's rate.
@(private)
pace_from: int
// STOP_AT=<vblank>: a headless run stops itself (SIGSTOP, POSIX hosts only)
// at this vblank, once, where PACE_FROM is checked, and goes on at SIGCONT.
// The gate boots its timing runs at once this way and times them one by one.
@(private)
stop_at: int
// Presented frames: vblanks whose GS read circuit showed a picture, so a
// game's boot vblanks with the display off do not count. PRESS, SNAPTEST,
// RBTEST and DUMP all count these, unlike psx/host, whose PRESS counts every
// vblank (cpu.presents).
@(private)
frame: int
// SHOT=<vblank>,...: write shot_<vblank>.ppm at each, ascending. Shots count
// vblanks, as FRAMES and the compat lit count do, so a shot at FRAMES is
// the picture lit counts.
@(private)
shots: [dynamic]int
@(private)
next_shot: int // index into shots
@(private)
SHOT_WARMUP :: 10 // vblanks the GS draws everything before a picture is read
// Every vblank, unlike frame (presented frames): netplay's frame count,
// SHOT and FRAMES.
@(private)
vblank: int
// The GS read circuit's picture size at the last vblank (0 x 0 with the
// display off), for thumb_save.
@(private)
shown: [2]int
// PRESS=Start@600,Cross@900: scripted taps, held for PRESS_FRAMES, so a
// headless run can get past the title screen. A ":n" suffix (Start@900:2)
// presses on player n instead of player 1, a "+n" suffix (Left@900+120)
// holds for n frames, and stick directions (LRight@900+60) or several names
// joined by "&" (LUp&LRight@900) push the sticks
// (core.input_script_load). Frames are presented frames
// (frame); a script's RAM conditions are checked as each is counted. A bad
// entry stops platform_init, a condition that times out the run (status 1).
@(private)
PRESS_FRAMES :: 6

// Make the game's window, hidden in a headless run, and for Vulkan when
// vulkan is set (the GPU GS presents to it); nil, after saying why, when
// SDL cannot.
@(private)
window_make :: proc(title: cstring, vulkan: bool) -> ^sdl.Window {
	flags := sdl.WindowFlags{.RESIZABLE}
	if vulkan && !core.headless {flags += {.VULKAN}}
	if core.headless {flags += {.HIDDEN}}
	when ODIN_PLATFORM_SUBTARGET == .Android {
		// The whole screen, without the status and navigation bars.
		flags += {.FULLSCREEN}
	}
	size := [2]i32{gs.DISP_W * 2, 480 * 2}
	// TOUCH_UI: a phone's screen, to see its controls on.
	if core.touch_window != {} {size = core.touch_window}
	w := sdl.CreateWindow(title, sdl.WINDOWPOS_CENTERED, sdl.WINDOWPOS_CENTERED, size.x, size.y, flags)
	if w == nil {fmt.eprintln("SDL_CreateWindow:", sdl.GetError())}
	return w
}

// Where the picture goes on the renderer's surface: the largest 4:3 box,
// centred, bars on the long sides; over the touch pad on an upright screen. A PS2 frame is 4:3 on its TV whatever
// its width in pixels (512, 640); ps2 does not know when a game draws
// anamorphic 16:9. The whole surface when the window is 4:3 already.
@(private)
picture_rect :: proc(ren: ^sdl.Renderer) -> sdl.Rect {
	ow, oh: i32
	if sdl.GetRendererOutputSize(ren, &ow, &oh) != 0 || ow <= 0 || oh <= 0 {
		return {0, 0, gs.DISP_W * 2, 480 * 2}
	}
	if core.touch_ui {
		r, _ := core.pad_picture(core.pad_layout(ow, oh), 4, 3)
		return r
	}
	w, h := ow, oh
	if i64(ow) * 3 > i64(oh) * 4 {w = i32(i64(oh) * 4 / 3)} else {h = i32(i64(ow) * 3 / 4)}
	return {(ow - w) / 2, (oh - h) / 2, w, h}
}

// Open the window (titled title) or set up a headless run, and take over the
// vblank. Returns false, after saying why, when the host cannot run.
platform_init :: proc(title: cstring) -> bool {
	core.state_serial = string(title) // the disc serial (or name) a state file must match
	// Map Switch-style pads by position (south face button = cross), not label.
	sdl.SetHint(sdl.HINT_GAMECONTROLLER_USE_BUTTON_LABELS, "0")
	sdl.SetHint(sdl.HINT_JOYSTICK_HIDAPI_PS4_RUMBLE, "1")
	sdl.SetHint(sdl.HINT_JOYSTICK_HIDAPI_PS5_RUMBLE, "1")
	// HEADLESS=1: no window, no 60 Hz pacing, no controllers. FRAMES=<n>:
	// exit at vblank n. COMPAT=1: a compatibility run (core/compat).
	if !core.headless_init() {return false}
	core.compat_init("ps2", &cpu.state.cycles, cpu.CYCLES_PER_INSN, &kernel.idle_cycles)
	// PS_COMPAT_PROBE=<vblanks>: probes of input under COMPAT (probe.odin).
	if every, ok := core.compat_probe_setting(); ok {
		core.compat.probe_every = every
	} else {
		return false
	}
	// LEARN=<file>: record the code the interpreters run (core/learn.odin);
	// the IOP names its counter in iop_cpu_init.
	core.learn_open()
	core.learn_cpu(.Ee, &cpu.state.cycles, cpu.CYCLES_PER_INSN, proc(a: u32) -> u32 {return mem.rd32(a)}, mem.RAM_SIZE, false, mem.ram)
	st := core.env("STATS")
	stats, stats_each, stats_every = st == "1" || st == "2" || st == "3", st == "2" || st == "3", st == "3"
	cpu.prof_on = stats || core.perf_recording() || core.report_on
	// PACE=<hz> paces a headless run too (netplay tests; a different
	// rate on each peer stands in for clock drift).
	if core.headless {
		pace = strconv.parse_int(core.env("PACE")) or_else 0
		pace_from = strconv.parse_int(core.env("PACE_FROM")) or_else 0
		stop_at = strconv.parse_int(core.env("STOP_AT")) or_else 0
	}
	if !core.dump_init() {return false}
	if v, ok := core.env_lookup("SNAPTEST"); ok {
		a, _, b := strings.partition(v, ",")
		snaptest = {strconv.parse_int(a) or_else 0, strconv.parse_int(b) or_else 0}
	}
	if v, ok := core.env_lookup("STATE"); ok {
		a, _, rest := strings.partition(v, ",")
		b, _, path := strings.partition(rest, ",")
		statetest = {strconv.parse_int(a) or_else 0, strconv.parse_int(b) or_else 0}
		statetest_path = strings.clone(path) // env strings last one vblank
	}
	if !state_keys_init() {return false}
	if v, ok := core.env_lookup("RBTEST"); ok {
		for f, i in strings.split(v, ",", context.temp_allocator) {
			if i < len(rbtest) {rbtest[i] = strconv.parse_int(f) or_else 0}
		}
	}
	// The frame count drives PRESS and SHOT, so it rewinds with the game.
	core.snap_add(&frame)
	core.snap_add(&next_shot)
	core.snap_add(&vblank)
	// next_shot indexes this run's SHOT list, which a state file's run may
	// not share: from a file, the first shot not yet due (vblank is the one
	// state_keys_frame loads at, its shots still to come).
	append(&core.snap_hooks, core.Snap_Hook{save = proc(_: int) {}, load = proc(id: int) {
		if id != core.STATE_HOOK_ID {return}
		next_shot = 0
		for next_shot < len(shots) && shots[next_shot] < vblank {next_shot += 1}
	}})
	// Headless runs take input from PRESS only, so they replay exactly, and
	// open no audio device (a runner may have none).
	subsystems := sdl.InitFlags{.VIDEO, .AUDIO, .GAMECONTROLLER}
	if core.headless {subsystems -= {.GAMECONTROLLER, .AUDIO}}
	if sdl.Init(subsystems) != 0 {
		fmt.eprintln("sdl:", sdl.GetError())
		return false
	}
	// SW=1, and every wasm build (which has no GPU GS): the software GS and
	// SDL's renderer; otherwise the Vulkan GS at SCALE times the native
	// resolution (default 1 headless, 3 in a window). With no device the
	// Vulkan GS can use, the software GS too.
	hw = gs.HW && core.env("SW") != "1"
	// GSGPU=1: the GS in compute shaders, on any Vulkan 1.1 device, at the
	// native resolution (gs/gsc.odin); auto, Android's default, only on a
	// device that passes its check. Not with the texture hooks, which want
	// the GS here to draw.
	streams := false
	when ODIN_ARCH != .wasm32 {
		gpu := core.env("GSGPU")
		ANDROID :: ODIN_PLATFORM_SUBTARGET == .Android
		if gpu == "" && ANDROID {gpu = "auto"}
		if hw && (gpu == "1" || gpu == "auto") && core.env("TEXTURE_DUMP") == "" && core.env("TEXTURE_PACK") == "" {
			path: string
			if data, ok := core.data_dir(context.temp_allocator); ok {path, _ = filepath.join({data, "gsc-cache"}, context.allocator)}
			n := strconv.parse_int(core.env("BANDS")) or_else 1
			when ANDROID {if core.env("BANDS") == "" {n = core.android_band_workers()}}
			streams = gs.gsc_start(gpu != "auto", path, n)
			hw = !streams
			if !streams {fmt.eprintln("ps2: this device cannot draw the GS in compute shaders")}
		}
	}
	if v := core.env("VBLOG"); v != "" {
		lo, _, hi := strings.partition(v, "-")
		vblog = {strconv.parse_int(lo) or_else 0, strconv.parse_int(hi) or_else 0}
		vblog_hash = core.env("VBLOG_HASH") == "1"
	}
	scale := core.headless ? 1 : 3
	if v, ok := strconv.parse_int(core.env("SCALE")); ok && v >= 1 && v <= 8 {scale = v}
	// TOUCH_UI and FINGER (core touch.odin), before the window takes its size.
	core.touch_env()
	win = window_make(title, hw)
	if win == nil {return false}
	if hw && !gs.hw_init(core.headless ? nil : win, u32(scale)) {
		// vk_device has said what each device lacks. The window, made for
		// Vulkan, is made again for SDL's renderer.
		fmt.eprintln("ps2: no Vulkan device the GPU GS can use: the software GS draws")
		hw = false
		if !core.headless {
			sdl.DestroyWindow(win)
			win = window_make(title, false)
			if win == nil {return false}
		}
	}
	// BANDS=n: the software GS draws with n worker threads (default 1: on
	// the GS write path; on Android, the big cores', core.android_band_workers).
	bands, bands_set := strconv.parse_int(core.env("BANDS"))
	when ODIN_PLATFORM_SUBTARGET == .Android {
		if !bands_set {bands, bands_set = core.android_band_workers(), true}
	}
	// GSGPU=1 on the web: the host's GPU consumer draws from the stream of
	// gs/gsstream.odin. With none, or once it is lost, the software GS does.
	// GSGPU=later: the software GS draws until the host has one (gpu_later).
	when ODIN_ARCH == .wasm32 {
		switch core.env("GSGPU") {
		case "1":
			streams = gs.gss_live_start(bands_set ? bands : 1)
			fmt.eprintln(streams ? "ps2: the host's GPU draws the GS stream" : "ps2: GSGPU=1, but the host has no consumer: the software GS draws")
		case "later": gpu_later, gpu_bands = true, bands_set ? bands : 1
		}
	}
	if bands_set && !hw && !streams {
		gs.band_set(bands)
		when ODIN_PLATFORM_SUBTARGET == .Android {fmt.eprintfln("ps2: the software GS draws with %d band workers", bands)}
	}
	// HAZ=1: the software GS counts where a GPU consumer of its primitive
	// stream would need barriers (gs/haz.odin), in the stats lines.
	if !hw && core.env("HAZ") == "1" {gs.haz_set(true)}
	if !hw {
		// No flags when windowed: SDL takes an accelerated renderer first and
		// falls back to software where none is (as psx/host's window does).
		ren = sdl.CreateRenderer(win, -1, core.headless ? {.SOFTWARE} : {})
		if ren == nil {
			fmt.eprintln("SDL_CreateRenderer:", sdl.GetError())
			return false
		}
		tex = sdl.CreateTexture(ren, .ABGR8888, .STREAMING, gs.DISP_W, TEX_H)
		tex_h = TEX_H
		if tex == nil {
			fmt.eprintln("SDL_CreateTexture:", sdl.GetError())
			return false
		}
	}
	// The touch pad, the DualShock 2's: drawn with SDL's renderer, so only
	// over the software GS's picture for now; the GPU GS shows none and so
	// takes no touches.
	if hw {core.touch_ui = false}
	if core.touch_ui {
		core.touch_sticks = true
		core.touch_init()
	}
	gs.snap_regions(core.snap_add_bytes)
	core.state_scale = hw ? scale : 1
	if hw {append(&core.snap_hooks, core.Snap_Hook{gs.hw_snap_save, gs.hw_snap_load, gs.hw_state_put, gs.hw_state_get})}
	// PS_TEXTURE_DUMP=<dir>: write the textures draws sample (gs/texdump.odin).
	if dir := core.env("TEXTURE_DUMP"); dir != "" && !gs.tex_dump_init(dir) {return false}
	// PS_TEXTURE_PACK=<dir>: replace them with PNGs named as the dump names
	// them (gs/texpack.odin).
	if dir := core.env("TEXTURE_PACK"); dir != "" && !gs.tex_pack_init(dir) {return false}
	// Also loads community mappings for pads SDL does not know
	// (gamecontrollerdb.txt).
	core.input_init(false)
	core.input_bind_standard()
	core.input_bind_keys_standard()
	if v, ok := strconv.parse_int(core.env("PLAYERS")); ok {
		forced_players = clamp(v, 1, iop.MAX_PLAYERS)
		for i in 0 ..< forced_players {iop.pads[i].connected = true}
	}
	if !net_init() {return false}
	// Snapshot and rollback runs draw every frame (gs.replays).
	gs.replays = snaptest != {} || statetest != {} || len(key_presses) > 0 || rbtest[1] > 0 || net_on
	gs.state.write = gs.write
	gs.state.transfer = gs.transfer
	when ODIN_ARCH != .wasm32 {
		// The GPU GS's back end runs on its own thread; PS_GST=0 keeps it on
		// the EE thread (A/B and debugging).
		if hw && core.env("GST") != "0" && gs.gst_start() {
			fmt.eprintln("gst: GS back end on its own thread")
		}
	}
	// The boot chains Boot.vblank after this (ps2/boot.odin): set here
	// only, never after.
	kernel.vblank_hook = vblank_frame
	probe_init()
	audio_init(core.headless)
	last = time.tick_now()
	audio_tick = last
	prof_t0, prof_c0 = last, cpu.prof_now()
	core.perf_parts_hook = perf_parts
	when ODIN_ARCH != .wasm32 {
		core.report_parts_hook, core.report_lines_hook = report_parts, gs.gsc_report
		// Nothing but the picture is wanted of the GS at a vblank, unless
		// a run compares, records or repeats it.
		if !core.headless && !gs.replays && !core.compat.on && !gs.tex_hook_on {gs.gsc_ahead()}
	}
	if v, ok := core.env_lookup("SHOT"); ok {
		for item in strings.split(v, ",", context.temp_allocator) {
			if f, ok2 := strconv.parse_int(item); ok2 && f > 0 {append(&shots, f)}
		}
		coldsort.sort(shots[:])
	}
	if !core.input_script_load(PRESS_FRAMES, mem.RAM_SIZE) {return false}
	return true
}

// The host time of a vblank at `pace` (not 0): at 60 the video mode's own,
// 1001/60000 s on NTSC and 1/50 s on PAL.
@(private)
pace_length :: proc() -> time.Duration {
	v := cpu.video
	return time.Duration(u64(time.Second) * 60 * v.hz_den / (u64(pace) * v.hz_num))
}

@(private)
audio_host_speed :: proc() -> f64 {
	if core.headless || pace <= 0 {return 1}
	now := time.tick_now()
	expected := pace_length()
	elapsed := time.tick_diff(audio_tick, now)
	audio_tick = now
	speed := core.audio_speed_update(
		&audio_speed,
		time.duration_seconds(expected),
		time.duration_seconds(elapsed),
	)
	audio_speed_total += speed
	audio_speed_samples += 1
	return speed
}

// Called by quit before the counters are printed; nil none.
quit_hook: proc()

// What the vblank's own work is spent on, in ns since the start of a recorded
// run: a frame's PRESENT section and the waits around it, told apart.
@(private = "file")
Shown_Part :: enum {
	GS_WAIT, // for the GS's thread to have run all the frame's data
	GPU_WAIT, // for the graphics chip to have drawn the picture to show
	UPLOAD, // the picture's copy to a texture
	FLIP, // the window's drawing and its handing to the display
}
@(private = "file", rodata)
SHOWN_NAMES := [Shown_Part]string{.GS_WAIT = "GS_WAIT", .GPU_WAIT = "GPU_WAIT", .UPLOAD = "UPLOAD", .FLIP = "FLIP"}
@(private = "file")
shown_ns: [Shown_Part]u64

@(private = "file")
shown_mark :: #force_inline proc(p: Shown_Part, t: ^time.Tick) {
	if !core.perf_recording() && !core.report_on {return}
	now := time.tick_now()
	shown_ns[p] += u64(time.tick_diff(t^, now))
	t^ = now
}

// core.perf_parts_hook: each section's time so far. The clock the sections
// count is read against the monotonic one since the start.
@(private = "file")
perf_parts :: proc() {
	when ODIN_ARCH != .wasm32 {
		if c, p, n := gs.gsc_costs(); n > 0 {
			core.perf_part("GS_RECORD", c)
			core.perf_part("GPU", p)
		}
	}
	ms := time.duration_milliseconds(time.tick_diff(prof_t0, time.tick_now())) / f64(max(cpu.prof_now() - prof_c0, 1))
	for p in cpu.Prof {core.perf_part(fmt.tprint(p), f64(cpu.prof[p]) * ms)}
	for p in Shown_Part {core.perf_part(fmt.tprint(p), f64(shown_ns[p]) / 1e6)}
}

// core.report_parts_hook: the frame's sections, and the picture's waits apart
// (they are most of PRESENT). EE is the rest of the work, as in STATS.
when ODIN_ARCH != .wasm32 {
	@(private = "file", rodata)
	REPORT_PROF := [?]cpu.Prof{.VU0, .VU1, .VIF, .GIF, .IPU, .MIX, .IOP}
	@(private = "file", rodata)
	PROF_NAMES := #partial [cpu.Prof]string{.VU0 = "VU0", .VU1 = "VU1", .VIF = "VIF", .GIF = "GIF", .IPU = "IPU", .MIX = "MIX", .IOP = "IOP"}
	@(private = "file")
	report_parts :: proc() -> (names: [core.REPORT_PARTS]string, ms: [core.REPORT_PARTS]f64) {
		#assert(len(REPORT_PROF) + len(Shown_Part) + 3 == core.REPORT_PARTS)
		wall := time.duration_milliseconds(time.tick_diff(prof_t0, time.tick_now()))
		share := wall / f64(max(cpu.prof_now() - prof_c0, 1))
		names[0], ms[0] = "EE", wall - time.duration_milliseconds(stats_pace) - f64(cpu.prof_top) * share
		n := 1
		for p in REPORT_PROF {
			names[n], ms[n] = PROF_NAMES[p], f64(cpu.prof[p]) * share
			n += 1
		}
		for p in Shown_Part {
			names[n], ms[n] = SHOWN_NAMES[p], f64(shown_ns[p]) / 1e6
			n += 1
		}
		// The GS's thread and the graphics chip, each at work beside the rest.
		names[n], names[n + 1] = "GS_RECORD", "GPU"
		ms[n], ms[n + 1], _ = gs.gsc_costs()
		return
	}
}

// Exit, after writing the memory card's pending blocks and printing the
// fallback counters when built with them, the VU1 program counters when
// VU1_STATS is set, and the unmapped access counts when some went unlogged.
// reason is a failure's error, for core.exit (printed before, not here).
@(private)
quit :: proc(code: int, reason := "") -> ! {
	iop.mcraw_flush_all() // the card's last changes, before anything else can fail
	core.perf_end() // before the work of ending is counted
	when ODIN_ARCH != .wasm32 {
		gs.gst_join(.Quit)
		if core.env("GST_STATS") == "1" {gs.gst_print()}
	}
	if quit_hook != nil {quit_hook()}
	if code == 0 {thumb_save()}
	when ODIN_ARCH != .wasm32 {
		if stats {gs.gsc_print()}
		gs.gsc_stop()
	}
	when cpu.FALLBACK_COUNT {cpu.fallback_print()}
	vu.vu_stats_print()
	cpu.unmapped_print()
	cpu.learned_print()
	mem.mod_print()
	gs.tex_dump_print()
	cpu.flat_print()
	core.learn_report()
	core.compat_report()
	core.exit(code, reason)
}

// Called at every emulated vblank, from whichever console thread is running.
// All of it on the thread's own stack (core.on_host_stack): SDL calls into
// Java from under the events and the controllers (its joystick scan, every 3
// s), which on Android aborts the app from a coroutine's stack. The kernel
// does any snapshot operation before this hook, never under it.
@(private)
vblank_frame :: proc() {
	core.on_host_stack(proc(_: rawptr) {vblank_work()})
}

// The event loop holding a vblank this long is no work of the frame's.
@(private = "file")
AWAY :: 250 * time.Millisecond

@(private = "file")
vblank_work :: proc() {
	// Nothing outlives a frame in the temp arena; without this it grows
	// with every DMA transfer gathered into it.
	free_all(context.temp_allocator)
	mark := time.tick_now()
	when ODIN_ARCH != .wasm32 {
		if !gs.gsc_ahead_on() {gs.gst_join(.Vblank)}
		if gs.gst_on {gs.gst_temp()}
	}
	shown_mark(.GS_WAIT, &mark)
	vblank += 1
	core.fast_script(u64(vblank))
	gs.hurry_set(core.fast_on)
	if gs.tex_hook_on {gs.tex_dump_frame()}
	ev: sdl.Event
	mark = time.tick_now()
	for sdl.PollEvent(&ev) {
		if ev.type == .QUIT {
			core.back_closed()
			quit(0)
		}
		// Android's Back: held until the player answers. Pacing starts
		// again from now on its own ("far behind" below).
		switch core.back_hold(ev) {
		case .None:
		case .Resumed: continue
		case .Quit: quit(0)
		}
		// Hotplug; also fires at startup for pads already plugged in.
		core.input_event(ev)
		if ev.type == .KEYDOWN {state_key(ev.key)}
		// A finger lifted while the app is away is never reported.
		if ev.type == .WINDOWEVENT && ev.window.event == .FOCUS_LOST && core.touch_ui {core.touch_release()}
	}
	// SDL holds the loop above while the app is away, and Back's question
	// while the player answers: neither is the next frame's work.
	if d := time.tick_since(mark); d > AWAY {
		core.perf_gap(d)
		if work_mark != {} {work_mark = time.tick_add(work_mark, d)}
	}
	if core.touch_ui {
		pw, ph: i32
		sdl.GetRendererOutputSize(ren, &pw, &ph)
		core.run_finger_script(u64(frame))
		core.touch_pump(pw, ph, u64(frame))
	}
	// A compat probe's branch: emulated, and nothing else (probe.odin).
	if probe_running() {
		probe_input()
		audio_frame(false)
		gs.skip_present, gs.skip_readout = true, true
		gs.skip_wanted = core.headless && !draw_due()
		probe_frame(gs.scanout())
		return
	}
	input_poll()
	// A rerun after a rollback: emulated as usual, but neither shown nor
	// heard, and unpaced.
	rerun := core.net_resimulating()
	if core.net_hash_due() {
		core.net_hash(xxhash.XXH3_64_with_seed(iop.iop_hle, xxhash.XXH3_64_with_seed(iop.iop_ram, xxhash.XXH3_64_default(mem.ram))))
	}
	audio_frame(!rerun, audio_host_speed())
	gs.skip_present = rerun
	gs.skip_readout = core.headless && !readout_due()
	gs.skip_wanted = core.headless && !draw_due()
	// PRESENT: the readout to gs.screen and the window's upload and present.
	pt := cpu.prof_start()
	w, h := gs.scanout()
	shown = {w, h}
	if w > 0 && h > 0 && !core.headless && !hw && !rerun {
		mark = time.tick_now()
		src := sdl.Rect{0, 0, i32(w), i32(h)}
		px, drawn := raw_data(&gs.screen), false
		when ODIN_ARCH != .wasm32 {
			// The compute GS's picture, the last frame's.
			if gs.gsc_on() {
				drawn = true
				pic, pw, ph, ok := gs.gsc_shown()
				shown_mark(.GPU_WAIT, &mark)
				// None yet: the screen, black.
				if ok {px, src.w, src.h = raw_data(pic), i32(pw), i32(ph)}
			}
		}
		show := !core.fast_on || fast_show(px, !drawn && gs.scan_fresh)
		if show && src.h > tex_h {
			// A PAL picture past 512 lines.
			if t := sdl.CreateTexture(ren, .ABGR8888, .STREAMING, gs.DISP_W, gs.DISP_H); t != nil {
				sdl.DestroyTexture(tex)
				tex, tex_h, tex_stale = t, gs.DISP_H, true
			} else {
				src.h = tex_h
			}
		}
		// A screen scanout kept as it was is in the texture already, unless
		// a frame since (a rerun) filled it without an upload.
		// The row past the picture goes too: scaling blends the last one with it.
		if show && (drawn || gs.scan_fresh || tex_stale) {sdl.UpdateTexture(tex, &{0, 0, gs.DISP_W, min(src.h + 1, tex_h)}, px, gs.DISP_W * 4)}
		tex_stale = drawn || !show
		shown_mark(.UPLOAD, &mark)
		if show {
			sdl.RenderClear(ren)
			dst := picture_rect(ren)
			sdl.RenderCopy(ren, tex, &src, &dst)
			if core.touch_ui {touch_draw()}
			sdl.RenderPresent(ren)
		}
		shown_mark(.FLIP, &mark)
	} else if gs.scan_fresh {
		tex_stale = true
	}
	cpu.prof_end(.PRESENT, pt)
	core.compat_vblank(u64(vblank), w > 0 && h > 0, mem.ram)
	if vblog[1] > 0 && frame >= vblog[0] && frame <= vblog[1] {vblog_line(w, h)}
	core.state_host_frame(u64(frame))
	when ODIN_ARCH == .wasm32 {
		// The host's GPU became ready, or is back after a loss: it draws from
		// the next frame on.
		if gpu_later && !gs.gss_live && gs.gss_live_ready() {
			gpu_later = gs.gss_live_start(gpu_bands)
			fmt.eprintfln("ps2: frame %d: %s", frame, gpu_later ? "the host's GPU draws the GS stream" : "the host's GPU did not answer: the software GS draws on")
		}
	}
	if w > 0 && h > 0 {
		frame += 1
		if stats || core.gamedata.on {stats_frame()}
		core.input_script_frame(u64(frame), mem.ram)
		snaptest_frame()
		if statetest != {} {statetest_frame()}
		state_keys_frame()
		if rbtest[1] > 0 {rbtest_frame()}
		if stats && frame % STATS_FRAMES == 0 {print_stats()}
		if frame % STATS_FRAMES == 0 {vu.vu_stats_window(frame)}
		// DUMP=<dir>: the guest clock and EE and IOP memory per presented
		// frame (with DUMP_HASH=1, their hashes in <dir>/hashes.tsv, so two
		// runs can be diffed for the first frame they diverge).
		if core.dump_due(u64(frame)) {
			cyc := cpu.state.cycles
			core.dump_put("cyc", "bin", u64(frame), ([^]u8)(&cyc)[:size_of(cyc)])
			core.dump_put("ram", "bin", u64(frame), mem.ram)
			core.dump_put("iop", "bin", u64(frame), iop.iop_ram)
			core.dump_put("iophle", "bin", u64(frame), iop.iop_hle)
		}
	}
	for next_shot < len(shots) && vblank >= shots[next_shot] {
		if vblank == shots[next_shot] {
			name := fmt.tprintf("shot_%d.ppm", vblank)
			switch {
			case w <= 0 || h <= 0: fmt.eprintfln("shot: vblank %d, display off, none written", vblank)
			case:
				px, stride, pw, ph := screen_picture(w, h)
				write_ppm(name, px, stride, pw, ph)
				fmt.eprintfln("shot: vblank %d", vblank)
			}
		}
		next_shot += 1
		// A headless run without FRAMES is done once its last shot is
		// taken; with FRAMES it runs on to FRAMES.
		if core.headless && core.frames == 0 && next_shot == len(shots) && (snaptest[1] == 0 || snaptest_loaded) &&
		   (statetest[1] == 0 || statetest_loaded) {
			// A netplay peer may still need this host's input to get here.
			if !net_on {quit(0)}
			if quit_at == 0 {quit_at = vblank + NET_LINGER}
		}
	}
	if net_on && vblank % 600 == 0 {print_net()}
	if quit_at > 0 && vblank >= quit_at {
		print_net()
		quit(0)
	}
	if core.compat.on && u64(vblank) == core.frames {core.compat.lit = i64(lit_pixels(w, h))}
	if core.compat_sample_due(u64(vblank)) {
		px: []u32
		stride, pw, ph: int
		if w > 0 && h > 0 {px, stride, pw, ph = screen_picture(w, h)}
		core.compat_sample(u64(vblank), px, stride, pw, ph)
		probe_maybe()
	}
	if core.frames_done(u64(vblank)) {quit(0)}
	if core.input_watch_failed() != "" {quit(1, core.input_watch_failed())}
	if stop_at > 0 && vblank == stop_at {
		stop_at = 0
		stop_self()
	}
	if pace == 0 || rerun || vblank < pace_from {return}
	// The first paced vblank after PACE_FROM finds last far behind and starts
	// again from now (below), as after any long stall.
	// Netplay time sync stretches the frame while this host is ahead.
	// The video mode's vblank, as the guest's clock runs.
	// On the web the page's display tick sets it instead (display.odin).
	now := time.tick_now()
	length := pace_length()
	nudge: time.Duration
	if l, n, ok := display_pace(now); ok {length, nudge = l, n}
	length += time.Duration(f64(length) * f64(core.net_stretch()))
	// An absolute deadline: sleep overshoot must not add up, or the game runs
	// under 60 Hz and the sound queue drains. Far behind, start again from now.
	// A quarter vblank late or more (the host took over 1.25 vblanks), the
	// queue drains at the host's speed, not the clocks': hold the sound's
	// drift learning, as at the resync.
	core.report_skipping = core.fast_on
	if core.fast_on {length, nudge = length / core.FAST_MAX, 0}
	last = time.tick_add(last, length + nudge)
	if work_mark != {} {core.perf_frame(time.tick_diff(work_mark, now), length + nudge, time.tick_diff(last, now) > 0)}
	defer work_mark = time.tick_now()
	if late := time.tick_diff(last, now); late > length / 4 {
		core.audio_settle()
		if late > length {last = now}
	}
	core.perf_wait(last)
	if cpu.prof_on || core.gamedata.on {stats_pace += time.tick_since(now)}
}

// Whether a fast-forwarded vblank goes to the window: a new picture (px moved, or
// fresh) no oftener than a display shows one, and any now and then for the touch
// controls over it.
@(private = "file")
fast_show :: proc(px: rawptr, fresh: bool) -> bool {
	@(static) at: time.Tick
	@(static) was: rawptr
	@(static) new: bool
	new ||= fresh || px != was
	was = px
	d := time.tick_since(at)
	if d < 15 * time.Millisecond || !new && d < 100 * time.Millisecond {return false}
	at, new = time.tick_now(), false
	return true
}

// STATS=1: every STATS_FRAMES presented frames, host frame rate and the
// share of guest time the kernel skipped with every thread waiting, and the
// share the spin skip (ps2/spin.odin) jumped; then the frame's host time in
// ms: the work per presented frame (wall less the pacing sleep), and its
// split into the cpu.Prof sections, the rollback commits, and the rest (the
// EE's own code, native or interpreted, and what no section covers).
// STATS=2 adds a line for each presented frame whose work is over 16.7 ms:
// its number, its work and the same split for that frame alone.
@(private)
stats, stats_each, stats_every: bool
@(private)
STATS_FRAMES :: 300
@(private)
stats_pace: time.Duration // slept pacing the frame rate, in all
@(private)
stats_work: [STATS_FRAMES]f64 // ms of work per presented frame, by frame % STATS_FRAMES

// A presented frame's work: the time since the last one, less the pacing.
@(private)
stats_frame :: proc() {
	@(static) t0: time.Tick
	@(static) pace0: time.Duration
	now := time.tick_now()
	if t0 != {} {
		w := time.duration_milliseconds(time.tick_diff(t0, now) - (stats_pace - pace0))
		stats_work[frame % STATS_FRAMES] = w
		core.gamedata_frame(u64(frame), w)
		if stats_each {stats_frame_line(w, time.tick_diff(t0, now), stats_pace - pace0)}
	}
	t0, pace0 = now, stats_pace
}

// STATS=2: the split of one frame over 16.7 ms, as print_stats splits 300;
// STATS=3, of every frame. Under GPU_TS=-1 (gs.gpu_census) the line adds
// the GPU time of the slots the frame waited on, the longest of them, and
// the frame's waits: on the GPU at a slot's start, a readback and the
// screen's copy, and on the GS thread.
@(private)
stats_frame_line :: proc(work: f64, wall, pace: time.Duration) {
	@(static) tsc0, top0: u64
	@(static) prof0: [cpu.Prof]u64
	@(static) rb0: time.Duration
	tsc := cpu.prof_now()
	rb := core.rb_stats().total
	@(static) gc0: gs.Gpu_Census
	gc := gs.gpu_census
	defer {tsc0, top0, prof0, rb0, gc0, gs.gpu_census.gpu_max = tsc, cpu.prof_top, cpu.prof, rb, gc, 0}
	if tsc0 == 0 || (work <= 1000.0 / 60 && !stats_every) {return}
	wall_ms := time.duration_milliseconds(wall)
	share := wall_ms / f64(max(tsc - tsc0, 1))
	pace_ms, rb_ms := time.duration_milliseconds(pace), time.duration_milliseconds(rb - rb0)
	fmt.eprintf("stats: f %d  work %.2f  EE+rest %.2f  RB %.2f", frame, work,
		wall_ms - pace_ms - rb_ms - f64(cpu.prof_top - top0) * share, rb_ms)
	for p in cpu.Prof {fmt.eprintf("  %v %.2f", p, f64(cpu.prof[p] - prof0[p]) * share)}
	fmt.eprintf("  pace %.2f", pace_ms)
	if gc.on {
		ms :: proc(a, b: u64) -> f64 {return f64(a - b) / 1e6}
		fmt.eprintf("  gpu %.2f slots %d max %.2f dropped %d wait fence %.2f read %.2f screen %.2f gst %.2f", gc.gpu_ms - gc0.gpu_ms,
			gc.slots - gc0.slots, gc.gpu_max, gc.dropped - gc0.dropped, ms(gc.fence_ns, gc0.fence_ns), ms(gc.read_ns, gc0.read_ns),
			ms(gc.screen_ns, gc0.screen_ns), ms(gc.gst_ns, gc0.gst_ns))
		fmt.eprintf("  ts %d", time.tick_now()._nsec) // to match fdinfo samples (drm-engine-gfx) to frames
	}
	fmt.eprintln()
}

@(private)
print_stats :: proc() {
	@(static) t0: time.Tick
	@(static) cyc0, idle0, spin0, tsc0, top0: u64
	@(static) prof0: [cpu.Prof]u64
	@(static) pace0, rb0: time.Duration
	@(static) audio_total0: f64
	@(static) audio_samples0: int
	@(static) haz0: type_of(gs.band_stats)
	@(static) xfer0: type_of(gs.xfer_stats)
	@(static) fault0, patch0: u64
	@(static) bidle0: [gs.BAND_MAX + 1]gs.Band_Idle
	bidle: [gs.BAND_MAX + 1]gs.Band_Idle
	pidle, nw := gs.band_idle_stats(bidle[1:])
	bidle[0] = pidle
	if t0 == {} {
		fmt.eprintfln("stats: band spin %d", gs.BAND_SPIN)
		// The first line has no window: faults so far, from boot or a state load.
		if core.fastmem_faults != 0 {
			fmt.eprintfln("stats: fastmem faults %d before frame %d  sites patched %d", core.fastmem_faults, frame, core.fastmem_patched)
		}
	}
	now := time.tick_now()
	tsc := cpu.prof_now()
	rb := core.rb_stats().total
	if t0 != {} {
		secs := time.duration_seconds(time.tick_diff(t0, now))
		cyc, idl := cpu.state.cycles - cyc0, kernel.idle_cycles - idle0
		spin := cpu.spin_cycles - spin0
		fmt.eprintf("stats: frame %d  %.1f fps  idle %.0f%%  spin %.0f%%", frame,
			f64(STATS_FRAMES) / secs, 100 * f64(idl) / f64(max(cyc, 1)), 100 * f64(spin) / f64(max(cyc, 1)))
		for p in cpu.Prof {
			fmt.eprintf("  %v %.0f%%", p, 100 * f64(cpu.prof[p] - prof0[p]) / f64(max(tsc - tsc0, 1)))
		}
		a := core.audio_take_stats()
		audio_samples := audio_speed_samples - audio_samples0
		avg_audio_speed := (audio_speed_total - audio_total0) / f64(max(audio_samples, 1))
		fmt.eprintfln("  audio dry %d dropped %d low %.0f ms speed %.0f%%", a.dry, a.dropped, a.low_ms, avg_audio_speed * 100)
		// The sections' clock (cpu.prof_now) spans the same wall as secs.
		wall := 1000 * secs / f64(STATS_FRAMES)
		share := wall / f64(max(tsc - tsc0, 1))
		pace_ms := time.duration_milliseconds(stats_pace - pace0) / f64(STATS_FRAMES)
		rb_ms := time.duration_milliseconds(rb - rb0) / f64(STATS_FRAMES)
		work := stats_work
		coldsort.sort(work[:])
		sum, over := 0.0, 0
		for w in work {
			sum += w
			if w > 1000.0 / 60 {over += 1}
		}
		fmt.eprintf("stats: ms/frame  work %.2f p95 %.2f max %.2f  over 16.7 ms %d/%d  EE+rest %.2f  RB %.2f", sum / f64(STATS_FRAMES),
			work[STATS_FRAMES * 95 / 100], work[STATS_FRAMES - 1], over, STATS_FRAMES,
			wall - pace_ms - rb_ms - f64(cpu.prof_top - top0) * share, rb_ms)
		for p in cpu.Prof {fmt.eprintf("  %v %.2f", p, f64(cpu.prof[p] - prof0[p]) * share)}
		fmt.eprintfln("  pace %.2f", pace_ms)
		if xs := gs.xfer_stats; xs != xfer0 {
			fmt.eprintfln("stats: upload/frame  psmt8 %.0f px  psmt4 %.0f px  24-bit %.0f px  transfer_px %.0f px",
				f64(xs.px8 - xfer0.px8) / f64(STATS_FRAMES), f64(xs.px4 - xfer0.px4) / f64(STATS_FRAMES),
				f64(xs.px24 - xfer0.px24) / f64(STATS_FRAMES),
				f64(xs.px - xfer0.px) / f64(STATS_FRAMES))
		}
		// Fastmem loads that faulted off the window (core/fastmem.odin): a site's
		// first, which patches it, or each one once the thunk room is full.
		if f := core.fastmem_faults; f != fault0 {
			fmt.eprintfln("stats: fastmem faults/frame %.2f  sites patched %d", f64(f - fault0) / f64(STATS_FRAMES), core.fastmem_patched - patch0)
		}
		if gs.haz_on {
			st := gs.band_stats
			per := 1 / f64(STATS_FRAMES)
			fmt.eprintfln("stats: haz/frame  batches %.1f  raw %.1f  xfer %.1f  read %.1f  hoist %.1f  snapshot %.1f  ordered %.1f",
				f64(st.batches - haz0.batches) * per, f64(st.haz_raw - haz0.haz_raw) * per, f64(st.haz_xfer - haz0.haz_xfer) * per,
				f64(st.haz_read - haz0.haz_read) * per, f64(st.haz_hoist - haz0.haz_hoist) * per,
				f64(st.haz_snap - haz0.haz_snap) * per, f64(st.haz_ordered - haz0.haz_ordered) * per)
		}
		if nw > 0 {print_band_idle(bidle[:nw + 1], bidle0[:nw + 1])}
		gs.census_print()
	}
	bidle0 = bidle
	haz0 = gs.band_stats
	xfer0 = gs.xfer_stats
	fault0, patch0 = core.fastmem_faults, core.fastmem_patched
	t0, cyc0, idle0, spin0, tsc0, prof0 = now, cpu.state.cycles, kernel.idle_cycles, cpu.spin_cycles, tsc, cpu.prof
	top0, pace0, rb0 = cpu.prof_top, stats_pace, rb
	audio_total0, audio_samples0 = audio_speed_total, audio_speed_samples
}

// Per frame since the last stats line, the producer (P) then each band
// worker: idle waits, the share ended by work while spinning, the mean
// spins those took, and the waits that went to sleep.
@(private)
print_band_idle :: proc(cur, prev: []gs.Band_Idle) {
	fmt.eprint("stats: band idle/frame")
	per := 1 / f64(STATS_FRAMES)
	for c, i in cur {
		p := prev[i]
		if c.entries < p.entries {p = {}} // workers restarted
		e, w := c.entries - p.entries, c.wins - p.wins
		name := i == 0 ? "P" : "w"
		fmt.eprintf("  %s%d %.1f win %.0f%% spin %.0f sleep %.1f", name, max(i - 1, 0), f64(e) * per,
			100 * f64(w) / f64(max(e, 1)), f64(c.spins - p.spins) / f64(max(w, 1)), f64(c.sleeps - p.sleeps) * per)
	}
	fmt.eprintln()
}

// SNAPTEST=<save>,<load>: save state at presented frame <save>, load it
// once at frame <load>. The replayed frames must match the first pass: with
// DUMP_HASH, every frame hashes the same both times.
@(private)
snaptest: [2]int
@(private)
snaptest_loaded: bool
@(private)
snaptest_snap: core.Snapshot
@(private)
snaptest_t: time.Tick

@(private)
snaptest_frame :: proc() {
	if snaptest_t != {} {
		fmt.eprintfln("snap: %v took %.2f ms, %d MiB", snaptest_loaded ? "load" : "save",
			time.duration_milliseconds(time.tick_since(snaptest_t)), len(snaptest_snap.data) >> 20)
		snaptest_t = {}
	}
	op: core.Snap_Op
	if frame == snaptest[0] && !snaptest_loaded {op = .Save}
	if frame == snaptest[1] && !snaptest_loaded {op = .Load; snaptest_loaded = true}
	if op != .None {
		core.snap_op, core.snap_target = op, &snaptest_snap
		snaptest_t = time.tick_now()
	}
}

// STATE=<save>,<load>,<path>: write a state file to <path> at presented
// frame <save>, and load it once at frame <load>. The frames after the load
// must match a plain run's, as SNAPTEST's do. A frame no run reaches (-1)
// skips that step: STATE=-1,30,<path> loads a file at frame 30, under FLAT
// one any run of the game wrote (a native build's file holds host stacks,
// so only the process that wrote it loads it).
@(private)
statetest: [2]int
@(private)
statetest_loaded: bool
@(private)
statetest_path: string

@(private)
statetest_frame :: proc() {
	op: core.Snap_Op
	if frame == statetest[0] && !statetest_loaded {op = .State_Save}
	if frame == statetest[1] && !statetest_loaded {op = .State_Load; statetest_loaded = true}
	if op != .None {
		core.snap_op = op
		core.state_path = statetest_path // a state key may have pointed it at a slot
		core.state_frame = u64(frame)
	}
}

// RBTEST=<start>,<every>,<back>: from presented frame <start>, commit a
// rollback record every frame, and every <every> frames rewind <back>
// frames (once per frame reached). The resimulated frames must match a
// plain run: with DUMP_HASH, the set of hash lines is the same.
@(private)
rbtest: [3]int
@(private)
rbtest_done: int // host side: the last frame rewound from

@(private)
rbtest_frame :: proc() {
	if frame < rbtest[0] {return}
	core.snap_op = .Commit
	if frame > rbtest_done && (frame - rbtest[0]) % rbtest[1] == 0 && core.rb_frames() > rbtest[2] {
		rbtest_done = frame
		core.snap_op, core.rb_back = .Rewind, rbtest[2]
	}
	if frame % 600 == 0 {
		st := core.rb_stats()
		fmt.eprintfln("rb: %d commits, avg %.3f ms (%.1f pages, %d KiB whole), worst %.3f ms", st.commits,
			time.duration_milliseconds(st.total) / f64(max(st.commits, 1)), f64(st.pages) / f64(max(st.commits, 1)),
			st.small >> 10, time.duration_milliseconds(st.worst))
	}
}

// Whether this vblank's picture is read: a shot is due, or under COMPAT the
// FRAMES vblank, which lit_pixels counts, or a sample (core.compat_sample).
// A headless run reads no other picture.
@(private)
readout_due :: proc() -> bool {
	if next_shot < len(shots) && shots[next_shot] == vblank {return true}
	return (core.compat.on && core.frames > 0 && u64(vblank) == core.frames) || core.compat_sample_due(u64(vblank))
}

// Whether a picture is read within SHOT_WARMUP vblanks (a shot, or under
// COMPAT the FRAMES vblank or a sample): the GS then draws everything, so a
// game that fills its buffers over several frames has them full when read.
@(private)
draw_due :: proc() -> bool {
	if next_shot < len(shots) && shots[next_shot] - vblank <= SHOT_WARMUP {return true}
	return (core.compat.on && core.frames > 0 && u64(vblank) + SHOT_WARMUP >= core.frames) ||
		core.compat_sample_near(u64(vblank), SHOT_WARMUP)
}

// The picture on screen, w x h when drawn in software: its pixels (XBGR),
// row stride, width and height.
@(private)
screen_picture :: proc(w, h: int) -> (px: []u32, stride, pw, ph: int) {
	if hw {
		px, pw, ph = gs.hw_screen()
		return px, pw, pw, ph
	}
	return gs.screen[:], gs.DISP_W, w, h
}

// The picture on screen as the disc's thumbnail (core.thumb_save), when the
// display was on at the last vblank and its picture was read: headless,
// only shots and the COMPAT FRAMES vblank read it.
@(private)
thumb_save :: proc() {
	if shown.x <= 0 || shown.y <= 0 || (core.headless && !readout_due()) {return}
	gs.gss_screen()
	px, stride, w, h := screen_picture(shown.x, shown.y)
	core.thumb_save(px, stride, w, h, .Xbgr)
}

// The non-black pixels of the picture on screen, w x h when drawn in
// software.
@(private)
lit_pixels :: proc(w, h: int) -> int {
	px, stride, pw, ph := screen_picture(w, h)
	n := 0
	for y in 0 ..< ph {
		for c in px[y * stride:][:pw] {
			if c & 0xffffff != 0 {n += 1}
		}
	}
	return n
}

@(private)
write_ppm :: proc(path: string, px: []u32, stride, w, h: int) {
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, fmt.tprintf("P6\n%d %d\n255\n", w, h))
	for y in 0 ..< h {
		for x in 0 ..< w {
			c := px[y * stride + x]
			append(&buf, u8(c), u8(c >> 8), u8(c >> 16))
		}
	}
	_ = os.write_entire_file(path, buf[:])
	fmt.eprintln("video: wrote", path)
}

@(private)
vblog_line :: proc(w, h: int) {
	hash: u64
	if vblog_hash {hash = xxhash.XXH3_64_default(mem.ram)}
	p := iop.pads[0]
	fmt.printf("vbl %d f %d fresh %d %dx%d cyc %d h %16x pad %04x %02x %02x %02x %02x\n", vblank, frame, int(gs.scan_fresh), w, h,
		cpu.state.cycles, hash, transmute(u16)p.buttons, p.axes[0], p.axes[1], p.axes[2], p.axes[3])
}
