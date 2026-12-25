package core

import "core:strconv"
import "core:strings"
import sdl "vendor:sdl2"

// Fast-forward: the player hurries through what a game does not let them skip.
// The console runs as fast as the machine can, at most FAST_MAX times its own
// speed, silent, and shows what pictures it has time for. The game sees none of
// it: each of its frames runs as ever. Switched in Android's menu (back.odin) and
// the play page's (fast_wasm.odin), by the pad's MENU button while it is on, and
// by F4. Never in netplay.
FAST_MAX :: 8

// The game's thread's.
fast_on: bool

// The hint Java reads for what the menu offers.
FAST_HINT :: "PS_FAST"

fast_set :: proc(on: bool) {
	on := on && !net_active()
	if on == fast_on {return}
	fast_on = on
	when ODIN_PLATFORM_SUBTARGET == .Android {sdl.SetHint(FAST_HINT, "1" if on else "0")}
}

// F4, unless the player gave it a button.
@(private)
fast_key :: proc(k: sdl.KeyboardEvent) {
	if k.repeat == 0 && k.keysym.scancode == .F4 && input.keys[sdl.Scancode.F4] == {} {fast_set(!fast_on)}
}

// FORWARD=<from>-<to>: on for these vblanks, for tests. Once a vblank.
fast_script :: proc(vblank: u64) {
	@(static) span: [2]u64
	@(static) read: bool
	if !read {
		read = true
		from, _, to := strings.partition(env("FORWARD"), "-")
		span = {strconv.parse_u64(from) or_else 0, strconv.parse_u64(to) or_else 0}
	}
	if span[1] == 0 {return}
	if vblank == span[0] {fast_set(true)}
	if vblank == span[1] {fast_set(false)}
}
