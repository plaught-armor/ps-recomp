// Threaded drawing of the hi-res target (not a PS1 feature).
//
// During an ordering-table walk, draws are queued per target, and
// raster_sync draws the queues on several threads. Each target's rows are
// split into interleaved bands, a job each, which the threads take as they
// come free (cores differ in speed on a phone). Each pixel still sees its
// draws in order, so the picture is the same as drawing them one by one.
//
// With the hi-res target on the GPU (vk_target.odin), VRAM's draws are
// drawn as they are queued instead, by the stream's threads, each owning
// interleaved bands of VRAM's rows, while the walk goes on; raster_sync
// waits for them. A draw texturing from VRAM a draw before it in the stream
// wrote (another band's rows, maybe) first waits for the stream to empty.
//
// Queued draws read their textures from VRAM while VRAM's draws run, and
// VRAM's bands run at different times, so a VRAM draw over texels a queued
// draw reads, or a draw reading texels a queued VRAM draw writes, first draws
// the queues (raster_queue). Anything else touching VRAM, the hi-res target,
// their ghost layers or the walk's state the draws hold syncs first too.
//
// A frame's queues, at the end of its walk, are drawn while the game runs on
// (raster_fly): the drawing at a walk's end was the main thread's largest
// wait on a phone. Until that batch is done, raster_sync waits for it, and so
// does the CPU's reading or writing of what it draws or reads
// (raster_fly_read, raster_fly_write): the picture on display, read while the
// next one is drawn, does not wait.
package psx_render

import "core:mem"
import "base:intrinsics"
import "core:sync"
import "core:thread"
import "core:time"

import "ps:core"
import io "../io"


@(private)
Draw_Kind :: enum u8 {
	Triangle,
	Rect,
	Line,
	// Lay VRAM's ghost layer over it (gpu_ghost_flush, on the stream).
	Ghost,
}

// A queued draw: its state when issued and its shape.
@(private)
Draw :: struct {
	kind:  Draw_Kind,
	env:   Plot_Env,
	m:     Prim_Mode,
	using shape: struct #raw_union {
		tri:  Tri,
		line: [2]Vertex,
		rect: struct {
			x, y, w, h, r, g, b, u, v: i32,
		},
		// The layer's box the walk side knew of (ghosts merged at syncs).
		ghost: struct {
			lo, hi: [2]i32,
		},
	},
}

// A walk's queued draws: the hi-res target's, VRAM's and the wide target's.
@(private)
Queues :: struct {
	draws:  [dynamic]Draw,
	native: [dynamic]Draw,
	wide:   [dynamic]Draw,
}

// What a walk's queued draws reach besides the texels they read
// (raster.reads): the cells of VRAM drawn by VRAM's draws and the hi-res
// target's, the rows of cells the wide target's draws reach (its columns are
// not VRAM's), and whether any reads the wide target or may lay a ghost.
@(private)
Touch :: struct {
	drawn:     Cells,
	wide_rows: u64,
	from_wide: bool,
	ghosts:    bool,
}

// Portal masks a batch drawn while the game runs on can hold (raster_fly):
// the walk's own are the scene's, which it changes once the walk is over.
@(private)
FLY_MASKS :: 64

// Raster threads at most (the pool's workers; the caller makes one more).
MAX_THREADS :: 8

// Bands per raster thread. The jobs, a band each, are taken in turn as
// threads come free, so one on a slower core (a phone's little cores, a
// Mac's efficiency ones) takes fewer of them. With a band per thread, every
// drawing of the queues waited for the slowest core's band: in Fou-Lu's
// temple, seen whole, 8% of the frame on a Mac.
BANDS_PER_THREAD :: 4

MAX_BANDS :: MAX_THREADS * BANDS_PER_THREAD

// Draws the stream holds at once.
@(private)
STREAM_N :: 1024

// The stream's threads; each owns every STREAM_BANDS-th band of 8 rows, so
// the count divides VRAM's 64 bands and a wrapped row keeps its owner.
@(private)
STREAM_BANDS :: 4
#assert(VRAM_H / 8 % STREAM_BANDS == 0)

// One stream thread's side: the next draw it takes (tail), its pass, and
// whether it sleeps on `wake`; a cache line of its own.
@(private)
Stream_Band :: struct #align (64) {
	tail: i64,
	idle: bool,
	wake: sync.Sema,
	ra:   Raster,
}

// VRAM's queue while the hi-res target is on the GPU: a ring the walk fills
// (head) and every stream thread draws its rows of (its tail).
@(private)
stream: struct {
	ring:    [STREAM_N]Draw,
	head:    i64,
	// The head the last raster_run waited for (walk side only).
	synced:  i64,
	// VRAM cells drawn since the stream was last empty (walk side only).
	writes:  Cells,
	started: bool,
	bands:   [STREAM_BANDS]Stream_Band,
}

Sync_Cause :: enum u8 {
	Other,
	Hi_Raw,
	Vram_War,
	Vram_Raw,
	Full,
	Walk_End,
	Ghost,
}
sync_cause: Sync_Cause
sync_t: [Sync_Cause]time.Duration
sync_n: [Sync_Cause]int

sync_perf :: proc() {
	core.tracef(.Perf, "stream waits: %v %v", sync_n, sync_t)
	core.tracef(.Perf, "drawn while the game ran on: %d batches, %d waits, %.1f ms waited", fly_stats.n, fly_stats.waits, time.duration_milliseconds(fly_stats.wait_t))
	sync_t, sync_n = {}, {}
	fly_stats = {}
}

