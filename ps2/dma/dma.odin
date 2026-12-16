// DMA into the VIFs (vu/vif.odin) and the GIF (gif/gif.odin). Transfers run
// to completion when the channel is started: the source chain is walked, the
// words are fed to the VIF or GIF, and the channel is marked finished.
package ps2_dma

import "base:intrinsics"
import "core:fmt"
import "ps:core"
import cpu "../cpu"
import gif "../gif"
import gs "../gs"
import mem "../mem"
import vu "../vu"

// ------------------------------------------------------------- DMA source

// Bytes a source-chain or normal transfer delivers, including the tags when
// TTE is set (the upper half into a VIF, the whole tag into scratchpad).
@(private)
dma_gather :: proc(ch: u32, out: ^[dynamic]u8) {
	chcr := mem.dma_reg(ch, 0x00)
	madr := mem.dma_reg(ch, 0x10)
	qwc := mem.dma_reg(ch, 0x20)
	tadr := mem.dma_reg(ch, 0x30)

	data :: proc(out: ^[dynamic]u8, ch, addr, qwc: u32) {
		if qwc >= 1024 && cpu.debug == 2 {fmt.eprintfln("dma: data %08x qwc %x", addr, qwc)}
		if qwc == 0 {return}
		d, n := mem.dma_addr(addr), qwc * 16
		if ch != mem.DMA_TO_SPR || spr_mem_whole(d, n) {
			append(out, ..mem.ram_slice(d, n))
			return
		}
		// toSPR reads zeros above RAM (spr_mem_whole).
		k := spr_mem_len(d, n)
		if k != 0 {append(out, ..mem.ram_slice(d, k))}
		resize(out, len(out) + int(n - k))
	}

	if (chcr^ >> 2) & 3 != 1 { // normal (or interleave, treated as normal)
		data(out, ch, madr^, qwc^ & 0xffff)
		madr^ += (qwc^ & 0xffff) * 16
		qwc^ = 0
		return
	}
	// A transfer started with QWC set first drains MADR.
	if qwc^ & 0xffff != 0 {
		data(out, ch, madr^, qwc^ & 0xffff)
		qwc^ = 0
	}
	for _ in 0 ..< 1 << 20 {
		t := tadr^
		tag_tte(ch, out, t)
		addr, n, _, done := src_tag(ch, t)
		data(out, ch, addr, n)
		if done {return}
	}
	fmt.eprintfln("dma: ch %d chain did not end", ch)
}

// TTE sends the tag at t ahead of its data into a VIF and into scratchpad: a
// VIF gets the upper half, as VIF codes, and toSPR the whole quadword
// (PCSX2's SPR.cpp, _SPR1chain: SPR1transfer(ptag, 1)). The GIF takes the
// tag for MADR and QWC alone, as PCSX2's GIF chain does (Gif.cpp has no TTE
// case): appended there, the tag would shift the PATH3 stream off its
// quadwords.
@(private)
tag_tte :: proc(ch: u32, out: ^[dynamic]u8, t: u32) {
	if mem.dma_reg(ch, 0x00)^ & 0x40 == 0 {return}
	switch ch {
	case mem.DMA_TO_SPR:
		append(out, ..mem.ram_slice(mem.dma_addr(t), 16))
	case mem.DMA_VIF0, mem.DMA_VIF1:
		append(out, ..mem.ram_slice(mem.dma_addr(t + 8), 8))
	}
}

// Whether CHCR.TAG, the last source-chain tag read, ended the chain: refe,
// end, or TIE with its IRQ bit. ret is left out: whether its stack was
// empty is not in the tag.
@(private)
src_tag_ends :: proc(chcr: u32) -> bool {
	id := (chcr >> 28) & 7
	return id == 0 || id == 7 || (chcr & 0x80 != 0 && chcr & 0x80000000 != 0)
}

