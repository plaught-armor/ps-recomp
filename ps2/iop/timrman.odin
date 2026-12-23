// timrman as IOP modules import it (PS_IRX=1): the IOP's six hardware
// timers, allocated, given a compare handler, set up, started and stopped.
// A timer counting the system clock is timed against r3000's cycle count,
// the clock USec2SysClock converts to, divided by its prescale; its compare
// handler runs from iop_tick at each compare due (tim_intr_run), on the
// handler coroutine (th_intr), as retail runs it in the timer's interrupt.
// The handler's v0 is the next compare, counted from this one, as the
// timer's counter restarts at each compare; 0 stops the timer. A timer
// counting horizontal lines is timed at the video mode's line rate (tim_hline).
// A timer set to count pixels, or gated, is set up and started as on retail
// and never fires, with a compat row.
//
// A module may instead drive a timer's registers itself: SetTimerMode,
// SetTimerCompare and GetTimerStatus write and read them, and intrman's
// RegisterIntrHandler puts a handler on the timer's interrupt line
// (GetHardTimerIntrCode). That handler runs at each compare once its line is
// enabled (EnableIntr), on the same path as a compare handler; as retail's
// dispatcher does, its v0 of 0 disables the line again, and anything else
// leaves it enabled. intrman's other lines have handlers kept but never run:
// no other device interrupts here.
//
// thbase's alarms (SetAlarm) run on the same path. Retail's thbase keeps
// them on a hardware timer of its own, which no module sees allocated; here
// each is due at an IOP cycle and its handler runs from tim_intr_run, after
// the timers' compares, on the handler coroutine. The handler's v0 is the
// next alarm, counted from this one, no sooner than ALARM_MIN; 0 ends it.
package ps2_iop

import "core:fmt"
import "ps:core"
import cpu "../cpu"
import r3000 "ps:psx/cpu"

KE_NO_TIMER :: -150
KE_ILLEGAL_TIMERID :: -151
KE_ILLEGAL_SOURCE :: -152
KE_ILLEGAL_PRESCALE :: -153
KE_TIMER_BUSY :: -154
KE_TIMER_NOT_SETUP :: -155
KE_TIMER_NOT_INUSE :: -156
KE_ILLEGAL_MODE :: -405
KE_ILLEGAL_INTRCODE :: -101

TIMR_N :: 6
// Sources, as AllocHardTimer and SetupHardTimer take them.
TIMR_SYSCLOCK :: 1
TIMR_PIXEL :: 2
TIMR_HLINE :: 4
TIMR_HOLD :: 8
// Mode bits: compare and overflow interrupts, which a running mode with
// either enables.
TIMR_CMP :: 0x58 // interrupt on compare, the counter restarting, repeated
TIMR_RESET :: 0x08 // the counter restarts at its compare
TIMR_INTR :: 0x30
TIMR_INTR_CMP :: 0x10 // interrupt on compare
TIMR_REPEAT :: 0x40 // interrupt at every compare, not only the first
TIMR_EXT :: 0x100 // count the timer's other source: pixels or lines
// Status bits the mode register reads back, cleared by the read.
TIMR_FLAG_CMP :: 0x800
// IOP cycles a horizontal line, cut to a whole cycle: NTSC has 525 lines a
// frame of 1001/30000 seconds, PAL 625 one of 1/25.
TIMR_HLINE_CYCLES :: IOP_CLOCK * 1001 / (30000 * 525) // 2342
TIMR_HLINE_CYCLES_PAL :: IOP_CLOCK / (25 * 625) // 2359
// The most compare handlers one tick runs: a timer far behind its compares
// (the EE stalled, a load ran) skips the rest.
TIMR_INTR_MAX :: 16
// The most alarms set at once. Retail takes each from its heap, so only
// running out of it refuses one; no disc seen sets more than a few.
ALARM_N :: 32
// The soonest an alarm comes, in IOP cycles: retail's 100 microseconds
// (USec2SysClock(100)), which a shorter SetAlarm or handler v0 is raised to.
ALARM_MIN :: 100 * IOP_CLOCK / 1_000_000

