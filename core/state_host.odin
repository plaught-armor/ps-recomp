// A state the host keeps while the game runs, so a player can go on where
// they left off after the host closed the game: the web player's page, which
// a phone's browser may end at any moment (web/state.js). At each vblank the
// console asks the host whether one is due (state_host_poll) and serves it
// as any snapshot operation; the state file's bytes stay in state_buf, where
// the host reads them, until its next poll says so. Other hosts keep none.
package core

import "core:fmt"
import "core:time"

when ODIN_OS == .WASI {
	foreign import ps_state "system:ps_state"

	@(default_calling_convention = "contextless")
	foreign ps_state {
		// What the host wants at this vblank: 0 nothing, 1 a state (put), 2
		// the one it holds loaded (size, get, then loaded). Never 1 while it
		// still reads the last one's bytes.
		@(link_name = "poll")
		host_poll :: proc() -> i32 ---
		// A state file at p[0:n], which stays until poll says 1 or 2 again.
		@(link_name = "put")
		host_put :: proc(p: [^]u8, n: i32, frame: i32) ---
		// The held state's size, and its bytes into p[0:n]: 0 on a failure.
		@(link_name = "size")
		host_size :: proc() -> i32 ---
		@(link_name = "get")
		host_get :: proc(p: [^]u8, n: i32) -> i32 ---
		// Whether the held state is now the machine's (1), or was refused and
		// the game goes on as it was (0).
		@(link_name = "loaded")
		host_loaded :: proc(ok: i32) ---
		// No state can be taken now: the reason at p[0:n].
		@(link_name = "refuse")
		host_refuse :: proc(p: [^]u8, n: i32) ---
	}
}

// A console that registers no snapshot regions (the PS1) makes and loads its
// states itself: the bytes appended to d, and those of d put in place, or
// why not, with nothing changed.
state_host_build: proc(d: ^[dynamic]u8)
state_host_apply: proc(d: []u8) -> string

// Such a console's snap_yield: the operation asked for, done now.
state_host_serve :: proc() {
	context.allocator = long_allocator()
	#partial switch snap_op {
	case .Host_Save: state_host_save()
	case .Host_Load: state_host_load()
	}
	snap_op = .None
}

// At each vblank, before the snapshot operation it may ask for: whether one
// is now due. frame is the count a state's header and log name.
state_host_frame :: proc(frame: u64) -> bool {
	when ODIN_OS == .WASI {
		if snap_op != .None || net_active() {return false}
		switch host_poll() {
		case 1: snap_op = .Host_Save
		case 2: snap_op = .Host_Load
		case: return false
		}
		state_frame = frame
		return true
	} else {
		return false
	}
}

// The state asked for cannot be taken at this vblank: why, for the host to
// say. It asks again later.
state_host_refuse :: proc(why: string) {
	snap_op = .None
	when ODIN_OS == .WASI {host_refuse(raw_data(why), i32(len(why)))}
}

@(private)
state_host_save :: proc() {
	when ODIN_OS == .WASI {
		t := time.tick_now()
		d: []u8
		if state_host_build != nil {
			clear(&state_buf)
			state_host_build(&state_buf)
			d = state_buf[:]
		} else {
			d = state_build()
		}
		host_put(raw_data(d), i32(len(d)), i32(state_frame))
		if !state_host_said {
			state_host_said = true
			fmt.eprintfln("state: keeping one to continue from: frame %d, %d KiB in %.2f ms", state_frame, len(d) >> 10,
				time.duration_milliseconds(time.tick_since(t)))
		}
	}
}

// The first state kept was said; the rest are the page's to show.
@(private = "file")
state_host_said: bool

@(private)
state_host_load :: proc() {
	when ODIN_OS == .WASI {
		n := int(host_size())
		ok := false
		// state_buf holds it, so the saves after it take no more memory. It
		// is reserved at the size a save here needs.
		if n > 0 {
			if cap(state_buf) == 0 && state_host_build == nil {state_build()}
			if resize(&state_buf, n) != nil || host_get(raw_data(state_buf), i32(n)) != i32(n) {
				fmt.eprintln("state: the state kept cannot be read")
			} else if state_host_apply == nil {
				ok = state_load_bytes("the state kept", state_buf[:])
			} else if why := state_host_apply(state_buf[:]); why != "" {
				fmt.eprintfln("state: the state kept is not loaded: %s", why)
			} else {
				ok = true
				fmt.eprintfln("state: loaded the state kept, %d KiB", n >> 10)
			}
		}
		host_loaded(1 if ok else 0)
	}
}
