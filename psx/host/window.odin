// Host window presentation and pausing.
//
// The displayed area is drawn into a 640x480 logical canvas, so every PS1
// display mode keeps the console's 4:3 picture; a wide picture (widescreen)
// widens the canvas to hold its extra columns. Options set how that canvas
// reaches the window: desktop fullscreen, fit or whole-number scaling,
// and nearest or linear filtering.
//
// Pausing stops emulation between vblanks: the last frame stays on screen,
// dimmed, audio holds, and pacing restarts from the moment play resumes.
// Pause and resume with the Pause or P key or the controller's guide button,
// unless the config bound that key or button to the console pad. Alt+Enter
// and F11 toggle fullscreen. Closing the window quits; Esc is the console
// pad's Circle (input.odin).
package psx_host

import "base:runtime"
import "core:fmt"
import "core:time"
import sdl "vendor:sdl2"

import "ps:core"
import io "../io"
import gpu "../gpu"
import render "../render"
import cpu "../cpu"

Scale_Mode :: enum u8 {
	Fit,     // largest 4:3 picture the window holds
	Integer, // largest whole multiple of 640x480, for even pixels and lines
}

Filter :: enum u8 {
	Nearest,
	Linear,
}

// Resolution the scene is drawn at, in VRAM pixels' worth (render_scale).
Detail :: enum u8 {
	X1,
	X2,
	X4,
}

Window_Options :: struct {
	fullscreen:      bool,
	scale:           Scale_Mode,
	filter:          Filter,
	detail:          Detail,
	// Pause while the window does not have keyboard focus.
	pause_unfocused: bool,
	// Fill a window wider than 4:3 by drawing more of the scene at the sides
	// (render.wide_set), not by stretching. Menus and text boxes, laid out
	// for the console, keep their shape in the middle.
	widescreen:      bool,
}

@(private)
window: struct {
	opts:          Window_Options,
	paused:        bool,
	// The pause came from losing focus, so regaining it resumes.
	focus_paused:  bool,
	// The output size and canvas width the logical size was last applied at,
	// so a change is noticed once (logical_size_sync).
	out_w:         i32,
	out_h:         i32,
	canvas_w:      i32,
}

// Dimming over the picture while paused (alpha, 0..255).
@(private)
PAUSE_DIM :: 96

// Real time between redraws of the paused picture.
@(private)
PAUSE_REDRAW :: 50 * time.Millisecond

window_apply :: proc(o: Window_Options) -> bool {
	// The game's own menu changes options too, from a game thread.
	Call :: struct {
		o:  Window_Options,
		ok: bool,
	}
	call := Call{o = o}
	core.on_host_stack(proc(data: rawptr) {
			call := (^Call)(data)
			call.ok = window_apply_here(call.o)
		}, &call)
	return call.ok
}

@(private = "file")
window_apply_here :: proc(o: Window_Options) -> bool {
	window.opts = o
	if !set_fullscreen(o.fullscreen) {
		return false
	}
	if sdl.RenderSetIntegerScale(host.renderer, o.scale == .Integer) != 0 {
		fmt.eprintln("SDL_RenderSetIntegerScale:", sdl.GetError())
		return false
	}
	if !texture_filter_apply() {
		return false
	}
	render_scale = i32(1) << uint(o.detail)
	window_size_apply()
	if sdl.SetRenderDrawBlendMode(host.renderer, .BLEND) != 0 {
		fmt.eprintln("SDL_SetRenderDrawBlendMode:", sdl.GetError())
		return false
	}
	return true
}

// The logical canvas's width: the console's, and with a wide picture its extra
// columns, two canvas pixels each.
@(private)
canvas_width :: proc() -> i32 {
	return WINDOW_W + 4 * render.wide_margin()
}

// The console's own 4:3 canvas within the logical canvas: where 4:3 pictures
// and the on-screen display go.
@(private)
canvas_4x3 :: proc() -> sdl.Rect {
	return {2 * render.wide_margin(), 0, WINDOW_W, WINDOW_H}
}

// Keep the logical size on the canvas, and its viewport on the surface's
// current size.
//
// SDL lays the viewport out when the logical size is set and again when it
// sees a window size change, but on Android it defers that layout (it must
// not touch the EGL context while the app may be in the background), and the
// port's window starts hidden and headless anyway. A surface created after
// the last layout keeps it: the picture is drawn into the surface's old size
// in its corner (GL's origin is bottom left) instead of filling it.
//
// So the output size is watched here too and the logical size re-applied when
// either changes, which is cheap: SDL only re-lays the viewport.
@(private)
logical_size_sync :: proc() {
	w, h: i32
	if sdl.GetRendererOutputSize(host.renderer, &w, &h) != 0 {
		return
	}
	cw := canvas_width()
	if w == window.out_w && h == window.out_h && cw == window.canvas_w {
		return
	}
	window.out_w, window.out_h, window.canvas_w = w, h, cw
	canvas_place()
}

