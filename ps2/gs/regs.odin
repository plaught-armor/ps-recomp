// GS register state, fed by the GIF. A renderer hooks in through state.write
// and state.transfer; without one only the side effects the EE can observe
// (CSR SIGNAL/FINISH, interrupts) are emulated.
package ps2_gs

import "core:fmt"
import "ps:core"
import cpu "../cpu"
import mem "../mem"

GS_PRIM :: 0x00
GS_RGBAQ :: 0x01
GS_ST :: 0x02
GS_UV :: 0x03
GS_XYZF2 :: 0x04
GS_XYZ2 :: 0x05
GS_FOG :: 0x0a
GS_XYZF3 :: 0x0c
GS_XYZ3 :: 0x0d
GS_SCANMSK :: 0x22
GS_TRXDIR :: 0x53
GS_HWREG :: 0x54
GS_SIGNAL :: 0x60
GS_FINISH :: 0x61
GS_LABEL :: 0x62

// Bumped by every register write that changes the drawing context
// (decode_ctx), and by snapshot loads: draw keeps the last context it
// decoded while this and PRIM's attribute bits are unchanged. A write of
// the value a register already holds changes no context and does not bump
// it, except where the write itself acts: a TRXDIR (gs_write), or a CLUT
// load that changes what draws read (clut_load). Not emulated
// state, so not saved; never reused, so a load cannot bring back a stale one.
@(private)
ctx_gen: u64 = 1

GS_CSR_SIGNAL :: 0x1
GS_CSR_FINISH :: 0x2

state: struct {
	regs:    [0x64]u64,
	q:       f32, // from the last ST, latched into RGBAQ
	siglbl:  u64,
	// Renderer entry points: every register write, after it is stored, and
	// host-to-local transfer data.
	write:    proc(reg: u8, v: u64) `snap:"keep"`,
	transfer: proc(data: []u8) `snap:"keep"`,
}

// Write a GS general register (GIF A+D, REGLIST, or decoded PACKED data).
// No bounds checks: reg is range-checked first.
gs_write :: proc(reg: u8, v: u64) #no_bounds_check {
	if reg >= len(state.regs) {return}
	if cpu.debug == 3 {debug_write(reg, v)}
	when ODIN_ARCH != .wasm32 {
		if gst_on {gst_write(reg, v)} else {gs_write_back(reg, v)}
	} else {
		gs_write_back(reg, v)
	}
	gs_write_front(reg, v)
}

// The front end's half of gs_write: what the EE sees of SIGNAL, FINISH and
// LABEL writes (SIGLBLID, CSR, the GS interrupt).
@(private)
gs_write_front :: #force_inline proc(reg: u8, v: u64) {
	switch reg {
	case GS_SIGNAL: // ID/IDMSK into SIGLBLID low word
		m := v >> 32
		state.siglbl = (state.siglbl &~ m) | (v & m & 0xffffffff)
		gs_raise(GS_CSR_SIGNAL, 0x100)
	case GS_FINISH:
		gs_raise(GS_CSR_FINISH, 0x200)
	case GS_LABEL:
		m := (v >> 32) << 32
		state.siglbl = (state.siglbl &~ m) | ((v << 32) & m)
	}
}

// A PACKED qword's GS write for register nibble r: the register and value,
// or ok false for a NOP. ST sets Q and RGBAQ takes it. An A+D address is
// not range-checked here.
gs_packed_decode :: #force_inline proc(r: u8, lo, hi: u64) -> (reg: u8, v: u64, ok: bool) {
	switch r {
	case GS_PRIM:
		return GS_PRIM, lo & 0x7ff, true
	case GS_RGBAQ:
		q := u64(transmute(u32)state.q)
		return GS_RGBAQ, lo & 0xff | (lo >> 24) & 0xff00 | (hi & 0xff) << 16 | (hi >> 8) & 0xff000000 | q << 32, true
	case GS_ST:
		state.q = transmute(f32)u32(hi)
		return GS_ST, lo, true
	case GS_UV:
		return GS_UV, lo & 0x3fff | (lo >> 16) & 0x3fff0000, true
	case GS_XYZF2:
		xyz := lo & 0xffff | (lo >> 16) & 0xffff0000 | ((hi >> 4) & 0xffffff) << 32 | ((hi >> 36) & 0xff) << 56
		return hi & (1 << 47) != 0 ? GS_XYZF3 : GS_XYZF2, xyz, true
	case GS_XYZ2:
		xyz := lo & 0xffff | (lo >> 16) & 0xffff0000 | (hi & 0xffffffff) << 32
		return hi & (1 << 47) != 0 ? GS_XYZ3 : GS_XYZ2, xyz, true
	case GS_FOG:
		return GS_FOG, ((hi >> 36) & 0xff) << 56, true
	case 0xe: // A+D
		return u8(hi), lo, true
	case 0xf: // NOP
		return 0, 0, false
	case:
		return r, lo, true
	}
}

// Whether PACKED data goes to the GS thread whole (gs_packed) and Q lives
// there: not on wasm, not without the thread, and not under debug 3, whose
// debug_write must see every register write.
@(private)
gs_bulk :: #force_inline proc() -> bool {
	when ODIN_ARCH == .wasm32 {
		return false
	} else {
		return gst_on && cpu.debug != 3
	}
}