// Take the source-chain tag at t: copy its upper bits into CHCR, move TADR
// and the call stack on, and return where its data is, how many quadwords,
// the tag's ID, and whether the chain ends with it (refe, end, ret with an
// empty stack, or TIE and the tag's IRQ bit).
@(private)
src_tag :: proc(ch, t: u32) -> (addr, n, id: u32, done: bool) {
	chcr := mem.dma_reg(ch, 0x00)
	tadr := mem.dma_reg(ch, 0x30)
	asr := [2]^u32{mem.dma_reg(ch, 0x40), mem.dma_reg(ch, 0x50)}
	lo := mem.rd64(mem.dma_addr(t))
	n = u32(lo & 0xffff)
	id = u32(lo >> 28) & 7
	ref := u32(lo >> 32) & 0xfffffff0
	chcr^ = (chcr^ & 0xffff) | u32(lo >> 16) << 16
	addr = t + 16
	switch id {
	case 0: // refe
		addr, done = ref, true
	case 1: // cnt
		tadr^ = t + 16 + n * 16
	case 2: // next
		tadr^ = ref
	case 3, 4: // ref, refs
		addr = ref
		tadr^ = t + 16
	case 5: // call
		sp := (chcr^ >> 4) & 3
		if sp < 2 {
			asr[sp]^ = t + 16 + n * 16
			chcr^ = (chcr^ &~ 0x30) | (sp + 1) << 4
		}
		tadr^ = ref
	case 6: // ret
		sp := (chcr^ >> 4) & 3
		if sp == 0 {
			done = true
		} else {
			sp -= 1
			tadr^ = asr[sp]^
			chcr^ = (chcr^ &~ 0x30) | sp << 4
		}
	case 7: // end
		done = true
	}
	if chcr^ & 0x80 != 0 && lo & 0x80000000 != 0 {done = true}
	return
}

// ------------------------------------------------------------- MFIFO

// D_CTRL.MFD makes fromSPR write into a ring in memory, D_RBOR up to
// D_RBOR + D_RBSR + 16, and VIF1 (MFD 2) or GIF (MFD 3) drain it as a source
// chain. fromSPR's MADR is the ring's write end and the drain's TADR its
// read end. The rules follow PCSX2 (Gif.cpp mfifoGIFtransfer,
// mfifoGIFrbTransfer, QWCinGIFMFIFO, mfifoGifMaskMem, gifMFIFOInterrupt;
// Hw.cpp hwMFIFOWrite, hwMFIFOResume, FireMFIFOEmpty; SPR.cpp _SPR0chain,
// SPRFROMinterrupt):
// - Tags are read at TADR wrapped into the ring. Data that follows its tag
//   (cnt, next, call, ret, end) is wrapped into the ring too, and wraps at
//   the ring's top mid-transfer; ref, refs and refe data is read where the
//   tag points, outside the ring.
// - The drain moves only what the ring holds. When TADR or MADR reaches
//   fromSPR's MADR it stops with STR still set and raises D_STAT.MEIS: once
//   each time it runs dry, not while it waits.
// - The end of a fromSPR transfer restarts a stopped drain; nothing polls.
// VIF1 drains with the same code; only where the data goes differs.

D_CTRL :: 0xe000
D_STADR :: 0xe020
D_RBSR :: 0xe040
D_RBOR :: 0xe050
D_STAT_MEIS :: 1 << 14

// Drain state, saved by snapshots: the chain's last tag has been read (only
// the data left in QWC remains), and the drain stopped on an empty ring.
@(private)
mfifo_last: bool
@(private)
mfifo_stalled: bool
// The unsupported destination chain tag ID has been logged once.
@(private)
spr0_bad_id_shown: bool

// Whether ch is the channel draining the MFIFO: GIF under MFD 3, VIF1
// reading memory (CHCR.DIR set) under MFD 2.
mfifo_owns :: proc(ch: u32) -> bool {
	switch (mem.hw_reg(D_CTRL)^ >> 2) & 3 {
	case 2: return ch == mem.DMA_VIF1 && mem.dma_reg(ch, 0x00)^ & 1 != 0
	case 3: return ch == mem.DMA_GIF
	}
	return false
}

@(private)
ring_base :: proc() -> u32 {return mem.hw_reg(D_RBOR)^ & 0x7ffffff0}
@(private)
ring_mask :: proc() -> u32 {return mem.hw_reg(D_RBSR)^ & 0x7ffffff0}
@(private)
ring_wrap :: proc(a: u32) -> u32 {return ring_base() + (a & ring_mask())}
@(private)
in_ring :: proc(a: u32) -> bool {return a &~ (ring_mask() | 0xf) == ring_base()}

// Quadwords the ring holds from a up to fromSPR's MADR (QWCinGIFMFIFO).
@(private)
ring_avail :: proc(a: u32) -> u32 {
	w := mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^
	if a <= w {return (w - a) >> 4}
	return (w + ring_mask() + 16 - a) >> 4 // (w - base) + (top - a)
}

// Start the drain channel ch (mfifo_owns). True when it finished at once;
// false when STR stays set: it stopped on an empty ring, or its GIF data is
// held (gif_dma_hold).
mfifo_start :: proc(ch: u32) -> bool {
	mfifo_last = (mem.dma_reg(ch, 0x00)^ >> 2) & 3 != 1 // normal mode: QWC only
	return mfifo_run(ch)
}

