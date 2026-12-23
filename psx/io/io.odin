// Event scheduler, interrupt controller, root counters and the DMA
// controller. The register dispatch is in io_bus.odin.
package psx_io

import "core:fmt"
import "core:mem"
import "core:strconv"

import "ps:core"
import cpu "../cpu"

// Handler in package bios, set by package psx at init.
deliver_irq: proc()

// True between checkpoint_save and checkpoint_restore: run_events holds every
// event back.
events_frozen: bool

// True in a forked preload child (preload.odin).
preload_child: bool

// ---------------------------------------------------------------- timing

CPU_HZ :: 33_868_800

// A length in CPU cycles, num / den: whole for most, a fraction for a
// scanline.
Period :: struct {
	num, den: u64,
}

// A scanline. The GPU's video clock is 53.693182 MHz (15 × 315/88 MHz) on
// NTSC and 53.203425 MHz on PAL, and a line is 3413 or 3406 of its cycles
// (psx-spx): NTSC 3413 × CPU_HZ × 88 / (15 × 315_000_000) and PAL
// 3406 × CPU_HZ / 53_203_425 cycles, exactly.
LINE_NTSC :: Period{33_638_528, 15_625}
LINE_PAL :: Period{1_538_095_104, 709_379}

// A progressive field is 263 lines on NTSC and 314 on PAL, a vblank every
// 566203.7 cycles (59.817 Hz) or 680823.5 (49.747 Hz). Interlaced fields
// alternate 263 and 262 lines (NTSC) or 313 and 312 (PAL), 59.931 Hz or
// 49.986 Hz on average.
// The shortest NTSC progressive field in whole cycles.
NTSC_FIELD_CYCLES :: LINE_NTSC.num * 263 / LINE_NTSC.den

// The video timing the vblanks run on.
Video :: struct {
	// The line of the mode set (GP1(08) bit 3, PAL), timer 1's hblank.
	line:    Period,
	// Fields are whole cycles: the fraction of a cycle left over, in
	// 1 / line.den cycles, goes to the next one, so vblanks keep the exact
	// rate with no drift.
	rem:     u64,
	// The field running now, in cycles, and the one that ended at the last
	// vblank.
	field:   u64,
	last:    u64,
	// Cycles of every field ended so far: the console time of the last
	// vblank, which the host paces on.
	elapsed: u64,
}

// NTSC until events_init, so a counter on hblank has a line before then.
video := Video{line = LINE_NTSC}

// The length of the next field in cycles, from the line and the field's
// line count.
@(private)
video_field :: proc(pal, interlace, odd: bool) -> u64 {
	lines: u64 = pal ? 314 : 263
	if interlace {
		// The odd field is the short one.
		lines = (pal ? 313 : 263) - (odd ? 1 : 0)
	}
	units := video.rem + lines * video.line.num
	video.rem = units % video.line.den
	return units / video.line.den
}

// A mode's average field rate in Hz: progressive fields are all one length,
// interlaced ones alternate a line apart.
field_hz :: proc(pal, interlace: bool) -> f64 {
	line := pal ? LINE_PAL : LINE_NTSC
	lines: f64 = pal ? 314 : 263
	if interlace {
		lines = pal ? 312.5 : 262.5
	}
	return f64(CPU_HZ) * f64(line.den) / (lines * f64(line.num))
}

// Display refreshes per field, up to shows_max, when a display at
// display_hz can clock the mode's fields: the sound queue absorbs the two
// clocks' difference (core.audio_rate_fits). 0 when no count fits: PAL
// progressive at 50 Hz is 0.5% off, past what the queue follows.
vsync_shows :: proc(display_hz: f64, pal, interlace: bool, shows_max: int) -> int {
	field := field_hz(pal, interlace)
	for n in 1 ..= shows_max {
		if core.audio_rate_fits(display_hz / (f64(n) * field)) {
			return n
		}
	}
	return 0
}

