#+build !wasi
// The GPU GS: local memory lives in a GPU buffer, one copy per subsample of
// the upscaled image, and every primitive runs the per-pixel pipeline of
// draw.odin in a fragment shader (shaders/prim.frag) that reads and writes
// that memory directly, ordered by pixel interlock. Transfers are unpacked
// on the CPU (mem.odin keeps its own copy of local memory for CLUT loads)
// and stored on the GPU by compute dispatches.
//
// Commands are recorded as the GS sees them into one of two frame slots;
// each vblank submits the slot with the read circuit's output.
package ps2_gs

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:simd"
import "core:strconv"
import sdl "vendor:sdl2"
import vk "vendor:vulkan"
import "ps:core"

// This build has the GPU GS (a wasm build has none: gpu_wasi.odin).
HW :: true

// hw_draw's vertices, before they are copied to the slot. Static, not on the
// stack: prim_write reads them back right after box_visit's stores to
// hw.page_seq, and a load whose address matches a store's in the low 12 bits
// waits for it (4K aliasing). On the stack, the call depth decided whether
// they matched: a game resumed from a FLAT state (ps2/kernel cross.odin) ran
// hw_draw 0x280 bytes deeper, and Jak took 27.5 ms a frame there against
// 21.6 from boot. Here the distance is fixed by the link.
// As 16 B lanes, so each vertex is built and stored whole (see hw_lanes).
@(private)
hw_out: [6]Hw_Lanes

// Slots in the GPU ring. A third lets the CPU record a frame while the GPU
// still runs the two before it: card 229 measured jak2 -0.9 ms/f and sotc
// -1.7 ms/f, for 52 MiB more host-visible memory and up to 2 vblanks more
// pad-to-GPU latency in GPU-bound stretches.
@(private)
GS_SLOTS :: 3
@(private)
VERT_CAP :: 1 << 18 // vertices per slot (16 MiB)
@(private)
STATE_CAP :: 1 << 14
@(private)
CLUT_CAP :: 1 << 13 // CLUT copies of 512 words (16 MiB)
CLUT_PEND :: 16 // hits a load brings into clut_cur (Clut_Job.pend)
// clut.comp hardcodes pend[16] in Clut_Job's layout (JOB, 25 words) and 16 as
// its replay loop bound: change them with this.
#assert(CLUT_PEND == 16)
// Queued CLUT loads per slot: one per ring copy, plus the pending-hit-only
// loads of snapshot and state saves and hw_submit (which takes the last).
@(private)
JOB_CAP :: CLUT_CAP + 64
@(private)
CLUT_SIZE :: 512 * 4 // bytes of one table: clut_cur holds two (clut_half)
// A run's tables as hw_clut_list resolves them hold this many intervals at
// most: loads start at entry csa * 16 and cover 16 or 256 entries, so every
// interval starts at a multiple of 16. clut_list.comp's search is bounded by it.
@(private)
CLUT_IVS :: 32
// Ring copies one run resolves on the host; past it the run takes clut.comp's
// serial walk (Jak's longest runs make 65..80).
CLUT_OUTS :: 128
// Words of resolved tables per slot (Slot.lists); a run past it takes the
// serial walk.
@(private)
LIST_CAP :: 1 << 18
@(private)
UP_CAP :: 1 << 22 // transfer words per slot (16 MiB)
@(private)
CONST_Z :: 0x8000_0000 // Hw_Vert.state: z is the same at every vertex
@(private)
ZPRE :: 0x4000_0000 // Hw_Vert.state: the depth test may run before the interlock (hw_draw)
@(private)
DEC_WORDS :: 1 << 24 // decoded texture words, all layers (64 MiB)
@(private)
DEC_FIRST :: 16 // offset 0 means no decoded texture

// Layouts of Vert and State in shaders/draw.glsl.
@(private)
Hw_Vert :: struct {
	x, y, zf:    f32,
	zi:          u32,
	c:           u32, // RGBA8 (rgba8)
	s, t, q, fog: f32,
	state:       u32,
	st_min:      [2]f32, // texels: see uv_clamp; open when it doesn't apply
	st_max:      [2]f32,
	_:           [2]u32,
}
#assert(size_of(Hw_Vert) == 64)

// A Hw_Vert as its four 16 B lanes, in field order.
@(private)
Hw_Lanes :: [4]#simd[4]u32
#assert(size_of(Hw_Lanes) == size_of(Hw_Vert))

@(private)
Hw_State :: struct {
	fbp, fbw, fpsm, fbmsk:                   u32,
	zbp, zpsm, flags:                        u32,
	sx0, sx1, sy0, sy1:                      u32,
	atst, aref, afail, ztst:                 u32,
	blend, fix, fogcol:                      u32,
	tbp, tbw, tpsm, tw, th, tfx, cpsm, csa:  u32,
	wrap, umm, vmm, ta, clut:                u32,
	mip:                                     u32, // LCM | MXL << 1 | MMIN << 4 | L << 7 | K << 16
	mtb:                                     [6]u32, // levels 1..6: TBP | TBW << 16
	dec, dec_ls:                             u32, // see hw_dec: offset in hw.dec (0: none), words per layer
}

// SNAP: the texture is read from hw.snap (see hw_snap). ZFB, bit 20: the
// frame and depth buffers share a page while depth is written, so the
// depth store can change the frame bits prim.frag read before it, and
// prim.frag reads them again for the frame's store (store_old flips the
// bits that change from what it is given). SCAN, bit 21: SCANMSK masks
// the rows of one parity, the odd rows with SCAN_ODD (bit 22), else the
// even rows.
@(private)
Hw_Flag :: enum u32 {TME, FGE, ABE, FST, ATE, DATE, DATM, ZTE, ZMSK, PABE, FBA, COLCLAMP, TCC, BILINEAR, AEM, SNAP, ZFB = 20, SCAN, SCAN_ODD}
// Hw_State.flags bits 16-18, past Hw_Flag: bit 16 is set when the texture
// is a texture pack's replacement (texpack.odin), read from tpack.buf at
// dec; bits 17-18 are its k, 2^k times the texture's size a side.
@(private)
PACK_SHIFT :: 16
// Hw_State.flags bit 19: the texture is the frame and each pixel samples its
// own position (own_pixel), read in place inside the interlock, not from
// hw.snap.
@(private)
OWN_FLAG :: 1 << 19
// Every primitive on its frame reads hw.snap (tests/gs_hw compares the two).
@(private)
own_off: bool
// Mutants of snap_direct for tests/gs_hw, which must fail under each: 1
// goes in place only when the pages the primitive writes miss those it
// reads, 2 on any box however its blocks meet, 3 without the split for a
// later write to blocks read in place, 4 in place also when hw.snap holds
// the blocks read, 5 without snap_only. -1 sends every such primitive to
// hw.snap (tests/gs_hw counts the pages copied).
@(private)
direct_mut: int
// Every fill (hw_fill) drawn as a primitive (tests/gs_hw compares the two).
@(private)
fill_off: bool
// Mutants of hw_snap's hoist for tests/gs_hw, which must fail under each:
// 1 hoists past blocks of the open pass, 2 past pages its draws read from
// hw.snap, 3 without marking the copied pages as read by an op. -1 never
// hoists. 4: an op waits for no op that wrote a page it reads (hw_op_waits).
@(private)
snap_mut: int = #config(SNAP_MUT, 0)
// The mutant of prim_write's skip to run: 1 skips with pw_live ended, 2
// takes the frame block past pw_px's right edge as marked.
@(private)
pw_mut: int = #config(PW_MUT, 0)
// The mutant of the column masks for tests/gs_hw, which must fail under
// each: 1 marks and tests whole blocks (geo_cols), 2 drops the last column
// a texture's box reaches on each page when it reaches more than one
// (tex_box_spans).
@(private)
col_mut: int = #config(COL_MUT, 0)
// The mutant of box_axis's narrow region repeat for tests/gs_hw, which must
// fail under each: 1 takes the wide box (next power of two), 2 maps the
// box's two ends alone.
@(private)
region_mut: int = #config(REGION_MUT, 0)
@(private)
PACK_MASK :: 7 << PACK_SHIFT

// Push constants, as declared by each shader.
@(private)
Draw_PC :: struct {
	vram, states, cluts, verts, dec, snap, pack: vk.DeviceAddress,
	scale:                                       u32,
}
// The layouts shaders/draw.glsl declares: State, and PC after it.
#assert(size_of(Hw_State) == 160 && offset_of(Draw_PC, scale) == 56)
@(private)
Upload_PC :: struct {
	vram, data:                                vk.DeviceAddress,
	psm, bp, bw, x0, y0, w, start, count, layers: u32,
}
@(private)
Copy_PC :: struct {
	vram:                                                       vk.DeviceAddress,
	sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h, layers: u32,
}
// shaders/fill.comp: word over rows of cols pages from page, per_row apart.
@(private)
Fill_PC :: struct {
	vram:                     vk.DeviceAddress,
	page, per_row, cols, word: u32,
}
@(private)
Clut_PC :: struct {
	vram, cin, cout, ring, jobs: vk.DeviceAddress, // cin, cout: halves of clut_cur
	first, count:                u32, // the jobs clut.comp runs, in order
}
@(private)
Clut_List_PC :: struct {
	vram, cin, cout, ring, jobs: vk.DeviceAddress,
	lists:                       vk.DeviceAddress, // the run's tables (hw_clut_lists)
}
// A table of a run (hw_clut_list): entries lo up to the next interval's lo
// (or 512) from one source each, by lo, the first at 0. An interval is
// lo | src << 10, src one of CLUT_CUR (clut_cur as the run found it),
// CLUT_RING | ring copy << 2 (made before the run) or CLUT_LOAD | job << 2
// (entry (i - base) & 511 of that job's load).
@(private)
Clut_List :: struct {
	iv: [CLUT_IVS]u32,
	n:  int,
}
@(private)
CLUT_CUR :: 0
@(private)
CLUT_RING :: 1
@(private)
CLUT_LOAD :: 2
// A queued CLUT load (hw_clut_job), as clut.comp reads it.
@(private)
Clut_Job :: struct {
	cpsm, cbp, cbw, cou, cov, csm2, n, base: u32,
	out:                                        u32, // ring copy index, or max(u32): none
	pend:                                       [CLUT_PEND]u32, // hw.clut_pend
}
#assert(size_of(Clut_Job) == 25 * 4)
@(private)
Decode_PC :: struct {
	vram, outp, pages:                         vk.DeviceAddress, // pages: see hw_dec
	psm, ta, aem, tw, th, nlev, stride, part: u32,
	tb:                                        [7]u32,
}
@(private)
Scan_PC :: struct {
	vram, outp, last, pres:             vk.DeviceAddress,
	psm, fbp, fbw, dbx, dby, w, h, scale: u32,
	blend:                              u32, // scanout.comp
}
@(private)
Fsr_PC :: struct {
	input_data, output_data: vk.DeviceAddress,
	input_size, output_size: [2]u32,
	pass, output_bgra:       u32,
	sharpness:               f32,
	_:                       u32,
}
#assert(size_of(Fsr_PC) == 48)

@(private)
Slot :: struct {
	cmd:                           vk.CommandBuffer,
	fence:                         vk.Fence,
	acquire:                       vk.Semaphore,
	verts, states, cluts, up, scan: core.Vk_Buf,
	jobs:                          core.Vk_Buf, // Clut_Job ring
	lists:                         core.Vk_Buf, // clut_list.comp's tables, LIST_CAP words
	fsr_a, fsr_b:                  core.Vk_Buf,
	over:                          core.Vk_Buf, // the overlay's pixels (gpu_overlay.odin)
	nverts, nstates, ncluts, nup:  int,
	njobs, nlists:                 int,
	scan_w, scan_h:                int,
	pres_on:                       bool, // present shows hw.pres, not scan
}

// A decoded texture: the texels decode.comp writes, Decode_PC's fields.
@(private)
Dec_Key :: struct {
	psm, ta, aem, tw, th, nlev: u32,
	tb:                         [7]u32,
}
@(private)
Dec_Entry :: struct {
	off, stride: u32,
	seq:         u64, // hw.seq when decoded
}
@(private)
hw: struct {
	scale:               u32,
	window:              bool,
	slots:               [GS_SLOTS]Slot,
	cur:                 int,
	shown:               int, // slot whose scan holds the last frame hw_frame put out
	held:                Slot, // shows that frame again (hw_present_again): its scan is another slot's
	vram:                core.Vk_Buf,
	down:                core.Vk_Buf, // host copy of vram's first layer, for hw_download
	read:                core.Vk_Buf, // host copy of scanout, made only when hw_screen reads it
	read_cmd:            vk.CommandBuffer,
	read_fence:          vk.Fence,
	draw_layout:         vk.PipelineLayout,
	draw_set_layout:     vk.DescriptorSetLayout,
	draw_pool:           vk.DescriptorPool,
	draw_set:            vk.DescriptorSet,
	descriptor_vram:     bool,
	comp_layout:         vk.PipelineLayout,
	prim, upload, copy:  vk.Pipeline,
	prim_add:            vk.Pipeline, // prim without the interlock, for add runs (hw_draw)
	add_run:             bool, // the open pass, or the next one, draws with prim_add
	add_a:               u32, // the alpha the open pass's add run writes, or ADD_A_NONE
	scan, clut, decode, fsr: vk.Pipeline,
	fill:                vk.Pipeline, // shaders/fill.comp (hw_fill)
	clut_list:           vk.Pipeline,
	fsr_on:              bool,
	sharpness:           int, // SHARPNESS: how far FSR 1 sharpens, 0..100
	// Window only, for interlaced frame mode (frame_fields): the last
	// scanout, and the picture shown, the average of it and the one before.
	last, pres:          core.Vk_Buf,
	last_wh:             [2]int, // size of the picture in last; 0 when none
	wide:                bool, // ASPECT=16:9: shown at 16:9, else 4:3
	// The CLUT as the last load left it, in half clut_half; a run reads it
	// there and leaves it in the other half, so no entry is read and written
	// in one dispatch (clut_list.comp's tables read it in any order).
	clut_cur:            core.Vk_Buf,
	clut_half:           u32,
	out_img:             vk.Image,
	out_mem:             vk.DeviceMemory,
	rendering:           bool, // inside vkCmdBeginRendering
	barrier_due:         bool, // a memory barrier must precede the next command
	op_due:              bool, // barrier_due is set by ops only, each in ops (hw_op_done)
	drawn:               bool, // draws recorded since the last barrier, their pages perhaps not in dirty/tex_read
	ops:                 Op, // what the ops recorded since the last barrier read and wrote
	clut_src:            Page_Set, // pages the CLUT loads queued since the last run read
	batch:               int, // first vertex not yet drawn
	// The union of the GS scissors of the vertices since batch, in GS
	// pixels (x0, y0, x1, y1 inclusive); empty while x1 < x0.
	clip:                [4]i32,
	state:               Hw_State, // last state appended
	state_idx:           u32,
	state_ok:            bool, // state is in this slot's ring
	state_key:           [2]u64, // a ctx_key whose context gives state
	clut_off:            u32, // the CLUT's copy in the slot's ring
	clut_ok:             bool,
	clut_run:            int, // the slot's first job not yet dispatched
	// The run (jobs from clut_run), resolved on the host as its jobs queue
	// (hw_clut_list): the CLUT so far, and the table of each ring copy made
	// in it, copy clut_copy0 on. clut_serial: past CLUT_OUTS copies, so
	// clut.comp walks it instead.
	clut_now:            Clut_List,
	clut_outs:           [CLUT_OUTS]Clut_List,
	clut_nouts:          int,
	clut_copy0:          int,
	clut_serial:         bool,
	// The last load while clut_ok (it left clut_off), and seq after it.
	clut_key:            Clut_Key,
	clut_seq:            u64,
	// {lo, n}: the entries lo..lo+n (mod 512) of the copy at clut_off that
	// are clut_cur's; {0, 512} after a dispatch, the load's range after a hit.
	clut_exact:          [2]u32,
	// Loads skipped as hits since the last dispatch, not yet in clut_cur:
	// ring index | base << 13 | n << 22, each load once, in order of its
	// last use; entries from clut_npend on are 0.
	clut_pend:           [CLUT_PEND]u32,
	clut_npend:          int,
	// Pages drawn since the last barrier; a primitive texturing from one
	// must wait for the barrier. Pixel interlock orders fragments by
	// framebuffer pixel, not by address, so a page drawn through a different
	// buffer layout (base, width, format) must wait for it too: owner holds
	// the layout key each dirty page was drawn through.
	dirty:               Page_Set,
	owner:               [PAGES]u32,
	fb_key, z_key:       u32,
	fb_marked:           bool, // the current state's frame/depth pages are in dirty
	// The frame and depth spans and keys the last pages_mark_owner pair
	// marked, valid (own_ok) until dirty is cleared: marking the same again
	// changes neither dirty nor owner, as only that pair writes them.
	own_fb, own_z:       [2]u32,
	own_fbk, own_zk:     u32,
	own_ok:              bool,
	// Pages textures read straight from local memory since the last barrier.
	// Fragments of different primitives at different pixels run in no fixed
	// order, so a primitive writing one of them could land before an earlier
	// primitive's read: the write waits for the barrier.
	tex_read:            Page_Set,
	// The depth pages the draws since the last barrier test without writing
	// them (ZTE without z_write): in no other set, which an upload ahead of the
	// open pass must miss as it misses tex_read.
	z_read:              Page_Set,
	// The layout key each z_read page is tested under, ZR_MIXED where two
	// differ (pages_mark_zread). Valid only where z_read holds the page.
	zr_owner:            [PAGES]u32,
	// The pages a depth value may have gone down on since the last barrier:
	// written as a frame, or as depth under a test other than GEQUAL or
	// GREATER. A GEQUAL or GREATER primitive whose depth pages miss it tests
	// before the interlock too (ZPRE), discarding what fails there.
	z_low:               Page_Set,
	// The pages written as PSMZ32 depth since the last barrier. PSMZ24 shares
	// its layout key, so no split parts them, and a PSMZ32 write that raises
	// the word can lower its low 24 bits: a PSMZ24 test meeting one waits.
	z_w32:               Page_Set,
	zpre:                bool, // the current state tests depth before the interlock too
	tex_reads:           [7][2]u32, // the current state's levels read from local memory
	tex_nreads:          int,
	tex_ok:              bool, // the current state's levels read from local memory miss dirty
	fb_pages, z_pages:   [2]u32, // first page, count
	zr_pages:            [2]u32, // the current state's depth pages tested and not written (ZTE, no z_write)
	tex_meet:            bool, // a level of the current state's texture shares a page with its frame or depth buffer
	snap_pages:          u64, // pages hw_snap has copied, one layer each (tests/gs_hw)
	// Primitives whose texture shares a page with their frame or depth
	// buffer: read in place (own_pixel), and read from hw.snap.
	own_draws:           u64,
	snap_draws:          u64,
	zpre_draws:          u64, // primitives drawn with ZPRE (tests/gs_hw)
	add_draws:           u64, // primitives drawn in add runs (tests/gs_hw)
	fills:               u64, // sprites stored by hw_fill (tests/gs_hw)
	// Writes to local memory in command order: seq counts them and page_seq
	// holds the last to write each page. A decoded texture is valid while no
	// page of its span has been written since it was decoded.
	seq:                 u64,
	page_seq:            [PAGES]u64,
	// prim_write's last marks, while pw_live: the buffers and word bits
	// (pw_key, write_key), whether it wrote depth (pw_zw) and took
	// box_visit's full-width path (pw_full), and the pixels whose blocks
	// lie inside the blocks of the box it last visited, in the frame and,
	// with depth, the depth buffer (pw_px: x0, y0, x1, y1). A primitive of
	// the same key whose box lies inside pw_px marks no page, block or word
	// bit that visit did not, so it skips the visit: its pages keep that
	// visit's seq L where they would take a later one. Every page_seq
	// comparison is against a seq taken before L (a dec_map entry, a CLUT
	// load, an upload), and a page at L or later compares the same with
	// one: so pw_live ends wherever a seq is taken, page_seq read
	// (pages_seq), a page marked otherwise (pages_write) or a mark cleared
	// (hw_split, hw_barrier, hw_snap). pw_ctx is the ctx_key pw_key was last
	// found at: one context gives one key, so at pw_ctx it holds unbuilt.
	pw_live:             bool,
	pw_zw, pw_full:      bool,
	pw_key:              [6]u32,
	pw_ctx:              [2]u64,
	pw_px:               [4]u32,
	// Decoded textures, allocated upward from DEC_FIRST in dec and all
	// dropped when it fills. Writes to them are ordered by the same barriers
	// as local memory, so an entry is rewritten in place.
	dec:                 core.Vk_Buf,
	dec_map:             map[Dec_Key]Dec_Entry,
	dec_top:             u32,
	dec_seq:             u64, // seq when the current state's texture was looked up
	// Local memory's layout, holding the pages of the textures hw_snap
	// copied; created on first use. snap_wbits holds the bits of each
	// page's words written since its last copy (all of them until the first
	// copy): a page's copy is current for a read of none of them, as a
	// PSMT4HL texture's read of the top byte of a PSMZ24 buffer drawn since.
	// snap_wblk holds, the same way, the page's columns (geo_cols: 64
	// bytes, a quarter of a block, the same bytes in every format) written
	// since its last copy: a copy is current too for a read of none of them,
	// as a sprite's read of the half of a page an earlier sprite of a
	// downscale did not draw, or a channel shuffle's read of the rows of a
	// block the sprites before it in the pass did not draw. snap_rblk holds
	// the columns the primitive hw_snap is called for reads, set by
	// tex_box_spans and cleared by hw_snap for each page it visits.
	snap:                core.Vk_Buf,
	snap_wbits:          [PAGES]u32,
	snap_wblk:           [PAGES]u128,
	snap_rblk:           [PAGES]u128,
	// A primitive whose texture columns miss every column it writes reads
	// local memory in place of hw.snap (snap_direct). dirty_blk holds the
	// columns of each page drawn since the last barrier, valid for the
	// pages of wblk_on; dread_blk the columns read that way since the last
	// barrier, valid for the pages of dread, which a later primitive writing
	// one of them splits the pass for. dpend_blk and dpend hold the current
	// primitive's reads until hw_draw has made its own splits.
	dirty_blk:           [PAGES]u128,
	wblk_on:             Page_Set,
	dread_blk:           [PAGES]u128,
	dread:               Page_Set,
	// tf_held: pages a small texel box copied to hw.snap since the last
	// TEXFLUSH, which a small box does not copy again until the next one
	// (hw_snap's hold); tf_seen is tf_gen when tf_held was last cleared,
	// tf_skips the pages left stale for it.
	tf_held:             Page_Set,
	tf_seen:             u32,
	tf_skips:            u64,
	dpend_blk:           [PAGES]u128,
	dpend:               Page_Set,
	// dsince: pages read in place since hw.snap last copied them. A copy
	// of one moves it to snap_only: the in-place read only put the copy
	// off, and paid its barrier and splits besides, so that page's reads
	// take hw.snap from then on.
	dsince:              Page_Set,
	snap_only:           Page_Set,
	// The pages of hw.snap a draw of the open pass reads, cleared with
	// dirty: a copy hoisted ahead of the pass (hw_snap) must not rewrite one.
	snap_rd:             Page_Set,
	snap_hoists:         u64, // copies hw_snap hoisted ahead of the open pass
	barriers:            u64, // memory barriers recorded
	direct_draws:        u64,
	direct_splits:       u64,
	// The transfer being gathered into one dispatch.
	up:                  struct {
		active:                                bool,
		psm, bp, bw, x0, y0, w, start, count: u32,
		first:                                 int, // index in the slot's ring
	},
}

