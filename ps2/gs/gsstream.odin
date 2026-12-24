// The GS stream: the software GS's front half (registers, vertex queue,
// context decode, transfers, CLUT loads) feeding a consumer that keeps its
// own local memory and draws, a WebGPU GS in another Worker. Draws, uploads,
// copies and scanouts go out as records of u32 words; the layouts are
// docs/gs-stream.md.
//
// Two uses. gss_record (tests, native): the software GS draws as always and
// the records are kept beside it, for files a consumer is checked against.
// gss_live: nothing is rasterised here. vram is then a shadow of the
// consumer's memory: a block a draw or a copy may have written since is
// "newer" there (gss.newer) until a READBACK record brings its page back.
// The CPU asks for one only when it reads such a block: a local-to-host
// transfer, a CLUT load, a copy the consumer cannot do, a snapshot, a shot.
//
// The CPU's own writes always land in the shadow too. An upload sends whole
// blocks from it, all words under a full mask, except in a newer block,
// where the shadow's other bits are stale: there gss.vmask holds the bits
// written since the last draw reached the page, and goes along as the mask.
//
// Uploads wait (gss.dirty) for the next record that could see them, so a
// texture sent in many packets goes out once.
package ps2_gs

import "base:intrinsics"
import "core:fmt"
import "core:math/bits"
import "core:mem"
import "core:sync"
import "core:time"
import "ps:core"

Gss_Op :: enum u32 {
	Pad      = 0,
	State    = 1,
	Clut     = 2,
	Draw     = 3,
	Upload   = 4,
	Readback = 5,
	Scanout  = 6,
	Frame    = 7,
	Copy     = 8,
}

GSS_STATES :: 64
GSS_CLUTS :: 16
GSS_VERTEX :: 10 // words a vertex
// Vertices a DRAW holds at most: whole primitives of 1, 2 and 3 vertices.
GSS_VERTS :: 3240
GSS_BLOCKS :: 254 // blocks an UPLOAD holds at most
GSS_REC_MAX :: 32768 // words a record holds at most
// Frames the producer may be ahead of the consumer.
GSS_AHEAD :: 2

// The control block's words (docs/gs-stream.md).
GSS_MAGIC :: 0x31525347 // "GSR1"
Gss_Ctl :: struct {
	magic, version:     u32,
	ring, ring_words:   u32,
	head, tail:         u32,
	rb_done, frame_done: u32,
	vram, vram_words:   u32,
	consumer:           u32, // 0 none, 1 attached, 2 lost
	producer:           u32, // 1 streaming
	frame_seq, rb_seq:  u32,
	waiting:            u32,
	self:               u32,
	_:                  [16]u32,
}
#assert(size_of(Gss_Ctl) == 128)

// The hooks in draw, transfers, CLUT loads and scanout run.
gss_on: bool
// Nothing is rasterised here: the consumer draws.
gss_live: bool
// ctx_cur was decoded anew since the last DRAW (draw).
@(private)
gss_ctx_new: bool

Gss_Pic :: struct {
	w, h: u32,
	px:   []u32,
}

@(private)
gss: ^struct {
	// Bit b of newer[p]: block b of page p holds writes only the consumer
	// has. dirty: blocks the CPU wrote and no UPLOAD has sent.
	newer, dirty: [PAGES]u32,
	any_dirty:    bool,
	// The bits of each word the CPU wrote in a newer block since the page
	// was last drawn to; masked says which pages hold any.
	vmask:        [VRAM_WORDS]u32,
	masked:       Page_Set,
	states:       [GSS_STATES][64]u32,
	state_hash:   [GSS_STATES]u64,
	nstates:      u32, // pushed so far
	state:        u32, // the current context's slot
	state_key:    [2]u64, // ctx_key it was built at
	fwrite:       bool, // the current context can write the frame
	cluts:        [GSS_CLUTS][512]u32,
	clut_hash:    [GSS_CLUTS]u64,
	ncluts:       u32,
	clut:         u32,
	clut_src:     u64, // the clut_gen of the current slot, 0 none
	// The DRAW being filled.
	kind:         u32,
	dstate, dclut: u32,
	nv:           u32,
	verts:        [GSS_VERTS * GSS_VERTEX]u32,
	// The page cells the last primitive marked newer, valid until one of
	// them is cleared or the context changes.
	cells:        [4]u32,
	cells_ok:     bool,
	rb_seq:       u32,
	frame_seq:    u32,
	scan:         Scan_Rect, // the last scanout's
	scan_on:      bool,
	scan_prev:    Scan_Rect,
	// Where records go: out, or the ring.
	out:          [dynamic]u32,
	pics:         [dynamic]Gss_Pic,
	ctl:          ^Gss_Ctl,
	ring:         []u32,
	next:         u32, // the word after the last record
	noted:        u32, // head at the last notify
	// Runs every record of out, with no ring (gss_live_local, gsc_start):
	// at each READBACK and FRAME, and once `chunk` words are there, 0 never.
	consume:      proc(),
	chunk:        int,
	// Whether the GS's thread may run the frame's end (gst_frame), the EE's
	// not waiting for it. nil never.
	later:        proc() -> bool,
	gone:         bool, // it says its device is lost
	bands:        int, // workers the software GS starts with if the consumer goes
	quiesce:      bool,
}

