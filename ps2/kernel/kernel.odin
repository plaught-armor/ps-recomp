// High-level emulation of the EE kernel: syscalls, threads, semaphores,
// interrupt handlers, alarms, the event schedule that drives vblank, and the
// program switches (exec.odin).
//
// Each kernel thread runs on its own coroutine; switching threads saves the
// CPU registers into the thread and loads the next one's. Interrupt
// handlers are guest functions called from `run_events` on a kernel stack
// below the program (the real kernel owns 0x00000000-0x0007ffff too).
package ps2_kernel

import "core:fmt"
import "core:strings"
import "ps:core"
import cpu "../cpu"
import iop "../iop"
import mem "../mem"

INTR_STACK_TOP :: 0x00080000

// The syscall table lives in kernel memory, where programs find it by
// searching for handlers they installed. Built-in entries hold fake kernel
// addresses; anything below 0x80000000 is a program-installed handler.
SYSCALL_TABLE :: 0x00010000

Thread_Status :: enum u32 {
	Run      = 1,
	Ready    = 2,
	Wait     = 4,
	Suspend  = 8,
	Wait_Suspend = 12,
	Dormant  = 16,
}

Wait_Kind :: enum u32 {None, Sleep, Sema}

Thread :: struct {
	id:         i32,
	status:     Thread_Status,
	entry:      u32,
	stack:      u32,
	stack_size: u32,
	gp:         u32,
	init_prio:  i32,
	prio:       i32,
	attr, option: u32,
	wait:       Wait_Kind,
	wait_id:    i32,
	wait_result: i32,
	wakeups:    i32,
	seq:        u64, // order of becoming ready, for FIFO within a priority
	// The pc of the thread's last syscall: where a thread switched out
	// resumes, as every switch but an event's is in one (spin.odin).
	syscall_pc: u32,
	regs:       cpu.Cpu,
	co:         ^core.Coroutine,
	// Ended by ExitThread: its coroutine is parked in that call for good, so
	// a restart needs a new one. Unused under FLAT.
	exited:     bool,
	// Started again while it was still the current thread: it had ended, and
	// the machine idled where it stood. regs hold the start's registers,
	// which the machine has yet to take.
	restarted:  bool,
}

Sema :: struct {
	id:      i32,
	count:   i32,
	max:     i32,
	init:    i32,
	attr:    u32,
	option:  u32,
	waiters: i32,
}

Handler :: struct {
	id:      i32,
	cause:   u32,
	fn, arg: u32,
	gp:      u32,
	enabled: bool,
}

Alarm :: struct {
	id:       i32,
	deadline: u64,
	time:     u32,
	fn, arg:  u32,
	gp:       u32,
}

k: struct {
	// The state owns the threads; current and dead may be one of them.
	threads:      [256]^Thread `snap:"own"`,
	thread_end:   int, // past the highest thread id ever used; loops stop here
	current:      ^Thread `snap:"own"`,
	dead:         ^Thread `snap:"own"`, // deleted by exit_delete_thread, not yet freed
	semas:        [256]^Sema `snap:"own"`,
	// Semas deleted, at most SEMA_SPARE_MAX, for create_sema to reuse: a
	// cache, as no guest id names them (dq8 makes and deletes about 2200 a
	// frame). A state file holds them as owned objects, so a load frees the
	// ones it replaces.
	sema_spare:   [dynamic]^Sema `snap:"own"`,
	intc:         [dynamic]Handler,
	dmac:         [dynamic]Handler,
	alarms:       [dynamic]Alarm,
	next_handler: i32,
	next_alarm:   i32,
	seq:          u64,
	heap_end:     u32,
	// ConfigParam (SetOsdConfigParam, GetOsdConfigParam) and the 0x80-byte
	// Config2 block (SetOsdConfigParam2, GetOsdConfigParam2), as OSDSYS
	// leaves them for a game.
	sbus:         [16]u32, // AddSbusIntcHandler's handlers, by cause
	gs_param:     [2][4]u32, // SetGsHParam's and SetGsVParam's
	osd_config:   u32,
	osd_config2:  [OSD_CONFIG2_SIZE]u8,
	vblank_start: u64, // next vblank start
	vblank_end:   u64,
	frame:        u64,
	exec:         Exec_State, // exec.odin
	// Exception handlers a program installed with SetVTLBRefillHandler and
	// SetVCommonHandler, by ExcCode (set_exception_handler).
	exc_handlers: [EXC_LAST + 1]u32,
	// SetVSyncFlag's two pointers, 0 when not set. The next vblank start
	// interrupt taken uses them once (vsync_flag_fire).
	vsync_flag:   u32,
	vsync_csr:    u32,
	// The video mode's rate is PAL's (video_set). False in a state file from
	// before it was kept, whose schedule was always NTSC's.
	pal:          bool,
	// The vblank end the host's sound is mixed up to, 0 before the first
	// (mix_span).
	mixed:        u64,
}

// ConfigParam: English (language 1, bits 16-20), version 2 (bits 13-15),
// japLanguage 1 (bit 4), 4:3, no spdif, timezone 540 minutes (bits 21-31).
// libscf reads the language field only when the version is not 0; with
// version 0 it reads japLanguage, where 0 is Japanese and 1 English. With a
// version, sceScfGetLocalTimefromRTC adds timezone - 540 (JST, what it takes
// at version 0) to the RTC, so 540 keeps local time equal to the RTC.
OSD_CONFIG :: 540 << 21 | 1 << 16 | 2 << 13 | 1 << 4
OSD_CONFIG2_SIZE :: 0x80

KE_OK :: 0
KE_ERROR :: -1
KE_RELEASE_WAIT :: -418
KE_UNKNOWN_SEMID :: -408
KE_SEMA_ZERO :: -419

kernel_init :: proc() {
	t := new(Thread)
	t.id = 1
	t.status = .Run // its coroutine is made by run
	k.threads[1] = t
	k.thread_end = 2
	k.current = t
	if core.gamedata.on {gamedata_thread_new(t)}
	k.next_handler = 1
	k.osd_config = OSD_CONFIG
	switch core.env("DEBUG") {
	case "": cpu.debug = 0
	case "2": cpu.debug = 2
	case "3": cpu.debug = 3
	case: cpu.debug = 1
	}
	trace_init()
	k.next_alarm = 1
	// Libraries test IE to tell thread context from interrupt context.
	cpu.state.cop0[12] = STATUS_USER
	for n in u32(0) ..< 256 {mem.wr32(SYSCALL_TABLE + n * 4, 0x80001000 + n * 8)}
	// A PAL console shows PAL from power on; the program may ask for another
	// mode (SetGsCrt).
	k.pal = iop.disc_pal
	video_load()
	k.vblank_start = cpu.video.frame - cpu.video.blank
	k.vblank_end = cpu.video.frame
	iop.ee_vblank_start, iop.ee_vblank_end = &k.vblank_start, &k.vblank_end
	update_next_event()
}

// ------------------------------------------------------------- syscalls

