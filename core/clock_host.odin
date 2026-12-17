#+build !wasi
package core

import "core:c/libc"

// The host's local wall time now, as clock_start counts it: the C
// library's local calendar time (its zone and daylight saving applied).
clock_host :: proc() -> i64 {
	now := libc.time(nil)
	tm := libc.localtime(&now)
	if tm == nil {return i64(now)} // no local time: UTC
	return clock_seconds({
		year = int(tm.tm_year) + 1900,
		month = int(tm.tm_mon) + 1,
		day = int(tm.tm_mday),
		hour = int(tm.tm_hour),
		minute = int(tm.tm_min),
		second = min(int(tm.tm_sec), 59), // a leap second reads as :59
	})
}