// The end of a fromSPR transfer: data was added, so a stopped drain goes on.
@(private)
mfifo_resume :: proc() {
	ch: u32 = mem.DMA_GIF
	if (mem.hw_reg(D_CTRL)^ >> 2) & 3 == 2 {ch = mem.DMA_VIF1}
	if !mfifo_stalled || !mfifo_owns(ch) || mem.dma_reg(ch, 0x00)^ & 0x100 == 0 {return}
	if mfifo_run(ch) {mem.dma_finish(ch)}
}

// Drain as far as the ring allows and feed what was read to ch's unit.
@(private)
mfifo_run :: proc(ch: u32) -> bool {
	madr := mem.dma_reg(ch, 0x10)
	qwc := mem.dma_reg(ch, 0x20)
	tadr := mem.dma_reg(ch, 0x30)
	clear(&dma_buf)
	mfifo_stalled = false
	for _ in 0 ..< 1 << 20 {
		if qwc^ & 0xffff == 0 {
			if mfifo_last {break}
			tadr^ = ring_wrap(tadr^)
			if ring_avail(tadr^) == 0 {
				mfifo_stalled = true
				break
			}
			t := tadr^
			tag_tte(ch, &dma_buf, t)
			addr, n, id, last := src_tag(ch, t)
			switch id {
			case 1, 2, 5, 6, 7: addr = ring_wrap(addr) // the data follows the tag
			}
			tadr^ = ring_wrap(tadr^)
			madr^, qwc^, mfifo_last = addr, n, last
			continue
		}
		n := qwc^ & 0xffff
		if !in_ring(madr^) {
			append(&dma_buf, ..mem.ram_slice(mem.dma_addr(madr^), n * 16))
			madr^ += n * 16
			qwc^ = 0
			continue
		}
		k := min(n, ring_avail(madr^))
		if k == 0 {
			mfifo_stalled = true
			break
		}
		top := ring_base() + ring_mask() + 16
		first := min(k, (top - madr^) >> 4)
		append(&dma_buf, ..mem.ram_slice(mem.dma_addr(madr^), first * 16))
		if k > first {append(&dma_buf, ..mem.ram_slice(mem.dma_addr(ring_base()), (k - first) * 16))}
		madr^ = ring_wrap(madr^ + k * 16)
		qwc^ = n - k
	}
	if len(dma_buf) != 0 {
		if ch == mem.DMA_GIF {
			gif.gif_feed(2, dma_buf[:])
		} else {
			vu.vif_feed(&vu.vifs[ch], dma_buf[:])
		}
	}
	if mfifo_stalled {
		mem.dmac_stat |= D_STAT_MEIS
		return false
	}
	// A finished GIF drain keeps STR set while PATH3 data waits past the
	// GIF FIFO; gif_arbitrate finishes it once the queue has run.
	return !(ch == mem.DMA_GIF && gif.gif_dma_hold())
}

// ------------------------------------------------------------ scratchpad

// fromSPR: QWC quadwords from SADR in scratchpad to MADR. Normal mode sends
// them in one block. Interleave mode sends blocks of D_SQWC.TQWC (all QWC
// when 0) and skips D_SQWC.SQWC quadwords of memory after each block, so it
// writes a rectangle of rows; the scratchpad side stays linear, as toSPR's
// interleave reads it (PCSX2 _SPR0interleave). Chain mode (spr0_chain) first
// finishes any QWC left from a suspended packet, then follows the tags.
dma_from_spr :: proc() {
	chcr := mem.dma_reg(mem.DMA_FROM_SPR, 0)
	madr := mem.dma_reg(mem.DMA_FROM_SPR, 0x10)
	qwc := mem.dma_reg(mem.DMA_FROM_SPR, 0x20)
	sadr := mem.dma_reg(mem.DMA_FROM_SPR, 0x80)
	mode := (chcr^ >> 2) & 3
	if mode == 3 {fmt.eprintln("dma: fromSPR mode 3 unsupported")}
	n := qwc^ & 0xffff
	tqwc, skip := n, u32(0)
	if mode == 2 {
		sqwc := mem.hw_reg(0xe030)^
		skip = sqwc & 0xff
		if t := (sqwc >> 16) & 0xff; t != 0 {tqwc = t}
	}
	if cpu.debug >= 2 {fmt.eprintfln("dma: fromSPR %04x -> %08x qwc %d block %d skip %d", sadr^, madr^, n, tqwc, skip)}
	spr0_copy(madr, sadr, n, tqwc, skip)
	qwc^ = 0
	// A packet resumed above whose tag ends the chain stops here.
	if mode == 1 && !(n != 0 && spr0_tag_stops(chcr^)) {spr0_chain(chcr, madr, sadr)}
	mfifo_resume()
}

