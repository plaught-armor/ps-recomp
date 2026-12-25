// Host window, frame pacing and controller input (SDL2).
package psx_host

import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import sdl "vendor:sdl2"

import "ps:core"
import cpu "../cpu"
import mdec "../mdec"
import render "../render"
import io "../io"
import gpu "../gpu"
import spu "../spu"

WINDOW_W :: 640
WINDOW_H :: 480

PAD_SELECT :: 0x0100
PAD_START :: 0x0800
PAD_UP :: 0x1000
PAD_RIGHT :: 0x2000
PAD_DOWN :: 0x4000
PAD_LEFT :: 0x8000
PAD_L2 :: 0x0001
PAD_R2 :: 0x0002
PAD_L1 :: 0x0004
PAD_R1 :: 0x0008
PAD_TRIANGLE :: 0x0010
PAD_CIRCLE :: 0x0020
PAD_CROSS :: 0x0040
PAD_SQUARE :: 0x0080

@(private)
host: struct {
	window:      ^sdl.Window,
	renderer:    ^sdl.Renderer,
	texture:     ^sdl.Texture,
	// The picture a hold keeps on screen (hold_picture), shown while it
	// lasts and then faded out over the live one for `fade` presents: the
	// texture the window showed when the hold began, of size `held_area`.
	held:        ^sdl.Texture,
	held_area:   sdl.Rect,
	holding:     bool,
	fade:        int,
	// Size of the picture last put in `texture`.
	shown_w:     i32,
	shown_h:     i32,
	// Whether the pictures in `texture` and `held`, and the extra pictures,
	// are wide ones (widescreen_on), which fill the canvas; others keep the
	// console's 4:3 in its middle.
	shown_wide:  bool,
	held_wide:   bool,
	extra_wide:  bool,
	// The edges of those pictures when they are not wide (side_fill).
	shown_edges: Side_Edges,
	held_edges:  Side_Edges,
	// Whether the display was in 24-bit colour at the last present; after it
	// leaves it (movie_end_hold), presents the picture before may still stay
	// up, the display start it left at, and the present it left at.
	depth24:     bool,
	end_hold:    int,
	end_at:      [2]i32,
	left_24:     u64,
	// Columns each side the wide picture is forced to (WIDE=<n>, a debug
	// aid for another screen's shape); 0 follows the window.
	wide_forced: i32,
	// Displayed area converted to XRGB8888, at the shown target's
	// resolution (render_scale_apply).
	converted:   []u32,
	// The picture this vblank shows: `converted`, or an extra picture of a
	// frozen-time pass (shown in place, not copied). Nil while it is a GPU
	// frame slot's still converting: read it through frame_pixels.
	frame:       []u32,
	// The GPU frame slot the picture is the buffer of (gpu_frame_take), or -1.
	frame_slot:  int,
	// The GPU conversions (gpu_frame_mark) of this present's picture and the
	// last one's, -1 when none.
	frame_mark:  int,
	last_mark:   int,
	// Pacing origin: an emulated vblank is due at start plus the console
	// time of the fields before it (io.video.elapsed), over speed.
	start:       time.Tick,
	// Emulated time per real time; 1 is the console's own speed.
	speed:       f64,
	perf_mark:   time.Tick,
	// End of the last vblank's pacing wait: the emulation and drawing of a
	// vblank are timed from here (.Perf "late vblank" lines; not with vsync,
	// whose wait is in the present).
	work_mark:   time.Tick,
	// The stretch running_late judges: its start in real and emulated time,
	// the vblanks in it so far, and the last one's verdict.
	late_from:   time.Tick,
	late_cycles: u64,
	late_n:      int,
	late:        bool,
	late_paced:  bool, // the display kept the time all through it
	unpaced:     bool,
	// Whether RenderPresent waits for the display's vblank (see vsync_update),
	// and how many display refreshes each emulated vblank is shown for.
	vsync:       bool,
	vsync_shows: int,
	// The display did not keep the pace its rate promised (late_judge): the
	// host keeps the time itself from then on.
	vsync_wrong: bool,
	shown_wait:  time.Duration, // the last frame's time in RenderPresent, with vsync the wait for the display
	// Pacing is off while the disc loads (instant_loading) or the screen is
	// black (skip_black).
	fast:        bool,
	// Whether the last present showed nothing but black (see skip_black).
	black:       bool,
	// Presents in a row, while the disc loads, whose picture matched the
	// one before (see instant_loading), and that picture's hash.
	still:       u64,
	still_hash:  u64,
	// The player's fast-forward (core.fast_on): when a picture was last shown,
	// and when its next vblank is due.
	fast_shown:  time.Tick,
	fast_due:    time.Tick,
	// When the current fast-forward began, for the perf trace.
	fast_start:  time.Tick,
	fast_vblank: u64,
	fast_cycles: u64,
	// The present whose mix last had sound in it (see keep_sound), and the
	// frames of such sound mixed in the current fast-forward.
	sound_at:    u64,
	fast_heard:  int,
	quit:        bool,
	// Display area (x, y, w, h) at the previous present, to tell a repeated
	// game frame from a new one.
	last_area:   [4]i32,
	// DUMP_RAM: presents between main RAM dumps into DUMP.
	ram_every:   u64,
	// DUMP_WINDOW=1: frame dumps also save the finished window picture.
	dump_window: bool,
	script:      [dynamic]Scripted_Press,
	stick_script: [dynamic]Scripted_Stick,
	poke_script: [dynamic]Scripted_Poke,
	drag_script: [dynamic]Scripted_Drag,
	point_script: [dynamic]Scripted_Point,
	// Cycles run at the last .Perf report, for its audio mix rate.
	perf_cycles:   u64,
}

@(private)
AUDIO_HZ :: 44100

// Debug aid: INPUT="<present>:<hex mask>[:<presents>],..." holds each
// mask from the given present count, for SCRIPT_HOLD presents by default.
@(private)
Scripted_Press :: struct {
	at:   u64,
	mask: u16,
	hold: u64,
}

@(private)
SCRIPT_HOLD :: 4

@(private)
parse_script :: proc(spec: string) {
	for item in strings.split(spec, ",", context.temp_allocator) {
		parts := strings.split(item, ":", context.temp_allocator)
		if len(parts) != 2 && len(parts) != 3 {
			fmt.eprintln(core.ENV_PREFIX + "INPUT: bad entry", item)
			continue
		}
		at, at_ok := strconv.parse_u64(parts[0])
		mask, mask_ok := strconv.parse_u64(parts[1], 16)
		hold, hold_ok := u64(SCRIPT_HOLD), true
		if len(parts) == 3 {
			hold, hold_ok = strconv.parse_u64(parts[2])
		}
		if !at_ok || !mask_ok || !hold_ok {
			fmt.eprintln(core.ENV_PREFIX + "INPUT: bad entry", item)
			continue
		}
		append(&host.script, Scripted_Press{at, u16(mask), hold})
	}
}

// Debug aid: STICK="<present>:<lx>/<ly>/<rx>/<ry>[:<presents>],..."
// holds analog stick positions (-1..1, after the dead zone) the same way.
@(private)
Scripted_Stick :: struct {
	at:     u64,
	sticks: Sticks,
	hold:   u64,
}

