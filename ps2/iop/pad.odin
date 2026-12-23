// HLE padman (new libpad, sid 0x80000100) and mtapman (libmtap, sid
// 0x80000900). Open hands over a 256-byte DMA area in EE RAM: two 128-byte
// pad_data frames, of which libpad reads the one with the higher frame
// counter. pad_update rewrites both every vblank.
//
// The first libpads bind 0x8000010f, as rom0:PADMAN registers, send the
// commands as 0x80000100 up (one less than the new number in the low byte)
// and read two 64-byte frames; pad_fill_rom writes those.
//
// Command numbers, arguments and result words follow the padman the discs
// load (module version 0x0422): its RPC handler switches on the command word.
// A socket's button mask is the wire 0x4f mask its pad would get, so it sets
// the mode the same way as the wire pad's (ds2_mask_mode): pressures only
// once a game asks for them, as on a DualShock 2.
//
// Player 1 is port 0 slot 0. With more than one player a multitap sits in
// port 0 and players 2..4 are its slots 1..3, which the game sees once it
// has opened the tap (mtap port 2).
package ps2_iop

import "core:fmt"
import "ps:core"
import cpu "../cpu"
import mem "../mem"

// Host input in PS2 wire order: buttons are the active-high form of pad
// data bytes 2..3 (byte 2 in the low half), axes are rx, ry, lx, ly.
Pad_Button :: core.Pad_Button

MAX_PLAYERS :: 4

Pad :: struct {
	connected: bool, // set by the host; player 1 always is
	buttons:   bit_set[Pad_Button; u16],
	axes:      [4]u8,
	// Motor levels the game asked for (SetActDirect): small is on/off,
	// large an 8-bit speed. The host drives rumble from these.
	small:     u8,
	large:     u8,
}

pads: [MAX_PLAYERS]Pad

@(private = "file")
pad_area: [2][4]u32 // per port and slot; 0 = closed; bit 0 set = opened by 0x8000010f (areas are 16-byte aligned)

// Per port and slot: the 0x4f mask of poll bytes (SetButtonMask), reset to
// the analog set on Open.
@(private = "file")
btn_mask: [2][4]u32

// Actuator align per player (SetActAlign): which actuator each byte of a
// SetActDirect drives, 0xff for none.
@(private = "file")
act_align: [MAX_PLAYERS][6]u8

@(private = "file")
mtap: struct {
	status: u32, // EE address of the 128-byte connection table (fno 6)
	open:   [4]bool, // libmtap ports; 2 and 3 are the taps in pad ports 0 and 1
}

// Open answers, in its sixth word, the IOP address of two 0x20-byte frames
// per port and slot. Newer libpads (Jak II's) send SetActDirect there by SIF
// DMA each vblank instead of by RPC: {counter, pending, ?, act bytes[6]},
// alternating frames. padman acts on the frame with the higher counter
// whose pending word is set, then clears that word. Every socket's frames
// sit in one sysmem block taken at the first Open, so a reopen answers the
// same address; 0 until then.
@(private = "file") PAD_DMA_FRAME :: 0x20
@(private = "file") PAD_DMA_SLOT :: 2 * PAD_DMA_FRAME
@(private = "file") PAD_DMA_ACT :: 0xc

@(private = "file")
pad_dma_base: u32

PAD_STATE_STABLE :: 6

// pad_data field offsets, as read by libpad (its frame pick, GetState and
// InfoMode).
@(private = "file") PD_DATA :: 0x00
@(private = "file") PD_ACT_DATA :: 0x30 // 4 bytes per actuator: func, sub, size, current
@(private = "file") PD_MODE_TABLE :: 0x50
@(private = "file") PD_FRAME :: 0x58
@(private = "file") PD_LENGTH :: 0x60
@(private = "file") PD_MODE_CONFIG :: 0x64
@(private = "file") PD_MODE_CUR_ID :: 0x65
@(private = "file") PD_MODEL :: 0x66
@(private = "file") PD_READY :: 0x67
@(private = "file") PD_NR_MODES :: 0x68
@(private = "file") PD_MODE_CUR_OFFS :: 0x69
@(private = "file") PD_NR_ACTS :: 0x6a // the game keeps room for 6
@(private = "file") PD_NR_ACT_COMB :: 0x6b
@(private = "file") PD_STATE :: 0x70 // u8
@(private = "file") PD_REQ_STATE :: 0x71 // u8, 2 = busy
@(private = "file") PD_OK :: 0x72 // u8, 1 once mode info is valid
// u8[4]: the poll bytes the pad can send (its 0x41 answer), which libpad's
// scePadGetButtonMask reads here rather than over the RPC, and
// scePadInfoPressMode tests for the DualShock 2 set before a game enters
// pressure mode (seen in SLPM-65405's libpad).
@(private = "file") PD_BUTTON_MASK :: 0x79

