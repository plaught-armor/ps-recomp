// What the software GS shares with the GPU GS (gpu.odin), which not every
// target builds: the switch between them, local memory's page count, and
// the save state regions, and the floor and ceil both rasterise with.
package ps2_gs

import "base:intrinsics"
import "base:runtime"
import "core:mem"

// floor and ceil of an f32 through LLVM's own (one roundss on amd64, one
// f32x4.floor on wasm), equal to core:math's for every input. core:math's are
// built on modf, which Odin dev-2026-12 no longer inlines: on dev-2026-12
// Jak's GS runs about 9% fewer cycles with these.
@(private)
floor_f32 :: #force_inline proc "contextless" (x: f32) -> f32 {
	return intrinsics.simd_extract(intrinsics.simd_floor(#simd[4]f32{x, x, x, x}), 0)
}

@(private)
ceil_f32 :: #force_inline proc "contextless" (x: f32) -> f32 {
	return intrinsics.simd_extract(intrinsics.simd_ceil(#simd[4]f32{x, x, x, x}), 0)
}

// Set by hw_init: draws, transfers and scanout go to the GPU.
hw_on: bool

// Set by tex_dump_init (texdump.odin): PS_TEXTURE_DUMP writes the textures
// draws sample.
tex_dump_on: bool

// Set by tex_pack_init (texpack.odin): PS_TEXTURE_PACK replaces the textures
// draws sample with PNGs named as the dump names them.
tex_pack_on: bool

// Either of the two: the upload, CLUT and bind hooks of texdump.odin run.
tex_hook_on: bool

@(private)
PAGES :: 512 // 8 KiB pages of local memory

@(private)
Page_Set :: [PAGES / 64]u64

// Emulated GS state outside gs, for save states (add registers a
// region): the front end's, and local memory itself when the software GS
// holds it; the GPU GS saves its copy through hw_snap_save/hw_snap_load.
snap_regions :: proc(add: Snap_Add) {
	snap_one(add, &xfer, "gs:xfer")
	snap_one(add, &clut, "gs:clut")
	snap_one(add, &cbp0, "gs:cbp0")
	snap_one(add, &cbp1, "gs:cbp1")
	snap_one(add, &cur, "gs:cur")
	snap_one(add, &queue, "gs:queue")
	snap_one(add, &nq, "gs:nq")
	if !hw_on {snap_one(add, &vram, "gs:vram")}
}

// core.snap_add_bytes's shape: bytes, name, their elements' type.
Snap_Add :: proc(b: []u8, name: string, elem: ^runtime.Type_Info)

@(private = "file")
snap_one :: proc(add: Snap_Add, p: ^$T, name: string) {
	add(mem.ptr_to_bytes(p), name, type_info_of(T))
}

// GPU_TS=-1 (gpu_ts.odin), read by STATS=2's per-frame lines: the GPU time
// of each slot whose fence the host waited on, and the host's waits, on a
// slot's fence (the next slot's start, a readback, the screen's copy) and
// on the GS thread (gst_join). Totals since the start: a reader takes
// differences. gpu_max is the longest slot since the reader cleared it.
Gpu_Census :: struct {
	on:                                  bool,
	gpu_ms, gpu_max:                     f64,
	slots:                               int,
	fence_ns, read_ns, screen_ns, gst_ns: u64,
}
gpu_census: Gpu_Census

// PROBE230 (card 230 census, branch card230p only): totals since the start,
// the per-frame stats line prints differences. Main: pk_ns, xf_ns, fr. Back
// thread: the rest (read racily by main; u64 loads do not tear on amd64).
P230 :: struct {
	pk_ns, xf_ns, idle_ns, ovf_ns: u64, // pk_ns, xf_ns, idle_ns: TSC ticks
	pk_n, xf_n: u64, // gst_packed, gst_transfer calls
	ovf: [8]u64, // upload, clut keep, jobs, verts, states, cluts, screen, other
	verts, prims, closed, closed_verts, zmis, states, up_words, cluts: u64,
	fr: [9]u64, // hw_frame: flush scan close acquire record submit present begin total
	// card 230 B0 (branch card230b), back thread:
	bar:  [9]u64, // barriers by caller: flush_draws clut_run dispatch upload snap snap_direct fill frame other
	disp: [9]u64, // dispatches by Gts_Kind, [8] fills
	rp, draws, copies, submits, culled: u64,
	br_ns, gap_ns, ovl_ns, br_n: u64, // whole-command-buffer brackets: busy, idle between, overlap
	ts_over, marks, groups: u64, // slots past 4096 timestamps (the old cap), timestamps, groups
	kms: [9]f64, // census group ms by first Gts_Kind, [8] groups with no kind
}
p230: P230