// A timer as the hardware has it: its registers' base, the sources it
// counts, its width, the most its prescaler divides by.
@(private = "file")
Timr_Hw :: struct {
	base:     u32,
	sources:  u8,
	bits:     u8,
	prescale: u16,
}

@(private = "file")
TIMR_HW := [TIMR_N]Timr_Hw {
	{0xbf801100, TIMR_SYSCLOCK | TIMR_PIXEL | TIMR_HOLD, 16, 1},
	{0xbf801110, TIMR_SYSCLOCK | TIMR_HLINE | TIMR_HOLD, 16, 1},
	{0xbf801120, TIMR_SYSCLOCK, 16, 8},
	{0xbf801480, TIMR_SYSCLOCK | TIMR_HLINE, 32, 1},
	{0xbf801490, TIMR_SYSCLOCK, 32, 256},
	{0xbf8014a0, TIMR_SYSCLOCK, 32, 256},
}

// Each timer's interrupt line on the IOP's INTC.
@(private = "file")
TIMR_INTR_CODE := [TIMR_N]u32{4, 5, 6, 14, 15, 16}

// The order AllocHardTimer searches the timers in.
@(private = "file")
TIMR_ORDER := [TIMR_N]u32{2, 5, 4, 3, 0, 1}

Iop_Timer :: struct {
	use:     u8, // the allocations holding it
	cmp:     u16, // TIMR_CMP when a compare handler is set, else 0
	mode:    u32, // the running mode, 0 stopped
	setup:   u32, // SetupHardTimer's mode bits, 0 none
	compare: u32,
	handler: u32, // IOP addresses; handler 0 is none
	arg:     u32,
	scale:   u32, // IOP cycles per count: the prescale, 0 a source not timed
	due:     u64, // the IOP cycle of the next compare, while armed
	start:   u64, // the IOP cycle its counter was last 0, while running
	count:   u32, // its counter when it stopped
	flags:   u16, // status bits set since GetTimerStatus last read them
	spent:   bool, // its mode interrupts once only, and has
}

// intrman's interrupt lines, as RegisterIntrHandler numbers them.
INTR_LINES :: 64

// A handler RegisterIntrHandler put on a line; handler 0 is none.
Iop_Intr :: struct {
	handler, arg: u32, // IOP addresses
}

// A thbase alarm: SetAlarm's handler and argument, due at an IOP cycle.
Iop_Alarm :: struct {
	handler, arg: u32, // IOP addresses
	due:          u64,
	seq:          u32, // orders alarms due together: the earlier set runs first
}

Iop_Timr :: struct {
	t:      [TIMR_N]Iop_Timer,
	armed:  u8, // the timers whose compare handler fires: bit by index
	alarms: [ALARM_N]Iop_Alarm,
	nalarm: u32, // alarms[:nalarm] are set
	seq:    u32, // the next alarm's seq
	lines:  [INTR_LINES]Iop_Intr,
	// The lines EnableIntr enabled, as retail's mask: DisableIntr, or a
	// handler's v0 of 0, disables one again.
	line_on: u64,
}

// Emulated state, snapshotted (sif_snap) and reset with the loader.
iop_timr: Iop_Timr