// At a vblank: count the field that ended and return the next one's length
// in cycles, from the video mode GP1(08) holds now: pal (bit 3), interlace
// (bit 5) and whether the next field is odd. A switch between NTSC and PAL
// takes effect here, and restarts a counter clocked by hblank on the new
// line from the count it shows: the part line it was into is lost, up to
// one line per switch.
video_vblank :: proc(pal, interlace, odd: bool) -> u64 {
	video.elapsed += video.field
	video.last = video.field
	line := pal ? LINE_PAL : LINE_NTSC
	if line != video.line {
		// The remainder is in the old line's units.
		video.rem = video.rem * line.den / video.line.den
		video.line = line
		for n in 0 ..< len(timers) {
			t := &timers[n]
			if t.step == timer_rate(n) {
				continue
			}
			// Not before base: a write after the vblank was due, before
			// run_events reached it.
			at := max(event_due, t.base)
			t.value = timer_value_at(n, at)
			t.base, t.phase, t.step = at, 0, timer_rate(n)
			timer_reschedule(n, at)
		}
	}
	video.field = video_field(pal, interlace, odd)
	return video.field
}

// Console cycles in nanoseconds.
cycles_ns :: proc(cycles: u64) -> u64 {
	return u64(u128(cycles) * 1_000_000_000 / CPU_HZ)
}

Event :: enum {
	VBlank,
	Cdrom,
	Cdrom_Read,
	Dma,
	Spu,
	Sio,
	Timer0,
	Timer1,
	Timer2,
}

EVENT_OFF :: max(u64)

// CPU overclock: hardware delays and timer ticks last this many times their
// cycles, so the CPU runs that much more code per vblank while sound, disc
// and timers keep their real-time rates. 1 is the console's own speed;
// CLOCK=n sets another (testing only).
clock_mul: u64 = 1

// Change clock_mul mid-run (autoplay's `clock`): the timers count on from
// their value now at the new rate. Events already scheduled keep their due
// cycle; periodic ones take the new rate from their next period.
clock_set :: proc(mul: u64) {
	for n in 0 ..< len(timers) {
		timers[n].value = timer_value(n)
		timers[n].base, timers[n].phase = cpu.state.cycles, 0
	}
	clock_mul = mul
	for n in 0 ..< len(timers) {
		timer_reschedule(n, cpu.state.cycles)
	}
}

events: [Event]u64

// The cycle the event being handled was due at (run_events).
@(private)
event_due: u64

schedule :: proc(e: Event, delay: u64) {
	events[e] = cpu.state.cycles + delay * clock_mul
	cpu.next_event = min(cpu.next_event, events[e])
}

// Schedule the event being handled again `period` cycles after it was due,
// not after it ran: recompiled code reaches run_events some way past the
// due cycle, and counting from there loses that much every period. A
// period already over runs again in the same run_events.
schedule_period :: proc(e: Event, period: u64) {
	events[e] = event_due + period * clock_mul
	cpu.next_event = min(cpu.next_event, events[e])
}

unschedule :: proc(e: Event) {
	events[e] = EVENT_OFF
}

// What each event does, set by package psx.
event_handlers: [Event]proc()

// Called by recompiled code when cpu.state.cycles reaches next_event.
run_events :: proc() {
	pc := cpu.event_pc
	cpu.event_pc = 0
	if events_frozen {
		// Inside a frozen-time pass; checkpoint_restore reschedules.
		cpu.next_event = EVENT_OFF
		return
	}
	if cpu.mod_depth > 0 {
		// Inside a mod hook: handled once it returns (cpu.mod_call).
		cpu.mod_held = true
		cpu.next_event = EVENT_OFF
		return
	}
	for {
		due := false
		for e in Event {
			if events[e] <= cpu.state.cycles {
				if .Event in core.trace.active {
					core.tracef(.Event, "%v (due %d)", e, events[e])
				}
				event_due = events[e]
				events[e] = EVENT_OFF
				event_handlers[e]()
				due = true
			}
		}
		if !due {
			break
		}
	}
	cpu.next_event = EVENT_OFF
	for t in events {
		cpu.next_event = min(cpu.next_event, t)
	}
	when core.FLAT {
		// Before the interrupts due: they are the state's, delivered after.
		if core.snap_op != .None && state_hook != nil {state_hook(pc)}
	}
	irq_check()
}

// Set by package psx: a state is asked for (core.state_host_frame), at an
// events check of code that goes on at pc (0: not known).
state_hook: proc(pc: u32)

