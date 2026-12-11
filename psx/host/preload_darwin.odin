// Background machines on macOS: none, as on Windows.
//
// A fork() of the game carries SDL's audio device into the child, and the
// child's copy keeps its own mixer thread running against the same hardware
// stream the parent holds. On macOS that leaves the device fed from two
// processes, which is audible as stuttering and repeats, and it can outlive
// the parent and strand a playback buffer that CoreAudio then keeps looping.
// So macOS takes the Windows path: no background room loading, and rooms load
// when the player enters them, as on the PS1.
//
// Callers treat a failed preload_fork as "no background load" and carry on.
package psx_host

import "core:sys/posix"

preload_fork :: proc() -> (pid: i32, ok: bool) {
	return 0, false
}

preload_exit :: proc() -> ! {
	posix._exit(0)
}

preload_ended :: proc(pid: i32) -> bool {
	return true
}

preload_kill :: proc(pid: i32) {
}

// Zeroed memory of `size` bytes; with no children it is only the parent's.
preload_shared :: proc(size: int) -> rawptr {
	p := posix.mmap(nil, uint(size), {.READ, .WRITE}, {.SHARED, .ANONYMOUS})
	return p == posix.MAP_FAILED ? nil : p
}
