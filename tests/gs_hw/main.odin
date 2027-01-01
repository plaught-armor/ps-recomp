// The GPU GS against the software GS, bit for bit on all of local memory,
// for draws that sample the buffers they write: per case a picture
// uploaded, then sprites over it, each pixel sampling a texel the same
// sprite writes later in the software GS's order. Each case runs twice in
// a row in software and twice on the GPU, every GPU case against its
// software twin, so a race between a primitive's samples and its own
// writes shows as a mismatch. Each resolution scale runs in a child of its
// own (the GPU GS starts once a process). Two cases instead upload over a
// decoded texture between two samples of it, for the pages a transfer
// writes, one of them a single page; one draws two sprites per state, the
// second sampling what the first wrote; one samples a texture apart from
// its frame and then writes over the texture with another draw in the same
// pass; two draw over a texture and then sample it with another state, one
// read from local memory and one decoded (earlier draw below is the same
// for a texture on its frame, read from a copy). Two upload between the
// draws of one pass, which the GPU GS runs ahead of the pass's queued draws
// when none of them touches its pages: over a texture a queued draw
// samples (it must wait), beside a queued draw then over its frame (the
// first goes ahead, the second must wait), and over a depth buffer a queued
// draw tests and does not write (it must wait). The clut cases repeat a CLUT load, CSM1 and CT16 CSM2, with
// nothing, an upload, a draw, a depth-only draw,
// or a partial load of another key between (the GPU GS skips a repeat
// whose source pages nobody wrote), and draw with no load after a save
// state is loaded back and in the next frame. The clut hit cases reload an
// older key (the GPU GS reuses its copy, a hit): a PSMT8 draw, a draw
// reading past the hit's entries, a hit then a save state, a hit then a
// ring overflow, hits over each other replayed in order, a hit whose source
// is written before a draw reading past it, a hit wrapping past entry 511,
// 17 hits in a row (one more than a dispatch replays), and a TEX0_2 hit
// before a context 1 draw. The clut pass cases keep loads in one render
// pass, which the GPU GS runs ahead of the pass's draws: loads of new keys
// each drawn, loads with no draw between that build on each other (CSM2,
// PSMT4 at 16..31 and 32..47), a load whose source a draw of the pass wrote,
// and loads queued and hits pending at a snapshot save, a state file save
// and a frame's end. The clut run cases keep loads in one run, whose tables
// the GPU GS resolves on the host: a hit on a copy made in the run, loads
// over one another across entry 511, CSM2 loads among CSM1 ones, a hit on a
// copy made before the run, and a run of more copies than it resolves (the
// serial walk). One case checks that a state's own frame and
// depth writes outdate its texture lookup only when they meet the
// texture's pages. Five check which pages the GPU GS copies for a texture
// sharing pages with the frame: one draws a sprite then samples what it
// wrote (the copy must take it), and so does one on a CT32 texture that
// repeats, which the GPU GS could decode but copies instead (only the
// pages written since, where a decode takes every layer of the texture
// again before each primitive), one samples pages no primitive writes
// (copied once, never again), and two read level 1 of a mipmapped texture,
// on the frame (copied) and on pages apart from it with level 0 beyond the
// frame (no copy: the frame lies between the levels, on no page of either).
// Three more read the top byte of a buffer drawn since its last copy, as
// PSMT4HL or PSMT4HH: of a PSMZ24 depth buffer and of a frame under an
// FBMSK of the top byte (no copy: the draws keep the bits read), and of a
// PSMCT32 frame (copied). One reads the frame's pages as a PSMT8 copy
// filtered bilinear, through a CLUT at CSA 1 (four taps, four CLUT reads),
// compared at scale 1 only. Three more sample frame blocks with a sprite:
// blocks apart from those it writes on the same page (read in place, no
// copy), blocks it writes (copied), and blocks apart that a later sprite of
// the pass writes (read in place, and the pass split before that sprite).
// One draws sprites inside one page, then one a block past them onto the
// next page, and samples that page (copied again each pass).
// One reads a PSMCT32 frame as PSMT8 a column (a quarter of a block's rows)
// at a time, as a channel shuffle does: per pass a fill of one column of a
// row of blocks, a read of it and the column before into the next column,
// and a read of the last column, which no sprite of the pass writes
// (copied once a pass, for the first read).
// One draws triangle strips on the frame, each pixel sampling its own
// position, which the GPU GS reads in place with no copy; it is drawn
// again through the copies and every layer compared (own_vs_snap); two
// more read the frame's alpha bits as PSMT4HH and PSMT8H CLUT indices.
// Four more draw that frame in region clamp or repeat: read in place when
// the clamp region holds every vertex's texel, from the copies when the
// clamp moves one, Q differs between vertices or the region repeats.
// Six more bound own_pixel by the pixels a primitive covers, not its
// vertices: sprites whose last corner lies past the region but whose last
// pixel does not (in place) or does (copied), strips cut by a scissor to the
// region (in place), strips reaching past the texture (copied), strips
// the scissor leaves empty (in place: they draw nothing), and sprites
// whose left and top edges lie half a pixel into the region's first pixel
// (copied: at scale > 1 a sample point there lies in pixel 0).
// Five draw depth-tested sprites, which the GPU GS tests before the
// interlock too (ZPRE) only while no depth word can have gone down since
// the last barrier: ALWAYS sprites lowering the depth between GEQUAL ones,
// a frame drawn over the depth pages between them, PSMZ24 and PSMZ16 on the
// same pages, PSMZ32 raising words whose low 24 bits a PSMZ24 test reads,
// and GEQUAL and GREATER sprites alone (tested before the interlock), each
// with the count of primitives drawn so checked. One stacks 64 alpha-blended
// sprites in one pass, each blending onto the one before: a frame read inside
// the interlock that skips the coherent load keeps a stale colour. Another
// stacks them on a PSMCT16 frame, each a pixel right of the one before, so
// the two pixels sharing a word differ at each sprite's left edge: a
// pixel's store must leave its neighbour's half as it stands. One draws a
// PSMZ16 frame over its own PSMZ16 depth buffer, depth written: the frame
// store lands on the bits the depth store just set. One draws sprites and
// a triangle under each SCANMSK value, the rest of the context the same:
// 2 and 3 leave the even and the odd rows as they stand.
// Ten draw flat triangle strips over one another, each adding its colour
// to the frame, which the GPU GS draws with no interlock when the order of
// the adds cannot show: wrapping, the same strips last first (every
// sample layer must match the first order's), clamped at 255, alpha
// written alike by every strip or by two values in turn, and a depth test
// of pages apart from the frame. Four must keep the interlock: alpha
// written by Gouraud strips, a PSMCT16 frame, dither on, and a depth test
// of the frame's own pages. A count of the primitives drawn without it
// checks each. Five read a page after a draw to it under the TEXFLUSH hold,
// which the software GS does not model (every other check runs with the
// hold off, a test hook): a box under 64x64 texels sees the page as its
// first read copied it, unless a TEXFLUSH comes between, or that first
// read went in place; a larger box sees the page as it stands (tf_hold).
// Needs a Vulkan device: without one
// it says so on stderr and exits 0, which is a skip, not a pass.
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "ps:ps2/gs"
import "ps:tests/capture"
import mem "ps:ps2/mem"

@(private = "file")
failed := 0

@(private = "file")
fail :: proc(msg: string, args: ..any) {
	fmt.eprintfln(msg, ..args)
	failed += 1
}

@(private = "file")
W, H :: 256, 224 // each sprite, from (0, 0)

@(private = "file")
PASSES :: 32

@(private = "file")
ROUNDS :: 2

// The software GS draws a sprite's rows top down, so a pixel sampling a
// texel the sprite writes on a later row reads it as it stood before the
// sprite, which is what the GPU's copy of it gives. Every case samples so:
// a texel written on an earlier row would read new in software and old on
// the GPU, a difference that is no race and that this compare must not see.
// The UVs are half a texel in, so each pixel samples a texel's centre: on a
// texel's edge the GPU's interpolation lands either side of it.
@(private = "file")
Case :: struct {
	name: string,
	draw: proc(),
}

@(private = "file")
CASES := [?]Case {
	{"ct32", ct32},
	{"t8 clut", t8_clut},
	{"t8 bilinear csa", t8_bilinear_csa},
	{"region repeat", region_repeat},
	{"z as texture", z_texture},
	{"top pages", top_pages},
	{"past width", past_width},
	{"t8 odd width", t8_odd_width},
	{"one page", one_page},
	{"halves", halves},
	{"read then write", read_then_write},
	{"raw local", raw_local},
	{"raw decoded", raw_decoded},
	{"upload read", upload_read},
	{"upload apart", upload_apart},
	{"upload z read", upload_z_read},
	{"zpre always", zpre_always},
	{"zpre frame", zpre_frame},
	{"zpre frame read", zpre_frame_read},
	{"zpre z16", zpre_z16},
	{"zpre z32", zpre_z32},
	{"zpre rising", zpre_rising},
	{"zpre never", zpre_never},
	{"earlier draw", earlier_draw},
	{"earlier draw repeat", earlier_repeat},
	{"untouched", untouched},
	{"mip on frame", mip_frame},
	{"mip apart", mip_apart},
	{"mask z24", mask_z24},
	{"mask ct32", mask_ct32},
	{"mask fbmsk", mask_fbmsk},
	{"box far", box_far},
	{"box far lod 0", box_far_lod0},
	{"box far lod 1", box_far_lod1},
	{"box region repeat lod 1", box_region_rep_lod1},
	{"box blocks", box_blocks},
	{"box blocks near", box_blocks_near},
	{"box blocks page", box_blocks_page},
	{"box blocks self", box_blocks_self},
	{"box blocks split", box_blocks_split},
	{"box blocks held", box_blocks_held},
	{"box blocks again", box_blocks_again},
	{"box page edge", box_page_edge},
	{"shuffle columns", shuffle_cols},
	{"shuffle region", shuffle_region},
	{"snap hoist blocks", snap_hoist_blocks},
	{"snap hoist upload", snap_hoist_upload},
	{"lazy op", lazy_op},
	{"box bilinear", box_bilinear},
	{"box repeat", box_repeat},
	{"box region", box_region},
	{"box region repeat", box_region_rep},
	{"box region fix", box_region_fix},
	{"box region low", box_region_low},
	{"blend stack", blend_stack},
	{"blend stack 16", blend_stack16},
	{"zfb same bits", zfb_same_bits},
	{"add wrap", add_wrap},
	{"add wrap reversed", add_wrap_rev},
	{"add clamp", add_clamp},
	{"add alpha", add_alpha},
	{"add alpha mixed", add_alpha_mixed},
	{"add z", add_z},
	{"add gouraud", add_gouraud},
	{"add 16", add_16},
	{"add dither", add_dither},
	{"add z on frame", add_z_frame},
	{"scanmsk", scanmsk},
	{"own pixel", own_pixel},
	{"own pixel t4hh", own_t4hh},
	{"own pixel t8h", own_t8h},
	{"own pixel region", own_region},
	{"own pixel region out", own_region_out},
	{"own pixel region repeat", own_region_rep},
	{"own pixel sprite edge", own_sprite_edge},
	// not own_sprite_over: its pixel 199 reads texel 198, which the same
	// sprite wrote first in the software GS's order but not in its copy
	// (own_copied checks it)
	{"own pixel scissor", own_scissor},
	{"own pixel texture out", own_tex_out},
	{"own pixel cut", own_cut},
	{"own pixel sprite half", own_sprite_half},
	// not own_region_q: drawn from copies it ends one word apart from the
	// software GS, at a2d6aba too (perspective Q, own_copied checks it)
	{"clut repeat", clut_repeat},
	{"clut drawn", clut_drawn},
	{"clut in frame", clut_in_frame},
	{"clut partial", clut_partial},
	{"clut csm2", clut_csm2},
	{"clut z", clut_z},
	{"clut snap", clut_snap},
	{"clut frame", clut_frame},
	{"clut hit", clut_hit},
	{"clut hit window", clut_hit_window},
	{"clut hit snap", clut_hit_snap},
	{"clut hit overflow", clut_hit_overflow},
	{"clut hit order", clut_hit_order},
	{"clut hit src", clut_hit_src},
	{"clut hit save", clut_hit_save},
	{"clut hit wrap", clut_hit_wrap},
	{"clut hit full", clut_hit_full},
	{"clut hit ctx2", clut_hit_ctx2},
	{"clut same tex0", clut_same_tex0},
	{"clut same tex0 ref", clut_same_tex0_ref},
	{"clut pass", clut_pass},
	{"clut chain", clut_chain},
	{"clut pass drawn", clut_pass_drawn},
	{"clut pass snap", clut_pass_snap},
	{"clut pass state", clut_pass_state},
	{"clut pass frame", clut_pass_frame},
	{"clut run pend", clut_run_pend},
	{"clut run overlap", clut_run_overlap},
	{"clut run csm2", clut_run_csm2},
	{"clut run prior", clut_run_prior},
	{"clut run cap", clut_run_cap},
	{"clut run list", clut_run_list},
	{"fill strips", fill_strips},
	{"fill fallbacks", fill_fallbacks},
	{"mid stream", mid_stream},
}

// Local memory after each case of each software round.
@(private = "file")
want: [ROUNDS][len(CASES)][]u32

// The bytes mid_stream read back, and those of each software round.
@(private = "file")
mid_rb: []u8

@(private = "file")
mid_want: [ROUNDS][]u8

// With the GS back end on its own thread (the gst children), the test reads
// back-end state only after the ring drains, as the emulator does at a
// vblank, a snapshot or a readback.
@(private = "file")
sync :: proc() {gs.gst_join(.Probe)}

// A picture of w x h pixels at block bp, PSMCT32, PSMCT16 or PSMT8 (psm),
// every pixel a different colour, alpha kept; another salt, another picture.
@(private = "file")
picture :: proc(bp, bw, w, h: u64, psm: u64 = 0, salt: u32 = 0) {
	words := w * h
	if psm == PSMT8 {words /= 4} else if psm == PSMCT16 {words /= 2}
	px := make([]u32, words, context.temp_allocator)
	seed: u32 = 0x9e3779b9 ~ u32(bp) ~ salt << 16
	for &v in px {
		seed ~= seed << 13
		seed ~= seed >> 17
		seed ~= seed << 5
		v = seed
	}
	gs.gs_write(0x50, bp << 32 | bw << 48 | psm << 56) // BITBLTBUF
	gs.gs_write(0x51, 0) // TRXPOS
	gs.gs_write(0x52, w | h << 32) // TRXREG
	gs.gs_write(0x53, 0) // TRXDIR: host to local
	gs.gs_image(slice.to_bytes(px))
}

// A local-to-host readback between draws, then a snapshot saved between
// draws and loaded back: the readback holds every draw before it and none
// after, on the GS's thread or off it.
@(private = "file")
mid_stream :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 10, 9))
	sprites(8, 1 << 4 + 8, 16)
	gs.gs_write(0x50, 4 << 16) // BITBLTBUF: source block 0, width 4, PSMCT32
	gs.gs_write(0x51, 0) // TRXPOS
	gs.gs_write(0x52, W | 16 << 32) // TRXREG: W x 16
	gs.gs_write(0x53, 1) // TRXDIR: local to host
	mid_rb = make([]u8, W * 16 * 4)
	gs.readback(mid_rb)
	sprites(24, 2 << 4 + 8, 16)
	snap_save()
	sprites(40, 3 << 4 + 8, 16)
	snap_load()
	sprites(56, 4 << 4 + 8, 16)
}

// Context 1's registers for a case: DECAL, point sampled, UV.
@(private = "file")
setup :: proc(frame, zbuf, test, clamp, tex0: u64) {
	gs.gs_write(0x4c, frame) // FRAME_1
	gs.gs_write(0x4e, zbuf) // ZBUF_1
	gs.gs_write(0x47, test) // TEST_1
	gs.gs_write(0x40, (W - 1) << 16 | (H - 1) << 48) // SCISSOR_1
	gs.gs_write(0x18, 0) // XYOFFSET_1
	gs.gs_write(0x1a, 1) // PRMODECONT
	gs.gs_write(0x14, 0) // TEX1_1: nearest
	gs.gs_write(0x08, clamp) // CLAMP_1
	gs.gs_write(0x06, tex0) // TEX0_1
}

// PASSES sprites, (0, 0) to (W, H), texel (x, y) of the frame from texel
// (u0 + x, v0 + dv * y) (1/16 texel units, per pixel row for dv), at z
// 1, 2, ...
@(private = "file")
sprites :: proc(u0, v0, dv: u64) {
	for p in 1 ..= u64(PASSES) {
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, u0 | v0 << 16) // UV
		gs.gs_write(0x05, p << 32) // XYZ2 (0, 0)
		gs.gs_write(0x03, u0 + W << 4 | (v0 + dv * H) << 16)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | p << 32) // XYZ2 (W, H)
	}
}

// TEX0's fields for a PSMCT32 texture: TBW, log2 width and height, TCC, DECAL.
@(private = "file")
tex0 :: proc(tbp, tbw, tw, th: u64) -> u64 {
	return tbp | tbw << 14 | tw << 26 | th << 30 | 1 << 34 | 1 << 35
}

@(private = "file")
ZMSK :: 1 << 32

@(private = "file")
PSMCT16 :: 0x02
@(private = "file")
PSMT8 :: 0x13
@(private = "file")
PSMZ32 :: 0x30
@(private = "file")
PSMT4 :: 0x14

@(private = "file")
Span_Case :: struct {
	name:           string,
	psm, bp, bw:    u32,
	x1, y1:         u32,
	want:           [2]u32,
}

@(private = "file")
SPAN_CASES := [?]Span_Case {
	{"tiny T4 at end", PSMT4, 0x3fff, 2, 7, 7, {511, 1}},
	{"crossing T4 at end", PSMT4, 0x3fff, 2, 32, 16, {511, 2}},
	{"unaligned T4 page", PSMT4, 1, 2, 127, 127, {0, 2}},
	{"tiny T8 at end", PSMT8, 0x3fff, 2, 15, 15, {511, 1}},
	{"tiny CT32 at end", 0, 0x3fff, 1, 7, 7, {511, 1}},
	{"crossing CT32 at end", 0, 0x3fff, 1, 8, 7, {511, 2}},
	{"CT32 past width", 0, 0, 1, 127, 31, {0, 2}},
}

@(private = "file")
span_page :: proc(psm, bp, bw, x, y: u32) -> u32 {
	switch psm {
	case 0: return gs.addr32(psm, bp, bw, x, y) >> 11
	case PSMT8: return gs.addr8(bp, bw, x, y) >> 13
	case PSMT4: return gs.addr4(bp, bw, x, y) >> 14
	}
	return 0
}

@(private = "file")
span_tests :: proc() {
	for c in SPAN_CASES {
		got := gs.probe_hw_tex_span(c.psm, c.bp, c.bw, c.x1, c.y1)
		if got != c.want {
			fail("FAIL gs_hw %s span: got %v, want %v", c.name, got, c.want)
			continue
		}
		for y in 0 ..= c.y1 {
			for x in 0 ..= c.x1 {
				p := span_page(c.psm, c.bp, c.bw, x, y)
				if (p + 512 - got[0]) % 512 >= got[1] {
					fail("FAIL gs_hw %s span %v misses page %d at %d,%d", c.name, got, p, x, y)
					break
				}
			}
		}
	}
}

