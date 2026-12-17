package core

import "core:fmt"
import "core:strconv"

// The console's real-time clock: a start time plus the guest time run
// since boot, so a run is reproducible from its start time alone. The
// console reads it (sceCdReadClock on PS2) as start + its own emulated
// seconds, never the host's wall time.
//
// clock_start is the local wall time at boot, as seconds since
// 1970-01-01 00:00 counted on the local calendar (the host's UTC time plus
// its zone offset, so the date and hour read from it are the local ones);
// 0 is the fixed clock, which the console reads as its own constant date
// and which does not run.
//
// DATE=fixed, DATE=host or DATE=<seconds> picks it. Without DATE, a
// play session (a window, no FRAMES, no PRESS script) takes the host's
// local time, and every test, gate or headless run the fixed clock, so
// their hashes do not move. A netplay session keeps the fixed clock: both
// peers must read the same one, and their handshake comes after the boot,
// where a game may already read it. A record writes the start (its T
// entry) and a replay takes it back, the fixed clock for a record without
// one (record.odin).
clock_start: i64

// Set clock_start from DATE (above) once headless_init has read HEADLESS
// and FRAMES; netplay says whether a netplay session is on. False, after a
// message, for a DATE that is none of fixed, host or a count of seconds.
clock_init :: proc(netplay: bool) -> bool {
	v := env("DATE")
	if netplay {
		if v != "" && v != "fixed" {
			fmt.eprintln(env_name("DATE"), "ignored: a netplay session keeps the fixed clock")
		}
		clock_start = 0
		return true
	}
	switch v {
	case "":
		play := !headless && frames == 0 && env("PRESS") == ""
		clock_start = play ? clock_host() : 0
	case "fixed":
		clock_start = 0
	case "host":
		clock_start = clock_host()
	case:
		n, ok := strconv.parse_i64(v, 10)
		if !ok || n <= 0 {
			fmt.eprintln(env_name("DATE"), "is not fixed, host or a count of seconds:", v)
			return false
		}
		clock_start = n
	}
	return true
}

Civil_Time :: struct {
	year:                         int, // full, 1970 on
	month, day:                   int, // 1-12, 1-31
	hour, minute, second:         int,
}

// The calendar date and time secs (seconds since 1970-01-01 00:00, as
// clock_start counts them) falls on; Gregorian, leap years included.
clock_civil :: proc(secs: i64) -> Civil_Time {
	days := secs / 86400
	rest := int(secs % 86400)
	if rest < 0 {
		rest += 86400
		days -= 1
	}
	// Days to year, month, day (Howard Hinnant's civil_from_days): counted
	// in 400-year eras from 0000-03-01, so February's leap day ends a year.
	z := days + 719468
	era := (z if z >= 0 else z - 146096) / 146097
	doe := z - era * 146097 // [0, 146096]
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365 // [0, 399]
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100) // [0, 365], from March 1
	mp := (5 * doy + 2) / 153 // [0, 11], March first
	t: Civil_Time
	t.day = int(doy - (153 * mp + 2) / 5 + 1)
	t.month = int(mp + 3 if mp < 10 else mp - 9)
	t.year = int(yoe + era * 400) + (1 if t.month <= 2 else 0)
	t.hour, t.minute, t.second = rest / 3600, rest / 60 % 60, rest % 60
	return t
}

// The seconds since 1970-01-01 00:00 of a calendar date and time; the
// inverse of clock_civil (Howard Hinnant's days_from_civil).
clock_seconds :: proc(t: Civil_Time) -> i64 {
	y := i64(t.year) - (1 if t.month <= 2 else 0)
	era := (y if y >= 0 else y - 399) / 400
	yoe := y - era * 400 // [0, 399]
	m := i64(t.month)
	doy := (153 * (m + (-3 if m > 2 else 9)) + 2) / 5 + i64(t.day) - 1 // [0, 365]
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy // [0, 146096]
	days := era * 146097 + doe - 719468
	return days * 86400 + i64(t.hour) * 3600 + i64(t.minute) * 60 + i64(t.second)
}