// Syscalls the retail kernel (SCPH-90001) defines that this HLE does not
// implement, with their ps2sdk names. A call to one is said on stderr,
// counted as a gap and returns 0, and the program goes on without its
// effect: stopping it there would help no player. Numbers the retail table
// leaves undefined only print and return, as retail does.
//
// Generated from a syscall index of that BIOS (one row per table slot:
// number, ps2sdk names, handler, size, verdict against this file, note):
//   awk -F'\t' '$5=="UNHANDLED" {n=$2; gsub(/-/,"",n); if (n=="") n="?";
//     printf "\t%s = \"%s\",\n", $1, n}' ee_syscalls.tsv
// then those this file implements since removed.
@(rodata)
ROM_ONLY_SYSCALLS := [?]string {
	0x05 = "ResumeIntrDispatch",
	0x09 = "RFU009",
	0x0c = "Interrupt2Iop",
	0x0f = "SetVInterruptHandler",
	0x3b = "RFU059",
	0x50 = "CreateEventFlag",
	0x51 = "DeleteEventFlag",
	0x52 = "SetEventFlag",
	0x53 = "iSetEventFlag",
	0x65 = "?",
	0x69 = "RFU105",
	0x6c = "SetCPUTimerHandler",
	0x6d = "SetCPUTimer",
	0x72 = "SetPgifHandler",
	0x7b = "_ExecOSD",
	0x7d = "PSMode",
}

syscall :: proc(pc: u32) {
	c := &cpu.state
	n := i32(i16(cpu.reg(&c.r, 3).d[0]))
	// A RotateThreadReadyQueue outside a handler does nothing but the
	// scheduler's work, which the spin probe compares itself (spin.odin);
	// what any other syscall does is a side effect to it. A program's own
	// handler for it (SetSyscall) sets SPIN_SIDE in cpu.host_call.
	if n == 0x2b && !cpu.in_interrupt {
		spin_rotate()
	} else {
		cpu.spin_dirty |= cpu.SPIN_SIDE
	}
	k.current.syscall_pc = pc
	a0 := u32(cpu.reg(&c.r, 4).d[0])
	a1 := u32(cpu.reg(&c.r, 5).d[0])
	a2 := u32(cpu.reg(&c.r, 6).d[0])
	a3 := u32(cpu.reg(&c.r, 7).d[0])
	t0 := u32(cpu.reg(&c.r, 8).d[0])
	ret: i64 = 0
	if trace_sys_on {trace_syscall(n)}
	if cpu.debug == 2 {
		fmt.eprintfln("syscall %x(%08x, %08x, %08x, %08x) thread %d pc %08x ra %08x", n, a0, a1, a2, a3, k.current.id, pc, u32(cpu.reg(&c.r, 31).d[0]))
	}
	// Retail differs in two ways this HLE does not copy. It neither masks nor
	// bounds-checks the number, where this dispatcher, SetSyscall and
	// GetEntryAddress mask it to 0xff. And it runs a negative number's
	// handler on the caller's stack with interrupts left as they are, but
	// masks interrupts and switches to a kernel stack for a positive one.
	//
	// Syscalls the program installed itself (SetSyscall, or a direct write
	// to the table) run its own code.
	if fn := mem.rd32(SYSCALL_TABLE + u32(abs(n) & 0xff) * 4); fn < 0x80000000 {
		when core.FLAT {flat_syscall(pc, fn)} else {cpu.host_call(fn)}
		return
	}
	switch abs(n) {
	case 0x01: reset_ee(a0)
	case 0x02:
		// SetGsCrt(interlace, mode, ffmd): the mode, and SMODE2's INT and
		// FFMD (1 frame, 0 field) as asked, DPMS 0. ps2sdk's programs leave
		// SMODE2 to it (libgs and graph pass the register's own values);
		// the display's timing registers it also loads are not read here.
		fmt.eprintfln("kernel: SetGsCrt(%d, %d, %d)", a0, a1, a2)
		(^u64)(&mem.gsregs[0x20])^ = u64(a0 & 1 | (a2 & 1) << 1)
		video_set(a1 & 0xff == 0x03 || a1 & 0xff == 0x53 || a1 & 0xff == 0x73) // PAL, 576p, DVD PAL
	// They return only under FLAT, with v0 set for the new program.
	case 0x06: load_exec(a0, a1, a2); return
	case 0x07: exec_ps2(a0, a2, a3); return
	case 0x04: // Exit
		cpu.fatal("program exited with %d", i32(a0))
	case 0x0b:
		// RemoveSbusIntcHandler(cause): retail clears the cause's slot and
		// returns the cause, or -1 for a cause of 16 or more. Gran Turismo 4
		// removes cause 0 at start-up.
		ret = a0 < 16 ? i64(a0) : -1
		if a0 < 16 {k.sbus[a0] = 0}
	case 0x0a:
		// AddSbusIntcHandler(cause, handler): the cause, or -1 for a cause of
		// 16 or more or one that has a handler. The handler is kept and never
		// called: only a program of ours on the IOP would raise the cause.
		ret = a0 < 16 && k.sbus[a0] == 0 ? i64(a0) : -1
		if ret >= 0 {k.sbus[a0] = a1}
	case 0x0d: ret = i64(set_exception_handler(a0, a1, 1, 3)) // SetVTLBRefillHandler
	case 0x0e: ret = i64(set_exception_handler(a0, a1, 4, EXC_LAST)) // SetVCommonHandler
	case 0x10: ret = add_handler(&k.intc, a0, a1, i32(a2), a3)
	case 0x11: ret = remove_handler(&k.intc, a0, i32(a1))
	case 0x12: ret = add_handler(&k.dmac, a0, a1, i32(a2), a3)
	case 0x13: ret = remove_handler(&k.dmac, a0, i32(a1))
	case 0x14, 0x1a: // EnableIntc
		if mem.intc_mask & (1 << a0) == 0 {mem.intc_mask |= 1 << a0; ret = 1}
	case 0x15, 0x1b: // DisableIntc
		if mem.intc_mask & (1 << a0) != 0 {mem.intc_mask &~= 1 << a0; ret = 1}
	case 0x16, 0x1c: // EnableDmac
		if mem.dmac_stat & (0x10000 << a0) == 0 {mem.dmac_stat |= 0x10000 << a0; ret = 1}
	case 0x17, 0x1d: // DisableDmac
		if mem.dmac_stat & (0x10000 << a0) != 0 {mem.dmac_stat &~= 0x10000 << a0; ret = 1}
	// 0xfc-0xff: SetAlarm, ReleaseAlarm, iSetAlarm, iReleaseAlarm as
	// re-exported by Sony's kernel patch (libkernel wrappers use 0xfc/0xfd;
	// the i-variants arrive negated).
	case 0x18, 0x1e, 0xfc, 0xfe: ret = set_alarm(a0, a1, a2)
	case 0x19, 0x1f, 0xfd, 0xff: ret = release_alarm(i32(a0))
	case 0x20: ret = create_thread(a0)
	case 0x21: ret = delete_thread(i32(a0))
	case 0x22: ret = start_thread(i32(a0), a1)
	case 0x23: exit_thread()
	case 0x24: exit_delete_thread()
	case 0x25, 0x26: ret = terminate_thread(i32(a0))
	case 0x27, 0x28: // Disable/EnableDispatchThread
	case 0x29, 0x2a: ret = change_priority(i32(a0), i32(a1))
	case 0x2b, 0x2c: ret = rotate_ready_queue(i32(a0))
	case 0x2d, 0x2e: ret = release_wait(i32(a0))
	case 0x2f: ret = i64(k.current.id)
	case 0x30, 0x31: ret = refer_thread(i32(a0), a1)
	case 0x32: ret = sleep_thread()
	case 0x33, 0x34: ret = wakeup_thread(i32(a0))
	case 0x35, 0x36: // CancelWakeupThread
		if t := thread(i32(a0)); t != nil {ret = i64(t.wakeups); t.wakeups = 0}
	case 0x37, 0x38: ret = suspend_thread(i32(a0))
	case 0x39, 0x3a: ret = resume_thread(i32(a0))
	case 0x3c: ret = i64(setup_thread(a0, a1, a2, a3, u32(cpu.reg(&c.r, 8).d[0])))
	case 0x3d: // SetupHeap(start, size): a negative size ends it at the stack
		k.heap_end = i32(a1) < 0 ? k.current.stack : a0 + a1
		ret = i64(k.heap_end)
	case 0x3e: ret = i64(k.heap_end) // EndOfHeap
	case 0x40: ret = create_sema(a0)
	case 0x41, 0x49: ret = delete_sema(i32(a0)) // DeleteSema, iDeleteSema
	case 0x42, 0x43: ret = signal_sema(i32(a0))
	case 0x44: ret = wait_sema(i32(a0))
	case 0x45, 0x46: ret = poll_sema(i32(a0))
	case 0x47, 0x48: ret = refer_sema(i32(a0), a1)
	case 0x4c, 0x4d: // GetGsHParam, GetGsVParam(four pointers): what the Set stored
		for v, i in k.gs_param[abs(n) - 0x4c] {mem.wr32(u32(cpu.reg(&c.r, u32(4 + i)).d[0]), v)}
	case 0x4e, 0x4f: // SetGsHParam, SetGsVParam(four values): the picture's place on the TV, which has none here
		for &v, i in k.gs_param[abs(n) - 0x4e] {v = u32(cpu.reg(&c.r, u32(4 + i)).d[0])}
	case 0x4a: k.osd_config = mem.rd32(a0) // SetOsdConfigParam(*param)
	case 0x4b: mem.wr32(a0, k.osd_config) // GetOsdConfigParam(*param)
	case 0x6e, 0x6f: osd_config2(a0, a1, a2, n == 0x6e) // Set/GetOsdConfigParam2(buf, size, offset)
	case 0x5c ..= 0x5f: // Enable/Disable Intc/Dmac handler(cid, id)
		list := abs(n) <= 0x5d ? &k.intc : &k.dmac
		for &h in list {if h.id == i32(a0) || h.id == i32(a1) {h.enabled = abs(n) & 1 == 0}}
	case 0x5b: ret = i64(mem.rd32(SYSCALL_TABLE + (a0 & 0xff) * 4)) // GetEntryAddress
	case 0x60, 0x66, 0x6a:
		// KSeg0(mode) sets Config's low 3 bits, the cache mode of kseg0;
		// CpuConfig(config), iCpuConfig all of it. Only what a GetCop0 or
		// mfc0 reads back, as below. The old Config.
		ret = i64(c.cop0[16])
		config := abs(n) == 0x60 ? c.cop0[16] &~ 7 | a0 & 7 : a0
		c.cop0[16] = config
		for t in k.threads {if t != nil {t.regs.cop0[16] = config}}
	case 0x61, 0x62: // EnableCache(mask), DisableCache(mask)
		// Retail sets or clears Config's ICE and DCE (bits 16, 17) by the
		// mask's bits 0 and 1, after invalidating a cache it turns on or
		// flushing one it turns off. There is no cache
		// here, only the bits a GetCop0 or mfc0 reads back. Config is the
		// machine's, so every thread's saved copy takes them too.
		bits := (a0 & 3) << 16
		config := abs(n) == 0x61 ? c.cop0[16] | bits : c.cop0[16] &~ bits
		c.cop0[16] = config
		for t in k.threads {if t != nil {t.regs.cop0[16] = config}}
	case 0x63, 0x67: // GetCop0, iGetCop0
		ret = i64(a0 & 31 == 9 ? cpu.count_read(c) : c.cop0[a0 & 31])
	case 0x64, 0x68:
		// FlushCache, iFlushCache: there is no cache, only code loaded over the
		// recompiled functions to see, and only a flush that invalidates the
		// instruction cache (modes 2 and 3) comes ahead of running it. The
		// data-cache modes are called by the million.
		if a0 & 2 != 0 {
			flush_text_check()
			cpu.learned_epoch += 1
			core.gamedata_flush(mem.ram)
		}
	case 0x6b: // SifStopDma: transfers complete instantly
	case 0x70: ret = i64(mem.gs_imr) // GsGetIMR
	case 0x71: // GsPutIMR
		ret = i64(mem.gs_imr)
		mem.gs_imr_write(u32(a0))
	case 0x73: // SetVSyncFlag(*flag, *csr)
		k.vsync_flag = a0
		k.vsync_csr = a1
	case 0x74: // SetSyscall(index, fn)
		mem.wr32(SYSCALL_TABLE + (a0 & 0xff) * 4, a1)
	case 0x76: ret = iop.sif_dma_stat(i32(a0))
	case 0x77: ret = i64(iop.sif_set_dma(a0, a1, pc))
	case 0x78: // SifSetDChain
	case 0x79: iop.sif_reg_set(a0, a1)
	case 0x7a: ret = i64(iop.sif_reg_get(a0))
	case 0x7c: ret = -1 // Deci2Call: no debugger attached
	case 0x75: // _print(format, ...)
		f, ok := guest_string(a0, PRINT_MAX_STRING)
		fmt.eprint("[_print] ", ok ? print_format(f, 5) : "?\n", sep = "")
	case 0x80:
		// _GetGsDxDyOffset(mode, dx, dy, dw, dh): how far this console shifts
		// and widens the picture of a mode; none.
		for r in u32(5) ..= 8 {mem.wr32(u32(cpu.reg(&c.r, r).d[0]), 0)}
	case 0x82: // _InitTLB: the map never changes
	case 0x7e: ret = 0 // MachineType
	case 0x7f: ret = mem.RAM_SIZE // GetMemorySize
	case:
		// One the retail ROM has and this has not returns 0 like the rest,
		// and compat counts it as a gap. One the
		// retail table leaves undefined (the TLB calls 0x55-0x58 among them)
		// only prints and returns there too, so it is no gap and goes
		// uncounted. A number past the table is counted: it was never checked.
		// pc is in the library's stub, a leaf: ra is its caller.
		m := abs(n)
		if m >= len(ROM_ONLY_SYSCALLS) || ROM_ONLY_SYSCALLS[m] != "" {
			core.compat_unknown(.Syscall, u32(n), pc = pc, ra = u32(cpu.reg(&cpu.state.r, 31).d[0]))
		}
		name := m < len(ROM_ONLY_SYSCALLS) ? ROM_ONLY_SYSCALLS[m] : ""
		fmt.eprintfln("kernel: %s syscall %d %s (a0 %08x a1 %08x) at %08x ra %08x",
			name == "" ? "undefined" : "unimplemented", n, name, a0, a1, pc, u32(cpu.reg(&c.r, 31).d[0]))
	}
	_ = t0
	cpu.reg(&c.r, 2).d[0] = u64(ret)
}

