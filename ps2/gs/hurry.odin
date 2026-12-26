// Fast-forward's share of the GS. While the host hurries (hurry_set) most of the
// game's frames are not drawn: a frame is whole about every HURRY_PICTURE, the
// draws of the ones between are left out, and only whole ones are shown. All else
// runs: registers, transfers, copies, and draws into any buffer that is not drawn
// anew every frame, so what the game makes once is there afterwards.
//
// A frame ends where the game shows another buffer (DISPFB), at its place among
// the draws. A game that never does draws elsewhere and copies each picture into
// the one buffer it shows (hurry_copy): the draws of whole stretches of vblanks
// are left out there, then all are drawn, the copies only once the frames they
// come from are whole. A game that does neither, or that ever reads local memory
// back, has every frame drawn.
package ps2_gs

import "base:intrinsics"
import "core:time"

@(private = "file")
HURRY_PICTURE :: 30 * time.Millisecond
// Frames in which a buffer was drawn, one at least in each HURRY_NEAR, before its
// draws may be left out.
@(private = "file")
HURRY_KNOWN :: 4
@(private = "file")
HURRY_NEAR :: 3
// Vblanks without a flip until the game counts as not flipping.
@(private = "file")
HURRY_STILL :: 8
// Once the hurry is over: the flips until no frame begun in it is shown any more,
// and the vblanks that may take at most.
@(private = "file")
HURRY_FLIPS :: 3
@(private = "file")
HURRY_END :: 16
// Copying: the vblanks in which all is drawn before a copy may show it. A frame
// under way when they begin is not whole, and the one shown may be the one before
// the last.
@(private = "file")
HURRY_SETTLE :: 4

// Copying: what is left out.
@(private = "file")
Hurry_Phase :: enum u8 {
	All, // nothing
	Skip, // every draw
	Settle, // the copies
	Show, // nothing: the picture is whole
}

@(private = "file")
Hurry_Buffer :: struct {
	last: u32, // the frame that last drew into it
	run:  u8, // such frames, up to HURRY_KNOWN
	since: u32, // the frame from which it is not shown: the game may draw it since
}

@(private)
hurry: struct {
	on:       bool, // atomic: the host's
	read:     bool, // atomic: the game reads local memory back
	// The rest is the thread's the GS runs on.
	live:     bool, // on, or a picture not yet whole since
	skip:     bool,
	hide:     bool, // this vblank shows the picture before
	fresh:    bool, // a whole picture not shown yet
	still:    int, // vblanks since the last flip
	over:     int, // vblanks since it went off, 0 while on
	over_at:  u32, // the frame then
	left:     u32, // the last frame of which a draw was left out, 0 none
	shown:    u32, // the buffer the game shows, its page
	frame:    u32,
	whole_at: time.Tick,
	bufs:     [512]Hurry_Buffer, // by FRAME FBP
	// Copying: the buffer shown (its first page, its pages), the vblanks passed, the
	// one of the last copy's first draw, whether the game drew elsewhere since, and
	// when the phase began.
	phase:     Hurry_Phase,
	area:      [2]u32,
	vblank:    u32,
	copy_at:   u32,
	elsewhere: bool,
	settle_at: u32,
	phase_at:  time.Tick,
	wait:      time.Duration, // how long the next skip lasts
	frames:   int, // while on
	whole:    int,
}

// The host's thread: whether it hurries from now on.
hurry_set :: proc(on: bool) {
	if intrinsics.atomic_load(&hurry.on) != on {intrinsics.atomic_store(&hurry.on, on)}
}

// Frames while hurried, and those of them drawn.
hurry_counts :: proc() -> (frames, whole: int) {return hurry.frames, hurry.whole}

// The EE wrote DISPFB of circuit circ.
hurry_flip :: proc(circ: u32, v: u64) {
	if circ != (gs_priv(0) & 1 != 0 ? 0 : 1) {return}
	when ODIN_ARCH != .wasm32 {
		if gst_on {
			gst_flip(v)
			return
		}
	}
	hurry_flip_back(v)
}

@(private)
hurry_flip_back :: proc(v: u64) {
	h := &hurry
	to := u32(v & 0x1ff)
	if to == h.shown {return}
	from := h.shown
	h.shown = to
	if !h.live {return}
	now := time.tick_now()
	h.frame += 1
	h.frames += 1
	h.still = 0
	// Whole: nothing was left out, into any buffer, since the game could draw it.
	if h.left < max(h.bufs[to].since, 1) {
		h.whole_at, h.fresh = now, true
		h.whole += 1
	}
	h.bufs[from].since = h.frame
	hurry_skip(h.over == 0 && !intrinsics.atomic_load(&h.read) && time.tick_diff(h.whole_at, now) < HURRY_PICTURE)
	ctx_gen += 1 // each buffer drawn is noted anew
}

