// Read-circuit output: turns the displayed frame buffer into an RGBA8888
// image for the host window.
package ps2_gs

import "core:fmt"
import "core:math/bits"

DISP_W :: 640
DISP_H :: 576 // PAL's whole picture; most games show 448 (NTSC) or 512 (PAL)

screen: [DISP_W * DISP_H]u32
// Headless with no picture wanted this vblank: scanout returns the size
// without filling `screen`. VRAM and GS state are untouched either way.
skip_readout: bool
// Set by the host each vblank: headless, with no picture due soon (a shot
// or the COMPAT lit count). Draws are then skipped only into a buffer the
// display has shown, while the game flips, and while no draw or transfer has
// read a shown buffer back; see track_display.
skip_wanted: bool
// Set by the host when snapshots or rollback are in use (SNAPTEST, RBTEST,
// netplay): no draw is skipped, since the shown set and the feedback latch
// are not in the snapshot and a replay must draw what the first run drew.
replays: bool
@(private)
disp_logged: u64

// The last software scanout's rect and tc_main.gen when it ran. A scanout of
// the same rect, with no page of it written since (page_gen, stamped here as
// resolve stamps), leaves `screen` as it is. scan_ok is false until the next
// fill: at start, after tc_flush (local memory restored) and after a scanout
// that filled nothing.
@(private)
Scan_Rect :: struct {
	fbp, fbw, psm, dbx, dby: u32,
	w, h:                    int,
}
@(private)
scan_last: Scan_Rect
@(private)
scan_gen: u64
@(private)
scan_ok: bool
// Whether the last scanout may have changed `screen`: false only when
// scan_same kept it as it was. The host uploads the screen only when this is
// set, so the texture's version marks each new image (web/play.js).
scan_fresh: bool
// Interlaced frame mode (SMODE2 INT and FFMD) at the last scanout. Games
// draw the two fields' buffers half a field line apart (XYOFFSET), which a
// TV lines up by showing the odd field lower; shown at one height, the
// picture shakes. The window shows each scanout averaged with the one
// before it instead (as PCSX2's blend and other PS2 recomps do); `screen`
// and shots are not blended.
frame_fields: bool

// Buffers the display has shown since the last reset. A draw whose FRAME
// FBP is one of them (exact base) is the picture itself, redrawn every
// frame while the game flips; a draw to any other FBP builds something the
// picture is made from (a texture, an offscreen buffer) and always runs.
@(private)
Shown :: struct {
	fbp, fbw, psm, h, dby: u32, // fbp in blocks; h and dby in rows
}
@(private)
SHOWN_MAX :: 4
@(private)
shown: [SHOWN_MAX]Shown
@(private)
n_shown: int
// DISPFB FBP per circuit at the last vblank, to see flips.
@(private)
last_fbp := [2]u32{max(u32), max(u32)}
// Vblanks since a circuit's DISPFB FBP last changed. Within FLIP_WINDOW the
// game is flipping (20 fps and up); past it the screen is held, and a held
// screen may be drawn only once, so nothing is skipped.
@(private)
since_flip: u32 = FLIP_WINDOW + 1
@(private)
FLIP_WINDOW :: 2
// A draw textured from, or a transfer read, a shown buffer: its content is
// read, so skipping draws into it is no longer safe until the display resets.
@(private)
feedback: bool
// Whether draw skips draws into shown buffers now (decode_ctx sets
// Ctx.on_display; draw checks both).
@(private)
skip_on: bool
// Whether the skip has been reported turning off and on, by skip_on: only
// the first of each is logged.
@(private)
skip_logged: [2]bool

// Clear the shown buffers and the feedback latch: CSR RESET only. A fifth
// base or a width, format or height change resets the shown set in
// track_display but keeps the latch, on purpose: a buffer once read back
// may be read again, so keeping the skip off is the safe side. A snapshot
// load keeps both (snapshots turn the skip off; see replays).
display_reset :: proc() {
	when ODIN_ARCH != .wasm32 {
		if gst_on {gst_reset();return}
	}
	display_reset_back()
}

display_reset_back :: proc() {
	n_shown, feedback, skip_on = 0, false, false
	last_fbp = {max(u32), max(u32)}
	since_flip = FLIP_WINDOW + 1
	ctx_gen += 1
}

// The display tracking above, which is host state: a compat probe
// (ps2/host/probe.odin) keeps it across its branches, so the run goes on as
// if they never ran.
Display_Track :: struct {
	shown:       [SHOWN_MAX]Shown,
	n_shown:     int,
	last_fbp:    [2]u32,
	since_flip:  u32,
	feedback:    bool,
	skip_on:     bool,
	skip_logged: [2]bool,
	disp_logged: u64,
}

