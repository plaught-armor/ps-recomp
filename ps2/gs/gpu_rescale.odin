#+build !wasi
package ps2_gs

import vk "vendor:vulkan"
import "ps:core"

// Change the internal resolution between two frames, the GS thread idle.
// Local memory keeps its first sample layer, as a state file does, so the
// buffers the game does not draw again stay at the detail they had there.
// False, with nothing changed, when the device has not the memory, or while
// snapshots hold copies of the old size (rollback, SNAPTEST).
hw_rescale :: proc(scale: u32) -> bool {
	if scale == hw.scale {return true}
	if scale < 1 || scale > 8 || len(hw_snaps) > 0 {return false}
	// The new buffers first: the old ones stay if these cannot all be made.
	layers := int(scale * scale)
	scan_size := DISP_W * DISP_H * layers * 4
	made: [dynamic; GS_SLOTS + 4]core.Vk_Buf
	make_buf :: proc(made: ^[dynamic; GS_SLOTS + 4]core.Vk_Buf, size: int, usage: vk.BufferUsageFlags) -> bool {
		b, r, what := core.vk_buf_make(size, usage, {.DEVICE_LOCAL})
		if !core.vk_ok(r, what) {return false}
		append(made, b)
		return true
	}
	ok := make_buf(&made, layers * VRAM_WORDS * 4, {.STORAGE_BUFFER, .TRANSFER_SRC, .TRANSFER_DST})
	ok = ok && make_buf(&made, layers * VRAM_WORDS * 4, {.STORAGE_BUFFER, .TRANSFER_DST}) // hw.snap
	for _ in 0 ..< GS_SLOTS {ok = ok && make_buf(&made, scan_size, {.STORAGE_BUFFER, .TRANSFER_SRC})}
	if hw.window {
		ok = ok && make_buf(&made, scan_size, {.STORAGE_BUFFER}) // hw.last
		ok = ok && make_buf(&made, scan_size, {.STORAGE_BUFFER, .TRANSFER_SRC}) // hw.pres
	}
	if !ok {
		for &b in made {hw_buf_free(&b)}
		return false
	}

	state := make([dynamic]u8, core.long_allocator())
	defer delete(state)
	hw_state_put(&state) // it leaves the current slot open and empty
	vk.DeviceWaitIdle(core.vkc.device)
	hw_buf_free(&hw.vram)
	hw_buf_free(&hw.snap)
	hw_buf_free(&hw.read) // hw_screen makes it again
	hw.vram, hw.snap = made[0], made[1]
	for &b in hw.snap_wbits {b = 0xffffffff} // it holds no page yet (hw_snap)
	for &b in hw.snap_wblk {b = ~u128(0)}
	for &s, i in hw.slots {
		hw_buf_free(&s.scan)
		s.scan, s.scan_w, s.scan_h, s.pres_on = made[2 + i], 0, 0, false
	}
	if hw.window {
		hw_buf_free(&hw.last)
		hw_buf_free(&hw.pres)
		hw.last, hw.pres = made[2 + GS_SLOTS], made[3 + GS_SLOTS]
		vk.DestroyImage(core.vkc.device, hw.out_img, nil)
		vk.FreeMemory(core.vkc.device, hw.out_mem, nil)
		hw.out_img, hw.out_mem = core.vk_image_create(DISP_W * scale, DISP_H * scale, .R8G8B8A8_UNORM, {.TRANSFER_SRC, .TRANSFER_DST})
	}
	hw.last_wh = {}
	hw.scale = scale
	// A decoded texture has room for the old scale's layers only, and would be
	// decoded again in its place.
	clear(&hw.dec_map)
	hw.dec_top = DEC_FIRST
	if hw.descriptor_vram {hw_vram_describe()}
	core.state_scale = int(scale)
	pos := 0
	hw_state_get(state[:], &pos)
	return true
}

// Forget every snapshot (hw_snap_save), which hw_rescale refuses to outdate.
// The GS thread idle.
probe_hw_snaps_free :: proc() {
	vk.DeviceWaitIdle(core.vkc.device)
	for _, &b in hw_snaps {hw_buf_free(&b)}
	clear(&hw_snaps)
}
