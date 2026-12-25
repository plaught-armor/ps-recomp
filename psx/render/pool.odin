#+build !wasm32
package psx_render

import "core:os"
import "core:thread"

import "ps:core"

// Whether the raster pool (raster.odin) can have threads here.
@(private)
POOL :: core.THREADS

// Start the raster pool's threads, half as many as the CPUs, and return how
// many run.
@(private)
pool_start :: proc() -> i32 {
	n := clamp(os.get_processor_core_count() / 2, 1, MAX_THREADS)
	for _ in 0 ..< n {
		thread.start(thread.create(proc(_: ^thread.Thread) {raster_work()}))
	}
	return i32(n)
}