// The frame as a 1024 x 512 texture, each pixel from the one below, read
// from a copy of its pages (at scales 1 and 2 decodable, at scale 3 too big
// to decode: 512K words a layer).
@(private = "file")
ct32 :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 10, 9))
	sprites(8, 1 << 4 + 8, 16)
}

// The frame's pages as a PSMT8 texture through a CT32 CLUT. 512 texels
// wide, its pages lie in rows of four like the frame's, and the 8-pixel
// block row of texel row v is frame row 8 * (v / 16) up: sampling row
// 2y + 16 reads below pixel row y, rows the sprite writes later.
@(private = "file")
t8_clut :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16)
	PSMT8 :: 0x13
	setup(4 << 16, 0x100 | ZMSK, 0, 0, 8 << 14 | PSMT8 << 20 | 9 << 26 | 9 << 30 | 1 << 34 | 1 << 35 | CBP << 37 | 1 << 61)
	sprites(8, 16 << 4 + 8, 32)
}

// t8_clut filtered: bilinear magnify, CSA 1 (the CLUT from entry 16), each
// pixel a quarter texel off its texel's centre on both axes, so every sample
// blends four texels of the frame copy through four CLUT reads.
@(private = "file")
t8_bilinear_csa :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 32)
	PSMT8 :: 0x13
	setup(4 << 16, 0x100 | ZMSK, 0, 0, 8 << 14 | PSMT8 << 20 | 9 << 26 | 9 << 30 | 1 << 34 | 1 << 35 | CBP << 37 | 1 << 56 | 1 << 61)
	gs.gs_write(0x14, 1 << 5) // TEX1_1: MMAG bilinear
	sprites(12, 16 << 4 + 12, 32)
}

// The frame as a 64 x 64 texture in region repeat, MINU = MINV = 255 the
// mask: texels past its 64 rows and columns, each pixel from the one below.
@(private = "file")
region_repeat :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 3 | 3 << 2 | 0xff << 4 | 0xff << 24, tex0(0, 4, 6, 6))
	sprites(8, 1 << 4 + 8, 16)
}

// The depth buffer (PSMZ32, page 64, written by every sprite at z = its
// pass) as a CT32 texture, drawn to a frame on other pages. A Z32 page
// lays its blocks out other than a CT32 page (halves of its rows and
// columns swapped), so a texel's depth pixel can lie anywhere in its page:
// each pixel samples texel row y + 32, in the page row below. Region clamp, which
// here clamps as CLAMP does, keeps the texture undecoded.
@(private = "file")
z_texture :: proc() {
	ZBP :: 64
	picture(ZBP * 32, 4, W, 256)
	ZTE_ALWAYS :: 1 << 16 | 1 << 17
	setup(128 | 4 << 16, ZBP, ZTE_ALWAYS, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(ZBP * 32, 4, 8, 8))
	sprites(8, 32 << 4 + 8, 16)
}

// The frame and texture on pages 504 up, which wrap past the last page to
// page 0, each pixel from the one below; region clamp, undecoded.
@(private = "file")
top_pages :: proc() {
	FBP :: 504
	picture(FBP * 32, 4, W, 256)
	setup(FBP | 4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(FBP * 32, 4, 8, 8))
	sprites(8, 1 << 4 + 8, 16)
}

// The frame as a texture sampled past its buffer's width, TBW 4 (256
// texels): texel (x + 512, v) lies in page (v / 32 + 2) * 4 + x / 64, frame
// pixel (x, v + 64). Each pixel samples v = y + 1, frame row y + 65, up to
// row 288 (page 36): the pages past row 255 (page 32) are in the copy only
// through the span's term for texels past the width. Region clamp, 512..767,
// undecoded.
@(private = "file")
past_width :: proc() {
	picture(0, 4, W, 320)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 512 << 4 | 767 << 14 | 255 << 34, tex0(0, 4, 10, 8))
	sprites(512 << 4 + 8, 1 << 4 + 8, 16)
}

// A decoded CT32 texture (128 x 64, page 160 up, repeat), then PSMT8 rows
// uploaded over it at DBW 3, then the texture sampled again. A PSMT8 row of
// pages starts DBW / 2 pages after the last but runs over two (192 texels),
// so the upload writes page 161, which the partial decode must take again.
@(private = "file")
t8_odd_width :: proc() {
	TBP :: 160 * 32
	picture(TBP, 2, 128, 64)
	setup(128 | 4 << 16, 0x100 | ZMSK, 0, 0, tex0(TBP, 2, 7, 6))
	sprites(8, 8, 16)
	picture(TBP, 3, 192, 64, PSMT8)
	sprites(8, 8, 16)
}

// A decoded CT32 texture (128 x 64, pages 170 to 173, repeat), then one
// page of it (171) uploaded again, then the texture sampled again: the
// partial decode must take that page and only it.
@(private = "file")
one_page :: proc() {
	TBP :: 170 * 32
	picture(TBP, 2, 128, 64)
	setup(128 | 4 << 16, 0x100 | ZMSK, 0, 0, tex0(TBP, 2, 7, 6))
	sprites(8, 8, 16)
	picture(171 * 32, 1, 64, 32)
	sprites(8, 8, 16)
}

// The frame as a 256 x 256 texture, region clamp, undecoded.
@(private = "file")
earlier_setup :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(0, 4, 8, 8))
}

// Rows 128..159 of the frame as a 256 x 32 texture, region clamp,
// undecoded: pages copy_rows never writes.
@(private = "file")
untouched_setup :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 31 << 34, tex0(16 * 32, 4, 8, 5))
}

// Pass p: an untextured sprite over frame rows 0..31 in a colour of its
// pass, then texture rows 0..31 copied to frame rows 64..95, two states.
@(private = "file")
copy_rows :: proc(p: u64) {rows_pass(p, 0x80000000 | p * 0x050709)}

// As copy_rows, the sprite's alpha 1 + p mod 15 in both nibbles (never the
// low nibble 0 of copy_rows' 0x80), so a read of the top byte sees each
// pass's sprite, not an older case's.
@(private = "file")
alpha_rows :: proc(p: u64) {rows_pass(p, (p % 15 + 1) * 0x11 << 24 | p * 0x050709)}

@(private = "file")
rows_pass :: proc(p, rgba: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	gs.gs_write(0x01, rgba)
	gs.gs_write(0x05, p << 32) // XYZ2 (0, 0)
	gs.gs_write(0x05, W << 4 | (32 << 4) << 16 | p << 32) // XYZ2 (W, 32)
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
	gs.gs_write(0x01, 0x80808080)
	gs.gs_write(0x03, 8 | 8 << 16) // UV
	gs.gs_write(0x05, (64 << 4) << 16 | p << 32) // XYZ2 (0, 64)
	gs.gs_write(0x03, W << 4 + 8 | (32 << 4 + 8) << 16)
	gs.gs_write(0x05, W << 4 | (96 << 4) << 16 | p << 32) // XYZ2 (W, 96)
}

// BLEND_SPRITES alpha-blended sprites over the same pixels in one pass, each
// blending onto what the one before wrote. Fragments of one pixel in
// successive sprites may run on different compute units: a frame read
// inside the interlock that hits a line one unit cached before another
// unit's write keeps an older colour.
@(private = "file")
BLEND_SPRITES :: 64

@(private = "file")
blend_stack :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, 0)
	gs.gs_write(0x42, 1 << 2 | 1 << 6) // ALPHA_1: (Cs - Cd) * As + Cd
	for p in 1 ..= u64(BLEND_SPRITES) {
		gs.gs_write(0x00, 6 | 1 << 6) // PRIM: SPRITE, ABE
		gs.gs_write(0x01, 0x40 << 24 | p * 0x050709 & 0xffffff)
		gs.gs_write(0x05, p << 32) // XYZ2 (0, 0)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | p << 32) // XYZ2 (W, H)
	}
	gs.gs_write(0x42, 0) // ALPHA_1 back to Cs for the cases after
}

// blend_stack on a PSMCT16 frame, each sprite starting a pixel right of the
// one before. Two neighbouring pixels share a word, and the sprites that
// cover the two differ at each sprite's left edge: a pixel's store must keep
// its neighbour's half as the earlier sprite left it, and change its own
// half by what it blends onto.
@(private = "file")
blend_stack16 :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16 | PSMCT16 << 24, 0x100 | ZMSK, 0, 0, 0)
	gs.gs_write(0x42, 1 << 2 | 1 << 6) // ALPHA_1: (Cs - Cd) * As + Cd
	for p in 1 ..= u64(BLEND_SPRITES) {
		gs.gs_write(0x00, 6 | 1 << 6) // PRIM: SPRITE, ABE
		gs.gs_write(0x01, 0x40 << 24 | p * 0x050709 & 0xffffff)
		gs.gs_write(0x05, (p << 4) | p << 32) // XYZ2 (p, 0)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | p << 32) // XYZ2 (W, H)
	}
	gs.gs_write(0x42, 0) // ALPHA_1 back to Cs for the cases after
}

// Draw i under SCANMSK 0, 2, 3, 1, then 2 again: a textured sprite over
// frame rows 48i..48i + 47 (mod 192), an untextured one over 16 of them,
// and a triangle across the bands. The contexts differ only in SCANMSK.
@(private = "file")
scanmsk :: proc() {
	TBP :: 160 * 32
	picture(0, 4, W, 256)
	picture(TBP, 4, W, 64, 0, 1)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(TBP, 4, 8, 6))
	for m, i in ([?]u64{0, 2, 3, 1, 2}) {
		gs.gs_write(0x22, m) // SCANMSK
		n := u64(i)
		y := n % 4 * 48
		tex_rows(y, 48, 8, 8, W << 4 + 8, 48 << 4 + 8, 1)
		fill_rows(y + 16, 16, box_rgba(n, 1), 1)
		gs.gs_write(0x00, 3) // PRIM: TRIANGLE
		gs.gs_write(0x01, box_rgba(n, 2))
		gs.gs_write(0x05, (n * 40) << 4 | 1 << 32)
		gs.gs_write(0x05, (n * 40 + 60) << 4 | (8 << 4) << 16 | 1 << 32)
		gs.gs_write(0x05, (n * 40 + 20) << 4 | (200 << 4) << 16 | 1 << 32)
	}
	gs.gs_write(0x22, 0)
}

// A PSMZ16 frame on the PSMZ16 depth buffer's pages, depth written: each
// pixel's depth and frame bits are the same half word, the depth stored
// first, so the frame's store must set its bits over the depth just
// written, not flip them from the frame bits read before it. Overlapping
// sprites, each at its own depth and colour.
@(private = "file")
zfb_same_bits :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 404)
	setup(4 << 16 | 0x32 << 24, 2 << 24, ZTE_ALWAYS, 0, 0) // FRAME_1 PSMZ16, ZBUF_1 PSMZ16, both page 0
	for k in u64(0) ..< 8 {
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80 << 24 | (k + 1) * 0x0a1b2c & 0xffffff)
		z := 0x1357 + k * 0x2468
		gs.gs_write(0x05, (8 * k) << 4 | ((4 * k) << 4) << 16 | z << 32) // XYZ2 (8k, 4k)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | z << 32) // XYZ2 (W, H)
	}
}

// The add cases draw ADD_STRIPS flat triangle strips over one another,
// each adding its colour to the frame (Cs * FIX / 128 + Cd, FIX 0x80), which
// the GPU GS draws with no interlock while the draw state passes
// Ctx.add_free (gs/draw.odin). Strip k reaches rows 7k to 7k + 100.
@(private = "file")
ADD_STRIPS :: 24

@(private = "file")
ADD_COLS :: 9 // vertex pairs a strip, 32 pixels apart

@(private = "file")
ADD_PRIMS :: ADD_STRIPS * (2 * ADD_COLS - 2)

// Strips in order, or last first (rev); alpha 0x80, or 0x40 on every
// other strip (mixed); IIP on with every vertex the same colour (iip).
@(private = "file")
add_strips :: proc(frame, zbuf, test: u64, rev := false, mixed := false, iip := false) {
	picture(0, 4, W, 256, salt = 501)
	setup(frame, zbuf, test, 0, 0)
	gs.gs_write(0x42, 2 << 2 | 2 << 4 | 1 << 6 | 0x80 << 32) // ALPHA_1: Cs * FIX / 128 + Cd
	for i in u64(0) ..< ADD_STRIPS {
		k := rev ? ADD_STRIPS - 1 - i : i
		a: u64 = mixed && k % 2 == 1 ? 0x40 : 0x80
		gs.gs_write(0x00, 4 | (iip ? 1 << 3 : 0) | 1 << 6) // PRIM: TRISTRIP, IIP, ABE
		gs.gs_write(0x01, a << 24 | (k + 1) * 0x1d3b57 & 0xffffff)
		top := 7 * k
		for j in u64(0) ..< ADD_COLS {
			x := 32 * j
			gs.gs_write(0x05, x << 4 | (top << 4) << 16 | 0x8000_0000 << 32)
			gs.gs_write(0x05, x << 4 | ((top + 100) << 4) << 16 | 0x8000_0000 << 32)
		}
	}
	gs.gs_write(0x42, 0) // ALPHA_1 back to Cs for the cases after
}

// FBMSK keeps alpha: COLCLAMP off, each channel wraps.
@(private = "file")
ADD_KEEP_A :: 4 << 16 | 0xff00_0000 << 32

@(private = "file")
add_wrap :: proc() {add_strips(ADD_KEEP_A, ZMSK, 0)}

@(private = "file")
add_wrap_rev :: proc() {add_strips(ADD_KEEP_A, ZMSK, 0, rev = true)}

// COLCLAMP on: the sums clamp at 255.
@(private = "file")
add_clamp :: proc() {
	gs.gs_write(0x46, 1) // COLCLAMP
	add_strips(ADD_KEEP_A, ZMSK, 0)
	gs.gs_write(0x46, 0)
}

// Alpha written, the same for every strip (one run), or two values (a new
// pass at each change).
@(private = "file")
add_alpha :: proc() {add_strips(4 << 16, ZMSK, 0)}

@(private = "file")
add_alpha_mixed :: proc() {add_strips(4 << 16, ZMSK, 0, mixed = true)}

// A GEQUAL test of a depth buffer apart from the frame, about half of its
// words below the strips' depth.
@(private = "file")
add_z :: proc() {
	picture(0x100 * 32, 4, W, H, PSMZ32, salt = 502)
	add_strips(ADD_KEEP_A, 0x100 | ZMSK, ZTE_GEQ)
}

// Fallbacks, drawn in order: alpha written by a Gouraud strip, a PSMCT16
// frame, dither on, and a GEQUAL test of depth on the frame's own pages.
@(private = "file")
add_gouraud :: proc() {add_strips(4 << 16, ZMSK, 0, iip = true)}

@(private = "file")
add_16 :: proc() {add_strips(4 << 16 | PSMCT16 << 24, ZMSK, 0)}

@(private = "file")
add_dither :: proc() {
	gs.gs_write(0x45, 1) // DTHE
	add_strips(ADD_KEEP_A, ZMSK, 0)
	gs.gs_write(0x45, 0)
}

@(private = "file")
add_z_frame :: proc() {add_strips(ADD_KEEP_A, ZMSK, ZTE_GEQ)}

// Every sample layer the GPU GS leaves after add_wrap and after
// add_wrap_rev, the same strips in the other order, must be the same bytes
// (layer 0 also matches software in the rounds; the others only each other).
@(private = "file")
add_orders :: proc(scale: u32) {
	layers :: proc(scale: u32, draw: proc()) -> []u32 {
		draw()
		out := make([]u32, int(scale * scale) * gs.VRAM_WORDS, context.temp_allocator)
		for i in 0 ..< int(scale * scale) {gs.probe_hw_layer(u32(i), out[i * gs.VRAM_WORDS:][:gs.VRAM_WORDS])}
		return out
	}
	if !slice.equal(layers(scale, add_wrap), layers(scale, add_wrap_rev)) {
		fail("FAIL gs_hw scale %d, add wrap: the GPU's layers differ in reverse order", scale)
	}
}

// An add case draws want primitives with no interlock.
@(private = "file")
add_count :: proc(scale: u32, name: string, draw: proc(), want: u64) {
	n0 := gs.probe_hw_add()
	draw()
	if n := gs.probe_hw_add() - n0; n != want {
		fail("FAIL gs_hw scale %d, %s: %d primitives drawn with no interlock, want %d", scale, name, n, want)
	}
}

// Each pass's copy must see the colour the sprite before it just wrote:
// a texture read straight from local memory, or from a copy that missed
// the sprite's pages, does not.
@(private = "file")
earlier_draw :: proc() {
	earlier_setup()
	for p in 1 ..= u64(PASSES) {copy_rows(p)}
}

// The frame as a 128 x 64 texture that repeats (TBW 4, so frame rows 0..63
// of columns 0..127), small enough to decode at every scale.
@(private = "file")
earlier_repeat_setup :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 7, 6))
}

// As earlier_draw, on earlier_repeat_setup's texture.
@(private = "file")
earlier_repeat :: proc() {
	earlier_repeat_setup()
	for p in 1 ..= u64(PASSES) {copy_rows(p)}
}

// The copies read pages nothing in the case writes after the upload.
@(private = "file")
untouched :: proc() {
	untouched_setup()
	for p in 1 ..= u64(PASSES) {copy_rows(p)}
}

// Level 0 a 512 x 512 picture at page 300 (never sampled), level 1 at
// block tbp1 (TBW 4), and the frame at page 100.
@(private = "file")
mip_setup :: proc(tbp1: u64) {
	picture(300 * 32, 8, 512, 512)
	picture(tbp1, 4, W, 256)
	if tbp1 != 100 * 32 {picture(100 * 32, 4, W, 256)}
	setup(100 | 4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 511 << 14 | 511 << 34, tex0(300 * 32, 8, 9, 9))
	gs.gs_write(0x34, tbp1 | 4 << 14) // MIPTBP1_1
	gs.gs_write(0x14, 1 | 1 << 2 | 2 << 6 | 16 << 32) // TEX1_1: LCM, MXL 1, nearest mipmap nearest, K 1.0
}

// Pass p: a sprite at LOD 1 (level 0 UVs twice the pixels'), each pixel
// sampling level 1 texel (x, y + 1).
@(private = "file")
mip_pass :: proc(p: u64) {
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
	gs.gs_write(0x01, 0x80808080)
	gs.gs_write(0x03, 1 << 4 | (3 << 4) << 16) // UV
	gs.gs_write(0x05, p << 32) // XYZ2 (0, 0)
	gs.gs_write(0x03, (1 + 2 * W) << 4 | ((3 + 2 * H) << 4) << 16)
	gs.gs_write(0x05, W << 4 | (H << 4) << 16 | p << 32) // XYZ2 (W, H)
}

// Level 1 is the frame: each pixel from the one below, region clamp,
// undecoded.
@(private = "file")
mip_frame :: proc() {
	mip_setup(100 * 32)
	for p in 1 ..= u64(PASSES) {mip_pass(p)}
}

// Level 1 at page 64, below the frame, level 0 above it.
@(private = "file")
mip_apart :: proc() {
	mip_setup(64 * 32)
	for p in 1 ..= u64(PASSES) {mip_pass(p)}
}

