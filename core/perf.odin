// perf_android.odin's calls on every other host, which needs no help holding
// a game's clock: they do nothing, and perf_wait sleeps.
package core

@(require) import "core:time" // used only off Android

when ODIN_PLATFORM_SUBTARGET != .Android {
	perf_init :: proc() {}
	perf_thread :: proc() {}
	perf_thread_end :: proc() {}
	perf_frame :: proc(work, field: time.Duration, late: bool) {}
	perf_recording :: proc() -> bool {return false}
	perf_kept :: proc() -> int {return 0}
	perf_part :: proc(name: string, ms: f64) {}
	perf_end :: proc() {}
	perf_wait :: proc(due: time.Tick) {
		if d := time.tick_diff(time.tick_now(), due); d > 0 {time.sleep(d)}
	}
}