// Function fno of timrman, as stdio_fn.
timrman_fn :: proc(fno: u32) -> (v0: u32, ok: bool) {
	r := &r3000.state.r
	a0, a1, a2, a3 := r[4], r[5], r[6], r[7]
	switch fno {
	case 4: // AllocHardTimer(source, size, prescale): the timer's id
		if iop_sched.intr {return ke(KE_ILLEGAL_CONTEXT), true}
		for i in TIMR_ORDER {
			hw, t := TIMR_HW[i], &iop_timr.t[i]
			if t.use != 0 || u32(hw.sources) & a0 == 0 || u32(hw.bits) != a1 || u32(hw.prescale) < a2 {continue}
			// As retail: only marked in use, its registers and state as they were
			t.use = 1
			return tim_id(i), true
		}
		return ke(KE_NO_TIMER), true
	case 5: // ReferHardTimer(source, size, mode, mode mask): the id of a running timer of that kind, held once more
		if iop_sched.intr {return ke(KE_ILLEGAL_CONTEXT), true}
		for hw, i in TIMR_HW {
			t := &iop_timr.t[i]
			if t.use == 0 || t.mode == 0 || u32(hw.sources) & a0 == 0 || u32(hw.bits) != a1 || t.mode & a3 != a2 {continue}
			t.use += 1
			return tim_id(u32(i)), true
		}
		return ke(KE_NO_TIMER), true
	case 9: // SetTimerCounter(id, count): the counter goes on from count
		i, found := tim_reg(a0, fno)
		if !found {return 0, true}
		t := &iop_timr.t[i]
		v := a1 & 0xffff if TIMR_HW[i].bits == 16 else a1
		if t.mode == 0 || t.scale == 0 {
			t.count = v
			return KE_OK, true
		}
		// It was last 0 v counts ago; a start before the clock's own waits
		// at 0 instead.
		now := r3000.state.cycles
		t.start = now - min(now, u64(v) * u64(t.scale))
		t.due = t.start + tim_period(a0, t.compare)
		if t.due <= now {
			wrap := tim_wrap(i)
			t.due += ((now - t.due) / wrap + 1) * wrap
		}
		tim_arm()
		iop_wake_set()
		return KE_OK, true
	case 12: // GetTimerCompare(id): the compare register
		i, found := tim_reg(a0, fno)
		if !found {return 0, true}
		return iop_timr.t[i].compare, true
	case 17: // GetTimerMode(id): the mode it runs in, 0 stopped
		t := tim_find(a0)
		return t.mode & 0xffff if t != nil else 0, true
	case 6: // FreeHardTimer(id): as retail, the whole id must name a timer,
		// KE_NO_TIMER when none or it is not in use; only its use count drops,
		// the timer left running as it was
		if iop_sched.intr {return ke(KE_ILLEGAL_CONTEXT), true}
		t := tim_find(a0)
		if t == nil || a0 != tim_id((a0 >> 28) - 1) || t.use == 0 {return ke(KE_NO_TIMER), true}
		t.use -= 1
		return KE_OK, true
	case 7: // SetTimerMode(id, mode): the mode register written, which
		// restarts the counter at 0 and starts the timer whatever it did,
		// counting as the mode says
		i, found := tim_reg(a0, fno)
		if !found {return 0, true}
		t := &iop_timr.t[i]
		t.mode = 0x8000_0000 | a1 & 0xffff
		t.start, t.count, t.flags, t.spent = r3000.state.cycles, 0, 0, false
		t.scale = tim_scale(i, a1)
		t.due = t.start + tim_period(a0, t.compare)
		if t.scale == 0 {
			core.compat_unknown(.Iop_Timer, a1, sub = 7, pc = r[31])
			fmt.eprintfln("iop: timer %d set to mode %x, not timed here", i, a1)
		}
		tim_arm()
		iop_wake_set()
		return KE_OK, true
	case 8: // GetTimerStatus(id): the mode register read, which clears its
		// compare flag
		i, found := tim_reg(a0, fno)
		if !found {return 0, true}
		t := &iop_timr.t[i]
		v := t.mode & 0xffff | u32(t.flags)
		t.flags = 0
		return v, true
	case 11: // SetTimerCompare(id, compare): the compare register written
		i, found := tim_reg(a0, fno)
		if !found {return 0, true}
		t := &iop_timr.t[i]
		t.compare = a1 & 0xffff if TIMR_HW[i].bits == 16 else a1
		if t.mode != 0 && t.scale != 0 {
			// Due when the counter next meets it: from its last restart, or,
			// once past it, after the counter wraps at its width.
			now := r3000.state.cycles
			t.due = t.start + tim_period(a0, t.compare)
			wrap := tim_wrap(i)
			if t.due <= now {t.due += ((now - t.due) / wrap + 1) * wrap}
			tim_arm()
			iop_wake_set()
		}
		return KE_OK, true
	case 10: // GetTimerCounter(id): the counter's register, read as the id's base names it, no check
		i := (a0 >> 28) - 1
		if i >= TIMR_N {
			core.compat_unknown(.Iop_Call, core.compat_name("timrman"), fno, pc = r[31])
			return 0, true
		}
		return tim_count(i), true
	case 16: // GetHardTimerIntrCode(id): the interrupt line of the timer
		// whose registers the id names, as retail reads only those bits;
		// -1 for none
		for hw, i in TIMR_HW {
			if hw.base == a0 << 4 {return TIMR_INTR_CODE[i], true}
		}
		return 0xffff_ffff, true
	case 20: // SetTimerHandler(id, compare, handler, arg)
		t := tim_find(a0)
		if t == nil {return ke(KE_ILLEGAL_TIMERID), true}
		if t.mode != 0 {return ke(KE_TIMER_BUSY), true}
		t.compare, t.handler, t.arg = a1, a2, a3
		t.cmp = TIMR_CMP if a2 != 0 else 0
		return KE_OK, true
	case 22: // SetupHardTimer(id, source, mode, prescale)
		if iop_sched.intr {return ke(KE_ILLEGAL_CONTEXT), true}
		t := tim_find(a0)
		if t == nil {return ke(KE_ILLEGAL_TIMERID), true}
		if t.mode != 0 {return ke(KE_TIMER_BUSY), true}
		i := (a0 >> 28) - 1
		hw := TIMR_HW[i]
		t.setup, t.scale = 0, 0
		if a2 > 7 || a2 & 1 == 0 && a2 != 0 {return ke(KE_ILLEGAL_MODE), true}
		setup := 0x8000_0000 | a2
		switch a1 {
		case TIMR_PIXEL, TIMR_HLINE:
			if u32(hw.sources) & a1 == 0 {return ke(KE_ILLEGAL_SOURCE), true}
			setup |= 0x100
		case TIMR_SYSCLOCK:
			if u32(hw.prescale) < a3 {return ke(KE_ILLEGAL_PRESCALE), true}
			switch a3 {
			case 1:
			case 8: setup |= 0x200 if hw.bits == 16 else 0x2000
			case 16: setup |= 0x4000
			case 256: setup |= 0x6000
			case: return ke(KE_ILLEGAL_PRESCALE), true
			}
		case:
			return ke(KE_ILLEGAL_SOURCE), true
		}
		t.setup = setup
		t.scale = tim_scale(i, setup)
		if t.scale == 0 {
			core.compat_unknown(.Iop_Timer, a1, sub = a2, pc = r[31])
			fmt.eprintfln("iop: timer %d counts source %d in mode %d, not timed here", i, a1, a2)
		}
		return KE_OK, true
	case 23: // StartHardTimer(id)
		t := tim_find(a0)
		if t == nil {return ke(KE_ILLEGAL_TIMERID), true}
		if t.mode != 0 {return ke(KE_TIMER_BUSY), true}
		if t.setup == 0 {return ke(KE_TIMER_NOT_SETUP), true}
		t.mode = t.setup | u32(t.cmp)
		t.start, t.flags, t.spent = r3000.state.cycles, 0, false
		t.due = t.start + tim_period(a0, t.compare)
		tim_arm()
		iop_wake_set()
		return KE_OK, true
	case 24: // StopHardTimer(id)
		t := tim_find(a0)
		if t == nil {return ke(KE_ILLEGAL_TIMERID), true}
		if t.mode == 0 {return ke(KE_TIMER_NOT_INUSE), true}
		t.count = tim_count(u32(a0 >> 28) - 1)
		t.mode = 0
		tim_arm()
		return KE_OK, true
	}
	return 0, false
}

