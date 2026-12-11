// Background machines on Android: none, as on Windows and macOS. There is no
// fork() on Android, and a copy of the process would carry SDL's audio device
// and the activity's surface with it. Callers treat a failed preload_fork as
// "no background load" and carry on, so rooms load when the player enters
// them, exactly as on the PS1.
#+build linux:android
package psx_host

import "core:mem"

preload_fork :: proc() -> (pid: i32, ok: bool) {
	return 0, false
}

// With no children this is only ever reached in the child, which never exists.
preload_exit :: proc() -> ! {
	for {}
}

preload_ended :: proc(pid: i32) -> bool {
	return true
}

preload_kill :: proc(pid: i32) {
}

// Zeroed memory of `size` bytes; with no children it is only the parent's, so
// a plain allocation that the process never frees is enough.
preload_shared :: proc(size: int) -> rawptr {
	m, err := mem.alloc(size)
	if err != nil {
		return nil
	}
	mem.zero_slice(([^]u8)(m)[:size])
	return m
}