// Start the Vulkan GS: false, reported, when there is no device that will
// do; a later failure ends the game (core's helpers).
hw_init :: proc(win: ^sdl.Window, scale: u32) -> bool {
	hw.scale, hw.window = scale, win != nil
	exts: [dynamic]cstring
	if win != nil {
		n: u32
		sdl.Vulkan_GetInstanceExtensions(win, &n, nil)
		resize(&exts, int(n))
		sdl.Vulkan_GetInstanceExtensions(win, &n, raw_data(exts))
	}
	if !core.vk_instance(exts[:]) {return false}
	if win != nil && !sdl.Vulkan_CreateSurface(win, core.vkc.instance, &core.vkc.surface) {
		fmt.eprintln("vulkan: SDL_Vulkan_CreateSurface:", sdl.GetError())
		core.vk_release()
		return false
	}
	if !core.vk_device(pixel_interlock = true) {return false}
	hw_on = true
	if win != nil {swap_create()}

	layers := int(scale * scale)
	hw.vram = core.vk_buf_create(layers * VRAM_WORDS * 4, {.STORAGE_BUFFER, .TRANSFER_SRC, .TRANSFER_DST}, {.DEVICE_LOCAL})
	hw.clut_cur = core.vk_buf_create(2 * CLUT_SIZE, {.STORAGE_BUFFER, .TRANSFER_SRC, .TRANSFER_DST}, {.DEVICE_LOCAL})
	hw.dec = core.vk_buf_create(DEC_WORDS * 4, {.STORAGE_BUFFER}, {.DEVICE_LOCAL})
	hw.dec_top = DEC_FIRST
	RING :: vk.MemoryPropertyFlags{.HOST_VISIBLE, .HOST_COHERENT}
	scan_size := DISP_W * DISP_H * layers * 4
	for &s in hw.slots {
		s.verts = core.vk_buf_create(VERT_CAP * size_of(Hw_Vert), {.STORAGE_BUFFER}, RING)
		s.states = core.vk_buf_create(STATE_CAP * size_of(Hw_State), {.STORAGE_BUFFER}, RING)
		s.cluts = core.vk_buf_create(CLUT_CAP * 512 * 4, {.STORAGE_BUFFER}, RING)
		s.jobs = core.vk_buf_create(JOB_CAP * size_of(Clut_Job), {.STORAGE_BUFFER}, RING)
		s.lists = core.vk_buf_create(LIST_CAP * 4, {.STORAGE_BUFFER}, RING)
		s.up = core.vk_buf_create(UP_CAP * 4, {.STORAGE_BUFFER, .TRANSFER_SRC}, RING) // also tpack_upload's source
		s.scan = core.vk_buf_create(scan_size, {.STORAGE_BUFFER, .TRANSFER_SRC}, {.DEVICE_LOCAL})
		s.cmd, s.fence = core.vk_cmd_create()
		sinfo := vk.SemaphoreCreateInfo {
			sType = .SEMAPHORE_CREATE_INFO,
		}
		core.vk_check(vk.CreateSemaphore(core.vkc.device, &sinfo, nil, &s.acquire), "vkCreateSemaphore")
	}
	if win != nil {
		hw.out_img, hw.out_mem = core.vk_image_create(DISP_W * scale, DISP_H * scale, .R8G8B8A8_UNORM, {.TRANSFER_SRC, .TRANSFER_DST})
		hw.last = core.vk_buf_create(scan_size, {.STORAGE_BUFFER}, {.DEVICE_LOCAL})
		hw.pres = core.vk_buf_create(scan_size, {.STORAGE_BUFFER, .TRANSFER_SRC}, {.DEVICE_LOCAL})
	}

	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(core.vkc.phys, &props)
	hw.descriptor_vram = props.vendorID == 0x10de
	if hw.descriptor_vram {
		binding := vk.DescriptorSetLayoutBinding {
			binding         = 0,
			descriptorType  = .STORAGE_BUFFER,
			descriptorCount = 1,
			stageFlags      = {.FRAGMENT},
		}
		linfo := vk.DescriptorSetLayoutCreateInfo {
			sType        = .DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
			bindingCount = 1,
			pBindings    = &binding,
		}
		core.vk_check(vk.CreateDescriptorSetLayout(core.vkc.device, &linfo, nil, &hw.draw_set_layout), "vkCreateDescriptorSetLayout")
		psize := vk.DescriptorPoolSize{type = .STORAGE_BUFFER, descriptorCount = 1}
		pinfo := vk.DescriptorPoolCreateInfo {
			sType         = .DESCRIPTOR_POOL_CREATE_INFO,
			maxSets       = 1,
			poolSizeCount = 1,
			pPoolSizes    = &psize,
		}
		core.vk_check(vk.CreateDescriptorPool(core.vkc.device, &pinfo, nil, &hw.draw_pool), "vkCreateDescriptorPool")
		ainfo := vk.DescriptorSetAllocateInfo {
			sType              = .DESCRIPTOR_SET_ALLOCATE_INFO,
			descriptorPool     = hw.draw_pool,
			descriptorSetCount = 1,
			pSetLayouts        = &hw.draw_set_layout,
		}
		core.vk_check(vk.AllocateDescriptorSets(core.vkc.device, &ainfo, &hw.draw_set), "vkAllocateDescriptorSets")
		hw_vram_describe()
		sets := [1]vk.DescriptorSetLayout{hw.draw_set_layout}
		hw.draw_layout = core.vk_layout_create({.VERTEX, .FRAGMENT}, size_of(Draw_PC), sets[:])
	} else {
		hw.draw_layout = core.vk_layout_create({.VERTEX, .FRAGMENT}, size_of(Draw_PC))
	}
	hw_prim_create(false)
	hw.comp_layout = core.vk_layout_create({.COMPUTE}, 128)
	hw.upload = core.vk_compute_pipeline(#load("shaders/upload.comp.spv"), hw.comp_layout)
	hw.copy = core.vk_compute_pipeline(#load("shaders/copy.comp.spv"), hw.comp_layout)
	hw.scan = core.vk_compute_pipeline(#load("shaders/scanout.comp.spv"), hw.comp_layout)
	hw.clut = core.vk_compute_pipeline(#load("shaders/clut.comp.spv"), hw.comp_layout)
	hw.clut_list = core.vk_compute_pipeline(#load("shaders/clut_list.comp.spv"), hw.comp_layout)
	hw.decode = core.vk_compute_pipeline(#load("shaders/decode.comp.spv"), hw.comp_layout)
	hw.fsr = core.vk_compute_pipeline(#load("shaders/fsr.comp.spv"), hw.comp_layout)
	hw.fill = core.vk_compute_pipeline(#load("shaders/fill.comp.spv"), hw.comp_layout)
	// SHARPNESS=<0..100>: how far FSR 1 sharpens the picture it enlarges, 100
	// the most (0 stops, in AMD's terms), 0 the least (2 stops).
	hw_output_set(core.env("UPSCALER") == "fsr1", strconv.parse_int(core.env("SHARPNESS")) or_else 90)
	census_on = core.env("GS_CENSUS") == "1"
	gts_init()
	if !hw.fsr_on && core.env("UPSCALER") == "fsr1" {
		fmt.eprintfln("gs: FSR 1 does not support swapchain format %v; using linear scaling", core.vkc.swap_fmt)
	}

	hw.shown = GS_SLOTS - 1
	hw.wide = core.aspect_wide()
	hw_begin_slot()
	vk.CmdFillBuffer(hw.slots[0].cmd, hw.vram.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE), 0)
	vk.CmdFillBuffer(hw.slots[0].cmd, hw.clut_cur.buf, 0, vk.DeviceSize(vk.WHOLE_SIZE), 0)
	fmt.eprintfln("gs: GPU renderer, scale %d", scale)
	if hw.fsr_on {fmt.eprintln("gs: FSR 1 EASU + RCAS output scaling")}
	return true
}

// Name local memory in the draws' descriptor set, which no submitted work may
// still use.
@(private)
hw_vram_describe :: proc() {
	info := vk.DescriptorBufferInfo{buffer = hw.vram.buf, offset = 0, range = vk.DeviceSize(vk.WHOLE_SIZE)}
	write := vk.WriteDescriptorSet {
		sType           = .WRITE_DESCRIPTOR_SET,
		dstSet          = hw.draw_set,
		dstBinding      = 0,
		descriptorCount = 1,
		descriptorType  = .STORAGE_BUFFER,
		pBufferInfo     = &info,
	}
	vk.UpdateDescriptorSets(core.vkc.device, 1, &write, 0, nil)
}

// The draw pipeline, its pack path (prim.frag PACK) compiled in only when a
// texture pack is loaded (tex_pack_init, before any draw), so a run without
// one pays nothing for it on the GPU.
hw_prim_create :: proc(pack: bool) {
	if hw.prim != 0 {vk.DestroyPipeline(core.vkc.device, hw.prim, nil)}
	if hw.prim_add != 0 {vk.DestroyPipeline(core.vkc.device, hw.prim_add, nil)}
	on := b32(pack)
	entry := vk.SpecializationMapEntry{constantID = 0, offset = 0, size = size_of(b32)}
	spec := vk.SpecializationInfo{mapEntryCount = 1, pMapEntries = &entry, dataSize = size_of(b32), pData = &on}
	frag := hw.descriptor_vram ? #load("shaders/prim_nvidia.frag.spv") : #load("shaders/prim.frag.spv")
	hw.prim = core.vk_draw_pipeline(#load("shaders/prim.vert.spv"), frag, hw.draw_layout, spec = &spec)
	// prim.frag UNORDERED: no interlock, for add runs (hw_draw).
	add := hw.descriptor_vram ? #load("shaders/prim_add_nvidia.frag.spv") : #load("shaders/prim_add.frag.spv")
	hw.prim_add = core.vk_draw_pipeline(#load("shaders/prim.vert.spv"), add, hw.draw_layout, spec = &spec)
}

// ------------------------------------------------------------- commands

@(private)
hw_barrier :: proc(cmd: vk.CommandBuffer) {
	hw_op_barrier(cmd)
	hw.dirty, hw.tex_read, hw.z_read = {}, {}, {}
	hw.wblk_on, hw.dread, hw.snap_rd = {}, {}, {}
	hw.pw_live = false
	hw.z_low, hw.z_w32 = {}, {}
	hw.fb_marked, hw.tex_ok, hw.own_ok = false, false, false
	hw.op_due = false
}

// A barrier that leaves the open pass's sets: before an op recorded ahead
// of the pass's draws (hoisted), which keep their pages in dirty and
// tex_read.
@(private)
hw_op_barrier :: proc(cmd: vk.CommandBuffer) {
	if gts.on {gts_mark(cmd, hw.cur)}
	core.vk_barrier(cmd)
	hw.barriers += 1
	hw.ops, hw.drawn = {}, false
}

// What a transfer or compute command outside a pass (an op: an upload, a
// local copy, a copy to hw.snap, a decode, a CLUT run) reads and writes:
// pages of local memory and of hw.snap, words of hw.dec, the CLUT ring.
// Back-to-back ops none of whose reads and writes meet share one barrier
// (hw_op_waits), so the ops at one pass boundary wait together.
@(private)
Op :: struct {
	src, dst: Page_Set, // local memory read, written
	snap:     Page_Set, // hw.snap written
	dec:      [2]u32, // hw.dec words written: the first, and past the last
	clut:     bool, // the CLUT ring read and written
}

// Whether an op must wait behind a barrier for the work recorded since the
// last one: draws, a command that is not an op, or an op it meets, one
// that wrote what it reads or read or wrote what it writes.
@(private)
hw_op_waits :: proc(op: ^Op) -> bool {
	if (hw.barrier_due && !hw.op_due) || hw.drawn {return true}
	o := &hw.ops
	for k in 0 ..< PAGES / 64 {
		if snap_mut != 4 && op.src[k] & o.dst[k] != 0 {return true}
		if op.dst[k] & (o.src[k] | o.dst[k]) != 0 || op.snap[k] & o.snap[k] != 0 {return true}
	}
	if op.dec[0] < op.dec[1] && o.dec[0] < o.dec[1] && op.dec[0] < o.dec[1] && o.dec[0] < op.dec[1] {return true}
	return op.clut && o.clut
}

// An op recorded: add it to ops. The next command waits behind a barrier,
// which another op may skip.
@(private)
hw_op_done :: proc(op: ^Op) {
	o := &hw.ops
	for k in 0 ..< PAGES / 64 {
		o.src[k] |= op.src[k]
		o.dst[k] |= op.dst[k]
		o.snap[k] |= op.snap[k]
	}
	if op.dec[0] < op.dec[1] {
		o.dec = o.dec[0] < o.dec[1] ? {min(o.dec[0], op.dec[0]), max(o.dec[1], op.dec[1])} : op.dec
	}
	o.clut ||= op.clut
	hw.barrier_due, hw.op_due = true, true
}

@(private)
hw_begin_slot :: proc() {
	s := &hw.slots[hw.cur]
	if gpu_census.on {gts_wait(&s.fence, &gpu_census.fence_ns)} // vk_begin's wait, timed
	core.vk_begin(s.cmd, s.fence)
	if gts.on {gts_begin(s.cmd, hw.cur)}
	s.nverts, s.nstates, s.ncluts, s.nup, s.njobs, s.nlists = 0, 0, 0, 0, 0, 0
	if census_on {cz.vd[hw.cur], cz.p.sidx = 0, max(u32)}
	hw_clut_open()
	hw.batch = 0
	hw.clip = CLIP_EMPTY
	hw.state_ok, hw.clut_ok = false, false
	assert(hw.clut_npend == 0, "gs: CLUT loads left pending past a slot")
	clear(&hw_cluts) // their copies are in an older slot's ring
	hw.rendering = false
	hw.barrier_due, hw.op_due = true, false // orders this slot after the previous one
}

@(private)
hw_end_render :: proc() {
	if hw.rendering {
		if census_on {census_pass()}
		vk.CmdEndRendering(hw.slots[hw.cur].cmd)
		if gts.on {gts_mark(hw.slots[hw.cur].cmd, hw.cur)}
		hw.rendering = false
	}
}

// Record the vertices gathered since the last flush as one draw.
@(private)
hw_flush_draws :: proc() {
	s := &hw.slots[hw.cur]
	n := s.nverts - hw.batch
	if n == 0 {return}
	if !hw.rendering {
		if hw.barrier_due {
			hw_barrier(s.cmd)
			hw.barrier_due = false
		}
		size := 2048 * hw.scale
		info := vk.RenderingInfo {
			sType      = .RENDERING_INFO,
			renderArea = {extent = {size, size}},
			layerCount = 1,
		}
		vk.CmdBeginRendering(s.cmd, &info)
		vk.CmdBindPipeline(s.cmd, .GRAPHICS, hw.add_run ? hw.prim_add : hw.prim)
		if hw.descriptor_vram {
			vk.CmdBindDescriptorSets(s.cmd, .GRAPHICS, hw.draw_layout, 0, 1, &hw.draw_set, 0, nil)
		}
		vp := vk.Viewport{0, 0, f32(size), f32(size), 0, 1}
		vk.CmdSetViewport(s.cmd, 0, 1, &vp)
		pc := Draw_PC{hw.vram.addr, s.states.addr, s.cluts.addr, s.verts.addr, hw.dec.addr, hw.snap.addr, tpack.buf.addr, hw.scale}
		vk.CmdPushConstants(s.cmd, hw.draw_layout, {.VERTEX, .FRAGMENT}, 0, size_of(pc), &pc)
		hw.rendering = true
	}
	// The fragment shader tests the GS scissor exactly; the Vulkan scissor
	// only keeps the rasterizer from running it on fragments outside every
	// scissor of the draw. A primitive reaching past them (one crossing the
	// camera plane spans the whole render area) costs nothing there.
	// Emptiness is tested in GS pixels, before CLIP_EMPTY could be scaled.
	if hw.clip[2] >= hw.clip[0] && hw.clip[3] >= hw.clip[1] {
		sc, size := i64(hw.scale), i64(2048 * hw.scale)
		x0, y0 := clamp(i64(hw.clip[0]) * sc, 0, size), clamp(i64(hw.clip[1]) * sc, 0, size)
		x1, y1 := clamp((i64(hw.clip[2]) + 1) * sc, 0, size), clamp((i64(hw.clip[3]) + 1) * sc, 0, size)
		if x1 > x0 && y1 > y0 { // else no pixel passes the shader's test
			r := vk.Rect2D{{i32(x0), i32(y0)}, {u32(x1 - x0), u32(y1 - y0)}}
			vk.CmdSetScissor(s.cmd, 0, 1, &r)
			vk.CmdDraw(s.cmd, u32(n), 1, u32(hw.batch), 0)
			if gts.on {gts.open.verts += u32(n); gts.open.kinds += {.Draw}}
			hw.drawn = true
		}
	}
	hw.batch = s.nverts
	hw.clip = CLIP_EMPTY
}

@(private)
CLIP_EMPTY :: [4]i32{max(i32), max(i32), min(i32), min(i32)}

// End the open pass: the CLUT loads queued in it, then its draws. The loads
// go first, as one dispatch, so a draw reads the ring copy of the last load
// before it in GS order even with later loads in the same pass (each load's
// copy is its own); hw_clut ends the pass at a load whose source one of the
// pass's draws wrote.
@(private)
hw_close_pass :: proc() {
	hw_clut_run()
	hw_flush_draws()
	hw_end_render()
}

// Record the CLUT loads queued since the last run as one dispatch. Resolved
// on the host (hw_clut_list), clut_list.comp makes each table the run leaves
// at once, one read an entry; otherwise clut.comp walks the jobs in order,
// each invocation on its own entry. Either reads clut_cur's half clut_half
// and leaves the CLUT in the other.
@(private)
hw_clut_run :: proc() {
	s := &hw.slots[hw.cur]
	if hw.clut_run == s.njobs {return}
	assert(!hw.rendering, "gs: CLUT loads queued behind recorded draws")
	op := Op{src = hw.clut_src, clut = true}
	if hw_op_waits(&op) {hw_barrier(s.cmd)}
	if gts.on {gts.open.kinds += {.Clut}}
	cin := hw.clut_cur.addr + vk.DeviceAddress(hw.clut_half * CLUT_SIZE)
	cout := hw.clut_cur.addr + vk.DeviceAddress((hw.clut_half ~ 1) * CLUT_SIZE)
	words := 3 * (hw.clut_nouts + 1) + hw.clut_now.n
	for t in hw.clut_outs[:hw.clut_nouts] {words += t.n}
	if !hw.clut_serial && s.nlists + words <= LIST_CAP {
		hw_clut_lists(s)
		pc := Clut_List_PC{hw.vram.addr, cin, cout, s.cluts.addr, s.jobs.addr, s.lists.addr + vk.DeviceAddress(s.nlists * 4)}
		vk.CmdBindPipeline(s.cmd, .COMPUTE, hw.clut_list)
		vk.CmdPushConstants(s.cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(pc), &pc)
		vk.CmdDispatch(s.cmd, 512 / 64, u32(hw.clut_nouts + 1), 1)
		s.nlists += words
	} else {
		pc := Clut_PC{hw.vram.addr, cin, cout, s.cluts.addr, s.jobs.addr, u32(hw.clut_run), u32(s.njobs - hw.clut_run)}
		vk.CmdBindPipeline(s.cmd, .COMPUTE, hw.clut)
		vk.CmdPushConstants(s.cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(pc), &pc)
		vk.CmdDispatch(s.cmd, 512 / 64, 1, 1)
	}
	hw.clut_half ~= 1
	hw_op_done(&op)
	hw_clut_open()
}

// Start a run at the slot's next job: the CLUT as clut_cur holds it, no
// copies made yet.
@(private)
hw_clut_open :: proc() {
	s := &hw.slots[hw.cur]
	hw.clut_run, hw.clut_copy0 = s.njobs, s.ncluts
	hw.clut_now = clut_one(CLUT_CUR)
	hw.clut_nouts, hw.clut_serial = 0, false
	hw.clut_src = {}
}

// Write the run's tables at word nlists of the slot's lists, as
// clut_list.comp reads them: a descriptor per ring copy made, in order, and
// one for the CLUT (out ~0), then each table's intervals.
@(private)
hw_clut_lists :: proc(s: ^Slot) {
	w := ([^]u32)(s.lists.ptr)[s.nlists:]
	at := u32(3 * (hw.clut_nouts + 1))
	for t, d in hw.clut_outs[:hw.clut_nouts] {
		w[3 * d], w[3 * d + 1], w[3 * d + 2] = u32(hw.clut_copy0 + d), at, u32(t.n)
		at += u32(t.n)
	}
	d := hw.clut_nouts
	w[3 * d], w[3 * d + 1], w[3 * d + 2] = max(u32), at, u32(hw.clut_now.n)
	at = u32(3 * (d + 1))
	for &t in hw.clut_outs[:hw.clut_nouts] {
		copy(w[at:][:t.n], t.iv[:t.n])
		at += u32(t.n)
	}
	copy(w[at:][:hw.clut_now.n], hw.clut_now.iv[:hw.clut_now.n])
}

// Job j, the slot's job ji, as the run's tables take it: its pending hits
// over clut_now in order, each from its copy's table when made in this run
// (else its ring copy), then its load; the result is its copy's table too.
@(private)
hw_clut_list :: proc(j: ^Clut_Job, ji: int) {
	if hw.clut_serial {return}
	for e in j.pend {
		if e >> 22 == 0 {continue} // no hit: hw_clut pends loads of n != 0 only
		c := int(e & 8191)
		src := clut_one(CLUT_RING | u32(c) << 2)
		if c >= hw.clut_copy0 {src = hw.clut_outs[c - hw.clut_copy0]}
		clut_over(&hw.clut_now, &src, (e >> 13) & 511, e >> 22)
	}
	load := clut_one(CLUT_LOAD | u32(ji) << 2)
	clut_over(&hw.clut_now, &load, j.base, j.n)
	if j.out == max(u32) {return}
	if hw.clut_nouts == CLUT_OUTS {
		hw.clut_serial = true
		return
	}
	assert(int(j.out) == hw.clut_copy0 + hw.clut_nouts, "gs: CLUT copy made out of order in a run")
	hw.clut_outs[hw.clut_nouts] = hw.clut_now
	hw.clut_nouts += 1
}

// A table of one source.
@(private)
clut_one :: proc(src: u32) -> Clut_List {
	t := Clut_List{n = 1}
	t.iv[0] = src << 10
	return t
}

// Entries base..base+n (mod 512, n <= 512) of d from s, the rest as they were.
@(private)
clut_over :: proc(d, s: ^Clut_List, base, n: u32) {
	if n == 0 {return}
	end := base + n
	clut_over_span(d, s, base, min(end, 512))
	if end > 512 {clut_over_span(d, s, 0, end - 512)}
}

// Entries lo..hi-1 (lo < hi <= 512) of d from s.
@(private)
clut_over_span :: proc(d, s: ^Clut_List, lo, hi: u32) {
	t: Clut_List
	at_hi: u32 // d's source at entry hi
	for e in d.iv[:d.n] {
		if e & 1023 < lo {clut_iv_add(&t, e)}
		if e & 1023 <= hi {at_hi = e >> 10}
	}
	for e, k in s.iv[:s.n] {
		end: u32 = k + 1 < s.n ? s.iv[k + 1] & 1023 : 512
		a, b := max(e & 1023, lo), min(end, hi)
		if a < b {clut_iv_add(&t, a | e >> 10 << 10)}
	}
	if hi < 512 {clut_iv_add(&t, hi | at_hi << 10)}
	for e in d.iv[:d.n] {
		if e & 1023 > hi {clut_iv_add(&t, e)}
	}
	d^ = t
}

// Interval e after t's last, which it extends when of the same source.
@(private)
clut_iv_add :: proc(t: ^Clut_List, e: u32) {
	if t.n > 0 && t.iv[t.n - 1] >> 10 == e >> 10 {return}
	assert(t.n < CLUT_IVS, "gs: a CLUT table past CLUT_IVS intervals")
	t.iv[t.n] = e
	t.n += 1
}

// Make every draw so far visible to the commands after.
@(private)
hw_split :: proc() {
	hw_close_pass()
	hw.barrier_due, hw.op_due = true, false
	hw.dirty, hw.tex_read, hw.z_read = {}, {}, {}
	hw.wblk_on, hw.dread, hw.snap_rd = {}, {}, {}
	hw.pw_live = false
	hw.z_low, hw.z_w32 = {}, {}
	hw.fb_marked, hw.tex_ok, hw.own_ok = false, false, false
	hw.add_a = ADD_A_NONE
}

// No alpha written yet in the open pass (hw.add_a).
@(private)
ADD_A_NONE :: max(u32)

// Record a dispatch after the open pass: an op behind a barrier only if it
// must wait (hw_op_waits), anything else (op nil) always.
@(private)
hw_dispatch :: proc(p: vk.Pipeline, pc: ^$T, gx, gy: u32, op: ^Op = nil) where size_of(T) <= 128 {
	hw_close_pass()
	cmd := hw.slots[hw.cur].cmd
	if op == nil || hw_op_waits(op) {hw_barrier(cmd)}
	vk.CmdBindPipeline(cmd, .COMPUTE, p)
	if gts.on {gts.open.kinds += {gts_kind(p)}}
	vk.CmdPushConstants(cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(T), pc)
	vk.CmdDispatch(cmd, gx, gy, 1)
	if op != nil {
		hw_op_done(op)
	} else {
		hw.barrier_due, hw.op_due = true, false
	}
}

// Every primitive calls this, and few find an upload pending: the test is
// inline and the call is made only for one.
@(private)
hw_flush_upload :: #force_inline proc() {
	if hw.up.active {hw_flush_upload_run()}
}

@(private)
hw_flush_upload_run :: proc() {
	u := &hw.up
	u.active = false
	s := &hw.slots[hw.cur]
	pc := Upload_PC {
		vram   = hw.vram.addr,
		data   = s.up.addr + vk.DeviceAddress(u.first * 4),
		psm    = u.psm,
		bp     = u.bp,
		bw     = u.bw,
		x0     = u.x0,
		y0     = u.y0,
		w      = u.w,
		start  = u.start,
		count  = u.count,
		layers = hw.scale * hw.scale,
	}
	span := rect_pages(u.psm, u.bp, u.bw, u.x0, u.y0 + u.start / u.w, u.w, (u.start + u.count - 1) / u.w - u.start / u.w + 1)
	pages_write(span)
	if census_on {
		census_wb(.Upload, span)
		census_stale(span)
	}
	if tex_hook_on {tdump_flushed(span)}
	// An upload no queued work touches runs now, ahead of the open pass's
	// draws and CLUT loads (recorded at hw_close_pass), and the pass goes on.
	// The draws and loads before it in GS order do not see its pages: none
	// writes them (dirty) or reads them (tex_read, z_read, clut_src). Those after it
	// are recorded behind the barrier barrier_due puts before the next draw
	// or load, so they see the new data. Back-to-back ops share one barrier
	// unless they meet (hw_op_waits). dread: the pages read in place by
	// snap_direct.
	op: Op
	pages_mark(&op.dst, span)
	if pages_hit(&hw.dirty, span) || pages_hit(&hw.tex_read, span) || pages_hit(&hw.z_read, span) || pages_hit(&hw.clut_src, span) || pages_hit(&hw.dread, span) {
		hw_dispatch(hw.upload, &pc, (u.count + 63) / 64, 1, &op)
		return
	}
	assert(!hw.rendering, "gs: upload hoisted into a recording pass")
	if hw_op_waits(&op) {hw_op_barrier(s.cmd)}
	vk.CmdBindPipeline(s.cmd, .COMPUTE, hw.upload)
	if gts.on {gts.open.kinds += {.Upload}}
	vk.CmdPushConstants(s.cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(pc), &pc)
	vk.CmdDispatch(s.cmd, (u.count + 63) / 64, 1, 1)
	hw_op_done(&op)
}

@(private)
hw_submit :: proc(wait, signal: vk.Semaphore) {
	// The next slot starts from clut_cur alone: bring the hits into it.
	// hw_clut_dispatch leaves it a free job.
	if hw.clut_npend != 0 {hw_clut_job(0, 0, 0, 0, 0, false, 0, 0, false)}
	hw_close_pass()
	s := &hw.slots[hw.cur]
	if gts.on {
		gts_mark(s.cmd, hw.cur)
		gts.frames[hw.cur][1] = gts.frame
	}
	core.vk_submit(s.cmd, s.fence, wait, signal)
}

// A ring is full: run what the slot holds and go on in the next slot, so
// the CPU waits only for that slot's older work, not for this submit.
@(private)
hw_overflow :: proc() {
	hw_flush_upload()
	hw_submit(0, 0) // it ends the pass
	hw.cur = (hw.cur + 1) % GS_SLOTS
	hw_begin_slot()
}

// ------------------------------------------------------------ transfers

// Copy local memory's first sample layer back into vram for a local-to-host
// transfer: runs the slot so far and waits for it.
hw_download :: proc() {
	hw_download_layer(0, mem.ptr_to_bytes(&vram))
}

// Copy sample layer `layer` of local memory into out (VRAM_WORDS words),
// as hw_download.
@(private)
hw_download_layer :: proc(layer: u32, out: []u8) {
	size :: VRAM_WORDS * 4
	assert(len(out) == size)
	// A copy from past the buffer's end can hang the device.
	assert(layer < hw.scale * hw.scale, "no such sample layer at this scale")
	if census_on {census_wb(.Read, {0, PAGES})}
	if hw.down.size == 0 {
		hw.down = core.vk_buf_create(size, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT, .HOST_CACHED})
	}
	hw_flush_upload()
	hw_close_pass()
	s := &hw.slots[hw.cur]
	hw_barrier(s.cmd)
	r := vk.BufferCopy{vk.DeviceSize(layer) * size, 0, size}
	vk.CmdCopyBuffer(s.cmd, hw.vram.buf, hw.down.buf, 1, &r)
	hw_submit(0, 0)
	gts_wait(&s.fence, &gpu_census.read_ns)
	copy(out, hw.down.ptr[:size])
	hw_begin_slot()
}

// Pixels `start` onward of the host-to-local transfer (psm, bp, bw, x0, y0,
// w), already unpacked to one word each.
@(private)
hw_upload :: proc(psm, bp, bw, x0, y0, w, start: u32, px: []u32) {
	if tex_hook_on {tdump_upload(psm, bp, bw, x0, y0, w, start, px)}
	px, start := px, start
	for len(px) > 0 {
		s := &hw.slots[hw.cur]
		if s.nup == UP_CAP {
			hw_overflow()
			continue
		}
		u := &hw.up
		if !(u.active && u.psm == psm && u.bp == bp && u.bw == bw && u.x0 == x0 && u.y0 == y0 && u.w == w &&
			   u.start + u.count == start && u.first + int(u.count) == s.nup) {
			hw_flush_upload()
			u^ = {true, psm, bp, bw, x0, y0, w, start, 0, s.nup}
		}
		n := min(len(px), UP_CAP - s.nup)
		mem.copy(&([^]u32)(s.up.ptr)[s.nup], raw_data(px), n * 4)
		s.nup += n
		u.count += u32(n)
		start += u32(n)
		px = px[n:]
	}
}

@(private)
hw_copy :: proc(sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h: u32) {
	if w == 0 || h == 0 {return}
	hw_flush_upload()
	pc := Copy_PC{hw.vram.addr, sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h, hw.scale * hw.scale}
	dst := rect_pages(dpsm, dbp, dbw, dx, dy, w, h)
	op: Op
	pages_mark(&op.src, rect_pages(spsm, sbp, sbw, sx, sy, w, h))
	pages_mark(&op.dst, dst)
	if census_on {
		census_wb(.Copy, rect_pages(spsm, sbp, sbw, sx, sy, w, h))
		census_wb(.Copy, dst)
		census_stale(dst)
	}
	pages_write(dst)
	hw_dispatch(hw.copy, &pc, (w + 7) / 8, (h + 7) / 8, &op)
}

@(private)
Clut_Key :: struct {
	cpsm, cbp, cbw, cou, cov, n, base: u32,
	csm2:                              bool,
}

// hw_clut, and whether the copy it names changed (a hit or a dispatch moves
// clut_off): clut_load moves ctx_gen on it.
hw_clut_moved :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n, base: u32) -> bool {
	off, ok, exact := hw.clut_off, hw.clut_ok, hw.clut_exact
	hw_clut(cpsm, cbp, cbw, cou, cov, csm2, n, base)
	return hw.clut_off != off || hw.clut_ok != ok || hw.clut_exact != exact
}

// CLUT load: entries base..base+n from local memory, as `clut_load` reads
// them, then the whole CLUT into the slot's ring for the primitives after.
// n = 0 only brings the CLUT into a new slot.
//
// A load repeating the last one, with no write to its source pages since,
// is skipped and its copy at clut_off kept: the last load set entries
// base..base+n of clut_cur from those pages and only a load writes
// clut_cur, so this one would store the same words and copy the same
// table. Every write to local memory moves page_seq (pages_write): uploads,
// copies, a restore, and draws, each primitive at its box's frame and depth
// pages (prim_write), so any draw since into its source has moved page_seq
// past clut_seq. clut_ok
// clears where clut_off stops naming that copy or clut_cur changes another
// way: a new slot (hw_begin_slot, so also an overflow) and a snapshot
// save or restore (hw_snap_copy).
//
// A load repeating an older one of this slot (hw_cluts), its source pages
// unwritten since, is a hit: no dispatch, which would end the render pass.
// Entries base..base+n of that load's copy are what this load reads, by
// the same argument; the rest are clut_cur as it was then, so clut_off names
// a copy exact in base..base+n only (clut_exact), and hw_state dispatches a
// whole copy for a draw reading past it. The hit's entries go into clut_cur
// at the next dispatch, before its own load (clut_pend, CLUT_PEND loads at
// most: a hit past that dispatches), so clut_cur ends as if every load ran:
// each entry from the last load over it. hw_submit dispatches the ones left
// at a slot's end, a save brings them in first and a restore drops them.
// clut_load calls it through hw_clut_moved.
@(private)
hw_clut :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n, base: u32) {
	hw_flush_upload()
	key := Clut_Key{cpsm, cbp, cbw, cou, cov, n, base, csm2}
	if !csm2 {key.cbw, key.cou, key.cov = 0, 0, 0} // TEXCLUT is CSM2's only
	// clut_load's read: one row of a cbw-wide buffer, or blocks cbp..cbp+4.
	src := csm2 ? rect_pages(cpsm, cbp, cbw, cou * 16, cov, n, 1) : [2]u32{cbp / 32, (cbp + 3) / 32 - cbp / 32 + 1}
	if hw.clut_ok && key == hw.clut_key && pages_seq(src) <= hw.clut_seq {return}
	if e, ok := hw_cluts[key]; ok && n != 0 && pages_seq(src) <= e.seq && hw_clut_pend(e.off / 512 | base << 13 | n << 22) {
		hw.clut_off, hw.clut_ok, hw.clut_exact = e.off, true, {base, n}
		hw.clut_key, hw.clut_seq = key, e.seq
		return
	}
	// The load runs ahead of the open pass's draws (hw_close_pass): end the
	// pass first if one of them drew into its source.
	if n != 0 && pages_hit(&hw.dirty, src) {hw_split()}
	if census_on && n != 0 {census_wb(.Clut, src)}
	hw_clut_dispatch(cpsm, cbp, cbw, cou, cov, csm2, n, base, true)
	if n != 0 {pages_mark(&hw.clut_src, src)} // after: an overflow in the dispatch opens a new run
	hw.clut_key, hw.clut_seq = key, hw.seq
	hw.pw_live = false
	if n != 0 {hw_cluts[key] = {hw.seq, hw.clut_off}}
}

// The ring copies of this slot's loads, by key, each with seq after it.
@(private)
Clut_Ent :: struct {
	seq: u64,
	off: u32,
}

// A restore blocks hits on them through pages_write: every page's seq moves
// past every entry's.
@(private)
hw_cluts: map[Clut_Key]Clut_Ent

// Hit e (hw.clut_pend's form) goes last in clut_pend; false when full.
@(private)
hw_clut_pend :: proc(e: u32) -> bool {
	p := &hw.clut_pend
	for i in 0 ..< hw.clut_npend {
		if p[i] & 8191 != e & 8191 {continue}
		copy(p[i:hw.clut_npend], p[i + 1:hw.clut_npend])
		p[hw.clut_npend - 1] = e
		return true
	}
	if hw.clut_npend == CLUT_PEND {return false}
	p[hw.clut_npend] = e
	hw.clut_npend += 1
	return true
}

// Queue the pending hits, then the load, into clut_cur; with keep, the
// whole table into a new copy at clut_off as well. hw_close_pass runs it.
@(private)
hw_clut_dispatch :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n, base: u32, keep: bool) {
	s := &hw.slots[hw.cur]
	if (keep && s.ncluts == CLUT_CAP) || s.njobs >= JOB_CAP - 1 {hw_overflow()} // one left for hw_submit
	hw_clut_job(cpsm, cbp, cbw, cou, cov, csm2, n, base, keep)
}

@(private)
hw_clut_job :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n, base: u32, keep: bool) {
	s := &hw.slots[hw.cur]
	assert(s.njobs < JOB_CAP, "gs: CLUT job ring full")
	j := Clut_Job {
		cpsm = cpsm,
		cbp  = cbp,
		cbw  = cbw,
		cou  = cou,
		cov  = cov,
		csm2 = u32(csm2),
		n    = n,
		base = base,
		out  = max(u32),
		pend = hw.clut_pend,
	}
	hw.clut_pend, hw.clut_npend = {}, 0
	if keep {
		j.out = u32(s.ncluts)
		hw.clut_off = u32(s.ncluts * 512)
		s.ncluts += 1
		hw.clut_ok, hw.clut_exact = true, {0, 512}
	}
	hw_clut_list(&j, s.njobs)
	([^]Clut_Job)(s.jobs.ptr)[s.njobs] = j // one store: the ring is write-combined
	s.njobs += 1
}

// Whether a draw of texture t reads only entries of the copy at clut_off
// that are clut_cur's: prim.frag reads csa * 16 + index, mod 512.
@(private)
hw_clut_covers :: proc(t: ^Tex) -> bool {
	lo, n := hw.clut_exact[0], hw.clut_exact[1]
	w: u32 = psm_bits(t.psm) == 8 ? 256 : 16
	return n == 512 || (t.csa * 16 - lo) & 511 + w <= n
}

// ----------------------------------------------------------- primitives

// A page's width and height in pixels of format psm.
@(private)
page_dims :: proc "contextless" (psm: u32) -> (pw, ph: u32) {
	pw, ph = 64, 32
	switch psm_bits(psm) {
	case 16: ph = 64
	case 8: pw, ph = 128, 64
	case 4:
		if psm == PSMT4 {pw, ph = 128, 128}
	}
	if psm == PSMT8H || psm == PSMT4HL || psm == PSMT4HH {pw, ph = 64, 32}
	return
}

// Pages holding rows y0..y1 of a buffer at block `bp`, `bw` 64-pixel units
// wide; a superset, for hazard tracking.
@(private)
page_span :: proc(psm, bp, bw, y0, y1: u32) -> [2]u32 {
	pw, ph := page_dims(psm)
	// A row of pages starts per_row pages after the last (addr8 and addr4
	// truncate an odd width to it), and runs cols pages wide.
	per_row, cols := bw * 64 / pw, max((bw * 64 + pw - 1) / pw, 1)
	first := bp / 32 + (y0 / ph) * per_row
	// One page more when bp is not page-aligned: the buffer then runs into it.
	n := (y1 / ph - y0 / ph) * per_row + cols + (bp % 32 != 0 ? 1 : 0)
	return {first, min(n, PAGES)}
}

// Pages holding texels (0, 0)..(x1, y1). Unlike page_span, this accounts for
// the blocks actually reached inside the last page: a tiny texture at the end
// of local memory need not wrap merely because its base is not page-aligned.
@(private)
tex_level_span :: proc(psm, bp, bw, x1, y1: u32) -> [2]u32 {
	pw, ph := page_dims(psm)
	per_row := bw
	if psm == PSMT8 || psm == PSMT4 {per_row >>= 1}
	page := y1 / ph * per_row + x1 / pw
	bmax: u32
	switch psm {
	case PSMCT16, PSMZ16:
		for y in 0 ..= (y1 % ph) / 8 {
			for x in 0 ..= (x1 % pw) / 16 {
				b := block16[y][x]
				if is_z(psm) {b ~= 24}
				bmax = max(bmax, b)
			}
		}
	case PSMCT16S, PSMZ16S:
		for y in 0 ..= (y1 % ph) / 8 {
			for x in 0 ..= (x1 % pw) / 16 {
				b := block16s[y][x]
				if is_z(psm) {b ~= 24}
				bmax = max(bmax, b)
			}
		}
	case PSMT8:
		for y in 0 ..= (y1 % ph) / 16 {
			for x in 0 ..= (x1 % pw) / 16 {
				bmax = max(bmax, block32[y][x])
			}
		}
	case PSMT4:
		for y in 0 ..= (y1 % ph) / 16 {
			for x in 0 ..= (x1 % pw) / 32 {
				bmax = max(bmax, block16[y][x])
			}
		}
	case:
		for y in 0 ..= (y1 % ph) / 8 {
			for x in 0 ..= (x1 % pw) / 8 {
				b := block32[y][x]
				if is_z(psm) {b ~= 24}
				bmax = max(bmax, b)
			}
		}
	}
	first, last_block := bp / 32, bp + page * 32 + bmax
	return {first, min(last_block / 32 - first + 1, PAGES)}
}

// Test hook for tests/gs_hw.
probe_hw_tex_span :: proc(psm, bp, bw, x1, y1: u32) -> [2]u32 {
	return tex_level_span(psm, bp, bw, x1, y1)
}

// Test hook for tests/gs_hw: the current state reads its texture from the
// copy hw_snap made, and the pages copied so far.
probe_hw_snapped :: proc() -> (snapped: bool, pages: u64) {
	gst_join(.Probe)
	return hw.state_ok && hw.state.flags & (1 << u32(Hw_Flag.SNAP)) != 0, hw.snap_pages
}

// Test hook for tests/gs_hw: the current state's texture lookup stands, so
// the next primitive at the same context takes hw_state's fast path.
probe_hw_dec_fresh :: proc() -> bool {
	gst_join(.Probe)
	return hw.dec_seq == hw.seq
}

// Test hooks for tests/gs_hw: primitives on their frame read in place
// (own_pixel) and from hw.snap so far; off sends every one to hw.snap.
probe_hw_own :: proc() -> (own, snap: u64) {
	gst_join(.Probe)
	return hw.own_draws, hw.snap_draws
}
// Test hook for tests/gs_hw: primitives drawn with ZPRE so far.
probe_hw_zpre :: proc() -> u64 {
	gst_join(.Probe)
	return hw.zpre_draws
}
// Test hooks for tests/gs_hw: sprites stored by hw_fill so far; off draws
// every one.
probe_hw_fill :: proc() -> u64 {
	gst_join(.Probe)
	return hw.fills
}
probe_hw_fill_off :: proc(off: bool) {
	gst_join(.Probe)
	fill_off = off
}
// Test hook for tests/gs_hw: primitives drawn in add runs so far.
probe_hw_add :: proc() -> u64 {
	gst_join(.Probe)
	return hw.add_draws
}
probe_hw_own_off :: proc(off: bool) {
	gst_join(.Probe)
	own_off = off
}

// Test hooks for tests/gs_hw: primitives that read their texture in place
// of hw.snap (snap_direct) so far, and the passes split for a later write
// to blocks read that way; the mutant of snap_direct to run (direct_mut).
probe_hw_direct :: proc() -> (draws, splits: u64) {
	gst_join(.Probe)
	return hw.direct_draws, hw.direct_splits
}
probe_hw_direct_mut :: proc(m: int) -> (was: int) {
	gst_join(.Probe)
	was, direct_mut = direct_mut, m
	return
}
probe_hw_direct_forget :: proc() {
	gst_join(.Probe)
	hw.dsince, hw.snap_only = {}, {}
}

// Test hooks for tests/gs_hw: whether reads ignore the TEXFLUSH hold
// (tf_off; the old path, every read copied, as the software GS reads), and
// the pages hw_snap has left stale for it so far.
probe_hw_tf_off :: proc(off: bool) -> (was: bool) {
	gst_join(.Probe)
	was, tf_off = tf_off, off
	return
}
probe_hw_tf_skips :: proc() -> u64 {
	gst_join(.Probe)
	return hw.tf_skips
}

// Test hook: reads take no TEXFLUSH hold (probe_hw_tf_off).
@(private)
tf_off: bool

// Test hooks for tests/gs_hw: copies hw_snap hoisted ahead of the open pass
// and memory barriers recorded so far, and the mutant of the hoist to run
// (snap_mut).
probe_hw_snap_hoists :: proc() -> (hoists, barriers: u64) {
	gst_join(.Probe)
	return hw.snap_hoists, hw.barriers
}
probe_hw_snap_mut :: proc(m: int) -> (was: int) {
	gst_join(.Probe)
	was, snap_mut = snap_mut, m
	return
}

// Test hook for tests/gs_hw: sample layer `layer` of local memory.
probe_hw_layer :: proc(layer: u32, out: []u32) {
	gst_join(.Probe)
	hw_download_layer(layer, mem.slice_to_bytes(out))
}

// Pages each level of the texture can sample, a span a level. Region wrap
// samples texels outside w x h, and a texel past the buffer's width lies in
// the pages of a later row. Levels apart in local memory leave the pages
// between them out: a frame there is no page of the texture.
@(private)
tex_spans :: proc(t: ^Tex) -> (spans: [7][2]u32, n: int) {
	// The last texel of level n along an axis (wrap_coord in prim.frag).
	last :: proc(wm, size, lo, hi, n: u32) -> u32 {
		l := max(size >> n, 1) - 1
		switch wm {
		case 2: return max(l, max(lo, hi) >> n)
		case 3: return max(l, lo | hi)
		}
		return l
	}
	for l in 0 ..= (t.mmin < 2 ? 0 : t.mxl) {
		bp, bw := t.tbp, t.tbw
		if l > 0 {bp, bw = t.mtbp[l], t.mtbw[l]}
		x1, y1 := last(t.wms, t.w, t.minu, t.maxu, l), last(t.wmt, t.h, t.minv, t.maxv, l)
		spans[n] = tex_level_span(t.psm, bp, bw, x1, y1)
		n += 1
	}
	return
}

// The texels one axis of a primitive's samples reads, given the box of its
// vertices' coordinates on it, a0..a1 (wrap_coord in prim.frag): one or two
// ranges, two when a repeat runs past the texture's edge to the other side.
// A repeat that covers the axis reads every texel of it. A region repeat
// reads (i & lo) | hi (lo the mask, hi the fix; no wrap at size): for a box
// of i from 0 up, every i & lo lies within the bits of a1 under the mask, so
// texels hi to ((next_pow2(a1 + 1) - 1) & lo) | hi; a box past 0 on the low
// side reaches any bit of the mask, every texel up to the last tex_spans
// takes. A box narrower than REGION_EXACT texels takes the least and most
// texel its coordinates map to instead (a channel shuffle's 8 or 16).
@(private)
REGION_EXACT :: 64

@(private)
box_axis :: proc(a0, a1: i32, wm, size, lo, hi: u32) -> (r: [2][2]i32, n: int) {
	s := i32(size)
	switch wm {
	case 0:
		if a1 - a0 + 1 >= s {return {{0, s - 1}, {}}, 1}
		b0, b1 := a0 & (s - 1), a1 & (s - 1)
		if b0 <= b1 {return {{b0, b1}, {}}, 1}
		return {{0, b1}, {b0, s - 1}}, 2
	case 1:
		return {{clamp(a0, 0, s - 1), clamp(a1, 0, s - 1)}, {}}, 1
	case 2:
		if lo <= hi {return {{clamp(a0, i32(lo), i32(hi)), clamp(a1, i32(lo), i32(hi))}, {}}, 1}
		return {{0, max(s - 1, i32(hi))}, {}}, 1 // an empty region: GLSL leaves clamp's result undefined
	}
	if a0 < 0 {return {{0, max(s - 1, i32(lo | hi))}, {}}, 1}
	if a1 - a0 < REGION_EXACT && region_mut != 1 {
		r0, r1 := max(i32), i32(-1)
		for i in a0 ..= a1 {
			if region_mut == 2 && i != a0 && i != a1 {continue}
			x := i32(u32(i) & lo | hi)
			r0, r1 = min(r0, x), max(r1, x)
		}
		return {{r0, r1}, {}}, 1
	}
	m := u32(math.next_power_of_two(int(a1) + 1) - 1)
	return {{i32(hi), i32(m & lo | hi)}, {}}, 1
}

// The level every pixel of a primitive samples, as prim.frag's tex_lod and
// sample_tex pick it: level 0 without mipmapping; with it, where the LOD is
// K alone (UV, so Q is 1, or LCM), the level K rounds or truncates to under
// MXL. one is false where the level can differ by pixel (the LOD takes Q)
// or two levels blend.
@(private)
tex_one_level :: proc(c: ^Ctx) -> (lv: u32, one: bool) {
	t := &c.tex
	if t.mmin < 2 || t.mmin > 5 || t.mxl == 0 {return 0, true}
	if !c.fst && !t.lcm {return 0, false}
	lod := t.k << 19 // 1/16ths to 1/2^23ths
	if lod <= 0 {return 0, true}
	if t.mmin == 2 || t.mmin == 4 {return min(u32(lod + 1 << 22) >> 23, t.mxl), true}
	lv = min(u32(lod) >> 23, t.mxl)
	return lv, lv == t.mxl || (lod >> 15) & 0xff == 0
}

// The pages of the level a primitive of kind samples (tex_one_level), for
// hw_snap: the box of its vertices' texture coordinates at that level, one
// texel wider each way (bilinear's second tap, the interpolation's
// rounding), or with MMAG and MMIN both nearest a sixteenth of a texel
// wider (a sample's floor, the interpolation's rounding), under the
// texture's wrap, as one span per row of pages and
// range of columns. Perspective interpolation with every Q above 0 keeps
// each sample's coordinates inside that box; a sprite divides both corners
// by its second vertex's Q (hw_draw). ok is false where the box bounds
// nothing: points and lines, a Q of 0 or below (or NaN), a level that
// differs by pixel, a base off a page's start, a texture not a power of two
// a side or wider than its buffer. small is whether the box, before the
// widening, is under 64 texels each way (hw_snap's hold).
@(private)
tex_box_spans :: proc(c: ^Ctx, kind: u64, spans: ^[128][2]u32) -> (n: int, ok, small: bool) {
	t := &c.tex
	nv := 0
	switch kind {
	case 3, 4, 5: nv = 3
	case 6: nv = 2
	case: return
	}
	lv, one := tex_one_level(c)
	if !one {return}
	bp, bw := t.mtbp[lv], t.mtbw[lv]
	w, h := max(t.w >> lv, 1), max(t.h >> lv, 1)
	minu, maxu, minv, maxv := t.minu, t.maxu, t.minv, t.maxv
	if t.wms == 2 {minu, maxu = minu >> lv, maxu >> lv}
	if t.wmt == 2 {minv, maxv = minv >> lv, maxv >> lv}
	if bp % 32 != 0 || w & (w - 1) != 0 || h & (h - 1) != 0 {return}
	lo, hi := [2]f32{max(f32), max(f32)}, [2]f32{-max(f32), -max(f32)}
	for &v in queue[:nv] {
		uv := [2]f32{v.u, v.v}
		if !c.fst {
			q := kind == 6 ? queue[1].q : v.q
			if !(q > 0) {return} // negated, so a NaN fails
			uv = {v.s / q * f32(t.w), v.t / q * f32(t.h)}
		}
		lo, hi = linalg.min(lo, uv), linalg.max(hi, uv)
	}
	lo, hi = lo / f32(u32(1) << lv), hi / f32(u32(1) << lv)
	BIG :: f32(1 << 20)
	if !(lo.x > -BIG && lo.y > -BIG && hi.x < BIG && hi.y < BIG) {return}
	small = hi.x - lo.x < 64 && hi.y - lo.y < 64
	// Nearest reads the texel a sample lies in, the sample inside the box;
	// bilinear the one past it too, and its rounding the one before.
	b0, b1 := [2]i32{i32(floor_f32(lo.x)) - 1, i32(floor_f32(lo.y)) - 1}, [2]i32{i32(floor_f32(hi.x)) + 1, i32(floor_f32(hi.y)) + 1}
	if !t.bilinear && t.mmin != 1 && t.mmin < 4 {
		E :: f32(1) / 16
		b0, b1 = {i32(floor_f32(lo.x - E)), i32(floor_f32(lo.y - E))}, {i32(floor_f32(hi.x + E)), i32(floor_f32(hi.y + E))}
	}
	xs, nx := box_axis(b0.x, b1.x, t.wms, w, minu, maxu)
	ys, ny := box_axis(b0.y, b1.y, t.wmt, h, minv, maxv)
	pw, ph := page_dims(t.psm)
	per_row := bw
	if t.psm == PSMT8 || t.psm == PSMT4 {per_row >>= 1}
	for x in xs[:nx] {
		if per_row == 0 || u32(x[1]) / pw >= per_row {return}
	}
	for y in ys[:ny] {
		for py in u32(y[0]) / ph ..= u32(y[1]) / ph {
			for x in xs[:nx] {
				if n == len(spans) {return 0, false, false}
				px := u32(x[0]) / pw
				spans[n] = {bp / 32 + py * per_row + px, u32(x[1]) / pw - px + 1}
				n += 1
			}
		}
	}
	// The columns the box reaches in each page, for hw_snap.
	colh := u32(1) << (page_geo[t.psm & 63].chs - 2)
	for y in ys[:ny] {
		for py in u32(y[0]) / ph ..= u32(y[1]) / ph {
			ly0, ly1 := max(u32(y[0]), py * ph) - py * ph, min(u32(y[1]) - py * ph, ph - 1)
			if col_mut == 2 && ly1 &~ (colh - 1) > ly0 {ly1 = ly1 &~ (colh - 1) - 1}
			for x in xs[:nx] {
				for px in u32(x[0]) / pw ..= u32(x[1]) / pw {
					lx0, lx1 := max(u32(x[0]), px * pw) - px * pw, min(u32(x[1]) - px * pw, pw - 1)
					hw.snap_rblk[(bp / 32 + py * per_row + px) % PAGES] |= page_colmask(t.psm, lx0, ly0, lx1, ly1)
				}
			}
		}
	}
	return n, true, small
}

// The pages from the first of spans to the last, as one span.
@(private)
spans_union :: proc(spans: [][2]u32) -> [2]u32 {
	lo, hi := u32(max(u32)), u32(0)
	for s in spans {lo, hi = min(lo, s[0]), max(hi, s[0] + s[1])}
	return {lo, min(hi - lo, PAGES)}
}

// The columns pixels (x0, y0)..(x1, y1) of a buffer at block bp, bw 64-pixel
// units wide, lie in: in each row of pages, the pages its block columns
// reach (one more when bp is not page-aligned, as in page_span), or every
// column of the rows' pages when it runs past the buffer's width. Without
// test, mark them written at hw.seq in the word bits `bits` (box_page) and
// return false; with it, whether one of them is among test's columns, on
// the pages of on when given.
@(private)
box_visit :: proc(psm, bp, bw, x0, y0, x1, y1, bits: u32, test: ^[PAGES]u128 = nil, on: ^Page_Set = nil) -> bool {
	g := page_geo[psm & 63]
	pw, ph := u32(1) << g.pws, u32(1) << g.phs
	per_row := bw * 64 >> g.pws
	if x1 >= bw * 64 || per_row == 0 {
		s := page_span(psm, bp, bw, y0, y1)
		for i in 0 ..< s[1] {
			if box_page((s[0] + i) % PAGES, ~u128(0), bits, test, on) {return true}
		}
		return false
	}
	n := x1 >> g.pws - x0 >> g.pws + 1 + (bp % 32 != 0 ? 1 : 0)
	for py in y0 >> g.phs ..= y1 >> g.phs {
		first := bp / 32 + py * per_row + x0 >> g.pws
		for i in 0 ..< n {
			// Off a page's start a buffer's blocks straddle two pages.
			cols := ~u128(0)
			if bp % 32 == 0 {
				px := x0 >> g.pws + i
				cols = geo_cols(g, max(x0, px * pw) - px * pw, max(y0, py * ph) - py * ph, min(x1 - px * pw, pw - 1), min(y1 - py * ph, ph - 1))
			}
			if box_page((first + i) % PAGES, cols, bits, test, on) {return true}
		}
	}
	return false
}

// box_visit's step for columns blk of page p.
@(private)
box_page :: #force_inline proc(p: u32, blk: u128, bits: u32, test: ^[PAGES]u128, on: ^Page_Set) -> bool {
	bit := u64(1) << (p % 64)
	if test != nil {
		b := direct_mut == 1 ? ~u128(0) : blk
		return (on == nil || on[p / 64] & bit != 0) && test[p] & b != 0
	}
	hw.page_seq[p] = hw.seq
	hw.snap_wbits[p] |= bits
	hw.snap_wblk[p] |= blk
	if hw.wblk_on[p / 64] & bit == 0 {
		hw.wblk_on[p / 64] |= bit
		hw.dirty_blk[p] = 0
	}
	hw.dirty_blk[p] |= blk
	return false
}

// The blocks of a page, a bit by block number, holding its pixels
// (x0, y0)..(x1, y1), page-relative, in format psm: the page's 32 blocks
// lie 8 across and 4 down (block32, as addr32 and addr8 place them) or 4
// across and 8 down (block16 or block16s, as addr16 and addr4 do).
@(private)
page_blocks :: proc(psm, x0, y0, x1, y1: u32) -> u32 {
	return geo_blocks(page_geo[psm & 63], x0, y0, x1, y1)
}

// The columns of a page holding its pixels (x0, y0)..(x1, y1), page-relative,
// in format psm (geo_cols).
@(private)
page_colmask :: proc(psm, x0, y0, x1, y1: u32) -> u128 {
	return geo_cols(page_geo[psm & 63], x0, y0, x1, y1)
}

// A format's page and block shape, as page_dims and page_blocks give it:
// pages 1 << pws by 1 << phs pixels, blocks 1 << cws by 1 << chs, laid out
// as layout (0 block32, 1 block16, 2 block16s), the block numbers xor 24
// for a depth format (z).
@(private)
Page_Geo :: struct {
	pws, phs, cws, chs, layout: u8,
	z:                          bool,
}

// page_geo by PSM (a 6-bit field). page_rows[l][r0][r1] holds the blocks
// of layout l in block rows r0..r1, page_cols[l][k0][k1] those in block
// columns k0..k1: a box's blocks are the blocks in both.
@(private)
page_geo: [64]Page_Geo
@(private)
page_rows, page_cols: [3][8][8]u32
// col_nib[m]: the bits of byte m spread one to a nibble, each 0xf (block b's
// 4 columns at bits 4 * b on). col_reps[c0][c1]: columns c0..c1 of every
// block.
@(private)
col_nib: [256]u32
@(private)
col_reps: [4][4]u128

@(private, init)
page_geo_init :: proc "contextless" () {
	for psm in u32(0) ..< 64 {
		pw, ph := page_dims(psm)
		cols := ph * 2 == pw ? u32(8) : 4
		cw, ch := pw / cols, ph / (32 / cols)
		layout := u8(cols == 8 ? 0 : psm == PSMCT16S || psm == PSMZ16S ? 2 : 1)
		page_geo[psm] = {u8(intrinsics.count_trailing_zeros(pw)), u8(intrinsics.count_trailing_zeros(ph)), u8(intrinsics.count_trailing_zeros(cw)), u8(intrinsics.count_trailing_zeros(ch)), layout, is_z(psm)}
	}
	for l in 0 ..< 3 {
		cols := l == 0 ? 8 : 4
		for r in 0 ..< 32 / cols {
			for k in 0 ..< cols {
				b := l == 0 ? block32[r][k] : l == 2 ? block16s[r][k] : block16[r][k]
				for a in 0 ..< 8 {
					for e in 0 ..< 8 {
						if a <= r && r <= e {page_rows[l][a][e] |= 1 << b}
						if a <= k && k <= e {page_cols[l][a][e] |= 1 << b}
					}
				}
			}
		}
	}
	for m in u32(0) ..< 256 {
		for b in u32(0) ..< 8 {
			if m >> b & 1 != 0 {col_nib[m] |= 0xf << (4 * b)}
		}
	}
	for c0 in u32(0) ..< 4 {
		for c1 in c0 ..< 4 {
			nib := u128((u32(2) << c1) - (u32(1) << c0))
			for b in u32(0) ..< 32 {col_reps[c0][c1] |= nib << (4 * b)}
		}
	}
}

// A page's columns, 4 bits a block (bit 4 * b + c for column c of block b),
// holding its pixels (x0, y0)..(x1, y1), page-relative, in a format of shape
// g. Column c of a block is its rows c * h / 4 to (c + 1) * h / 4 - 1, h
// the block's height: bytes 64 * c to 64 * c + 63 of the block in every
// format, so a column written in one format is the same column read in
// another (a PSMT8 read of a PSMCT32 frame's bytes).
@(private)
geo_cols :: #force_inline proc "contextless" (g: Page_Geo, x0, y0, x1, y1: u32) -> u128 {
	if x0 == 0 && y0 == 0 && x1 >= (u32(1) << g.pws) - 1 && y1 >= (u32(1) << g.phs) - 1 {return ~u128(0)}
	if col_mut == 1 {return col_spread(geo_blocks(g, x0, y0, x1, y1))}
	cs := g.chs - 2
	bh := u32(1) << g.chs
	r0, r1 := y0 >> g.chs, y1 >> g.chs
	c0, c1 := (y0 >> cs) & 3, (y1 >> cs) & 3
	if r0 == r1 {return col_spread(geo_blocks(g, x0, y0, x1, y1)) & col_reps[c0][c1]}
	m := col_spread(geo_blocks(g, x0, y0, x1, r0 * bh + bh - 1)) & col_reps[c0][3]
	m |= col_spread(geo_blocks(g, x0, r1 * bh, x1, y1)) & col_reps[0][c1]
	if r1 > r0 + 1 {m |= col_spread(geo_blocks(g, x0, r0 * bh + bh, x1, r1 * bh - 1))}
	return m
}

// Blocks m (a bit by block number) as all 4 columns of each (geo_cols).
@(private)
col_spread :: #force_inline proc "contextless" (m: u32) -> u128 {
	return u128(col_nib[m & 0xff]) | u128(col_nib[m >> 8 & 0xff]) << 32 | u128(col_nib[m >> 16 & 0xff]) << 64 | u128(col_nib[m >> 24]) << 96
}

