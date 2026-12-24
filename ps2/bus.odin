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
import kernel "kernel"
import mem "mem"
import vu "vu"

hw_read :: proc(addr: u32, size: int) -> u64 {
	a := addr & 0x1fffffff
	switch {
	case a >= 0x10000000 && a < 0x10010000:
		o := a & 0xffff
		when cpu.PAR {if cpu.par_on {par_read(o)}}
		switch o &~ 3 {
		case 0x0000, 0x0800, 0x1000, 0x1800:
			return u64(mem.timer_count(o >> 11))
		case 0x2000 ..= 0x203c:
			if o & 8 != 0 {return 0}
			v := ipu.ipu_read(o) >> ((u64(o) & 7) * 8)
			return size == 8 ? v : v & ((u64(1) << (u64(size) * 8)) - 1)
		case 0xb000, 0xb020, 0xb400, 0xb420: // fromIPU/toIPU CHCR, QWC
			ipu.ipu_pump()
		case 0xe010:
			// A side effect to the spin probe only when the pump has work
			// (mem.spin_clean_read).
			if !ipu.ipu_idle() {cpu.spin_dirty |= cpu.SPIN_SIDE}
			ipu.ipu_pump()
			return u64(mem.dmac_stat)
		case 0x3020: // GIF_STAT
			v := u64(gif.gif_stat(u32(cpu.reg(&cpu.state.r, 31).d[0]))) >> ((u64(o) & 3) * 8)
			return size == 8 ? v : v & ((u64(1) << (u64(size) * 8)) - 1)
		case 0x3800, 0x3840 ..= 0x397c, 0x3c00, 0x3c40 ..= 0x3d7c: // VIF0, VIF1
			if r, ok := vu.vif_reg_read(int(o >> 10) & 1, o & 0x3ff); ok {
				return o & 0xc != 0 ? 0 : u64(r) >> ((u64(o) & 3) * 8)
			}
		case 0xf000: return u64(mem.intc_stat)
		case 0xf010: return u64(mem.intc_mask)
		case 0xf200 ..= 0xf260: return u64(iop.sif_reg_read(o))
		}
		v := (^u64)(&mem.hwregs[o &~ 7])^ >> ((u64(o) & 7) * 8)
		return size == 8 ? v : v & ((u64(1) << (u64(size) * 8)) - 1)
	case a >= 0x12000000 && a < 0x12002000:
		o := a & 0x1fff
		switch o &~ 7 {
		case 0x1000:
			cpu.par_sync()
			return u64(mem.gs_csr) | mem.GS_CSR_ID
		case 0x1010: return u64(mem.gs_imr)
		case 0x1080: // SIGLBLID, set by SIGNAL and LABEL
			cpu.par_sync()
			return gs.state.siglbl
		}
		return (^u64)(&mem.gsregs[o &~ 7])^
	}
	cpu.unmapped(a, false)
	return 0
}

hw_write :: proc(addr: u32, v: u64, size: int) {
	a := addr & 0x1fffffff
	switch {
	case a >= 0x10000000 && a < 0x10010000:
		o := a & 0xffff
		w := u32(v)
		when cpu.PAR {if cpu.par_on {par_write(o)}}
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
		case 0x3830, 0x3c30: // VIF0/VIF1 MARK
			mem.hw_reg(o &~ 0x3c)^ &~= vu.VIF_STAT_MRK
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
		switch o &~ 3 {
		case 0xd010, 0xd410: // fromSPR and toSPR MADR: main memory only, no SPR bit
			mem.hw_reg(o &~ 3)^ &= 0x7ffffff0
		case 0xd080, 0xd480: // their SADR: a quadword of the scratchpad
			mem.hw_reg(o &~ 3)^ &= mem.SPR_SIZE - 16
		}
		if o &~ 3 == 0x3010 {gif.gif_mask_changed()} // GIF_MODE.M3R
		if chcr >= 0 {
			p := (^u32)(&mem.hwregs[mem.DMA_BASE[chcr]])
			start := o == mem.DMA_BASE[chcr] && w & 0x100 != 0
			if start && old & 0x100 != 0 && chcr == mem.DMA_VIF1 && dma.hold.due != 0 {
				// The VU1-time hold (ps2/dma): a start written while the
				// chain's walk has ended and only its held end is due. The
				// model ran long (on the console that chain had ended), so
				// it ends now and the new chain starts.
				dma.dma_hold_cut()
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
		case 0x0010: // SMODE1: a program that sets the mode without SetGsCrt
			switch v >> 13 & 3 { // CMOD: 2 NTSC, 3 PAL, else neither
			case 2: kernel.video_set(false)
			case 3: kernel.video_set(true)
			}
		case 0x1000:
			cpu.par_sync()
			mem.gs_csr &~= u32(v) & 0x1f // write 1 clears interrupt bits
			if v & 0x200 != 0 {gs.display_reset()} // RESET
			return
		case 0x1010:
			mem.gs_imr_write(u32(v))
			return
		case 0x1080:
			cpu.par_sync()
			gs.state.siglbl = v
			return
		}
		(^u64)(&mem.gsregs[o &~ 7])^ = v
		return
	}
	cpu.unmapped(a, true)
}

// A register access with VU1 on its thread (cpu/par.odin): wait for the job
// where it may write what is read, or where a write starts what needs the
// GIF or VIF1. VIF0's registers and the other channels' are the EE's alone.
@(private)
par_read :: proc(o: u32) {
	switch o {
	case 0x3000 ..= 0x37ff, 0x3c00 ..= 0x3fff: cpu.par_sync()
	case 0x9000 ..= 0x9fff, 0xe000 ..= 0xffff: cpu.par_first()
	}
}
@(private)
par_write :: proc(o: u32) {
	switch o {
	case 0x3000 ..= 0x37ff, 0x3c00 ..= 0x3fff, 0x9000 ..= 0x9fff, 0xa000 ..= 0xafff, 0xe000 ..= 0xe00f: cpu.par_sync()
	case 0xe010 ..= 0xffff: cpu.par_first()
	}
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
	if (mem.hw_reg(dma.D_CTRL)^ >> 2) & 3 >= 2 {cpu.par_sync()} // a drain may go on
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
		cpu.par_sync()
		vu.vif_feed(&vu.vifs[1], b)
	case 6:
		cpu.par_sync()
		gif.gif_feed(2, b)
	case 7: ipu.ipu_fifo_write(v)
	}
}

