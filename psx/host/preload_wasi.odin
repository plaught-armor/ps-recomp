// Background machines on wasi: none, as there is no fork(). Callers treat a
// failed preload_fork as "no background load" and carry on, so rooms load
// when the player enters them, as on the PS1.
package psx_host

import "core:os"

preload_fork :: proc() -> (pid: i32, ok: bool) {
	return 0, false
}

preload_exit :: proc() -> ! {
	os.exit(0)
}

preload_ended :: proc(pid: i32) -> bool {
	return true
}

preload_kill :: proc(pid: i32) {
}

// Zeroed memory of `size` bytes, nil when there is none; with no children
// it is only this machine's.
preload_shared :: proc(size: int) -> rawptr {
	b, err := make([]u8, size)
	return raw_data(b) if err == nil else nil
}
