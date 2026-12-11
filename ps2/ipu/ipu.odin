// Image Processing Unit: the MPEG-2 macroblock decoder, fed by DMA
// channel 4 (toIPU) and drained by channel 3 (fromIPU). Results follow
// PCSX2's IPU bit for bit.
//
// Commands run on their own coroutine so the decoder reads straight-line:
// when it needs input the in FIFO lacks, or the out FIFO is full, it
// switches back to whoever poked the IPU, and resumes at the next register
// access, FIFO access or DMA kick.
//
// Under FLAT there is no coroutine: a command is restartable. It stops
// where the coroutine would wait and leaves the guest-visible state as the
// coroutine shows it there. Out FIFO full: the rest of that output is kept
// in pend and the command resumes after it. Input dry: the decoder reads
// zero bits until it unwinds, the visible state at the wait is put back,
// and once the input the wait needed arrives the command re-runs from its
// last checkpoint, replaying the quadwords journaled since (ipu_resume).
// Checkpoints sit at the command start, after each output and before the
// final TOP peek, so no output, and no visible state a command word
// written during the wait could clear, lies between a checkpoint and a
// wait for input. A re-run reads guest registers only through values
// latched on its first read (ipu_ctrl_in).
package ps2_ipu

import "base:intrinsics"
import "core:fmt"
import "ps:core"
import cpu "../cpu"
import mem "../mem"

@(private)
Ipu_Mb8 :: struct {
	y:      [16][16]u8,
	cb, cr: [8][8]u8,
}

@(private)
Ipu_Mb16 :: struct {
	y:      [16][16]i16,
	cb, cr: [8][8]i16,
}

@(private)
Ipu :: struct {
	ctrl:     u32, // IPU_CTRL without IFC, OFC and CBP
	cmd:      u32, // last command word written
	data:     u32, // IPU_CMD result
	top:      u32,
	busy:     bool, // a command is running (CTRL BUSY)
	cmd_busy: bool, // FDEC/VDEC result pending (CMD BUSY)
	top_busy: bool,

	// Bit buffer: up to three quadwords from the in FIFO; bp bits of the
	// first are consumed, fp quadwords are valid.
	buf:      [3]u128,
	bp, fp:   u32,

	in_fifo:  [8]u128,
	out_fifo: [8]u128,
	in_r, in_n, out_r, out_n: u32,
	ch4_end:  bool, // the toIPU chain ends once QWC drains

	th0, th1: i32,
	iq, niq:  [64]u8,
	vqclut:   [16]u16,

	// Decoder state, set up by each command.
	mpeg1, ivf, alt, qst, fpfd: bool,
	idp, coding: u32,
	qs:       i32,
	dc_pred:  [3]i32,
	modes:    u32,
	cbp:      u32,

	block:    [64]i16,
	mb8:      Ipu_Mb8,
	mb16:     Ipu_Mb16,
	rgb32:    [256]u32,
	rgb16:    [256]u16,
	indx4:    [128]u8,

	co, caller: ^core.Coroutine,
}

@(private)
ipu: Ipu

// Where a command resumes: Start runs it from its command word; Body is
// IDEC's macroblock loop (after the setup), or the CSC/PACK loop; Mba is
// IDEC after a macroblock's output, at the next address increment; Tail is
// ipu_tail; Top is the TOP peek that ends IDEC, BDEC and VDEC, after all
// the state they show (DATA, ECD/SCD), so a re-run from it only peeks and a
// command word written while it waits keeps what it cleared. The coroutine
// path runs each command once from Start, and the phase never moves
// (ipu_mark is a no-op there).
@(private)
Ipu_Phase :: enum u8 {Start, Body, Mba, Tail, Top}

@(private)
Ipu_Run :: struct {
	cmd:   u32, // the running command, latched when it starts
	phase: Ipu_Phase,
	left:  u32, // CSC/PACK macroblocks still to do
}

@(private)
ipu_run: Ipu_Run

// FLAT's command progress, from here to ipu_flat. A native build has them
// only to read a FLAT build's state file (ipu_snap).
@(private)
Ipu_Stall :: enum u8 {None, In, Out}

// What a re-run restores. The rest of the decoder state is set again
// before use by the phase it resumes at.
@(private)
Ipu_Mark :: struct {
	buf:     [3]u128,
	bp, fp:  u32,
	dc_pred: [3]i32,
	qs:      i32,
	run:     Ipu_Run,
}

// The state at an input wait, put back once the zero-bit decode has
// unwound: the guest-visible part, and the decoder state a reset there
// leaves for the next command as the coroutine's kill does.
@(private)
Ipu_Live :: struct {
	buf:                     [3]u128,
	bp, fp, ctrl, cbp, top, data: u32,
	dc_pred:                 [3]i32,
	qs:                      i32,
	block:                   [64]i16,
}

@(private)
IPU_JOURNAL :: 256 // quadwords; a macroblock takes about 85 at most

@(private)
Ipu_Flat :: struct {
	stall:      Ipu_Stall,
	stall_bits: u32, // the bits the input wait asked ipu_fill for
	running:    bool, // ipu_resume is on the stack
	mark:       Ipu_Mark,
	live:       Ipu_Live,
	// Quadwords pulled from the in FIFO since the mark; ipu_fill takes
	// journal[jr] while jr < jn, so a re-run reads what the run it
	// repeats read.
	journal:    [IPU_JOURNAL]u128,
	jr, jn:     u32,
	// The rest of an ipu_out that met a full out FIFO.
	pend:       [64]u128,
	pend_n:     u32,
	ctrl:       u32, // ipu_ctrl_in's latch, valid when ctrl_set
	ctrl_set:   bool,
}

@(private)
ipu_flat: Ipu_Flat

@(private) IPU_CTRL_ECD :: 1 << 14
@(private) IPU_CTRL_SCD :: 1 << 15
@(private) IPU_CTRL_RST :: 1 << 30
@(private) IPU_CTRL_BUSY :: 1 << 31

// ------------------------------------------------------------ registers

// Read the 64-bit IPU register at offset o (0x2000..0x2030).
ipu_read :: proc(o: u32) -> u64 {
	ipu_pump()
	switch o & 0x30 {
	case 0x00:
		if c := ipu.cmd >> 28; c != 3 && c != 4 {
			if v, ok := ipu_try_peek32(); ok {ipu.data = v}
		}
		return u64(ipu.data) | (ipu.cmd_busy ? 1 << 63 : 0)
	case 0x10:
		return u64(ipu.ctrl | ipu.in_n | ipu.out_n << 4 | ipu.cbp << 8)
	case 0x20:
		return u64(ipu.bp & 0x7f | ipu.in_n << 8 | ipu.fp << 16)
	}
	return u64(ipu.top) | (ipu.top_busy ? 1 << 63 : 0)
}

ipu_write :: proc(o: u32, v: u32) {
	switch o & 0x30 {
	case 0x00: ipu_cmd_write(v)
	case 0x10:
		ipu.ctrl = (v & 0x47f30000) | (ipu.ctrl & 0x8000ffff)
		if (ipu.ctrl >> 16) & 3 == 3 {ipu.ctrl = ipu.ctrl &~ 0x30000 | 0x10000}
		if v & IPU_CTRL_RST != 0 {ipu_reset()}
	}
}

@(private)
ipu_reset :: proc() {
	when core.FLAT {
		ipu_flat.stall, ipu_flat.jr, ipu_flat.jn, ipu_flat.pend_n = .None, 0, 0, 0
	} else {
		if ipu.co != nil && ipu.busy {
			core.co_kill(ipu.co)
			ipu.co = nil
		}
	}
	ipu.in_r, ipu.in_n, ipu.out_r, ipu.out_n = 0, 0, 0, 0
	ipu.bp, ipu.fp = 0, 0
	ipu.cbp = 0
	ipu.th0, ipu.th1 = 0, 0
	ipu.ctrl &= 0x7f33f00
	ipu.top, ipu.cmd, ipu.data = 0, 0, 0
	ipu.busy, ipu.cmd_busy, ipu.top_busy = false, false, false
	mem.intc_raise(mem.INTC_IPU)
}