// Copy n quadwords from scratchpad at SADR to MADR, in blocks of tqwc with
// skip quadwords of memory after each. Under MFD, a transfer into the ring
// wraps at its top (_SPR0chain). No bounds checks here: the scratchpad
// offset is masked and the RAM slice is 16 bytes long; ram_slice still
// checks the guest address. A block not wholly in memory (spr_mem_whole)
// goes a quadword at a time and drops the quadwords above RAM.
@(private)
spr0_copy :: proc(madr, sadr: ^u32, n, tqwc, skip: u32) #no_bounds_check {
	n := n
	ring := (mem.hw_reg(D_CTRL)^ >> 2) & 3 != 0 && ring_mask() != 0 && in_ring(madr^)
	for n > 0 {
		k := min(n, tqwc)
		if ring || spr_mem_whole(mem.dma_addr(madr^), k * 16) {
			for _ in 0 ..< k {
				s := sadr^ & (mem.SPR_SIZE - 16)
				intrinsics.unaligned_store((^u128)(&mem.ram_slice(mem.dma_addr(madr^), 16)[0]), intrinsics.unaligned_load((^u128)(&mem.spr[s])))
				madr^ = ring ? ring_wrap(madr^ + 16) : madr^ + 16
				sadr^ = (sadr^ + 16) & (mem.SPR_SIZE - 16)
			}
		} else {
			for _ in 0 ..< k {
				s := sadr^ & (mem.SPR_SIZE - 16)
				if d := mem.dma_addr(madr^); spr_mem_whole(d, 16) {
					intrinsics.unaligned_store((^u128)(&mem.ram_slice(d, 16)[0]), intrinsics.unaligned_load((^u128)(&mem.spr[s])))
				}
				madr^ += 16
				sadr^ = (sadr^ + 16) & (mem.SPR_SIZE - 16)
			}
		}
		if skip != 0 {madr^ = ring ? ring_wrap(madr^ + skip * 16) : madr^ + skip * 16}
		n -= k
	}
}

// Destination chain (EE User's Manual, DMAC chapter, destination chain
// mode). Each packet in scratchpad is a tag quadword, then the tag's QWC
// quadwords, which go to the tag's ADDR. The tag's upper 16 bits go to
// CHCR.TAG. IDs: cnts (0) is cnt that also, when D_CTRL.STS names fromSPR,
// puts MADR in D_STADR for stall control; cnt (1) goes on to the next tag;
// end (7) stops after its data. With CHCR.TIE set, a tag with its IRQ bit
// stops after its packet too. Cross-checked against PCSX2 pcsx2/SPR.cpp,
// _SPR0chain and dmaSPR0.
@(private)
spr0_chain :: proc(chcr, madr, sadr: ^u32) #no_bounds_check {
	for _ in 0 ..< mem.SPR_SIZE / 16 {
		tag := (^[2]u32)(&mem.spr[sadr^ & (mem.SPR_SIZE - 16)])^
		sadr^ = (sadr^ + 16) & (mem.SPR_SIZE - 16)
		chcr^ = (chcr^ & 0xffff) | (tag[0] & 0xffff0000)
		id := (tag[0] >> 28) & 7
		if id != 0 && id != 1 && id != 7 {
			if !spr0_bad_id_shown {
				fmt.eprintfln("dma: fromSPR destination chain tag ID %d unsupported", id)
				spr0_bad_id_shown = true
			}
			return
		}
		madr^ = tag[1] & 0xfffffff0
		n := tag[0] & 0xffff
		spr0_copy(madr, sadr, n, n, 0)
		if id == 0 && (mem.hw_reg(D_CTRL)^ >> 4) & 3 == 1 {mem.hw_reg(D_STADR)^ = madr^}
		if spr0_tag_stops(chcr^) {return}
	}
	fmt.eprintln("dma: fromSPR destination chain ran past the scratchpad without an end tag")
}

// Whether the tag in CHCR.TAG ends the chain: ID end, or TIE with IRQ.
@(private)
spr0_tag_stops :: proc(chcr: u32) -> bool {
	return (chcr >> 28) & 7 == 7 || (chcr & 0x80 != 0 && chcr & 0x80000000 != 0)
}