display_track_get :: proc() -> Display_Track {
	when ODIN_ARCH != .wasm32 {gst_join(.Probe)}
	return {shown, n_shown, last_fbp, since_flip, feedback, skip_on, skip_logged, disp_logged}
}

// Set the tracking back; the cached drawing context may have seen another.
display_track_set :: proc(t: Display_Track) {
	when ODIN_ARCH != .wasm32 {gst_join(.Probe)}
	shown, n_shown, last_fbp, since_flip = t.shown, t.n_shown, t.last_fbp, t.since_flip
	feedback, skip_on, skip_logged, disp_logged = t.feedback, t.skip_on, t.skip_logged, t.disp_logged
	ctx_gen += 1
}

// Once per vblank, before the read circuit: note each enabled circuit's
// DISPFB in the shown set, see whether the game flips, and decide skip_on.
// The set resets when a buffer's width, format or height changes, or a
// fifth base appears (the game moved its buffers).
@(private)
track_display :: proc(r: ^Scan_Regs) {
	flipped := false
	for circ in u32(0) ..< 2 {
		if r[0] & (1 << circ) == 0 {continue}
		dispfb, display := r[2 + 2 * circ], r[3 + 2 * circ]
		b := Shown {
			fbp = u32(dispfb & 0x1ff) * 32,
			fbw = u32(dispfb >> 9) & 0x3f,
			psm = u32(dispfb >> 15) & 0x1f,
			h   = (u32(display >> 44) & 0x7ff + 1) / (u32(display >> 27) & 3 + 1),
			dby = u32(dispfb >> 43) & 0x7ff,
		}
		if b.fbp != last_fbp[circ] {
			flipped = flipped || last_fbp[circ] != max(u32)
			last_fbp[circ] = b.fbp
		}
		found, changed := false, false
		for e in shown[:n_shown] {
			if e.fbw != b.fbw || e.psm != b.psm || e.h != b.h {changed = true}
			if e == b {found = true}
		}
		if found && !changed {continue}
		if changed || n_shown == SHOWN_MAX {n_shown = 0}
		shown[n_shown] = b
		n_shown += 1
		ctx_gen += 1
	}
	since_flip = flipped ? 0 : min(since_flip + 1, FLIP_WINDOW + 1)
	on := skip_wanted && !replays && since_flip <= FLIP_WINDOW && !feedback
	if on != skip_on && skip_wanted && !skip_logged[int(on)] {
		skip_logged[int(on)] = true
		fmt.eprintfln("gs: headless skip of shown-buffer draws %s (%d shown); later toggles not logged", on ? "on" : "off", n_shown)
	}
	skip_on = on
}

// The blocks [lo, hi) holding rows y ..< y+h of a buffer at block bp, bw
// 64-pixel units wide, in format psm: whole rows of pages, so a superset.
@(private)
rows_span :: proc(bp, bw, psm, y, h: u32) -> (lo, hi: u32) {
	pw, ph: u32 = 64, 32 // a page's size in pixels: 32-bit, and the H formats
	if psm != PSMT8H && psm != PSMT4HL && psm != PSMT4HH {
		switch psm_bits(psm) {
		case 16: ph = 64
		case 8: pw, ph = 128, 64
		case 4: pw, ph = 128, 128
		}
	}
	y0, y1 := y, y + max(h, 1)
	if y1 > 2048 {y0, y1 = 0, 2048} // wraps: take every row
	per_row := max(bw * 64 / pw, 1) * 32 // blocks
	return bp + y0 / ph * per_row, bp + (y1 + ph - 1) / ph * per_row
}

// A draw or transfer reads rows y ..< y+h of the buffer at block bp: if any
// of it lies in a shown buffer, stop skipping until the display resets.
@(private)
shown_read :: proc(bp, bw, psm, y, h: u32) {
	if feedback {return}
	lo, hi := rows_span(bp, bw, psm, y, h)
	shown_read_blocks(lo, hi)
}

// A read of blocks [lo, hi): if any lies in a shown buffer, latch.
@(private)
shown_read_blocks :: proc(lo, hi: u32) {
	if feedback {return}
	for e in shown[:n_shown] {
		elo, ehi := rows_span(e.fbp, e.fbw, e.psm, e.dby, e.h)
		if lo < ehi && elo < hi {
			feedback, skip_on = true, false
			if skip_wanted {
				fmt.eprintfln("gs: shown buffer at block %x read back from block %x; headless draw skip off until the display resets", e.fbp, lo)
			}
			return
		}
	}
}

