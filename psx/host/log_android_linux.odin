// Logging to Android's logcat.
//
// Android has no console: stdout and stderr go nowhere, and Odin's own
// logger writes to them, so the port logs through liblog itself.
#+build linux:android
package psx_host

import "core:sys/android"
import "core:fmt"

log_android :: proc(text: string) {
	android.__android_log_write(.INFO, "bof4", cstring(raw_data(text)))
}

// log_androidf: a formatted line, for a message with numbers in it.
log_androidf :: proc(fmt_str: string, args: ..any) {
	log_android(fmt.tprintf(fmt_str, ..args))
}