// toSPR: the source chain, normal or interleaved block into scratchpad at SADR.
dma_to_spr :: proc() {
	sadr := mem.dma_reg(mem.DMA_TO_SPR, 0x80)
	mode := (mem.dma_reg(mem.DMA_TO_SPR, 0)^ >> 2) & 3
	if mode == 2 {
		dma_to_spr_interleave(sadr)
		return
	}
	if mode != 1 { // normal: copy straight from MADR
		madr := mem.dma_reg(mem.DMA_TO_SPR, 0x10)
		qwc := mem.dma_reg(mem.DMA_TO_SPR, 0x20)
		n := (qwc^ & 0xffff) * 16
		if cpu.debug >= 2 {fmt.eprintfln("dma: toSPR %08x -> %04x bytes %d", madr^, sadr^, n)}
		if n != 0 {spr_write_mem(sadr, madr^, n)}
		madr^ += n
		qwc^ = 0
		return
	}
	buf := make([dynamic]u8, context.temp_allocator)
	dma_gather(mem.DMA_TO_SPR, &buf)
	if cpu.debug >= 2 {fmt.eprintfln("dma: toSPR %08x -> %04x bytes %d", mem.dma_reg(mem.DMA_TO_SPR, 0x10)^, sadr^, len(buf))}
	spr_write(sadr, buf[:])
}

// toSPR, interleave mode: QWC quadwords from MADR in blocks of D_SQWC.TQWC,
// skipping D_SQWC.SQWC quadwords of memory after each block; scratchpad is
// written contiguously. Movie players split stereo ADPCM this way.
@(private)
dma_to_spr_interleave :: proc(sadr: ^u32) {
	madr := mem.dma_reg(mem.DMA_TO_SPR, 0x10)
	qwc := mem.dma_reg(mem.DMA_TO_SPR, 0x20)
	sqwc := mem.hw_reg(0xe030)^
	skip := sqwc & 0xff
	n := qwc^ & 0xffff
	tqwc := (sqwc >> 16) & 0xff
	if tqwc == 0 {tqwc = n}
	if cpu.debug >= 2 {fmt.eprintfln("dma: toSPR %08x -> %04x qwc %d interleave %d/%d", madr^, sadr^, n, tqwc, skip)}
	for n > 0 {
		k := min(n, tqwc)
		spr_write_mem(sadr, madr^, k * 16)
		madr^ += (k + skip) * 16
		n -= k
	}
	qwc^ = 0
}

// toSPR and fromSPR see memory as PCSX2's SPRdmaGetAddr (pcsx2/Dmac.cpp):
// main RAM below RAM_SIZE, then nothing up to 0x10000000, where reads give
// zeros and writes are dropped (ZeroRead, ZeroWrite). Whether the n bytes
// at d (a dma_addr result: RAM below 0x10000000, else scratchpad) are all
// RAM or scratchpad: one compare for a block in RAM.
@(private)
spr_mem_whole :: #force_inline proc(d, n: u32) -> bool {
	return d + n <= mem.RAM_SIZE || d >> 28 == 7
}

// How many of the n bytes at d are RAM or scratchpad; the rest lie above RAM.
@(private)
spr_mem_len :: proc(d, n: u32) -> u32 {
	if d >> 28 == 7 {return n}
	return d < mem.RAM_SIZE ? min(n, mem.RAM_SIZE - d) : 0
}

// toSPR from memory: n bytes at guest address a into scratchpad at sadr^,
// zeros for the part above RAM.
@(private)
spr_write_mem :: proc(sadr: ^u32, a, n: u32) {
	d := mem.dma_addr(a)
	if spr_mem_whole(d, n) {
		spr_write(sadr, mem.ram_slice(d, n))
		return
	}
	k := spr_mem_len(d, n)
	if k != 0 {spr_write(sadr, mem.ram_slice(d, k))}
	for z := n - k; z >= 16; {
		s := sadr^ & (mem.SPR_SIZE - 16)
		m := min(z, mem.SPR_SIZE - s) &~ 15
		intrinsics.mem_zero(&mem.spr[s], m)
		z -= m
		sadr^ = (sadr^ + m) & (mem.SPR_SIZE - 16)
	}
}

// Copy whole quadwords of src to scratchpad at sadr^, wrapping at its end.
@(private)
spr_write :: proc(sadr: ^u32, src: []u8) {
	for i := 0; i + 16 <= len(src); {
		s := sadr^ & (mem.SPR_SIZE - 16)
		n := min(len(src) - i, mem.SPR_SIZE - int(s)) &~ 15
		copy(mem.spr[s:][:n], src[i:][:n])
		i += n
		sadr^ = (sadr^ + u32(n)) & (mem.SPR_SIZE - 16)
	}
}

