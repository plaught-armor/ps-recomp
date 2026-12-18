#+build !wasi
package ps2_gs

// PROBE229: input-to-GPU-done latency. PS_LAT=1: at each hw_frame, an empty
// submit with its own fence follows the frame's submit (a zero-batch submit
// signals once all earlier work on the queue is done); a waiter thread waits
// the fences in order and prints, per frame, the host time from the vblank's
// input poll (lat_t_in, set by the host) to that fence, as
// "lat: v <vblank> us <micros>". Also times hw_frame's own hw_begin_slot
// (main waiting on the next slot's fence) in lat_begin_ns.

import "base:intrinsics"
import "core:fmt"
import "core:thread"
import "core:time"
import vk "vendor:vulkan"
import "ps:core"

LAT_RING :: 16

lat_t_in: i64 // host ns of this vblank's input poll (main)
lat_v: u64 // that vblank
lat_begin_ns: u64 // main: ns in hw_frame's hw_begin_slot

@(private = "file")
lat: struct {
	on:     bool,
	fence:  [LAT_RING]vk.Fence,
	t_in:   [LAT_RING]i64,
	v:      [LAT_RING]u64,
	head:   u64, // main: published
	tail:   u64, // waiter: done up to here
	drops:  u64,
	th:     ^thread.Thread,
}

lat_init :: proc() {
	if core.env("LAT") != "1" {return}
	info := vk.FenceCreateInfo{sType = .FENCE_CREATE_INFO}
	for i in 0 ..< LAT_RING {
		r := vk.CreateFence(core.vkc.device, &info, nil, &lat.fence[i])
		assert(r == .SUCCESS, "lat: vkCreateFence")
	}
	lat.th = thread.create_and_start(lat_run)
	lat.on = lat.th != nil
	fmt.eprintln("lat: on")
}

// Main, right after hw_frame's submit, on the thread that owns the queue then.
lat_frame :: proc() {
	if !lat.on {return}
	h := lat.head
	if h - intrinsics.atomic_load(&lat.tail) >= LAT_RING {
		lat.drops += 1
		return
	}
	k := h % LAT_RING
	lat.t_in[k], lat.v[k] = lat_t_in, lat_v
	r := vk.QueueSubmit(core.vkc.queue, 0, nil, lat.fence[k])
	assert(r == .SUCCESS, "lat: vkQueueSubmit")
	intrinsics.atomic_store(&lat.head, h + 1)
}

@(private = "file")
lat_run :: proc() {
	for {
		t := lat.tail
		if t == intrinsics.atomic_load(&lat.head) {
			time.sleep(50 * time.Microsecond)
			continue
		}
		k := t % LAT_RING
		r := vk.WaitForFences(core.vkc.device, 1, &lat.fence[k], true, 5_000_000_000)
		now := time.tick_now()._nsec
		if r != .SUCCESS {
			fmt.eprintfln("lat: wait %v", r)
			return
		}
		fmt.eprintfln("lat: v %d us %d", lat.v[k], (now - lat.t_in[k]) / 1000)
		vk.ResetFences(core.vkc.device, 1, &lat.fence[k])
		intrinsics.atomic_store(&lat.tail, t + 1)
	}
}
