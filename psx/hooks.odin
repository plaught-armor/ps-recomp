// Each lower package calls up into the ones above it through handler
// variables; this sets them all before anything runs.
package psx

import "core:fmt"

import "ps:core"
import "ps:core/disc"
import bios "bios"
import cpu "cpu"
import gpu "gpu"
import gte "gte"
import host "host"
import io "io"
import render "render"
import spu "spu"

@(init, private = "file")
hooks_init :: proc "contextless" () {
	cpu.bios_a = bios.bios_a
	cpu.bios_b = bios.bios_b
	cpu.bios_c = bios.bios_c
	cpu.bios_syscall = bios.bios_syscall
	cpu.bios_entry = bios.bios_entry
	cpu.irq_check = io.irq_check
	when core.FLAT {
		cpu.interp_run = cpu.flat_nested
		cpu.flat_step = bios.flat_step
		cpu.flat_thread = bios.flat_thread
		cpu.flat_others = bios.flat_others
	} else {
		cpu.interp_run = cpu.interp_loop
	}
	cpu.run_events = io.run_events
	cpu.gte_cmd = gte.gte_cmd
	cpu.gte_read = gte.gte_read
	cpu.gte_write = gte.gte_write
	cpu.io_read = io_read
	cpu.io_write = io_write
	cpu.ram_keep = ram_keep
	gte.depth_tag = render.depth_tag
	io.deliver_irq = bios.deliver_irq
	bios.pad_game = host.pad_game
	host.pad_mode = proc() -> (analog, locked: bool) {return bios.pad_mode(0)}
	host.pad_analog_press = proc() {bios.pad_analog_press(0)}
	bios.sticks = proc() -> (left, right: [2]f32) {
		s := host.sticks()
		return s.left, s.right
	}
	bios.pad_rumble = host.pad_rumble
	bios.pad_player = host.pad_player
	bios.gp0_write = gpu.gp0_write
	bios.disc_file = proc(path: string, allocator := context.allocator) -> ([]u8, bool) {
		return disc.read_file(spu.disc_image(), path, allocator)
	}
	bios.disc_find = proc(path: string) -> (lba, size: u32, ok: bool) {
		e := disc.find(spu.disc_image(), path, context.temp_allocator) or_return
		return e.lba, e.size, !e.dir
	}
	bios.disc_read = proc(lba: u32, buf: []u8) -> bool {return disc.read(spu.disc_image(), lba, buf)}
	bios.disc_list = proc(path: string) -> []bios.Disc_Entry {
		entries, ok := disc.list(spu.disc_image(), path, context.temp_allocator)
		out := make([dynamic]bios.Disc_Entry, context.temp_allocator)
		if ok {
			for e in entries {
				if !e.dir {append(&out, bios.Disc_Entry{fmt.tprintf("%s;1", e.name), e.lba, e.size})}
			}
		}
		return out[:]
	}
	cpu.irq_line = proc() -> bool {return io.irq_regs.stat & io.irq_regs.mask != 0}
	io.event_handlers = event_handler_table
	io.dma_channels = dma_channel_table
	spu.platform_audio = host.platform_audio
}

// cpu.CYCLES_PER_INSN, where the host reads it too. Native rewrites use it
// for the cycles they charge under MAPCHECK and old replays
// (psx.charge_native).
CYCLES_PER_INSN :: cpu.CYCLES_PER_INSN
