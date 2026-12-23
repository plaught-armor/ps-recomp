// High-level emulation of the BIOS A/B/C function tables the game calls, plus
// interrupt delivery through the HookEntryInt jump buffer.
package psx_bios

import "core:fmt"

import "ps:core"
import cpu "../cpu"
import io "../io"
import libc "libc"

bios: struct {
	// HookEntryInt jump buffer: [0]=ra [1]=sp [2]=fp [3..10]=s0-s7 [11]=gp.
	hook:      u32,
	rand_seed: u32,
	pad_buf:   [2]u32,
	// B(15h) button word destination, written every vblank.
	pad_word:  u32,
	// ChangeClearRCnt flags: timers 0-2 and vblank (3) auto-acknowledge
	// their IRQ and end the exception. On at boot, as on the retail kernel.
	rcnt_ack:  [4]bool,
	// A handler called ReturnFromException during deliver_irq.
	rfe:       bool,
	// The pad driver's vblank handler is in chain 2 (StartPAD or StartCARD
	// until StopPAD or StopCARD).
	sio0:      bool,
	// SetIrqAutoAck flags, by interrupt number.
	irq_ack:   [11]bool,
	// ChangeClearPad flag: that handler acknowledges vblank.
	pad_ack:   bool,
	// The pad driver reads the pads (InitPAD, until libpad stops it through
	// the pointer it takes from the driver's code).
	pad_read:  bool,
	// syscall 3 to an address outside the TCBs (bios_syscall), and a
	// thread restarted at a new epc (change_thread), warned about once.
	tcb_warn:  bool,
	epc_warn:  bool,
	// The PCB pointed at no open thread's TCB on an exception return
	// (preempt), warned about once.
	pcb_warn:  bool,
	// The error of the last file call, for B(54h) and B(55h).
	last_error: u32,
	// C(1Ah) set_card_find_mode and C(1Dh) get_card_find_mode.
	card_find: u32,
	// The port the last low-level call named, for B(58h) _card_chan.
	last_card_port: u32,
	// The head position A(78h) CdAsyncSeekL set: minutes, seconds and frames
	// in BCD.
	cd_async_at: u32,
	// The last firstfile's device was the disc: nextfile's too.
	searching_cd: bool,
	// The open files of the disc, chdir's directory, and firstfile's pattern
	// with the entry nextfile goes on from.
	cd: struct {
		files:       [CD_FDS]Cd_File,
		dir, search: Cd_Path,
		next:        int,
	},
}

// Host input and GPU, set by package psx (hooks.odin) so this package does
// not pull in the platform layer.
pad_game: proc() -> u16
// Analog stick positions, x right and y down, each in -1..1.
sticks: proc() -> (left, right: [2]f32)
pad_rumble: proc(n: int, small: bool, large: u8)
gp0_write: proc(w: u32)

// The seed of the BIOS rand() (A0:2F), where the game's random numbers come
// from.
rand_seed :: proc() -> u32 {
	return bios.rand_seed
}

set_rand_seed :: proc(seed: u32) {
	bios.rand_seed = seed
}

@(private)
arg :: #force_inline proc(n: u32) -> u32 {
	if n < 4 {
		return cpu.state.r[4 + n]
	}
	return cpu.r32(cpu.state.r[29] + 4 * n)
}

@(private)
ret :: #force_inline proc(v: u32) {
	cpu.state.r[2] = v
}

// BIOS pad driver: after InitPad, every vblank stores port 1 as a digital
// pad (status 0, id 0x41, buttons active-low in transfer order) and port 2
// as absent.
bios_pad_vblank :: proc() {
	if !bios.pad_read {
		return
	}
	for buf, port in bios.pad_buf {
		if buf == 0 {continue}
		n := pad_at(port, 0)
		if n < 0 {
			cpu.w8(buf, 0xff)
			continue
		}
		pad.on = n
		id, _ := pad_command(0x42)
		cpu.w8(buf, 0x00)
		cpu.w8(buf + 1, id)
		for v, k in pad_on().data[:pad_on().size] {cpu.w8(buf + 2 + u32(k), v)}
	}
	if bios.pad_word != 0 {
		cpu.w32(bios.pad_word, pad_dr())
	}
}

// B(16h) button word: port 1's first button byte in bits 8-15 and its second
// in bits 0-7, active-low; port 2 the same in the high half, 0xffff when no
// pad is there.
@(private)
pad_dr :: proc() -> u32 {
	v: u32 = 0xffff0000 | u32(~pad_game())
	if n := pad_at(1, 0); n >= 0 {
		held, _, _ := pad_state(n)
		v = v & 0xffff | u32(~held) << 16
	}
	return v
}

bios_a :: proc(fn: u32) {
	if to := table_patched(0xa0, fn); to != 0 {
		cpu.call(to)
		return
	}
	kernel_a(fn)
}

@(private)
kernel_a :: proc(fn: u32) {
	if .Bios in core.trace.active {
		core.tracef(.Bios, "A(%02xh) a0=%x a1=%x a2=%x ra=%x", fn, arg(0), arg(1), arg(2), cpu.state.r[31])
	}
	if fn < len(a0_from_b0) && a0_from_b0[fn] != 0 {
		bios_b(u32(a0_from_b0[fn]))
		return
	}
	switch fn {
	case 0x0c:
		ret(libc.strtoul(arg(0), arg(1), arg(2)))
	case 0x0d:
		ret(libc.strtol(arg(0), arg(1), arg(2)))
	case 0x0e, 0x0f:
		ret(libc.abs(arg(0)))
	case 0x0a:
		ret(libc.todigit(arg(0)))
	case 0x10, 0x11:
		ret(libc.atoi(arg(0)))
	case 0x12:
		ret(libc.atob(arg(0), arg(1)))
	case 0x13:
		bios_setjmp(arg(0))
	case 0x14:
		longjmp(arg(0), arg(1))
	case 0x15:
		ret(libc.strcat(arg(0), arg(1)))
	case 0x16:
		ret(libc.strncat(arg(0), arg(1), arg(2)))
	case 0x17:
		ret(libc.strcmp(arg(0), arg(1)))
	case 0x18:
		ret(libc.strncmp(arg(0), arg(1), arg(2)))
	case 0x19:
		ret(libc.strcpy(arg(0), arg(1)))
	case 0x1a:
		ret(libc.strncpy(arg(0), arg(1), arg(2)))
	case 0x1b:
		ret(libc.strlen(arg(0)))
	case 0x1c, 0x1e:
		ret(libc.strchr(arg(0), arg(1)))
	case 0x1d, 0x1f:
		ret(libc.strrchr(arg(0), arg(1)))
	case 0x20:
		ret(libc.strpbrk(arg(0), arg(1)))
	case 0x21:
		ret(libc.strspn(arg(0), arg(1)))
	case 0x22:
		ret(libc.strcspn(arg(0), arg(1)))
	case 0x23:
		ret(libc.strtok(arg(0), arg(1)))
	case 0x24:
		ret(libc.strstr(arg(0), arg(1)))
	case 0x25:
		ret(libc.toupper(arg(0)))
	case 0x26:
		ret(libc.tolower(arg(0)))
	case 0x28:
		ret(libc.memset(arg(0), 0, arg(1)))
	case 0x29, 0x2d:
		ret(libc.memcmp(arg(0), arg(1), arg(2)))
	case 0x27:
		ret(libc.bcopy(arg(0), arg(1), arg(2)))
	case 0x2a:
		ret(libc.memcpy(arg(0), arg(1), arg(2)))
	case 0x2b:
		ret(libc.memset(arg(0), u8(arg(1)), arg(2)))
	case 0x2c:
		ret(libc.memmove(arg(0), arg(1), arg(2)))
	case 0x2e:
		ret(libc.memchr(arg(0), arg(1), arg(2)))
	case 0x2f:
		bios.rand_seed = bios.rand_seed * 0x41c64e6d + 0x3039
		ret((bios.rand_seed >> 16) & 0x7fff)
	case 0x30:
		bios.rand_seed = arg(0)
	case 0x31:
		libc.qsort(arg(0), arg(1), arg(2), arg(3))
	case 0x33:
		ret(libc.malloc(arg(0)))
	case 0x34:
		libc.free(arg(0))
	case 0x35:
		ret(libc.lsearch(arg(0), arg(1), arg(2), arg(3), arg(4)))
	case 0x36:
		ret(libc.bsearch(arg(0), arg(1), arg(2), arg(3), arg(4)))
	case 0x37:
		ret(libc.calloc(arg(0), arg(1)))
	case 0x38:
		ret(libc.realloc(arg(0), arg(1)))
	case 0x39:
		libc.init_heap(arg(0), arg(1))
	case 0x41, 0x42:
		ret(exec_load(cpu.mem_cstring(arg(0)), arg(1), fn == 0x42))
	case 0x43:
		exec(arg(0), arg(1), arg(2))
	case 0x44:
		// FlushCache: a program calls it when it has written code, its own
		// exception handler for one (plain_wanted).
	case 0x55, 0x56, 0x71, 0x72, 0x95:
	// _bu_init, _96_remove, _96_init and CdInitSubFunc: nothing to do.
	case 0x54:
		ret(1)
	case 0x3f:
		s := bios_format(cpu.mem_cstring(arg(0), 1024), 1)
		tty_write(s)
		ret(u32(len(s)))
	case 0x45:
		vectors_write()
	case 0x46, 0x47:
		gpu_image(arg(0), arg(1), arg(2), arg(3), arg(4))
	case 0x48:
		cpu.io_write(0x1f801814, arg(0), 4)
	case 0x49:
		gp0_write(arg(0))
		ret(0)
	case 0x4a:
		for i in 0 ..< arg(1) {gp0_write(cpu.r32(arg(0) + 4 * i))}
	case 0x4b:
		gpu_list(arg(0))
	case 0x4c:
		gpu_abort()
	case 0x4d:
		ret(cpu.io_read(0x1f801814, 4))
	case 0x4e:
		ret(gpu_sync())
	case 0x51:
		load_exec(cpu.mem_cstring(arg(0)), arg(1), arg(2))
	case 0x70:
		ret(1) // _bu_init
	case 0x9c:
		// SetConf(events, threads, stack top). The retail kernel rebuilds
		// itself with tables of the new sizes; the HLE tables are fixed,
		// so this only records the values for GetConf.
		if arg(0) > MAX_EVENTS || arg(1) > MAX_THREADS {
			fmt.eprintfln(
				"bios: SetConf(%d events, %d threads) beyond the %d and %d here",
				arg(0),
				arg(1),
				MAX_EVENTS,
				MAX_THREADS,
			)
		}
		cpu.w32(CONF + CONF_STACK, arg(2))
		cpu.w32(CONF + CONF_EVENTS, arg(0))
		cpu.w32(CONF + CONF_THREADS, arg(1))
	case 0x9d:
		// GetConf(&events, &threads, &stack top), stored in the retail order.
		cpu.w32(arg(2), cpu.r32(CONF + CONF_STACK))
		cpu.w32(arg(0), cpu.r32(CONF + CONF_EVENTS))
		cpu.w32(arg(1), cpu.r32(CONF + CONF_THREADS))
	case 0x78, 0x7c, 0x7e, 0x81:
		// CdAsyncSeekL, CdAsyncGetStatus, CdAsyncReadSector and
		// CdAsyncSetMode, done at once: the kernel's CD events are ready.
		if fn == 0x7e {cd_sectors(arg(0), bcd_lba(), arg(1))}
		if fn == 0x78 {bios.cd_async_at = cpu.r32(arg(0))}
		if fn == 0x7c {cpu.w8(arg(0), 0x02)}
		deliver_event(0xf0000003, 0x20)
		ret(1)
	case 0x90, 0x91, 0x92, 0x93, 0x96, 0x97, 0x98, 0x99, 0x9e, 0xa2, 0xa3:
		// The kernel's CD interrupt handlers and devices: the calls above
		// need none of them.
		ret(1)
	case 0x9f:
		set_mem_size(arg(0))
	case 0xa4:
		ret(cd_lba(cpu.mem_cstring(arg(0))))
	case 0xa5:
		ret(cd_sectors(arg(0), arg(1), arg(2)))
	case 0xa6:
		ret(0x02) // CdGetStatus: the motor on
	case 0xa7, 0xa8, 0xa9, 0xaa:
	// The card driver's own completion callbacks.
	case 0xaf, 0xb5 ..= 0xbf:
		ret(0)
	case 0xb4:
		ret(system_info(arg(0)))
	case 0xab, 0xac:
		// _card_info / _card_load: complete at once.
		card_info(arg(0))
		ret(1)
	case 0xad:
		// set_card_auto_format(flag): whether the retail card driver
		// formats an unformatted card when it reads one. The cards here
		// are files that card_info and the reads take as they are, so
		// the flag has nothing to steer.
	case:
		bios_unknown("A", fn)
	}
	plain_wanted(cpu.state.r[31])
}