// page_blocks for a format of shape g.
@(private)
geo_blocks :: #force_inline proc "contextless" (g: Page_Geo, x0, y0, x1, y1: u32) -> u32 {
	if x0 == 0 && y0 == 0 && x1 >= (u32(1) << g.pws) - 1 && y1 >= (u32(1) << g.phs) - 1 {return ~u32(0)}
	m := page_rows[g.layout][(y0 >> g.chs) & 7][(y1 >> g.chs) & 7] & page_cols[g.layout][(x0 >> g.cws) & 7][(x1 >> g.cws) & 7]
	// A depth format's block numbers are block32's or block16's xor 24:
	// bytes 0 and 3 of the mask change places, and 1 and 2.
	return g.z ? intrinsics.byte_swap(m) : m
}

// The bits of local memory's words a draw can change in a frame of format
// fpsm under FBMSK fbmsk (the 24-bit formats keep the top byte), or in a
// depth buffer of format zpsm; every bit for the formats not proven here.
@(private)
frame_wbits :: proc(fpsm, fbmsk: u32) -> u32 {
	switch fpsm {
	case PSMCT32, PSMZ32: return ~fbmsk
	case PSMCT24, PSMZ24: return ~fbmsk & 0xffffff
	}
	return 0xffffffff
}

@(private)
depth_wbits :: proc(zpsm: u32) -> u32 {
	return zpsm == PSMZ24 ? 0xffffff : 0xffffffff
}