// Records sent, by op, and the reads the consumer had to answer, by cause.
gss_stats: struct {
	records:                                            [Gss_Op]u64,
	prims, verts, words, blocks:                        u64,
	rb_host, rb_clut, rb_copy, rb_snap, rb_screen:      u64,
	waits:                                              u64,
}

Gss_Cause :: enum {
	Host,
	Clut,
	Copy,
	Snap,
	Screen,
}

// ------------------------------------------------------------- records

// Room for a record of `total` words, its header written. The caller fills
// words 1.. before it asks for another; the consumer sees a record only
// then, or at gss_push.
@(private)
gss_rec :: proc(op: Gss_Op, total: u32) -> [^]u32 {
	if op != .Draw {gss_close()}
	assert(total <= GSS_REC_MAX)
	gss_stats.records[op] += 1
	gss_stats.words += u64(total)
	p: [^]u32
	if gss.ctl == nil {
		if gss.chunk != 0 && gss_live && len(gss.out) >= gss.chunk {gss.consume()}
		n := len(gss.out)
		non_zero_resize(&gss.out, n + int(total))
		p = raw_data(gss.out[n:])
	} else {
		gss_push(false)
		size := u32(len(gss.ring))
		at := gss.next & (size - 1)
		if at + total > size {
			pad := size - at
			gss_room(pad)
			gss.ring[at] = pad << 8
			gss.next += pad
			gss_push(false)
			at = 0
		}
		gss_room(total)
		p = raw_data(gss.ring[at:])
		gss.next += total
	}
	p[0] = u32(op) | total << 8
	return p
}

// Shows the consumer every record written so far, waking it when `wake`,
// or when enough has gathered since the last time.
@(private)
gss_push :: proc(wake: bool) {
	if gss.ctl == nil {return}
	intrinsics.atomic_store(&gss.ctl.head, gss.next)
	if wake || gss.next - gss.noted >= 8192 {
		gss.noted = gss.next
		gss_notify(&gss.ctl.head)
	}
}

// Waits until the ring has room for n words after gss.next.
@(private)
gss_room :: proc(n: u32) {
	size := u32(len(gss.ring))
	for {
		tail := intrinsics.atomic_load(&gss.ctl.tail)
		if gss.next + n - tail <= size {return}
		gss_push(true)
		if !gss_wait(&gss.ctl.tail, tail) {
			// Lost: nobody reads the ring any more, so write over it.
			intrinsics.atomic_store(&gss.ctl.tail, gss.next)
			return
		}
	}
}

// Sleeps until p^ is no longer v. False once the consumer is lost, or says
// nothing for a long time.
@(private)
gss_wait :: proc(p: ^u32, v: u32) -> bool {
	gss_stats.waits += 1
	c := gss.ctl
	intrinsics.atomic_store(&c.waiting, 1)
	defer intrinsics.atomic_store(&c.waiting, 0)
	progress :: proc(c: ^Gss_Ctl) -> [3]u32 {
		return {intrinsics.atomic_load(&c.tail), intrinsics.atomic_load(&c.rb_done), intrinsics.atomic_load(&c.frame_done)}
	}
	at := progress(c)
	for still := 0; still < GSS_PATIENCE; still += 1 {
		if intrinsics.atomic_load(&c.consumer) != 1 {return false}
		if intrinsics.atomic_load(p) != v {return true}
		gss_sleep(p, v)
		// Slow is not lost: only seconds in which it did nothing count.
		if now := progress(c); now != at {at, still = now, -1}
	}
	if intrinsics.atomic_load(p) != v {return true}
	intrinsics.atomic_store(&c.consumer, 2)
	return false
}