@(private)
bcd_lba :: proc() -> u32 {
	d :: proc(v: u32) -> u32 {return (v >> 4 & 15) * 10 + v & 15}
	return (d(bios.cd_async_at) * 60 + d(bios.cd_async_at >> 8)) * 75 + d(bios.cd_async_at >> 16) - 150
}

// A(A4h) CdGetLbn(name).
@(private)
cd_lba :: proc(path: string) -> u32 {
	lba, _, ok := disc_find(cd_path(path) or_else path)
	return lba if ok else 0xffffffff
}

// A(14h) longjmp(buf, v): the program goes on where setjmp returned, under
// frames of its own that have no host frames to go back to.
@(private)
longjmp :: proc(buf, v: u32) {
	pc := jmpbuf_load(buf, v)
	if cpu.plain.on {
		cpu.plain_unwind(0, pc)
		return
	}
	if cpu.mod_depth > 0 || io.events_frozen || cpu.plain_never() {
		cpu.fatal("unimplemented BIOS A(14h) longjmp to %#08x: a jump back across host frames needs the plain interpreter", pc)
	}
	cpu.plain_takeover(pc, "longjmp")
}

// SetMemSize(megabytes), as the retail kernel's (PSone v4.5): 2 or 8 sets
// the memory controller's RAM window (1F801060h bits 8-10: 2 MB with the
// rest locked, or 8 MB, which is 2 MB mirrored) and the size word at
// 00000060h, and prints the change; any other size only prints that it must
// be 2 or 8. v0 is what printf leaves, as A(3Fh) here sets none.
set_mem_size :: proc(mb: u32) {
	RAM_SIZE :: 0x1f801060
	switch mb {
	case 2, 8:
		v := cpu.io_read(RAM_SIZE, 4) &~ 0x700
		cpu.io_write(RAM_SIZE, v | (0x300 if mb == 8 else 0), 4)
		cpu.w32(0x60, mb)
		fmt.eprintf("[printf] Change effective memory : %d MBytes\n", mb)
	case:
		fmt.eprint("[printf] Effective memory must be 2/8 MBytes\n")
	}
}

bios_b :: proc(fn: u32) {
	if to := table_patched(0xb0, fn); to != 0 {
		cpu.call(to)
		return
	}
	kernel_b(fn)
}