// Pressure bytes 8..19 in order: right, left, up, down, triangle, circle,
// cross, square, L1, R1, L2, R2.
@(private)
PRESSURE := [12]Pad_Button{.Right, .Left, .Up, .Down, .Triangle, .Circle, .Cross, .Square, .L1, .R1, .L2, .R2}

@(private = "file")
pad_frame: u32

pad_init :: proc() {
	for &p in pads {p.axes = {0x80, 0x80, 0x80, 0x80}}
	pads[0].connected = true
	for &a in act_align {a = 0xff}
	for &m in btn_mask {m = DS2_RESPONSE_ANALOG}
	pad_dma_base = 0
	ds2_reset()
	dbcman_init()
}

// The multitap is plugged in while more than one player is.
@(private = "file")
tap_present :: proc() -> bool {
	for p in pads[1:] {if p.connected {return true}}
	return false
}

// Player on a port and slot, or -1 for an empty socket.
pad_player :: proc(port, slot: u32) -> int {
	if port != 0 {return -1}
	if slot == 0 {return 0}
	if !tap_present() || !mtap.open[2] || !pads[slot].connected {return -1}
	return int(slot)
}

// Player on an open port and slot, or -1.
@(private = "file")
pad_open :: proc(port, slot: u32) -> int {
	if port >= 2 || slot >= 4 || pad_area[port][slot] == 0 {return -1}
	return pad_player(port, slot)
}

// IOP address of a socket's two SetActDirect frames (port < 2, slot < 4).
@(private = "file")
pad_dma_addr :: proc(port, slot: u32) -> u32 {
	return pad_dma_base + (port * 4 + slot) * PAD_DMA_SLOT
}

// SetActDirect: the socket's player drives the motors its align maps the
// six bytes to; an empty socket changes nothing.
@(private = "file")
pad_act_direct :: proc(port, slot: u32, b: []u8) {
	player := pad_player(port, slot)
	if player < 0 {return}
	pad := &pads[player]
	pad.small, pad.large = 0, 0
	for a, i in act_align[player] {
		switch a {
		case 0: pad.small = b[i]
		case 1: pad.large = b[i]
		}
	}
}

// Writes the current host input into every open pad area, and the
// multitap connection table.
pad_update :: proc() {
	pad_frame += 1
	for port in u32(0) ..< 2 {
		for slot in u32(0) ..< 4 {
			addr := pad_area[port][slot] &~ 1
			if addr == 0 {continue}
			if pad_dma_base != 0 {
				f := iop_mem(pad_dma_addr(port, slot), PAD_DMA_SLOT)
				w := ([^]u32)(raw_data(f))
				o := PAD_DMA_FRAME if w[0] < w[PAD_DMA_FRAME / 4] else 0
				if w[o / 4 + 1] != 0 {
					pad_act_direct(port, slot, f[o + PAD_DMA_ACT:][:6])
					w[o / 4 + 1] = 0
				}
			}
			player := pad_player(port, slot)
			if pad_area[port][slot] & 1 != 0 {
				area := mem.ram_slice(addr, 256)
				pad_fill(area[128:], pad_frame * 2 + 1, player, btn_mask[port][slot])
				pad_fill_rom(area[:128], area[128:])
				continue
			}
			for half in u32(0) ..< 2 {
				pad_fill(mem.ram_slice(addr + half * 128, 128), pad_frame * 2 + half, player, btn_mask[port][slot])
			}
		}
	}
	if mtap.status != 0 {
		t := ([^]u32)(raw_data(mem.ram_slice(mtap.status, 128)))
		t[0] = 1 // table valid
		t[6] = 1 if tap_present() else 0 // tap in pad port 0
		t[7] = 0 // pad port 1
	}
}