// Seconds without an answer before the consumer counts as lost. A build for
// tests on a slow software WebGPU (tests/gsgpu/play.mjs) gives it more.
@(private)
GSS_PATIENCE :: #config(PS_GSS_PATIENCE, 20)

@(private)
gss_sleep :: proc(p: ^u32, v: u32) {
	sync.futex_wait_with_timeout((^sync.Futex)(p), v, time.Second)
}

@(private)
gss_notify :: proc(p: ^u32) {sync.futex_broadcast((^sync.Futex)(p))}

// Ends the DRAW being filled.
@(private)
gss_close :: proc() {
	n := gss.nv
	if n == 0 {return}
	gss.nv = 0
	p := gss_rec(.Draw, 5 + n * GSS_VERTEX)
	p[1], p[2], p[3], p[4] = gss.kind, gss.dstate, gss.dclut, n
	mem.copy_non_overlapping(p[5:], &gss.verts, int(n * GSS_VERTEX) * 4)
	gss_stats.verts += u64(n)
}

// --------------------------------------------------------------- draws

@(private = "file")
gss_hash :: proc(w: []u32) -> u64 #no_bounds_check {
	h: u64 = 0xcbf29ce484222325
	for x in w {h = (h ~ u64(x)) * 0x9e3779b97f4a7c15; h ~= h >> 29}
	return h
}

// Primitive `kind` of the vertex queue, about to be drawn in context c.
@(private)
gss_draw :: proc(c: ^Ctx, kind: u64) #no_bounds_check {
	x0, y0, x1, y1, ok := prim_rect(c, kind, &queue)
	if !ok {return}
	if gss.any_dirty {gss_uploads()}
	if gss_ctx_new {
		// A CLUT load that changes entries bumps ctx_gen, so the CLUT is
		// looked at under the same flag.
		gss_ctx_new = false
		gss_state(c)
	}
	tidx := gss.states[gss.state][57] != 0
	if tidx && gss.clut_src != clut_gen {gss_clut()}
	clut_slot := tidx ? gss.clut : 0
	k, n := u32(1), u32(2)
	switch kind {
	case 0: k, n = 0, 1
	case 3, 4, 5: k, n = 3, 3
	case 6: k = 6
	}
	if gss.nv != 0 && (gss.kind != k || gss.dstate != gss.state || gss.dclut != clut_slot || gss.nv + n > GSS_VERTS) {gss_close()}
	gss.kind, gss.dstate, gss.dclut = k, gss.state, clut_slot
	gss_mark(c, x0, y0, x1, y1)
	p := raw_data(gss.verts[gss.nv * GSS_VERTEX:])
	gss.nv += n
	gss_stats.prims += 1
	for &v in queue[:n] {
		p[0] = u32(i32(v.x * 16))
		p[1] = u32(i32(v.y * 16))
		p[2] = u32(v.z)
		p[3] = u32(v.c[0]) | u32(v.c[1]) << 8 | u32(v.c[2]) << 16 | u32(v.c[3]) << 24
		p[4], p[5], p[6] = transmute(u32)v.s, transmute(u32)v.t, transmute(u32)v.q
		p[7], p[8], p[9] = transmute(u32)v.u, transmute(u32)v.v, transmute(u32)v.fog
		p = p[GSS_VERTEX:]
	}
}

// Marks the pages of pixels [x0, x1) x [y0, y1) of c's frame and, when
// written, Z buffer newer.
@(private = "file")
gss_mark :: proc(c: ^Ctx, x0, y0, x1, y1: u32) #no_bounds_check {
	cells := [4]u32{x0 >> 6, y0 >> 5, (x1 - 1) >> 6, (y1 - 1) >> 5}
	if gss.cells_ok && cells[0] >= gss.cells[0] && cells[1] >= gss.cells[1] && cells[2] <= gss.cells[2] && cells[3] <= gss.cells[3] {return}
	gss.cells, gss.cells_ok = cells, true
	ps: Page_Set
	if gss.fwrite {page_rect(c.fpsm, c.fbp, c.fbw, x0, y0, x1, y1, &ps)}
	if c.z_write {page_rect(c.zpsm, c.zbp, c.fbw, x0, y0, x1, y1, &ps)}
	gss_mark_pages(&ps)
}