// The bits of local memory's words a texture of format psm reads: the
// index formats PSMT8H, PSMT4HL and PSMT4HH read part of the top byte.
@(private)
tex_rbits :: proc(psm: u32) -> u32 {
	switch psm {
	case PSMT8H: return 0xff000000
	case PSMT4HL: return 0x0f000000
	case PSMT4HH: return 0xf0000000
	}
	return 0xffffffff
}

// Mark the pages a primitive (its final vertices) writes, at a new seq: its
// bounding box a pixel wider each way (a superset at any scale), or for an
// axis-aligned quad (rect: a sprite or a point) the pixels it covers
// (clip_cover), inside the scissor, in the frame and, when the state writes
// depth, the depth buffer. A NaN bound keeps the scissor's.
@(private)
prim_write :: proc(c: ^Ctx, vs: []Hw_Vert, rect: bool) {
	lo, hi := [2]f32{vs[0].x, vs[0].y}, [2]f32{vs[0].x, vs[0].y}
	for v in vs[1:] {lo, hi = linalg.min(lo, [2]f32{v.x, v.y}), linalg.max(hi, [2]f32{v.x, v.y})}
	hw.seq += 1
	b, ok := clip_box(c, lo, hi, 1)
	if rect {b, ok = clip_cover(c, lo, hi)}
	if !ok {return}
	zw := hw.z_pages[1] != 0
	full := b[2] >= c.fbw * 64
	px := hw.pw_px
	if (hw.pw_live || pw_mut == 1) && b[0] >= px[0] && b[1] >= px[1] && b[2] <= px[2] && b[3] <= px[3] && zw == hw.pw_zw && full == hw.pw_full {
		if ctx_key == hw.pw_ctx {return}
		if write_key(c, zw) == hw.pw_key {
			hw.pw_ctx = ctx_key
			return
		}
	}
	// box_visit marks whole columns, a block wide and a quarter of its rows
	// high: the pixels of the box's columns, in the frame and with depth in
	// the depth buffer, bound what it marks.
	f := page_geo[c.fpsm & 63]
	fr := f.chs - 2
	px = {b[0] >> f.cws << f.cws, b[1] >> fr << fr, ((b[2] >> f.cws + 1) << f.cws) - 1, ((b[3] >> fr + 1) << fr) - 1}
	if pw_mut == 2 {px[2] += 1 << f.cws}
	if zw {
		z := page_geo[c.zpsm & 63]
		zr := z.chs - 2
		px[0], px[1] = max(px[0], b[0] >> z.cws << z.cws), max(px[1], b[1] >> zr << zr)
		px[2], px[3] = min(px[2], ((b[2] >> z.cws + 1) << z.cws) - 1), min(px[3], ((b[3] >> zr + 1) << zr) - 1)
	}
	hw.pw_live, hw.pw_zw, hw.pw_full, hw.pw_key, hw.pw_ctx, hw.pw_px = true, zw, full, write_key(c, zw), ctx_key, px
	box_visit(c.fpsm, c.fbp, c.fbw, b[0], b[1], b[2], b[3], frame_wbits(c.fpsm, c.fbmsk))
	if zw {box_visit(c.zpsm, c.zbp, c.fbw, b[0], b[1], b[2], b[3], depth_wbits(c.zpsm))}
}