// ResetEE(units): the units its bits name back to their reset state, through
// the registers a program would do it by: bit 0 the DMA channels, 2 VIF1,
// 3 the GIF, 5 VIF0, 6 the IPU. The vector units (1 and 4) run a program to
// its end when it starts, so there is none to stop.
reset_ee :: proc(units: u32) {
	if units & 1 != 0 {
		for ch in ([10]u32{0x8000, 0x9000, 0xa000, 0xb000, 0xb400, 0xc000, 0xc400, 0xc800, 0xd000, 0xd400}) {mem.wr32(0x10000000 | ch, 0)}
	}
	if units & 4 != 0 {mem.wr32(0x10003c10, 1)} // VIF1_FBRST.RST
	if units & 8 != 0 {mem.wr32(0x10003000, 1)} // GIF_CTRL.RST
	if units & 0x20 != 0 {mem.wr32(0x10003810, 1)} // VIF0_FBRST.RST
	if units & 0x40 != 0 {mem.wr32(0x10002010, 1 << 30)} // IPU_CTRL.RST
}

// The highest ExcCode the kernel's exception table has a slot for: 13, trap.
EXC_LAST :: 13

// SetVTLBRefillHandler (causes 1-3, the TLB misses and modification) and
// SetVCommonHandler (causes 4-13: address and bus errors, syscall, break,
// reserved instruction, coprocessor unusable, overflow, trap) put a raw
// handler in the kernel's table, which the common exception vector jumps
// to with the registers as the exception left them. As retail does, a cause
// in range stores `fn` and returns it (not the handler it replaced); a cause
// out of range stores nothing and returns 0.
//
// The handler is stored but never called. This EE raises no TLB, address,
// bus, coprocessor or overflow exception, and a syscall is served by
// `syscall`. A break or a taken trap stops the run (cpu.brk, cpu.trap)
// instead of entering the program's vector.
set_exception_handler :: proc(cause, fn, first, last: u32) -> u32 {
	if cause < first || cause > last {return 0}
	k.exc_handlers[cause] = fn
	return fn
}

