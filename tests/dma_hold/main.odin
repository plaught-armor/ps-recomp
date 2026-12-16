// The VU1-time hold (ps2/dma Hold) across a snapshot: a state saved with a
// GS FINISH and a VIF1 chain end still held, then overwritten and loaded,
// raises the FINISH and ends the chain at the saved EE cycles, not before.
// With PS_HOLD_VU1=0 the hooks are off.
package main

import "core:fmt"
import "core:os"
import "ps:core"
import "ps:ps2/dma"
import "ps:ps2/gs"
import "ps:ps2/mem"

failed := 0

@(private = "file")
fail :: proc(msg: string, args: ..any) {
	fmt.eprintfln(msg, ..args)
	failed += 1
}

FIN_AT :: u64(1300)
END_AT :: u64(2000)

// Save and load through core's snapshot, as the host does at a frame boundary.
op :: proc(o: core.Snap_Op, s: ^core.Snapshot) {
	core.snap_op, core.snap_target = o, s
	core.snap_yield()
}

main :: proc() {
	when !core.FLAT {
		fmt.eprintln("tests/dma_hold saves through snap_yield inline: build with -define:PS_FLAT=true")
		os.exit(2)
	}
	core.snap_init(1 << 20)
	os.set_env("PS_HOLD_VU1", "1") // the default, whatever the caller's environment
	dma.dma_hold_init()
	if mem.dma_next_hook == nil || mem.dma_events_hook == nil || mem.finish_hold_hook == nil {
		fail("PS_HOLD_VU1=1 left the hold hooks unset")
	}
	dma.dma_snap()

	// A chain started at 1000 has walked: its end and one FINISH are held.
	chcr := mem.dma_reg(mem.DMA_VIF1, 0)
	chcr^ |= 0x100
	dma.hold = {t0 = 1000, due = END_AT, fin_n = 1}
	dma.hold.fin[0] = FIN_AT
	saved: core.Snapshot
	op(.Save, &saved)

	// Run on past both, then load the saved state.
	mem.dma_events_hook(END_AT)
	if mem.gs_csr & gs.GS_CSR_FINISH == 0 || chcr^ & 0x100 != 0 {fail("held FINISH and end did not come due at %d", END_AT)}
	mem.gs_csr = 0
	chcr^ |= 0x100
	op(.Load, &saved)

	if n := mem.dma_next_hook(); n != FIN_AT {fail("next held cycle after load %d, want %d", n, FIN_AT)}
	mem.dma_events_hook(FIN_AT - 1)
	if mem.gs_csr & gs.GS_CSR_FINISH != 0 {fail("FINISH raised before its saved cycle %d", FIN_AT)}
	mem.dma_events_hook(FIN_AT)
	if mem.gs_csr & gs.GS_CSR_FINISH == 0 {fail("FINISH not raised at its saved cycle %d", FIN_AT)}
	if n := mem.dma_next_hook(); n != END_AT {fail("next held cycle after the FINISH %d, want %d", n, END_AT)}
	mem.dma_events_hook(END_AT - 1)
	if chcr^ & 0x100 == 0 {fail("chain ended before its saved cycle %d", END_AT)}
	mem.dma_events_hook(END_AT)
	if chcr^ & 0x100 != 0 {fail("chain not ended at its saved cycle %d", END_AT)}
	if n := mem.dma_next_hook(); n != max(u64) {fail("held work left after both: next %d", n)}

	os.set_env("PS_HOLD_VU1", "0")
	dma.dma_hold_init()
	if mem.dma_next_hook != nil || mem.dma_events_hook != nil || mem.finish_hold_hook != nil {
		fail("PS_HOLD_VU1=0 left the hold hooks set")
	}

	if failed != 0 {
		fmt.eprintfln("dma_hold: %d failed", failed)
		os.exit(1)
	}
	fmt.println("dma_hold: ok")
}
