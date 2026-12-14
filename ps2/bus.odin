// EE hardware register dispatch: reads and writes that miss RAM, the
// scratchpad and VU memory reach the device that owns the register. Package
// ps2_mem calls these through its hooks (wired in snap.odin).
package ps2

import "core:fmt"
import cpu "cpu"
import dma "dma"
import gif "gif"
import gs "gs"
import iop "iop"
import ipu "ipu"
import mem "mem"
import vu "vu"

// Card 134 step 0 probe: the kind of main-thread touch a hw access in
// 0x10000000.. or 0x12000000.. is, if any (vu.touch).
touch_hw :: proc(a: u32, write: bool, w: u32) {
	if !vu.touch_on {return}
	chcr := !write && a &~ 3 == 0x10009000
	if chcr {vu.chcr_reads[0] += 1}
	if !vu.win_open {return}
	if chcr || (!write && a &~ 3 == 0x1000e010) {
		vu.chcr_reads[1] += chcr ? 1 : 0
		vu.hist_add(&vu.poll_ra_hist, cpu.reg(&cpu.state.r, 31).w[0] | (chcr ? 0 : 1))
	}
	vu.hist_add(&vu.addr_hist, a | (write ? 1 : 0))
	if a >= 0x12000000 {
		if write {
			if a &~ 7 == 0x12001000 {vu.hist_add(&vu.csr_w_hist, w)}
			vu.touch(.Gs_Write, .None)
			return
		}
		if a &~ 7 == 0x12001000 {
			ra := (^u32)(&([^]u8)(&cpu.state.r)[0xa0])^
			vu.hist_add(&vu.csr_ra_hist, ra)
			touch_csr_scan()
			if ra != 0 && ra != csr_ra_dumped && ra >= 0x60 && int(ra) + 0x20 <= len(mem.ram) {
				csr_ra_dumped = ra
				fmt.eprintf("csr ra %08x code from ra-0x60:", ra)
				for k in 0 ..< 32 {fmt.eprintf(" %08x", (^u32)(&mem.ram[int(ra) - 0x60 + 4 * k])^)}
				fmt.eprintln()
			}
		}
		vu.touch(.Gs_Read, .Strict)
		return
	}
	o := a & 0xffff
	switch {
	case o >= 0x3c00 && o < 0x3e00: vu.touch(.Vif1_Reg, o &~ 3 == 0x3c20 ? .None : .Both)
	case o >= 0x3000 && o < 0x3100: vu.touch(.Gif_Reg)
	case o >= 0x9000 && o < 0x9100: vu.touch(chcr ? .Vif1_Poll : .Dma1_Reg, chcr ? .Both : .Strict)
	case o &~ 3 == 0xa000 && write && w & 0x100 != 0: vu.touch(.Gif_Path3, .None)
	case o &~ 3 == 0xa000 && !write: vu.touch(.Gif_Poll)
	case o >= 0xa000 && o < 0xa100: vu.touch(.Gif_Dma, .Strict)
	case o &~ 3 == 0xe010 && !write: vu.touch(.Vif1_Poll)
	case o >= 0x5000 && o < 0x5010 && !write: vu.touch(.Vif1_Fifo)
	}
}

@(private = "file")
csr_scanned: bool
@(private = "file")
csr_ra_dumped: u32

// Once: EE RAM sites that load from 0x12001000 through a lui 0x1200 base
// (or 0xb200, 0x9200)
// a few words before, with the 8 words from the load on (the mask test).
@(private = "file")
touch_csr_scan :: proc() {
	if csr_scanned {return}
	csr_scanned = true
	word :: proc(i: int) -> u32 {return (^u32)(&mem.ram[i])^}
	n := 0
	for i := 0; i + 128 <= len(mem.ram) && n < 24; i += 4 {
		w := word(i)
		if w >> 26 != 0x0f || w & 0x1fff != 0x1200 {continue}
		rt := (w >> 16) & 31
		for j in 1 ..< 16 {
			x := word(i + 4 * j)
			op := x >> 26
			load := op == 0x23 || op == 0x37 || op == 0x27
			add := op == 0x0d || op == 0x09 || op == 0x19
			if (load || add) && (x >> 21) & 31 == rt && x & 0xffff == 0x1000 {
				fmt.eprintf("csr site %08x:", i + 4 * j)
				for k in 0 ..< 8 {fmt.eprintf(" %08x", word(i + 4 * j + 4 * k))}
				fmt.eprintln()
				n += 1
				break
			}
		}
	}
}