// The buffers and word bits prim_write marks under context c, zw when it
// writes depth.
@(private)
write_key :: #force_inline proc(c: ^Ctx, zw: bool) -> [6]u32 {
	return {c.fpsm, c.fbp, c.fbw, frame_wbits(c.fpsm, c.fbmsk), zw ? c.zpsm : ~u32(0), zw ? c.zbp : 0}
}

// The box lo - 1 to hi + far, out to whole pixels, inside the scissor, as
// x0, y0, x1, y1; false when it is empty. A NaN bound keeps the scissor's.
@(private)
clip_box :: #force_inline proc(c: ^Ctx, lo, hi: [2]f32, far: f32) -> ([4]u32, bool) {
	x0, y0, x1, y1 := f32(c.sx0), f32(c.sy0), f32(c.sx1), f32(c.sy1)
	if lo.x - 1 > x0 {x0 = floor_f32(lo.x - 1)}
	if lo.y - 1 > y0 {y0 = floor_f32(lo.y - 1)}
	if hi.x + far < x1 {x1 = ceil_f32(hi.x + far)}
	if hi.y + far < y1 {y1 = ceil_f32(hi.y + far)}
	if x0 > x1 || y0 > y1 {return {}, false}
	return {u32(x0), u32(y0), u32(x1), u32(y1)}, true
}

// The pixels an axis-aligned quad from lo to hi covers, inside the scissor,
// as clip_box gives them: floor(lo) to ceil(hi) - 1. Pixel p's samples lie
// at p to p + 1 (at p alone at scale 1, prim.vert), and the quad covers
// those at lo up to hi, not hi: the quad's corners land on the raster's
// subpixel grid as they are (multiples of 1/16 at a whole scale).
@(private)
clip_cover :: #force_inline proc(c: ^Ctx, lo, hi: [2]f32) -> ([4]u32, bool) {
	x0, y0, x1, y1 := f32(c.sx0), f32(c.sy0), f32(c.sx1), f32(c.sy1)
	if lo.x > x0 {x0 = floor_f32(lo.x)}
	if lo.y > y0 {y0 = floor_f32(lo.y)}
	if ceil_f32(hi.x) - 1 < x1 {x1 = ceil_f32(hi.x) - 1}
	if ceil_f32(hi.y) - 1 < y1 {y1 = ceil_f32(hi.y) - 1}
	if x0 > x1 || y0 > y1 {return {}, false}
	return {u32(x0), u32(y0), u32(x1), u32(y1)}, true
}

// A box holding prim_write's for the primitive of `kind` in the vertex
// queue, before hw_draw builds its vertices: those take x and y from the
// queue, a line's moved up to 1 down or right, a point's floored and its far
// corner 1 past, a sprite's at scale > 1 rounded up (sprite_snap). So the
// queue's box, 2 past on the far side, holds every vertex prim_write sees
// a pixel inside of.
@(private)
prim_box :: proc(c: ^Ctx, kind: u64) -> ([4]u32, bool) {
	nv := kind >= 3 && kind <= 5 ? 3 : kind == 0 ? 1 : 2
	lo, hi := [2]f32{queue[0].x, queue[0].y}, [2]f32{queue[0].x, queue[0].y}
	for v in queue[1:nv] {lo, hi = linalg.min(lo, [2]f32{v.x, v.y}), linalg.max(hi, [2]f32{v.x, v.y})}
	return clip_box(c, lo, hi, 2)
}

// Whether box b (prim_box), in the frame and with zw in the depth buffer,
// takes up a column of test (on the pages of on when given).
@(private)
prim_meets :: proc(c: ^Ctx, b: [4]u32, zw: bool, test: ^[PAGES]u128, on: ^Page_Set) -> bool {
	if box_visit(c.fpsm, c.fbp, c.fbw, b[0], b[1], b[2], b[3], 0, test, on) {return true}
	return zw && box_visit(c.zpsm, c.zbp, c.fbw, b[0], b[1], b[2], b[3], 0, test, on)
}

// Pages a transfer of h rows from (x0, y0), w wide, writes; every page when
// it wraps past the buffer's width or local memory's last row.
@(private)
rect_pages :: proc(psm, bp, bw, x0, y0, w, h: u32) -> [2]u32 {
	if x0 + w > bw * 64 || y0 + h > 2048 {return {0, PAGES}}
	return page_span(psm, bp, bw, y0, y0 + h - 1)
}

// Record a write to the pages of span (see hw.seq).
@(private)
pages_write :: proc(span: [2]u32) {
	hw.seq += 1
	hw.pw_live = false
	for i in 0 ..< span[1] {
		p := (span[0] + i) % PAGES
		hw.page_seq[p] = hw.seq
		hw.snap_wbits[p] = 0xffffffff
		hw.snap_wblk[p] = ~u128(0)
	}
}

// The last write to a page of span.
@(private)
pages_seq :: proc(span: [2]u32) -> (seq: u64) {
	hw.pw_live = false
	for i in 0 ..< span[1] {seq = max(seq, hw.page_seq[(span[0] + i) % PAGES])}
	return
}

// The pages of span (a run of span[1] from span[0], wrapping past the last
// page) a word of a Page_Set at a time: word w of the set, mask m. Pass the
// returned state back until n is 0.
@(private)
Span_Walk :: struct {
	p, n: u32,
}

@(private)
span_next :: #force_inline proc "contextless" (s: ^Span_Walk) -> (w: u32, m: u64) {
	o := s.p % 64
	k := min(s.n, 64 - o)
	m = (k == 64 ? ~u64(0) : u64(1) << k - 1) << o
	w = s.p / 64
	s.p, s.n = (s.p + k) % PAGES, s.n - k
	return
}

@(private)
pages_mark :: proc(set: ^Page_Set, span: [2]u32) {
	s := Span_Walk{span[0] % PAGES, span[1]}
	for s.n > 0 {
		w, m := span_next(&s)
		set[w] |= m
	}
}

@(private)
pages_mark_owner :: proc(span: [2]u32, key: u32) {
	pages_mark(&hw.dirty, span)
	if census_on {pages_mark(&cz.dirty, span)}
	for i in 0 ..< span[1] {hw.owner[(span[0] + i) % PAGES] = key}
}

// A page of span is in set under a layout key other than key, as owner
// gives it: dirty and owner for writes, z_read and zr_owner for depth tests.
@(private)
pages_alias :: proc(set: ^Page_Set, owner: ^[PAGES]u32, span: [2]u32, key: u32) -> bool {
	s := Span_Walk{span[0] % PAGES, span[1]}
	for s.n > 0 {
		w, m := span_next(&s)
		for d := set[w] & m; d != 0; d &= d - 1 {
			if owner[w * 64 + u32(intrinsics.count_trailing_zeros(d))] != key {return true}
		}
	}
	return false
}

// No layout key: layout_key leaves the top bits clear.
ZR_MIXED :: ~u32(0)

// Mark span in z_read as tested under layout key. A page tested under two
// layouts takes ZR_MIXED, which differs from every write's key.
@(private)
pages_mark_zread :: proc(span: [2]u32, key: u32) {
	for i in 0 ..< span[1] {
		p := (span[0] + i) % PAGES
		bit := u64(1) << (p % 64)
		had := hw.z_read[p / 64] & bit != 0
		hw.zr_owner[p] = had && hw.zr_owner[p] != key ? ZR_MIXED : key
		hw.z_read[p / 64] |= bit
	}
}

// The layout of a frame or depth buffer: which pixel each address holds.
// 24-bit formats share their 32-bit layout.
@(private)
layout_key :: proc(psm, bp, bw: u32) -> u32 {
	f := psm == PSMCT24 || psm == PSMZ24 ? psm - 1 : psm
	return bp | bw << 14 | f << 20
}

@(private)
pages_hit :: proc(set: ^Page_Set, span: [2]u32) -> bool {
	s := Span_Walk{span[0] % PAGES, span[1]}
	for s.n > 0 {
		w, m := span_next(&s)
		if set[w] & m != 0 {return true}
	}
	return false
}

// Whether two spans share a page, each wrapping past the last page.
@(private)
spans_meet :: proc(a, b: [2]u32) -> bool {
	if a[1] == 0 || b[1] == 0 {return false}
	a0, b0 := a[0] % PAGES, b[0] % PAGES
	return (a0 + PAGES - b0) % PAGES < b[1] || (b0 + PAGES - a0) % PAGES < a[1]
}

