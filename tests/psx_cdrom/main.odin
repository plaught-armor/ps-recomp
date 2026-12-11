// CD-ROM controller command timing, run on every target in CI. Each
// command's second response (INT2) comes its full delay after the first
// response's acknowledge: psx-spx's measured values for GetID, Stop and
// Pause, PCSX-Redux's for Init, ReadTOC, Standby and the seeks, whose seek
// time grows with the distance. Pause is long when the drive was reading,
// longer at single speed than at double, and at once when it was already
// paused. Breath of Fire IV's sound stream restarts with Pause then Setloc
// and ReadN; a flat Pause delay put its sectors at the wrong point against
// its two-vblank main loop and the stream restarted forever.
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

// The cycles from command c's INT3 acknowledge to its INT2, after `before`
// (commands that set the drive's state) ran.
@(private = "file")
gap :: proc(before: proc(), c: u8) -> u64 {
	before()
	acked := command(c)
	kind, at := wait_int()
	if kind != 2 {
		fail("command %02x: second response int%d, want int2", c, kind)
	}
	ack()
	return at - acked
}

@(private = "file")
ms :: proc(n: u64) -> u64 {return io.CPU_HZ * n / 1000}

// A seek over n sectors: 3 us a sector, then settle_ms.
@(private = "file")
seek :: proc(n, settle_ms: u64) -> u64 {return n * 3 * io.CPU_HZ / 1_000_000 + ms(settle_ms)}

main :: proc() {
	io.events_init()
	// Only the drive's events run here.
	io.unschedule(.VBlank)
	cpu.next_event = io.EVENT_OFF
	io.event_handlers[.Cdrom] = spu.cdrom_event
	io.event_handlers[.Cdrom_Read] = spu.cdrom_read_event
	cpu.state.cycles = 1000

	// The cases run in order on one drive, each from the state the last
	// left: it starts stopped, at LBA 0, at single speed.
	none :: proc() {}
	cases := [?]struct {
		name:   string,
		before: proc(),
		cmd:    u8,
		want:   u64,
	} {
		{"standby, stopped", none, 0x07, ms(2000)},
		{"standby, spinning", none, 0x07, 0x1d7b},
		{"getid", none, 0x1a, 0x4a00},
		{"readtoc", none, 0x1e, ms(760)},
		{"init", none, 0x0a, ms(120)},
		{"stop, single speed", none, 0x08, 0xd38aca},
		{"stop, stopped", none, 0x08, 0x1d7b},
		// Setloc 10:00:00 is LBA 44850, past the 2 s pregap.
		{"seekl to 10:00:00", proc() {command(0x02, 0x10, 0x00, 0x00)}, 0x15, ms(15) + seek(44850, 167)},
		{"seekp back to 00:02:00", proc() {command(0x02, 0x00, 0x02, 0x00)}, 0x16, ms(15) + seek(44850, 167)},
		{"stop, double speed", proc() {command(0x0e, 0x80)}, 0x08, 0x18a6076},
		{"pause, paused", none, 0x09, 0x1df2},
		{"pause, reading double speed", proc() {command(0x06)}, 0x09, 0x10bd93},
		{"pause, reading single speed", proc() {command(0x0e, 0x00); command(0x06)}, 0x09, 0x21181c},
		{"pause, paused after a read", none, 0x09, 0x1df2},
	}
	for c in cases {
		if got := gap(c.before, c.cmd); got != c.want {
			fail("%s: INT2 %d cycles after the INT3 acknowledge, want %d", c.name, got, c.want)
		}
	}
	if failed > 0 {
		os.exit(1)
	}
	fmt.println("ok psx_cdrom: second response times of Standby, GetID, ReadTOC, Init, Stop, SeekL/P and Pause")
}
