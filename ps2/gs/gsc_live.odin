#+build !wasi
#+build !wasm32
// The compute GS (gsc.odin) as a game's: it reads the GS stream where the
// producer writes it, on whichever thread runs the GS (gst.odin's, unless
// PS_GST=0), and its picture is shown a frame late, so the device has a whole
// frame's time for each. In a game that is played (gsc_ahead) the EE's thread
// does not wait at a vblank for the GS's or the device: it hands the scanout
// over and shows the last picture made, or while the device is slower than
// that the one before, so a game's heavy frame has two frames' time and the
// three work side by side. Before a device is trusted without being asked for,
// it draws a few small scenes that must come out as the software GS draws
// them (gsc_check).
package ps2_gs

import "base:runtime"
import "core:encoding/endian"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "ps:core"

@(private = "file")
live: ^Gsc
@(private = "file")
kept: struct { // the picture to show, picked before the frame's end went to the GS's thread
	on:  bool,
	pic: u32,
}
@(private = "file")
live_later: int // frames ended on the GS's thread (gsc_later)
@(private = "file")
ahead: struct {
	on:     bool,
	// The EE's thread's.
	given:  int, // vblanks handed over
	hold:   int, // vblanks yet to show the picture two back, a steady distance
	late:   int, // vblanks that did
	lock:   sync.Mutex, // for the rest: the GS's thread writes it
	ended:  int, // vblanks it has got through
	ends:   [AHEAD_ENDS]Ahead_End, // the last ones, by their number
}
@(private = "file")
Ahead_End :: struct {
	after: u64, // the last submission sent then: the picture is made once that is done
	pic:   u32,
}
@(private = "file")
AHEAD_ENDS :: 4
// Vblanks the picture two back is shown for from the last time the device was
// slow: changing at each would make the motion uneven.
@(private = "file")
AHEAD_HOLD :: 60
// The EE's thread shows a picture while the device may make the next two.
#assert(GSC_PICS >= 3 && AHEAD_ENDS >= 3)
@(private = "file")
live_ns: u64 // spent running the stream's records, the waits for the device not counted

// Words of the stream that go to the consumer before the frame ends, so it
// works beside the game.
@(private = "file")
CHUNK :: 1 << 15

// Draws with the compute GS from now on; false, reported, with nothing
// changed, when it cannot. sure: skip the check. path: where what the
// device's driver compiled is kept, with the check's result, "" nowhere.
// bands: the workers the software GS starts with if the device is lost.
gsc_start :: proc(sure: bool, path: string, bands: int) -> bool {
	context.allocator = runtime.heap_allocator()
	t := time.tick_now()
	g := gsc_open({cache = path, sure = sure})
	if g == nil {return false}
	live = g
	if core.env("GST") != "0" {gst_start()} // before gss_go: a snapshot's save joins it first
	gss_make()
	g.shadow = vram[:]
	gss.bands = bands
	gss.chunk = CHUNK
	gss.consume = proc() {
		context.allocator = runtime.heap_allocator()
		if live != nil {
			t, waited := time.tick_now(), gsc_wait_ns
			gsc_exec(live, gss.out[:])
			live_ns += u64(time.tick_since(t)) - (gsc_wait_ns - waited)
			if live.lost {gss.gone = true}
		}
		clear(&gss.out)
	}
	gss.later = gsc_later
	gss_go()
	fmt.eprintfln("gs: drawing in compute shaders, ready in %.0f ms", time.duration_milliseconds(time.tick_since(t)))
	return true
}

// Whether the compute GS draws, its device not lost.
gsc_on :: proc() -> bool {return live != nil && gss_live}

// The picture to show: the frame before the last one's, DISP_W words a row,
// once the device has drawn it. ok is false when there is none.
gsc_shown :: proc() -> (px: []u32, w, h: int, ok: bool) {
	if !gsc_on() {return}
	i := kept.pic
	if ahead.on {
		i = ahead_pick() or_return
	} else if !kept.on {
		if !gsc_drawn(live, 1) {return}
		i = (live.pic + GSC_PICS - 1) % GSC_PICS
	}
	kept.on = false
	size := live.pic_size[i]
	return gsc_picture(i), int(size.x), int(size.y), size.x != 0 && size.y != 0
}