// _print's limits: the guest controls the format, so widths and string
// lengths are clamped and a bad pointer prints as `?`.
PRINT_MAX_WIDTH :: 64
PRINT_MAX_STRING :: 1024

// A guest C string, or ok false if it starts outside RAM (said when it is
// in the mod region). It stops at `limit` bytes or the end of RAM.
guest_string :: proc(a: u32, limit: int) -> (s: string, ok: bool) {
	p := int(a & 0x0fffffff)
	if a == 0 || p >= mem.RAM_SIZE {
		if note := mem.mod_region_note(a); note != "" {fmt.eprintfln("kernel: string %08x is not in RAM%s", a, note)}
		return "", false
	}
	end := min(p + limit, mem.RAM_SIZE)
	n := p
	for n < end && mem.ram[n] != 0 {n += 1}
	return string(mem.ram[p:n]), true
}

// Format a printf string for _print. The arguments after the format are in
// registers from `first` up to t3 (EE EABI); conversions past those print
// as `?`. An `l` size reads the whole 64-bit register, otherwise its low 32
// bits. Only d, i, u, o, x, X, p, c, s and %% convert; anything else (%n
// included) is copied out as written. Each conversion's spec is rebuilt
// from the parsed flags, never passed through from the guest.
print_format :: proc(f: string, first: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	r := first
	i := 0
	for i < len(f) {
		ch := f[i]
		i += 1
		if ch != '%' {
			strings.write_byte(&b, ch)
			continue
		}
		start := i - 1
		flags: [5]u8
		nflags := 0
		for i < len(f) && strings.index_byte("-+ #0", f[i]) >= 0 {
			if nflags < len(flags) && strings.index_byte(string(flags[:nflags]), f[i]) < 0 {
				flags[nflags] = f[i]
				nflags += 1
			}
			i += 1
		}
		width, prec := 0, -1
		for i < len(f) && '0' <= f[i] && f[i] <= '9' {
			width = min(width * 10 + int(f[i] - '0'), PRINT_MAX_WIDTH)
			i += 1
		}
		if i < len(f) && f[i] == '.' {
			i += 1
			prec = 0
			for i < len(f) && '0' <= f[i] && f[i] <= '9' {
				prec = min(prec * 10 + int(f[i] - '0'), PRINT_MAX_WIDTH)
				i += 1
			}
		}
		long := false
		for i < len(f) && (f[i] == 'l' || f[i] == 'h') {
			long ||= f[i] == 'l'
			i += 1
		}
		if i >= len(f) {
			strings.write_string(&b, f[start:])
			break
		}
		conv := f[i]
		i += 1
		verb: u8
		switch conv {
		case '%':
			strings.write_byte(&b, '%')
			continue
		case 'd', 'i', 'u': verb = 'd'
		case 'o', 'x', 'X': verb = conv
		case 'p': verb = 'x'
		case 'c', 's': verb = 's'
		case:
			strings.write_string(&b, f[start:i])
			continue
		}
		if r > 11 {
			strings.write_byte(&b, '?')
			continue
		}
		v := cpu.reg(&cpu.state.r, r).d[0]
		r += 1
		// Precision goes into the spec only for integers; strings are cut here.
		spec_buf: [24]u8
		spec := strings.builder_from_bytes(spec_buf[:])
		strings.write_byte(&spec, '%')
		strings.write_string(&spec, string(flags[:nflags]))
		if width > 0 {strings.write_int(&spec, width)}
		if prec >= 0 && verb != 's' {
			strings.write_byte(&spec, '.')
			strings.write_int(&spec, prec)
		}
		strings.write_byte(&spec, verb)
		switch conv {
		case 'd', 'i':
			fmt.sbprintf(&b, strings.to_string(spec), long ? i64(v) : i64(i32(u32(v))))
		case 'c':
			c := [1]u8{u8(v)}
			fmt.sbprintf(&b, strings.to_string(spec), string(c[:]))
		case 's':
			s, ok := guest_string(u32(v), prec >= 0 ? prec : PRINT_MAX_STRING)
			fmt.sbprintf(&b, strings.to_string(spec), ok ? s : "?")
		case:
			fmt.sbprintf(&b, strings.to_string(spec), long ? v : u64(u32(v)))
		}
	}
	return strings.to_string(b)
}

// -------------------------------------------------------------- threads

// Thread calls return the thread id on success, as the EE kernel and the
// semaphore calls do: libraries compare it (CRI ADXM wakes a thread it
// resumed only when ResumeThread returned that thread's id).
thread :: proc(id: i32) -> ^Thread {
	if id == 0 {return k.current}
	if id < 0 || id >= len(k.threads) {return nil}
	return k.threads[id]
}

// SetupThread(gp, stack, size, args, root): with args, the program's
// arguments (exec.odin) are written there. As retail: stack -1 puts the top
// 4 KiB below the end of memory (GetMemorySize); the thread's context frame
// takes the 0x2a0 bytes below the top, of which only gp, sp, fp (both
// top - 0x20) and ra (root) are written, each in its register's 16-byte
// slot; and the program's stack starts below the frame (crt0 sets sp to
// the result).
setup_thread :: proc(gp, stack, size, args, root: u32) -> u32 {
	FRAME :: 0x2a0
	cpu.reg(&cpu.state.r, 28).d[0] = cpu.sx32(gp)
	top := stack == 0xffffffff ? mem.RAM_SIZE - 0x1000 : stack + size
	t := k.current
	t.gp, t.stack, t.stack_size = gp, top - size, size
	frame := top - FRAME
	mem.wr32(frame + 28 * 16, gp)
	mem.wr32(frame + 29 * 16, top - 0x20)
	mem.wr32(frame + 30 * 16, top - 0x20)
	mem.wr32(frame + 31 * 16, root)
	if args != 0 {args_write(args)}
	return frame
}

create_thread :: proc(param: u32) -> i64 {
	id := -1
	for n in 2 ..< len(k.threads) {
		if k.threads[n] == nil {id = n; break}
	}
	if id < 0 {return KE_ERROR}
	t := new(Thread)
	t.id = i32(id)
	t.status = .Dormant
	t.entry = mem.rd32(param + 4)
	t.stack = mem.rd32(param + 8)
	t.stack_size = mem.rd32(param + 12)
	t.gp = mem.rd32(param + 16)
	t.init_prio = i32(mem.rd32(param + 20))
	t.prio = t.init_prio
	t.attr = mem.rd32(param + 28)
	t.option = mem.rd32(param + 32)
	k.threads[id] = t
	k.thread_end = max(k.thread_end, id + 1)
	if core.gamedata.on {gamedata_thread_new(t)}
	return i64(id)
}