@(private)
raster: struct {
	on:      bool,
	// The walk's queues: the hi-res target's, VRAM's, and the wide target's
	// (wide.odin), drawn by the same bands as the hi-res target's, with its
	// own passes.
	using q:      Queues,
	wide_passes:  [MAX_BANDS]Raster,
	// What the queued draws read, the VRAM cells the queued VRAM draws
	// write, and what else they reach.
	reads:         Reads,
	writes:        Cells,
	touch:         Touch,
	// The batch the pool draws while the game runs on (raster_fly): its
	// queues, the masks they point at, and what they read and reach.
	flying:        bool,
	fly:           Queues,
	fly_masks:     [FLY_MASKS]Mask,
	fly_reads:     Reads,
	fly_touch:     Touch,
	// Copies of CLUT rows kept for queued draws (clut_keep): CLUT_KEEP for
	// the queues from keep * CLUT_KEEP, as many for the batch in flight, and
	// the count each holds.
	keeps:         [2 * CLUT_KEEP][VRAM_W]u16,
	keep:          int,
	kept:          [2]int,
	// The hi-res target's passes and VRAM's, one of each per band.
	passes:        [MAX_BANDS]Raster,
	native_passes: [MAX_BANDS]Raster,
	// The thread pool: `threads` workers and the caller, who take the jobs
	// 0 ..< jobs in turn (raster_take); a job is one of `bands`.
	threads: i32,
	bands:   i32,
	started: bool,
	go:      sync.Sema,
	done:    sync.Wait_Group,
	next:    i32,
	jobs:    i32,
	job:     proc(i, bands: i32, data: rawptr),
	data:    rawptr,
}

// VRAM in 8x8 cells, a row of cells per u128: bit x / 8 of row y / 8. Fine
// enough that CLUT rows and texture pages beside the draw buffers do not
// share a cell with them.
@(private)
Cells :: [VRAM_H / 8]u128

// What draws read of VRAM: their textures, in cells, and their CLUTs, in
// cells and on their own rows (bit r of clut_rows[y] is row y * 8 + r). A
// CLUT is one row, and the rows beside it in a cell are other CLUTs: 041b's
// burning forest cycles one every frame, mid-walk, beside those its
// triangles read.
@(private)
Reads :: struct {
	pages:     Cells,
	cluts:     Cells,
	clut_rows: [VRAM_H / 8]u8,
}

// Add what textured draw d reads to r: its texture page, or for a rect whose
// texels are known (rect_texels) those alone, and its CLUT.
@(private)
reads_add :: proc(r: ^Reads, d: ^Draw) {
	st, m := &d.env.st, &d.m
	if x, y, w, h, ok := rect_texels(d); ok {
		cells_add(&r.pages, x, y, w, h)
	} else {
		cells_add(&r.pages, st.tex_x, st.tex_y, i32(64) << min(st.tp, 2), 256)
	}
	if st.tp < 2 {
		cells_add(&r.cluts, m.clut_x, m.clut_y, st.tp == 0 ? 16 : 256, 1)
		y := m.clut_y & (VRAM_H - 1)
		r.clut_rows[y >> 3] |= u8(1) << u32(y & 7)
	}
}

// The VRAM area a rect's texels lie in, when they lie in one: each pixel
// reads one texel (rect_rows), unless mixed with its neighbours (smooth),
// moved by a texture window or flipped, or past the page's edge, wrapping.
// 041b's haze reads rows 1 to 239 of a frame buffer's page, whose CLUT rows
// below are cycled mid-walk.
@(private = "file")
rect_texels :: proc(d: ^Draw) -> (x, y, w, h: i32, ok: bool) {
	st, m, r := &d.env.st, &d.m, &d.rect
	if d.kind != .Rect || m.smooth || st.tw_mask_x != 0 || st.tw_mask_y != 0 || st.flip_x || st.flip_y {
		return
	}
	if r.u < 0 || r.v < 0 || r.w <= 0 || r.h <= 0 || r.u + r.w > 256 || r.v + r.h > 256 {
		return
	}
	// Texels per VRAM pixel: four 4-bit ones, two 8-bit ones, one 15-bit.
	k := u32(2 - min(st.tp, 2))
	first, last := r.u >> k, (r.u + r.w - 1) >> k
	return st.tex_x + first, st.tex_y + r.v, last - first + 1, r.h, true
}

// Whether the draws r holds read any of VRAM's pixels x, y, w x h.
@(private)
reads_hit :: proc(r: ^Reads, x, y, w, h: i32) -> bool {
	return cells_hit(&r.pages, x, y, w, h) || clut_hit(r, x, y, w, h)
}

// Whether the draws r holds read a CLUT under VRAM's pixels x, y, w x h.
@(private)
clut_hit :: proc(r: ^Reads, x, y, w, h: i32) -> bool {
	if !cells_hit(&r.cluts, x, y, w, h) {
		return false
	}
	if h > VRAM_H - 8 {
		return true
	}
	// A CLUT's cell is under the area: whether one lies on its rows (in
	// whatever columns).
	for at := y; at < y + h; {
		n := min(8 - (at & 7), y + h - at)
		rows := u8(((u32(1) << u32(n)) - 1) << u32(at & 7))
		if r.clut_rows[(at & (VRAM_H - 1)) >> 3] & rows != 0 {
			return true
		}
		at += n
	}
	return false
}

// The cells of one row under VRAM columns x ..< x + w (wrapping).
@(private)
cell_span :: proc(x, w: i32) -> u128 {
	if w > VRAM_W - 8 {
		return ~u128(0)
	}
	a := u32(x & (VRAM_W - 1)) >> 3
	b := u32((x + w - 1) & (VRAM_W - 1)) >> 3
	from_a := ~u128(0) << a
	to_b := ~u128(0) >> (127 - b)
	return a <= b ? from_a & to_b : from_a | to_b
}

// Whether c has any cell under the area x, y, w x h (wrapping as VRAM does).
@(private)
cells_hit :: proc(c: ^Cells, x, y, w, h: i32) -> bool {
	span := cell_span(x, w)
	rows := h > VRAM_H - 8 ? i32(len(c)) : ((y + h - 1) >> 3) - (y >> 3) + 1
	for i in 0 ..< rows {
		if c[((y >> 3) + i) & (len(c) - 1)] & span != 0 {
			return true
		}
	}
	return false
}