// A player's poll bytes, as a DualShock 2 in its fullest mode sends them
// after its ID: the buttons active low (byte 2 of the wire frame in the low
// half), the sticks rx, ry, lx, ly, then the pressures in PRESSURE's order,
// 0xff for a button held. Every pad interface reads the host input here.
PAD_POLL_BYTES :: 6 + len(PRESSURE)

@(private)
pad_poll_bytes :: proc(player: int) -> (b: [PAD_POLL_BYTES]u8) {
	for &x, k in b {x = pad_poll_byte(player, k)}
	return
}

// Poll byte k alone, 0 past the last, for the wire pad, which sends one
// byte at a time.
@(private)
pad_poll_byte :: proc(player, k: int) -> u8 {
	p := &pads[player]
	switch {
	case k < 0: return 0
	case k < 2: return u8(~transmute(u16)p.buttons >> (8 * uint(k)))
	case k < 6: return p.axes[k - 2]
	case k < PAD_POLL_BYTES: return 0xff if PRESSURE[k - 6] in p.buttons else 0
	}
	return 0
}

// An empty socket keeps its frame counter running with state 0
// (disconnected), so a pad pulled out mid-game reads as gone. The mode the
// mask sets decides the data: the buttons, then the sticks unless digital,
// then the pressures only in DualShock 2 mode; the length is the mode's
// halfwords and the 2 bytes before them.
@(private = "file")
pad_fill :: proc(p: []u8, frame: u32, player: int, mask: u32) {
	w32 :: proc(p: []u8, o: int, v: u32) {(^u32)(&p[o])^ = v}
	w16 :: proc(p: []u8, o: int, v: u16) {(^u16)(&p[o])^ = v}
	if player < 0 {
		for &b in p {b = 0}
		w32(p, PD_FRAME, frame)
		return
	}
	mode := ds2_mask_mode(mask)
	analog := mode != DS2_DIGITAL
	poll := pad_poll_bytes(player)
	d := p[PD_DATA:][:32]
	d[0] = 0
	d[1] = mode
	copy(d[2:4], poll[0:2])
	copy(d[4:8], poll[2:6] if analog else []u8{0, 0, 0, 0})
	copy(d[8:20], poll[6:18] if mode == DS2_DUALSHOCK2 else []u8{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0})
	// DualShock 2 motors: small (on/off) and large (8-bit speed).
	copy(p[PD_ACT_DATA:][:8], []u8{1, 0, 0, 1, 1, 1, 1, 10})
	w16(p, PD_MODE_TABLE + 0, 4)
	w16(p, PD_MODE_TABLE + 2, 7)
	w32(p, PD_FRAME, frame)
	w32(p, PD_LENGTH, 2 + 2 * u32(mode & 0xf))
	p[PD_MODE_CONFIG] = 2 // 1 = no mode info yet, 2+ = modes and actuators known
	p[PD_MODE_CUR_ID] = mode
	p[PD_MODEL] = 3 // DualShock 2
	p[PD_READY] = 1
	p[PD_NR_MODES] = 2
	p[PD_MODE_CUR_OFFS] = 1 if analog else 0 // in the mode table
	p[PD_NR_ACTS] = 2
	p[PD_NR_ACT_COMB] = 0
	p[PD_STATE] = PAD_STATE_STABLE
	p[PD_REQ_STATE] = 0
	p[PD_OK] = 1
	// What the pad can send, not the current mask: a DualShock 2 answers
	// the full set in any mode.
	cap := u32(DS2_RESPONSE_DUALSHOCK2)
	for k in 0 ..< 4 {p[PD_BUTTON_MASK + k] = u8(cap >> (8 * uint(k)))}
}

// rom0:PADMAN's two 64-byte frames, from the new frame `q`: {frame, state,
// reqState, ok, ?, data[32], length, request, CTP, model, correction}. Which
// frame a library of 0x8000010f reads is not told by its sid (discs have
// padmans of both kinds under it), so the area serves both: the old frames
// in its first half, the one with the higher counter first, and `q` in its
// second. The second old frame has no pressures, whose last four are where
// a new library looks for the first half's counter: 0, so it takes `q`.
@(private = "file")
pad_fill_rom :: proc(p, q: []u8) {
	frame := (^u32)(&q[PD_FRAME])^
	for &b in p {b = 0}
	for k in 0 ..< 2 {
		f := p[k * 64:][:64]
		(^u32)(&f[0])^ = frame - u32(k)
		if q[PD_STATE] == 0 {continue}
		n := 32 if k == 0 else 8
		copy(f[8:], q[PD_DATA:][:n])
		(^u32)(&f[0x28])^ = min((^u32)(&q[PD_LENGTH])^, u32(n))
		f[4], f[5], f[6] = q[PD_STATE], q[PD_REQ_STATE], 1
		f[0x2d], f[0x2e], f[0x2f] = 2, q[PD_MODEL], 1 // modes and actuators known
	}
}