delete_thread :: proc(id: i32) -> i64 {
	t := thread(id)
	if t == nil || t == k.current || t.status != .Dormant {return KE_ERROR}
	k.threads[id] = nil
	when !core.FLAT {if t.co != nil {core.co_kill(t.co)}}
	free(t)
	return i64(id)
}

// Body of every created thread's coroutine: run the entry, then park
// dormant until started again.
@(private)
thread_main :: proc(arg: rawptr) {
	t := (^Thread)(arg)
	reap()
	for {
		cpu.thread_call(t.entry)
		t.status = .Dormant
		reschedule()
		if t.restarted {thread_restart_regs(t)}
	}
}

// The current thread was started again as the machine idled at its end: its
// registers and call records are the start's.
@(private)
thread_restart_regs :: proc(t: ^Thread) {
	t.restarted = false
	cpu.mod_inner, cpu.interp_top, cpu.learned_top = nil, nil, nil
	cpu.state_restore(&t.regs)
}

start_thread :: proc(id: i32, arg: u32) -> i64 {
	t := thread(id)
	if t == nil || t.status != .Dormant {return KE_ERROR}
	t.regs = {}
	cpu.mod_inners[t.id] = nil
	cpu.interp_tops[t.id] = nil
	cpu.learned_tops[t.id] = nil
	cpu.reg(&t.regs.r, 4).d[0] = cpu.sx32(arg)
	cpu.reg(&t.regs.r, 28).d[0] = cpu.sx32(t.gp)
	cpu.reg(&t.regs.r, 29).d[0] = cpu.sx32(t.stack + t.stack_size - 16)
	t.regs.fcr31 = cpu.state.fcr31
	t.regs.cop0 = cpu.state.cop0
	t.regs.cop0[12] = STATUS_USER
	t.prio = t.init_prio
	t.wakeups = 0
	when core.FLAT {
		flat_start(t, t.entry, .Thread)
	} else {
		if t.exited && t != k.current {
			core.co_kill(t.co)
			t.co = nil
		}
		if t.co == nil {t.co = core.co_create(thread_main, t)}
	}
	t.restarted = t == k.current
	if t != k.current {t.exited = false}
	make_ready(t)
	reschedule()
	return i64(t.id)
}

exit_thread :: proc() {
	t := k.current
	t.status = .Dormant
	t.prio = t.init_prio
	t.exited = true
	reschedule()
	// FLAT: the switch commits after the syscall, and a restart begins at
	// the entry (start_thread).
	when !core.FLAT {
		// Started again while the machine idled here: the run goes on on a new
		// coroutine, which frees this one (reap).
		if !t.restarted {cpu.fatal("exited thread %d resumed", t.id)}
		t.exited = false
		thread_restart_regs(t)
		k.exec.dead_co = t.co
		t.co = core.co_create(thread_main, t)
		core.co_switch(t.co)
		cpu.fatal("exited thread %d resumed", t.id)
	}
}

// ExitDeleteThread: end the current thread and free its slot, so the id can
// be created again. The thread's coroutine is still running here; whichever
// thread runs next frees it (reap).
exit_delete_thread :: proc() {
	t := k.current
	// Every resume point reaps, so a second death cannot find one pending.
	if k.dead != nil {cpu.fatal("thread %d deleted with thread %d not yet freed", t.id, k.dead.id)}
	t.status = .Dormant
	k.threads[t.id] = nil
	k.dead = t
	reschedule()
	// FLAT: the switch commits after the syscall, and frees the thread.
	when core.FLAT {return}
	cpu.fatal("deleted thread %d resumed", t.id)
}

// Free the thread exit_delete_thread left behind, once off its coroutine.
@(private)
reap :: proc() {
	when !core.FLAT {
		if co := k.exec.dead_co; co != nil && co != k.current.co {
			k.exec.dead_co = nil
			core.co_kill(co)
		}
	}
	t := k.dead
	if t == nil || t == k.current {return}
	k.dead = nil
	when !core.FLAT {core.co_kill(t.co)}
	free(t)
}

terminate_thread :: proc(id: i32) -> i64 {
	t := thread(id)
	if t == nil || t == k.current || t.status == .Dormant {return KE_ERROR}
	unwait(t)
	t.wait = .None
	t.status = .Dormant
	t.prio = t.init_prio
	// The coroutine is parked inside a syscall; drop it so a restart begins
	// anew.
	when !core.FLAT {if t.co != nil {core.co_kill(t.co); t.co = nil}}
	return i64(t.id)
}

change_priority :: proc(id: i32, prio: i32) -> i64 {
	t := thread(id)
	if t == nil {return KE_ERROR}
	old := t.prio
	t.prio = prio
	reschedule()
	return i64(old)
}

rotate_ready_queue :: proc(prio: i32) -> i64 {
	if k.current.prio == prio {
		k.seq += 1
		k.current.seq = k.seq
	}
	for t in k.threads[:k.thread_end] {
		if t != nil && t != k.current && t.prio == prio && t.status == .Ready {
			reschedule()
			break
		}
	}
	return KE_OK
}

refer_thread :: proc(id: i32, info: u32) -> i64 {
	t := thread(id)
	if t == nil {return KE_ERROR}
	if info != 0 {
		mem.wr32(info + 0, u32(t.status))
		mem.wr32(info + 4, t.entry)
		mem.wr32(info + 8, t.stack)
		mem.wr32(info + 12, t.stack_size)
		mem.wr32(info + 16, t.gp)
		mem.wr32(info + 20, u32(t.init_prio))
		mem.wr32(info + 24, u32(t.prio))
		mem.wr32(info + 28, t.attr)
		mem.wr32(info + 32, t.option)
		mem.wr32(info + 36, u32(t.wait))
		mem.wr32(info + 40, u32(t.wait_id))
		mem.wr32(info + 44, u32(t.wakeups))
	}
	return i64(t.status)
}

// SleepThread returns the thread's id, whether a pending wakeup lets it
// return at once or a WakeupThread ends the sleep (ps2autotests
// kernel/ee/thread/sleep.expected: "thread id" both ways).
sleep_thread :: proc() -> i64 {
	t := k.current
	if t.wakeups > 0 {
		t.wakeups -= 1
		return i64(t.id)
	}
	block(t, .Sleep, 0)
	return i64(t.wait_result)
}

wakeup_thread :: proc(id: i32) -> i64 {
	t := thread(id)
	if t == nil || t == k.current && !cpu.in_interrupt || t.status == .Dormant {return KE_ERROR}
	if t.wait == .Sleep {
		wake(t, t.id) // sleep_thread's result
		reschedule()
	} else {
		t.wakeups += 1
	}
	return i64(t.id)
}

// A thread not suspended yet, and started. The running thread's own suspend
// takes hold as the kernel next leaves it: until then it runs on, and a wait
// it blocks in ends the suspension (ps2autotests kernel/ee/thread/suspend:
// status 08 right after the call, 01 after a wait).
suspend_thread :: proc(id: i32) -> i64 {
	t := thread(id)
	if t == nil {return KE_ERROR}
	#partial switch t.status {
	case .Wait: t.status = .Wait_Suspend
	case .Ready, .Run: t.status = .Suspend
	case: return KE_ERROR
	}
	return i64(t.id)
}

resume_thread :: proc(id: i32) -> i64 {
	t := thread(id)
	if t == nil {return KE_ERROR}
	#partial switch t.status {
	case .Wait_Suspend: t.status = .Wait
	case .Suspend: make_ready(t); reschedule()
	case: return KE_ERROR
	}
	return i64(t.id)
}