// ------------------------------------------------------------- channels

@(private)
dma_buf: [dynamic]u8

dma_vif :: proc(ch: u32) {
	// VIF1 to memory (CHCR.DIR clear): a GS local-to-host transfer read
	// back through the FIFO, normal mode only.
	if ch == mem.DMA_VIF1 && mem.dma_reg(ch, 0x00)^ & 1 == 0 {
		madr := mem.dma_reg(ch, 0x10)
		qwc := mem.dma_reg(ch, 0x20)
		n := (qwc^ & 0xffff) * 16
		if n != 0 {gs.readback(mem.ram_slice(mem.dma_addr(madr^), n))}
		madr^ += n
		qwc^ = 0
		mem.dma_finish(ch)
		return
	}
	// Normal mode has only QWC. A chain started with QWC set drains MADR
	// first, and ends there when CHCR.TAG, the last tag read, ended it.
	chcr := mem.dma_reg(ch, 0x00)^
	vif_last[ch] = (chcr >> 2) & 3 != 1 || (mem.dma_reg(ch, 0x20)^ & 0xffff != 0 && src_tag_ends(chcr))
	// A start comes only with STR clear: an end still due was of a chain
	// the guest stopped.
	if ch == mem.DMA_VIF1 && timed {
		v := &vu.vifs[1]
		vu.touch_close(cpu.state.cycles)
		v.dma_t0, v.dma_fed, v.dma_vu, v.dma_due = cpu.state.cycles, 0, vu.vu1.cycle, 0
		vu.touch_start()
	}
	t := vu.touch_tick()
	done := vif_walk(ch)
	if done {vif_end(ch)}
	if ch == mem.DMA_VIF1 && timed {vu.touch_walked(t, false, done, done && vu.vifs[1].dma_due == 0)}
}

// PS_DMA_TIMED=1: a VIF1 chain still runs whole when it starts (and VU1
// with it), but its end (STR clear, D_STAT.CIS, the DMAC interrupt) waits
// for the EE cycle a model of its length gives: 2 EE cycles per quadword
// the VIF took, plus 2 per VU1 cycle (VU1 runs at half the EE clock)
// counted while the chain ran. Both counts are guest work, so the end lands
// at the same EE cycle on every run. VU1 code that cannot XGKICK does not
// count its pairs (recomp/vu kick_timed), so a chain of such programs gets
// the quadword term alone. Until then the guest sees the chain running. A
// start the guest writes before that end ends the chain there (ps2/bus.odin
// dma_timed_cut): the model ran long, and on the console it had ended.
@(private)
timed: bool

// Read PS_DMA_TIMED, and with it on hand the kernel the pending ends.
dma_timed_init :: proc() {
	timed = core.env("DMA_TIMED") == "1"
	if timed {mem.dma_next_hook, mem.dma_events_hook = dma_timed_next, dma_timed_events}
	if timed && core.env("FINISH_AT") == "1" {mem.finish_defer_hook = finish_defer}
	hold_vu1 = timed && core.env("HOLD_VU1") == "1"
}

// Card 193 probe (PS_HOLD_VU1=1, with PS_DMA_TIMED=1): the modelled cycle
// is t0 + 1 per VU1 cycle run since the chain start (no quadword term), and
// no CHCR or D_STAT poll cuts it: the guest sees the chain running until VU1
// work alone would have ended it.
@(private = "file")
hold_vu1: bool

@(private = "file")
modelled_at :: proc(v: ^vu.Vif) -> u64 {
	if hold_vu1 {return v.dma_t0 + u64(vu.vu1.cycle - v.dma_vu)}
	return v.dma_t0 + 2 * (v.dma_fed / 16) + 2 * u64(vu.vu1.cycle - v.dma_vu)
}

// Card 184 probe (PS_FINISH_AT=1, with PS_DMA_TIMED=1): a GS FINISH the
// VIF1 walk raises waits for the modelled EE cycle of its write inside the
// chain, t0 + 2 per quadword fed before it + 2 per VU1 cycle run before it,
// instead of the chain start. The fed count moves per span (vif_send), so
// a FINISH inside a span takes the span's start.
@(private = "file")
fin_pend: [16]u64
@(private = "file")
fin_n: int
@(private = "file")
fin_cur: [16][2]u64 // this chain's FINISHes: cycles from t0, bytes fed before
@(private = "file")
fin_cur_n: int