@(private)
kernel_b :: proc(fn: u32) {
	if .Bios in core.trace.active {
		core.tracef(.Bios, "B(%02xh) a0=%x a1=%x a2=%x ra=%x", fn, arg(0), arg(1), arg(2), cpu.state.r[31])
	}
	path := ""
	in_cd := false
	switch fn {
	case 0x32, 0x42:
		path, in_cd = cd_path(cpu.mem_cstring(arg(0)))
	case 0x33 ..= 0x36:
		in_cd = cd_owns(arg(0))
	}
	// Errors the calls themselves do not tell: a device that is not there and
	// a file that is not open.
	switch fn {
	case 0x32, 0x40 ..= 0x42, 0x44 ..= 0x46, 0x59:
		if !known_device(cpu.mem_cstring(arg(0))) {
			bios.last_error = E_NODEV
			ret(0xffffffff if fn == 0x32 else 0)
			return
		}
	case 0x33 ..= 0x37:
		if arg(0) >= FD_BASE && !in_cd && !card_owns(arg(0)) {
			bios.last_error = E_BADF
			ret(0xffffffff)
			return
		}
	}
	switch fn {
	case 0x00:
		ret(libc.alloc_kernel_memory(arg(0)))
	case 0x01:
		libc.free(arg(0)) // free_kernel_memory
	case 0x02:
		ret(timer_init(arg(0), arg(1), arg(2)))
	case 0x03:
		ret(timer_get(arg(0)))
	case 0x04, 0x05:
		ret(timer_irq(arg(0), fn == 0x04))
	case 0x06:
		ret(timer_restart(arg(0)))
	case 0x07:
		deliver_event(arg(0), arg(1))
		ret(1)
	case 0x08:
		ret(open_event(arg(0), arg(1), arg(2), arg(3)))
	case 0x09:
		close_event(arg(0))
		ret(1)
	case 0x0a:
		ret(wait_event(arg(0)))
	case 0x0b:
		ret(test_event(arg(0)))
	case 0x0c:
		set_event_status(arg(0), EV_ENABLED)
		ret(1)
	case 0x0d:
		set_event_status(arg(0), EV_DISABLED)
		ret(1)
	case 0x0e:
		ret(open_thread(arg(0), arg(1), arg(2)))
	case 0x0f:
		ret(close_thread(arg(0)))
	case 0x10:
		change_thread(arg(0))
	case 0x12:
		bios.pad_buf = {arg(0), arg(2)}
		bios.pad_read = true
		ret(1)
	case 0x13:
		sio0_start(true)
		ret(1)
	case 0x14:
		sio0_stop()
		ret(1)
	case 0x15:
		// InitPAD2(type, button word): only the two 6-button types start
		// the driver; anything else is refused.
		if arg(0) == 0x20000000 || arg(0) == 0x20000001 {
			bios.pad_word = arg(1)
			bios.pad_read = true
			sio0_start(true)
			ret(2)
		} else {
			ret(0)
		}
	case 0x16:
		// PAD_dr, also stored where B(15h) asked.
		v := pad_dr()
		if bios.pad_word != 0 {
			cpu.w32(bios.pad_word, v)
		}
		ret(v)
	case 0x17:
		// ReturnFromException. The handler still returns normally here;
		// deliver_irq then skips the rest of the chains and the hook. Code
		// that jumped to what made the call must not go on (cpu.no_returns).
		if cpu.plain.on {
			plain_return_from_exception()
			return
		}
		cpu.no_returns += 1
		if io.irq_regs.in_handler {
			bios.rfe = true
		}
	case 0x18:
		// SetDefaultExitFromException: the retail default exit buffer
		// returns through ReturnFromException, which is what no hook
		// does here.
		bios.hook = 0
	case 0x19:
		bios.hook = arg(0)
		hook_wanted(cpu.state.r[31])
	case 0x20:
		undeliver_event(arg(0), arg(1))
	case 0x32:
		ret(cd_open(path) if in_cd else card_open(cpu.mem_cstring(arg(0)), arg(1)))
	case 0x33:
		ret(cd_seek(arg(0), arg(1), arg(2)) if in_cd else card_seek(arg(0), arg(1), arg(2)))
	case 0x34:
		ret(cd_read(arg(0), arg(1), arg(2)) if in_cd else card_rw(arg(0), arg(1), arg(2), false))
	case 0x35:
		if arg(0) < FD_BASE {
			for i in 0 ..< min(arg(2), cpu.RAM_SIZE) {tty_put(cpu.r8(arg(1) + i))}
			ret(arg(2))
		} else {
			ret(0xffffffff if in_cd else card_rw(arg(0), arg(1), arg(2), true))
		}
	case 0x36:
		ret(cd_close(arg(0)) if in_cd else arg(0) if arg(0) < FD_BASE else card_close(arg(0)))
	case 0x37:
		// ioctl(fd, cmd, arg): the console takes its settings.
		ret(1 if arg(0) < FD_BASE else 0xffffffff)
	case 0x39:
		ret(1 if arg(0) < FD_BASE else 0) // isatty
	case 0x3a, 0x3c:
		ret(0xffffffff) // getc, getchar: nobody types
	case 0x3b, 0x3d:
		tty_put(u8(arg(0))) // putc, putchar
		ret(arg(0) & 0xff)
	case 0x3e:
		cpu.w8(arg(0), 0) // gets: an empty line
		ret(arg(0))
	case 0x3f:
		tty_write(arg(0) == 0 ? "<NULL>" : cpu.mem_cstring(arg(0), 1024))
		tty_put('\n')
	case 0x40:
		ret(cd_chdir(cpu.mem_cstring(arg(0))))
	case 0x41:
		ret(card_format_device(cpu.mem_cstring(arg(0))))
	case 0x42:
		bios.searching_cd = in_cd
		ret(cd_nextfile(arg(1), true, path) if in_cd else card_nextfile(arg(1), true, cpu.mem_cstring(arg(0))))
	case 0x43:
		ret(cd_nextfile(arg(0), false) if bios.searching_cd else card_nextfile(arg(0), false))
	case 0x44:
		ret(card_rename(cpu.mem_cstring(arg(0)), cpu.mem_cstring(arg(1))))
	case 0x45:
		ret(card_erase(cpu.mem_cstring(arg(0))))
	case 0x46:
		ret(card_undelete(cpu.mem_cstring(arg(0))))
	case 0x47, 0x48:
		// AddDrv, DelDrv: a device of the program's own (PsyQ's sio and the
		// debug station's) is accepted and never called.
		ret(1)
	case 0x49:
		tty_write("\tcdrom:\tCD-ROM\n\tbu:\tMEMORY CARD\n")
	case 0x4a, 0x50:
		ret(1) // InitCARD, allow_new_card
	case 0x4b:
		sio0_start(false)
		ret(1)
	case 0x4c:
		sio0_stop()
		ret(1)
	case 0x4d:
		// _card_info_subfunc: what A(ABh) _card_info starts.
		card_info(arg(0))
		ret(1)
	case 0x4e, 0x4f:
		ret(card_sector(arg(0), arg(1), arg(2), fn == 0x4e))
	case 0x51:
		ret(krom_address(arg(0)))
	case 0x53:
		ret(krom_offset(arg(0)))
	case 0x54:
		ret(bios.last_error)
	case 0x55:
		// ferror(fd): only the last error is kept.
		if arg(0) >= FD_BASE && !cd_owns(arg(0)) && !card_owns(arg(0)) {
			bios.last_error = E_BADF
			ret(0xffffffff)
		} else {
			ret(bios.last_error)
		}
	case 0x58:
		ret(bios.last_card_port)
	case 0x59:
		// testdevice(name).
		_, cd := cd_path(cpu.mem_cstring(arg(0)))
		ret(1 if cd || card_bu_port(cpu.mem_cstring(arg(0))) else 0)
	case 0x5c, 0x5d:
		ret(1) // _card_status, _card_wait: idle, every operation is done
	case 0x56:
		ret(C0_TABLE)
	case 0x57:
		ret(B0_TABLE)
	case 0x5b:
		// ChangeClearPad(flag): returns the old flag.
		ret(u32(bios.pad_ack))
		bios.pad_ack = arg(0) != 0
	case:
		bios_unknown("B", fn)
	}
	plain_wanted(cpu.state.r[31])
}

bios_c :: proc(fn: u32) {
	if to := table_patched(0xc0, fn); to != 0 {
		cpu.call(to)
		return
	}
	kernel_c(fn)
}

@(private)
kernel_c :: proc(fn: u32) {
	if .Bios in core.trace.active {
		core.tracef(.Bios, "C(%02xh) a0=%x a1=%x a2=%x ra=%x", fn, arg(0), arg(1), arg(2), cpu.state.r[31])
	}
	switch fn {
	case 0x02:
		int_chain_enqueue(arg(0), arg(1))
		ret(0)
	case 0x03:
		ret(int_chain_dequeue(arg(0), arg(1)))
	case 0x04, 0x05:
		ret(free_slot(fn == 0x05))
	case 0x07:
		vectors_write()
	case 0x0d:
		// SetIrqAutoAck(irq, flag): returns the old flag.
		if n := arg(0); n < len(bios.irq_ack) {
			ret(u32(bios.irq_ack[n]))
			bios.irq_ack[n] = arg(1) != 0
		} else {
			ret(0)
		}
	case 0x1a:
		bios.card_find = arg(0)
	case 0x12, 0x13, 0x15, 0x16, 0x17, 0x18, 0x1b, 0x1c:
		// The kernel's own set-up of its files, its console's input ring and
		// the A table: done by the host.
		ret(0)
	case 0x1d:
		ret(bios.card_find)
	case 0x00, 0x01, 0x0c:
		// EnqueueTimerAndVblankIrqs, EnqueueSyscallHandler and
		// InitDefInt: the kernel's own handlers on its chains. The HLE runs
		// those handlers host side, so there is nothing to enqueue.
		ret(0)
	case 0x08:
		libc.sys_init_memory(arg(0), arg(1))
	case 0x0a:
		// ChangeClearRCnt(t, flag): returns the old flag.
		if t := arg(0); t < len(bios.rcnt_ack) {
			ret(u32(bios.rcnt_ack[t]))
			bios.rcnt_ack[t] = arg(1) != 0
		} else {
			ret(0)
		}
	case:
		bios_unknown("C", fn)
	}
	plain_wanted(cpu.state.r[31])
}

// C(04h) get_free_EvCB_slot and C(05h) get_free_TCB_slot; -1 none.
@(private)
free_slot :: proc(thread: bool) -> u32 {
	if thread {
		for i in 0 ..< thread_count() {
			if cpu.r32(tcb(i) + TCB_STATUS) == TCB_FREE {return u32(i)}
		}
	} else {
		for e, i in events_tab {
			if e.status == 0 {return u32(i)}
		}
	}
	return 0xffffffff
}

// The program's own function in a table entry, as a call through the vector
// jumps to; 0 where the kernel's still stands. Under the plain interpreter
// the vectors look themselves.
@(private)
table_patched :: proc(vector, fn: u32) -> u32 {
	if cpu.plain.on {return 0}
	to := plain_table(vector, fn)
	return to if to & 3 == 0 && cpu.is_ram_addr(to) && to & 0x1fffff >= 0x500 else 0
}

// A call to a table entry's stub (TABLE_STUBS): the function it names, with
// t1 set as the stub sets it. Without run, only whether addr is a stub.
bios_entry :: proc(addr: u32, run: bool) -> bool {
	if a := (addr & 0x1fffffff) - A0_STUBS; a < 8 * A0_ENTRIES && a & 7 == 0 {
		if run {
			cpu.state.r[9] = a / 8
			kernel_a(a / 8)
		}
		return true
	}
	off := (addr & 0x1fffffff) - TABLE_STUBS
	if off >= 8 * (B0_ENTRIES + C0_ENTRIES) || off & 7 != 0 {
		return false
	}
	if !run {
		return true
	}
	n := off / 8
	if n < B0_ENTRIES {
		cpu.state.r[9] = n
		kernel_b(n)
	} else {
		cpu.state.r[9] = n - B0_ENTRIES
		kernel_c(n - B0_ENTRIES)
	}
	return true
}

