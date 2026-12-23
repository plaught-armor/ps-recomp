#+build wasm32
// perf.odin's calls on the web, whose page keeps its own record: they do
// nothing, and perf_wait sleeps.
package core

import "core:time"

perf_init :: proc() {}
perf_thread :: proc() {}
perf_thread_end :: proc() {}
perf_frame :: proc(work, field: time.Duration, late: bool) {}
perf_done :: proc() -> bool {return false}
perf_gap :: proc(d: time.Duration) {}
perf_recording :: proc() -> bool {return false}
perf_why :: proc(why: string) {}
perf_part :: proc(name: string, ms: f64) {}
perf_end :: proc() {}
perf_wait :: proc(due: time.Tick) {
	if d := time.tick_diff(time.tick_now(), due); d > 0 {time.sleep(d)}
}
perf_turn_hook: proc(spec: string)
perf_parts_hook: proc()