@(private = "file")
gss_mark_pages :: proc(ps: ^Page_Set) #no_bounds_check {
	for w, i in ps {
		if gss.masked[i] & w != 0 {
			for b := gss.masked[i] & w; b != 0; b &= b - 1 {
				pg := i * 64 + int(bits.count_trailing_zeros(b))
				mem.zero(&gss.vmask[pg * 2048], 2048 * 4)
			}
			gss.masked[i] &~= w
		}
		for b := w; b != 0; b &= b - 1 {gss.newer[i * 64 + int(bits.count_trailing_zeros(b))] = ~u32(0)}
	}
}

// The state slot of context c, sent if no slot holds its words.
@(private = "file")
gss_state :: proc(c: ^Ctx) #no_bounds_check {
	if gss.state_key == ctx_key && gss.nstates > 0 {return}
	gss.state_key = ctx_key
	gss.cells_ok = false
	// The alpha test NEVER writes the frame only under FB_ONLY and RGB_ONLY.
	gss.fwrite = c.fbmsk != 0xffffffff && !(c.ate && c.atst == 0 && (c.afail == 0 || c.afail == 2))
	s := gss_state_words(c, u32(ctx_key[1] >> 9) & 1)
	h := gss_hash(s[:])
	for i in 0 ..< min(gss.nstates, GSS_STATES) {
		if gss.state_hash[i] == h && gss.states[i] == s {
			gss.state = i
			return
		}
	}
	slot := gss.nstates % GSS_STATES
	p := gss_rec(.State, 66)
	p[1] = slot
	mem.copy_non_overlapping(p[2:], &s, size_of(s))
	gss.states[slot], gss.state_hash[slot] = s, h
	gss.nstates += 1
	gss.state = slot
}

// The STATE words of context c, whose registers are context n's.
@(private)
gss_state_words :: proc(c: ^Ctx, n: u32) -> (s: [64]u32) #no_bounds_check {
	fl :: proc(b: bool, i: u32) -> u32 {return u32(b) << i}
	fb32 := c.fpsm == PSMCT32 || c.fpsm == PSMCT24 || c.fpsm == PSMZ32 || c.fpsm == PSMZ24
	s[0] = fl(c.iip, 0) | fl(c.tme, 1) | fl(c.fge, 2) | fl(c.abe, 3) | fl(c.fst, 4) | fl(c.ate, 5) | fl(c.date, 6) |
		fl(c.datm, 7) | fl(c.zte, 8) | fl(c.zmsk, 9) | fl(c.pabe, 10) | fl(c.fba, 11) | fl(c.colclamp, 12) |
		fl(c.dst_read, 13) | fl(c.z_read, 14) | fl(c.z_write, 15) | fl(fb32, 21)
	s[1], s[2], s[3], s[4], s[5], s[6], s[7] = c.fbp, c.fbw, c.fpsm, c.fbmsk, c.fmsk, c.zbp, c.zpsm
	s[8], s[9], s[10], s[11] = u32(c.sx0), u32(c.sx1), u32(c.sy0), u32(c.sy1)
	s[12], s[13], s[14], s[15] = c.atst, c.aref, c.afail, c.ztst
	s[16], s[17], s[18], s[19], s[20], s[21] = c.a, c.b, c.c, c.d, c.fix, c.scan
	s[22] = u32(c.fogcol[0]) | u32(c.fogcol[1]) << 8 | u32(c.fogcol[2]) << 16
	s[56] = 0xffffffff
	switch c.zpsm {
	case PSMZ24: s[56] = 0xffffff
	case PSMZ16, PSMZ16S: s[56] = 0xffff
	}
	if state.regs[0x45] & 1 != 0 {
		dimx := state.regs[0x44]
		s[58], s[59], s[60] = 1, u32(dimx), u32(dimx >> 32)
	}
	if !c.tme {return}
	t := &c.tex
	s[0] |= fl(t.tcc, 16) | fl(t.bilinear, 17) | fl(t.flat, 18) | fl(t.aem, 19) | fl(t.lcm, 20)
	s[24], s[25], s[26], s[27], s[28], s[29] = t.psm, t.w, t.h, t.tfx, t.cpsm, t.csa
	s[30], s[31], s[32], s[33], s[34], s[35] = t.wms, t.wmt, t.minu, t.maxu, t.minv, t.maxv
	s[36], s[37], s[38], s[39], s[40], s[41] = t.ta0, t.ta1, t.mxl, t.mmin, t.l, u32(t.k)
	for i in 0 ..< 7 {s[42 + i], s[49 + i] = t.mtbp[i], t.mtbw[i]}
	switch t.psm {
	case PSMCT32, PSMCT24, PSMCT16, PSMCT16S:
	case: s[57] = 1
	}
	// The pages the state can write against those its texture can reach.
	wp, tp: Page_Set
	x0, y0, x1, y1 := u32(c.sx0), u32(c.sy0), u32(c.sx1) + 1, u32(c.sy1) + 1
	page_rect(c.fpsm, c.fbp, c.fbw, x0, y0, x1, y1, &wp)
	if c.z_write {page_rect(c.zpsm, c.zbp, c.fbw, x0, y0, x1, y1, &wp)}
	for i in 0 ..= t.mxl {
		u0, u1 := wrap_span(t.wms, t.w, t.minu, t.maxu, i)
		v0, v1 := wrap_span(t.wmt, t.h, t.minv, t.maxv, i)
		page_rect(t.psm, t.mtbp[i], t.mtbw[i], u0, v0, u1 + 1, v1 + 1, &tp)
	}
	s[61] = u32(pages_meet(&wp, &tp))
	return
}