events_init :: proc() {
	for &t in events {
		t = EVENT_OFF
	}
	cpu.next_event = EVENT_OFF
	if v, ok := strconv.parse_u64(core.env("CLOCK")); ok && v >= 1 {
		clock_mul = v
	}
	// NTSC progressive until the game sets a mode. elapsed stays: the host
	// paces on it, and a restart must not move the vblanks it has due.
	video = Video{line = LINE_NTSC, elapsed = video.elapsed}
	video.field = video_field(false, false, false)
	schedule(.VBlank, video.field)
}

// ---------------------------------------------------------------- interrupts

Irq :: enum u32 {
	VBlank = 0,
	Gpu    = 1,
	Cdrom  = 2,
	Dma    = 3,
	Timer0 = 4,
	Timer1 = 5,
	Timer2 = 6,
	Sio0   = 7,
	Sio    = 8,
	Spu    = 9,
}

irq_regs: struct {
	stat: u32,
	mask: u32,
	// Nesting guard: hardware interrupts are not delivered while one runs.
	in_handler: bool,
}

irq_raise :: proc(i: Irq) {
	if .Irq in core.trace.active {
		core.tracef(.Irq, "raise %v stat=%x mask=%x sr=%x", i, irq_regs.stat, irq_regs.mask, cpu.cop0.sr)
	}
	irq_regs.stat |= 1 << u32(i)
	if cpu.next_event > cpu.state.cycles {
		// Delivered at the next event check so the raising device finishes
		// first.
		cpu.next_event = cpu.state.cycles
	}
}

// Take a pending interrupt, if the mask and the CPU allow one. None inside a
// frozen-time pass: one pending at its save (a present's vblank) would run the
// game's handler in the pass as soon as the drawing turns interrupts back on,
// as libgpu's send does, and whatever the handler draws would go into the
// pass's picture. The restore leaves it pending, for after the pass.
irq_check :: proc() {
	if events_frozen || irq_regs.stat & irq_regs.mask == 0 || irq_regs.in_handler {
		return
	}
	if cpu.cop0.sr & 0x401 != 0x401 {
		return
	}
	deliver_irq()
}

// --------------------------------------------------------------- root counters

Timer :: struct {
	mode:   u32,
	target: u32,
	// Counter value at `base` cycles plus phase / step.den of a cycle, and
	// cycles per tick. A tick of the hblank clock is a line, a fraction of
	// cycles: its ticks fall between cycles, and phase keeps where.
	value:  u32,
	base:   u64,
	phase:  u64,
	step:   Period,
}

@(private)
timers: [3]Timer

@(private)
timer_rate :: proc(n: int) -> Period {
	src := (timers[n].mode >> 8) & 3
	switch n {
	case 0:
		return {1, 1} // dot clock approximated by system clock
	case 1:
		if src & 1 != 0 {
			return video.line
		}
	case 2:
		if src >= 2 {
			return {8, 1}
		}
	}
	return {1, 1}
}

@(private)
timer_value :: proc(n: int) -> u32 {
	return timer_value_at(n, cpu.state.cycles)
}

// Whole ticks of counter n from its base to cycle `at`.
@(private)
timer_ticks_at :: proc(n: int, at: u64) -> u64 {
	t := &timers[n]
	units := u128(at - t.base) * u128(t.step.den)
	if units < u128(t.phase) {
		return 0
	}
	return u64((units - u128(t.phase)) / u128(t.step.num * clock_mul))
}

// The units (1 / step.den cycles) from counter n's base cycle to its
// tick k.
@(private)
timer_tick_units :: proc(n: int, k: u64) -> u128 {
	t := &timers[n]
	return u128(t.phase) + u128(k) * u128(t.step.num * clock_mul)
}

// The counter value at cycle `at`, not before base.
@(private)
timer_value_at :: proc(n: int, at: u64) -> u32 {
	t := &timers[n]
	ticks := timer_ticks_at(n, at)
	v := u64(t.value) + ticks
	if timer_resets_at_target(n) {
		v %= u64(t.target) + 1
	} else {
		v &= 0xffff
	}
	return u32(v)
}