// The mask cases: pictures under the frame (page 0) and the depth buffer
// (page MASK_ZBP), a CLUT of 16 colours at page 300, and rows 0..31 of the
// frame or depth buffer as a PSMT4HL or PSMT4HH texture (CLD 1, MODULATE),
// read by alpha_rows.
@(private = "file")
MASK_ZBP :: 64

@(private = "file")
mask_setup :: proc(frame, zbuf, tbp, psm: u64) {
	CBP :: 9600 // page 300
	ZTE_ALWAYS :: 1 << 16 | 1 << 17
	picture(0, 4, W, 256)
	picture(MASK_ZBP * 32, 4, W, 256, 0, 3)
	picture(CBP, 1, 16, 16, 0, 7)
	setup(frame, zbuf, ZTE_ALWAYS, 2 | 2 << 2 | 255 << 14 | 31 << 34, tex0(tbp, 4, 8, 5) &~ (1 << 35) | psm << 20 | CBP << 37 | 1 << 61)
}

// A PSMZ24 depth buffer, its top byte read as PSMT4HL: the depth writes
// leave the bits read alone.
@(private = "file")
mask_z24_setup :: proc() {mask_setup(4 << 16, MASK_ZBP | 1 << 24, MASK_ZBP * 32, PSMT4HL)}

// The PSMCT32 frame's top byte read as PSMT4HL: the frame writes change
// the bits read.
@(private = "file")
mask_ct32_setup :: proc() {mask_setup(4 << 16, 0x100 | ZMSK, 0, PSMT4HL)}

// The frame's top byte, which FBMSK keeps, read as PSMT4HH.
@(private = "file")
mask_fbmsk_setup :: proc() {mask_setup(4 << 16 | 0xff000000 << 32, 0x100 | ZMSK, 0, PSMT4HH)}

@(private = "file")
mask_z24 :: proc() {
	mask_z24_setup()
	for p in 1 ..= u64(PASSES) {alpha_rows(p)}
}

@(private = "file")
mask_ct32 :: proc() {
	mask_ct32_setup()
	for p in 1 ..= u64(PASSES) {alpha_rows(p)}
}

@(private = "file")
mask_fbmsk :: proc() {
	mask_fbmsk_setup()
	for p in 1 ..= u64(PASSES) {alpha_rows(p)}
}

// The box cases: the frame (TBW 4) as a 256 x 256 texture, sprites that
// sample a small window of it, untextured sprites writing its pages
// between. The GPU GS copies only the pages a primitive's UV box reaches,
// one texel wider each way, under the texture's wrap: each case fails when
// one of those is left out.

// An untextured sprite over frame rows y..y + h - 1, the full width.
@(private = "file")
fill_rows :: proc(y, h, rgba, z: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	gs.gs_write(0x01, rgba)
	gs.gs_write(0x05, (y << 4) << 16 | z << 32)
	gs.gs_write(0x05, W << 4 | ((y + h) << 4) << 16 | z << 32)
}

// An untextured sprite from (x0, y0) to (x1, y1), whole pixels, at z 1.
@(private = "file")
fill_box :: proc(x0, y0, x1, y1, rgba: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	gs.gs_write(0x01, rgba)
	gs.gs_write(0x05, x0 << 4 | (y0 << 4) << 16 | 1 << 32)
	gs.gs_write(0x05, x1 << 4 | (y1 << 4) << 16 | 1 << 32)
}

@(private = "file")
scissor :: proc(x0, x1, y0, y1: u64) {gs.gs_write(0x40, x0 | x1 << 16 | y0 << 32 | y1 << 48)}

// TEST: alpha test NEVER writing the frame only (FB_ONLY), Z test ALWAYS.
@(private = "file")
FILL_TEST :: 1 | 1 << 12 | 1 << 16 | 1 << 17

// Constant sprites over whole pages (gs hw_fill), as sotc clears its
// buffers: a full-frame sprite drawn once per 64-pixel scissor strip, then
// a Gouraud one (a sprite's colour is its second vertex's) under FBA, then
// fills around pending draws: one meeting none of them, which runs ahead
// of the pass, with a draw after it reading its pages; one over pages a
// pending draw writes and one over pages a pending draw reads, which end
// the pass first. Then ATE off, ATST ALWAYS, and two pages of one row.
// FILL_STRIPS of them store their word; the draws compare to software.
@(private = "file")
FILL_STRIPS :: 10

@(private = "file")
fill_strips :: proc() {
	TBP :: 160 * 32
	picture(0, 4, W, 256)
	picture(64 * 32, 4, W, 256, 0, 3)
	picture(TBP, 4, W, 64, 0, 2)
	setup(4 << 16, 0x100 | ZMSK, FILL_TEST, 0, tex0(TBP, 4, 8, 6))
	for k in u64(0) ..< 4 {
		scissor(64 * k, 64 * k + 63, 0, 255)
		fill_box(0, 0, W, 256, box_rgba(k, 3))
	}
	scissor(0, W - 1, 0, 255)
	gs.gs_write(0x4a, 1) // FBA_1
	gs.gs_write(0x00, 6 | 1 << 3) // PRIM: SPRITE, IIP
	gs.gs_write(0x01, 0x10203040)
	gs.gs_write(0x05, (32 << 4) << 16 | 1 << 32)
	gs.gs_write(0x01, 0x01020304)
	gs.gs_write(0x05, W << 4 | (96 << 4) << 16 | 1 << 32)
	gs.gs_write(0x4a, 0)
	gs.gs_write(0x4c, 64 | 4 << 16) // FRAME_1: page 64
	tex_rows(0, 64, 8, 8, W << 4 + 8, 64 << 4 + 8, 1)
	gs.gs_write(0x4c, 4 << 16)
	fill_box(0, 128, W, 192, box_rgba(5, 3))
	gs.gs_write(0x4c, 64 | 4 << 16)
	gs.gs_write(0x06, tex0(0, 4, 8, 8)) // TEX0_1: the frame at page 0
	tex_rows(64, 64, 8, 128 << 4 + 8, W << 4 + 8, 192 << 4 + 8, 1)
	fill_box(0, 0, W, 64, box_rgba(6, 3))
	gs.gs_write(0x4c, 4 << 16)
	fill_box(0, 128, W, 192, box_rgba(7, 3))
	gs.gs_write(0x47, 1 << 16 | 1 << 17) // TEST_1: Z test ALWAYS
	fill_box(0, 192, W, 256, box_rgba(8, 3))
	gs.gs_write(0x47, 1 | 1 << 1 | 1 << 16 | 1 << 17) // TEST_1: ATST ALWAYS
	fill_box(0, 0, 128, 32, box_rgba(9, 3))
	gs.gs_write(0x47, 0)
	scissor(0, W - 1, 0, H - 1)
}

// Sprites over whole pages that must draw: each misses one rule of
// Ctx.fill_ok or of hw_fill (pages in part, scissor off a page, corners
// off whole pixels, a texture, blend, DATE, a Z write, a Z test that can
// fail, an alpha test that can pass or keeps RGB only, dither, SCANMSK,
// FBMSK, fog, PSMCT16). None stores a word.
@(private = "file")
fill_fallbacks :: proc() {
	TBP :: 160 * 32
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, FILL_TEST, 0, tex0(TBP, 4, 8, 6))
	scissor(0, W - 1, 0, 255)
	fill_box(0, 0, W, 48, box_rgba(0, 4))
	scissor(0, 62, 0, 255)
	fill_box(0, 0, W, 256, box_rgba(1, 4))
	scissor(0, W - 1, 0, 255)
	gs.gs_write(0x00, 6) // PRIM: SPRITE, x from 1/2
	gs.gs_write(0x01, box_rgba(2, 4))
	gs.gs_write(0x05, 8 | 1 << 32)
	gs.gs_write(0x05, W << 4 | (64 << 4) << 16 | 1 << 32)
	tex_rows(64, 64, 8, 8, W << 4 + 8, 64 << 4 + 8, 1)
	gs.gs_write(0x42, 1 << 2 | 1 << 6) // ALPHA_1: (Cs - Cd) * As + Cd
	gs.gs_write(0x00, 6 | 1 << 6) // PRIM: SPRITE, ABE
	gs.gs_write(0x01, box_rgba(3, 4) & 0xffffff | 0x40 << 24)
	gs.gs_write(0x05, (128 << 4) << 16 | 1 << 32)
	gs.gs_write(0x05, W << 4 | (192 << 4) << 16 | 1 << 32)
	gs.gs_write(0x42, 0)
	gs.gs_write(0x47, FILL_TEST | 1 << 14) // TEST_1: DATE
	fill_box(0, 192, W, 256, box_rgba(4, 4))
	gs.gs_write(0x4e, 0x100) // ZBUF_1: Z written
	gs.gs_write(0x47, 1 << 16 | 1 << 17) // TEST_1: Z test ALWAYS
	fill_box(0, 0, W, 64, box_rgba(5, 4))
	gs.gs_write(0x4e, 0x100 | ZMSK)
	gs.gs_write(0x47, 1 | 1 << 12 | 1 << 16 | 2 << 17) // TEST_1: ATST NEVER, Z GEQUAL
	fill_box(0, 64, W, 128, box_rgba(6, 4))
	gs.gs_write(0x47, 1 | 2 << 1 | 0x40 << 4 | 1 << 16 | 1 << 17) // TEST_1: ATST LESS 0x40, KEEP
	fill_box(0, 128, W, 192, box_rgba(7, 4))
	gs.gs_write(0x47, 1 | 3 << 12 | 1 << 16 | 1 << 17) // TEST_1: ATST NEVER, RGB_ONLY
	fill_box(0, 192, W, 256, box_rgba(8, 4))
	gs.gs_write(0x47, FILL_TEST)
	gs.gs_write(0x44, 0x7654_3210_fedc_ba98) // DIMX
	gs.gs_write(0x45, 1) // DTHE
	fill_box(0, 0, W, 64, box_rgba(9, 4))
	gs.gs_write(0x45, 0)
	gs.gs_write(0x22, 2) // SCANMSK: even rows
	fill_box(0, 64, W, 128, box_rgba(10, 4))
	gs.gs_write(0x22, 0)
	gs.gs_write(0x4c, 4 << 16 | 0xff << 32) // FRAME_1: FBMSK red
	fill_box(0, 128, W, 192, box_rgba(11, 4))
	gs.gs_write(0x4c, 4 << 16)
	gs.gs_write(0x3d, 0x204060) // FOGCOL
	gs.gs_write(0x00, 6 | 1 << 5) // PRIM: SPRITE, FGE
	gs.gs_write(0x01, box_rgba(12, 4))
	gs.gs_write(0x04, (192 << 4) << 16 | 1 << 32 | 0x80 << 56) // XYZF2
	gs.gs_write(0x04, W << 4 | (256 << 4) << 16 | 1 << 32 | 0x80 << 56)
	gs.gs_write(0x4c, 32 | 4 << 16 | PSMCT16 << 24) // FRAME_1: page 32, PSMCT16
	fill_box(0, 0, W, 128, box_rgba(13, 4))
	gs.gs_write(0x4c, 4 << 16)
	gs.gs_write(0x47, 0)
	scissor(0, W - 1, 0, H - 1)
}

// A case stores want sprites as fills (gs hw_fill).
@(private = "file")
fill_count :: proc(scale: u32, name: string, draw: proc(), want: u64) {
	n0 := gs.probe_hw_fill()
	draw()
	if n := gs.probe_hw_fill() - n0; n != want {
		fail("FAIL gs_hw scale %d, %s: %d sprites stored as fills, want %d", scale, name, n, want)
	}
}

// Fills leave every layer as drawing the same sprites does.
@(private = "file")
fill_vs_draw :: proc(scale: u32) {
	layers :: proc(scale: u32, off: bool) -> []u32 {
		gs.probe_hw_fill_off(off)
		fill_strips()
		gs.probe_hw_fill_off(false)
		out := make([]u32, int(scale * scale) * gs.VRAM_WORDS, context.temp_allocator)
		for i in 0 ..< int(scale * scale) {gs.probe_hw_layer(u32(i), out[i * gs.VRAM_WORDS:][:gs.VRAM_WORDS])}
		return out
	}
	if !slice.equal(layers(scale, false), layers(scale, true)) {
		fail("FAIL gs_hw scale %d, fill strips: the GPU's layers differ from drawing the sprites", scale)
	}
}

// A textured sprite over frame rows y..y + h - 1, the full width, UV
// (u0, v0) to (u1, v1) in 1/16 texels.
@(private = "file")
tex_rows :: proc(y, h, u0, v0, u1, v1, z: u64) {
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
	gs.gs_write(0x01, 0x80808080)
	gs.gs_write(0x03, u0 | v0 << 16)
	gs.gs_write(0x05, (y << 4) << 16 | z << 32)
	gs.gs_write(0x03, u1 | v1 << 16)
	gs.gs_write(0x05, W << 4 | ((y + h) << 4) << 16 | z << 32)
}

// A colour of pass p, salt s.
@(private = "file")
box_rgba :: proc(p, s: u64) -> u64 {return 0x80000000 | (p * 0x050709 + s * 0x302010) & 0xffffff}

// Clamp. Texture rows 0..31 to frame rows 64..95, then rows 128..159 to
// rows 192..223, both written just before: the first copy leaves rows
// 128..159 stale, and the second must copy them.
@(private = "file")
box_far :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_far_pass(p)}
}

// Box far under nearest mipmap nearest, MXL 1, level 1 on the frame: with
// K 0 and UV (no Q) every pixel samples level 0, so the copies are box
// far's, the UV box's pages alone.
@(private = "file")
box_far_lod0 :: proc() {
	box_far_lod0_setup()
	for p in 1 ..= u64(PASSES) {box_far_pass(p)}
}

@(private = "file")
box_far_lod0_setup :: proc() {
	box_far_setup()
	gs.gs_write(0x34, 4 << 14) // MIPTBP1_1: level 1 at page 0
	gs.gs_write(0x14, 1 << 2 | 2 << 6) // TEX1_1: MXL 1, nearest mipmap nearest, K 0
}

// Box far under LCM with K 1.0: every pixel samples level 1, at page 0, so
// the sprites read texels 0..W/2 x 0..16 and 64..80 there, not the UV box.
@(private = "file")
box_far_lod1 :: proc() {
	box_far_lod1_setup()
	for p in 1 ..= u64(PASSES) {box_far_pass(p)}
}

@(private = "file")
box_far_lod1_setup :: proc() {
	box_far_setup()
	gs.gs_write(0x34, 4 << 14) // MIPTBP1_1: level 1 at page 0
	gs.gs_write(0x14, 1 | 1 << 2 | 2 << 6 | 16 << 32) // TEX1_1: LCM, MXL 1, nearest mipmap nearest, K 1.0
}

// Clamp. A sprite over frame pixels 0..15 x 0..7, then texels 40..55 x
// 16..23 of the same page to frame rows 64..71: with a pixel's and a
// texel's margin the 8 x 8 blocks read miss those written, so after the
// first pass no page is copied. Near reads texels 8..23 x 0..7, blocks the
// sprite writes: page 0 every pass.
@(private = "file")
box_blocks :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_pass(p)}
}

@(private = "file")
box_blocks_near :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_near_pass(p)}
}

@(private = "file")
box_blocks_pass :: proc(p: u64) {blocks_pass(p, 40, 16)}

@(private = "file")
box_blocks_near_pass :: proc(p: u64) {blocks_pass(p, 8, 0)}

// Box blocks with the texels drawn to frame pixels 0..15 x 0..7: blocks
// apart on the page they read. Self reads texels 8..23 x 0..7 there,
// blocks the primitive writes (each pixel the texel 8 right, which the
// software GS draws after it). Split draws a sprite over texels 40..55 x
// 16..23 after the read, in the same pass.
@(private = "file")
box_blocks_page :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_page_pass(p)}
}

@(private = "file")
box_blocks_self :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_self_pass(p)}
}

@(private = "file")
box_blocks_split :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_split_pass(p)}
}

@(private = "file")
box_blocks_held :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_held_pass(p)}
}

@(private = "file")
box_blocks_page_pass :: proc(p: u64) {blocks_pass(p, 40, 16, 0)}

@(private = "file")
box_blocks_self_pass :: proc(p: u64) {blocks_pass(p, 8, 0, 0)}

@(private = "file")
box_blocks_split_pass :: proc(p: u64) {
	blocks_pass(p, 40, 16, 0)
	blocks_cover(p)
}

// The sprite over texels 40..55 x 16..23 in a colour of pass p.
@(private = "file")
blocks_cover :: proc(p: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	gs.gs_write(0x01, box_rgba(p, 6))
	gs.gs_write(0x05, 40 << 4 | (16 << 4) << 16 | p << 32) // XYZ2 (40, 16)
	gs.gs_write(0x05, 56 << 4 | (24 << 4) << 16 | p << 32) // XYZ2 (56, 24)
}

@(private = "file")
box_blocks_again :: proc() {
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_blocks_again_pass(p)}
}

@(private = "file")
box_blocks_held_pass :: proc(p: u64) {
	box_blocks_self_pass(p)
	blocks_read(p, 40, 16, 64)
}

// Box blocks, box blocks self's read, then the sprite over the blocks box
// blocks reads, which keeps them written for the next pass's read: self's
// copy takes the page box blocks read in place, so that read takes hw.snap
// in later passes, and copies the page there in place of self.
@(private = "file")
box_blocks_again_pass :: proc(p: u64) {
	box_blocks_pass(p)
	blocks_read(p, 8, 0, 0)
	blocks_cover(p)
}

// Box page edge, every read through hw.snap: per pass sprites inside page 0
// (pixels 0..61 x 0..15, then 8..39 x 4..11 inside the first's blocks), a
// sprite over pixels 56..65 x 0..7, whose last two columns lie on page 1,
// then a read of texels 56..71 x 0..7. prim_write skips a primitive inside
// the blocks it last marked: the third reaches a block past them and must
// mark page 1, or the read's copy keeps page 1 from before the pass.
@(private = "file")
box_page_edge :: proc() {
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	box_far_setup()
	for p in 1 ..= u64(PASSES) {box_page_edge_pass(p)}
}

@(private = "file")
box_page_edge_pass :: proc(p: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	for s in ([3][5]u64{{0, 0, 62, 16, 7}, {8, 4, 40, 12, 8}, {56, 0, 66, 8, 9}}) {
		gs.gs_write(0x01, box_rgba(p, s[4]))
		gs.gs_write(0x05, s[0] << 4 | (s[1] << 4) << 16 | p << 32)
		gs.gs_write(0x05, s[2] << 4 | (s[3] << 4) << 16 | p << 32)
	}
	blocks_read(p, 56, 0, 64)
}

// Shuffle columns, every read through hw.snap: the frame at block 0 read as
// PSMT8 (TBW 8, the same 4 pages a row), where PSMT8 column c of a block
// (rows 4c..4c + 3) holds the bytes of PSMCT32 column c (rows 2c, 2c + 1).
// Per pass eight fills over pixels 0..63 x 2..3 (column 1 of blocks 0..7),
// then texel rows 3 and 4 (columns 0 and 1) to pixels 0..63 x 4..5 (column
// 2), then texel rows 12 and 13 (column 3) to pixels 0..63 x 8..9 (blocks
// 8..15). The first read takes the fills: its copy must hold them. The
// second reads blocks the pass wrote, but no column of theirs written
// since the copy: it copies nothing. No read meets the words its own
// sprite writes.
@(private = "file")
shuffle_cols :: proc() {
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	shuffle_setup()
	for p in 1 ..= u64(PASSES) {shuffle_pass(p)}
}