hw_read :: proc(addr: u32, size: int) -> u64 {
	a := addr & 0x1fffffff
	touch_hw(a, false, 0)
	switch {
	case a >= 0x10000000 && a < 0x10010000:
		o := a & 0xffff
		switch o &~ 3 {
		case 0x0000, 0x0800, 0x1000, 0x1800:
			return u64(mem.timer_count(o >> 11))
		case 0x2000 ..= 0x203c:
			if o & 8 != 0 {return 0}
			v := ipu.ipu_read(o) >> ((u64(o) & 7) * 8)
			return size == 8 ? v : v & ((u64(1) << (u64(size) * 8)) - 1)
		case 0xb000, 0xb020, 0xb400, 0xb420: // fromIPU/toIPU CHCR, QWC
			ipu.ipu_pump()
		case 0x9000: // VIF1 CHCR: a poll ends a chain whose end is due
			if dma.dma_timed_poll() {cpu.spin_dirty |= cpu.SPIN_SIDE}
		case 0xe010:
			if dma.dma_timed_poll() {cpu.spin_dirty |= cpu.SPIN_SIDE}
			// A side effect to the spin probe only when the pump has work
			// (mem.spin_clean_read).
			if !ipu.ipu_idle() {cpu.spin_dirty |= cpu.SPIN_SIDE}
			ipu.ipu_pump()
			return u64(mem.dmac_stat)
		case 0x3020: // GIF_STAT
			v := u64(gif.gif_stat(u32(cpu.reg(&cpu.state.r, 31).d[0]))) >> ((u64(o) & 3) * 8)
			return size == 8 ? v : v & ((u64(1) << (u64(size) * 8)) - 1)
		case 0xf000: return u64(mem.intc_stat)
		case 0xf010: return u64(mem.intc_mask)
		case 0xf200 ..= 0xf260: return u64(iop.sif_reg_read(o))
		}
		v := (^u64)(&mem.hwregs[o &~ 7])^ >> ((u64(o) & 7) * 8)
		return size == 8 ? v : v & ((u64(1) << (u64(size) * 8)) - 1)
	case a >= 0x12000000 && a < 0x12002000:
		o := a & 0x1fff
		switch o &~ 7 {
		case 0x1000: return u64(mem.gs_csr) | mem.GS_CSR_ID
		case 0x1010: return u64(mem.gs_imr)
		case 0x1080: return gs.state.siglbl // SIGLBLID, set by SIGNAL and LABEL
		}
		return (^u64)(&mem.gsregs[o &~ 7])^
	}
	cpu.unmapped(a, false)
	return 0
}

