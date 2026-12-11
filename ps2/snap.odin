// Save states and rollback (ps:core snap.odin, rollback_linux.odin): every
// file registers its emulated globals with core.snap_add from its X_snap
// proc, called here before anything is allocated; EE and IOP RAM come from
// core.snap_area; everything allocated during init and on every coroutine
// comes from core.emu_allocator. New emulated globals must be registered or
// save states and rollback desync.
package ps2

@(require) import "base:runtime" // used only under FLAT

import "ps:core"
import cpu "cpu"
import dma "dma"
import gif "gif"
import gs "gs"
import iop "iop"
import ipu "ipu"
import kernel "kernel"
import mem "mem"
import vu "vu"

// About 19 MiB is in use in a 4-player level. Rollback scans the whole
// heap for written pages every frame, at a cost that grows with its size.
@(private)
EMU_HEAP :: 1 << 27

// Set up the machine; what it allocates is emulated state.
init :: proc() {
	core.snap_init(EMU_HEAP)
	mem.mem_snap()
	cpu.cpu_snap()
	dma.dma_snap()
	gif.gif_snap()
	vu.vif_snap()
	mem.hw_snap()
	kernel.kernel_snap()
	gs.gs_snap()
	ipu.ipu_snap()
	iop.fmod_snap()
	vu.vu_snap()
	iop.sif_snap()
	iop.mcserv_snap()
	iop.mcraw_snap()
	iop.pad_snap()
	iop.spu_snap()
	core.snap_add(&cpu.unmapped_seen)
	core.fatal_hook = proc(msg: string) {cpu.fatal("%s", msg)}
	if core.gamedata.on {gamedata_register()}
	// FLAT: run_events reaches a snapshot only at the top of the EE's run
	// (a nested run's events check returns at once, cpu.in_interrupt), with
	// the IOP between runs. Anything else would lose host frames.
	when core.FLAT {
		core.snap_check = proc() {
			if kernel.flat.nest_depth > 0 || iop.th_flat_busy() {
				cpu.fatal("snap: op at nest %d / iop busy %v", kernel.flat.nest_depth, iop.th_flat_busy())
			}
		}
	}
	context.allocator = core.emu_allocator()
	when !core.FLAT {
		core.co_allocator = core.emu_allocator()
		cross_init()
	}
	mem.hw_read = hw_read
	mem.hw_write = hw_write
	mem.hw_read128 = hw_read128
	mem.hw_write128 = hw_write128
	mem.vu_mem_addr = vu.vu_mem_addr
	mem.trace_store = kernel.trace_store
	cpu.interp_hook = flat_call when core.FLAT else interp_call
	// FLAT runs no native code, which alone calls jump_unknown.
	when !core.FLAT {cpu.jump_hook = interp_jump}
	mem.mem_init()
	vu.vu_init()
	vu.vif_dma_hook = dma.vif_dma
	dma.dma_timed_init()
	vu.touch_init()
	if vu.touch_on {mem.spin_side_hook = vu.touch_side}
	iop.sif_init()
	iop.mcserv_init()
	iop.mcraw_init()
	kernel.kernel_init()
}

// Host main thread: run the game from `entry` on thread 1's coroutine,
// serving snapshot requests. Never returns.
run :: proc(entry: u32) -> ! {
	kernel.exec_boot()
	t := kernel.k.threads[1]
	// FLAT: on the host main thread, with the context a coroutine starts
	// with.
	when core.FLAT {
		context = runtime.default_context()
		context.allocator = core.emu_allocator()
		kernel.flat_start(t, entry, .Main)
		flat_run()
	} else {
		t.co = core.co_create(proc(arg: rawptr) {
			cpu.thread_call(u32(uintptr(arg)))
			cpu.fatal("entry returned")
		}, rawptr(uintptr(entry)), core.emu_allocator())
		core.snap_run(t.co)
	}
}