@(private = "file")
shuffle_setup :: proc() {
	CBP :: 9600 // page 300
	gs.probe_hw_direct_forget() // pages an earlier case sent to hw.snap
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, 8 << 14 | PSMT8 << 20 | 9 << 26 | 9 << 30 | 1 << 34 | 1 << 35 | CBP << 37 | 1 << 61)
}

@(private = "file")
shuffle_pass :: proc(p: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	for s in u64(0) ..< 8 {
		gs.gs_write(0x01, box_rgba(p, 10 + s))
		gs.gs_write(0x05, (8 * s) << 4 | (2 << 4) << 16 | p << 32)
		gs.gs_write(0x05, (8 * s + 8) << 4 | (4 << 4) << 16 | p << 32)
	}
	// 128 texels to 64 pixels, half a texel in: each pixel's samples miss
	// a texel's edge at scales 1 to 3.
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
	gs.gs_write(0x01, 0x80808080)
	for r in ([2][2]u64{{3, 4}, {12, 8}}) {
		gs.gs_write(0x03, 8 | (r[0] << 4 + 8) << 16) // UV (0.5, r + 0.5)
		gs.gs_write(0x05, (r[1] << 4) << 16 | p << 32)
		gs.gs_write(0x03, 128 << 4 + 8 | ((r[0] + 2) << 4 + 8) << 16)
		gs.gs_write(0x05, 64 << 4 | ((r[1] + 2) << 4) << 16 | p << 32)
	}
}

// Region repeat at mask 0xf7, fix 0 on both axes (a channel shuffle's
// 8-texel read): the texels a narrow box maps to, not the next power of two
// (box_axis). Per pass a fill of pixels 0..31 x 6..7 (column 3 of blocks
// 0..3 of page 0), a read of v 4.5..9.5, rows 4..7 and, wrapped, 0 and 1
// (copied: it meets the fill; the box's two ends alone, rows 1 and 4, miss
// it), another fill over the same pixels, then a read of u 64.5..72.5 by v
// 16.5..20.5, texels 64..71 by 16..20 of page 1, which no sprite writes
// (read in place; the next power of two, texels 0..119 by 0..23, meets the
// second fill and copies page 0 again).
@(private = "file")
shuffle_region :: proc() {
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	shuffle_region_setup()
	for p in 1 ..= u64(PASSES) {shuffle_region_pass(p)}
}

@(private = "file")
shuffle_region_setup :: proc() {
	gs.probe_hw_direct_forget() // pages an earlier case sent to hw.snap
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 3 | 3 << 2 | 0xf7 << 4 | 0xf7 << 24, tex0(0, 4, 8, 8))
}

@(private = "file")
shuffle_region_pass :: proc(p: u64) {
	for s in u64(0) ..< 2 {
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, box_rgba(p, 20 + s))
		gs.gs_write(0x05, (6 << 4) << 16 | p << 32)
		gs.gs_write(0x05, 32 << 4 | (8 << 4) << 16 | p << 32)
		// Read s: texture (u0, v0) to pixels (x, y), 8 by 5 or 4.
		r := s == 0 ? [4]u64{0, 4, 0, 100} : [4]u64{64, 16, 64, 110}
		h := s == 0 ? u64(5) : 4
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, r[0] << 4 + 8 | (r[1] << 4 + 8) << 16)
		gs.gs_write(0x05, r[2] << 4 | (r[3] << 4) << 16 | p << 32)
		gs.gs_write(0x03, (r[0] + 8) << 4 + 8 | ((r[1] + h) << 4 + 8) << 16)
		gs.gs_write(0x05, (r[2] + 8) << 4 | ((r[3] + h) << 4) << 16 | p << 32)
	}
}

// The snap hoist cases (gs/gpu.odin hw_snap), every read through hw.snap
// (no read in place). Snap hoist blocks: per pass a new picture on pages
// 0..3, so every block of page 0 is written before the pass, then box
// blocks' pass, whose read of blocks apart from the sprite's takes a copy
// ahead of the pass (the picture), then a read of the sprite's blocks,
// which the copy holds from before the sprite: they must be copied again.
@(private = "file")
snap_hoist_blocks :: proc() {
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	box_far_setup()
	for p in 1 ..= u64(PASSES) {snap_hoist_blocks_pass(p)}
}

@(private = "file")
snap_hoist_blocks_pass :: proc(p: u64) {
	picture(0, 4, W, 32, salt = u32(p))
	box_blocks_pass(p)
	blocks_read(p, 0, 0, 80)
}

// Snap hoist upload: per pass a new picture on pages 24..31 (rows
// 192..255, half under the scissor: an upload behind a barrier, the pass
// closed), a read of page 28 (below the scissor: no draw writes it)
// through hw.snap (a copy ahead of the pass), another picture on page 28
// (an upload ahead of the pass, after the copy has read the page), and the
// same read again: the
// first must see the first picture and the second the second, so the
// second's copy must not go ahead of the first's read.
@(private = "file")
snap_hoist_upload :: proc() {
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	box_far_setup()
	for p in 1 ..= u64(PASSES) {snap_hoist_upload_pass(p)}
}

@(private = "file")
snap_hoist_upload_pass :: proc(p: u64) {
	picture(24 * 32, 4, W, 64, salt = u32(p))
	blocks_read(p, 8, 232, 64)
	picture(28 * 32, 4, 64, 32, salt = u32(p) + 100)
	blocks_read(p, 8, 232, 80)
}

// Lazy op: per pass a local copy of rows 160..191 (pages 20..23) to rows
// 224..255 (pages 28..31), a new picture on rows 128..159 (pages 16..19),
// a copy of those rows to rows 96..127 (pages 12..15), and a read of row
// 96 on. The upload meets neither op before it and shares their barrier
// (gs/gpu.odin hw_op_waits); the second copy reads what the upload wrote
// and must wait for it, as the read's copy to hw.snap must for the second
// copy.
@(private = "file")
lazy_op :: proc() {
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	box_far_setup()
	for p in 1 ..= u64(PASSES) {lazy_op_pass(p)}
}

@(private = "file")
lazy_op_pass :: proc(p: u64) {
	local_copy(160, 224, W, 32)
	picture(16 * 32, 4, W, 32, salt = u32(p))
	local_copy(128, 96, W, 32)
	blocks_read(p, 8, 96, 0)
}

// A local copy of w x h PSMCT32 pixels, row sy to row dy, both in the
// buffer at block 0, width 256.
@(private = "file")
local_copy :: proc(sy, dy, w, h: u64) {
	gs.gs_write(0x50, 4 << 16 | 4 << 48) // BITBLTBUF
	gs.gs_write(0x51, sy << 16 | dy << 48) // TRXPOS
	gs.gs_write(0x52, w | h << 32) // TRXREG
	gs.gs_write(0x53, 2) // TRXDIR: local to local
}

// Pass p: the sprite over pixels 0..15 x 0..7 in a colour of its pass,
// then texels u..u + 15 x v..v + 7 to frame pixels 0..15 x y..y + 7.
@(private = "file")
blocks_pass :: proc(p, u, v: u64, y: u64 = 64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	gs.gs_write(0x01, box_rgba(p, 5))
	gs.gs_write(0x05, p << 32) // XYZ2 (0, 0)
	gs.gs_write(0x05, 16 << 4 | (8 << 4) << 16 | p << 32) // XYZ2 (16, 8)
	blocks_read(p, u, v, y)
}

// Texels u..u + 15 x v..v + 7 to frame pixels 0..15 x y..y + 7.
@(private = "file")
blocks_read :: proc(p, u, v, y: u64) {
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
	gs.gs_write(0x01, 0x80808080)
	gs.gs_write(0x03, u << 4 + 8 | (v << 4 + 8) << 16) // UV
	gs.gs_write(0x05, (y << 4) << 16 | p << 32) // XYZ2 (0, y)
	gs.gs_write(0x03, (u + 16) << 4 + 8 | ((v + 8) << 4 + 8) << 16)
	gs.gs_write(0x05, 16 << 4 | ((y + 8) << 4) << 16 | p << 32) // XYZ2 (16, y + 8)
}

@(private = "file")
box_far_setup :: proc() {
	gs.probe_hw_direct_forget() // pages an earlier case sent to hw.snap
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 1 | 1 << 2, tex0(0, 4, 8, 8))
}

@(private = "file")
box_far_pass :: proc(p: u64) {
	fill_rows(0, 32, box_rgba(p, 1), p)
	fill_rows(128, 32, box_rgba(p, 2), p)
	tex_rows(64, 32, 8, 8, W << 4 + 8, 32 << 4 + 8, p)
	tex_rows(192, 32, 8, 128 << 4 + 8, W << 4 + 8, 160 << 4 + 8, p)
}

// Clamp, bilinear. Texture rows 0..63 filled with one colour, then texel
// rows 16 to 31.94 stretched over 64 frame rows: at scale 1 the last row
// samples v 31.69, whose second tap reads row 32, the next page, past the
// vertices' box. Every tap is the fill's colour, so any filter weights give
// it exactly.
@(private = "file")
box_bilinear :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 1 | 1 << 2, tex0(0, 4, 8, 8))
	gs.gs_write(0x14, 1 << 5 | 1 << 6) // TEX1_1: MMAG and MMIN linear
	for p in 1 ..= u64(PASSES) {
		fill_rows(0, 64, box_rgba(p, 3), p)
		tex_rows(128, 64, 0, 16 << 4, W << 4, 32 << 4 - 1, p)
	}
}

// Repeat. Texture rows 240.5..272.5, wrapping to rows 0..16, which the
// fill writes just before.
@(private = "file")
box_repeat :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 8, 8))
	for p in 1 ..= u64(PASSES) {
		fill_rows(0, 32, box_rgba(p, 4), p)
		tex_rows(64, 32, 8, 240 << 4 + 8, W << 4 + 8, 272 << 4 + 8, p)
	}
}

// Region clamp to rows 0..31. Texture rows 100.5..132.5, all clamped to row
// 31, which the fill writes just before: no texel of the vertices' box.
@(private = "file")
box_region :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 31 << 34, tex0(0, 4, 8, 8))
	for p in 1 ..= u64(PASSES) {
		fill_rows(0, 32, box_rgba(p, 5), p)
		tex_rows(128, 32, 8, 100 << 4 + 8, W << 4 + 8, 132 << 4 + 8, p)
	}
}

// Region repeat, u mask 63 and v mask 31, fix 0: texture u 64.5..320.5 and v
// 100.5..132.5 reach texels 0..63 by 0..31, page 0 alone, of the rows 0..63
// the fill writes just before. Then fix u 64 and v 32: the same box reaches
// page 5 (texels 64..127 by 32..63), which the first sprite left stale.
@(private = "file")
box_region_rep :: proc() {
	box_region_rep_setup()
	for p in 1 ..= u64(PASSES) {box_region_rep_pass(p)}
}

@(private = "file")
box_region_rep_setup :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 3 | 3 << 2 | 63 << 4 | 31 << 24, tex0(0, 4, 8, 8))
}

@(private = "file")
box_region_rep_pass :: proc(p: u64) {
	gs.gs_write(0x08, 3 | 3 << 2 | 63 << 4 | 31 << 24) // CLAMP_1: fix 0
	fill_rows(0, 64, box_rgba(p, 6), p)
	tex_rows(128, 32, 64 << 4 + 8, 100 << 4 + 8, (W + 64) << 4 + 8, 132 << 4 + 8, p)
	gs.gs_write(0x08, 3 | 3 << 2 | 63 << 4 | 64 << 14 | 31 << 24 | 32 << 34) // CLAMP_1: fix u 64, v 32
	tex_rows(192, 32, 64 << 4 + 8, 100 << 4 + 8, (W + 64) << 4 + 8, 132 << 4 + 8, p)
}

// Region repeat at level 1 (LCM, K 1.0, level 1 at page 0): the GS masks
// a level's texel coordinates with MSK and FIX unshifted, unlike region
// clamp's MIN and MAX (sample_level in prim.frag). V 100.5..132.5 is 50..66
// at level 1, masked by 31: rows 0..31 of page 0, of which the fill writes
// rows 24..31 just before (blocks 16..31 with its pixel's margin). A mask
// shifted to 15 would read rows 0..15 alone, blocks the fill misses.
@(private = "file")
box_region_rep_lod1 :: proc() {
	box_region_rep_lod1_setup()
	for p in 1 ..= u64(PASSES) {box_region_rep_lod1_pass(p)}
}

@(private = "file")
box_region_rep_lod1_setup :: proc() {
	box_region_rep_setup()
	gs.gs_write(0x34, 4 << 14) // MIPTBP1_1: level 1 at page 0
	gs.gs_write(0x14, 1 | 1 << 2 | 2 << 6 | 16 << 32) // TEX1_1: LCM, MXL 1, nearest mipmap nearest, K 1.0
}

@(private = "file")
box_region_rep_lod1_pass :: proc(p: u64) {
	fill_rows(24, 8, box_rgba(p, 8), p)
	tex_rows(128, 32, 64 << 4 + 8, 100 << 4 + 8, (W + 64) << 4 + 8, 132 << 4 + 8, p)
}

// Region repeat on v, mask 63 and fix 128: v 100.5..132.5 reaches rows
// 128..191, two rows of pages, of which v's own bits (133 & 63 = 5) name
// only the first. The fill writes both just before.
@(private = "file")
box_region_fix :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 1 | 3 << 2 | 63 << 24 | 128 << 34, tex0(0, 4, 8, 8))
	for p in 1 ..= u64(PASSES) {
		fill_rows(128, 64, box_rgba(p, 7), p)
		tex_rows(16, 32, 8, 100 << 4 + 8, W << 4 + 8, 132 << 4 + 8, p)
	}
}

// Region repeat on v, mask 63, bilinear: v 0..8 over 64 rows, so the top
// row's first tap reads row -1, row 63, the next row of pages. Rows 0..63
// are one colour, written just before.
@(private = "file")
box_region_low :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 1 | 3 << 2 | 63 << 24, tex0(0, 4, 8, 8))
	gs.gs_write(0x14, 1 << 5 | 1 << 6) // TEX1_1: MMAG and MMIN linear
	for p in 1 ..= u64(PASSES) {
		fill_rows(0, 64, box_rgba(p, 8), p)
		tex_rows(128, 64, 0, 0, W << 4, 8 << 4, p)
	}
}

@(private = "file")
WAR_PASSES :: 14

// Per pass a sprite samples a picture apart from its frame (region clamp,
// so undecoded: read from local memory as it stands), bottom row first,
// then an untextured sprite writes over the picture, top row first. Fragments of different
// primitives run in no fixed order on the GPU, so the second must wait for
// the first's reads: each pass draws into a frame of its own, keeping what
// its first sprite saw, the picture as the pass before left it.
@(private = "file")
read_then_write :: proc() {
	picture(0, 4, W, 256)
	for p in 0 ..< u64(WAR_PASSES) {
		setup(32 + 28 * p | 4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(0, 4, 8, 8))
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, 8 | ((H + 31) << 4 + 8) << 16) // UV: rows 255 down to 32
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x03, W << 4 + 8 | (31 << 4 + 8) << 16)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
		gs.gs_write(0x4c, 4 << 16) // FRAME_1: the picture
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80000000 | 0x405060 + p * 0x030507)
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
	}
}

// The frame as a texture, region clamp, undecoded: per pass two sprites on
// one state, the left half sampling the right and then the right half
// sampling what the left just wrote. Neither samples pixels it writes, so
// each must see the frame as the one before left it.
@(private = "file")
halves :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(0, 4, 8, 8))
	HW :: W / 2
	for p in 1 ..= u64(PASSES / 4) {
		for half in 0 ..< u64(2) {
			x0, u0 := half * HW, (1 - half) * HW
			gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
			gs.gs_write(0x01, 0x80808080)
			gs.gs_write(0x03, u0 << 4 + 8 | 8 << 16) // UV
			gs.gs_write(0x05, x0 << 4 | p << 32) // XYZ2 (x0, 0)
			gs.gs_write(0x03, (u0 + HW) << 4 + 8 | (8 + H << 4) << 16)
			gs.gs_write(0x05, (x0 + HW) << 4 | (H << 4) << 16 | p << 32) // XYZ2 (x0 + HW, H)
		}
	}
}

// Per pass an untextured sprite over a picture in a colour of its pass,
// then another state samples the picture (region clamp, so undecoded, on
// pages apart from its frame: read from local memory), bottom row first,
// into a frame of its own: it must see the sprite's colour, which only a
// barrier between the two draws gives.
@(private = "file")
raw_local :: proc() {
	picture(0, 4, W, 256)
	for p in 0 ..< u64(WAR_PASSES) {
		setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(0, 4, 8, 8))
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80000000 | 0x102030 + p * 0x050307)
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
		gs.gs_write(0x4c, 32 + 28 * p | 4 << 16) // FRAME_1
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, 8 | (H << 4 + 8) << 16) // UV: rows 224 down to 1
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x03, W << 4 + 8 | 8 << 16)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
	}
}

// UPLOAD_PASSES passes, each two frames of its own (28 pages each, from
// page 64): upload_read, upload_apart and upload_z_read.
@(private = "file")
UPLOAD_PASSES :: 7

// Per pass a sprite samples the picture at pages 0..31 (region clamp, read
// from local memory) into one frame, the picture is uploaded again (another
// salt), and a second sprite samples it into the other frame: the first
// must see the old picture and the second the new. The GPU GS runs an
// upload no queued draw touches ahead of the open pass's draws: this one
// meets the first sprite's texture pages, so it must wait for the sprite.
@(private = "file")
upload_read :: proc() {
	picture(0, 4, W, 256)
	for p in 0 ..< u64(UPLOAD_PASSES) {
		f := 64 + 56 * p
		setup(f | 4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(0, 4, 8, 8))
		upload_sample()
		picture(0, 4, W, 256, salt = u32(p) + 1)
		gs.gs_write(0x4c, f + 28 | 4 << 16) // FRAME_1
		upload_sample()
	}
}

// Per pass an untextured sprite into one frame, then two uploads: the
// picture at pages 0..31 again (no queued draw touches it: the GPU GS runs
// it ahead of the sprite) and 64 rows over the sprite's frame (which the
// sprite wrote: it must land after it), then a second sprite samples the
// picture into the other frame and must see the new one.
@(private = "file")
upload_apart :: proc() {
	picture(0, 4, W, 256)
	for p in 0 ..< u64(UPLOAD_PASSES) {
		f := 64 + 56 * p
		setup(f | 4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 255 << 14 | 255 << 34, tex0(0, 4, 8, 8))
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80000000 | 0x302010 + p * 0x030507)
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
		picture(0, 4, W, 256, salt = u32(p) + 1)
		picture(f * 32, 4, W, 64, salt = u32(p) + 100)
		gs.gs_write(0x4c, f + 28 | 4 << 16) // FRAME_1
		upload_sample()
	}
}