// The slot holding the CLUT as it is now, sent if none does.
@(private = "file")
gss_clut :: proc() #no_bounds_check {
	gss.clut_src = clut_gen
	h := gss_hash(clut[:])
	for i in 0 ..< min(gss.ncluts, GSS_CLUTS) {
		if gss.clut_hash[i] == h && gss.cluts[i] == clut {
			gss.clut = i
			return
		}
	}
	slot := gss.ncluts % GSS_CLUTS
	p := gss_rec(.Clut, 514)
	p[1] = slot
	mem.copy_non_overlapping(p[2:], &clut, size_of(clut))
	gss.cluts[slot], gss.clut_hash[slot] = clut, h
	gss.ncluts += 1
	gss.clut = slot
}

// ----------------------------------------------------------- transfers

// The word holding pixel (x, y) and the pixel's bits in it; m 0 for a
// format write_raw does not know.
@(private = "file")
gss_px :: #force_inline proc(psm, bp, bw, x, y: u32) -> (w, m: u32) {
	switch psm {
	case PSMCT32, PSMZ32: return addr32(psm, bp, bw, x, y), 0xffffffff
	case PSMCT24, PSMZ24: return addr32(psm, bp, bw, x, y), 0xffffff
	case PSMCT16, PSMCT16S, PSMZ16, PSMZ16S:
		a := addr16(psm, bp, bw, x, y)
		return a >> 1, 0xffff << ((a & 1) * 16)
	case PSMT8:
		a := addr8(bp, bw, x, y)
		return a >> 2, 0xff << ((a & 3) * 8)
	case PSMT4:
		a := addr4(bp, bw, x, y)
		return a >> 3, 15 << ((a & 7) * 4)
	case PSMT8H: return addr32(PSMCT32, bp, bw, x, y), 0xff000000
	case PSMT4HL: return addr32(PSMCT32, bp, bw, x, y), 0x0f000000
	case PSMT4HH: return addr32(PSMCT32, bp, bw, x, y), 0xf0000000
	}
	return 0, 0
}

// A block's width in pixels; every format's blocks are a power of 2 wide.
@(private = "file")
gss_blkw :: proc(psm: u32) -> u32 {
	switch psm {
	case PSMCT16, PSMCT16S, PSMZ16, PSMZ16S, PSMT8: return 16
	case PSMT4: return 32
	}
	return 8
}

// The software GS wrote pixels first ..< end, in transfer order, of the
// w wide rectangle at (x0, y0): their blocks go out with the next record.
@(private)
gss_wrote :: proc(psm, bp, bw, x0, y0, w, first, end: u32) #no_bounds_check {
	if _, m := gss_px(psm, bp, bw, 0, 0); m == 0 || first >= end {return}
	bx := gss_blkw(psm)
	gss.any_dirty = true
	for y := first / w; y * w < end; y += 1 {
		x := max(first, y * w) - y * w
		xe := min(end, (y + 1) * w) - y * w
		py := (y0 + y) & 2047
		for x < xe {
			px := (x0 + x) & 2047
			// The pixels up to the block's right edge.
			n := min(bx - px & (bx - 1), xe - x)
			i, _ := gss_px(psm, bp, bw, px, py)
			pg, bit := i >> 11, u32(1) << ((i >> 6) & 31)
			gss.dirty[pg] |= bit
			if gss.newer[pg] & bit != 0 {
				gss.masked[pg / 64] |= 1 << (pg % 64)
				for k in 0 ..< n {
					a, m := gss_px(psm, bp, bw, px + k, py)
					gss.vmask[a] |= m
				}
			}
			x += n
		}
	}
}