// Copy the pages of span, in every layer, to the same addresses in hw.snap,
// after every command before and ahead of every command after. Only pages
// with bits of rbits (the bits the texture reads, tex_rbits) written since
// their last copy are copied, and with blk only those with a column of
// hw.snap_rblk among them; a page skipped keeps its written bits and columns
// for a later read. None to copy records nothing.
//
// The copy goes ahead of the open pass's draws (recorded at hw_close_pass),
// and the pass goes on, when they cannot tell: no page copied has a column
// the read takes that one of them writes (dirty_blk), or one they read from
// hw.snap (snap_rd) or in place (dread). Their own columns of a page keep
// its written bits and columns, as the copy holds them from before the pass.
// It shares a barrier with the ops before it that it does not meet
// (hw_op_waits), hoisted or not; its pages go to ops as read, so a later
// hoisted upload writing a page it reads waits for it.
//
// With hold, a page copied since the last TEXFLUSH by a call with hold is
// not copied again (hw.tf_held): the read sees the page as it was then.
// The GS manual's rule, paraphrased (there is no manual text at hand to
// quote): TEXFLUSH invalidates the texture page buffer, and without one
// only a page already in that buffer may be read stale; every other read
// sees local memory as it stands. The page buffer holds one page, so hold
// is for a texel box under 64x64 (tex_box_spans' small), about one page's
// reach (a PSMCT32 page is 64x32 texels, a PSMT8 one 128x64): a box that
// small is read from what the buffer holds, while a larger one streams
// pages through it and reads them fresh. A read in place (snap_direct)
// copies nothing, so it holds nothing. Card 230R matched this to PCSX2: at
// Jak II frame 10300 the crane arm and its cable show through the haze
// with the hold, as on PCSX2, and an exact copy hides them under a smooth
// halo. A page held keeps its written bits and columns, so a later read
// without hold copies it.
@(private)
hw_snap :: proc(spans: [][2]u32, rbits: u32, blk, hold: bool) {
	PAGE_BYTES :: VRAM_WORDS * 4 / PAGES
	layers := hw.scale * hw.scale
	hw.pw_live = false
	if hw.snap.buf == 0 {
		hw.snap = core.vk_buf_create(int(layers) * VRAM_WORDS * 4, {.STORAGE_BUFFER, .TRANSFER_DST}, {.DEVICE_LOCAL})
		for &b in hw.snap_wbits {b = 0xffffffff}
		for &b in hw.snap_wblk {b = ~u128(0)}
	}
	hw_tf_sync()
	// Whether the copy can be hoisted.
	hoist := snap_mut != -1
	for span in spans {
		for i in 0 ..< span[1] {
			p := (span[0] + i) % PAGES
			rb := blk ? hw.snap_rblk[p] : ~u128(0)
			if hw.snap_wbits[p] & rbits == 0 || hw.snap_wblk[p] & rb == 0 {continue}
			bit := u64(1) << (p % 64)
			if hold && hw.tf_held[p / 64] & bit != 0 {continue}
			if snap_mut != 1 && hw.wblk_on[p / 64] & bit != 0 && hw.dirty_blk[p] & rb != 0 {hoist = false}
			if snap_mut != 2 && hw.snap_rd[p / 64] & bit != 0 {hoist = false}
			if hw.dread[p / 64] & bit != 0 {hoist = false}
		}
	}
	// Runs of stale pages, first page and count; a run never wraps. A page
	// in two spans is copied once: the first marks it current. Only
	// runs[:nr] is read, each written first, so the 4 KiB is not cleared
	// (most calls find no page and copy nothing).
	runs: [PAGES][2]u32 = ---
	nr := 0
	for span in spans {
		for i in 0 ..< span[1] {
			p := (span[0] + i) % PAGES
			rb := blk ? hw.snap_rblk[p] : ~u128(0)
			hw.snap_rblk[p] = 0
			if hw.snap_wbits[p] & rbits == 0 || hw.snap_wblk[p] & rb == 0 {continue}
			bit := u64(1) << (p % 64)
			if hold {
				if hw.tf_held[p / 64] & bit != 0 {
					hw.tf_skips += 1
					continue
				}
				hw.tf_held[p / 64] |= bit
			}
			open := hoist && hw.wblk_on[p / 64] & bit != 0 ? hw.snap_wblk[p] & hw.dirty_blk[p] : 0
			if open == 0 {hw.snap_wbits[p] = 0}
			hw.snap_wblk[p] = open
			if hw.dsince[p / 64] & bit != 0 {
				hw.dsince[p / 64] &~= bit
				if direct_mut != 5 {hw.snap_only[p / 64] |= bit}
			}
			hw.snap_pages += 1
			if nr > 0 && runs[nr - 1][0] + runs[nr - 1][1] == p {
				runs[nr - 1][1] += 1
			} else {
				runs[nr] = {p, 1}
				nr += 1
			}
		}
	}
	if nr == 0 {return}
	s := &hw.slots[hw.cur]
	op: Op
	for run in runs[:nr] {
		pages_mark(&op.src, run)
		pages_mark(&op.snap, run)
	}
	if hoist {
		assert(!hw.rendering, "gs: snap copy hoisted into a recording pass")
		if hw_op_waits(&op) {hw_op_barrier(s.cmd)}
	} else {
		hw_close_pass()
		if hw_op_waits(&op) {hw_barrier(s.cmd)}
	}
	r: [64]vk.BufferCopy
	n := 0
	for l in 0 ..< layers {
		base := vk.DeviceSize(l) * VRAM_WORDS * 4
		for run in runs[:nr] {
			at := base + vk.DeviceSize(run[0]) * PAGE_BYTES
			r[n] = {at, at, vk.DeviceSize(run[1]) * PAGE_BYTES}
			n += 1
			if n == len(r) {
				vk.CmdCopyBuffer(s.cmd, hw.vram.buf, hw.snap.buf, u32(n), &r[0])
				n = 0
			}
		}
	}
	if n > 0 {vk.CmdCopyBuffer(s.cmd, hw.vram.buf, hw.snap.buf, u32(n), &r[0])}
	if hoist && snap_mut == 3 {op.src = {}}
	hw_op_done(&op)
	if hoist {hw.snap_hoists += 1}
}

// A TEXFLUSH since the last call lets go of every page hw.tf_held holds.
@(private)
hw_tf_sync :: proc() {
	if hw.tf_seen == tf_gen {return}
	hw.tf_held, hw.tf_seen = {}, tf_gen
}

// Whether reading spans in place can save a copy: hw_snap(spans, rbits,
// true, hold) would copy a page (its written bits meet rbits and its
// written columns those hw.snap_rblk holds, and with hold it is not held),
// and no page read is in snap_only.
@(private)
direct_pays :: proc(spans: [][2]u32, rbits: u32, hold: bool) -> bool {
	hw_tf_sync()
	stale := false
	for span in spans {
		for i in 0 ..< span[1] {
			p := (span[0] + i) % PAGES
			rb := hw.snap_rblk[p]
			if rb == 0 {continue}
			bit := u64(1) << (p % 64)
			if hw.snap_only[p / 64] & bit != 0 {return false}
			if hold && hw.tf_held[p / 64] & bit != 0 {continue}
			stale ||= hw.snap_wbits[p] & rbits != 0 && hw.snap_wblk[p] & rb != 0
		}
	}
	return stale
}

// Read the texture's pages of spans from local memory, in place of hw.snap:
// hw_state's choice when the columns hw.snap_rblk holds for them miss every
// column the primitive can write. The read sees the draws before it once a
// barrier stands between it and those since the last barrier that wrote
// one of its columns (dirty_blk), and nothing the primitive writes. Its
// columns go to dpend, which hw_draw adds to dread after its own splits, so
// a later primitive writing one of them splits the pass. snap_wbits and
// snap_wblk stay: hw.snap's pages are no more current than before.
@(private)
snap_direct :: proc(spans: [][2]u32) {
	need := false
	for span in spans {
		for i in 0 ..< span[1] {
			p := (span[0] + i) % PAGES
			rb := hw.snap_rblk[p]
			hw.snap_rblk[p] = 0
			if rb == 0 {continue}
			bit := u64(1) << (p % 64)
			need ||= hw.wblk_on[p / 64] & bit != 0 && hw.dirty_blk[p] & rb != 0
			hw.dsince[p / 64] |= bit
			if hw.dpend[p / 64] & bit == 0 {
				hw.dpend[p / 64] |= bit
				hw.dpend_blk[p] = 0
			}
			hw.dpend_blk[p] |= rb
		}
	}
	if need {
		hw_close_pass()
		hw_barrier(hw.slots[hw.cur].cmd)
	}
	hw.direct_draws += 1
}

// Add the current primitive's in-place reads (dpend) to dread.
@(private)
direct_commit :: proc() {
	for &w, k in hw.dpend {
		for w != 0 {
			p := u32(k) * 64 + u32(intrinsics.count_trailing_zeros(w))
			bit := u64(1) << (p % 64)
			w &= w - 1
			if hw.dread[k] & bit == 0 {
				hw.dread[k] |= bit
				hw.dread_blk[p] = 0
			}
			hw.dread_blk[p] |= hw.dpend_blk[p]
		}
	}
}

// The decoded copy of a state's texture, decoding it now when there is no
// valid one: its offset in hw.dec and words per layer, or offset 0 to read
// local memory. Only direct-colour textures that repeat or clamp, whose
// sampled texels all lie inside each level's w x h. hw_state never asks for
// a texture sharing a page with the state's frame or depth buffer: each
// primitive writes its pages, so a decoded copy would be decoded again,
// every layer of the union of its levels, before each one. Read straight
// from local memory, a fragment would race the same primitive's writes to
// the texels it samples, which tiles of the screen win in no fixed order:
// such a texture is read from a copy of its pages instead, which takes only
// the pages written since (hw_snap in hw_state).
@(private)
hw_dec :: proc(t: ^Tex, st: ^Hw_State, tex: [2]u32) -> (off, stride: u32) {
	switch t.psm {
	case PSMCT32, PSMCT24, PSMCT16, PSMCT16S: // the formats fetch converts directly
	case: return
	}
	if t.wms >= 2 || t.wmt >= 2 {return}
	k := Dec_Key{psm = t.psm, ta = st.ta, aem = u32(t.aem), tw = t.w, th = t.h, nlev = 1}
	if t.mmin >= 2 && t.mmin <= 5 {k.nlev = t.mxl + 1}
	if k.nlev > 7 {return}
	k.tb[0] = t.tbp | t.tbw << 16
	for n in 1 ..< k.nlev {k.tb[n] = st.mtb[n - 1]}
	size: u32
	for n in 0 ..< k.nlev {size += max(t.w >> n, 1) * max(t.h >> n, 1)}
	layers := hw.scale * hw.scale
	if size * layers > DEC_WORDS / 4 {return}
	e, ok := hw.dec_map[k]
	if ok && pages_seq(tex) <= e.seq {return e.off, e.stride}
	// A copy that stands but for pages written since gets only their texels
	// decoded again: the pages written after it, a bit each, in the slot's
	// upload ring. With no room there it is decoded whole.
	s := &hw.slots[hw.cur]
	part := ok && s.nup + PAGES / 32 <= UP_CAP
	pages := s.up.addr + vk.DeviceAddress(s.nup * 4)
	if part {
		set: [PAGES / 32]u32 // built here: s.up is write-combined
		for i in 0 ..< tex[1] {
			p := (tex[0] + i) % PAGES
			if hw.page_seq[p] > e.seq {set[p / 32] |= 1 << (p % 32)}
		}
		mem.copy(&([^]u32)(s.up.ptr)[s.nup], &set, size_of(set))
		s.nup += PAGES / 32
	}
	if !ok {
		if hw.dec_top + size * layers > DEC_WORDS {
			clear(&hw.dec_map)
			hw.dec_top = DEC_FIRST
		}
		e = {off = hw.dec_top, stride = size}
		hw.dec_top += size * layers
	}
	e.seq = hw.seq
	hw.dec_map[k] = e
	hw.pw_live = false
	pc := Decode_PC {
		vram   = hw.vram.addr,
		outp   = hw.dec.addr + vk.DeviceAddress(e.off * 4),
		pages  = pages,
		part   = u32(part),
		psm    = k.psm,
		ta     = k.ta,
		aem    = k.aem,
		tw     = k.tw,
		th     = k.th,
		nlev   = k.nlev,
		stride = size,
		tb     = k.tb,
	}
	op := Op{dec = {e.off, e.off + size * layers}}
	pages_mark(&op.src, tex)
	hw_dispatch(hw.decode, &pc, (size + 63) / 64, layers, &op)
	return e.off, e.stride
}

// A primitive of `kind` from the vertex queue whose texture is its frame
// and whose every pixel samples its own position: base and width as the
// frame's, the frame's own direct-colour format or, on a PSMCT32 frame,
// PSMT8H, PSMT4HL or PSMT4HH (an index in the alpha bits of the pixel,
// looked up in the CLUT as it stands), point sampled at level 0, and at
// each vertex the texel less than half a texel off the pixel's centre
// (|u - x - 0.5| < 0.5). With Q the same at each vertex the texel is affine
// in the pixel, so every pixel the primitive covers samples its own
// position: floor(u) is x. The vertices themselves may lie outside the
// texture (Jak's intro draws fans reaching 90 texels past it, cut by the
// scissor) or on the right or bottom edge one past the region: what must
// lie inside the texture, so no wrap moves a sample, and in region clamp
// inside the region (minu <= x <= maxu), so the clamp cannot move one
// either, is the rect of pixels the primitive can cover, floor(lo) to
// ceil(hi) - 1 of its vertices' box each way, cut to the scissor: the
// software GS covers from ceil(lo) (draw.odin's sprite and triangle spans),
// but at scale > 1 the GPU also samples between those whole-pixel points,
// and one past lo lies in pixel floor(lo) (Ratchet & Clank 2 draws slivers
// under a pixel wide, which cover no whole-pixel point at all). A primitive
// whose rect is empty draws nothing at any scale. Region repeat
// is refused. prim.frag
// reads such a texel in place inside the interlock, where it
// reads the pixel to blend, which in primitive order is the value hw_snap's
// copy before the primitive holds.
@(private)
own_pixel :: proc(c: ^Ctx, kind: u64) -> bool {
	t := &c.tex
	if t.tbp != c.fbp || t.tbw != c.fbw || !t.flat || t.bilinear || t.wms == 3 || t.wmt == 3 {return false}
	switch t.psm {
	case PSMCT32, PSMCT24, PSMCT16, PSMCT16S:
		if t.psm != c.fpsm {return false}
	case PSMT8H, PSMT4HL, PSMT4HH:
		if c.fpsm != PSMCT32 {return false}
	case:
		return false
	}
	n: int
	switch kind {
	case 3, 4, 5:
		n = 3
	case 6: // a sprite's corners take x and u from one vertex, y and v from the other
		n = 2
	case:
		return false
	}
	q := queue[0].q
	lo, hi := [2]f32{queue[0].x, queue[0].y}, [2]f32{queue[0].x, queue[0].y}
	for &v in queue[:n] {
		u, w := v.u, v.v
		if !c.fst {
			if v.q != q || q == 0 {return false}
			u, w = v.s / q * f32(t.w), v.t / q * f32(t.h)
		}
		du, dv := u - v.x - 0.5, w - v.y - 0.5
		// Negated, so a NaN fails.
		if !(abs(du) < 0.5 && abs(dv) < 0.5) {return false}
		lo, hi = linalg.min(lo, [2]f32{v.x, v.y}), linalg.max(hi, [2]f32{v.x, v.y})
	}
	x0, y0 := max(i32(floor_f32(lo.x)), c.sx0), max(i32(floor_f32(lo.y)), c.sy0)
	x1, y1 := min(i32(ceil_f32(hi.x)) - 1, c.sx1), min(i32(ceil_f32(hi.y)) - 1, c.sy1)
	if x0 < 0 || y0 < 0 || x1 >= i32(t.w) || y1 >= i32(t.h) {return false}
	if t.wms == 2 && !(x0 >= i32(t.minu) && x1 <= i32(t.maxu)) {return false}
	if t.wmt == 2 && !(y0 >= i32(t.minv) && y1 <= i32(t.maxv)) {return false}
	return true
}

// The primitive's state index, appending the state if it changed, for a
// primitive of kind (hw_draw). own:
// own_pixel holds for the primitive.
@(private)
hw_state :: proc(c: ^Ctx, kind: u64, own: bool) -> u32 {
	t := &c.tex
	// c is draw's ctx_cur, decoded at ctx_key. The same context gives the
	// same state while its CLUT copy and decoded texture stand: the CLUT's
	// offset moves only on a load (clut_load, which then changes ctx_key) or
	// below. A primitive that writes no pixel leaves hw.seq, so the next
	// one gets here with the state of a primitive that may have read its own
	// pixel where this one reads a copy, or the reverse.
	pal := c.tme && psm_bits(t.psm) <= 8
	if hw.state_ok && hw.state_key == ctx_key && (!pal || hw.clut_ok && hw_clut_covers(t)) && (!c.tme || hw.dec_seq == hw.seq && own == (hw.state.flags & OWN_FLAG != 0)) {
		return hw.state_idx
	}
	hw.state_key = ctx_key
	f: bit_set[Hw_Flag; u32]
	if c.tme {f += {.TME}}
	if c.fge {f += {.FGE}}
	if c.abe {f += {.ABE}}
	if c.fst {f += {.FST}}
	if c.ate {f += {.ATE}}
	if c.date {f += {.DATE}}
	if c.datm {f += {.DATM}}
	if c.zte {f += {.ZTE}}
	if c.zmsk {f += {.ZMSK}}
	if c.pabe {f += {.PABE}}
	if c.fba {f += {.FBA}}
	if c.colclamp {f += {.COLCLAMP}}
	if c.scan >= 2 {f += {.SCAN}}
	if c.scan == 3 {f += {.SCAN_ODD}}
	st := Hw_State {
		fbp    = c.fbp,
		fbw    = c.fbw,
		fpsm   = c.fpsm,
		fbmsk  = c.fbmsk,
		zbp    = c.zbp,
		zpsm   = c.zpsm,
		sx0    = u32(c.sx0),
		sx1    = u32(c.sx1),
		sy0    = u32(c.sy0),
		sy1    = u32(c.sy1),
		atst   = c.atst,
		aref   = c.aref,
		afail  = c.afail,
		ztst   = c.ztst,
		blend  = c.a | c.b << 2 | c.c << 4 | c.d << 6,
		fix    = c.fix,
		fogcol = u32(c.fogcol[0]) | u32(c.fogcol[1]) << 8 | u32(c.fogcol[2]) << 16,
	}
	if c.tme {
		if t.tcc {f += {.TCC}}
		if t.bilinear {f += {.BILINEAR}}
		if t.aem {f += {.AEM}}
		st.tbp, st.tbw, st.tpsm, st.tw, st.th = t.tbp, t.tbw, t.psm, t.w, t.h
		st.tfx, st.cpsm, st.csa = t.tfx, t.cpsm, t.csa
		st.wrap = t.wms | t.wmt << 2
		st.umm = t.minu | t.maxu << 16
		st.vmm = t.minv | t.maxv << 16
		st.ta = t.ta0 | t.ta1 << 8
		st.mip = u32(t.lcm) | t.mxl << 1 | t.mmin << 4 | t.l << 7 | (u32(t.k) & 0xfff) << 16
		for i in 1 ..= 6 {st.mtb[i - 1] = t.mtbp[i] | t.mtbw[i] << 16}
		if psm_bits(t.psm) <= 8 {
			if !hw.clut_ok {
				hw_clut(0, 0, 0, 0, 0, false, 0, 0)
			} else if !hw_clut_covers(t) {
				hw_clut_dispatch(0, 0, 0, 0, 0, false, 0, 0, true) // after a hit
			}
			st.clut = hw.clut_off
		}
	}
	fb := page_span(c.fpsm, c.fbp, c.fbw, st.sy0, st.sy1)
	z := c.z_write ? page_span(c.zpsm, c.zbp, c.fbw, st.sy0, st.sy1) : {}
	if spans_meet(fb, z) {f += {.ZFB}}
	st.flags = transmute(u32)f
	// The texture's decoded copy (or pack replacement) stands until a page
	// is written.
	if c.tme {
		st.dec, st.dec_ls = hw.state.dec, hw.state.dec_ls
		st.flags |= hw.state.flags & PACK_MASK
	}
	if hw.state_ok && st == hw.state && (!c.tme || hw.dec_seq == hw.seq) {return hw.state_idx}
	zr := c.zte && !c.z_write ? page_span(c.zpsm, c.zbp, c.fbw, st.sy0, st.sy1) : {}
	levels: [7][2]u32
	nl := 0
	if c.tme {levels, nl = tex_spans(t)}
	tex := c.tme ? spans_union(levels[:nl]) : {}
	meet := false
	for l in levels[:nl] {meet ||= spans_meet(l, fb) || spans_meet(l, z)}
	if c.tme {
		st.flags &~= PACK_MASK
		// A texture pack's replacement, read in place of local memory.
		pack, k: u32
		if tex_hook_on {pack, k = tdump_bind(c, tex)}
		if pack != 0 {
			st.dec, st.dec_ls = pack, 0
			st.flags |= (1 | k << 1) << PACK_SHIFT
		} else if meet {
			st.dec, st.dec_ls = 0, 0
		} else {
			st.dec, st.dec_ls = hw_dec(t, &st, tex)
		}
		hw.dec_seq = hw.seq
		// Not decoded and sharing a page with the frame or depth buffer: the
		// pages as they stand before the primitive, or for a primitive that
		// samples only its own pixels (and writes no depth on the texture's
		// pages) those pixels in place.
		if st.dec == 0 && meet {
			zmeet := false
			for l in levels[:nl] {zmeet ||= spans_meet(l, z)}
			if own && !zmeet {
				st.flags |= OWN_FLAG
				hw.own_draws += 1
			} else {
				// Only the pages the primitive samples: the rest keep their
				// written bits for the primitive that samples them. The fast
				// paths above never skip that one's copy: this primitive's
				// prim_write moves hw.seq past hw.dec_seq (hw_draw keeps
				// dec_seq behind when the texture meets the frame).
				// A texture whose columns miss every column the primitive can
				// write reads local memory in place (snap_direct), unless
				// hw.snap already holds them: that read copies nothing, and
				// the in-place one can split the pass. A page in snap_only
				// sends the read to hw.snap too (direct_pays).
				box: [128][2]u32 = ---
				// A small box holds its pages until TEXFLUSH (hw_snap).
				nb, ok, small := tex_box_spans(c, kind, &box)
				hold := ok && small && !tf_off
				direct := false
				if ok && direct_mut != -1 && (direct_mut == 4 || direct_pays(box[:nb], tex_rbits(t.psm), hold)) {
					pb, pok := prim_box(c, kind)
					direct = !pok || direct_mut == 2 || !prim_meets(c, pb, z[1] != 0, &hw.snap_rblk, nil)
				}
				if direct {
					snap_direct(box[:nb])
				} else {
					if ok {
						hw_snap(box[:nb], tex_rbits(t.psm), true, hold)
						for sp in box[:nb] {pages_mark(&hw.snap_rd, sp)}
					} else {
						hw_snap(levels[:nl], tex_rbits(t.psm), false, false)
						for sp in levels[:nl] {pages_mark(&hw.snap_rd, sp)}
					}
					f += {.SNAP}
					st.flags = transmute(u32)f
					hw.snap_draws += 1
				}
			}
		}
		if hw.state_ok && st == hw.state {return hw.state_idx}
	}
	if census_on {census_state(&st, levels[:nl], fb, z)}
	hw.state, hw.state_ok = st, true
	// Taken here, not at entry: hw_clut above may overflow into the other slot.
	s := &hw.slots[hw.cur]
	hw.state_idx = u32(s.nstates)
	([^]Hw_State)(s.states.ptr)[s.nstates] = st
	s.nstates += 1
	hw.fb_pages, hw.z_pages, hw.zr_pages, hw.tex_meet = fb, z, zr, meet
	// A decoded texture reads hw.dec, a snapped one hw.snap: neither reads
	// the pages a later primitive writes.
	hw.tex_reads, hw.tex_nreads = levels, c.tme && st.dec == 0 && !meet ? nl : 0
	hw.fb_key, hw.z_key = layout_key(c.fpsm, c.fbp, c.fbw), layout_key(c.zpsm, c.zbp, c.fbw)
	hw.fb_marked, hw.tex_ok = false, false
	return hw.state_idx
}