// Lay the logical canvas out on the surface: SDL in the middle, or over the
// touch pad on an upright screen (canvas_on_surface).
@(private)
canvas_place :: proc() {
	cw := canvas_width()
	sdl.RenderSetLogicalSize(host.renderer, cw, WINDOW_H)
	if !core.touch_ui {
		return
	}
	r, scale := core.pad_picture(core.pad_layout(window.out_w, window.out_h), cw, WINDOW_H)
	sdl.RenderSetScale(host.renderer, scale, scale)
	at := sdl.Rect{i32(f32(r.x) / scale + 0.5), i32(f32(r.y) / scale + 0.5), cw, WINDOW_H}
	sdl.RenderSetViewport(host.renderer, &at)
}

// Size the window to the picture's shape: the console's 4:3, or 16:9 for a
// wide picture, which then follows any size the window is given.
//
// sdl.SetWindowSize returns nothing, so there is no failure to report here: a
// window the display will not give that size keeps the size it has, and the
// picture is still scaled into it.
@(private = "file")
window_size_apply :: proc() {
	// On Android the window is the activity's surface: SDL sizes it from the
	// surface when that is created, and setting a size of our own would only
	// shrink SDL's idea of the window (the surface itself does not change),
	// which lays the picture out in a corner of the real surface.
	when ODIN_PLATFORM_SUBTARGET == .Android {
		return
	}
	// TOUCH_UI: a phone's screen, to see its controls on.
	if size := core.touch_window; size != {} {
		sdl.SetWindowSize(host.window, size.x, size.y)
		return
	}
	w: i32 = WINDOW_W
	if window.opts.widescreen {
		w = host.wide_forced > 0 ? WINDOW_W + 4 * host.wide_forced : (WINDOW_H * 16 + 8) / 9
	}
	sdl.SetWindowSize(host.window, w, WINDOW_H)
}

// Set the window textures' filter to the options'.
@(private)
texture_filter_apply :: proc() -> bool {
	mode: sdl.ScaleMode = window.opts.filter == .Linear ? .Linear : .Nearest
	if sdl.SetTextureScaleMode(host.texture, mode) != 0 || sdl.SetTextureScaleMode(host.held, mode) != 0 {
		fmt.eprintln("SDL_SetTextureScaleMode:", sdl.GetError())
		return false
	}
	return true
}

// The options in effect, including fullscreen as last toggled.
window_options :: proc() -> Window_Options {
	return window.opts
}

@(private)
set_fullscreen :: proc(wanted: bool) -> bool {
	// A phone's app is always the whole screen: SDL's fullscreen flag is what
	// hides the system bars there.
	on := wanted || ODIN_PLATFORM_SUBTARGET == .Android
	flags := on ? sdl.WINDOW_FULLSCREEN_DESKTOP : sdl.WindowFlags{}
	if sdl.SetWindowFullscreen(host.window, flags) != 0 {
		fmt.eprintln("SDL_SetWindowFullscreen:", sdl.GetError())
		return false
	}
	window.opts.fullscreen = on
	return true
}

// A feature's keys (the game's map editor), tried before the window's;
// reports whether the key was used.
key_hook: proc(k: sdl.KeyboardEvent) -> bool

// Window keys: fullscreen, pause and the debug snapshot. Reports whether the
// key was used.
@(private)
window_key :: proc(k: sdl.KeyboardEvent) -> bool {
	if k.repeat != 0 {
		return false
	}
	sc := k.keysym.scancode
	alt := k.keysym.mod & sdl.KMOD_ALT != {}
	if sc == .F11 || (sc == .RETURN && alt) {
		// A failed toggle leaves the window as it was; the error is printed.
		set_fullscreen(!window.opts.fullscreen)
		return true
	}
	if sc == .F12 && core.input.keys[sc] == {} {
		snapshot_request()
		return true
	}
	if (sc == .PAUSE || sc == .P) && core.input.keys[sc] == {} {
		set_paused(!window.paused, false)
		return true
	}
	return false
}

@(private)
window_button :: proc(b: sdl.GameControllerButton) {
	if b == .GUIDE && core.input.buttons[b] == {} {
		set_paused(!window.paused, false)
	}
}

@(private)
window_event :: proc(w: sdl.WindowEvent) {
	#partial switch w.event {
	case .FOCUS_LOST:
		mouse_focus(false, w.timestamp)
		when ODIN_PLATFORM_SUBTARGET == .Android {
			// A finger lifted while the app is away is never reported.
			core.touch_release()
		}
		if window.opts.pause_unfocused && !host.unpaced && !window.paused {
			set_paused(true, true)
		}
	case .FOCUS_GAINED:
		mouse_focus(true, w.timestamp)
		if window.focus_paused {
			set_paused(false, false)
		}
	}
}

@(private)
set_paused :: proc(on: bool, from_focus: bool) {
	window.paused = on
	window.focus_paused = on && from_focus
	if on {
		rumble_stop()
		mouse_release()
	}
	if core.audio.dev != 0 {
		sdl.PauseAudioDevice(core.audio.dev, sdl.bool(on))
	}
	if .Perf in core.trace.active {
		core.tracef(.Perf, "paused %v", on)
	}
}