@(private)
parse_stick_script :: proc(spec: string) {
	for item in strings.split(spec, ",", context.temp_allocator) {
		parts := strings.split(item, ":", context.temp_allocator)
		axes := strings.split(len(parts) >= 2 ? parts[1] : "", "/", context.temp_allocator)
		ok := (len(parts) == 2 || len(parts) == 3) && len(axes) == 4
		e := Scripted_Stick{hold = SCRIPT_HOLD}
		at_ok, hold_ok := false, true
		if ok {
			e.at, at_ok = strconv.parse_u64(parts[0])
			if len(parts) == 3 {
				e.hold, hold_ok = strconv.parse_u64(parts[2])
			}
			v: [4]f32
			for a, i in axes {
				f, f_ok := strconv.parse_f32(a)
				ok = ok && f_ok && f >= -1 && f <= 1
				v[i] = f
			}
			e.sticks = {left = {v[0], v[1]}, right = {v[2], v[3]}}
		}
		if !ok || !at_ok || !hold_ok {
			fmt.eprintln(core.ENV_PREFIX + "STICK: bad entry", item)
			continue
		}
		append(&host.stick_script, e)
	}
}

// Debug aid: POKE="<present>:<hex addr>:<hex byte>,..." stores a byte
// into main RAM at the given present, to drive game state no route reaches.
@(private)
Scripted_Poke :: struct {
	at:    u64,
	addr:  u32,
	value: u8,
}

@(private)
parse_poke_script :: proc(spec: string) {
	for item in strings.split(spec, ",", context.temp_allocator) {
		parts := strings.split(item, ":", context.temp_allocator)
		if len(parts) != 3 {
			fmt.eprintln(core.ENV_PREFIX + "POKE: bad entry", item)
			continue
		}
		at, at_ok := strconv.parse_u64(parts[0])
		addr, addr_ok := strconv.parse_u64(parts[1], 16)
		value, value_ok := strconv.parse_u64(parts[2], 16)
		if !at_ok || !addr_ok || !value_ok || value > 0xff || addr & 0x1fffffff >= cpu.RAM_SIZE {
			fmt.eprintln(core.ENV_PREFIX + "POKE: bad entry", item)
			continue
		}
		append(&host.poke_script, Scripted_Poke{at, u32(addr), u8(value)})
	}
}

@(private)
run_poke_script :: proc() {
	for e in host.poke_script {
		if e.at == cpu.presents {
			cpu.mem_slice(e.addr, 1)[0] = e.value
		}
	}
}

platform_init :: proc(title: cstring) -> bool {
	// HEADLESS=1: no window, controllers, audio device or pacing. FRAMES=<n>:
	// exit at vblank n. COMPAT=1: a compatibility run (core/compat).
	core.headless_init() or_return
	core.compat_init("ps1", &cpu.state.cycles, cpu.CYCLES_PER_INSN)
	// LEARN=<file>: record the code the interpreter runs (core/learn.odin).
	core.learn_open()
	core.learn_cpu(.Psx, &cpu.state.cycles, cpu.CYCLES_PER_INSN, proc(a: u32) -> u32 {return cpu.lw(a)}, cpu.RAM_SIZE, true, cpu.ram[:])
	subsystems := sdl.InitFlags{.VIDEO, .EVENTS, .GAMECONTROLLER}
	if core.headless {subsystems -= {.GAMECONTROLLER}}
	if sdl.Init(subsystems) != 0 {
		fmt.eprintln("SDL_Init:", sdl.GetError())
		return false
	}
	input_init()
	flags: sdl.WindowFlags = core.headless ? {.RESIZABLE, .HIDDEN} : {.RESIZABLE}
	when ODIN_PLATFORM_SUBTARGET == .Android {
		// The whole screen, without the status and navigation bars.
		flags += {.FULLSCREEN}
	}
	core.touch_env()
	if core.touch_ui {
		core.touch_init()
		core.touch_port = touch_port
	}
	size := [2]i32{WINDOW_W * 2, WINDOW_H * 2}
	// TOUCH_UI: a phone's screen, to see its controls on.
	if core.touch_window != {} {size = core.touch_window}
	host.window = sdl.CreateWindow(title, sdl.WINDOWPOS_CENTERED, sdl.WINDOWPOS_CENTERED, size.x, size.y, flags)
	if host.window == nil {
		fmt.eprintln("SDL_CreateWindow:", sdl.GetError())
		return false
	}
	// Focus that arrived before the first event poll; later changes come as
	// window events.
	mouse.focused = .INPUT_FOCUS in sdl.GetWindowFlags(host.window)
	// No flags when windowed: SDL takes an accelerated renderer first and
	// falls back to software where none is (as the launcher's window does).
	host.renderer = sdl.CreateRenderer(host.window, -1, core.headless ? {.SOFTWARE} : {})
	if host.renderer == nil {
		fmt.eprintln("SDL_CreateRenderer:", sdl.GetError())
		return false
	}
	// The console's canvas, wider with a wide picture (logical_size_sync).
	// The frame is scaled from its own size straight to the window, so the
	// canvas's size costs no sharpness at any detail.
	sdl.RenderSetLogicalSize(host.renderer, WINDOW_W, WINDOW_H)
	if n, ok := strconv.parse_int(core.env("WIDE")); ok && n > 0 {
		host.wide_forced = i32(n)
	}
	render_set_vsync_load()
	render.gpu_init()
	if !render_scale_apply() {
		return false
	}
	host.start = time.tick_now()
	host.speed = 1
	host.perf_mark = host.start
	host.unpaced = core.headless || core.env("FAST") == "1"
	host.ram_every = env_period("DUMP_RAM", 1500) or_return
	core.dump_init() or_return
	core.capture_init()
	render.sprite_dump_init()
	host.dump_window = core.dump_dir() != "" && core.env("DUMP_WINDOW") == "1"
	// Debug aid: OSD_PANEL=<n> starts with the panel shown on page n
	// (from 1).
	if page, ok := strconv.parse_int(core.env("OSD_PANEL")); ok && page > 0 {
		osd_panel_shown = true
		osd_panel_page = page - 1
	}
	if spec := core.env("INPUT"); spec != "" {
		parse_script(spec)
	}
	// PRESS=Start@600,Cross@900: the press script both consoles take
	// (core.input_script_load, buttons and stick directions), each held
	// SCRIPT_HOLD presents unless "+n" says otherwise; frames are
	// presents, and a script's RAM conditions are checked as each is
	// counted (present). A bad entry stops platform_init, a condition that
	// times out the run (status 1).
	core.input_script_load(SCRIPT_HOLD, cpu.RAM_SIZE) or_return
	if spec := core.env("STICK"); spec != "" {
		parse_stick_script(spec)
	}
	if spec := core.env("POKE"); spec != "" {
		parse_poke_script(spec)
	}
	if spec := core.env("DRAG"); spec != "" {
		parse_drag_script(spec)
	}
	if spec := core.env("POINT"); spec != "" {
		parse_point_script(spec, "POINT", &host.point_script)
	}
	if spec := core.env("TAP"); spec != "" {
		parse_point_script(spec, "TAP", &taps.script)
	}
	if !record_init() || !core.audio_init(AUDIO_HZ, core.env("AUDIO_DUMP"), !core.headless) {
		return false
	}
	// Headless runs are unpaced: a device queue would drop the mix.
	if !core.headless {core.audio_apply(core.AUDIO_LATENCY_MS)}
	return true
}

