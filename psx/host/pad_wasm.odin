#+build wasm32
package psx_host

import "base:runtime"

import "ps:core"

// The play page draws its own touch pad (web/pad.js), with the parts the app's
// would have (touch.odin pad_mode_follow).

@(private = "file")
followed: bool

@(private)
pad_page_follow :: proc() {
	followed = true
	pad_mode_follow()
}

// What the page's pad shows, for web/sdl.js as it polls: 0 on no PS1 game,
// else 4 (the left stick alone), with 1 the right one, L3 and R3 too, and with
// 2 ANALOG. press: ANALOG was pressed.
@(export)
pad_page :: proc "c" (press: i32) -> i32 {
	if !followed {
		return 0
	}
	context = runtime.default_context()
	if press != 0 && core.touch_analog != nil {
		core.touch_analog()
	}
	return 4 | (1 if core.touch_sticks && !core.touch_left_only else 0) | (2 if core.touch_analog != nil else 0)
}