// padman: the command is the first word of the request; the result word
// depends on the command, the fourth for most. It serves four sids alike
// but for the frames, and the row of a command it does not handle carries
// the sid called.
PADMAN_SID :: 0x80000100
PADMAN_SID_101 :: 0x80000101
PADMAN_SID_ROM :: 0x8000010f
PADMAN_SID_ROM_EXT :: 0x8000011f

@(private)
padman_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {return padman(PADMAN_SID, buf)}

@(private)
padman_server_101 :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {return padman(PADMAN_SID_101, buf)}

@(private)
padman_server_rom :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {return padman(PADMAN_SID_ROM, buf)}

@(private)
padman_server_rom_ext :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {return padman(PADMAN_SID_ROM_EXT, buf)}

@(private)
padman :: proc(sid: u32, buf: []u8) -> bool {
	w := ([^]u32)(raw_data(buf))
	cmd := w[0]
	if cmd >= 0x80000100 && cmd <= 0x8000010e {cmd = cmd & 0xff + 1} // as XPADMAN takes the first libpads' commands
	switch cmd {
	case 0x01: // Open {cmd, port, slot, ?, pad data}
		if cpu.debug >= 1 {fmt.eprintfln("pad: open port %d slot %d data %08x", w[1], w[2], w[4])}
		if w[1] < 2 && w[2] < 4 {
			pad_area[w[1]][w[2]] = w[4] &~ 1 | (1 if sid == PADMAN_SID_ROM && w[4] != 0 else 0)
			btn_mask[w[1]][w[2]] = DS2_RESPONSE_ANALOG
			if pad_dma_base == 0 {pad_dma_base = sys_alloc(.Low, 2 * 4 * PAD_DMA_SLOT)}
			if pad_dma_base != 0 {
				w[5] = pad_dma_addr(w[1], w[2])
				for &b in iop_mem(w[5], PAD_DMA_SLOT) {b = 0}
			}
			pad_update()
		}
		w[3] = 1
	case 0x0e: // Close {cmd, port, slot}
		if w[1] < 2 && w[2] < 4 {pad_area[w[1]][w[2]] = 0}
		w[3] = 1
	case 0x10: w[3] = 1 // Init
	// InfoAct {cmd, port, slot, actuator, what}, InfoComb {.., list, offset},
	// InfoMode {.., what, index}: what a newer libpad reads in the frames.
	case 0x03, 0x04, 0x05:
		player := pad_open(w[1], w[2])
		w[5] = 0
		if player < 0 {break}
		q: [128]u8
		pad_fill(q[:], 0, player, btn_mask[w[1]][w[2]])
		a, b := w[3], w[4]
		switch {
		case cmd == 0x03 && a == 0xffffffff: w[5] = u32(q[PD_NR_ACTS])
		case cmd == 0x03: w[5] = u32(q[PD_ACT_DATA + a * 4 + b - 1]) if a < u32(q[PD_NR_ACTS]) && b - 1 < 4 else 0xffffffff
		case cmd == 0x04: w[5] = u32(q[PD_NR_ACT_COMB]) if a == 0xffffffff else 0xffffffff
		case a == 1: w[5] = u32(q[PD_MODE_CUR_ID] >> 4)
		case a == 2: w[5] = u32(q[PD_MODE_TABLE + 2 * u32(q[PD_MODE_CUR_OFFS])])
		case a == 3: w[5] = u32(q[PD_MODE_CUR_OFFS])
		case a == 4 && b == 0xffffffff: w[5] = u32(q[PD_NR_MODES])
		case a == 4: w[5] = u32(q[PD_MODE_TABLE + 2 * b]) if b < u32(q[PD_NR_MODES]) else 0
		case: w[5] = 0xffffffff
		}
	// SetMainMode {cmd, port, slot, mode, lock}: the pad stays a DualShock in
	// analog mode either way. libpad marks the request busy until the next
	// pad_update clears reqState.
	case 0x06: w[5] = 1
	case 0x07, 0x08: // SetActDirect, SetActAlign {cmd, port, slot, u8[6]}
		w[5] = 1
		if w[1] >= 2 || w[2] >= 4 {break}
		b := buf[12:18]
		if cmd == 0x07 {
			pad_act_direct(w[1], w[2], b)
			break
		}
		player := pad_player(w[1], w[2])
		if player >= 0 {copy(act_align[player][:], b)}
	// GetButtonMask {cmd, port, slot}: what the pad answered wire 0x41 at
	// open, which a DualShock 2 in analog mode answers with every byte.
	case 0x09: w[3] = DS2_RESPONSE_DUALSHOCK2 if pad_open(w[1], w[2]) >= 0 else 0
	case 0x0a: // SetButtonMask {cmd, port, slot, mask}: a mask of the 12 pressures, sent as 0x4f's after the 6 bytes before them
		ok := pad_open(w[1], w[2]) >= 0
		if ok {btn_mask[w[1]][w[2]] = w[3] << 6 | DS2_RESPONSE_ANALOG}
		w[4] = 1 if ok else 0
	// SetVref {cmd, port, slot, u8[12]}: the pressure levels, which change
	// nothing here, where a pressure is 0 or 0xff.
	case 0x0b: w[7] = 1 if pad_open(w[1], w[2]) >= 0 else 0
	case 0x0c: w[3] = 2 // GetPortMax
	case 0x0d: // GetSlotMax {cmd, port}: the multitap's 4 once libmtap opened it
		w[3] = 4 if w[1] == 0 && tap_present() && mtap.open[2] else 1
	// End {cmd}: closes every open port, as padman's end does; it answers 1.
	case 0x0f:
		pad_area = {}
		w[3] = 1
	case 0x12: w[3] = 0x400 // GetModuleVersion
	// SetWarningLevel {cmd, level}: how much padman prints on the IOP's
	// console, which this HLE padman never prints; done, result word 2.
	case 0x14: w[2] = 1
	// {cmd, on}: picks which SIF DMA call sends the pad frames; pad_update
	// writes them either way. It answers 1 in the third word.
	case 0x18: w[2] = 1
	case:
		// The command word is padman's function: the row's function number.
		if !core.compat_unknown(.Sif_Rpc, sid, sub = w[0]) {fmt.eprintfln("pad: unhandled command %08x", w[0])}
		w[3] = 0
	}
	return true
}