@(private)
ipu_cmd_write :: proc(v: u32) {
	if cpu.debug == 2 {fmt.eprintfln("ipu: cmd %08x", v)}
	ipu.ctrl &~= IPU_CTRL_ECD | IPU_CTRL_SCD
	ipu.cmd = v
	switch v >> 28 {
	case 0: // BCLR
		// The coroutine resumes on the cleared buffer; a re-run would
		// restore the bits before it.
		when core.FLAT {if ipu.busy {cpu.fatal("ipu: BCLR while a command runs")}}
		ipu.in_r, ipu.in_n = 0, 0
		ipu.fp = 0
		ipu.bp = v & 0x7f
		mem.intc_raise(mem.INTC_IPU)
		return
	case 9: // SETTH
		ipu.th0 = i32(v & 0x1ff)
		ipu.th1 = i32((v >> 16) & 0x1ff)
		mem.intc_raise(mem.INTC_IPU)
		return
	case 1, 2: // IDEC, BDEC
		ipu.top_busy = true
	case 3, 4: // VDEC, FDEC
		ipu.top_busy = true
		ipu.cmd_busy = true
	}
	// A command written while one runs is lost, as the running one
	// finishes and clears BUSY: keep the running one's word.
	if !ipu.busy {
		ipu_run = {cmd = v}
		when core.FLAT {
			ipu_flat.jr, ipu_flat.jn, ipu_flat.ctrl_set = 0, 0, false
			ipu_mark(.Start)
		}
	}
	ipu.busy = true
	ipu.ctrl |= IPU_CTRL_BUSY
	ipu_pump()
}

// ipu_pump would change nothing: no command running, and neither IPU DMA
// channel started (the drain and the refill both need theirs).
ipu_idle :: proc() -> bool {
	return !ipu.busy && mem.dma_reg(mem.DMA_FROM_IPU, 0)^ & 0x100 == 0 && mem.dma_reg(mem.DMA_TO_IPU, 0)^ & 0x100 == 0
}

// Run the IPU until it blocks or finishes, moving FIFO data to and from DMA.
ipu_pump :: proc() {
	ipu_ch3_drain()
	ipu_in_refill()
	when core.FLAT {
		if ipu.busy && !ipu_flat.running {
			t := cpu.prof_start()
			ipu_resume()
			cpu.prof_end(.IPU, t)
		}
	} else {
		if ipu.busy && core.co_current != ipu.co {
			if ipu.co == nil {ipu.co = core.co_create(ipu_entry, nil)}
			ipu.caller = core.co_current
			t := cpu.prof_start()
			core.co_switch(ipu.co)
			cpu.prof_end(.IPU, t)
		}
	}
}

when !core.FLAT {
	// Block the running command until the IPU is pumped again.
	@(private)
	ipu_wait :: proc() {
		core.co_switch(ipu.caller)
	}

	@(private)
	ipu_entry :: proc(_: rawptr) {
		for {
			ipu_exec()
			ipu_done()
			core.co_switch(ipu.caller)
		}
	}
}

when core.FLAT {
	// Go on with the running command from where it stopped; see the top of
	// the file. Each case starts as the coroutine's wait loop does on its
	// next pump.
	@(private)
	ipu_resume :: proc() {
		f := &ipu_flat
		f.running = true
		defer f.running = false
		switch f.stall {
		case .None:
		case .Out:
			n := f.pend_n
			f.stall, f.pend_n = .None, 0
			ipu_out(&f.pend, int(n), true)
			if f.stall != .None {return}
		case .In:
			// The pull the coroutine's `for !ipu_fill(bits)` makes, so IFC
			// and FP move as there even when the input is still short.
			if !ipu_fill(f.stall_bits) {return}
			f.stall = .None
			m := &f.mark
			ipu.buf, ipu.bp, ipu.fp = m.buf, m.bp, m.fp
			ipu.dc_pred, ipu.qs = m.dc_pred, m.qs
			ipu_run = m.run
			ipu.block = {} // a block cut short by the wait
			f.jr = 0
			cpu.ipu_reruns += 1
		}
		ipu_exec()
		if f.stall == .In {
			l := &f.live
			ipu.buf, ipu.bp, ipu.fp = l.buf, l.bp, l.fp
			ipu.ctrl, ipu.cbp, ipu.top, ipu.data = l.ctrl, l.cbp, l.top, l.data
			ipu.dc_pred, ipu.qs, ipu.block = l.dc_pred, l.qs, l.block
			return
		}
		// Quadwords pulled while the command waited (ipu_read peeks) sit
		// in the coroutine's bit buffer from then on; a re-run reads them
		// from the journal when it needs them. Put them back at each stop.
		for f.jr < f.jn && ipu.fp < len(ipu.buf) {
			ipu.buf[ipu.fp] = f.journal[f.jr]
			f.jr += 1
			ipu.fp += 1
		}
		if f.stall == .None {
			if f.jr < f.jn {cpu.fatal("ipu: %d journaled quadwords left over at the end of a command", f.jn - f.jr)}
			f.jr, f.jn = 0, 0
			ipu_done()
		}
	}
}

// Checkpoint the running command at phase ph; false when it must stop
// there (FLAT: it is waiting). An input wait keeps the last checkpoint:
// the state past it is the zero-bit decode's.
@(private)
ipu_mark :: #force_inline proc(ph: Ipu_Phase) -> bool {
	when core.FLAT {
		f := &ipu_flat
		if f.stall == .In {return false}
		ipu_run.phase = ph
		f.mark = {ipu.buf, ipu.bp, ipu.fp, ipu.dc_pred, ipu.qs, ipu_run}
		if f.jr > 0 {
			copy(f.journal[:f.jn - f.jr], f.journal[f.jr:f.jn])
			f.jn -= f.jr
			f.jr = 0
		}
		return f.stall == .None
	} else {
		return true
	}
}

@(private)
ipu_done :: proc() {
	ipu.busy, ipu.cmd_busy, ipu.top_busy = false, false, false
	ipu.ctrl &~= IPU_CTRL_BUSY
	mem.intc_raise(mem.INTC_IPU)
}

@(private)
ipu_exec :: proc() {
	v := ipu_run.cmd
	if (v >> 28) - 1 < 4 {mem.ipu_decode_left = mem.IPU_DECODE_VBLANKS} // IDEC, BDEC, VDEC, FDEC: the texture dump's window
	switch v >> 28 {
	case 1: // IDEC
		ipu_idec(v)
	case 2: // BDEC
		ipu_bdec(v)
	case 3: // VDEC
		ipu_vdec(v)
	case 4: // FDEC
		// No bits come after a stream's sequence end code, so the hardware
		// flags one at BP or past the skip on ECD at once; a film player
		// waits for the command to end or for ECD.
		skip := v & 0x3f
		if ipu_end_code_at(0) || ipu_end_code_at(skip) {ipu.ctrl |= IPU_CTRL_ECD}
		ipu_advance(skip)
		ipu.data = ipu_peek(32)
		ipu.top = ipu.data
	case 5: // SETIQ
		ipu_advance(v & 0x3f)
		m := (v >> 27) & 1 != 0 ? &ipu.niq : &ipu.iq
		ipu_get_bytes(m[:])
	case 6: // SETVQ
		ipu_get_bytes(([^]u8)(&ipu.vqclut)[:32])
	case 7: // CSC
		ofm, dte := (v >> 27) & 1 != 0, (v >> 26) & 1 != 0
		if ipu_run.phase == .Start {ipu_run.left = v & 0x7ff}
		for ipu_run.left > 0 {
			ipu_get_bytes(([^]u8)(&ipu.mb8)[:size_of(ipu.mb8)])
			ipu_csc(false)
			if ofm {
				ipu_dither(dte)
				ipu_out(&ipu.rgb16, 32)
			} else {
				ipu_out(&ipu.rgb32, 64)
			}
			ipu_run.left -= 1
			if !ipu_mark(.Body) {return}
		}
	case 8: // PACK
		ofm, dte := (v >> 27) & 1 != 0, (v >> 26) & 1 != 0
		if ipu_run.phase == .Start {ipu_run.left = v & 0x7ff}
		for ipu_run.left > 0 {
			ipu_get_bytes(([^]u8)(&ipu.rgb32)[:size_of(ipu.rgb32)])
			ipu_dither(dte)
			if ofm {
				ipu_out(&ipu.rgb16, 32)
			} else {
				ipu_vq()
				ipu_out(&ipu.indx4, 8)
			}
			ipu_run.left -= 1
			if !ipu_mark(.Body) {return}
		}
	case:
		fmt.eprintfln("ipu: unknown command %08x", v)
	}
}

