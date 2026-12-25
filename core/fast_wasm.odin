#+build wasm32
package core

import "base:runtime"

// Fast-forward on the play page, whose MENU is its own (web/phone.js):
// web/sdl.js calls this as it polls. want: 1 on, 0 off, -1 as it is. Whether
// it is on, for the page to show.
@(export)
fast_page :: proc "c" (want: i32) -> i32 {
	context = runtime.default_context()
	if want >= 0 {fast_set(want == 1)}
	return i32(fast_on)
}
