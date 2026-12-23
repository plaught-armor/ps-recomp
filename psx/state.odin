// The PS1's state for the host to keep and go on from (core/state_host.odin):
// what the console itself holds, its registers, memory and devices, and none
// of this program's. So it can be taken while converted code runs, whose
// frames cannot be kept (a game's main loop is one that never returns): it is
// taken at an events check, where every register is in cpu.state and the pc is
// known (cpu.event_pc), and a run from it goes on at that pc interpreted, its
// callers found as the console finds them, by $ra and the guest's stack
// (cpu.flat_start_at). Functions called from there on run converted again.
//
// It is loaded before the game's first instruction, never into a running
// game. It is good for the same build and disc only. FLAT builds only.
package psx

import "base:runtime"
import "core:hash/xxhash"

import "ps:core"
import bios "bios"
import cpu "cpu"
import gpu "gpu"
import gte "gte"
import io "io"
import libc "bios/libc"
import mdec "mdec"
import spu "spu"

@(private = "file")
STATE_MAGIC :: 0x31545350 // "PST1"

@(private = "file")
State_Head :: struct {
	magic: u32,
	size:  u32,
	build: u64,
	disc:  u64,
	sum:   u64, // of the bytes after this header
	pc:    u32,
	_:     u32,
}

when core.FLAT {
	// Vblanks a state asked for waits for a check it can be taken at, before
	// the host is told why there is none.
	@(private = "file")
	STATE_WAIT :: 60

	@(private = "file")
	state_asked: u64 // cpu.presents then

	@(private = "file")
	state_why: string

	@(private = "file")
	state_pc: u32

	@(private)
	state_init :: proc() {
		core.state_host_build = state_build
		core.state_host_apply = state_apply
		io.state_hook = state_check
	}

	// Each vblank.
	@(private)
	state_vblank :: proc() {
		if cpu.mod_ram != nil {return} // a mod's memory is not in a state
		if core.snap_op == .Host_Save {
			if cpu.presents - state_asked >= STATE_WAIT {
				core.state_host_refuse(state_why if state_why != "" else "the game never gets to a point it could go on from")
			}
			return
		}
		if core.state_host_frame(cpu.presents) {
			state_asked, state_why = cpu.presents, ""
			// Loaded only before the game starts (state_resume).
			if core.snap_op != .Host_Save {core.snap_op = .None}
		}
	}

	@(private = "file")
	state_check :: proc(pc: u32) {
		if core.snap_op != .Host_Save {return}
		why := cpu.flat_unsaved()
		if why == "" {why = bios.state_unsaved()}
		if why == "" && io.irq_regs.in_handler {why = "an interrupt is handled"}
		if why == "" && pc == 0 {why = "the code running does not say where it is"}
		if why != "" {
			state_why = why
			return
		}
		state_pc = pc
		core.state_host_serve()
	}

	// Before the game's first instruction: whether the state the host holds
	// was put in place.
	@(private)
	state_resume :: proc() -> bool {
		if cpu.mod_ram != nil || !core.state_host_frame(cpu.presents) {return false}
		if core.snap_op != .Host_Load {
			core.state_host_refuse("the game has not started")
			return false
		}
		state_loaded = false
		core.state_host_serve()
		return state_loaded
	}

	@(private = "file")
	state_loaded: bool

	@(private = "file")
	state_stream :: proc(s: ^core.State_Stream, pc: u32) {
		cpu.state_stream(s)
		gte.state_stream(s)
		core.stream_plain(s, &memctrl)
		core.stream_plain(s, &ram_size)
		io.state_stream(s)
		gpu.state_stream(s)
		mdec.state_stream(s)
		spu.state_stream(s)
		libc.state_stream(s)
		bios.state_stream(s, pc)
	}

	// What reads a state: this build. A build with no commit is only itself.
	@(private = "file")
	state_build_id :: proc() -> u64 {
		h := xxhash.XXH3_64_default(transmute([]u8)string(core.COMMIT))
		return h ~ u64(ODIN_COMPILE_TIMESTAMP) if core.COMMIT == "dev" else h
	}

	@(private = "file")
	state_build :: proc(d: ^[dynamic]u8) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if cap(d) == 0 {reserve(d, 5 << 20)}
		resize(d, size_of(State_Head))
		s := core.State_Stream{out = d}
		state_stream(&s, state_pc)
		b := d[size_of(State_Head):]
		(^State_Head)(raw_data(d^))^ = {
			magic = STATE_MAGIC,
			size  = u32(len(b)),
			build = state_build_id(),
			disc  = core.run_disc,
			sum   = xxhash.XXH3_64_default(b),
			pc    = state_pc,
		}
	}

	@(private = "file")
	state_apply :: proc(d: []u8) -> string {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if len(d) < size_of(State_Head) {return "it is cut short"}
		h := (^State_Head)(raw_data(d))^
		b := d[size_of(State_Head):]
		switch {
		case h.magic != STATE_MAGIC || int(h.size) != len(b) || h.sum != xxhash.XXH3_64_default(b): return "it is damaged"
		case h.build != state_build_id(): return "another build of the player made it"
		case h.disc != core.run_disc: return "it is another disc's"
		}
		s := core.State_Stream{load = true, src = b}
		state_stream(&s, h.pc)
		// The sum and the build held, so its parts are this build's.
		if s.bad || s.pos != len(b) {cpu.fatal("state: %d of %d bytes read", s.pos, len(b))}
		state_loaded = true
		return ""
	}
}