// syscall with a0 of 3 or more, as the retail kernel's handler does it.
// 3 is ChangeThreadSubFunction(tcb), the thread switch under ChangeTh
// (B 10h), which makes a1 the running TCB. A TCB of the table switches as
// ChangeTh does; retail would load registers from any other address, which
// here returns 1 and stays on the running thread. Anything higher delivers
// class 0xf0000010 spec 0x4000.
bios_syscall :: proc() {
	if arg(0) == 3 {
		if i := tcb_slot(arg(1)); i >= 0 {
			change_thread(u32(i))
			return
		}
		if !bios.tcb_warn {
			fmt.eprintfln("bios: syscall 3 to %#x, not a TCB; staying on the running thread", arg(1))
			bios.tcb_warn = true
		}
		ret(1)
		return
	}
	deliver_event(0xf0000010, 0x4000)
}

// The A functions the retail kernel's C(1Ch) AdjustA0Table points at B
// functions during boot: A 00-09 (open to putc) are B 32-3B, A 3B-3E
// (getchar to puts) are B 3C-3F. 0 = not redirected.
@(private, rodata)
a0_from_b0 := [0x3f]u8 {
	0x00 = 0x32,
	0x01 = 0x33,
	0x02 = 0x34,
	0x03 = 0x35,
	0x04 = 0x36,
	0x05 = 0x37,
	0x06 = 0x38,
	0x07 = 0x39,
	0x08 = 0x3a,
	0x09 = 0x3b,
	0x3b = 0x3c,
	0x3c = 0x3d,
	0x3d = 0x3e,
	0x3e = 0x3f,
}

// Table entries that never return on the retail kernel: each is a stub that
// loads its own number and jumps to its table's vector, which dispatches
// straight back to the stub. Listed by the PS1 BIOS index (v4.5 retail
// kernel):
//   awk -F'\t' '$12 ~ /hangs:/ {print $1, $2}' bios-index/ps1/index.tsv
@(private)
A0_HANGS :: bit_set[0x3a ..= 0xa1; u128]{0x3a, 0x40, 0x4f, 0x50, 0x52, 0x53, 0x9a, 0x9b, 0xa1}
@(private)
B0_HANGS :: bit_set[0x1a ..= 0x5a; u128] {
	0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x21, 0x22, 0x23, 0x2a, 0x2b, 0x52, 0x5a,
}
@(private)
C0_HANGS :: bit_set[0x0b ..= 0x0b; u128]{0x0b}

// Whether table(fn) is one of those stubs. fn comes from the guest and can
// lie outside a set's range, where `in` alone is not defined; the range is
// tested first.
hangs_on_retail :: proc(table: string, fn: u32) -> bool {
	switch table {
	case "A":
		return fn >= 0x3a && fn <= 0xa1 && int(fn) in A0_HANGS
	case "B":
		return fn >= 0x1a && fn <= 0x5a && int(fn) in B0_HANGS
	case "C":
		return fn == 0x0b && int(fn) in C0_HANGS
	}
	return false
}

// Table entries the retail kernel points at a bare `jr ra; move v0, zero`
// (A: 0xbfc06fdc, C: 0x35a4): they return 0 and touch nothing else. Listed
// by the PS1 BIOS index (v4.5 retail kernel):
//   awk -F'\t' '$5 == "0xbfc06fdc" || $5 == "0x000035a4" {print $1, $2}' bios-index/ps1/index.tsv
@(private)
A0_RETURN_0 :: bit_set[0x57 ..= 0xb3; u128] {
	0x57, 0x58, 0x59, 0x5a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x79, 0x7a, 0x7b,
	0x7d, 0x7f, 0x80, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a,
	0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0xb0, 0xb1, 0xb3,
}
@(private)
C0_RETURN_0 :: bit_set[0x0e ..= 0x14; u128]{0x0e, 0x0f, 0x10, 0x11, 0x14}

// Whether table(fn) is one of those stubs. fn comes from the guest and can
// lie outside a set's range, where `in` alone is not defined; the range is
// tested first.
returns_0_on_retail :: proc(table: string, fn: u32) -> bool {
	switch table {
	case "A":
		return fn >= 0x57 && fn <= 0xb3 && int(fn) in A0_RETURN_0
	case "C":
		return fn >= 0x0e && fn <= 0x14 && int(fn) in C0_RETURN_0
	}
	return false
}

// Whether an unhandled table(fn) never returns on retail: one that hangs or
// faults there, a longjmp (A 14h, which A B2h calls, as C 19h calls A B2h), exit
// (B 38h, which ends in the hang A 3Ah) or the reboot (A A0h).
@(private)
never_returns :: proc(table: string, fn: u32) -> bool {
	if hangs_on_retail(table, fn) {return true}
	switch table {
	case "A":
		switch fn {
		case 0x0b, 0x32, 0x14, 0xa0, 0xb2:
			return true
		}
	case "B":
		return fn == 0x38
	case "C":
		return fn == 0x19
	}
	return false
}

// A call the HLE BIOS does not handle stops the game, except under COMPAT,
// where it returns 0. One the retail kernel sends to a return-0 stub returns
// 0 silently, as retail does, and is not counted. One that hangs on the
// retail kernel says so: the game was never meant to get there.
@(private)
bios_unknown :: proc(table: string, fn: u32) {
	if returns_0_on_retail(table, fn) {
		ret(0)
		return
	}
	kind := core.Compat_Call.Bios_A
	switch table {
	case "B": kind = .Bios_B
	case "C": kind = .Bios_C
	}
	// ra is the game's call: the library stub that jumps here leaves it.
	if core.compat_unknown(kind, fn, ra = cpu.state.r[31]) {
		if never_returns(table, fn) {cpu.no_returns += 1}
		ret(0)
		return
	}
	if hangs_on_retail(table, fn) {
		cpu.fatal("BIOS %s(%02xh) hangs on retail (ra %#08x)", table, fn, cpu.state.r[31])
	}
	if table == "A" {
		switch fn {
		case 0x0b, 0x32:
			cpu.fatal("unimplemented BIOS A(%02xh): it uses the FPU the console lacks, so it faults on retail too (ra %#08x)", fn, cpu.state.r[31])
		}
	}
	cpu.fatal("unimplemented BIOS %s(%02xh) (ra %#08x)", table, fn, cpu.state.r[31])
}

@(private)
bios_setjmp :: proc(buf: u32) {
	cpu.w32(buf, cpu.state.r[31])
	cpu.w32(buf + 4, cpu.state.r[29])
	cpu.w32(buf + 8, cpu.state.r[30])
	for i in u32(0) ..< 8 {
		cpu.w32(buf + 12 + i * 4, cpu.state.r[16 + i])
	}
	cpu.w32(buf + 44, cpu.state.r[28])
	ret(0)
}

// GetC0Table/GetB0Table, at the retail kernel's addresses. PsyQ libraries
// patch kernel code reached through two entries, at fixed offsets: the
// exception handler (C0 06h) and the pad and card driver (B0 5Bh,
// ChangeClearPad), up to 0x198c bytes past it. Both point at kernel RAM
// kept free for those patches; the HLE BIOS never executes that code.
// Every other entry the retail kernel sets points at a stub of its own
// (TABLE_STUBS); the ones it leaves 0 (B0_UNSET) stay 0.
@(private)
C0_TABLE :: 0x674
@(private)
B0_TABLE :: 0x874
@(private)
A0_TABLE :: 0x200
@(private)
A0_ENTRIES :: 0xc0
@(private)
B0_ENTRIES :: 0x60
@(private)
C0_ENTRIES :: 0x1e
// The B0 entries the retail kernel leaves 0. Every C0 entry is set.
@(private)
B0_UNSET :: bit_set[0 ..< B0_ENTRIES; u128] {
	0x11, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2c, 0x2d, 0x2e, 0x2f, 0x30, 0x31, 0x5e, 0x5f,
}
@(private)
EXC_HANDLER :: 0xc80
@(private)
PAD_DRIVER :: 0x4000
// The RAM kept free behind PAD_DRIVER for those patches.
@(private)
PAD_DRIVER_SIZE :: 0x198c

// Offsets into the pad driver that libpad takes. It calls the first three
// through pointers: setPadOutputData(buf1, n1, buf2, n2), and the start and
// stop of pad reading. _remove_ChgclrPAD zeroes 9 words at the last, the
// handler's vblank acknowledge; a nonzero word stands in for that code.
@(private)
PAD_SET_OUTPUT :: 0x7a0
@(private)
PAD_READ_START :: 0x884
@(private)
PAD_READ_STOP :: 0x894
@(private)
PAD_ACK_CODE :: 0x62c

// The retail exception vector: lui k0, 0; addiu k0, k0, EXC_HANDLER; jr k0;
// nop. Games copy it until the nop, and test the halfword at 0x86. The
// retail kernel writes it at 0x00 as well.
@(private)
EXC_VECTOR :: [4]u32{0x3c1a0000, 0x275a0000 | EXC_HANDLER, 0x03400008, 0}

// Device control block table (pointer at 0x150, byte size at 0x154). PsyQ's
// firstfile() looks up the "bu" device here and patches its handler; the
// HLE file functions never call through it, so one named entry is enough.
@(private)
FAKE_DCB_TABLE :: 0x3000

