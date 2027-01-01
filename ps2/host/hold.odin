package ps2_host

// Holding the game between two frames, such as while a port shows a menu.

import "core:time"
import "ps:core"
import gs "../gs"
import sdl "vendor:sdl2"

// What a port does during a hold.
Hold :: struct {
	// Each event, once the host has had it (a controller plugged in or out);
	// nil none.
	event: proc(ev: ^sdl.Event),
	// Before each picture, about 60 a second, with the window's size in
	// pixels. False ends the hold.
	frame: proc(w, h: i32) -> bool,
}

@(private = "file")
HOLD_FRAME :: time.Second / 60

// Stop the game between two frames and show its last picture until h.frame
// says to go on. Called on the thread that owns the window, from Boot.vblank.
// The game's sound stops where it is and goes on from there, and no emulated
// time passes, so the game does not know. The buttons held at the end reach
// it only once they are let go and pressed again. Closing the window quits as
// it does in the game. False at once, holding nothing, in a headless run,
// which has no window, and in netplay, where the other side would wait.
hold :: proc(h: Hold) -> bool {
	if core.headless || net_on {return false}
	h, start := h, time.tick_now()
	core.on_host_stack(proc(data: rawptr) {hold_run((^Hold)(data)^)}, &h)
	now := time.tick_now()
	// The held time is no frame's work, and nothing to catch up with.
	stats_pace += time.tick_diff(start, now)
	last, audio_tick = now, now
	return true
}

@(private = "file")
hold_run :: proc(h: Hold) {
	when ODIN_ARCH != .wasm32 {gs.gst_join(.Vblank)}
	core.input_rumble_stop()
	sound := core.audio.dev
	if sound != 0 {sdl.PauseAudioDevice(sound, true)}
	next := time.tick_now()
	for {
		ev: sdl.Event
		for sdl.PollEvent(&ev) {
			if ev.type == .QUIT {quit(0)}
			core.input_event(ev)
			if h.event != nil {h.event(&ev)}
		}
		w, ht := window_pixels()
		if !h.frame(w, ht) {break}
		if hw {gs.hw_present_again()} else {present_sdl()}
		next = time.tick_add(next, HOLD_FRAME)
		if now := time.tick_now(); time.tick_diff(next, now) > HOLD_FRAME {
			next = now
		} else if d := time.tick_diff(now, next); d > 0 {
			time.sleep(d)
		}
	}
	// h.frame may have opened another device (core.audio_apply).
	if core.audio.dev != 0 {sdl.PauseAudioDevice(core.audio.dev, false)}
	core.audio_settle()
	for &kept in hold_kept {kept = ~core.Buttons{}}
}

// The window's size in pixels.
@(private = "file")
window_pixels :: proc() -> (w, h: i32) {
	when gs.HW {
		if hw {
			sdl.Vulkan_GetDrawableSize(win, &w, &h)
			return
		}
	}
	sdl.GetRendererOutputSize(ren, &w, &h)
	return
}

// The buttons of each player down since the last hold ended.
@(private = "file")
hold_kept: [core.MAX_PLAYERS]core.Buttons

// Keep them from the game.
@(private)
hold_release :: proc(ps: ^[core.MAX_PLAYERS]core.Player_Input) {
	for &kept, i in hold_kept {
		kept &= ps[i].buttons
		ps[i].buttons -= kept
	}
}

// The software GS's last picture (tex, shown), the touch pad and the overlay.
@(private)
present_sdl :: proc() {
	sdl.SetRenderDrawColor(ren, 0, 0, 0, 255) // an overlay leaves its shade
	sdl.RenderClear(ren)
	dst := picture_rect(ren)
	if shown.x > 0 && shown.y > 0 {
		src := sdl.Rect{0, 0, i32(shown.x), i32(shown.y)}
		sdl.RenderCopy(ren, tex, &src, &dst)
	}
	if core.touch_ui {touch_draw()}
	if gs.overlay_on() {overlay_draw()}
	sdl.RenderPresent(ren)
	gs.output = {shown, {int(dst.w), int(dst.h)}, false}
}