// Timer i's id: its number from 1 in the top 4 bits, its registers' base.
@(private = "file")
tim_id :: proc(i: u32) -> u32 {
	return (i + 1) << 28 | TIMR_HW[i].base >> 4
}

// The timer whose registers id `id` names, as retail's register calls
// reach them with no other check; for none, false and a compat row of
// timrman's call fno.
@(private = "file")
tim_reg :: proc(id, fno: u32) -> (i: u32, ok: bool) {
	for hw, j in TIMR_HW {
		if hw.base == id << 4 {return u32(j), true}
	}
	core.compat_unknown(.Iop_Call, core.compat_name("timrman"), fno, pc = r3000.state.r[31])
	return 0, false
}

// IOP cycles a count of timer i in mode register value `mode`: the line
// rate for a timer that counts lines, its prescale of the system clock
// otherwise; 0 for one gated or counting pixels, which is not timed here.
@(private = "file")
tim_scale :: proc(i, mode: u32) -> u32 {
	hw := TIMR_HW[i]
	if mode & 1 != 0 {return 0}
	if mode & TIMR_EXT != 0 && hw.sources & (TIMR_PIXEL | TIMR_HLINE) != 0 {
		return tim_hline() if hw.sources & TIMR_HLINE != 0 else 0
	}
	if hw.bits == 16 {return 8 if hw.prescale == 8 && mode & 0x200 != 0 else 1}
	switch mode >> 13 & 3 {
	case 1: return 8
	case 2: return 16
	case 3: return 256
	}
	return 1
}

