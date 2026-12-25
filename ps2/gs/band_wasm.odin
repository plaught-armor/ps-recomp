#+build wasm32
package ps2_gs

import "ps:core"

// A band worker's thread on wasm: a Worker of the host's pool
// (core/host_thread_wasm.odin). band.odin uses no @(thread_local), and its
// workers nothing of the runtime's that one would hold.
@(private)
Band_Thread :: core.Host_Thread

// Start w's thread, running band_run(w).
@(private)
band_spawn :: proc(w: ^Band_Worker) -> bool {
	return core.host_thread_start(&w.th, proc(data: rawptr) {band_run((^Band_Worker)(data))}, w)
}

// Wait for w's Worker to return from band_run, and free its stack.
@(private)
band_reap :: proc(w: ^Band_Worker) {
	core.host_thread_reap(&w.th)
}
