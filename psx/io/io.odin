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
	// The cycle the last vblank was due at, and the lines it lasts.
	at:      u64,
	blank:   u64,
	// Video clocks per dot (GP1(08)'s width), for counter 0's dot clock.
	dot:     u64,
}

// The video clocks of a line, and of them the ones outside the default
// display range, the hblank.
@(private)
LINE_CLOCKS := [2]u64{3413, 3406}
@(private)
HBLANK_CLOCKS :: 3413 - 2560

// NTSC until events_init, so a counter on hblank has a line before then.
video := Video{line = LINE_NTSC, blank = BLANK_NTSC, dot = 8}

@(private)
BLANK_NTSC :: 263 - 240
@(private)
BLANK_PAL :: 314 - 256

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
	timers_vblank()
	video.at = event_due
	video.blank = pal ? BLANK_PAL : BLANK_NTSC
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
			timer_latch(n, at)
			t.value = timer_value_at(n, at)
			t.base, t.phase, t.step, t.latched = at, 0, timer_rate(n), 0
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
	VBlank_End,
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
		timer_rebase(n, cpu.state.cycles)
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
	video = Video{line = LINE_NTSC, elapsed = video.elapsed, at = cpu.state.cycles, blank = BLANK_NTSC, dot = 8}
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
	mode:    u32,
	target:  u32,
	// Counter value at `base` cycles plus phase / step.den of a cycle, and
	// cycles per tick. A tick of the hblank clock is a line, a fraction of
	// cycles: its ticks fall between cycles, and phase keeps where.
	value:   u32,
	base:    u64,
	phase:   u64,
	step:    Period,
	// Ticks from base that the reached flags (mode bits 11 and 12) cover.
	latched: u64,
	// Held by its synchronization mode.
	paused:  bool,
	// One-shot mode has had its interrupt.
	fired:   bool,
}

@(private)
timers: [3]Timer

