#+build wasm32
package psx_render

import "core:strconv"

import "ps:core"

// Whether the raster pool (raster.odin) can have threads here.
@(private)
POOL :: true

@(private = "file")
workers: [MAX_THREADS]core.Host_Thread

// Start the raster pool's threads on the host's pool of Workers, as many as
// natively, half the CPUs (PS_CORES, which the page gives), and return how
// many run: 0 on a host without a pool.
@(private)
pool_start :: proc() -> i32 {
	cores := strconv.parse_int(core.env("CORES")) or_else 0
	want := clamp(cores / 2, 1, MAX_THREADS)
	for &w, i in workers[:want] {
		if !core.host_thread_start(&w, proc(_: rawptr) {raster_work()}, nil) {return i32(i)}
	}
	return i32(want)
}