// The rows of cells (bit y / 8) under VRAM rows y ..< y + h (wrapping).
@(private)
cell_rows :: proc(y, h: i32) -> u64 {
	#assert(len(Cells) == 64)
	if h > VRAM_H - 8 {
		return ~u64(0)
	}
	a := u32(y & (VRAM_H - 1)) >> 3
	b := u32((y + h - 1) & (VRAM_H - 1)) >> 3
	from_a := ~u64(0) << a
	to_b := ~u64(0) >> (63 - b)
	return a <= b ? from_a & to_b : from_a | to_b
}

// Add the cells under the area x, y, w x h to c.
@(private)
cells_add :: proc(c: ^Cells, x, y, w, h: i32) #no_bounds_check {
	span := cell_span(x, w)
	rows := h > VRAM_H - 8 ? i32(len(c)) : ((y + h - 1) >> 3) - (y >> 3) + 1
	for i in 0 ..< rows {
		c[((y >> 3) + i) & (len(c) - 1)] |= span
	}
}

// The VRAM tiles under the area x, y, w x h (wrapping as VRAM does).
@(private)
vram_tiles :: proc(x, y, w, h: i32) -> u128 {
	mask: u128
	for ty in y >> 6 ..= (y + h - 1) >> 6 {
		for tx in x >> 6 ..= (x + w - 1) >> 6 {
			mask |= 1 << u32((ty & 7) * 16 + (tx & 15))
		}
	}
	return mask
}

// Whether a textured draw under st reads any cell of c.
@(private)
texture_cells :: proc(c: ^Cells, st: ^Draw_State, m: ^Prim_Mode) -> bool {
	w := i32(64) << min(st.tp, 2)
	clut_w := st.tp == 0 ? i32(16) : 256
	return cells_hit(c, st.tex_x, st.tex_y, w, 256) || st.tp < 2 && cells_hit(c, m.clut_x, m.clut_y, clut_w, 1)
}

// Start queuing the hi-res target's draws, for a walk.
raster_begin :: proc() {
	raster.on = target_count == 2 || wide.margin > 0
}

// Run job(band, bands, data) for every band at once, on the pool, once the
// batch in flight is drawn.
raster_parallel :: proc(job: proc(band, bands: i32, data: rawptr), data: rawptr) {
	raster_wait()
	raster_launch(job, data, raster_pool())
}

// Run job(band, bands, data) for every band, on the pool, or on this thread
// alone while the pool draws a batch in flight: for work that reads none of
// the targets.
raster_spare :: proc(job: proc(band, bands: i32, data: rawptr), data: rawptr) {
	bands := raster_pool()
	if !raster.flying {
		raster_launch(job, data, bands)
		return
	}
	for i in 0 ..< bands {
		job(i, bands, data)
	}
}

// The pool's band count, starting the pool on first use.
@(private)
raster_pool :: proc() -> i32 {
	if !raster.started {
		raster.started = true
		// Without threads one band: more would only run one after another.
		raster.bands = 1
		if POOL {
			raster.threads = pool_start()
			raster.bands = max(raster.threads * BANDS_PER_THREAD, 1)
		}
	}
	return raster.bands
}

// Run job(i, bands, data) for i in 0 ..< n, on as many threads at once.
@(private)
raster_launch :: proc(job: proc(band, bands: i32, data: rawptr), data: rawptr, n: i32) {
	if raster.threads == 0 || io.preload_child {
		// No pool threads (none started, or a forked child): run the jobs in
		// turn.
		for i in 0 ..< n {
			job(i, raster.bands, data)
		}
		return
	}
	raster.job, raster.data = job, data
	raster.next, raster.jobs = 0, n
	helpers := int(min(n - 1, raster.threads))
	sync.wait_group_add(&raster.done, helpers)
	sync.sema_post(&raster.go, helpers)
	raster_take()
	sync.wait_group_wait(&raster.done)
	// data may point at the caller's stack: no job reads it past the wait.
	raster.data = nil
}

// Run the launch's jobs, one after another, until none is left to take.
@(private)
raster_take :: proc() {
	for {
		i := sync.atomic_add(&raster.next, 1)
		if i >= raster.jobs {
			return
		}
		raster.job(i, raster.bands, raster.data)
	}
}

raster_end :: proc() {
	if !raster_fly() {
		sync_cause = .Walk_End
		raster_sync()
		sync_cause = .Other
	}
	raster.on = false
}

// Batches drawn while the game ran on, and the waits for them: how many, and
// how long the main thread spent in them, its own bands included.
@(private)
fly_stats: struct {
	n, waits: int,
	wait_t:   time.Duration,
}

// Hand the walk's queues to the pool, to draw while the game runs on; false
// when they are to be drawn now. Not in a pass, whose picture is taken right
// after its walk; nor with doors' pictures or ghosts to lay over the walk's
// pixels as it ends (picture_flush, gpu_ghost_flush); nor with the Vulkan
// target or the stream, drawn their own ways.
@(private)
raster_fly :: proc() -> bool {
	if !POOL || io.preload_child || io.events_frozen || gpu_vk.on || stream_on() || prim_queue.prim_n > 0 {
		return false
	}
	if depth_walk.on || raster.touch.ghosts || len(raster.draws) == 0 && len(raster.wide) == 0 {
		return false
	}
	if raster_pool() < 2 {
		return false
	}
	raster_wait()
	if !fly_masks(&raster.q) {
		return false
	}
	raster.fly, raster.q = raster.q, raster.fly
	raster.fly_reads, raster.fly_touch = raster.reads, raster.touch
	for &row, i in raster.fly_touch.drawn {
		row |= raster.writes[i]
	}
	raster.reads, raster.writes, raster.touch = {}, {}, {}
	// The batch's CLUT copies go with it; the last batch's are free.
	raster.keep = 1 - raster.keep
	raster.kept[raster.keep] = 0
	n := len(raster.fly.native) > 0 ? 2 * raster.bands : raster.bands
	raster.job, raster.data = raster_band, &raster.fly
	raster.next, raster.jobs = 0, n
	// A core is left to the game, whose thread draws only once it waits.
	helpers := int(min(n, max(raster.threads - 1, 1)))
	raster.flying = true
	sync.wait_group_add(&raster.done, helpers)
	sync.sema_post(&raster.go, helpers)
	fly_stats.n += 1
	return true
}

