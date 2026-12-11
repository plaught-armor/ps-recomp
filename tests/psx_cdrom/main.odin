// CD-ROM controller command timing, run on every target in CI. Pause's
// second response (INT2) comes at psx-spx's measured delay: long when the
// drive was reading, longer at single speed than at double, and at once when
// it was already paused. Breath of Fire IV's sound stream restarts with Pause
// then Setloc and ReadN; a flat Pause delay put its sectors at the wrong
// point against its two-vblank main loop and the stream restarted forever.
package main

import "core:fmt"
import "core:os"
import cpu "ps:psx/cpu"
import io "ps:psx/io"
import spu "ps:psx/spu"

@(private = "file")
failed: int

@(private = "file")
fail :: proc(format: string, args: ..any) {
	fmt.eprint("FAIL psx_cdrom: ")
	fmt.eprintfln(format, ..args)
	failed += 1
}

// The controller's pending interrupt kind (index 1, register 3).
@(private = "file")
int_kind :: proc() -> u32 {
	spu.cdrom_write(0, 1)
	return spu.cdrom_read(3) & 7
}

// Run events until the drive raises an interrupt; its kind and the cycle it
// came at. The time steps straight to each due event, so the cycle is exact.
@(private = "file")
wait_int :: proc() -> (kind: u32, at: u64) {
	for _ in 0 ..< 64 {
		if k := int_kind(); k != 0 {
			return k, cpu.state.cycles
		}
		if cpu.next_event == io.EVENT_OFF {
			break
		}
		cpu.state.cycles = max(cpu.state.cycles, cpu.next_event)
		io.run_events()
	}
	return 0, cpu.state.cycles
}

@(private = "file")
ack :: proc() {
	spu.cdrom_write(0, 1)
	spu.cdrom_write(3, 0x1f)
}

// Send command c with its parameters, wait for and acknowledge INT3; the
// cycle of the acknowledge.
@(private = "file")
command :: proc(c: u8, params: ..u8) -> u64 {
	spu.cdrom_write(0, 0)
	for p in params {
		spu.cdrom_write(2, u32(p))
	}
	spu.cdrom_write(1, u32(c))
	kind, _ := wait_int()
	if kind != 3 {
		fail("command %02x: first response int%d, want int3", c, kind)
	}
	at := cpu.state.cycles
	ack()
	return at
}

// The cycles from Pause's INT3 acknowledge to its INT2, after `before`
// (commands that set the drive's state) ran.
@(private = "file")
pause_gap :: proc(before: proc()) -> u64 {
	before()
	acked := command(0x09)
	kind, at := wait_int()
	if kind != 2 {
		fail("pause: second response int%d, want int2", kind)
	}
	ack()
	return at - acked
}

main :: proc() {
	io.events_init()
	// Only the drive's events run here.
	io.unschedule(.VBlank)
	cpu.next_event = io.EVENT_OFF
	io.event_handlers[.Cdrom] = spu.cdrom_event
	io.event_handlers[.Cdrom_Read] = spu.cdrom_read_event
	cpu.state.cycles = 1000

	// cdrom_ack schedules a queued second response at a quarter of its
	// delay, never under 500 cycles.
	quarter :: proc(d: u64) -> u64 {return max(d / 4, 500)}
	cases := [?]struct {
		name:   string,
		before: proc(),
		want:   u64,
	} {
		{"paused", proc() {}, quarter(0x1df2)},
		{"reading double speed", proc() {command(0x0e, 0x80); command(0x06)}, quarter(0x10bd93)},
		{"reading single speed", proc() {command(0x0e, 0x00); command(0x06)}, quarter(0x21181c)},
		{"paused after a read", proc() {}, quarter(0x1df2)},
	}
	for c in cases {
		if got := pause_gap(c.before); got != c.want {
			fail("%s: pause INT2 %d cycles after the INT3 acknowledge, want %d", c.name, got, c.want)
		}
	}
	if failed > 0 {
		os.exit(1)
	}
	fmt.println("ok psx_cdrom: pause timing, paused / reading at double and single speed")
}