// ------------------------------------------------------------ FIFOs and DMA

// Pop the out FIFO (0x10007000).
ipu_fifo_read :: proc() -> u128 {
	ipu_pump()
	if ipu.out_n == 0 {return 0}
	v := ipu.out_fifo[ipu.out_r]
	ipu.out_r = (ipu.out_r + 1) & 7
	ipu.out_n -= 1
	ipu_pump()
	return v
}

// Push the in FIFO (0x10007010).
ipu_fifo_write :: proc(v: u128) {
	if ipu.in_n < 8 {
		ipu.in_fifo[(ipu.in_r + ipu.in_n) & 7] = v
		ipu.in_n += 1
	}
	ipu_pump()
}

ipu_dma_start :: proc(ch: u32) {
	chcr := mem.dma_reg(ch, 0)^
	qwc := mem.dma_reg(ch, 0x20)^ & 0xffff
	if ch == mem.DMA_FROM_IPU {
		if qwc == 0 {mem.dma_finish(ch); return}
		ipu_pump()
		return
	}
	if (chcr >> 2) & 3 != 1 { // normal
		ipu.ch4_end = true
		if qwc == 0 {mem.dma_finish(ch); return}
	} else {
		id := (chcr >> 28) & 7
		ipu.ch4_end = qwc != 0 && (id == 0 || id == 7 || (chcr & 0x80 != 0 && chcr & 0x80000000 != 0))
	}
	ipu_pump()
}

// Move one quadword from the toIPU channel, following its tag chain.
@(private)
ipu_ch4_pull :: proc() -> (v: u128, ok: bool) {
	chcr := mem.dma_reg(mem.DMA_TO_IPU, 0x00)
	madr := mem.dma_reg(mem.DMA_TO_IPU, 0x10)
	qwc := mem.dma_reg(mem.DMA_TO_IPU, 0x20)
	tadr := mem.dma_reg(mem.DMA_TO_IPU, 0x30)
	asr := [2]^u32{mem.dma_reg(mem.DMA_TO_IPU, 0x40), mem.dma_reg(mem.DMA_TO_IPU, 0x50)}
	if chcr^ & 0x100 == 0 {return}
	for _ in 0 ..< 256 {
		if qwc^ & 0xffff != 0 {
			v = mem.rd128(mem.dma_addr(madr^))
			madr^ += 16
			qwc^ = (qwc^ & 0xffff) - 1
			if qwc^ == 0 && ipu.ch4_end {mem.dma_finish(mem.DMA_TO_IPU)}
			return v, true
		}
		if (chcr^ >> 2) & 3 != 1 || ipu.ch4_end {
			mem.dma_finish(mem.DMA_TO_IPU)
			return
		}
		t := tadr^
		lo := mem.rd64(mem.dma_addr(t))
		n := u32(lo & 0xffff)
		addr := u32(lo >> 32) & 0xfffffff0
		chcr^ = (chcr^ & 0xffff) | u32(lo >> 16) << 16
		qwc^ = n
		switch (lo >> 28) & 7 {
		case 0: // refe
			madr^ = addr
			tadr^ = t + 16
			ipu.ch4_end = true
		case 1: // cnt
			madr^ = t + 16
			tadr^ = t + 16 + n * 16
		case 2: // next
			madr^ = t + 16
			tadr^ = addr
		case 3, 4: // ref, refs
			madr^ = addr
			tadr^ = t + 16
		case 5: // call
			madr^ = t + 16
			sp := (chcr^ >> 4) & 3
			if sp < 2 {
				asr[sp]^ = t + 16 + n * 16
				chcr^ = (chcr^ &~ 0x30) | (sp + 1) << 4
			}
			tadr^ = addr
		case 6: // ret
			madr^ = t + 16
			sp := (chcr^ >> 4) & 3
			if sp == 0 {
				ipu.ch4_end = true
			} else {
				sp -= 1
				tadr^ = asr[sp]^
				chcr^ = (chcr^ &~ 0x30) | sp << 4
			}
		case 7: // end
			madr^ = t + 16
			ipu.ch4_end = true
		}
		if chcr^ & 0x80 != 0 && lo & 0x80000000 != 0 {ipu.ch4_end = true}
	}
	fmt.eprintln("ipu: toIPU chain did not end")
	mem.dma_finish(mem.DMA_TO_IPU)
	return
}

// Copy the quadwords left in the toIPU channel's current transfer into the
// in FIFO, up to its free space, as pulling them one by one would. Stops at
// the end of RAM or scratchpad, so the rest goes through ipu_ch4_pull and
// rd128. Returns how many were copied; 0 when a tag must be read first.
@(private)
ipu_ch4_run :: proc() -> u32 {
	chcr := mem.dma_reg(mem.DMA_TO_IPU, 0x00)
	madr := mem.dma_reg(mem.DMA_TO_IPU, 0x10)
	qwc := mem.dma_reg(mem.DMA_TO_IPU, 0x20)
	if chcr^ & 0x100 == 0 {return 0}
	a := mem.dma_addr(madr^) &~ 15 // rd128's alignment
	src: [^]u128
	room: u32 // quadwords from a to the end of its region
	switch {
	case a < mem.RAM_SIZE:
		src, room = ([^]u128)(&mem.ram[a]), (mem.RAM_SIZE - a) / 16
	case a >= mem.SPR_BASE && a - mem.SPR_BASE < mem.SPR_SIZE:
		src, room = ([^]u128)(&mem.spr[a - mem.SPR_BASE]), (mem.SPR_SIZE - (a - mem.SPR_BASE)) / 16
	case:
		return 0
	}
	k := min(8 - ipu.in_n, qwc^ & 0xffff, room)
	// i < k <= room keeps src[i] inside the region; the FIFO slot is masked.
	for i in 0 ..< k {
		#no_bounds_check ipu.in_fifo[(ipu.in_r + ipu.in_n) & 7] = src[i]
		ipu.in_n += 1
	}
	if k == 0 {return 0}
	madr^ += k * 16
	qwc^ = (qwc^ & 0xffff) - k
	if qwc^ == 0 && ipu.ch4_end {mem.dma_finish(mem.DMA_TO_IPU)}
	return k
}

@(private)
ipu_in_refill :: proc() {
	for ipu.in_n < 8 {
		if ipu_ch4_run() > 0 {continue}
		v := ipu_ch4_pull() or_break
		ipu.in_fifo[(ipu.in_r + ipu.in_n) & 7] = v
		ipu.in_n += 1
	}
}