// Per pass a depth buffer at pages 0..31 (PSMZ32) is uploaded, an
// untextured sprite tests against it (ZTST GEQUAL, ZMSK: no depth write)
// into one frame, the depth buffer is uploaded again (another salt), and a
// second sprite tests against it into the other frame: the first must test
// the old depths and the second the new. The upload meets no page a queued
// draw writes or samples, only the depth pages the first sprite reads.
@(private = "file")
upload_z_read :: proc() {
	ZTE_GEQUAL :: 1 << 16 | 2 << 17
	for p in 0 ..< u64(UPLOAD_PASSES) {
		f := 64 + 56 * p
		picture(0, 4, W, H, PSMZ32, salt = u32(p) + 200)
		setup(f | 4 << 16, ZMSK, ZTE_GEQUAL, 0, 0)
		for k in u64(0) ..< 2 {
			gs.gs_write(0x00, 6) // PRIM: SPRITE
			gs.gs_write(0x01, 0x80000000 | 0x103020 + (2 * p + k) * 0x050307)
			gs.gs_write(0x05, 0x80000000 << 32) // XYZ2 (0, 0), z 2^31
			gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 0x80000000 << 32) // XYZ2 (W, H)
			if k == 0 {
				picture(0, 4, W, H, PSMZ32, salt = u32(p) + 300)
				gs.gs_write(0x4c, f + 28 | 4 << 16) // FRAME_1
			}
		}
	}
}

// The zpre cases: a frame at page 64 and a depth buffer at page 0, each
// ZPRE_PAIRS times two sprites over all of it, in one pass but where a
// split is named. Each pair's depths lie below the pair before's, so a
// test that read a word as it stood before an earlier sprite wrote it
// would fail where the GS passes.
@(private = "file")
ZPRE_PAIRS :: 64

@(private = "file")
ZTE_ALWAYS :: 1 << 16 | 1 << 17

@(private = "file")
ZTE_GEQ :: 1 << 16 | 2 << 17

@(private = "file")
ZTE_GREATER :: 1 << 16 | 3 << 17

// An untextured sprite over the frame, (0, 0) to (W, H), at depth z.
@(private = "file")
zsprite :: proc(z, rgba: u64) {
	gs.gs_write(0x00, 6) // PRIM: SPRITE
	gs.gs_write(0x01, rgba)
	gs.gs_write(0x05, z << 32) // XYZ2 (0, 0)
	gs.gs_write(0x05, W << 4 | (H << 4) << 16 | z << 32) // XYZ2 (W, H)
}

// Per pair an ALWAYS sprite lowers every depth, then a GEQUAL sprite just
// above it must pass everywhere: no primitive tests before the interlock.
@(private = "file")
zpre_always :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 400)
	setup(64 | 4 << 16, 0, ZTE_ALWAYS, 0, 0)
	for k in u64(0) ..< ZPRE_PAIRS {
		gs.gs_write(0x47, ZTE_ALWAYS) // TEST_1
		zsprite(0x10000 - k * 0x100, 0x80102030 + k)
		gs.gs_write(0x47, ZTE_GEQ)
		zsprite(0x10000 - k * 0x100 + 8, 0x80302010 + k)
	}
}

// Per pair a sprite drawn as a PSMCT32 frame over the depth pages lowers
// every depth, then a GEQUAL sprite above it must pass everywhere. The
// frame's layout differs from the depth's, so each change splits the pass
// and the GEQUAL sprites test before the interlock.
@(private = "file")
zpre_frame :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 401)
	setup(64 | 4 << 16, 0, ZTE_GEQ, 0, 0)
	for k in u64(0) ..< ZPRE_PAIRS {
		gs.gs_write(0x4c, 0 | 4 << 16) // FRAME_1: the depth pages
		gs.gs_write(0x4e, ZMSK) // ZBUF_1
		gs.gs_write(0x47, ZTE_ALWAYS)
		zsprite(0, 0x100 + k)
		gs.gs_write(0x4c, 64 | 4 << 16)
		gs.gs_write(0x4e, 0)
		gs.gs_write(0x47, ZTE_GEQ)
		zsprite(0x10000 - k * 0x100, 0x80302010 + k)
	}
}

// As zpre_frame, the GEQUAL sprites writing no depth: a test that only
// reads the depth pages a PSMCT32 frame wrote must split the pass too, and
// the frame sprite after it again, or the interlock orders neither. FBMSK
// keeps the frame sprites off hw_fill, whose dispatch ends the pass itself.
@(private = "file")
zpre_frame_read :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 406)
	setup(64 | 4 << 16, 0, ZTE_GEQ, 0, 0)
	for k in u64(0) ..< ZPRE_PAIRS {
		gs.gs_write(0x4c, 0 | 4 << 16 | 0xff00_0000 << 32) // FRAME_1: the depth pages, alpha kept (no fill)
		gs.gs_write(0x4e, ZMSK) // ZBUF_1
		gs.gs_write(0x47, ZTE_ALWAYS)
		zsprite(0, 0x8000 - k * 0x100)
		gs.gs_write(0x4c, 64 | 4 << 16)
		gs.gs_write(0x4e, 1 << 24 | ZMSK) // PSMZ24, no depth write
		gs.gs_write(0x47, ZTE_GEQ)
		zsprite(0x8000 - k * 0x100 + 0x80 * (k & 1), 0x80302010 + k)
	}
}

// Per pair a PSMZ24 GEQUAL sprite, then a PSMZ16 one on the same pages,
// reading halves of words the first wrote: the layouts differ, so each
// change splits the pass and both test before the interlock.
@(private = "file")
zpre_z16 :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 402)
	setup(64 | 4 << 16, 1 << 24, ZTE_GEQ, 0, 0)
	for k in u64(0) ..< ZPRE_PAIRS {
		gs.gs_write(0x4e, 1 << 24) // ZBUF_1: PSMZ24
		zsprite(0x800000 - k * 0x1000, 0x80102030 + k)
		gs.gs_write(0x4e, 2 << 24) // PSMZ16
		zsprite(0x8000 - k * 0x100, 0x80302010 + k)
	}
}

// Per pair a PSMZ32 GEQUAL sprite raises every word's top byte and lowers
// its low 24 bits, then a PSMZ24 GEQUAL sprite above those bits must pass
// everywhere. PSMZ24 shares PSMZ32's layout, so nothing splits the pass:
// only the PSMZ32 sprites test before the interlock.
@(private = "file")
zpre_z32 :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 403)
	setup(64 | 4 << 16, 0, ZTE_GEQ, 0, 0)
	for k in u64(0) ..< ZPRE_PAIRS {
		gs.gs_write(0x4e, 0) // ZBUF_1: PSMZ32
		zsprite((0xc0 + k) << 24 | 0x10, 0x80102030 + k)
		gs.gs_write(0x4e, 1 << 24) // PSMZ24
		zsprite(0x800000 - k * 0x100, 0x80302010 + k)
	}
}

// GEQUAL and GREATER sprites in turn, each pair's depths above the last,
// some failing against the uploaded depths: every one tests before the
// interlock.
@(private = "file")
zpre_rising :: proc() {
	picture(0, 4, W, H, PSMZ32, salt = 404)
	setup(64 | 4 << 16, 0, ZTE_GEQ, 0, 0)
	for k in u64(0) ..< ZPRE_PAIRS {
		gs.gs_write(0x47, ZTE_GEQ) // TEST_1
		zsprite(k << 26, 0x80102030 + k)
		gs.gs_write(0x47, ZTE_GREATER)
		zsprite(k << 26 | 0x2000000, 0x80302010 + k)
	}
}

// Per AFAIL (KEEP, FB_ONLY, RGB_ONLY, then ZB_ONLY) a depth picture, then
// ZPRE_PAIRS pairs: an ALWAYS sprite whose alpha test is NEVER, at a depth
// above every later one, then a GEQUAL sprite with depths rising. An alpha
// test of NEVER with a fail mode keeping depth writes none, so it lowers no
// depth and the GEQUAL sprites test before the interlock; with ZB_ONLY it
// writes the high depth, every GEQUAL sprite after it fails, and none tests
// before the interlock (a test there would read the older, lower depth).
@(private = "file")
zpre_never :: proc() {
	NEVER :: 1 // ATE, ATST NEVER
	for afail in ([4]u64{0, 1, 3, 2}) {
		picture(0, 4, W, H, PSMZ32, salt = 405 + u32(afail))
		setup(64 | 4 << 16, 0, ZTE_GEQ, 0, 0)
		for k in u64(0) ..< ZPRE_PAIRS {
			gs.gs_write(0x47, ZTE_ALWAYS | NEVER | afail << 12) // TEST_1
			zsprite(0xf0000000, 0x80102030 + k)
			gs.gs_write(0x47, ZTE_GEQ)
			zsprite(k << 24, 0x80302010 + k)
		}
	}
}

// A zpre case draws want primitives with ZPRE.
@(private = "file")
zpre_count :: proc(scale: u32, name: string, draw: proc(), want: u64) {
	n0 := gs.probe_hw_zpre()
	draw()
	if n := gs.probe_hw_zpre() - n0; n != want {
		fail("FAIL gs_hw scale %d, %s: %d primitives tested before the interlock, want %d", scale, name, n, want)
	}
}

// A sprite over the frame, (0, 0) to (W, H), sampling texels (0, 0) to (W, H).
@(private = "file")
upload_sample :: proc() {
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
	gs.gs_write(0x01, 0x80808080)
	gs.gs_write(0x03, 8 | 8 << 16) // UV
	gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
	gs.gs_write(0x03, W << 4 + 8 | (H << 4 + 8) << 16)
	gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
}

// As raw_local, on a decoded CT32 texture (128 x 64 at page 200, repeat):
// the sprite outdates the decoded copy, which must be decoded again before
// the sample.
@(private = "file")
raw_decoded :: proc() {
	TBP :: 200 * 32
	picture(TBP, 2, 128, 64)
	for p in 0 ..< u64(PASSES / 4) {
		setup(200 | 2 << 16, 0x100 | ZMSK, 0, 0, tex0(TBP, 2, 7, 6))
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80000000 | 0x203010 + p * 0x070503)
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x05, 128 << 4 | (64 << 4) << 16 | 1 << 32) // XYZ2 (128, 64)
		gs.gs_write(0x4c, 4 * p | 2 << 16) // FRAME_1
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, 8 | 8 << 16) // UV
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x03, 128 << 4 + 8 | (64 << 4 + 8) << 16)
		gs.gs_write(0x05, 128 << 4 | (64 << 4) << 16 | 1 << 32) // XYZ2 (128, 64)
	}
}

// own_pixel's square, OWN_N pixels a side from (0, 0), in tiles OWN_T a side.
@(private = "file")
OWN_N :: 200
@(private = "file")
OWN_T :: 40

// The frame as its own texture (TBW 4, 256 x 256), each pixel sampling its
// own position: OWN_PASSES passes over a square of triangle strips, one
// strip a tile, STQ with Q 1, MODULATE in a colour of the pass, so each
// pass reads what the one before wrote. A vertex's texel is its pixel plus
// 0.50 or 0.57 each way, the two alternating from vertex to vertex (as
// R&C2's heat haze draws it): the GPU GS reads such a texel in place, in
// the pixel's interlock (gs/gpu.odin own_pixel), not from a copy.
@(private = "file")
OWN_PASSES :: 4
// The square's primitives: OWN_PASSES passes of 2 triangles a tile.
OWN_PRIMS :: OWN_PASSES * (OWN_N / OWN_T) * (OWN_N / OWN_T) * 2

@(private = "file")
own_pixel :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 8, 8) &~ (1 << 35)) // MODULATE
	own_square()
}

// own_pixel with the frame read as PSMT4HH (bits 28-31 of each pixel) or
// PSMT8H (bits 24-31), an index into a CLUT of PSMCT32 entries loaded from
// page 300: the GPU GS reads the pixel in place and looks it up.
@(private = "file")
own_t4hh :: proc() {own_alpha(PSMT4HH)}

@(private = "file")
own_t8h :: proc() {own_alpha(PSMT8H)}

@(private = "file")
own_alpha :: proc(psm: u64) {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16, 0, 7)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 8, 8) &~ (1 << 35) | psm << 20 | CBP << 37 | 1 << 61) // MODULATE, CLD 1
	own_square()
}

@(private = "file")
PSMT8H :: 0x1b
@(private = "file")
PSMT4HH :: 0x2c
@(private = "file")
PSMT4HL :: 0x24

// own_pixel in region clamp, the region 0..200 each way: the square's right
// and bottom vertices (texel 200.5 or 200.57) still lie inside it (below
// maxu + 1), so the clamp moves no sample and the GPU GS reads in place.
@(private = "file")
own_region :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 200 << 14 | 200 << 34, tex0(0, 4, 8, 8) &~ (1 << 35)) // MODULATE
	own_square()
}

// own_pixel in region clamp from 1 (MINU = MINV = 1): pixel column and row
// 0 sample texel 0, which the clamp moves to texel 1, so the GPU GS must
// read from a copy.
@(private = "file")
own_region_out :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 1 << 4 | 255 << 14 | 1 << 24 | 255 << 34, tex0(0, 4, 8, 8) &~ (1 << 35))
	own_square()
}

// own_pixel in region repeat, texel u & 127 (MINU 127, MAXU 0) each way:
// the right and bottom of the square sample texels 128 to the left or
// above, so the GPU GS must read from a copy (own_pixel refuses region
// repeat outright).
@(private = "file")
own_region_rep :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 3 | 3 << 2 | 127 << 4 | 127 << 24, tex0(0, 4, 8, 8) &~ (1 << 35))
	own_square()
}

// own_region with Q 1.25 at every other vertex (S and T scaled by it, so each
// vertex's texel stays its pixel's): the texels between the vertices are not
// affine in the pixel, so the GPU GS must read from a copy.
@(private = "file")
own_region_q :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 200 << 14 | 200 << 34, tex0(0, 4, 8, 8) &~ (1 << 35))
	own_square(1.25)
}

// own_pixel as sprites, one a tile, in region clamp to 0..199 each way: the
// right and bottom tiles' second corner lies on pixel 200 (texel 200.5 or
// 200.57, past maxu + 1), but a sprite covers its pixels up to the one
// before that corner, 199 at most, all inside the region, so the GPU GS
// reads in place.
@(private = "file")
own_sprite_edge :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 199 << 14 | 199 << 34, tex0(0, 4, 8, 8) &~ (1 << 35))
	own_square(sprite = true)
}

// own_sprite_edge in region 0..198: the right and bottom tiles cover pixel
// 199, which the clamp moves to texel 198, so the GPU GS must read them
// from a copy.
@(private = "file")
own_sprite_over :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 198 << 14 | 198 << 34, tex0(0, 4, 8, 8) &~ (1 << 35))
	own_square(sprite = true)
}

// own_pixel in region clamp 0..179 under a scissor of 0..179 (as Jak's
// intro draws fans reaching past the texture): the right and bottom tiles'
// vertices lie past the region, but the scissor cuts every pixel they
// cover to it, so the GPU GS reads in place.
@(private = "file")
own_scissor :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 179 << 14 | 179 << 34, tex0(0, 4, 8, 8) &~ (1 << 35))
	gs.gs_write(0x40, 179 << 16 | 179 << 48) // SCISSOR_1
	own_square()
}

// own_pixel on a texture of 128 x 128 (repeat): the tiles reaching pixel
// 128 or past (16 of 25) sample texels the wrap moves, so the GPU GS must
// read them from a copy.
@(private = "file")
own_tex_out :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 7, 7) &~ (1 << 35))
	own_square(tdim = 128)
}

// own_sprite_edge in region 1..199 with the left and top edges at pixel 0.5:
// the software GS covers from pixel 1, but at scale > 1 a sample point at
// 0.5 lies in pixel 0, which the clamp moves to texel 1, so the GPU GS must
// read the left column's and top row's tiles from a copy.
@(private = "file")
own_sprite_half :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 2 | 2 << 2 | 1 << 4 | 199 << 14 | 1 << 24 | 199 << 34, tex0(0, 4, 8, 8) &~ (1 << 35))
	own_square(sprite = true, half0 = true)
}

// own_pixel under a scissor of 0..119: the tiles from pixel 120 (16 of 25)
// cover no pixel, at any scale, so the GPU GS reads every tile in place.
@(private = "file")
own_cut :: proc() {
	picture(0, 4, W, 256)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(0, 4, 8, 8) &~ (1 << 35))
	gs.gs_write(0x40, 119 << 16 | 119 << 48) // SCISSOR_1
	own_square()
}

// The own_pixel square: OWN_PASSES passes of a triangle strip a tile (q_odd
// the Q of every other vertex) or, with sprite, a sprite a tile, each vertex
// at texel (pixel + 0.5 or 0.57) of a texture tdim texels a side; with
// half0 the vertices at pixel 0 lie at 0.5 instead.
@(private = "file")
own_square :: proc(q_odd: f32 = 1, sprite := false, tdim: f32 = 256, half0 := false) {
	for p in 1 ..= u32(OWN_PASSES) {
		rgb := 0x40 + 0x18 * p
		col := u64(0x80 << 24 | rgb << 16 | rgb << 8 | rgb)
		for ty: u32 = 0; ty < OWN_N; ty += OWN_T {
			for tx: u32 = 0; tx < OWN_N; tx += OWN_T {
				gs.gs_write(0x00, sprite ? 6 | 1 << 4 : 4 | 1 << 4) // PRIM: SPRITE or TRISTRIP, TME
				for k in u32(0) ..< 4 {
					if sprite && (k == 1 || k == 2) {continue}
					x, y := tx + OWN_T * (k & 1), ty + OWN_T * (k >> 1)
					off: f32 = (x / OWN_T + y / OWN_T + p) % 2 == 0 ? 0.5 : 0.57
					q: f32 = k & 1 == 0 ? 1 : q_odd
					// In sixteenths of a pixel, half a pixel in from 0 with half0.
					x16, y16 := x << 4, y << 4
					if half0 && x == 0 {x16 = 8}
					if half0 && y == 0 {y16 = 8}
					s, t := (f32(x16) / 16 + off) / tdim * q, (f32(y16) / 16 + off) / tdim * q
					gs.gs_write(0x02, u64(transmute(u32)s) | u64(transmute(u32)t) << 32) // ST
					gs.gs_write(0x01, col | u64(transmute(u32)q) << 32) // RGBAQ
					gs.gs_write(0x05, u64(x16) | u64(y16) << 16) // XYZ2
				}
			}
		}
	}
}