// A batch of mixed SPU output.
platform_audio :: proc(frames: [][2]i16) {
	if batch_audible(frames) {
		host.sound_at = cpu.presents
		if host.fast {
			host.fast_heard += len(frames)
		}
	}
	pace := core.Audio_Pace.Paced
	if host.unpaced || skipping {
		pace = .Off
	} else if host.fast {
		// A phone gets through a skipped stretch only a few times faster than
		// real time, and the pieces of sound Fast keeps of it are heard as
		// stutter: it is silent there.
		pace = ODIN_PLATFORM_SUBTARGET == .Android ? .Off : .Fast
	}
	core.audio_push(frames, host.speed, pace)
}

// Peak sample, either channel, from which mixed sound counts as heard:
// -48 dBFS, over the SPU's hiss and the last of a reverb's tail.
@(private = "file")
AUDIBLE_PEAK :: 128

@(private = "file")
batch_audible :: proc(frames: [][2]i16) -> bool {
	for f in frames {
		if abs(i32(f.x)) >= AUDIBLE_PEAK || abs(i32(f.y)) >= AUDIBLE_PEAK {
			return true
		}
	}
	return false
}

platform_shutdown :: proc() {
	spu.spu_sync()
	record_close()
	core.audio_close()
	core.capture_close()
	sdl.DestroyTexture(host.texture)
	sdl.DestroyTexture(host.held)
	sdl.DestroyRenderer(host.renderer)
	sdl.DestroyWindow(host.window)
	sdl.Quit()
}

platform_should_quit :: proc() -> bool {
	return host.quit
}

@(private)
poll_events :: proc() {
	ev: sdl.Event
	for sdl.PollEvent(&ev) {
		// Android's Back: held until the player answers.
		switch core.back_hold(ev) {
		case .None:
		case .Resumed:
			pacing_rebase()
			core.audio_settle()
			continue
		case .Quit:
			host.quit = true
			continue
		}
		core.input_event(ev)
		#partial switch ev.type {
		case .QUIT:
			host.quit = true
		case .KEYDOWN:
			if !core.bind_catch_key(ev.key) && (key_hook == nil || !key_hook(ev.key)) {
				window_key(ev.key)
			}
		case .MOUSEBUTTONDOWN, .MOUSEBUTTONUP:
			if ev.type == .MOUSEBUTTONDOWN {
				core.device_used(.Keyboard)
			}
			mouse_button(ev.button)
		case .MOUSEMOTION:
			mouse_motion(ev.motion)
		case .MOUSEWHEEL:
			core.device_used(.Keyboard)
			mouse_wheel(ev.wheel)
		case .CONTROLLERBUTTONDOWN:
			window_button(sdl.GameControllerButton(ev.cbutton.button))
		case .WINDOWEVENT:
			window_event(ev.window)
		}
	}
	// The fingers on a phone's pad come by their own way (touch.odin).
	if core.touch_ui {
		touch_pump()
	}
	when ODIN_ARCH == .wasm32 {
		pad_page_follow()
	}
}

// Real nanoseconds from host.start until the emulated vblank `cycles`
// console cycles from boot is due.
@(private)
vblank_due_ns :: proc(cycles: u64) -> i64 {
	return i64(f64(io.cycles_ns(cycles)) / host.speed)
}

// Run emulated time at `speed` times real time from the next vblank on.
// Game logic still advances per emulated tick, so this changes only how
// fast those ticks pass in real time. The last vblank keeps its due time, so
// the coming one is due one vblank at the new speed after it, with no gap or
// burst however often the speed changes.
set_speed :: proc(speed: f64) {
	assert(speed >= core.AUDIO_MIN_SPEED)
	if speed == host.speed {
		return
	}
	if .Perf in core.trace.active {
		core.tracef(.Perf, "speed %v -> %v", host.speed, speed)
	}
	last := io.video.elapsed - io.video.last
	last_due := time.tick_add(host.start, time.Duration(vblank_due_ns(last)))
	host.speed = speed
	host.start = time.tick_add(last_due, -time.Duration(vblank_due_ns(last)))
	// The queue's error until the new speed settles is the rebase's.
	core.audio_settle()
}

// Most display refreshes per emulated vblank (240 Hz).
@(private)
VSYNC_SHOWS_MAX :: 4

// Lock presents to the display's vblank when it refreshes at the console's
// rate or a whole multiple of it (120, 240 Hz) and emulated time runs at
// console speed: every emulated vblank then shows for exactly that many
// display refreshes, with no tearing and no dropped or doubled frame from
// the two clocks drifting apart. The display clock then sets emulated time;
// core.audio_push absorbs its small difference from the console's field
// rate, and io.vsync_shows refuses a display too far off for it (PAL
// progressive, 49.747 Hz, at 50 Hz). Any other refresh
// rate (144 Hz: 2.4 refreshes a vblank) or speed, or no pacing at all (`paced`
// false), keeps vsync off. SDL reports whole Hz and rounds 59.94 Hz timings
// down, so a rate ending in 9 is taken as the 1000/1001 one above it.
// Android's pace is the host's own always: a phone changes its display between
// 60 and 120 Hz as it likes while SDL goes on giving the rate of the start, and
// a game would run at twice its speed. Its compositor never tears.
// SDL_RenderSetVSync came in SDL 2.0.18, and the SDL2.dll that ships with
// Odin (the one Windows builds use) is 2.0.16, so it is looked up when the
// renderer is made; without it vsync stays off.
@(private)
render_set_vsync: proc "c" (renderer: ^sdl.Renderer, vsync: sdl.bool) -> i32

@(private)
SDL_LIBRARY :: "SDL2.dll" when ODIN_OS == .Windows else "libSDL2-2.0.0.dylib" when ODIN_OS == .Darwin else "libSDL2.so" when ODIN_OS == .Linux && ODIN_PLATFORM_SUBTARGET == .Android else "libSDL2-2.0.so.0"

// Find SDL_RenderSetVSync, an SDL 2.0.18 addition that the bindings do not
// declare, so a build runs against an older runtime too. Each host has its own
// way to reach the symbol (render_set_vsync_darwin.odin and
// render_set_vsync_unix.odin).
render_set_vsync_load :: proc() {
	handle := render_set_vsync_handle()
	if handle == nil {
		return
	}
	render_set_vsync = auto_cast sdl.LoadFunction(handle, "SDL_RenderSetVSync")
}