// Point the masks of q's draws at copies in raster.fly_masks: false when they
// do not all fit.
@(private = "file")
fly_masks :: proc(q: ^Queues) -> bool {
	n := 0
	from: ^Mask
	lists := [3]^[dynamic]Draw{&q.draws, &q.native, &q.wide}
	for list in lists {
		for &d in list {
			if d.env.portal == nil {
				continue
			}
			if d.env.portal != from {
				if n == FLY_MASKS {
					return false
				}
				from = d.env.portal
				raster.fly_masks[n] = from^
				n += 1
			}
			d.env.portal = &raster.fly_masks[n - 1]
		}
	}
	return true
}

// Wait for the batch in flight (raster_fly), drawing what is left of it.
raster_wait :: proc() {
	if !raster.flying {
		return
	}
	t0 := time.tick_now()
	raster_take()
	sync.wait_group_wait(&raster.done)
	raster.flying = false
	bands := raster.bands
	for &p in raster.passes[:bands] {
		raster_ghost_merge(&p)
	}
	if len(raster.fly.wide) > 0 {
		for &p in raster.wide_passes[:bands] {
			raster_ghost_merge(&p)
		}
	}
	if len(raster.fly.native) > 0 {
		for &p in raster.native_passes[:bands] {
			raster_ghost_merge(&p)
		}
	}
	clear(&raster.fly.draws)
	clear(&raster.fly.wide)
	clear(&raster.fly.native)
	raster.fly_reads, raster.fly_touch = {}, {}
	fly_stats.waits += 1
	fly_stats.wait_t += time.tick_since(t0)
}

// Whether the CPU's reading (or with write, writing) VRAM's pixels x, y,
// w x h meets the batch in flight: pixels it draws, or for a write texels it
// reads, or the wide target's copy of the frame buffers' columns (an upload
// there goes to it too, wide_mirror) where it draws or reads them.
@(private = "file")
fly_meets :: proc(x, y, w, h: i32, write: bool) -> bool {
	f := &raster.fly_touch
	if cells_hit(&f.drawn, x, y, w, h) {
		return true
	}
	if !write {
		return false
	}
	if reads_hit(&raster.fly_reads, x, y, w, h) {
		return true
	}
	x0 := x & (VRAM_W - 1)
	buffers := x0 < WIDE_COLS || x0 + w > VRAM_W
	return wide.margin > 0 && buffers && (f.from_wide || cell_rows(y, h) & f.wide_rows != 0)
}

// Before the CPU reads VRAM's pixels x, y, w x h: wait for the batch in flight
// if it draws them. The queues of a walk under way are left as they are.
raster_fly_read :: #force_inline proc(x, y, w, h: i32) {
	if raster.flying && fly_meets(x, y, w, h, false) {
		raster_wait()
	}
}

// Whether a batch is in flight that draws none of VRAM's pixels x, y, w x h,
// at any resolution, and nothing else waits to be drawn: they can be read
// while it goes on.
raster_apart :: proc(x, y, w, h: i32) -> bool {
	return raster.flying && !raster_queued() && !fly_meets(x, y, w, h, false)
}

// Before the CPU writes VRAM's pixels x, y, w x h: wait for the batch in
// flight if it draws them or reads them. The queues of a walk under way are
// left as they are.
raster_fly_write :: #force_inline proc(x, y, w, h: i32) {
	if raster.flying && fly_meets(x, y, w, h, true) {
		raster_wait()
	}
}

// Before reading the wide target's rows y ..< y + h (VRAM's): draw the queues,
// and wait for the batch in flight if it draws in those rows.
raster_sync_wide_rows :: proc(y, h: i32) {
	if raster_queued() {
		raster_run()
	} else if raster.flying && cell_rows(y, h) & raster.fly_touch.wide_rows != 0 {
		raster_wait()
	}
}

// Before writing VRAM's pixels x, y, w x h from the CPU: draw the queues, and
// wait for the batch in flight if it meets them (raster_fly_write).
raster_sync_write :: proc(x, y, w, h: i32) {
	if raster_queued() {
		raster_run()
	} else {
		raster_fly_write(x, y, w, h)
	}
}

// Before move_image's copy of VRAM's sx, sy, w x h to dx, dy: draw the queues
// if a queued draw meets it (move_meets), and wait for the batch in flight if
// that does. Any other copy goes ahead of the queues, left to be drawn while
// the game runs on (raster_fly): 041b's burning forest cycles a CLUT mid-walk
// every frame, and drawing the queues there left its frames nothing to draw so.
raster_sync_move :: proc(sx, sy, dx, dy, w, h: i32) {
	if stream_on() || gpu_vk.on || prim_queue.prim_n > 0 {
		raster_sync()
		return
	}
	if raster_queued() && (move_meets(&raster.reads, &raster.touch, &raster.writes, sx, sy, dx, dy, w, h) || !clut_keep(dx, dy, w, h)) {
		raster_run()
	} else if raster.flying && (target_count == 2 || move_meets(&raster.fly_reads, &raster.fly_touch, nil, sx, sy, dx, dy, w, h) || clut_hit(&raster.fly_reads, dx, dy, w, h)) {
		// The copy marks the hi-res target's glow tiles (bloom_mark), as
		// the batch's bands do theirs.
		raster_wait()
	}
}

