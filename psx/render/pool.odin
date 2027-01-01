#+build !wasm32
package psx_render

import "core:os"
import "core:thread"

import "ps:core"

// Whether the raster pool (raster.odin) can have threads here.
@(private)
POOL :: core.THREADS

// Start the raster pool's threads, half as many as the CPUs, and return how
// many run: the system may refuse one, and launches wait for that many. With
// none, one band, drawn by the caller.
@(private)
pool_start :: proc() -> (n: i32) {
	for _ in 0 ..< clamp(os.get_processor_core_count() / 2, 1, MAX_THREADS) {
		th := thread.create(proc(_: ^thread.Thread) {raster_work()})
		if th == nil {break}
		thread.start(th)
		n += 1
	}
	return
}