// Schedule counter n's next fire from cycle `now`.
@(private)
timer_reschedule :: proc(n: int, now: u64) {
	t := &timers[n]
	e := Event(int(Event.Timer0) + n)
	unschedule(e)
	if t.mode & 0x30 == 0 {
		return
	}
	// Due on a tick boundary counted from base: the part of a tick already
	// run since the last boundary counts, or a /8 counter would lose it at
	// every reschedule.
	cur := u64(timer_value_at(n, now))
	// The counter shows target for a tick, then goes on to 0 (reset at
	// target: a period of target+1) or counts on through 0xffff. Each IRQ
	// is due when the counter shows its value; reset at a target below
	// 0xffff, the counter never shows 0xffff and overflow never comes.
	period := u64(0x10000)
	if timer_resets_at_target(n) {
		period = u64(t.target) + 1
	}
	ticks := max(u64)
	if t.mode & 0x10 != 0 && t.target != 0 {
		ticks = timer_ticks_to(cur, u64(t.target), period)
	}
	if t.mode & 0x20 != 0 && period == 0x10000 {
		ticks = min(ticks, timer_ticks_to(cur, 0xffff, period))
	}
	if ticks == max(u64) {
		return
	}
	// The first whole cycle at or past that tick.
	units := timer_tick_units(n, timer_ticks_at(n, now) + ticks)
	den := u128(t.step.den)
	events[e] = t.base + u64((units + den - 1) / den)
	cpu.next_event = min(cpu.next_event, events[e])
}

// Ticks until a counter at `cur` next shows `v`, a whole period when it
// shows it now.
@(private)
timer_ticks_to :: proc(cur, v, period: u64) -> u64 {
	return v - cur if cur < v else period - cur + v
}

@(private)
timer_resets_at_target :: proc(n: int) -> bool {
	return timers[n].mode & 0x08 != 0 && timers[n].target != 0
}

@(private)
timer_fire :: proc(n: int) {
	// From the cycle the target or overflow was due, not the one
	// run_events reached it at: counting from there would put the counter
	// behind by that lateness at every fire, more the more often code runs
	// long between event checks.
	t := &timers[n]
	t.value = timer_value_at(n, event_due)
	// On the tick boundary itself, which for the hblank clock falls between
	// cycles: a base at event_due would gain that fraction at every fire.
	units := timer_tick_units(n, timer_ticks_at(n, event_due))
	t.base += u64(units / u128(t.step.den))
	t.phase = u64(units % u128(t.step.den))
	if t.target != 0 && t.value == t.target {
		t.mode |= 0x800
	}
	if t.value == 0xffff {
		t.mode |= 0x1000
	}
	if .Timer in core.trace.active {
		core.tracef(.Timer, "timer%d fire mode=%x target=%x", n, t.mode, t.target)
	}
	irq_raise(Irq(u32(Irq.Timer0) + u32(n)))
	// From the due cycle too: a fire already over runs in the same
	// run_events, so a long run between checks misses none.
	timer_reschedule(n, event_due)
}

timer0_event :: proc() {timer_fire(0)}
timer1_event :: proc() {timer_fire(1)}
timer2_event :: proc() {timer_fire(2)}

timers_init :: proc() {
	for &t in timers {
		t = {step = {1, 1}}
	}
}

timer_read :: proc(n: int, reg: u32) -> u32 {
	switch reg {
	case 0:
		return timer_value(n)
	case 4:
		m := timers[n].mode
		timers[n].mode &= ~u32(0x1800)
		return m
	case 8:
		return timers[n].target
	}
	return 0
}

timer_write :: proc(n: int, reg, v: u32) {
	t := &timers[n]
	if .Timer in core.trace.active {
		core.tracef(.Timer, "timer%d write reg%d <- %x", n, reg, v)
	}
	switch reg {
	case 0:
		t.value = v & 0xffff
		t.base, t.phase = cpu.state.cycles, 0
	case 4:
		t.mode = (v & 0x3ff) | 0x400
		t.value = 0
		t.base, t.phase = cpu.state.cycles, 0
		t.step = timer_rate(n)
	case 8:
		t.target = v & 0xffff
	}
	timer_reschedule(n, cpu.state.cycles)
}

// ---------------------------------------------------------------- DMA

Dma_Channel :: struct {
	madr, bcr, chcr: u32,
}

// Each channel's transfer, set by package psx: false when it completes
// later (dma_finish).
dma_channels: [7]proc(c: ^Dma_Channel) -> bool

dma: struct {
	ch:      [7]Dma_Channel,
	dpcr:    u32,
	dicr:    u32,
	// Channels whose completion interrupt is pending delivery.
	pending: u32,
}

dma_init :: proc() {
	dma.dpcr = 0x07654321
}