// Whether move_image's copy meets draws, CLUTs aside (clut_keep): pixels
// they draw in either area (drawn, and VRAM's writes when given), texels they
// read in the one written, or the wide target's rows wide_move copies when
// they draw them. No draw left queued reads the wide target (wide_feed draws
// its own before it returns).
@(private = "file")
move_meets :: proc(r: ^Reads, t: ^Touch, writes: ^Cells, sx, sy, dx, dy, w, h: i32) -> bool {
	if cells_hit(&t.drawn, sx, sy, w, h) || cells_hit(&t.drawn, dx, dy, w, h) || cells_hit(&r.pages, dx, dy, w, h) {
		return true
	}
	if writes != nil && (cells_hit(writes, sx, sy, w, h) || cells_hit(writes, dx, dy, w, h)) {
		return true
	}
	if wide.margin == 0 || dx >= WIDE_COLS {
		return false
	}
	from, to := cell_rows(sy, h), cell_rows(dy, h)
	return t.wide_rows & (from | to) != 0
}

// CLUT rows a walk's queues can keep copies of (clut_keep).
@(private)
CLUT_KEEP :: 8

// Before move_image writes VRAM's dx, dy, w x h, which queued draws reach
// only through their CLUTs: keep a copy of the CLUT rows under it, which the
// draws on them read in place of VRAM's, as they would have before the move.
// The queues' writes are none of the texels they read (raster_queue), so the
// rows are what they would read were they drawn now. False when the copies do
// not fit.
@(private = "file")
clut_keep :: proc(dx, dy, w, h: i32) -> bool {
	r := &raster.reads
	if !clut_hit(r, dx, dy, w, h) {
		return true
	}
	rows: [CLUT_KEEP]i32
	n := 0
	for i in 0 ..< min(h, VRAM_H) {
		y := (dy + i) & (VRAM_H - 1)
		bit := u8(1) << u32(y & 7)
		if r.clut_rows[y >> 3] & bit == 0 {
			continue
		}
		if raster.kept[raster.keep] + n == CLUT_KEEP {
			return false
		}
		rows[n] = y
		n += 1
	}
	at := raster.keep * CLUT_KEEP + raster.kept[raster.keep]
	for y, i in rows[:n] {
		copy(raster.keeps[at + i][:], vram[y * VRAM_W:][:VRAM_W])
		// Its readers read the copy from now on.
		r.clut_rows[y >> 3] &~= u8(1) << u32(y & 7)
	}
	lists := [3]^[dynamic]Draw{&raster.draws, &raster.native, &raster.wide}
	for list in lists {
		for &d in list {
			m := &d.m
			if !m.textured || d.env.st.tp >= 2 || m.clut != raw_data(vram[vram_row(m.clut_y):]) {
				continue
			}
			for y, i in rows[:n] {
				if m.clut_y & (VRAM_H - 1) == y {
					m.clut = raw_data(raster.keeps[at + i][:])
					break
				}
			}
		}
	}
	raster.kept[raster.keep] += n
	return true
}

// Draw the queues before laying ghost layers. The batch in flight draws on:
// it lays no ghosts (raster_fly), so the layers it leaves are empty; one to
// lay waits for it where it is laid.
@(private)
raster_sync_ghosts :: proc() {
	if raster_queued() || raster.flying && raster.fly_touch.ghosts {
		raster_run()
	}
}

// Queue d for target t; a VRAM draw over pixels x0..=x1, y0..=y1. Draw the
// queues first when d and a queued draw of the other target would race on
// VRAM's texels.
@(private)
raster_queue :: proc(t: ^Target, d: ^Draw, x0, y0, x1, y1: i32) {
	// The wide target's draws read textures from VRAM, as the hi-res
	// target's do, whatever its resolution.
	wider := t == &wide.t
	if wider && d.m.textured && stream_on() && texture_cells(&stream.writes, &d.env.st, &d.m) {
		sync_cause = .Vram_Raw
		raster_sync()
		sync_cause = .Other
	}
	// A draw blending straight in (see.direct) leaves no ghost to lay.
	raster.touch.ghosts ||= d.env.see_active && !d.env.see_direct
	raster.touch.from_wide ||= d.m.from_wide
	if wider || t.shift > 0 {
		k := t.shift
		if wider {
			raster.touch.wide_rows |= cell_rows(y0 >> k, (y1 >> k) - (y0 >> k) + 1)
		} else {
			cells_add(&raster.touch.drawn, x0 >> k, y0 >> k, (x1 >> k) - (x0 >> k) + 1, (y1 >> k) - (y0 >> k) + 1)
		}
		if d.m.textured {
			if texture_cells(&raster.writes, &d.env.st, &d.m) {
				sync_cause = .Hi_Raw
				raster_sync()
				sync_cause = .Other
			}
			reads_add(&raster.reads, d)
			if hi_only.on && !hi_only.missed && !d.m.from_wide && texture_cells(&hi_only.cells, &d.env.st, &d.m) {
				hi_only.missed = true
			}
		}
		if t.vk {
			queue_draw(t, d)
			return
		}
		append(wider ? &raster.wide : &raster.draws, d^)
		return
	}
	if reads_hit(&raster.reads, x0, y0, x1 - x0 + 1, y1 - y0 + 1) {
		sync_cause = .Vram_War
		raster_sync()
		sync_cause = .Other
	}
	cells_add(&raster.writes, x0, y0, x1 - x0 + 1, y1 - y0 + 1)
	if stream_on() {
		if d.m.textured && texture_cells(&stream.writes, &d.env.st, &d.m) {
			sync_cause = .Vram_Raw
			stream_drain()
			sync_cause = .Other
		}
		cells_add(&stream.writes, x0, y0, x1 - x0 + 1, y1 - y0 + 1)
		stream_push(d)
		return
	}
	if d.m.textured && native_texture(d, x0, y0, x1, y1) {
		return
	}
	append(&raster.native, d^)
}

