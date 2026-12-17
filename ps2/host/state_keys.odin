package ps2_host

// State file keys: F5 saves the current slot, F9 loads it, F6 picks the
// next slot (1 to 9). A slot is <data dir>/states/<serial>-<slot>.state
// (core/state_file.odin writes and reads it, printing the path and the
// time taken). F5 and F9 are the usual quick save and load keys, and
// neither default keyboard layout (core/input.odin) uses an F key; a key
// the player bound to a button keeps the button. Only a FLAT build
// (-define:PS_FLAT=true) saves: a native build's state would hold host
// stacks only its own process can load, so its F5 says so and does
// nothing. Its F9 loads a FLAT build's file (ps2/cross.odin), and refuses
// one it cannot go on from. Netplay keeps them off, as a load would leave the peers apart, and so
// does a debug session (record.odin), whose record holds no load.
//
// KEYS=F5@2600,F9@3500 (a test hook, like SNAPTEST): press each key at
// that presented frame, as an SDL key event the next vblank reads, so a
// headless run goes the windowed key's way.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import sdl "vendor:sdl2"
import "ps:core"

@(private = "file")
SLOTS :: 9

@(private = "file")
state_slot := 1
// The slot file's path: core.state_path points here while a save or load
// is due, so it outlives the temp arena.
@(private = "file")
state_key_buf: [1024]u8

@(private)
Key_Press :: struct {
	frame: int,
	key:   sdl.Scancode,
}
@(private)
key_presses: [dynamic]Key_Press
@(private = "file")
next_press: int

// Reports whether the key was a state key.
@(private)
state_key :: proc(k: sdl.KeyboardEvent) -> bool {
	sc := k.keysym.scancode
	if sc != .F5 && sc != .F9 && sc != .F6 {return false}
	if k.repeat != 0 || core.input.keys[sc] != {} {return false}
	when !core.FLAT {
		if sc == .F5 {
			fmt.eprintln("state: saving needs the FLAT build (S6); F9 loads its files")
			return true
		}
	}
	if core.net_active() {
		fmt.eprintln("state: no state files in netplay")
		return true
	}
	if sc == .F6 {
		state_slot = state_slot % SLOTS + 1
		fmt.eprintfln("state: slot %d", state_slot)
		return true
	}
	if core.record.out != nil || debug.replaying {
		fmt.eprintln("state: no state files while a session is recorded or replayed")
		return true
	}
	if core.snap_op != .None {return true} // another operation is due this frame
	path, ok := state_slot_path(state_slot)
	if !ok {return true}
	core.state_path = path
	core.state_frame = u64(frame)
	core.snap_op = .State_Save if sc == .F5 else .State_Load
	return true
}

// The slot's file, in state_key_buf; its directory is made for a save.
@(private = "file")
state_slot_path :: proc(slot: int) -> (path: string, ok: bool) {
	data := core.data_dir(context.temp_allocator) or_return
	dir, _ := filepath.join({data, "states"}, context.temp_allocator)
	if err := core.make_dir_all(dir); err != nil && !(err == .Exist && os.is_dir(dir)) {
		fmt.eprintln("state: cannot make", dir, err)
		return "", false
	}
	// A serial such as SCUS_972.68; anything else in a name becomes '_'.
	name := strings.clone(core.state_serial, context.temp_allocator)
	for &c in transmute([]u8)name {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_':
		case: c = '_'
		}
	}
	file := fmt.tprintf("%s-%d.state", name, slot)
	full, _ := filepath.join({dir, file}, context.temp_allocator)
	if len(full) > len(state_key_buf) {
		fmt.eprintln("state: path too long:", full)
		return "", false
	}
	n := copy(state_key_buf[:], full)
	return string(state_key_buf[:n]), true
}

// Parse KEYS; false, after a message, for a bad entry.
@(private)
state_keys_init :: proc() -> bool {
	v, set := core.env_lookup("KEYS")
	if !set {return true}
	for e in strings.split(v, ",", context.temp_allocator) {
		name, _, at := strings.partition(e, "@")
		f, fok := strconv.parse_int(at)
		sc := sdl.GetScancodeFromName(strings.clone_to_cstring(name, context.temp_allocator))
		if !fok || sc == .UNKNOWN {
			fmt.eprintln("KEYS: bad entry", e)
			return false
		}
		append(&key_presses, Key_Press{f, sc})
	}
	return true
}

// At each presented frame: push the KEYS presses due now.
@(private)
state_keys_frame :: proc() {
	for next_press < len(key_presses) && key_presses[next_press].frame <= frame {
		ev: sdl.Event
		ev.key = {type = .KEYDOWN, state = sdl.PRESSED, keysym = {scancode = key_presses[next_press].key}}
		sdl.PushEvent(&ev)
		next_press += 1
	}
}