@(private)
vsync_update :: proc(paced: bool) {
	mode: sdl.DisplayMode
	shows := 0
	if ODIN_PLATFORM_SUBTARGET != .Android && paced && !host.vsync_wrong && host.speed == 1 && sdl.GetWindowDisplayMode(host.window, &mode) == 0 {
		hz := f64(mode.refresh_rate)
		if mode.refresh_rate % 10 == 9 {
			hz = f64(mode.refresh_rate + 1) * 1000 / 1001
		}
		pal := io.video.line == io.LINE_PAL
		shows = io.vsync_shows(hz, pal, gpu.gp.mode & 0x20 != 0, VSYNC_SHOWS_MAX)
	}
	want := shows > 0
	host.vsync_shows = max(shows, 1)
	if want == host.vsync {
		return
	}
	if render_set_vsync == nil || render_set_vsync(host.renderer, sdl.bool(want)) != 0 {
		// Backend cannot switch: stay on sleep pacing.
		want = false
	}
	host.vsync = want
	if .Perf in core.trace.active {
		core.tracef(.Perf, "vsync %v (%d Hz)", want, mode.refresh_rate)
	}
}

// Make the current vblank due now.
@(private)
pacing_rebase :: proc() {
	host.start = time.tick_add(time.tick_now(), -time.Duration(vblank_due_ns(io.video.elapsed)))
}

// A positive present count from the setting `name`, or `def` when it is
// unset.
@(private)
env_period :: proc(name: string, def: u64) -> (u64, bool) {
	spec := core.env(name)
	if spec == "" {
		return def, true
	}
	n, ok := strconv.parse_u64(spec, 10)
	if !ok || n == 0 {
		fmt.eprintf("%s: expected a positive present count: %s\n", core.env_name(name), spec)
		return 0, false
	}
	return n, true
}

// Debug aid: with DUMP=<dir>, write the displayed area on the presents
// core.dump_due picks and main RAM every ram_every presents.
@(private)
dump_frame :: proc() {
	if core.dump_due(cpu.presents, host.ram_every) {
		core.dump_put("ram", "bin", cpu.presents, cpu.ram[:])
	}
	if !core.dump_due(cpu.presents) || gpu.display.w <= 0 || gpu.display.h <= 0 {
		return
	}
	fw, fh := frame_size()
	core.dump_ppm("frame", cpu.presents, int(fw), int(fh), frame_rgb(frame_pixels()[:fw * fh]))
	// Whole VRAM as 15-bit color, for checking off-screen uploads.
	if cpu.presents % 150 == 0 {
		core.dump_ppm("vram", cpu.presents, render.VRAM_W, render.VRAM_H, vram_rgb())
	}
}

// The picture this vblank shows as the disc's thumbnail (core.thumb_save),
// when the display is on.
@(private)
thumb_save :: proc() {
	if !gpu.display.enabled || gpu.display.w <= 0 || gpu.display.h <= 0 {
		return
	}
	fw, fh := frame_size()
	core.thumb_save(frame_pixels(), int(fw), int(fw), int(fh), .Xrgb)
}

// Under COMPAT, the picture this vblank shows as a sample
// (core.compat_sample): none with the display off or no frame converted.
@(private)
compat_sample :: proc() {
	px: []u32
	w, h: int
	if gpu.display.enabled && gpu.display.w > 0 && gpu.display.h > 0 {
		fw, fh := frame_size()
		if f := frame_pixels(); len(f) >= int(fw) * int(fh) {
			px, w, h = f, int(fw), int(fh)
		}
	}
	core.compat_sample(cpu.presents, px, w, w, h)
}

// XRGB8888 pixels as tightly packed RGB888 bytes, in temp memory.
frame_rgb :: proc(px: []u32) -> []u8 {
	out := make([]u8, len(px) * 3, context.temp_allocator)
	for c, i in px {
		out[i * 3] = u8(c >> 16)
		out[i * 3 + 1] = u8(c >> 8)
		out[i * 3 + 2] = u8(c)
	}
	return out
}

// VRAM as RGB888 read as 15-bit color, in temp memory.
@(private)
vram_rgb :: proc() -> []u8 {
	render.raster_sync()
	out := make([]u8, render.VRAM_W * render.VRAM_H * 3, context.temp_allocator)
	for c, i in render.vram {
		out[i * 3] = u8(c & 0x1f) << 3
		out[i * 3 + 1] = u8((c >> 5) & 0x1f) << 3
		out[i * 3 + 2] = u8((c >> 10) & 0x1f) << 3
	}
	return out
}

// Convert a w x h VRAM area at (x, y) into dst as XRGB8888 (the window
// texture's format, which the host GPU takes as is), tightly packed, at
// the shown target's resolution (frame_size): each VRAM pixel is a block of
// its pixels. 24-bit areas are read from VRAM and widened as blocks.
// `extra_step` names the extra picture being converted, if one is.
@(private)
convert_area :: proc(x, y, w, h: i32, depth24: bool, dst: []u32, extra_step := -1, wider := false) {
	c := Convert{x = x, y = y, w = w, h = h, depth24 = depth24, dst = dst, wider = wider}
	k := render.shown_target().shift
	if wider {
		// The wide target's draws may still be queued, at any resolution.
		render.raster_sync_wide_rows(y, h)
	}
	assert(len(dst) >= int((w << k) * (h << k)), "conversion target too small")
	if k == 0 {
		if !wider {
			// A walk's batch may still be drawn (raster_fly), into the
			// buffer the game draws next, as a rule: not the one shown. A
			// 24-bit pixel is a VRAM pixel and a half.
			render.raster_fly_read(x, y, depth24 ? (w * 3 + 1) / 2 : w, h)
		}
		convert_rows(&c, 0, h)
		return
	}
	if !depth24 && !wider && render.gpu_frames() {
		// The GPU converts into its own buffer, which is shown as is
		// (convert_display, extra_due); dst is left alone.
		slot := extra_step >= 0 ? extra_step : render.EXTRA_FRAMES
		render.gpu_frame(slot, x << k, y << k, w << k, h << k)
		return
	}
	if !depth24 {
		c.post = render.post_now()
	}
	plain := !depth24 && !wider && !render.bloom_effects && c.post == {}
	if plain && render.raster_apart(x, y, w, h) {
		// The walk's batch draws on, into the buffer the game shows next:
		// this one is converted beside it, on this thread.
		convert_rows(&c, 0, h << k)
		return
	}
	render.raster_sync()
	c.bloom = render.bloom_effects && !depth24 && render.bloom_prepare(x, y, w, h)
	if wider {
		// The glow and depth of field are worked out for the hi-res target's
		// pixels, which the wide one does not share.
		c.bloom, c.post.focus = false, 0
	}
	if c.post.focus > 0 {
		render.dof_prepare(x, y, w, h)
	}
	c.fx = c.bloom || c.post.focus > 0 || c.post.vignette || c.post.grade.on
	// A finer target's rows are converted on the raster threads.
	render.raster_parallel(proc(band, bands: i32, data: rawptr) {
			c := (^Convert)(data)
			y0, y1 := render.band_run(0, c.h << render.shown_target().shift, band, bands)
			convert_rows(c, y0, y1)
		}, rawptr(&c))
}

@(private)
Convert :: struct {
	x, y, w, h: i32,
	depth24:    bool,
	dst:        []u32,
	// From the wide target, not the shown one.
	wider:      bool,
	// Add the glow worked out for the area (bloom_prepare); the effects
	// (post.odin); whether either has anything to do.
	bloom:      bool,
	post:       render.Post,
	fx:         bool,
}