@(private = "file")
finish_defer :: proc(mask: u32) -> bool {
	if !vif_walking[mem.DMA_VIF1] {return false}
	v := &vu.vifs[1]
	at := modelled_at(v)
	if fin_cur_n < len(fin_cur) {
		fin_cur[fin_cur_n] = {at - v.dma_t0, v.dma_fed}
		fin_cur_n += 1
	}
	if at <= cpu.state.cycles || fin_n == len(fin_pend) {
		vu.fin_stat[fin_n == len(fin_pend) ? 2 : 1] += 1
		return false
	}
	vu.fin_stat[0] += 1
	fin_pend[fin_n] = at
	fin_n += 1
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.state.next_event, at)}
	return true
}

// Raise the held FINISHes due by now (all of them with all set).
@(private = "file")
finish_fire :: proc(now: u64, all := false) {
	j := 0
	for i in 0 ..< fin_n {
		if all || fin_pend[i] <= now {
			gs.finish_raise()
		} else {
			fin_pend[j] = fin_pend[i]
			j += 1
		}
	}
	fin_n = j
}

// A VIF1 chain's walk ended: its FINISHes' share of the chain's cost and
// of its bytes, in tenths.
@(private = "file")
finish_chain :: proc(due: u64) {
	v := &vu.vifs[1]
	cost := due > v.dma_t0 ? due - v.dma_t0 : 1
	for i in 0 ..< fin_cur_n {
		vu.fin_share[0][min(fin_cur[i][0] * 10 / cost, 10)] += 1
		vu.fin_share[1][min(fin_cur[i][1] * 10 / max(v.dma_fed, 1), 10)] += 1
	}
	fin_cur_n = 0
}

// End a VIF chain whose walk has ended.
@(private)
vif_end :: proc(ch: u32) {
	if ch != mem.DMA_VIF1 || !timed {
		mem.dma_finish(ch)
		return
	}
	v := &vu.vifs[1]
	due := modelled_at(v)
	finish_chain(due)
	if due <= cpu.state.cycles {
		mem.dma_finish(ch)
		return
	}
	v.dma_due = due
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.state.next_event, due)}
}

// The EE cycle the next VIF1 end still due falls at, max(u64) for none
// (mem.dma_next_hook).
dma_timed_next :: proc() -> u64 {
	d := vu.vifs[1].dma_due
	n := d != 0 ? d : max(u64)
	for i in 0 ..< fin_n {n = min(n, fin_pend[i])}
	return n
}

// End the VIF1 chain whose walk has ended now, ahead of its modelled end
// (a new start written over it).
dma_timed_cut :: proc() {
	vu.touch_close(cpu.state.cycles)
	vu.vifs[1].dma_due = 0
	finish_fire(cpu.state.cycles, true)
	mem.dma_finish(mem.DMA_VIF1)
}

// A read of VIF1 CHCR or D_STAT (ps2/bus.odin) while a chain's end is
// still due ends the chain there, before the read: the guest polls for the
// end, and the walk is done. The serial walk had the chain done at the
// poll too, so the poll sees what it did without PS_DMA_TIMED, with no
// wait cycles charged; the modelled end stays for chains nobody polls (the
// interrupt, D_STAT by a handler). One the guest stopped (CHCR.STR written
// 0) does not end. True when a chain ended.
dma_timed_poll :: proc() -> bool {
	v := &vu.vifs[1]
	if v.dma_due == 0 || hold_vu1 {return false}
	vu.touch_close(cpu.state.cycles)
	v.dma_due = 0
	finish_fire(cpu.state.cycles, true)
	if mem.dma_reg(mem.DMA_VIF1, 0)^ & 0x100 != 0 {mem.dma_finish(mem.DMA_VIF1)}
	return true
}

// End the VIF1 chain if its end is due by now (mem.dma_events_hook). One
// the guest stopped (CHCR.STR written 0) does not end.
dma_timed_events :: proc(now: u64) {
	v := &vu.vifs[1]
	if fin_n != 0 {finish_fire(now)}
	if v.dma_due == 0 || v.dma_due > now {return}
	vu.touch_close(v.dma_due)
	v.dma_due = 0
	if mem.dma_reg(mem.DMA_VIF1, 0)^ & 0x100 != 0 {mem.dma_finish(mem.DMA_VIF1)}
}