// Hold emulation while paused, redrawing the dimmed picture; returns at once
// when not paused. Pacing restarts from the resume.
@(private)
pause_wait :: proc() {
	if !window.paused {
		return
	}
	draw()
	if host.dump_window {
		dump_window_picture("pause")
	}
	for window.paused && !host.quit {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		draw()
		time.sleep(PAUSE_REDRAW)
		poll_events()
	}
	pacing_rebase()
	core.audio_settle()
}

// Draw the current texture (or a held picture, and after the hold that
// picture fading out over it) with the window options, the pause dimming
// and the on-screen display. With vsync on a 120 or 240 Hz display the
// picture is presented once for each of the vblank's refreshes. Headless,
// the window is drawn only for a present that reads it back (a snapshot,
// DUMP_WINDOW, CAPTURE): nothing else sees it.
@(private)
draw :: proc() {
	if core.headless && !window_read_due() {
		return
	}
	logical_size_sync()
	compose()
	overlays_draw()
	if host.dump_window && !window.paused && core.dump_due(cpu.presents) {
		dump_window_picture("window")
	}
	snapshot_take()
	if !io.preload_child && core.capture_wanted(cpu.presents) {
		if pix, w, h, ok := window_pixels(); ok {
			core.capture_frame(pix, w, h, cpu.presents)
		}
	}
	t0 := time.tick_now()
	sdl.RenderPresent(host.renderer)
	host.shown_wait = time.tick_since(t0)
	fps_frame()
	for _ in 1 ..< (host.vsync ? host.vsync_shows : 1) {
		// The back buffer is undefined after a present: draw it again.
		compose()
		overlays_draw()
		sdl.RenderPresent(host.renderer)
	}
}

// What lies over the picture: the features' own pictures, a touch screen's
// controls over those, and the on-screen display over all.
@(private = "file")
overlays_draw :: proc() {
	osd_pictures_draw()
	if core.touch_ui {
		pad_draw()
	}
	osd_draw()
}

// Whether this present reads the window's back buffer back (draw).
@(private)
window_read_due :: proc() -> bool {
	return(
		snapshot_due() ||
		(host.dump_window && !window.paused && core.dump_due(cpu.presents)) ||
		(!io.preload_child && core.capture_wanted(cpu.presents)) \
	)
}

// The window's picture under the on-screen display.
@(private)
compose :: proc() {
	sdl.SetRenderDrawColor(host.renderer, 0, 0, 0, 255)
	sdl.RenderClear(host.renderer)
	if host.holding {
		sdl.SetTextureAlphaMod(host.held, 255)
		picture_copy(host.held, &host.held_area, host.held_wide, host.held_edges)
	} else if gpu.display.enabled && gpu.display.w > 0 && gpu.display.h > 0 {
		fw, fh := frame_size()
		src := sdl.Rect{0, 0, fw, fh}
		sdl.SetTextureAlphaMod(host.texture, 255)
		picture_copy(host.texture, &src, host.shown_wide, host.shown_edges)
		if host.fade > 0 {
			// Eased both ends (smoothstep), so neither picture pops.
			t := f32(host.fade) / (HOLD_FADE + 1)
			sdl.SetTextureAlphaMod(host.held, u8(255 * t * t * (3 - 2 * t)))
			picture_copy(host.held, &host.held_area, host.held_wide, host.held_edges)
		}
	}
	if window.paused {
		sdl.SetRenderDrawColor(host.renderer, 0, 0, 0, PAUSE_DIM)
		sdl.RenderFillRect(host.renderer, nil)
	}
}

// Draw a picture's area of `texture` into the canvas: a wide one over all of it,
// others in the console's 4:3, with the sides filled on a touch screen.
@(private = "file")
picture_copy :: proc(texture: ^sdl.Texture, src: ^sdl.Rect, wider: bool, edges: Side_Edges) {
	dst := canvas_4x3()
	area := src^
	if !wider {
		area = side_fill(texture, area, edges)
	}
	sdl.RenderCopy(host.renderer, texture, &area, wider ? nil : &dst)
}

// Debug aid for DUMP_WINDOW: save the window's back buffer, as drawn
// with every option, to <DUMP>/<kind>_<presents>.ppm.
@(private)
dump_window_picture :: proc(kind: string) {
	pix, w, h, ok := window_pixels()
	if !ok {
		return
	}
	core.dump_ppm(kind, cpu.presents, int(w), int(h), pix)
}

// The window's back buffer as tightly packed RGB888, in temp memory.
@(private)
window_pixels :: proc() -> (pix: []u8, w, h: i32, ok: bool) {
	if sdl.GetRendererOutputSize(host.renderer, &w, &h) != 0 {
		fmt.eprintln("SDL_GetRendererOutputSize:", sdl.GetError())
		return
	}
	pix = make([]u8, int(w * h * 3), context.temp_allocator)
	if sdl.RenderReadPixels(host.renderer, nil, u32(sdl.PixelFormatEnum.RGB24), raw_data(pix), w * 3) != 0 {
		fmt.eprintln("SDL_RenderReadPixels:", sdl.GetError())
		return
	}
	return pix, w, h, true
}