// IOP cycles a line of the video mode.
@(private = "file")
tim_hline :: proc() -> u32 {
	return TIMR_HLINE_CYCLES_PAL if cpu.video.pal else TIMR_HLINE_CYCLES
}

// The video mode's line changed: a timer that counts lines goes on from its
// count at the new rate, to the same compare.
tim_line_changed :: proc() {
	now, line := r3000.state.cycles, u64(tim_hline())
	for &t, i in iop_timr.t {
		old := u64(t.scale)
		if old == 0 || tim_scale(u32(i), t.mode if t.mode != 0 else t.setup) != u32(line) || old == line {continue}
		t.scale = u32(line)
		if t.mode == 0 {continue}
		t.start = now - (now - t.start) / old * line
		if t.due > now {t.due = now + (t.due - now + old - 1) / old * line}
	}
	tim_arm()
}

// IOP cycles timer i's counter takes to wrap at its width.
@(private = "file")
tim_wrap :: proc(i: u32) -> u64 {
	return u64(1) << TIMR_HW[i].bits * u64(iop_timr.t[i].scale)
}

// The timer id `id` names by its top 4 bits, nil past the six. Retail reads
// nothing else of it.
@(private = "file")
tim_find :: proc(id: u32) -> ^Iop_Timer {
	i := (id >> 28) - 1
	return &iop_timr.t[i] if i < TIMR_N else nil
}

// The IOP cycles from a compare, or the start, to the next of timer `id`
// with compare value `compare`: a 16-bit timer's compare is its low 16 bits,
// and 0 comes round once the counter wraps.
@(private = "file")
tim_period :: proc(id, compare: u32) -> u64 {
	i := (id >> 28) - 1
	t := &iop_timr.t[i]
	c := u64(compare)
	if TIMR_HW[i].bits == 16 {c &= 0xffff}
	if c == 0 {c = 1 << TIMR_HW[i].bits}
	return c * u64(t.scale)
}

// Timer i's counter now: while it runs timed, its counts of `scale` cycles
// since its start, restarting at each compare when its mode says so, else
// wrapping at its width; stopped, or counting a source not timed here, the
// count it stopped at.
@(private = "file")
tim_count :: proc(i: u32) -> u32 {
	t := &iop_timr.t[i]
	if t.mode == 0 || t.scale == 0 {return t.count}
	n := (r3000.state.cycles - t.start) / u64(t.scale)
	wrap := u64(1) << TIMR_HW[i].bits
	if t.mode & TIMR_RESET != 0 {wrap = tim_period(tim_id(i), t.compare) / u64(t.scale)}
	return u32(n % wrap)
}