// VIF0/VIF1 DMA runs from guest memory in place: each span (a tag's data,
// with its tag words under TTE) goes to the VIF where it lies, as the
// channel reads it, and nothing is gathered. A VIF stall (an i-bit, a DIRECT
// waiting for the GIF) stops the channel with STR set: MADR and QWC (or
// TADR, at a tag) name the first quadword not taken, and the VIF holds the
// rest of the quadword it stopped in. vif_dma walks on from there.
// Per channel: the chain's last tag has been read, so only QWC is left.
@(private)
vif_last: [2]bool
// A walk is running: a resume from inside it (a kick that frees the GIF)
// leaves the walk to go on by itself.
@(private)
vif_walking: [2]bool

// Walk ch from its registers until the VIF stalls (false: STR stays set)
// or the transfer ends (true).
@(private)
vif_walk :: proc(ch: u32) -> bool {
	v := &vu.vifs[ch]
	chcr := mem.dma_reg(ch, 0x00)
	madr := mem.dma_reg(ch, 0x10)
	qwc := mem.dma_reg(ch, 0x20)
	tadr := mem.dma_reg(ch, 0x30)
	vif_walking[ch] = true
	defer vif_walking[ch] = false
	for _ in 0 ..< 1 << 20 {
		// The last data taken ends the transfer, though the VIF stalled on it.
		if qwc^ & 0xffff == 0 && vif_last[ch] {return true}
		if vu.vif_busy(v) {return false}
		if qwc^ & 0xffff != 0 {
			n := qwc^ & 0xffff
			vif_send(v, madr, qwc, madr^, madr^, n * 16)
			continue
		}
		t := tadr^
		addr, n, id, last := src_tag(ch, t)
		madr^, qwc^, vif_last[ch] = addr, n, last
		if chcr^ & 0x40 == 0 {continue}
		// TTE: the tag's upper half goes ahead of its data, in one span
		// with the data that follows the tag.
		switch id {
		case 1, 2, 5, 6, 7: vif_send(v, madr, qwc, t + 16, t + 8, 8 + n * 16)
		case:               vif_send(v, madr, qwc, t + 16, t + 8, 8)
		}
	}
	fmt.eprintfln("dma: ch %d chain did not end", ch)
	return true
}

// Feed the span of n bytes at a to the VIF, and move MADR and QWC on past
// the data quadwords it took; the data starts at d (a <= d). At a stall,
// the words left in the quadword it stopped in go into hold, and that
// quadword counts as taken.
@(private)
vif_send :: proc(v: ^vu.Vif, madr, qwc: ^u32, d, a, n: u32) {
	if n >= 1024 * 16 && cpu.debug == 2 {fmt.eprintfln("dma: data %08x bytes %x", a, n)}
	span := mem.ram_slice(mem.dma_addr(a), n)
	k := u32(vu.vif_span(v, span))
	if k < n && (a + k) & 15 != 0 { // stopped inside a quadword
		q := min(n, (a + k + 15) &~ 15 - a)
		append(&v.hold, ..span[k:q])
		k = q
	}
	v.dma_fed += u64(k)
	if a + k > d {
		taken := (a + k - d) / 16
		madr^ += taken * 16
		qwc^ -= taken
	}
}

// The VIF side of a stall (vu.vif_dma_hook): walk the stalled channel on
// once the VIF runs again, and end it on FBRST.RST. Only a channel with STR
// set, fed by this walk: not the MFIFO drain, not VIF1 to memory.
vif_dma :: proc(id: int, reset: bool) {
	ch := u32(id == 0 ? mem.DMA_VIF0 : mem.DMA_VIF1)
	chcr := mem.dma_reg(ch, 0x00)^
	if chcr & 0x100 == 0 || mfifo_owns(ch) || (ch == mem.DMA_VIF1 && chcr & 1 == 0) {return}
	if reset {
		if id == 1 {vu.touch_close(cpu.state.cycles)}
		vu.vifs[id].dma_due = 0
		mem.dma_finish(ch)
		return
	}
	// A walk that has ended, its end still due (PS_DMA_TIMED), has nothing
	// to walk on.
	if vif_walking[ch] || vu.vifs[id].dma_due != 0 {return}
	t := vu.touch_tick()
	done := vif_walk(ch)
	if done {vif_end(ch)}
	if id == 1 {vu.touch_walked(t, true, done, done && vu.vifs[1].dma_due == 0)}
}

dma_gif :: proc() {
	clear(&dma_buf)
	dma_gather(mem.DMA_GIF, &dma_buf)
	gif.gif_feed(2, dma_buf[:])
}

// Emulated state, saved and restored by snapshots (snap.odin).
dma_snap :: proc() {
	core.snap_add(&dma_buf)
	core.snap_add(&vif_last)
	core.snap_add(&mfifo_last)
	core.snap_add(&mfifo_stalled)
}