// transfer_sw, its writes noted.
@(private)
gss_transfer :: proc(data: []u8) {
	t := xfer
	if !t.active {return}
	transfer_sw(data)
	end := xfer.active ? xfer.y * xfer.w + xfer.x : t.w * t.h
	gss_wrote(t.psm, t.bp, t.bw, t.x0, t.y0, t.w, t.y * t.w + t.x, end)
}

// Sends every dirty block.
@(private)
gss_uploads :: proc() #no_bounds_check {
	gss.any_dirty = false
	gss_close()
	n: u32
	for d in gss.dirty {n += u32(bits.count_ones(d))}
	gss_stats.blocks += u64(n)
	p: [^]u32
	left: u32 // blocks the open record still takes
	for &d, pg in gss.dirty {
		for ; d != 0; d &= d - 1 {
			if left == 0 {
				left = min(n, GSS_BLOCKS)
				n -= left
				p = gss_rec(.Upload, 2 + 129 * left)
				p[1] = left
				p = p[2:]
			}
			b := u32(bits.count_trailing_zeros(d))
			blk := u32(pg) * 32 + b
			p[0] = blk
			mem.copy_non_overlapping(p[1:], &vram[blk * 64], 256)
			if gss.newer[pg] & (1 << b) == 0 {
				for i in 65 ..< 129 {p[i] = 0xffffffff}
			} else {
				all: u32 = 0xffffffff
				for i in u32(0) ..< 64 {
					m := gss.vmask[blk * 64 + i]
					p[65 + i] = m
					all &= m
				}
				// The CPU has written all of it: the shadow is whole again.
				if all == 0xffffffff {
					gss.newer[pg] &~= 1 << b
					gss.cells_ok = false
				}
			}
			p = p[129:]
			left -= 1
		}
	}
}

// A local-to-local copy, sent as a COPY when the consumer alone has the
// source and no page is both source and destination; false when the CPU
// must do it (and then note its writes).
@(private)
gss_copy :: proc(sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h: u32) -> bool {
	if w == 0 || h == 0 {return false}
	sp, dp: Page_Set
	page_rect(spsm, sbp, sbw, sx, sy, sx + w, sy + h, &sp)
	if !gss_any_newer(&sp) {return false}
	page_rect(dpsm, dbp, dbw, dx, dy, dx + w, dy + h, &dp)
	_, sm := gss_px(spsm, 0, 1, 0, 0)
	_, dm := gss_px(dpsm, 0, 1, 0, 0)
	sb, db := psm_bits(spsm), psm_bits(dpsm)
	if sm == 0 || dm == 0 || (sb == 24 ? 32 : sb) != (db == 24 ? 32 : db) || pages_meet(&sp, &dp) {return false}
	// Two destination pixels on one word part: the last one written counts.
	if w > max(dbw, 1) * 64 || w > 2048 || h > 2048 {return false}
	pw, ph, bwp := page_geom(dpsm, dbw)
	rows := ((dy + h - 1) / ph + 1) * max(bwp, 1)
	if bwp == 0 || rows > PAGES || dx + w > max(bwp, 1) * pw || dy + h > 2048 {return false}
	if gss.any_dirty {gss_uploads()}
	p := gss_rec(.Copy, 13)
	for v, i in ([12]u32{sbp, sbw, spsm, dbp, dbw, dpsm, sx, sy, dx, dy, w, h}) {p[1 + i] = v}
	gss_mark_pages(&dp)
	return true
}

// -------------------------------------------------------------- reads

@(private = "file")
gss_any_newer :: proc(ps: ^Page_Set) -> bool #no_bounds_check {
	for w, i in ps {
		for b := w; b != 0; b &= b - 1 {
			if gss.newer[i * 64 + int(bits.count_trailing_zeros(b))] != 0 {return true}
		}
	}
	return false
}

