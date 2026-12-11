// Taps on the picture, for the game to act on: a finger put down off the
// phone's pad and lifted where it was (touch.odin), or the TAP
// script.
package psx_host

import cpu "../cpu"

// Presents a tap waits to be taken. One made where nothing takes taps (a menu,
// a battle) is dropped, not acted on later.
@(private = "file")
TAP_KEPT :: 30

@(private)
taps: struct {
	// The last tap not yet taken, in display pixels, and the present it came.
	pos:     [2]f32,
	at:      u64,
	new:     bool,
	// The pad was pressed since: the player has taken the controls.
	stopped: bool,
	script:  [dynamic]Scripted_Point,
}

// The tap since the last call, in display pixels: the game's screen
// coordinates, past its own width in a wide picture's sides.
tap_take :: proc() -> (pos: [2]f32, ok: bool) {
	ok, taps.new = taps.new && cpu.presents - taps.at <= TAP_KEPT, false
	return taps.pos, ok
}

// Whether the pad was pressed since the last call, which ends whatever a tap
// started.
tap_stop_take :: proc() -> (stopped: bool) {
	stopped, taps.stopped = taps.stopped, false
	return
}

@(private)
tap_put :: proc(pos: [2]f32) {
	taps.pos, taps.at = pos, cpu.presents
	taps.new, taps.stopped = true, false
}

// Debug aid: TAP="<present>:<x>/<y>,..." taps display pixel (x, y).
@(private)
run_tap_script :: proc() {
	for e in taps.script {
		if e.at == cpu.presents {
			tap_put(e.pos)
		}
	}
}