release_wait :: proc(id: i32) -> i64 {
	t := thread(id)
	if t == nil || t.wait == .None {return KE_ERROR}
	unwait(t)
	wake(t, KE_RELEASE_WAIT)
	reschedule()
	return i64(t.id)
}

make_ready :: proc(t: ^Thread) {
	t.status = .Ready
	k.seq += 1
	t.seq = k.seq
}

// Put the current thread to sleep on something and run others until woken.
block :: proc(t: ^Thread, kind: Wait_Kind, id: i32) {
	t.status = .Wait
	t.wait = kind
	t.wait_id = id
	reschedule()
	// FLAT: switched away, with the syscall's result to come as the switch
	// back commits (flat_commit).
	// An idle still owed (flat_idle) may switch away, or wake t and run it
	// on: either way the result is written as the commit ends. In an
	// interrupt handler nothing switches (reschedule returns at once, as on
	// the coroutine), and an idle owed by the interrupted syscall belongs
	// to a thread that may not be waiting at all: the call returns as is.
	when core.FLAT {
		if !cpu.in_interrupt && (k.current != t || flat.idle != .None) {flat.wait[t.id] = true}
	}
}

wake :: proc(t: ^Thread, result: i32) {
	t.wait = .None
	t.wait_result = result
	if t.status == .Wait_Suspend {
		t.status = .Suspend
	} else {
		make_ready(t)
	}
}

// Drop a thread from whatever it waits on.
unwait :: proc(t: ^Thread) {
	if t.wait == .Sema {
		if s := sema(t.wait_id); s != nil {s.waiters -= 1}
	}
}

@(private)
pick_thread :: proc() -> ^Thread {
	best: ^Thread
	for t in k.threads[:k.thread_end] {
		if t == nil || (t.status != .Ready && t.status != .Run) {continue}
		if best == nil || t.prio < best.prio || (t.prio == best.prio && t.seq < best.seq) {
			best = t
		}
	}
	return best
}

// Switch to the highest-priority runnable thread, idling (advancing time to
// the next event) while none is runnable.
// Status as the kernel starts a thread: user mode, COP0/1 usable, EIE and
// IE set, EXL clear.
STATUS_USER :: 0x70030c13 &~ 0x2

reschedule :: proc() {
	if cpu.in_interrupt {return}
	for {
		next := pick_thread()
		if next != nil {
			if next != k.current {switch_to(next)} else {next.status = .Run}
			return
		}
		// FLAT: idling runs events, where a snapshot may be loaded, and
		// the host frames of the syscall this is in would outlive it. The
		// syscall finishes first; flat_commit idles after it (flat_idle).
		when core.FLAT {
			if flat.nest_depth == 0 {
				if flat.idle == .None {flat.idle = .Owed}
				return
			}
		}
		idle()
	}
}

@(private)
switch_to :: proc(next: ^Thread) {
	if cpu.mod_depth > 0 {cpu.fatal("mod: a thread switch (to thread %d) in a mod's before or after hook", next.id)}
	when core.FLAT {
		flat_switch(next)
	} else {
		cur := k.current
		if !cur.restarted {cur.regs = cpu.state}
		cpu.mod_inners[cur.id], cpu.mod_inner = cpu.mod_inner, cpu.mod_inners[next.id]
		cpu.interp_tops[cur.id], cpu.interp_top = cpu.interp_top, cpu.interp_tops[next.id]
		cpu.learned_tops[cur.id], cpu.learned_top = cpu.learned_top, cpu.learned_tops[next.id]
		if cur.status == .Run {cur.status = .Ready}
		k.current = next
		next.status = .Run
		cpu.state_restore(&next.regs)
		core.co_switch(next.co)
		reap()
	}
}

// Guest cycles skipped while every thread waits, for STATS and the compat
// line.
idle_cycles: u64

@(private)
idle :: proc() {
	// Time is frozen in a hook: no event could end the wait.
	if cpu.mod_depth > 0 {cpu.fatal("mod: every thread waits, in a mod's before or after hook")}
	idle_skip()
	// The kernel idles with interrupts enabled, whatever the status of the
	// thread that blocked last.
	status := cpu.state.cop0[12]
	cpu.state.cop0[12] = STATUS_USER
	run_events()
	cpu.state.cop0[12] = status
}

// Skip to the next event.
@(private)
idle_skip :: proc() {
	cpu.par_settle()
	if cpu.state.next_event == max(u64) {cpu.fatal("deadlock: every thread waits and no event is pending")}
	if cpu.state.cycles < cpu.state.next_event {
		idle_cycles += cpu.state.next_event - cpu.state.cycles
		cpu.state.cycles = cpu.state.next_event
	}
}

// ----------------------------------------------------------- semaphores

sema :: proc(id: i32) -> ^Sema {
	if id <= 0 || id >= len(k.semas) {return nil}
	return k.semas[id]
}

SEMA_SPARE_MAX :: len(k.semas)

create_sema :: proc(param: u32) -> i64 {
	for n in 1 ..< len(k.semas) {
		if k.semas[n] != nil {continue}
		s: ^Sema
		if len(k.sema_spare) != 0 {
			s = pop(&k.sema_spare)
			s^ = {}
		} else {
			s = new(Sema)
		}
		s.id = i32(n)
		s.max = i32(mem.rd32(param + 4))
		s.init = i32(mem.rd32(param + 8))
		s.count = s.init
		s.attr = mem.rd32(param + 16)
		s.option = mem.rd32(param + 20)
		k.semas[n] = s
		if core.gamedata.on {gamedata_sema_new(s)}
		return i64(n)
	}
	return KE_ERROR
}

delete_sema :: proc(id: i32) -> i64 {
	s := sema(id)
	if s == nil {return KE_UNKNOWN_SEMID}
	woken := false
	for t in k.threads[:k.thread_end] {
		if t != nil && t.wait == .Sema && t.wait_id == id {
			wake(t, KE_ERROR)
			woken = true
		}
	}
	k.semas[id] = nil
	if len(k.sema_spare) < SEMA_SPARE_MAX {append(&k.sema_spare, s)} else {free(s)}
	if woken {reschedule()}
	return i64(id)
}

signal_sema :: proc(id: i32) -> i64 {
	s := sema(id)
	if s == nil {return KE_UNKNOWN_SEMID}
	if s.waiters > 0 {
		// Wake the waiter that has waited longest among the highest priority.
		best: ^Thread
		for t in k.threads[:k.thread_end] {
			if t == nil || t.wait != .Sema || t.wait_id != id {continue}
			if best == nil || t.prio < best.prio || (t.prio == best.prio && t.seq < best.seq) {best = t}
		}
		s.waiters -= 1
		wake(best, id)
		reschedule()
	} else if s.count < s.max || s.max == 0 {
		s.count += 1
	}
	return i64(id)
}

wait_sema :: proc(id: i32) -> i64 {
	s := sema(id)
	if s == nil {return KE_UNKNOWN_SEMID}
	if s.count > 0 {
		s.count -= 1
		return i64(id)
	}
	s.waiters += 1
	t := k.current
	k.seq += 1
	t.seq = k.seq
	block(t, .Sema, id)
	return i64(t.wait_result)
}

poll_sema :: proc(id: i32) -> i64 {
	s := sema(id)
	if s == nil {return KE_UNKNOWN_SEMID}
	if s.count > 0 {
		s.count -= 1
		return i64(id)
	}
	return KE_SEMA_ZERO
}