@(private)
DCB_SIZE :: 0x50

// The kernel's exception stack, at the retail top: the exception handler
// walks the SysEnqIntRP chains on it, not on the interrupted code's stack,
// which may be a game's 1 KB scratchpad stack with no room left below its
// sp (Driver 2's pad and card handler wrote past 0x1f800000).
@(private)
EXC_STACK_TOP :: 0x85d8
@(private)
EXC_STACK_SIZE :: 0x400

// The stack top GetConf reports until SetConf: the retail default.
STACK_TOP :: 0x801fff00

// The B0 entries' stubs, then the C0 entries', 8 bytes each: j 0xb0 (or
// 0xc0) with t1 = the function number in the delay slot, so a call through
// the table reaches the same function as a call to the vector. bios_entry
// runs such a call without interpreting the stub.
@(private)
TABLE_STUBS :: FAKE_DCB_TABLE + 0x100

// The A0 entries' stubs, after KERNEL_EXEC.
@(private)
A0_STUBS :: 0x3900

// The word bios_init puts in a table's entry fn, by its vector.
@(private)
table_entry :: proc(vector, fn: u32) -> u32 {
	switch vector {
	case 0xa0: return CONF_CODE if fn == (CONF_CODE_PTR - A0_TABLE) / 4 else A0_STUBS + 8 * fn
	case 0xb0:
		if int(fn) in B0_UNSET {return 0}
		return PAD_DRIVER if fn == 0x5b else TABLE_STUBS + 8 * fn
	}
	return EXC_HANDLER if fn == 0x06 else TABLE_STUBS + 8 * (B0_ENTRIES + fn)
}

// The exception vector, at 0x80 and at 0 as the retail kernel writes it
// (C 07h InstallExceptionHandlers, A 45h).
@(private)
vectors_write :: proc() {
	vector := EXC_VECTOR
	for w, k in vector {
		cpu.w32(0x00 + 4 * u32(k), w)
		cpu.w32(0x80 + 4 * u32(k), w)
	}
}

// SetConf's counts and stack top, at the retail address: threads, events,
// stack top. Games that set them without SetConf (MGS1) find the address in
// the kernel's code: [0x474] points at the two instructions that store the
// stack top, lui at, hi; sw a2, lo(at), and the counts sit 8 bytes before
// that address. CONF_CODE holds those two instructions.
@(private)
CONF :: 0xb940
@(private)
CONF_THREADS :: 0
@(private)
CONF_EVENTS :: 4
@(private)
CONF_STACK :: 8
@(private)
CONF_CODE :: TABLE_STUBS + 8 * (B0_ENTRIES + C0_ENTRIES)
@(private)
CONF_CODE_PTR :: 0x474

// Kernel RAM the HLE BIOS fixes, from 0x3000: the DCB table and the stubs
// to 0x34f0, the SetConf code words (CONF_CODE) to 0x34f8, KERNEL_EXEC
// (exec.odin) at 0x3800, PAD_DRIVER at 0x4000 to 0x598c, the exception
// stack (EXC_STACK_TOP) at 0x81d8-0x85d7, strtok's buffer and
// pointer (libc) at 0x9030-0x9133, SetConf's words (CONF) at 0xb940-0xb94b,
// and the thread tables (PCB, TCB_ARRAY) at 0xe000-0xec10, in the
// 0xe000-0xffff heap the retail kernel allocates them from.
#assert(PAD_DRIVER + PAD_DRIVER_SIZE <= EXC_STACK_TOP - EXC_STACK_SIZE && EXC_STACK_TOP <= 0x9030)
#assert(CONF_CODE + 8 <= KERNEL_EXEC && KERNEL_EXEC + EXEC_HEADER_SIZE <= A0_STUBS)
#assert(A0_STUBS + 8 * A0_ENTRIES <= PAD_DRIVER)
#assert(EXC_HANDLER == cpu.PLAIN_KERNEL_HANDLER)
#assert(PCB >= 0xe000 && TCB_ARRAY + MAX_THREADS * TCB_SIZE <= 0x10000)

bios_init :: proc() {
	vectors_write()
	rom_init()
	for n in u32(0) ..< A0_ENTRIES {
		cpu.w32(A0_TABLE + 4 * n, table_entry(0xa0, n))
		cpu.w32(A0_STUBS + 8 * n, 0x08000028) // j 0xa0
		cpu.w32(A0_STUBS + 8 * n + 4, 0x24090000 | n)
	}
	for n in u32(0) ..< B0_ENTRIES + C0_ENTRIES {
		stub := TABLE_STUBS + 8 * n
		if n < B0_ENTRIES {
			if int(n) in B0_UNSET {
				cpu.w32(B0_TABLE + 4 * n, 0)
				continue
			}
			cpu.w32(B0_TABLE + 4 * n, stub)
			cpu.w32(stub, 0x0800002c) // j 0xb0
			cpu.w32(stub + 4, 0x24090000 | n) // addiu t1, zero, n
		} else {
			cpu.w32(C0_TABLE + 4 * (n - B0_ENTRIES), stub)
			cpu.w32(stub, 0x08000030) // j 0xc0
			cpu.w32(stub + 4, 0x24090000 | (n - B0_ENTRIES))
		}
	}
	cpu.w32(C0_TABLE + 0x06 * 4, EXC_HANDLER)
	cpu.w32(B0_TABLE + 0x5b * 4, PAD_DRIVER)
	cpu.w32(PAD_DRIVER + PAD_ACK_CODE, 0x3c011f80) // lui at, 0x1f80
	cpu.register_funcs(
		{
			{PAD_DRIVER + PAD_SET_OUTPUT, proc() {}},
			{PAD_DRIVER + PAD_READ_START, proc() {bios.pad_read = true}},
			{PAD_DRIVER + PAD_READ_STOP, proc() {bios.pad_read = false}},
		},
	)
	libc.memset(FAKE_DCB_TABLE, 0, DCB_SIZE + 4)
	copy(cpu.mem_slice(FAKE_DCB_TABLE + DCB_SIZE, 3), "bu\x00")
	cpu.w32(FAKE_DCB_TABLE, FAKE_DCB_TABLE + DCB_SIZE)
	cpu.w32(0x150, FAKE_DCB_TABLE)
	cpu.w32(0x154, DCB_SIZE)
	cpu.w32(0x108, KSEG1 | PCB)
	cpu.w32(0x10c, 4)
	cpu.w32(0x110, KSEG1 | TCB_ARRAY)
	cpu.w32(0x114, MAX_THREADS * TCB_SIZE)
	libc.memset(EXCB, 0, EXCB_SIZE)
	cpu.w32(0x100, KSEG1 | EXCB)
	cpu.w32(0x104, EXCB_SIZE)
	// Retail boots with the kernel heap at 0xa000e000 and allocates its
	// tables from it; here they are fixed, and the heap is what they leave.
	libc.sys_init_memory(KSEG1 | KERNEL_HEAP, 0x10000 - KERNEL_HEAP)
	bios.rcnt_ack = {0 ..< len(bios.rcnt_ack) = true}
	conf: u32 = KSEG1 | (CONF + CONF_STACK)
	hi := (conf + 0x8000) >> 16
	cpu.w32(CONF_CODE, 0x3c010000 | hi) // lui at, hi
	cpu.w32(CONF_CODE + 4, 0xac260000 | (conf & 0xffff)) // sw a2, lo(at)
	cpu.w32(CONF_CODE_PTR, CONF_CODE)
	cpu.w32(CONF + CONF_THREADS, MAX_THREADS)
	cpu.w32(CONF + CONF_EVENTS, MAX_EVENTS)
	cpu.w32(CONF + CONF_STACK, STACK_TOP)
	threads_init()
}

// ---------------------------------------------------------------- events

@(private)
EV_DISABLED :: 0x1000
@(private)
EV_ENABLED :: 0x2000
@(private)
EV_READY :: 0x4000
@(private)
EV_MODE_CALLBACK :: 0x1000
@(private)
EV_MODE_READY :: 0x2000

@(private)
Bios_Event :: struct {
	class, spec, mode, status, func: u32,
}

@(private)
MAX_EVENTS :: 32

@(private)
events_tab: [MAX_EVENTS]Bios_Event

@(private)
event_slot :: proc(h: u32) -> ^Bios_Event {
	i := h & 0xffff
	if h & 0xffff0000 != 0xf1000000 || i >= MAX_EVENTS || events_tab[i].status == 0 {
		return nil
	}
	return &events_tab[i]
}

@(private)
open_event :: proc(class, spec, mode, func: u32) -> u32 {
	for &e, i in events_tab {
		if e.status == 0 {
			e = {class, spec, mode, EV_DISABLED, func}
			return 0xf1000000 | u32(i)
		}
	}
	fmt.eprintfln("bios: event table full (class %#x spec %#x)", class, spec)
	return 0xffffffff
}

@(private)
// CloseEvent, EnableEvent and DisableEvent return 1 whatever the handle,
// as on the retail kernel.
close_event :: proc(h: u32) {
	if e := event_slot(h); e != nil {
		e^ = {}
	}
}

@(private)
set_event_status :: proc(h, status: u32) {
	if e := event_slot(h); e != nil {
		e.status = status
	}
}