@(private = "file")
hurry_skip :: proc(skip: bool) {
	if hurry.skip == skip {return}
	hurry.skip = skip
	ctx_gen += 1
}

// Once a vblank, before its scanout with the registers r.
@(private)
hurry_vblank :: proc(r: ^Scan_Regs) {
	h := &hurry
	on := intrinsics.atomic_load(&h.on)
	if on && !h.live {
		h.live, h.bufs, h.frame, h.left, h.fresh = true, {}, HURRY_NEAR + 1, 0, false
		h.still, h.whole_at = HURRY_STILL, {}
		h.phase, h.vblank, h.copy_at, h.elsewhere = .All, 1, 0, false
		ctx_gen += 1
	}
	if !h.live {return}
	h.vblank += 1
	if !on && h.over == 0 {h.over_at = h.frame}
	h.over = 0 if on else h.over + 1
	h.still += 1
	flips := h.still <= HURRY_STILL
	if !on || !flips {hurry_skip(false)}
	if rect, _, shows := scan_circuit(r); flips || !shows || h.vblank - h.copy_at > HURRY_STILL || h.over > HURRY_END {
		h.phase = .All
	} else {
		tall: u32 = 64 if rect.psm & 2 != 0 else 32
		h.area = {rect.fbp / 32, max(rect.fbw * ((rect.dby + u32(rect.h) + tall - 1) / tall), 1)}
	}
	if !flips {ctx_gen += 1} // the first draw after a vblank may begin a copy
	h.hide = flips && !h.fresh
	h.fresh = false
	if !on && (!flips && h.phase == .All || h.over > HURRY_END || !h.hide && h.frame - h.over_at >= HURRY_FLIPS) {h.live, h.hide, h.over = false, false, 0}
}

// A context just decoded: whether its draws are left out.
@(private)
hurry_ctx :: proc(c: ^Ctx) {
	h := &hurry
	if !h.live {return}
	page := c.fbp / 32 & 511
	shown := h.still > HURRY_STILL && page - h.area[0] < h.area[1]
	if h.still > HURRY_STILL {hurry_copy(shown)}
	b := &h.bufs[page]
	if b.last != h.frame {
		b.run = min(b.run + 1, HURRY_KNOWN) if h.frame - b.last <= HURRY_NEAR else 1
		b.last = h.frame
	}
	if shown && b.run < HURRY_KNOWN {h.phase = .All}
	c.hurried = (h.skip || h.phase == .Skip || h.phase == .Settle && shown) && b.run >= HURRY_KNOWN
	if c.hurried {h.left = h.frame}
}

// A game that shows one buffer only (area), and a context just decoded: shown if it
// draws there. Its picture is on the screen all the time, so the game must bring it
// there at once, in a vblank: a copy begins with the first draw into area once the
// game drew elsewhere and a vblank has passed since the last one began.
@(private = "file")
hurry_copy :: proc(shown: bool) {
	h := &hurry
	on := h.over == 0 && !intrinsics.atomic_load(&h.read)
	passed := h.vblank != h.copy_at
	h.elsewhere ||= !shown
	if !shown {
		if h.phase == .Show && passed {hurry_copied(on)}
		return
	}
	if !passed || !h.elsewhere {return}
	h.copy_at, h.elsewhere = h.vblank, false
	h.frame += 1
	h.frames += 1
	switch h.phase {
	case .All: if on {h.phase, h.phase_at, h.wait = .Skip, time.tick_now(), HURRY_PICTURE}
	case .Skip: if !on || time.tick_since(h.phase_at) >= h.wait {h.phase, h.phase_at, h.settle_at = .Settle, time.tick_now(), h.vblank}
	case .Settle:
		if h.vblank - h.settle_at >= HURRY_SETTLE {
			h.phase = .Show
			h.whole += 1
		}
	case .Show: hurry_copied(on)
	}
}

// A copy is over that showed a whole picture: draws are left out for twice as long
// as it took to make.
@(private = "file")
hurry_copied :: proc(on: bool) {
	now := time.tick_now()
	hurry.wait = max(2 * time.tick_diff(hurry.phase_at, now), HURRY_PICTURE)
	hurry.phase, hurry.phase_at = .Skip if on else .All, now
}