// Sets armed from the timers: running and timed, with a compare handler,
// or else interrupting on compare, not yet spent, into an enabled line with
// a handler.
@(private = "file")
tim_arm :: proc() {
	x := &iop_timr
	x.armed = 0
	for t, i in x.t {
		if t.mode & TIMR_INTR == 0 || t.scale == 0 {continue}
		line := TIMR_INTR_CODE[i]
		on := x.line_on & (1 << line) != 0 && x.lines[line].handler != 0
		if t.handler != 0 || t.mode & TIMR_INTR_CMP != 0 && !t.spent && on {x.armed |= 1 << u32(i)}
	}
}

// RegisterIntrHandler(line, mode, handler, arg), as retail: refused inside
// an interrupt, for a line intrman has no handler for, or for one that has
// a handler already. The mode, which registers retail's dispatcher saves,
// means nothing here.
intr_register :: proc(line, handler, arg: u32) -> u32 {
	if iop_sched.intr {return ke(KE_ILLEGAL_CONTEXT)}
	if !intr_line_ok(line) {return ke(KE_ILLEGAL_INTRCODE)}
	l := &iop_timr.lines[line]
	if l.handler != 0 {return ke(KE_FOUND_HANDLER)}
	l^ = {handler, arg}
	tim_arm()
	vbl_line_changed(line)
	iop_wake_set()
	return KE_OK
}

// ReleaseIntrHandler(line), as retail: the line's handler dropped.
intr_release :: proc(line: u32) -> u32 {
	if iop_sched.intr {return ke(KE_ILLEGAL_CONTEXT)}
	if !intr_line_ok(line) {return ke(KE_ILLEGAL_INTRCODE)}
	l := &iop_timr.lines[line]
	if l.handler == 0 {return ke(KE_NOTFOUND_HANDLER)}
	l^ = {}
	tim_arm()
	return KE_OK
}

// EnableIntr or DisableIntr of a line: what its timer's handler waits on.
intr_enable :: proc(line: u32, on: bool) {
	if line >= INTR_LINES {return}
	if on {iop_timr.line_on |= 1 << line} else {iop_timr.line_on &~= 1 << line}
	tim_arm()
	vbl_line_changed(line)
	iop_wake_set()
}

// The lines retail's intrman keeps handlers for: the INTC's 32, its DMA
// lines 32 to 45, and the two software ones at 62 and 63.
@(private = "file")
intr_line_ok :: proc(line: u32) -> bool {
	return line < 46 || line == 62 || line == 63
}

// When, in EE cycles, a timer's compare or an alarm is due next; max(u64)
// when none is.
tim_next_ee :: proc() -> u64 {
	t := max(u64)
	for a in iop_timr.alarms[:iop_timr.nalarm] {t = min(t, a.due * IOP_EE_RATIO)}
	if iop_timr.armed == 0 {return t}
	for x, i in iop_timr.t {
		if iop_timr.armed & (1 << u32(i)) != 0 {t = min(t, x.due * IOP_EE_RATIO)}
	}
	return t
}

// Whether a full table's refusal has been printed this run: a log flag,
// no guest state, so snapshots leave it.
@(private = "file")
alarm_full_said: bool

// SetAlarm(clock, handler, arg): an alarm `clock`'s 64-bit count of IOP
// cycles from now, raised to ALARM_MIN in the guest's clock as retail
// does. KE_FOUND_HANDLER when handler and arg already have one.
alarm_set :: proc(clock, handler, arg: u32) -> u32 {
	x := &iop_timr
	for a in x.alarms[:x.nalarm] {
		if a.handler == handler && a.arg == arg {return ke(KE_FOUND_HANDLER)}
	}
	if x.nalarm == ALARM_N {
		// Retail's heap would take it; ALARM_N is this HLE's bound. A row,
		// and a line at the first refusal of the run.
		core.compat_unknown(.Iop_Timer_Intr, handler, pc = handler)
		if !alarm_full_said {fmt.eprintfln("iop: SetAlarm of handler %x refused, KE_NO_MEMORY: all %d alarms set", handler, ALARM_N)}
		alarm_full_said = true
		return ke(KE_NO_MEMORY)
	}
	lo, hi := r32(clock), r32(clock + 4)
	if hi == 0 && lo < ALARM_MIN {
		lo = ALARM_MIN
		w32(clock, lo)
	}
	alarm_add({handler = handler, arg = arg, due = r3000.state.cycles + (u64(hi) << 32 | u64(lo))})
	iop_wake_set()
	return KE_OK
}