@(private)
test_event :: proc(h: u32) -> u32 {
	e := event_slot(h)
	if e == nil || e.status != EV_READY {
		return 0
	}
	e.status = EV_ENABLED
	return 1
}

// WaitEvent: 0 for a disabled event, else run time forward (and with it the
// interrupts that deliver events) until it is ready, then take it back to
// enabled. A callback event never becomes ready, so waiting on one hangs, as
// on hardware. The wait gives up with 0 when the event stops being enabled
// or time cannot advance (frozen for a checkpoint pass). With interrupts
// blocked (SR IE off, or inside a handler) hardware also hangs on an event
// only an IRQ readies; here that would freeze the window, so after
// WAIT_BLOCKED_CYCLES of device events alone it gives up with 0.
@(private)
wait_event :: proc(h: u32) -> u32 {
	e := event_slot(h)
	if e == nil {
		return 0
	}
	if cpu.plain.on && e.status == EV_ENABLED {
		// The console waits with interrupts on: so does the program here.
		cpu.plain_again()
		return h
	}
	blocked_since := cpu.state.cycles
	for e.status == EV_ENABLED {
		if cpu.next_event == io.EVENT_OFF {
			return 0
		}
		if cpu.cop0.sr & 0x401 == 0x401 && !io.irq_regs.in_handler {
			blocked_since = cpu.state.cycles
		} else if cpu.state.cycles - blocked_since >= WAIT_BLOCKED_CYCLES {
			fmt.eprintfln("bios: WaitEvent(%#x) with interrupts blocked never became ready", h)
			return 0
		}
		cpu.state.cycles = max(cpu.state.cycles, cpu.next_event)
		// The registers are the call's still: a state taken here makes it
		// again, B(0Ah) by the vector.
		if cpu.state.r[9] == 0x0a && cpu.state.r[4] == h {cpu.event_pc = 0xb0}
		io.run_events()
	}
	if e.status != EV_READY {
		return 0
	}
	e.status = EV_ENABLED
	return 1
}

// One second: device events (memory card, CD) still ready events while
// interrupts are blocked, and finish well within it.
@(private)
WAIT_BLOCKED_CYCLES :: io.CPU_HZ

// An enabled event whose class and spec both equal the delivered ones fires:
// mode 0x2000 marks it ready, mode 0x1000 calls its function if it has one.
deliver_event :: proc(class, spec: u32) {
	for &e in events_tab {
		if e.status != EV_ENABLED || e.class != class || e.spec != spec {
			continue
		}
		switch e.mode {
		case EV_MODE_READY:
			e.status = EV_READY
		case EV_MODE_CALLBACK:
			if e.func != 0 {
				hle_call(e.func)
			}
		}
	}
}

// UnDeliverEvent: a ready mode 0x2000 event of this class and spec goes
// back to enabled. v0 is left as it was; the retail kernel leaves a
// pointer into its event table there.
@(private)
undeliver_event :: proc(class, spec: u32) {
	for &e in events_tab {
		if e.status == EV_READY && e.mode == EV_MODE_READY && e.class == class && e.spec == spec {
			e.status = EV_ENABLED
		}
	}
}

// Call guest code from HLE without disturbing the caller's registers.
@(private)
hle_call :: proc(addr: u32) {
	saved := cpu.state
	cpu.call_callback(addr)
	cycles := cpu.state.cycles
	cpu.state = saved
	cpu.state.cycles = cycles
}

// ---------------------------------------------------------------- interrupts

// Run the game's interrupt handler the way the BIOS would: switch to the
// registers saved by setjmp in the HookEntryInt buffer and enter the code that
// follows that setjmp's "returned nonzero" branch. libetc places a call to its
// dispatcher (trapIntr) there; on hardware that dispatcher ends in
// ReturnFromException, which only flags the end here, so it simply returns.
// The hook is skipped when a chain handler ended the exception first.
deliver_irq :: proc() {
	if cpu.plain.on {
		cpu.plain.irq = true
		return
	}
	target: u32 = 0
	if bios.hook != 0 {
		target = hook_target(cpu.r32(bios.hook))
	}
	if .Irq in core.trace.active {
		core.tracef(.Irq, "deliver stat=%x mask=%x hook=%x", io.irq_regs.stat, io.irq_regs.mask, target)
	}
	saved_cpu := cpu.state
	saved_sr := cpu.cop0.sr
	saved_no_returns := cpu.no_returns
	// Exception entry: push the interrupt-enable stack, disabling interrupts.
	cpu.cop0.sr = (cpu.cop0.sr & ~u32(0x3f)) | ((cpu.cop0.sr << 2) & 0x3c)
	io.irq_regs.in_handler = true
	bios.rfe = false
	// The BIOS saves the interrupted registers, then walks the chains on its
	// own exception stack (retail and OpenBIOS alike: OpenBIOS ROM +0x20790
	// loads sp from its exception stack word before the walk). gp stays the
	// game's; the hook below takes the jump buffer's sp, and saved_cpu puts
	// the interrupted sp back.
	cpu.state.r[29] = 0x80000000 | EXC_STACK_TOP
	run_int_chains()
	if target != 0 && !bios.rfe {
		buf := bios.hook
		cpu.state.r[29] = cpu.r32(buf + 4)
		cpu.state.r[30] = cpu.r32(buf + 8)
		for i in u32(0) ..< 8 {
			cpu.state.r[16 + i] = cpu.r32(buf + 12 + i * 4)
		}
		cpu.state.r[28] = cpu.r32(buf + 44)
		cpu.state.r[2] = 1
		cpu.call_callback(target)
	}
	io.irq_regs.in_handler = false
	bios.rfe = false
	cycles := cpu.state.cycles
	cpu.state = saved_cpu
	cpu.state.cycles = cycles
	cpu.cop0.sr = saved_sr
	// The handler's ReturnFromException does not end the interrupted code.
	cpu.no_returns = saved_no_returns
	preempt()
}

// SysEnqIntRP chains, highest priority (0) first. Each element is
// {next, second, first, unused}: first() runs on every interrupt and, when it
// returns nonzero, second(result) runs. libpad polls the pad from one. The
// kernel's own handlers, enqueued at boot, sit at the tails: the root counter
// ones in chain 1, the IRQ event one in chain 3. ReturnFromException in any
// handler ends the walk.
@(private)
run_int_chains :: proc(all := true) {
	for pri in u32(0) ..< INT_CHAINS {
		e := cpu.r32(int_chain_head(pri))
		for guard := 0; e != 0 && guard < 64; guard += 1 {
			first := cpu.r32(e + 8)
			second := cpu.r32(e + 4)
			next := cpu.r32(e)
			if first != 0 {
				cpu.call_callback(first)
				if v := cpu.state.r[2]; v != 0 && second != 0 && !bios.rfe {
					cpu.state.r[4] = v
					cpu.call_callback(second)
				}
				if bios.rfe {
					return
				}
			}
			e = next
		}
		if !all {continue}
		switch pri {
		case 1:
			rcnt_irqs()
		case 2:
			sio0_irq()
		case 3:
			irq_events()
		}
		if bios.rfe {
			return
		}
	}
}

// IRQ bits of root counters 0-2 and vblank (counter 3).
@(private)
RCNT_IRQS :: [4]u32{4, 5, 6, 0}

// The kernel's root counter handlers, vblank first, then timers 2, 1, 0:
// each pending one delivers event 0xf2000000+n spec 2 and, with
// ChangeClearRCnt's flag set, acknowledges the IRQ and ends the exception.
@(private)
rcnt_irqs :: proc() {
	irqs := RCNT_IRQS
	for n := 3; n >= 0; n -= 1 {
		bit := u32(1) << irqs[n]
		if io.irq_regs.stat & io.irq_regs.mask & bit == 0 {
			continue
		}
		deliver_event(0xf2000000 + u32(n), 2)
		if bios.rcnt_ack[n] {
			io.irq_regs.stat &~= bit
			bios.rfe = true
			return
		}
	}
}

// StartPAD and StartCARD enqueue the pad driver's vblank handler in chain 2
// and hand the vblank acknowledge from the root counter handler to it;
// StartPAD also acknowledges a pending vblank. StopPAD and StopCARD undo
// both. The handler sits at the tail of chain 2 here, behind any element
// the game enqueued before it.
@(private)
sio0_start :: proc(ack_vblank: bool) {
	if ack_vblank {
		io.irq_regs.stat &~= 1
	}
	io.irq_regs.mask |= 1
	bios.sio0 = true
	bios.pad_ack = true
	bios.rcnt_ack[3] = false
}

@(private)
sio0_stop :: proc() {
	bios.sio0 = false
	bios.rcnt_ack[3] = true
}

// The pad driver's vblank handler: the pads themselves are read by the
// host every vblank (bios_pad_vblank), so only the acknowledge is left,
// unless ChangeClearPad or _remove_ChgclrPAD turned it off.
@(private)
sio0_irq :: proc() {
	if !bios.sio0 || io.irq_regs.stat & io.irq_regs.mask & 1 == 0 {
		return
	}
	if bios.pad_ack && cpu.r32(PAD_DRIVER + PAD_ACK_CODE) != 0 {
		io.irq_regs.stat &~= 1
	}
}