@(private)
timer_rate :: proc(n: int) -> Period {
	src := (timers[n].mode >> 8) & 3
	switch n {
	case 0:
		if src & 1 != 0 {
			return {video.line.num * max(video.dot, 1), video.line.den * LINE_CLOCKS[int(video.line == LINE_PAL)]}
		}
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

// The video mode's dots are `clocks` video clocks each.
video_dots :: proc(clocks: u64) {
	if video.dot == clocks {return}
	now := cpu.state.cycles
	timer_rebase(0, now)
	video.dot = clocks
	timers[0].step = timer_rate(0)
	timer_reschedule(0, now)
}

// Count counter n from `at` on: its value, flags and part tick up to then
// are kept, but the part tick is lost.
@(private)
timer_rebase :: proc(n: int, at: u64) {
	t := &timers[n]
	timer_latch(n, at)
	t.value = timer_value_at(n, at)
	t.base, t.phase, t.latched = at, 0, 0
}

// Set the reached flags for the values the counter showed up to cycle `at`.
@(private)
timer_latch :: proc(n: int, at: u64) {
	t := &timers[n]
	if timer_line_mode(n) != 0 {
		if t.target != 0 && timer_line_peak(n) >= u64(t.target) {t.mode |= 0x800}
		return
	}
	ticks := timer_ticks_at(n, at)
	if ticks <= t.latched {return}
	period := timer_period(n)
	reached :: proc(t: ^Timer, v, ticks, period: u64) -> bool {
		from := timer_shows(t, t.latched, period)
		return ticks - t.latched >= timer_ticks_to(from, v, period)
	}
	if t.target != 0 && reached(t, u64(t.target), ticks, period) {t.mode |= 0x800}
	if (period == 0x10000 || t.value > t.target) && reached(t, 0xffff, ticks, period) {t.mode |= 0x1000}
	t.latched = ticks
}

// The value `ticks` ticks after base. A counter written past its target runs
// through 0xffff once before the target counts.
@(private)
timer_shows :: proc(t: ^Timer, ticks, period: u64) -> u64 {
	v := u64(t.value) + ticks
	if u64(t.value) >= period {
		if v < 0x10000 {return v}
		v -= 0x10000
	}
	return v % period
}

@(private)
timer_period :: proc(n: int) -> u64 {
	return u64(timers[n].target) + 1 if timer_resets_at_target(n) else 0x10000
}

// ---- counter 0 against the lines, counter 1 against the fields

// Counter 0's synchronization mode when it resets every line: 1, or 2 when
// it runs in the hblank only; else 0.
@(private)
timer_line_mode :: proc(n: int) -> u32 {
	if n != 0 || timers[0].mode & 1 == 0 {return 0}
	m := timers[0].mode >> 1 & 3
	return m if m == 1 || m == 2 else 0
}

// Units (1 / line.den cycles) from the start of the line at cycle `at`, whose
// first part is its hblank, and the hblank's length.
@(private)
line_units :: proc(at: u64) -> (into, blank: u128) {
	line := u128(video.line.num) * u128(clock_mul)
	since := u128(at - min(video.at, at)) * u128(video.line.den)
	return since % line, line * HBLANK_CLOCKS / 3413
}

// Counter 0's value in a mode timer_line_mode gives.
@(private)
timer_line_value :: proc(at: u64) -> u32 {
	t := &timers[0]
	into, blank := line_units(at)
	if timer_line_mode(0) == 2 {into = min(into, blank)}
	ticks := u64(into * u128(t.step.den) / (u128(t.step.num) * u128(clock_mul) * u128(video.line.den)))
	return u32(ticks % timer_period(0))
}

// The highest value such a line shows.
@(private)
timer_line_peak :: proc(n: int) -> u64 {
	t := &timers[n]
	line := u128(video.line.num) * u128(clock_mul)
	if timer_line_mode(n) == 2 {line = line * HBLANK_CLOCKS / 3413}
	return u64(line * u128(t.step.den) / (u128(t.step.num) * u128(clock_mul) * u128(video.line.den)))
}

// Whether the field is in its vblank at cycle `at`.
@(private)
in_vblank :: proc(at: u64) -> bool {
	return at < video_blank_end()
}

// The line the beam is on, from the end of the vblank, and whether it is in
// the vblank.
beam :: proc() -> (line: u64, blank: bool) {
	at := cpu.state.cycles - min(video.at, cpu.state.cycles)
	n := u64(u128(at) * u128(video.line.den) / u128(video.line.num * clock_mul))
	return n - video.blank if n >= video.blank else 0, n < video.blank
}

@(private)
video_blank_end :: proc() -> u64 {
	return video.at + video.blank * clock_mul * video.line.num / video.line.den
}

// Counter n's state when its mode is written at cycle `at`.
@(private)
timer_sync_start :: proc(n: int, at: u64) {
	t := &timers[n]
	t.paused = false
	if t.mode & 1 == 0 {return}
	m := t.mode >> 1 & 3
	switch n {
	case 0:
		if m == 3 {
			// From the next hblank on.
			into, _ := line_units(at)
			line := u128(video.line.num) * u128(clock_mul)
			t.base = at + u64((line - into + u128(video.line.den) - 1) / u128(video.line.den))
		}
	case 1:
		switch m {
		case 0: t.paused = in_vblank(at)
		case 2: t.paused = !in_vblank(at)
		case 3: t.paused = true
		}
		if m == 0 || m == 2 {
			end := video_blank_end()
			if at < end {
				events[.VBlank_End] = end
				cpu.next_event = min(cpu.next_event, end)
			}
		}
	case 2:
		t.paused = m == 0 || m == 3
	}
}

// Hold or let go counter 1 at cycle `at`, from 0 when reset.
@(private)
timer1_gate :: proc(when_: u64, paused, reset: bool) {
	at := max(when_, timers[1].base)
	timer_rebase(1, at)
	t := &timers[1]
	t.paused = paused
	if reset {t.value = 0}
	timer_reschedule(1, at)
}

@(private)
timers_vblank :: proc() {
	t := &timers[1]
	if t.mode & 1 == 0 {return}
	end := event_due + (video.blank * clock_mul * video.line.num) / video.line.den
	switch t.mode >> 1 & 3 {
	case 0:
		timer1_gate(event_due, true, false)
		events[.VBlank_End] = end
	case 1:
		timer1_gate(event_due, false, true)
	case 2:
		timer1_gate(event_due, false, true)
		events[.VBlank_End] = end
	case 3:
		if t.paused {timer1_gate(event_due, false, false)}
	}
}

vblank_end_event :: proc() {
	t := &timers[1]
	if t.mode & 1 == 0 {return}
	switch t.mode >> 1 & 3 {
	case 0: timer1_gate(event_due, false, false)
	case 2: timer1_gate(event_due, true, false)
	}
}

@(private)
timer_value :: proc(n: int) -> u32 {
	return timer_value_at(n, cpu.state.cycles)
}

// Whole ticks of counter n from its base to cycle `at`.
@(private)
timer_ticks_at :: proc(n: int, at: u64) -> u64 {
	t := &timers[n]
	if t.paused || at < t.base {
		return 0
	}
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
	if timer_line_mode(n) != 0 {
		return timer_line_value(at)
	}
	return u32(timer_shows(&timers[n], timer_ticks_at(n, at), timer_period(n)))
}

// Schedule counter n's next fire from cycle `now`.
@(private)
timer_reschedule :: proc(n: int, now: u64) {
	t := &timers[n]
	e := Event(int(Event.Timer0) + n)
	unschedule(e)
	if t.mode & 0x30 == 0 || t.paused || t.fired && t.mode & 0x40 == 0 {
		return
	}
	if timer_line_mode(n) != 0 {
		// Once a line, where the line shows the target.
		if t.mode & 0x10 == 0 || t.target == 0 || timer_line_peak(n) < u64(t.target) {
			return
		}
		into, _ := line_units(now)
		at := u128(t.target) * u128(t.step.num) * u128(clock_mul) * u128(video.line.den) / u128(t.step.den) + 1
		if at <= into {at += u128(video.line.num) * u128(clock_mul)}
		events[e] = now + u64((at - into) / u128(video.line.den)) + 1
		cpu.next_event = min(cpu.next_event, events[e])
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
	period := timer_period(n)
	ticks := max(u64)
	if t.mode & 0x10 != 0 && t.target != 0 {
		ticks = timer_ticks_to(cur, u64(t.target), period)
	}
	past := cur >= period
	if t.mode & 0x20 != 0 && (period == 0x10000 || past && cur != 0xffff) {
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
// shows it now. Past its period, it wraps at 0x10000 first.
@(private)
timer_ticks_to :: proc(cur, v, period: u64) -> u64 {
	if cur >= period {return v - cur if v > cur else 0x10000 - cur + v}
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
	timer_latch(n, event_due)
	if timer_line_mode(n) == 0 {
		// The base moves up whole ticks, onto the tick boundary itself, which
		// for the hblank clock falls between cycles: a base at event_due would
		// gain that fraction at every fire.
		ticks := timer_ticks_at(n, event_due)
		value := timer_value_at(n, event_due)
		units := timer_tick_units(n, ticks)
		t.value = value
		t.base += u64(units / u128(t.step.den))
		t.phase = u64(units % u128(t.step.den))
		t.latched = 0
	}
	if .Timer in core.trace.active {
		core.tracef(.Timer, "timer%d fire mode=%x target=%x", n, t.mode, t.target)
	}
	// Toggle mode turns bit 10 over at each hit and interrupts when it goes
	// to 0; pulse mode always does.
	raise := true
	if t.mode & 0x80 != 0 {
		t.mode ~= 0x400
		raise = t.mode & 0x400 == 0
	}
	t.fired = true
	if raise {irq_raise(Irq(u32(Irq.Timer0) + u32(n)))}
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
		timer_latch(n, cpu.state.cycles)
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
		timer_rebase(n, cpu.state.cycles)
		t.value = v & 0xffff
	case 4:
		t.mode = (v & 0x3ff) | 0x400
		t.value = 0
		t.base, t.phase, t.latched = cpu.state.cycles, 0, 0
		t.step = timer_rate(n)
		t.fired = false
		timer_sync_start(n, cpu.state.cycles)
	case 8:
		// From here on: the count so far went by the old target.
		if timer_line_mode(n) == 0 {timer_retarget(n)}
		t.target = v & 0xffff
	}
	timer_reschedule(n, cpu.state.cycles)
}

// Move counter n's base to its last tick boundary, keeping the part tick, for
// a change of target.
@(private)
timer_retarget :: proc(n: int) {
	t := &timers[n]
	now := cpu.state.cycles
	if t.paused || now < t.base {return}
	timer_latch(n, now)
	ticks := timer_ticks_at(n, now)
	value := timer_value_at(n, now)
	units := timer_tick_units(n, ticks)
	t.value = value
	t.base += u64(units / u128(t.step.den))
	t.phase = u64(units % u128(t.step.den))
	t.latched = 0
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
	flag := (d & 0x8000) != 0 || ((d & 0x800000) != 0 && (d & 0x7f000000) != 0)
	dma.dicr = (d & 0x7fffffff) | (flag ? 0x80000000 : 0)
	if flag && prev == 0 {
		// Shortly after, so that the program is past the store that started
		// the transfer.
		schedule(.Dma, 64)
	}
}

// A linked list ended at an address outside RAM: DICR's error bit.
dma_error :: proc() {
	dma.dicr |= 0x8000
	dma_update_master()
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
			c.madr = v & 0xfffffc
		case 4:
			c.bcr = v
		case 8:
			// Only an ordering table's start, trigger and one more bit can be
			// written, and it always steps backwards.
			c.chcr = v & 0x51000000 | 2 if n == 6 else v & 0x71770703
			dma_start(n)
		}
		return
	}
	switch off {
	case 0x70:
		// Turning a channel on starts the transfer its CHCR waits with.
		was := dma.dpcr
		dma.dpcr = v
		for n in u32(0) ..< 7 {
			if v &~ was & (8 << (n * 4)) != 0 {dma_start(n)}
		}
	case 0x74:
		// Bits 24-30 acknowledge by writing 1.
		dma.dicr = (dma.dicr & 0xff000000 & ~(v & 0x7f000000)) | (v & 0x00ff803f)
		dma_update_master()
	}
}

// Run channel n if it is on and asked to. The ordering table's has no device
// to request it, so it waits for its trigger bit.
@(private)
dma_start :: proc(n: u32) {
	c := dma.ch[n].chcr
	if dma.dpcr & (8 << (n * 4)) == 0 || c & 0x01000000 == 0 || n == 6 && c & 0x10000000 == 0 {return}
	dma_run(n)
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
	c := &dma.ch[n]
	c.chcr &= ~u32(0x11000000)
	if c.chcr >> 9 & 3 == 1 {
		// In blocks, the registers count along: the address ends past the
		// data and no blocks are left.
		words := (c.bcr & 0xffff) * (c.bcr >> 16) * 4
		c.madr = (c.madr - words if c.chcr & 2 != 0 else c.madr + words) & 0xffffff
		c.bcr &= 0xffff
	}
	if dma.dicr & (1 << (16 + n)) != 0 {
		dma.dicr |= 1 << (24 + n)
	}
	dma_update_master()
}

dma_event :: proc() {
	irq_raise(.Dma)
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