// own_pixel drawn in place and then from copies (the path every primitive
// on its frame took before own_pixel), every layer of the square compared.
// Neither here nor in own_copied does a primitive read in place of a copy
// (gs/gpu.odin snap_direct), so the copies counted are every one refused.
// In place, every layer holds what layer 0 holds (the square's edges are
// on whole pixels, so every sample point of a pixel is drawn, and layer 0
// is the software GS's, the case above). From copies at scale 1, the same.
// At scale > 1 a copy reads the texel under its sample point, which a
// sample point right or below of a pixel's centre and an offset of 0.57
// put in the next pixel: those layers differ, which is said, not failed.
@(private = "file")
own_vs_snap :: proc(scale: u32, name: string, draw: proc(), prims: u64 = OWN_PRIMS) {
	layers :: proc(scale: u32, off: bool, draw: proc()) -> (out: [][]u32, own, snap: u64) {
		gs.probe_hw_own_off(off)
		was := gs.probe_hw_direct_mut(-1)
		o0, s0 := gs.probe_hw_own()
		draw()
		o1, s1 := gs.probe_hw_own()
		gs.probe_hw_direct_mut(was)
		gs.probe_hw_own_off(false)
		out = make([][]u32, scale * scale, context.temp_allocator)
		for &l, i in out {
			l = make([]u32, gs.VRAM_WORDS, context.temp_allocator)
			gs.probe_hw_layer(u32(i), l)
		}
		return out, o1 - o0, s1 - s0
	}
	own, own_n, own_snap_n := layers(scale, false, draw)
	snap, snap_own_n, snap_n := layers(scale, true, draw)
	if own_n != prims || own_snap_n != 0 || snap_own_n != 0 || snap_n != prims {
		fail("FAIL gs_hw scale %d, %s: in place %d of %d primitives (%d copied), copies %d (%d in place)", scale, name, own_n, prims, own_snap_n, snap_n, snap_own_n)
	}
	bad := 0
	differ := make([]int, len(own), context.temp_allocator)
	for y in u32(0) ..< OWN_N {
		for x in u32(0) ..< OWN_N {
			a := gs.addr32(0, 0, 4, x, y)
			for l in 0 ..< len(own) {
				if own[l][a] != own[0][a] {bad += 1}
				if snap[l][a] != own[l][a] {differ[l] += 1}
			}
		}
	}
	if bad != 0 {
		fail("FAIL gs_hw scale %d, %s: %d pixels of a layer differ from layer 0", scale, name, bad)
	}
	if scale == 1 && differ[0] != 0 {
		fail("FAIL gs_hw scale 1, %s: %d pixels differ from the copies' path", name, differ[0])
	}
	if scale > 1 {
		fmt.eprintfln("gs_hw scale %d, %s: pixels the copies' path draws apart, per layer: %v", scale, name, differ)
	}
}

// A square own_pixel must refuse in part: the given count of its primitives
// read from a copy, the rest in place.
@(private = "file")
own_copied :: proc(scale: u32, name: string, draw: proc(), copied: u64, prims: u64 = OWN_PRIMS) {
	was := gs.probe_hw_direct_mut(-1)
	o0, s0 := gs.probe_hw_own()
	draw()
	o1, s1 := gs.probe_hw_own()
	gs.probe_hw_direct_mut(was)
	if o1 - o0 != prims - copied || s1 - s0 != copied {
		fail("FAIL gs_hw scale %d, %s: in place %d, copied %d of %d primitives, want %d copied", scale, name, o1 - o0, s1 - s0, prims, copied)
	}
}

main :: proc() {
	if len(os.args) >= 2 {
		scale, _ := strconv.parse_uint(os.args[1])
		child(u32(scale), len(os.args) == 3)
	}
	span_tests()
	self, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		fmt.eprintfln("FAIL gs_hw: cannot find the test: %v", err)
		os.exit(1)
	}
	// The three scales run at once, then again with the GS back end on its
	// own thread (PS_GST); each one's output is printed in order once all
	// have ended.
	Child :: struct {
		state:     os.Process_State,
		out, errs: []byte,
		perr:      os.Error,
	}
	runs: [6]capture.Run
	started: [6]os.Error
	for &r, i in runs {
		if i < 3 {
			r, started[i] = capture.start({command = {self, fmt.tprint(i + 1)}})
		} else {
			r, started[i] = capture.start({command = {self, fmt.tprint(i - 2), "gst"}})
		}
	}
	children: [6]Child
	for &c, i in children {
		c.perr = started[i]
		if c.perr == nil {
			c.state, c.out, c.errs, c.perr = capture.finish(&runs[i], context.temp_allocator)
		}
	}
	for c, i in children {
		scale := i % 3 + 1
		thread := i < 3 ? "" : ", GS thread"
		state, out, errs, perr := c.state, c.out, c.errs, c.perr
		if i >= 3 && len(errs) > 0 {fmt.eprintfln("gs_hw scale %d, GS thread:", scale)}
		os.write(os.stdout, out)
		os.write(os.stderr, errs)
		switch {
		case perr != nil:
			fail("FAIL gs_hw scale %d%s: cannot run the child: %v", scale, thread, perr)
		case state.exited && state.exit_code == 2:
			os.exit(0) // no Vulkan device, said on stderr
		case state.exited && state.exit_code == 0:
		case:
			fail("FAIL gs_hw scale %d%s: status %d", scale, thread, state.exit_code)
		}
	}
	if failed != 0 {
		os.exit(1)
	}
	fmt.println("ok gs_hw")
}

// One scale: the software rounds, then the GPU rounds against them, with
// the GPU's back end on its own thread for gst. Exits 0 when every case
// matches, 1 when one does not, 2 with no Vulkan device.
@(private = "file")
child :: proc(scale: u32, gst: bool) -> ! {
	gs.state.write = gs.write
	gs.state.transfer = gs.transfer

	for r in 0 ..< ROUNDS {
		for c, i in CASES {
			c.draw()
			want[r][i] = slice.clone(gs.vram[:])
			if c.draw == mid_stream {mid_want[r] = mid_rb}
		}
	}
	// The GPU rounds compare against the software ones: a case both
	// renderers could get wrong alike checks against its reference here.
	same, ref := -1, -1
	for c, i in CASES {
		if c.draw == clut_same_tex0 {same = i}
		if c.draw == clut_same_tex0_ref {ref = i}
	}
	if !slice.equal(want[0][same], want[0][ref]) {
		fmt.eprintfln("FAIL gs_hw scale %d, clut same tex0: software draws differ from clut same tex0 ref", scale)
		os.exit(1)
	}
	fwd, rev := -1, -1
	for c, i in CASES {
		if c.draw == add_wrap {fwd = i}
		if c.draw == add_wrap_rev {rev = i}
	}
	if !slice.equal(want[0][fwd], want[0][rev]) {
		fmt.eprintfln("FAIL gs_hw scale %d, add wrap: software draws differ in reverse order", scale)
		os.exit(1)
	}

	if !gs.hw_init(nil, scale) {
		fmt.eprintln("gs_hw: skip, no Vulkan device")
		os.exit(2)
	}
	if gst && !gs.gst_start() {
		fmt.eprintfln("FAIL gs_hw scale %d: cannot start the GS thread", scale)
		os.exit(1)
	}
	// Every check but tf_hold runs with the TEXFLUSH hold off: the
	// software GS reads local memory as it stands, as the GPU GS does
	// without it.
	gs.probe_hw_tf_off(true)
	for r in 0 ..< ROUNDS {
		for c, i in CASES {
			c.draw()
			sync()
			gs.hw_download()
			if c.draw == mid_stream && !slice.equal(mid_rb, mid_want[r]) {
				fail("FAIL gs_hw scale %d, round %d, mid stream: the readback differs from software's", scale, r + 1)
			}
			// Layer 0's sample point lies off the pixel's centre at scale >
			// 1, which moves a bilinear sample's weights: drawn (the next
			// case starts from what it leaves), compared at scale 1 only.
			if scale > 1 && c.draw == t8_bilinear_csa {
				continue
			}
			for v, a in gs.vram {
				if v != want[r][i][a] {
					fail("FAIL gs_hw scale %d, round %d, %s: word %x %08x, software %08x", scale, r + 1, c.name, a, v, want[r][i][a])
					break
				}
			}
		}
	}
	rescale(scale)
	screen_overflow(scale)
	dec_fresh(scale)
	snap_pages(scale)
	direct_reads(scale)
	tf_hold(scale)
	snap_hoists(scale)
	zpre_count(scale, "zpre always", zpre_always, 0)
	zpre_count(scale, "zpre frame", zpre_frame, ZPRE_PAIRS)
	zpre_count(scale, "zpre frame read", zpre_frame_read, ZPRE_PAIRS)
	zpre_count(scale, "zpre z16", zpre_z16, 2 * ZPRE_PAIRS)
	zpre_count(scale, "zpre z32", zpre_z32, ZPRE_PAIRS)
	zpre_count(scale, "zpre rising", zpre_rising, 2 * ZPRE_PAIRS)
	zpre_count(scale, "zpre never", zpre_never, 3 * ZPRE_PAIRS)
	add_orders(scale)
	add_count(scale, "add wrap", add_wrap, ADD_PRIMS)
	add_count(scale, "add wrap reversed", add_wrap_rev, ADD_PRIMS)
	add_count(scale, "add clamp", add_clamp, ADD_PRIMS)
	add_count(scale, "add alpha", add_alpha, ADD_PRIMS)
	add_count(scale, "add alpha mixed", add_alpha_mixed, ADD_PRIMS)
	add_count(scale, "add z", add_z, ADD_PRIMS)
	add_count(scale, "add gouraud", add_gouraud, 0)
	add_count(scale, "add 16", add_16, 0)
	add_count(scale, "add dither", add_dither, 0)
	add_count(scale, "add z on frame", add_z_frame, 0)
	fill_vs_draw(scale)
	fill_count(scale, "fill strips", fill_strips, FILL_STRIPS)
	fill_count(scale, "fill fallbacks", fill_fallbacks, 0)
	own_vs_snap(scale, "own pixel", own_pixel)
	own_vs_snap(scale, "own pixel t4hh", own_t4hh)
	own_vs_snap(scale, "own pixel t8h", own_t8h)
	own_vs_snap(scale, "own pixel region", own_region)
	// Region out: the tiles on row or column 0 (9 of 25, 2 triangles each,
	// every pass) hold a vertex at texel 0.5 or 0.57, outside the region.
	own_copied(scale, "own pixel region out", own_region_out, OWN_PASSES * 9 * 2)
	own_copied(scale, "own pixel region q", own_region_q, OWN_PASSES * 25 * 2)
	own_copied(scale, "own pixel region repeat", own_region_rep, OWN_PASSES * 25 * 2)
	own_vs_snap(scale, "own pixel sprite edge", own_sprite_edge, OWN_PRIMS / 2)
	// Sprite over: the tiles on the right column or bottom row (9 of 25, one
	// sprite each, every pass) cover pixel 199, past the region.
	own_copied(scale, "own pixel sprite over", own_sprite_over, OWN_PASSES * 9, OWN_PRIMS / 2)
	own_vs_snap(scale, "own pixel scissor", own_scissor)
	own_copied(scale, "own pixel texture out", own_tex_out, OWN_PASSES * 16 * 2)
	// Cut: hw_draw drops the tiles no pixel of SCISSOR 119 reaches. prim_box
	// keeps a margin, so the tiles from 120 stay: 16 of 25.
	own_vs_snap(scale, "own pixel cut", own_cut, OWN_PASSES * 16 * 2)
	// Sprite half: the tiles on the left column or top row (9 of 25).
	own_copied(scale, "own pixel sprite half", own_sprite_half, OWN_PASSES * 9, OWN_PRIMS / 2)
	os.exit(failed != 0 ? 1 : 0)
}

// The scale changed while running (hw_rescale): refused while a snapshot is
// kept (some cases leave one), then local memory as the software GS has it
// before and after, the last round's cases against software's again at the new
// scale, and the same back at this one. A change refused otherwise ends the
// test: the checks after this one count on the scale they are given.
@(private = "file")
rescale :: proc(scale: u32) {
	if gs.hw_rescale(0) || gs.hw_rescale(9) {
		fmt.eprintfln("FAIL gs_hw scale %d, rescale: 0 or 9 taken", scale)
		os.exit(1)
	}
	last := ROUNDS - 1
	for to in ([2]u32{scale % 3 + 1, scale}) {
		sync()
		if gs.hw_rescale(to) {
			fmt.eprintfln("FAIL gs_hw scale %d, rescale to %d: taken with a snapshot kept", scale, to)
			os.exit(1)
		}
		gs.probe_hw_snaps_free()
		if !gs.hw_rescale(to) {
			fmt.eprintfln("FAIL gs_hw scale %d, rescale to %d: refused", scale, to)
			os.exit(1)
		}
		gs.hw_download()
		if !slice.equal(gs.vram[:], want[last][len(CASES) - 1]) {
			fail("FAIL gs_hw scale %d, rescale to %d: local memory changed", scale, to)
		}
		for c, i in CASES {
			c.draw()
			sync()
			gs.hw_download()
			if to > 1 && c.draw == t8_bilinear_csa {
				continue // as in the rounds above
			}
			if !slice.equal(gs.vram[:], want[last][i]) {
				fail("FAIL gs_hw scale %d, rescale to %d, %s: differs from software", scale, to, c.name)
			}
		}
		display_on()
		sync()
		gs.scanout()
		if _, w, h := gs.hw_screen(); w != W * int(to) || h != H * int(to) {
			fail("FAIL gs_hw scale %d, rescale to %d: a %dx%d picture", scale, to, w, h)
		}
	}
	rescale_decoded(scale)
}

// Two textures decoded one after the other, the scale changed, then both drawn
// again, the later one first: a decoded copy left where it was would write the
// layers it gains over the other's. Each texture is one colour and each box
// drawn two whole pages of the frame, so every layer of those holds it.
@(private = "file")
rescale_decoded :: proc(scale: u32) {
	N :: 64
	Texture :: struct {
		tbp:  u64,
		rgba: u32,
	}
	a, b := Texture{400 * 32, 0x802040c0}, Texture{402 * 32, 0x80c08020}
	box :: proc(t: Texture, column: u64) {
		setup(4 << 16, 0x100 | ZMSK, 0, 0, tex0(t.tbp, 1, 6, 6))
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, 8 | 8 << 16) // UV
		gs.gs_write(0x05, column * N << 4 | 1 << 32) // XYZ2
		gs.gs_write(0x03, N << 4 + 8 | (N << 4 + 8) << 16)
		gs.gs_write(0x05, (column + 1) * N << 4 | (N << 4) << 16 | 1 << 32)
	}
	px := make([]u32, N * N, context.temp_allocator)
	layer := make([]u32, gs.VRAM_WORDS, context.temp_allocator)
	for to in ([2]u32{scale % 3 + 1, scale}) {
		for t in ([2]Texture{a, b}) {
			slice.fill(px, t.rgba)
			gs.gs_write(0x50, t.tbp << 32 | 1 << 48) // BITBLTBUF
			gs.gs_write(0x51, 0) // TRXPOS
			gs.gs_write(0x52, N | N << 32) // TRXREG
			gs.gs_write(0x53, 0) // TRXDIR: host to local
			gs.gs_image(slice.to_bytes(px))
			box(t, 0)
		}
		sync()
		gs.probe_hw_snaps_free()
		if !gs.hw_rescale(to) {
			fmt.eprintfln("FAIL gs_hw scale %d, decoded, rescale to %d: refused", scale, to)
			os.exit(1)
		}
		drawn := [4]Texture{b, a, b, a}
		for t, i in drawn {box(t, u64(i))}
		for l in 0 ..< to * to {
			gs.probe_hw_layer(l, layer)
			for t, i in drawn {
				for page in ([2]int{i, i + W / 64}) {
					for v in layer[page * 2048:][:2048] {
						if v != t.rgba {
							fail("FAIL gs_hw scale %d, decoded, rescale to %d: layer %d, box %d %08x, want %08x", scale, to, l, i, v, t.rgba)
							break
						}
					}
				}
			}
		}
	}
}

// Show the frame at block 0, W x H.
@(private = "file")
display_on :: proc() {
	set_priv :: proc(off: u32, v: u64) {(^u64)(&mem.gsregs[off])^ = v}
	set_priv(0x00, 1) // PMODE: circuit 1
	set_priv(0x20, 0) // SMODE2: progressive
	set_priv(0x70, W / 64 << 9) // DISPFB1: block 0, PSMCT32
	set_priv(0x80, (W - 1) << 32 | (H - 1) << 44) // DISPLAY1
}

// The screen read after a ring overflow is still the last frame put out:
// one overflow moves recording into the slot that holds that frame's scan.
@(private = "file")
screen_overflow :: proc(scale: u32) {
	display_on()
	picture(0, W / 64, W, H, 0, 1)
	sync()
	gs.scanout()
	picture(0, W / 64, W, H, 0, 2)
	sync()
	gs.scanout()
	px, _, _ := gs.hw_screen()
	shown := slice.clone(px, context.temp_allocator)
	// 50000 sprites of 6 vertices: one overflow of the 1 << 18 vertex ring,
	// drawn at page 200, away from the shown buffer.
	gs.gs_write(0x4c, 200 | W / 64 << 16) // FRAME_1
	gs.gs_write(0x4e, 0x100 | ZMSK) // ZBUF_1
	gs.gs_write(0x47, 0) // TEST_1
	for i in 0 ..< u64(50000) {
		x, y := i % W, i / W % H
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, 0x80000000 | i)
		gs.gs_write(0x05, (x << 4) | (y << 4) << 16) // XYZ2
		gs.gs_write(0x05, (x + 1) << 4 | ((y + 1) << 4) << 16)
	}
	sync()
	px, _, _ = gs.hw_screen()
	if !slice.equal(px, shown) {
		fail("FAIL gs_hw scale %d, screen after overflow: not the last frame put out", scale)
	}
}

// Rows 28 k .. 28 k + 27 of the frame (k < 8), from texel rows 0..27 of
// TEX0 tex as it stands: one sprite, z = k + 1.
@(private = "file")
clut_band :: proc(k: u64, tex: u64) {
	gs.gs_write(0x06, tex) // TEX0_1: the load
	band_draw(k)
}

// Band k of clut_band with no TEX0 write: context 1 as it stands.
@(private = "file")
band_draw :: proc(k: u64) {
	BAND :: 28
	gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST, CTXT 1
	gs.gs_write(0x01, 0x80808080)
	gs.gs_write(0x03, 8 | 8 << 16) // UV
	gs.gs_write(0x05, (k * BAND << 4) << 16 | (k + 1) << 32) // XYZ2 (0, 28 k)
	gs.gs_write(0x03, W << 4 + 8 | (BAND << 4 + 8) << 16)
	gs.gs_write(0x05, W << 4 | ((k + 1) * BAND << 4) << 16 | (k + 1) << 32) // XYZ2 (W, 28 k + 28)
}

// A 256 x 64 PSMT8 texture at page 128, its CLD = 1 TEX0 for a CT32 CSM1
// CLUT at block cbp (PSMT4 and entries csa * 16 up when t4; a CT16 CSM2
// CLUT, from where TEXCLUT says, when csm2).
@(private = "file")
clut_tex :: proc(cbp: u64, t4 := false, csa: u64 = 0, csm2 := false) -> u64 {
	t: u64 = 128 * 32 | 4 << 14 | (t4 ? PSMT4 : PSMT8) << 20 | 8 << 26 | 6 << 30 | 1 << 34 | 1 << 35 | cbp << 37 | csa << 56 | 1 << 61
	return csm2 ? t | PSMCT16 << 51 | 1 << 55 : t
}

// TEX0 tex with CLD = 0: no CLUT load, the draw uses the CLUT as it stands.
@(private = "file")
no_load :: proc(tex: u64) -> u64 {return tex &~ (7 << 61)}

// The same CLUT load before each band, from a 16 x 16 source on page 300:
// (a) nothing written between, (c) the source uploaded again.
@(private = "file")
clut_repeat :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(128 * 32, 4, W, 64, PSMT8)
	picture(CBP, 1, 16, 16)
	t := clut_tex(CBP)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	clut_band(0, t)
	clut_band(1, t) // (a)
	picture(CBP, 1, 16, 16, 0, 1) // (c)
	clut_band(2, t)
}

