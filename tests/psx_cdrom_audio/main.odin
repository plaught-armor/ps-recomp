// Sound the drive plays by itself, from a small disc image made here: XA
// audio goes on past data sectors that no program takes (the console's drive
// waits for nobody), and a CD-DA track plays its own samples, stops at its
// end with INT4 when Setmode asks for it, and tells its place in reports.
package main

import "core:fmt"
import "core:os"
import cpu "ps:psx/cpu"
import io "ps:psx/io"
import spu "ps:psx/spu"

SECTOR :: 2352
XA_AT :: 20
TRACK_2 :: 60
END :: 70

fail :: proc(format: string, args: ..any) {
	fmt.eprint("FAIL psx_cdrom_audio: ")
	fmt.eprintfln(format, ..args)
	os.exit(1)
}

// Track 2's frame n.
frame :: proc(n: int) -> [2]i16 {return {i16(n % 30000 + 1), i16(-(n % 20000) - 1)}}

image :: proc() -> []u8 {
	d := make([]u8, END * SECTOR)
	for n in 0 ..< TRACK_2 {
		s := d[n * SECTOR:][:SECTOR]
		for i in 1 ..< 11 {s[i] = 0xff}
		bcd :: proc(v: int) -> u8 {return u8(v / 10 << 4 | v % 10)}
		s[13], s[14], s[15] = 2, bcd(n), 2 // the first second's sectors
		s[18], s[22] = 0x08, 0x08
	}
	pvd := d[16 * SECTOR + 24:]
	pvd[0] = 1
	copy(pvd[1:], "CD001")
	pvd[80], pvd[156], pvd[158], pvd[167] = TRACK_2, 34, 18, 2048 >> 8 // its size, and the root at 18
	pvd[181], pvd[188] = 2, 1
	root := d[18 * SECTOR + 24:]
	root[0], root[2], root[11], root[25], root[32] = 34, 18, 2048 >> 8, 2, 1
	// XA sectors at a steady level a side, a data sector after each fourth.
	for n in XA_AT ..< XA_AT + 30 {
		if (n - XA_AT) % 5 == 4 {continue}
		s := d[n * SECTOR:][:SECTOR]
		copy(s[16:], []u8{1, 0, 0x64, 1, 1, 0, 0x64, 1})
		for g in 0 ..< 18 {
			for &b in s[24 + g * 128 + 16:][:112] {b = 0x21}
		}
	}
	for i in 0 ..< (END - TRACK_2) * 588 {
		f := frame(i)
		(^[2]i16)(&d[TRACK_2 * SECTOR + i * 4])^ = f
	}
	return d
}

int_kind :: proc() -> u32 {
	spu.cdrom_write(0, 1)
	return spu.cdrom_read(3) & 7
}

step :: proc() {
	if cpu.next_event == io.EVENT_OFF {fail("the drive stopped")}
	cpu.state.cycles = max(cpu.state.cycles, cpu.next_event)
	io.run_events()
}

wait_int :: proc() -> u32 {
	for _ in 0 ..< 1000 {
		if k := int_kind(); k != 0 {return k}
		step()
	}
	return 0
}

// The bytes of the response, acknowledged.
take :: proc() -> (out: [8]u8, n: int) {
	spu.cdrom_write(0, 1)
	for n < 8 && spu.cdrom_read(0) & 0x20 != 0 {
		out[n] = u8(spu.cdrom_read(1))
		n += 1
	}
	spu.cdrom_write(3, 0x1f)
	return
}

command :: proc(c: u8, params: ..u8) {
	spu.cdrom_write(0, 0)
	for p in params {spu.cdrom_write(2, u32(p))}
	spu.cdrom_write(1, u32(c))
	if k := wait_int(); k != 3 {fail("command %02x: int%d, want int3", c, k)}
	take()
}

main :: proc() {
	dir, _ := os.temp_dir(context.allocator)
	path := fmt.tprintf("%s/psx_cdrom_audio_%d", dir, os.get_pid())
	bin, cue := fmt.tprintf("%s.bin", path), fmt.tprintf("%s.cue", path)
	defer {
		os.remove(bin)
		os.remove(cue)
	}
	sheet := fmt.tprintf(
		"FILE \"%s\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n  TRACK 02 AUDIO\n    INDEX 01 00:00:%02d\n",
		bin, TRACK_2,
	)
	if os.write_entire_file(bin, image()) != nil || os.write_entire_file(cue, transmute([]u8)sheet) != nil {
		fail("cannot write %s", bin)
	}

	io.events_init()
	io.unschedule(.VBlank)
	cpu.next_event = io.EVENT_OFF
	io.event_handlers[.Cdrom] = spu.cdrom_event
	io.event_handlers[.Cdrom_Read] = spu.cdrom_read_event
	cpu.state.cycles = 1000
	spu.xa_init()
	if !spu.cdrom_open(cue) {fail("the image does not open")}

	// XA, single speed, filtered: 24 sound sectors of 2016 frames at 37800
	// Hz among 6 of data that are left alone.
	command(0x0d, 1, 0)
	command(0x0e, 0x48)
	command(0x02, 0, 2, XA_AT / 10 << 4 | XA_AT % 10)
	command(0x1b)
	heard, start := 0, cpu.state.cycles
	for t := start; t < start + 2 * io.CPU_HZ; t += io.CPU_HZ / 44100 {
		for cpu.next_event <= t {step()}
		cpu.state.cycles = t
		if v := spu.xa_sample(); v == {4096, 8192} {heard += 1}
	}
	if want := 24 * 2016 * 44100 / 37800; abs(heard - want) > want / 20 {
		fail("%d frames of XA audio heard, want about %d", heard, want)
	}
	if k := int_kind(); k != 1 {fail("int%d waits, want the first data sector's int1", k)}
	take()
	command(0x09)
	for int_kind() != 2 {
		take()
		step()
	}
	take()

	// CD-DA: track 2 from its start to its end, reports and autopause on.
	command(0x0e, 0x07)
	command(0x03, 2)
	reports, at := 0, 0
	end := false
	for t := cpu.state.cycles; !end; t += io.CPU_HZ / 44100 {
		for cpu.next_event <= t && !end {
			step()
			switch int_kind() {
			case 1:
				r, n := take()
				if n != 8 || r[1] != 2 || r[2] != 1 {fail("report %2x", r[:n])}
				reports += 1
			case 4:
				take()
				end = true
			}
		}
		cpu.state.cycles = max(cpu.state.cycles, t)
		v := spu.xa_sample()
		if v == {} && at == 0 {continue}
		if at < 5000 {
			if f := frame(at); v != {i32(f[0]), i32(f[1])} {fail("track 2's frame %d is %d, want %d", at, v, f)}
		}
		at += 1
	}
	if at < (END - TRACK_2 - 3) * 588 {fail("the track ended after %d frames", at)}
	if reports == 0 {fail("no report")}
	fmt.println("ok psx_cdrom_audio")
}
