// An interrupt pending as a frozen-time pass begins (psx/checkpoint.odin), as
// a present's vblank is: neither the mask nor ExitCriticalSection takes it
// inside the pass, where its handler would run guest code, and the machine
// takes it once the pass is over.
package main

import "core:fmt"
import "core:os"
import "ps:psx"
import cpu "ps:psx/cpu"
import io "ps:psx/io"

@(private = "file")
I_MASK :: 0x1f801074

@(private = "file")
taken: int
@(private = "file")
failed: int

@(private = "file")
check :: proc(ok: bool, what: string, loc := #caller_location) {
	if !ok {
		fmt.eprintfln("FAIL psx_pass_irq: %s (line %d)", what, loc.line)
		failed += 1
	}
}

main :: proc() {
	cpu.next_event = max(u64)
	io.deliver_irq = proc() {
		taken += 1
		io.irq_regs.stat = 0
	}
	vblank := u32(1) << u32(io.Irq.VBlank)
	cpu.cop0.sr = 0x401
	io.irq_regs.stat, io.irq_regs.mask = vblank, 0

	cp := new(psx.Checkpoint)
	check(psx.checkpoint_save(cp), "checkpoint_save")
	cpu.sw(I_MASK, vblank)
	check(taken == 0, "taken in the pass by the mask")
	cpu.cop0.sr = 0
	cpu.exit_critical()
	check(taken == 0, "taken in the pass by ExitCriticalSection")
	psx.checkpoint_restore(cp)
	check(io.irq_regs.stat == vblank && io.irq_regs.mask == 0, "left pending by the restore")

	cpu.sw(I_MASK, vblank)
	check(taken == 1, "taken after the pass")

	if failed != 0 {
		os.exit(1)
	}
	fmt.println("ok psx_pass_irq: a pending interrupt waits out a frozen-time pass")
}