// Copy the active read circuit into `screen`; returns the visible size.
scanout :: proc() -> (w, h: int) {
	r := scan_regs()
	when ODIN_ARCH != .wasm32 {
		if gsc_ahead_on() {
			gsc_ahead_frame(&r)
			rect, _, on := scan_circuit(&r)
			return on ? min(rect.w, DISP_W) : 0, on ? min(rect.h, DISP_H) : 0
		}
	}
	return scanout_now(&r)
}

// scanout with the registers r, on the thread the GS runs on or once it has
// nothing left to do.
@(private)
scanout_now :: proc(r: ^Scan_Regs) -> (w, h: int) {
	hurry_vblank(r)
	if !gss_on {return scanout_sw(r)}
	gss.scan_on = false
	w, h = scanout_sw(r)
	gss_frame(gss.scan_on, gss.scan, r)
	return
}

// What the registers show: circuit 1 if on, else 2, whole, and whether the
// picture is one field's of two (frame_fields). on is false with both off.
@(private)
scan_circuit :: proc(r: ^Scan_Regs) -> (rect: Scan_Rect, fields, on: bool) {
	if r[0] & 3 == 0 {return}
	circ := r[0] & 1 != 0 ? 0 : 1
	dispfb, display := r[2 + 2 * circ], r[3 + 2 * circ]
	rect = {
		fbp = u32(dispfb & 0x1ff) * 32,
		fbw = u32(dispfb >> 9) & 0x3f,
		psm = u32(dispfb >> 15) & 0x1f,
		dbx = u32(dispfb >> 32) & 0x7ff,
		dby = u32(dispfb >> 43) & 0x7ff,
		w   = int((display >> 32 & 0xfff + 1) / (display >> 23 & 0xf + 1)),
		h   = int((display >> 44 & 0x7ff + 1) / (display >> 27 & 3 + 1)),
	}
	// Interlaced frame mode (SMODE2 INT and FFMD): DH counts both fields,
	// but each field reads the same buffer lines, so it is half as tall.
	fields = r[1] & 3 == 3
	if fields {rect.h /= 2}
	return rect, fields, true
}

@(private)
scanout_sw :: proc(r: ^Scan_Regs) -> (w, h: int) {
	band_join()
	scan_fresh = true
	track_display(r)
	rect, fields, on := scan_circuit(r)
	if !on {
		scan_ok = false
		if hw_on {hw_frame(0, 0, 0, 0, 0, 0, 0)}
		return 0, 0
	}
	frame_fields = fields
	circ := r[0] & 1 != 0 ? 0 : 1
	display := r[3 + 2 * circ]
	key := (r[2 + 2 * circ] &~ 0x1ff) ~ display << 1 ~ r[0] << 7 // ignore page flips
	if key != disp_logged {
		disp_logged = key
		fmt.eprintfln("gs: display c%d fbp %x fbw %d psm %x at %d,%d size %dx%d (mag %d,%d)",
			circ + 1, rect.fbp, rect.fbw, rect.psm, rect.dbx, rect.dby, rect.w, rect.h, display >> 23 & 0xf, display >> 27 & 3)
	}
	w, h = min(rect.w, DISP_W), min(rect.h, DISP_H)
	rect.w, rect.h = w, h
	if hw_on {
		scan_ok = false
		present := skip_present
		skip_present ||= hurry.hide
		hw_frame(rect.psm, rect.fbp, rect.fbw, rect.dbx, rect.dby, w, h)
		skip_present = present
		return
	}
	if hurry.hide {
		scan_ok, scan_fresh = false, false
		return
	}
	if gss_on {gss.scan, gss.scan_on = rect, true}
	if skip_readout { // headless, no picture due: the size is enough
		scan_ok = false
		return
	}
	if gss_live { // the consumer shows the picture (gss_frame)
		scan_ok, scan_fresh = false, false
		if !gss_no_screen() {gss_screen()}
		return
	}
	if scan_same(rect) {
		scan_fresh = false
		return
	}
	scan_fill(rect)
	return
}

// Copies the displayed rectangle s into `screen`.
@(private)
scan_fill :: proc(rect: Scan_Rect) {
	psm, fbp, fbw, dbx, dby, w, h := rect.psm, rect.fbp, rect.fbw, rect.dbx, rect.dby, rect.w, rect.h
	if r := row_init(psm); r.ok && (r.wide || psm == PSMCT16 || psm == PSMCT16S) {
		// The band workers each fill a share of the rows (band_job); the
		// join above left them idle, the one after makes `screen` whole.
		if band.n > 0 && h > 1 {
			j := band_slot(BAND_SCAN)
			j.scan = rect
			band_publish()
			band_join()
		} else {
			scanout_part(rect, 0, h)
		}
	} else {
		for y in 0 ..< h {
			row := screen[y * DISP_W:]
			for x in 0 ..< w {
				c := read_raw(psm, fbp, fbw, dbx + u32(x), dby + u32(y))
				row[x] = scanout_rgba(c, psm == PSMCT16 || psm == PSMCT16S)
			}
		}
	}
}