@(private)
hw_vert :: #force_inline proc(v: ^Vertex, fst: bool, state: u32) -> Hw_Vert {
	o := Hw_Vert {
		x     = v.x,
		y     = v.y,
		zf    = f32(v.z),
		zi    = u32(min(v.z, 4294967295)),
		c     = rgba8(v.c),
		s     = v.s,
		t     = v.t,
		q     = v.q,
		fog   = v.fog,
		state = state,
		st_min = {-max(f32), -max(f32)},
		st_max = {max(f32), max(f32)},
	}
	if fst {o.s, o.t = v.u, v.v}
	return o
}

// hw_vert in lanes, x and s from xv, y and t from yv, the rest from zv but
// the colour: built in registers and stored 16 B at a time, so the copy's
// 16 B loads each read one store whole (forwarded), where loads over the
// field-by-field stores of hw_vert wait for them to retire.
@(private)
hw_lanes :: #force_inline proc "contextless" (xv, yv, zv: ^Vertex, fst: bool, state: u32, c: [4]f32) -> Hw_Lanes {
	MAX :: 0x7f7fffff // max(f32)
	NEG_MAX :: 0xff7fffff // -max(f32)
	s, t := fst ? xv.u : xv.s, fst ? yv.v : yv.t
	return {
		{transmute(u32)xv.x, transmute(u32)yv.y, transmute(u32)f32(zv.z), u32(min(zv.z, 4294967295))},
		{rgba8(c), transmute(u32)s, transmute(u32)t, transmute(u32)zv.q},
		{transmute(u32)zv.fog, state, NEG_MAX, NEG_MAX},
		{MAX, MAX, 0, 0},
	}
}