// Order textured draw d, over VRAM x0..=x1, y0..=y1, against VRAM's queue:
// its bands run at different times, so the draws that write its texels go
// first. One texturing from the area it covers needs its own rows in order:
// it is drawn here, after the queue, and the result is true.
@(private = "file")
native_texture :: proc(d: ^Draw, x0, y0, x1, y1: i32) -> bool {
	st, m := &d.env.st, &d.m
	own: Cells
	cells_add(&own, x0, y0, x1 - x0 + 1, y1 - y0 + 1)
	alone := texture_cells(&own, st, m)
	// The queue's writes include d's own area by now.
	if alone || texture_cells(&raster.writes, st, m) {
		sync_cause = .Vram_Raw
		raster_sync()
		sync_cause = .Other
		cells_add(&raster.writes, x0, y0, x1 - x0 + 1, y1 - y0 + 1)
	}
	if !alone {
		reads_add(&raster.reads, d)
		return false
	}
	ra := raster_make(&targets[0], &d.env)
	raster_draw(u16, &ra, d)
	raster_ghost_merge(&ra)
	raster.writes = {}
	return true
}

// Hand d to the stream's threads, starting them on first use.
@(private)
stream_push :: proc(d: ^Draw) {
	if !stream.started {
		stream.started = true
		for &sb, i in stream.bands {
			sb.ra = raster_make(&targets[0], nil, i32(i), STREAM_BANDS)
			th := thread.create(stream_worker)
			// Each band is drawn by its own thread: without one, the first
			// wait for the stream would never end.
			ensure(th != nil, "render: the system refused a thread for the stream")
			th.user_index = i
			thread.start(th)
		}
	}
	h := stream.head
	if h - stream_tail() == STREAM_N {
		t0 := time.tick_now()
		for spin := 0; h - stream_tail() == STREAM_N; spin += 1 {
			core.spin_pause(spin)
		}
		sync_t[.Full] += time.tick_since(t0)
		sync_n[.Full] += 1
	}
	stream.ring[h % STREAM_N] = d^
	sync.atomic_store(&stream.head, h + 1)
	for &sb in stream.bands {
		if sync.atomic_load(&sb.idle) {
			if _, ok := sync.atomic_compare_exchange_strong(&sb.idle, true, false); ok {
				sync.sema_post(&sb.wake)
			}
		}
	}
}

// The tail of the stream thread furthest behind: draws before it are done.
@(private)
stream_tail :: #force_inline proc() -> i64 {
	t := sync.atomic_load_explicit(&stream.bands[0].tail, .Acquire)
	for &sb in stream.bands[1:] {
		t = min(t, sync.atomic_load_explicit(&sb.tail, .Acquire))
	}
	return t
}

// Wait for the stream's threads to draw everything handed to them; with
// count, the wait goes into sync_t under sync_cause.
@(private)
stream_drain :: proc(count := true) {
	h := stream.head
	if stream_tail() != h {
		t0 := time.tick_now()
		for spin := 0; stream_tail() != h; spin += 1 {
			core.spin_pause(spin)
		}
		if count {
			sync_t[sync_cause] += time.tick_since(t0)
			sync_n[sync_cause] += 1
		}
	}
	stream.writes = {}
}

// Whether VRAM's draws run on the stream: with the hi-res target on the
// GPU, but not without threads or in a forked child, which has no stream
// threads.
@(private)
stream_on :: #force_inline proc() -> bool {
	return core.THREADS && targets[1].vk && !io.preload_child
}

// Whether VRAM's draws run on the stream and some are not synced yet.
@(private)
stream_live :: #force_inline proc() -> bool {
	return stream_on() && stream.head != stream.synced
}

// Hand the stream a job laying VRAM's ghost layer over it, in order with
// the draws before and after it, so the walk does not wait for them; the
// layer's box is the stream threads' from then on.
@(private)
stream_ghost_flush :: proc(t: ^Target) {
	d := Draw {
		kind = .Ghost,
	}
	d.ghost = {t.ghost.lo, t.ghost.hi}
	stream_push(&d)
	t.ghost.lo, t.ghost.hi = {t.w, t.h}, {0, 0}
}

// Drain the stream (count as stream_drain), then merge its ghost boxes
// into VRAM's ghost layer.
@(private)
stream_sync :: proc(count := true) {
	stream_drain(count)
	for &sb, i in stream.bands {
		raster_ghost_merge(&sb.ra)
		sb.ra = raster_make(&targets[0], nil, i32(i), STREAM_BANDS)
	}
	stream.synced = stream.head
}

@(private)
stream_worker :: proc(th: ^thread.Thread) {
	sb := &stream.bands[th.user_index]
	core.perf_thread()
	for {
		t := sb.tail
		if t == sync.atomic_load(&stream.head) {
			// Idle: sleep unless a draw came while going idle and the walk
			// has not seen us idle yet (then it posts no wake).
			sync.atomic_store(&sb.idle, true)
			if t != sync.atomic_load(&stream.head) {
				if _, ok := sync.atomic_compare_exchange_strong(&sb.idle, true, false); ok {
					continue
				}
			}
			sync.sema_wait(&sb.wake)
			continue
		}
		raster_draw(u16, &sb.ra, &stream.ring[t % STREAM_N])
		sync.atomic_store_explicit(&sb.tail, t + 1, .Release)
	}
}

// Draw the queues, and wait for the batch in flight.
raster_sync :: #force_inline proc() {
	if raster.flying || raster_queued() {
		raster_run()
	}
}

// Whether a walk's draws are queued, not drawn yet.
@(private)
raster_queued :: #force_inline proc() -> bool {
	return len(raster.draws) > 0 || len(raster.wide) > 0 || len(raster.native) > 0 || prim_queue.prim_n > 0 || stream.head != stream.synced
}

