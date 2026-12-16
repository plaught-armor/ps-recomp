package ps2_vu

import "core:fmt"
import "core:strconv"
import "core:time"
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
	Gs_Read, // GS privileged register read
	Vif1_Poll, // VIF1 CHCR or D_STAT read
	Gif_Poll, // GIF CHCR read
	Gif_Dma, // other GIF DMA register access
}

// Which join sets a touch joins (step 2): set 0 is ae's rule (VIF1/GIF
// polls, VU1 memory and registers, the VIF1 FIFO, VIF1 and GIF registers
// but ERR), set 1 adds GS reads (CSR) and other VIF1/GIF DMA registers.
Join :: enum {Both, Strict, None}

touch_on: bool
// A VIF1 chain's window is open: from its start to its end (the walk
// ending with no end due, a poll, the modelled end, a cut or a reset).
win_open: bool
@(private = "file") count: [Touch]u64
@(private = "file") first: [2][Touch]u64
@(private = "file") windows, touched, win_cycles, starts, stalled: u64
@(private = "file") win_touched: bool
@(private = "file") win_join: [2]bool
@(private = "file") join_cyc: [2]u64
@(private = "file") join_tick: [2]time.Tick
@(private = "file") join_res: [2]u64
@(private = "file") free_cyc, free_ns, save_ns, nojoin: [2]u64
@(private = "file") walk_ns, res_ns, walk_win, res_win: u64
@(private = "file") main_t0: time.Tick
// VIF1 CHCR reads, [0] all, [1] inside a window (bus touch_hw).
chcr_reads: [2]u64

touch_tick :: proc() -> time.Tick {return touch_on ? time.tick_now() : {}}

// A VIF1 walk (start or resume) ran from t to now on the main thread: the
// worker's share. A start's walk end is where main runs on; a resume's time
// is main's own walk, not free time. ended: the chain ended with the walk
// (no end left due), which closes the window; done: the walk did not stall.
touch_walked :: proc(t: time.Tick, resume, done, ended: bool) {
	if !touch_on || !win_open {return}
	now := time.tick_now()
	d := u64(time.tick_diff(t, now))
	walk_win += d
	if resume {
		res_win += d
	} else {
		main_t0 = now
		if !done {stalled += 1}
	}
	if ended {touch_close(cpu.state.cycles)}
}

touch_init :: proc() {
	touch_on = core.env("TOUCH") == "1"
	if s := core.env("TOUCH_SITE"); s != "" {
		v, _ := strconv.parse_uint(s, 16)
		code_want = u32(v)
	}
}

// Card 184 FINISH probe (ps2/dma finish_defer): FINISHes held, raised at
// once (modelled cycle already past), raised at once (hold list full); their
// share of the chain's cost [0] and bytes [1] in tenths; sotc's frame
// counter (0x1e1158) step per presented frame (7 = 7 or more).
fin_stat: [3]u64
fin_share: [2][11]u64
fin_ctr_step: [8]u64

finish_print :: proc(frame: int) {
	fmt.eprintfln("fin: frame %d held %d now %d full %d cost %v bytes %v ctr_step %v", frame, fin_stat[0], fin_stat[1],
		fin_stat[2], fin_share[0], fin_share[1], fin_ctr_step)
}

// A VIF1 chain starts (dma_t0 set).
touch_start :: proc() {
	if !touch_on {return}
	starts += 1
	win_open = true
	cpu.touch_win = true
	win_touched = false
	win_join = {}
	walk_win, res_win = 0, 0
}

// k happens on the main thread.
touch :: proc(k: Touch, j := Join.Both) {
	if !touch_on || !win_open {return}
	count[k] += 1
	hist_add(&kind_ra[k], cpu.reg(&cpu.state.r, 31).w[0])
	win_touched = true
	for s in 0 ..< 2 {
		if j == .None || (j == .Strict && s == 0) || win_join[s] {continue}
		win_join[s] = true
		join_cyc[s] = cpu.state.cycles
		join_tick[s] = time.tick_now()
		join_res[s] = res_win
		first[s][k] += 1
	}
}

// The open window closes at EE cycle at, its end or a cut.
touch_close :: proc(at: u64) {
	v := &vifs[1]
	if !touch_on || !win_open {return}
	win_open = false
	cpu.touch_win = false
	windows += 1
	win_cycles += at - v.dma_t0
	if win_touched {touched += 1}
	now := time.tick_now()
	for s in 0 ..< 2 {
		c, tk, r := at, now, res_win
		if win_join[s] {
			c, tk, r = join_cyc[s], join_tick[s], join_res[s]
		} else {
			nojoin[s] += 1
		}
		if c > v.dma_t0 {free_cyc[s] += c - v.dma_t0}
		f := u64(max(time.tick_diff(main_t0, tk), 0))
		f = f > r ? f - r : 0
		free_ns[s] += f
		save_ns[s] += min(f, walk_win)
	}
	walk_ns += walk_win
	res_ns += res_win
	walk_win, res_win = 0, 0
	win_touched = false
	win_join = {}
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
// Return addresses of GS CSR reads inside a window (bus touch_hw).
csr_ra_hist: Hist
// Return addresses (ra) of VIF1 CHCR reads (low bit 0) and D_STAT reads (low bit 1) inside a window (bus touch_hw).
poll_ra_hist: Hist
// Values written to the GS CSR inside a window (bus touch_hw).
csr_w_hist: Hist
// Return addresses (ra) of each touch kind inside a window (card 184 step 0).
kind_ra: [Touch]Hist
// The code round the last Not_Same site (site - 0x20 on), and GPR slot 2
// (v0) at arm and at the failed compare.
code_site, code_want: u32
code_words: [16]u32
code_v0: [2]u64

touch_side :: proc(a: u32) {
	if !touch_on || !win_open {return}
	hist_add(&side_hist, a)
}

touch_print :: proc(frame: int) {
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
	hist_print("csr_ra", &csr_ra_hist)
	hist_print("poll_ra", &poll_ra_hist)
	hist_print("csr_w", &csr_w_hist)
	fmt.eprintf("code %08x v0 %x -> %x:", code_site, code_v0[0], code_v0[1])
	for w in code_words {fmt.eprintf(" %08x", w)}
	fmt.eprintln()
	fmt.eprintf("touch: frame %d starts %d stalled %d windows %d touched %d win_cyc %d walk_ns %d res_ns %d chcr %d/%d", frame, starts, stalled, windows, touched, win_cycles, walk_ns, res_ns, chcr_reads[0], chcr_reads[1])
	for s in 0 ..< 2 {fmt.eprintf(" | set%d free_cyc %d free_ns %d save_ns %d nojoin %d", s, free_cyc[s], free_ns[s], save_ns[s], nojoin[s])}
	fmt.eprintln()
	for k in Touch {fmt.eprintf("  %v %d/%d/%d", k, count[k], first[0][k], first[1][k])}
	fmt.eprintln()
	r := cpu.touch_raise
	fmt.eprintf("raise: finish masked %d irq %d | signal masked %d irq %d\n", r[0][0], r[0][1], r[1][0], r[1][1])
	for k in Touch {if count[k] != 0 {hist_print(fmt.tprintf("ra_%v", k), &kind_ra[k])}}
}