// The EE's thread goes on at each vblank from now on, without waiting for the
// GS's. For a game in a window, with nothing that reads the GS at a vblank.
gsc_ahead :: proc() {
	if !gsc_on() || !gst_on || core.env("GS_AHEAD") == "0" {return}
	gst_join(.Vblank)
	if !gsc_watch(live) {return}
	gss.later = nil
	ahead.on = true
}

gsc_ahead_on :: proc() -> bool {return ahead.on && gsc_on()}

// The EE's thread, at a vblank: its scanout for the GS's thread to do.
@(private)
gsc_ahead_frame :: proc(r: ^Scan_Regs) {
	ahead.given += 1
	gst_scanout(r)
}

// The GS's thread, that scanout done and what it drew sent.
@(private)
gsc_ahead_ended :: proc() {
	sync.lock(&ahead.lock)
	ahead.ended += 1
	ahead.ends[ahead.ended % AHEAD_ENDS] = {gsc_sent, live != nil ? live.pic : 0}
	sync.unlock(&ahead.lock)
	gsc_bump()
}

// Whether vblank n's picture is made.
@(private = "file")
ahead_made :: proc(n: int) -> bool {
	sync.guard(&ahead.lock)
	return n <= ahead.ended && (n < 1 || ahead.ends[n % AHEAD_ENDS].after <= sync.atomic_load(&gsc_done))
}

// The picture to show at the vblank just handed over, waiting for it when the
// GS is further behind than that.
@(private = "file")
ahead_pick :: proc() -> (pic: u32, ok: bool) {
	n := ahead.given - 1
	if !ahead_made(n) {ahead.hold = AHEAD_HOLD} else if ahead.hold > 0 {ahead.hold -= 1}
	if ahead.hold > 0 {
		n -= 1
		ahead.late += 1
	}
	for {
		v := sync.atomic_load(&gsc_tick)
		if ahead_made(n) {break}
		if !gsc_on() || live.lost {return}
		sync.futex_wait_with_timeout(&gsc_tick, u32(v), 100 * time.Millisecond)
	}
	if n < 1 {return}
	sync.guard(&ahead.lock)
	return ahead.ends[n % AHEAD_ENDS].pic, true
}

// gss.later: when the device has drawn all it was given, the last picture made
// is the one to show, and nothing here is needed again before the next join.
// Else the frame's end goes out first and the wait comes after, so the device
// is never idle for it.
@(private = "file")
gsc_later :: proc() -> bool {
	kept = {on = gst_on && !live.lost && gsc_drawn(live, 0, 0), pic = live.pic}
	live_later += int(kept.on)
	return kept.on
}

// At the end of the process: the compiling thread stopped, the driver's work
// kept.
gsc_stop :: proc() {
	if live == nil {return}
	context.allocator = runtime.heap_allocator()
	b := strings.builder_make()
	gsc_report(&b)
	report_end = strings.to_string(b)
	g := live
	live = nil
	gsc_close(g)
}

// What the frames so far have cost, in ms: recording them, on the GS thread,
// and the device's work on them. frames is 0 when the compute GS does not
// draw.
gsc_costs :: proc() -> (cpu, gpu: f64, frames: int) {
	if !gsc_on() {return}
	return f64(live_ns) / 1e6, f64(gsc_gpu_ns) / 1e6, int(live.frames)
}

@(private = "file")
report_end: string // gsc_report's lines as gsc_stop found them: the last report comes after it