// A colour of whole 0..255 components (the hardware path's: RGBAQ's bytes)
// as RGBA8, red in the low byte.
@(private)
rgba8 :: #force_inline proc "contextless" (c: [4]f32) -> u32 {
	i := transmute(#simd[4]u32)cast(#simd[4]i32)transmute(#simd[4]f32)c
	return simd.reduce_or(simd.shl(i, #simd[4]u32{0, 8, 16, 24}))
}

// Upscaled, a pixel just inside a primitive's edge samples nearer that edge
// than any native pixel centre does, and bilinear filtering there reaches
// the texel beyond it: seams where a picture is drawn as tiles (the logos'
// quads end at half pixels with u = 0 on the edge). Keep the texture
// coordinates (texels, after the divide) half a texel inside the vertices'
// range. Only with constant Q, so perspective 3D is left alone; scale 1
// stays exact.
@(private)
uv_clamp :: proc(vs: []Hw_Vert, fst: bool, tw, th: u32) {
	lo, hi := [2]f32{max(f32), max(f32)}, [2]f32{-max(f32), -max(f32)}
	for v in vs {
		if v.q != vs[0].q {return}
		uv := fst ? [2]f32{v.s, v.t} : [2]f32{v.s / v.q * f32(tw), v.t / v.q * f32(th)}
		lo, hi = linalg.min(lo, uv), linalg.max(hi, uv)
	}
	mid := (lo + hi) * 0.5
	lo, hi = linalg.min(lo + 0.5, mid), linalg.max(hi - 0.5, mid)
	for &v in vs {v.st_min, v.st_max = lo, hi}
}

// Upscaled, a sprite covers every sample of the GS pixels it covers
// natively (x0 <= p < x1) and no other. Its edges at half pixels otherwise
// leave the later samples of its last row and column unwritten and write the
// earlier ones of the pixel before its first: a picture copied with sprites
// from -0.5 to 255.5 keeps stale samples on its last row and column, which a
// repeating texture's seam then reads. Move each edge to the next whole pixel
// and extend the texture coordinates with it. Point sampled, keep them inside
// the vertices' range so the extension reads the edge texel; bilinear,
// uv_clamp has already done so.
@(private)
sprite_snap :: proc(vs: []Hw_Vert, point: bool, fst: bool, tw, th: u32) {
	if point {
		lo, hi := [2]f32{max(f32), max(f32)}, [2]f32{-max(f32), -max(f32)}
		for v in vs {
			uv := fst ? [2]f32{v.s, v.t} : [2]f32{v.s / v.q * f32(tw), v.t / v.q * f32(th)}
			lo, hi = linalg.min(lo, uv), linalg.max(hi, uv)
		}
		for &v in vs {v.st_min, v.st_max = lo, linalg.max(hi - 1.0 / 16, lo)}
	}
	// vs[0] and vs[1] differ in x only, vs[0] and vs[2] in y only.
	dx, dy := vs[1].x - vs[0].x, vs[2].y - vs[0].y
	if dx == 0 || dy == 0 {return}
	ds, dt := (vs[1].s - vs[0].s) / dx, (vs[2].t - vs[0].t) / dy
	for &v in vs {
		x, y := ceil_f32(v.x), ceil_f32(v.y)
		v.s += (x - v.x) * ds
		v.t += (y - v.y) * dt
		v.x, v.y = x, y
	}
}

// A sprite under Ctx.fill_ok covering whole PSMCT32 pages of its frame
// stores its word there as an op (shaders/fill.comp) in place of a draw:
// false leaves it to the draw. Every pixel it covers takes the same word
// whatever it held: blend off, so frame_bits gives the colour's bytes
// (COLCLAMP and the byte mask leave a byte), FBA's top bit, no FBMSK.
// The colour is the second vertex's (flat or not, a sprite's colour is
// b.c, hw_lanes). Corners on whole pixels cover pixels lo to hi - 1 and
// every sample of each at any scale (clip_cover, sprite_snap leaves them),
// so every layer takes the word. A sprite with fractional corners, or
// pages it covers in part, draws.
//
// It orders as an upload does (hw_flush_upload_run): with no pending
// draw or load touching its pages it runs ahead of the open pass, which
// goes on; else it ends the pass. pages_write marks the pages written, as
// an upload does, for the snaps and lookups that follow.
@(private)
hw_fill :: proc(c: ^Ctx) -> bool {
	a, b := &queue[0], &queue[1]
	lo, hi := [2]f32{min(a.x, b.x), min(a.y, b.y)}, [2]f32{max(a.x, b.x), max(a.y, b.y)}
	// NaN fails floor(v) == v too.
	if floor_f32(lo.x) != lo.x || floor_f32(lo.y) != lo.y || floor_f32(hi.x) != hi.x || floor_f32(hi.y) != hi.y {return false}
	r, ok := clip_cover(c, lo, hi)
	if !ok || c.fbp % 32 != 0 || r[2] >= c.fbw * 64 {return false}
	if r[0] % 64 != 0 || (r[2] + 1) % 64 != 0 || r[1] % 32 != 0 || (r[3] + 1) % 32 != 0 {return false}
	first := c.fbp / 32 + (r[1] / 32) * c.fbw + r[0] / 64
	cols, rows := (r[2] + 1 - r[0]) / 64, (r[3] + 1 - r[1]) / 32
	if hw.dpend != (Page_Set{}) {direct_commit()}
	op: Op
	hit := false
	for row in 0 ..< rows {
		span := [2]u32{(first + row * c.fbw) % PAGES, cols}
		pages_mark(&op.dst, span)
		pages_write(span)
		hit ||= pages_hit(&hw.dirty, span) || pages_hit(&hw.tex_read, span) || pages_hit(&hw.z_read, span) || pages_hit(&hw.clut_src, span) || pages_hit(&hw.dread, span)
	}
	pc := Fill_PC{hw.vram.addr, first % PAGES, c.fbw, cols, rgba8(b.c) | (c.fba ? 0x8000_0000 : 0)}
	hw.fills += 1
	if hit || hw.rendering {
		hw_dispatch(hw.fill, &pc, rows * cols * 32, hw.scale * hw.scale, &op)
		return true
	}
	cmd := hw.slots[hw.cur].cmd
	if hw_op_waits(&op) {hw_op_barrier(cmd)}
	vk.CmdBindPipeline(cmd, .COMPUTE, hw.fill)
	if gts.on {gts.open.kinds += {.Other}}
	vk.CmdPushConstants(cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(pc), &pc)
	vk.CmdDispatch(cmd, rows * cols * 32, hw.scale * hw.scale, 1)
	hw_op_done(&op)
	return true
}

// Queue a primitive of `kind` from the vertex queue.
@(private)
hw_draw :: proc(c: ^Ctx, kind: u64) {
	s := &hw.slots[hw.cur]
	if s.nverts + 6 > VERT_CAP || s.nstates == STATE_CAP || s.ncluts == CLUT_CAP {
		hw_overflow()
		s = &hw.slots[hw.cur]
	}
	hw_flush_upload()
	// No pixel of the primitive falls inside the scissor (prim_box holds
	// every pixel prim_write writes), so it writes nothing: drop it before
	// its state, snap copy or pass split.
	if _, ok := prim_box(c, kind); !ok {return}
	if kind == 6 && c.fill_ok && !fill_off && !census_on && hw_fill(c) {return}
	// A primitive that can write columns read in place earlier in the pass
	// (snap_direct) comes after those reads: a new pass.
	if hw.dread != (Page_Set{}) && direct_mut != 3 {
		if b, ok := prim_box(c, kind); ok && prim_meets(c, b, c.z_write, &hw.dread_blk, &hw.dread) {
			hw_split()
			hw.direct_splits += 1
		}
	}
	st := hw_state(c, kind, c.tme && !own_off && own_pixel(c, kind))
	// The interlock orders a pixel's fragments only. A word written under
	// one layout and read or written under another belongs to different
	// pixels there, so the two accesses run in no fixed order within a
	// pass: frame or depth pages dirty from another layout, depth pages
	// tested here dirty from another layout, and frame or depth pages
	// written here that an earlier primitive tested as depth under another
	// layout each end the pass. Texture reads end it on any write.
	if !hw.fb_marked && (pages_alias(&hw.dirty, &hw.owner, hw.fb_pages, hw.fb_key) || pages_alias(&hw.dirty, &hw.owner, hw.z_pages, hw.z_key) ||
		   pages_alias(&hw.dirty, &hw.owner, hw.zr_pages, hw.z_key) || pages_alias(&hw.z_read, &hw.zr_owner, hw.fb_pages, hw.fb_key) ||
		   pages_alias(&hw.z_read, &hw.zr_owner, hw.z_pages, hw.z_key) || pages_hit(&hw.tex_read, hw.fb_pages) || pages_hit(&hw.tex_read, hw.z_pages)) {
		hw_split()
	}
	// An add run: primitives whose frame writes commute (Ctx.add_free) and
	// that do not read their own pixel (OWN) draw with hw.prim_add, which
	// has no interlock. A run changes at a split, so its passes hold only
	// its primitives and a barrier stands on either side: every other
	// primitive's writes reach memory before the run's first fragment and
	// after its last.
	//
	// A Z test that reads Z reads words nothing in the run writes (add_free:
	// no Z write), so it sees the same words in any order while the run's
	// frame writes miss them: this state's frame pages miss its Z pages,
	// and across states of one pass, frame pages marked so far (z_low)
	// miss its Z pages and Z pages read so far (z_read) miss its frame
	// pages; a hit ends the pass. Checked once per state (!fb_marked): the
	// sets then gain only this state's own pages.
	add := c.add_free && hw.state.flags & OWN_FLAG == 0 && !(c.z_read && spans_meet(hw.fb_pages, hw.zr_pages))
	if add != hw.add_run {
		hw_split()
		hw.add_run = add
	}
	if add && !hw.fb_marked && (pages_hit(&hw.z_read, hw.fb_pages) || c.z_read && pages_hit(&hw.z_low, hw.zr_pages)) {hw_split()}
	// Alpha written (Ctx.add_alpha) comes from one vertex: the last one of
	// a flat primitive (a point's only one). The shader rounds the
	// interpolated colour with a 1/256 bias, far above f32 error, so an
	// equal vertex alpha gives an equal written alpha. A primitive whose
	// alpha differs from the run's starts a new pass.
	if add && c.add_alpha {
		v := &queue[kind == 0 ? 0 : kind <= 2 || kind == 6 ? 1 : 2]
		a := u32(v.c[3]) | (c.fba ? 0x80 : 0)
		if a != hw.add_a {
			if hw.add_a != ADD_A_NONE {hw_split()}
			hw.add_a = a
		}
	}
	if add {hw.add_draws += 1}
	// Only a level read straight from local memory can miss a write queued in
	// the open pass. A decoded texture reads hw.dec, which only the decode
	// dispatch writes, after ending the pass; a snapped one reads hw.snap,
	// which hw_snap (in hw_state, before this primitive) has brought up to
	// date, ending the pass when it copies. Levels apart: the pages between
	// two levels are not read.
	if c.tme && !hw.tex_ok {
		for l in hw.tex_reads[:hw.tex_nreads] {
			if pages_hit(&hw.dirty, l) {hw_split(); break}
		}
		hw.tex_ok = true
	}
	if !hw.fb_marked {
		// A new state with the frame and depth buffers of the last marked
		// one (most states change only the texture or blend) marks nothing new.
		if !hw.own_ok || hw.own_fb != hw.fb_pages || hw.own_fbk != hw.fb_key || hw.own_z != hw.z_pages || hw.own_zk != hw.z_key {
			pages_mark_owner(hw.fb_pages, hw.fb_key)
			pages_mark_owner(hw.z_pages, hw.z_key)
			hw.own_fb, hw.own_fbk, hw.own_z, hw.own_zk, hw.own_ok = hw.fb_pages, hw.fb_key, hw.z_pages, hw.z_key, true
		}
		for l in hw.tex_reads[:hw.tex_nreads] {pages_mark(&hw.tex_read, l)}
		pages_mark_zread(hw.zr_pages, hw.z_key)
		hw.fb_marked, hw.tex_ok = true, false
		// The depth test may also run before the interlock, ahead of the
		// texel fetch, only while a depth word can have gone nowhere but up
		// since the read could have seen it. pixel_interlock_ordered runs a
		// pixel's critical sections in primitive order, so a read outside
		// one sees the word as of the last barrier or as an earlier
		// primitive left it, never a later primitive's write. Read low, a
		// GEQUAL or GREATER test fails there only where it fails inside, and
		// a failing fragment writes nothing, so discarding it is exact.
		// Words only go up under GEQUAL and GREATER depth writes of one
		// layout; this state's own frame pages count before its test. Every
		// pass ends in a barrier (hw_split, hw_barrier: uploads, snaps,
		// dispatches; a hoisted upload sets barrier_due, so the barrier
		// comes ahead of the pass's draws), so the sets cover the window.
		// Writes of another layout to the same words split the pass
		// (pages_alias), except PSMZ24 against PSMZ32, which z_w32 covers.
		// PSMZ16 reads its half of the word as the test inside does: a
		// neighbour's write leaves that half, and the half's own
		// clear-then-set write can only show it lower. With ZTE off no depth
		// is written here.
		pages_mark(&hw.z_low, hw.fb_pages)
		if c.ztst != 2 && c.ztst != 3 {pages_mark(&hw.z_low, hw.z_pages)}
		if c.zpsm == PSMZ32 {pages_mark(&hw.z_w32, hw.z_pages)}
		zs := c.z_write ? hw.z_pages : hw.zr_pages
		hw.zpre = c.zte && (c.ztst == 2 || c.ztst == 3) && !pages_hit(&hw.z_low, zs) && !(c.zpsm == PSMZ24 && pages_hit(&hw.z_w32, zs))
	}
	if hw.zpre {
		st |= ZPRE
		hw.zpre_draws += 1
	}

	// Built here and copied once: s.verts is mapped write-combined memory,
	// and reading it back (uv_clamp) stalls on every load. Off the stack
	// (hw_out), so the stack depth hw_draw is called at cannot move it.
	lanes := &hw_out
	out := (^[6]Hw_Vert)(lanes)
	n := 0
	switch kind {
	case 3, 4, 5: // triangles
		a, b, d := &queue[0], &queue[1], &queue[2]
		if a.z == b.z && b.z == d.z {st |= CONST_Z}
		ca, cb := c.iip ? a.c : d.c, c.iip ? b.c : d.c
		lanes[0], lanes[1], lanes[2] = hw_lanes(a, a, a, c.fst, st, ca), hw_lanes(b, b, b, c.fst, st, cb), hw_lanes(d, d, d, c.fst, st, d.c)
		n = 3
	case 6: // sprite: a and b are opposite corners; x attributes follow x
		a, b := &queue[0], &queue[1]
		sst := st | CONST_Z
		aa, ba := hw_lanes(a, a, b, c.fst, sst, b.c), hw_lanes(b, a, b, c.fst, sst, b.c)
		ab, bb := hw_lanes(a, b, b, c.fst, sst, b.c), hw_lanes(b, b, b, c.fst, sst, b.c)
		lanes[0], lanes[1], lanes[2] = aa, ba, ab
		lanes[3], lanes[4], lanes[5] = ba, bb, ab
		n = 6
	case 1, 2: // line: a one-pixel-wide quad across the minor axis
		a, b := hw_vert(&queue[0], c.fst, st), hw_vert(&queue[1], c.fst, st)
		if !c.iip {a.c = b.c}
		a2, b2 := a, b
		if abs(b.x - a.x) >= abs(b.y - a.y) {
			a2.y += 1
			b2.y += 1
		} else {
			a2.x += 1
			b2.x += 1
		}
		out[0], out[1], out[2] = a, b, b2
		out[3], out[4], out[5] = a, b2, a2
		n = 6
	case 0: // point: the pixel it falls in
		p := hw_vert(&queue[0], c.fst, st | CONST_Z)
		p.x, p.y = floor_f32(p.x), floor_f32(p.y)
		r, d, rd := p, p, p
		r.x += 1
		d.y += 1
		rd.x += 1
		rd.y += 1
		out[0], out[1], out[2] = p, r, d
		out[3], out[4], out[5] = r, rd, d
		n = 6
	}
	if tex_dump_on && c.tme {tdump_uv(out[:n], c.fst)}
	if c.tme && c.tex.bilinear && hw.scale > 1 && kind >= 3 {uv_clamp(out[:n], c.fst, c.tex.w, c.tex.h)}
	if kind == 6 && hw.scale > 1 {sprite_snap(out[:n], c.tme && !c.tex.bilinear, c.fst, c.tex.w, c.tex.h)}
	// The pages it writes: a later primitive whose texture shares a page with
	// this state's buffers copies the ones written since their last copy.
	// They outdate the texture's lookup only when they can meet its pages:
	// else the next primitive keeps the fast path.
	dec_ok := c.tme && hw.dec_seq == hw.seq
	if hw.dpend != (Page_Set{}) {direct_commit()}
	prim_write(c, out[:n], kind == 6 || kind == 0)
	if dec_ok && !hw.tex_meet {hw.dec_seq = hw.seq}
	// 16 B at a time, volatile so it stays that (not a memmove call, whose
	// wider loads straddle two stores and cannot be forwarded).
	src, dst := ([^]#simd[4]u32)(lanes), ([^]#simd[4]u32)(&([^]Hw_Vert)(s.verts.ptr)[s.nverts])
	for i in 0 ..< n * len(Hw_Lanes) {intrinsics.volatile_store(&dst[i], intrinsics.volatile_load(&src[i]))}
	s.nverts += n
	hw.clip = {min(hw.clip[0], c.sx0), min(hw.clip[1], c.sy0), max(hw.clip[2], c.sx1), max(hw.clip[3], c.sy1)}
}

// -------------------------------------------------------------- frames

// End the frame: scan out the read circuit's buffer (w x h GS pixels),
// present it in the window, submit, and move to the other slot.
@(private)
hw_frame :: proc(psm, fbp, fbw, dbx, dby: u32, w, h: int) {
	hw_flush_upload()
	s := &hw.slots[hw.cur]
	sc := int(hw.scale)
	s.scan_w, s.scan_h = w * sc, h * sc
	s.pres_on = false
	if census_on {census_frame(psm, fbp, fbw, dby, w > 0 ? h : 0)}
	if w > 0 && h > 0 {
		blend: u32
		if frame_fields && hw.pres.buf != 0 {
			wh := [2]int{s.scan_w, s.scan_h}
			blend = hw.last_wh == wh ? 2 : 1
			hw.last_wh = wh
			s.pres_on = true
		} else {
			hw.last_wh = {}
		}
		pc := Scan_PC{hw.vram.addr, s.scan.addr, hw.last.addr, hw.pres.addr, psm, fbp, fbw, dbx, dby, u32(s.scan_w), u32(s.scan_h), hw.scale, blend}
		hw_dispatch(hw.scan, &pc, (u32(s.scan_w) + 7) / 8, (u32(s.scan_h) + 7) / 8)
	}
	hw_close_pass()
	hw_barrier(s.cmd)
	hw.barrier_due = false

	img: u32
	acquired := false
	if hw.window && !skip_present && core.vkc.swap != 0 && w > 0 && h > 0 {
		img, acquired = hw_acquire(s)
	}
	if acquired {hw_present_record(s, img)}
	if gts.on {gts.open.kinds += {.Present}}
	hw_submit(acquired ? s.acquire : 0, acquired ? core.vkc.swap_done[img] : 0)
	if acquired {hw_present(img)}
	hw.shown = hw.cur
	hw.cur = (hw.cur + 1) % GS_SLOTS
	gts.frame += 1
	hw_begin_slot()
}

// The next swapchain image, for s to draw on; false when there is none (a
// swapchain made again: the next frame has one).
@(private)
hw_acquire :: proc(s: ^Slot) -> (img: u32, ok: bool) {
	r := vk.AcquireNextImageKHR(core.vkc.device, core.vkc.swap, max(u64), s.acquire, 0, &img)
	if r == .ERROR_OUT_OF_DATE_KHR {
		swap_create()
		return
	}
	return img, r == .SUCCESS || r == .SUBOPTIMAL_KHR
}

// Show image img once the submit that signals its semaphore is done.
@(private)
hw_present :: proc(img: u32) {
	img := img
	info := vk.PresentInfoKHR {
		sType              = .PRESENT_INFO_KHR,
		waitSemaphoreCount = 1,
		pWaitSemaphores    = &core.vkc.swap_done[img],
		swapchainCount     = 1,
		pSwapchains        = &core.vkc.swap,
		pImageIndices      = &img,
	}
	r := vk.QueuePresentKHR(core.vkc.queue, &info)
	if r == .ERROR_OUT_OF_DATE_KHR || r == .SUBOPTIMAL_KHR {swap_create()}
}

// Show the last frame again, while the game is held between two frames
// (ps2/host/hold.odin). The picture goes through the output scaling anew, so
// a change of the window's size shows at once. The GS thread must be idle
// (gst_join).
hw_present_again :: proc() {
	if !hw.window || core.vkc.swap == 0 {return}
	last := &hw.slots[hw.shown]
	s := &hw.held
	if s.cmd == nil {
		s.cmd, s.fence = core.vk_cmd_create()
		info := vk.SemaphoreCreateInfo {
			sType = .SEMAPHORE_CREATE_INFO,
		}
		core.vk_check(vk.CreateSemaphore(core.vkc.device, &info, nil, &s.acquire), "vkCreateSemaphore")
	}
	s.scan, s.scan_w, s.scan_h, s.pres_on = last.scan, last.scan_w, last.scan_h, last.pres_on
	// Not vk_begin yet: it resets the fence, which only a submit signals.
	vk.WaitForFences(core.vkc.device, 1, &s.fence, true, max(u64))
	img, ok := hw_acquire(s)
	if !ok {return}
	core.vk_begin(s.cmd, s.fence)
	core.vk_barrier(s.cmd)
	hw_present_record(s, img)
	core.vk_submit(s.cmd, s.fence, s.acquire, core.vkc.swap_done[img])
	hw_present(img)
}

@(private)
image_barrier :: proc(cmd: vk.CommandBuffer, img: vk.Image, from, to: vk.ImageLayout) {
	b := vk.ImageMemoryBarrier {
		sType               = .IMAGE_MEMORY_BARRIER,
		srcAccessMask       = {.MEMORY_READ, .MEMORY_WRITE},
		dstAccessMask       = {.MEMORY_READ, .MEMORY_WRITE},
		oldLayout           = from,
		newLayout           = to,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image               = img,
		subresourceRange    = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	vk.CmdPipelineBarrier(cmd, {.ALL_COMMANDS}, {.ALL_COMMANDS}, {}, 0, nil, 0, nil, 1, &b)
}

@(private)
hw_buf_free :: proc(b: ^core.Vk_Buf) {
	vk.DestroyBuffer(core.vkc.device, b.buf, nil)
	vk.FreeMemory(core.vkc.device, b.mem, nil)
	b^ = {}
}

@(private)
hw_fsr_buffers :: proc(s: ^Slot, size: int) {
	if s.fsr_a.size >= size {return}
	if s.fsr_a.buf != 0 {
		vk.DeviceWaitIdle(core.vkc.device)
		hw_buf_free(&s.fsr_a)
		hw_buf_free(&s.fsr_b)
	}
	s.fsr_a = core.vk_buf_create(size, {.STORAGE_BUFFER}, {.DEVICE_LOCAL})
	s.fsr_b = core.vk_buf_create(size, {.STORAGE_BUFFER, .TRANSFER_SRC}, {.DEVICE_LOCAL})
}

@(private)
hw_fsr_record :: proc(s: ^Slot, dst: vk.Image, ox, oy, dw, dh: i32) {
	cmd := s.cmd
	size := int(dw * dh * 4)
	hw_fsr_buffers(s, size)
	pc := Fsr_PC {
		input_data = s.pres_on ? hw.pres.addr : s.scan.addr,
		output_data = s.fsr_a.addr,
		input_size = {u32(s.scan_w), u32(s.scan_h)},
		output_size = {u32(dw), u32(dh)},
		pass = 0,
		output_bgra = u32(core.vkc.swap_fmt == .B8G8R8A8_UNORM),
		sharpness = f32(100 - hw.sharpness) / 50,
	}
	vk.CmdBindPipeline(cmd, .COMPUTE, hw.fsr)
	vk.CmdPushConstants(cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(pc), &pc)
	vk.CmdDispatch(cmd, (u32(dw) + 7) / 8, (u32(dh) + 7) / 8, 1)
	core.vk_barrier(cmd)
	pc.input_data, pc.output_data = s.fsr_a.addr, s.fsr_b.addr
	pc.input_size, pc.pass = pc.output_size, 1
	vk.CmdPushConstants(cmd, hw.comp_layout, {.COMPUTE}, 0, size_of(pc), &pc)
	vk.CmdDispatch(cmd, (u32(dw) + 7) / 8, (u32(dh) + 7) / 8, 1)
	core.vk_barrier(cmd)
	region := vk.BufferImageCopy {
		imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		imageOffset      = {ox, oy, 0},
		imageExtent      = {u32(dw), u32(dh), 1},
	}
	vk.CmdCopyBufferToImage(cmd, s.fsr_b.buf, dst, .TRANSFER_DST_OPTIMAL, 1, &region)
}

// Change the output scaling from the next frame shown: fsr takes FSR 1 where
// the picture is enlarged, sharpness is SHARPNESS's 0..100. Whether fsr could
// be had: not with a swapchain in a format its shader does not write.
hw_output_set :: proc(fsr: bool, sharpness: int) -> bool {
	hw.sharpness = clamp(sharpness, 0, 100)
	hw.fsr_on = fsr && (!hw.window || hw_fsr_format())
	return hw.fsr_on == fsr
}

@(private)
hw_fsr_format :: proc() -> bool {
	return core.vkc.swap_fmt == .R8G8B8A8_UNORM || core.vkc.swap_fmt == .B8G8R8A8_UNORM
}

// Scaled output to swapchain image img, 4:3 (16:9 with ASPECT) and centred,
// and the overlay over it.
@(private)
hw_present_record :: proc(s: ^Slot, img: u32) {
	cmd, dst := s.cmd, core.vkc.swap_imgs[img]
	sw, sh := u32(s.scan_w), u32(s.scan_h)
	image_barrier(cmd, dst, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
	black: vk.ClearColorValue
	rng := vk.ImageSubresourceRange{aspectMask = {.COLOR}, levelCount = 1, layerCount = 1}
	vk.CmdClearColorImage(cmd, dst, .TRANSFER_DST_OPTIMAL, &black, 1, &rng)
	// The copy or blit below writes over part of the clear: order the two.
	image_barrier(cmd, dst, .TRANSFER_DST_OPTIMAL, .TRANSFER_DST_OPTIMAL)
	W, H := i32(core.vkc.swap_ext.width), i32(core.vkc.swap_ext.height)
	dw, dh := W, H
	ax, ay: i32 = 4, 3
	if hw.wide {ax, ay = 16, 9}
	if W * ay > H * ax {dw = H * ax / ay} else {dh = W * ay / ax}
	ox, oy := (W - dw) / 2, (H - dh) / 2
	output = {{int(sw), int(sh)}, {int(dw), int(dh)}, hw.fsr_on && sw <= u32(dw) && sh <= u32(dh)}
	if sw == 0 || sh == 0 { // held before the first picture
	} else if output.fsr {
		hw_fsr_record(s, dst, ox, oy, dw, dh)
	} else {
		image_barrier(cmd, hw.out_img, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
		region := vk.BufferImageCopy {
			imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			imageExtent      = {sw, sh, 1},
		}
		vk.CmdCopyBufferToImage(cmd, s.pres_on ? hw.pres.buf : s.scan.buf, hw.out_img, .TRANSFER_DST_OPTIMAL, 1, &region)
		image_barrier(cmd, hw.out_img, .TRANSFER_DST_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
		blit := vk.ImageBlit {
			srcSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			srcOffsets     = {{0, 0, 0}, {i32(sw), i32(sh), 1}},
			dstSubresource = {aspectMask = {.COLOR}, layerCount = 1},
			dstOffsets     = {{ox, oy, 0}, {ox + dw, oy + dh, 1}},
		}
		vk.CmdBlitImage(cmd, hw.out_img, .TRANSFER_SRC_OPTIMAL, dst, .TRANSFER_DST_OPTIMAL, 1, &blit, .LINEAR)
	}
	if overlay_on() {
		hw_overlay_swap(s, img)
		image_barrier(cmd, dst, .COLOR_ATTACHMENT_OPTIMAL, .PRESENT_SRC_KHR)
	} else {
		image_barrier(cmd, dst, .TRANSFER_DST_OPTIMAL, .PRESENT_SRC_KHR)
	}
}

// The last frame's output, RGBA8888 at the output scale. Scanout stays in
// device-local memory for presentation and is copied to the host only here.
hw_screen :: proc() -> (px: []u32, w, h: int) {
	// An overflow since the frame may have moved recording into the shown
	// slot, whose fence then waits on work not yet submitted.
	if hw.shown == hw.cur {hw_overflow()}
	s := &hw.slots[hw.shown]
	gts_wait(&s.fence, &gpu_census.screen_ns)
	if hw.read.buf == 0 {
		hw.read = core.vk_buf_create(s.scan.size, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT, .HOST_CACHED})
		hw.read_cmd, hw.read_fence = core.vk_cmd_create()
	}
	core.vk_begin(hw.read_cmd, hw.read_fence)
	core.vk_barrier(hw.read_cmd)
	r := vk.BufferCopy{0, 0, vk.DeviceSize(s.scan_w * s.scan_h * 4)}
	vk.CmdCopyBuffer(hw.read_cmd, s.scan.buf, hw.read.buf, 1, &r)
	core.vk_submit(hw.read_cmd, hw.read_fence, 0, 0)
	vk.WaitForFences(core.vkc.device, 1, &hw.read_fence, true, max(u64))
	return ([^]u32)(hw.read.ptr)[:s.scan_w * s.scan_h], s.scan_w, s.scan_h
}

// ---------------------------------------------------------- save states

// GPU copies of local memory and the CLUT, by snapshot id.
@(private)
hw_snaps: map[int]core.Vk_Buf

// Copy local memory and the CLUT at this point of the command stream.
hw_snap_save :: proc(id: int) {
	b, ok := hw_snaps[id]
	if !ok {
		b = core.vk_buf_create(hw.vram.size + CLUT_SIZE, {.TRANSFER_SRC, .TRANSFER_DST}, {.DEVICE_LOCAL})
		hw_snaps[id] = b
	}
	if census_on {census_wb(.Save, {0, PAGES})}
	hw_snap_copy(b, true)
}

hw_snap_load :: proc(id: int) {
	b, ok := hw_snaps[id]
	assert(ok, "GS snapshot missing")
	hw_snap_copy(b, false)
}

@(private)
hw_snap_copy :: proc(b: core.Vk_Buf, save: bool) {
	hw_flush_upload()
	// A save takes clut_cur with the hits in it; a restore replaces them.
	if save && hw.clut_npend != 0 {hw_clut_dispatch(0, 0, 0, 0, 0, false, 0, 0, false)}
	hw.clut_pend, hw.clut_npend = {}, 0
	hw_split()
	cmd := hw.slots[hw.cur].cmd
	hw_barrier(cmd)
	vsize, csize := vk.DeviceSize(hw.vram.size), vk.DeviceSize(CLUT_SIZE)
	half := vk.DeviceSize(hw.clut_half) * csize // hw_split above ran the queued loads
	if save {
		r := [2]vk.BufferCopy{{0, 0, vsize}, {half, vsize, csize}}
		vk.CmdCopyBuffer(cmd, hw.vram.buf, b.buf, 1, &r[0])
		vk.CmdCopyBuffer(cmd, hw.clut_cur.buf, b.buf, 1, &r[1])
	} else {
		r := [2]vk.BufferCopy{{0, 0, vsize}, {vsize, half, csize}}
		vk.CmdCopyBuffer(cmd, b.buf, hw.vram.buf, 1, &r[0])
		vk.CmdCopyBuffer(cmd, b.buf, hw.clut_cur.buf, 1, &r[1])
	}
	hw.barrier_due, hw.op_due = true, false
	hw.clut_ok = false // the slot's ring copy is of the CLUT before
	if !save {
		pages_write({0, PAGES})
		hw.tf_held = {}
	}
}

// Host copy of local memory's first sample layer and the CLUT, for state
// files.
@(private)
hw_state_buf: core.Vk_Buf

@(private)
hw_state_staging :: proc() -> core.Vk_Buf {
	if hw_state_buf.size == 0 {
		hw_state_buf = core.vk_buf_create(VRAM_WORDS * 4 + CLUT_SIZE, {.TRANSFER_SRC, .TRANSFER_DST},
			{.HOST_VISIBLE, .HOST_COHERENT, .HOST_CACHED})
	}
	return hw_state_buf
}

// A state file's save (core/state_file.odin): append local memory's first
// sample layer and the CLUT, read back at this point of the command stream.
hw_state_put :: proc(d: ^[dynamic]u8) {
	if census_on {census_wb(.Save, {0, PAGES})}
	b := hw_state_staging()
	hw_flush_upload()
	// As a snapshot save: clut_cur with the hits in it.
	if hw.clut_npend != 0 {hw_clut_dispatch(0, 0, 0, 0, 0, false, 0, 0, false)}
	hw.clut_pend, hw.clut_npend = {}, 0
	hw_close_pass()
	s := &hw.slots[hw.cur]
	hw_barrier(s.cmd)
	vsize, csize := vk.DeviceSize(VRAM_WORDS * 4), vk.DeviceSize(CLUT_SIZE)
	r := [2]vk.BufferCopy{{0, 0, vsize}, {vk.DeviceSize(hw.clut_half) * csize, vsize, csize}}
	vk.CmdCopyBuffer(s.cmd, hw.vram.buf, b.buf, 1, &r[0])
	vk.CmdCopyBuffer(s.cmd, hw.clut_cur.buf, b.buf, 1, &r[1])
	hw_submit(0, 0)
	vk.WaitForFences(core.vkc.device, 1, &s.fence, true, max(u64))
	append(d, ..b.ptr[:vsize + csize])
	hw_begin_slot()
	hw.clut_ok = false
}

// A state file's load: what hw_state_put appended, from pos. The first
// layer goes to every sample layer, so upscaled detail (scale > 1) is lost
// until the game draws it again.
hw_state_get :: proc(d: []u8, pos: ^int) {
	vsize, csize := VRAM_WORDS * 4, CLUT_SIZE
	assert(len(d) - pos^ >= vsize + csize, "GS state missing from the state file")
	b := hw_state_staging()
	copy(b.ptr[:vsize + csize], d[pos^:][:vsize + csize])
	pos^ += vsize + csize
	hw_flush_upload()
	hw.clut_pend, hw.clut_npend = {}, 0
	hw_split()
	cmd := hw.slots[hw.cur].cmd
	hw_barrier(cmd)
	for l in 0 ..< vk.DeviceSize(hw.scale * hw.scale) {
		r := vk.BufferCopy{0, l * vk.DeviceSize(vsize), vk.DeviceSize(vsize)}
		vk.CmdCopyBuffer(cmd, b.buf, hw.vram.buf, 1, &r)
	}
	r := vk.BufferCopy{vk.DeviceSize(vsize), vk.DeviceSize(hw.clut_half * CLUT_SIZE), vk.DeviceSize(csize)}
	vk.CmdCopyBuffer(cmd, b.buf, hw.clut_cur.buf, 1, &r)
	hw.barrier_due, hw.op_due = true, false
	hw.clut_ok = false
	pages_write({0, PAGES})
	hw.tf_held = {}
}