// A GIFtag sets Q to 1.0: on the GS thread when it owns Q (gs_bulk).
gs_q_reset :: proc() {
	when ODIN_ARCH != .wasm32 {
		if gs_bulk() {
			gst_q_reset()
			return
		}
	}
	state.q = 1
}

// A PACKED tag's qwords in data, the first for nibble reg of the nreg in
// regs (a GIFtag's REGS; nreg 1-16), handed to the GS thread to decode.
// The front runs what the EE sees of them here: an A+D write to SIGNAL,
// FINISH or LABEL (no other nibble reaches those). False, with nothing
// done, when the caller must decode them itself (gs_bulk).
gs_packed :: proc(regs: u64, nreg, reg: u32, data: []u8) -> bool #no_bounds_check {
	when ODIN_ARCH == .wasm32 {
		return false
	} else {
		if !gs_bulk() {return false}
		gst_packed(regs, nreg, reg, data)
		ad: u32 // nibble indexes that hold A+D
		for k in 0 ..< nreg {
			if (regs >> (4 * k)) & 0xf == 0xe {ad |= 1 << k}
		}
		if ad == 0 {return true}
		q := ([^]u64)(raw_data(data))
		r := reg
		for i in 0 ..< len(data) / 16 {
			if ad & (1 << r) != 0 {
				a := u8(q[2 * i + 1])
				if a >= GS_SIGNAL && a <= GS_LABEL {gs_write_front(a, q[2 * i])}
			}
			r += 1
			if r == nreg {r = 0}
		}
		return true
	}
}

// The back end's half of gs_write: store, context generation, renderer hook.
gs_write_back :: proc(reg: u8, v: u64) #no_bounds_check {
	old := state.regs[reg]
	state.regs[reg] = v
	switch reg {
	case GS_PRIM, GS_RGBAQ, GS_ST, GS_UV, GS_XYZF2, GS_XYZ2, GS_FOG, GS_XYZF3, GS_XYZ3, GS_HWREG:
	// TRXDIR starts a transfer into local memory whatever its value.
	case GS_TRXDIR: ctx_gen += 1
	// Anything else changes the context only with its value. Games write
	// the same TEST, ALPHA, TEX0... per object: about 70% of the bumps. A
	// TEX0/TEX2 write's CLUT load bumps where it changes what draws read
	// (clut_load), and TEX2's rewrite of TEX0 where it changes TEX0 (write).
	case: ctx_gen += u64(v != old)
	}
	if state.write != nil {state.write(reg, v)}
}

// The debug prints of gs_write and gs_raise, kept out of line: fmt inlined
// into gs_write, which every GIF register write calls, gave it a 0x478 B
// frame and six pushes on every call.
@(private = "file")
debug_write :: #force_no_inline proc(reg: u8, v: u64) {fmt.eprintfln("gs: %02x = %016x", reg, v)}

@(private = "file")
debug_raise :: #force_no_inline proc(bit: u32) {fmt.eprintfln("gs: raise %x imr %x", bit, mem.gs_imr)}

// Set a CSR event bit and interrupt the EE unless IMR masks it. A FINISH
// may be held for a later EE cycle (mem.finish_hold_hook).
@(private)
gs_raise :: proc(bit: u32, imr_mask: u32) {
	if bit == GS_CSR_FINISH && mem.finish_hold_hook != nil && mem.finish_hold_hook() {return}
	gs_set(bit, imr_mask)
}

// A FINISH held by mem.finish_hold_hook comes due.
finish_raise :: proc() {gs_set(GS_CSR_FINISH, 0x200)}

@(private = "file")
gs_set :: proc(bit: u32, imr_mask: u32) {
	mem.gs_csr |= bit
	if cpu.debug == 2 {debug_raise(bit)}
	if mem.gs_imr & imr_mask == 0 {
		mem.intc_raise(mem.INTC_GS)
	}
}

// IMAGE-mode GIF data, bound for local memory through HWREG.
gs_image :: proc(data: []u8) {
	when ODIN_ARCH != .wasm32 {
		if gst_on {gst_transfer(data);return}
	}
	if state.transfer != nil {state.transfer(data)}
}

// Privileged GS register (PMODE, DISPFBn, DISPLAYn, ...) by byte offset,
// masked to mem.gsregs.
gs_priv :: proc(off: u32) -> u64 #no_bounds_check {
	return (^u64)(&mem.gsregs[off & (len(mem.gsregs) - 8)])^
}

// The ones a scanout reads (SCANOUT's words 10 on, docs/gs-stream.md), in
// order: PMODE, SMODE2, DISPFB1, DISPLAY1, DISPFB2, DISPLAY2, BGCOLOR.
@(private, rodata)
SCAN_REGS := [7]u32{0x00, 0x20, 0x70, 0x80, 0x90, 0xa0, 0xe0}
@(private)
Scan_Regs :: [7]u64

@(private)
scan_regs :: proc() -> (r: Scan_Regs) {
	for off, i in SCAN_REGS {r[i] = gs_priv(off)}
	return
}

// Emulated state, saved and restored by snapshots (snap.odin).
gs_snap :: proc() {
	core.snap_add(&state)
	append(&core.snap_hooks, core.Snap_Hook{save = proc(_: int) {}, load = proc(_: int) {
		ctx_gen += 1
		tc_flush() // local memory and the CLUT are restored
	}})
}