// The CPU is about to read pages ps: those with newer blocks are brought
// back, and vram holds them when this returns.
@(private)
gss_need :: proc(ps: ^Page_Set, why: Gss_Cause) #no_bounds_check {
	want: Page_Set
	any := false
	for w, i in ps {
		for b := w; b != 0; b &= b - 1 {
			pg := uint(bits.count_trailing_zeros(b))
			if gss.newer[uint(i) * 64 + pg] != 0 {
				want[i] |= 1 << pg
				any = true
			}
		}
	}
	if !any {return}
	switch why {
	case .Host: gss_stats.rb_host += 1
	case .Clut: gss_stats.rb_clut += 1
	case .Copy: gss_stats.rb_copy += 1
	case .Snap: gss_stats.rb_snap += 1
	case .Screen: gss_stats.rb_screen += 1
	}
	// What the CPU wrote goes first: the pages come back whole.
	if gss.any_dirty {gss_uploads()}
	gss.rb_seq += 1
	p := gss_rec(.Readback, 18)
	for w, i in want {p[1 + 2 * i], p[2 + 2 * i] = u32(w), u32(w >> 32)}
	p[17] = gss.rb_seq
	if gss_live {gss_answer(gss.rb_seq)}
	gss.cells_ok = false
	for w, i in want {
		for b := w; b != 0; b &= b - 1 {
			pg := i * 64 + int(bits.count_trailing_zeros(b))
			gss.newer[pg] = 0
			if gss.masked[i] & (b & -b) != 0 {mem.zero(&gss.vmask[pg * 2048], 2048 * 4)}
		}
		gss.masked[i] &~= w
	}
}

// Waits for READBACK seq.
@(private = "file")
gss_answer :: proc(seq: u32) {
	if gss.ctl == nil {
		gss.consume()
		return
	}
	intrinsics.atomic_store(&gss.ctl.rb_seq, seq)
	gss_push(true)
	for {
		r := intrinsics.atomic_load(&gss.ctl.rb_done)
		if r == seq || !gss_wait(&gss.ctl.rb_done, r) {return}
	}
}

@(private)
gss_need_rect :: proc(psm, bp, bw, x, y, w, h: u32, why: Gss_Cause) {
	ps: Page_Set
	page_rect(psm, bp, bw, x, y, x + w, y + h, &ps)
	gss_need(&ps, why)
}

// A CLUT load is about to read entries 0 ..< n: its pages come back unless
// every entry is the CPU's own write.
@(private)
gss_need_clut :: proc(cpsm, cbp, cbw, cou, cov: u32, csm2: bool, n: u32) #no_bounds_check {
	ps: Page_Set
	any := false
	for i in 0 ..< n {
		w, m: u32
		if csm2 {
			w, m = gss_px(cpsm, cbp, cbw, cou * 16 + i, cov)
		} else {
			switch cpsm {
			case PSMCT32, PSMCT24:
				w, m = (cbp << 6 + u32(clut_off32[i])) & (VRAM_WORDS - 1), cpsm == PSMCT32 ? 0xffffffff : 0xffffff
			case PSMCT16, PSMCT16S:
				a := (cbp << 7 + u32(clut_off16[i])) & (2 * VRAM_WORDS - 1)
				w, m = a >> 1, 0xffff << ((a & 1) * 16)
			}
		}
		if m == 0 {return}
		pg := w >> 11
		if gss.newer[pg] & (1 << ((w >> 6) & 31)) != 0 && gss.vmask[w] & m != m {
			ps[pg / 64] |= 1 << (pg % 64)
			any = true
		}
	}
	if any {gss_need(&ps, .Clut)}
}

// Brings every newer page back, so vram is local memory.
gss_sync :: proc(why := Gss_Cause.Snap) {
	if !gss_live {return}
	all: Page_Set = ~u64(0)
	gss_need(&all, why)
}

// Local memory and the CLUT were replaced (a snapshot load): the consumer
// gets all of it.
@(private)
gss_replaced :: proc() {
	gss.nv = 0
	gss_ctx_new, gss.cells_ok, gss.clut_src, gss.state_key = true, false, 0, {}
	gss.newer, gss.dirty = 0, ~u32(0)
	gss.any_dirty = true
	if gss.masked != {} {mem.zero(&gss.vmask, size_of(gss.vmask))}
	gss.masked = {}
}

// ------------------------------------------------------------- display

