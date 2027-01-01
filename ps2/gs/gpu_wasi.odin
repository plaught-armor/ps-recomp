// No GPU GS on wasm (gpu.odin needs Vulkan): HW is false, so the host
// (ps2/host/platform.odin) takes the software GS with or without SW=1 and
// nothing here is reached.
package ps2_gs

import "core:fmt"
import sdl "vendor:sdl2"

HW :: false

census_on: bool
census_print :: proc() {}

hw_init :: proc(win: ^sdl.Window, scale: u32) -> bool {
	fmt.eprintln("gs: no GPU GS on wasm")
	return false
}

hw_screen :: proc() -> (px: []u32, w, h: int) {panic("gs: no GPU GS on wasm")}
hw_present_again :: proc() {panic("gs: no GPU GS on wasm")}
hw_snap_save :: proc(id: int) {panic("gs: no GPU GS on wasm")}
hw_snap_load :: proc(id: int) {panic("gs: no GPU GS on wasm")}
hw_state_put :: proc(d: ^[dynamic]u8) {panic("gs: no GPU GS on wasm")}
hw_state_get :: proc(d: []u8, pos: ^int) {panic("gs: no GPU GS on wasm")}
hw_download :: proc() {panic("gs: no GPU GS on wasm")}
hw_rescale :: proc(scale: u32) -> bool {panic("gs: no GPU GS on wasm")}
hw_upload :: proc(psm, bp, bw, x0, y0, w, start: u32, px: []u32) {panic("gs: no GPU GS on wasm")}
hw_copy :: proc(sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h: u32) {panic("gs: no GPU GS on wasm")}
hw_clut_moved :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n, base: u32) -> bool {panic("gs: no GPU GS on wasm")}
hw_draw :: proc(c: ^Ctx, kind: u64) {panic("gs: no GPU GS on wasm")}
hw_frame :: proc(psm, fbp, fbw, dbx, dby: u32, w, h: int) {panic("gs: no GPU GS on wasm")}
hw_output_set :: proc(fsr: bool, sharpness: int) -> bool {panic("gs: no GPU GS on wasm")}
tex_dump_init :: proc(dir: string) -> bool {
	fmt.eprintln("texture dump: the GPU GS only")
	return false
}
tex_pack_init :: proc(dir: string) -> bool {
	fmt.eprintln("texture pack: the GPU GS only")
	return false
}
tex_dump_print :: proc() {}
tex_dump_frame :: proc() {}
tdump_clut :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n, base: u32) {}