// IRQ number and event class of the kernel's IRQ event handler, in its
// order. Timer 2 delivers timer 1's class, as on the retail kernel.
@(private)
IRQ_EVENTS :: [11][2]u32 {
	{2, 0xf0000003},
	{9, 0xf0000009},
	{1, 0xf0000002},
	{10, 0xf000000a},
	{8, 0xf000000b},
	{0, 0xf0000001},
	{4, 0xf0000005},
	{5, 0xf0000006},
	{6, 0xf0000006},
	{7, 0xf0000008},
	{3, 0xf0000004},
}

// Each pending IRQ delivers its class with spec 0x1000. The game
// acknowledges them; the walk goes on to the hook.
@(private)
irq_events :: proc() {
	events := IRQ_EVENTS
	for ev in events {
		if io.irq_regs.stat & io.irq_regs.mask & (u32(1) << ev[0]) != 0 {
			deliver_event(ev[1], 0x1000)
			if bios.irq_ack[ev[0]] {io.irq_regs.stat &~= u32(1) << ev[0]}
		}
	}
}

// The address of chain pri's head: word 0 of its 8-byte entry in the
// table [0x100] points at, read on every call as the retail kernel does
// (verified against v4.5 retail kernel). Games link elements by writing the
// head themselves (FF8's card library), so the heads live there and nowhere
// else.
@(private)
int_chain_head :: proc(pri: u32) -> u32 {
	return cpu.r32(0x100) + pri * 8
}

// SysEnqIntRP pushes at the head. An element already in the chain moves to
// the head instead of being linked twice; the retail kernel would link the
// head to itself and loop.
@(private)
int_chain_enqueue :: proc(pri, elem: u32) {
	if pri >= INT_CHAINS {
		return
	}
	int_chain_dequeue(pri, elem)
	head := int_chain_head(pri)
	cpu.w32(elem, cpu.r32(head))
	cpu.w32(head, elem)
}

// SysDeqIntRP: the element unlinked, or 0 when it is not in the chain.
@(private)
int_chain_dequeue :: proc(pri, elem: u32) -> u32 {
	if pri >= INT_CHAINS {
		return 0
	}
	head := int_chain_head(pri)
	if cpu.r32(head) == elem {
		cpu.w32(head, cpu.r32(elem))
		return elem
	}
	e := cpu.r32(head)
	for guard := 0; e != 0 && guard < 64; guard += 1 {
		if cpu.r32(e) == elem {
			cpu.w32(e, cpu.r32(elem))
			return elem
		}
		e = cpu.r32(e)
	}
	return 0
}

// The code after the setjmp of a hook: whether it is the call of a handler
// that libetc's is, which hook_target finds. Any other goes on for as long
// as it likes until it calls ReturnFromException, and the program needs the
// plain interpreter for that, from pc, where HookEntryInt returns to.
@(private)
hook_wanted :: proc(pc: u32) {
	if cpu.plain.on || bios.hook == 0 {return}
	ra := cpu.r32(bios.hook)
	if ra & 3 == 0 && cpu.is_ram_addr(ra) {
		first := cpu.r32(ra)
		if (first & 0xffff0000 == 0x10400000 || first >> 26 == 0x03) && hook_target(ra) != 0 {return}
	}
	if io.irq_regs.in_handler || cpu.mod_depth > 0 || io.events_frozen || cpu.plain_never() {return}
	cpu.plain_takeover(pc, "an interrupt hook of the program's own")
}

// The setjmp return site is `beqz v0, X; nop; jal T`: the handler is T.
@(private)
hook_target :: proc(ra: u32) -> u32 {
	for k in u32(0) ..< 4 {
		w := cpu.r32(ra + k * 4)
		if w >> 26 == 0x03 {
			return ((ra + k * 4) & 0xf0000000) | ((w & 0x3ffffff) << 2)
		}
	}
	fmt.eprintfln("bios: HookEntryInt return site %#08x has no handler call", ra)
	return 0
}

// ---------------------------------------------------------------- threads

@(private)
MAX_THREADS :: 16

// The thread tables, as the retail kernel lays them out and points at them
// from the system table (verified against v4.5 retail kernel): [0x108] the
// process control block, whose one word is the running thread's TCB, and
// [0x10c] its size; [0x110] the TCBs, and [0x114] their size in bytes. The
// pointers are uncached, as the retail kernel heap's are. At boot the
// tables sit at fixed addresses in that heap (bios_init); tcb and pcb follow
// the pointers.
@(private)
KSEG1 :: 0xa0000000
@(private)
PCB :: 0xe000
@(private)
TCB_ARRAY :: 0xe010
// The interrupt chain table [0x100] points at, [0x104] its size: one 8-byte
// entry per SysEnqIntRP priority, word 0 the chain's head. It follows the
// TCBs.
@(private)
EXCB :: TCB_ARRAY + MAX_THREADS * TCB_SIZE
@(private)
INT_CHAINS :: 4
@(private)
EXCB_SIZE :: INT_CHAINS * 8
// The kernel heap at boot: the rest of 0xe000-0xffff after the tables.
@(private)
KERNEL_HEAP :: EXCB + EXCB_SIZE
@(private)
TCB_SIZE :: 0xc0

// A TCB's words: status, mode, r0-r31, epc, hi and lo (placed by the gap
// they leave; retail code seen does not name them), and sr.
@(private)
TCB_STATUS :: 0x00
@(private)
TCB_MODE :: 0x04
@(private)
TCB_REGS :: 0x08
@(private)
TCB_EPC :: 0x88
@(private)
TCB_HI :: 0x8c
@(private)
TCB_LO :: 0x90
@(private)
TCB_SR :: 0x94

// Status words: a free TCB, and one OpenTh handed out.
@(private)
TCB_FREE :: 0x1000
@(private)
TCB_USED :: 0x4000

// The epc of a thread the HLE switched away from: a kernel data address,
// never code. Its continuation is native (its coroutine), not a guest pc.
@(private)
TCB_PARKED :: KSEG1 | PCB

// The running thread's registers are cpu.state and cop0.sr, and its TCB is
// stale; retail refreshes it on every exception, and nothing here reads it.
// A suspended thread's registers are in its TCB, where the guest may change
// them: switching back loads them. A guest write of an epc other than
// TCB_PARKED discards the thread's coroutine and starts it over at that epc,
// the only way to honour it. The status word says which TCBs are in use.
@(private)
Bios_Thread :: struct {
	// The guest pc the coroutine started at.
	entry: u32,
	// The thread's native continuation; nil until it first runs.
	co:    ^core.Coroutine,
}

@(private)
threads: [MAX_THREADS]Bios_Thread

// Index of the running thread; 0 is the main thread (handle 0xff000000).
@(private)
cur_thread: int

// Coroutine of a thread that lost its slot while running (it closed itself,
// or the guest freed its TCB and OpenTh reused it). It keeps running until
// it switches away; the next thread to run then discards it.
@(private)
zombie: ^core.Coroutine

@(private)
reap_zombie :: proc() {
	when !core.FLAT {
		if zombie != nil {
			core.co_kill(zombie)
			zombie = nil
		}
	}
}

// The thread tables are wherever the system table points: a game may set
// up its own in the kernel heap (MGS1 does, with B(00h)), and then OpenTh,
// ChangeTh and exception returns use those. The HLE's slots cover at most
// MAX_THREADS of its TCBs.
@(private)
tcb :: #force_inline proc(i: int) -> u32 {
	return (cpu.r32(0x110) & 0x1fffffff) + u32(i) * TCB_SIZE
}

// The number of TCBs the table holds that the HLE has slots for.
@(private)
thread_count :: proc() -> int {
	return min(MAX_THREADS, int(cpu.r32(0x114) / TCB_SIZE))
}

// The PCB, whose word is the running thread's TCB.
@(private)
pcb :: #force_inline proc() -> u32 {
	return cpu.r32(0x108) & 0x1fffffff
}

// The slot of the TCB at address a (any segment), or -1 for an address
// that is not one of the table's TCBs.
@(private)
tcb_slot :: proc(a: u32) -> int {
	off := (a & 0x1fffffff) - tcb(0)
	if off % TCB_SIZE != 0 || off / TCB_SIZE >= u32(thread_count()) {
		return -1
	}
	return int(off / TCB_SIZE)
}

@(private)
threads_init :: proc() {
	threads[0] = {}
	when !core.FLAT {threads[0].co = &core.co_main_thread}
	for i in 0 ..< MAX_THREADS {
		cpu.w32(tcb(i) + TCB_STATUS, i == 0 ? TCB_USED : TCB_FREE)
	}
	cpu.w32(pcb(), KSEG1 | tcb(0))
	cur_thread = 0
	when core.FLAT {flat = {live = {0 = true}}}
}

// Let go of slot i's coroutine. The running one finishes as the zombie; the
// host main thread's own stack cannot be freed, and is only left.
@(private)
drop_thread :: proc(i: int) {
	when core.FLAT {
		flat.live[i] = false
		if i == cur_thread {flat.orphan = true}
	} else {
		co := threads[i].co
		threads[i].co = nil
		switch {
		case co == nil, co == &core.co_main_thread:
		case co == core.co_current:
			assert(zombie == nil)
			zombie = co
		case:
			core.co_kill(co)
		}
	}
}

