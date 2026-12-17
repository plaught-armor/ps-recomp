// Debug sessions. With DEBUG_DIR=<dir>, every pad state the emulated pads
// take is written to <dir>/input.rec as it changes, and one line per
// presented frame to <dir>/frames.log: the frame's host time, split as
// STATS=3 splits it (with the GPU's under GPU_TS=-1). The guest is driven by
// emulated vblanks, so REPLAY=<dir>/input.rec plays the session back
// exactly, given the same disc, code (native and learned blobs), settings
// and starting memory cards (the player copies the cards and settings into
// <dir>, play/debug_play.odin); live input still adds on top, so a replay
// can be taken over at its end.
//
// input.rec is a ps:core input record (core/record.odin: buttons and sticks
// per player, keyed by vblank, the count of every emulated vblank, not only
// presented ones) with these entries of the port's own:
//   B 0 <commit>              the build that made it (core.COMMIT)
//   K 0 <name> <hash>         a blob the run's code came from
//                             (core.record_code): its name and hash
//   N <vblank> <mask>         the players with a pad plugged in from that
//                             vblank on, one bit each (player 1 bit 0)
//   E <vblank> 0              the session's last vblank, written at exit
//
// Netplay sessions are not recorded: their inputs come from the peers. A
// save state (F5, F9) is refused while recording or replaying, as a loaded
// one is not in the record.
package ps2_host

import "core:fmt"
import "core:os"
import "core:strconv"
import "ps:core"

@(private = "file")
Replay_Plugged :: struct {
	at:   u64,
	mask: u8,
}

@(private)
debug: struct {
	dir:        string,
	frames_log: ^os.File,
	// The plugged mask last written to the record; -1 before the first.
	plugged:    int,
	// The replay's plugged masks, in vblank order.
	replugged:  [dynamic]Replay_Plugged,
	replaying:  bool,
	// The replay's last vblank: its E entry, else its last input entry.
	replay_end: u64,
}

// Read REPLAY and DEBUG_DIR; called once netplay is set up. False, after a
// message, when a record cannot be made or a replay cannot be read.
@(private)
record_init :: proc() -> bool {
	path := core.env("REPLAY")
	debug.dir = core.env("DEBUG_DIR", context.allocator)
	if (path != "" || debug.dir != "") && net_on {
		fmt.eprintln("debug: netplay sessions are not recorded or replayed")
		return false
	}
	if path != "" {
		core.replay_load(path, replay_entry) or_return
		debug.replaying = true
		debug.replay_end = max(debug.replay_end, core.replay.end)
		// The cards stay as they were recorded from, so the replay plays
		// again the same; saves made during it stay on the in-memory card.
		core.host_writes_off = true
		fmt.eprintfln("replay: to vblank %d; memory card saves stay in memory", debug.replay_end)
	}
	if debug.dir == "" {return true}
	if err := core.make_dir_all(debug.dir); err != nil && !(err == .Exist && os.is_dir(debug.dir)) {
		fmt.eprintln("debug: cannot make", debug.dir, err)
		return false
	}
	core.record_open(fmt.tprintf("%s/input.rec", debug.dir)) or_return
	core.record_write(fmt.tprintf("B 0 %s\n", core.COMMIT))
	for c in core.record_code {
		core.record_write(fmt.tprintf("K 0 %s %016x\n", c.name, c.hash))
	}
	debug.plugged = -1
	log, err := os.create(fmt.tprintf("%s/frames.log", debug.dir))
	if err != nil {
		fmt.eprintln("debug: cannot create frames.log:", err)
		return false
	}
	debug.frames_log = log
	fmt.eprintln("debug: recording the session to", debug.dir)
	return true
}

// At exit: the session's last vblank, then the folder it is in.
@(private)
record_close :: proc() {
	if debug.frames_log != nil {
		os.close(debug.frames_log)
		debug.frames_log = nil
	}
	if core.record.out == nil {return}
	core.record_write(fmt.tprintf("E %d 0\n", vblank))
	core.record_close()
	fmt.eprintln("debug: session recorded in", debug.dir)
}

// The pad state of this vblank, before netplay and the game's pad hook: the
// replay's added in, then any change recorded.
@(private)
record_input :: proc(ps: ^[core.MAX_PLAYERS]core.Player_Input) {
	now := u64(vblank)
	if debug.replaying {
		mask, in_replay := replay_plugged(now)
		for &p, i in ps {
			p.buttons += core.replay_buttons(i, now)
			left, right := core.replay_sticks(i, now)
			p.left = core.stronger(p.left, left)
			p.right = core.stronger(p.right, right)
			if in_replay {p.connected = mask & (1 << uint(i)) != 0}
		}
	}
	if core.record.out == nil {return}
	mask := 0
	for p, i in ps {
		core.record_buttons(i, now, p.buttons)
		core.record_sticks(i, now, p.left, p.right)
		if p.connected {mask |= 1 << uint(i)}
	}
	if mask != debug.plugged {
		debug.plugged = mask
		core.record_write(fmt.tprintf("N %d %x\n", now, mask))
	}
}

// The replay's plugged mask at vblank now, while the replay runs; past its
// end the live pads count.
@(private = "file")
replay_plugged :: proc(now: u64) -> (mask: u8, ok: bool) {
	if now > debug.replay_end {return 0, false}
	for e in debug.replugged {
		if e.at > now {break}
		mask, ok = e.mask, true
	}
	return
}

// One of the port's own record entries (see the top of this file).
@(private = "file")
replay_entry :: proc(kind: string, at: u64, f: []string) -> bool {
	switch kind {
	case "B":
		if len(f) != 1 {return false}
		if f[0] != core.COMMIT {
			fmt.eprintfln("replay: recorded by build %s, this is %s", f[0], core.COMMIT)
		}
	case "K":
		if len(f) != 2 {return false}
		h := strconv.parse_u64(f[1], 16) or_return
		replay_code_check(f[0], h)
	case "N":
		if len(f) != 1 {return false}
		m := strconv.parse_u64(f[0], 16) or_return
		if m >= 1 << core.MAX_PLAYERS {return false}
		if n := len(debug.replugged); n > 0 && debug.replugged[n - 1].at > at {return false}
		append(&debug.replugged, Replay_Plugged{at, u8(m)})
		debug.replay_end = max(debug.replay_end, at)
	case "E":
		if len(f) != 1 {return false}
		debug.replay_end = max(debug.replay_end, at)
	case:
		return false
	}
	return true
}

// Say when a recorded blob is not the one this run's code comes from: the
// replay is then exact only if both run the game the same.
@(private = "file")
replay_code_check :: proc(name: string, hash: u64) {
	for c in core.record_code {
		if c.name != name {continue}
		if c.hash != hash {
			fmt.eprintfln("replay: %s is %016x, recorded with %016x", name, c.hash, hash)
		}
		return
	}
	fmt.eprintfln("replay: recorded with %s %016x, this run has none", name, hash)
}