// CancelAlarm(handler, arg): the alarm of handler and arg ended before it
// comes; KE_NOTFOUND_HANDLER when none is set. An alarm whose handler is
// running is off its list, so its handler cannot cancel it: its v0 decides.
alarm_cancel :: proc(handler, arg: u32) -> u32 {
	x := &iop_timr
	for a, i in x.alarms[:x.nalarm] {
		if a.handler != handler || a.arg != arg {continue}
		alarm_remove(u32(i))
		iop_wake_set()
		return KE_OK
	}
	return ke(KE_NOTFOUND_HANDLER)
}

@(private = "file")
alarm_add :: proc(a: Iop_Alarm) {
	x := &iop_timr
	x.alarms[x.nalarm] = a
	x.alarms[x.nalarm].seq = x.seq
	x.nalarm += 1
	x.seq += 1
}

@(private = "file")
alarm_remove :: proc(i: u32) {
	x := &iop_timr
	x.nalarm -= 1
	x.alarms[i] = x.alarms[x.nalarm]
}

// Runs the alarms due by the IOP's clock, earliest first, at most
// TIMR_INTR_MAX; the rest run at the next tick. Each is off its list while
// its handler runs, as on retail, so the handler may set it again; its v0
// then puts it back. A handler stopped for waiting or a call the HLE lacks
// ends its alarm.
@(private = "file")
alarm_run :: proc() {
	x := &iop_timr
	now := r3000.state.cycles
	for _ in 0 ..< TIMR_INTR_MAX {
		first := -1
		for a, i in x.alarms[:x.nalarm] {
			if a.due > now {continue}
			b := x.alarms[first] if first >= 0 else Iop_Alarm{}
			if first < 0 || a.due < b.due || a.due == b.due && a.seq < b.seq {first = i}
		}
		if first < 0 {return}
		a := x.alarms[first]
		alarm_remove(u32(first))
		next: u32
		switch th_intr(a.handler, a.arg, 0) {
		case .None:
			next = iop_sched.intr_v0
		case .Blocked:
			core.compat_unknown(.Iop_Timer_Intr, a.handler, pc = a.handler)
			fmt.eprintfln("iop: alarm handler at %x blocked", a.handler)
		case .Call:
			fmt.eprintfln("iop: alarm handler at %x stopped", a.handler)
		}
		if next == 0 {continue}
		if x.nalarm == ALARM_N {
			// Retail's heap would take it; ALARM_N is this HLE's bound.
			fmt.eprintfln("iop: alarm handler at %x ended, its re-add finding all %d alarms set", a.handler, ALARM_N)
			continue
		}
		a.due += u64(max(next, ALARM_MIN))
		alarm_add(a)
	}
}

// Runs the compare handlers due by the IOP's clock, earliest first, at most
// TIMR_INTR_MAX; a timer still behind then has its missed compares dropped.
// Then the alarms due (alarm_run).
tim_intr_run :: proc() {
	tim_cmp_run()
	alarm_run()
}

@(private = "file")
tim_cmp_run :: proc() {
	if iop_timr.armed == 0 {return}
	now := r3000.state.cycles
	for _ in 0 ..< TIMR_INTR_MAX {
		first := -1
		for t, i in iop_timr.t {
			if iop_timr.armed & (1 << u32(i)) == 0 || t.due > now {continue}
			if first < 0 || t.due < iop_timr.t[first].due {first = i}
		}
		if first < 0 {return}
		tim_intr(u32(first))
	}
	for &t, i in iop_timr.t {
		if iop_timr.armed & (1 << u32(i)) == 0 || t.due > now {continue}
		p := tim_step(u32(i))
		t.due += (now - t.due) / p * p + p
	}
}