// The end of scanout: SCANOUT and FRAME records. live: waits while the
// consumer is GSS_AHEAD frames behind.
@(private)
gss_frame :: proc(on: bool, r: Scan_Rect) {
	later := gss_live && gss.later != nil && gss.later()
	if gss.any_dirty {gss_uploads()}
	if !skip_present {
		p := gss_rec(.Scanout, 26)
		for i in 1 ..< 26 {p[i] = 0}
		if on {
			p[1] = 1 | u32(frame_fields) << 1 | u32(r == gss.scan_prev) << 2
			p[2], p[3], p[4], p[5], p[6], p[7], p[8] = r.psm, r.fbp, r.fbw, r.dbx, r.dby, u32(r.w), u32(r.h)
			gss.scan_prev = r
		}
		p[9] = gss.frame_seq + 1
		for off, i in ([7]u32{0x00, 0x20, 0x70, 0x80, 0x90, 0xa0, 0xe0}) {
			v := gs_priv(off)
			p[10 + 2 * i], p[11 + 2 * i] = u32(v), u32(v >> 32)
		}
		if on && !gss_live {
			px := make([]u32, r.w * r.h)
			for y in 0 ..< r.h {copy(px[y * r.w:][:r.w], screen[y * DISP_W:])}
			append(&gss.pics, Gss_Pic{u32(r.w), u32(r.h), px})
		}
	}
	gss.frame_seq += 1
	p := gss_rec(.Frame, 2)
	p[1] = gss.frame_seq
	if gss.ctl == nil {
		when ODIN_ARCH != .wasm32 {
			// A device lost there is noticed here a frame later.
			if later && !gss.gone {
				gst_frame()
				return
			}
		}
		if gss_live {gss.consume()}
		if gss.gone {gss_lost()}
		return
	}
	intrinsics.atomic_store(&gss.ctl.frame_seq, gss.frame_seq)
	gss_push(true)
	for {
		done := intrinsics.atomic_load(&gss.ctl.frame_done)
		if gss.frame_seq - done <= GSS_AHEAD || !gss_wait(&gss.ctl.frame_done, done) {break}
	}
	if intrinsics.atomic_load(&gss.ctl.consumer) != 1 {gss_lost()}
}

// Whether scanout leaves `screen` alone: the consumer shows the picture and
// nobody reads it here. A headless run's shots do.
@(private)
gss_no_screen :: proc() -> bool {return gss_live && !core.headless}

// `screen` as the last scanout's picture, for a host about to read it.
gss_screen :: proc() {
	if !gss_live || !gss.scan_on {return}
	when ODIN_ARCH != .wasm32 {gst_join(.Vblank)} // the frame's end may be running (gst_frame)
	r := gss.scan
	gss_need_rect(r.psm, r.fbp, r.fbw, r.dbx, r.dby, u32(r.w), u32(r.h), .Screen)
	scan_fill(r)
}

// --------------------------------------------------------- start, stop

@(private)
gss_make :: proc() {
	if core.host_allocator.procedure != nil {context.allocator = core.host_allocator}
	if gss == nil {gss = new(type_of(gss^))}
	out, pics, quiesce := gss.out, gss.pics, gss.quiesce
	mem.zero(gss, size_of(gss^))
	gss.out, gss.pics, gss.quiesce = out, pics, quiesce
	clear(&gss.out)
	for p in gss.pics {delete(p.px)}
	clear(&gss.pics)
	gss.out.allocator, gss.pics.allocator = context.allocator, context.allocator
	gss_ctx_new = true
	gss_stats = {}
}

// Stops the software GS drawing and hands the records to the consumer:
// blocks of local memory that hold anything go first.
@(private)
gss_go :: proc() {
	gss_on, gss_live = true, true
	for &d, pg in gss.dirty {
		for b in 0 ..< 32 {
			for w in vram[pg * 2048 + b * 64:][:64] {
				if w != 0 {
					d |= 1 << u32(b)
					gss.any_dirty = true
					break
				}
			}
		}
	}
	if !gss.quiesce {
		gss.quiesce = true
		append(&core.snap_quiesce, proc() {gss_sync(.Snap)})
	}
}

// The consumer is gone (its device lost, or no answer): the software GS
// draws again, over what the shadow holds. Blocks only the consumer had are
// lost, until the game draws them again.
@(private)
gss_lost :: proc() {
	fmt.eprintln("gs: the stream's consumer is gone: the software GS draws")
	gss_on, gss_live = false, false
	if gss.ctl != nil {intrinsics.atomic_store(&gss.ctl.producer, 0)}
	ctx_gen += 1
	tc_flush()
	scan_ok = false
	if gss.bands > 1 {band_set(gss.bands)}
}
