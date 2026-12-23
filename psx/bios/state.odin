// The BIOS's part of a PS1 state (psx/state.odin).
package psx_bios

import "ps:core"
import cpu "../cpu"

when core.FLAT {
	// pc: where the running thread goes on. A suspended thread is kept as the
	// console keeps it, its registers in its TCB, with the pc its run stopped
	// at beside (flat_start_at); the runs themselves are not kept.
	state_stream :: proc(s: ^core.State_Stream, pc: u32) {
		core.stream_plain(s, &bios)
		core.stream_plain(s, &events_tab)
		core.stream_plain(s, &cur_thread)
		core.stream_plain(s, &sio)
		core.stream_plain(s, &pad)
		core.stream_plain(s, &mcd)
		// The cards' images are the host's files, the same as when the state
		// was taken (web/store.js offers none older than them).
		core.stream_plain(s, &card.files)
		core.stream_plain(s, &card.slot)
		core.stream_plain(s, &card.cursor)
		search: [64]u8
		if !s.load {copy(search[:], card.search)}
		core.stream_plain(s, &search)
		core.stream_plain(s, &exec_state.stack)
		at: [MAX_THREADS]u32
		live := flat.live
		if !s.load {
			for i in 0 ..< MAX_THREADS {
				switch {
				case i == cur_thread: at[i] = pc
				case !live[i]:
				case flat.fresh[i]: at[i] = threads[i].entry
				case i < thread_count(): at[i] = cpu.flat_stopped_at(&flat.ctx[i], cpu.r32(tcb(i) + TCB_REGS + 4 * 31))
				}
			}
		}
		core.stream_plain(s, &live)
		core.stream_plain(s, &at)
		if !s.load || s.bad {return}
		n := 0
		for n < len(search) && search[n] != 0 {n += 1}
		card.search = core.state_string(string(search[:n]))
		exec_state.depth, exec_state.waits = 0, 0
		flat.live, flat.fresh, flat.held = live, {}, {}
		flat.orphan, flat.preempt_owed, flat.boot = false, false, false
		for i in 0 ..< MAX_THREADS {if live[i] {cpu.flat_start_at(&flat.ctx[i], at[i])}}
	}

	// Why no state can be taken now, "" when one can.
	state_unsaved :: proc() -> string {
		switch {
		case exec_state.waits > 0: return "a program the game started runs"
		case flat.orphan: return "a closed thread runs"
		case flat.preempt_owed: return "a thread switch is due"
		}
		for h in flat.held {if h {return "a thread is held inside converted code"}}
		return ""
	}
}
