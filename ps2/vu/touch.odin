package ps2_vu

import "core:fmt"
import "core:strconv"
import "ps:core"
import cpu "../cpu"

// Card 134 step 0 probe (PS_TOUCH=1, with PS_DMA_TIMED=1): what the main
// thread touches inside a VIF1 chain's window, from its start (dma_t0) to
// its modelled end (dma_due, or a cut or reset before it), that a VU1 worker
// thread would have to join for. Counted by kind; a window's first touch
// also counts once per kind and gives the cycles from t0 the worker would
// have had. Cumulative counts print with each stats line.
Touch :: enum {
	Vu1_Mem, // EE load/store of VU1 micro or data memory
	Vu1_Reg, // CFC2/CTC2 of VPU-STAT, CMSAR1, or a VU1 start
	Vif1_Reg, // VIF1 register read or write (0x10003c00..)
	Vif1_Fifo, // VIF1 FIFO write (0x10005000)
	Dma1_Reg, // VIF1 DMA register read or write but CHCR's read
	Gif_Reg, // GIF register read or write (GIF_STAT reads PATH1 state)
	Gif_Path3, // GIF DMA start or GIF FIFO write
	Gs_Write, // GS privileged register write
	Gs_Read, // GS privileged register read, or a VIF1 FIFO read (download)
}

touch_on: bool
@(private = "file") count: [Touch]u64
@(private = "file") first: [Touch]u64
@(private = "file") windows, touched, win_cycles, free_cycles, starts: u64
@(private = "file") win_touched: bool
@(private = "file") win_first: u64

touch_init :: proc() {
	touch_on = core.env("TOUCH") == "1"
	if s := core.env("TOUCH_SITE"); s != "" {
		v, _ := strconv.parse_uint(s, 16)
		code_want = u32(v)
	}
}

// A VIF1 chain starts (dma_t0 set).
touch_start :: proc() {
	if !touch_on {return}
	starts += 1
	win_touched = false
}

// k happens on the main thread.
touch :: proc(k: Touch) {
	if !touch_on || vifs[1].dma_due == 0 {return}
	count[k] += 1
	if !win_touched {
		win_touched = true
		win_first = cpu.state.cycles
		first[k] += 1
	}
}

// The window open closes at EE cycle at, its end or a cut. Call before
// dma_due goes to 0.
touch_close :: proc(at: u64) {
	v := &vifs[1]
	if !touch_on || v.dma_due == 0 {return}
	windows += 1
	win_cycles += at - v.dma_t0
	if win_touched {
		touched += 1
		free_cycles += win_first - v.dma_t0
	} else {
		free_cycles += at - v.dma_t0
	}
	win_touched = false
}

// Spin probe outcomes, [0] outside a window, [1] inside (ps2/spin.odin).
Spin_Why :: enum {Skip, Foreign, Not_Same, Side, Rotate, Event, Past_Next, Other}
spin_why: [2][Spin_Why]u64
Hist :: struct {
	key: [16]u32,
	n:   [16]u64,
}

hist_add :: proc(h: ^Hist, k: u32) {
	for i in 0 ..< len(h.key) {
		if h.n[i] == 0 {h.key[i] = k}
		if h.key[i] == k {
			h.n[i] += 1
			return
		}
	}
}

hist_print :: proc(name: string, h: ^Hist) {
	fmt.eprintf("%s:", name)
	for i in 0 ..< len(h.key) {if h.n[i] != 0 {fmt.eprintf(" %08x %d", h.key[i], h.n[i])}}
	fmt.eprintln()
}

// Hw addresses whose access marked SPIN_SIDE inside a window (mem); the
// sites of Not_Same passes, and the byte offset (cpu.state.r, or 0x10000 +
// VU0's) the first difference sits at.
side_hist, site_hist, diff_hist: Hist
// Hw addresses read or written (low bit 1) inside a window (bus touch_hw).
addr_hist: Hist
// The code round the last Not_Same site (site - 0x20 on), and GPR slot 2
// (v0) at arm and at the failed compare.
code_site, code_want: u32
code_words: [16]u32
code_v0: [2]u64

touch_side :: proc(a: u32) {
	if !touch_on || vifs[1].dma_due == 0 {return}
	hist_add(&side_hist, a)
}

touch_print :: proc() {
	if !touch_on {return}
	for w in 0 ..< 2 {
		fmt.eprintf("spin%d:", w)
		for k in Spin_Why {fmt.eprintf(" %v %d", k, spin_why[w][k])}
		fmt.eprintln()
	}
	hist_print("side", &side_hist)
	hist_print("site", &site_hist)
	hist_print("diff", &diff_hist)
	hist_print("addr", &addr_hist)
	fmt.eprintf("code %08x v0 %x -> %x:", code_site, code_v0[0], code_v0[1])
	for w in code_words {fmt.eprintf(" %08x", w)}
	fmt.eprintln()
	fmt.eprintf("touch: starts %d windows %d touched %d win_cyc %d free_cyc %d", starts, windows, touched, win_cycles, free_cycles)
	for k in Touch {fmt.eprintf("  %v %d/%d", k, count[k], first[k])}
	fmt.eprintln()
}