@(private)
ipu_ch3_drain :: proc() {
	chcr := mem.dma_reg(mem.DMA_FROM_IPU, 0x00)
	madr := mem.dma_reg(mem.DMA_FROM_IPU, 0x10)
	qwc := mem.dma_reg(mem.DMA_FROM_IPU, 0x20)
	for ipu.out_n > 0 && chcr^ & 0x100 != 0 && qwc^ & 0xffff != 0 {
		mem.wr128(mem.dma_addr(madr^), ipu.out_fifo[ipu.out_r])
		ipu.out_r = (ipu.out_r + 1) & 7
		ipu.out_n -= 1
		madr^ += 16
		qwc^ = (qwc^ & 0xffff) - 1
		if qwc^ == 0 {mem.dma_finish(mem.DMA_FROM_IPU)}
	}
}

// With the out FIFO empty, store up to n quadwords from src straight to
// the fromIPU channel's destination, as draining them one by one would.
// Returns how many were stored.
@(private)
ipu_ch3_direct :: proc(src: [^]u8, n: int) -> int {
	chcr := mem.dma_reg(mem.DMA_FROM_IPU, 0x00)
	madr := mem.dma_reg(mem.DMA_FROM_IPU, 0x10)
	qwc := mem.dma_reg(mem.DMA_FROM_IPU, 0x20)
	if chcr^ & 0x100 == 0 || mem.watch_len != 0 {return 0}
	k := min(n, int(qwc^ & 0xffff))
	a := mem.dma_addr(madr^)
	if k == 0 || a < mem.RAM_SIZE && int(a) + k * 16 > mem.RAM_SIZE || a >= mem.RAM_SIZE && int(a - mem.SPR_BASE) + k * 16 > mem.SPR_SIZE {return 0}
	dst := a < mem.RAM_SIZE ? &mem.ram[a] : &mem.spr[a - mem.SPR_BASE]
	if a < mem.RAM_SIZE {mem.code_write(a, u32(k) * 16)}
	intrinsics.mem_copy_non_overlapping(dst, src, k * 16)
	madr^ += u32(k) * 16
	qwc^ = (qwc^ & 0xffff) - u32(k)
	if qwc^ == 0 {mem.dma_finish(mem.DMA_FROM_IPU)}
	return k
}

// Queue qwc quadwords from p for the fromIPU channel. resume: go on from a
// wait on a full out FIFO, whose loop does not store directly.
@(private)
ipu_out :: proc(p: rawptr, qwc: int, resume := false) {
	when core.FLAT {if ipu_flat.stall != .None {return}} // zero-bit decode
	b := ([^]u8)(p)
	resume := resume
	for i := 0; i < qwc; i += 1 {
		if ipu.out_n == 0 && !resume {
			if n := ipu_ch3_direct(b[i * 16:], qwc - i); n > 0 {
				i += n - 1
				continue
			}
		}
		resume = false
		for ipu.out_n == 8 {
			ipu_ch3_drain()
			if ipu.out_n == 8 {
				when core.FLAT {
					// Stop here; ipu_resume goes on with the rest.
					n := qwc - i
					intrinsics.mem_copy(&ipu_flat.pend, &b[i * 16], n * 16) // may overlap: b can be pend
					ipu_flat.pend_n = u32(n)
					ipu_flat.stall = .Out
					return
				} else {
					ipu_wait()
				}
			}
		}
		ipu.out_fifo[(ipu.out_r + ipu.out_n) & 7] = intrinsics.unaligned_load((^u128)(&b[i * 16]))
		ipu.out_n += 1
		ipu_ch3_drain()
	}
}

// ------------------------------------------------------------ bit reader

// Load quadwords until `bits` bits past BP are buffered; false if the
// input runs dry first. Moves each one from the in FIFO straight into buf:
// a u128 returned through memory costs a store-forwarding stall.
@(private)
ipu_fill :: proc(bits: u32) -> bool {
	for ipu.fp * 128 < ipu.bp + bits {
		when core.FLAT {
			// A re-run reads what the run it repeats pulled.
			f := &ipu_flat
			if f.jr < f.jn {
				if ipu.fp >= len(ipu.buf) {panic("ipu: bit buffer overrun")}
				#no_bounds_check ipu.buf[ipu.fp] = f.journal[f.jr % IPU_JOURNAL] // jr < jn <= IPU_JOURNAL
				f.jr += 1
				ipu.fp += 1
				cpu.ipu_replayed += 1
				continue
			}
		}
		if ipu.in_n == 0 {ipu_in_refill()}
		if ipu.in_n == 0 {return false}
		v: u128
		#no_bounds_check v = ipu.in_fifo[ipu.in_r & 7] // masked slot
		when core.FLAT {
			if ipu.busy {
				if f.jn == IPU_JOURNAL {cpu.fatal("ipu: %d quadwords since the last checkpoint", f.jn + 1)}
				f.journal[f.jn] = v
				f.jn += 1
				f.jr = f.jn
				cpu.ipu_journal_max = max(cpu.ipu_journal_max, f.jn)
			}
		}
		if ipu.fp >= len(ipu.buf) {panic("ipu: bit buffer overrun")} // snapshots restore fp
		#no_bounds_check ipu.buf[ipu.fp] = v
		ipu.in_r = (ipu.in_r + 1) & 7
		ipu.in_n -= 1
		ipu.fp += 1
	}
	return true
}

@(private)
ipu_need :: #force_inline proc(bits: u32) {
	if ipu.fp * 128 >= ipu.bp + bits {return}
	ipu_need_slow(bits)
}

@(private)
ipu_need_slow :: proc(bits: u32) {
	when core.FLAT {
		f := &ipu_flat
		if f.stall == .None {
			if ipu_fill(bits) {return}
			f.stall, f.stall_bits = .In, bits
			f.live = {ipu.buf, ipu.bp, ipu.fp, ipu.ctrl, ipu.cbp, ipu.top, ipu.data, ipu.dc_pred, ipu.qs, ipu.block}
		}
		// Zero bits until the command unwinds: every decode loop ends on
		// them, and ipu_mark stops it at its next checkpoint.
		ipu.buf, ipu.bp, ipu.fp = {}, 0, len(ipu.buf)
	} else {
		for !ipu_fill(bits) {ipu_wait()}
	}
}

// The 64 stream bits at BP, left-aligned.
@(private)
ipu_window :: #force_inline proc() -> u64 {
	p := ([^]u8)(&ipu.buf)[ipu.bp >> 3:]
	w := intrinsics.byte_swap(intrinsics.unaligned_load((^u64)(p)))
	return w << (ipu.bp & 7)
}

@(private)
ipu_peek :: #force_inline proc(bits: u32) -> u32 {
	ipu_need(bits)
	return u32(ipu_window() >> (64 - bits))
}

@(private)
ipu_speek :: #force_inline proc(bits: u32) -> i32 {
	ipu_need(bits)
	return i32(ipu_window() >> 32) >> (32 - bits)
}

// Peek 32 bits outside a command, without blocking.
@(private)
ipu_try_peek32 :: proc() -> (u32, bool) {
	if !ipu_fill(32) {return 0, false}
	return u32(ipu_window() >> 32), true
}

// Whether the 32 bits `off` past BP are the sequence end code 0x000001b7,
// pulling the input in FIFO but never waiting for more.
@(private)
ipu_end_code_at :: proc(off: u32) -> bool {
	if !ipu_fill(off + 32) {return false}
	ipu.bp += off
	defer ipu.bp -= off
	return u32(ipu_window() >> 32) == 0x000001b7
}

@(private)
ipu_wrap :: #force_inline proc() {
	if ipu.bp >= 128 && ipu.fp > 0 {
		ipu.bp -= 128
		ipu.buf[0] = ipu.buf[1]
		ipu.buf[1] = ipu.buf[2]
		ipu.fp -= 1
	}
}

