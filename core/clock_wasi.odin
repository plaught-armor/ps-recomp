#+build wasi
package core

import "core:strconv"
import "core:time"

// The host's wall time now, as clock_start counts it. WASI has no time
// zone, so the web player passes the browser's offset from UTC in seconds
// as UTC_OFFSET (web/play.js); without it this is UTC.
clock_host :: proc() -> i64 {
	offset, _ := strconv.parse_i64(env("UTC_OFFSET"))
	return time.time_to_unix(time.now()) + offset
}