// The first libmtaps wait for a server per function, 0x80000901 to
// 0x80000903, each call's fno 1: the new server's functions 1 to 3.
MTAP_SID_ROM :: 0x80000901

@(private)
mtap_servers_rom := [3]Rpc_Server {
	proc(fno: u32, buf: []u8, send_size: u32) -> bool {return mtap_server(1, buf, send_size)},
	proc(fno: u32, buf: []u8, send_size: u32) -> bool {return mtap_server(2, buf, send_size)},
	proc(fno: u32, buf: []u8, send_size: u32) -> bool {return mtap_server(3, buf, send_size)},
}

// mtapman: arguments and results are words of the 128-byte buffer.
@(private)
mtap_server :: proc(fno: u32, buf: []u8, send_size: u32) -> bool {
	w := ([^]u32)(raw_data(buf))
	switch fno {
	case 1, 2: // PortOpen, PortClose {port} -> w[1]
		if w[0] < 4 {mtap.open[w[0]] = fno == 1}
		w[1] = 1
	case 3: // GetConnection {port} -> w[1]: 1 while a multitap is in that pad port
		w[1] = 1 if w[0] == 0 && tap_present() else 0
	case 5: w[0] = 0x310 // version; libmtap wants 0x31x
	case 6: // connection table address {_, addr}
		mtap.status = w[1]
		pad_update()
		w[0] = 1
	case:
		fmt.eprintfln("mtap: unhandled fno %d", fno)
		w[0] = 0
	}
	return true
}

// Emulated state, saved and restored by snapshots (snap.odin).
pad_snap :: proc() {
	core.snap_add(&pad_area)
	core.snap_add(&pad_dma_base)
	core.snap_add(&btn_mask)
	core.snap_add(&act_align)
	core.snap_add(&mtap)
	core.snap_add(&pad_frame)
	core.snap_add(&ds2)
	dbcman_snap()
}