@(private)
ipu_advance :: #force_inline proc(bits: u32) {
	ipu_need(bits)
	ipu.bp += bits
	ipu_wrap()
}

@(private)
ipu_getbits :: #force_inline proc(bits: u32) -> u32 {
	ipu_need(bits)
	v := u32(ipu_window() >> (64 - bits))
	ipu.bp += bits
	ipu_wrap()
	return v
}

@(private)
ipu_align :: proc() {
	ipu.bp = (ipu.bp + 7) &~ 7
	ipu_wrap()
}

// FLAT: the zero-bit decode is running; it stores nothing into tables, so
// a reset while it waits leaves SETIQ/SETVQ's with the bytes that came in,
// as the coroutine's kill does.
@(private)
ipu_zero_run :: #force_inline proc() -> bool {
	when core.FLAT {return ipu_flat.stall == .In} else {return false}
}

@(private)
ipu_get_bytes :: proc(dst: []u8) {
	i := 0
	for i < len(dst) {
		if ipu.bp & 7 != 0 {
			b := u8(ipu_getbits(8))
			if !ipu_zero_run() {dst[i] = b}
			i += 1
			continue
		}
		ipu_need(8)
		n := min(int(ipu.fp * 16 - ipu.bp / 8), len(dst) - i)
		if !ipu_zero_run() {copy(dst[i:][:n], ([^]u8)(&ipu.buf)[ipu.bp / 8:][:n])}
		i += n
		ipu.bp += u32(n) * 8
		for ipu.bp >= 128 && ipu.fp > 0 {ipu_wrap()}
	}
}

// ------------------------------------------------------------ VLC decoding

// IPU_CTRL as the running command first read it. A re-run reads guest
// registers only through latches like this one, so a CTRL write while it
// waits does not change what it decodes again; the coroutine reads each
// once. The other inputs read past a checkpoint need none: TH0/TH1 (SETTH)
// feed only ipu_csc, which runs once a macroblock's input is all in, so no
// input wait falls between it and the next checkpoint; IQ, NIQ and VQCLUT
// change only by command, and a command written while one runs is lost;
// the out side (ipu_out) never re-runs.
@(private)
ipu_ctrl_in :: proc() -> u32 {
	when core.FLAT {
		f := &ipu_flat
		if f.stall == .In {return ipu.ctrl} // the zero-bit decode, thrown away
		if !f.ctrl_set {f.ctrl, f.ctrl_set = ipu.ctrl, true}
		return f.ctrl
	} else {
		return ipu.ctrl
	}
}

@(private)
ipu_setup :: proc() {
	c := ipu_ctrl_in()
	ipu.coding = 1
	ipu.mpeg1 = (c >> 23) & 1 != 0
	ipu.qst = (c >> 22) & 1 != 0
	ipu.ivf = (c >> 21) & 1 != 0
	ipu.alt = (c >> 20) & 1 != 0
	ipu.idp = (c >> 16) & 3
}

@(private)
ipu_dc_reset :: proc() {
	ipu.dc_pred = i32(128) << ipu.idp
}

@(private)
ipu_mb_modes :: proc() -> u32 {
	switch ipu.coding {
	case 1: // I
		m := ipu_peek(2)
		if m == 0 {return 0}
		t := MB_I[m >> 1]
		ipu_advance(u32(t.len))
		modes := u32(u8(t.val))
		if !ipu.fpfd {modes |= ipu_getbits(1) * MB_INTERLACED}
		return modes
	case 2: // P
		m := ipu_peek(6)
		if m == 0 {return 0}
		t := MB_P[m >> 1]
		ipu_advance(u32(t.len))
		modes := u32(u8(t.val))
		if ipu.fpfd {
			if modes & MB_FWD != 0 {modes |= MC_FRAME}
		} else {
			if modes & MB_FWD != 0 {modes |= ipu_getbits(2) * 64}
			if modes & (MB_INTRA | MB_PATTERN) != 0 {modes |= ipu_getbits(1) * MB_INTERLACED}
		}
		return modes
	case 3: // B
		m := ipu_peek(6)
		if m == 0 {return 0}
		t := MB_B[m]
		ipu_advance(u32(t.len))
		modes := u32(u8(t.val))
		if ipu.fpfd {
			modes |= MC_FRAME
		} else if modes & MB_INTRA != 0 {
			modes |= ipu_getbits(1) * MB_INTERLACED
		} else {
			modes |= ipu_getbits(2) * 64
			if modes & (MB_INTRA | MB_PATTERN) != 0 {modes |= ipu_getbits(1) * MB_INTERLACED}
		}
		return modes | u32(t.len) << 16
	case 4: // D
		if ipu_getbits(1) == 0 {return 0}
		return MB_INTRA | 1 << 16
	}
	return 0
}

@(private)
ipu_mba_increment :: proc() -> u32 {
	code := ipu_peek(16)
	t: Ipu_Vlc
	switch {
	case code >= 4096: t = MBA_5[ipu_peek(5) - 2]
	case code >= 768:  t = MBA_11[ipu_peek(11) - 24]
	case:
		switch ipu_peek(11) {
		case 8: // macroblock_escape
			ipu_advance(11)
			return 0xb0023
		case 15: // macroblock_stuffing (MPEG-1 only)
			if ipu.mpeg1 {
				ipu_advance(11)
				return 0xb0022
			}
		}
		return 0
	}
	ipu_advance(u32(t.len))
	return u32(t.val + 1) | u32(t.len) << 16
}

// No bounds checks: a 5-bit code of 31 means the longer code starts with
// five 1 bits, so it indexes DC_LUM1/DC_CHROM1 from 0.
@(private)
ipu_dc_diff :: proc(chroma: bool) -> i32 #no_bounds_check {
	t: Ipu_Vlc
	if !chroma {
		code := ipu_peek(5)
		t = code < 31 ? DC_LUM0[code] : DC_LUM1[ipu_peek(9) - 0x1f0]
	} else {
		code := ipu_peek(5)
		t = code < 31 ? DC_CHROM0[code] : DC_CHROM1[ipu_peek(10) - 0x3e0]
	}
	ipu_advance(u32(t.len))
	size := u32(t.val)
	if size == 0 {return 0}
	d := i32(ipu_getbits(size))
	if d & (1 << (size - 1)) == 0 {d -= (1 << size) - 1}
	return d
}

// DCT codes of 5 to 12 significant bits below the short tables. No bounds
// checks: each range of code (16 to 511) picks 16 entries of its row.
@(private)
ipu_dct_long :: #force_inline proc(code: u32) -> Ipu_Dct #no_bounds_check {
	switch {
	case code >= 256: return DCT_LONG[0][(code >> 4) - 16]
	case code >= 128: return DCT_LONG[1][(code >> 3) - 16]
	case code >= 64:  return DCT_LONG[2][(code >> 2) - 16]
	case code >= 32:  return DCT_LONG[3][(code >> 1) - 16]
	}
	return DCT_LONG[4][code - 16]
}

// Coefficient position in the block layout the IDCT reads.
@(private)
ipu_scan :: #force_inline proc(i: i32) -> u32 {
	j: u32
	#no_bounds_check j = u32(ipu.alt ? SCAN_ALT[i & 63] : SCAN_NORM[i & 63]) // masked: i comes from the stream
	return ((j & 0x36) >> 1) | ((j & 0x09) << 2)
}

@(private)
ipu_saturate :: #force_inline proc(v: i32) -> i32 {
	return u32(v + 2048) > 4095 ? (v >> 31) ~ 2047 : v
}