// (b) The same CLUT load around a sprite drawn over half its source.
@(private = "file")
clut_drawn :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16, 0, 2)
	t := clut_tex(CBP)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	clut_band(0, t)
	gs.gs_write(0x4c, 300 | 1 << 16) // FRAME_1: page 300, 64 wide
	gs.gs_write(0x00, 6) // PRIM: SPRITE, flat
	gs.gs_write(0x01, 0x80402010)
	gs.gs_write(0x05, 0) // XYZ2 (0, 0)
	gs.gs_write(0x05, 8 << 4 | (16 << 4) << 16) // XYZ2 (8, 16)
	gs.gs_write(0x4c, 4 << 16) // FRAME_1 back
	clut_band(1, t)
}

// (b) The CLUT in the frame itself, rows 192..207 (page 24): band 6 (rows
// 168..195) draws over it after the load before it, then band 7 loads it.
@(private = "file")
clut_in_frame :: proc() {
	picture(0, 4, W, 256)
	t := clut_tex(24 * 32)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	for k in 4 ..< u64(8) {clut_band(k, t)}
}

// (d) Partial loads: a PSMT8 load, a PSMT4 load into entries 16..31 from
// page 302, the same at entries 32..47 (only CSA differs), the PSMT8 load
// again.
@(private = "file")
clut_partial :: proc() {
	CBP, CBP4 :: 9600, 9664
	picture(0, 4, W, 256)
	picture(CBP4, 1, 8, 2)
	t, t4, t4b := clut_tex(CBP), clut_tex(CBP4, true, 1), clut_tex(CBP4, true, 2)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	clut_band(0, t)
	clut_band(1, t4)
	clut_band(2, t4b)
	clut_band(3, t)
	clut_band(4, t4b)
}

// (c) A CT16 CSM2 CLUT, one 256-entry row of a 256-wide buffer at page
// 300: loaded, repeated, its row uploaded again, then row 1 (COV 1, another
// key), then row 0 again.
@(private = "file")
clut_csm2 :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(128 * 32, 4, W, 64, PSMT8)
	picture(CBP, 4, 256, 2, PSMCT16)
	t := clut_tex(CBP, csm2 = true)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	gs.gs_write(0x1c, 4) // TEXCLUT: CBW 4, COU 0, COV 0
	clut_band(0, t)
	clut_band(1, t)
	picture(CBP, 4, 256, 1, PSMCT16, 3)
	clut_band(2, t)
	gs.gs_write(0x1c, 4 | 1 << 12) // COV 1
	clut_band(3, t)
	gs.gs_write(0x1c, 4)
	clut_band(4, t)
}

// (b) The same CLUT load around a sprite that writes only depth, all of
// page 300 (the CLUT's source) as the Z buffer.
@(private = "file")
clut_z :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16, 0, 4)
	t := clut_tex(CBP)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	clut_band(0, t)
	gs.gs_write(0x4c, 4 << 16 | 0xffffffff << 32) // FRAME_1: every bit masked
	gs.gs_write(0x4e, 300) // ZBUF_1: page 300, Z32, written
	gs.gs_write(0x47, 1 << 16 | 1 << 17) // TEST_1: ZTE, ZTST ALWAYS
	gs.gs_write(0x00, 6) // PRIM: SPRITE, flat
	gs.gs_write(0x01, 0x80402010)
	gs.gs_write(0x05, 0x5a5a1234 << 32) // XYZ2 (0, 0)
	gs.gs_write(0x05, 64 << 4 | (32 << 4) << 16 | 0x5a5a1234 << 32) // XYZ2 (64, 32)
	gs.gs_write(0x4c, 4 << 16)
	gs.gs_write(0x4e, 0x100 | ZMSK)
	gs.gs_write(0x47, 0)
	clut_band(1, t)
}

// The GS's save state regions and, on the GPU, its snapshot.
@(private = "file")
snap_parts: [dynamic][]u8

@(private = "file")
snap_saved: [dynamic][]u8

@(private = "file")
SNAP_ID :: 7

@(private = "file")
snap_save :: proc() {
	sync()
	clear(&snap_parts)
	clear(&snap_saved)
	gs.snap_regions(proc(b: []u8, _: string, _: ^runtime.Type_Info) {append(&snap_parts, b)})
	for b in snap_parts {append(&snap_saved, slice.clone(b, context.temp_allocator))}
	if gs.hw_on {gs.hw_snap_save(SNAP_ID)}
}

@(private = "file")
snap_load :: proc() {
	sync()
	for b, i in snap_parts {copy(b, snap_saved[i])}
	// What the GS snap hook does on a load (gs_snap, regs.odin): the texture
	// cache drops its entries. Its ctx_gen bump is left to the TEX0 write of
	// each draw after a load.
	gs.tc_flush()
	if gs.hw_on {gs.hw_snap_load(SNAP_ID)}
}

// A state file's save and load (core/state_file.odin): the GS's regions as
// snap_save takes them and, on the GPU, hw_state_put and hw_state_get; the
// load does what the GS snap hook does, as snap_load.
@(private = "file")
state_file: [dynamic]u8

@(private = "file")
state_save :: proc() {
	sync()
	clear(&snap_parts)
	clear(&snap_saved)
	gs.snap_regions(proc(b: []u8, _: string, _: ^runtime.Type_Info) {append(&snap_parts, b)})
	for b in snap_parts {append(&snap_saved, slice.clone(b, context.temp_allocator))}
	clear(&state_file)
	if gs.hw_on {gs.hw_state_put(&state_file)}
}

@(private = "file")
state_load :: proc() {
	sync()
	for b, i in snap_parts {copy(b, snap_saved[i])}
	gs.tc_flush()
	if gs.hw_on {
		pos := 0
		gs.hw_state_get(state_file[:], &pos)
	}
}

// A load, a save state, a load of another source with the same key, the
// state loaded back, then a draw with no load: it must use the CLUT the
// state holds, not the last load's.
@(private = "file")
clut_snap :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16, 0, 5)
	t := clut_tex(CBP)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	clut_band(0, t)
	snap_save()
	picture(CBP, 1, 16, 16, 0, 6)
	clut_band(1, t)
	snap_load()
	clut_band(2, no_load(t))
}

// Two loads a frame apart, then a draw with no load in the next frame: on
// the GPU each frame has a slot of its own, and the CLUT copy in the first
// slot's ring is of the first load.
@(private = "file")
clut_frame :: proc() {
	CBP :: 9600 // page 300
	picture(0, 4, W, 256)
	picture(CBP, 1, 16, 16, 0, 7)
	t := clut_tex(CBP)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, t)
	clut_band(0, t)
	sync()
	gs.scanout()
	picture(CBP, 1, 16, 16, 0, 8)
	clut_band(1, t)
	sync()
	gs.scanout()
	clut_band(2, no_load(t))
}

// CLUT sources for the hit cases: two PSMT8 (256 entries) and two PSMT4 (16)
// CT32 CSM1 tables on pages 300..303.
@(private = "file")
HA, HB, H4, H4B :: 9600, 9632, 9664, 9696

@(private = "file")
hit_setup :: proc(salt: u32) {
	picture(0, 4, W, 256)
	picture(128 * 32, 4, W, 64, PSMT8)
	picture(HA, 1, 16, 16, 0, salt)
	picture(HB, 1, 16, 16, 0, salt + 1)
	picture(H4, 1, 8, 2, 0, salt + 2)
	picture(H4B, 1, 8, 2, 0, salt + 3)
	setup(4 << 16, 0x100 | ZMSK, 0, 0, clut_tex(HA))
}

// PSMT8 loads A, B, A again (a hit), each drawn.
@(private = "file")
clut_hit :: proc() {
	hit_setup(10)
	a, b := clut_tex(HA), clut_tex(HB)
	clut_band(0, a)
	clut_band(1, b)
	clut_band(2, a)
	clut_band(3, b)
}

// A PSMT4 load at entries 16..31, a PSMT8 load, the PSMT4 load again (a
// hit, its copy exact in 16..31 only), then draws with no load reading
// entries 32..47 and all 256: both must read the PSMT8 load's entries.
@(private = "file")
clut_hit_window :: proc() {
	hit_setup(20)
	t4, b := clut_tex(H4, true, 1), clut_tex(HB)
	clut_band(0, t4)
	clut_band(1, b)
	clut_band(2, t4)
	clut_band(3, no_load(clut_tex(H4, true, 2)))
	clut_band(4, t4)
	clut_band(5, no_load(b))
}

// A PSMT8 load A, a PSMT4 load at 16..31, A again (a hit), a save state;
// then B, the PSMT4 load, B again (a hit, pending at the restore), the
// state loaded back, and a draw with no load of entries 16..31: the saved
// CLUT has A's there, and B's hit is not replayed over it. Before the
// restore A's source is written and A loaded from it; after, A is loaded
// again from the source as saved: not a hit on the copy of the written one.
@(private = "file")
clut_hit_snap :: proc() {
	hit_setup(30)
	a, t4 := clut_tex(HA), clut_tex(H4, true, 1)
	clut_band(0, a)
	clut_band(1, t4)
	clut_band(2, a)
	snap_save()
	b := clut_tex(HB)
	clut_band(3, b)
	clut_band(4, t4)
	clut_band(5, b)
	picture(HA, 1, 16, 16, 0, 34)
	clut_band(3, a)
	clut_band(4, t4)
	snap_load()
	clut_band(6, no_load(t4))
	clut_band(7, a)
}

// A PSMT8 load, a PSMT4 load at 16..31, the PSMT8 load again (a hit), then
// enough sprites to overflow the vertex ring, then a draw with no load of
// entries 16..31: the new slot's CLUT has the hit's.
@(private = "file")
clut_hit_overflow :: proc() {
	hit_setup(40)
	a, t4 := clut_tex(HA), clut_tex(H4, true, 1)
	clut_band(0, a)
	clut_band(1, t4)
	clut_band(2, a)
	gs.gs_write(0x4c, 200 | 4 << 16) // FRAME_1: page 200
	for i in 0 ..< u64(50000) {
		x, y := i % W, i / W % H
		gs.gs_write(0x00, 6) // PRIM: SPRITE, flat
		gs.gs_write(0x01, 0x80000000 | i)
		gs.gs_write(0x05, (x << 4) | (y << 4) << 16) // XYZ2
		gs.gs_write(0x05, (x + 1) << 4 | ((y + 1) << 4) << 16)
	}
	gs.gs_write(0x4c, 4 << 16)
	clut_band(3, no_load(t4))
}

// Loads A, B (PSMT8) and a PSMT4 load at 16..31, then hits A, B, A over
// one another (A last, though its first hit came first), then a PSMT4 load at 32..47 (a dispatch, the hits replayed
// before it), then a draw with no load of entries 16..31: A's, the last
// hit over them.
@(private = "file")
clut_hit_order :: proc() {
	hit_setup(50)
	a, b, t4 := clut_tex(HA), clut_tex(HB), clut_tex(H4, true, 1)
	clut_band(0, a)
	clut_band(1, b)
	clut_band(2, t4)
	clut_band(3, a)
	clut_band(4, b)
	clut_band(5, a)
	clut_band(6, clut_tex(H4B, true, 2))
	clut_band(0, no_load(t4))
}

// PSMT8 loads A, B, A again (a hit), A's source written, then draws with no
// load of entries 320..335 (past the hit's: a whole copy) and all 256: both
// read A's entries as loaded, not as written after.
@(private = "file")
clut_hit_src :: proc() {
	hit_setup(60)
	a, b := clut_tex(HA), clut_tex(HB)
	clut_band(0, a)
	clut_band(1, b)
	clut_band(2, a)
	picture(HA, 1, 16, 16, 0, 64)
	clut_band(3, no_load(clut_tex(H4, true, 20)))
	clut_band(4, no_load(a))
}

// A PSMT8 load A, a PSMT4 load at 16..31, A again (a hit), a save state,
// then a draw with no load of entries 16..31: the save brought A's hit into
// the CLUT before it, and the draw after reads the CLUT as saved.
@(private = "file")
clut_hit_save :: proc() {
	hit_setup(70)
	a, t4 := clut_tex(HA), clut_tex(H4, true, 1)
	clut_band(0, a)
	clut_band(1, t4)
	clut_band(2, a)
	snap_save()
	clut_band(3, no_load(t4))
}

// PSMT8 loads A at entries 496..511 and 0..239, B at 0..255, A again (a
// hit), then draws with no load of entries 496..511, 0..15 (in the hit's
// range across 511), 240..255 (past it: a whole copy, the hit replayed) and
// all 256 from 496.
@(private = "file")
clut_hit_wrap :: proc() {
	hit_setup(80)
	a, b := clut_tex(HA, false, 31), clut_tex(HB)
	clut_band(0, a)
	clut_band(1, b)
	clut_band(2, a)
	clut_band(3, no_load(clut_tex(H4, true, 31)))
	clut_band(4, no_load(clut_tex(H4, true, 0)))
	clut_band(5, no_load(clut_tex(H4, true, 15)))
	clut_band(6, no_load(a))
}

// PSMT4 loads at entries 0..15 up to 256..271 (17 keys), a PSMT8 load over
// 256..511, then the 17 again: 16 hits pend, the 17th is a dispatch. Then a
// draw with no load of 256..511 (past the last load's entries): the 17th
// load's entries, then the PSMT8 load's.
@(private = "file")
clut_hit_full :: proc() {
	hit_setup(90)
	for csa in u64(0) ..= 16 {gs.gs_write(0x06, clut_tex(H4, true, csa))}
	gs.gs_write(0x06, clut_tex(HB, false, 16))
	for csa in u64(0) ..= 16 {gs.gs_write(0x06, clut_tex(H4, true, csa))}
	clut_band(0, no_load(clut_tex(HA, false, 16)))
	clut_band(1, no_load(clut_tex(HA)))
}

// PSMT4 load at 16..31 and PSMT8 load B (TEX0_1), then the PSMT4 load again
// through TEX0_2 (a hit), then a context 1 draw with no TEX0_1 write of all
// 256 entries (past the hit's): B's, the hit's at 16..31.
@(private = "file")
clut_hit_ctx2 :: proc() {
	hit_setup(100)
	t4, b := clut_tex(H4, true, 1), clut_tex(HB)
	clut_band(0, t4)
	clut_band(1, b)
	gs.gs_write(0x07, t4) // TEX0_2
	band_draw(2)
}

// TEX0_2 loads B, TEX0_1 loads A and draws, then TEX0_2 is written again
// with the value it holds (a load of B, a hit) and context 1 draws with no
// TEX0_1 write: B's entries. The registers are unchanged, so only the
// load's ctx_gen bump (clut_load) moves the drawn state (the GPU's CLUT
// copy, the software texture cache's tiles) off A's entries. Both renderers
// would keep them alike without it, so child checks the software result
// against clut_same_tex0_ref, whose second write also changes context 2's
// TFX.
@(private = "file")
clut_same_tex0 :: proc() {same_tex0(0)}

@(private = "file")
clut_same_tex0_ref :: proc() {same_tex0(1 << 36)}

@(private = "file")
same_tex0 :: proc(tfx: u64) {
	hit_setup(150)
	a, b := clut_tex(HA), clut_tex(HB)
	gs.gs_write(0x07, b) // TEX0_2
	clut_band(0, a)
	gs.gs_write(0x07, b ~ tfx) // TEX0_2: B again
	band_draw(1)
}

// The clut pass cases keep CLUT loads inside one render pass, which the GPU
// GS queues and runs ahead of the pass's draws (hw_close_pass).

// Three loads of new keys in one pass, each drawn, then a draw with no load:
// each draw must read the copy of the load before it in GS order, not a
// later load's.
@(private = "file")
clut_pass :: proc() {
	hit_setup(30)
	clut_band(0, clut_tex(HA))
	clut_band(1, clut_tex(HB))
	clut_band(2, clut_tex(H4, true, 1))
	clut_band(3, no_load(clut_tex(HA)))
}

// After a draw, loads with no draw between that build on each other in one
// pass: a CT16 CSM2 row (all 256 entries), PSMT4 loads at 16..31 and 32..47,
// then one at 16..31 from another source; a draw with no load reads all 256.
@(private = "file")
clut_chain :: proc() {
	CS :: 9728 // pages 304..307: a 256-wide CT16 buffer, two rows
	hit_setup(40)
	picture(CS, 4, 256, 2, PSMCT16, 44)
	gs.gs_write(0x1c, 4 | 1 << 12) // TEXCLUT: CBW 4, COU 0, COV 1
	clut_band(0, clut_tex(HA))
	gs.gs_write(0x06, clut_tex(CS, csm2 = true))
	gs.gs_write(0x06, clut_tex(H4, true, 1))
	gs.gs_write(0x06, clut_tex(H4B, true, 2))
	gs.gs_write(0x06, clut_tex(H4B, true, 1))
	clut_band(1, no_load(clut_tex(HA)))
	gs.gs_write(0x1c, 4)
}

// In one pass: a load and its draw, a sprite over the next load's source
// (page 301), that load (its source drawn earlier in the pass, so the pass
// must end before it), and a hit on the first load.
@(private = "file")
clut_pass_drawn :: proc() {
	hit_setup(45)
	clut_band(0, clut_tex(HA))
	gs.gs_write(0x4c, 301 | 1 << 16) // FRAME_1: page 301, 64 wide
	gs.gs_write(0x00, 6) // PRIM: SPRITE, flat
	gs.gs_write(0x01, 0x80402010)
	gs.gs_write(0x05, 0) // XYZ2 (0, 0)
	gs.gs_write(0x05, 8 << 4 | (16 << 4) << 16) // XYZ2 (8, 16)
	gs.gs_write(0x4c, 4 << 16) // FRAME_1 back
	clut_band(1, clut_tex(HB))
	clut_band(2, clut_tex(HA))
}

// Loads left in an open pass at a save state: a PSMT4 load drawn, a hit on
// it pending, a new PSMT4 load queued with no draw; the save must hold both.
// Then that source uploaded again and loaded, the state loaded back, and a
// draw with no load of all 256 entries. save and load are snap_save and
// snap_load, or a state file's (state_save, state_load); salt differs per
// case, so a restore of the CLUT state the case started from shows.
@(private = "file")
clut_pass_restore :: proc(save, load: proc(), salt: u32) {
	hit_setup(salt)
	clut_band(0, clut_tex(HB))
	clut_band(1, clut_tex(H4B, true, 2))
	clut_band(2, clut_tex(HA))
	gs.gs_write(0x06, clut_tex(H4B, true, 2)) // a hit, pending
	gs.gs_write(0x06, clut_tex(H4, true, 1)) // queued behind band 2
	save()
	picture(H4, 1, 8, 2, 0, salt + 5)
	gs.gs_write(0x06, clut_tex(H4, true, 1))
	load()
	clut_band(3, no_load(clut_tex(HA)))
}

@(private = "file")
clut_pass_snap :: proc() {clut_pass_restore(snap_save, snap_load, 50)}

@(private = "file")
clut_pass_state :: proc() {clut_pass_restore(state_save, state_load, 70)}