// OpenTh writes the fields retail does: status, mode, r28-r30 and epc. It
// also clears the other registers and stores sr 0x40000404, the saved form
// whose rfe gives the 0x40000401 BoF4's threads have always started with;
// retail OpenTh leaves both as they were. BoF4 itself writes 0x40000404
// there after OpenTh.
@(private)
open_thread :: proc(pc, sp, gp: u32) -> u32 {
	for i in 0 ..< thread_count() {
		t := tcb(i)
		if cpu.r32(t + TCB_STATUS) != TCB_FREE {
			continue
		}
		drop_thread(i)
		for n in u32(0) ..< 32 {
			cpu.w32(t + TCB_REGS + 4 * n, 0)
		}
		cpu.w32(t + TCB_STATUS, TCB_USED)
		cpu.w32(t + TCB_MODE, 0x1000)
		cpu.w32(t + TCB_REGS + 4 * 28, gp)
		cpu.w32(t + TCB_REGS + 4 * 29, sp)
		cpu.w32(t + TCB_REGS + 4 * 30, sp)
		cpu.w32(t + TCB_EPC, pc)
		cpu.w32(t + TCB_HI, 0)
		cpu.w32(t + TCB_LO, 0)
		cpu.w32(t + TCB_SR, 0x40000404)
		return 0xff000000 | u32(i)
	}
	fmt.eprintln("bios: thread table full")
	return 0xffffffff
}

// Whether thread i has a continuation: its coroutine, or under FLAT its run.
@(private)
thread_started :: #force_inline proc(i: int) -> bool {
	when core.FLAT {return flat.live[i]} else {return threads[i].co != nil}
}

// Whether the running thread still has its slot.
@(private)
slot_owned :: #force_inline proc() -> bool {
	when core.FLAT {return !flat.orphan} else {return threads[cur_thread].co == core.co_current}
}

@(private)
thread_entry :: proc(arg: rawptr) {
	i := int(uintptr(arg))
	reap_zombie()
	// No replacement runs in a new thread (mod_call_original).
	cpu.mod_inner = nil
	cpu.call(threads[i].entry)
	cpu.fatal("thread %d returned from its entry %#08x", i, threads[i].entry)
}

// Unlike retail, which frees any slot and returns 1, a handle that is not
// an open thread other than the main one returns 0.
@(private)
close_thread :: proc(h: u32) -> u32 {
	i := int(h & 0xffff)
	if i == 0 || i >= thread_count() || cpu.r32(tcb(i) + TCB_STATUS) != TCB_USED {
		return 0
	}
	cpu.w32(tcb(i) + TCB_STATUS, TCB_FREE)
	drop_thread(i)
	return 1
}

// ChangeTh, and syscall 3 to a TCB. Retail switches to any handle without a
// check; one that is not an open thread here warns and returns 0.
@(private)
change_thread :: proc(h: u32) {
	i := int(h & 0xffff)
	if i >= thread_count() || cpu.r32(tcb(i) + TCB_STATUS) != TCB_USED {
		fmt.eprintfln("bios: ChangeTh to bad handle %#x", h)
		ret(0)
		return
	}
	when core.FLAT {
		if change_waits(i) {return}
	}
	ret(1)
	if i == cur_thread {
		return
	}
	if cpu.plain.on {
		plain_switch(i, cpu.state.r[31])
		return
	}
	if cpu.mod_depth > 0 {
		cpu.fatal("ChangeTh to thread %d inside a mod hook: hooks run in frozen time and cannot switch threads (ra %#08x)", i, cpu.state.r[31])
	}
	when core.FLAT {
		// A port's hook (cpu/hook.odin) under the caller cannot be left to
		// the interpreter, as native code is once the fatal has named it: its
		// run is held there, as a preempt's in native code is.
		h: cpu.Flat_Hold
		if cpu.hook_unseen && !cpu.flat_can_stop() && slot_owned() && cur_thread < thread_count() && !flat.held[i] && cpu.flat_hold(&h) {
			flat_switch_held(&h, i, true)
			return
		}
		cpu.flat_block("ChangeTh")
	}
	switch_to(i, true)
}

// Exception return: retail loads the registers of the TCB the PCB names,
// so a handler that points the PCB at another TCB switches threads when it
// returns (MGS1's task scheduler does so from its VSync callback). Under
// FLAT a run in native code is held there, host frames and all, and the
// others run until it is that thread's turn again (flat_switch_held): MGS1
// runs native code for frames on end, and a switch waiting for its return
// left the captions up to 15 s late. Holds nest, a thread's once, and end
// last held first: one out of that order waits for those above it. Elsewhere,
// and for a switch to a thread held (its frames are below the running
// one's), the running run stops first (cpu.flat_stop_soon) and flat_main or
// flat_switch_held switches once it has (preempt_owed): the registers saved
// are those the thread stopped with, whatever instructions or host code (a
// WaitEvent) finish before the stop. Where the run cannot stop yet, in
// native code or a nested run, it stops once that has returned and
// interrupts are on: the guest already counts the thread named as running,
// and waiting for a later exception return, which may land in native code
// again, lost MGS1 frames from boot on, and an overlay load. mod_depth is
// held by run_events already; the check here only keeps that true.
@(private)
preempt :: proc() {
	when core.FLAT {
		j, ok := preempt_target()
		if !ok {return}
		h: cpu.Flat_Hold
		// A thread with no TCB to save into (switch_to) is not one to go back to.
		if slot_owned() && cur_thread < thread_count() && !flat.held[j] && cpu.flat_hold(&h) {
			flat_switch_held(&h, j)
		} else if cpu.flat_stop_soon() {
			flat.preempt_owed = true
		}
	} else {
		if i, ok := preempt_target(); ok {switch_to(i)}
	}
}

// The slot of the thread the PCB names when an exception return switches
// to it (preempt): another open thread, outside a mod.
@(private)
preempt_target :: proc() -> (int, bool) {
	p := cpu.r32(pcb()) & 0x1fffffff
	if p == tcb(cur_thread) {
		return 0, false
	}
	i := tcb_slot(p)
	if i < 0 || cpu.r32(tcb(i) + TCB_STATUS) != TCB_USED {
		if !bios.pcb_warn {
			fmt.eprintfln("bios: PCB names %#x, not an open thread's TCB; staying on the running thread", p)
			bios.pcb_warn = true
		}
		return 0, false
	}
	return i, cpu.mod_depth == 0
}

// Save the running thread's registers in its TCB and go on with thread i's.
@(private)
switch_to :: proc(i: int, called := false) {
	// A thread that lost its slot has no TCB to save into; OpenTh may have
	// handed it to another thread. Nor has one whose slot a game's smaller
	// table ([0x114]) no longer holds.
	if slot_owned() && cur_thread < thread_count() {
		t := tcb(cur_thread)
		for v, n in cpu.state.r {
			cpu.w32(t + TCB_REGS + 4 * u32(n), v)
		}
		cpu.w32(t + TCB_HI, cpu.state.hi)
		cpu.w32(t + TCB_LO, cpu.state.lo)
		// The sr as exception entry saves it, interrupt-enable stack pushed.
		cpu.w32(t + TCB_SR, (cpu.cop0.sr & ~u32(0x3f)) | ((cpu.cop0.sr << 2) & 0x3c))
		cpu.w32(t + TCB_EPC, TCB_PARKED)
		parked_pc[cur_thread] = cpu.state.r[31] if called else 0
	}
	t := tcb(i)
	cpu.w32(pcb(), KSEG1 | t)
	for n in 1 ..< len(cpu.state.r) {
		cpu.state.r[n] = cpu.r32(t + TCB_REGS + 4 * u32(n))
	}
	cpu.state.r[0] = 0
	cpu.state.hi = cpu.r32(t + TCB_HI)
	cpu.state.lo = cpu.r32(t + TCB_LO)
	// Retail returns into the thread with rfe, popping the saved sr.
	cpu.cop0.sr = cpu.r32(t + TCB_SR)
	cpu.rfe()
	cur_thread = i
	to := &threads[i]
	if epc := cpu.r32(t + TCB_EPC); !thread_started(i) || epc != TCB_PARKED {
		if thread_started(i) && !bios.epc_warn {
			fmt.eprintfln("bios: thread %d's TCB epc set to %#08x; starting it over there", i, epc)
			bios.epc_warn = true
		}
		when core.FLAT {
			to.entry = epc
			flat.live[i] = true
			flat.fresh[i] = true
		} else {
			drop_thread(i)
			to.entry = epc
			to.co = core.co_create(thread_entry, rawptr(uintptr(i)))
		}
	}
	// Under FLAT the run stops (flat_block) and flat_main goes on with
	// thread i's.
	when core.FLAT {
		flat.orphan = false
	} else {
		// A mod's replacement may switch threads, as the function it stands
		// in for may: the replacements running are this thread's.
		inner := cpu.mod_inner
		core.co_switch(to.co)
		// Resumed: whoever switched back already loaded our registers.
		cpu.mod_inner = inner
		reap_zombie()
	}
}