@(private)
ipu_intra_block :: proc() {
	tab_a := ipu.ivf && !ipu.mpeg1
	qs := ipu.qs
	for i: i32 = 1;; i += 1 {
		code := ipu_peek(16)
		t: Ipu_Dct
		#no_bounds_check switch { // code is 16 bits: each range spans its table exactly
		case code >= 16384 && !tab_a: t = DCT_NEXT[(code >> 12) - 4]
		case code >= 1024:            t = tab_a ? DCT_TAB0A[(code >> 8) - 4] : DCT_TAB0[(code >> 8) - 4]
		case code >= 512:             t = tab_a ? DCT_TAB1A[(code >> 6) - 8] : DCT_TAB1[(code >> 6) - 8]
		case code >= 16:              t = ipu_dct_long(code)
		case: return
		}
		ipu_advance(u32(t.len))
		if t.run == 64 {return} // end of block
		i += t.run == 65 ? i32(ipu_getbits(6)) : i32(t.run)
		if i >= 64 {return}
		q: i32
		#no_bounds_check q = i32(ipu.iq[i & 63]) // i < 64 tested above; masked as it comes from the stream
		val: i32
		if t.run == 65 { // escape
			if !ipu.mpeg1 {
				val = (ipu_speek(12) * qs * q) >> 4
				ipu_advance(12)
			} else {
				val = ipu_speek(8)
				ipu_advance(8)
				if val & 0x7f == 0 {val = i32(ipu_getbits(8)) + 2 * val}
				val = (val * qs * q) >> 4
				val = (val + ~(val >> 31)) | 1
			}
		} else {
			val = (i32(t.level) * qs * q) >> 4
			if ipu.mpeg1 {val = (val - 1) | 1}
			s := ipu_speek(1)
			val = (val ~ s) - s
			ipu_advance(1)
		}
		#no_bounds_check ipu.block[ipu_scan(i & 63)] = i16(ipu_saturate(val)) // the scan tables hold 0-63
	}
}

@(private)
ipu_non_intra_block :: proc() {
	qs := ipu.qs
	for i: i32 = 0;; i += 1 {
		code := ipu_peek(16)
		t: Ipu_Dct
		#no_bounds_check switch { // code is 16 bits: each range spans its table exactly
		case code >= 16384: t = i == 0 ? DCT_FIRST[(code >> 12) - 4] : DCT_NEXT[(code >> 12) - 4]
		case code >= 1024:  t = DCT_TAB0[(code >> 8) - 4]
		case code >= 512:   t = DCT_TAB1[(code >> 6) - 8]
		case code >= 16:    t = ipu_dct_long(code)
		case: return
		}
		ipu_advance(u32(t.len))
		if t.run == 64 {return}
		i += t.run == 65 ? i32(ipu_getbits(6)) : i32(t.run)
		if i >= 64 {return}
		q: i32
		#no_bounds_check q = i32(ipu.niq[i & 63]) // i < 64 tested above; masked as it comes from the stream
		val: i32
		if t.run == 65 {
			if !ipu.mpeg1 {
				val = ((2 * (ipu_speek(12) + ipu_speek(1)) + 1) * qs * q) >> 5
				ipu_advance(12)
			} else {
				val = ipu_speek(8)
				ipu_advance(8)
				if val & 0x7f == 0 {val = i32(ipu_getbits(8)) + 2 * val}
				val = ((2 * (val + (val >> 31)) + 1) * qs * q) / 32
				val = (val + ~(val >> 31)) | 1
			}
		} else {
			s := ipu_speek(1)
			val = ((2 * i32(t.level) + 1) * qs * q) >> 5
			val = (val ~ s) - s
			ipu_advance(1)
		}
		#no_bounds_check ipu.block[ipu_scan(i & 63)] = i16(ipu_saturate(val)) // the scan tables hold 0-63
	}
}

// ------------------------------------------------------------ IDCT

@(private) IDCT_W1 :: 2841 // 2048*sqrt(2)*cos(1*pi/16)
@(private) IDCT_W2 :: 2676
@(private) IDCT_W3 :: 2408
@(private) IDCT_W5 :: 1609
@(private) IDCT_W6 :: 1108
@(private) IDCT_W7 :: 565

@(private)
idct_bf :: #force_inline proc(w0, w1, d0, d1: i32) -> (t0, t1: i32) {
	tmp := w0 * (d0 + d1)
	return tmp + (w1 - w0) * d1, tmp - (w1 + w0) * d0
}

// libmpeg2's integer IDCT, on coefficients placed by ipu_scan. Every
// index is a loop constant below 64, so bounds checks only stop the passes
// from vectorizing.
// One row of the IDCT's first pass, in place.
@(private)
ipu_idct_row :: #force_inline proc(r: []i16) #no_bounds_check {
	if r[1] | r[2] | r[3] | r[4] | r[5] | r[6] | r[7] == 0 {
		v := i16(u16(i32(r[0]) << 3))
		for &x in r {x = v}
		return
	}
	d0 := (i32(r[0]) << 11) + 128
	d2 := i32(r[2]) << 11
	t0, t1 := d0 + d2, d0 - d2
	t2, t3 := idct_bf(IDCT_W6, IDCT_W2, i32(r[3]), i32(r[1]))
	a0, a1, a2, a3 := t0 + t2, t1 + t3, t1 - t3, t0 - t2
	t0, t1 = idct_bf(IDCT_W7, IDCT_W1, i32(r[7]), i32(r[4]))
	t2, t3 = idct_bf(IDCT_W3, IDCT_W5, i32(r[5]), i32(r[6]))
	b0, b3 := t0 + t2, t1 + t3
	t0 -= t2
	t1 -= t3
	b1 := ((t0 + t1) * 181) >> 8
	b2 := ((t0 - t1) * 181) >> 8
	r[0] = i16((a0 + b0) >> 8)
	r[1] = i16((a1 + b1) >> 8)
	r[2] = i16((a2 + b2) >> 8)
	r[3] = i16((a3 + b3) >> 8)
	r[4] = i16((a3 - b3) >> 8)
	r[5] = i16((a2 - b2) >> 8)
	r[6] = i16((a1 - b1) >> 8)
	r[7] = i16((a0 - b0) >> 8)
}

@(private)
ipu_idct :: proc(b: ^[64]i16) #no_bounds_check {
	// Rows 1-7 zero (a DC-only or first-row-only block): the column pass
	// sees one input per column, so every idct_bf term is 0 and each
	// column is ((row 0's value << 11) + 65536) >> 17 all the way down.
	w := (^[16]u64)(b)
	if w[2] | w[3] | w[4] | w[5] | w[6] | w[7] | w[8] | w[9] | w[10] | w[11] | w[12] | w[13] | w[14] | w[15] == 0 {
		ipu_idct_row(b[0:8])
		for i in 0 ..< 8 {
			v := i16(((i32(b[i]) << 11) + 65536) >> 17)
			for y in 0 ..< 8 {b[y * 8 + i] = v}
		}
		return
	}
	for i in 0 ..< 8 {ipu_idct_row(b[i * 8:][:8])}
	for i in 0 ..< 8 {
		c := b[i:]
		d0 := (i32(c[0]) << 11) + 65536
		d2 := i32(c[16]) << 11
		t0, t1 := d0 + d2, d0 - d2
		t2, t3 := idct_bf(IDCT_W6, IDCT_W2, i32(c[24]), i32(c[8]))
		a0, a1, a2, a3 := t0 + t2, t1 + t3, t1 - t3, t0 - t2
		t0, t1 = idct_bf(IDCT_W7, IDCT_W1, i32(c[56]), i32(c[32]))
		t2, t3 = idct_bf(IDCT_W3, IDCT_W5, i32(c[40]), i32(c[48]))
		b0, b3 := t0 + t2, t1 + t3
		t0 = (t0 - t2) >> 8
		t1 = (t1 - t3) >> 8
		b1 := (t0 + t1) * 181
		b2 := (t0 - t1) * 181
		c[0] = i16((a0 + b0) >> 17)
		c[8] = i16((a1 + b1) >> 17)
		c[16] = i16((a2 + b2) >> 17)
		c[24] = i16((a3 + b3) >> 17)
		c[32] = i16((a3 - b3) >> 17)
		c[40] = i16((a2 - b2) >> 17)
		c[48] = i16((a1 - b1) >> 17)
		c[56] = i16((a0 - b0) >> 17)
	}
}