// Convert rows r0 ..< r1 (shown target pixels from the top) of c.
@(private)
convert_rows :: proc(c: ^Convert, r0, r1: i32) #no_bounds_check {
	x, y, depth24, dst := c.x, c.y, c.depth24, c.dst
	t := c.wider ? render.wide_target() : render.shown_target()
	k := t.shift
	fw := c.w << k
	o := int(r0) * int(fw)
	for row in r0 ..< r1 {
		if depth24 {
			if row > r0 && row >> k == (row - 1) >> k {
				// The same VRAM row as the one above: its copy.
				copy(dst[o:][:fw], dst[o - int(fw):][:fw])
				o += int(fw)
				continue
			}
			vy := (y + row >> k) & (render.VRAM_H - 1)
			bytes := ([^]u8)(&render.vram[vy * render.VRAM_W])[:render.VRAM_W * 2]
			start := int(x) * 2
			if start + int(c.w) * 3 <= render.VRAM_W * 2 {
				// No wrap: each 3-byte pixel 1 << k times.
				src := bytes[start:][:int(c.w) * 3]
				for i := 0; i < len(src); i += 3 {
					p := u32(src[i]) << 16 | u32(src[i + 1]) << 8 | u32(src[i + 2])
					for _ in 0 ..< 1 << k {
						dst[o] = p
						o += 1
					}
				}
				continue
			}
			for px in 0 ..< int(fw) {
				b := start + (px >> k) * 3
				r := u32(bytes[b % (render.VRAM_W * 2)])
				g := u32(bytes[(b + 1) % (render.VRAM_W * 2)])
				bl := u32(bytes[(b + 2) % (render.VRAM_W * 2)])
				dst[o] = r << 16 | g << 8 | bl
				o += 1
			}
			continue
		}
		vy := (y << k + row) & (t.h - 1)
		if k > 0 {
			line := t.rgb[vy * t.w:][:t.w]
			if c.fx {
				fh := c.h << k
				for px in 0 ..< fw {
					dst[o] = render.post_pixel(line[(x << k + px) & (t.w - 1)], &c.post, c.bloom, px, row, fw, fh)
					o += 1
				}
				continue
			}
			if x << k + fw <= t.w {
				// No wrap: a straight run the compiler can widen.
				for c, i in line[x << k:][:fw] {dst[o + i] = c & 0xffffff}
				o += int(fw)
				continue
			}
			for px in 0 ..< fw {
				dst[o] = line[(x << k + px) & (t.w - 1)] & 0xffffff
				o += 1
			}
			continue
		}
		line := t.pix[vy * t.w:][:t.w]
		if x << k + fw <= t.w {
			// No wrap: a straight run the compiler can widen. At the
			// console's resolution this runs on the main thread alone, for
			// every picture a phone shows.
			for c, i in line[x << k:][:fw] {
				p := u32(c)
				dst[o + i] = (p & 0x1f) << 19 | (p >> 5 & 0x1f) << 11 | (p >> 10 & 0x1f) << 3
			}
			o += int(fw)
			continue
		}
		for px in 0 ..< fw {
			c := u32(line[(x << k + px) & (t.w - 1)])
			dst[o] = (c & 0x1f) << 19 | (c >> 5 & 0x1f) << 11 | (c >> 10 & 0x1f) << 3
			o += 1
		}
	}
}

// The columns the wide picture adds on each side: enough to fill the window's
// own shape, 0 with widescreen off or a window no wider than 4:3.
@(private)
wide_columns :: proc() -> i32 {
	if !window.opts.widescreen {
		return 0
	}
	if host.wide_forced > 0 {
		return host.wide_forced
	}
	w, h: i32
	if sdl.GetRendererOutputSize(host.renderer, &w, &h) != 0 || h <= 0 {
		return 0
	}
	// The console's 320 columns make a 4:3 picture, so a window h high holds
	// 240 * w / h of them.
	return max((render.WIDE_COLS * 3 / 4 * w / h - render.WIDE_COLS) / 2, 0)
}

// Whether the picture this vblank shows is a wide one: the wide target is on
// and the display shows one of the console's 320-column frame buffers. Movies
// in 24 bits and the 640-column screens keep the console's 4:3.
widescreen_on :: proc() -> bool {
	return render.wide_margin() > 0 && gpu.display.w == render.WIDE_COLS && gpu.display.x == 0 && !gpu.display.depth24
}

// Whether a pass's picture of the frame buffer at column x is taken from the
// wide target (capture_extra_frame).
extra_frame_wide :: proc(x: i32) -> bool {
	return widescreen_on() && x & (render.VRAM_W - 1) == 0
}

// The wide target's area a wide picture of the frame buffer at row y shows.
@(private)
widescreen_area :: proc(y, h: i32) -> (i32, i32, i32, i32) {
	return 0, y, render.WIDE_COLS + 2 * render.wide_margin(), h
}

// Size of the displayed area as converted (convert_area).
frame_size :: proc() -> (w, h: i32) {
	k := render.shown_target().shift
	if widescreen_on() {
		_, _, w, h = widescreen_area(gpu.display.y, gpu.display.h)
		return w << k, h << k
	}
	return gpu.display.w << k, gpu.display.h << k
}

// Whether the present about to run shows the same VRAM area as the last
// one: a repeat of the game frame on screen.
display_repeats :: proc() -> bool {
	return [4]i32{gpu.display.x, gpu.display.y, gpu.display.w, gpu.display.h} == host.last_area
}

// Point host.frame at what this vblank shows: the displayed VRAM area, or
// the extra picture of a frozen-time pass when the display is repeating a
// game frame (checkpoint.odin).
@(private)
convert_display :: proc() {
	repeat := display_repeats()
	host.last_area = {gpu.display.x, gpu.display.y, gpu.display.w, gpu.display.h}
	if picture, slot, due := extra_due(repeat); due {
		host.frame, host.frame_slot = picture, slot
	} else {
		host.frame, host.frame_slot = host.converted, -1
		x, y, w, h := gpu.display.x, gpu.display.y, gpu.display.w, gpu.display.h
		wider := widescreen_on()
		if wider {
			x, y, w, h = widescreen_area(y, h)
		}
		convert_area(x, y, w, h, gpu.display.depth24, host.frame, wider = wider)
		if render.gpu_frames() && !wider && !gpu.display.depth24 && render.shown_target().shift > 0 {
			host.frame, host.frame_slot = nil, render.EXTRA_FRAMES
		}
	}
	if host.frame_slot >= 0 {
		host.frame_mark = render.gpu_frame_mark(host.frame_slot)
	}
}

// The picture this vblank shows (host.frame), waiting for the GPU to finish
// converting it when it is a GPU frame slot's.
@(private)
frame_pixels :: proc() -> []u32 {
	if host.frame == nil && host.frame_slot >= 0 {
		host.frame = render.gpu_frame_take(host.frame_slot)
	}
	return host.frame
}

// Presents between .Perf reports.
@(private)
PERF_PERIOD :: 1000