// Loads left in an open pass at a frame's end: a load queued behind a draw
// and a hit pending after it, then a draw with no load in the next frame (a
// new slot on the GPU, which starts from clut_cur alone).
@(private = "file")
clut_pass_frame :: proc() {
	hit_setup(60)
	clut_band(0, clut_tex(HA))
	clut_band(1, clut_tex(H4B, true, 2))
	clut_band(2, clut_tex(HB))
	gs.gs_write(0x06, clut_tex(H4B, true, 2)) // a hit, pending
	gs.gs_write(0x06, clut_tex(H4, true, 1)) // queued behind band 2
	gs.gs_write(0x06, clut_tex(H4B, true, 2)) // a hit, pending at the end
	sync()
	gs.scanout()
	clut_band(3, no_load(clut_tex(HA)))
}

// The clut run cases keep loads in one run of the GPU GS (hw_clut_run), whose
// tables it resolves on the host (hw_clut_list).

// In one run: A, a PSMT4 load at 16..31, B, A again (a hit on a copy made in
// the run), a PSMT4 load at 32..47 (the hit goes in before it), then draws
// with no load of 16..31 (A's) and all 256.
@(private = "file")
clut_run_pend :: proc() {
	hit_setup(110)
	a := clut_tex(HA)
	clut_band(0, a)
	clut_band(1, clut_tex(H4, true, 1))
	clut_band(2, clut_tex(HB))
	clut_band(3, a)
	clut_band(4, clut_tex(H4B, true, 2))
	clut_band(5, no_load(clut_tex(H4, true, 1)))
	clut_band(6, no_load(a))
}

// In one run, loads over one another (the later wins): A at 496..511 and
// 0..239, B at 0..255, PSMT4 loads at 16..31 from two sources, A at
// 256..511; draws between read the tables across 511.
@(private = "file")
clut_run_overlap :: proc() {
	hit_setup(120)
	gs.gs_write(0x06, clut_tex(HA, false, 31))
	clut_band(0, clut_tex(HB))
	gs.gs_write(0x06, clut_tex(H4, true, 1))
	clut_band(1, clut_tex(H4B, true, 1))
	clut_band(2, no_load(clut_tex(HA, false, 31)))
	clut_band(3, clut_tex(HA, false, 16))
	clut_band(4, no_load(clut_tex(HB, false, 31)))
	clut_band(5, no_load(clut_tex(HB)))
}

// In one run, CT16 CSM2 loads (256 entries from COU 0; 16 at 48..63 from COU
// 2) among CSM1 PSMT4 and PSMT8 loads, each drawn, then a draw of all 256.
@(private = "file")
clut_run_csm2 :: proc() {
	CS :: 9728 // pages 304..307: a 256-wide CT16 buffer, two rows
	hit_setup(130)
	picture(CS, 4, 256, 2, PSMCT16, 134)
	gs.gs_write(0x1c, 4 | 1 << 12) // TEXCLUT: CBW 4, COU 0, COV 1
	clut_band(0, clut_tex(CS, csm2 = true))
	clut_band(1, clut_tex(H4, true, 1))
	gs.gs_write(0x1c, 4 | 2 << 6) // COU 2, COV 0
	clut_band(2, clut_tex(CS, true, 3, csm2 = true))
	clut_band(3, clut_tex(HA, false, 16))
	clut_band(4, no_load(clut_tex(HB)))
	clut_band(5, no_load(clut_tex(HB, false, 24)))
	gs.gs_write(0x1c, 4)
}

// A and a PSMT4 load at 16..31 drawn, then the pass ended (a load whose
// source the pass drew); in the next run A again (a hit on a copy made
// before the run), a PSMT4 load at 32..47 (the hit goes in before it), then
// draws with no load of 16..31 (A's) and all 256.
@(private = "file")
clut_run_prior :: proc() {
	hit_setup(140)
	a := clut_tex(HA)
	clut_band(0, a)
	clut_band(1, clut_tex(H4, true, 1))
	gs.gs_write(0x4c, 301 | 1 << 16) // FRAME_1: page 301 (HB), 64 wide
	gs.gs_write(0x00, 6) // PRIM: SPRITE, flat
	gs.gs_write(0x01, 0x80402010)
	gs.gs_write(0x05, 0) // XYZ2 (0, 0)
	gs.gs_write(0x05, 8 << 4 | (16 << 4) << 16) // XYZ2 (8, 16)
	gs.gs_write(0x4c, 4 << 16) // FRAME_1 back
	clut_band(2, clut_tex(HB))
	clut_band(3, a)
	clut_band(4, clut_tex(H4B, true, 2))
	clut_band(5, no_load(clut_tex(H4, true, 1)))
	clut_band(6, no_load(a))
}

// n loads of new keys in one run, each drawn, PSMT4 and PSMT8 mixed, then a
// draw with no load: n copies. Five sources (two more PSMT4 tables on pages
// 304, 305) at csa 0..31 give up to 160 keys.
@(private = "file")
clut_run_loads :: proc(salt: u32, n: u64) {
	assert(n <= 5 * 32)
	hit_setup(salt)
	picture(9728, 1, 8, 2, 0, salt + 4)
	picture(9760, 1, 8, 2, 0, salt + 5)
	srcs := [5]u64{H4, H4B, HA, 9728, 9760}
	for q in u64(0) ..< n {
		src := srcs[q % 5]
		clut_band(q % 8, clut_tex(src, src != HA, q / 5))
	}
	clut_band(0, no_load(clut_tex(HA)))
}

// More copies in one run than the host resolves (CLUT_OUTS): the run takes
// the serial walk.
@(private = "file")
clut_run_cap :: proc() {clut_run_loads(150, gs.CLUT_OUTS + 8)}

// 100 copies in one run, past the 64 the host once resolved but within
// CLUT_OUTS: the run takes the list path, every copy past 64 included.
@(private = "file")
clut_run_list :: proc() {
	#assert(100 <= gs.CLUT_OUTS)
	clut_run_loads(160, 100)
}

// After a state's first primitive writes its frame and depth pages, the
// texture's lookup stands only if those writes missed the texture's pages:
// a texture away from both keeps hw_state's fast path; one on the frame's
// pages, or on the depth buffer's, must look again (a decoded copy is
// decoded again before each primitive, an undecoded one copied again).
@(private = "file")
dec_fresh :: proc(scale: u32) {
	TBP :: 400 * 32 // page 400, away from the frame and depth buffer
	ZTE_ALWAYS :: 1 << 16 | 1 << 17
	Fresh :: struct {
		name:            string,
		tbp, zbuf, test: u64,
		want:            bool,
	}
	cases := [?]Fresh {
		{"apart", TBP, 0x100 | ZMSK, 0, true},
		{"on the frame", 0, 0x100 | ZMSK, 0, false},
		{"on the depth buffer", TBP, 400, ZTE_ALWAYS, false},
	}
	for c in cases {
		picture(c.tbp, 4, W, 256)
		setup(4 << 16, c.zbuf, c.test, 0, tex0(c.tbp, 4, 8, 8))
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, 8 | 8 << 16) // UV
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x03, W << 4 + 8 | (H << 4 + 8) << 16)
		gs.gs_write(0x05, W << 4 | (H << 4) << 16 | 1 << 32) // XYZ2 (W, H)
		if got := gs.probe_hw_dec_fresh(); got != c.want {
			fail("FAIL gs_hw scale %d, texture %s: lookup stands %v after the first primitive, want %v", scale, c.name, got, c.want)
		}
	}
}

// Whether a state reads its texture from hw_snap's copy, and how many pages
// the passes after the first copy, with no primitive reading in place
// (gs/gpu.odin snap_direct): those an earlier primitive wrote, and
// no others. A sprite marks the pixels it covers, rows 0..31: pages 0..3.
// Earlier draw reads texel rows 0..32 (nearest, the UV box's own texels),
// meeting pages 0..3 written, 4 a pass; earlier draw repeat reads the
// texture's 128 columns of them, pages 0 and 1. Pages no primitive writes
// are copied in the first pass only. Mip level 1 on the frame is copied
// each pass; levels apart from the frame not at all. Box far copies only
// the written pages of each sprite's UV box: rows 0..32 and 128..160 meet
// those written in rows 0..31 and 128..159, pages 0..3 and 16..19, 8 a
// pass; copying every written page took 36. Box far lod 0 copies as box
// far. Box far lod 1 copies the written pages of the level 1 box, rows
// 0..16 and 64..80 at half width: pages 0, 1, 8 and 9, 4 a pass. With a
// texel and a pixel of margin (bilinear, or before nearest boxes) these
// took 8 to 16, 20 and 6. Box blocks copies nothing
// after the first pass: the blocks it reads miss those written; box blocks
// near copies page 0 a pass. Box region repeat copies page 0, then page 5,
// 2 a pass; copying the whole texture's written pages took more. Shuffle
// columns copies page 0 a pass: its last read meets the blocks the pass
// wrote but none of their columns (copied twice a pass by blocks).
@(private = "file")
snap_pages :: proc(scale: u32) {
	Snap :: struct {
		name:     string,
		setup:    proc(),
		pass:     proc(p: u64),
		snapped:  bool,
		lo, hi:   u64,
	}
	N :: u64(PASSES - 1)
	cases := [?]Snap {
		{"earlier draw", earlier_setup, copy_rows, true, 4 * N, 4 * N},
		{"earlier draw repeat", earlier_repeat_setup, copy_rows, true, 2 * N, 2 * N},
		{"untouched", untouched_setup, copy_rows, true, 0, 0},
		{"mip on frame", proc() {mip_setup(100 * 32)}, mip_pass, true, N, max(u64)},
		{"mip apart", proc() {mip_setup(64 * 32)}, mip_pass, false, 0, 0},
		{"mask z24", mask_z24_setup, alpha_rows, true, 0, 0},
		{"mask ct32", mask_ct32_setup, alpha_rows, true, 4 * N, 8 * N},
		{"mask fbmsk", mask_fbmsk_setup, alpha_rows, true, 0, 0},
		{"box far", box_far_setup, box_far_pass, true, 8 * N, 8 * N},
		{"box far lod 0", box_far_lod0_setup, box_far_pass, true, 8 * N, 8 * N},
		{"box far lod 1", box_far_lod1_setup, box_far_pass, true, 4 * N, 4 * N},
		{"box blocks", box_far_setup, box_blocks_pass, true, 0, 0},
		{"box blocks near", box_far_setup, box_blocks_near_pass, true, N, N},
		{"box region repeat", box_region_rep_setup, box_region_rep_pass, true, 2 * N, 2 * N},
		{"box region repeat lod 1", box_region_rep_lod1_setup, box_region_rep_lod1_pass, true, N, N},
		{"shuffle columns", shuffle_setup, shuffle_pass, true, N, N},
		{"shuffle region", shuffle_region_setup, shuffle_region_pass, true, N, N},
	}
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	for c in cases {
		c.setup()
		c.pass(1)
		_, p0 := gs.probe_hw_snapped()
		for p in 2 ..= u64(PASSES) {c.pass(p)}
		snapped, p1 := gs.probe_hw_snapped()
		if snapped != c.snapped || p1 - p0 < c.lo || p1 - p0 > c.hi {
			fail("FAIL gs_hw scale %d, snap %s: snapped %v pages %d, want %v and %d..%d", scale, c.name, snapped, p1 - p0, c.snapped, c.lo, c.hi)
		}
	}
}

// The copies hw_snap hoists ahead of the open pass, and the barriers, in
// the passes after the first. Snap hoist blocks hoists the copy for its
// first read, not its second. Snap hoist upload hoists the copy for its
// first read, then the upload, which must wait for it: the copy's page
// goes to the ops' reads, so the upload records a barrier of its own: 6 a
// pass, 5 with the copy's page left out (snap_mut 3). Lazy op records 4: one
// after the draws, none for its upload, one for the copy reading it, one for
// the copy to hw.snap reading that copy's pages, and one before the draws; 2
// when an op may read what an op wrote with no barrier between (snap_mut 4).
@(private = "file")
snap_hoists :: proc(scale: u32) {
	Hoist :: struct {
		name:              string,
		pass:              proc(p: u64),
		hoists, barriers:  u64,
	}
	N :: u64(PASSES - 1)
	cases := [?]Hoist {
		{"snap hoist blocks", snap_hoist_blocks_pass, N, 5 * N},
		{"snap hoist upload", snap_hoist_upload_pass, N, 6 * N},
		{"lazy op", lazy_op_pass, N, 4 * N},
	}
	was := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(was)
	for c in cases {
		box_far_setup()
		c.pass(1)
		h0, b0 := gs.probe_hw_snap_hoists()
		for p in 2 ..= u64(PASSES) {c.pass(p)}
		h1, b1 := gs.probe_hw_snap_hoists()
		if h1 - h0 != c.hoists || b1 - b0 != c.barriers {
			fail("FAIL gs_hw scale %d, hoist %s: hoisted %d, barriers %d, want %d and %d", scale, c.name, h1 - h0, b1 - b0, c.hoists, c.barriers)
		}
	}
}

// Which primitives read their texture in place of hw.snap (gs/gpu.odin
// snap_direct), and the passes split after one, in the passes after the
// first: those whose blocks read miss every block the primitive writes,
// and no others. Box blocks and box blocks near read pages the reading
// sprite does not write (near after a barrier: the first sprite wrote its
// blocks, and the next pass's first sprite writes them again, a split a
// pass). Box blocks page reads blocks apart on the page it writes, which
// a test of pages alone copies. Box blocks self reads blocks it writes:
// copied. Box blocks split writes blocks read in place later in the pass,
// a split a pass. Box blocks held reads, after box blocks self's copy,
// blocks no primitive has written since: hw.snap holds them, so the read
// takes it and copies nothing. Box blocks again reads in place in the first
// pass only: self's copy then takes the page read in place, so its later
// reads take hw.snap (snap_only).
@(private = "file")
direct_reads :: proc(scale: u32) {
	Direct :: struct {
		name:          string,
		pass:          proc(p: u64),
		snapped:       bool,
		direct, split: u64,
	}
	N :: u64(PASSES - 1)
	cases := [?]Direct {
		{"box blocks", box_blocks_pass, false, N, 0},
		{"box blocks near", box_blocks_near_pass, false, N, N},
		{"box blocks page", box_blocks_page_pass, false, N, 0},
		{"box blocks self", box_blocks_self_pass, true, 0, 0},
		{"box blocks split", box_blocks_split_pass, false, N, N},
		{"box blocks held", box_blocks_held_pass, true, 0, 0},
		{"box blocks again", box_blocks_again_pass, false, 0, 0},
	}
	for c in cases {
		box_far_setup()
		c.pass(1)
		d0, s0 := gs.probe_hw_direct()
		for p in 2 ..= u64(PASSES) {c.pass(p)}
		d1, s1 := gs.probe_hw_direct()
		snapped, _ := gs.probe_hw_snapped()
		if snapped != c.snapped || d1 - d0 != c.direct || s1 - s0 != c.split {
			fail("FAIL gs_hw scale %d, direct %s: snapped %v, in place %d, splits %d, want %v, %d and %d", scale, c.name, snapped, d1 - d0, s1 - s0, c.snapped, c.direct, c.split)
		}
	}
}

// The TEXFLUSH hold (gs/gpu.odin hw_snap's hold), which the software GS
// does not model, so it runs here and not in CASES. Each case fills frame
// page 0 with one colour, reads it into page 8 (rows 64..79), fills page 0
// with another and reads it into rows 96..111. A box under 64x64 texels (16
// x 16) holds page 0 from its first read: the second read sees the first
// colour, and hw_snap counts one page left stale. A TEXFLUSH between lets it
// go: the second colour. A box of 128 texels across never holds, and a large
// read after a small one copies the page the small one held. The first read
// takes hw.snap, the second runs with in-place reads off and on
// (snap_direct): a held page is no stale page for direct_pays either, so
// the second read takes hw.snap and sees the same. Small in place lets the
// first read go in place too: it copies nothing, so nothing is held, and
// both reads go in place and see local memory as it stands.
@(private = "file")
tf_hold :: proc(scale: u32) {
	Hold :: struct {
		name:          string,
		first, second: u64, // read widths in texels
		flush, held:   bool,
		place:         bool, // the first read may go in place
	}
	cases := [?]Hold {
		{"small", 16, 16, false, true, false},
		{"small texflush", 16, 16, true, false, false},
		{"large", 128, 128, false, false, false},
		{"small then large", 16, 128, false, false, false},
		{"small in place", 16, 16, false, true, true},
	}
	A, B :: u64(0x80112233), u64(0x80445566)
	fill :: proc(rgba: u64) {
		gs.gs_write(0x00, 6) // PRIM: SPRITE
		gs.gs_write(0x01, rgba)
		gs.gs_write(0x05, 1 << 32) // XYZ2 (0, 0)
		gs.gs_write(0x05, 64 << 4 | (32 << 4) << 16 | 1 << 32) // XYZ2 (64, 32)
	}
	read :: proc(w, y: u64) {
		gs.gs_write(0x00, 6 | 1 << 4 | 1 << 8) // PRIM: SPRITE, TME, FST
		gs.gs_write(0x01, 0x80808080)
		gs.gs_write(0x03, 8 | 8 << 16) // UV (0.5, 0.5)
		gs.gs_write(0x05, (y << 4) << 16 | 1 << 32) // XYZ2 (0, y)
		gs.gs_write(0x03, w << 4 + 8 | (16 << 4 + 8) << 16)
		gs.gs_write(0x05, w << 4 | ((y + 16) << 4) << 16 | 1 << 32) // XYZ2 (w, y + 16)
	}
	was := gs.probe_hw_tf_off(false)
	defer gs.probe_hw_tf_off(was)
	dwas := gs.probe_hw_direct_mut(-1)
	defer gs.probe_hw_direct_mut(dwas)
	for direct in ([?]int{-1, 0}) {
		for c in cases {
			gs.gs_write(0x3f, 0) // TEXFLUSH: no page held from before
			gs.probe_hw_direct_forget() // no page in snap_only from before
			earlier_setup()
			gs.probe_hw_direct_mut(c.place ? direct : -1)
			d0, _ := gs.probe_hw_direct()
			fill(A)
			read(c.first, 64)
			gs.probe_hw_direct_mut(direct)
			fill(B)
			if c.flush {gs.gs_write(0x3f, 0)}
			k0 := gs.probe_hw_tf_skips()
			read(c.second, 96)
			sync()
			k1 := gs.probe_hw_tf_skips()
			d1, _ := gs.probe_hw_direct()
			gs.hw_download()
			held := c.held && !(c.place && direct == 0)
			want := u32(held ? A : B)
			// Small in place with in-place reads on: both reads in place.
			if c.place && direct == 0 && d1 - d0 != 2 {
				fail("FAIL gs_hw scale %d, tf hold %s: %d reads in place, want 2", scale, c.name, d1 - d0)
			}
			// Every pixel of the second read from page 0: rows 96..111, 0 up
			// to its width or 64, the fill's width.
			bad := 0
			for y in u32(96) ..< 112 {
				for x in u32(0) ..< u32(min(c.second, 64)) {
					if gs.vram[gs.addr32(0, 0, 4, x, y)] != want {bad += 1}
				}
			}
			first := gs.vram[gs.addr32(0, 0, 4, 0, 64)]
			if bad != 0 || first != u32(A) || (k1 - k0 == 1) != held {
				fail("FAIL gs_hw scale %d, tf hold %s, direct %d: %d pixels not %08x, first read %08x, stale pages %d", scale, c.name, direct, bad, want, first, k1 - k0)
			}
		}
	}
}