// Draw VRAM's queue alone, the Vulkan target's left queued: the cells it
// writes are none its queued draws read (raster_queue syncs first), so
// those draws see the same VRAM after.
@(private)
raster_native_run :: proc() {
	if len(raster.native) == 0 {
		return
	}
	t0 := time.tick_now()
	raster_native(0, 1, &raster.q)
	raster_ghost_merge(&raster.native_passes[0])
	clear(&raster.native)
	raster.writes = {}
	sync_t[sync_cause] += time.tick_since(t0)
	sync_n[sync_cause] += 1
}

// Every CPU read of a target's pixels comes through here first. The
// Vulkan target's queue is drawn synchronously, so its pixels are the
// software target's again before the bands below run, while the stream
// draws VRAM's.
@(private)
raster_run :: proc() {
	raster_wait()
	if !raster_queued() {
		return
	}
	// The Vulkan target's queue is drawn and waited for here, the stream
	// with it: the whole wait is counted once, below.
	t0 := time.tick_now()
	defer if gpu_vk.on {
		sync_t[sync_cause] += time.tick_since(t0)
		sync_n[sync_cause] += 1
	}
	queue_submit()
	if stream.head != stream.synced {
		stream_sync(!gpu_vk.on)
	}
	bands := raster_pool()
	if len(raster.draws) == 0 && len(raster.wide) == 0 {
		// VRAM's alone is not worth waking the pool for.
		bands = 1
		raster_native(0, 1, &raster.q)
	} else {
		// VRAM's bands first, the bigger jobs.
		raster_launch(raster_band, &raster.q, len(raster.native) > 0 ? 2 * bands : bands)
		for &p in raster.passes[:bands] {
			raster_ghost_merge(&p)
		}
		if len(raster.wide) > 0 {
			for &p in raster.wide_passes[:bands] {
				raster_ghost_merge(&p)
			}
		}
	}
	if len(raster.native) > 0 {
		for &p in raster.native_passes[:bands] {
			raster_ghost_merge(&p)
		}
	}
	clear(&raster.draws)
	clear(&raster.wide)
	clear(&raster.native)
	raster.reads, raster.writes, raster.touch = {}, {}, {}
	raster.kept[raster.keep] = 0
}

// A pool thread's work, forever.
@(private)
raster_work :: proc() {
	core.perf_thread()
	for {
		sync.sema_wait(&raster.go)
		raster_take()
		sync.wait_group_done(&raster.done)
	}
}

// Job i of drawing queues q: the rows in a band of VRAM's queue, when it
// has draws, or of the hi-res target's and the wide one's.
@(private)
raster_band :: proc(i, bands: i32, data: rawptr) {
	q := (^Queues)(data)
	band := i
	if len(q.native) > 0 {
		if i < bands {
			raster_native(i, bands, q)
			return
		}
		band -= bands
	}
	ra := &raster.passes[band]
	ra^ = raster_make(&targets[1], nil, band, bands)
	for &d in q.draws {
		raster_draw(u32, ra, &d)
	}
	if len(q.wide) > 0 {
		wa := &raster.wide_passes[band]
		wa^ = raster_make(&wide.t, nil, band, bands)
		for &d in q.wide {
			if wide.t.shift > 0 {
				raster_draw(u32, wa, &d)
			} else {
				raster_draw(u16, wa, &d)
			}
		}
	}
}

// Draw the rows in band `band` of VRAM's queue in q.
@(private)
raster_native :: proc(band, bands: i32, q: ^Queues) {
	ra := &raster.native_passes[band]
	ra^ = raster_make(&targets[0], nil, band, bands)
	for &d in q.native {
		raster_draw(u16, ra, &d)
	}
}

// Draw queued draw d in pass ra, its target's pixels of type P.
@(private)
raster_draw :: #force_inline proc($P: typeid, ra: ^Raster, d: ^Draw) {
	if ra.bands > 1 && !draw_in_band(ra, d) {
		return
	}
	ra.e = &d.env
	switch d.kind {
	case .Triangle:
		tri_rows(P, ra, &d.m, &d.tri)
	case .Rect:
		q := &d.rect
		draw_rect(P, ra, &d.m, q.x, q.y, q.w, q.h, q.r, q.g, q.b, q.u, q.v)
	case .Line:
		draw_line(P, ra, &d.m, d.line[0], d.line[1])
	case .Ghost:
		ghost_band(P, ra, d.ghost.lo, d.ghost.hi)
	}
}

// Whether draw d may have rows in pass ra's band: most of a frame's draws are
// a few rows high, and their setup is not worth doing for nothing.
@(private = "file")
draw_in_band :: proc(ra: ^Raster, d: ^Draw) -> bool {
	lo, hi: i32
	#partial switch d.kind {
	case .Triangle:
		lo, hi = d.tri.min_y, d.tri.max_y
	case .Rect:
		st, k := &d.env.st, ra.t.shift
		lo = max(d.rect.y, st.y1) << k
		hi = ((min(d.rect.y + d.rect.h - 1, st.y2) + 1) << k) - 1
	case:
		return true
	}
	first, last := lo >> BAND_SHIFT, hi >> BAND_SHIFT
	if last - first + 1 >= ra.bands {
		return true
	}
	for b in first ..= last {
		if b % ra.bands == ra.band {
			return true
		}
	}
	return false
}

// Before VRAM pixels x0..=x1, y0..=y1 are drawn straight away (no walk
// queues them), draw the GPU target's queue if it reads them.
@(private)
queue_read_sync :: #force_inline proc(t: ^Target, x0, y0, x1, y1: i32) {
	if t.shift == 0 && prim_queue.prim_n > 0 && x0 <= x1 && y0 <= y1 && reads_hit(&raster.reads, x0, y0, x1 - x0 + 1, y1 - y0 + 1) {
		raster_sync()
	}
}