dma_read :: proc(off: u32) -> u32 {
	if off < 0x70 {
		c := &dma.ch[off >> 4]
		switch off & 0xf {
		case 0:
			return c.madr
		case 4:
			return c.bcr
		case 8:
			return c.chcr
		}
		return 0
	}
	switch off {
	case 0x70:
		return dma.dpcr
	case 0x74:
		return dma.dicr
	}
	return 0
}

@(private)
dma_update_master :: proc() {
	d := dma.dicr
	prev := d & 0x80000000
	flag := (d & 0x8000) != 0 || ((d & 0x800000) != 0 && ((d >> 24) & (d >> 16) & 0x7f) != 0)
	dma.dicr = (d & 0x7fffffff) | (flag ? 0x80000000 : 0)
	if flag && prev == 0 {
		irq_raise(.Dma)
	}
}

// Byte and halfword stores (libcd sets DICR enables with sb) update only
// their lanes. DICR flags read back as 0 so untouched lanes ack nothing.
dma_write_sized :: proc(off, v: u32, size: u32) {
	if size == 4 {
		dma_write(off, v)
		return
	}
	base := off & ~u32(3)
	shift := (off & 3) * 8
	lanes := (size == 2 ? u32(0xffff) : u32(0xff)) << shift
	cur := dma_read(base)
	if base == 0x74 {
		cur &= ~u32(0x7f000000)
	}
	dma_write(base, (cur & ~lanes) | ((v << shift) & lanes))
}

@(private)
dma_write :: proc(off, v: u32) {
	if off < 0x70 {
		n := off >> 4
		c := &dma.ch[n]
		switch off & 0xf {
		case 0:
			c.madr = v & 0xffffff
		case 4:
			c.bcr = v
		case 8:
			c.chcr = v
			if v & 0x01000000 != 0 && dma.dpcr & (8 << (n * 4)) != 0 {
				dma_run(n)
			}
		}
		return
	}
	switch off {
	case 0x70:
		dma.dpcr = v
	case 0x74:
		// Bits 24-30 acknowledge by writing 1.
		dma.dicr = (dma.dicr & 0x7f000000 & ~(v & 0x7f000000)) | (v & 0x00ff803f)
		dma_update_master()
	}
}

@(private)
dma_run :: proc(n: u32) {
	c := &dma.ch[n]
	if .Dma in core.trace.active {
		core.tracef(.Dma, "ch%d start madr=%x bcr=%x chcr=%x", n, c.madr, c.bcr, c.chcr)
	}
	h := dma_channels[n]
	if h == nil {
		fmt.eprintfln("dma: channel %d not emulated", n)
	} else if !h(c) {
		// Completes later (MDEC output: once enough is produced).
		return
	}
	dma_finish(n)
}

// Complete channel n: clear its busy bit and raise its interrupt shortly after.
dma_finish :: proc(n: u32) {
	if .Dma in core.trace.active {
		core.tracef(.Dma, "ch%d finish", n)
	}
	dma.ch[n].chcr &= ~u32(0x11000000)
	dma.pending |= 1 << n
	schedule(.Dma, 64)
}

dma_event :: proc() {
	p := dma.pending
	dma.pending = 0
	for n in u32(0) ..< 7 {
		if p & (1 << n) != 0 && dma.dicr & (1 << (16 + n)) != 0 {
			dma.dicr |= 1 << (24 + n)
		}
	}
	dma_update_master()
}

dma_words :: proc(c: ^Dma_Channel) -> u32 {
	if (c.chcr >> 9) & 3 == 0 {
		n := c.bcr & 0xffff
		return n == 0 ? 0x10000 : n
	}
	return (c.bcr & 0xffff) * (c.bcr >> 16)
}

// The part of a PS1 state (psx/state.odin) kept here. The host paces on
// video.elapsed, so a load leaves its count.
state_stream :: proc(s: ^core.State_Stream) {
	core.stream_struct(s, &video, mem.ptr_to_bytes(&video.elapsed))
	core.stream_plain(s, &events)
	core.stream_plain(s, &irq_regs)
	core.stream_plain(s, &timers)
	core.stream_plain(s, &dma)
	core.stream_plain(s, &clock_mul)
	if !s.load {return}
	cpu.next_event = EVENT_OFF
	for t in events {cpu.next_event = min(cpu.next_event, t)}
}