// The compute GS's lines in a player's report: what a vblank had of each.
gsc_report :: proc(b: ^strings.Builder) {
	if live == nil {
		strings.write_string(b, report_end)
		return
	}
	if !gsc_on() || live.frames == 0 {return}
	s, n := &live.stats, f64(live.frames)
	a :: proc(v: u64, n: f64) -> f64 {return f64(v) / n}
	fmt.sbprintfln(b, "Drawing, a frame: %.1f submissions, %.0f batches, %.0f dispatches, %.0f primitives, %.0f uploads, %.0f snapshots, %.0f ordered (%.0f steps), %.0f one by one",
		a(s.submits, n), a(s.batches, n), a(s.dispatches, n), a(s.prims, n), a(s.uploads, n), a(s.snaps, n), a(s.ordered, n), a(s.steps, n), a(s.serial, n))
	fmt.sbprintfln(b, "Its thread waited %.1f ms a frame for the chip; read back %d times for the game, %d for colours, %d for copies; the game waited %.1f ms a frame for those",
		f64(gsc_wait_ns) / 1e6 / n, gss_stats.rb_host, gss_stats.rb_clut, gss_stats.rb_copy, f64(gst_stats.wait_ns[.Readback]) / 1e6 / n)
	if ahead.on {fmt.sbprintfln(b, "Shown two frames late %d times of %d", ahead.late, ahead.given)}
	if frames, whole := hurry_counts(); frames > 0 {fmt.sbprintfln(b, "Hurried through %d frames, %d of them drawn", frames, whole)}
}

// Two lines on the device's work so far.
gsc_print :: proc() {
	if live == nil {return}
	if c, p, n := gsc_costs(); n > 0 {fmt.eprintfln("gsc: a frame: %.2f ms to record, %.2f ms on the GPU; %d of %d ended off the game's thread", c / f64(n), p / f64(n), live_later, n)}
	s := &live.stats
	n := max(gsc_gpu_n, 1)
	fmt.eprintfln("gsc: %d submissions, %.2f ms of the GPU's each; %d batches, %d of them on %d pipelines of their own; %d dispatches, %d primitives, %d pixels in %d ordered steps, %d one by one",
		gsc_gpu_n, f64(gsc_gpu_ns) / 1e6 / f64(n), s.batches, gsc_special, gsc_compiled, s.dispatches, s.prims, s.ordered, s.steps, s.serial)
}

// ------------------------------------------------------------- the check

// Bump when the scenes below change.
@(private)
GSC_CHECK_VERSION :: 1

@(private = "file")
rnd :: proc(s: ^u64) -> u32 {
	s^ ~= s^ >> 12
	s^ ~= s^ << 25
	s^ ~= s^ >> 27
	return u32(s^ * 0x2545f4914f6cdd1d >> 32)
}

