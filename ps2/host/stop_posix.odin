#+build linux, darwin, freebsd, openbsd, netbsd
package ps2_host

import "core:sys/posix"

// Stops the whole process (every thread) with SIGSTOP until a SIGCONT, for
// STOP_AT: the gate boots several timing runs at once, holds each one here,
// and then lets them go one at a time.
@(private)
stop_self :: proc() {
	posix.raise(.SIGSTOP)
}