// Runs timer i's compare handler with its argument. Its v0 is the next
// compare; 0, or a handler stopped for waiting or a call the HLE lacks,
// stops the timer. A handler that stops and restarts its own timer and
// returns nonzero has v0's period added to the restart's due; retail would
// count v0 alone from the restart.
@(private = "file")
tim_intr :: proc(i: u32) {
	t := &iop_timr.t[i]
	handler := t.handler
	if handler == 0 {
		tim_line_intr(i)
		return
	}
	next: u32
	switch th_intr(handler, t.arg, 0) {
	case .None:
		next = iop_sched.intr_v0
	case .Blocked:
		core.compat_unknown(.Iop_Timer_Intr, handler, pc = handler)
		fmt.eprintfln("iop: timer handler at %x blocked", handler)
	case .Call:
		fmt.eprintfln("iop: timer handler at %x stopped", handler)
	}
	if t.mode == 0 { // the handler stopped it
		tim_arm()
		return
	}
	if next == 0 {
		t.count = tim_count(i)
		t.mode = 0
		tim_arm()
		return
	}
	t.compare = next
	// A counter that restarts at the compare was 0 there; one that runs
	// free to its width keeps its start.
	if t.mode & TIMR_RESET != 0 {t.start = t.due}
	t.due += tim_period(tim_id(i), next)
}

// Runs the handler on timer i's interrupt line with its argument, the
// timer's compare flag set. A v0 of 0, or a handler stopped for waiting or a
// call the HLE lacks, disables the line, as retail's dispatcher leaves it
// masked. The timer runs on as its mode says: its next compare a period on
// (tim_step), or none when it interrupts only once. A handler that rewrites
// the timer's mode or compare has set its next compare itself.
@(private = "file")
tim_line_intr :: proc(i: u32) {
	t := &iop_timr.t[i]
	line := TIMR_INTR_CODE[i]
	l := iop_timr.lines[line]
	t.flags |= TIMR_FLAG_CMP
	due, start := t.due, t.start
	keep := false
	switch th_intr(l.handler, l.arg, 0) {
	case .None:
		keep = iop_sched.intr_v0 != 0
	case .Blocked:
		core.compat_unknown(.Iop_Timer_Intr, l.handler, pc = l.handler)
		fmt.eprintfln("iop: interrupt handler at %x blocked", l.handler)
	case .Call:
		fmt.eprintfln("iop: interrupt handler at %x stopped", l.handler)
	}
	if !keep {iop_timr.line_on &~= 1 << line}
	if t.due == due && t.start == start {
		if t.mode & TIMR_REPEAT == 0 {t.spent = true}
		if t.mode & TIMR_RESET != 0 {t.start = t.due}
		t.due += tim_step(i)
	}
	tim_arm()
}

// IOP cycles from one of timer i's compares to the next: its compare's
// period when the counter restarts there or a compare handler gives the
// next, else a wrap of the counter.
@(private = "file")
tim_step :: proc(i: u32) -> u64 {
	t := &iop_timr.t[i]
	if t.handler == 0 && t.mode & TIMR_RESET == 0 {return tim_wrap(i)}
	return tim_period(tim_id(i), t.compare)
}

// After a failed load: puts back, as it was when the load began (`saved`),
// each timer the load allocated, or left with its handler or argument in
// `freed`, the memory its undo frees. An alarm whose handler or argument is
// in `freed` ends; one the load set with both outside it stays.
tim_undo :: proc(saved: Iop_Timr, freed: []Sys_Block) {
	for &t, i in iop_timr.t {
		if t.use > saved.t[i].use || sys_in(freed, t.handler) || sys_in(freed, t.arg) {t = saved.t[i]}
	}
	for &l in iop_timr.lines {
		if sys_in(freed, l.handler) || sys_in(freed, l.arg) {l = {}}
	}
	tim_arm()
	for i := iop_timr.nalarm; i > 0; i -= 1 {
		a := iop_timr.alarms[i - 1]
		if sys_in(freed, a.handler) || sys_in(freed, a.arg) {alarm_remove(i - 1)}
	}
}