// The STATE record of a random but valid context: any test, blend, texture
// and format, drawing 256 x 128 pixels at pages 0 (the frame) and 64 (depth),
// its texture from page 128 on, or from the frame.
@(private = "file")
check_state :: proc(out: ^[dynamic]u32, r: ^u64, slot: u32, feedback: bool) {
	s: [64]u32
	f := rnd(r) &~ (1 << 9 | 1 << 18 | 1 << 20) // Z may be written; levels off below
	one :: proc(r: ^u64, of: []u32) -> u32 {return of[rnd(r) % u32(len(of))]}
	s[1], s[2] = 0, 4
	s[3] = one(r, {PSMCT32, PSMCT32, PSMCT24, PSMCT16, PSMCT16S})
	if rnd(r) % 4 == 0 {s[4] = rnd(r)}
	narrow := s[3] == PSMCT16 || s[3] == PSMCT16S
	s[5] = narrow ? s[4] >> 3 & 0x1f | s[4] >> 6 & 0x3e0 | s[4] >> 9 & 0x7c00 | s[4] >> 16 & 0x8000 : s[4]
	s[6], s[7] = 64 * 32, one(r, {PSMZ32, PSMZ24, PSMZ16, PSMZ16S})
	s[8], s[9], s[10], s[11] = rnd(r) % 9, 255 - rnd(r) % 9, rnd(r) % 9, 127 - rnd(r) % 9
	s[12], s[13], s[14], s[15] = rnd(r) % 8, rnd(r) & 255, rnd(r) % 4, 1 + rnd(r) % 3
	for i in 16 ..< 20 {s[i] = rnd(r) % 3}
	s[20], s[22] = rnd(r) & 255, rnd(r) & 0xffffff
	s[56] = s[7] == PSMZ32 ? 0xffffffff : s[7] == PSMZ24 ? 0xffffff : 0xffff
	f &= 0x1fffff
	if feedback {f |= F_TME_BIT}
	z_read, z_write := f & 256 != 0 && s[15] >= 2, f & 256 != 0
	f = f &~ (1 << 13 | 1 << 14 | 1 << 15) | 1 << 13 | u32(z_read) << 14 | u32(z_write) << 15 | u32(!narrow) << 21
	if f & F_TME_BIT != 0 {
		s[24] = feedback ? s[3] : one(r, {PSMCT32, PSMCT24, PSMCT16, PSMT8, PSMT4, PSMT8H, PSMT4HH})
		s[25], s[26] = 1 << (4 + rnd(r) % 4), 1 << (4 + rnd(r) % 4)
		s[27], s[28], s[29] = rnd(r) % 4, one(r, {0, PSMCT16}), rnd(r) % 16
		s[30], s[31] = rnd(r) % 4, rnd(r) % 4
		s[32], s[33] = rnd(r) % 16, 16 + rnd(r) % 100
		s[34], s[35] = rnd(r) % 16, 16 + rnd(r) % 100
		s[36], s[37] = rnd(r) & 255, rnd(r) & 255
		s[42], s[49] = feedback ? 0 : 128 * 32, feedback ? 4 : 2
		f |= 1 << 18
		switch s[24] {
		case PSMT8, PSMT4, PSMT8H, PSMT4HH: s[57] = 1
		}
		s[61] = u32(feedback)
	}
	s[0] = f
	append(out, u32(Gss_Op.State) | 66 << 8, slot)
	append(out, ..s[:])
}
@(private = "file")
F_TME_BIT :: 1 << 1

// The stream of the check's scenes, local memory zero before them.
@(private)
gsc_check_stream :: proc() -> (w: [dynamic]u32) {
	r := u64(0x5053_3247_5343_0001)
	// Texels: eight pages of noise.
	for p in u32(0) ..< 8 {
		append(&w, u32(Gss_Op.Upload) | (2 + 129 * 32) << 8, 32)
		for b in u32(0) ..< 32 {
			append(&w, (128 + p) * 32 + b)
			for _ in 0 ..< 64 {append(&w, rnd(&r))}
			for _ in 0 ..< 64 {append(&w, max(u32))}
		}
	}
	append(&w, u32(Gss_Op.Clut) | 514 << 8, 0)
	for _ in 0 ..< 512 {append(&w, rnd(&r))}
	KINDS := [?][2]u32{{3, 3}, {3, 3}, {6, 2}, {6, 2}, {1, 2}, {0, 1}}
	for scene in u32(0) ..< 24 {
		slot := scene % GSS_STATES
		check_state(&w, &r, slot, scene % 6 == 5)
		kind := KINDS[rnd(&r) % len(KINDS)]
		n := (3 + rnd(&r) % 6) * kind[1]
		append(&w, u32(Gss_Op.Draw) | (5 + 10 * n) << 8, kind[0], slot, 0, n)
		for i in 0 ..< n {
			x, y := i32(rnd(&r) % (280 * 16)) - 12 * 16, i32(rnd(&r) % (150 * 16)) - 11 * 16
			if kind[0] == 6 && i & 1 == 1 && scene & 1 == 0 { // some small, on whole pixels
				at := len(w) - 10
				x, y = i32(w[at]) + i32(1 + rnd(&r) % 40) * 16, i32(w[at + 1]) + i32(1 + rnd(&r) % 40) * 16
			}
			q := 1 + f32(rnd(&r) % 64) / 32
			append(&w, u32(x), u32(y), rnd(&r) >> (rnd(&r) % 9), rnd(&r))
			append(&w, transmute(u32)(f32(rnd(&r) % 512) / 128), transmute(u32)(f32(rnd(&r) % 512) / 128), transmute(u32)q)
			append(&w, transmute(u32)(f32(rnd(&r) % 4096) / 16), transmute(u32)(f32(rnd(&r) % 4096) / 16), transmute(u32)f32(rnd(&r) & 255))
		}
	}
	append(&w, u32(Gss_Op.Scanout) | 26 << 8, 1, PSMCT32, 0, 4, 0, 0, 256, 128)
	for _ in 9 ..< 26 {append(&w, 0)}
	return
}