// Decode an intra block of component cc into 8-bit pixels at dest.
@(private)
ipu_intra_dct :: proc(cc: int, dest: [^]u8, stride: int) {
	ipu.dc_pred[cc] += ipu_dc_diff(cc != 0)
	ipu.block[0] = i16(ipu.dc_pred[cc] << (3 - ipu.idp))
	ipu_intra_block()
	ipu_idct(&ipu.block)
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {#no_bounds_check dest[y * stride + x] = u8(clamp(ipu.block[y * 8 + x], 0, 255))} // x, y < 8
	}
	ipu.block = {}
}

// Decode a non-intra block into 16-bit differences at dest.
@(private)
ipu_non_intra_dct :: proc(dest: [^]i16, stride: int) {
	ipu_non_intra_block()
	ipu_idct(&ipu.block)
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {#no_bounds_check dest[y * stride + x] = ipu.block[y * 8 + x]} // x, y < 8
	}
	ipu.block = {}
}

// ------------------------------------------------------------ commands

// Offset of the lower luma blocks and the luma row stride, in pixels.
@(private)
ipu_dct_layout :: proc() -> (offset, stride: int) {
	return ipu.modes & MB_INTERLACED != 0 ? 16 : 128, ipu.modes & MB_INTERLACED != 0 ? 32 : 16
}

// After a macroblock run: stop at a start code, then latch TOP.
@(private)
ipu_tail :: proc() {
	if ipu_run.phase != .Top {
		if ipu_peek(8) == 0 {
			ipu_align()
			for {
				sc := ipu_peek(24)
				if sc != 0 {
					ipu.ctrl |= sc == 1 ? IPU_CTRL_SCD : IPU_CTRL_ECD
					break
				}
				ipu_advance(8)
				if !ipu_mark(.Tail) {return}
			}
		}
		if !ipu_mark(.Top) {return}
	}
	ipu.top = ipu_peek(32)
}

@(private)
ipu_idec :: proc(v: u32) {
	sgn, dte, ofm := (v >> 25) & 1 != 0, (v >> 26) & 1 != 0, (v >> 27) & 1 != 0
	// The phase a FLAT re-run or resume starts at; Start on the coroutine.
	at := ipu_run.phase
	switch at {
	case .Start:
		ipu_advance(v & 0x3f)
		ipu_setup()
		ipu.qs = i32((v >> 16) & 0x1f)
		ipu.fpfd = (v >> 24) & 1 == 0
		ipu_dc_reset()
		ipu.top = 0
		ipu.ctrl &~= IPU_CTRL_ECD
		if !ipu_mark(.Body) {return}
		fallthrough
	case .Body:
		ipu_need(32)
		at = .Body
	case .Mba:
	case .Tail, .Top:
		ipu_tail()
		return
	}
	slice: for {
		if at != .Mba {
			ipu.modes = ipu_mb_modes()
			if ipu.modes & MB_QUANT != 0 {
				code := ipu_getbits(5)
				ipu.qs = ipu.qst ? NON_LINEAR_QSCALE[code] : i32(code) << 1
			}
			ipu.cbp = 0x3f
			ipu.mb8 = {}
			off, stride := ipu_dct_layout()
			y := ([^]u8)(&ipu.mb8.y)
			ipu_intra_dct(0, y, stride)
			ipu_intra_dct(0, y[8:], stride)
			ipu_intra_dct(0, y[off:], stride)
			ipu_intra_dct(0, y[off + 8:], stride)
			ipu_intra_dct(1, ([^]u8)(&ipu.mb8.cb), 8)
			ipu_intra_dct(2, ([^]u8)(&ipu.mb8.cr), 8)
			ipu_csc(sgn)
			if ofm {
				ipu_dither(dte)
				ipu_out(&ipu.rgb16, 32)
			} else {
				ipu_out(&ipu.rgb32, 64)
			}
			if !ipu_mark(.Mba) {return}
		}
		at = .Body

		// Macroblock address increment of the next macroblock.
		mba: i32
		t: Ipu_Vlc
		for {
			code := ipu_peek(16)
			if code >= 0x1000 {
				t = MBA_5[ipu_peek(5) - 2]
				break
			} else if code >= 0x300 {
				t = MBA_11[ipu_peek(11) - 24]
				break
			}
			switch ipu_peek(11) {
			case 8: // macroblock_escape
				mba += 33
				ipu_advance(11)
			case 15: // macroblock_stuffing
				ipu_advance(11)
			case: // end of slice
				break slice
			}
		}
		ipu_advance(u32(t.len))
		mba += i32(t.val)
		if mba != 0 {ipu_dc_reset()}
		ipu_need(16)
	}
	ipu.ctrl &~= IPU_CTRL_SCD
	if !ipu_mark(.Tail) {return}
	ipu_tail()
}

@(private)
ipu_bdec :: proc(v: u32) {
	if ipu_run.phase == .Tail || ipu_run.phase == .Top { // a FLAT resume past the macroblock
		ipu_tail()
		return
	}
	ipu_advance(v & 0x3f)
	ipu_setup()
	qsc := (v >> 16) & 0x1f
	ipu.qs = ipu.qst ? NON_LINEAR_QSCALE[qsc] : i32(qsc) << 1
	ipu.modes = (v >> 25) & 1 != 0 ? MB_INTERLACED : 0
	ipu.modes |= (v >> 27) & 1 != 0 ? MB_INTRA : MB_PATTERN
	if (v >> 26) & 1 != 0 {ipu_dc_reset()}
	ipu.ctrl &~= IPU_CTRL_ECD
	ipu.top = 0
	ipu.mb8 = {}
	ipu.mb16 = {}
	ipu_need(32)
	off, stride := ipu_dct_layout()
	if ipu.modes & MB_INTRA != 0 {
		ipu.cbp = 0x3f
		y := ([^]u8)(&ipu.mb8.y)
		ipu_intra_dct(0, y, stride)
		ipu_intra_dct(0, y[8:], stride)
		ipu_intra_dct(0, y[off:], stride)
		ipu_intra_dct(0, y[off + 8:], stride)
		ipu_intra_dct(1, ([^]u8)(&ipu.mb8.cb), 8)
		ipu_intra_dct(2, ([^]u8)(&ipu.mb8.cr), 8)
		s := ([^]u8)(&ipu.mb8)
		d := ([^]i16)(&ipu.mb16)
		for i in 0 ..< size_of(ipu.mb8) {d[i] = i16(s[i])}
	} else {
		code := ipu_peek(16)
		t := code >= 0x2000 ? CBP_7[ipu_peek(7) - 16] : CBP_9[ipu_peek(9)]
		ipu_advance(u32(t.len))
		ipu.cbp = u32(u8(t.val))
		y := ([^]i16)(&ipu.mb16.y)
		if ipu.cbp & 0x20 != 0 {ipu_non_intra_dct(y, stride)}
		if ipu.cbp & 0x10 != 0 {ipu_non_intra_dct(y[8:], stride)}
		if ipu.cbp & 0x08 != 0 {ipu_non_intra_dct(y[off:], stride)}
		if ipu.cbp & 0x04 != 0 {ipu_non_intra_dct(y[off + 8:], stride)}
		if ipu.cbp & 0x02 != 0 {ipu_non_intra_dct(([^]i16)(&ipu.mb16.cb), 8)}
		if ipu.cbp & 0x01 != 0 {ipu_non_intra_dct(([^]i16)(&ipu.mb16.cr), 8)}
	}
	ipu.ctrl &~= IPU_CTRL_SCD
	ipu_out(&ipu.mb16, 48)
	if !ipu_mark(.Tail) {return}
	ipu_tail()
}

