#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// Send process pid SIGTERM; whether it was sent.
sigterm :: proc(pid: int) -> bool {
	return posix.kill(posix.pid_t(pid), .SIGTERM) == .OK
}

// How test_orphan stops a compat parent.
Stop :: enum {
	Sigterm,
	Sigkill,
}

STOPS :: [?]Stop{.Sigterm, .Sigkill}

// Stop process p as how says; whether the signal was sent.
stop :: proc(p: os.Process, how: Stop) -> bool {
	return posix.kill(posix.pid_t(p.pid), .SIGTERM if how == .Sigterm else .SIGKILL) == .OK
}

// Whether process pid runs: on Linux not one that has ended and is not reaped yet.
alive :: proc(pid: int) -> bool {
	when ODIN_OS == .Linux {
		// One that has ended keeps its pid until its parent, for an orphan the
		// system's first process, takes note of it: seconds, on some.
		if text, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.temp_allocator); err == nil {
			_, _, rest := strings.partition(string(text), ") ")
			return !strings.has_prefix(rest, "Z") && !strings.has_prefix(rest, "X")
		}
	}
	return posix.kill(posix.pid_t(pid), posix.Signal(0)) == .OK
}