hw_write :: proc(addr: u32, v: u64, size: int) {
	a := addr & 0x1fffffff
	touch_hw(a, true, u32(v))
	switch {
	case a >= 0x10000000 && a < 0x10010000:
		o := a & 0xffff
		w := u32(v)
		switch o &~ 3 {
		case 0x0000 ..= 0x183c:
			if o & 0x7cf == 0 { // T_COUNT, T_MODE, T_COMP, T_HOLD
				mem.timer_write(o >> 11, o & 0x30, w)
				return
			}
		case 0xe010:
			mem.dmac_stat &~= w & 0xffff
			mem.dmac_stat ~= w & 0xffff0000
			iop.sif_wake()
			return
		case 0xf000:
			mem.intc_stat &~= w
			mem.intc_pending &~= w
			return
		case 0xf010:
			mem.intc_mask ~= w
			return
		case 0x2000 ..= 0x203c:
			if o & 0xf == 0 {ipu.ipu_write(o, w)}
			return
		case 0x3000: // GIF_CTRL: RST, then stored as before
			if w & 1 != 0 {gif.gif_reset()}
		case 0x3020: // GIF_STAT is read-only
			return
		case 0x3810, 0x3c10: // VIF0/VIF1 FBRST
			vu.vif_fbrst(int(o >> 10) & 1, w)
			return
		case 0xf180: // SIO TX: kernel debug output
			fmt.eprintf("%c", u8(w))
			return
		case 0xf200 ..= 0xf260:
			iop.sif_reg_write(o, w)
			return
		}
		// The channel whose CHCR word this write touches, if any, and that
		// word before the write.
		chcr := -1
		old: u32
		for base, ch in mem.DMA_BASE {
			if o &~ 3 == base {
				chcr = ch
				old = (^u32)(&mem.hwregs[base])^
				break
			}
		}
		switch size {
		case 1: mem.hwregs[o] = u8(v)
		case 2: (^u16)(&mem.hwregs[o])^ = u16(v)
		case 4: (^u32)(&mem.hwregs[o])^ = w
		case 8: (^u64)(&mem.hwregs[o])^ = v
		}
		if o &~ 3 == 0x3010 {gif.gif_mask_changed()} // GIF_MODE.M3R
		if chcr >= 0 {
			p := (^u32)(&mem.hwregs[mem.DMA_BASE[chcr]])
			start := o == mem.DMA_BASE[chcr] && w & 0x100 != 0
			if start && old & 0x100 != 0 && chcr == mem.DMA_VIF1 && vu.vifs[1].dma_due != 0 {
				// PS_DMA_TIMED: a start written while the chain's walk has
				// ended and only its modelled end is due. The model ran
				// long (on the console that chain had ended), so it ends
				// now and the new chain starts.
				dma.dma_timed_cut()
				p^ |= 0x100
				dma_start(u32(chcr))
			} else if old & 0x100 != 0 {
				// While a channel runs (STR=1), a CHCR write changes only STR:
				// MOD, ASP, TTE, TIE, DIR and TAG keep their values, so a
				// suspend-and-restart (libmpeg StopDMA/RestartDMA) resumes
				// the chain where it was. Writing STR=0 still stops the
				// channel. Narrow writes follow the same rule on the bytes
				// they touch. Source: PCSX2 pcsx2/Dmac.cpp, DmaExec.
				p^ = (old &~ 0x100) | (p^ & 0x100)
			} else if start {
				// A write to a stopped channel's CHCR with STR set starts it.
				dma_start(u32(chcr))
			}
		}
		return
	case a >= 0x12000000 && a < 0x12002000:
		o := a & 0x1fff
		switch o &~ 7 {
		case 0x1000:
			mem.gs_csr &~= u32(v) & 0x1f // write 1 clears interrupt bits
			if v & 0x200 != 0 {gs.display_reset()} // RESET
			return
		case 0x1010:
			mem.gs_imr_write(u32(v))
			return
		case 0x1080:
			gs.state.siglbl = v
			return
		}
		(^u64)(&mem.gsregs[o &~ 7])^ = v
		return
	}
	cpu.unmapped(a, true)
}

hw_read128 :: proc(a: u32) -> u128 {
	if a & 0x1ffffff0 == 0x10007000 {return ipu.ipu_fifo_read()}
	return u128(hw_read(a, 8)) | u128(hw_read(a + 8, 8)) << 64
}

hw_write128 :: proc(addr: u32, v: u128) {
	a := addr & 0x1fffffff
	switch a &~ 0xf {
	case 0x10004000, 0x10005000, 0x10006000, 0x10007010:
		fifo_write(a, v)
		return
	}
	hw_write(a, u64(v), 8)
	hw_write(a + 8, u64(v >> 64), 8)
}


// Start a DMA transfer. Channels without an implementation complete at once.
dma_start :: proc(ch: u32) {
	if cpu.debug == 2 {fmt.eprintfln("dma: start ch %d chcr %08x tadr %08x", ch, mem.dma_reg(ch, 0)^, mem.dma_reg(ch, 0x30)^)}
	if dma.mfifo_owns(ch) {
		if dma.mfifo_start(ch) {mem.dma_finish(ch)}
		return
	}
	switch ch {
	case mem.DMA_VIF0, mem.DMA_VIF1:
		dma.dma_vif(ch) // finishes when the walk ends, not at a VIF stall
		return
	case mem.DMA_GIF:
		dma.dma_gif()
		if gif.gif_dma_hold() {return} // STR stays set while PATH3 data waits in the GIF
	case mem.DMA_FROM_SPR:       dma.dma_from_spr()
	case mem.DMA_TO_SPR:         dma.dma_to_spr()
	case mem.DMA_FROM_IPU, mem.DMA_TO_IPU:
		ipu.ipu_dma_start(ch) // finishes as the IPU moves data
		return
	}
	mem.dma_finish(ch)
}

// Direct FIFO writes: VIF0, VIF1, GIF (PATH3), IPU in.
fifo_write :: proc(a: u32, v: u128) {
	v := v
	b := ([^]u8)(&v)[:16]
	switch (a >> 12) & 0xf {
	case 4: vu.vif_feed(&vu.vifs[0], b)
	case 5:
		vu.touch(.Vif1_Fifo)
		vu.vif_feed(&vu.vifs[1], b)
	case 6:
		vu.touch(.Gif_Path3)
		gif.gif_feed(2, b)
	case 7: ipu.ipu_fifo_write(v)
	}
}