@(private)
ipu_vdec :: proc(v: u32) {
	if ipu_run.phase == .Top { // a FLAT re-run of the TOP peek
		ipu.top = ipu_peek(32)
		return
	}
	ipu_advance(v & 0x3f)
	ipu_need(32)
	switch (v >> 26) & 3 {
	case 0: // macroblock address increment
		ipu.mpeg1 = (ipu_ctrl_in() >> 23) & 1 != 0
		ipu.data = ipu_mba_increment()
	case 1: // macroblock type
		ipu.fpfd = true
		pct := (ipu_ctrl_in() >> 24) & 7
		ipu.coding = pct > 0 ? pct : 1
		ipu.data = ipu_mb_modes()
	case 2: // motion code
		if ipu_peek(16) & 0x8000 != 0 {
			ipu_advance(1)
			ipu.data = 0x10000
		} else {
			code := ipu_peek(16)
			t := (code & 0xf000 != 0 || code & 0xfc00 == 0x0c00) ? MV_4[ipu_peek(4)] : MV_10[ipu_peek(10)]
			delta := i32(t.val) + 1
			ipu_advance(u32(t.len))
			s := ipu_speek(1)
			ipu_advance(1)
			ipu.data = u32(((delta ~ s) - s) | i32(t.len) << 16)
		}
	case 3: // dual-prime vector
		t := DMV_2[ipu_peek(2)]
		ipu_advance(u32(t.len))
		ipu.data = u32(i32(t.val) | i32(t.len) << 16)
	}
	if ipu.data == 0 {ipu.ctrl |= IPU_CTRL_ECD} else {ipu.ctrl &~= IPU_CTRL_ECD}
	if !ipu_mark(.Top) {return}
	ipu.top = ipu_peek(32)
}

// ------------------------------------------------------------ colour

// YCbCr macroblock (mb8) to RGBA32, with the SETTH alpha thresholds.
@(private)
ipu_csc :: proc(sgn: bool) #no_bounds_check {
	// Eight pixels of a row at a time; each chroma sample covers two. The
	// rows load as byte vectors and widen, and one shuffle doubles each
	// chroma sample: built lane by lane, the vectors took a lane insert per
	// pixel and component.
	V :: #simd[8]i32
	U :: #simd[8]u32
	B :: #simd[8]u8
	sra :: #force_inline proc(v: V, $N: u32) -> V {return intrinsics.simd_shr(v, U(N))}
	t0, t1 := V(ipu.th0), V(ipu.th1)
	for y in 0 ..< 16 {
		cbr := intrinsics.unaligned_load((^B)(&ipu.mb8.cb[y >> 1]))
		crr := intrinsics.unaligned_load((^B)(&ipu.mb8.cr[y >> 1]))
		for h in 0 ..< 2 {
			yv := V(intrinsics.unaligned_load((^B)(&ipu.mb8.y[y][h * 8])))
			cbh, crh: B
			if h == 0 {
				cbh = swizzle(cbr, 0, 0, 1, 1, 2, 2, 3, 3)
				crh = swizzle(crr, 0, 0, 1, 1, 2, 2, 3, 3)
			} else {
				cbh = swizzle(cbr, 4, 4, 5, 5, 6, 6, 7, 7)
				crh = swizzle(crr, 4, 4, 5, 5, 6, 6, 7, 7)
			}
			cb := V(cbh) - 128
			cr := V(crh) - 128
			lum := sra(0x95 * intrinsics.simd_max(V(0), yv - 16), 6)
			r := intrinsics.simd_clamp(sra(lum + sra(0xcc * cr, 6) + 1, 1), V(0), V(255))
			g := intrinsics.simd_clamp(sra(lum + sra(-0x68 * cr, 6) + sra(-0x32 * cb, 6) + 1, 1), V(0), V(255))
			b := intrinsics.simd_clamp(sra(lum + sra(0x102 * cb, 6) + 1, 1), V(0), V(255))
			px := transmute(U)(r | intrinsics.simd_shl(g, U(8)) | intrinsics.simd_shl(b, U(16)))
			// Alpha 0x40 below TH1, else 0x80; below TH0 (when set) the
			// pixel is transparent black. All three are below a threshold
			// when the largest is: one compare, where ANDing three masks
			// went through a lane at a time.
			top := intrinsics.simd_max(r, intrinsics.simd_max(g, b))
			px |= intrinsics.simd_select(intrinsics.simd_lanes_lt(top, t1), U(0x40 << 24), U(0x80 << 24))
			if sgn {px ~= 0x808080}
			if ipu.th0 > 0 {
				px = intrinsics.simd_select(intrinsics.simd_lanes_lt(top, t0), U(sgn ? 0x808080 : 0), px)
			}
			intrinsics.unaligned_store((^U)(&ipu.rgb32[y * 16 + h * 8]), px)
		}
	}
}

@(private)
IPU_DITHER := [4][4]i32{{-4, 0, -3, 1}, {2, -2, 3, -1}, {-3, 1, -4, 0}, {3, -1, 2, -2}}

// RGBA32 to RGBA16, optionally dithered.
@(private)
ipu_dither :: proc(dte: bool) {
	for i in 0 ..< 16 {
		for j in 0 ..< 16 {
			c := ipu.rgb32[i * 16 + j]
			r, g, b := i32(c & 0xff), i32((c >> 8) & 0xff), i32((c >> 16) & 0xff)
			if dte {
				d := IPU_DITHER[i & 3][j & 3]
				r, g, b = clamp(r + d, 0, 255), clamp(g + d, 0, 255), clamp(b + d, 0, 255)
			}
			a: u16 = c >> 24 == 0x40 ? 0x8000 : 0
			ipu.rgb16[i * 16 + j] = u16(r >> 3) | u16(g >> 3) << 5 | u16(b >> 3) << 10 | a
		}
	}
}

// RGBA16 to 4-bit indices into the SETVQ palette.
@(private)
ipu_vq :: proc() {
	closest :: proc(c: u16) -> u8 {
		best: u8
		min_d := max(i32)
		for k in 0 ..< 16 {
			e := ipu.vqclut[k]
			dr := i32(c & 31) - i32(e & 31)
			dg := i32((c >> 5) & 31) - i32((e >> 5) & 31)
			db := i32((c >> 10) & 31) - i32((e >> 10) & 31)
			d := dr * dr + dg * dg + db * db
			if d < min_d {best, min_d = u8(k), d}
		}
		return best
	}
	for i in 0 ..< 16 {
		for j in 0 ..< 8 {
			ipu.indx4[i * 8 + j] = closest(ipu.rgb16[i * 16 + 2 * j + 1]) << 4 | closest(ipu.rgb16[i * 16 + 2 * j])
		}
	}
}

// Emulated state, saved and restored by snapshots (snap.odin).
ipu_snap :: proc() {
	core.snap_add(&ipu)
	// FLAT: a command stopped mid-way; the coroutine's stack never could be.
	// Not in the default build's own state: a command's progress there is
	// its coroutine's stack, and ipu_run is set afresh at each start. It
	// reads them from a FLAT build's state file, to refuse one taken
	// mid-command (ipu_cross_busy).
	core.snap_add_flat(&ipu_run)
	core.snap_add_flat(&ipu_flat)
}

// A FLAT build's state, loaded into a native build, has a command running:
// its progress is not one a coroutine can take up.
ipu_cross_busy :: proc() -> bool {
	return ipu.busy
}