// Draw a triangle into target t (VRAM or the hi-res target, queued during
// a walk, and always on the host GPU).
@(private)
draw_triangle :: proc(t: ^Target, e: ^Plot_Env, m: ^Prim_Mode, va, vb, vc: Vertex) {
	d: Draw = ---
	if !tri_setup(&d.tri, t, &e.st, m, va, vb, vc) {
		return
	}
	tri := &d.tri
	if t.shift > 0 {
		k := t.shift
		hi_touch(tri.min_x >> k, tri.min_y >> k, (tri.max_x >> k) - (tri.min_x >> k) + 1, (tri.max_y >> k) - (tri.min_y >> k) + 1)
	}
	if raster.on || t.vk {
		d.kind, d.env, d.m = .Triangle, e^, m^
		raster_queue(t, &d, tri.min_x, tri.min_y, tri.max_x, tri.max_y)
		return
	}
	// Drawn now, outside a walk: after the batch in flight.
	raster_wait()
	queue_read_sync(t, tri.min_x, tri.min_y, tri.max_x, tri.max_y)
	ra := raster_make(t, e)
	if t.shift > 0 {
		tri_rows(u32, &ra, m, tri)
	} else {
		tri_rows(u16, &ra, m, tri)
	}
	raster_ghost_merge(&ra)
}

@(private)
rect_issue :: proc(t: ^Target, e: ^Plot_Env, m: ^Prim_Mode, x, y, w, h, r, g, b, u, v: i32) {
	if t.shift > 0 && io.events_frozen {
		x0, y0 := max(x, e.st.x1), max(y, e.st.y1)
		hi_touch(x0, y0, min(x + w - 1, e.st.x2) - x0 + 1, min(y + h - 1, e.st.y2) - y0 + 1)
	}
	if raster.on || t.vk {
		x0, y0 := max(x, e.st.x1), max(y, e.st.y1)
		x1, y1 := min(x + w - 1, e.st.x2), min(y + h - 1, e.st.y2)
		if x0 > x1 || y0 > y1 {
			return
		}
		k := t.shift // the area in t's pixels
		d := Draw {
			kind = .Rect,
			env  = e^,
			m    = m^,
		}
		d.rect = {x, y, w, h, r, g, b, u, v}
		raster_queue(t, &d, x0 << k, y0 << k, ((x1 + 1) << k) - 1, ((y1 + 1) << k) - 1)
		return
	}
	// Drawn now, outside a walk: after the batch in flight.
	raster_wait()
	queue_read_sync(t, max(x, e.st.x1), max(y, e.st.y1), min(x + w - 1, e.st.x2), min(y + h - 1, e.st.y2))
	ra := raster_make(t, e)
	if t.shift > 0 {
		draw_rect(u32, &ra, m, x, y, w, h, r, g, b, u, v)
	} else {
		draw_rect(u16, &ra, m, x, y, w, h, r, g, b, u, v)
	}
	raster_ghost_merge(&ra)
}

@(private)
line_issue :: proc(t: ^Target, e: ^Plot_Env, m: ^Prim_Mode, a, b: Vertex) {
	if t.shift > 0 && io.events_frozen {
		x0, y0 := max(min(a.x, b.x), e.st.x1), max(min(a.y, b.y), e.st.y1)
		hi_touch(x0, y0, min(max(a.x, b.x), e.st.x2) - x0 + 1, min(max(a.y, b.y), e.st.y2) - y0 + 1)
	}
	if raster.on || t.vk {
		x0, y0 := max(min(a.x, b.x), e.st.x1), max(min(a.y, b.y), e.st.y1)
		x1, y1 := min(max(a.x, b.x), e.st.x2), min(max(a.y, b.y), e.st.y2)
		if x0 > x1 || y0 > y1 {
			return
		}
		k := t.shift // the area in t's pixels
		d := Draw {
			kind = .Line,
			env  = e^,
			m    = m^,
		}
		d.line = {a, b}
		raster_queue(t, &d, x0 << k, y0 << k, ((x1 + 1) << k) - 1, ((y1 + 1) << k) - 1)
		return
	}
	// Drawn now, outside a walk: after the batch in flight.
	raster_wait()
	queue_read_sync(t, max(min(a.x, b.x), e.st.x1), max(min(a.y, b.y), e.st.y1), min(max(a.x, b.x), e.st.x2), min(max(a.y, b.y), e.st.y2))
	ra := raster_make(t, e)
	if t.shift > 0 {
		draw_line(u32, &ra, m, a, b)
	} else {
		draw_line(u16, &ra, m, a, b)
	}
	raster_ghost_merge(&ra)
}

// The rows lo ..< hi split into `bands` runs: band's run.
band_run :: proc(lo, hi, band, bands: i32) -> (i32, i32) {
	n := hi - lo
	return lo + i32(i64(n) * i64(band) / i64(bands)), lo + i32(i64(n) * i64(band + 1) / i64(bands))
}

// VRAM's and the draw state's part of a PS1 state (psx/state.odin). A load
// writes VRAM as an upload does, which the larger picture follows at the
// console's own detail until the game draws over it.
state_stream :: proc(s: ^core.State_Stream) {
	raster_sync()
	if s.load {
		if s.bad || len(s.src) - s.pos < size_of(vram) {
			s.bad = true
			return
		}
		gpu = {}
		rows := s.src[s.pos:][:size_of(vram)]
		for y in 0 ..< i32(VRAM_H) {
			row: [VRAM_W]u16
			copy(mem.slice_to_bytes(row[:]), rows[int(y) * size_of(row):][:size_of(row)])
			vram_put_run(0, y, row[:])
		}
		s.pos += size_of(vram)
		raster_sync()
	} else {
		core.stream_bytes(s, mem.slice_to_bytes(vram[:]))
	}
	core.stream_plain(s, &gpu)
}