// Whether `screen` already holds rect: the last fill was of rect and no page
// it spans was written since. Stamps tc_main's pending writes (as resolve
// does) and starts a new generation, so later writes stamp above scan_gen.
@(private)
scan_same :: proc(rect: Scan_Rect) -> bool #no_bounds_check {
	tc := &tc_main
	tc_stamp(tc)
	tc.pending = {}
	same := scan_ok && rect == scan_last && rect.fbw != 0
	if same {
		pages: Page_Set
		page_rect(rect.psm, rect.fbp, rect.fbw, rect.dbx, rect.dby,
			rect.dbx + u32(rect.w), rect.dby + u32(rect.h), &pages)
		outer: for w, i in pages {
			for b := w; b != 0; b &= b - 1 {
				if tc.page_gen[u32(i) * 64 + u32(bits.count_trailing_zeros(b))] > scan_gen {
					same = false
					break outer
				}
			}
		}
	}
	scan_last, scan_gen, scan_ok = rect, tc.gen, true
	tc.gen += 1
	return same
}

// A displayed pixel as RGBA8888: 16-bit colours widened (5 bits to the top
// of each byte), alpha forced opaque.
@(private)
scanout_rgba :: #force_inline proc(c: u32, narrow: bool) -> u32 {
	c := c
	if narrow {c = (c & 0x1f) << 3 | (c & 0x3e0) << 6 | (c & 0x7c00) << 9}
	return c | 0xff000000
}

// Rows [y0, y1) of scanout's rect s, a 32-, 24- or 16-bit colour buffer.
@(private)
scanout_part :: proc(s: Scan_Rect, y0, y1: int) {
	r := row_init(s.psm)
	if r.wide {
		scanout_rows(&r, s.fbp, s.fbw, s.dbx, s.dby, s.w, y0, y1, true)
	} else {
		scanout_rows(&r, s.fbp, s.fbw, s.dbx, s.dby, s.w, y0, y1, false)
	}
}

// scanout for a 32- or 24-bit buffer, or a 16-bit colour one: each row's
// address math once (row_seek), then two table reads per pixel, as draw
// does. A wide row's 8 pixels from a column's start are one block's four
// word pairs at its first word + 0, 4, 8, 12 (col32_pairs), so they take
// one address. Reads the same words read_raw would; alpha is forced, so
// a 24-bit format's mask changes nothing.
@(private)
scanout_rows :: proc(r: ^Row, fbp, fbw, dbx, dby: u32, w, y0, y1: int, $WIDE: bool) #no_bounds_check {
	for y in y0 ..< y1 {
		row := screen[y * DISP_W:]
		row_seek(r, fbp, fbw, dby + u32(y))
		x := 0
		when WIDE {
			for ; x < w && (dbx + u32(x)) & 7 != 0; x += 1 {
				row[x] = scanout_rgba(row_read_w(r, row_addr_w(r, dbx + u32(x), true), true), false)
			}
			for ; x + 8 <= w; x += 8 {
				a := row_addr_w(r, dbx + u32(x), true)
				for j in 0 ..< 4 {
					row[x + 2 * j] = vram[a + u32(4 * j)] | 0xff000000
					row[x + 2 * j + 1] = vram[a + u32(4 * j) + 1] | 0xff000000
				}
			}
		}
		for ; x < w; x += 1 {
			a := row_addr_w(r, dbx + u32(x), WIDE)
			row[x] = scanout_rgba(row_read_w(r, a, WIDE), !WIDE)
		}
	}
}

// Debug: write the texture TEX0_1 currently names, as raw indices (8/4-bit)
// or colours, to a PPM.
dump_tex :: proc(path: string) -> []u8 {
	band_join()
	t0 := state.regs[0x06]
	tbp, tbw, psm := u32(t0) & 0x3fff, u32(t0 >> 14) & 0x3f, u32(t0 >> 20) & 0x3f
	w, h := u32(1) << (u32(t0 >> 26) & 0xf), u32(1) << (u32(t0 >> 30) & 0xf)
	fmt.eprintfln("gs: dump tex tbp %x tbw %d psm %x %dx%d", tbp, tbw, psm, w, h)
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, fmt.tprintf("P6\n%d %d\n255\n", w, h))
	for y in 0 ..< h {
		for x in 0 ..< w {
			c := read_raw(psm, tbp, tbw, x, y)
			if psm_bits(psm) <= 8 {c = c * 0x010101}
			append(&buf, u8(c), u8(c >> 8), u8(c >> 16))
		}
	}
	return buf[:]
}