@(private)
perf_report :: proc() {
	if cpu.presents % PERF_PERIOD != 0 {
		return
	}
	now := time.tick_now()
	secs := time.duration_seconds(time.tick_diff(host.perf_mark, now))
	audio := core.audio_take_stats()
	mixed_hz := f64(audio.mixed) * io.CPU_HZ * f64(io.clock_mul) / f64(max(cpu.state.cycles - host.perf_cycles, 1))
	core.tracef(.Perf, "%d presents in %.3f s (%.1f/s), %d cycles, audio mixed %.1f Hz, queued %.1f ms (lowest %.1f), ran dry %d, dropped %d, drift %+.3f%%", PERF_PERIOD, secs, f64(PERF_PERIOD) / secs, cpu.state.cycles, mixed_hz, core.audio_queued_ms(), audio.low_ms, audio.dry, audio.dropped, audio.drift * 100)
	render.sync_perf()
	host.perf_cycles = cpu.state.cycles
	host.perf_mark = now
}

// Render scale (not a PS1 feature): the display's picture is drawn at this
// many times VRAM's resolution, 1, 2 or 4 (render_targets_set). A change
// takes effect at the next present.
render_scale: i32 = 2

// Bring the hi-res target, the converted frame buffers and the window's
// textures to render_scale. Waits while a hold keeps a picture in a texture.
@(private)
render_scale_apply :: proc() -> bool {
	k: u32 = render_scale >= 4 ? 2 : render_scale >= 2 ? 1 : 0
	if host.texture != nil && (render.shown_target().shift == k || host.holding) {
		return true
	}
	render.render_targets_set(render_scale)
	w, h := i32(render.VRAM_W) << k, i32(render.VRAM_H) << k
	delete(host.converted)
	host.converted = make([]u32, w * h)
	host.frame, host.frame_slot = host.converted, -1
	for &f in render.extra.frames {
		delete(f)
		f = make([]u32, w * h)
	}
	render.extra.ready = false
	if host.texture != nil {
		sdl.DestroyTexture(host.texture)
		sdl.DestroyTexture(host.held)
	}
	host.texture = sdl.CreateTexture(host.renderer, .XRGB8888, .STREAMING, w, h)
	host.held = sdl.CreateTexture(host.renderer, .XRGB8888, .STREAMING, w, h)
	if host.texture == nil || host.held == nil {
		fmt.eprintln("SDL_CreateTexture:", sdl.GetError())
		return false
	}
	// Both blend: a hold swaps them.
	if sdl.SetTextureBlendMode(host.texture, .BLEND) != 0 || sdl.SetTextureBlendMode(host.held, .BLEND) != 0 {
		fmt.eprintln("SDL_SetTextureBlendMode:", sdl.GetError())
		return false
	}
	host.shown_w, host.shown_h = 0, 0
	return texture_filter_apply()
}

@(private)
present :: proc() {
	replay_panel()
	cpu.presents += 1
	core.input_script_frame(cpu.presents, cpu.ram[:])
	core.trace_window()
	run_poke_script()
	run_drag_script()
	run_point_script()
	run_tap_script()
	core.run_finger_script(cpu.presents)
	if .Perf in core.trace.active {
		perf_report()
	}
	core.fast_script(cpu.presents)
	if core.fast_on && !core.headless {
		// As many as the display shows.
		if time.tick_since(host.fast_shown) < 15 * time.Millisecond {return}
		host.fast_shown = time.tick_now()
	}
	render_scale_apply()
	render.wide_set(wide_columns())
	cpu.host_wide = u32(render.wide_margin())
	host.last_mark, host.frame_mark = host.frame_mark, -1
	if gpu.display.w > 0 && gpu.display.h > 0 {
		convert_display()
	}
	if skip_black {
		host.black = frame_black()
	}
	if instant_loading && spu.cd_loading() {
		picture_still()
	} else {
		host.still = 0
	}
	dump_frame()
	movie_end_hold()
	if hold_picture > 0 {
		// The picture on screen stays in its texture; the next live one
		// goes to the other.
		if !host.holding {
			host.holding = true
			host.held, host.texture = host.texture, host.held
			host.held_area = {0, 0, host.shown_w, host.shown_h}
			host.held_wide = host.shown_wide
			host.held_edges = host.shown_edges
		}
		hold_picture -= 1
	} else {
		if host.holding {
			host.holding = false
			host.fade = hold_cut ? 0 : HOLD_FADE
			hold_cut = false
		} else if host.fade > 0 {
			host.fade -= 1
		}
		if gpu.display.enabled && gpu.display.w > 0 && gpu.display.h > 0 {
			fw, fh := frame_size()
			// The frame is a compact picture of the area, put into the
			// texture at its top left (convert_area reads VRAM with VRAM's
			// own wrap, so the area needs no place in the texture).
			src := sdl.Rect{0, 0, fw, fh}
			host.shown_wide = widescreen_on()
			sdl.UpdateTexture(host.texture, &src, &frame_pixels()[0], fw * 4)
			host.shown_w, host.shown_h = fw, fh
			host.shown_wide = widescreen_on()
			if core.touch_ui && !host.shown_wide {
				// A movie's sides are mirrored throughout: judged for each
				// picture, they changed with its content (the opening
				// movie's 57 times in 3600 presents, a side every few
				// presents, one carried while the other was mirrored).
				// A movie is over once the display leaves 24-bit colour,
				// though movie_playing still holds for its grace: the
				// title after a skip had its own logo mirrored beside it.
				movie := mdec.movie_playing() && mdec.decoded_at() > host.left_24
				host.shown_edges = movie ? {} : side_edges(frame_pixels(), fw, fh, host.shown_edges)
			}
		}
	}
	draw()
}

// Presents left to keep showing the picture already in the window instead
// of the displayed area: the game sets it while the game draws
// something not meant to be seen (a section change's set-up frame).
hold_picture := 0

// Set while a hold is under way, it ends in a cut to the live picture rather
// than the held one fading out over it: for when the two do not line up, and
// the fade would show one through the other.
hold_cut := false

// The most presents movie_end_hold keeps the picture before up.
@(private = "file")
END_HOLD :: 8

// The display leaves 24-bit colour, at a movie's end or when it is skipped,
// before the game has drawn the frame buffer it now shows: VRAM there still
// holds the movie's last picture, which read as 15-bit colour is a screen of
// noise (two presents of it when the opening was skipped). The picture
// before stays up, and is cut from rather than faded, until the game shows a
// buffer it has drawn, which it does by moving the display start.
@(private = "file")
movie_end_hold :: proc() {
	if !gpu.display.enabled {
		return
	}
	start := [2]i32{gpu.display.x, gpu.display.y}
	if host.depth24 && !gpu.display.depth24 {
		host.end_hold, host.end_at, host.left_24 = END_HOLD, start, cpu.presents
	}
	host.depth24 = gpu.display.depth24
	if host.end_hold <= 0 {
		return
	}
	if start != host.end_at {
		host.end_hold = 0
		return
	}
	host.end_hold -= 1
	if hold_picture == 0 && !host.holding {
		hold_cut = true
	}
	hold_picture = max(hold_picture, 1)
}

// While set, emulated time runs as fast as the host allows with the sound
// muted: the game sets it to hurry through a scene the player chose
// not to watch, holding the picture from before it (hold_picture).
skipping := false

// Presents a held picture takes to fade out over the live one after the hold
// (0.6 s at 60 a second).
@(private)
HOLD_FADE :: 36

// Run at every emulated vblank after input is read, before pacing; the game
// uses it to follow the game's state (e.g. to change speed).
vblank_hook: proc()