refer_sema :: proc(id: i32, info: u32) -> i64 {
	s := sema(id)
	if s == nil {return KE_UNKNOWN_SEMID}
	if info != 0 {
		mem.wr32(info + 0, u32(s.count))
		mem.wr32(info + 4, u32(s.max))
		mem.wr32(info + 8, u32(s.init))
		mem.wr32(info + 12, u32(s.waiters))
		mem.wr32(info + 16, s.attr)
		mem.wr32(info + 20, s.option)
	}
	return i64(id)
}

// --------------------------------------------- interrupts and the clock

// AddIntcHandler, AddDmacHandler: a cause's handlers run in list order, and
// the new one goes at the end for next -1, first for 0, else before the
// handler with that id (at the end when none has it).
add_handler :: proc(list: ^[dynamic]Handler, cause, fn: u32, next: i32, arg: u32) -> i64 {
	id := k.next_handler
	k.next_handler += 1
	at := len(list)
	if next == 0 {
		at = 0
	} else if next != -1 {
		for h, n in list {
			if h.id == next && h.cause == cause {
				at = n
				break
			}
		}
	}
	inject_at(list, at, Handler{id = id, cause = cause, fn = fn, arg = arg, gp = u32(cpu.reg(&cpu.state.r, 28).d[0]), enabled = true})
	return i64(id)
}

remove_handler :: proc(list: ^[dynamic]Handler, cause: u32, id: i32) -> i64 {
	for h, n in list {
		if h.id == id {
			ordered_remove(list, n)
			return KE_OK
		}
	}
	return KE_ERROR
}

set_alarm :: proc(time, fn, arg: u32) -> i64 {
	id := k.next_alarm
	k.next_alarm += 1
	append(&k.alarms, Alarm{
		id = id, deadline = cpu.state.cycles + u64(time) * cpu.video.line, time = time,
		fn = fn, arg = arg, gp = u32(cpu.reg(&cpu.state.r, 28).d[0]),
	})
	update_next_event()
	return i64(id)
}

release_alarm :: proc(id: i32) -> i64 {
	for a, n in k.alarms {
		if a.id == id {
			ordered_remove(&k.alarms, n)
			update_next_event()
			return KE_OK
		}
	}
	return KE_ERROR
}

// SetOsdConfigParam2 and GetOsdConfigParam2 copy `size` bytes between buf
// and the Config2 block from `offset`, as retail does: an offset at or past
// the block's end copies nothing; a range whose u32 sum size + offset ends
// past it is cut at the end; a sum that wraps 2^32 keeps its huge size, which
// retail's copy loop runs 0 times. Retail's Get returns a kernel field that
// is 0 here; libscf ignores it.
osd_config2 :: proc(buf, size, offset: u32, set: bool) {
	if offset >= OSD_CONFIG2_SIZE {return}
	n := size if size + offset <= OSD_CONFIG2_SIZE else OSD_CONFIG2_SIZE - offset
	if n > OSD_CONFIG2_SIZE {return}
	for i in 0 ..< n {
		if set {k.osd_config2[offset + i] = mem.rd8(buf + i)} else {mem.wr8(buf + i, k.osd_config2[offset + i])}
	}
}

// Whether the mode's rate is PAL's 50 Hz or NTSC's 59.94, from now on: the
// vblank and scan line schedules move to it. The field running keeps its
// next edge and has the new mode's blank after it; in a blank, the end stays
// and the field after it is the new mode's.
video_set :: proc(pal: bool) {
	if pal == k.pal {return}
	in_blank := k.vblank_end < k.vblank_start
	old := cpu.video
	k.pal = pal
	video_load()
	if in_blank {
		k.vblank_start = k.vblank_end + cpu.video.frame - cpu.video.blank
	} else {
		k.vblank_end = k.vblank_start + cpu.video.blank
	}
	mem.timer_line_changed(old.line)
	iop.iop_video_changed()
	update_next_event()
}

// cpu.video from the mode k holds.
@(private)
video_load :: proc() {
	cpu.video = cpu.VIDEO_PAL if k.pal else cpu.VIDEO_NTSC
}

// The EE cycles of sound the host mixes at this vblank: from where the last
// one's ended to this one's end. In one mode that is a frame.
mix_span :: proc() -> (from, to: u64) {
	to = k.vblank_end
	from = to - cpu.video.frame if k.mixed == 0 else k.mixed
	return min(from, to), to
}

// Call a guest interrupt handler with the interrupted state preserved.
call_handler :: proc(fn, gp, a0, a1, a2: u32) -> u32 {
	saved := cpu.state
	cpu.reg(&cpu.state.r, 4).d[0] = cpu.sx32(a0)
	cpu.reg(&cpu.state.r, 5).d[0] = cpu.sx32(a1)
	cpu.reg(&cpu.state.r, 6).d[0] = cpu.sx32(a2)
	cpu.reg(&cpu.state.r, 28).d[0] = cpu.sx32(gp)
	cpu.reg(&cpu.state.r, 29).d[0] = INTR_STACK_TOP - 16
	cpu.reg(&cpu.state.r, 31).d[0] = 0
	cpu.host_call(fn)
	ret := u32(cpu.reg(&cpu.state.r, 2).d[0])
	cpu.state_restore(&saved)
	return ret
}

update_next_event :: proc() {
	n := min(k.vblank_start, k.vblank_end)
	for a in k.alarms {n = min(n, a.deadline)}
	for t in mem.timer_next {n = min(n, t)}
	if mem.dma_next_hook != nil {n = min(n, mem.dma_next_hook())}
	n = min(n, iop.iop_wake_ee)
	// A reply still in flight from the IOP. One already due but held (the
	// EE buffer busy or unset, interrupts masked) waits on what frees it.
	if d := iop.sif_next_ee(); d > cpu.state.cycles {n = min(n, d)}
	cpu.event_set(n)
}

// The host's vblank hook, on host memory.
@(private)
vblank_hook_host :: proc() {
	context.allocator = core.host_allocator
	vblank_hook()
}

// Process due events and deliver pending interrupts. Called by recompiled
// code whenever `state.cycles` reaches `next_event`.
//
// While a mod's before or after hook runs (cpu.mod_depth > 0) it handles
// nothing: time is frozen for the hook. It notes that it was due
// (cpu.mod_held), and runs once the hook returns (ps2/mod.odin mod_call).
// Handlers run outside any replacement: a mod_call_original in one is
// fatal.
run_events :: proc() {
	if cpu.mod_depth > 0 {
		cpu.mod_held = true
		cpu.state.next_event = max(u64)
		return
	}
	if cpu.in_interrupt {return}
	when cpu.PAR {if cpu.par_on && !cpu.par_due_hook(cpu.state.cycles) {return}}
	cpu.in_interrupt = true
	inner := cpu.mod_inner
	cpu.mod_inner = nil
	cpu.state.next_event = max(u64) // handlers run without re-entering
	// What the handlers do is the event's doing: the spin probe sees one
	// flag for all of it (ps2/spin.odin).
	dirty := cpu.spin_dirty

	now := cpu.state.cycles
	vblank := now >= k.vblank_start
	if vblank {
		cpu.par_sync()
		k.vblank_start += cpu.video.frame
		k.frame += 1
		mem.gs_csr |= 0x8 // VSINT
		mem.gs_csr ~= 0x2000 // FIELD
		mem.intc_raise(mem.INTC_VBLANK_START)
		if mem.gs_imr & 0x800 == 0 {mem.intc_raise(mem.INTC_GS)}
		// The card's changed blocks reach its image once a frame, here, so
		// none is pending when a snapshot is taken or restored.
		iop.mcraw_flush_all()
		// Snapshots hold the state as of here, before the host's input for
		// the frame, so a loaded one replays with whatever input the host
		// gives it next.
		if core.snap_op != .None {
			// FLAT: the operation is done here, and a load returns with the
			// state it put back: the locals this proc keeps are taken from
			// it again, as a coroutine's stack would be.
			when core.FLAT {flat.dirty = dirty}
			core.snap_yield()
			when core.FLAT {now, dirty = cpu.state.cycles, flat.dirty}
		}
	}
	run_events_rest(inner, dirty, now, vblank)
}

