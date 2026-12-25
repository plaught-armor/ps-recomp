// The controller ports through SIO0 (psx/bios/sio.odin): a DualShock on port
// 1 that a game switches to analog mode and whose motors it maps, a second
// player on port 2, and a multitap once there are more than two, polled as
// one (socket A asked for all four) and a socket at a time. The left stick is
// the d-pad in digital mode, and in analog mode a port's alone.
package main

import "core:fmt"
import "core:os"
import bios "ps:psx/bios"
import host "ps:psx/host"

Player :: struct {
	held:        u16,
	left, right: [2]f32,
	there:       bool,
}

players: [4]Player
motors: [4]struct {
	small: bool,
	large: u8,
}

check :: proc(got, want: []u8, what: string) {
	same := len(got) == len(want)
	for v, i in got {same &&= i < len(want) && v == want[i]}
	if !same {
		fmt.eprintfln("FAIL psx_pads: %s: %2x, want %2x", what, got, want)
		os.exit(1)
	}
}

// One transaction on a port: the bytes answered, one for each sent and none
// after a byte the device does not acknowledge.
talk :: proc(port: u32, send: ..u8) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	bios.sio0_write(0xa, 0, 2)
	bios.sio0_write(0xa, 0x1003 | port << 13, 2)
	for v in send {
		bios.sio0_write(0, u32(v), 1)
		append(&out, u8(bios.sio0_read(0, 1)))
		bios.sio_event()
		if bios.sio0_read(4, 4) & 0x80 == 0 {break}
	}
	return out[:]
}

// Whether the left stick, held up, presses the d-pad's Up too.
steps :: proc(what: string, want: bool) {
	host.pad_mode = bios.pad_mode
	host.auto_stick = {0, -1}
	held := host.pad_buttons()
	if held != (0x1000 if want else 0) || host.sticks().left.y > -0.9 {
		fmt.eprintfln("FAIL psx_pads: the left stick up, %s: %4x held, %v", what, held, host.sticks())
		os.exit(1)
	}
}

main :: proc() {
	bios.pad_game = proc() -> u16 {return players[0].held}
	bios.sticks = proc() -> (left, right: [2]f32) {return players[0].left, players[0].right}
	bios.pad_player = proc(n: int) -> (held: u16, left, right: [2]f32, ok: bool) {
		p := players[n]
		return p.held, p.left, p.right, p.there
	}
	bios.pad_rumble = proc(n: int, small: bool, large: u8) {motors[n] = {small, large}}

	// Bits as the buttons' first byte (high) and second.
	players[0] = {held = 0x0840, left = {-1, 1}, right = {1, 0}, there = true}
	check(talk(0, 1, 0x42, 0, 0, 0)[:5], {0xff, 0x41, 0x5a, 0xf7, 0xbf}, "digital poll")
	check(talk(1, 1, 0x42, 0, 0, 0)[:1], {0xff}, "port 2 empty")

	talk(0, 1, 0x43, 0, 1, 0)
	check(talk(0, 1, 0x45, 0, 0, 0, 0, 0, 0, 0)[:6], {0xff, 0xf3, 0x5a, 0x03, 0x02, 0x00}, "status in config mode")
	talk(0, 1, 0x44, 0, 1, 3, 0, 0, 0, 0)
	talk(0, 1, 0x4d, 0, 0, 1, 0xff, 0xff, 0xff, 0xff)
	talk(0, 1, 0x43, 0, 0, 0, 0, 0, 0, 0)
	check(talk(0, 1, 0x42, 0, 1, 0x80, 0, 0, 0, 0), {0xff, 0x73, 0x5a, 0xf7, 0xbf, 0xff, 0x80, 0x00, 0xff}, "analog poll")
	if motors[0] != {true, 0x80} {
		fmt.eprintln("FAIL psx_pads: motors", motors[0])
		os.exit(1)
	}

	// 0x44 with 3 after the mode holds it; without, ANALOG changes it.
	mode :: proc(what: string, analog, locked: bool) {
		if a, l := bios.pad_mode(0); a != analog || l != locked {
			fmt.eprintln("FAIL psx_pads:", what, a, l)
			os.exit(1)
		}
	}
	mode("held in analog mode", true, true)
	bios.pad_analog_press(0)
	mode("ANALOG on a held pad", true, true)
	talk(0, 1, 0x43, 0, 1, 0, 0, 0, 0, 0)
	talk(0, 1, 0x44, 0, 1, 2, 0, 0, 0, 0)
	talk(0, 1, 0x43, 0, 0, 0, 0, 0, 0, 0)
	mode("let go", true, false)
	bios.pad_analog_press(0)
	mode("ANALOG", false, false)
	steps("digital", true)
	check(talk(0, 1, 0x42, 0, 0, 0), {0xff, 0x41, 0x5a, 0xf7, 0xbf}, "digital after ANALOG")
	bios.pad_analog_press(0)
	check(talk(0, 1, 0x42, 0, 0, 0)[:3], {0xff, 0x73, 0x5a}, "analog after ANALOG")
	steps("analog", false)
	host.stick_always_steps = true
	steps("analog, a port's", true)

	players[1] = {held = 0x0001, there = true}
	check(talk(1, 1, 0x42, 0, 0, 0), {0xff, 0x41, 0x5a, 0xff, 0xfe}, "player 2 on port 2")

	// A third: all on a multitap in port 1, and port 2 is empty.
	players[2] = {held = 0x0002, there = true}
	check(talk(1, 1, 0x42, 0, 0, 0)[:1], {0xff}, "port 2 with a multitap in port 1")
	check(talk(0, 2, 0x42, 0, 0, 0), {0xff, 0x41, 0x5a, 0xff, 0xfe}, "socket B alone")
	check(talk(0, 3, 0x42, 0, 0, 0), {0xff, 0x41, 0x5a, 0xff, 0xfd}, "socket C alone")
	check(talk(0, 4, 0x42, 0, 0, 0)[:1], {0xff}, "socket D empty")
	ask := [35]u8{0 = 1, 1 = 0x42, 2 = 1}
	first := talk(0, ..ask[:])
	check(first[:3], {0xff, 0x73, 0x5a}, "the poll that asks for all four")
	check(
		talk(0, ..ask[:]),
		{
			0xff, 0x80, 0x5a,
			0x73, 0x5a, 0xf7, 0xbf, 0xff, 0x80, 0x00, 0xff,
			0x41, 0x5a, 0xff, 0xfe, 0xff, 0xff, 0xff, 0xff,
			0x41, 0x5a, 0xff, 0xfd, 0xff, 0xff, 0xff, 0xff,
			0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
		},
		"all four",
	)
	fmt.println("ok psx_pads")
}