// Run when the host quits, before the learn and compat reports (psx.Boot's
// quit); nil none.
quit_hook: proc()

// Run at every emulated vblank just before present, e.g. to draw the extra
// picture present is about to show (the game's smooth motion). Not run in a
// background machine (preload.odin), which shows nothing.
present_hook: proc()

// Instant loading: while the drive reads data behind a still picture,
// emulated time runs as fast as the host allows. The game still sees the
// drive's own speed, so its loaders behave exactly as on a console; only the
// wall-clock wait goes away. Movies and XA streams keep real time, and so does
// anything animated during a load (a transition that plays while the next
// scene loads), which would otherwise flash past. On unless a port turns it
// off: the game sees nothing of it.
instant_loading := true

// Presents the picture must hold still before a load is hurried. Longer than
// the few presents a game frame is repeated for, so an animation that only
// changes every second or third present never counts as still.
@(private = "file")
STILL_PRESENTS :: 8

// Black screens: while the picture shown is all black (the game holding a
// blank screen between scenes, with only music playing), pacing is off. The
// game still counts every tick of the wait; only the wall-clock wait goes
// away. Music queued during the skip is dropped, as in any fast-forward
// (keep_sound spares what is playing). Sound from the disc (a CD-DA track or
// an XA stream: a voice over black) keeps real time whether or not keep_sound
// is on. On unless a port turns it off.
skip_black := true

// Sound plays through its own time: while sound has been heard in the last
// half second, a load (instant_loading) or a black screen (skip_black) keeps
// real time instead of being hurried, since the music goes on in emulated
// time and would be dropped, then be seconds further on when pacing
// resumes. Silent stretches are still hurried, and pacing returns the
// present sound starts. Picture holds and skipped scenes are the port's own
// and stay hurried. On unless a port turns it off: without it a menu tune
// that plays on over the black between two menus (Crash Bandicoot) comes
// back cut or seconds further on.
keep_sound := true

// Presents after the last sound that still count as sound playing, so a
// rest between two notes does not read as silence.
@(private = "file")
SOUND_HOLD :: 30

// Brightest channel value still counted as black: the dither of a fade's
// last steps leaves values this low.
@(private = "file")
BLACK_MAX :: 0x10

// Whether the displayed picture is all black (or the display is off).
@(private = "file")
frame_black :: proc() -> bool {
	if !gpu.display.enabled || gpu.display.w <= 0 || gpu.display.h <= 0 {
		return true
	}
	if host.frame_mark >= 0 {
		// The GPU flags each conversion with a lit pixel. Waiting for this
		// one is only needed when the last picture was black too: a black
		// stretch begins one present later, its first picture paced.
		if lit, known := render.gpu_frame_bright(host.last_mark); known && lit {
			return false
		}
		lit, _ := render.gpu_frame_bright(host.frame_mark)
		return !lit
	}
	fw, fh := frame_size()
	s := Frame_Scan{bytes = slice.to_bytes(frame_pixels()[:fw * fh])}
	render.raster_spare(proc(band, bands: i32, data: rawptr) {
			s := (^Frame_Scan)(data)
			lo, hi := render.band_run(0, i32(len(s.bytes)), band, bands)
			for b in s.bytes[lo:hi] {
				if b > BLACK_MAX {
					s.bright[band] = true
					return
				}
			}
		}, rawptr(&s))
	for b in s.bright {
		if b {
			return false
		}
	}
	return true
}

// The frame split into the raster threads' bands, for frame_black and
// picture_still: whether each band has a pixel above black, and its hash.
@(private = "file")
Frame_Scan :: struct {
	bytes:  []u8,
	bright: [render.MAX_BANDS]bool,
	hash:   [render.MAX_BANDS]u64,
}

// Count presents the loading picture has held still.
@(private = "file")
picture_still :: proc() {
	fw, fh := frame_size()
	s := Frame_Scan{bytes = slice.to_bytes(frame_pixels()[:max(fw * fh, 0)])}
	render.raster_spare(proc(band, bands: i32, data: rawptr) {
			s := (^Frame_Scan)(data)
			lo, hi := render.band_run(0, i32(len(s.bytes)), band, bands)
			s.hash[band] = xxhash.XXH3_64(s.bytes[lo:hi])
		}, rawptr(&s))
	h := xxhash.XXH3_64(([^]u8)(&s.hash)[:size_of(s.hash)])
	host.still = h == host.still_hash ? host.still + 1 : 0
	host.still_hash = h
}

// Skip pacing while the disc loads, the screen is black or the window holds
// an earlier picture (hold_picture: nothing live is seen); when that ends,
// make the current vblank due now so pacing resumes from here instead of
// waiting out the skipped time.
@(private)
fast_forward :: proc() -> bool {
	heard := keep_sound && host.sound_at != 0 && cpu.presents - host.sound_at <= SOUND_HOLD
	loading := instant_loading && spu.cd_loading() && host.still >= STILL_PRESENTS && !heard
	if core.fast_on || (loading || skip_black && host.black && !heard && !spu.cd_audio() || skipping || hold_picture > 0) && !mdec.movie_playing() {
		if !host.fast {
			host.fast_heard = 0
			if .Perf in core.trace.active {
				core.tracef(.Perf, "fast-forward on")
				host.fast_start = time.tick_now()
				host.fast_vblank = cpu.presents
				host.fast_cycles = io.video.elapsed
			}
		}
		host.fast = true
		return true
	}
	if host.fast {
		if .Perf in core.trace.active {
			ms := time.duration_milliseconds(time.tick_since(host.fast_start))
			n := cpu.presents - host.fast_vblank
			core.tracef(.Perf, "fast-forward off: %d vblanks in %.1f ms (%.1f ms at console speed), audio queued %.1f ms, %.1f ms of sound went by", n, ms, f64(io.cycles_ns(io.video.elapsed - host.fast_cycles)) / 1e6, core.audio_queued_ms(), f64(host.fast_heard) * 1000 / f64(AUDIO_HZ))
		}
		host.fast = false
		pacing_rebase()
		core.audio_settle()
	}
	return false
}

// Called at every emulated vblank: show the frame, read input, and keep
// emulated time from running ahead of real time. FAST=1 disables pacing.
platform_frame :: proc() {
	// All of it on the thread's own stack (core.on_host_stack): SDL calls into
	// Java from under the events, the renderer and the controllers, and
	// vblank_hook reaches the audio device and the window.
	core.on_host_stack(proc(_: rawptr) {vblank_work()})
}

// The events holding a vblank this long is no work of the frame's.
@(private = "file")
AWAY :: 250 * time.Millisecond