// run_events past the snapshot operation at vblank (vblank: one was due),
// with the locals it keeps. A native build that loaded a FLAT build's state
// file goes on here, as that build would (cross.odin cross_run).
@(private)
run_events_rest :: proc(inner: ^cpu.Mod_Inner, dirty: u32, now: u64, vblank: bool) {
	if vblank {
		vblank_hook_host()
		k.mixed = k.vblank_end
		iop.pad_update()
		iop.dbcman_vblank()
		iop.fmod_vblank()
		if cpu.debug != 0 && k.frame % 120 == 0 {dump_threads()}
	}
	if now >= k.vblank_end {
		k.vblank_end += cpu.video.frame
		mem.intc_raise(mem.INTC_VBLANK_END)
	}
	for n := 0; n < len(k.alarms); {
		a := k.alarms[n]
		if now >= a.deadline {
			ordered_remove(&k.alarms, n)
			call_handler(a.fn, a.gp, u32(a.id), a.time, a.arg)
		} else {
			n += 1
		}
	}
	mem.timer_events(now)
	if mem.dma_events_hook != nil {mem.dma_events_hook(now)}
	// Before delivery, so what the IOP's threads send the EE is pumped now.
	if now >= iop.iop_wake_ee {iop.iop_tick(now)}
	deliver_interrupts()

	cpu.in_interrupt = false
	cpu.mod_inner = inner
	cpu.spin_dirty = dirty | cpu.SPIN_EVENT
	update_next_event()
	// A handler may have readied a thread that outranks the current one.
	if t := pick_thread(); t != nil && t != k.current && t.prio < k.current.prio {
		reschedule()
	}
}

// EI: unmask interrupts, and deliver at once any left pending while masked.
ei :: proc() {
	cpu.spin_dirty |= cpu.SPIN_SIDE
	cpu.state.cop0[12] |= 0x10000
	cpu.par_first()
	if mem.intc_pending & mem.intc_mask != 0 || mem.dmac_stat & (mem.dmac_stat >> 16) & 0x3ff != 0 || iop.sif_next_ee() <= cpu.state.cycles {
		if cpu.in_interrupt {cpu.state.next_event = cpu.state.cycles} else {cpu.event_now()}
	}
}

deliver_interrupts :: proc() {
	// Masked by DI: pending bits stay set in INTC_STAT/D_STAT, where code
	// polling with interrupts off (sceGsSyncV and friends) expects them.
	// EI re-arms delivery.
	if cpu.state.cop0[12] & 0x10001 != 0x10001 {return}
	for {
		iop.sif_pump()
		cpu.par_first()
		pending := mem.intc_pending & mem.intc_mask
		dpending := mem.dmac_stat & (mem.dmac_stat >> 16) & 0x3ff
		if pending == 0 && dpending == 0 {return}
		for cause in u32(0) ..< 15 {
			if pending & (1 << cause) == 0 {continue}
			mem.intc_pending &~= 1 << cause
			if cause == mem.INTC_VBLANK_START && k.vsync_flag != 0 {vsync_flag_fire()}
	for h in k.intc {
				if h.cause == cause && h.enabled {
					if i32(call_handler(h.fn, h.gp, cause, h.arg, 0)) < 0 {break} // a negative return ends the chain
				}
			}
		}
		for ch in u32(0) ..< 10 {
			if dpending & (1 << ch) == 0 {continue}
			mem.dmac_stat &~= 1 << ch
			for h in k.dmac {
				if h.cause == ch && h.enabled {
					if i32(call_handler(h.fn, h.gp, ch, h.arg, 0)) < 0 {break} // a negative return ends the chain
				}
			}
		}
	}
}

// A vblank start interrupt is taken with SetVSyncFlag's flag pointer set:
// store 1 through it and, with a CSR pointer, the GS CSR as a read of the
// register gives it, 64 bits wide. Both pointers are cleared, so the next
// vblank stores nothing until the program sets them again. With no flag
// pointer the CSR pointer is left alone and nothing is stored.
@(private = "file")
vsync_flag_fire :: proc() {
	mem.wr32(k.vsync_flag, 1)
	k.vsync_flag = 0
	if k.vsync_csr == 0 {return}
	mem.wr64(k.vsync_csr, u64(mem.gs_csr) | mem.GS_CSR_ID)
	k.vsync_csr = 0
}

// Called on every vblank start, for the host side (present, input, pacing).
vblank_hook: proc() = proc() {}

dump_threads :: proc() {
	cpu.par_sync()
	fmt.eprintfln("--- frame %d, current thread %d", k.frame, k.current.id)
	for t in k.threads[:k.thread_end] {
		if t == nil {continue}
		regs := t == k.current ? cpu.state : t.regs
		fmt.eprintfln("thread %2d prio %3d %v wait %v/%d entry %08x ra %08x sp %08x",
			t.id, t.prio, t.status, t.wait, t.wait_id, t.entry, u32(cpu.reg(&regs.r, 31).d[0]), u32(cpu.reg(&regs.r, 29).d[0]))
		// Words on the stack that point into code: likely return addresses.
		sp := u32(cpu.reg(&regs.r, 29).d[0]) & 0x0fffffff
		fmt.eprint("    stack:")
		for o: u32 = 0; o < 0x200 && sp + o + 4 <= mem.RAM_SIZE; o += 4 {
			w := mem.ram_slice(sp + o, 4)
			v := u32(w[0]) | u32(w[1]) << 8 | u32(w[2]) << 16 | u32(w[3]) << 24
			if v >= cpu.text_lo && v < cpu.text_hi && v & 3 == 0 {fmt.eprintf(" %x", v)}
		}
		fmt.eprintln()
	}
	for s in k.semas {
		if s == nil {continue}
		fmt.eprintf("sema %d %d/%d w%d  ", s.id, s.count, s.max, s.waiters)
	}
	fmt.eprintln()
	fmt.eprintfln("intc mask %x pend %x  dmac stat %08x  status %08x  gs csr %x imr %x  vif1 chcr %x gif chcr %x",
		mem.intc_mask, mem.intc_pending, mem.dmac_stat, cpu.state.cop0[12], mem.gs_csr, mem.gs_imr, mem.dma_reg(mem.DMA_VIF1, 0)^, mem.dma_reg(mem.DMA_GIF, 0)^)
	for h in k.intc {fmt.eprintf("intc %d:%x%s ", h.cause, h.fn, h.enabled ? "" : "(off)")}
	for h in k.dmac {fmt.eprintf("dmac %d:%x%s ", h.cause, h.fn, h.enabled ? "" : "(off)")}
	fmt.eprintln()
}

// Emulated state, saved and restored by snapshots (snap.odin).
kernel_snap :: proc() {
	core.snap_add(&k)
	core.snap_add(&idle_cycles)
	flat_snap()
	// The table follows the state an exec left (exec.odin).
	append(&core.snap_hooks, core.Snap_Hook{save = proc(_: int) {}, load = proc(_: int) {
		cpu.dispatch_set(!k.exec.text_off)
		video_load()
		// wasm32: and the functions ram holds as booted (exec.odin).
		when ODIN_ARCH == .wasm32 {if !k.exec.text_off && k.exec.text_ok {text_apply("snapshot load")}}
	}})
}
