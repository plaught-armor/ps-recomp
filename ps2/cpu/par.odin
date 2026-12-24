// VU1 on a thread of its own (dma/vu1_thread.odin), as the rest of the EE
// sees it: whether a job is out, up to what cycle the EE may run before it
// has to look at the job again, and the two waits.
//
// A job is one VIF1 chain. Nothing it does may differ from the chain run
// whole where it was started, so the EE waits wherever it could tell:
// - par_sync, for the job's end: before it reads or writes what the chain
//   writes (VIF1, the GIF, the GS's CSR and SIGLBLID, VU1), starts what
//   needs the GIF, or shows a frame.
// - par_first, for the job's first VU1 cycle: before it reads INTC_STAT or
//   D_STAT, or delivers interrupts. What a chain raises before any VU1 time
//   has passed is there at once; the rest falls at a later cycle, as an
//   event (dma.Hold).
// - The next event is never past the cycle the job has reached (par_ahead):
//   the chain's end or a FINISH could fall there. par_next is the next event
//   without that bound, what state.next_event would be with no job out.
package ps2_cpu

import "ps:core"

PAR :: ODIN_ARCH != .wasm32 && ODIN_ARCH != .wasm64p32 && !core.FLAT

// Written by the EE's thread alone, with no job running.
par_on: bool
par_next: u64

// Set by dma.vu1_thread_start.
par_sync_hook: proc()
par_first_hook: proc()
// The cycle the EE may run to: max(u64) with no job out.
par_ahead_hook: proc() -> u64
// Whether an event is due at cycle now, once the job is past it; false: the
// next event was the job's bound alone and nothing has happened.
par_due_hook: proc(now: u64) -> bool
// Until state.next_event is a real event's cycle, not the job's bound.
par_settle_hook: proc()

par_sync :: #force_inline proc() {
	when PAR {if par_on {par_sync_hook()}}
}

par_first :: #force_inline proc() {
	when PAR {if par_on {par_first_hook()}}
}

par_settle :: #force_inline proc() {
	when PAR {if par_on {par_settle_hook()}}
}

// An event falls at cycle at: not in an interrupt, whose end finds the next
// event afresh.
event_at :: #force_inline proc(at: u64) {
	if in_interrupt {return}
	when PAR {if par_on {par_next = min(par_next, at)}}
	state.next_event = min(state.next_event, at)
}

// An event is due now.
event_now :: #force_inline proc() {
	if in_interrupt {return}
	when PAR {if par_on {par_next = state.cycles}}
	state.next_event = state.cycles
}

// The next event is at cycle at, found afresh.
event_set :: proc(at: u64) {
	state.next_event = at
	when PAR {
		if par_on {
			par_next = at
			state.next_event = min(at, par_ahead_hook())
		}
	}
}