// Whether g draws the scenes as the software GS does, with the generic
// pipelines and with some of their own. Leaves its local memory zero.
@(private)
gsc_check :: proc(g: ^Gsc) -> bool {
	w := gsc_check_stream()
	defer delete(w)
	p := new(Gss_Player)
	defer {
		for q in p.pics {delete(q.px)}
		delete(p.pics)
		free(p)
	}
	got := make([]u32, VRAM_WORDS)
	defer delete(got)
	gss_play(p, w[:], got)
	if p.bad != 0 || len(p.pics) != 1 {
		fmt.eprintln("gsc: the check's own scenes are wrong")
		return false
	}
	all := [16]u32{0 ..< 16 = max(u32)}
	for own in ([2]int{0, 6}) {
		gsc_own(own)
		gsc_exec(g, w[:])
		g.readback(g, &all[0], got)
		gsc_own(-1)
		if g.lost {return false}
		bad := 0
		for v, i in got {bad += int(v != p.vram[i])}
		px := gsc_picture(g.pic)
		for y in 0 ..< 128 {bad += int(!slice.equal(px[y * DISP_W:][:256], p.pics[0].px[y * 256:][:256]))}
		if bad != 0 {
			fmt.eprintfln("gsc: the check's scenes come out wrong on this device, %d words%s", bad, own > 0 ? ", with pipelines of their own" : "")
			return false
		}
		gsc_fill(g, nil)
	}
	return !g.lost
}

// ------------------------------------------------------------- the file

// <data>/gsc-cache: the check's result for one device, driver and set of
// shaders, and what the driver compiled. Little endian: magic, the
// fingerprint of those, what came of it, then a hash of the rest.
@(private)
Gsc_File :: struct {
	verdict: Gsc_Verdict,
	tries:   u8, // begun and never ended: the driver may have died of it
	data:    []u8,
}

@(private)
Gsc_Verdict :: enum u8 {
	Unknown,
	Right,
	Wrong,
}

@(private = "file")
FILE_MAGIC :: 0x31435347 // "GSC1"
@(private = "file")
FILE_HEAD :: 24

@(private)
gsc_file_read :: proc(path: string, print: u64) -> (f: Gsc_File) {
	if path == "" {return}
	b, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(b) < FILE_HEAD {return}
	if endian.unchecked_get_u32le(b) != FILE_MAGIC || endian.unchecked_get_u64le(b[8:]) != print {return}
	f.verdict = b[4] <= u8(max(Gsc_Verdict)) ? Gsc_Verdict(b[4]) : .Unknown
	f.tries = b[5]
	if xxhash.XXH3_64_default(b[FILE_HEAD:]) == endian.unchecked_get_u64le(b[16:]) {f.data = b[FILE_HEAD:]}
	return
}

@(private)
gsc_file_write :: proc(path: string, print: u64, f: Gsc_File) {
	if path == "" {return}
	b := make([]u8, FILE_HEAD + len(f.data))
	defer delete(b)
	endian.unchecked_put_u32le(b, FILE_MAGIC)
	b[4], b[5] = u8(f.verdict), f.tries
	endian.unchecked_put_u64le(b[8:], print)
	copy(b[FILE_HEAD:], f.data)
	endian.unchecked_put_u64le(b[16:], xxhash.XXH3_64_default(b[FILE_HEAD:]))
	if err := core.write_file_atomic(path, b); err != nil {fmt.eprintln("gsc: cannot write", path, err)}
}