@(private = "file")
vblank_work :: proc() {
	// Temp memory made during a vblank is dropped at its end; nothing in the
	// program frees the temp allocator otherwise, and frame dumps put
	// megabytes in it per dump.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if io.preload_child {
		preload_frame()
		return
	}
	mark := time.tick_now()
	poll_events()
	// SDL holds the events while the app is away, and Back's question while the
	// player answers: neither is the frame's work.
	if d := time.tick_since(mark); d > AWAY {
		core.perf_gap(d)
		if host.work_mark != {} {host.work_mark = time.tick_add(host.work_mark, d)}
	}
	if present_hook != nil {
		present_hook()
	}
	present()
	// Before the pause wait, which is not work. With vsync, work includes
	// the wait for the display.
	if host.work_mark != {} {
		work := time.tick_since(host.work_mark)
		field := time.Duration(io.cycles_ns(io.video.last))
		if work > field && !host.vsync && .Perf in core.trace.active {
			core.tracef(.Perf, "late vblank: %.1f ms of work", time.duration_milliseconds(work))
		}
		// With vsync the wait for the display is no work, and a frame is late
		// when it missed the refresh it was due on.
		core.report_skipping = host.fast || host.unpaced
		core.perf_frame(max(work - host.shown_wait, 0), field / core.FAST_MAX if core.fast_on else field, work > field * 5 / 4 if host.vsync else work > field)
		// The host is behind: the queue drains at its speed, not the clocks'.
		if work > field * 5 / 4 {
			core.audio_settle()
		}
	}
	pause_wait()
	core.compat_vblank(cpu.presents, gpu.display.enabled && gpu.display.w > 0 && gpu.display.h > 0, cpu.ram[:])
	if core.compat_sample_due(cpu.presents) {
		compat_sample()
	}
	if host.quit || core.frames_done(cpu.presents) || core.input_watch_failed() != "" {
		failed := core.input_watch_failed() != ""
		if !failed {thumb_save()}
		platform_shutdown()
		when cpu.FALLBACK_COUNT {cpu.fallback_dump()}
		cpu.unmapped_print()
		when core.FLAT {cpu.flat_print()} else {cpu.interp_print()}
		if quit_hook != nil {quit_hook()}
		core.learn_report()
		core.compat_report()
		core.exit(failed ? 1 : 0, core.input_watch_failed())
	}
	if vblank_hook != nil {
		vblank_hook()
	}
	unpaced := fast_forward() || host.unpaced
	late_judge(unpaced)
	vsync_update(!unpaced)
	defer host.work_mark = time.tick_now()
	if core.fast_on && !host.unpaced {
		now := time.tick_now()
		host.fast_due = time.tick_add(host.fast_due, time.Duration(io.cycles_ns(io.video.last)) / core.FAST_MAX)
		if time.tick_diff(host.fast_due, now) > 0 {host.fast_due = now} else {core.perf_wait(host.fast_due)}
	}
	if unpaced {
		return
	}
	if host.vsync {
		// RenderPresent already waited for the display; keep the origin
		// current so sleep pacing resumes from here if vsync goes off.
		pacing_rebase()
		return
	}
	due := vblank_due_ns(io.video.elapsed)
	for {
		remaining := due - i64(time.tick_since(host.start))
		if remaining <= 0 {
			break
		}
		when ODIN_PLATFORM_SUBTARGET == .Android {
			core.perf_wait(time.tick_add(host.start, time.Duration(due)))
			break
		}
		if remaining > 1_000_000 {
			time.sleep(time.Duration(remaining - 500_000))
		}
	}
	if i64(time.tick_since(host.start)) > vblank_due_ns(io.video.elapsed + 6 * io.video.field) {
		// Fell behind (slow frame or debugger stop): resync instead of racing.
		pacing_rebase()
		core.audio_settle()
	}
}

// Vblanks running_late judges at a time.
@(private = "file")
LATE_WINDOW :: 30

// Whether the machine fell behind the console's pace over the last
// LATE_WINDOW vblanks: work a port can do without should wait.
running_late :: proc() -> bool {
	return host.late
}

@(private = "file")
late_judge :: proc(unpaced: bool) {
	host.late_n += 1
	if host.late_n < LATE_WINDOW && !unpaced {
		return
	}
	real := time.tick_since(host.late_from)
	due := time.Duration(f64(io.cycles_ns(io.video.elapsed - host.late_cycles)) / host.speed)
	// Over 7% slow, but not by so much that it was a stall (a pause, a load,
	// the app set aside), which says nothing of the pace.
	host.late = !unpaced && real > due * 15 / 14 && real < due * 4
	// Well ahead of it while the display was to hold it back: it does not.
	if !unpaced && host.vsync && host.late_paced && real < due * 4 / 5 {
		fmt.eprintfln("vsync: %d vblanks took %.0f ms of %.0f: the display does not keep the time, the host does", host.late_n, time.duration_milliseconds(real), time.duration_milliseconds(due))
		host.vsync_wrong = true
	}
	host.late_paced = !unpaced && host.vsync
	host.late_from, host.late_cycles, host.late_n = time.tick_now(), io.video.elapsed, 0
}

// Copy the display-sized area at VRAM (x, y) as extra picture `step`, shown
// at the step+1'th repeat of the frame on screen; step 0 starts a new set.
// Call inside a pass, after drawing it.
capture_extra_frame :: proc(x, y: i32, step: int) {
	assert(io.events_frozen, "extra frame captured outside a pass")
	assert(step >= 0 && step < render.EXTRA_FRAMES, "extra frame step out of range")
	if step == 0 {
		render.extra.count, render.extra.shown = 0, 0
	}
	if gpu.display.w <= 0 || gpu.display.h <= 0 || gpu.display.depth24 || step != render.extra.count {
		render.extra.ready = false
		return
	}
	render.extra.x, render.extra.y = x & (render.VRAM_W - 1), y & (render.VRAM_H - 1)
	render.extra.w, render.extra.h = gpu.display.w, gpu.display.h
	render.hi_touch(render.extra.x, render.extra.y, render.extra.w, render.extra.h)
	vx, vy, w, h := render.extra.x, render.extra.y, render.extra.w, render.extra.h
	host.extra_wide = extra_frame_wide(vx)
	if host.extra_wide {
		vx, vy, w, h = widescreen_area(vy, h)
	}
	convert_area(vx, vy, w, h, false, render.extra.frames[step][:], step, wider = host.extra_wide)
	render.extra.count += 1
	render.extra.ready = true
	if .Gpu in core.trace.active {
		core.tracef(.Gpu, "extra frame %d from %d,%d %dx%d", step, render.extra.x, render.extra.y, render.extra.w, render.extra.h)
	}
}

// Decide what present shows: the extra pictures replace, in order, the
// frames the display repeats, until the display moves to the area they were
// drawn from (that game frame itself is now up). Repeats past the last
// picture keep showing it. `slot` is the GPU frame slot the picture is the
// buffer of (the picture then nil: frame_pixels waits for it), -1 in
// software.
@(private)
extra_due :: proc(repeat: bool) -> (picture: []u32, slot: int, due: bool) {
	slot = -1
	if !render.extra.ready {
		return
	}
	if gpu.display.x == render.extra.x && gpu.display.y == render.extra.y {
		render.extra.ready = false
		return
	}
	if gpu.display.w != render.extra.w || gpu.display.h != render.extra.h || gpu.display.depth24 {
		render.extra.ready = false
		return
	}
	if !repeat {
		return
	}
	k := min(render.extra.shown, render.extra.count - 1)
	render.extra.shown += 1
	fw, fh := frame_size()
	if render.gpu_frames() && !host.extra_wide {
		return nil, k, true
	}
	return render.extra.frames[k][:fw * fh], -1, true
}
