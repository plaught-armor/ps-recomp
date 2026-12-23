// IOP CPU test: psx_cpu's R3000 run as the IOP over iop_ram, with
// hand-assembled words. A store to 0x00200010 lands in RAM through the 2 MiB
// mirror and leaves the HLE's own area at that IOP address alone; a kseg1
// load reads it back; a kseg1 store to SPU2 (0x1f900000), outside psx's
// device window, reaches io_far_write at its physical address; `jr ra`
// returns from interp_run; the IOP has no GTE. A snapshot restores RAM and
// the map of logged device addresses, which grows after the save: after the
// load it is empty again and grows cleanly.
//
// sysmem: the EE heap RPC's addresses equal the bump allocator's it replaced
// for allocs, newest-block frees and size 0; first-fit, top-down, fixed
// address, free and merge. IRX: a synthetic module is parsed, relocated
// (each type, HI16/LO16 pairing with and without a carry, two HI16 to one
// LO16) and scanned for its library tables, with magic words outside a
// table rejected; a bad type and an orphan HI16 are refused.
//
// loadcore: synthetic modules are loaded and started. An import of a
// registered export is patched to jump to it; a pending one is patched when
// a later module registers its library, and a call before that is a compat
// row; a module allocates through its sysmem stub; an unknown function
// returns -1 with one compat row and fails the load; a failed load undoes
// what it registered, mapped, patched in another module and allocated; a
// NO_RESIDENT_END start frees the module; a spinning start runs out of its
// budget; a snapshot restores the loader, and a load after it lands where
// the first did.
//
// IOP threads: a start makes a semaphore and two threads, which run after it
// returns, best priority first; a signal that wakes a better thread yields to
// it at once. A start that waits with no thread ready fails with one compat
// row, and the undo deletes its threads, semaphores and coroutines. A path
// whose load failed is not run again until a library registers or a load
// succeeds. A thread spinning after its start returned spends
// the budget: the load still succeeds, with one compat row, and the thread
// stays ready with its context saved. intrman, printf, strtol, memset and
// memcpy answer as the C library does. A snapshot taken while a thread waits
// restores it, coroutine stack included, so a signal after the load wakes it
// where it waited.
//
// Commands: a packet the EE sends to a command with a module's handler runs
// it, and the thread it signals runs at once; that thread's DelayThread
// wakes at the cycle integer math gives, a large delay included, and the
// EE's next event moves up to that wake. The EE's events at the wake run
// the thread, and what it sends with sceSifSendCmd is in EE RAM when they
// return. One coroutine serves every handler; one that waits is stopped
// with a compat row and its coroutine killed, and the next delivery makes
// another. The loader's reset kills it.
//
// libsd: a block transfer libsd starts plays its buffer de-interleaved from
// the ADMA layout at its core's BVOL, wrapping when it loops, silent once
// stopped or at BVOL 0. Its transfer
// handler runs at each half of the buffer (and a one-shot's end, not past
// it), with a0 the channel, the EE's wake set to the crossing and the thread
// it signals running after it; one started inside its buffer crosses at the
// next half, and with no handler a block adds no wake and runs nothing. A
// snapshot before the first crossing restores the handler and drops the
// coroutine made since. Voice transfers write and read sound RAM, a keyed
// voice plays with ENVX at full, VOLX is its volume and a VOLL sweep moves
// VOLXL alone. A voice entering the block at IRQA of a core with its IRQ
// enabled runs the SPU2 handler once, a0 the core's bit, for either core,
// and the IRQ is off after; so does the input area's read reaching IRQA, at
// the EE cycle it takes that position, restored pending by a snapshot. The
// input area plays at BVOL, its read at IRQA the sample at that cycle; a
// block playing into a core takes its place, at the same BVOL. The other
// VOLL sweeps step as PCSX2's, bit 12 turning the step, and a write keeps
// the counter; it counts as PCSX2's, clamping only at a step, an
// exponential decrease rounding down, at shift 27 adding 1 and at step 3
// 0, and a sweep steps on a voice not playing. A voice transfer runs its
// channel's handler. A stopped voice still runs through its blocks and
// raises the IRQ at IRQA. Undecoded ids are compat rows; the loader's reset
// clears the handlers.
//
// cdvdman and ioman, on a synthetic disc image: SearchFile writes a file's
// record and a miss leaves it; sceCdRead copies whole sectors from the lsn
// to the buffer, zeros past the volume, and a data pattern reads nothing
// with a compat row; sceCdInit and sceCdMmode return 1; sceCdGetReadPos is
// 0 idle and after a read, no read being in flight. sceCdCallback
// returns the previous callback; a read's runs at the next tick, a0 1, and
// not for a refused read or with none set; a snapshot restores it pending;
// one that waits is a row; a failed load's is put back. ioman's open,
// read, lseek and close share fileio's fd table: a read over sectors gets
// the file's bytes, a closed fd is bad and then reused, fileio's reset
// closes ioman's files, a write open fails as fileio's, and another device
// is a compat row.
//
// cdvdfsv's SearchFile server, on a dual-layer image: an old 0x124 request
// reads its path at 0x20 and gets a 0x20 record, as does any size but 0x128
// and 0x12c; 0x128 searches the first layer; any nonzero layer word searches
// the second; a miss writes nothing. ReadDvdDualInfo answers on_dual 1 and
// the second layer's start there, on a single-layer image on_dual 0 and the
// image's sector count.
//
// padman: GetButtonMask, SetButtonMask, SetVref, GetPortMax and GetSlotMax
// answer in the result word each uses, 0 for a socket not open; a button
// mask sets the pad data's mode as the wire pad's 0x4f does: pressures and
// length 20 for the full mask, analog without them, digital for a partial
// one, back to analog on Open. GetSlotMax is 4 once the multitap is open.
// An unknown command is a row answered 0.
//
// dbcman: a pad socket on port 0 binds, its link flag 1 in the flag buffer
// and its block at A and B by turns with the host input, a DualShock in
// analog mode; pad port 1 and both card ports stay unbound, flag 0, so the
// game sees no memory card. Each control function and each pad command
// answers in its result word, with the errors for a bad or unbound socket, a
// full table and a bad command word; the fast and large servers run a driver
// call and skip one larger than their buffer; delete unbinds. The disc's
// device modules are Sony ones, a trailing space in a name included.
//
// cdvdfsv's CDDA read of no sectors, ps2sdk's probe, clears the align
// block's sizes.
//
// card dirty tracking: a rollback commit forgets a key RB_FRAMES commits
// after it last changed, not before; a rollback rewind returns the keys
// sorted and keeps them, restamped; a save-state load forgets them all;
// while host writes are off a commit counts nothing and a rewind returns
// none. String keys are the store's own copies.
//
// mc getinfo: mcserv's GetInfo says new card (-1) on a port's first call,
// the same card (0) after; an IOP reset makes each card new again.
//
// mc2: the raw card behind mc2_d, its image in a temp dir. Port 0 a blank
// card, port 1 none (its socket unbound). Each command: the status at A,
// then B, seq counting, 0x2080 at +8; a read's pages at A+0x80 and its
// status at A, no flip; ECC computed on write, one flipped bit corrected
// in what the EE gets and never written back, two refused; past the card,
// 0. A write through the backup blocks, an interrupted one found and
// restored, the markers' other cases; copy, erase, fill; an unknown
// command, one row. The image made at the first write, each changed block
// in place; nothing with host writes off. A save state restores the card,
// not the image; after it the card is not the image's, so a write goes to a
// side copy, a whole image, the image's bytes unchanged; a save state whose
// card is the image's sends writes to the image again. A rollback rewind
// writes the image back. A new card:
// until 13 acknowledges it, 2, a stale push, no 0x2080, seq not counted;
// then commands taken. Images read in at init, one of
// the wrong size refused and kept.
//
// sdrdrv: a user command handler's slot, range and previous handler; an
// EE RPC to a set slot is a row answered 0; snapshot, reset and undo.
//
// timrman: allocation order and errors; a sysclock timer's compare handler
// at its cycle, its v0 the next compare and 0 a stop; catching up; -100 and
// a stop with a row from interrupt context; 16-bit compares; another source
// a row; snapshot, reset and undo.
package main

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "ps:core"
import "ps:core/disc"
import iop "ps:ps2/iop"
import cpu "ps:ps2/cpu"
import kernel "ps:ps2/kernel"
import mem "ps:ps2/mem"
import r3000 "ps:psx/cpu"
import "ps:tests/discimg"

CODE :: 0x1000
GROW :: 0x2000 // loads from SPU2, one per new device address
GROWN :: 16 // enough for the map to reallocate twice

failed: bool
snap: core.Snapshot
loaded: bool // not emulated state: tells the run after the load apart
far: [dynamic][3]u32 // io_far_write's address, value, size

check :: proc(ok: bool, what: string, loc := #caller_location) {
	if !ok {
		fmt.eprintfln("FAIL %s (line %d)", what, loc.line)
		failed = true
	}
}

game :: proc(_: rawptr) {
	check(raw_data(iop.iop_ram) == &r3000.ram[0], "iop_ram is the R3000's RAM")
	check(r3000.gte_cmd == nil && r3000.gte_read == nil && r3000.gte_write == nil, "no GTE")
	check(r3000.bios_entry == iop.iop_hle_entry && r3000.ram_keep == nil, "the IOP's stubs, no RAM watch")
	check(len(r3000.dispatch.fixed) == r3000.RAM_SIZE / 4, "an empty dispatch table, mapped read-only")
	io_far_write := r3000.io_far_write
	r3000.io_far_write = proc(a, v: u32, size: u32) {append(&far, [3]u32{a, v, size})}

	hle := (^u32)(raw_data(iop.iop_mem(0x200010, 4)))
	hle^ = 0x5a5a5a5a
	code := [?]u32 {
		0x3c080020, // lui   t0, 0x0020
		0x3c09dead, // lui   t1, 0xdead
		0x3529beef, // ori   t1, t1, 0xbeef
		0xad090010, // sw    t1, 0x10(t0)
		0x3c0aa000, // lui   t2, 0xa000
		0x8d4b0010, // lw    t3, 0x10(t2)
		0x3c0cbf90, // lui   t4, 0xbf90
		0xad890000, // sw    t1, 0(t4)
		0x03e00008, // jr    ra
		0x00000000, // nop
	}
	for w, i in code {(^u32)(&iop.iop_ram[CODE + 4 * i])^ = w}
	guest_run(CODE, true)

	check((^u32)(&iop.iop_ram[0x10])^ == 0xdeadbeef, "store through the mirror lands in RAM")
	check(hle^ == 0x5a5a5a5a, "the HLE's area untouched by IOP code")
	check(r3000.state.r[11] == 0xdeadbeef, "kseg1 load reads RAM")
	check(len(far) == 1 && far[0] == {0x1f900000, 0xdeadbeef, 4}, "SPU2 store reaches io_far_write")
	check(r3000.state.cycles == u64(len(code)) * r3000.CYCLES_PER_INSN, "every word ran once")
	far_hook := r3000.io_far_write
	r3000.io_far_write = io_far_write
	test_spad_hi()
	r3000.io_far_write = far_hook

	(^u32)(&iop.iop_ram[GROW])^ = 0x3c0cbf90 // lui t4, 0xbf90
	for k in u32(0) ..< GROWN {(^u32)(&iop.iop_ram[GROW + 4 + 4 * k])^ = 0x8d8d0000 | 4 * k} // lw t5, 4k(t4)
	(^u32)(&iop.iop_ram[GROW + 4 + 4 * GROWN])^ = 0x03e00008 // jr ra
	(^u32)(&iop.iop_ram[GROW + 8 + 4 * GROWN])^ = 0
	check(len(iop.iop_io_seen) == 0, "no device address read yet")
	core.snap_op, core.snap_target = .Save, &snap
	core.snap_yield()
	// Here after the save, and again after the load.
	if !loaded {
		guest_run(GROW, true)
		check(len(iop.iop_io_seen) == GROWN, "each SPU2 address logged once")
		(^u32)(&iop.iop_ram[0x10])^ = 0
		loaded = true
		core.snap_op, core.snap_target = .Load, &snap
		core.snap_yield()
	}
	check((^u32)(&iop.iop_ram[0x10])^ == 0xdeadbeef, "IOP RAM restored by the snapshot")
	check(len(iop.iop_io_seen) == 0, "logged addresses restored by the snapshot")
	guest_run(GROW, true)
	check(len(iop.iop_io_seen) == GROWN, "the restored map grows again")
	for k in u32(0) ..< GROWN {check(0x1f900000 + 4 * k in iop.iop_io_seen, "SPU2 address in the map")}

	test_heap()
	test_sysmem()
	test_irx()
	test_loader_snap()
	test_loader()
	test_modload()
	test_stop_unload()
	test_threads()
	test_failed_paths()
	test_irx_mem_size()
	test_thread_budget()
	test_libc()
	test_sysclib()
	test_import_major()
	test_sony_stream()
	test_thread_snap()
	test_event_flags()
	test_event_snap()
	test_event_undo()
	test_sio2_lock()
	test_sio2_lock_snap()
	test_sio2_lock_undo()
	test_sio2_lock_undo_held()
	test_sio2_stat()
	test_ds2()
	test_padman()
	test_padman_rom()
	test_dbcman()
	test_dbcman_900()
	test_sifcmd()
	test_other_data()
	test_cmd_deliver()
	test_reply_due()
	test_reply_pool()
	test_rpc_bind()
	test_rpc()
	test_rpc_own_loop()
	test_rpc_remove()
	test_rpc_self_remove()
	test_cdvd_poff()
	test_rpc_client()
	test_rpc_pool_kept()
	test_c1_gaps()
	test_msgbx()
	test_start_intr()
	test_call_context()
	test_sifman()
	test_sif_dma_intr()
	test_sif_dma_stat()
	test_libsd()
	test_fpool()
	test_vpool()
	test_iop_more()
	test_vblank_line()
	test_vblank_samples()
	test_video_pal()
	test_cdvdman()
	test_cdvd_search_server()
	test_fileio_getstat()
	test_state_disc()
	test_cd_type()
	test_sdrdrv()
	test_sdr_thread()
	test_timrman()
	test_timer_intr()
	test_system_time()
	test_alarm()
	test_wakeup_cancel()
	test_release_wait()
	test_error_rows()
	test_intr_undo()
	test_create_thread()
	test_vblank()
	test_vblank_handlers()
	test_fallback()
	test_usbd()
	test_boot_gaps()
	test_card_dirty()
	test_mc2()
	test_mc_get_info_reboot()
	test_mc_rom()
	test_mc_side()
	test_sd_mmix()
	test_fmod_stream_sample()
	test_cd_empty_read()
	test_sd_mvol() // last: it leaves the master volumes off unity

	if failed {os.exit(1)}
	fmt.println("ok ps2_iop")
	os.exit(0)
}

main :: proc() {
	core.snap_init(1 << 23) // room for the card tests' blocks and a state file's load
	iop.sif_snap()
	iop.spu_snap()
	iop.mcraw_snap()
	iop.mcserv_snap()
	mem.mem_init()
	iop.sif_init()
	context.allocator = core.emu_allocator()
	iop.mcserv_init() // the cards on the emulator heap
	when core.FLAT {
		game(nil)
	} else {
		core.co_allocator = context.allocator
		core.snap_run(core.co_create(game, nil))
	}
}

// The scratchpad past the PS1 bus's 1KB is memory, and the base register
// reads back what was written.
test_spad_hi :: proc() {
	r3000.sw(0x1f800400, 0x11223344)
	r3000.sh(0x1f800ffe, 0xbeef)
	r3000.sb(0x1f80085c, 0x5a)
	check(r3000.lw(0x1f800400) == 0x11223344 && r3000.lbu(0x1f800401) == 0x33, "spad: a word above the PS1 1KB reads back, by byte too")
	check(r3000.lh(0x1f800ffe) & 0xffff == 0xbeef && r3000.lbu(0x1f80085c) == 0x5a, "spad: its last halfword and a byte read back")
	check(r3000.lw(0xbf800400) == 0x11223344, "spad: through kseg1 too")
	r3000.sw(0xbffe0144, 0x1f800000)
	check(r3000.lw(0xbffe0144) == 0x1f800000, "spad: the base register reads back")
	n := len(iop.iop_io_seen)
	_ = r3000.lw(0x1f800ffc)
	check(len(iop.iop_io_seen) == n, "spad: no unmapped note")
	r3000.sw(0x1f800400, 0)
	r3000.sw(0xbffe0144, 0)
}

// The EE heap's allocator before sysmem: a bump over 0x40000..0x100000 that
// takes back only the newest block.
Bump :: struct {
	top, last: u32,
}

bump_alloc :: proc(b: ^Bump, req: u32) -> u32 {
	size := (req + 0xff) &~ 0xff
	if b.top + size > 0x100000 {return 0}
	a := b.top
	b.last = a
	b.top += size
	return a
}

bump_free :: proc(b: ^Bump, a: u32) {
	if a == b.last && b.last != 0 {b.top, b.last = b.last, 0}
}

test_heap :: proc() {
	iop.sys_init()
	b := Bump{top = 0x40000}
	// >= 0 allocates that many bytes (0 is a size-0 alloc); -1 frees the
	// latest result, a second time too.
	ops := [?]i32{0x10, 0x100, 0x101, 0, 0x2345, -1, 0x80, -1, -1, 0, -1, 0, 0x400, -1, 0x1000, 0x7f, -1, -1}
	got: [dynamic]u32
	defer delete(got)
	for op, i in ops {
		switch {
		case op >= 0:
			want := bump_alloc(&b, u32(op))
			a := iop.iop_heap_alloc(u32(op))
			check(a == want, fmt.tprintf("heap op %d: alloc %x at %x, bump %x", i, op, a, want))
			append(&got, a)
		case:
			a := got[len(got) - 1]
			bump_free(&b, a)
			iop.iop_heap_free(a)
		}
	}
	check(iop.iop_heap_alloc(0x40) == bump_alloc(&b, 0x40), "heap: next alloc after the sequence")
}

test_sysmem :: proc() {
	iop.sys_init()
	a := iop.sys_alloc(.Low, 0x100)
	b := iop.sys_alloc(.High, 0x1ff)
	c := iop.sys_alloc(.Addr, 0x100, 0x80000)
	check(a == 0x40000 && b == 0x1ffe00 && c == 0x80000, "sysmem: low, high, fixed")
	check(iop.sys_alloc(.Addr, 0x100, 0x80080) == 0, "sysmem: fixed address unaligned")
	check(iop.sys_alloc(.Addr, 0x100, 0x80000) == 0, "sysmem: fixed address taken")
	d := iop.sys_alloc(.Low, 0x40000)
	check(d == 0x80100, "sysmem: first fit skips a gap too small")
	check(iop.sys_alloc(.Low, 0x200000) == 0, "sysmem: larger than RAM")
	check(iop.sys_free(c) && !iop.sys_free(c), "sysmem: free once")
	check(iop.sys_alloc(.Low, 0x40000) == 0x40100, "sysmem: freed block merges with its gap")
	largest, total := iop.sys_free_sizes()
	check(largest == 0x1ffe00 - 0xc0100 && total == largest, "sysmem: free sizes")
	iop.sys_init()
	check(iop.iop_heap_alloc_at(1, 0x100, 0) == 0x1fff00, "heap rpc alloc_at: high")
	check(iop.iop_heap_alloc_at(2, 0x100, 0x80080000) == 0x80000, "heap rpc alloc_at: fixed address, kseg0 masked")
	check(iop.iop_heap_alloc_at(0, 0x100, 0x12345) == 0x40000, "heap rpc alloc_at: low ignores the address")
	check(iop.iop_heap_alloc_at(3, 0x100, 0) == 0, "heap rpc alloc_at: unknown kind gets 0")
}

IRX_BASE :: 0x40000

// The synthetic module's text: relocated words, an import table of two stubs
// to "sysmem", an export table of two functions, and three magic words that
// head no table.
irx_text := [?]u32 {
	0x00000060, // 0x00 R_MIPS_32 -> base + 0x60
	0x0c000018, // 0x04 jal 0x60, R_MIPS_26
	0x3c080001, // 0x08 lui t0, 1           HI16
	0x3c090002, // 0x0c lui t1, 2           HI16, the same LO16
	0x25088000, // 0x10 addiu t0, t0, -0x8000  LO16: carries into the HI16s
	0x3c0a0000, // 0x14 lui t2, 0           HI16
	0x254a7ff0, // 0x18 addiu t2, t2, 0x7ff0   LO16: no carry
	0x8f880010, // 0x1c lw t0, 0x10(gp)     GPREL16: unchanged
	0x00001234, // 0x20 R_MIPS_NONE
	IMPORT, 0, 0x0102, 0x6d737973, 0x00006d65, // 0x24 import "sysmem" 1.2
	JR_RA, 0x24000004, JR_RA, 0x24000005, 0, 0, // 0x38 stubs 4, 5; end
	EXPORT, 0, 0x0101, 0x74736574, 0x00646f6d, // 0x50 export "testmod" 1.1
	0x00000070, 0x00000074, 0, // 0x64 R_MIPS_32 each; end
	JR_RA, 0, // 0x70
	IMPORT, 0x00001234, // 0x78 a next link: no table
	EXPORT, 0, 0x0000ffff, 0x74736574, 0x00646f6d, 0, 0, 0, // 0x80 major version 0xff
	IMPORT, 0, 0x0101, 0x00000078, 0, JR_RA, 0x24000001, JR_RA, // 0xa0 stubs run off the text
}
IMPORT :: 0x41e00000
EXPORT :: 0x41c00000
JR_RA :: 0x03e00008

Rel :: struct {
	off, type: u32,
}

irx_rels := [?]Rel{{0x00, 2}, {0x04, 4}, {0x08, 5}, {0x0c, 5}, {0x10, 6}, {0x14, 5}, {0x18, 6}, {0x1c, 7}, {0x20, 0}, {0x64, 2}, {0x68, 2}}

// The synthetic module's IRX file with relocations `rels`.
build_irx :: proc(rels: []Rel) -> []u8 {
	return build_file("testmod", irx_text[:], rels, 0x10)
}

// An IRX file of module `name`: ELF header, the IOPMOD and PT_LOAD headers,
// the module info, `text` at 0x100 and 0x40 bytes of bss, then one SHT_REL
// section of `rels`.
build_file :: proc(name: string, text: []u32, rels: []Rel, entry: u32) -> []u8 {
	TEXT :: 0x100
	text_size := u32(len(text) * 4)
	rel := TEXT + text_size
	sh := rel + u32(len(rels) * 8)
	f := make([]u8, sh + 80, context.temp_allocator)
	w32 :: proc(f: []u8, o: u32, v: u32) {endian.put_u32(f[o:], .Little, v)}
	w16 :: proc(f: []u8, o: u32, v: u16) {endian.put_u16(f[o:], .Little, v)}
	copy(f, "\x7fELF\x01\x01\x01")
	w16(f, 16, 0xff80)
	w16(f, 18, 8)
	w32(f, 20, 1)
	w32(f, 28, 0x34)
	w32(f, 32, sh)
	w16(f, 40, 52)
	w16(f, 42, 32)
	w16(f, 44, 2)
	w16(f, 46, 40)
	w16(f, 48, 2)
	w32(f, 0x34, 0x70000080) // PT_SCE_IOPMOD
	w32(f, 0x38, 0x74)
	w32(f, 0x54, 1) // PT_LOAD at 0
	w32(f, 0x58, TEXT)
	w32(f, 0x64, text_size)
	w32(f, 0x68, text_size + 0x40)
	// module info: entry, gp, text, data, bss, version, name
	for v, i in ([?]u32{0, entry, 0x8010, text_size, 0, 0x40}) {w32(f, 0x74 + u32(i) * 4, v)}
	w16(f, 0x74 + 24, 0x0102)
	copy(f[0x74 + 26:TEXT], name)
	for v, i in text {w32(f, TEXT + u32(i) * 4, v)}
	for r, i in rels {
		w32(f, rel + u32(i) * 8, r.off)
		w32(f, rel + u32(i) * 8 + 4, r.type)
	}
	w32(f, sh + 40 + 4, 9) // SHT_REL; section 0 is the null one
	w32(f, sh + 40 + 16, rel)
	w32(f, sh + 40 + 20, u32(len(rels) * 8))
	return f
}

// Loads file `f` at IRX_BASE as a loader would, and relocates it.
load_irx :: proc(f: []u8) -> (x: iop.Irx, img: []u8, err: iop.Irx_Error, detail: u32) {
	ok: bool
	x, ok = iop.irx_parse(f)
	check(ok, "irx: parses")
	size, _ := iop.irx_mem_size(x)
	img = iop.iop_ram[IRX_BASE:][:size]
	copy(img, f[x.file_off:][:x.file_size])
	for &b in img[x.file_size:] {b = 0}
	err, detail = iop.irx_relocate(f, img, IRX_BASE)
	return
}

test_irx :: proc() {
	x, img, err, _ := load_irx(build_irx(irx_rels[:]))
	check(x.name == "testmod" && x.version == 0x0102 && x.entry == 0x10 && x.gp == 0x8010, "irx: module info")
	check(x.text_size == 0xc0 && x.bss_size == 0x40 && x.file_off == 0x100 && x.file_size == 0xc0, "irx: sizes")
	check(err == .None, "irx: relocates")
	want := [?][2]u32 {
		{0x00, 0x00040060},
		{0x04, 0x0c010018},
		{0x08, 0x3c080005}, // naive (high half only) would be 4
		{0x0c, 0x3c090006},
		{0x10, 0x25088000},
		{0x14, 0x3c0a0004},
		{0x18, 0x254a7ff0},
		{0x1c, 0x8f880010},
		{0x20, 0x00001234},
		{0x64, 0x00040070},
		{0x68, 0x00040074},
	}
	for ov in want {
		off, v := ov[0], ov[1]
		got, _ := endian.get_u32(img[off:], .Little)
		check(got == v, fmt.tprintf("irx: word %02x is %08x, want %08x", off, got, v))
	}

	tables := iop.irx_tables(img[:x.text_size], IRX_BASE)
	defer delete(tables)
	check(len(tables) == 2, fmt.tprintf("irx: %d tables found, want 2", len(tables)))
	if len(tables) == 2 {
		im, ex := tables[0], tables[1]
		check(im.off == 0x24 && im.imports && im.version == 0x0102 && im.count == 2, "irx: import table")
		check(string(im.name[:6]) == "sysmem" && im.name[6] == 0, "irx: import name")
		check(ex.off == 0x50 && !ex.imports && ex.version == 0x0101 && ex.count == 2, "irx: export table")
		check(string(ex.name[:7]) == "testmod", "irx: export name")
	}

	bad := [?]Rel{{0x00, 2}, {0x04, 3}}
	_, _, err2, detail := load_irx(build_irx(bad[:]))
	check(err2 == .Type && detail == 3, "irx: R_MIPS_REL32 refused")
	orphan := [?]Rel{{0x08, 5}, {0x10, 6}, {0x14, 5}}
	_, _, err3, at := load_irx(build_irx(orphan[:]))
	check(err3 == .Orphan_Hi16 && at == 0x14, "irx: orphan HI16 refused")

	f := build_irx(irx_rels[:])
	endian.put_u16(f[16:], .Little, 2)
	_, ok := iop.irx_parse(f)
	check(!ok, "irx: an executable ELF is no IRX")
}

// File `f` from build_file with its module info's bss and its p_memsz changed.
irx_sizes :: proc(f: []u8, bss, memsz: u32) -> []u8 {
	endian.put_u32(f[0x88:], .Little, bss)
	endian.put_u32(f[0x68:], .Little, memsz)
	return f
}

test_irx_mem_size :: proc() {
	size_of_file :: proc(bss, memsz: u32) -> (u32, bool) {
		x, ok := iop.irx_parse(irx_sizes(build_irx(irx_rels[:]), bss, memsz))
		check(ok, "irx size: parses")
		return iop.irx_mem_size(x)
	}
	TEXT :: 0xc0
	RAM :: iop.IOP_RAM_SIZE
	s, ok := size_of_file(0x40, TEXT + 0x40)
	check(ok && s == TEXT + 0x40, "irx size: info and p_memsz agree")
	s, ok = size_of_file(0, TEXT + 0x100)
	check(ok && s == TEXT + 0x100, "irx size: p_memsz over an info with no bss")
	s, ok = size_of_file(0x40, TEXT)
	check(ok && s == TEXT + 0x40, "irx size: info over p_memsz")
	s, ok = size_of_file(0, RAM)
	check(ok && s == RAM, "irx size: all of RAM fits")
	_, ok = size_of_file(0, TEXT - 1)
	check(!ok, "irx size: p_memsz under the file's bytes refused")
	_, ok = size_of_file(0, RAM + 1)
	check(!ok, "irx size: p_memsz over RAM refused")
	_, ok = size_of_file(0, 0xffffffff)
	check(!ok, "irx size: largest p_memsz refused")
	_, ok = size_of_file(RAM + 1 - TEXT, TEXT)
	check(!ok, "irx size: info over RAM refused")
	_, ok = size_of_file(0xffffff41, TEXT) // wraps to 1 in 32 bits
	check(!ok, "irx size: info that wraps refused")

	// A load: the block holds p_memsz, zeroed past the file's bytes, a relocation
	// lands past what the module info says, and the next block starts after it.
	refs := [?]Rel{{TEXT_MEM + 0x10, 2}}
	TEXT_MEM :: 8
	text := [?]u32{JR_RA, 0x24020000}
	f := irx_sizes(build_file("modsz", text[:], refs[:], 0), 0, TEXT_MEM + 0x100)
	fresh()
	for &b in iop.iop_ram[iop.SYS_BASE:][:0x1000] {b = 0xaa}
	id, _ := iop.iop_load(f, "modsz", nil)
	check(id > 0, "irx size: loads")
	base := module_base(id)
	for m in iop.iop_loader.modules {
		if i32(m.id) == id {check(m.size == TEXT_MEM + 0x100, "irx size: module block")}
	}
	check(iop.iop_u32(base + TEXT_MEM + 0x10)^ == base, "irx size: relocation past the module info")
	dirty := 0
	for i in u32(TEXT_MEM) ..< TEXT_MEM + 0x100 {
		if i &~ 3 != TEXT_MEM + 0x10 && iop.iop_ram[base + i] != 0 {dirty += 1}
	}
	check(dirty == 0, "irx size: zeroed to p_memsz")
	next := iop.sys_alloc(.Low, 0x10)
	check(next >= base + TEXT_MEM + 0x100, "irx size: next block past p_memsz")

	// A refused one takes the failed load's path and leaves nothing allocated.
	refuse :: proc(path: string, bss, memsz: u32, what: string) {
		text := [?]u32{JR_RA, 0x24020000}
		f := irx_sizes(build_file(path, text[:], nil, 0), bss, memsz)
		key := core.Compat_Key{.Iop_Fallback, core.compat_name(path), 0}
		fresh()
		rows := core.compat.calls[key].n
		id, _ := iop.iop_load(f, path, nil)
		check(id == iop.KE_ERROR && core.compat.calls[key].n == rows + 1, fmt.tprintf("irx size: %s fails the load", what))
		check(len(iop.sys_blocks) == 0 && len(iop.iop_loader.modules) == 0, fmt.tprintf("irx size: %s leaves nothing", what))
		id, _ = iop.iop_load(f, path, nil)
		check(id == iop.KE_ERROR, fmt.tprintf("irx size: %s is not tried again", what))
	}
	refuse("modsz1", 0, 4, "p_memsz under the file's bytes")
	refuse("modsz2", 0, iop.IOP_RAM_SIZE + 1, "p_memsz over RAM")
	refuse("modsz3", iop.IOP_RAM_SIZE, 8, "info over RAM")
	refuse("modsz4", 0, iop.IOP_RAM_SIZE, "a block over sysmem's range")
}

// A module's text as it is assembled: words, and their relocations.
Asm :: struct {
	w:    [dynamic]u32,
	rels: [dynamic]Rel,
}

at :: proc(a: ^Asm) -> u32 {return u32(len(a.w)) * 4}
put :: proc(a: ^Asm, words: ..u32) {append(&a.w, ..words)}
put_rel :: proc(a: ^Asm, w, type: u32) {
	append(&a.rels, Rel{at(a), type})
	put(a, w)
}

name_words :: proc(s: string) -> (n: [2]u32) {
	copy((^[8]u8)(&n)[:], s)
	return
}

// An import table of `lib` 1.1; the offset of its first stub.
imports :: proc(a: ^Asm, lib: string, fnos: ..u32) -> u32 {
	return imports_v(a, lib, 0x0101, ..fnos)
}

// imports, of `lib` at `version`.
imports_v :: proc(a: ^Asm, lib: string, version: u32, fnos: ..u32) -> u32 {
	n := name_words(lib)
	put(a, IMPORT, 0, version, n[0], n[1])
	stubs := at(a)
	for f in fnos {put(a, JR_RA, 0x24000000 | f)}
	put(a, 0, 0)
	return stubs
}

// An export table of `lib` 1.1 with one function, which the caller fills in
// at word `ptr`; the table's offset.
exports :: proc(a: ^Asm, lib: string) -> (table: u32, ptr: int) {
	n := name_words(lib)
	table = at(a)
	put(a, EXPORT, 0, 0x0101, n[0], n[1])
	ptr = len(a.w)
	put_rel(a, 0, 2)
	put(a, 0)
	return
}

T0 :: 8
A0 :: 4
A1 :: 5
A2 :: 6

la :: proc(a: ^Asm, rt, off: u32) {
	put_rel(a, 0x3c000000 | rt << 16, 5) // lui rt, 0
	put_rel(a, 0x24000000 | rt << 21 | rt << 16 | off, 6) // addiu rt, rt, off
}
jal :: proc(a: ^Asm, off: u32) {
	put_rel(a, 0x0c000000 | off >> 2, 4)
	put(a, 0)
}
li :: proc(a: ^Asm, rt, imm: u32) {put(a, 0x24000000 | rt << 16 | imm)} // addiu rt, zero, imm
store_v0 :: proc(a: ^Asm, off: u32) {
	la(a, T0, off)
	put(a, 0xad020000) // sw v0, 0(t0)
}
prologue :: proc(a: ^Asm) {put(a, 0x27bdfff0, 0xafbf0000)} // addiu sp, sp, -16; sw ra, 0(sp)
// Returns v0 as it stands.
epilogue :: proc(a: ^Asm) {put(a, 0x8fbf0000, JR_RA, 0x27bd0010)} // lw ra, 0(sp); jr ra; addiu sp, sp, 16

// An IRX file of module `name` with text `a`, its start at `entry`.
build_mod :: proc(name: string, a: ^Asm, entry: u32) -> []u8 {
	return build_file(name, a.w[:], a.rels[:], entry)
}

fresh :: proc() {
	iop.sys_init()
	iop.iop_loader_init()
}

// "moda": registers "liba", whose function 0 returns 0x700.
mod_a :: proc() -> (f: []u8, f0: u32) {
	a: Asm
	lc := imports(&a, "loadcore", 6)
	tbl, ptr := exports(&a, "liba")
	f0 = at(&a)
	put(&a, JR_RA, 0x24020700) // jr ra; li v0, 0x700
	a.w[ptr] = f0
	entry := at(&a)
	prologue(&a)
	la(&a, A0, tbl)
	jal(&a, lc)
	epilogue(&a)
	return build_mod("moda", &a, entry), f0
}

// "modb": imports liba's function 0; with `call` its start returns what
// that returns, else 0.
mod_b :: proc(call: bool) -> (f: []u8, stub: u32) {
	a: Asm
	stub = imports(&a, "liba", 0)
	entry := at(&a)
	if call {
		prologue(&a)
		jal(&a, stub)
		epilogue(&a)
	} else {
		put(&a, JR_RA, 0x24020000)
	}
	return build_mod("modb", &a, entry), stub
}

// Calls `addr` from the host as a module would.
iop_call :: proc(addr: u32) -> u32 {
	r3000.state.r[31] = 0
	guest_run(addr, false)
	return r3000.state.r[2]
}

// Runs the guest code at addr from the host to its return: interp_run, or
// cpu.call with interp false. FLAT interprets only on a run, so there it
// gets one of its own.
guest_run :: proc(addr: u32, interp: bool) {
	when core.FLAT {
		x: r3000.Flat_Ctx
		r3000.flat_start(&x, addr)
		ended := r3000.flat_run(&x)
		r3000.flat_free(&x)
		check(ended, "a host call's guest code runs to its return")
	} else {
		if interp {r3000.interp_run(addr)} else {r3000.call(addr)}
	}
}

module_base :: proc(id: i32) -> u32 {
	for m in iop.iop_loader.modules {
		if i32(m.id) == id {return m.base}
	}
	return 0
}

snap2: core.Snapshot
snap2_loaded: bool // not emulated state
snap2_base: u32

test_loader_snap :: proc() {
	fresh()
	core.snap_op, core.snap_target = .Save, &snap2
	core.snap_yield()
	if !snap2_loaded {
		fa, _ := mod_a()
		ida, _ := iop.iop_load(fa, "moda", nil)
		fb, _ := mod_b(true)
		idb, rb := iop.iop_load(fb, "modb", nil)
		check(ida > 0 && idb > 0 && rb == 0x700, "loader snapshot: both load")
		snap2_base = module_base(ida)
		snap2_loaded = true
		core.snap_op, core.snap_target = .Load, &snap2
		core.snap_yield()
	}
	l := &iop.iop_loader
	check(len(l.libs) == 0 && len(l.stubs) == 0 && len(l.modules) == 0 && len(l.pending) == 0, "loader snapshot: loader restored")
	check(len(iop.sys_blocks) == 0, "loader snapshot: sysmem restored")
	fa, _ := mod_a()
	ida, _ := iop.iop_load(fa, "moda", nil)
	check(ida > 0 && module_base(ida) == snap2_base, "loader snapshot: a load after it lands where the first did")
}

test_loader :: proc() {
	l := &iop.iop_loader

	// An import of a registered export.
	fresh()
	fa, f0 := mod_a()
	ida, ra := iop.iop_load(fa, "moda", nil)
	check(ida > 0 && ra == 0, "loader: moda starts resident")
	check(len(l.libs) == 1 && string(l.libs[0].name[:4]) == "liba" && l.libs[0].count == 1, "loader: liba registered")
	fb, stub := mod_b(true)
	idb, rb := iop.iop_load(fb, "modb", nil)
	check(idb > 0 && rb == 0x700, "loader: modb's start calls liba through its stub")
	bb := module_base(idb)
	fa0 := module_base(ida) + f0
	check(iop.iop_u32(bb + stub)^ == 0x08000000 | fa0 >> 2 && iop.iop_u32(bb + stub + 4)^ == 0, "loader: stub patched to j export; nop")

	// A pending import, called before and after its library is registered.
	fresh()
	fb2, stub2 := mod_b(false)
	idb2, _ := iop.iop_load(fb2, "modb", nil)
	b2 := module_base(idb2)
	check(idb2 > 0 && len(l.pending) == 1 && (b2 + stub2) in l.stubs, "loader: import of an unregistered library pends")
	key := core.Compat_Key{.Iop_Import, core.compat_name("liba"), 0}
	check(iop_call(b2 + stub2) == 0xffffffff && core.compat.calls[key].n == 1, "loader: a pending stub returns -1 with a compat row")
	ida2, _ := iop.iop_load(fa, "moda", nil)
	check(ida2 > 0 && len(l.pending) == 0 && (b2 + stub2) not_in l.stubs, "loader: registering resolves the pending import")
	check(iop_call(b2 + stub2) == 0x700, "loader: the patched stub reaches the export")

	// Allocation through sysmem, and an unknown function.
	fresh()
	c: Asm
	sm := imports(&c, "sysmem", 4, 99)
	d := at(&c)
	put(&c, 0, 0, 0)
	entry := at(&c)
	prologue(&c)
	for k in u32(0) ..< 2 {
		li(&c, A0, 0)
		li(&c, A1, 0x100)
		li(&c, A2, 0)
		jal(&c, sm)
		store_v0(&c, d + 4 * k)
	}
	epilogue(&c)
	idc, rc := iop.iop_load(build_mod("modc", &c, entry), "modc", nil)
	cb := module_base(idc)
	x, y := iop.iop_u32(cb + d)^, iop.iop_u32(cb + d + 4)^
	check(idc > 0 && rc & 3 == 0, "loader: modc starts")
	check(x != 0 && y >= x + 0x100 && x >= cb + 0x100, fmt.tprintf("loader: AllocSysMemory blocks %x %x apart from the module at %x", x, y, cb))

	e: Asm
	sm = imports(&e, "sysmem", 4, 99)
	d = at(&e)
	put(&e, 0x5a5a5a5a)
	entry = at(&e)
	prologue(&e)
	jal(&e, sm + 8)
	store_v0(&e, d)
	epilogue(&e)
	before := slice_clone(iop.sys_blocks[:])
	fe := build_mod("mode", &e, entry)
	base_e := iop.sys_alloc(.Low, 0x100) // where the module will land
	iop.sys_free(base_e)
	ide, _ := iop.iop_load(fe, "mode", nil)
	key = core.Compat_Key{.Iop_Call, core.compat_name("sysmem"), 99}
	check(ide == -1 && core.compat.calls[key].n == 1, "loader: unknown fno fails the load with a compat row")
	check(iop.iop_u32(base_e + d)^ == 0xffffffff, "loader: the unknown fno returned -1 (the write stays)")
	check(blocks_equal(before, iop.sys_blocks[:]), "loader: the failed module's memory freed")

	// A failed load undoes what it did, in another module too.
	fresh()
	p: Asm
	ps := imports(&p, "libf", 0)
	put(&p, JR_RA, 0x24020000)
	idp, _ := iop.iop_load(build_mod("modp", &p, ps + 16), "modp", nil)
	pb := module_base(idp)
	f: Asm
	lc := imports(&f, "loadcore", 6)
	fs := imports(&f, "sysmem", 4, 99)
	imports(&f, "libz", 0)
	tbl, ptr := exports(&f, "libf")
	f.w[ptr] = at(&f)
	put(&f, JR_RA, 0)
	entry = at(&f)
	prologue(&f)
	la(&f, A0, tbl)
	jal(&f, lc)
	li(&f, A0, 1)
	li(&f, A1, 0x100)
	jal(&f, fs)
	jal(&f, fs + 8)
	epilogue(&f)
	libs, pending, stubs := len(l.libs), len(l.pending), len(l.stubs)
	before = slice_clone(iop.sys_blocks[:])
	idf, _ := iop.iop_load(build_mod("modf", &f, entry), "modf", nil)
	check(idf == -1, "loader: modf fails")
	check(len(l.libs) == libs && len(l.pending) == pending && len(l.stubs) == stubs, "loader: registrations, pending imports and stubs undone")
	check(blocks_equal(before, iop.sys_blocks[:]), "loader: image and AllocSysMemory blocks freed")
	check(iop.iop_u32(pb + ps)^ == JR_RA && iop.iop_u32(pb + ps + 4)^ == 0x24000000, "loader: the stub patched in modp restored")
	check((pb + ps) in l.stubs && l.stubs[pb + ps].pending, "loader: modp's import pends again")

	// NO_RESIDENT_END frees the module and its stubs.
	g: Asm
	imports(&g, "sysmem", 4)
	entry = at(&g)
	put(&g, JR_RA, 0x24020001)
	stubs = len(l.stubs)
	before = slice_clone(iop.sys_blocks[:])
	idg, rg := iop.iop_load(build_mod("modg", &g, entry), "modg", nil)
	check(idg > 0 && rg == 1 && module_base(idg) == 0, "loader: NO_RESIDENT_END is not kept")
	check(len(l.stubs) == stubs && blocks_equal(before, iop.sys_blocks[:]), "loader: NO_RESIDENT_END frees memory and stubs")

	// A start that spins.
	sp: Asm
	entry = at(&sp)
	put_rel(&sp, 0x08000000 | entry >> 2, 4) // j .
	put(&sp, 0)
	before = slice_clone(iop.sys_blocks[:])
	ids, _ := iop.iop_load(build_mod("spin", &sp, entry), "spin", nil)
	key = core.Compat_Key{.Iop_Start, core.compat_name("spin"), 0}
	check(ids == -1 && core.compat.calls[key].n == 1, "loader: a spinning start runs out of its budget")
	check(blocks_equal(before, iop.sys_blocks[:]), "loader: the spinning module freed")
	check(r3000.next_event == iop.IOP_EVENT_OFF, "loader: the budget is off after a start")
}

// ------------------------------------------------------------- modload

// A module started from another's start: "inner" registers "libi"; with
// `gap` it then calls sysmem 99, which the HLE lacks. Its start returns
// `v0`. Named `name`.
mod_inner :: proc(name: string, gap: bool, v0: u32) -> []u8 {
	a: Asm
	lc := imports(&a, "loadcore", 6)
	sm := imports(&a, "sysmem", 99)
	tbl, ptr := exports(&a, "libi")
	a.w[ptr] = at(&a)
	put(&a, JR_RA, 0x24020700)
	entry := at(&a)
	prologue(&a)
	la(&a, A0, tbl)
	jal(&a, lc)
	if gap {jal(&a, sm)}
	li(&a, V0, v0)
	epilogue(&a)
	return build_mod(name, &a, entry)
}

// "pldm", as PLD.IRX loads: LoadModuleBuffer(buf) to word 0, FreeSysMemory
// (buf), StartModule(id, 0, 0, 0, &word 2) to word 1, StartModule of the same
// id again to word 3, of an id never loaded to word 4. Its start returns 0.
// The words' offset.
mod_pldm :: proc(buf: u32) -> (f: []u8, d: u32) {
	a: Asm
	ml := imports(&a, "modload", 10, 8)
	sm := imports(&a, "sysmem", 5)
	d = at(&a)
	put(&a, 0, 0, 0x5a5a5a5a, 0, 0, 0)
	entry := at(&a)
	put(&a, 0x27bdffe0, 0xafbf001c) // addiu sp, sp, -32; sw ra, 28(sp)
	abs :: proc(a: ^Asm, rt, v: u32) {put(a, 0x3c000000 | rt << 16 | v >> 16, 0x34000000 | rt << 21 | rt << 16 | v & 0xffff)}
	abs(&a, A0, buf)
	jal(&a, ml)
	store_v0(&a, d)
	abs(&a, A0, buf)
	jal(&a, sm)
	start :: proc(a: ^Asm, ml, d, id_at, out: u32, id: u32 = 0) {
		if id_at != 0 {lw_at(a, A0, d)} else {li(a, A0, id)}
		li(a, A1, 0)
		li(a, A2, 0)
		li(a, A3, 0)
		la(a, T0, d + 8)
		put(a, 0xafa80010) // sw t0, 16(sp)
		jal(a, ml + 8)
		store_v0(a, out)
	}
	start(&a, ml, d, 1, d + 4)
	start(&a, ml, d, 1, d + 12)
	start(&a, ml, d, 0, d + 16, 0x999)
	li(&a, V0, 0)
	put(&a, 0x8fbf001c, JR_RA, 0x27bd0020) // lw ra, 28(sp); jr ra; addiu sp, sp, 32
	return build_mod("pldm", &a, entry), d
}

// Loads pldm with `inner` in a buffer of its own; pldm's id and result, and
// its words' address.
run_pldm :: proc(inner: []u8) -> (id: i32, result, words: u32) {
	buf := iop.sys_alloc(.High, u32(len(inner)))
	copy(iop.iop_mem(buf, u32(len(inner))), inner)
	f, d := mod_pldm(buf)
	id, result = iop.iop_load(f, "pldm", nil)
	return id, result, module_base(id) + d
}

libi_registered :: proc() -> bool {
	for &b in iop.iop_loader.libs {
		if string(b.name[:4]) == "libi" {return true}
	}
	return false
}

// "modst": its start returns `start`; called to stop (argc < 0) it keeps
// argc and argv[0] in its data and returns 1, NO_RESIDENT_END.
mod_stoppable :: proc(start: u32) -> (f: []u8, d: u32) {
	c: Asm
	d = at(&c)
	put(&c, 0, 0)
	entry := at(&c)
	prologue(&c)
	put(&c, 0x04800000 | A0 << 21 | 5, 0) // bltz a0, stop; nop
	li(&c, V0, start)
	epilogue(&c)
	// stop:
	la(&c, T0, d)
	put(&c, 0xad040000, 0x8ca90000, 0xad090004) // sw a0, 0(t0); lw t1, 0(a1); sw t1, 4(t0)
	li(&c, V0, 1)
	epilogue(&c)
	return build_mod("modst", &c, entry), d
}

// LOADFILE's StopModule (7) and UnloadModule (8), as Midway Arcade
// Treasures 2 stops and unloads its RAD_IOP_SIDE before an IOP reset.
test_stop_unload :: proc() {
	l := &iop.iop_loader
	buf: [512]u8
	lf := iop.sif.servers[0x80000006]
	// Words 0-1 of the request, the rest of `buf` as it stands.
	rpc :: proc(lf: iop.Rpc_Server, fno: u32, buf: []u8, words: ..u32) -> [2]u32 {
		w := ([^]u32)(&buf[0])
		for i in 0 ..< 2 {w[i] = words[i] if i < len(words) else 0}
		if !lf(fno, buf, 512) {return {0xdead, 0xdead}}
		return {w[0], w[1]}
	}
	err :: proc(e: i32) -> u32 {return u32(e)}

	fresh()
	f, d := mod_stoppable(2)
	id, r := iop.iop_load(f, "modst", nil)
	b := module_base(id)
	check(id > 0 && r == 2 && len(l.modules) == 1 && l.modules[0].removable, "stop: a start returning 2 leaves its module removable")
	check(rpc(lf, 8, buf[:], u32(id))[0] == err(-210), "unload: a running module is KE_NOT_STOPPED")
	copy(buf[0x104:], "x\x00")
	v := rpc(lf, 7, buf[:], u32(id), 2)
	check(v == {u32(id), 1}, "stop: replies the id and what the stop returned")
	check(iop.iop_u32(b + d)^ == err(-2), "stop: the entry runs with argc negated, one arg after argv[0]")
	check(string(iop.iop_mem(iop.iop_u32(b + d + 4)^, 6)) == "other\x00", "stop: argv[0] is \"other\"")
	check(rpc(lf, 7, buf[:], u32(id))[0] == err(-208), "stop: a stopped module is KE_ALREADY_STOPPED")
	check(rpc(lf, 8, buf[:], u32(id))[0] == u32(id) && len(l.modules) == 0, "unload: a stopped module is dropped, the reply its id")
	check(rpc(lf, 8, buf[:], u32(id))[0] == err(-202) && rpc(lf, 7, buf[:], u32(id))[0] == err(-202), "stop, unload: an unknown id is KE_UNKNOWN_MODULE")
	check(rpc(lf, 7, buf[:], 2) == {2, 1} && rpc(lf, 8, buf[:], 2)[0] == 2, "stop, unload: a module not run here answers as stopped, unloaded")

	// A resident start refuses both; a stop that keeps the module running.
	fresh()
	f, d = mod_stoppable(0)
	id, r = iop.iop_load(f, "modst", nil)
	check(id > 0 && r == 0 && !l.modules[0].removable, "stop: a start returning 0 leaves its module resident")
	check(rpc(lf, 7, buf[:], u32(id))[0] == err(-211) && iop.iop_u32(module_base(id) + d)^ == 0, "stop: a resident module is KE_NOT_REMOVABLE, its entry not run")
	check(rpc(lf, 8, buf[:], u32(id))[0] == err(-211) && len(l.modules) == 1, "unload: a resident module is KE_NOT_REMOVABLE")
}

test_modload :: proc() {
	l := &iop.iop_loader
	w :: proc(words: u32, i: u32) -> u32 {return iop.iop_u32(words + 4 * i)^}
	KE_ERROR :: 0xffffffff
	ALREADY :: transmute(u32)i32(-206)
	UNKNOWN :: transmute(u32)i32(-202)

	// A start that loads and starts another module: StartModule waits for
	// the inner start, its result written, the inner module resident.
	fresh()
	ido, ro, d := run_pldm(mod_inner("inner", false, 0x100))
	idi := i32(w(d, 0))
	check(ido > 0 && ro == 0, "modload: pldm starts resident")
	check(idi > 0 && idi != ido, fmt.tprintf("modload: LoadModuleBuffer gives inner an id of its own (%d, pldm %d)", idi, ido))
	check(w(d, 1) == u32(idi) && w(d, 2) == 0x100, fmt.tprintf("modload: StartModule returns the id, the result written (%x %x)", w(d, 1), w(d, 2)))
	check(w(d, 3) == ALREADY, "modload: a second StartModule is KE_ALREADY_STARTED")
	check(w(d, 4) == UNKNOWN, "modload: StartModule of an id never loaded is KE_UNKNOWN_MODULE")
	check(module_base(idi) != 0 && libi_registered(), "modload: inner kept, its library registered")
	check(l.depth == 0 && l.loading == 0, "modload: no start under way after the load")
	inner_base := module_base(idi)

	// GetModuleIdList (16) and GetModuleIdListByName (18): ids up to max,
	// the count of all, how many written returned; a null name is any.
	{
		ml :: proc(fno: u32, args: ..u32) -> u32 {
			for v, i in args {r3000.state.r[4 + i] = v}
			v, ok := iop.hle_fn("modload", fno)
			check(ok, fmt.tprintf("modload: fno %d served", fno))
			return v
		}
		LIST, CNT, NAME :: 0x1f0000, 0x1f0100, 0x1f0200
		copy(iop.iop_ram[NAME:], "inner\x00")
		check(ml(16, LIST, 8, CNT) == 2 && w(CNT, 0) == 2 && w(LIST, 0) + w(LIST, 1) == u32(ido + idi) && w(LIST, 0) != w(LIST, 1), "modload: id list, all")
		check(ml(16, LIST + 0x10, 1, CNT) == 1 && w(CNT, 0) == 2, "modload: id list, max 1 counts all")
		check(ml(18, NAME, LIST, 8, CNT) == 1 && w(LIST, 0) == u32(idi) && w(CNT, 0) == 1, "modload: id list by name")
		check(ml(18, NAME + 1, LIST, 8, CNT) == 0 && w(CNT, 0) == 0 && ml(18, 0, LIST, 8, 0) == 2, "modload: by name, none; null name any")
		check(ml(22, NAME) == u32(idi), "modload: SearchModuleByName finds inner")
		check(ml(22, NAME + 1) == UNKNOWN && ml(22, 0) == UNKNOWN, "modload: SearchModuleByName of no such module, or null, is KE_UNKNOWN_MODULE")
	}

	// An inner start that calls what the HLE lacks: only its module dropped,
	// pldm loads.
	fresh()
	key := core.Compat_Key{.Iop_Call, core.compat_name("sysmem"), 99}
	n := core.compat.calls[key].n
	ido, ro, d = run_pldm(mod_inner("inner", true, 0))
	idi = i32(w(d, 0))
	check(ido > 0 && ro == 0, "modload: pldm loads although inner's start failed")
	check(core.compat.calls[key].n == n + 1, "modload: inner's gap is one compat row")
	check(w(d, 1) == KE_ERROR && w(d, 2) == 0, "modload: the failed StartModule is KE_ERROR, the start's result written as retail writes it")
	check(!libi_registered() && module_base(idi) == 0, "modload: inner's registration and module undone")
	check(!iop.sys_in(iop.sys_blocks[:], inner_base), "modload: inner's image freed")
	check(w(d, 3) == UNKNOWN, "modload: a failed module is gone for StartModule")
	check(module_base(ido) != 0 && l.depth == 0, "modload: pldm kept")

	// NO_RESIDENT_END from the inner start.
	fresh()
	ido, ro, d = run_pldm(mod_inner("inner", false, 1))
	idi = i32(w(d, 0))
	check(ido > 0 && w(d, 1) == u32(idi) && w(d, 2) == 1, "modload: NO_RESIDENT_END is the result")
	check(module_base(idi) == 0 && !libi_registered(), "modload: a NO_RESIDENT_END inner is dropped")
	check(!iop.sys_in(iop.sys_blocks[:], inner_base), "modload: its image freed")

	// A Sony module: not run, the id 2, a resident result.
	fresh()
	ido, ro, d = run_pldm(mod_inner("cdvdfsv", false, 0x100))
	check(ido > 0 && w(d, 0) == 2 && w(d, 1) == 2 && w(d, 2) == 0, "modload: a Sony module is id 2, started resident")
	check(!libi_registered(), "modload: a Sony module's start does not run")

	// Another thread terminates the inner start while it sleeps: the caller
	// wakes with KE_ERROR, no result written, the module dropped.
	fresh()
	inner := mod_sleeper()
	buf := iop.sys_alloc(.High, u32(len(inner)))
	copy(iop.iop_mem(buf, u32(len(inner))), inner)
	f: []u8
	f, d = mod_pldt(buf)
	ido, ro = iop.iop_load(f, "pldt", nil)
	d += module_base(ido)
	idi = i32(w(d, 0))
	check(ido > 0 && ro == 0 && idi > 0, "modload: pldt loads, the sleeper linked")
	check(w(d, 2) == 0, fmt.tprintf("modload: TerminateThread of the start is KE_OK (%x)", w(d, 2)))
	check(w(d, 1) == KE_ERROR && w(d, 4) == 0x5a5a5a5a, fmt.tprintf("modload: the terminated start's StartModule is KE_ERROR, no result (%x %x)", w(d, 1), w(d, 4)))
	check(module_base(idi) == 0 && !libi_registered() && l.depth == 0, "modload: the terminated start's module dropped, its frame gone")
	waiting := false
	for t in iop.iop_sched.threads {waiting ||= t.status == .Start}
	check(!waiting, "modload: no thread left in StartModule")

	// What a drop leaves pointing into its blocks, for start_drop's log: a
	// timer handler and pldt's words 3 and 4 made a linked stub, `j; nop`.
	gone := iop.sys_alloc(.High, 0x100)
	freed := []iop.Sys_Block{{addr = gone, size = 0x100}}
	GONE_ID :: 0x7777
	h0, s0, n0 := iop.drop_dangling(freed, {id = GONE_ID})
	iop.iop_timr.t[0].handler = gone + 8
	iop.iop_u32(d + 12)^ = 0x08000000 | (gone + 16) >> 2 & 0x3ffffff
	iop.iop_u32(d + 16)^ = 0
	append(&l.libs, iop.Iop_Lib{owner = GONE_ID})
	h1, s1, n1 := iop.drop_dangling(freed, {id = GONE_ID})
	pop(&l.libs)
	check(h0 == 0 && s0 == 0 && n0 == 0 && h1 == 1 && s1 == 1 && n1 == 1, fmt.tprintf("modload: a drop counts the handler and the stub into its memory and its own library (%d %d %d, %d %d %d)", h0, s0, n0, h1, s1, n1))
	iop.iop_timr.t[0].handler = 0
	iop.sys_free(gone)
}

// "sleeper": registers libi, then sleeps in its start.
mod_sleeper :: proc() -> []u8 {
	a: Asm
	lc := imports(&a, "loadcore", 6)
	tb := imports(&a, "thbase", 24)
	tbl, ptr := exports(&a, "libi")
	a.w[ptr] = at(&a)
	put(&a, JR_RA, 0x24020700)
	entry := at(&a)
	prologue(&a)
	la(&a, A0, tbl)
	jal(&a, lc)
	jal(&a, tb)
	li(&a, V0, 0)
	epilogue(&a)
	return build_mod("sleeper", &a, entry)
}

// "pldt": LoadModuleBuffer(buf) to word 0, then makes and starts thread K
// (priority 20), its id to word 3, and StartModule(id, 0, 0, 0, &word 4) to
// word 1. The start runs first and sleeps; K, ready once both wait,
// terminates it by its id, the one after its own, the result to word 2.
mod_pldt :: proc(buf: u32) -> (f: []u8, d: u32) {
	a: Asm
	ml := imports(&a, "modload", 10, 8)
	tb := imports(&a, "thbase", 4, 6, 10, 20)
	d = at(&a)
	put(&a, 0, 0, 0, 0, 0x5a5a5a5a)
	ek := at(&a)
	prologue(&a)
	jal(&a, tb + 24)
	put(&a, 0x24440001) // addiu a0, v0, 1
	jal(&a, tb + 16)
	store_v0(&a, d + 8)
	epilogue(&a)
	pk := thread_param(&a, ek, 20)
	entry := at(&a)
	put(&a, 0x27bdffe0, 0xafbf001c) // addiu sp, sp, -32; sw ra, 28(sp)
	put(&a, 0x3c000000 | A0 << 16 | buf >> 16, 0x34000000 | A0 << 21 | A0 << 16 | buf & 0xffff)
	jal(&a, ml)
	store_v0(&a, d)
	call_addr(&a, tb, pk, d + 12)
	call_word(&a, tb + 8, d + 12)
	lw_at(&a, A0, d)
	li(&a, A1, 0)
	li(&a, A2, 0)
	li(&a, A3, 0)
	la(&a, T0, d + 16)
	put(&a, 0xafa80010) // sw t0, 16(sp)
	jal(&a, ml + 8)
	store_v0(&a, d + 4)
	li(&a, V0, 0)
	put(&a, 0x8fbf001c, JR_RA, 0x27bd0020) // lw ra, 28(sp); jr ra; addiu sp, sp, 32
	return build_mod("pldt", &a, entry), d
}

slice_clone :: proc(b: []iop.Sys_Block) -> []iop.Sys_Block {
	c := make([]iop.Sys_Block, len(b), context.temp_allocator)
	copy(c, b)
	return c
}

blocks_equal :: proc(a, b: []iop.Sys_Block) -> bool {
	if len(a) != len(b) {return false}
	for x, i in a {if x != b[i] {return false}}
	return true
}

// ------------------------------------------------------------- threads

V0 :: 2

// rt = the word at `off`, then the load delay slot.
lw_at :: proc(a: ^Asm, rt, off: u32) {
	la(a, T0, off)
	put(a, 0x8d000000 | rt << 16, 0) // lw rt, 0(t0); nop
}

// A log in the module's data: a pointer to its next free word, then `n`
// words. The offset of the pointer; the log's words follow it.
log_words :: proc(a: ^Asm, n: int) -> u32 {
	p := at(a)
	put_rel(a, p + 4, 2)
	for _ in 0 ..< n {put(a, 0)}
	return p
}

// Appends `v` to the log at `logp`.
log_v :: proc(a: ^Asm, logp, v: u32) {
	la(a, T0, logp)
	put(a, 0x8d090000, 0) // lw t1, 0(t0); nop
	put(a, 0x240a0000 | v, 0xad2a0000, 0x25290004, 0xad090000) // li t2, v; sw t2, 0(t1); addiu t1, t1, 4; sw t1, 0(t0)
}

log_equal :: proc(base, logp: u32, want: []u32) -> bool {
	for v, i in want {
		if iop.iop_u32(base + logp + 4 + 4 * u32(i))^ != v {return false}
	}
	return iop.iop_u32(base + logp + 4 + 4 * u32(len(want)))^ == 0
}

// An iop_thread_t: attr, option, entry, stack size, priority.
thread_param :: proc(a: ^Asm, entry, prio: u32) -> u32 {
	p := at(a)
	put(a, 0, 0)
	put_rel(a, entry, 2)
	put(a, 0x400, prio)
	return p
}

// An iop_sema_t: attr, option, initial, max.
sema_param :: proc(a: ^Asm, attr, initial: u32) -> u32 {
	p := at(a)
	put(a, attr, 0, initial, 1)
	return p
}

// Calls `stub` with a0 the word at `arg` and a1 `a1`.
call_word :: proc(a: ^Asm, stub, arg: u32, a1: u32 = 0) {
	lw_at(a, A0, arg)
	li(a, A1, a1)
	jal(a, stub)
}

// Calls `stub` with a0 the address of `off`; v0 to `out`.
call_addr :: proc(a: ^Asm, stub, off, out: u32) {
	la(a, A0, off)
	jal(a, stub)
	store_v0(a, out)
}

// The live coroutines, or under FLAT the live flat runs that stand in
// for them (iop.th_flat_runs).
coroutines :: proc() -> (n: int) {
	when core.FLAT {
		return iop.th_flat_runs()
	} else {
		for co in core.co_stack_owner {
			if co != nil {n += 1}
		}
		return
	}
}

// Thread t has a coroutine, or under FLAT a flat run.
has_run :: proc(t: iop.Iop_Thread) -> bool {
	when core.FLAT {return t.flat.run != nil} else {return t.co != nil}
}

test_threads :: proc() {
	s := &iop.iop_sched

	// "modt": the start (priority 8) makes semaphore sem and threads H
	// (10) and L (20), starts L then H, and logs 1. H logs 2 and waits on
	// sem; L logs 3 and signals it, which hands the CPU to H at once: H logs
	// 4 and ends; L logs 5.
	fresh()
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	ts := imports(&a, "thsemap", 4, 6, 8)
	logp := log_words(&a, 8)
	sem, thh, thl := at(&a), at(&a) + 4, at(&a) + 8
	put(&a, 0, 0, 0)
	semp := sema_param(&a, 1, 0)
	eh := at(&a)
	prologue(&a)
	log_v(&a, logp, 2)
	call_word(&a, ts + 16, sem)
	log_v(&a, logp, 4)
	epilogue(&a)
	el := at(&a)
	prologue(&a)
	log_v(&a, logp, 3)
	call_word(&a, ts + 8, sem)
	log_v(&a, logp, 5)
	epilogue(&a)
	ph, pl := thread_param(&a, eh, 10), thread_param(&a, el, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, semp, sem)
	call_addr(&a, tb, ph, thh)
	call_addr(&a, tb, pl, thl)
	call_word(&a, tb + 8, thl)
	call_word(&a, tb + 8, thh)
	log_v(&a, logp, 1)
	li(&a, V0, 0)
	epilogue(&a)
	cos := coroutines()
	id, r := iop.iop_load(build_mod("modt", &a, entry), "modt", nil)
	base := module_base(id)
	check(id > 0 && r == 0, "threads: modt loads")
	check(log_equal(base, logp, {1, 2, 3, 4, 5}), "threads: start, then by priority, a signal yields to the thread it wakes")
	check(len(s.threads) == 2 && len(s.semas) == 1, "threads: the start thread is gone, H, L and sem stay")
	for t in s.threads {check(t.status == .Dormant && !has_run(t), "threads: an ended thread is dormant, its coroutine dropped")}
	check(coroutines() == cos, "threads: no coroutine left")
	check(r3000.next_event == iop.IOP_EVENT_OFF && s.cur == 0, "threads: the budget is off after a load")

	// "modw": the start makes sem and thread L, starts it and waits on sem;
	// L waits on sem too, so nothing is ready.
	w: Asm
	tb = imports(&w, "thbase", 4, 6)
	ts = imports(&w, "thsemap", 4, 6, 8)
	sem, thl = at(&w), at(&w) + 4
	put(&w, 0, 0)
	semp = sema_param(&w, 0, 0)
	el = at(&w)
	prologue(&w)
	call_word(&w, ts + 16, sem)
	epilogue(&w)
	pl = thread_param(&w, el, 20)
	entry = at(&w)
	prologue(&w)
	call_addr(&w, ts, semp, sem)
	call_addr(&w, tb, pl, thl)
	call_word(&w, tb + 8, thl)
	call_word(&w, ts + 16, sem)
	epilogue(&w)
	threads, semas := len(s.threads), len(s.semas)
	before := slice_clone(iop.sys_blocks[:])
	idw, _ := iop.iop_load(build_mod("modw", &w, entry), "modw", nil)
	key := core.Compat_Key{.Iop_Blocked, core.compat_name("modw"), 0}
	check(idw == -1 && core.compat.calls[key].n == 1, "threads: a start waiting with nothing ready fails with a compat row")
	check(len(s.threads) == threads && len(s.semas) == semas, "threads: the failed load's threads and semaphores deleted")
	check(coroutines() == cos, "threads: the failed load's coroutines killed")
	check(blocks_equal(before, iop.sys_blocks[:]), "threads: the failed load's stacks freed")
}

// Condition: a failed path is not rerun until a library registers or a load
// succeeds.
test_failed_paths :: proc() {
	fresh()
	key := core.Compat_Key{.Iop_Import, core.compat_name("liba"), 0}
	runs := core.compat.calls[key].n
	fb, _ := mod_b(true) // calls liba, which nobody registered
	idb, _ := iop.iop_load(fb, "modb", nil)
	check(idb == -1 && core.compat.calls[key].n == runs + 1, "failed paths: modb fails on liba")
	idb, _ = iop.iop_load(fb, "modb", nil)
	check(idb == -1 && core.compat.calls[key].n == runs + 1, "failed paths: a retry is refused without running")
	g: Asm
	put(&g, JR_RA, 0x24020000)
	idg, _ := iop.iop_load(build_mod("modg", &g, 0), "modg", nil)
	idb, _ = iop.iop_load(fb, "modb", nil)
	check(idg > 0 && idb == -1 && core.compat.calls[key].n == runs + 2, "failed paths: a load that succeeds lets it run again")
	fa, _ := mod_a()
	ida, _ := iop.iop_load(fa, "moda", nil)
	idb2, rb := iop.iop_load(fb, "modb", nil)
	check(ida > 0 && idb2 > 0 && rb == 0x700, "failed paths: once liba registers, the retry runs and links")

	// However often a load succeeds in between, a path's start runs at most
	// IOP_LOAD_FAILS times; every refusal is still a fallback row.
	z: Asm
	sm := imports(&z, "sysmem", 99)
	entry := at(&z)
	prologue(&z)
	jal(&z, sm)
	epilogue(&z)
	fz := build_mod("modz", &z, entry)
	call := core.Compat_Key{.Iop_Call, core.compat_name("sysmem"), 99}
	back := core.Compat_Key{.Iop_Fallback, core.compat_name("modz"), 0}
	calls, backs := core.compat.calls[call].n, core.compat.calls[back].n
	for _ in 0 ..< 10 {
		idz, _ := iop.iop_load(fz, "modz", nil)
		idg, _ = iop.iop_load(build_mod("modg", &g, 0), "modg", nil)
		check(idz == -1 && idg > 0, "failed paths: modz fails, modg loads")
	}
	check(core.compat.calls[call].n == calls + iop.IOP_LOAD_FAILS, "failed paths: a path's start runs at most IOP_LOAD_FAILS times")
	check(core.compat.calls[back].n == backs + 10, "failed paths: each failure and refusal a fallback row")

	// A failure is the image's, not the name's: another build loaded under
	// the failed one's path still runs.
	idz, _ := iop.iop_load(fz, "modz", nil)
	check(idz == -1, "failed paths: modz still refused")
	idz, _ = iop.iop_load(build_mod("modz", &g, 0), "modz", nil)
	check(idz > 0, "failed paths: another image under the same path runs")

	// A start looping on a missing call is stopped at its IOP_START_GAPS-th,
	// one row counting them all.
	y: Asm
	sm = imports(&y, "sysmem", 98)
	entry = at(&y)
	prologue(&y)
	jal(&y, sm)
	put(&y, 0x1000fffd, 0) // b back to the jal
	loop := core.Compat_Key{.Iop_Call, core.compat_name("sysmem"), 98}
	calls = core.compat.calls[loop].n
	idy, _ := iop.iop_load(build_mod("mody", &y, entry), "mody", nil)
	check(idy == -1, "failed paths: a start looping on a missing call fails")
	check(core.compat.calls[loop].n == calls + iop.IOP_START_GAPS, "failed paths: stopped at IOP_START_GAPS calls")
	check(!iop.iop_sched.budget, "failed paths: stopped by the cap, not the budget")
}

// Condition: a budget spent after the start returned still loads.
test_thread_budget :: proc() {
	fresh()
	s := &iop.iop_sched
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	th := at(&a)
	put(&a, 0)
	el := at(&a)
	put_rel(&a, 0x08000000 | el >> 2, 4) // j el
	put(&a, 0)
	pl := thread_param(&a, el, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, pl, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)
	id, r := iop.iop_load(build_mod("modd", &a, entry), "modd", nil)
	key := core.Compat_Key{.Iop_Threads, core.compat_name("modd"), 0}
	check(id > 0 && r == 0 && core.compat.calls[key].n == 1, "budget: threads spinning after the start: the load succeeds with a compat row")
	t := iop.th_find(iop.iop_u32(module_base(id) + th)^)
	check(t != nil && t.status == .Ready && has_run(t^), "budget: the spinning thread stays ready with its coroutine")
	check(t != nil && t.ctx.r[29] > t.stack && t.ctx.r[29] < t.stack + t.stacksize, "budget: its context saved")
	// `j el` at its run's first word is a tail call each time round, so the
	// thread spins TAIL_DEPTH_MAX deep: its own count, not the loader's.
	check(t != nil && t.ctx.tail_depth == r3000.TAIL_DEPTH_MAX, "budget: its tail calls in its context")
	check(r3000.tail_depth == 0, "budget: none of its tail calls left on the loader")
	check(r3000.next_event == iop.IOP_EVENT_OFF && s.cur == 0, "budget: off after the load")
}

// Bytes of `s` and a NUL, padded to words; their offset.
str_words :: proc(a: ^Asm, s: string) -> u32 {
	p := at(a)
	b := make([]u8, (len(s) + 4) &~ 3, context.temp_allocator)
	copy(b, s)
	for i := 0; i < len(b); i += 4 {put(a, endian.unchecked_get_u32le(b[i:]))}
	return p
}

test_libc :: proc() {
	fresh()
	a: Asm
	intr := imports(&a, "intrman", 17)
	pf := imports(&a, "stdio", 4)
	lc := imports(&a, "sysclib", 12, 14, 36)
	state := at(&a)
	put(&a, 0x55)
	out := at(&a)
	put(&a, 0, 0, 0)
	endp := at(&a)
	put(&a, 0)
	buf := at(&a)
	put(&a, 0x11111111, 0x11111111)
	f := str_words(&a, "x=%d %s")
	str := str_words(&a, "ab")
	num := str_words(&a, "  -0x1fZ")
	entry := at(&a)
	prologue(&a)
	call_addr(&a, intr, state, out)
	la(&a, A0, f)
	li(&a, A1, 5)
	la(&a, A2, str)
	jal(&a, pf)
	store_v0(&a, out + 4)
	la(&a, A0, num)
	la(&a, A1, endp)
	li(&a, A2, 0)
	jal(&a, lc + 16)
	store_v0(&a, out + 8)
	la(&a, A0, buf)
	li(&a, A1, 0x5a)
	li(&a, A2, 3)
	jal(&a, lc + 8)
	la(&a, A0, buf + 4)
	la(&a, A1, str)
	li(&a, A2, 2)
	jal(&a, lc)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modl", &a, entry), "modl", nil)
	b := module_base(id)
	u := proc(b, o: u32) -> u32 {return iop.iop_u32(b + o)^}
	check(id > 0, "libc: modl loads")
	check(u(b, state) == iop.INTR_ON_STATE && u(b, out) == 0, "libc: CpuSuspendIntr writes the on state and returns 0")
	check(u(b, out + 4) == 6, "libc: printf returns what it wrote")
	check(u(b, out + 8) == 0xffffffe1 && u(b, endp) == b + num + 7, "libc: strtol base 0 reads -0x1f, ends before Z")
	check(u(b, buf) == 0x115a5a5a && u(b, buf + 4) == 0x11116261, "libc: memset and memcpy")
	r := &r3000.state.r
	r[5], r[6], r[7], r[29] = 0xffffffff, 0xff, 0xab, 0x1f000
	iop.iop_u32(0x1f010)^, iop.iop_u32(0x1f014)^ = 'z', 7
	got, _ := iop.iop_format("%5d|%-3x|%08X|%c|%u%%|%ld")
	check(got == "   -1|ff |000000AB|z|7%|0", fmt.tprintf("libc: printf conversions, arguments past a3 from the stack: %q", got))
}

// sysclib's string calls over IOP RAM, from their edges; called directly.
test_sysclib :: proc() {
	fresh()
	r := &r3000.state.r
	ram := iop.iop_ram
	TOP :: iop.IOP_RAM_SIZE
	put_str :: proc(a: u32, s: string) {
		copy(iop.iop_ram[a:], s)
		iop.iop_ram[a + u32(len(s))] = 0
	}
	call :: proc(fno: u32, args: ..u32) -> u32 {
		r := &r3000.state.r
		for v, i in args {r[4 + i] = v}
		v, ok := iop.sysclib_fn(fno)
		check(ok, fmt.tprintf("sysclib: fno %d served", fno))
		return v
	}
	str :: proc(a: u32) -> string {return string(cstring(&iop.iop_ram[a]))}
	A, B, C :: 0x100000, 0x100100, 0x100200

	// look_ctype_table: classes, EOF, past the table.
	check(call(8, 'G') == 0x01 && call(8, 'c') == 0x42 && call(8, '7') == 0x04, "sysclib: ctype letters and digits")
	check(call(8, '\t') == 0x08 && call(8, ' ') == 0x18 && call(8, 1) == 0x20 && call(8, 127) == 0x20, "sysclib: ctype space, control")
	check(call(8, '~') == 0x10 && call(8, 0xffffffff) == 0 && call(8, 150) == 0, "sysclib: ctype punct; EOF and 128..158 are 0")
	ct := core.Compat_Key{.Iop_Call, core.compat_name("sysclib"), 8}
	check(core.compat.calls[ct].n == 0 && call(8, 159) == 0 && call(8, 0xfffffffe) == 0 && core.compat.calls[ct].n == 2, "sysclib: ctype past -1..158 is 0 with a row")

	// toupper, tolower: letters only, other values as they are.
	check(call(6, 'a') == 'A' && call(6, 'z') == 'Z' && call(6, 'A') == 'A' && call(6, '{') == '{' && call(6, 0xffffffff) == 0xffffffff, "sysclib: toupper")
	check(call(7, 'A') == 'a' && call(7, 'Z') == 'z' && call(7, 'a') == 'a' && call(7, '@') == '@' && call(7, 0x1c1) == 0x1c1, "sysclib: tolower")

	// strrchr: the last match, the NUL for 0, 0 for none or null.
	put_str(A, "a/b/c")
	check(call(32, A, '/') == A + 3 && call(32, A, 'a') == A && call(32, A, 0x100 + 'c') == A + 4, "sysclib: strrchr last, char of c")
	check(call(21, A, '/') == A + 1 && call(25, A, 'c') == A + 4 && call(21, A, 0) == A + 5 && call(21, A, 'x') == 0 && call(21, 0, 'a') == 0, "sysclib: strchr, index")
	put_str(B, "/b")
	check(call(24, A, B) == 1 && call(33, A, B) == 0 && call(31, A, B) == A + 1 && call(31, A, B + 2) == 0, "sysclib: strcspn, strspn, strpbrk")
	check(call(10, A, '/', 5) == A + 1 && call(10, A, '/', 1) == 0, "sysclib: memchr stops at n")
	check(call(28, B, A, 2) == B && str(B) == "/ba/" && call(28, B, A, 0) == B && str(B) == "/ba/", "sysclib: strncat of at most n, a NUL after")
	put_str(C, "val1, val2,   val3,val4")
	put_str(B, ", ")
	toks: [6]string
	for &t, i in toks {
		p := call(35, C if i == 0 else 0, B)
		t = str(p) if p != 0 else "(null)"
	}
	check(toks == {"val1", "val2", "val3", "val4", "(null)", "(null)"}, fmt.tprintf("sysclib: strtok's pieces %v", toks))
	put_str(C, "a,b")
	check(call(35, C, 0) == C && str(C) == "a,b" && call(35, 0, 0) == 0, "sysclib: strtok with a null set gives the whole string once")
	iop.iop_u32(B + 16)^ = 0
	check(call(43, C, B, B + 16) == C && call(43, 0, B, B + 16) == C + 2 && call(43, 0, B, B + 16) == 0, "sysclib: strtok_r keeps its place with the caller")
	put_str(C, "-42z")
	check(call(37, C, B + 16) == C + 3 && iop.iop_u32(B + 16)^ == ~u32(41), "sysclib: atob")
	check(call(32, A, 0) == A + 5 && call(32, A, 'x') == 0 && call(32, 0, '/') == 0, "sysclib: strrchr NUL, none, null")

	// memcmp: n <= 0, first difference unsigned, -1/1.
	put_str(A, "ab\x80")
	put_str(B, "ab\x01")
	check(call(11, A, B, 0) == 0 && call(11, A, B, 0x80000000) == 0, "sysclib: memcmp n <= 0 is 0")
	check(call(11, A, B, 2) == 0 && call(11, A, B, 3) == 1 && call(11, B, A, 3) == 0xffffffff, "sysclib: memcmp unsigned, -1 or 1")
	check(call(11, TOP - 2, TOP - 2, 100) == 0, "sysclib: memcmp stops at RAM's end")

	// bzero: n <= 0, a run to RAM's end.
	ram[A], ram[A + 1] = 7, 7
	call(17, A, 1)
	check(ram[A] == 0 && ram[A + 1] == 7, "sysclib: bzero n")
	call(17, A + 1, 0x80000000)
	check(ram[A + 1] == 7, "sysclib: bzero n < 0 writes none")
	ram[TOP - 1] = 9
	call(17, TOP - 1, 100)
	check(ram[TOP - 1] == 0, "sysclib: bzero stops at RAM's end")

	// strlen, strcmp, strncmp: null rules, signed difference, n.
	put_str(A, "abc")
	put_str(B, "ab\xff")
	check(call(27, 0) == 0 && call(27, A) == 3, "sysclib: strlen, 0 for null")
	ram[TOP - 1] = 'x'
	check(call(27, TOP - 1) == 1, "sysclib: strlen of an unterminated string stops at RAM's end")
	check(call(22, 0, 0) == 0 && call(22, 0, A) == 0xffffffff && call(22, A, 0) == 1, "sysclib: strcmp null rules")
	check(call(22, A, B) == u32('c' + 1) && call(22, B, A) == ~u32('c'), "sysclib: strcmp signed difference")
	check(call(22, A, A) == 0 && call(22, TOP - 1, TOP - 1) == 0, "sysclib: strcmp equal, unterminated at RAM's end")
	check(call(29, A, B, 2) == 0 && call(29, A, B, 3) == u32('c' + 1) && call(29, A, B, 0) == 0 && call(29, A, B, 0xffffffff) == 0, "sysclib: strncmp within n, n <= 0")
	check(call(29, 0, A, 0) == 0xffffffff, "sysclib: strncmp null before n")
	put_str(C, "abc")
	check(call(29, A, C, 100) == 0, "sysclib: strncmp stops at a shared NUL")

	// strcpy, strcat: null, return, overlap, same end.
	check(call(23, 0, A) == 0 && call(23, C, 0) == 0, "sysclib: strcpy null gives 0")
	check(call(23, C, A) == C && str(C) == "abc", "sysclib: strcpy returns dst")
	put_str(A, "abcdef")
	check(call(23, A, A + 2) == A && str(A) == "cdef", "sysclib: strcpy overlap, dst before src")
	check(call(20, 0, A) == 0 && call(20, A, 0) == 0, "sysclib: strcat null gives 0")
	put_str(A, "ab")
	put_str(B, "cd")
	check(call(20, A, B) == A && str(A) == "abcd", "sysclib: strcat appends, returns dst")
	put_str(A, "abcd")
	check(call(20, A, A + 2) == 0 && str(A) == "abcd", "sysclib: strcat of strings ending at one address gives 0")
	put_str(B, "xyz")
	call(23, TOP - 2, B)
	check(ram[TOP - 2] == 'x' && ram[TOP - 1] == 'y', "sysclib: strcpy stops at RAM's end")

	// strncpy: padding, no NUL at n, n <= 0.
	for i in u32(0) ..< 8 {ram[C + i] = 0xee}
	put_str(B, "ab")
	check(call(30, C, B, 5) == C && str(C) == "ab" && ram[C + 3] == 0 && ram[C + 4] == 0 && ram[C + 5] == 0xee, "sysclib: strncpy pads with NUL to n")
	put_str(B, "wxyz")
	check(call(30, C, B, 2) == C && ram[C] == 'w' && ram[C + 1] == 'x' && ram[C + 2] == 0, "sysclib: strncpy at n writes no NUL")
	check(call(30, C, B, 0) == C && call(30, C, B, 0x80000000) == C && ram[C] == 'w', "sysclib: strncpy n <= 0 returns dst")
	check(call(30, 0, B, 2) == 0 && call(30, C, 0, 2) == 0, "sysclib: strncpy null gives 0")
	call(30, TOP - 1, B, 100)
	check(ram[TOP - 1] == 'w', "sysclib: strncpy stops at RAM's end")

	// strstr: the kernel's one pass that never backs up.
	put_str(A, "cdrom0:\\X.BIN;1")
	put_str(B, ";1")
	put_str(C, "")
	check(call(34, A, B) == A + 13, "sysclib: strstr finds the needle")
	check(call(34, A, A) == A && call(34, A, A + 14) == A + 14, "sysclib: strstr at the start, a one-character needle")
	check(call(34, A, C) == 0 && call(34, C, B) == 0, "sysclib: strstr of an empty needle or haystack is 0")
	put_str(B, ";2")
	check(call(34, A, B) == 0, "sysclib: strstr miss is 0")
	put_str(A, "aab")
	put_str(B, "ab")
	check(call(34, A, B) == 0, "sysclib: strstr does not back up after a partial match")
	put_str(A, "xaxab")
	check(call(34, A, B) == A + 3, "sysclib: strstr restarts the needle after a mismatch")
	put_str(B, "xaxabc")
	check(call(34, A, B) == 0, "sysclib: strstr of a needle longer than the haystack is 0")

	// sprintf: return, NUL, null format, RAM's end, the formatter's quirks.
	put_str(A, "%d-%s")
	put_str(B, "ok")
	for i in u32(0) ..< 8 {ram[C + i] = 0xee}
	check(call(19, C, A, 0xfffffff9, B) == 5 && str(C) == "-7-ok" && ram[C + 5] == 0, "sysclib: sprintf returns the count without the NUL")
	ram[C] = 0xee
	check(call(19, C, 0) == 0 && ram[C] == 0xee, "sysclib: sprintf of a null format writes none")
	// vsprintf: the arguments from the va_list, not the registers after it.
	put_str(A, "%d-%s-%x")
	for v, i in ([]u32{0xfffffff9, B, 0xab}) {iop.iop_u32(0x1f200 + 4 * u32(i))^ = v}
	for i in u32(0) ..< 12 {ram[C + i] = 0xee}
	check(call(42, C, A, 0x1f200, 0x55) == 8 && str(C) == "-7-ok-ab" && ram[C + 8] == 0, "sysclib: vsprintf reads its arguments from the va_list")
	put_str(A, "abcd")
	check(call(19, TOP - 2, A) == 4 && ram[TOP - 2] == 'a' && ram[TOP - 1] == 'b', "sysclib: sprintf stops at RAM's end")
	r[5], r[6], r[7], r[29] = 0x12345678, 0xfffffff4, 0, 0x1f000
	for v, i in ([]u32{0x1f100, 0x0003ffff, 8, 0, 0x1f104}) {iop.iop_u32(0x1f010 + 4 * u32(i))^ = v}
	iop.iop_u32(0x1f104)^ = 0xffffffff
	got, _ := iop.iop_format("%#x|%.5d|%09s|%p|%hd|%#o|%.0d|%hn|%f%%", 1)
	head :: "0x12345678|-0012|000(null)|1f100|262143|010||"
	check(got == head + "|f%", fmt.tprintf("sysclib: formatter quirks: %q", got))
	check(iop.iop_u32(0x1f104)^ == len(head), "sysclib: %hn stores the count's whole word")

	// A format's end right after % or a flag; 32-bit widths and precisions.
	out, n := iop.iop_format("ab%")
	check(out == "ab" && n == 2, "sysclib: a format ending after % prints what came before")
	out, n = iop.iop_format("ab%-0")
	check(out == "ab" && n == 2, "sysclib: a format ending after a flag prints what came before")
	r[5], r[6] = 5, 5
	out, n = iop.iop_format("%4294967297d|%.4294967295d", 1)
	check(out == "5|5", fmt.tprintf("sysclib: a digit run wraps at 32 bits, a negative precision is none: %q", out))
	r[5], r[6] = 0x80000000, 5
	out, n = iop.iop_format("%*d", 1)
	check(out == "5", "sysclib: a * width of the most negative int pads nothing")

	// Output past IOP RAM's size: counted, not kept; sprintf stops at RAM's end.
	r[5] = 5
	out, n = iop.iop_format("%2147483647d", 1)
	check(n == 0x7fffffff && len(out) == iop.IOP_RAM_SIZE, fmt.tprintf("sysclib: a huge width is counted, kept to RAM's size: %x %x", n, len(out)))
	r[5], r[6], r[7] = 0x7fffffff, 1, 0x7fffffff
	out, n = iop.iop_format("%*d%*d", 1)
	check(n == 0xfffffffe, "sysclib: the count wraps at 32 bits")
	put_str(A, "%*d")
	check(call(19, TOP - 0x10000, A, 0x7fffffff, 5) == 0x7fffffff, "sysclib: sprintf with width 0x7fffffff returns the count")
	check(ram[TOP - 1] == ' ' && ram[TOP - 0x10000] == ' ', "sysclib: sprintf with width 0x7fffffff stops at RAM's end")

	// strtol as the kernel's: '-' flips per sign and '+' is none, a bad base
	// is 10, the 0x, 0b and o prefixes override any base, 32-bit wrap, and
	// *end past whatever was taken, digits or not.
	Strtol :: struct {
		s:    string,
		base: u32,
		v:    u32,
		end:  u32, // characters taken
		what: string,
	}
	for c in ([]Strtol{
			{"  --12x", 10, 12, 6, "two '-' cancel, space skipped"},
			{"-7", 10, 0xfffffff9, 2, "one '-' negates"},
			{"+5", 10, 0, 0, "'+' is no sign"},
			{"017", 0, 17, 3, "base 0 is 10, no octal"},
			{"12", 1, 12, 2, "base 1 is 10"},
			{"12", 37, 12, 2, "base 37 is 10"},
			{"z", 36, 35, 1, "base 36 takes z"},
			{"0x1F", 10, 31, 4, "0x makes base 16 over 10"},
			{"0X1f", 8, 31, 4, "0X makes base 16 over 8"},
			{"0b101", 16, 5, 5, "0b makes base 2 over 16"},
			{"0B12", 10, 1, 3, "0B makes base 2"},
			{"o17", 0, 15, 3, "o makes base 8"},
			{"O8", 10, 0, 1, "O makes base 8, 8 no digit"},
			{"0o7", 10, 0, 1, "o after 0 is no prefix"},
			{"4294967297", 10, 1, 10, "the value wraps at 32 bits"},
			{"0x", 10, 0, 2, "a prefix with no digit stays taken"},
			{" \t-z", 10, 0, 3, "no digit: end past space and sign"},
		}) {
		put_str(A, c.s)
		ram[C], ram[C + 1], ram[C + 2], ram[C + 3] = 0xee, 0xee, 0xee, 0xee
		v := call(36, A, C, c.base)
		end := u32(ram[C]) | u32(ram[C + 1]) << 8 | u32(ram[C + 2]) << 16 | u32(ram[C + 3]) << 24
		check(v == c.v && end == A + c.end, fmt.tprintf("sysclib: strtol %q base %d, %s: %x end +%d", c.s, c.base, c.what, v, end - A))
	}
	ram[C] = 0xee
	check(call(36, 0, C, 10) == 0 && ram[C] == 0xee, "sysclib: strtol of null is 0, *end left")
	put_str(A, "42")
	check(call(36, A, 0, 10) == 42, "sysclib: strtol with a null end")

	// memcpy and memset: a null dst does nothing (memcpy gives 0), n <= 0
	// touches nothing, either way dst back.
	ram[0], ram[A] = 0x5a, 0x11
	put_str(B, "q")
	check(call(12, 0, B, 1) == 0 && ram[0] == 0x5a, "sysclib: memcpy to null copies none, gives 0")
	check(call(12, A, B, 0xfffffffc) == A && ram[A] == 0x11, "sysclib: memcpy of negative n copies none")
	check(call(14, 0, 0x77, 1) == 0 && ram[0] == 0x5a, "sysclib: memset of null sets none")
	check(call(14, A, 0, 0xfffffffc) == A && ram[A] == 0x11, "sysclib: memset of negative n sets none")
	check(call(14, A, 0x33, 1) == A && ram[A] == 0x33 && call(12, A, B, 1) == A && ram[A] == 'q', "sysclib: memset and memcpy of one byte")

	// wmemset: n/4 words of the word, n's low 2 bits dropped, dst returned;
	// an unaligned dst a row; a run to RAM's end.
	for &c in ram[A:][:12] {c = 7}
	check(call(41, A, 0x11223344, 11) == A, "sysclib: wmemset returns dst")
	check(ram[A] == 0x44 && ram[A + 3] == 0x11 && ram[A + 4] == 0x44 && ram[A + 7] == 0x11 && ram[A + 8] == 7, "sysclib: wmemset writes n/4 words, little-endian")
	call(41, A + 8, 0, 3)
	check(ram[A + 8] == 7, "sysclib: wmemset of n < 4 writes none")
	wk := core.Compat_Key{.Iop_Call, core.compat_name("sysclib"), 41}
	check(core.compat.calls[wk].n == 0 && call(41, A + 2, 0, 4) == A + 2 && core.compat.calls[wk].n == 1, "sysclib: an unaligned wmemset is a row")
	ram[TOP - 1] = 9
	call(41, TOP - 4, 0x01020304, 100)
	check(ram[TOP - 4] == 4 && ram[TOP - 1] == 1, "sysclib: wmemset stops at RAM's end")

	// wmemcopy: n/4 words forward, n's low 2 bits dropped, dst returned; the
	// kernel's order on an overlap (the first (n/4)%4 words singly, then four
	// read before four written); an unaligned address a row.
	for i in 0 ..< 12 {ram[B + u32(i)] = u8(0x40 + i)}
	for &c in ram[A:][:12] {c = 7}
	check(call(40, A, B, 11) == A, "sysclib: wmemcopy returns dst")
	check(slice.equal(ram[A:][:8], ram[B:][:8]) && ram[A + 8] == 7, "sysclib: wmemcopy copies n/4 words, n%4 dropped")
	call(40, A + 8, B, 3)
	check(ram[A + 8] == 7, "sysclib: wmemcopy of n < 4 copies none")
	wc :: proc(ram: []u8, at: u32, n: int) -> (w: [9]u32) {
		for i in 0 ..< n {w[i] = endian.unchecked_get_u32le(ram[at + u32(i) * 4:])}
		return
	}
	for i in 0 ..< 9 {endian.unchecked_put_u32le(ram[A + u32(i) * 4:], u32(i))}
	call(40, A + 4, A, 32)
	check(wc(ram, A, 9) == [9]u32{0, 0, 1, 2, 3, 3, 5, 6, 7}, "sysclib: wmemcopy over itself, 4 words read before 4 written")
	for i in 0 ..< 9 {endian.unchecked_put_u32le(ram[A + u32(i) * 4:], u32(i))}
	call(40, A + 4, A, 20)
	check(wc(ram, A, 9) == [9]u32{0, 0, 0, 2, 3, 4, 6, 7, 8}, "sysclib: wmemcopy over itself, (n/4)%4 words singly first")
	ck := core.Compat_Key{.Iop_Call, core.compat_name("sysclib"), 40}
	check(core.compat.calls[ck].n == 0 && call(40, A, B + 2, 4) == A && core.compat.calls[ck].n == 1, "sysclib: an unaligned wmemcopy is a row")
}

// A Sony import of another major version is not served; another minor is.
test_import_major :: proc() {
	fresh()
	a: Asm
	v2 := imports_v(&a, "sysclib", 0x0201, 27)
	v1 := imports_v(&a, "sysclib", 0x0105, 27)
	s := str_words(&a, "abc")
	entry := at(&a)
	prologue(&a)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modv", &a, entry), "modv", nil)
	b := module_base(id)
	check(id > 0, "major: modv loads")
	r3000.state.r[4] = b + s
	check(iop_call(b + v1) == 3, "major: another minor version is served")
	key := core.Compat_Key{.Iop_Import, core.compat_name("sysclib"), 0x0201}
	r3000.state.r[4] = b + s
	check(iop_call(b + v2) == 0xffffffff && core.compat.calls[key].n == 1, "major: major 2 fails with a row, not served")

	// sio2man is served at major 2 alone.
	fresh()
	a = {}
	s2 := imports_v(&a, "sio2man", 0x0204, 26)
	s1 := imports_v(&a, "sio2man", 0x0101, 26)
	entry = at(&a)
	prologue(&a)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ = iop.iop_load(build_mod("mods", &a, entry), "mods", nil)
	b = module_base(id)
	key = core.Compat_Key{.Iop_Import, core.compat_name("sio2man"), 0x0101}
	check(id > 0 && iop_call(b + s2) == 0, "major: sio2man 2.4 is served")
	check(iop_call(b + s1) == 0xffffffff && core.compat.calls[key].n == 1, "major: sio2man major 1 fails with a row, not served")
}

// cdvdstm is a Sony library: LOADFILE does not run a module that exports
// it, and a module importing it gets the HLE's unserved-call failure and
// row, not a pending import's.
test_sony_stream :: proc() {
	fresh()
	m: Asm
	entry := at(&m)
	prologue(&m)
	li(&m, V0, 0)
	epilogue(&m)
	check(iop.iop_runs(build_mod("modn", &m, entry)), "cdvdstm: LOADFILE runs another module")
	_, ptr := exports(&m, "cdvdstm")
	m.w[ptr] = entry
	check(!iop.iop_runs(build_mod("cdvd_st_driver", &m, entry)), "cdvdstm: LOADFILE does not run the module that exports it")
	a: Asm
	st := imports(&a, "cdvdstm", 5)
	entry = at(&a)
	prologue(&a)
	jal(&a, st)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("mods", &a, entry), "mods", nil)
	call := core.Compat_Key{.Iop_Call, core.compat_name("cdvdstm"), 5}
	pending := core.Compat_Key{.Iop_Import, core.compat_name("cdvdstm"), 0}
	check(id == -1 && core.compat.calls[call].n == 1 && core.compat.calls[pending].n == 0, "cdvdstm: an import's call is the HLE's, unserved, a row")
}

snap3: core.Snapshot
snap3_loaded: bool // not emulated state

// "mods": its start signals semaphore 1 and returns.
mod_s :: proc() -> []u8 {
	a: Asm
	ts := imports(&a, "thsemap", 6)
	entry := at(&a)
	prologue(&a)
	li(&a, A0, 1)
	jal(&a, ts)
	li(&a, V0, 1) // NO_RESIDENT_END
	epilogue(&a)
	return build_mod("mods", &a, entry)
}

test_thread_snap :: proc() {
	fresh()
	// "modh": semaphore 1, and thread H, which waits on it and then logs 7.
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	ts := imports(&a, "thsemap", 4, 8)
	logp := log_words(&a, 4)
	th := at(&a)
	put(&a, 0)
	semp := sema_param(&a, 0, 0)
	eh := at(&a)
	prologue(&a)
	li(&a, A0, 1)
	jal(&a, ts + 8)
	log_v(&a, logp, 7)
	epilogue(&a)
	ph := thread_param(&a, eh, 10)
	entry := at(&a)
	prologue(&a)
	la(&a, A0, semp)
	jal(&a, ts)
	call_addr(&a, tb, ph, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modh", &a, entry), "modh", nil)
	base := module_base(id)
	check(id > 0 && log_equal(base, logp, {}), "thread snapshot: H waits")
	core.snap_op, core.snap_target = .Save, &snap3
	core.snap_yield()
	if !snap3_loaded {
		ids, _ := iop.iop_load(mod_s(), "mods", nil)
		check(ids > 0 && log_equal(base, logp, {7}), "thread snapshot: a signal wakes H")
		snap3_loaded = true
		core.snap_op, core.snap_target = .Load, &snap3
		core.snap_yield()
	}
	check(log_equal(base, logp, {}), "thread snapshot: H waits again after the load")
	ids, _ := iop.iop_load(mod_s(), "mods", nil)
	check(ids > 0 && log_equal(base, logp, {7}), "thread snapshot: the restored H wakes where it waited")
}

// thevent fno with a0..a3.
ev :: proc(fno: u32, a0: u32 = 0, a1: u32 = 0, a2: u32 = 0, a3: u32 = 0) -> u32 {
	r := &r3000.state.r
	r[4], r[5], r[6], r[7] = a0, a1, a2, a3
	v, ok := iop.th_event(fno)
	check(ok, "event: a served call")
	return v
}

// A thread that waits on event flag ef for `bits` in `mode`, its met bits to
// `res`, its place in the wait queue `seq`.
evf_waiter :: proc(ef, bits, mode, res: u32, seq: i64) -> ^iop.Iop_Thread {
	t := iop.th_new(0x1000, 0x2000, 0x100, 0, 10)
	t.status, t.sema, t.seq = .Evf, ef, seq
	t.evf_bits, t.evf_mode, t.evf_res = bits, mode, res
	return t
}

// Each event-flag call against ps2sdk's thevent: attributes, AND and OR
// patterns, WEF_CLEAR, the bits a wait gets, one waiter unless EA_MULTI, a
// set waking its waiters first come first until a clear, a delete waking
// them with KE_WAIT_DELETE, and each call in its context only.
test_event_flags :: proc() {
	fresh()
	P :: 0x00040000
	word :: proc(i: u32) -> u32 {return iop.iop_u32(P + 4 * i)^}
	param :: proc(attr, bits: u32) -> u32 {
		for w, i in ([3]u32{attr, 9, bits}) {iop.iop_u32(P + 4 * u32(i))^ = w}
		return P
	}
	check(ev(4, param(1, 0)) == neg(-iop.KE_ILLEGAL_ATTR), "event: an attribute other than EA_MULTI is illegal")
	e1 := ev(4, param(0, 5))
	e2 := ev(4, param(2, 0))
	check(e1 == 1 && e2 == 2, "event: Create gives ids")
	check(ev(13, e1, P + 0x40) == 0 && word(0x10) == 0 && word(0x11) == 9 && word(0x12) == 5 && word(0x13) == 5 && word(0x14) == 0, "event: Refer by retail's layout")

	// Poll: AND needs every bit, OR any; the bits before a clear come back.
	check(ev(11, e1, 4, 0, P + 0x80) == 0 && word(0x20) == 5, "event: an AND poll met gives the bits")
	check(ev(11, e1, 6, 0, P + 0x80) == neg(-iop.KE_EVF_COND), "event: an AND poll short of a bit is unmet")
	check(ev(11, e1, 6, 1, 0) == 0, "event: an OR poll with one bit is met, no resbits")
	check(ev(11, e1, 0, 0, 0) == neg(-iop.KE_EVF_ILPAT), "event: an empty pattern is illegal")
	check(ev(11, e1, 1, 2, 0) == neg(-iop.KE_ILLEGAL_MODE), "event: an unknown mode bit is illegal")
	check(ev(11, 99, 1, 0, 0) == neg(-iop.KE_UNKNOWN_EVFID), "event: an unknown flag")
	iop.iop_u32(P + 0x80)^ = 0
	check(ev(11, e1, 1, 0x11, P + 0x80) == 0 && word(0x20) == 5, "event: an OR|CLEAR poll gives the bits before its clear")
	ev(13, e1, P + 0x40)
	check(word(0x13) == 0, "event: WEF_CLEAR leaves no bits")

	// Set ORs, Clear keeps the bits it is given.
	check(ev(6, e1, 0xff) == 0 && ev(8, e1, 0x0f) == 0 && ev(13, e1, P + 0x40) == 0 && word(0x13) == 0x0f, "event: Set ORs, Clear ANDs")
	check(ev(10, e1, 1, 0, P + 0x80) == 0 && word(0x20) == 0x0f, "event: a wait met at once returns")
	check(ev(10, e1, 0x10, 0, 0) == neg(-iop.KE_CAN_NOT_WAIT), "event: an unmet wait on the loader cannot wait")

	// One waiter unless EA_MULTI.
	w := evf_waiter(e1, 0x10, 0, 0, 0)
	check(ev(11, e1, 1, 0, 0) == neg(-iop.KE_EVF_MULTI), "event: a single flag with a waiter refuses another")
	ev(13, e1, P + 0x40)
	check(word(0x14) == 1, "event: Refer counts the waiter")
	w.status = .Dormant

	// e2: A wants 3 (AND), B 1 (OR, CLEAR), C 1 (OR), in that order.
	a := evf_waiter(e2, 3, 0, P + 0x84, 1)
	b := evf_waiter(e2, 1, 0x11, P + 0x88, 2)
	c := evf_waiter(e2, 1, 1, 0, 3)
	ida, idb, idc := a.id, b.id, c.id
	check(ev(11, e2, 4, 1, 0) == neg(-iop.KE_EVF_COND), "event: a multi flag with waiters takes another")
	ev(6, e2, 1)
	a, b, c = iop.th_find(ida), iop.th_find(idb), iop.th_find(idc)
	check(a.status == .Evf && b.status == .Ready && b.wake == 0 && word(0x22) == 1 && c.status == .Evf, "event: a set wakes the first met waiter, whose clear leaves none for the rest")
	ev(13, e2, P + 0x40)
	check(word(0x13) == 0 && word(0x14) == 2, "event: the clear took the bits")
	ev(6, e2, 3)
	a, c = iop.th_find(ida), iop.th_find(idc)
	check(a.status == .Ready && word(0x21) == 3 && c.status == .Ready && a.seq < c.seq, "event: a set wakes every met waiter, first come first")
	ev(13, e2, P + 0x40)
	check(word(0x13) == 3, "event: no clear keeps the bits")

	// Delete wakes its waiters with KE_WAIT_DELETE.
	d := evf_waiter(e2, 0x100, 0, 0, 4)
	idd := d.id
	check(ev(5, e2) == 0 && ev(13, e2, P + 0x40) == neg(-iop.KE_UNKNOWN_EVFID), "event: Delete removes the flag")
	d = iop.th_find(idd)
	check(d.status == .Ready && d.wake == neg(-iop.KE_WAIT_DELETE), "event: Delete wakes its waiter with KE_WAIT_DELETE")
	check(ev(5, e2) == neg(-iop.KE_UNKNOWN_EVFID), "event: Delete of an unknown flag")

	// Contexts: the i-variants only in a handler, the rest only on a thread.
	for fno in ([4]u32{7, 9, 14, 7}) {check(ev(fno, e1, 1, 0, P + 0x40) == neg(-iop.KE_ILLEGAL_CONTEXT), "event: an i-call on a thread is illegal")}
	iop.iop_sched.intr = true
	for fno in ([7]u32{4, 5, 6, 8, 10, 11, 13}) {check(ev(fno, e1, 1, 0, P + 0x40) == neg(-iop.KE_ILLEGAL_CONTEXT), "event: a thread's call in a handler is illegal")}
	check(ev(7, e1, 0x30) == 0 && ev(9, e1, 0x20) == 0 && ev(14, e1, P + 0x40) == 0 && word(0x13) == 0x20, "event: iSet, iClear and iRefer in a handler")
	iop.iop_sched.intr = false
	r3000.state.r[4] = e1
	_, ok12 := iop.th_event(12)
	_, ok15 := iop.th_event(15)
	check(!ok12 && !ok15, "event: thevent 12 and 15 are not served")
}

snap13: core.Snapshot
snap13_loaded: bool // not emulated state

// "mode": its start sets bit 1 of event flag 1 and returns.
mod_e :: proc() -> []u8 {
	a: Asm
	te := imports(&a, "thevent", 6)
	entry := at(&a)
	prologue(&a)
	li(&a, A0, 1)
	li(&a, A1, 1)
	jal(&a, te)
	li(&a, V0, 1) // NO_RESIDENT_END
	epilogue(&a)
	return build_mod("mode", &a, entry)
}

// A thread waiting on an event flag through a real WaitEventFlag, as
// test_thread_snap: the snapshot keeps its .Evf wait and the flag.
test_event_snap :: proc() {
	fresh()
	// "modf": event flag 1, and thread H, which waits on its bit 1 and then
	// logs 7 and the bits it got.
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	te := imports(&a, "thevent", 4, 10)
	logp := log_words(&a, 4)
	th, res := at(&a), at(&a) + 4
	put(&a, 0, 0)
	evp := at(&a)
	put(&a, 0, 0, 0)
	eh := at(&a)
	prologue(&a)
	li(&a, A0, 1)
	li(&a, A1, 1)
	li(&a, A2, 0)
	la(&a, A3, res)
	jal(&a, te + 8)
	log_v(&a, logp, 7)
	epilogue(&a)
	ph := thread_param(&a, eh, 10)
	entry := at(&a)
	prologue(&a)
	la(&a, A0, evp)
	jal(&a, te)
	call_addr(&a, tb, ph, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modf", &a, entry), "modf", nil)
	base := module_base(id)
	t := iop.th_find(iop.iop_u32(base + th)^)
	check(id > 0 && log_equal(base, logp, {}) && t != nil && t.status == .Evf && t.sema == 1, "event snapshot: H waits on the flag")
	core.snap_op, core.snap_target = .Save, &snap13
	core.snap_yield()
	if !snap13_loaded {
		ids, _ := iop.iop_load(mod_e(), "mode", nil)
		check(ids > 0 && log_equal(base, logp, {7}) && iop.iop_u32(base + res)^ == 1, "event snapshot: a set wakes H with the bits")
		snap13_loaded = true
		core.snap_op, core.snap_target = .Load, &snap13
		core.snap_yield()
	}
	t = iop.th_find(iop.iop_u32(base + th)^)
	check(log_equal(base, logp, {}) && t != nil && t.status == .Evf && iop.iop_u32(base + res)^ == 0, "event snapshot: H waits again after the load")
	ids, _ := iop.iop_load(mod_e(), "mode", nil)
	check(ids > 0 && log_equal(base, logp, {7}) && iop.iop_u32(base + res)^ == 1, "event snapshot: the restored H wakes where it waited")
}

// A failed load deletes the event flags it made, waking their waiters from
// earlier loads with KE_WAIT_DELETE; earlier flags stay.
test_event_undo :: proc() {
	fresh()
	s := &iop.iop_sched
	P :: 0x00040000
	iop.iop_u32(P)^, iop.iop_u32(P + 4)^, iop.iop_u32(P + 8)^ = 0, 0, 0
	r3000.state.r[4] = P
	kept, _ := iop.th_event(4)
	// "modu": makes a flag, then calls thevent 12, which the HLE lacks.
	a: Asm
	te := imports(&a, "thevent", 4, 12)
	evp := at(&a)
	put(&a, 0, 0, 0)
	entry := at(&a)
	prologue(&a)
	la(&a, A0, evp)
	jal(&a, te)
	jal(&a, te + 8)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modu", &a, entry), "modu", nil)
	check(id == -1 && len(s.evfs) == 1 && s.evfs[0].id == kept, "event undo: the failed load's flag is deleted, the earlier one kept")
	check(s.next_evfid == kept + 2, "event undo: ids go on past the deleted flag")
}

// A start that turns interrupts off and fails before turning them on leaves
// nothing off: the start runs on its own thread, deleted with the failed
// load, so the loader's state is untouched and its next suspend gives 0.
test_intr_undo :: proc() {
	fresh()
	a: Asm
	im := imports(&a, "intrman", 17)
	te := imports(&a, "thevent", 12)
	stp := at(&a)
	put(&a, 0)
	entry := at(&a)
	prologue(&a)
	la(&a, A0, stp)
	jal(&a, im)
	jal(&a, te)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modi", &a, entry), "modi", nil)
	check(id == -1 && !iop.iop_sched.loader_intr_off, "intr undo: the failed start's suspend leaves the loader on")
	r3000.state.r[4] = 0
	v, ok := iop.hle_fn("intrman", 17)
	check(ok && v == 0, "intr undo: the loader's next suspend gives 0")
	fresh()
}

// sio2man fno with a0 from the loader; v0.
sio2 :: proc(fno: u32, a0: u32 = 0) -> u32 {
	r3000.state.r[4] = a0
	v, ok := iop.sio2man_fn(fno)
	check(ok, "sio2: a served call")
	return v
}

// A thread waiting on sio2man's lock, its place in the queue `seq`.
lock_waiter :: proc(seq: i64) -> ^iop.Iop_Thread {
	t := iop.th_new(0x1000, 0x2000, 0x100, 0, 10)
	t.status, t.seq = .Lock, seq
	return t
}

// The lock against the v2.04 module: one holder at first, 61 and 63 take it
// and wait while it is held, 62 hands it to the first waiter first come, else
// gives it back up to 0x40; the handshake calls do nothing.
test_sio2_lock :: proc() {
	fresh()
	s := &iop.iop_sched
	check(s.lock == 1, "sio2 lock: free at first")
	check(sio2(61) == 0 && s.lock == 0, "sio2 lock: 61 takes it")
	check(sio2(63) == iop.ke(iop.KE_CAN_NOT_WAIT) && s.lock == 0, "sio2 lock: the loader cannot wait for it")
	w1, w2 := lock_waiter(5).id, lock_waiter(3).id
	check(sio2(62) == 0 && iop.th_find(w2).status == .Ready && iop.th_find(w1).status == .Lock && s.lock == 0, "sio2 lock: 62 wakes the first waiter")
	check(sio2(62) == 0 && iop.th_find(w1).status == .Ready && s.lock == 0, "sio2 lock: then the next")
	check(sio2(62) == 0 && s.lock == 1, "sio2 lock: with no waiter it is given back")
	for _ in 0 ..< 0x50 {sio2(62)}
	check(s.lock == iop.SIO2_LOCK_MAX, "sio2 lock: its count stops at 0x40")
	check(sio2(63) == 0 && s.lock == iop.SIO2_LOCK_MAX - 1, "sio2 lock: 63 takes it")
	for fno in ([9]u32{23, 24, 46, 47, 48, 49, 50, 26, 52}) {check(sio2(fno) == 0, "sio2 lock: a handshake call does nothing")}
	check(s.lock == iop.SIO2_LOCK_MAX - 1, "sio2 lock: nor touches the lock")
	r3000.state.r[4] = 0
	_, ok := iop.sio2man_fn(53)
	check(!ok, "sio2: 53 is not served")
}

snap14: core.Snapshot
snap14_loaded: bool // not emulated state

// "modr": its start gives sio2man's lock back (62) and returns.
mod_r :: proc() -> []u8 {
	a: Asm
	sm := imports_v(&a, "sio2man", 0x0204, 62)
	entry := at(&a)
	prologue(&a)
	jal(&a, sm)
	li(&a, V0, 1) // NO_RESIDENT_END
	epilogue(&a)
	return build_mod("modr", &a, entry)
}

// "modl": thread H takes the lock twice, waiting the second time, then logs
// 7. Its start makes and starts H; H's id at `th`.
mod_l :: proc() -> (f: []u8, th, logp: u32) {
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	sm := imports_v(&a, "sio2man", 0x0204, 61)
	logp = log_words(&a, 4)
	th = at(&a)
	put(&a, 0)
	eh := at(&a)
	prologue(&a)
	jal(&a, sm)
	jal(&a, sm)
	log_v(&a, logp, 7)
	epilogue(&a)
	ph := thread_param(&a, eh, 10)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, ph, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)
	return build_mod("modl", &a, entry), th, logp
}

// A thread waiting on the lock through a real pad2_transfer_init, as
// test_event_snap: the snapshot keeps its .Lock wait and the lock's count.
test_sio2_lock_snap :: proc() {
	fresh()
	f, th, logp := mod_l()
	id, _ := iop.iop_load(f, "modl", nil)
	base := module_base(id)
	t := iop.th_find(iop.iop_u32(base + th)^)
	check(id > 0 && log_equal(base, logp, {}) && t != nil && t.status == .Lock && iop.iop_sched.lock == 0, "sio2 lock snapshot: H waits on the lock")
	core.snap_op, core.snap_target = .Save, &snap14
	core.snap_yield()
	if !snap14_loaded {
		ids, _ := iop.iop_load(mod_r(), "modr", nil)
		check(ids > 0 && log_equal(base, logp, {7}), "sio2 lock snapshot: 62 wakes H")
		snap14_loaded = true
		core.snap_op, core.snap_target = .Load, &snap14
		core.snap_yield()
	}
	t = iop.th_find(iop.iop_u32(base + th)^)
	check(log_equal(base, logp, {}) && t != nil && t.status == .Lock && iop.iop_sched.lock == 0, "sio2 lock snapshot: H waits again after the load")
	ids, _ := iop.iop_load(mod_r(), "modr", nil)
	check(ids > 0 && log_equal(base, logp, {7}) && iop.iop_sched.lock == 0, "sio2 lock snapshot: the restored H wakes where it waited")
}

// A failed load's thread waiting on the lock goes with the load; a waiter
// from before it keeps waiting, and the lock stays held.
test_sio2_lock_undo :: proc() {
	fresh()
	s := &iop.iop_sched
	s.lock = 0
	kept := lock_waiter(0).id
	// "modq": starts thread T, of better priority than its start, which waits
	// on the lock; then calls thevent 12, which the HLE lacks.
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	te := imports(&a, "thevent", 12)
	sm := imports_v(&a, "sio2man", 0x0204, 61)
	th := at(&a)
	put(&a, 0)
	et := at(&a)
	prologue(&a)
	jal(&a, sm)
	epilogue(&a)
	pt := thread_param(&a, et, 4)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, pt, th)
	call_word(&a, tb + 8, th)
	jal(&a, te)
	li(&a, V0, 0)
	epilogue(&a)
	n := len(s.threads)
	id, _ := iop.iop_load(build_mod("modq", &a, entry), "modq", nil)
	waiting := 0
	for t in s.threads {if t.status == .Lock {waiting += 1}}
	check(id == -1 && len(s.threads) == n && waiting == 1 && iop.th_find(kept).status == .Lock, "sio2 lock undo: T goes, the earlier waiter stays")
	check(s.lock == 0, "sio2 lock undo: the lock stays held")
}

// A failed load whose start took the lock gives it back: the start's thread
// goes, and no 62 will come from it.
test_sio2_lock_undo_held :: proc() {
	fresh()
	s := &iop.iop_sched
	// "modlk": its start takes the lock (61), then calls thevent 12, which the
	// HLE lacks.
	a: Asm
	te := imports(&a, "thevent", 12)
	sm := imports_v(&a, "sio2man", 0x0204, 61)
	entry := at(&a)
	prologue(&a)
	jal(&a, sm)
	jal(&a, te)
	li(&a, V0, 0)
	epilogue(&a)
	n := len(s.threads)
	id, _ := iop.iop_load(build_mod("modlk", &a, entry), "modlk", nil)
	check(id == -1 && len(s.threads) == n, "sio2 lock undo held: the load fails")
	check(s.lock == 1 && s.lock_holder == 0, "sio2 lock undo held: the lock is given back")
	check(sio2(61) == 0 && s.lock == 0, "sio2 lock undo held: and can be taken again")
}

// One sio2man transfer (51) of frames `send`, each to its port in `ports`,
// as SIO2D builds them: each register sends and gets back its frame's
// length. The reply bytes of every frame in turn, and stat6c.
xfer :: proc(ports: []u32, send: ..[]u8) -> (reply: []u8, stat: u32) {
	TD :: 0x00040000
	IN :: TD + 0x200
	OUT :: TD + 0x400
	for o := u32(0); o < 0x94; o += 4 {iop.iop_u32(TD + o)^ = 0}
	n: u32
	for f, i in send {
		l := u32(len(f))
		iop.iop_u32(TD + 0x28 + 4 * u32(i))^ = ports[i] | 0x40 | l << 8 | l << 18
		copy(iop.iop_ram[IN + n:][:l], f)
		n += l
	}
	for i in 0 ..< n {iop.iop_ram[OUT + i] = 0x55}
	iop.iop_u32(TD + 0x6c)^, iop.iop_u32(TD + 0x70)^ = n, n
	iop.iop_u32(TD + 0x74)^, iop.iop_u32(TD + 0x78)^ = IN, OUT
	check(sio2(51, TD) == 1, "sio2: transfer returns 1")
	check(iop.iop_u32(TD + 0x24)^ == 0xf && iop.iop_u32(TD + 0x68)^ == 0, "sio2: stat70 0xf, stat74 0")
	return iop.iop_ram[OUT:][:n], iop.iop_u32(TD)^
}

// A frame to the pad on port 0: 0x01, then command `cmd`, then the bytes
// after 0x00, padded with zeros to `n` bytes.
pad_frame :: proc(cmd: u8, args: []u8 = nil, n := 21) -> []u8 {
	f := make([]u8, n, context.temp_allocator)
	f[0], f[1] = 0x01, cmd
	copy(f[3:], args)
	return f
}

all_ff :: proc(b: []u8) -> bool {
	for x in b {if x != 0xff {return false}}
	return true
}

// padman's commands on a pad area in EE RAM, including its button capability
// bytes, and the mode a mask sets against the wire pad's 0x4f.
// rom0:PADMAN's library (0x8000010f): its command numbers, and its 64-byte
// frames, with a frame a newer library reads in the area's second half.
test_padman_rom :: proc() {
	fresh()
	iop.pad_init()
	defer iop.pad_init()
	AREA :: 0x00100000
	buf: [128]u8
	w := ([^]u32)(&buf)
	cmd :: proc(buf: []u8, words: ..u32) {
		for &b in buf {b = 0}
		w := ([^]u32)(raw_data(buf))
		for x, i in words {w[i] = x}
		iop.sif.servers[0x8000010f](1, buf, 128)
	}
	le :: proc(b: []u8) -> u32 {return endian.unchecked_get_u32le(b)}
	check(iop.sif.servers[0x8000011f] != nil, "rom padman: its second server")
	d := mem.ram_slice(AREA, 256)
	iop.pads[0].buttons = {.Cross}
	cmd(buf[:], 0x80000100, 0, 0, 0, AREA)
	check(w[3] == 1, "rom padman: Open")
	n := le(d)
	iop.pad_update()
	check(le(d) > n && le(d) > le(d[64:]), "rom padman: the first frame is the newer, and counts up")
	check(d[4] == iop.PAD_STATE_STABLE && d[5] == 0 && le(d[0x28:]) == 8 && d[9] == iop.DS2_ANALOG && d[10] == 0xff && d[11] == 0xbf, "rom padman: stable, analog, cross held")
	check(le(d[0x58:]) == 0 && le(d[128 + 0x58:]) != 0 && d[128 + 3] == 0xbf && d[128 + 0x70] == iop.PAD_STATE_STABLE, "rom padman: a newer library takes the second half")
	cmd(buf[:], 0x80000109, 0, 0, 0xfff)
	iop.pad_update()
	check(w[4] == 1 && le(d[0x28:]) == 20 && d[8 + 14] == 0xff && le(d[0x58:]) == 0, "rom padman: SetButtonInfo, the pressures")
	for c in ([?][4]u32{
		{0x80000104, 1, 0, 7}, {0x80000104, 2, 0, 7}, {0x80000104, 3, 0, 1}, {0x80000104, 4, 0xffffffff, 2}, {0x80000104, 4, 0, 4},
		{0x80000102, 0xffffffff, 0, 2}, {0x80000102, 1, 4, 10}, {0x80000102, 2, 1, 0xffffffff}, {0x80000103, 0xffffffff, 0, 0},
	}) {
		cmd(buf[:], c[0], 0, 0, c[1], c[2])
		check(w[5] == c[3], fmt.tprintf("rom padman: info %x, %x of %x: %x", c[1], c[2], c[0], w[5]))
	}
	cmd(buf[:], 0x80000105, 0, 0, 1, 3)
	check(w[5] == 1, "rom padman: SetMainMode")
	cmd(buf[:], 0x80000107, 0, 0, 0xffff0100, 0xffff)
	check(w[5] == 1, "rom padman: SetActAlign")
	cmd(buf[:], 0x80000106, 0, 0, 0x8001, 0)
	check(w[5] == 1 && iop.pads[0].small == 1 && iop.pads[0].large == 0x80, "rom padman: SetActDirect")
	cmd(buf[:], 0x8000010c, 0)
	check(w[3] == 1, "rom padman: GetSlotMax")
	cmd(buf[:], 0x80000100, 1, 0, 0, AREA + 0x100)
	check(le(d[4:]) & 0xff == iop.PAD_STATE_STABLE && mem.rd8(AREA + 0x104) == 0 && mem.rd32(AREA + 0x100) != 0, "rom padman: an empty port, disconnected and counting")
	cmd(buf[:], 0x8000010d, 0, 0)
	n = le(d)
	iop.pad_update()
	check(w[3] == 1 && le(d) == n, "rom padman: Close")

	// The multitap library of that time: a server per function.
	iop.pads[1].connected = true
	defer iop.pads[1].connected = false
	mtap :: proc(sid: u32, port: u32) -> u32 {
		b: [128]u8
		w := ([^]u32)(&b)
		w[0] = port
		check(iop.sif.servers[sid] != nil && iop.sif.servers[sid](1, b[:], 4), "rom mtapman: served")
		return w[1]
	}
	check(mtap(0x80000901, 2) == 1 && mtap(0x80000903, 0) == 1 && mtap(0x80000903, 1) == 0, "rom mtapman: PortOpen, GetConnection")
	check(iop.pad_player(0, 1) == 1 && mtap(0x80000902, 2) == 1 && iop.pad_player(0, 1) == -1, "rom mtapman: a second player only while its port is open")
}

test_padman :: proc() {
	fresh()
	iop.pad_init()
	defer iop.pad_init()
	AREA :: 0x00100000
	SID :: iop.PADMAN_SID
	buf: [128]u8
	w := ([^]u32)(&buf)
	cmd :: proc(buf: []u8, words: ..u32) {
		for &b in buf {b = 0}
		w := ([^]u32)(raw_data(buf))
		for x, i in words {w[i] = x}
		iop.sif.servers[iop.PADMAN_SID](1, buf, 128)
	}
	// A command padman does not handle: its row carries the sid called.
	r100 := core.Compat_Key{.Sif_Rpc, iop.PADMAN_SID, 0x7f}
	r101 := core.Compat_Key{.Sif_Rpc, iop.PADMAN_SID_101, 0x7f}
	n100, n101 := core.compat.calls[r100].n, core.compat.calls[r101].n
	w[0] = 0x7f
	iop.sif.servers[iop.PADMAN_SID_101](1, buf[:], 128)
	check(core.compat.calls[r101].n == n101 + 1 && core.compat.calls[r100].n == n100, "padman: an unhandled 0x80000101 call's row carries 0x80000101")
	w[0] = 0x7f
	iop.sif.servers[iop.PADMAN_SID](1, buf[:], 128)
	check(core.compat.calls[r100].n == n100 + 1 && core.compat.calls[r101].n == n101 + 1, "padman: an unhandled 0x80000100 call's row carries 0x80000100")
	cmd(buf[:], 0x09, 0, 0)
	check(w[3] == 0, "padman 0x09: a socket not open, mask 0")
	cmd(buf[:], 0x0a, 0, 0, 0xfff)
	check(w[4] == 0, "padman 0x0a: a socket not open, 0")
	cmd(buf[:], 0x0b, 0, 0)
	check(w[7] == 0, "padman 0x0b: a socket not open, 0")

	iop.pads[0].buttons = {.Cross}
	cmd(buf[:], 0x01, 0, 0, 0, AREA)
	d := mem.ram_slice(AREA, 256)
	length :: proc(d: []u8) -> u32 {return endian.unchecked_get_u32le(d[0x60:])}
	check(d[1] == iop.DS2_ANALOG && length(d) == 8 && d[8 + 6] == 0 && d[0x65] == iop.DS2_ANALOG && d[0x69] == 1, "padman: open, analog, length 8, no pressures")
	check(endian.unchecked_get_u32le(d[0x79:]) == iop.DS2_RESPONSE_DUALSHOCK2, "padman: the pad area advertises every DualShock 2 button")

	// Open's sixth word: the socket's SetActDirect frames in IOP RAM, one
	// address per socket and the same on a reopen. padman acts on the newer
	// frame's pending request and clears it.
	f00 := w[5]
	cmd(buf[:], 0x01, 1, 0, 0, AREA + 0x100)
	f10 := w[5]
	cmd(buf[:], 0x0e, 1, 0)
	cmd(buf[:], 0x01, 0, 0, 0, AREA)
	check(f00 != 0 && f10 != 0 && f00 != f10 && w[5] == f00, "padman: open answers a frame address per socket, the same on a reopen")
	cmd(buf[:], 0x08, 0, 0, 0xffff0100, 0xffff)
	f := iop.iop_mem(f00, 0x40)
	fw := ([^]u32)(raw_data(f))
	fw[0], fw[1] = 1, 0 // the older frame, no request
	fw[8], fw[9] = 2, 1 // the newer one, pending
	f[0x20 + 0xc], f[0x20 + 0xd] = 1, 0x80
	iop.pad_update()
	check(iop.pads[0].small == 1 && iop.pads[0].large == 0x80 && fw[9] == 0, "padman: a SetActDirect sent by DMA drives the motors and is cleared")
	iop.pads[0].small, iop.pads[0].large = 0, 0
	cmd(buf[:], 0x09, 0, 0)
	check(w[3] == iop.DS2_RESPONSE_DUALSHOCK2, "padman 0x09: an open DualShock 2, 0x3ffff")
	cmd(buf[:], 0x0a, 0, 0, 0xfff)
	iop.pad_update()
	check(w[4] == 1 && d[1] == iop.DS2_DUALSHOCK2 && length(d) == 20 && d[8 + 6] == 0xff && d[8 + 7] == 0 && d[0x65] == iop.DS2_DUALSHOCK2, "padman 0x0a: 0xfff, DualShock 2, length 20, cross's pressure")
	check(d[128 + 1] == iop.DS2_DUALSHOCK2 && length(d[128:]) == 20, "padman 0x0a: both frames")
	cmd(buf[:], 0x0a, 0, 0, 0)
	iop.pad_update()
	check(w[4] == 1 && d[1] == iop.DS2_ANALOG && length(d) == 8 && d[8 + 6] == 0, "padman 0x0a: 0, analog without pressures")
	cmd(buf[:], 0x0a, 0, 0, 1)
	iop.pad_update()
	check(w[4] == 1 && d[1] == iop.DS2_DIGITAL && length(d) == 4 && d[4] == 0 && d[0x69] == 0, "padman 0x0a: a partial mask, digital, no sticks")
	check(endian.unchecked_get_u32le(d[0x79:]) == iop.DS2_RESPONSE_DUALSHOCK2, "padman: digital mode keeps the full button capability")
	cmd(buf[:], 0x01, 0, 0, 0, AREA)
	check(d[1] == iop.DS2_ANALOG && length(d) == 8, "padman: open sets the analog mask again")
	cmd(buf[:], 0x0b, 0, 0, 0x02020202, 0x02020202, 0x02020202)
	check(w[7] == 1, "padman 0x0b: SetVref, 1")
	cmd(buf[:], 0x0c)
	check(w[3] == 2, "padman 0x0c: 2 ports")
	cmd(buf[:], 0x0d, 0)
	check(w[3] == 1, "padman 0x0d: 1 slot without a tap")
	iop.pads[1].connected = true
	cmd(buf[:], 0x0d, 0)
	check(w[3] == 1, "padman 0x0d: 1 slot while libmtap has not opened the tap")
	mw := ([^]u32)(&buf)
	for port in u32(0) ..< 2 {
		for &b in buf {b = 0}
		mw[0] = port
		iop.sif.servers[0x80000900](3, buf[:], 128)
		check(mw[1] == (1 if port == 0 else 0), "mtapman 3: GetConnection, a tap in pad port 0 only")
	}
	for &b in buf {b = 0}
	mw[0] = 2
	iop.sif.servers[0x80000900](1, buf[:], 128)
	cmd(buf[:], 0x0d, 0)
	check(w[3] == 4, "padman 0x0d: 4 slots once the tap is open")
	cmd(buf[:], 0x0d, 1)
	check(w[3] == 1, "padman 0x0d: port 1, 1 slot")
	cmd(buf[:], 0x14, 2)
	check(w[2] == 1, "padman 0x14: SetWarningLevel, 1")
	iop.pads[1].connected = false
	for &b in buf {b = 0}
	iop.sif.servers[0x80000900](3, buf[:], 128)
	check(mw[1] == 0, "mtapman 3: GetConnection, no tap")
	for &b in buf {b = 0}
	mw[0] = 2
	iop.sif.servers[0x80000900](2, buf[:], 128)

	// The HLE pad and the wire pad: one mode for each mask.
	for m in ([3]u32{iop.DS2_RESPONSE_ANALOG, iop.DS2_RESPONSE_DUALSHOCK2, 0x7f}) {
		iop.ds2_reset()
		_, _ = xfer({0}, pad_frame(0x4f, {u8(m), u8(m >> 8), u8(m >> 16)}, n = 9))
		cmd(buf[:], 0x0a, 0, 0, m >> 6)
		iop.pad_update()
		check(iop.ds2.mode == iop.ds2_mask_mode(m) && d[1] == iop.ds2.mode, fmt.tprintf("padman: mask %x, the wire pad's mode", m))
	}

	key := core.Compat_Key{.Sif_Rpc, SID, 0x30}
	clear(&core.compat.calls)
	cmd(buf[:], 0x30)
	check(w[3] == 0 && core.compat.calls[key].n == 1, "padman: an unknown command is a row, 0")
	cmd(buf[:], 0x18, 1)
	check(w[2] == 1, "padman 0x18: the DMA-variant flag, 1")
	cmd(buf[:], 0x09, 0, 0)
	check(w[3] != 0, "padman: port 0 open before End")
	cmd(buf[:], 0x0f)
	check(w[3] == 1, "padman 0x0f: End, 1")
	cmd(buf[:], 0x09, 0, 0)
	check(w[3] == 0, "padman 0x0f: End closed port 0")
}

// stat6c as PCSX2 builds it: the ports a pad frame opened, the MISSING bits
// of one no pad answers, DISCONNECTED after a frame to another device; no
// device answers 0xff.
test_sio2_stat :: proc() {
	fresh()
	iop.pad_init()
	_, st := xfer({0}, pad_frame(0x42))
	check(st == iop.SIO2_NO_DEVICES_MISSING | iop.SIO2_ONE_PORT_OPEN, "sio2 stat: one pad frame, 0x1100")
	_, st = xfer({0, 0}, pad_frame(0x42), pad_frame(0x42))
	check(st == 0x1200, "sio2 stat: two, 0x1200")
	r, st2 := xfer({1}, pad_frame(0x42))
	check(st2 == 0x2d100 && all_ff(r), "sio2 stat: no pad on port 1, its MISSING bits and 0xff")
	r, st2 = xfer({2}, pad_frame(0x42))
	check(st2 == 0x2d100 && all_ff(r), "sio2 stat: none on port 2, port 2's MISSING bits as on any port but 0")
	r, st2 = xfer({0, 2}, pad_frame(0x42), []u8{0x81, 0x11, 0, 0})
	check(st2 == iop.SIO2_DISCONNECTED && all_ff(r[21:]) && r[1] == iop.DS2_DIGITAL, "sio2 stat: a memory card frame leaves DISCONNECTED, answered 0xff")
	iop.pads[0].connected = false
	r, st2 = xfer({0}, pad_frame(0x42))
	check(st2 == iop.SIO2_DISCONNECTED && all_ff(r), "sio2 stat: a pad pulled out, 0x1d100 and 0xff")
	iop.pads[0].connected = true
	r3000.state.r[4] = 0x00040000
	iop.iop_u32(0x00040000 + 0x7c)^ = 0x1000
	_, ok := iop.sio2man_fn(51)
	check(!ok, "sio2: a DMA transfer is not served")
}

// Each DualShock 2 command against PCSX2's PadDualshock2.cpp.
test_ds2 :: proc() {
	fresh()
	iop.pad_init()
	defer iop.pad_init()
	p := &iop.pads[0]
	p.buttons = {.Cross, .Up}
	p.axes = {0x10, 0x20, 0x30, 0x40}
	b := ~transmute(u16)p.buttons
	r, _ := xfer({0}, pad_frame(0x42))
	check(r[0] == 0xff && r[1] == iop.DS2_DIGITAL && r[2] == 0x5a, "ds2: digital at first, 0xff 0x41 0x5a")
	check(r[3] == u8(b) && r[4] == u8(b >> 8) && r[5] == 0x10 && r[8] == 0x40, "ds2 0x42: buttons active low, then the sticks")
	check(r[11] == 0xff && r[15] == 0xff && r[9] == 0 && r[20] == 0, "ds2 0x42: up's and cross's pressures")
	r, _ = xfer({0}, pad_frame(0x41, n = 9))
	check(r[3] == 0 && r[5] == 0 && r[8] == 0, "ds2 0x41: a digital pad's are 0")
	r, _ = xfer({0}, pad_frame(0x43, {1}, n = 9))
	check(r[1] == iop.DS2_DIGITAL && r[3] == u8(b), "ds2 0x43: entering config answers as a poll")
	r, _ = xfer({0}, pad_frame(0x40, n = 9))
	check(r[1] == iop.DS2_CONFIG && r[5] == 0x02 && r[8] == 0x5a, "ds2 0x40: id 0xf3 in config")
	r, _ = xfer({0}, pad_frame(0x44, {1, 3}, n = 9))
	check(r[3] == 0 && iop.ds2.mode == iop.DS2_ANALOG && iop.ds2.analog_locked, "ds2 0x44: analog, locked")
	r, _ = xfer({0}, pad_frame(0x45, n = 9))
	check(r[3] == 0x03 && r[4] == 0x02 && r[5] == 1 && r[6] == 0x02 && r[7] == 0x01 && r[8] == 0, "ds2 0x45: standard pad, light on")
	r, _ = xfer({0}, pad_frame(0x41, n = 9))
	check(r[3] == 0xff && r[4] == 0xff && r[5] == 0x03 && r[8] == 0x5a, "ds2 0x41: an analog pad's")
	r, _ = xfer({0}, pad_frame(0x46, {0}, n = 9))
	check(r[5] == 0x01 && r[6] == 0x02 && r[7] == 0 && r[8] == 0x0a, "ds2 0x46: stage 0")
	r, _ = xfer({0}, pad_frame(0x46, {1}, n = 9))
	check(r[5] == 0x01 && r[6] == 0x01 && r[7] == 0x01 && r[8] == 0x14, "ds2 0x46: stage 1")
	r, _ = xfer({0}, pad_frame(0x47, n = 9))
	check(r[5] == 0x02 && r[7] == 0x01 && r[8] == 0, "ds2 0x47")
	r, _ = xfer({0}, pad_frame(0x4c, {0}, n = 9))
	check(r[6] == 0x04, "ds2 0x4c: stage 0")
	r, _ = xfer({0}, pad_frame(0x4c, {1}, n = 9))
	check(r[6] == 0x07, "ds2 0x4c: stage 1")
	r, _ = xfer({0}, pad_frame(0x4d, {0, 1, 0xff, 0xff, 0xff, 0xff}, n = 9))
	check(all_ff(r[3:9]), "ds2 0x4d: the map was all 0xff")
	r, _ = xfer({0}, pad_frame(0x4d, {0, 1, 0xff, 0xff, 0xff, 0xff}, n = 9))
	check(r[3] == 0 && r[4] == 1 && all_ff(r[5:9]), "ds2 0x4d: each byte answered by the entry it replaces")
	r, _ = xfer({0}, pad_frame(0x4f, {0xff, 0xff, 0x03}, n = 9))
	check(r[8] == 0x5a && iop.ds2.mode == iop.DS2_DUALSHOCK2, "ds2 0x4f: 0x3ffff, DualShock 2 mode")
	r, _ = xfer({0}, pad_frame(0x42))
	check(r[1] == iop.DS2_CONFIG && r[3] == u8(b), "ds2 0x42: polls in config too")
	r, _ = xfer({0}, pad_frame(0x43, {0}, n = 9))
	check(r[1] == iop.DS2_CONFIG && r[3] == 0 && !iop.ds2.config, "ds2 0x43: leaving config answers 0")
	r, _ = xfer({0}, pad_frame(0x42, {1, 0x80}))
	check(r[1] == iop.DS2_DUALSHOCK2 && p.small == 1 && p.large == 0x80, "ds2 0x42: id 0x79, the motors as mapped")
	r, _ = xfer({0}, pad_frame(0x43, {1}, n = 9))
	r, _ = xfer({0}, pad_frame(0x4f, {0x3f, 0, 0}, n = 9))
	check(iop.ds2.mode == iop.DS2_ANALOG, "ds2 0x4f: 0x3f, analog mode")
	r, _ = xfer({0}, pad_frame(0x4f, {0, 0, 0}, n = 9))
	check(iop.ds2.mode == iop.DS2_DIGITAL, "ds2 0x4f: any other mask, digital")
	r, _ = xfer({0}, pad_frame(0x44, {0, 0}, n = 9))
	check(iop.ds2.mode == iop.DS2_DIGITAL && !iop.ds2.analog_locked && iop.ds2.analog_light == 0, "ds2 0x44: digital, unlocked")
	r, _ = xfer({0}, pad_frame(0x42, n = 5))
	check(len(r) == 5 && r[4] == u8(b >> 8), "ds2: a short frame gets its own bytes")
}

// sceSifSetCmdBuffer and sceSifAddCmdHandler fill the module's table and the
// system one; a cid past either table is refused, with nothing written.
// sceSifRemoveCmdHandler clears a handler, its harg kept.
test_sifcmd :: proc() {
	fresh()
	a: Asm
	sc := imports(&a, "sifcmd", 4, 8, 10, 11)
	out := at(&a)
	put(&a, 1, 1, 1, 1, 1, 1, 1)
	tab := at(&a)
	put(&a, 0, 0, 0, 0, 0x77777777)
	tab2 := at(&a)
	put(&a, 0, 0)
	add :: proc(a: ^Asm, stub: u32, cid_hi, cid_lo, h, harg: u32, out: u32) {
		put(a, 0x3c040000 | cid_hi, 0x34840000 | cid_lo) // lui a0, hi; ori a0, a0, lo
		li(a, A1, h)
		li(a, A2, harg)
		jal(a, stub)
		store_v0(a, out)
	}
	entry := at(&a)
	prologue(&a)
	jal(&a, sc)
	store_v0(&a, out)
	la(&a, A0, tab)
	li(&a, A1, 2)
	jal(&a, sc + 8)
	store_v0(&a, out + 4)
	add(&a, sc + 16, 0, 1, 0x1234, 0x99, out + 8)
	add(&a, sc + 16, 0, 2, 0x1111, 0x22, out + 12)
	add(&a, sc + 16, 0x8000, 5, 0x4444, 0x55, out + 16)
	add(&a, sc + 16, 0x8000, 32, 0x3333, 0x66, out + 20)
	add(&a, sc + 16, 0, 0, 0x5555, 0x56, out + 24)
	add(&a, sc + 16, 0x8000, 6, 0x6666, 0x67, out + 24)
	put(&a, 0x3c040000, 0x34840000) // lui a0, 0; ori a0, a0, 0
	jal(&a, sc + 24)
	put(&a, 0x3c048000, 0x34840006) // lui a0, 0x8000; ori a0, a0, 6
	jal(&a, sc + 24)
	la(&a, A0, tab2)
	li(&a, A1, 1)
	jal(&a, sc + 8)
	store_v0(&a, out + 24)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modc", &a, entry), "modc", nil)
	b := module_base(id)
	u := proc(b, o: u32) -> u32 {return iop.iop_u32(b + o)^}
	s := &iop.iop_sifcmd
	check(id > 0, "sifcmd: modc loads")
	check(u(b, out) == 0 && u(b, out + 4) == 0, "sifcmd: sceSifInitCmd returns, the first table replaces none")
	check(u(b, out + 8) == 0 && u(b, tab + 8) == 0x1234 && u(b, tab + 12) == 0x99, "sifcmd: a user handler lands in the module's table")
	check(u(b, out + 12) == 0xffffffff && u(b, tab + 16) == 0x77777777, "sifcmd: a cid past the table is refused, nothing written")
	check(u(b, out + 16) == 0 && s.sys[5].handler == 0x4444 && s.sys[5].harg == 0x55, "sifcmd: a system handler lands in the system table")
	check(u(b, out + 20) == 0xffffffff, "sifcmd: a system cid past 31 is refused")
	check(u(b, tab) == 0 && u(b, tab + 4) == 0x56 && s.sys[6] == {0, 0x67}, "sifcmd: a removed handler is cleared, its harg kept")
	check(u(b, out + 24) == b + tab && s.user_tab == b + tab2 && s.user_size == 1, "sifcmd: a second table returns the first")
	iop.iop_loader_init()
	check(s^ == {}, "sifcmd: the loader's reset clears the tables")
}

// sceSifGetOtherData copies EE RAM to IOP RAM in the call, through the EE's
// uncached alias and to the IOP's kseg0 one; a source or destination past
// RAM, or a source in the EE's registers, is a row and copies nothing. rd
// gets a packet of the RPC pool, its rpc_id, and the waiting thread, all ones
// under NOWAIT; the packet is given back at once.
test_other_data :: proc() {
	fresh()
	fnos := [?]u32{23}
	a: Asm
	sc := imports(&a, "sifcmd", ..fnos[:])
	dst := at(&a)
	put(&a, 0, 0, 0, 0, 0x77777777)
	rd := at(&a)
	put(&a, 0, 0, 0)
	stk := at(&a)
	put(&a, 0, 0, 0, 0, 0)
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("modg", &a, entry), "modg", nil)
	b := module_base(id)
	r3000.state.r[29] = b + stk
	u := proc(at: u32) -> u32 {return iop.iop_u32(at)^}
	EE_SRC :: 0x00100400
	for i in u32(0) ..< 5 {mem.wr32(EE_SRC + 4 * i, 0x11111111 * (i + 1))}
	rd_at := b + rd
	get :: proc(stubs, src, dest, size: u32) -> u32 {
		fnos := [?]u32{23}
		return lib_call(stubs, fnos[:], 23, r3000.state.r[29] - 12, src, dest, size)
	}
	check(rd_at == r3000.state.r[29] - 12, "GetOtherData: rd sits below the stack")
	check(id > 0 && get(b + sc, 0x20000000 | EE_SRC, 0x80000000 | (b + dst), 16) == 0, "GetOtherData: returns 0")
	pool := iop.iop_sifcmd.rpc_pool
	check(pool != 0 && u(rd_at) == pool && u(rd_at + 4) == iop.iop_sifcmd.rpc_id && u(rd_at + 8) == iop.iop_sched.cur, "GetOtherData: rd holds the packet, its rpc_id and the waiter")
	check(u(pool + iop.PK_REC_ID) & iop.PK_IN_USE == 0, "GetOtherData: the packet is given back")
	iop.iop_u32(b + stk + 16)^ = iop.RPC_NOWAIT
	check(get(b + sc, EE_SRC, b + dst, 16) == 0 && u(rd_at) == pool && u(rd_at + 8) == 0xffffffff, "GetOtherData: NOWAIT, no waiter")
	check(u(b + dst) == 0x11111111 && u(b + dst + 12) == 0x44444444 && u(b + dst + 16) == 0x77777777, "GetOtherData: 16 bytes copied, no more")
	iop.iop_u32(b + dst)^ = 0
	rows :: proc(src, size: u32) -> u64 {return core.compat.calls[core.Compat_Key{.Iop_Other_Data, src, size}].n}
	check(get(b + sc, mem.RAM_SIZE - 8, b + dst, 16) == 0 && rows(mem.RAM_SIZE - 8, 16) == 1, "GetOtherData: a source past EE RAM is a row")
	check(get(b + sc, 0x10003000, b + dst, 16) == 0 && rows(0x10003000, 16) == 1, "GetOtherData: a source in the EE's registers is a row")
	check(get(b + sc, EE_SRC, iop.IOP_RAM_SIZE - 8, 16) == 0 && rows(EE_SRC, 16) == 1, "GetOtherData: a destination past IOP RAM is a row")
	check(get(b + sc, EE_SRC, b + dst, 0xffffffff) == 0 && rows(EE_SRC, 0xffffffff) == 1, "GetOtherData: a size past both is a row")
	check(u(b + dst) == 0, "GetOtherData: nothing copied for any of them")
}

EE_LIST :: 0x00100000 // a SifSetDma list in EE RAM
EE_PKT :: 0x00100100 // the packet it sends
EE_BUF :: 0x00100200 // the EE's command buffer

// Sends the IOP a packet of command `cid`, as the EE's SifSetDma does.
send_cmd :: proc(cid: u32) {
	for w, i in ([4]u32{16, 0, cid, 0}) {mem.wr32(EE_PKT + 4 * u32(i), w)}
	for w, i in ([4]u32{EE_PKT, iop.IOP_CMDBUF, 16, 0}) {mem.wr32(EE_LIST + 4 * u32(i), w)}
	iop.sif_set_dma(EE_LIST, 1, 0)
}

test_cmd_deliver :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	a: Asm
	tb := imports(&a, "thbase", 4, 6, 33)
	ts := imports(&a, "thsemap", 4, 7, 8)
	sc := imports(&a, "sifcmd", 8, 10, 12)
	sem, th, dl := at(&a), at(&a) + 4, at(&a) + 8
	put(&a, 0, 0, 100)
	tab := at(&a)
	put(&a, 0, 0, 0, 0)
	pkt := at(&a)
	put(&a, 0, 0, 0, 0)
	sp := sema_param(&a, 0, 0)
	// Command 0's handler iSignalSemas harg, command 1's waits on it, which
	// a handler may not.
	h0 := at(&a)
	prologue(&a)
	put(&a, 0x00a02025) // or a0, a1, zero
	jal(&a, ts + 8)
	epilogue(&a)
	h1 := at(&a)
	prologue(&a)
	put(&a, 0x00a02025)
	jal(&a, ts + 16)
	epilogue(&a)
	// The thread: waits on sem, delays `dl`, sends command 0x10, again.
	w := at(&a)
	put(&a, 0x27bdffe8, 0xafa00010, 0xafa00014) // addiu sp, sp, -24; sw zero, 16(sp); sw zero, 20(sp)
	wl := at(&a)
	call_word(&a, ts + 16, sem)
	lw_at(&a, A0, dl)
	jal(&a, tb + 16)
	li(&a, A0, 0x10)
	la(&a, A1, pkt)
	li(&a, A2, 16)
	li(&a, 7, 0)
	jal(&a, sc + 16)
	put_rel(&a, 0x08000000 | wl >> 2, 4) // j wl
	put(&a, 0)
	tp := thread_param(&a, w, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, sp, sem)
	call_addr(&a, tb, tp, th)
	call_word(&a, tb + 8, th)
	la(&a, A0, tab)
	li(&a, A1, 2)
	jal(&a, sc)
	for c in ([2][2]u32{{0, h0}, {1, h1}}) {
		lw_at(&a, A2, sem)
		la(&a, A1, c[1])
		li(&a, A0, c[0])
		jal(&a, sc + 8)
	}
	li(&a, V0, 0)
	epilogue(&a)
	base := coroutines()
	id, r := iop.iop_load(build_mod("modk", &a, entry), "modk", nil)
	b := module_base(id)
	t := iop.th_find(iop.iop_u32(b + th)^)
	check(id > 0 && r == 0 && t != nil && t.status == .Wait, "deliver: the thread waits after the load")
	check(iop.iop_wake_ee == max(u64), "deliver: no wake while every thread waits")

	iop.sif.ee_buf = EE_BUF
	mem.dmac_stat &~= 1 << mem.DMA_SIF0
	cpu.state.cycles = 0
	VBLANK :: 1 << 40
	cpu.state.next_event = VBLANK
	send_cmd(0)
	t = iop.th_find(iop.iop_u32(b + th)^)
	check(t.status == .Delay && t.wake_at == r3000.state.cycles + 3686, "deliver: the signalled thread delays 100 us, 3686 cycles")
	check(iop.iop_wake_ee == t.wake_at * 8 && cpu.state.next_event == iop.iop_wake_ee, "deliver: the EE's next event is the wake, not the vblank")
	check(coroutines() == base + 2 && len(iop.sif.replies) == 0, "deliver: a handler coroutine, nothing sent yet")

	kernel.k.vblank_start, kernel.k.vblank_end = VBLANK, VBLANK
	sr := cpu.state.cop0[12]
	cpu.state.cop0[12] |= 0x10001
	cpu.state.cycles = iop.iop_wake_ee
	kernel.run_events()
	due := iop.sif_next_ee()
	check(len(iop.sif.replies) == 1 && due > cpu.state.cycles && due <= r3000.state.cycles * 8 && cpu.state.next_event == due, "tick: the thread's command waits for the IOP clock it was sent at")
	cpu.state.cycles = due
	kernel.run_events()
	cpu.state.cop0[12] = sr
	t = iop.th_find(iop.iop_u32(b + th)^)
	check(mem.rd32(EE_BUF) == 16 && mem.rd32(EE_BUF + 8) == 0x10 && len(iop.sif.replies) == 0, "tick: then the thread's command is in EE RAM")
	check(t.status == .Wait && iop.iop_wake_ee == max(u64) && cpu.state.next_event == VBLANK, "tick: the thread waits again, no wake")
	mem.dmac_stat &~= 1 << mem.DMA_SIF0

	iop.iop_u32(b + dl)^ = 0xffffffff
	send_cmd(0)
	t = iop.th_find(iop.iop_u32(b + th)^)
	check(t.status == .Delay && t.wake_at == r3000.state.cycles + 158_329_674_362, "deliver: a delay of 2^32-1 us, in u64 cycles")
	check(coroutines() == base + 2, "deliver: the handler coroutine serves again")

	key := core.Compat_Key{.Iop_Intr, 1, 0}
	send_cmd(1)
	check(core.compat.calls[key].n == 0 && coroutines() == base + 2, "deliver: WaitSema in a handler is refused, the handler returns, no row")
	check(!iop.iop_sched.intr && r3000.next_event == iop.IOP_EVENT_OFF, "deliver: the IOP off after it")
	send_cmd(0)
	check(coroutines() == base + 2 && iop.iop_sched.semas[0].count == 1, "deliver: the next delivery runs on the same coroutine")

	fresh()
	check(coroutines() == base && iop.iop_wake_ee == max(u64), "deliver: the loader's reset kills it")
}

// A reply reaches the EE no earlier than the IOP clock it was sent at.
// A pumped reply's packet is reused by the next reply of its length only,
// zeroed: every byte of each reply is the new one's, w[1] included, and a
// reply of another length gets a packet of its own length.
test_reply_pool :: proc() {
	fresh()
	drop_replies()
	for q in iop.sif.spare {delete(q)}
	clear(&iop.sif.spare)
	iop.sif.ee_buf = EE_BUF
	cpu.state.cycles = 1000
	r3000.state.cycles = 0
	// Pump the only reply into a buffer of 0xee bytes; true when every byte
	// is want's and the ones past it stay 0xee.
	pump_is :: proc(want: []u32) -> bool {
		buf := mem.ram_slice(EE_BUF, 64)
		for &b in buf {b = 0xee}
		mem.dmac_stat &~= 1 << mem.DMA_SIF0
		iop.sif_pump()
		if len(iop.sif.replies) != 0 {return false}
		for v, i in want {if mem.rd32(EE_BUF + u32(i) * 4) != v {return false}}
		for b in buf[4 * len(want):] {if b != 0xee {return false}}
		return true
	}

	iop.sif_reply(0x80000021, 7, {1, 2, 3})
	p := iop.sif.replies[0].p
	check(len(p) == 28, "reply pool: a new packet of its length")
	([^]u32)(raw_data(p))[1] = 0xdeadbeef // what the reuse must clear
	check(pump_is({28, 0xdeadbeef, 0x80000021, 7, 1, 2, 3}), "reply pool: first reply pumped whole")
	check(len(iop.sif.spare) == 1, "reply pool: its packet kept")

	iop.sif_reply(0x80000022, 8, {4, 5})
	q := iop.sif.replies[0].p
	check(len(q) == 24 && raw_data(q) != raw_data(p), "reply pool: a shorter reply gets its own packet")
	check(pump_is({24, 0, 0x80000022, 8, 4, 5}), "reply pool: shorter reply's bytes")

	iop.sif_reply(0x80000023, 9, {6, 7, 8})
	r := iop.sif.replies[0].p
	check(len(r) == 28 && raw_data(r) == raw_data(p), "reply pool: same length reuses the packet")
	check(pump_is({28, 0, 0x80000023, 9, 6, 7, 8}), "reply pool: reused packet zeroed, w[1] 0")

	for i in 0 ..< 2 * iop.SIF_SPARE_MAX {iop.sif_reply(0x80000024, u32(i), {u32(i)})}
	drop_replies()
	check(len(iop.sif.spare) == iop.SIF_SPARE_MAX, "reply pool: spares capped")
}

test_reply_due :: proc() {
	fresh()
	drop_replies()
	iop.sif.ee_buf = EE_BUF
	mem.dmac_stat &~= 1 << mem.DMA_SIF0
	kernel.k.vblank_start, kernel.k.vblank_end = 1 << 40, 1 << 40
	pkt: [4]u32 = {16, 0, 0x10, 0}
	send :: proc(pkt: ^[4]u32, cid: u32) {
		pkt[2] = cid
		iop.sif_send_raw(([^]u8)(pkt)[:16])
	}
	pumped :: proc(cid: u32) -> bool {
		ok := mem.dmac_stat & (1 << mem.DMA_SIF0) != 0 && mem.rd32(EE_BUF + 8) == cid
		mem.dmac_stat &~= 1 << mem.DMA_SIF0
		mem.wr32(EE_BUF + 8, 0)
		return ok
	}

	cpu.state.cycles = 1000
	r3000.state.cycles = 500
	cpu.state.next_event = max(u64)
	send(&pkt, 0x11)
	check(iop.sif_next_ee() == 4000 && cpu.state.next_event == 4000, "reply due: the IOP ahead, due at its clock, the EE's next event")
	cpu.state.cycles = 3999
	iop.sif_pump()
	check(len(iop.sif.replies) == 1 && !pumped(0x11), "reply due: not pumped before its due")
	kernel.update_next_event()
	check(cpu.state.next_event == 4000, "reply due: the next event stays the due")
	cpu.state.cycles = 4000
	iop.sif_pump()
	check(len(iop.sif.replies) == 0 && pumped(0x11) && iop.sif_next_ee() == max(u64), "reply due: pumped at its due")

	r3000.state.cycles = 600
	send(&pkt, 0x12)
	r3000.state.cycles = 700
	send(&pkt, 0x13)
	check(len(iop.sif.replies) == 2 && iop.sif.replies[0].due == 4800 && iop.sif.replies[1].due == 5600, "reply due: two replies keep their dues")
	cpu.state.cycles = 5600
	iop.sif_pump()
	check(pumped(0x12), "reply due: the first sent goes first")
	iop.sif_pump()
	check(pumped(0x13) && len(iop.sif.replies) == 0, "reply due: then the second")

	cpu.state.cycles = 10000
	r3000.state.cycles = 100
	send(&pkt, 0x14)
	check(iop.sif_next_ee() == 10000, "reply due: the IOP behind, due at once")
	iop.sif_pump()
	check(pumped(0x14), "reply due: pumped at once")

	// The FIFO tail: a reply sent while the IOP is behind waits for the
	// earlier one still in flight.
	cpu.state.cycles = 1000
	r3000.state.cycles = 500
	send(&pkt, 0x15)
	r3000.state.cycles = 50
	send(&pkt, 0x16)
	check(iop.sif.replies[0].due == 4000 && iop.sif.replies[1].due == 4000, "reply due: a later reply waits for the one in flight")
	drop_replies()

	// A reply the EE side builds is due at EE now, whatever the IOP clock:
	// r3000 idles up to a slice past it.
	cpu.state.next_event = max(u64)
	send_pkt(iop.SIF_CMD_INIT_CMD)
	check(len(iop.sif.replies) == 2 && iop.sif.replies[0].due == 1000 && iop.sif.replies[1].due == 1000 && cpu.state.next_event == 1000, "reply due: an EE-side reply is due at EE now, the IOP ahead")
	// And it goes ahead of an IOP reply due later, which retail had not sent
	// yet; the send costs the IOP thread SIF_SEND_CYCLES.
	drop_replies()
	r3000.state.cycles = 500
	send(&pkt, 0x17)
	check(r3000.state.cycles == 500 + iop.SIF_SEND_CYCLES, "reply due: a send costs the IOP thread")
	send_pkt(iop.SIF_CMD_INIT_CMD)
	check(len(iop.sif.replies) == 3 && iop.sif.replies[0].due == 1000 && iop.sif.replies[1].due == 1000 && iop.sif.replies[2].due == 4000 && reply_word(2, 2) == 0x17, "reply due: an EE-side reply goes ahead of an IOP one due later")

	// The SIF reset drops the queued replies.
	send_pkt(iop.SIF_CMD_RESET, 0, 0, 0) // an empty path at +24
	check(len(iop.sif.replies) == 0 && iop.sif_next_ee() == max(u64), "reply due: SIF reset drops the queue")
	iop.sif.ee_buf = EE_BUF

	// Held while due: update_next_event leaves it out; what frees it wakes the EE.
	cpu.state.cycles = 4000
	r3000.state.cycles = 0
	send(&pkt, 0x18)
	mem.dmac_stat |= 1 << mem.DMA_SIF0
	kernel.update_next_event()
	check(cpu.state.next_event == 1 << 40, "reply due: a due reply held by SIF0 busy is no next event")
	mem.dmac_stat &~= 1 << mem.DMA_SIF0
	iop.sif_wake()
	check(cpu.state.next_event == 4000, "reply due: clearing SIF0's D_STAT bit wakes the EE")
	iop.sif_pump()
	check(pumped(0x18), "reply due: then it is pumped")
	send(&pkt, 0x19)
	iop.sif.ee_buf = 0
	kernel.update_next_event()
	check(cpu.state.next_event == 1 << 40, "reply due: a due reply with no receive buffer is no next event")
	send_pkt(iop.SIF_CMD_CHANGE_SADDR, EE_BUF)
	check(iop.sif.ee_buf == EE_BUF && cpu.state.next_event == 4000, "reply due: CHANGE_SADDR wakes the EE")
	iop.sif_pump()
	check(pumped(0x19), "reply due: then it is pumped")

	// Due under DI: not delivered, no next event; EI delivers it at once.
	sr := cpu.state.cop0[12]
	cpu.state.cop0[12] = (sr | 1) &~ 0x10000
	send(&pkt, 0x1a)
	kernel.run_events()
	check(len(iop.sif.replies) == 1 && cpu.state.next_event == 1 << 40, "reply due: held under DI, no next event")
	kernel.ei()
	check(cpu.state.next_event == 4000, "reply due: EI sets the next event to now")
	kernel.run_events()
	cpu.state.cop0[12] = sr
	check(pumped(0x1a) && len(iop.sif.replies) == 0, "reply due: then it is pumped")

	// A disc read's RPC_END is held for the drive's read time, apart from
	// the FIFO: a reply sent after it is not kept behind it.
	cpu.state.cycles = 1000
	r3000.state.cycles = 0
	cpu.state.next_event = max(u64)
	iop.sif_reply(0x21, 0, nil, hold = 5000)
	check(len(iop.sif.replies) == 0 && len(iop.sif.held) == 1 && iop.sif_next_ee() == 6000 && cpu.state.next_event == 6000, "reply held: out of the FIFO, due after its hold, the EE's next event")
	cpu.state.cycles = 5999
	iop.sif_pump()
	kernel.update_next_event()
	check(!pumped(0x21) && len(iop.sif.held) == 1 && cpu.state.next_event == 6000, "reply held: not pumped before its due")
	send(&pkt, 0x22)
	iop.sif_pump()
	check(pumped(0x22) && len(iop.sif.held) == 1, "reply held: a reply sent after it goes first")
	cpu.state.cycles = 6000
	iop.sif_pump()
	check(pumped(0x21) && len(iop.sif.held) == 0 && len(iop.sif.replies) == 0, "reply held: pumped at its due")
	// One drive: the second read starts when the first ends.
	cpu.state.cycles = 7000
	iop.sif_reply(0x23, 0, nil, hold = 5000)
	iop.sif_reply(0x24, 0, nil, hold = 300)
	check(len(iop.sif.held) == 2 && iop.sif.held[0].due == 12000 && iop.sif.held[1].due == 12300, "reply held: two reads are serial")
	// A server's answer waits for its own held read, not another's.
	iop.sif_reply(0x25, 0, nil, held_due = 12000)
	cid :: proc(i: int) -> u32 {return ([^]u32)(raw_data(iop.sif.held[i].p))[2]}
	check(len(iop.sif.held) == 3 && cid(1) == 0x25 && iop.sif.held[1].due == 12000 && cid(2) == 0x24 && iop.sif.held[2].due == 12300, "reply held: a server's answer is due with its read, ahead of a later read")
	cpu.state.cycles = 13000
	iop.sif_reply(0x26, 0, nil, held_due = 12000)
	check(len(iop.sif.held) == 4 && cid(3) == 0x26 && iop.sif.held[3].due == 13000, "reply held: a server's answer after its read's due is due now")
	drop_replies()
	check(len(iop.sif.held) == 0 && iop.sif_next_ee() == max(u64), "reply held: dropped with the queue")
	fresh()
}

// Sends the IOP a packet of command `cid` with payload `args`.
send_pkt :: proc(cid: u32, args: ..u32) {
	n := 16 + 4 * u32(len(args))
	for w, i in ([4]u32{n, 0, cid, 0}) {mem.wr32(EE_PKT + 4 * u32(i), w)}
	for w, i in args {mem.wr32(EE_PKT + 16 + 4 * u32(i), w)}
	for w, i in ([4]u32{EE_PKT, iop.IOP_CMDBUF, n, 0}) {mem.wr32(EE_LIST + 4 * u32(i), w)}
	iop.sif_set_dma(EE_LIST, 1, 0)
}

// Word w of the IOP's queued packet i.
reply_word :: proc(i, w: int) -> u32 {return ([^]u32)(raw_data(iop.sif.replies[i].p))[w]}

drop_replies :: proc() {iop.sif_drop_replies()}

// Whether the IOP's queued packets are, in order, the RPC_ENDs of the calls
// with rec_id `recs`, made to descriptor sd.
call_ends :: proc(sd: u32, recs: ..u32) -> bool {
	if len(iop.sif.replies) != len(recs) {return false}
	for rec, i in recs {
		if reply_word(i, 2) != iop.SIF_CMD_RPC_END || reply_word(i, 4) != rec {return false}
		if reply_word(i, 8) != iop.SIF_CMD_RPC_CALL || reply_word(i, 9) != sd {return false}
	}
	return true
}

A3 :: 7
T1 :: 9
T2 :: 10

li32 :: proc(a: ^Asm, rt, v: u32) {put(a, 0x3c000000 | rt << 16 | v >> 16, 0x34000000 | rt << 21 | rt << 16 | v & 0xffff)}

// bne rs, rt to a label not yet placed; its word index, for branch_to.
bne :: proc(a: ^Asm, rs, rt: u32) -> int {
	put(a, 0x14000000 | rs << 21 | rt << 16, 0)
	return len(a.w) - 2
}
branch_to :: proc(a: ^Asm, i: int) {a.w[i] |= (at(a) - 4 * u32(i) - 4) / 4 & 0xffff}

// A thread entry that serves server `sid` (sd, func, buf, qd its four
// words, IOP addresses or offsets after `rel`) on queue qd: InitRpc,
// SetRpcQueue, RegisterRpc, RpcLoop. Stubs: GetThreadId, sifcmd 14, 17, 19
// and 22 at sc, sc + 8, ...
rpc_thread :: proc(a: ^Asm, gtid, sc, sid: u32, w: [4]u32, abs: bool) -> u32 {
	addr :: proc(a: ^Asm, rt, v: u32, abs: bool) {if abs {li32(a, rt, v)} else {la(a, rt, v)}}
	sd, fn, buf, qd := w[0], w[1], w[2], w[3]
	e := at(a)
	put(a, 0x27bdffe0, 0xafbf001c) // addiu sp, sp, -32; sw ra, 28(sp)
	li(a, A0, 0)
	jal(a, sc)
	jal(a, gtid)
	addr(a, A0, qd, abs)
	put(a, 0x00402825) // or a1, v0, zero
	jal(a, sc + 16)
	addr(a, A0, sd, abs)
	li(a, A1, sid)
	addr(a, A2, fn, abs)
	addr(a, A3, buf, abs)
	addr(a, T0, qd, abs)
	put(a, 0xafa00010, 0xafa00014, 0xafa80018) // sw zero, 16(sp); sw zero, 20(sp); sw t0, 24(sp)
	jal(a, sc + 8)
	addr(a, A0, qd, abs)
	jal(a, sc + 24)
	put(a, 0x8fbf001c, JR_RA, 0x27bd0020) // lw ra, 28(sp); jr ra; addiu sp, sp, 32
	return e
}

snap5: core.Snapshot
snap5_loaded: bool // not emulated state

RPC_SID :: 0x4321
RPC_SID2 :: 0x4322 // registered by a load that fails

// A module that runs its own loop, as FFX's IOPSOUND does: GetNextRequest
// takes the queued call, ExecRequest runs func and sends the reply, and the
// thread sleeps when GetNextRequest gives 0, until the next call wakes it.
// Conditions: each call reaches func with fno and size, and ends in RPC_END;
// GetNextRequest fills the server data's fno.
test_rpc_own_loop :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	drop_replies()
	defer drop_replies()
	cpu.state.cycles = 0
	cpu.state.next_event = 1 << 40
	a: Asm
	tb := imports(&a, "thbase", 4, 6, 20, 24)
	sc := imports(&a, "sifcmd", 14, 17, 19, 20, 21)
	logp := log_words(&a, 8)
	th := at(&a)
	put(&a, 0)
	sd := at(&a)
	for _ in 0 ..< 18 {put(&a, 0)}
	qd := at(&a)
	for _ in 0 ..< 8 {put(&a, 0)}
	buf := at(&a)
	for _ in 0 ..< 16 {put(&a, 0)}
	fn := at(&a) // logs fno and size, returns buf
	la(&a, T0, logp)
	put(&a, 0x8d090000, 0, 0xad240000, 0xad260004, 0x25290008, 0xad090000) // lw t1, 0(t0); nop; sw a0, 0(t1); sw a2, 4(t1); addiu t1, t1, 8; sw t1, 0(t0)
	put(&a, JR_RA, 0x00a01025) // jr ra; or v0, a1, zero
	er := at(&a)
	li(&a, A0, 0)
	jal(&a, sc)
	jal(&a, tb + 16)
	la(&a, A0, qd)
	put(&a, 0x00402825) // or a1, v0, zero
	jal(&a, sc + 16)
	la(&a, A0, sd)
	li(&a, A1, RPC_SID)
	la(&a, A2, fn)
	la(&a, A3, buf)
	la(&a, T0, qd)
	put(&a, 0x27bdffe0, 0xafa00010, 0xafa00014, 0xafa80018) // addiu sp, sp, -32; sw zero, 16(sp); sw zero, 20(sp); sw t0, 24(sp)
	jal(&a, sc + 8)
	top := at(&a)
	la(&a, A0, qd)
	jal(&a, sc + 24)
	got := bne(&a, V0, 0)
	jal(&a, tb + 24)
	put(&a, 0x10000000 | (top - at(&a) - 4) / 4 & 0xffff, 0) // b top
	branch_to(&a, got)
	put(&a, 0x00402025) // or a0, v0, zero
	jal(&a, sc + 32)
	put(&a, 0x10000000 | (top - at(&a) - 4) / 4 & 0xffff, 0) // b top
	tp := thread_param(&a, er, 10)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, tp, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)

	id, _ := iop.iop_load(build_mod("modl", &a, entry), "modl", nil)
	b := module_base(id)
	s := &iop.iop_rpc
	check(id > 0 && s.n_servers == 1 && s.servers[0] == {RPC_SID, b + sd, b + qd} && s.n_queues == 1 && !s.queues[0].busy, "rpc own loop: L registers its server and sleeps")
	send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, RPC_SID)
	hsd := reply_word(0, 9)
	check(len(iop.sif.replies) == 1 && hsd != 0, "rpc own loop: the bind gets the HLE's descriptor")
	drop_replies()
	EE_RECV :: 0x00100400
	iop.iop_u32(hsd + 0x100)^ = 0x12345678
	send_pkt(iop.SIF_CMD_RPC_CALL, 10, 0, 0, 0, 1, 8, EE_RECV, 4, 0, hsd)
	check(log_equal(b, logp, {1, 8}) && iop.iop_u32(b + sd + 0x24)^ == 1, "rpc own loop: ExecRequest runs func with the request GetNextRequest took")
	check(mem.rd32(EE_RECV) == 0x12345678 && call_ends(hsd, 10) && !s.queues[0].busy, "rpc own loop: the reply, RPC_END, and L sleeps again")
	drop_replies()
	send_pkt(iop.SIF_CMD_RPC_CALL, 11, 0, 0, 0, 5, 4, EE_RECV, 4, 0, hsd)
	check(log_equal(b, logp, {1, 8, 5, 4}) && iop.iop_u32(b + sd + 0x24)^ == 5 && call_ends(hsd, 11), "rpc own loop: the next call wakes L")
}

// With PS_IRX=1 a bind to a sid the HLE serves gets its descriptor, module
// or not, and no row; a sid nobody serves gets server 0 and one row, however
// often the EE binds again, and the table past SIF_BIND_SIDS sids counts by
// rows alone. Without PS_IRX an unknown sid gets a descriptor and a row.
test_rpc_bind :: proc() {
	drop_replies()
	defer drop_replies()
	iop.sif_bind_retries = {}
	HLE_SID :: 0x80000003 // the HLE's IOP heap server
	UNK :: 0x5a5a0000
	iop.iop_irx = true
	send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, HLE_SID)
	sd := reply_word(0, 9)
	check(sd != 0 && iop.iop_u32(sd)^ == HLE_SID && core.compat.calls[{.Sif_Bind, HLE_SID, 0}].n == 0, "bind: a sid the HLE serves gets its descriptor with PS_IRX=1, no row")
	check(iop.sif_bind_retries.used == 0, "bind: and is not counted as a retry")
	drop_replies()
	for i in u32(0) ..< 5 {send_pkt(iop.SIF_CMD_RPC_BIND, 2 + i, 0, 0, 0, UNK)}
	zero := true
	for i in 0 ..< 5 {zero &&= reply_word(i, 9) == 0}
	t := &iop.sif_bind_retries
	check(zero && core.compat.calls[{.Sif_Bind, UNK, 0}].n == 1 && t.n[0] == 4 && UNK not_in iop.sif.bound, "bind: an unserved sid gets server 0 five times, one row, four retries")
	drop_replies()
	for i in u32(1) ..= iop.SIF_BIND_SIDS {send_pkt(iop.SIF_CMD_RPC_BIND, 10, 0, 0, 0, UNK + i)}
	last := u32(UNK + iop.SIF_BIND_SIDS)
	send_pkt(iop.SIF_CMD_RPC_BIND, 11, 0, 0, 0, last)
	check(t.used == iop.SIF_BIND_SIDS && core.compat.calls[{.Sif_Bind, last, 0}].n == 2, "bind: a sid past the table counts by its row")
	drop_replies()

	// A call with server 0, as a client that did not bind again sends it,
	// or a server word past the descriptors handed out: a row, nothing run,
	// no RPC_END, IOP memory untouched.
	low := iop.iop_u32(0x100)^
	far := iop.IOP_SERVERS + 0x10000 * u32(len(iop.sif.bound))
	send_pkt(iop.SIF_CMD_RPC_CALL, 13, 0, 0, 0, 7, 8, 0x00100400, 8, 0, 0)
	send_pkt(iop.SIF_CMD_RPC_CALL, 14, 0, 0, 0, 7, 8, 0x00100400, 8, 0, 0)
	send_pkt(iop.SIF_CMD_RPC_CALL, 15, 0, 0, 0, 7, 8, 0x00100400, 8, 0, far)
	send_pkt(iop.SIF_CMD_RPC_CALL, 16, 0, 0, 0, 7, 8, 0x00100400, 8, 0, sd + 4)
	check(len(iop.sif.replies) == 0 && core.compat.calls[{.Sif_Rpc, 0, 7}].n == 2 && core.compat.calls[{.Sif_Rpc, far, 7}].n == 1 && core.compat.calls[{.Sif_Rpc, sd + 4, 7}].n == 1, "bind: a call to no descriptor is a row and gets no RPC_END")
	check(iop.iop_u32(0x100)^ == low, "bind: and touches no IOP memory")
	iop.iop_irx = false
	send_pkt(iop.SIF_CMD_RPC_BIND, 12, 0, 0, 0, UNK)
	sd = reply_word(0, 9)
	check(sd != 0 && iop.iop_u32(sd)^ == UNK && core.compat.calls[{.Sif_Bind, UNK, 0}].n == 2, "bind: without PS_IRX an unknown sid gets a descriptor and a row")
	delete_key(&iop.sif.bound, UNK)
	delete_key(&iop.sif.bound, HLE_SID)
	iop.sif_bind_retries = {}
}

// Conditions: a bind made before the module registers answers server 0, one
// made after reaches its server;
// the EE's request and reply are bounded by the server's buffer and EE
// RAM; calls are served first come first, one queued while the function
// waits is kept, and both survive a snapshot; a request whose RPC_END never
// comes leaves a row; a queue whose thread a failed load's undo killed is
// dropped, a bind to its server answered server 0; of two servers for one id,
// the first registered takes the calls, and dropping it leaves the other.
test_rpc :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	drop_replies()
	defer drop_replies()
	iop.sif_bind_retries = {}
	cpu.state.cycles = 0
	cpu.state.next_event = 1 << 40
	// "modr": thread R serves RPC_SID with func, which logs fno and size;
	// fno 2 waits on sem, fno 3 calls what sifcmd lacks; it returns buf,
	// or 0 for fno 0.
	a: Asm
	tb := imports(&a, "thbase", 4, 6, 20)
	ts := imports(&a, "thsemap", 4, 6, 8)
	sc := imports(&a, "sifcmd", 14, 17, 19, 22, 9)
	logp := log_words(&a, 24)
	sem, th := at(&a), at(&a) + 4
	put(&a, 0, 0)
	sd := at(&a)
	for _ in 0 ..< 18 {put(&a, 0)}
	qd := at(&a)
	for _ in 0 ..< 8 {put(&a, 0)}
	buf := at(&a)
	for _ in 0 ..< 16 {put(&a, 0)}
	sd2 := at(&a)
	for _ in 0 ..< 18 {put(&a, 0)}
	qd2 := at(&a)
	for _ in 0 ..< 8 {put(&a, 0)}
	buf2 := at(&a)
	for _ in 0 ..< 16 {put(&a, 0)}
	sd3 := at(&a)
	for _ in 0 ..< 18 {put(&a, 0)}
	qd3 := at(&a)
	for _ in 0 ..< 8 {put(&a, 0)}
	semp := sema_param(&a, 0, 0)
	fn := at(&a)
	put(&a, 0x27bdfff0, 0xafbf0000, 0xafa50004, 0xafa40008) // addiu sp, sp, -16; sw ra, 0(sp); sw a1, 4(sp); sw a0, 8(sp)
	la(&a, T0, logp)
	put(&a, 0x8d090000, 0, 0xad240000, 0xad260004, 0x25290008, 0xad090000) // lw t1, 0(t0); nop; sw a0, 0(t1); sw a2, 4(t1); addiu t1, t1, 8; sw t1, 0(t0)
	li(&a, T2, 2)
	l1 := bne(&a, A0, T2)
	lw_at(&a, A0, sem)
	jal(&a, ts + 16)
	branch_to(&a, l1)
	put(&a, 0x8fa40008, 0) // lw a0, 8(sp); nop
	li(&a, T2, 3)
	l2 := bne(&a, A0, T2)
	jal(&a, sc + 32)
	branch_to(&a, l2)
	put(&a, 0x8fa20004, 0x8fa40008, 0) // lw v0, 4(sp); lw a0, 8(sp); nop
	l3 := bne(&a, A0, 0)
	li(&a, V0, 0)
	branch_to(&a, l3)
	epilogue(&a)
	er := rpc_thread(&a, tb + 16, sc, RPC_SID, {sd, fn, buf, qd}, false)
	tp := thread_param(&a, er, 10)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, semp, sem)
	call_addr(&a, tb, tp, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)

	// The bind comes first: server 0, as retail answers a sid nobody
	// registered; the EE's bind again is only counted.
	send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, RPC_SID)
	check(len(iop.sif.replies) == 1 && reply_word(0, 8) == iop.SIF_CMD_RPC_BIND && reply_word(0, 9) == 0 && reply_word(0, 10) == 0, "rpc: a bind before the module answers server 0")
	drop_replies()
	send_pkt(iop.SIF_CMD_RPC_BIND, 2, 0, 0, 0, RPC_SID)
	t := &iop.sif_bind_retries
	check(len(iop.sif.replies) == 1 && reply_word(0, 9) == 0 && RPC_SID not_in iop.sif.bound, "rpc: a bind again before the module answers server 0, nothing bound")
	check(t.used == 1 && t.sid[0] == RPC_SID && t.n[0] == 1 && core.compat.calls[{.Sif_Bind, RPC_SID, 0}].n == 1, "rpc: the bind again is counted, one row for the sid")
	drop_replies()
	id, r := iop.iop_load(build_mod("modr", &a, entry), "modr", nil)
	b := module_base(id)
	s := &iop.iop_rpc
	check(id > 0 && r == 0 && s.n_servers == 1 && s.servers[0] == {RPC_SID, b + sd, b + qd}, "rpc: R registers its server")
	check(iop.iop_u32(b + sd)^ == RPC_SID && iop.iop_u32(b + sd + 4)^ == b + fn && iop.iop_u32(b + sd + 8)^ == b + buf && iop.iop_u32(b + sd + 0x40)^ == b + qd, "rpc: RegisterRpc fills the descriptor")
	check(iop.iop_u32(b + qd)^ == iop.iop_u32(b + th)^ && s.n_queues == 1 && !s.queues[0].busy, "rpc: SetRpcQueue names R, which sleeps")
	send_pkt(iop.SIF_CMD_RPC_BIND, 3, 0, 0, 0, RPC_SID)
	check(core.compat.calls[{.Sif_Bind, RPC_SID, 0}].n == 1, "rpc: a bind to a sid a module serves leaves no row")
	hsd := reply_word(0, 9)
	check(len(iop.sif.replies) == 1 && hsd != 0 && iop.iop_u32(hsd)^ == RPC_SID && t.n[0] == 1, "rpc: once the module registers, the bind gets the HLE's descriptor")
	drop_replies()

	// A call reaches func with the request copied in; the reply is the
	// rsize bytes func returned, then RPC_END.
	EE_RECV :: 0x00100400
	call :: proc(rec, fno, size, recv, rsize, sd: u32) {
		send_pkt(iop.SIF_CMD_RPC_CALL, rec, 0, 0, 0, fno, size, recv, rsize, 0, sd)
	}
	iop.iop_u32(hsd + 0x100)^, iop.iop_u32(hsd + 0x104)^ = 0x11111111, 0x22222222
	call(10, 1, 8, EE_RECV, 8, hsd)
	check(log_equal(b, logp, {1, 8}) && s.calls == 1, "rpc: the call reaches func with fno and size")
	check(mem.rd32(EE_RECV) == 0x11111111 && mem.rd32(EE_RECV + 4) == 0x22222222, "rpc: the request in buf, the reply from what func returned")
	check(call_ends(hsd, 10), "rpc: then RPC_END")
	drop_replies()

	mem.wr32(EE_RECV, 0xaaaaaaaa)
	call(11, 0, 8, EE_RECV, 8, hsd)
	check(log_equal(b, logp, {1, 8, 0, 8}) && mem.rd32(EE_RECV) == 0xaaaaaaaa && call_ends(hsd, 11), "rpc: func returning 0 copies nothing, RPC_END all the same")
	drop_replies()

	// Out of bounds: the request past the module's block, the reply past EE
	// RAM; a row each, and RPC_END.
	row := core.Compat_Key{.Iop_Rpc, RPC_SID, 1}
	call(12, 1, 0x8000, EE_RECV, 8, hsd)
	check(log_equal(b, logp, {1, 8, 0, 8, 1, 0}) && core.compat.calls[row].n == 1 && call_ends(hsd, 12), "rpc: a request past the buffer's block is cut to 0 bytes, a row")
	drop_replies()
	call(13, 1, 8, mem.RAM_SIZE - 4, 8, hsd)
	check(core.compat.calls[row].n == 2 && call_ends(hsd, 13), "rpc: a reply past EE RAM is not copied, a row")
	drop_replies()

	// Calls made one after another, each after the last one's RPC_END, as
	// an EE client that waits makes them: the server never holds one when the
	// next comes.
	busy :: proc(fno: u32) -> u64 {return core.compat.calls[core.Compat_Key{.Iop_Rpc_Busy, RPC_SID, fno}].n}
	check(busy(0) == 0 && busy(1) == 0, "rpc: calls one after another are no busy row")

	// fno 2 waits in func; a call made meanwhile is queued behind it, with a
	// busy row: retail's descriptor holds one request, and the EE's bytes
	// land in the buffer fno 2 may still read.
	call(20, 2, 4, 0, 0, hsd)
	check(busy(2) == 0, "rpc: a call to an idle server is no busy row")
	call(21, 1, 4, 0, 0, hsd)
	want := []u32{1, 8, 0, 8, 1, 0, 1, 8, 2, 4}
	check(log_equal(b, logp, want) && len(iop.sif.replies) == 0 && s.n_reqs == 1 && s.queues[0].busy, "rpc: a call while func waits is queued, no RPC_END yet")
	check(busy(1) == 1, "rpc: a call while func waits is a busy row")
	core.snap_op, core.snap_target = .Save, &snap5
	core.snap_yield()
	if !snap5_loaded {
		ids, _ := iop.iop_load(mod_s(), "mods", nil)
		check(ids > 0 && log_equal(b, logp, {1, 8, 0, 8, 1, 0, 1, 8, 2, 4, 1, 4}) && call_ends(hsd, 20, 21), "rpc: the signal ends fno 2, then the queued call runs, in order")
		drop_replies()
		snap5_loaded = true
		core.snap_op, core.snap_target = .Load, &snap5
		core.snap_yield()
	}
	drop_replies()
	check(log_equal(b, logp, want) && s.n_reqs == 1 && s.queues[0].busy && s.queues[0].cur.rec_id == 20, "rpc: the snapshot keeps the request in func and the one queued")
	ids, _ := iop.iop_load(mod_s(), "mods", nil)
	check(ids > 0 && log_equal(b, logp, {1, 8, 0, 8, 1, 0, 1, 8, 2, 4, 1, 4}) && call_ends(hsd, 20, 21) && s.n_reqs == 0, "rpc: after the load both end as before")
	drop_replies()

	// A full queue: the call is lost with a row, no busy row, func not run.
	for &v in s.reqs {v = {sid = 0x7e570000, sd = 1, qd = 1}}
	s.n_reqs = iop.IOP_RPC_REQS
	call(22, 5, 4, 0, 0, hsd)
	check(core.compat.calls[{.Iop_Rpc, RPC_SID, 5}].n == 1 && busy(5) == 0 && len(iop.sif.replies) == 0 && s.n_reqs == iop.IOP_RPC_REQS, "rpc: a call past a full queue gets no RPC_END, a row")
	check(log_equal(b, logp, {1, 8, 0, 8, 1, 0, 1, 8, 2, 4, 1, 4}), "rpc: func does not run it")
	s.n_reqs = 0

	// A failed load whose threads registered RPC_SID2, and RPC_SID again,
	// their descriptors and queues in modr's resident memory: the undo kills
	// the threads, their queues and servers go, and a bind to RPC_SID2 gets
	// server 0; RPC_SID is still R's.
	q: Asm
	qtb := imports(&q, "thbase", 4, 6, 20)
	qsc := imports(&q, "sifcmd", 14, 17, 19, 22)
	qsm := imports(&q, "sysmem", 99)
	qth := at(&q)
	put(&q, 0, 0)
	eq := rpc_thread(&q, qtb + 16, qsc, RPC_SID2, {b + sd2, b + fn, b + buf2, b + qd2}, true)
	qtp := thread_param(&q, eq, 4) // ahead of the start, which it preempts
	eq3 := rpc_thread(&q, qtb + 16, qsc, RPC_SID, {b + sd3, b + fn, b + buf2, b + qd3}, true)
	qtp3 := thread_param(&q, eq3, 4)
	qentry := at(&q)
	prologue(&q)
	call_addr(&q, qtb, qtp, qth)
	call_word(&q, qtb + 8, qth)
	call_addr(&q, qtb, qtp3, qth + 4)
	call_word(&q, qtb + 8, qth + 4)
	jal(&q, qsm)
	li(&q, V0, 0)
	epilogue(&q)
	idq, _ := iop.iop_load(build_mod("modq", &q, qentry), "modq", nil)
	check(idq <= 0 && iop.iop_u32(b + sd2)^ == RPC_SID2, "rpc: modq's thread registered RPC_SID2 before its load failed")
	check(iop.iop_u32(b + sd3)^ == RPC_SID, "rpc: modq's other thread registered RPC_SID again")
	check(s.n_servers == 1 && s.n_queues == 1 && s.servers[0] == {RPC_SID, b + sd, b + qd}, "rpc: the undo drops the queues of the killed threads and their servers, R's stays")
	call(31, 1, 4, 0, 0, hsd)
	want = []u32{1, 8, 0, 8, 1, 0, 1, 8, 2, 4, 1, 4, 1, 4}
	check(log_equal(b, logp, want) && call_ends(hsd, 31), "rpc: a call to RPC_SID still reaches R's func")
	drop_replies()
	drop_replies()
	send_pkt(iop.SIF_CMD_RPC_BIND, 2, 0, 0, 0, RPC_SID2)
	check(reply_word(0, 9) == 0 && core.compat.calls[{.Sif_Bind, RPC_SID2, 0}].n == 1, "rpc: a bind to the dropped server answers server 0, a row")
	drop_replies()

	// "modp" loads and registers RPC_SID again, with a func that logs
	// nothing and returns 0: the first server, R's, still takes the calls.
	p: Asm
	ptb := imports(&p, "thbase", 4, 6, 20)
	psc := imports(&p, "sifcmd", 14, 17, 19, 22)
	pth := at(&p)
	put(&p, 0)
	psd := at(&p)
	for _ in 0 ..< 18 {put(&p, 0)}
	pqd := at(&p)
	for _ in 0 ..< 8 {put(&p, 0)}
	pfn := at(&p)
	put(&p, JR_RA, 0x24020000) // jr ra; li v0, 0
	ep := rpc_thread(&p, ptb + 16, psc, RPC_SID, {psd, pfn, psd, pqd}, false)
	ptp := thread_param(&p, ep, 4)
	pentry := at(&p)
	prologue(&p)
	call_addr(&p, ptb, ptp, pth)
	call_word(&p, ptb + 8, pth)
	li(&p, V0, 0)
	epilogue(&p)
	idp, _ := iop.iop_load(build_mod("modp", &p, pentry), "modp", nil)
	bp := module_base(idp)
	check(idp > 0 && s.n_servers == 2 && s.servers[1] == {RPC_SID, bp + psd, bp + pqd}, "rpc: modp registers RPC_SID a second time")
	call(32, 1, 4, 0, 0, hsd)
	want = []u32{1, 8, 0, 8, 1, 0, 1, 8, 2, 4, 1, 4, 1, 4, 1, 4}
	check(log_equal(b, logp, want) && call_ends(hsd, 32), "rpc: the first server registered takes the call")
	drop_replies()

	// fno 3 calls what sifcmd lacks: R is stopped, the call gets no RPC_END
	// and leaves a row; its server goes, and the next call is modp's.
	call(40, 3, 0, 0, 0, hsd)
	lost := core.Compat_Key{.Iop_Rpc, RPC_SID, 3}
	check(core.compat.calls[{.Iop_Call, core.compat_name("sifcmd"), 9}].n == 1 && core.compat.calls[lost].n == 1, "rpc: a call that stops R leaves an Iop_Call row and an Iop_Rpc one")
	check(len(iop.sif.replies) == 0 && s.n_servers == 1 && s.n_queues == 1 && s.servers[0].sd == bp + psd, "rpc: no RPC_END, R's server dropped, modp's left")
	call(41, 3, 0, 0, 0, hsd)
	want = []u32{1, 8, 0, 8, 1, 0, 1, 8, 2, 4, 1, 4, 1, 4, 1, 4, 3, 0} // R logged fno 3 before it stopped
	check(log_equal(b, logp, want) && core.compat.calls[{.Sif_Rpc, RPC_SID, 3}].n == 0 && call_ends(hsd, 41), "rpc: the next call is modp's, RPC_END and no row")
}

// sceSifRemoveRpc and sceSifRemoveRpcQueue return as retail's list walk: the
// one removed when it was first, else the one before it, 0 when it is not
// there; the servers left keep their order, so the first registered still
// takes the calls; requests queued for what goes are lost with rows, the one
// a queue's thread runs is not. A failed load's removals come back where
// they were, the requests stay lost; one with no room to come back is a row.
test_rpc_remove :: proc() {
	fresh()
	s := &iop.iop_rpc
	call :: proc(fno: u32, args: ..u32) -> u32 {
		r := &r3000.state.r
		for v, i in args {r[4 + i] = v}
		v, ok := iop.sifcmd_fn(fno)
		check(ok, fmt.tprintf("rpc remove: sifcmd fno %d served", fno))
		return v
	}
	sds :: proc(want: ..u32) -> bool {
		s := &iop.iop_rpc
		if s.n_servers != len(want) {return false}
		for v, i in s.servers[:s.n_servers] {
			if v.sd != want[i] {return false}
		}
		return true
	}
	qds :: proc(want: ..u32) -> bool {
		s := &iop.iop_rpc
		if s.n_queues != len(want) {return false}
		for v, i in s.queues[:s.n_queues] {
			if v.qd != want[i] {return false}
		}
		return true
	}
	Q1, Q2, Q3 :: 0x1f0000, 0x1f0100, 0x1f0200
	A, B, C, D :: 0x1f1000, 0x1f1100, 0x1f1200, 0x1f1300
	SID :: 0x5500
	reset :: proc() {
		s := &iop.iop_rpc
		s^ = {}
		s.servers[0] = {SID, A, Q1}
		s.servers[1] = {SID, B, Q1}
		s.servers[2] = {SID + 2, C, Q2}
		s.servers[3] = {SID, D, Q1}
		s.n_servers = 4
		s.queues[0] = {qd = Q1}
		s.queues[1] = {qd = Q2}
		s.queues[2] = {qd = Q3}
		s.n_queues = 3
	}

	reset()
	s.reqs[0] = {sid = SID, sd = B, qd = Q1, fno = 7}
	s.reqs[1] = {sid = SID, sd = A, qd = Q1, fno = 8}
	s.n_reqs = 2
	check(call(24, B, Q1) == A && sds(A, C, D), "rpc remove: a server after the first returns the one before it")
	check(core.compat.calls[{.Iop_Rpc, SID, 7}].n == 1 && s.n_reqs == 1 && s.reqs[0].sd == A, "rpc remove: its queued request is lost with a row, the other's kept")
	check(call(24, D, Q1) == A && sds(A, C), "rpc remove: one after a server on another queue returns the one before it on its own")
	check(call(24, C, Q1) == 0 && sds(A, C), "rpc remove: a server on another queue is not removed, 0")
	check(call(24, A, Q1) == A && sds(C) && s.n_reqs == 0, "rpc remove: the first returns itself")
	check(call(24, A, Q1) == 0 && sds(C), "rpc remove: one not there is 0, nothing done")
	check(core.compat.calls[{.Iop_Rpc, SID, 8}].n == 1, "rpc remove: the first's queued request is lost with a row")

	reset()
	check(call(24, B, Q1) == A && sds(A, C, D), "rpc remove: the first registered for the id is still first, the rest in order")

	reset()
	s.queues[1].busy, s.queues[1].cur = true, {sid = SID + 2, sd = C, qd = Q2, fno = 9}
	s.reqs[0] = {sid = SID + 2, sd = C, qd = Q2, fno = 10}
	s.n_reqs = 1
	check(call(25, Q2) == Q1 && qds(Q1, Q3) && sds(A, B, D), "rpc remove: a queue after the first returns the one before it, its server goes")
	check(core.compat.calls[{.Iop_Rpc, SID + 2, 10}].n == 1 && s.n_reqs == 0, "rpc remove: a request queued on it is lost with a row")
	check(core.compat.calls[{.Iop_Rpc, SID + 2, 9}].n == 0, "rpc remove: the one its thread runs is not lost")
	check(call(25, Q3) == Q1 && qds(Q1), "rpc remove: the last returns the one before it")
	check(call(25, Q1) == Q1 && s.n_queues == 0 && s.n_servers == 0, "rpc remove: the first returns itself, its servers go")
	check(call(25, Q1) == 0, "rpc remove: a queue not there is 0")

	// "modx" removes B and queue Q2, then its load fails: both come back,
	// where they were, with C; B's queued request stays lost.
	reset()
	for &q in s.queues[:s.n_queues] {
		q.thread = iop.iop_sched.next_thid
		append(&iop.iop_sched.threads, iop.Iop_Thread{id = q.thread})
		iop.iop_sched.next_thid += 1
	}
	s.reqs[0] = {sid = SID, sd = B, qd = Q1, fno = 11}
	s.n_reqs = 1
	x: Asm
	xsc := imports(&x, "sifcmd", 24, 25)
	xsm := imports(&x, "sysmem", 99)
	xentry := at(&x)
	prologue(&x)
	li32(&x, A0, B)
	li32(&x, A1, Q1)
	jal(&x, xsc)
	li32(&x, A0, Q2)
	jal(&x, xsc + 8)
	jal(&x, xsm)
	li(&x, V0, 0)
	epilogue(&x)
	saved := s^
	idx, _ := iop.iop_load(build_mod("modx", &x, xentry), "modx", nil)
	check(idx <= 0 && sds(A, B, C, D) && qds(Q1, Q2, Q3), "rpc remove: a failed load's removals come back where they were")
	check(s.servers == saved.servers && s.queues == saved.queues, "rpc remove: as they were")
	check(core.compat.calls[{.Iop_Rpc, SID, 11}].n == 1 && s.n_reqs == 0, "rpc remove: the request the removal lost stays lost, its row kept")

	// A load removed B and registered two servers in memory that stays, the
	// table full: B comes back where it was, the first new one after the
	// servers there before, the second has no room and is a row.
	reset()
	for &q, i in s.queues[:s.n_queues] {q.thread = saved.queues[i].thread}
	for i in 4 ..< 31 {s.servers[i] = {SID + 0x100 + u32(i), 0x1f2000 + 0x10 * u32(i), Q1}}
	s.n_servers = 31
	saved = s^
	call(24, B, Q1)
	s.servers[30] = {SID + 0x200, 0x1f4000, Q1}
	s.servers[31] = {SID + 0x201, 0x1f4100, Q1}
	s.n_servers = iop.IOP_RPC_SERVERS
	iop.rpc_undo(saved, nil)
	same := s.n_servers == iop.IOP_RPC_SERVERS
	for i in 0 ..< 31 {same &&= s.servers[i] == saved.servers[i]}
	check(same && s.servers[31].sid == SID + 0x200, "rpc remove: the server put back takes its place, the first new one follows")
	check(core.compat.calls[{.Iop_Rpc, SID + 0x201, max(u32)}].n == 1, "rpc remove: the one with no room is a row")

	// A load removed Q2 and set queue QN, with a server and a request queued
	// for it, the queues full: Q2 comes back, QN has no room and is a row, its
	// server goes with it, a row too, and its request is lost.
	QN :: 0x1f0f00
	reset()
	// Past every other address here: the queues are as many as the servers.
	for i in 3 ..< iop.IOP_RPC_QUEUES {s.queues[i] = {qd = 0x1f6000 + 0x100 * u32(i)}}
	s.n_queues = iop.IOP_RPC_QUEUES
	for &q in s.queues[:s.n_queues] {
		q.thread = iop.iop_sched.next_thid
		append(&iop.iop_sched.threads, iop.Iop_Thread{id = q.thread})
		iop.iop_sched.next_thid += 1
	}
	saved = s^
	call(25, Q2)
	s.queues[iop.IOP_RPC_QUEUES - 1] = {qd = QN, thread = saved.queues[0].thread}
	s.n_queues = iop.IOP_RPC_QUEUES
	s.servers[s.n_servers] = {SID + 0x300, 0x1f5000, QN}
	s.n_servers += 1
	s.reqs[0] = {sid = SID + 0x300, sd = 0x1f5000, qd = QN, fno = 12}
	s.n_reqs = 1
	iop.rpc_undo(saved, nil)
	check(s.queues == saved.queues && s.n_queues == iop.IOP_RPC_QUEUES && sds(A, B, C, D), "rpc remove: the queue put back takes its place, the new one and its server go")
	check(core.compat.calls[{.Iop_Rpc, QN, max(u32)}].n == 1, "rpc remove: the queue with no room is a row")
	check(core.compat.calls[{.Iop_Rpc, SID + 0x300, max(u32)}].n == 1, "rpc remove: its server is a row")
	check(core.compat.calls[{.Iop_Rpc, SID + 0x300, 12}].n == 1 && s.n_reqs == 0, "rpc remove: the request queued for it is lost with a row")
}

RPC_SID3 :: 0x4323

// A served function that removes its own queue: its call ends with RPC_END,
// and the next call to the id is the HLE's.
test_rpc_self_remove :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	drop_replies()
	defer drop_replies()
	cpu.state.cycles = 0
	cpu.state.next_event = 1 << 40
	// "modv": thread V serves RPC_SID3 with func, which removes V's queue
	// and returns 0.
	a: Asm
	tb := imports(&a, "thbase", 4, 6, 20)
	sc := imports(&a, "sifcmd", 14, 17, 19, 22, 25)
	th := at(&a)
	put(&a, 0)
	sd := at(&a)
	for _ in 0 ..< 18 {put(&a, 0)}
	qd := at(&a)
	for _ in 0 ..< 8 {put(&a, 0)}
	fn := at(&a)
	prologue(&a)
	la(&a, A0, qd)
	jal(&a, sc + 32)
	li(&a, V0, 0)
	epilogue(&a)
	ev := rpc_thread(&a, tb + 16, sc, RPC_SID3, {sd, fn, sd, qd}, false)
	tp := thread_param(&a, ev, 10)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, tp, th)
	call_word(&a, tb + 8, th)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modv", &a, entry), "modv", nil)
	b := module_base(id)
	s := &iop.iop_rpc
	check(id > 0 && s.n_servers == 1 && s.servers[0] == {RPC_SID3, b + sd, b + qd} && s.n_queues == 1, "rpc self remove: V registers its server")
	send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, RPC_SID3)
	hsd := reply_word(0, 9)
	drop_replies()

	send_pkt(iop.SIF_CMD_RPC_CALL, 2, 0, 0, 0, 1, 0, 0, 0, 0, hsd)
	check(call_ends(hsd, 2) && s.n_queues == 0 && s.n_servers == 0, "rpc self remove: the call ends with RPC_END, the queue and server gone")
	check(core.compat.calls[{.Iop_Rpc, RPC_SID3, 1}].n == 0, "rpc self remove: the call is not lost")
	drop_replies()
	send_pkt(iop.SIF_CMD_RPC_CALL, 3, 0, 0, 0, 4, 0, 0, 0, 0, hsd)
	check(core.compat.calls[{.Sif_Rpc, RPC_SID3, 4}].n == 1 && call_ends(hsd, 3), "rpc self remove: the next call is the HLE's, a row and RPC_END")
	drop_replies()
	// Bound while served, the server gone: a bind again answers server 0,
	// the sid keeping its descriptor for when a module serves it again.
	send_pkt(iop.SIF_CMD_RPC_BIND, 4, 0, 0, 0, RPC_SID3)
	check(len(iop.sif.replies) == 1 && reply_word(0, 9) == 0 && iop.sif.bound[RPC_SID3] == hsd, "rpc self remove: a bind after the server went answers server 0")
}

// A module's RPC client, the EE faked. Conditions: a blocking bind or call
// waits for its RPC_END, and no WakeupThread ends that; the send bytes are in
// the EE's buffer by the time its packet is; the reply bytes reach recv before
// RPC_END, so the waiter and the end function read them; two clients in flight
// end in either order, each with its own end function's argument; an end
// function that waits is stopped, with a row, and the waiter still wakes; a
// NOWAIT call with no end function asks no RPC_END and the EE's DMA frees its
// packet; the 33rd packet out returns -1; an unbound client or a pointer past
// RAM is refused with a row; a bind no server answers returns 0 with a row; a
// stray RPC_END and one for a client a failed load freed are rows; without
// PS_IRX RPC_END is left to sif_command's row, the client untouched;
// sceSifCheckStatRpc is 1 while a client's call is out and 0 once it ends.
test_rpc_client :: proc() {
	fresh()
	clear(&core.compat.calls)
	iop.iop_irx = true
	defer iop.iop_irx = false
	drop_replies()
	defer drop_replies()
	cpu.state.cycles = 0
	cpu.state.next_event = 1 << 40
	EE_SRV :: 0x00100800
	EE_DATA :: 0x00100c00
	SID :: 0x200

	a: Asm
	tb := imports(&a, "thbase", 4, 6, 24)
	sc := imports(&a, "sifcmd", 15, 16)
	ub := imports(&a, "usbd", 6)
	logp := log_words(&a, 32)
	cl := [5]u32{}
	for &c in cl {
		c = at(&a)
		for _ in 0 ..< 10 {put(&a, 0)}
	}
	send := at(&a)
	put(&a, 0x5a5a1234)
	recv := at(&a)
	put(&a, 0, 0, 0)
	stack := at(&a)
	for _ in 0 ..< 12 {put(&a, 0)}
	thid := at(&a)
	put(&a, 0)
	log_reg :: proc(a: ^Asm, logp, rs: u32) {
		la(a, T0, logp)
		put(a, 0x8d090000, 0, 0xad200000 | rs << 16, 0x25290004, 0xad090000) // lw t1, 0(t0); nop; sw rs, 0(t1); addiu t1, t1, 4; sw t1, 0(t0)
	}
	// Logs its argument, then the word of recv it was told to read.
	end := at(&a)
	prologue(&a)
	log_reg(&a, logp, A0)
	la(&a, T0, recv)
	put(&a, 0x00882021, 0x8c840000, 0) // addu a0, a0, t0; lw a0, 0(a0); nop
	log_reg(&a, logp, A0)
	epilogue(&a)
	// An end function that sleeps.
	bad := at(&a)
	prologue(&a)
	jal(&a, tb + 16)
	put(&a, 0)
	epilogue(&a)
	// An end function that logs nothing, for the pool's 32: the log holds 32 words.
	idle := at(&a)
	put(&a, JR_RA, 0)
	// An end function that reaches a gap.
	gap := at(&a)
	prologue(&a)
	jal(&a, ub)
	put(&a, 0)
	epilogue(&a)
	call :: proc(a: ^Asm, sc, client, fno, mode, send, recv, end, param: u32) {
		la(a, A0, client)
		li(a, A1, fno)
		li(a, A2, mode)
		la(a, A3, send)
		li(a, T0, 4)
		put(a, 0xafa80010, 0xafa80018) // sw t0, 16(sp); sw t0, 24(sp)
		la(a, T0, recv)
		put(a, 0xafa80014) // sw t0, 20(sp)
		if end != 0 {la(a, T0, end)} else {li(a, T0, 0)}
		put(a, 0xafa8001c) // sw t0, 28(sp)
		li(a, T0, param)
		put(a, 0xafa80020) // sw t0, 32(sp)
		jal(a, sc + 8)
		put(a, 0)
	}
	th := at(&a)
	put(&a, 0x27bdffd0, 0xafbf0028) // addiu sp, sp, -48; sw ra, 40(sp)
	la(&a, A0, cl[0])
	li(&a, A1, SID)
	li(&a, A2, 0)
	jal(&a, sc)
	put(&a, 0)
	log_v(&a, logp, 1)
	call(&a, sc, cl[0], 1, 0, send, recv, 0, 0)
	lw_at(&a, A0, recv)
	log_reg(&a, logp, A0)
	// Two clients in flight, reply words recv + 4 and recv + 8.
	call(&a, sc, cl[0], 2, iop.RPC_NOWAIT, send, recv + 4, end, 4)
	call(&a, sc, cl[1], 3, iop.RPC_NOWAIT, send, recv + 8, end, 8)
	log_v(&a, logp, 9)
	put(&a, 0x8fbf0028, JR_RA, 0x27bd0030) // lw ra, 40(sp); jr ra; addiu sp, sp, 48
	tp := thread_param(&a, th, 10)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, tp, thid)
	call_word(&a, tb + 8, thid)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modr", &a, entry), "modr", nil)
	check(id > 0, "rpc client: modr loads")
	b := module_base(id)

	// The EE's RPC_END with `n` reply bytes ahead of it in one DMA list.
	ee_end :: proc(client, cid, server, buff, data, dest, n: u32) {
		e: u32 = 0
		if n != 0 {
			mem.wr32(EE_DATA, data)
			for w, i in ([4]u32{EE_DATA, dest, n, 0}) {mem.wr32(EE_LIST + 4 * u32(i), w)}
			e = 16
		}
		for w, i in ([4]u32{64, 0, iop.SIF_CMD_RPC_END, 0}) {mem.wr32(EE_PKT + 4 * u32(i), w)}
		for w, i in ([8]u32{0, EE_PKT, 0, client, cid, server, buff, 0xcb0f}) {mem.wr32(EE_PKT + 16 + 4 * u32(i), w)}
		for w, i in ([4]u32{EE_PKT, iop.IOP_CMDBUF, 64, 0}) {mem.wr32(EE_LIST + e + 4 * u32(i), w)}
		iop.sif_set_dma(EE_LIST, 1 if n == 0 else 2, 0)
	}
	word :: proc(b, o: u32) -> u32 {return iop.iop_u32(b + o)^}
	c0, c1 := b + cl[0], b + cl[1]
	t := iop.th_find(iop.iop_sched.next_thid - 1)

	// The bind waits, and WakeupThread does not end that.
	check(len(iop.sif.replies) == 1 && reply_word(0, 2) == iop.SIF_CMD_RPC_BIND && reply_word(0, 7) == c0 && reply_word(0, 8) == SID, "rpc client: the bind's packet goes to the EE")
	check(reply_word(0, 4) & 6 == 6 && reply_word(0, 5) == word(c0, 0) && reply_word(0, 6) != 0 && word(c0, 4) == reply_word(0, 5) + 0x18, "rpc client: its rec_id, address and rpc_id are as retail's")
	check(t != nil && t.status == .Wait && word(b, logp + 4) == 0, "rpc client: the bind waits")
	iop.th_wakeup(t.id)
	check(t.status == .Wait, "rpc client: WakeupThread does not end the wait")
	drop_replies()
	iop.iop_u32(c1 + iop.CL_SERVER)^ = 0x8000
	iop.iop_u32(c1 + iop.CL_BUFF)^ = EE_SRV + 0x40

	// RPC_END of the bind: the server, then the call goes out, its bytes first.
	ee_end(c0, iop.SIF_CMD_RPC_BIND, 0x7000, EE_SRV, 0, 0, 0)
	check(word(c0, iop.CL_SERVER) == 0x7000 && word(c0, iop.CL_BUFF) == EE_SRV && word(c0, iop.CL_CBUF) == 0xcb0f, "rpc client: RPC_END of the bind writes server and buffer")
	check(word(b, logp + 4) == 1, "rpc client: the bind's waiter wakes")
	check(len(iop.sif.replies) == 1 && reply_word(0, 2) == iop.SIF_CMD_RPC_CALL && reply_word(0, 8) == 1 && reply_word(0, 9) == 4 && reply_word(0, 10) == b + recv && reply_word(0, 11) == 4 && reply_word(0, 12) == 1 && reply_word(0, 13) == 0x7000, "rpc client: the call's packet as retail's")
	check(reply_word(0, 1) == EE_SRV && mem.rd32(EE_SRV) == 0x5a5a1234 && word(b, logp + 8) == 0, "rpc client: the send bytes are in the buffer, the call waits")
	drop_replies()

	// RPC_END of the call, the reply bytes ahead of it; two calls then in flight.
	ee_end(c0, iop.SIF_CMD_RPC_CALL, 0, 0, 0xfeed, b + recv, 4)
	check(word(b, logp + 8) == 0xfeed, "rpc client: the waiter reads the reply")
	check(word(b, logp + 12) == 9 && len(iop.sif.replies) == 2 && reply_word(0, 12) == 1 && reply_word(1, 7) == c1 && mem.rd32(EE_SRV + 0x40) == 0x5a5a1234, "rpc client: two NOWAIT calls with end functions go out, each to its buffer")
	drop_replies()
	ee_end(c1, iop.SIF_CMD_RPC_CALL, 0, 0, 0xb1, b + recv + 8, 4)
	check(word(b, logp + 16) == 8 && word(b, logp + 20) == 0xb1, "rpc client: the second client's RPC_END first: its end function reads its reply")
	ee_end(c0, iop.SIF_CMD_RPC_CALL, 0, 0, 0xa1, b + recv + 4, 4)
	check(word(b, logp + 24) == 4 && word(b, logp + 28) == 0xa1, "rpc client: then the first's")
	check(word(c0, iop.CL_PKT) == 0 && word(c1, iop.CL_PKT) == 0 && len(core.compat.calls) == 0, "rpc client: the packets are freed, no row")

	// From the loader, which cannot wait.
	stk := b + stack
	r := &r3000.state.r
	saved_sp := r[29]
	defer r[29] = saved_sp
	fn_call :: proc(stk, client, fno, mode, s, ssize, recv, rsize, end, param: u32) -> u32 {
		r := &r3000.state.r
		r[29] = stk
		r[4], r[5], r[6], r[7] = client, fno, mode, s
		for v, i in ([5]u32{ssize, recv, rsize, end, param}) {iop.iop_u32(stk + 16 + 4 * u32(i))^ = v}
		v, ok := iop.sifcmd_fn(16)
		check(ok, "rpc client: sceSifCallRpc served")
		return v
	}
	c2, c3 := b + cl[2], b + cl[3]
	row :: proc(id, sub: u32) -> u64 {return core.compat.calls[core.Compat_Key{.Iop_Rpc, id, sub}].n}

	// Refused: unbound; send, recv or buffer past RAM; a bad client.
	check(fn_call(stk, c2, 7, 1, b + send, 4, b + recv, 4, 0, 0) == 0xfffffffe && row(c2, 7) == 1 && len(iop.sif.replies) == 0, "rpc client: an unbound client is refused, a row")
	iop.iop_u32(c2 + iop.CL_SERVER)^ = 0x7100
	iop.iop_u32(c2 + iop.CL_BUFF)^ = EE_SRV
	check(fn_call(stk, c2, 8, 1, 0x3ffffc, 8, b + recv, 4, 0, 0) == 0xfffffffe && row(c2, 8) == 1, "rpc client: send past IOP RAM is refused")
	check(fn_call(stk, c2, 9, 1, b + send, 4, 0x3ffffc, 8, 0, 0) == 0xfffffffe && row(c2, 9) == 1, "rpc client: recv past IOP RAM is refused")
	iop.iop_u32(c2 + iop.CL_BUFF)^ = 0x70000000
	check(fn_call(stk, c2, 10, 1, b + send, 4, b + recv, 4, 0, 0) == 0xfffffffe && row(c2, 10) == 1, "rpc client: a buffer outside EE RAM is refused")
	iop.iop_u32(c2 + iop.CL_BUFF)^ = EE_SRV
	check(fn_call(stk, c2 + 1, 11, 1, b + send, 4, b + recv, 4, 0, 0) == 0xfffffffe && row(c2 + 1, 11) == 1, "rpc client: a misaligned client is refused")
	check(fn_call(stk, c2, 12, 1, b + send, 4, b + recv, 4, 0x7ffffff0, 0) == 0xfffffffe && row(c2, 12) == 1 && len(iop.sif.replies) == 0, "rpc client: an end function outside IOP RAM is refused")
	check(len(iop.sif.replies) == 0, "rpc client: nothing refused was sent")

	// NOWAIT with no end function: no RPC_END asked; the EE's DMA frees it.
	check(fn_call(stk, c2, 3, 1, b + send, 4, b + recv, 4, 0, 0) == 0 && reply_word(0, 12) == 0, "rpc client: NOWAIT with no end function asks no RPC_END")
	pkt := word(c2, iop.CL_PKT)
	stat :: proc(client: u32) -> u32 {
		r3000.state.r[4] = client
		v, ok := iop.sifcmd_fn(18)
		check(ok, "rpc client: sceSifCheckStatRpc served")
		return v
	}
	check(stat(c2) == 1, "rpc client: CheckStatRpc is 1 while a NOWAIT call is out")
	check(stat(c3) == 0 && stat(c2 + 1) == 0 && stat(0) == 0, "rpc client: CheckStatRpc is 0 for a client with no call, a misaligned one, none")
	drop_replies()
	for i in u32(0) ..< 16 {mem.wr32(EE_PKT + 4 * i, 0)}
	for w, i in ([4]u32{EE_PKT, pkt, 64, 0}) {mem.wr32(EE_LIST + 4 * u32(i), w)}
	iop.sif_set_dma(EE_LIST, 1, 0)
	check(stat(c2) == 0, "rpc client: CheckStatRpc is 0 once the EE's DMA freed the packet")
	check(fn_call(stk, c2, 4, 1, b + send, 4, b + recv, 4, end + b, 0) == 0 && word(c2, iop.CL_PKT) == pkt, "rpc client: the EE's DMA freed the packet")
	check(stat(c2) == 1, "rpc client: CheckStatRpc is 1 while a call waits on its RPC_END")
	drop_replies()
	ee_end(c2, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(stat(c2) == 0, "rpc client: CheckStatRpc is 0 once RPC_END freed the packet")

	// The pool: 32 out, the 33rd refused; an END frees one.
	for _ in 0 ..< iop.RPC_PKTS {
		check(fn_call(stk, c2, 5, 1, b + send, 4, b + recv, 4, b + idle, 0) == 0, "rpc client: 32 packets out")
	}
	check(fn_call(stk, c2, 5, 1, b + send, 4, b + recv, 4, b + idle, 0) == 0xffffffff, "rpc client: the 33rd returns -1")
	iop.iop_u32(c3 + iop.CL_SERVER)^ = 0x7200
	r[4], r[5], r[6] = c3, 0x124, 1
	bv, bok := iop.sifcmd_fn(15)
	check(bok && bv == 0xffffffff && word(c3, iop.CL_SERVER) == 0x7200, "rpc client: a bind with no free packet leaves the client as it was")
	drop_replies()
	for _ in 0 ..< iop.RPC_PKTS {ee_end(c2, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)}
	check(word(c2, iop.CL_PKT) == 0, "rpc client: each END frees one")
	for _ in 0 ..< iop.RPC_PKTS {
		check(fn_call(stk, c2, 5, 1, b + send, 4, b + recv, 4, b + idle, 0) == 0, "rpc client: all 32 are free again")
	}
	check(fn_call(stk, c2, 5, 1, b + send, 4, b + recv, 4, b + idle, 0) == 0xffffffff, "rpc client: and the 33rd is still refused")
	drop_replies()
	for _ in 0 ..< iop.RPC_PKTS {ee_end(c2, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)}
	check(fn_call(stk, c2, 5, 1, b + send, 4, b + recv, 4, 0, 0) == 0, "rpc client: NOWAIT again")
	drop_replies()
	for w, i in ([4]u32{EE_PKT, word(c2, iop.CL_PKT), 64, 0}) {mem.wr32(EE_LIST + 4 * u32(i), w)}
	iop.sif_set_dma(EE_LIST, 1, 0)

	// A bind no server answers: 0, a row, the client left unbound.
	r[4], r[5], r[6] = c3, 0x123, 1
	v, ok := iop.sifcmd_fn(15)
	check(ok && v == 0 && reply_word(0, 8) == 0x123 && reply_word(0, 12) == 1, "rpc client: NOWAIT bind sent, asking its RPC_END in a slot a NOWAIT call used")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_BIND, 0, 0, 0, 0, 0)
	check(word(c3, iop.CL_SERVER) == 0 && row(0x123, iop.RPC_NO_SERVER) == 1, "rpc client: a bind to no server is 0, with a row")

	// An end function that sleeps gets -100, as in any handler, and returns:
	// no row, the packet freed.
	iop.iop_u32(c3 + iop.CL_SERVER)^ = 0x7200
	iop.iop_u32(c3 + iop.CL_BUFF)^ = EE_SRV
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + bad, 0) == 0, "rpc client: a call with a bad end function")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	blocked := core.compat.calls[core.Compat_Key{.Iop_Intr, iop.SIF_CMD_RPC_CALL, 0}].n
	check(blocked == 0 && word(c3, iop.CL_PKT) == 0, "rpc client: an end function that sleeps is no row, the packet freed")
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + gap, 0) == 0, "rpc client: a call with an end function at a gap")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	blocked = core.compat.calls[core.Compat_Key{.Iop_Intr, iop.SIF_CMD_RPC_CALL, 0}].n
	check(blocked == 1 && word(c3, iop.CL_PKT) == 0, "rpc client: an end function at a gap is a row, the packet freed")

	// A waited call with no thread: sent, with a row, and nothing waits.
	check(fn_call(stk, c3, 13, 0, b + send, 4, b + recv, 4, 0, 0) == 0 && row(c3, iop.RPC_NO_THREAD) == 1 && len(iop.sif.replies) == 1, "rpc client: a waited call from the loader is a row")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)

	// Two packets on one client: each END frees one, the client's packet the
	// one left.
	lg := word(b, logp)
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0 && fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: two calls on one client")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(word(c3, iop.CL_PKT) != 0 && word(word(c3, iop.CL_PKT), iop.PK_REC_ID) & iop.PK_IN_USE != 0 && word(c3, iop.CL_RPC_ID) == word(c3, iop.CL_PKT) + iop.PK_RPC_ID, "rpc client: after the first END the client names the packet still out")
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(word(c3, iop.CL_PKT) == 0 && word(b, logp) == lg + 16, "rpc client: the second END ends it, each ran the end function")

	// A packet no END answers is not taken for one that is.
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, 0, 0) == 0, "rpc client: a call that asks no END")
	quiet := word(c3, iop.CL_PKT)
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: and one that does")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(word(quiet, iop.PK_REC_ID) & iop.PK_IN_USE != 0, "rpc client: END leaves the packet that asked none")
	for i in u32(0) ..< 16 {mem.wr32(EE_PKT + 4 * i, 0)}
	for w, i in ([4]u32{EE_PKT, quiet, 64, 0}) {mem.wr32(EE_LIST + 4 * u32(i), w)}
	iop.sif_set_dma(EE_LIST, 1, 0)

	// A stray RPC_END; one whose client a failed load freed.
	before := len(iop.sif.replies)
	ee_end(0x1234, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(row(0x1234, iop.SIF_CMD_RPC_CALL) == 1 && len(iop.sif.replies) == before, "rpc client: a stray RPC_END is a row")
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: a call out when the load fails")
	drop_replies()
	log_at := word(b, logp)
	orphan := word(c3, iop.CL_PKT)
	waiter := iop.th_new(0x1000, 0x2000, 0x100, 0, 10)
	waiter.status = .Wait
	iop.iop_u32(c3 + iop.CL_WAITER)^ = waiter.id
	iop.rpc_client_freed({{addr = c3, size = 0x28}})
	check(waiter.status != .Wait, "rpc client: freeing a client wakes its waiter")
	waiter.status = .Dormant
	check(word(orphan, iop.PK_REC_ID) & iop.PK_IN_USE != 0 && word(orphan, iop.PK_CLIENT) == c3 | 1, "rpc client: the packet stays reserved, an orphan")
	// The memory reused for a client whose call follows: the EE answers the older first.
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: a client at the same address")
	drop_replies()
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(row(c3, iop.SIF_CMD_RPC_CALL) == 1 && word(b, logp) == log_at && word(orphan, iop.PK_REC_ID) & iop.PK_IN_USE == 0, "rpc client: RPC_END for a freed client is a row, the packet freed, its end function not run")
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(word(b, logp) == log_at + 8 && word(c3, iop.CL_PKT) == 0, "rpc client: the new client's RPC_END is its own")

	// An end function freed from under a client that lives on.
	log_at = word(b, logp)
	check(fn_call(stk, c3, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: a call with an end function")
	drop_replies()
	iop.rpc_client_freed({{addr = b + end, size = 4}})
	ee_end(c3, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(word(c3, iop.CL_END) == 0 && word(b, logp) == log_at && word(c3, iop.CL_PKT) == 0 && row(c3, iop.SIF_CMD_RPC_CALL) == 1, "rpc client: its RPC_END runs none and frees the packet")

	// A module that stays no more, its block freed as any: the client in it.
	cx := iop.sys_alloc(.Low, 0x40)
	for i in u32(0) ..< 16 {iop.iop_u32(cx + 4 * i)^ = 0}
	iop.iop_u32(cx + iop.CL_SERVER)^ = 0x7200
	iop.iop_u32(cx + iop.CL_BUFF)^ = EE_SRV
	check(fn_call(stk, cx, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: a call on a client in a block")
	drop_replies()
	check(iop.sys_free(cx), "rpc client: the block frees")
	ee_end(cx, iop.SIF_CMD_RPC_CALL, 0, 0, 0, 0, 0)
	check(row(cx, iop.SIF_CMD_RPC_CALL) == 1 && word(b, logp) == log_at, "rpc client: sys_free orphans what the block held")

	// Without PS_IRX, as before: the client untouched, its packet still out, a row.
	c4 := b + cl[4]
	iop.iop_u32(c4 + iop.CL_SERVER)^ = 0x7400
	iop.iop_u32(c4 + iop.CL_BUFF)^ = EE_SRV
	check(fn_call(stk, c4, 6, 1, b + send, 4, b + recv, 4, b + end, 0) == 0, "rpc client: a packet out when PS_IRX goes off")
	drop_replies()
	out := word(c4, iop.CL_PKT)
	log_at = word(b, logp)
	rows := len(core.compat.calls)
	iop.iop_irx = false
	ee_end(c4, iop.SIF_CMD_RPC_BIND, 0x7300, EE_SRV, 0, 0, 0)
	check(word(c4, iop.CL_SERVER) == 0x7400 && word(c4, iop.CL_PKT) == out && word(out, iop.PK_REC_ID) & iop.PK_IN_USE != 0 && word(b, logp) == log_at && len(core.compat.calls) > rows, "rpc client: without PS_IRX RPC_END writes nothing and is a row")
}

// A load that fails after its start allocated the pool: the pool stays, so what
// the EE owes finds it, and the client that was in the module is an orphan.
test_rpc_pool_kept :: proc() {
	fresh()
	clear(&core.compat.calls)
	iop.iop_irx = true
	defer iop.iop_irx = false
	drop_replies()
	defer drop_replies()
	iop.iop_sifcmd.rpc_pool = 0
	a: Asm
	sc := imports(&a, "sifcmd", 15)
	ub := imports(&a, "usbd", 6)
	client := at(&a)
	for _ in 0 ..< 10 {put(&a, 0)}
	entry := at(&a)
	prologue(&a)
	la(&a, A0, client)
	li(&a, A1, 0x200)
	li(&a, A2, iop.RPC_NOWAIT)
	jal(&a, sc)
	put(&a, 0)
	jal(&a, ub)
	put(&a, 0)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modp", &a, entry), "modp", nil)
	check(id <= 0, "rpc pool: the load fails")
	pool := iop.iop_sifcmd.rpc_pool
	check(pool != 0 && iop.sys_in(iop.sys_blocks[:], pool), "rpc pool: the pool is kept, its block still held")
	check(iop.iop_u32(pool + iop.PK_REC_ID)^ & iop.PK_IN_USE != 0 && iop.iop_u32(pool + iop.PK_CLIENT)^ & 1 == 1, "rpc pool: the failed module's packet is an orphan")
	check(iop.sys_alloc(.Addr, 0x100, pool) == 0, "rpc pool: nothing else can have its memory")
}


// A USB class driver's start registers its LDD and loads; the rest of usbd
// needs a device, so a start reaching it does not.
test_usbd :: proc() {
	start_calls :: proc(name: string, fno: u32) -> int {
		fresh()
		a: Asm
		f := imports(&a, "usbd", fno)
		entry := at(&a)
		prologue(&a)
		jal(&a, f)
		put(&a, 0)
		li(&a, V0, 0)
		epilogue(&a)
		id, _ := iop.iop_load(build_mod(name, &a, entry), name, nil)
		return int(id)
	}
	check(start_calls("usb4", 4) > 0, "usbd: a start that calls sceUsbdRegisterLdd loads")
	check(start_calls("usb5", 5) > 0, "usbd: a start that calls sceUsbdUnregisterLdd loads")
	check(start_calls("usb6", 6) <= 0, "usbd: a start that calls usbd 6 still fails")
}

// The calls a boot can make before its first frame that the HLE served none
// of: secrman's card handlers and its card authentication, which no card
// answers; cdvdman's Stop, Pause, Break and ReadClock and the status they
// leave; ChangeThreadPriority and ReferThreadStatus by retail's rules and
// layout; sceSdGetCoreAttr giving back what Set left, and sceSdPitch2Note;
// memmove in both directions.
test_boot_gaps :: proc() {
	fresh()
	a: Asm
	sm := imports(&a, "secrman", 4, 5, 6)
	entry := at(&a)
	prologue(&a)
	jal(&a, sm)
	put(&a, 0)
	jal(&a, sm + 8)
	put(&a, 0)
	jal(&a, sm + 16) // its 0 the start's v0
	put(&a, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("mods", &a, entry), "mods", nil)
	check(id > 0, "boot: SecrSetMcCommandHandler, SecrSetMcDevIDHandler and SecrAuthCard each give 0")

	cd :: proc(fno: u32, a0: u32 = 0) -> u32 {
		r3000.state.r[4] = a0
		v, ok := iop.cdvdman_fn(fno)
		check(ok, "boot: a served cdvdman call")
		return v
	}
	P :: 0x00040000
	iop.iop_cd = {}
	check(cd(28) == iop.CD_STAT_PAUSE, "boot: the disc spins at first")
	check(cd(15) == 1 && cd(28) == iop.CD_STAT_STOP, "boot: sceCdStop stops it")
	check(iop.iop_cd.n_pending == 0, "boot: no callback without one set")
	iop.iop_cd.callback = 0x1000
	check(cd(38) == 1 && cd(28) == iop.CD_STAT_PAUSE, "boot: sceCdPause spins it up again")
	check(cd(15) == 1 && cd(5) == 1 && cd(28) == iop.CD_STAT_PAUSE, "boot: so does sceCdStandby")
	check(iop.iop_cd.n_pending == 3 && iop.iop_cd.pending[0] == iop.CD_FUNC_PAUSE && iop.iop_cd.pending[1] == iop.CD_FUNC_STOP, "boot: Pause and Stop owe their callbacks")
	check(cd(39) == 1 && iop.iop_cd.n_pending == 3, "boot: sceCdBreak, nothing to break")
	iop.iop_cd = {}
	cd(15)
	r3000.state.r[5], r3000.state.r[6], r3000.state.r[7] = 1, P, 0
	check(cd(6, 0) == 1 && cd(28) == iop.CD_STAT_PAUSE, "boot: a read spins a stopped disc up")
	iop.iop_cd = {}
	for i in u32(0) ..< 3 {iop.iop_u32(P + 4 * i)^ = 0xffffffff}
	// 2004-01-01 12:00:00 in BCD {stat, s, m, h, pad, day, month, year}.
	CLOCK :: [8]u8{0, 0x00, 0x00, 0x12, 0, 0x01, 0x01, 0x04}
	clock := CLOCK
	check(cd(24, P) == 1 && slice.equal(([^]u8)(iop.iop_u32(P))[:8], clock[:]) && iop.iop_u32(P + 8)^ == 0xffffffff, "boot: sceCdReadClock, 2004-01-01 12:00:00 in eight bytes")
	sbuf: [16]u8
	for &b in sbuf {b = 0xee}
	rcok := iop.sif.servers[0x80000593](0x01, sbuf[:], 0)
	check(rcok && (^u32)(&sbuf[0])^ == 1 && slice.equal(sbuf[4:12], clock[:]) && sbuf[12] == 0xee, "boot: S-command ReadClock, 1 and the same clock")

	fresh()
	s := &iop.iop_sched
	base :: proc(fno, a0, a1: u32) -> u32 {
		r3000.state.r[4], r3000.state.r[5] = a0, a1
		v, ok := iop.th_base(fno)
		check(ok, "boot: a served thbase call")
		return v
	}
	t := iop.th_new(0x1000, 0x2000, 0x100, 0x80, 20)
	u := iop.th_new(0x1100, 0x2100, 0x200, 0x80, 30)
	tid, uid := t.id, u.id
	check(base(14, tid, 40) == neg(-iop.KE_DORMANT), "boot: a dormant thread's priority stays")
	check(base(14, tid + 100, 40) == neg(-iop.KE_UNKNOWN_THID), "boot: an unknown thread")
	check(base(14, tid + 100, 127) == neg(-iop.KE_UNKNOWN_THID) && base(14, tid, 127) == neg(-iop.KE_DORMANT), "boot: the thread is checked before the priority")
	check(base(14, 0, 40) == 0 && base(14, 0, 0) == 0, "boot: the loader's own is taken")
	check(base(14, 0, 127) == neg(-iop.KE_ILLEGAL_PRIORITY), "boot: but not past the lowest")
	check(base(6, tid, 0) == 0 && base(6, uid, 0) == 0, "boot: StartThread")
	t, u = iop.th_find(tid), iop.th_find(uid)
	check(base(14, uid, 127) == neg(-iop.KE_ILLEGAL_PRIORITY) && base(14, uid, 0) == 0 && u.prio == iop.IOP_START_PRIO, "boot: a priority past the lowest; 0 on the loader its IOP_START_PRIO")
	s.resched = false
	check(base(14, uid, 40) == 0 && u.prio == 40 && !s.resched, "boot: a ready thread's priority on the loader")
	s.cur = tid
	t.status = .Run
	check(base(14, uid, 0) == 0 && u.prio == 20 && !s.resched, "boot: priority 0 is the caller's, and an equal readies no switch")
	check(base(14, uid, 10) == 0 && u.prio == 10 && s.resched, "boot: a better one than the caller's is switched to")
	s.resched = false
	u.status, u.sema = .Wait, 7
	check(base(14, uid, 50) == 0 && u.prio == 50 && u.status == .Wait, "boot: a waiter keeps waiting")
	check(base(14, 0, 25) == 0 && t.prio == 25 && t.status == .Run, "boot: the caller keeps the CPU when no ready thread is as good")
	for w, i in ([4]u32{1, 0, 0, 1}) {iop.iop_u32(P + 4 * u32(i))^ = w} // SA_THPRI, a count of 0 to 1
	r3000.state.r[4] = P
	semid, sok := iop.th_semap(4)
	check(sok && i32(semid) > 0, "boot: CreateSema by priority")
	seq := u.seq
	u.sema = semid
	check(base(14, uid, 50) == 0 && u.seq > seq, "boot: a waiter by priority goes to the tail of its new equals")
	seq = u.seq
	u.sema = 7
	check(base(14, uid, 50) == 0 && u.seq == seq, "boot: a first-come waiter keeps its place")
	s.intr = true
	check(base(14, uid, 40) == neg(-iop.KE_ILLEGAL_CONTEXT) && u.prio == 50, "boot: ChangeThreadPriority in a handler is illegal")
	check(base(22, uid, P) == neg(-iop.KE_ILLEGAL_CONTEXT), "boot: so is ReferThreadStatus")
	check(base(42, 0, 0) == neg(-iop.KE_ILLEGAL_CONTEXT), "boot: and GetThreadCurrentPriority")
	s.intr = false
	check(base(42, 0, 0) == 25, "boot: GetThreadCurrentPriority is the caller's priority as changed")
	s.cur = 0
	check(base(42, 0, 0) == iop.IOP_START_PRIO, "boot: the loader's is IOP_START_PRIO")
	s.cur = tid

	info :: proc(i: u32) -> u32 {return iop.iop_u32(P + 4 * i)^}
	for i in u32(0) ..< 18 {iop.iop_u32(P + 4 * i)^ = 0xffffffff}
	u.attr, u.option, u.wakeups = 0x02000000, 9, 2
	check(base(22, uid, P) == 0, "boot: ReferThreadStatus")
	check(info(0) == 0x02000000 && info(1) == 9 && info(2) == 4 && info(3) == 0x1100 && info(4) == u.stack && info(5) == 0x200 && info(6) == 0x80, "boot: a thread's attributes by retail's layout")
	check(info(7) == 30 && info(8) == 50 && info(9) == 3 && info(10) == 7 && info(11) == 2 && info(12) == 0 && info(16) == 0 && info(17) == 0xffffffff, "boot: its priorities and semaphore wait, the rest 0")
	u.status = .Sleep
	base(22, uid, P)
	check(info(2) == 4 && info(9) == 1 && info(10) == 0, "boot: a sleeper")
	u.status, u.sema = .Evf, 3
	base(22, uid, P)
	check(info(2) == 4 && info(9) == 4 && info(10) == 3, "boot: an event flag's waiter")
	check(base(22, 0, P) == 0 && info(2) == 1 && info(8) == 25 && info(9) == 0, "boot: thid 0 the caller, running")
	check(base(22, tid + 100, P) == neg(-iop.KE_UNKNOWN_THID), "boot: an unknown thread's status")
	s.cur = 0
	check(base(22, 0, P) == 0 && info(2) == 1 && info(7) == iop.IOP_START_PRIO && info(3) == 0, "boot: the loader's")
	t.status = .Dormant
	check(base(6, tid, 0) == 0 && t.prio == 20, "boot: StartThread gives back the priority it was made with")

	C_EFFECT_ENABLE, C_IRQ_ENABLE, C_MUTE, C_NOISE_CLK, C_SPDIF :: u32(0x2), u32(0x4), u32(0x6), u32(0x8), u32(0xa) // libsd's core attributes
	sd :: proc(fno, a0: u32, a1: u32 = 0, a2: u32 = 0) -> u32 {
		r3000.state.r[4], r3000.state.r[5], r3000.state.r[6] = a0, a1, a2
		v, ok := iop.libsd_fn(fno)
		check(ok, "boot: a served libsd call")
		return v
	}
	sd(11, C_MUTE, 2)
	sd(11, C_MUTE | 1, 3)
	sd(11, C_NOISE_CLK, 0x7f)
	sd(11, C_NOISE_CLK | 1, 0)
	sd(11, C_IRQ_ENABLE, 0)
	sd(11, C_IRQ_ENABLE | 1, 1)
	sd(11, C_EFFECT_ENABLE | 1, 0)
	check(sd(12, C_MUTE | 1) == 1 && sd(12, C_MUTE) == 0, "boot: MUTE per core, its bit 0")
	check(sd(12, C_NOISE_CLK) == 0x3f && sd(12, C_NOISE_CLK | 1) == 0, "boot: NOISE_CLK's six bits")
	check(sd(12, C_IRQ_ENABLE | 1) == 1 && sd(12, C_IRQ_ENABLE) == 0, "boot: IRQ_ENABLE")
	sd(11, C_EFFECT_ENABLE, 1)
	check(sd(12, C_EFFECT_ENABLE) == 1 && sd(12, C_EFFECT_ENABLE | 1) == 0, "boot: EFFECT_ENABLE")
	sd(11, C_SPDIF, 0x102)
	sd(11, C_SPDIF, 0x5)
	check(sd(12, C_SPDIF) == 0x102, "boot: SPDIF keeps a known out mode only")
	sd(4, 0)
	check(sd(12, C_EFFECT_ENABLE) == 0 && sd(12, C_SPDIF) == 0x102, "boot: sceSdInit turns the effect off and keeps SPDIF")
	check(sd(14, 60, 0, 0) == 0xac00, "boot: sceSdPitch2Note of pitch 0, retail's center - 144 (-84) in the high byte")
	check(sd(14, 60, 0, 0x1000) == 60 << 8 && sd(14, 60, 0, 0x2000) == 72 << 8 && sd(14, 60, 0, 0x4000) == sd(14, 60, 0, 0x3fff), "boot: sceSdPitch2Note, pitch 0x1000 the center, its octave above, 0x3fff the most")
	p := sd(13, 60, 0, 67)
	n := sd(14, 60, 0, p)
	check(n >> 8 == 67 || n >> 8 == 66 && n & 0xff >= 0x7c, "boot: sceSdPitch2Note undoes sceSdNote2Pitch")

	iop.iop_u32(P)^, iop.iop_u32(P + 4)^ = 0x03020100, 0x07060504
	sys :: proc(a0, a1, a2: u32) -> u32 {
		r3000.state.r[4], r3000.state.r[5], r3000.state.r[6] = a0, a1, a2
		v, ok := iop.sysclib_fn(13)
		check(ok, "boot: a served sysclib call")
		return v
	}
	bytes :: proc() -> [8]u8 {return transmute([8]u8)[2]u32{iop.iop_u32(P)^, iop.iop_u32(P + 4)^}}
	check(sys(P + 2, P, 5) == P + 2 && bytes() == [8]u8{0, 1, 0, 1, 2, 3, 4, 7}, "boot: memmove up over itself")
	check(sys(P, P + 2, 5) == P && bytes() == [8]u8{0, 1, 2, 3, 4, 3, 4, 7}, "boot: memmove down over itself")
	check(sys(P, P + 4, 0xffffffff) == P && sys(0, P, 4) == 0 && bytes() == [8]u8{0, 1, 2, 3, 4, 3, 4, 7}, "boot: memmove copies none for n <= 0 or a null dst")
}

// A start that spins on a flag its libsd transfer handler sets, as a sound
// driver syncs a voice transfer: the handler runs between the start's
// slices, so the start returns.
test_start_intr :: proc() {
	fresh()
	a: Asm
	sd := imports(&a, "libsd", 17, 26)
	flag := at(&a)
	put(&a, 0)
	src := at(&a)
	put(&a, 0, 0, 0, 0, 0, 0, 0, 0)
	h := at(&a) // the handler: flag = 1, returns 0
	la(&a, T0, flag)
	li(&a, T2, 1)
	put(&a, 0xad000000 | T2 << 16, JR_RA, 0x24020000) // sw t2, 0(t0); jr ra; li v0, 0
	entry := at(&a)
	put(&a, 0x27bdffe0, 0xafbf001c) // addiu sp, sp, -32; sw ra, 28(sp)
	li(&a, A0, 0)
	la(&a, A1, h)
	li(&a, A2, 0)
	jal(&a, sd + 8) // sceSdSetTransIntrHandler(0, h, 0)
	li(&a, T2, 32)
	put(&a, 0xafa00010 | T2 << 16) // sw t2, 16(sp): the size
	li(&a, A0, 0)
	li(&a, A1, 0)
	la(&a, A2, src)
	li32(&a, 7, 0x5000)
	jal(&a, sd) // sceSdVoiceTrans(0, write, src, 0x5000, 32)
	spin := at(&a)
	lw_at(&a, T2, flag)
	put(&a, 0x11400000 | (spin - at(&a) - 4) / 4 & 0xffff, 0) // beqz t2, spin
	li(&a, V0, 0)
	put(&a, 0x8fbf001c, JR_RA, 0x27bd0020) // lw ra, 28(sp); jr ra; addiu sp, sp, 32
	id, _ := iop.iop_load(build_mod("modsp", &a, entry), "modsp", nil)
	check(id > 0, "start: a start spinning on its transfer handler's flag returns")
	check(id > 0 && iop.iop_u32(module_base(id) + flag)^ == 1, "start: the handler set the flag")
	test_start_trans_callback(false)
	test_start_trans_callback(true)
	test_start_block_cross()
	test_start_delay()
}

// A start that spins on a flag set at its voice transfer's end, as ICO's
// SNDN2DRV syncs with an old-style sceSdSetTransCallback (fno 21): the
// callback runs with a0 0 and the start returns. With a handler
// (sceSdSetTransIntrHandler) set too, the handler runs and the callback does
// not, as retail picks it first.
test_start_trans_callback :: proc(with_handler: bool) {
	fresh()
	a: Asm
	sd := imports(&a, "libsd", 17, 21, 26)
	flag := at(&a)
	put(&a, 0, 0xffffffff, 0) // flag, the callback's a0, the callback ran
	src := at(&a)
	put(&a, 0, 0, 0, 0, 0, 0, 0, 0)
	cb := at(&a) // the callback: flag = 1, its a0 and 1 after the flag, returns 0
	la(&a, T0, flag)
	li(&a, T2, 1)
	put(&a, 0xad000000 | T2 << 16, 0xad000004 | A0 << 16, 0xad000008 | T2 << 16) // sw t2, 0(t0); sw a0, 4(t0); sw t2, 8(t0)
	put(&a, JR_RA, 0x24020000) // jr ra; li v0, 0
	h := at(&a) // the handler: flag = 1, returns 0
	la(&a, T0, flag)
	li(&a, T2, 1)
	put(&a, 0xad000000 | T2 << 16, JR_RA, 0x24020000) // sw t2, 0(t0); jr ra; li v0, 0
	entry := at(&a)
	put(&a, 0x27bdffe0, 0xafbf001c) // addiu sp, sp, -32; sw ra, 28(sp)
	li(&a, A0, 0)
	la(&a, A1, cb)
	jal(&a, sd + 8) // sceSdSetTransCallback(0, cb)
	if with_handler {
		li(&a, A0, 0)
		la(&a, A1, h)
		li(&a, A2, 0)
		jal(&a, sd + 16) // sceSdSetTransIntrHandler(0, h, 0)
	}
	li(&a, T2, 32)
	put(&a, 0xafa00010 | T2 << 16) // sw t2, 16(sp): the size
	li(&a, A0, 0)
	li(&a, A1, 0)
	la(&a, A2, src)
	li32(&a, 7, 0x5000)
	jal(&a, sd) // sceSdVoiceTrans(0, write, src, 0x5000, 32)
	spin := at(&a)
	lw_at(&a, T2, flag)
	put(&a, 0x11400000 | (spin - at(&a) - 4) / 4 & 0xffff, 0) // beqz t2, spin
	li(&a, V0, 0)
	put(&a, 0x8fbf001c, JR_RA, 0x27bd0020) // lw ra, 28(sp); jr ra; addiu sp, sp, 32
	id, _ := iop.iop_load(build_mod("modtc", &a, entry), "modtc", nil)
	w :: proc(id: i32, at: u32) -> u32 {return iop.iop_u32(module_base(id) + at)^}
	if !with_handler {
		check(id > 0 && w(id, flag) == 1, "start: a start spinning on its old-style transfer callback's flag returns")
		check(id > 0 && w(id, flag + 4) == 0, "start: the transfer callback runs with a0 0")
	} else {
		check(id > 0 && w(id, flag) == 1 && w(id, flag + 8) == 0, "start: with a transfer handler set too, the handler runs and the callback does not")
	}
}

// A start that delays then finishes, as Jak II's OVERLORD polls a mailbox
// with DelayThread: no thread is ready while it waits, so the clock moves
// to its wake, and the start returns.
test_start_delay :: proc() {
	fresh()
	a: Asm
	tb := imports(&a, "thbase", 33)
	n := at(&a)
	put(&a, 0)
	entry := at(&a)
	prologue(&a)
	loop := at(&a)
	li(&a, A0, 100)
	jal(&a, tb) // DelayThread(100)
	lw_at(&a, T2, n)
	put(&a, 0x254a0001) // addiu t2, t2, 1
	la(&a, T0, n)
	put(&a, 0xad000000 | T2 << 16) // sw t2, 0(t0)
	put(&a, 0x294b0003) // slti t3, t2, 3
	put(&a, 0x15600000 | (loop - at(&a) - 4) / 4 & 0xffff, 0) // bnez t3, loop
	li(&a, V0, 0)
	epilogue(&a)
	before := r3000.state.cycles
	id, _ := iop.iop_load(build_mod("moddl", &a, entry), "moddl", nil)
	check(id > 0, "start: a start that delays then finishes returns")
	check(id > 0 && iop.iop_u32(module_base(id) + n)^ == 3, "start: each of its three delays woke")
	check(r3000.state.cycles - before >= 300, "start: the clock moved past the three delays")
}

// A start that spins on what its block transfer's handler sets at the first
// half-buffer crossing: the crossing comes due by the IOP's clock, the EE's
// standing still over the load, and its handler runs between slices.
test_start_block_cross :: proc() {
	fresh()
	a: Asm
	sd := imports(&a, "libsd", 18, 26)
	flag := at(&a)
	put(&a, 0)
	buf := at(&a)
	for _ in 0 ..< 0x100 {put(&a, 0)}
	h := at(&a) // the handler: flag = 1, returns 0
	la(&a, T0, flag)
	li(&a, T2, 1)
	put(&a, 0xad000000 | T2 << 16, JR_RA, 0x24020000) // sw t2, 0(t0); jr ra; li v0, 0
	entry := at(&a)
	put(&a, 0x27bdffe0, 0xafbf001c) // addiu sp, sp, -32; sw ra, 28(sp)
	li(&a, A0, 0)
	la(&a, A1, h)
	li(&a, A2, 0)
	jal(&a, sd + 8) // sceSdSetTransIntrHandler(0, h, 0)
	put(&a, 0xafa00010) // sw zero, 16(sp): the start address
	li(&a, A0, 0)
	li(&a, A1, 0x10)
	la(&a, A2, buf)
	li32(&a, 7, 0x400)
	jal(&a, sd) // sceSdBlockTrans(0, loop, buf, 0x400, 0)
	spin := at(&a)
	lw_at(&a, T2, flag)
	put(&a, 0x11400000 | (spin - at(&a) - 4) / 4 & 0xffff, 0) // beqz t2, spin
	li(&a, V0, 0)
	put(&a, 0x8fbf001c, JR_RA, 0x27bd0020) // lw ra, 28(sp); jr ra; addiu sp, sp, 32
	id, _ := iop.iop_load(build_mod("modbt", &a, entry), "modbt", nil)
	check(id > 0 && iop.iop_u32(module_base(id) + flag)^ == 1, "start: a start spinning on its block transfer's crossing returns, the handler run")
}

// thmsgbx in a start: CreateMbx gives an id; SendMbx queues first come, or by
// priority in an MBA_MSPRI box; PollMbx takes the first, then NOMSG once
// empty, and a send after that is taken again. Emptiness is the box's count:
// a message whose next word the guest wrote over before the poll is taken
// once, and the box is empty after it.
test_msgbx :: proc() {
	fresh()
	a: Asm
	mb := imports(&a, "thmsgbx", 4, 6, 9)
	create, send, poll := mb, mb + 8, mb + 16
	param := at(&a)
	put(&a, 0, 0, 4, 0, 2, 0) // attr, option: first come, MBA_MSPRI, then a bit retail lacks
	msg: [4]u32
	prio := [4]u32{5, 1, 3, 0}
	for &m, i in msg {
		m = at(&a)
		put(&a, 0xffffffff, prio[i]) // next (a send sets it), priority
	}
	// A ring the guest breaks: two of priority 0, then one that ranks below both.
	brk: [3]u32
	brk_prio := [3]u32{0, 0, 0xff}
	for &m, i in brk {
		m = at(&a)
		put(&a, 0xffffffff, brk_prio[i])
	}
	ids := at(&a)
	put(&a, 0, 0, 0, 0, 0)
	out := at(&a) // per box, per poll: v0, the message it took; then a send's v0
	for _ in 0 ..< 25 {put(&a, 0)}
	entry := at(&a)
	prologue(&a)
	poll_to :: proc(a: ^Asm, poll, box, o: u32) {
		la(a, A0, o + 4)
		lw_at(a, A1, box)
		jal(a, poll)
		store_v0(a, o)
	}
	for b in 0 ..< u32(2) {
		la(&a, A0, param + 8 * b)
		jal(&a, create)
		store_v0(&a, ids + 4 * b)
		for m in msg[:3] {
			lw_at(&a, A0, ids + 4 * b)
			la(&a, A1, m)
			jal(&a, send)
		}
		for p in 0 ..< u32(4) {poll_to(&a, poll, ids + 4 * b, out + 32 * b + 8 * p)}
	}
	// The first come box drained: a send there is taken again.
	lw_at(&a, A0, ids)
	la(&a, A1, msg[0])
	jal(&a, send)
	poll_to(&a, poll, ids, out + 64)
	poll_to(&a, poll, ids, out + 72)
	la(&a, A0, param + 16)
	jal(&a, create)
	store_v0(&a, ids + 8)
	// A third box, first come: one message, its next word then written over
	// by its sender, as a stack message's is once the frame is reused.
	la(&a, A0, param)
	jal(&a, create)
	store_v0(&a, ids + 12)
	lw_at(&a, A0, ids + 12)
	la(&a, A1, msg[3])
	jal(&a, send)
	li(&a, V0, 2)
	store_v0(&a, msg[3])
	poll_to(&a, poll, ids + 12, out + 80)
	poll_to(&a, poll, ids + 12, out + 88)
	// A fourth box, MBA_MSPRI: one message, then the ring broken so it leads to
	// a second message that links to itself, never back to the last.
	la(&a, A0, param + 8)
	jal(&a, create)
	store_v0(&a, ids + 16)
	lw_at(&a, A0, ids + 16)
	la(&a, A1, brk[0])
	jal(&a, send)
	la(&a, V0, brk[1])
	store_v0(&a, brk[0])
	store_v0(&a, brk[1])
	lw_at(&a, A0, ids + 16)
	la(&a, A1, brk[2])
	jal(&a, send)
	store_v0(&a, out + 96)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("mbx", &a, entry), "mbx", nil)
	base := module_base(id)
	check(id > 0, "msgbx: a start that creates, sends and polls loads")
	w :: proc(base, off: u32) -> u32 {return iop.iop_u32(base + off)^}
	check(w(base, ids) == 1 && w(base, ids + 4) == 2, "msgbx: CreateMbx gives ids 1 and 2")
	check(w(base, ids + 8) == transmute(u32)i32(-401), "msgbx: CreateMbx refuses an attr bit retail lacks")
	nomsg := transmute(u32)i32(-424)
	for b in 0 ..< u32(2) {
		orders := [2][3]u32{{msg[0], msg[1], msg[2]}, {msg[1], msg[2], msg[0]}}
		order := orders[b]
		got := true
		for p in 0 ..< u32(3) {
			o := out + 32 * b + 8 * p
			got &&= w(base, o) == 0 && w(base, o + 4) == base + order[p]
		}
		got &&= w(base, out + 32 * b + 24) == nomsg && w(base, out + 32 * b + 28) == 0
		check(id > 0 && got, "msgbx: PollMbx takes by priority under MBA_MSPRI, then NOMSG" if b == 1 else "msgbx: PollMbx takes the messages first come, then NOMSG")
	}
	check(w(base, out + 64) == 0 && w(base, out + 68) == base + msg[0] && w(base, out + 72) == nomsg, "msgbx: a send after the box drained is taken, then NOMSG")
	check(w(base, ids + 12) == 3 && w(base, out + 80) == 0 && w(base, out + 88) == nomsg, "msgbx: a message whose next word was written over is taken once, then NOMSG")
	cap_ok := w(base, ids + 16) == 4 && w(base, out + 96) == 0
	for m in iop.iop_sched.mbxs {
		if m.id == 4 {cap_ok &&= m.count == 2 && m.last == base + brk[2]}
	}
	cap_ok &&= w(base, brk[0]) == base + brk[2] && w(base, brk[2]) == base + brk[1]
	check(cap_ok, "msgbx: a send into a ring with no way back to the last goes in as the newest, counted once")
}

test_sd_mmix :: proc() {
	// MMIX reads what sceSdInit leaves, then exactly what was set, per core:
	// all 16 bits, core 0's low four too, which gate nothing there.
	mmix_get :: proc(core: u32) -> u32 {
		r3000.state.r[4] = 0x0800 | core
		v, _ := iop.libsd_fn(6)
		return v
	}
	r3000.state.r[4] = 0
	iop.libsd_fn(4)
	check(mmix_get(0) == 0xff0 && mmix_get(1) == 0xffc, "libsd: sceSdGetParam reads MMIX 0xff0 and 0xffc after sceSdInit")
	for v, core in ([2]u32{0xffff, 0x0123}) {
		r3000.state.r[4], r3000.state.r[5] = 0x0800 | u32(core), v
		iop.libsd_fn(5)
	}
	check(mmix_get(0) == 0xffff && mmix_get(1) == 0x0123, "libsd: sceSdGetParam reads MMIX as set, per core")
}

test_sd_mvol :: proc() {
	// MVOLL and MVOLR read back exactly as set, per core, a sweep's bit 15
	// kept. A game that saves the master volume, mutes, then restores the
	// saved value depends on it.
	mvol_set :: proc(id, value: u32) {
		r3000.state.r[4], r3000.state.r[5] = id, value
		iop.libsd_fn(5)
	}
	mvol_get :: proc(id: u32) -> u32 {
		r3000.state.r[4] = id
		v, _ := iop.libsd_fn(6)
		return v
	}
	mvol_set(0x0901, 0x3fff)
	mvol_set(0x0a01, 0x8123)
	mvol_set(0x0900, 0x1234)
	check(mvol_get(0x0901) == 0x3fff && mvol_get(0x0a01) == 0x8123 && mvol_get(0x0900) == 0x1234, "libsd: sceSdGetParam reads MVOLL and MVOLR as set")
	mvol_set(0x0901, 0)
	check(mvol_get(0x0901) == 0 && mvol_get(0x0a01) == 0x8123, "libsd: a master volume set to 0 reads 0, the other side kept")
}

// The calls an audio service's module needs at load and in play: CpuEnableIntr
// in a start; ReferSemaStatus and iReferSemaStatus by retail's layout, each only
// in its context; sceSdGetEffectAttr gives back what Set left, delay and
// feedback only in the echo modes; sceSdGetParam reads EVOL.
test_c1_gaps :: proc() {
	fresh()
	a: Asm
	ie := imports(&a, "intrman", 9)
	entry := at(&a)
	prologue(&a)
	jal(&a, ie)
	put(&a, 0)
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modg", &a, entry), "modg", nil)
	check(id > 0, "c1: a start that calls CpuEnableIntr loads")

	// CpuDisableIntr, CpuEnableIntr, then CpuDisableIntr again, whose v0
	// (KE_OK, no state kept) the start returns: a start returning other than
	// 0 does not stay resident
	b: Asm
	di := imports(&b, "intrman", 8, 9)
	entry = at(&b)
	prologue(&b)
	jal(&b, di)
	put(&b, 0)
	jal(&b, di + 8)
	put(&b, 0)
	jal(&b, di)
	put(&b, 0)
	epilogue(&b)
	id, _ = iop.iop_load(build_mod("modh", &b, entry), "modh", nil)
	check(id > 0, "c1: CpuDisableIntr, CpuEnableIntr, CpuDisableIntr each give KE_OK")
	c: Asm
	en := imports(&c, "intrman", 6, 7)
	res := at(&c)
	put(&c, 0xffffffff)
	entry = at(&c)
	prologue(&c)
	li(&c, A0, 40)
	jal(&c, en)
	li(&c, A0, 40)
	la(&c, A1, res)
	jal(&c, en + 8)
	li(&c, A0, 41)
	li(&c, A1, 0)
	jal(&c, en + 8)
	epilogue(&c)
	id, _ = iop.iop_load(build_mod("modi", &c, entry), "modi", nil)
	check(id > 0, "c1: EnableIntr, DisableIntr with and without res each give KE_OK")
	check(id > 0 && iop.iop_u32(module_base(id) + res)^ == 40, "c1: DisableIntr writes the line's old state, enabled, to res")

	P :: 0x00040000
	r := &r3000.state.r
	for w, i in ([4]u32{1, 7, 2, 5}) {iop.iop_u32(P + 4 * u32(i))^ = w}
	r[4] = P
	semid, ok := iop.th_semap(4)
	check(ok, "c1: CreateSema")
	t := iop.th_new(0x1000, 0x2000, 0x100, 0, 10)
	t.status, t.sema = .Wait, semid
	r[4], r[5] = semid, P + 0x40
	v, ok2 := iop.th_semap(11)
	info :: proc(i: u32) -> u32 {return iop.iop_u32(P + 0x40 + 4 * i)^}
	check(ok2 && v == 0 && info(0) == 1 && info(1) == 7 && info(2) == 2 && info(3) == 5 && info(4) == 2 && info(5) == 1, "c1: ReferSemaStatus by retail's layout")
	v, _ = iop.th_semap(12)
	check(v == neg(-iop.KE_ILLEGAL_CONTEXT), "c1: iReferSemaStatus on a thread is illegal")
	iop.iop_sched.intr = true
	v, _ = iop.th_semap(11)
	check(v == neg(-iop.KE_ILLEGAL_CONTEXT), "c1: ReferSemaStatus in a handler is illegal")
	iop.iop_u32(P + 0x40 + 16)^ = 0
	v, _ = iop.th_semap(12)
	check(v == 0 && info(4) == 2, "c1: iReferSemaStatus in a handler")
	iop.iop_sched.intr = false
	r[4] = semid + 100
	v, _ = iop.th_semap(11)
	check(v == neg(-iop.KE_UNKNOWN_SEMID), "c1: an unknown semaphore")

	set :: proc(core, mode, depth, delay, feedback: u32) -> u32 {
		for w, i in ([5]u32{core, mode, depth, delay, feedback}) {iop.iop_u32(P + 4 * u32(i))^ = w}
		r3000.state.r[4], r3000.state.r[5] = core, P
		v, _ := iop.libsd_fn(23)
		return v
	}
	get :: proc(core: u32) -> [5]u32 {
		r3000.state.r[4], r3000.state.r[5] = core, P + 0x40
		iop.libsd_fn(24)
		return {info(0), info(1), info(2), info(3), info(4)}
	}
	check(set(1, 7 | 0x100, 0x20001000, 40, 50) == 0 && get(1) == [5]u32{1, 7, 0x20001000, 40, 50}, "c1: an echo mode's attributes come back, the clear bit not")
	check(set(0, 3, 0x30003000, 40, 50) == 0 && get(0) == [5]u32{0, 3, 0x30003000, 0, 0}, "c1: other modes have no delay or feedback")
	check(get(1) == [5]u32{1, 7, 0x20001000, 40, 50}, "c1: per core")
	r[4] = 0x0b01
	v, _ = iop.libsd_fn(6)
	check(v == 0x1000, "c1: sceSdGetParam reads EVOLL")
	r[4] = 0x0c80
	v, _ = iop.libsd_fn(6)
	check(v == 0x3000, "c1: sceSdGetParam reads EVOLR, the id's other bits aside")
}

// Each thbase and thsemap call in the context retail's threadman allows and
// in the other: in a handler a thread's call gets KE_ILLEGAL_CONTEXT and
// changes nothing, as an i-variant does on a thread; QueryIntrContext says
// which context it is.
test_call_context :: proc() {
	fresh()
	s := &iop.iop_sched
	ill := neg(-iop.KE_ILLEGAL_CONTEXT)
	dormant := neg(-iop.KE_DORMANT)
	base :: proc(fno: u32, a0: u32 = 0) -> u32 {
		r3000.state.r[4] = a0
		v, ok := iop.th_base(fno)
		check(ok, "context: a served thbase call")
		return v
	}
	sema :: proc(fno: u32, a0: u32 = 0) -> u32 {
		r3000.state.r[4] = a0
		v, ok := iop.th_semap(fno)
		check(ok, "context: a served thsemap call")
		return v
	}
	query :: proc(stubs: u32) -> u32 {
		fnos := [?]u32{23}
		return lib_call(stubs, fnos[:], 23)
	}
	count :: proc(id: u32) -> i32 {
		for m in iop.iop_sched.semas {if m.id == id {return m.count}}
		return -1
	}

	a: Asm
	ie := imports(&a, "intrman", 23)
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("modq", &a, entry), "modq", nil)
	check(id > 0, "context: a module that imports QueryIntrContext loads")
	qs := module_base(id) + ie

	P :: 0x00040000
	for w, i in ([5]u32{0, 0, 0x1000, 0x800, 20}) {iop.iop_u32(P + 4 * u32(i))^ = w}
	for w, i in ([4]u32{0, 0, 1, 5}) {iop.iop_u32(P + 0x20 + 4 * u32(i))^ = w}
	check(query(qs) == 0, "context: QueryIntrContext on the loader")
	tid := base(4, P)
	semid := sema(4, P + 0x20)
	check(i32(tid) > 0 && i32(semid) > 0, "context: CreateThread and CreateSema on the loader")
	check(base(11, tid) == ill && base(26, tid) == ill, "context: iTerminateThread and iWakeupThread on a thread are illegal")
	check(sema(7, semid) == ill && count(semid) == 1, "context: iSignalSema on a thread is illegal and signals nothing")

	threads, semas := len(s.threads), len(s.semas)
	s.intr = true
	check(query(qs) == 1, "context: QueryIntrContext in a handler")
	for fno in ([11]u32{4, 5, 6, 7, 10, 16, 20, 24, 25, 33, 42}) {check(base(fno, tid) == ill, "context: a thread's thbase call in a handler is illegal")}
	for fno in ([5]u32{4, 5, 6, 8, 9}) {check(sema(fno, semid) == ill, "context: a thread's thsemap call in a handler is illegal")}
	t := iop.th_find(tid)
	check(len(s.threads) == threads && len(s.semas) == semas && t != nil && t.status == .Dormant, "context: a refused call makes, starts and deletes nothing")
	check(count(semid) == 1 && s.intr_stop == .None, "context: a refused wait or poll takes no count and stops no handler")
	check(base(11, tid) == dormant && base(26, tid) == dormant, "context: iTerminateThread and iWakeupThread run in a handler")
	check(sema(7, semid) == 0 && count(semid) == 2, "context: iSignalSema signals in a handler")
	s.intr = false

	check(sema(9, semid) == 0 && sema(8, semid) == 0 && count(semid) == 0, "context: PollSema and WaitSema take a count on the loader")
	check(sema(6, semid) == 0 && count(semid) == 1, "context: SignalSema on the loader")
	check(base(20) == 0 && base(25, tid) == dormant, "context: GetThreadId and WakeupThread run on the loader")
	check(base(5, tid) == 0 && sema(5, semid) == 0 && len(s.threads) == threads - 1 && len(s.semas) == semas - 1, "context: DeleteThread and DeleteSema on the loader")
}

// sceSifInit finds SIF set up, as at boot, and sceSifCheckInit says so.
// SetDma refuses more tags than retail's queue holds; DmaStat finds every
// transfer done.
test_sifman :: proc() {
	v5, ok5 := iop.sifman_fn(5)
	v29, ok29 := iop.sifman_fn(29)
	check(ok5 && v5 == 1 && ok29 && v29 == 1, "sifman: sceSifInit returns the flag set at boot, sceSifCheckInit it")
	dma :: proc(fno, a0, a1: u32) -> u32 {
		r3000.state.r[4], r3000.state.r[5] = a0, a1
		v, ok := iop.sifman_fn(fno)
		check(ok, "sifman: served")
		return v
	}
	check(dma(7, 0, iop.SIF_DMA_TAGS + 1) == 0, "sifman: SetDma of more tags than the queue holds sends nothing, 0")
	id := dma(7, 0, 0)
	check(id != 0 && dma(7, 0, 0xffffffff) != 0, "sifman: SetDma of 0 or fewer tags sends nothing, an id")
	check(dma(8, id, 0) == 0xffffffff && dma(8, 0, 0) == 0xffffffff, "sifman: DmaStat, done, the channel idle")
}

SIFMAN_FNOS := [?]u32{7, 32}

snap15: core.Snapshot
snap15_loaded: bool // not emulated state

// sceSifSetDmaIntr: the copy at once, as sceSifSetDma; the callback owed
// until its transfer's time is up, after those owed before it, and run at
// the tick then with a0 its arg as retail's SIF0 interrupt does, so a
// thread it signals runs after. One that sets another runs once per due.
test_sif_dma_intr :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	// "mods": a thread that waits on sem and counts its passes; a callback
	// that records a0, counts its calls and iSignalSemas sem; one that
	// waits; one that counts its calls and sets itself again.
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	ts := imports(&a, "thsemap", 4, 7, 8)
	sm := imports(&a, "sifman", ..SIFMAN_FNOS[:])
	d := at(&a) // callback calls, its last a0, thread passes, sem, th
	put(&a, 0, 0, 0, 0, 0)
	src := at(&a)
	put(&a, 0x11223344, 0x55667788, 0x99aabbcc, 0xddeeff00)
	dmat := at(&a) // {src, dest, size, attr}, filled in below
	put(&a, 0, 0, 0, 0)
	semp := at(&a)
	put(&a, 0, 0, 0, 64) // attr, option, initial, max
	rd := at(&a) // the calls of the one that sets itself again
	put(&a, 0)
	h := at(&a)
	prologue(&a)
	la(&a, T0, d)
	put(&a, 0xad040004) // sw a0, 4(t0)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, 0x8d04000c, 0) // lw a0, 12(t0); nop
	jal(&a, ts + 8)
	epilogue(&a)
	hb := at(&a)
	prologue(&a)
	call_word(&a, ts + 16, d + 12)
	epilogue(&a)
	hr := at(&a)
	prologue(&a)
	la(&a, T0, rd)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	la(&a, A0, dmat)
	li(&a, A1, 1)
	la(&a, A2, hr)
	put(&a, 0x24070000) // li a3, 0
	jal(&a, sm + 8)
	epilogue(&a)
	w := at(&a)
	call_word(&a, ts + 16, d + 12)
	la(&a, T0, d)
	put(&a, 0x8d090008, 0, 0x25290001, 0xad090008) // lw t1, 8(t0); nop; addiu t1, t1, 1; sw t1, 8(t0)
	put_rel(&a, 0x08000000 | w >> 2, 4) // j w
	put(&a, 0)
	tp := thread_param(&a, w, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, semp, d + 12)
	call_addr(&a, tb, tp, d + 16)
	call_word(&a, tb + 8, d + 16)
	li(&a, V0, 0)
	epilogue(&a)
	id, res := iop.iop_load(build_mod("mods", &a, entry), "mods", nil)
	b := module_base(id)
	word :: proc(b, d, i: u32) -> u32 {return iop.iop_u32(b + d + 4 * i)^}
	check(id > 0 && res == 0 && word(b, d, 2) == 0, "sifman 32: the module loads, its thread waits")
	EE_DEST :: 0x100000
	t := iop.iop_mem(b + dmat, 16)
	endian.put_u32(t[0:], .Little, b + src)
	endian.put_u32(t[4:], .Little, EE_DEST)
	endian.put_u32(t[8:], .Little, 16)
	call :: proc(b, sm, fno: u32, args: ..u32) -> u32 {
		fnos := SIFMAN_FNOS
		return lib_call(b + sm, fnos[:], fno, ..args)
	}
	s := &iop.iop_sifcmd

	r3000.state.cycles = 1000
	id7 := call(b, sm, 7, b + dmat, 1)
	copy(mem.ram_slice(EE_DEST, 16), make([]u8, 16, context.temp_allocator))
	id32 := call(b, sm, 32, b + dmat, 1, b + h, 0x55)
	check(id32 != 0 && id32 != id7 && string(mem.ram_slice(EE_DEST, 16)) == string(iop.iop_mem(b + src, 16)), "sifman 32: the copy is done at the call, a new id")
	now := max(cpu.state.cycles, r3000.state.cycles * iop.IOP_EE_RATIO)
	due := now + 16 * iop.SIF_DMA_CYCLES_PER_BYTE
	check(word(b, d, 0) == 0 && s.n_dma_cb == 1 && s.dma_cb[0].due == due && iop.sif_dma_next_ee() == due && iop.iop_wake_ee == due, "sifman 32: the callback is owed, not run, the wake when its bytes have crossed")
	iop.iop_tick(due - 1)
	check(word(b, d, 0) == 0 && s.n_dma_cb == 1, "sifman 32: not run before it is due")
	core.snap_op, core.snap_target = .Save, &snap15
	core.snap_yield()
	if !snap15_loaded {
		iop.iop_tick(iop.iop_wake_ee)
		check(word(b, d, 0) == 1 && s.n_dma_cb == 0, "sifman 32: the tick runs it")
		snap15_loaded = true
		core.snap_op, core.snap_target = .Load, &snap15
		core.snap_yield()
	}
	check(word(b, d, 0) == 0 && s.n_dma_cb == 1 && s.dma_cb[0] == {b + h, 0x55, due, id32}, "sifman 32: the load puts the owed callback back")
	iop.iop_tick(iop.iop_wake_ee)
	check(word(b, d, 0) == 1 && word(b, d, 1) == 0x55 && word(b, d, 2) == 1, "sifman 32: the callback gets its arg, the thread it signals runs after")
	check(s.n_dma_cb == 0 && iop.sif_dma_next_ee() == max(u64), "sifman 32: none owed, no wake")

	ok := true
	for i in 0 ..< iop.SIF_DMA_CBS {ok &&= call(b, sm, 32, b + dmat, 1, b + h, u32(i)) != 0}
	for c, i in s.dma_cb[1:] {ok &&= c.due == s.dma_cb[i].due + 16 * iop.SIF_DMA_CYCLES_PER_BYTE}
	check(ok && call(b, sm, 32, b + dmat, 1, b + h, 99) == 0, "sifman 32: one past the callbacks owed returns 0, each due after the one before")
	check(call(b, sm, 32, b + dmat, 1, 0, 0) != 0, "sifman 32: one with no callback is still sent")
	iop.iop_tick(s.dma_cb[iop.SIF_DMA_CBS - 1].due)
	check(word(b, d, 0) == 1 + iop.SIF_DMA_CBS && word(b, d, 1) == iop.SIF_DMA_CBS - 1 && word(b, d, 2) == 1 + iop.SIF_DMA_CBS, "sifman 32: all run first owed first, the thread passing for each")

	// Dues per entry: a short transfer, then a long one; each runs at its own.
	call(b, sm, 32, b + dmat, 1, b + h, 1)
	endian.put_u32(t[8:], .Little, 64)
	call(b, sm, 32, b + dmat, 1, b + h, 2)
	endian.put_u32(t[8:], .Little, 16)
	d1, d2 := s.dma_cb[0].due, s.dma_cb[1].due
	check(d2 == d1 + 64 * iop.SIF_DMA_CYCLES_PER_BYTE && iop.iop_wake_ee == d1, "sifman 32: each owed has its own due, the wake the first")
	iop.iop_tick(d1)
	check(word(b, d, 1) == 1 && s.n_dma_cb == 1 && iop.sif_dma_next_ee() == d2 && iop.iop_wake_ee == d2, "sifman 32: the tick runs only the one due, the wake moves to the next")
	iop.iop_tick(d2)
	check(word(b, d, 1) == 2 && s.n_dma_cb == 0, "sifman 32: the next runs at its own due")

	key := core.Compat_Key{.Iop_Sif_Intr, b + hb, 0}
	call(b, sm, 32, b + dmat, 1, b + hb, 0)
	call(b, sm, 32, b + dmat, 1, b + h, 7)
	iop.iop_tick(s.dma_cb[1].due)
	check(core.compat.calls[key].n == 0 && word(b, d, 1) == 7 && s.n_dma_cb == 0, "sifman 32: one that waits gets -100 and returns, no row, the next runs")

	// One whose transfer went to the EE's command buffer waits for that
	// packet's due there, here held back behind one queued later in EE time.
	ee_cycles := cpu.state.cycles
	cpu.state.cycles = 1_000_000
	iop.sif_send_raw(make([]u8, 16, context.temp_allocator))
	cpu.state.cycles = ee_cycles
	iop.sif.ee_buf = EE_DEST
	call(b, sm, 32, b + dmat, 1, b + h, 3)
	pkt := iop.sif.replies[len(iop.sif.replies) - 1].due
	check(pkt == 1_000_000 && s.dma_cb[0].due == pkt && iop.iop_wake_ee == pkt, "sifman 32: a callback for a transfer to ee_buf is due no earlier than its packet")
	iop.iop_tick(pkt - 1)
	check(word(b, d, 1) == 7 && s.n_dma_cb == 1, "sifman 32: not run before its packet is due")
	iop.iop_tick(pkt)
	check(word(b, d, 1) == 3 && s.n_dma_cb == 0, "sifman 32: run once its packet is due")
	iop.sif_drop_replies()
	iop.sif.ee_buf = 0

	// One that sets itself again, the IOP idle: it runs once per due, and
	// the next due is later, so the EE's time moves on between them.
	call(b, sm, 32, b + dmat, 1, b + hr, 0)
	w1 := iop.iop_wake_ee
	iop.iop_tick(w1)
	w2 := iop.iop_wake_ee
	check(word(b, rd, 0) == 1 && s.n_dma_cb == 1 && w2 > w1, "sifman 32: one that sets itself again runs once, its next due later")
	iop.iop_tick(w1)
	check(word(b, rd, 0) == 1, "sifman 32: a second tick at the same time runs nothing")
	iop.iop_tick(w2)
	check(word(b, rd, 0) == 2 && iop.iop_wake_ee > w2, "sifman 32: it runs again at its next due")
	fresh()
	check(iop.iop_sifcmd.n_dma_cb == 0, "sifman 32: the loader's reset clears the callbacks owed")
}

// sceSifDmaStat: 0 for the first transfer owed its callback, 1 for one owed
// behind it, -1 once the callback has run, and -1 for a plain sceSifSetDma
// id or one never handed out. A thread that polls it without blocking sees
// the transfer end: its slice is bounded, and the next tick runs the
// callback due before the thread goes on.
test_sif_dma_stat :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	// "modk": a callback that counts its calls and iSignalSemas sem; a
	// thread that waits on sem, then polls DmaStat of the id in its data
	// until it is done, counting the polls that found it not done.
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	ts := imports(&a, "thsemap", 4, 7, 8)
	sm := imports(&a, "sifman", 8)
	d := at(&a) // callback calls, polls not done, polls done, sem, th, id
	put(&a, 0, 0, 0, 0, 0, 0)
	src := at(&a)
	put(&a, 0x11223344, 0x55667788, 0x99aabbcc, 0xddeeff00)
	dmat := at(&a) // {src, dest, size, attr}, filled in below
	put(&a, 0, 0, 0, 0)
	semp := at(&a)
	put(&a, 0, 0, 0, 64) // attr, option, initial, max
	h := at(&a)
	prologue(&a)
	la(&a, T0, d)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, 0x8d04000c, 0) // lw a0, 12(t0); nop
	jal(&a, ts + 8)
	epilogue(&a)
	w := at(&a)
	call_word(&a, ts + 16, d + 12)
	poll := at(&a)
	lw_at(&a, A0, d + 20)
	jal(&a, sm)
	put(&a, 0x04400000, 0) // bltz v0, done; nop
	done := len(a.w) - 2
	la(&a, T0, d)
	put(&a, 0x8d090004, 0, 0x25290001, 0xad090004) // lw t1, 4(t0); nop; addiu t1, t1, 1; sw t1, 4(t0)
	put_rel(&a, 0x08000000 | poll >> 2, 4) // j poll
	put(&a, 0)
	branch_to(&a, done)
	la(&a, T0, d)
	put(&a, 0x8d090008, 0, 0x25290001, 0xad090008) // lw t1, 8(t0); nop; addiu t1, t1, 1; sw t1, 8(t0)
	put_rel(&a, 0x08000000 | w >> 2, 4) // j w
	put(&a, 0)
	tp := thread_param(&a, w, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, semp, d + 12)
	call_addr(&a, tb, tp, d + 16)
	call_word(&a, tb + 8, d + 16)
	li(&a, V0, 0)
	epilogue(&a)
	id, res := iop.iop_load(build_mod("modk", &a, entry), "modk", nil)
	b := module_base(id)
	word :: proc(b, d, i: u32) -> u32 {return iop.iop_u32(b + d + 4 * i)^}
	check(id > 0 && res == 0 && word(b, d, 2) == 0, "sifman 8: the module loads, its thread waits")
	EE_DEST :: 0x100000
	t := iop.iop_mem(b + dmat, 16)
	endian.put_u32(t[0:], .Little, b + src)
	endian.put_u32(t[4:], .Little, EE_DEST)
	// sifman's functions called as the IOP's code would, the registers
	// the call uses put back for the thread that owns them.
	fn :: proc(fno: u32, args: ..u32) -> u32 {
		saved := r3000.state.r
		defer r3000.state.r = saved
		for v, i in args {r3000.state.r[4 + i] = v}
		v, ok := iop.sifman_fn(fno)
		check(ok, "sifman 8: served")
		return v
	}
	DONE :: 0xffffffff
	s := &iop.iop_sifcmd

	r3000.state.cycles = 1000
	endian.put_u32(t[8:], .Little, 16)
	plain := fn(7, b + dmat, 1)
	none := fn(32, b + dmat, 1, 0, 0)
	first := fn(32, b + dmat, 1, b + h, 0)
	endian.put_u32(t[8:], .Little, 64)
	second := fn(32, b + dmat, 1, b + h, 0)
	check(s.n_dma_cb == 2 && first != second, "sifman 8: two transfers owed their callbacks, an id each")
	check(fn(8, first) == 0, "sifman 8: the first transfer owed its callback runs, 0")
	check(fn(8, second) == 1, "sifman 8: one owed behind it is queued, 1")
	check(fn(8, plain) == DONE && fn(8, none) == DONE, "sifman 8: a transfer with no callback is done when set, -1")
	check(fn(8, 0) == DONE && fn(8, second + 1) == DONE, "sifman 8: an id never handed out, -1")

	// The thread polls the second id from the first's callback on: it
	// finds it running, and done once the second's callback has run.
	iop.iop_u32(b + d + 20)^ = second
	d1, d2 := s.dma_cb[0].due, s.dma_cb[1].due
	iop.iop_tick(d1)
	check(word(b, d, 0) == 1 && fn(8, first) == DONE && fn(8, second) == 0, "sifman 8: its callback run, the first is done and the second runs")
	check(word(b, d, 1) > 0 && word(b, d, 2) == 0, "sifman 8: the thread polls the second and finds it running")
	for _ in 0 ..< 4 {
		if word(b, d, 2) != 0 {break}
		iop.iop_tick(max(iop.iop_wake_ee, d2))
	}
	check(word(b, d, 0) == 2 && word(b, d, 2) != 0 && fn(8, second) == DONE && s.n_dma_cb == 0, "sifman 8: the poll ends, the second's callback run while the thread never blocked")

	// The loader's reset drops the callbacks owed, so their ids are done.
	first = fn(32, b + dmat, 1, b + h, 0)
	second = fn(32, b + dmat, 1, b + h, 0)
	check(fn(8, first) == 0 && fn(8, second) == 1, "sifman 8: two owed again")
	fresh()
	check(fn(8, first) == DONE && fn(8, second) == DONE, "sifman 8: after the loader's reset no id reads as running")
}

// libsd's functions, in the order "modl" imports them.
LIBSD_FNOS := [?]u32{4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 16, 17, 18, 19, 20, 23, 25, 26, 27, 28, 29}

// "modl" as loaded: its base, the offsets of its libsd stubs, its data
// (handler calls, the handler's a0 and a1, thread passes, sem, th) and a
// stack for calls with arguments past a3.
sdm: struct {
	b, lsd, d, sp: u32,
}

// Calls libsd function fno through modl's stub, with args from a0 on.
sd_call :: proc(fno: u32, args: ..u32) -> u32 {
	r := &r3000.state.r
	sp := sdm.b + sdm.sp
	for v, i in args {
		if i < 4 {r[4 + i] = v} else {iop.iop_u32(sp + 16 + 4 * u32(i - 4))^ = v}
	}
	r[29] = sp
	for f, i in LIBSD_FNOS {
		if f == fno {return iop_call(sdm.b + sdm.lsd + 8 * u32(i))}
	}
	return 0xdeadbeef
}

// modl's data word i: 0 handler calls, 1 and 2 its last a0 and a1, 3 the
// thread's passes.
sd_word :: proc(i: u32) -> u32 {return iop.iop_u32(sdm.b + sdm.d + 4 * i)^}

snap4: core.Snapshot
snap4_loaded: bool // not emulated state
snap12: core.Snapshot
snap12_loaded: bool // not emulated state

// The host's mix per vblank follows the input clock, 800.8 samples a
// vblank at 59.94 Hz, so the mixed total never drifts from it.
test_vblank_samples :: proc() {
	span :: proc(v, frame: u64) -> int {return iop.span_samples((v - 1) * frame, v * frame)}
	F :: cpu.CYCLES_PER_FRAME
	want := [?]int{800, 801, 801, 801, 800, 801, 801, 801, 801, 800}
	for n, i in want {check(span(u64(i + 1), F) == n, "vblank_samples: 800 or 801, 800.8 on average")}
	sum: u64
	for v in u64(1) ..= 60000 {sum += u64(span(v, F))}
	check(sum == 60000 * cpu.CYCLES_PER_FRAME * iop.MIX_RATE / cpu.EE_CLOCK, "vblank_samples: 60000 vblanks mix the input clock's samples")
	check(sum == 48047998, "vblank_samples: 60000 vblanks, 1001 seconds less 2 samples")
	for v in u64(1) ..= 100 {check(span(v, cpu.CYCLES_PER_FRAME_PAL) == 960, "vblank_samples: 960 a PAL vblank")}
}

// A video mode's change to PAL: a timer counting lines keeps its count and
// compare at the new line, and a vblank handler's next edge is the kernel's.
test_video_pal :: proc() {
	fresh()
	fn :: proc(mod: string, fno: u32, args: ..u32) -> u32 {
		for v, i in args {r3000.state.r[4 + i] = v}
		v, _ := iop.hle_fn(mod, fno)
		return v
	}
	iop.ee_vblank_start, iop.ee_vblank_end = &vbl_start, &vbl_end
	defer {
		iop.ee_vblank_start, iop.ee_vblank_end = nil, nil
		cpu.video = cpu.VIDEO_NTSC
		fresh()
	}
	N, P :: u64(iop.TIMR_HLINE_CYCLES), u64(iop.TIMR_HLINE_CYCLES_PAL)
	C :: u64(1_000_000)
	r3000.state.cycles = C
	id := fn("timrman", 4, 4, 32, 1) // timer 3, on lines
	check(fn("timrman", 20, id, 100, 0x1000, 0) == 0 && fn("timrman", 22, id, 4, 0, 1) == 0 && fn("timrman", 23, id) == 0, "pal: a line timer runs")
	vbl_start, vbl_end = C * 8 + 1000, C * 8 + 2000
	check(fn("vblank", 8, 0, 0, 0x1000, 0) == 0 && iop.vbl_next_ee() == vbl_start, "pal: a vblank handler set")
	r3000.state.cycles = C + 40 * N
	vbl_start = r3000.state.cycles * 8 + 80_000
	vbl_end = vbl_start + cpu.VIDEO_PAL.blank
	cpu.video = cpu.VIDEO_PAL
	iop.iop_video_changed()
	check(fn("timrman", 10, id) == 40, "pal: the lines counted stay")
	check(iop.vbl_next_ee() == vbl_start, "pal: the handler's edge follows the kernel's")
	check(iop.tim_next_ee() == (C + 40 * N + 60 * P) * 8, "pal: the compare is 60 PAL lines on")
	r3000.state.cycles += 25 * P
	check(fn("timrman", 10, id) == 65, "pal: lines count at PAL's rate")
}

SD_HALF :: 0x1000 * cpu.EE_CLOCK / (48000 * 4) // EE cycles to move half of a 0x2000-byte buffer

test_fpool :: proc() {
	fresh()
	iop.th_init()
	fp :: proc(fno: u32, args: ..u32) -> u32 {
		for v, i in args {r3000.state.r[4 + i] = v}
		v, ok := iop.hle_fn("thfpool", fno)
		check(ok, fmt.tprintf("thfpool: fno %d served", fno))
		return v
	}
	ke :: proc(e: i32) -> u32 {return u32(e)}
	P :: 0x1f0000
	iop.iop_u32(P)^ = 0
	iop.iop_u32(P + 4)^ = 0
	iop.iop_u32(P + 8)^ = 6 // rounded up to 8
	iop.iop_u32(P + 12)^ = 3
	id := fp(4, P)
	check(id == 1, "thfpool: CreateFpl gives id 1")
	b0, b1, b2 := fp(7, id), fp(7, id), fp(7, id)
	check(b0 != 0 && b1 == b0 + 8 && b2 == b1 + 8, fmt.tprintf("thfpool: pAllocateFpl hands out the 3 blocks, 8 apart (%x %x %x)", b0, b1, b2))
	check(fp(7, id) == ke(-400), "thfpool: pAllocateFpl of an empty pool is KE_NO_MEMORY")
	check(fp(9, id, b1 + 4) == ke(-426) && fp(9, id, b2 + 8) == ke(-426), "thfpool: FreeFpl of no block of the pool is KE_ILLEGAL_MEMBLOCK")
	check(fp(9, id, b1) == 0 && fp(7, id) == b1, "thfpool: a freed block is the next one allocated")
	// A double free is refused, the head and a block further down alike,
	// and the list keeps no loop.
	INFO :: 0x1f0100
	free_n :: proc(id: u32) -> u32 {
		check(fp(11, id, INFO) == 0, "thfpool: ReferFplStatus served")
		return iop.iop_u32(INFO + 16)^
	}
	check(fp(9, id, b0) == 0 && fp(9, id, b2) == 0 && free_n(id) == 2, "thfpool: two blocks freed, 2 free")
	check(fp(9, id, b2) == ke(-426) && fp(9, id, b0) == ke(-426), "thfpool: FreeFpl of a block already free is KE_ILLEGAL_MEMBLOCK")
	check(free_n(id) == 2 && iop.iop_u32(INFO + 8)^ == 8 && iop.iop_u32(INFO + 12)^ == 3 && iop.iop_u32(INFO + 20)^ == 0, "thfpool: ReferFplStatus: block size 8, 3 blocks, 2 free, no waiters")
	check(fp(12, id, INFO) == ke(-100), "thfpool: iReferFplStatus off a handler is KE_ILLEGAL_CONTEXT")
	// A guest write to the free head (b2, linking to b0) breaks the list:
	// an address outside the pool, then one inside it off a block's start.
	// The allocation is refused and the pool is left as it was.
	iop.iop_u32(b2)^ = 0x100
	check(fp(7, id) == ke(-400) && iop.iop_u32(b2)^ == 0x100 && iop.iop_sched.fpls[0].free == b2, "thfpool: a link outside the pool is KE_NO_MEMORY; the free head stays")
	iop.iop_u32(b2)^ = b0 + 4
	check(fp(7, id) == ke(-400) && free_n(id) == 1, "thfpool: a link off a block's start is KE_NO_MEMORY; the walk stops there")
	iop.iop_u32(b2)^ = b0
	check(fp(7, id) == b2 && fp(7, id) == b0 && fp(7, id) == ke(-400), "thfpool: the link mended, both blocks handed out")
	check(fp(7, 9) == ke(-412) && fp(9, 9, b0) == ke(-412) && fp(5, 9) == ke(-412), "thfpool: an unknown id is KE_UNKNOWN_FPLID")
	check(fp(8, id) == ke(-100), "thfpool: ipAllocateFpl off a handler is KE_ILLEGAL_CONTEXT")
	iop.iop_u32(P)^ = 0x2
	check(fp(4, P) == ke(-401), "thfpool: CreateFpl refuses an attr bit retail lacks")
	iop.iop_u32(P)^ = 0
	iop.iop_u32(P + 12)^ = 0
	check(fp(4, P) == ke(-427), "thfpool: CreateFpl of no blocks is KE_ILLEGAL_MEMSIZE")
	iop.iop_u32(P + 8)^, iop.iop_u32(P + 12)^ = 0x100000, 4
	check(fp(4, P) == ke(-400), "thfpool: CreateFpl bigger than free memory is KE_NO_MEMORY")
	// A block size within 3 of 2^32 would round to 0 bytes.
	for sz in ([?]u32{0xfffffffd, 0xffffffff, iop.IOP_RAM_SIZE + 1}) {
		iop.iop_u32(P + 8)^, iop.iop_u32(P + 12)^ = sz, 1
		check(fp(4, P) == ke(-400), fmt.tprintf("thfpool: CreateFpl of block size %x is KE_NO_MEMORY", sz))
	}
	check(len(iop.iop_sched.fpls) == 1, "thfpool: no pool made by the refused creates")
	// A failed load's undo drops the pools made since its mark, not before.
	iop.iop_u32(P + 8)^, iop.iop_u32(P + 12)^ = 16, 2
	m := iop.th_mark()
	id2 := fp(4, P)
	id3 := fp(4, P)
	check(id2 == id + 1 && id3 == id + 2 && len(iop.iop_sched.fpls) == 3, "thfpool: two pools made after the mark")
	iop.th_undo(m)
	check(len(iop.iop_sched.fpls) == 1 && iop.iop_sched.fpls[0].id == id, "thfpool: th_undo drops the pools made since the mark")
	check(fp(7, id2) == ke(-412), "thfpool: an undone pool's id is unknown")
	// AllocateFpl's waiters: the freed block goes to the first, by priority
	// under the attribute; DeleteFpl wakes the rest.
	iop.iop_u32(P)^ = 1
	idw := fp(4, P)
	w0, w1 := fp(6, idw), fp(6, idw)
	check(w1 == w0 + 16, "thfpool: AllocateFpl gives a free block at once")
	ta := pool_waits(.Fpl, idw)
	tb := pool_waits(.Fpl, idw, prio = 5)
	check(fp(11, idw, INFO) == 0 && iop.iop_u32(INFO + 20)^ == 2, "thfpool: two waiters counted")
	check(fp(9, idw, w1) == 0 && iop.th_find(tb).status == .Ready && iop.th_find(tb).wake == w1 && iop.th_find(ta).status == .Fpl, "thfpool: a freed block goes to the better waiter")
	check(free_n(idw) == 0, "thfpool: and not back on the list")
	check(fp(5, idw) == 0 && iop.th_find(ta).status == .Ready && iop.th_find(ta).wake == ke(-425), "thfpool: DeleteFpl wakes a waiter with KE_WAIT_DELETE")
	_, total0 := iop.sys_free_sizes()
	check(fp(5, id) == 0 && len(iop.iop_sched.fpls) == 0, "thfpool: DeleteFpl drops the pool")
	_, total1 := iop.sys_free_sizes()
	check(total1 > total0, fmt.tprintf("thfpool: DeleteFpl gives its memory back (%d -> %d)", total0, total1))
}

// A blocking AllocateFpl or AllocateVpl in thread context: a thread stands
// as the running one while the loader calls, then as the waiter the call
// makes of it, which is what the pools look for.
pool_waits :: proc(status: iop.Th_Status, pool: u32, size: u32 = 0, prio: u32 = 10) -> u32 {
	t := iop.th_new(0x1000, 0x2000, 0x100, 0, prio)
	t.status, t.sema, t.pool_size, t.seq = status, pool, size, i64(t.id)
	return t.id
}

// thvpool, against what the console gave the vpool programs of ps2autotests:
// a pool's sizes, what an allocation takes, the refusals; then blocks freed
// and joined, the waiters served, and the pool gone.
// The calls a game's module may make beside the ones the tests of each
// library cover: cdvdman's streams, seek and addresses, modload by a file's
// name, sysmem's queries, sifman's flags, timrman's counter and compare,
// stdio's file calls and thbase's i-variants.
test_iop_more :: proc() {
	dir, err := os.make_directory_temp("", "ps_iop_more_*", context.allocator)
	if err != nil {
		check(false, "iop more: no temp directory")
		return
	}
	defer os.remove_all(dir)
	img := make([]u8, 5 * SECTOR)
	for &x, i in img {x = u8(i / SECTOR + 1)}
	_ = os.write_entire_file(fmt.tprintf("%s/DATA.BIN", dir), img)
	_ = os.write_entire_file(fmt.tprintf("%s/INNER.IRX", dir), mod_inner("inner", false, 0))
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	iop.th_init()
	defer iop.th_init()
	saved := iop.disc_dir
	defer iop.disc_dir = saved
	iop.disc_dir = dir
	fn :: proc(lib: string, fno: u32, args: ..u32) -> u32 {
		for v, i in args {r3000.state.r[4 + i] = v}
		v, ok := iop.hle_fn(lib, fno)
		check(ok, fmt.tprintf("%s: fno %d served", lib, fno))
		return v
	}
	ke :: proc(e: i32) -> u32 {return u32(e)}
	w :: proc(at: u32) -> u32 {return iop.iop_u32(at)^}
	str :: proc(at: u32, s: string) -> u32 {
		copy(iop.iop_ram[at:], s)
		iop.iop_ram[at + u32(len(s))] = 0
		return at
	}
	NAME, OUT, BUF :: 0x1f0000, 0x1f0100, 0x1e0000

	// Minute, second and sector, BCD, of sector n + 150.
	for c in ([?][2]u32{{0, 0x000200}, {74, 0x740200}, {75, 0x000300}, {4350, 0x000001}, {271_000, 0x251560}}) {
		check(fn("cdvdman", 17, c[0], OUT) == OUT && w(OUT) & 0xffffff == c[1], fmt.tprintf("cdvdman: sceCdIntToPos(%d) gives %06x", c[0], w(OUT) & 0xffffff))
		check(fn("cdvdman", 16, OUT) == c[0], fmt.tprintf("cdvdman: sceCdPosToInt of sector %d", c[0]))
	}
	check(fn("cdvdman", 10, OUT, str(NAME, "\\DATA.BIN;1")) == 1, "cdvdman: DATA.BIN found")
	lsn := w(OUT)
	check(fn("cdvdman", 57, 1, BUF, 0, OUT) == 0, "cdvdman: sceCdStRead with no stream reads nothing")
	check(fn("cdvdman", 56, 64, 4, BUF) == 1 && fn("cdvdman", 60) == 0, "cdvdman: sceCdStInit, no stream runs")
	check(fn("cdvdman", 59, lsn, 0) == 1 && fn("cdvdman", 60) == 64, "cdvdman: sceCdStStart, the ring full")
	iop.iop_u32(OUT)^ = 0xff
	check(fn("cdvdman", 57, 2, BUF, 1, OUT) == 2 && w(OUT) == 0, "cdvdman: sceCdStRead gives the two sectors asked for")
	check(w(BUF) == 0x01010101 && w(BUF + SECTOR) == 0x02020202, "cdvdman: the stream's first two sectors")
	check(fn("cdvdman", 57, 1, BUF, 1, OUT) == 1 && w(BUF) == 0x03030303, "cdvdman: the next read goes on")
	check(fn("cdvdman", 58, lsn + 4) == 1 && fn("cdvdman", 57, 1, BUF, 1, 0) == 1 && w(BUF) == 0x05050505, "cdvdman: sceCdStSeek moves the stream")
	check(fn("cdvdman", 67) == 1 && fn("cdvdman", 68) == 1 && fn("cdvdman", 61) == 1 && fn("cdvdman", 60) == 0, "cdvdman: the stream pauses, goes on and stops")
	check(fn("cdvdman", 7, lsn) == 1 && fn("cdvdman", 21) == 1, "cdvdman: sceCdSeek is taken, no command left running")

	// A module by its file's name, not started; what modload says of it.
	check(fn("modload", 6, str(NAME, "cdrom0:\\NONE.IRX;1")) == ke(-203), "modload: LoadModule of no file is KE_NOFILE")
	id := fn("modload", 6, str(NAME, "cdrom0:\\INNER.IRX;1"))
	base := module_base(i32(id))
	check(i32(id) > 0 && base != 0, "modload: LoadModule links the disc's file")
	check(fn("modload", 17, id, BUF) == 0 && string(cstring(&iop.iop_ram[BUF])) == "inner" && w(BUF + 60) == id && w(BUF + 72) == base, "modload: ReferModuleStatus")
	check(fn("modload", 17, 999, BUF) == ke(-202), "modload: ReferModuleStatus of no module")
	check(fn("modload", 23, base + 4) == id && fn("modload", 23, 0x1fffff) == ke(-202), "modload: SearchModuleByAddress")
	check(fn("sysmem", 9, base + 4) == base && fn("sysmem", 10, base + 4) >= 0x100, "sysmem: the block a module is in")

	// The same from the EE: LOADFILE's searches and its reads and writes of
	// IOP memory, and the IOP heap server's load of a file.
	ee :: proc(sid, fno: u32, words: []u32, s := "", s_at := 0) -> u32 {
		buf: [0x200]u8
		w := ([^]u32)(raw_data(buf[:]))
		copy(w[:len(words)], words)
		copy(buf[s_at:], s)
		check(iop.sif.servers[sid](fno, buf[:], 0x200), fmt.tprintf("rpc %08x fno %d served", sid, fno))
		return w[0]
	}
	check(ee(0x80000006, 9, {}, "inner", 8) == id && ee(0x80000006, 9, {}, "none", 8) == ke(-202), "loadfile: SearchModuleByName")
	check(ee(0x80000006, 10, {base + 4}) == id && ee(0x80000006, 10, {0x1fffff}) == ke(-202), "loadfile: SearchModuleByAddress")
	iop.iop_u32(OUT)^ = 0x11223344
	check(ee(0x80000006, 2, {OUT, 0, 0xffffffaa}) == 0 && w(OUT) == 0x112233aa, "loadfile: a byte set")
	check(ee(0x80000006, 2, {OUT + 2, 1, 0xffffbbcc}) == 0 && w(OUT) == 0xbbcc33aa, "loadfile: a halfword set")
	check(ee(0x80000006, 3, {OUT, 0}) == 0xaa && ee(0x80000006, 3, {OUT + 2, 1}) == 0xbbcc && ee(0x80000006, 3, {OUT, 2}) == 0xbbcc33aa, "loadfile: values read")
	check(ee(0x80000003, 3, {BUF}, "cdrom0:\\DATA.BIN;1", 4) == 0 && w(BUF) == 0x01010101 && w(BUF + 5 * SECTOR - 4) == 0x05050505, "iop heap: a file loaded")
	check(ee(0x80000003, 3, {BUF}, "cdrom0:\\NONE.BIN;1", 4) == 0xffffffff, "iop heap: no such file, -1")
	check(fn("modload", 21, id) == id && module_base(i32(id)) == 0, "modload: UnloadModule")
	check(fn("sysmem", 9, base + 4) & 0x80000000 != 0 && fn("sysmem", 9, 0xffffff00) == ke(-1), "sysmem: a free block, an address past RAM")

	// The SIF's flags: the IOP's writes clear the EE's and set its own.
	was := fn("sifman", 23)
	check(fn("sifman", 24, 0x100) == was | 0x100 && iop.sif_reg_get(4) == was | 0x100, "sifman: sceSifSetSMFlag sets bits the EE sees")
	iop.sif_reg_set(3, 0x30000)
	check(fn("sifman", 21) & 0x30000 == 0x30000 && fn("sifman", 22, 0x10000) & 0x30000 == 0x20000, "sifman: sceSifSetMSFlag clears bits")
	check(fn("sifcmd", 7, 5, 0x1234) == 0 && fn("sifcmd", 6, 5) == 0x1234, "sifcmd: sceSifSetSreg")

	t := fn("timrman", 4, 1, 32, 1)
	check(fn("timrman", 5, 1, 32, 0x10, 0x10) == ke(-150), "timrman: ReferHardTimer with none running")
	check(fn("timrman", 17, t) == 0 && fn("timrman", 7, t, 0x10) == 0 && fn("timrman", 17, t) == 0x10, "timrman: GetTimerMode")
	check(fn("timrman", 5, 1, 32, 0x10, 0x10) == t && fn("timrman", 6, t) == 0, "timrman: ReferHardTimer finds the running one")
	check(fn("timrman", 11, t, 5000) == 0 && fn("timrman", 12, t) == 5000, "timrman: GetTimerCompare")
	r3000.state.cycles += 10_000
	check(fn("timrman", 9, t, 700) == 0 && fn("timrman", 10, t) == 700, "timrman: SetTimerCounter")
	r3000.state.cycles += 50
	check(fn("timrman", 10, t) == 750, "timrman: the counter goes on from it")

	@(static) text: [64]u8
	@(static) n: int
	iop.stdio_hook = proc(s: string) {n += copy(text[n:], s)}
	defer iop.stdio_hook = nil
	fn("stdio", 6, 'a')
	fn("stdio", 12, str(NAME, "bc"), 1)
	fn("stdio", 9, 1, str(NAME, "%d."), 42)
	check(string(text[:n]) == "abc42.", "stdio: putchar, fdputs and fdprintf")
	check(fn("ioman", 7, 1, NAME, 3) == 3 && fn("ioman", 7, 9, NAME, 3) == ke(-9), "ioman: write to the text output, to no file")
	check(fn("ioman", 16, str(NAME, "cdrom0:\\DATA.BIN;1"), BUF) == 0 && w(BUF + 8) == 5 * SECTOR, "ioman: getstat")
	check(fn("thbase", 44, BUF, 64) == 0 && w(BUF + 4) == 32 && fn("thbase", 44, BUF, 32) == ke(-1), "thbase: ReferSystemStatus")
	check(fn("thbase", 17, 200) == ke(-403) && fn("thbase", 17, 20) == 0, "thbase: iRotateThreadReadyQueue")
	h := fn("heaplib", 4, 0x800, 0)
	check(fn("heaplib", 8, h) >= 0x800 && fn("heaplib", 5, h) == 0, "heaplib: HeapTotalFreeSize")
}

test_vpool :: proc() {
	fresh()
	iop.th_init()
	defer iop.th_init()
	vp :: proc(fno: u32, args: ..u32) -> u32 {
		for v, i in args {r3000.state.r[4 + i] = v}
		v, ok := iop.hle_fn("thvpool", fno)
		check(ok, fmt.tprintf("thvpool: fno %d served", fno))
		return v
	}
	ke :: proc(e: i32) -> u32 {return u32(e)}
	P, INFO :: 0x1f0000, 0x1f0100
	param :: proc(attr, size: u32) -> u32 {
		for v, i in ([3]u32{attr, 0x1234, size}) {iop.iop_u32(P + 4 * u32(i))^ = v}
		return P
	}
	info :: proc(id: u32) -> (r: [5]u32) {
		check(vp(11, id, INFO) == 0, "thvpool: ReferVplStatus served")
		for &v, i in r {v = iop.iop_u32(INFO + 4 * u32(i))^}
		return
	}
	free :: proc(id: u32) -> u32 {return info(id)[3]}
	big := vp(4, param(0x200, 0x2000))
	check(big > 0 && info(big) == {0x200, 0x1234, 8152, 8152, 0}, "thvpool: a pool of 0x2000 bytes has 8152 to give")
	check(vp(4, param(2, 0x2000)) == ke(-401) && vp(4, param(0, 0)) == ke(-427), "thvpool: an attr bit retail lacks, no size")
	for size in ([2]u32{0x40000000, 0x80000000}) {
		id := vp(4, param(0x200, size))
		check(id > 0 && info(id) == {0x200, 0x1234, ke(-4), ke(-4), 0}, "thvpool: a pool sysmem has no room for is made, its sizes -4")
		check(vp(7, id, 8) == ke(-427) && vp(5, id) == 0, "thvpool: nothing comes from it")
	}
	id := vp(4, param(0, 0x1000))
	for c in ([?][3]u32{{128, 0, 3920}, {129, 0, 3912}, {136, 0, 3912}, {137, 0, 3904}, {2048, 0, 2000}, {4096, ke(-427), 4056}, {ke(-1), 0, 4048}, {ke(-5), 0, 4048}, {ke(-8), ke(-400), 4056}, {ke(-128), ke(-400), 4056}, {0, ke(-427), 4056}}) {
		b := vp(7, id, c[0])
		check((b == c[1] || c[1] == 0 && i32(b) > 0) && free(id) == c[2], fmt.tprintf("thvpool: %d bytes give %d, %d free", i32(c[0]), i32(b), free(id)))
		if i32(b) > 0 {check(vp(9, id, b) == 0 && free(id) == 4056, "thvpool: freed, all is free again")}
	}
	check(vp(7, 99, 8) == ke(-411) && vp(9, 99, 8) == ke(-411) && vp(5, 99) == ke(-411) && vp(11, 99, INFO) == ke(-411), "thvpool: an unknown id is KE_UNKNOWN_VPLID")
	check(vp(8, id, 8) == ke(-100) && vp(12, id, INFO) == ke(-100), "thvpool: the i-calls off a handler are KE_ILLEGAL_CONTEXT")
	// Four blocks, freed so that each joins the free one before, after, both.
	b: [4]u32
	for &x in b {x = vp(7, id, 1000)}
	check(b[3] != 0 && b[0] % 8 == 0 && b[0] == b[1] + 1008 && b[1] == b[2] + 1008, "thvpool: blocks 8 bytes of header apart, the last bytes first")
	check(vp(7, id, 100) == ke(-400) && free(id) == 24, "thvpool: no room left")
	check(vp(9, id, b[1] + 8) == ke(-1) && vp(9, id, b[1]) == 0 && vp(9, id, b[1]) == ke(-1), "thvpool: FreeVpl of no block in use is refused")
	check(vp(9, id, b[2]) == 0 && vp(7, id, 2008) == b[2], "thvpool: a block freed before a free one is one block with it")
	check(vp(9, id, b[2]) == 0 && vp(9, id, b[0]) == 0 && vp(9, id, b[3]) == 0 && free(id) == 4056, "thvpool: all freed")
	all := vp(7, id, 4048)
	check(i32(all) > 0 && free(id) == 0, "thvpool: and joined to one")
	// Its waiters: first come, one a free, when its size fits.
	t1 := pool_waits(.Vpl, id, 4048)
	t2 := pool_waits(.Vpl, id, 8, prio = 5)
	check(info(id)[4] == 2, "thvpool: two waiters counted")
	check(vp(9, id, all) == 0, "thvpool: the block freed")
	w1, w2 := iop.th_find(t1), iop.th_find(t2)
	check(w1.status == .Ready && w1.wake == all && w2.status == .Vpl && free(id) == 0, "thvpool: the first waiter has it")
	check(vp(5, id) == 0 && w2.status == .Ready && w2.wake == ke(-425), "thvpool: DeleteVpl wakes the other with KE_WAIT_DELETE")
	m := iop.th_mark()
	_ = vp(4, param(0, 0x100))
	iop.th_undo(m)
	check(len(iop.iop_sched.vpls) == 1 && iop.iop_sched.vpls[0].id == big, "thvpool: th_undo drops the pools made since the mark")
	_, total0 := iop.sys_free_sizes()
	check(vp(5, big) == 0 && len(iop.iop_sched.vpls) == 0, "thvpool: DeleteVpl drops the pool")
	_, total1 := iop.sys_free_sizes()
	check(total1 >= total0 + 0x2000, "thvpool: and gives its memory back")
}

// A handler on a vblank interrupt's own line (RegisterIntrHandler 0, 11):
// run at that edge with its argument once the line is on, again while it
// returns nonzero, and refused where another handler is.
test_vblank_line :: proc() {
	fresh()
	H, D :: 0x120000, 0x121000
	start0, end0 := iop.ee_vblank_start, iop.ee_vblank_end
	defer iop.ee_vblank_start, iop.ee_vblank_end = start0, end0
	F :: u64(cpu.CYCLES_PER_FRAME)
	now := r3000.state.cycles * 8
	vbl_start, vbl_end = now + 1000 * 8, now + 9000 * 8
	iop.ee_vblank_start, iop.ee_vblank_end = &vbl_start, &vbl_end
	call :: proc(fno: u32, args: ..u32) -> u32 {
		for v, i in args {r3000.state.r[4 + i] = v}
		v, ok := iop.hle_fn("intrman", fno)
		check(ok, fmt.tprintf("intrman: fno %d served", fno))
		return v
	}
	// *(D) = a0; v0 = *(D + 4)
	for w, i in ([?]u32{0x3c080012, 0x35081000, 0xad040000, 0x8d020004, 0x03e00008, 0}) {iop.iop_u32(H + 4 * u32(i))^ = w}
	iop.iop_u32(D)^, iop.iop_u32(D + 4)^ = 0, 1
	check(call(4, 0, 0, 0, 0) == 0 && call(4, 0, 0, 0, 0) == 0, "vblank line: a null handler registers, twice")
	check(call(4, 0, 0x7fffffff, H, 0xaaaa) == 0 && call(4, 0, 0, H, 0xbbbb) == u32(0xffffff98) && call(4, 0, 0, 0, 0) == u32(0xffffff98), "vblank line: one handler a line, any mode")
	check(call(4, ~u32(0), 0, H, 0) == u32(0xffffff9b), "vblank line: no such line")
	check(iop.vbl_next_ee() == max(u64), "vblank line: not due before EnableIntr")
	_ = call(6, 0)
	check(iop.vbl_next_ee() == vbl_start, "vblank line: due at the kernel's next start")
	r3000.state.cycles = vbl_start / 8
	iop.vbl_intr_run()
	check(iop.iop_u32(D)^ == 0xaaaa, "vblank line: run with its argument")
	check(iop.vbl_next_ee() == (vbl_start + F + 7) / 8 * 8, "vblank line: next a frame on")
	iop.iop_u32(D)^, iop.iop_u32(D + 4)^ = 0, 0
	r3000.state.cycles += F / 8 + 1
	iop.vbl_intr_run()
	check(iop.iop_u32(D)^ == 0xaaaa && iop.vbl_next_ee() == max(u64), "vblank line: a return of 0 turns the line off")
	check(call(5, 0) == 0 && call(5, 0) == u32(0xffffff97), "vblank line: released once")
	fresh()
}

test_libsd :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	// "modl": a thread that waits on sem and counts its passes; a handler
	// that records a0, a1, counts its calls and signals sem.
	a: Asm
	tb := imports(&a, "thbase", 4, 6)
	ts := imports(&a, "thsemap", 4, 7, 8)
	lsd := imports(&a, "libsd", ..LIBSD_FNOS[:])
	d := at(&a)
	put(&a, 0, 0, 0, 0, 0, 0)
	sp := at(&a)
	for _ in 0 ..< 16 {put(&a, 0)}
	adp := at(&a) // two ADPCM blocks of 0x7000s, the second end and repeat
	put(&a, 0x77770000, 0x77777777, 0x77777777, 0x77777777, 0x77770300, 0x77777777, 0x77777777, 0x77777777)
	rd := at(&a)
	for _ in 0 ..< 8 {put(&a, 0)}
	semp := sema_param(&a, 0, 0)
	h := at(&a)
	prologue(&a)
	la(&a, T0, d)
	put(&a, 0xad040004, 0xad050008) // sw a0, 4(t0); sw a1, 8(t0)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, 0x8d040010, 0) // lw a0, 16(t0); nop
	jal(&a, ts + 8)
	epilogue(&a)
	w := at(&a)
	call_word(&a, ts + 16, d + 16)
	la(&a, T0, d)
	put(&a, 0x8d09000c, 0, 0x25290001, 0xad09000c) // lw t1, 12(t0); nop; addiu t1, t1, 1; sw t1, 12(t0)
	put_rel(&a, 0x08000000 | w >> 2, 4) // j w
	put(&a, 0)
	tp := thread_param(&a, w, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, semp, d + 16)
	call_addr(&a, tb, tp, d + 20)
	call_word(&a, tb + 8, d + 20)
	li(&a, V0, 0)
	epilogue(&a)
	buf := at(&a) // 0x2000 bytes for block transfers
	for _ in 0 ..< 0x800 {put(&a, 0)}
	base := coroutines()
	id, res := iop.iop_load(build_mod("modl", &a, entry), "modl", nil)
	sdm = {module_base(id), lsd, d, sp}
	b := sdm.b
	check(id > 0 && res == 0 && sd_word(3) == 0 && coroutines() == base + 1, "libsd: the module loads, its thread waits")
	check(sd_call(4, 0) == 0, "libsd: sceSdInit")

	// After sceSdInit every voice rests stopped on its block at 0x5000,
	// looping on itself: the IRQ enabled on both cores at IRQA 0, nothing
	// keyed, no voice raises it.
	sd_call(9, 0x1f00, 0)
	sd_call(9, 0x1f01, 0)
	sd_call(11, 0x4, 1)
	sd_call(11, 0x5, 1)
	iop.spu_mix(make([]i32, 64, context.temp_allocator))
	check(iop.iop_sd.pending == 0 && sd_call(10, 0x2244) == 0x5000 && sd_call(10, 0x2240 | 1 | 23 << 1) == 0x5000, "libsd: after sceSdInit, the IRQ enabled at IRQA 0 with nothing keyed, no voice raises it")
	sd_call(11, 0x4, 0)
	sd_call(11, 0x5, 0)

	// sceSdNote2Pitch(center note, center fine, note, fine): 0x1000 at the
	// center, by semitones and 128ths of one, doubling per octave up to two;
	// further up it stays at two octaves'. Values as retail libsd 1.5 gives.
	pitches := [?][5]u32 {
		{12, 0, 12, 0, 0x1000},
		{60, 0, 60, 0, 0x1000},
		{12, 0, 24, 0, 0x2000},
		{12, 0, 0, 0, 0x800},
		{60, 0, 48, 0, 0x800},
		{12, 0, 36, 0, 0x4000},
		{12, 0, 47, 0, 0x78d0},
		{12, 0, 13, 0, 0x10f4},
		{12, 0, 11, 0, 0xf1a},
		{12, 0, 12, 64, 0x1078},
		{12, 0, 12, 0xffffffc0, 0xf8b}, // fine -64
		{12, 0, 23, 127, 0x1ffc}, // under the octave by a 128th
		{0, 0, 12, 0xffffffff, 0x1ffc}, // under it from above, the fine borrowing
		{12, 0, 11, 0xffffffff, 0xf18},
		{60, 0, 61, 0xffffff9c, 0x1034}, // fine -100
		{12, 5, 12, 0xfffffffb, 0x1000}, // the fines cancel
		{12, 0, 12, 0xffffff80, 0xf1a}, // fine -128, a whole semitone down
		{12, 0x7fff, 12, 0x7fff, 0x6580}, // the fines' semitones move the note
		{12, 0, 0xffff, 0, 0x78d}, // notes as 16 bits: 13 under
		{12, 0, 0x7fff, 0, 0x5fe4}, // far up, shifted by the low 5 bits
		{12, 0, 0x8000, 0, 0x6597},
		{12, 0, 0x7ff0, 0xffffffff, 0x5098},
	}
	for p in pitches {
		v := sd_call(13, p[0], p[1], p[2], p[3])
		check(v == p[4], fmt.tprintf("libsd: sceSdNote2Pitch(%d, %d, %x, %d) is %x, got %x", p[0], i32(p[1]), p[2], i32(p[3]), p[4], v))
	}
	sd_rows := core.compat.calls[core.Compat_Key{.Iop_Sd, 0xff7f, 13}].n
	check(sd_call(13, 12, 0, 12, 0xffffff7f) == 0, "libsd: a fine under -128 off a semitone, past retail's tables, is 0")
	check(core.compat.calls[core.Compat_Key{.Iop_Sd, 0xff7f, 13}].n == sd_rows + 1, "libsd: and a row")

	// A block transfer plays its buffer in the ADMA layout: per 1024 bytes,
	// 256 left samples then 256 right, at its core's BVOL. Looping, it wraps
	// to the start. BVOL -0x8000 negates exactly.
	pcm := iop.iop_mem(b + buf, 2048)
	for k in 0 ..< 2 {
		for j in 0 ..< 256 {
			v := u16(k * 256 + j + 1)
			endian.put_u16(pcm[k * 1024 + j * 2:], .Little, v)
			endian.put_u16(pcm[k * 1024 + 512 + j * 2:], .Little, ~v + 1)
		}
	}
	cpu.state.cycles = 1000
	sd_call(5, 0x0f00, 0x8000)
	sd_call(5, 0x1000, 0x8000)
	check(sd_call(18, 0, 0x10, b + buf, 2048, 0) == 0, "libsd: a looping block transfer starts")
	check(iop.iop_wake_ee == max(u64), "libsd: a block transfer with no handler adds no wake")
	out := make([]i32, 2 * 600, context.temp_allocator)
	iop.spu_mix(out)
	played := true
	for n in 0 ..< 600 {
		v := i32(n % 512 + 1)
		played &&= out[2 * n] == -v && out[2 * n + 1] == v
	}
	check(played, "libsd: the block plays de-interleaved, wrapping, at BVOL")
	iop.iop_tick(1000 + 4 * SD_HALF)
	check(sd_word(0) == 0, "libsd: a block's crossings run no handler while it has none")
	sd_call(18, 0, 2)
	for &x in out {x = 0}
	iop.spu_mix(out)
	check(out[0] == 0, "libsd: a stopped block is silent")
	sd_call(5, 0x0f00, 0)
	sd_call(5, 0x1000, 0)
	sd_call(18, 0, 0x10, b + buf, 2048, 0)
	for &x in out {x = 0}
	iop.spu_mix(out)
	check(out[0] == 0 && out[1] == 0, "libsd: a block plays nothing at BVOL 0")
	sd_call(18, 0, 2)

	// A transfer handler runs at each half of a block transfer's buffer,
	// with a0 the channel and a1 its argument, and the thread it signals
	// runs after it. Taken after a snapshot, whose load drops the handler
	// coroutine made since.
	check(sd_call(26, 1, b + h, 7) == 0, "libsd: SetTransIntrHandler returns the previous handler, none")
	check(sd_call(28, 1) == 7 && sd_call(28, 0) == 0, "libsd: GetTransIntrHandlerArgument is the channel's argument 26 set")
	check(sd_call(28, 2) == 0 && core.compat.calls[{.Iop_Sd, 2, 28}].n == 1, "libsd: GetTransIntrHandlerArgument of a channel past 1 is 0 and a row")
	C0 :: 5000
	cpu.state.cycles = C0
	sd_call(18, 1, 0x10, b + buf, 0x2000, 0)
	check(iop.iop_wake_ee == C0 + SD_HALF, "libsd: the wake is the first half-buffer crossing")
	saved := coroutines()
	sd_call(7, 0x1301, 0x123456)
	core.snap_op, core.snap_target = .Save, &snap4
	core.snap_yield()
	if !snap4_loaded {
		sd_call(7, 0x1301, 0)
		iop.iop_tick(C0 + SD_HALF - 1)
		check(sd_word(0) == 0, "libsd: no handler before the crossing")
		iop.iop_tick(C0 + SD_HALF)
		check(sd_word(0) == 1 && coroutines() == saved + 1, "libsd: the handler runs at the crossing, on a coroutine made for it")
		snap4_loaded = true
		core.snap_op, core.snap_target = .Load, &snap4
		core.snap_yield()
	}
	check(sd_word(0) == 0 && coroutines() == saved && iop.iop_sd.trans[1] == {b + h, 7}, "libsd: the load restores the handler and drops the coroutine")
	check(sd_call(8, 0x1301) == 0x123456, "libsd: the load restores a SetSwitch mask")
	iop.iop_tick(C0 + SD_HALF)
	check(sd_word(0) == 1 && sd_word(1) == 1 && sd_word(2) == 7 && sd_word(3) == 1, "libsd: the handler gets channel and argument, the thread runs after")
	check(iop.iop_wake_ee == C0 + 2 * SD_HALF, "libsd: the next wake is the second half")
	iop.iop_tick(C0 + 2 * SD_HALF)
	check(sd_word(0) == 2 && iop.iop_wake_ee == C0 + 3 * SD_HALF, "libsd: a looping block crosses every half")
	C1 :: C0 + 3 * SD_HALF
	cpu.state.cycles = C1
	sd_call(18, 1, 0, b + buf, 0x2000, 0)
	check(sd_call(20, 1, 0) == (b + buf) & 0xffffff, "libsd: BlockTransStatus, the first half at the start")
	cpu.state.cycles = C1 + SD_HALF
	check(sd_call(20, 1, 0) == 1 << 24 | (b + buf + 0x1000) & 0xffffff, "libsd: BlockTransStatus, bit 24 the second half")
	cpu.state.cycles = C1
	iop.iop_tick(C1 + SD_HALF)
	check(sd_word(0) == 3 && iop.iop_wake_ee == C1 + 2 * SD_HALF, "libsd: a one-shot block crosses at its half")
	iop.iop_tick(C1 + 2 * SD_HALF)
	check(sd_word(0) == 4 && iop.iop_wake_ee == max(u64), "libsd: and at its end, then no more")
	C2 :: C1 + 3 * SD_HALF
	cpu.state.cycles = C2
	sd_call(18, 1, 0x13, b + buf, 0x2000, b + buf + 0x17fc)
	check(iop.iop_wake_ee == C2 + 0x804 * SD_HALF / 0x1000, "libsd: one started inside its buffer crosses at the next half")
	sd_call(18, 1, 2)
	check(iop.iop_wake_ee == max(u64), "libsd: a stopped block has no wake")

	// Voices: a voice transfer, the voice's parameters, key on, ENVX.
	check(sd_call(17, 0, 0, b + adp, 0x5000, 32) == 64, "libsd: VoiceTrans writes, returning the size rounded up to 64 bytes")
	check(sd_call(17, 0, 1, b + rd, 0x5000, 32) == 64 && mem_eq(b + rd, b + adp, 32), "libsd: VoiceTrans reads it back")
	check(sd_call(17, 0, 0, b + adp, 0x5000, 0x40) == 0x40, "libsd: VoiceTrans of whole 64-byte blocks returns the size")
	// Channel 1 has h as its transfer handler: an IO-mode (mode 8) voice
	// transfer leaves it uncalled, a DMA one owes it.
	pend := iop.iop_sd.pending
	iop.iop_sd.pending = 0
	sd_call(17, 1, 8, b + adp, 0x5000, 32)
	check(iop.iop_sd.pending == 0, "libsd: an IO-mode VoiceTrans does not call the transfer handler")
	sd_call(17, 1, 0, b + adp, 0x5000, 32)
	check(iop.iop_sd.pending == iop.SD_PENDING_TRANS << 1, "libsd: a DMA VoiceTrans owes the transfer handler a call")
	iop.iop_sd.pending = pend
	sd_call(9, 0x2040, 0x5000)
	sd_call(5, 0x0200, 0x1000)
	sd_call(5, 0x0000, 0x3fff)
	sd_call(5, 0x0100, 0x3fff)
	sd_call(5, 0x0300, 0x000f)
	sd_call(5, 0x0400, 0)
	check(sd_call(6, 0x0200) == 0x1000 && sd_call(6, 0x0000) == 0x3fff && sd_call(6, 0x0300) == 0x000f, "libsd: GetParam returns what SetParam set")
	// A call sees the voices at its own IOP cycle, not the last mix's: ENVX
	// read at the key on's sample is 0, and two samples (768 IOP cycles
	// each) on, the attack at rate 0 has stepped twice, 0x3800 a sample.
	// The mix first takes the samples rendered ahead, and the clock moves to
	// a sample's start.
	out = make([]i32, 2 * 800, context.temp_allocator)
	iop.spu_mix(out)
	r3000.state.cycles = (r3000.state.cycles / 768 + 1) * 768
	sd_call(7, 0x1500, 1)
	check(sd_call(6, 0x0500) == 0, "libsd: ENVX read at the key on's sample is 0")
	r3000.state.cycles += 2 * 768
	check(sd_call(6, 0x0500) == 0x7000, fmt.tprintf("libsd: ENVX two samples after the key on is 0x7000, got %x", sd_call(6, 0x0500)))
	iop.spu_mix(out)
	st := iop.spu_voice_status(0, 0)
	check(st.on && sd_call(6, 0x0500) == 0x7fff && sd_call(10, 0x2240) &~ 15 == st.nax, "libsd: the keyed voice plays, ENVX at full, NAX")
	check(sd_call(6, 0x0600) == 0x7ffe && sd_call(6, 0x0700) == 0x7ffe, "libsd: VOLX is the volume, twice VOL's level, apart from the envelope")
	// The IOP's clock runs a few samples past the vblank a mix takes (800.8
	// samples a vblank, the IOP's slice ahead of the EE) with a whole
	// vblank's 800 already rendered ahead: a key on there still renders, and
	// ENVX two samples on reads the attack. Two mixes then leave none ahead.
	r3000.state.cycles = (r3000.state.cycles / 768 + 1) * 768
	iop.spu_mix(out)
	r3000.state.cycles += 800 * 768
	check(sd_call(6, 0x0500) == 0x7fff, "libsd: ENVX a vblank on, rendered ahead, at full")
	r3000.state.cycles += 3 * 768
	sd_call(7, 0x1500, 1)
	r3000.state.cycles += 2 * 768
	check(sd_call(6, 0x0500) == 0x7000, fmt.tprintf("libsd: ENVX two samples after a key on past a vblank ahead is 0x7000, got %x", sd_call(6, 0x0500)))
	iop.spu_mix(out)
	iop.spu_mix(out)
	// A linear decrease at rate 0x30 steps by 8 every second sample, from
	// where the volume is; VOLL reads back without bit 15.
	sd_call(5, 0x0000, 0xa030)
	iop.spu_mix(out)
	check(sd_call(6, 0x0600) == 0x7ffe - 400 * 8 && sd_call(6, 0x0700) == 0x7ffe && sd_call(6, 0x0000) == 0x2030, "libsd: a VOLL sweep moves VOLXL alone")
	// The other sweeps, as PCSX2's V_VolumeSlide: a linear increase by 7
	// every second sample; with bit 12 (the negative phase) it heads for
	// -0x8000, and a decrease rises to 0 from below, a positive volume going
	// straight to 0. An exponential increase slows to a quarter over 0x6000.
	// The voice plays on through them all. VOLX reads as 16 bits.
	sweeps := [?][3]u32 {
		{0x0000, 0x8030, 2800},
		{0x0000, 0x9030, u32(u16(0x10000 - 2800))},
		{0x4000, 0xb030, u32(u16(0x10000 - 29568))}, // from -0x8000
		{0x1000, 0xb030, 0},
		{0x2fff, 0xc030, 25274}, // from 0x5ffe; ends 6 samples into a step
	}
	for w in sweeps {
		sd_call(5, 0x0000, w[0])
		sd_call(5, 0x0000, w[1])
		iop.spu_mix(out)
		check(sd_call(6, 0x0600) == w[2], fmt.tprintf("libsd: VOLL %x from %x gives VOLXL %x, got %x", w[1], w[0], w[2], sd_call(6, 0x0600)))
	}
	check(iop.spu_voice_status(0, 0).on, "libsd: the voice plays on through the sweeps")
	// A write keeps the counter: 6 samples in, the next sample steps.
	sd_call(5, 0x0000, 0)
	sd_call(5, 0x0000, 0x8030)
	iop.spu_mix(out[:2])
	check(sd_call(6, 0x0600) == 7, "libsd: a write keeps the sweep's counter")
	// The counter as PCSX2 runs it: each sample adds 0x8000 >> (shift - 11)
	// (at least 1, but 0 in a sweep at step 3 or shift 31) and the level
	// steps, and only then clamps, once it reaches 0x8000. That last step
	// left it at 0.
	// A slow decrease in the negative phase (bit 12) from +0x3000, rate 0x70
	// (shift 28 adds 1): no step for 0x8000 samples, so it holds 0x3000.
	sd_call(5, 0x0000, 0x1800)
	sd_call(5, 0x0000, 0xb070)
	iop.spu_mix(out)
	check(sd_call(6, 0x0600) == 0x3000, "libsd: a slow decrease holds a positive volume until its step")
	// Rate 0x30 then, the counter kept: 800 + 0x4000 is short of 0x8000, so
	// one sample holds 0x3000; the next steps it, clamped to 0.
	sd_call(5, 0x0000, 0xb030)
	iop.spu_mix(out[:2])
	check(sd_call(6, 0x0600) == 0x3000, "libsd: a rate change keeps the counter's count")
	iop.spu_mix(out[:2])
	check(sd_call(6, 0x0600) == 0, "libsd: the step clamps the volume to 0")
	// An exponential increase, rate 0x30: one sample from 0x5ff8 counts
	// 0x4000; the volume then written to 0x7000, over 0x6000 the add is
	// 0x1000, so the step (+7) comes 4 samples on, at 0x8000.
	sd_call(5, 0x0000, 0x2ffc)
	sd_call(5, 0x0000, 0xc030)
	iop.spu_mix(out[:2])
	sd_call(5, 0x0000, 0x3800)
	sd_call(5, 0x0000, 0xc030)
	iop.spu_mix(out[:6])
	check(sd_call(6, 0x0600) == 0x7000, "libsd: over 0x6000 the count goes on at a quarter")
	iop.spu_mix(out[:2])
	check(sd_call(6, 0x0600) == 0x7007, "libsd: the step comes at 0x8000")
	// An exponential decrease scales -8 by the volume and rounds down:
	// -8 * 0x3002 >> 15 = -4 (-3.0005); from 2, -1 then -1 to 0.
	sd_call(5, 0x0000, 0x1801)
	sd_call(5, 0x0000, 0xe030)
	iop.spu_mix(out[:4])
	check(sd_call(6, 0x0600) == 0x2ffe, "libsd: an exponential decrease rounds down")
	sd_call(5, 0x0000, 0x0001)
	sd_call(5, 0x0000, 0xe030)
	iop.spu_mix(out[:8])
	check(sd_call(6, 0x0600) == 0, "libsd: an exponential decrease reaches 0")
	// Voice 1 is not playing; its sweeps step all the same. At shift 27 the
	// add is 1: step 0 (rate 0x6c) steps at 0x8000 and 0x10000 samples, +7
	// each; step 3 (rate 0x6f) adds 0 and never steps.
	check(!iop.spu_voice_status(0, 1).on, "libsd: voice 1 is not playing")
	sd_call(5, 0x0002, 0)
	sd_call(5, 0x0102, 0)
	sd_call(5, 0x0002, 0x8030)
	sd_call(5, 0x0102, 0x8030)
	iop.spu_mix(out)
	check(sd_call(6, 0x0602) == 2800 && sd_call(6, 0x0702) == 2800, "libsd: a sweep steps on a voice not playing")
	sd_call(5, 0x0002, 0x806c)
	sd_call(5, 0x0102, 0x806f)
	for _ in 0 ..< 82 {iop.spu_mix(out)} // 65600 samples
	check(sd_call(6, 0x0602) == 2800 + 14 && sd_call(6, 0x0702) == 2800, "libsd: shift 27 adds 1, at step 3 0")
	sd_call(5, 0x0002, 0)
	sd_call(5, 0x0102, 0)
	sd_call(5, 0x0000, 0x3fff)
	check(iop.iop_sd.pending == 0, "libsd: no IRQ while it is off")

	// The SPU2 handler runs once a voice enters the block at IRQA, with a0
	// the core's bit.
	check(sd_call(27, b + h, 9) == 0, "libsd: SetSpu2IntrHandler returns the previous handler, none")
	check(sd_call(29) == 9, "libsd: GetSpu2IntrHandlerArgument is the argument 27 set")
	sd_call(9, 0x1f00, 0x5010)
	check(sd_call(10, 0x1f00) == 0x5010, "libsd: GetAddr returns IRQA")
	// ESA keeps bits 4 up, EEA bits 17 up with its low 17 read as 1s, per
	// core.
	sd_call(9, 0x1c00, 0x1fff1f)
	sd_call(9, 0x1c01, 0xdfff1)
	sd_call(9, 0x1d00, 0x1fffff)
	sd_call(9, 0x1d01, 0xe0000)
	check(sd_call(10, 0x1c00) == 0x1fff10 && sd_call(10, 0x1c01) == 0xdfff0, "libsd: GetAddr returns ESA without bits 0-3, per core")
	check(sd_call(10, 0x1d00) == 0x1fffff && sd_call(10, 0x1d01) == 0xfffff, "libsd: GetAddr returns EEA with bits 0-16 set, per core")
	sd_call(11, 0x4, 1)
	iop.spu_mix(out)
	check(iop.iop_sd.pending == iop.SD_PENDING_SPU2 && iop.iop_wake_ee == r3000.state.cycles * 8, "libsd: the voice at IRQA raises core 0's IRQ, the wake at once")
	n0 := sd_word(0)
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n0 + 1 && sd_word(1) == 1 && sd_word(2) == 9 && iop.iop_sd.pending == 0, "libsd: the SPU2 handler runs once, a0 the core's bit")
	sd_call(11, 0x4, 0)
	iop.spu_mix(out)
	check(iop.iop_sd.pending == 0, "libsd: no IRQ once it is disabled")
	sd_call(9, 0x2041, 0x5000)
	sd_call(5, 0x0201, 0x1000)
	sd_call(7, 0x1501, 1)
	sd_call(9, 0x1f01, 0x5010)
	sd_call(11, 0x5, 1)
	iop.spu_mix(out)
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n0 + 2 && sd_word(1) == 2, "libsd: core 1's IRQ, a0 its bit")
	iop.spu_mix(out)
	check(iop.iop_sd.pending == 0, "libsd: a raised IRQ is taken: off until enabled again")
	sd_call(11, 0x5, 0)

	// The input area's read raises a core's IRQ at IRQA: core 1's at 0x4a00,
	// position 0x100 of its left half (0x4e00, its right half's, the same),
	// is due when the read, at 48 kHz of EE time, takes it. At IOP cycle
	// 0x2100000 (EE 0x10800000), 0xb000 samples read, the next at 0x100 is
	// read 0xb100, taken once 0xb101 samples are read, at 0xb101 * 6144. The
	// handler runs once there, not a cycle before, a0 core 1's bit, and the
	// IRQ is off after; a snapshot while it is pending restores it. Enabled
	// again just after the read 0xb300, it is due at the read 0xb500.
	SAMPLE :: cpu.EE_CLOCK / 48000
	IN_DUE :: 0xb101 * SAMPLE
	check(r3000.state.cycles <= 0x2100000 && cpu.state.cycles <= 0x10800000, "libsd: the clocks are before the input IRQ test's")
	r3000.state.cycles, cpu.state.cycles = 0x2100000, 0x10800000
	// The voices are silenced here, at the jump: the calls catch them up to
	// the IOP's cycle, so the samples up to the input area's mix below are
	// rendered from now on, at these volumes.
	vols := [?]u32{0x0000, 0x0100, 0x0001, 0x0101}
	for v in vols {sd_call(5, v, 0)}
	sd_call(9, 0x1f01, 0x4e00)
	sd_call(11, 0x5, 1)
	check(iop.iop_wake_ee == IN_DUE, "libsd: an enabled IRQA in the input area's right half wakes the IOP at the read there")
	sd_call(9, 0x1f01, 0x4a00)
	check(iop.iop_wake_ee == IN_DUE, "libsd: and in its left half, at the read there")
	core.snap_op, core.snap_target = .Save, &snap12
	core.snap_yield()
	if !snap12_loaded {
		iop.iop_tick(IN_DUE)
		check(sd_word(0) == n0 + 3, "libsd: the input IRQ runs before the snapshot's load")
		snap12_loaded = true
		core.snap_op, core.snap_target = .Load, &snap12
		core.snap_yield()
	}
	check(sd_word(0) == n0 + 2 && iop.iop_wake_ee == IN_DUE, "libsd: the load restores the input IRQ pending")
	iop.iop_tick(IN_DUE - 1)
	check(sd_word(0) == n0 + 2, "libsd: no IRQ before the read reaches IRQA")
	iop.iop_tick(IN_DUE)
	check(sd_word(0) == n0 + 3 && sd_word(1) == 2, "libsd: the read at IRQA runs the SPU2 handler, a0 core 1's bit")
	iop.iop_tick(IN_DUE + 0x200 * SAMPLE)
	check(sd_word(0) == n0 + 3, "libsd: the IRQ is off once taken")
	sd_call(11, 0x5, 1)
	check(iop.iop_wake_ee == 0xb501 * SAMPLE, "libsd: enabled again, it is due at the next pass")
	sd_call(11, 0x5, 0)

	// The input area plays at its core's BVOL: core 1's, filled 2(i + 1) at
	// left position i and the negative at right, at BVOL 0x4000 plays i + 1.
	// Mixed at IN_DUE, its last sample is the read at IRQA, position 0x100.
	// The voices are silent (above).
	inp := iop.iop_mem(b + buf, 0x800)
	for i in 0 ..< 512 {
		endian.put_u16(inp[i * 2:], .Little, u16(2 * (i + 1)))
		endian.put_u16(inp[0x400 + i * 2:], .Little, u16(0x10000 - 2 * (i + 1)))
	}
	check(sd_call(17, 0, 0, b + buf, 0x4800, 0x800) == 0x800, "libsd: VoiceTrans fills core 1's input area")
	sd_call(5, 0x0f01, 0x4000)
	sd_call(5, 0x1001, 0x4000)
	cpu.state.cycles = IN_DUE
	for &x in out {x = 0}
	iop.spu_mix(out)
	inplay := out[len(out) - 2] == 0x101 && out[len(out) - 1] == -0x101
	for n in 0 ..< len(out) / 2 {
		v := i32((0xb100 - (len(out) / 2 - 1) + n) & 0x1ff) + 1
		inplay &&= out[2 * n] == v && out[2 * n + 1] == -v
	}
	check(inplay, "libsd: core 1's input area plays at its BVOL, the read at IRQA last at its cycle")
	sd_call(5, 0x0f01, 0)
	sd_call(5, 0x1001, 0)

	// A block playing into a core takes its input's place: core 0's input
	// area filled 0xfff left and -0x800 right, a looping block of -0x1000,
	// BVOL 0x7fff and 0x4000.
	for i in 0 ..< 512 {
		endian.put_u16(inp[i * 2:], .Little, 0x0fff)
		endian.put_u16(inp[0x400 + i * 2:], .Little, 0xf800)
	}
	sd_call(17, 0, 0, b + buf, 0x4000, 0x800)
	for i in 0 ..< 512 {endian.put_u16(inp[i * 2:], .Little, 0xf000)}
	sd_call(5, 0x0f00, 0x7fff)
	sd_call(5, 0x1000, 0x4000)
	sd_call(18, 0, 0x10, b + buf, 1024, 0)
	for &x in out {x = 0}
	iop.spu_mix(out)
	blk := true
	for n in 0 ..< len(out) / 2 {blk &&= out[2 * n] == -0x1000 && out[2 * n + 1] == -0x800}
	check(blk, "libsd: a playing block takes the input area's place, at BVOL")
	sd_call(18, 0, 2)
	for &x in out {x = 0}
	iop.spu_mix(out)
	check(out[0] == 0xffe && out[1] == -0x400, "libsd: stopped, the input area plays")
	sd_call(5, 0x0f00, 0)
	sd_call(5, 0x1000, 0)
	sd_call(11, 0x5, 0)

	// A voice transfer on a channel with a handler raises it, done at once.
	sd_call(26, 0, b + h, 5)
	sd_call(17, 0, 0, b + adp, 0x5000, 32)
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n0 + 4 && sd_word(1) == 0 && sd_word(2) == 5, "libsd: the transfer handler runs, a0 the channel")

	// A stopped voice runs on through its blocks at its pitch, as PCSX2's
	// MixVoice runs every voice for its IRQs: voice 0, keyed off with
	// release rate 0 (0x7fff, 0x3fff, then 0 and stopped), still raises
	// core 0's IRQ entering the block at IRQA, 0x5010, within one 56-sample
	// pass of its two blocks.
	sd_call(7, 0x1600, 1)
	iop.spu_mix(out[:4])
	check(!iop.spu_voice_status(0, 0).on && sd_call(6, 0x0500) == 0, "libsd: voice 0 keyed off stops, ENVX 0")
	sd_call(11, 0x4, 1)
	n1 := sd_word(0)
	iop.spu_mix(make([]i32, 2 * 64, context.temp_allocator))
	check(iop.iop_sd.pending == iop.SD_PENDING_SPU2, "libsd: a stopped voice entering the block at IRQA raises the IRQ")
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n1 + 1 && sd_word(1) == 1 && sd_word(2) == 9, "libsd: and the SPU2 handler runs, a0 core 0's bit")
	sd_call(11, 0x4, 0)

	// Every voice's block start at IRQA raises the IRQ the sample after IRQA
	// is set, whatever the voice does there (PCSX2's UpdateBlockHeader):
	// voice 2, keyed on at pitch 0 at 0x6000 with the IRQ off, raises core
	// 0's once it is enabled at 0x6000; parked there, keyed off and stopped,
	// it raises it again, and core 1's at 0x6000 too.
	sd_call(17, 0, 0, b + adp, 0x6000, 32)
	iop.iop_tick(cpu.state.cycles) // the transfer handler on channel 0
	n2 := sd_word(0)
	sd_call(9, 0x2044, 0x6000)
	sd_call(5, 0x0204, 0)
	sd_call(9, 0x1f00, 0x6000)
	sd_call(7, 0x1500, 1 << 2)
	iop.spu_mix(out[:2])
	check(iop.iop_sd.pending == 0 && sd_call(10, 0x2244) == 0x6000, "libsd: voice 2 keyed on at IRQA with the IRQ off raises nothing")
	sd_call(11, 0x4, 1)
	iop.spu_mix(out[:2])
	check(iop.iop_sd.pending == iop.SD_PENDING_SPU2, "libsd: a pitch-0 voice at IRQA raises the IRQ the sample after it is enabled")
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n2 + 1 && sd_word(1) == 1, "libsd: the SPU2 handler runs, a0 core 0's bit")
	sd_call(7, 0x1600, 1 << 2)
	iop.spu_mix(out[:16])
	check(!iop.spu_voice_status(0, 2).on && sd_call(10, 0x2244) == 0x6000 && iop.iop_sd.pending == 0, "libsd: voice 2 keyed off stops, parked at 0x6000")
	sd_call(11, 0x4, 1)
	iop.spu_mix(out[:2])
	check(iop.iop_sd.pending == iop.SD_PENDING_SPU2, "libsd: a stopped pitch-0 voice at IRQA raises the IRQ the sample after it is enabled")
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n2 + 2 && sd_word(1) == 1, "libsd: and the SPU2 handler runs, a0 core 0's bit")
	sd_call(9, 0x1f01, 0x6000)
	sd_call(11, 0x5, 1)
	iop.spu_mix(out[:2])
	check(iop.iop_sd.pending == iop.SD_PENDING_SPU2 << 1, "libsd: a core 0 voice at core 1's IRQA raises core 1's IRQ")
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n2 + 3 && sd_word(1) == 2, "libsd: the SPU2 handler runs, a0 core 1's bit")

	// A voice playing in the block at IRQA raises the IRQ once it is
	// enabled there mid-block, not at its next block: voice 2 at pitch
	// 0x1000, 8 samples into the block at 0x6000.
	sd_call(5, 0x0204, 0x1000)
	sd_call(7, 0x1500, 1 << 2)
	iop.spu_mix(out[:8])
	check(iop.spu_voice_status(0, 2).on && sd_call(10, 0x2244) == 0x6000 && iop.iop_sd.pending == 0, "libsd: voice 2 plays mid-block at 0x6000, the IRQ off")
	sd_call(11, 0x4, 1)
	iop.spu_mix(out[:2])
	check(iop.iop_sd.pending == iop.SD_PENDING_SPU2, "libsd: enabled mid-block at the playing voice's block, the IRQ is raised")
	iop.iop_tick(cpu.state.cycles)
	check(sd_word(0) == n2 + 4, "libsd: and the SPU2 handler runs")
	sd_call(7, 0x1600, 1 << 2)
	sd_call(5, 0x0204, 0)
	iop.spu_mix(out[:16])

	// IRQA in the output areas below the input areas, written every sample
	// (PCSX2's spu2M_WriteFast), raises the IRQ on the input read's clock:
	// core 0's at 0x800 within one pass of 0x200 samples.
	sd_call(9, 0x1f00, 0x800)
	sd_call(11, 0x4, 1)
	out_due := iop.iop_wake_ee
	check(out_due > r3000.state.cycles * 8 && out_due <= r3000.state.cycles * 8 + 0x201 * SAMPLE, "libsd: an enabled IRQA in the output area wakes the IOP within a pass")
	iop.iop_tick(out_due)
	check(sd_word(0) == n2 + 5 && sd_word(1) == 1, "libsd: the write at IRQA runs the SPU2 handler, a0 core 0's bit")

	// GetSwitch: the masks as sceSdInit leaves them, LIBSD 1.5's four mixes
	// all ones and PMON, NON 0, then as SetSwitch writes them, 24 bits, a
	// core each. An id's other low bits are ignored, as LIBSD 1.5 takes
	// the core from bit 0 alone.
	sd_call(4, 0)
	check(sd_call(10, 0x1c00) == 0x1dfff0 && sd_call(10, 0x1c01) == 0x1ffff0 && sd_call(10, 0x1d00) == 0x1dffff && sd_call(10, 0x1d01) == 0x1fffff, "libsd: sceSdInit resets ESA and EEA to effect mode OFF's area")
	check(sd_call(8, 0x1800) == 0xffffff && sd_call(8, 0x1901) == 0xffffff && sd_call(8, 0x1a00) == 0xffffff && sd_call(8, 0x1b01) == 0xffffff && sd_call(8, 0x1300) == 0 && sd_call(8, 0x1401) == 0, "libsd: GetSwitch after sceSdInit: the mixes all ones, PMON and NON 0")
	SWITCHES :: [?]u32{0x1300, 0x1400, 0x1800, 0x1900, 0x1a00, 0x1b00}
	for id, i in SWITCHES {
		sd_call(7, id, 0xff000000 | u32(i + 1))
		sd_call(7, id | 0x81, u32(i + 1) << 16)
	}
	same := true
	for id, i in SWITCHES {
		same &&= sd_call(8, id) == u32(i + 1) && sd_call(8, id | 1) == u32(i + 1) << 16 && sd_call(8, id | 0x42) == u32(i + 1)
	}
	check(same, "libsd: GetSwitch returns the mask SetSwitch wrote, 24 bits, per core, other low bits ignored")
	sd_call(7, 0x1700, 0)
	check(sd_call(8, 0x1700) == 0, "libsd: GetSwitch ENDX after SetSwitch clears it")
	check(sd_call(8, 0x1500) == 0 && core.compat.calls[core.Compat_Key{.Iop_Sd, 0x1500, 8}].n == 1, "libsd: GetSwitch KON is 0 and a row")

	// The input area plays dry at BVOL: core 0's left at 0x4000 and right at
	// 0x4400, silent at sceSdInit's BVOL 0, then each sample times BVOL >> 15.
	for i in u32(0) ..< 0x100 {iop.iop_u32(b + buf + 4 * i)^ = 0x10001000}
	sd_call(17, 0, 0, b + buf, 0x4000, 0x400)
	for i in u32(0) ..< 0x100 {iop.iop_u32(b + buf + 4 * i)^ = 0xf000f000}
	sd_call(17, 0, 0, b + buf, 0x4400, 0x400)
	out = make([]i32, 2 * 800, context.temp_allocator)
	iop.spu_mix(out)
	silent := true
	for x in out {silent &&= x == 0}
	check(silent, "libsd: the input area is silent at BVOL 0")
	sd_call(5, 0x0f00, 0x7fff)
	sd_call(5, 0x1000, 0x4000)
	out = make([]i32, 2 * 800, context.temp_allocator)
	iop.spu_mix(out)
	input := true
	for n := 0; n < len(out); n += 2 {input &&= out[n] == 0xfff && out[n + 1] == -0x800}
	check(input, "libsd: the input area plays at BVOL, left and right")

	// sceSdProcBatch: each {func, entry, value} in order, its result to
	// returns: SetAddr and GetAddr of SSA and of NAX (16-byte blocks), a word
	// written to IOP memory and one sent to the EE.
	EE_WORD :: 0x100000
	bat, ret, word := b + buf, b + buf + 0x100, b + buf + 0x200
	batch :: proc(at: u32, e: ..[3]u32) {
		for x, i in e {
			iop.iop_u32(at + 8 * u32(i))^ = x[0] | x[1] << 16
			iop.iop_u32(at + 8 * u32(i) + 4)^ = x[2]
		}
	}
	rets :: proc(at: u32) -> []u32 {return ([^]u32)(raw_data(iop.iop_mem(at, 4 * 32)))[:32]}
	slice.fill(rets(ret), 0xffffffff)
	mem.wr32(EE_WORD, 0)
	batch(bat, {3, 0x2044, 0x6000}, {19, 0x2044, 0}, {3, 0x2244, 0x7008}, {19, 0x2244, 0}, {5, 0x1234, word}, {6, 0xbeef, EE_WORD})
	n := sd_call(15, bat, ret, 6)
	r := rets(ret)
	check(n == 6 && slice.equal(r[:7], []u32{0, 0x6000, 0, 0x7000, 0, 0, 0xffffffff}), "libsd: sceSdProcBatch runs each entry, its result to returns")
	check(sd_call(10, 0x2044) == 0x6000 && sd_call(10, 0x2244) == 0x7000 && iop.iop_u32(word)^ == 0x1234 && mem.rd32(EE_WORD) == 0xbeef, "libsd: sceSdProcBatch's sets land; NAX in blocks; the IOP and EE writes")
	check(sd_call(15, bat, 0, 2) == 2, "libsd: sceSdProcBatch without returns")
	slice.fill(rets(ret), 0xffffffff)
	batch(bat, {19, 0x2044, 0}, {8, 0, 0}, {19, 0x2244, 0})
	n = sd_call(15, bat, ret, 3)
	check(n == ~u32(1) && r[0] == 0x6000 && r[1] == 0xffffffff && r[2] == 0xffffffff, "libsd: sceSdProcBatch stops at an unknown func, ~its index")

	// sceSdProcBatchEx: an entry for all voices (0x3e in a param's, 0x7e in
	// an address's) runs on the voices of the mask, 3 and 5. A set takes a
	// slot per voice, 0 in the last; GetAddr one per voice in the mask;
	// GetParam all 24, a voice not in it the read before; each get's last
	// written again.
	slice.fill(rets(ret), 0xffffffff)
	batch(bat, {3, 0x207e, 0x8000}, {19, 0x207e, 0})
	n = sd_call(16, bat, ret, 2, 1 << 3 | 1 << 5)
	check(n == 4 && slice.equal(r[:5], []u32{0xffffffff, 0, 0x8000, 0x8000, 0xffffffff}), "libsd: sceSdProcBatchEx SetAddr and GetAddr on the mask's voices")
	check(sd_call(10, 0x2046) == 0x8000 && sd_call(10, 0x204a) == 0x8000 && sd_call(10, 0x2048) != 0x8000, "libsd: sceSdProcBatchEx sets only the mask's voices")
	slice.fill(rets(ret), 0xffffffff)
	batch(bat, {1, 0x023e, 0x1234}, {17, 0x023e, 0})
	n = sd_call(16, bat, ret, 2, 1 << 3 | 1 << 5)
	check(n == 26 && r[1] == 0 && slice.equal(r[2:5], []u32{0, 0, 0}) && r[5] == 0x1234 && r[6] == 0x1234 && r[25] == 0x1234 && r[26] == 0xffffffff, "libsd: sceSdProcBatchEx GetParam fills all 24 slots")
	check(sd_call(6, 0x0206) == 0x1234 && sd_call(6, 0x020a) == 0x1234 && sd_call(6, 0x0208) != 0x1234, "libsd: sceSdProcBatchEx SetParam only on the mask's voices")

	// An id libsd_fn does not decode raises a compat row.
	sd_call(5, 0x3f00, 0)
	sd_call(11, 0xc, 1)
	check(core.compat.calls[core.Compat_Key{.Iop_Sd, 0x3f00, 5}].n == 1 && core.compat.calls[core.Compat_Key{.Iop_Sd, 0xc, 11}].n == 1, "libsd: undecoded ids are compat rows")

	fresh()
	check(iop.iop_sd == {} && coroutines() == base, "libsd: the loader's reset clears its handlers")
}

CDVDMAN_FNOS := [?]u32{4, 5, 6, 8, 10, 11, 12, 13, 28, 37, 44, 75, 83, 84}
IOMAN_FNOS := [?]u32{4, 5, 6, 8}

// Calls function fno of `fnos`, whose stubs are at `stubs`, with a0 on.
lib_call :: proc(stubs: u32, fnos: []u32, fno: u32, args: ..u32) -> u32 {
	for v, i in args {r3000.state.r[4 + i] = v}
	for f, i in fnos {
		if f == fno {return iop_call(stubs + 8 * u32(i))}
	}
	return 0xdeadbeef
}

cd_call :: proc(stubs, fno: u32, args: ..u32) -> u32 {return lib_call(stubs, CDVDMAN_FNOS[:], fno, ..args)}
io_call :: proc(stubs, fno: u32, args: ..u32) -> u32 {return lib_call(stubs, IOMAN_FNOS[:], fno, ..args)}

neg :: proc(e: i32) -> u32 {return u32(-e)}

SECTOR :: 2048

// cdvdfsv's SearchFile server on a dual-layer image, the EE request in buf
// and its record written at an EE address: the old 0x124 request with its
// 0x20 record, 0x128 on the first layer, and any nonzero layer the second.
// fileio GETSTAT (fno 12): the reply carries the result, the EE stat
// buffer's address and the stat, as the cdrom device fills it.
test_fileio_getstat :: proc() {
	dir, err := os.make_directory_temp("", "ps_iop_stat_test_*", context.allocator)
	if err != nil {
		check(false, "getstat: no temp directory")
		return
	}
	defer os.remove_all(dir)
	iso := discimg.make_iso(discimg.CNF_PS2)
	root := discimg.sector(iso, 20)
	rec := root[strings.index(string(root), "Big.Bin;1") - 33:]
	copy(rec[18:25], []u8{99, 12, 31, 23, 59, 58, 0}) // 1999-12-31 23:59:58
	path := fmt.tprintf("%s/cd.iso", dir)
	_ = os.write_entire_file(path, iso)
	if !iop.disc_image_open(path) {
		check(false, "getstat: the image opens")
		return
	}
	defer iop.disc_image_close() // before the directory is removed
	iop.fileio_reset()
	fresh()

	REPLY :: 0x00100800
	STAT :: 0x00100a00
	fio := iop.sif.servers[0x80000001]
	init: [8]u8
	(^u32)(&init[0])^ = REPLY
	check(fio(255, init[:], 8), "getstat: fileio init answers")
	// Sends the name with STAT as the EE buffer; the reply's result, its
	// stat address and the stat.
	stat :: proc(fio: iop.Rpc_Server, name: string) -> (result: i32, at: u32, st: []u8) {
		buf: [0x110]u8
		w := ([^]u32)(raw_data(buf[:]))
		w[0], w[1], w[2], w[3] = 0xe, 0x00100900, 4, STAT
		copy(buf[0x10:], name)
		for i in u32(0) ..< 0x58 / 4 {mem.wr32(REPLY + 4 * i, 0xaaaaaaaa)}
		check(fio(12, buf[:], 0x110) && w[0] == 1, "getstat: fno 12 answers")
		r := mem.ram_slice(REPLY, 0x58)
		check(endian.unchecked_get_u32le(r[4:]) == 12, "getstat: the reply's command")
		return i32(endian.unchecked_get_u32le(r[0x10:])), endian.unchecked_get_u32le(r[0x14:]), r[0x18:]
	}
	u32_at :: proc(b: []u8, at: int) -> u32 {return endian.unchecked_get_u32le(b[at:])}

	res, at, st := stat(fio, "cdrom0:\\BIG.BIN;1")
	time := []u8{0, 58, 59, 23, 31, 12, 1999 & 0xff, 1999 >> 8}
	check(res == 0 && at == STAT, "getstat: a file is found, 0, the reply names the EE buffer")
	check(u32_at(st, 0) == 0x2124 && u32_at(st, 4) == 0 && u32_at(st, 8) == discimg.BIG, "getstat: a file's mode, attr and size")
	check(slice.equal(st[0x0c:0x14], time) && slice.equal(st[0x14:0x1c], time) && slice.equal(st[0x1c:0x24], time), "getstat: ctime, atime and mtime are the record's date")
	check(slice.all_of(st[0x24:0x40], 0), "getstat: hisize and the private words are 0")
	res, _, st = stat(fio, "cdrom0:\\DATA")
	check(res == 0 && u32_at(st, 0) == 0x116d && u32_at(st, 8) == disc.DATA, "getstat: a directory's mode and size")
	check(slice.equal(st[0x0c:0x14], []u8{0, 0, 0, 0, 0, 0, 1900 & 0xff, 1900 >> 8}), "getstat: a zero date is 1900")
	res, _, st = stat(fio, "cdrom:\\DATA\\SUB.TXT")
	check(res == 0 && u32_at(st, 0) == 0x2124 && u32_at(st, 8) == u32(len(discimg.SUB)), "getstat: no version and no unit find the file")
	for name in ([]string{"cdrom0:", "cdrom0:.", "cdrom0:\\.", "cdrom0:\\"}) {
		res, _, st = stat(fio, name)
		check(res == 0 && u32_at(st, 0) == 0x116d, fmt.tprintf("getstat: %q is the root", name))
	}
	res, _, st = stat(fio, "cdrom0:\\NOPE.BIN;1")
	check(res == -2 && u32_at(st, 0) == 0, "getstat: a missing file is -ENOENT, no stat")
	res, _, _ = stat(fio, "cdrom1:\\BIG.BIN;1")
	check(res == -2, "getstat: unit 1 is the second layer, none on this disc")
	for name in ([]string{"host:x", "mc0:x", "x"}) {
		res, _, _ = stat(fio, name)
		check(res == -19, fmt.tprintf("getstat: %q is another device, -ENODEV", name))
	}

	// rom0:ROMVER through OPEN, READ, SEEK and CLOSE: the ROM's version,
	// 4 digits, region, type, an 8-digit date, a line feed and a NUL.
	call :: proc(fio: iop.Rpc_Server, fno: u32, words: ..u32, name := "") -> i32 {
		buf: [0x420]u8
		w := ([^]u32)(raw_data(buf[:]))
		w[0], w[1], w[2] = 0xe, 0x00100900, 4
		for x, i in words {w[3 + i] = x}
		copy(buf[0x14:], name)
		check(fio(fno, buf[:], 0x420) && w[0] == 1, fmt.tprintf("rom0: fno %d answers", fno))
		return i32(endian.unchecked_get_u32le(mem.ram_slice(REPLY, 0x20)[0x10:]))
	}
	EE_BUF :: 0x00101000
	fd := call(fio, 0, 1, 0, name = "rom0:ROMVER")
	check(fd >= 0, "rom0: ROMVER opens read-only")
	check(call(fio, 2, u32(fd), EE_BUF, 0x100) == 16, "rom0: a read gets its 16 bytes")
	v: [16]u8 // a copy: the reads below write the same buffer
	copy(v[:], mem.ram_slice(EE_BUF, 16))
	digits := true
	for i in ([]int{0, 1, 2, 3, 6, 7, 8, 9, 10, 11, 12, 13}) {digits &&= '0' <= v[i] && v[i] <= '9'}
	check(digits && v[4] == 'A' && v[5] == 'C' && v[14] == '\n' && v[15] == 0, "rom0: ROMVER's version, region, type, date, line feed and NUL")
	check(call(fio, 4, u32(fd), 6, 0) == 6 && call(fio, 2, u32(fd), EE_BUF, 8) == 8 && string(mem.ram_slice(EE_BUF, 8)) == string(v[6:14]), "rom0: a seek and read of the date")
	check(call(fio, 2, u32(fd), EE_BUF, 8) == 2 && call(fio, 4, u32(fd), 0, 2) == 16, "rom0: a read stops at the end, which is 16")
	check(call(fio, 1, u32(fd)) == 0 && call(fio, 2, u32(fd), EE_BUF, 1) == -9, "rom0: close; the fd is bad after")
	check(call(fio, 0, 2, 0, name = "rom0:ROMVER") == -2, "rom0: a write open fails")
	check(call(fio, 0, 1, 0, name = "rom0:OSDSYS") == -2, "rom0: another rom0 file is not found")
	check(len(iop.sif.held) == 0 && iop.sif.call_hold == 0, "rom0: a ROM read's reply is not held")

	// A disc file's READ: the reply is held the drive's time for its
	// sectors, the RPC_END the round trip after it; the data is in RAM at once.
	fd = call(fio, 0, 1, 0, name = "cdrom0:\\BIG.BIN;1")
	check(fd >= 0, "disc read: BIG.BIN opens")
	drop_replies() // the OPEN's and the ROM calls' replies
	now := cpu.state.cycles
	n := call(fio, 2, u32(fd), EE_BUF, 2 * SECTOR + 1)
	check(n == 2 * SECTOR + 1, "disc read: gets the bytes asked")
	hold := iop.sif.call_hold
	iop.sif.call_hold = 0 // the RPC dispatcher's, which this direct call skips
	cmd := len(iop.sif.held) == 1 ? ([^]u32)(raw_data(iop.sif.held[0].p))[2] : 0
	check(cmd == iop.FILEIO_REPLY && iop.sif.held[0].due == now + iop.CD_READ_EE, "disc read: the reply is held the drive's time for 3 sectors")
	check(len(iop.sif.replies) == 0 && hold == iop.CD_ST_READ_EE, "disc read: none sent at once, the RPC_END held its round trip after")
	drop_replies()
	check(call(fio, 3, 1, EE_BUF, 0, 0) == 0 && call(fio, 3, 9, EE_BUF, 1, 0) == -9, "fileio: a write to the text output, and to no fd")

	// The ROM's protocol, of a program that sent no init: the arguments alone
	// in, the result alone out.
	iop.fileio_reset()
	rom :: proc(fio: iop.Rpc_Server, fno: u32, words: ..u32, name := "", at := 4) -> i32 {
		buf: [0x120]u8
		w := ([^]u32)(raw_data(buf[:]))
		for x, i in words {w[i] = x}
		copy(buf[at:], name)
		check(fio(fno, buf[:], 0x120), fmt.tprintf("rom fileio: fno %d answers", fno))
		return i32(w[0])
	}
	DATA :: 0x00102000
	fd = rom(fio, 0, 1, name = "cdrom0:\\DATA\\SUB.TXT;1")
	check(fd >= 2, "rom fileio: a file opens past the text output's fds")
	mem.wr32(DATA, 7)
	mem.wr32(DATA + 4, 7)
	check(rom(fio, 4, u32(fd), 4, 0) == 4 && rom(fio, 2, u32(fd), EE_BUF, 0x100, DATA) == i32(len(discimg.SUB) - 4), "rom fileio: a seek and read")
	check(string(mem.ram_slice(EE_BUF, 6)) == discimg.SUB[4:] && mem.rd32(DATA) == 0 && mem.rd32(DATA + 4) == 0, "rom fileio: the bytes, none left for the EE to copy")
	check(iop.sif.call_hold == iop.CD_READ_EE, "rom fileio: a disc read's reply waits the drive's time")
	iop.sif.call_hold = 0
	check(rom(fio, 12, STAT, name = "cdrom0:\\BIG.BIN;1") == 0 && mem.rd32(STAT + 8) == discimg.BIG, "rom fileio: getstat")
	check(rom(fio, 3, 1, EE_BUF, 0, 0) == 0 && rom(fio, 3, u32(fd), EE_BUF, 1, 0) == -9 && rom(fio, 1, u32(fd)) == 0 && rom(fio, 1, u32(fd)) == -9, "rom fileio: writes and closes")
	check(rom(fio, 0, 2, name = "cdrom0:\\DATA\\SUB.TXT;1") == -2, "rom fileio: no write open")
	iop.fileio_reset()
}

test_cdvd_search_server :: proc() {
	dir, err := os.make_directory_temp("", "ps_iop_search_test_*", context.allocator)
	if err != nil {
		check(false, "search server: no temp directory")
		return
	}
	defer os.remove_all(dir)
	V :: discimg.VOLUME
	iso := discimg.make_iso(discimg.CNF_PS2, udf = true)
	img := make([]u8, 2 * len(iso), context.temp_allocator)
	copy(img, iso)
	copy(img[len(iso):], iso)
	path := fmt.tprintf("%s/dl.iso", dir)
	_ = os.write_entire_file(path, img)
	if !iop.disc_image_open(path) {
		check(false, "search server: the image opens")
		return
	}
	defer iop.disc_image_close() // before the directory is removed
	iop.fileio_reset()
	fresh()

	EE_DEST :: 0x00100400
	search := iop.sif.servers[0x80000597]
	// Sends name at path_at with the EE address after it and the layer word
	// at 0x128, then returns the found word and the record at EE_DEST.
	ask :: proc(search: iop.Rpc_Server, size, path_at, layer: u32, name: string) -> (found: u32, rec: []u8) {
		buf: [0x12c]u8
		w := ([^]u32)(raw_data(buf[:]))
		copy(buf[path_at:], name)
		w[(path_at + 0x100) / 4] = EE_DEST
		w[0x128 / 4] = layer
		for i in u32(0) ..< 0x28 / 4 {mem.wr32(EE_DEST + 4 * i, 0xaaaaaaaa)}
		ok := search(0, buf[:], size)
		check(ok, "search server: fno 0 answers")
		return w[0], mem.ram_slice(EE_DEST, 0x28)
	}
	lsn :: proc(rec: []u8) -> u32 {return endian.unchecked_get_u32le(rec)}

	found, rec := ask(search, 0x124, 0x20, 1, "\\BIG.BIN;1")
	check(found == 1 && lsn(rec) == 23 && endian.unchecked_get_u32le(rec[4:]) == discimg.BIG && string(rec[8:17]) == "BIG.BIN;1", "search server: an old request reads the path at 0x20")
	check(endian.unchecked_get_u32le(rec[0x20:]) == 0xaaaaaaaa, "search server: an old request's record is 0x20 bytes")
	found, rec = ask(search, 0x128, 0x24, 1, "\\BIG.BIN;1")
	check(found == 1 && lsn(rec) == 23 && endian.unchecked_get_u32le(rec[0x24:]) == 0xaaaaaaaa, "search server: 0x128 searches the first layer, a 0x24 record")
	found, rec = ask(search, 0x12c, 0x24, 0, "\\BIG.BIN;1")
	check(found == 1 && lsn(rec) == 23, "search server: layer 0")
	found, rec = ask(search, 0x12c, 0x24, 1, "\\BIG.BIN;1")
	check(found == 1 && lsn(rec) == V + 23, "search server: layer 1")
	found, rec = ask(search, 0x12c, 0x24, 3, "\\BIG.BIN;1")
	check(found == 1 && lsn(rec) == V + 23, "search server: any nonzero layer is the second")
	found, rec = ask(search, 0x12c, 0x24, 0, "\\NOPE.BIN;1")
	check(found == 0 && lsn(rec) == 0xaaaaaaaa, "search server: a miss returns 0 and writes nothing")
	found, rec = ask(search, 0x130, 0x20, 1, "\\BIG.BIN;1")
	check(found == 1 && lsn(rec) == 23 && endian.unchecked_get_u32le(rec[0x20:]) == 0xaaaaaaaa, "search server: another size is an old request")

	// The stream N-command reads as the Read N-command does, from where
	// sceCdStStart or a seek put it, only while a stream runs.
	ncmd := iop.sif.servers[0x80000595]
	stream :: proc(ncmd: iop.Rpc_Server, cmd, lsn, sectors, dest: u32) -> u32 {
		buf: [0x14]u8
		w := ([^]u32)(raw_data(buf[:]))
		w[0], w[1], w[2], w[3] = lsn, sectors, dest, cmd
		ok := ncmd(9, buf[:], 0x14)
		check(ok, "stream: fno 9 answers")
		return w[0]
	}
	ST_DEST :: 0x00104000
	READ_DEST :: 0x00108000
	rbuf: [0x18]u8
	rw := ([^]u32)(raw_data(rbuf[:]))
	rw[0], rw[1], rw[2] = 23, 2, READ_DEST
	check(ncmd(1, rbuf[:], 0x18), "stream: a Read to compare against")
	check(iop.sif.call_hold == iop.CD_READ_EE, "stream: the Read holds its RPC_END for the drive's time")
	iop.sif.call_hold = 0
	// ReadIOPm (N-command 0x0d) reads the same sectors into IOP memory.
	IOP_DEST :: 0x00100000
	rw[0], rw[1], rw[2] = 23, 2, IOP_DEST
	check(ncmd(0x0d, rbuf[:], 0x18) && rw[0] == 1, "ReadIOPm: answers 1")
	check(iop.sif.call_hold == iop.CD_READ_EE, "ReadIOPm: holds its RPC_END for the drive's time")
	iop.sif.call_hold = 0
	same_iop := true
	for i in u32(0) ..< 2 * 2048 {same_iop &&= iop.iop_ram[IOP_DEST + i] == mem.ram_slice(READ_DEST + i, 1)[0]}
	check(same_iop, "ReadIOPm: IOP memory holds the sectors the Read put in EE memory")
	// ReadChain (0x0f): one entry to EE memory, one to IOP memory, the end,
	// and the count of the bytes read.
	chain: [788]u8
	cw := ([^]u32)(raw_data(chain[:]))
	copy(cw[:12], []u32{23, 1, READ_DEST + 0x2000, 24, 1, (IOP_DEST + 0x2000) | 1, 0xffffffff, 0xffffffff, 0xffffffff, 25, 1, READ_DEST})
	cw[196] = READ_DEST + 0x4000
	check(ncmd(0x0f, chain[:], 788), "ReadChain: served")
	iop.sif.call_hold = 0
	same_chain := mem.rd32(READ_DEST + 0x4000) == 2 * 2048
	for i in u32(0) ..< 2048 {
		same_chain &&= mem.ram_slice(READ_DEST + 0x2000 + i, 1)[0] == mem.ram_slice(READ_DEST + i, 1)[0]
		same_chain &&= iop.iop_ram[IOP_DEST + 0x2000 + i] == iop.iop_ram[IOP_DEST + 2048 + i]
	}
	check(same_chain, "ReadChain: the sectors to either memory, up to the end mark")
	check(!ncmd(0x0f, chain[:0x18], 0x18), "ReadChain: a short request is refused")
	for fno in ([?]u32{6, 7, 8}) { // Standby, Stop, Pause
		rw[0] = 0
		check(ncmd(fno, rbuf[:], 0) && rw[0] == 1, "Standby, Stop, Pause: accepted")
		scmd := iop.sif.servers[0x80000593]
		check(scmd(0x0c, rbuf[:], 0) && rw[0] == (0 if fno == 7 else 0x0a), "Standby, Stop, Pause: the drive's status after")
	}
	check(stream(ncmd, 5, 64, 8, 0x80000) == 1, "stream: init")
	check(stream(ncmd, 2, 0, 1, ST_DEST) == 0, "stream: a read with no stream takes nothing")
	check(stream(ncmd, 6, 0, 0, 0) == 0, "stream: no status with no stream")
	check(stream(ncmd, 1, 23, 0, 0) == 1 && stream(ncmd, 6, 0, 0, 0) == 64, "stream: started, the ring full")
	check(stream(ncmd, 2, 0, 1, ST_DEST) == 1 && stream(ncmd, 2, 0, 1, ST_DEST + 2048) == 1, "stream: reads answer the sectors read, error 0")
	check(iop.sif.call_hold == iop.CD_ST_READ_EE && iop.CD_ST_READ_EE != 0, "stream: a stream read copies from the ring, its RPC_END held only the RPC's round trip")
	iop.sif.call_hold = 0
	same := true
	for i in u32(0) ..< 2 * 2048 / 4 {same &&= mem.rd32(ST_DEST + 4 * i) == mem.rd32(READ_DEST + 4 * i)}
	check(same, "stream: two reads of one sector are the next two sectors")
	check(stream(ncmd, 4, 23, 0, 0) == 1 && stream(ncmd, 2, 0, 2, ST_DEST + 8192) == 2, "stream: a seek moves the next read")
	same = true
	for i in u32(0) ..< 2 * 2048 / 4 {same &&= mem.rd32(ST_DEST + 8192 + 4 * i) == mem.rd32(READ_DEST + 4 * i)}
	check(same, "stream: a read after a seek starts there")
	check(stream(ncmd, 3, 0, 0, 0) == 1 && stream(ncmd, 2, 0, 1, ST_DEST) == 0, "stream: stopped, a read takes nothing")

	// One server, one call at a time: a call to cdvdfsv's N-command server
	// while its Read's RPC_END is held is answered after that one, though it
	// holds nothing itself.
	drop_replies()
	send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, 0x80000595)
	nsd := reply_word(0, 9)
	drop_replies()
	cpu.state.cycles = 1000
	nbuf := iop.iop_mem(nsd + 0x100, 0x18)
	nw := ([^]u32)(raw_data(nbuf))
	nw[0], nw[1], nw[2], nw[3], nw[4] = 23, 2, READ_DEST, 0, 0
	send_pkt(iop.SIF_CMD_RPC_CALL, 40, 0, 0, 0, 1, 0x18, 0, 0, 0, nsd)
	nw[0], nw[1], nw[2], nw[3] = 0, 0, 0, 6
	send_pkt(iop.SIF_CMD_RPC_CALL, 41, 0, 0, 0, 9, 0x14, 0, 0, 0, nsd)
	held_word :: proc(i, w: int) -> u32 {return ([^]u32)(raw_data(iop.sif.held[i].p))[w]}
	read_due: u64 = 1000 + iop.CD_READ_EE
	check(nsd != 0 && len(iop.sif.replies) == 0 && len(iop.sif.held) == 2, "stream: a Read and the stream call after it are both held")
	check(held_word(0, 4) == 40 && held_word(1, 4) == 41 && iop.sif.held[0].due == read_due && iop.sif.held[1].due == read_due, "stream: the stream call is due with the Read, after it")
	ee_buf := iop.sif.ee_buf
	iop.sif.ee_buf = 0 // join the queue only: none taken into the EE buffer
	cpu.state.cycles = read_due
	iop.sif_pump()
	iop.sif.ee_buf = ee_buf
	check(len(iop.sif.held) == 0 && len(iop.sif.replies) == 2 && reply_word(0, 4) == 40 && reply_word(1, 4) == 41, "stream: at the Read's due both join the queue, in call order")
	drop_replies()
	// A stream read on the same server waits its round trip after the
	// held Read's END.
	cpu.state.cycles = 1000
	nw[0], nw[1], nw[2], nw[3], nw[4] = 23, 2, READ_DEST, 0, 0
	send_pkt(iop.SIF_CMD_RPC_CALL, 42, 0, 0, 0, 1, 0x18, 0, 0, 0, nsd)
	nw[0], nw[1], nw[2], nw[3] = 23, 0, 0, 1
	send_pkt(iop.SIF_CMD_RPC_CALL, 43, 0, 0, 0, 9, 0x14, 0, 0, 0, nsd)
	nw[0], nw[1], nw[2], nw[3] = 0, 1, ST_DEST, 2
	send_pkt(iop.SIF_CMD_RPC_CALL, 44, 0, 0, 0, 9, 0x14, 0, 0, 0, nsd)
	check(len(iop.sif.held) == 3 && held_word(2, 4) == 44 && iop.sif.held[1].due == read_due && iop.sif.held[2].due == read_due + iop.CD_ST_READ_EE, "stream: a stream read after a held Read is due its round trip after it")
	drop_replies()
	stream(ncmd, 3, 0, 0, 0)

	on_dual, start := dual_info()
	check(on_dual == 1 && start == V, "dual info: a dual-layer image's second layer start")
	// One layer with 11 sectors past its volume: the image's count, not
	// the volume's.
	SINGLE :: V + 11
	one := make([]u8, SINGLE * SECTOR, context.temp_allocator)
	copy(one, iso)
	path = fmt.tprintf("%s/sl.iso", dir)
	_ = os.write_entire_file(path, one)
	if !iop.disc_image_open(path) {
		check(false, "dual info: the single-layer image opens")
		return
	}
	on_dual, start = dual_info()
	check(on_dual == 0 && start == SINGLE, "dual info: a single-layer image's sector count")
}

// ReadDvdDualInfo through cdvdfsv's S-command server: {result, on_dual,
// layer1_start}, the result checked to be 1.
dual_info :: proc() -> (on_dual, start: u32) {
	buf: [64]u8
	w := ([^]u32)(raw_data(buf[:]))
	ok := iop.sif.servers[0x80000593](0x27, buf[:], 0)
	check(ok && w[0] == 1, "dual info: answers 1")
	return w[1], w[2]
}

// The disk type and the dual-layer info by the image's medium, through
// cdvdman (exports 12 and 83) and cdvdfsv (S-commands 0x03 and 0x27), which
// must agree, and sceCdLayerSearchFile (export 84).
test_cd_type :: proc() {
	dir, err := os.make_directory_temp("", "ps_iop_cd_type_test_*", context.allocator)
	if err != nil {
		check(false, "cd type: no temp directory")
		return
	}
	defer os.remove_all(dir)
	defer iop.disc_image_close() // before the directory is removed

	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	a: Asm
	cdo := imports(&a, "cdvdman", ..CDVDMAN_FNOS[:])
	big := str_words(&a, "\\BIG.BIN;1")
	nope := str_words(&a, "\\NOPE.BIN;1")
	file := at(&a)
	for _ in 0 ..< iop.CD_FILE / 4 {put(&a, 0)}
	out := at(&a)
	put(&a, 0, 0)
	entry := at(&a)
	prologue(&a)
	li(&a, V0, 0)
	epilogue(&a)
	id, res := iop.iop_load(build_mod("modt", &a, entry), "modt", nil)
	b := module_base(id)
	check(id > 0 && res == 0, "cd type: the module loads")
	cd := b + cdo

	// Writes img as name in dir and opens it as the disc; its path.
	open_img :: proc(dir, name: string, img: []u8) -> string {
		path := fmt.tprintf("%s/%s", dir, name)
		_ = os.write_entire_file(path, img)
		check(iop.disc_image_open(path), fmt.tprintf("cd type: %s opens", name))
		return path
	}
	// The disk type, the same through both paths.
	kind :: proc(cd: u32) -> u32 {
		buf: [64]u8
		ok := iop.sif.servers[0x80000593](0x03, buf[:], 0)
		t := endian.unchecked_get_u32le(buf[:])
		check(ok && t == cd_call(cd, 12), "cd type: GetDiskType and sceCdGetDiskType agree")
		return t
	}
	// sceCdReadDvdDualInfo's outputs, both written over 0xaaaaaaaa, the same
	// as S-command 0x27's.
	dual :: proc(cd, out: u32) -> (on_dual, start: u32) {
		iop.iop_u32(out)^, iop.iop_u32(out + 4)^ = 0xaaaaaaaa, 0xaaaaaaaa
		check(cd_call(cd, 83, out, out + 4) == 1, "cd type: sceCdReadDvdDualInfo returns 1")
		on_dual, start = iop.iop_u32(out)^, iop.iop_u32(out + 4)^
		o, s := dual_info()
		check(o == on_dual && s == start, "cd type: export 83 and S-command 0x27 agree")
		return
	}
	// sceCdLayerSearchFile's result and the record's lsn, written over
	// 0xaaaaaaaa.
	search :: proc(cd, file, name, layer: u32) -> (found, lsn: u32) {
		iop.iop_u32(file)^ = 0xaaaaaaaa
		found = cd_call(cd, 84, file, name, layer)
		return found, iop.iop_u32(file)^
	}

	V :: discimg.VOLUME
	udf := discimg.make_iso(discimg.CNF_PS2, udf = true)
	plain := discimg.make_iso(discimg.CNF_PS2)

	// Dual layer with UDF: a DVD; layer 1, or any nonzero one, the second.
	two := make([]u8, 2 * len(udf), context.temp_allocator)
	copy(two, udf)
	copy(two[len(udf):], udf)
	open_img(dir, "dl.iso", two)
	check(kind(cd) == iop.CD_DISK_PS2_DVD, "cd type: a dual-layer UDF image is a PS2 DVD")
	on_dual, start := dual(cd, b + out)
	check(on_dual == 1 && start == V, "cd type: a dual-layer DVD's second layer start")
	found, lsn := search(cd, b + file, b + big, 0)
	check(found == 1 && lsn == 23, "cd type: LayerSearchFile layer 0")
	found, lsn = search(cd, b + file, b + big, 1)
	rec := iop.iop_mem(b + file, iop.CD_FILE)
	check(found == 1 && lsn == V + 23 && endian.unchecked_get_u32le(rec[4:]) == discimg.BIG && string(rec[8:17]) == "BIG.BIN;1", "cd type: LayerSearchFile layer 1, its record")
	found, lsn = search(cd, b + file, b + big, 3)
	check(found == 1 && lsn == V + 23, "cd type: LayerSearchFile, any nonzero layer the second")
	found, lsn = search(cd, b + file, b + nope, 1)
	check(found == 0 && lsn == 0xaaaaaaaa, "cd type: LayerSearchFile, a miss returns 0 and writes nothing")
	iop.iop_u32(b + file)^ = 0xaaaaaaaa
	check(cd_call(cd, 10, b + file, b + big) == 1 && iop.iop_u32(b + file)^ == 23, "cd type: sceCdSearchFile searches layer 0")

	// One layer with UDF, 11 sectors past its volume: a DVD of that count.
	one := make([]u8, (V + 11) * SECTOR, context.temp_allocator)
	copy(one, udf)
	open_img(dir, "sl.iso", one)
	check(kind(cd) == iop.CD_DISK_PS2_DVD, "cd type: a single-layer UDF image is a PS2 DVD")
	on_dual, start = dual(cd, b + out)
	check(on_dual == 0 && start == V + 11, "cd type: a single-layer DVD's sector count")

	// CD-sized, no UDF, a one-sector root: a CD, no dual info, no second layer.
	open_img(dir, "cd.iso", plain)
	check(kind(cd) == iop.CD_DISK_PS2_CD, "cd type: a CD-sized image without UDF, one-sector root, is a PS2 CD")
	on_dual, start = dual(cd, b + out)
	check(on_dual == 0 && start == 0, "cd type: a CD's dual info is zeros")
	found, lsn = search(cd, b + file, b + big, 0)
	check(found == 1 && lsn == 23, "cd type: LayerSearchFile layer 0 on a CD")
	found, lsn = search(cd, b + file, b + big, 1)
	check(found == 0 && lsn == 0xaaaaaaaa, "cd type: a CD has no second layer")

	// The same with a root of two sectors: PCSX2's test fails, so a DVD.
	wide := slice.clone(plain, context.temp_allocator)
	endian.put_u32(wide[16 * SECTOR + 156 + 10:][:4], .Little, 2 * SECTOR)
	open_img(dir, "wide.iso", wide)
	check(kind(cd) == iop.CD_DISK_PS2_DVD, "cd type: a CD-sized image without UDF, two-sector root, is a PS2 DVD")

	// Without UDF but more sectors than a CD holds: a DVD.
	path := open_img(dir, "big.iso", plain)
	if f, ferr := os.open(path, {.Write}); ferr == nil {
		_ = os.truncate(f, (disc.CD_MAX_SECTORS + 1) * SECTOR)
		os.close(f)
	}
	check(iop.disc_image_open(path) && kind(cd) == iop.CD_DISK_PS2_DVD, "cd type: an image past a CD's sectors is a PS2 DVD")

	// Raw sectors: a CD, UDF or not; with an audio track, one with audio.
	open_img(dir, "raw.bin", discimg.make_raw(udf, 2))
	check(kind(cd) == iop.CD_DISK_PS2_CD, "cd type: a raw image is a PS2 CD, UDF or not")
	_ = os.write_entire_file(fmt.tprintf("%s/m2.bin", dir), discimg.make_raw(plain, 2))
	_ = os.write_entire_file(fmt.tprintf("%s/a.bin", dir), discimg.make_audio(4)) // small: the emu allocator is bounded
	open_img(dir, "cdda.cue", transmute([]u8)string("FILE \"m2.bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\nFILE \"a.bin\" BINARY\n  TRACK 02 AUDIO\n    INDEX 01 00:00:00\n"))
	check(kind(cd) == iop.CD_DISK_PS2_CDDA, "cd type: a CD with an audio track is a PS2 CDDA")
	on_dual, start = dual(cd, b + out)
	check(on_dual == 0 && start == 0, "cd type: a CDDA's dual info is zeros")

	// disc_dir: no image to judge, a PS2 DVD with no sector count.
	iop.disc_image_close()
	check(kind(cd) == iop.CD_DISK_PS2_DVD, "cd type: disc_dir is a PS2 DVD")
	on_dual, start = dual(cd, b + out)
	check(on_dual == 0 && start == 0, "cd type: disc_dir's dual info is zeros")
}

test_cdvdman :: proc() {
	dir, err := os.make_directory_temp("", "ps_iop_cd_test_*", context.allocator)
	if err != nil {
		check(false, "cdvdman: no temp directory")
		return
	}
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/cd.iso", dir)
	_ = os.write_entire_file(path, discimg.make_iso(discimg.CNF_PS2))
	if !iop.disc_image_open(path) {
		check(false, "cdvdman: the image opens")
		return
	}
	defer iop.disc_image_close() // before the directory is removed
	iop.fileio_reset()

	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	// "modc": imports of cdvdman and ioman, names, a file record, a read
	// mode and a buffer of three sectors.
	a: Asm
	cdo := imports(&a, "cdvdman", ..CDVDMAN_FNOS[:])
	ioo := imports(&a, "ioman", ..IOMAN_FNOS[:])
	big := str_words(&a, "\\BIG.BIN;1")
	nope := str_words(&a, "\\NOPE.BIN;1")
	sub := str_words(&a, "cdrom0:\\DATA\\SUB.TXT;1")
	bigf := str_words(&a, "cdrom0:\\BIG.BIN;1")
	host := str_words(&a, "host:x")
	stm := str_words(&a, "cdrom_stm0:\\X;1")
	romv := str_words(&a, "rom0:ROMVER")
	romx := str_words(&a, "rom0:OSDSYS")
	file := at(&a)
	for _ in 0 ..< iop.CD_FILE / 4 {put(&a, 0)}
	mode := at(&a)
	put(&a, 0)
	buf := at(&a)
	for _ in 0 ..< 3 * SECTOR / 4 {put(&a, 0)}
	// The callbacks: cb counts its calls and records each a0 after the
	// count, in call order; cbb waits.
	ts := imports(&a, "thbase", 24) // SleepThread
	cbw := at(&a)
	put(&a, 0, 0, 0, 0, 0, 0, 0, 0)
	cb := at(&a)
	la(&a, T0, cbw)
	put(&a, 0x8d090000, 0, 0x00095080, 0x01485021) // lw t1, 0(t0); nop; sll t2, t1, 2; addu t2, t2, t0
	put(&a, 0xad440004, 0x25290001, 0xad090000) // sw a0, 4(t2); addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, JR_RA, 0x24020001) // jr ra; li v0, 1
	cbb := at(&a)
	prologue(&a)
	jal(&a, ts)
	epilogue(&a)
	entry := at(&a)
	prologue(&a)
	li(&a, V0, 0)
	epilogue(&a)
	id, res := iop.iop_load(build_mod("modc", &a, entry), "modc", nil)
	b := module_base(id)
	check(id > 0 && res == 0, "cdvdman: the module loads")
	cd, io := b + cdo, b + ioo

	check(cd_call(cd, 13, 0) == 2 && cd_call(cd, 8) == 0 && cd_call(cd, 11, 0) == 0, "cdvdman: DiskReady 2, no error, Sync done")
	check(cd_call(cd, 4, 0) == 1 && cd_call(cd, 4, 1) == 1 && cd_call(cd, 4, 5) == 1 && cd_call(cd, 4, 0xffffffff) == 1, "cdvdman: sceCdInit returns 1 for every mode")
	check(cd_call(cd, 75, 1) == 1 && cd_call(cd, 75, 2) == 1 && cd_call(cd, 75, 0xff) == 1, "cdvdman: sceCdMmode returns 1")
	check(cd_call(cd, 12) == iop.CD_DISK_PS2_CD, "cdvdman: sceCdGetDiskType is a PS2 CD on a CD-sized image without UDF")
	check(cd_call(cd, 28) == 0x0a, "cdvdman: sceCdStatus is paused")
	check(cd_call(cd, 44) == 0, "cdvdman: sceCdGetReadPos is 0 with no read")
	check(cd_call(cd, 5) == 1 && iop.iop_cd == {}, "cdvdman: sceCdStandby with no callback returns 1, no run owed")
	check(cd_call(cd, 10, b + file, b + big) == 1, "cdvdman: SearchFile finds the file")
	rec := iop.iop_mem(b + file, iop.CD_FILE)
	check(endian.unchecked_get_u32le(rec) == 23 && endian.unchecked_get_u32le(rec[4:]) == discimg.BIG && string(rec[8:17]) == "BIG.BIN;1", "cdvdman: the record's lsn, size and name")
	check(cd_call(cd, 10, b + file, b + nope) == 0 && endian.unchecked_get_u32le(rec) == 23, "cdvdman: a miss returns 0 and leaves the record")

	// Three sectors from the file's lsn, at the buffer; past the volume, zeros.
	data := iop.iop_mem(b + buf, 3 * SECTOR)
	check(cd_call(cd, 6, 23, 3, b + buf, b + mode) == 1, "cdvdman: sceCdRead returns 1")
	good := true
	for i in 0 ..< len(data) {good &&= data[i] == (i < discimg.BIG ? discimg.big_byte(i) : 0)}
	check(good, "cdvdman: the sectors read are the file's")
	check(cd_call(cd, 44) == 0, "cdvdman: sceCdGetReadPos is 0 after a read")
	for &x in data {x = 0xff}
	cd_call(cd, 6, discimg.VOLUME, 1, b + buf + SECTOR, 0)
	good = true
	for i in 0 ..< len(data) {good &&= data[i] == (i / SECTOR == 1 ? 0 : 0xff)}
	check(good, "cdvdman: a sector past the volume reads as zeros, nothing else written")
	iop.iop_u32(b + mode)^ = 0x00010000 // datapattern 1
	check(cd_call(cd, 6, 23, 1, b + buf, b + mode) == 0 && data[0] == 0xff, "cdvdman: a data pattern reads nothing")
	check(core.compat.calls[core.Compat_Key{.Iop_Cd, 1, 0}].n == 1, "cdvdman: the data pattern is a compat row")

	// sceCdCallback: a read's callback runs at the next tick, a0 1, in
	// interrupt context.
	iop.iop_u32(b + mode)^ = 0
	check(iop.iop_cd == {} && cd_call(cd, 37, b + cb) == 0 && cd_call(cd, 37, b + cb) == b + cb, "cdvdman: sceCdCallback returns the previous callback")
	check(iop.iop_cd.n_pending == 0 && iop.cd_next_ee() == max(u64), "cdvdman: no callback due before a read")
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	now := r3000.state.cycles * 8
	check(iop.iop_cd.n_pending == 1 && iop.iop_cd.pending[0] == iop.CD_FUNC_READ && iop.cd_next_ee() == now && iop.iop_wake_ee == now && iop.iop_u32(b + cbw)^ == 0, "cdvdman: a read's callback is due at once, not run in the call")
	core.snap_op, core.snap_target = .Save, &snap8
	core.snap_yield()
	if !snap8_loaded {
		iop.iop_tick(now)
		check(iop.iop_u32(b + cbw)^ == 1, "cdvdman: the callback runs")
		snap8_loaded = true
		core.snap_op, core.snap_target = .Load, &snap8
		core.snap_yield()
	}
	check(iop.iop_cd == {callback = b + cb, n_pending = 1, pending = {iop.CD_FUNC_READ, 0, 0, 0}} && iop.iop_u32(b + cbw)^ == 0, "cdvdman: the load restores the pending callback")
	iop.iop_tick(now)
	check(iop.iop_u32(b + cbw)^ == 1 && iop.iop_u32(b + cbw + 4)^ == iop.CD_FUNC_READ && iop.iop_cd.n_pending == 0 && iop.cd_next_ee() == max(u64), "cdvdman: the callback runs once, a0 the read's code")

	// Read, read, standby: one run each, in the order made, at one tick;
	// a fifth command with four owed is dropped with a row.
	iop.iop_u32(b + cbw)^ = 0
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	check(cd_call(cd, 5) == 1 && iop.iop_cd.n_pending == 3 && iop.iop_u32(b + cbw)^ == 0, "cdvdman: three commands owe three runs, none run in the call")
	iop.iop_tick(r3000.state.cycles * 8)
	runs := iop.iop_mem(b + cbw, 16)
	check(endian.unchecked_get_u32le(runs) == 3 && endian.unchecked_get_u32le(runs[4:]) == iop.CD_FUNC_READ && endian.unchecked_get_u32le(runs[8:]) == iop.CD_FUNC_READ && endian.unchecked_get_u32le(runs[12:]) == iop.CD_FUNC_STANDBY, "cdvdman: read, read, standby run 3 times in order")
	check(iop.iop_cd.n_pending == 0 && iop.cd_next_ee() == max(u64), "cdvdman: none owed after the tick")
	iop.iop_u32(b + cbw)^ = 0
	for _ in 0 ..< iop.CD_PENDING {cd_call(cd, 6, 23, 1, b + buf, b + mode)}
	check(cd_call(cd, 5) == 1 && iop.iop_cd.n_pending == iop.CD_PENDING, "cdvdman: a command past the runs owed is still accepted")
	check(core.compat.calls[core.Compat_Key{.Iop_Cd_Intr, b + cb, iop.CD_FUNC_STANDBY}].n == 1, "cdvdman: its run is dropped with a row")
	iop.iop_tick(r3000.state.cycles * 8)
	check(iop.iop_u32(b + cbw)^ == iop.CD_PENDING && iop.iop_u32(b + cbw + 4 * iop.CD_PENDING)^ == iop.CD_FUNC_READ, "cdvdman: the runs owed are made, the dropped one not")

	iop.iop_u32(b + mode)^ = 0x00010000
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	check(iop.iop_cd.n_pending == 0, "cdvdman: a read refused for its data pattern has no callback")
	iop.iop_u32(b + mode)^ = 0
	cd_call(cd, 37, 0)
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	check(iop.iop_cd.n_pending == 0, "cdvdman: no callback set, none due")
	// A callback that sleeps gets -100 and returns, no row; the next owed runs.
	cd_call(cd, 37, b + cbb)
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	cd_call(cd, 5)
	iop.iop_tick(r3000.state.cycles * 8)
	check(core.compat.calls[core.Compat_Key{.Iop_Cd_Intr, b + cbb, 0}].n == 0 && iop.iop_cd.n_pending == 0, "cdvdman: a callback that sleeps is no row, each run")

	// "modk" sets its own callback, reads, then fails: modc's put back, the
	// load's run dropped; a run owed before the load stays.
	cd_call(cd, 37, b + cb)
	k: Asm
	kcd := imports(&k, "cdvdman", 6, 37)
	ksm := imports(&k, "sysmem", 99)
	kh := at(&k)
	put(&k, JR_RA, 0)
	entry = at(&k)
	prologue(&k)
	la(&k, A0, kh)
	jal(&k, kcd + 8)
	li(&k, A0, 23)
	li(&k, A1, 0)
	li(&k, A2, 0)
	li(&k, A3, 0)
	jal(&k, kcd)
	jal(&k, ksm)
	epilogue(&k)
	check(load_buffer(build_mod("modk", &k, entry)) == {2, 0} && iop.iop_cd == {callback = b + cb}, "cdvdman: modk falls back, modc's callback put back, nothing pending")
	cd_call(cd, 6, 23, 1, b + buf, b + mode)
	saved := iop.iop_cd
	check(load_buffer(build_mod("modk", &k, entry)) == {2, 0} && iop.iop_cd == saved && saved.n_pending == 1, "cdvdman: modk fails with a run owed before it, which stays")
	iop.iop_u32(b + cbw)^ = 0
	iop.iop_tick(r3000.state.cycles * 8)
	check(iop.iop_u32(b + cbw)^ == 1 && iop.iop_u32(b + cbw + 4)^ == iop.CD_FUNC_READ && iop.iop_cd.n_pending == 0, "cdvdman: it runs once with modc's callback, its own code")

	// ioman, over fileio's files.
	fd := io_call(io, 4, b + sub, 1)
	check(fd == 0, "ioman: open gets the first fd")
	check(io_call(io, 6, fd, b + buf, 4) == 4 && string(data[:4]) == "sub ", "ioman: read")
	check(io_call(io, 8, fd, 0, 1) == 4 && io_call(io, 8, fd, neg(3), 2) == 7, "ioman: lseek from the position and the end")
	check(io_call(io, 6, fd, b + buf, 10) == 3 && string(data[:3]) == "e!\n", "ioman: a read stops at the end")
	check(io_call(io, 8, fd, 2, 0) == 2 && io_call(io, 8, fd, 0, 3) == neg(22), "ioman: lseek from the start; a bad whence")
	fd2 := io_call(io, 4, b + bigf, 1)
	check(fd2 == 1 && io_call(io, 8, fd2, 100, 0) == 100, "ioman: a second file gets the next fd")
	check(io_call(io, 6, fd2, b + buf, 3 * SECTOR) == discimg.BIG - 100, "ioman: a read over sectors gets the rest of the file")
	good = true
	for i in 0 ..< discimg.BIG - 100 {good &&= data[i] == discimg.big_byte(100 + i)}
	check(good, "ioman: the bytes read over sectors are the file's")
	check(io_call(io, 5, fd) == 0 && io_call(io, 5, fd) == neg(9) && io_call(io, 6, fd, b + buf, 1) == neg(9), "ioman: close; a closed fd is bad")
	check(io_call(io, 4, b + sub, 1) == fd, "ioman: a closed fd is reused")
	iop.fileio_reset() // the EE's files
	check(io_call(io, 6, fd2, b + buf, 1) == neg(9), "ioman: fileio's table is the same")
	check(io_call(io, 4, b + sub, 2) == neg(2), "ioman: a write open fails as fileio's")
	check(io_call(io, 4, b + host, 1) == neg(19), "ioman: another device is not here")
	dev := [4]u8{'h', 'o', 's', 't'}
	check(core.compat.calls[core.Compat_Key{.Iop_Io, transmute(u32)dev, 0}].n == 1, "ioman: another device is a compat row")
	// cdvdstm's stream device is not served: an open fails with the same
	// row, named by the device's first four bytes.
	stm_dev := [4]u8{'c', 'd', 'r', 'o'}
	check(io_call(io, 4, b + stm, 1) == neg(19) && core.compat.calls[core.Compat_Key{.Iop_Io, transmute(u32)stm_dev, 0}].n == 1, "ioman: the stream device is not here, a compat row")
	// rom0:ROMVER is the ROM's version, 16 bytes to a NUL; no other rom0 file.
	fd = io_call(io, 4, b + romv, 1)
	check(i32(fd) >= 0 && io_call(io, 6, fd, b + buf, 32) == 16, "ioman: rom0:ROMVER opens and reads 16 bytes")
	check(data[4] == 'A' && data[5] == 'C' && data[14] == '\n' && data[15] == 0, "ioman: ROMVER's region, type, line feed and NUL")
	check(io_call(io, 5, fd) == 0, "ioman: ROMVER closes")
	check(io_call(io, 4, b + romx, 1) == neg(2), "ioman: another rom0 file is not found")
}

mem_eq :: proc(x, y, n: u32) -> bool {
	for i: u32 = 0; i < n; i += 4 {
		if iop.iop_u32(x + i)^ != iop.iop_u32(y + i)^ {return false}
	}
	return true
}

// LOADFILE's LoadModuleBuffer of IRX file `f`, put in IOP RAM: its reply.
load_buffer :: proc(f: []u8) -> [2]u32 {
	at := iop.sys_alloc(.High, u32(len(f)))
	copy(iop.iop_mem(at, u32(len(f))), f)
	buf: [0x208]u8
	w := ([^]u32)(&buf)
	w[0] = at
	iop.sif.servers[0x80000006](6, buf[:], 0)
	iop.sys_free(at)
	return {w[0], w[1]}
}

snap6: core.Snapshot
snap6_loaded: bool // not emulated state

ori :: proc(a: ^Asm, rt, imm: u32) {put(a, 0x34000000 | rt << 16 | imm)} // ori rt, zero, imm

// sdrdrv's SetUserCommandFunction: the slot is bits 4-7 of a command in
// 0x9000..0x90f0, the previous handler returned, -1 out of range; an EE
// RPC to a set slot is a row and answers 0, and none without PS_IRX; the
// EE's callback init and quit answer 0 with no row, a transfer interrupt
// handler stays unknown; the slots survive a snapshot, the loader's reset clears them, and a failed
// load puts back the ones it replaced.
test_sdrdrv :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	a: Asm
	sdr := imports(&a, "sdrdrv", 5)
	h := at(&a)
	put(&a, JR_RA, 0)
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("modr", &a, entry), "modr", nil)
	b := module_base(id)
	set :: proc(stub, cmd, f: u32) -> u32 {return lib_call(stub, {5}, 5, cmd, f)}
	check(id > 0 && set(b + sdr, 0x9000, b + h) == 0, "sdrdrv: slot 0 set, none before")
	check(set(b + sdr, 0x9001, 0x1234) == b + h && iop.iop_sdr.user[0] == 0x1234, "sdrdrv: 0x9001 is slot 0, the previous handler returned")
	check(set(b + sdr, 0x90f0, b + h) == 0 && iop.iop_sdr.user[15] == b + h, "sdrdrv: 0x90f0 is slot 15")
	check(set(b + sdr, 0x90f1, 7) == 0xffffffff && set(b + sdr, 0x8fff, 7) == 0xffffffff && set(b + sdr, 0x9100, 7) == 0xffffffff && set(b + sdr, 0, 7) == 0xffffffff, "sdrdrv: out of range -1")
	check(iop.iop_sdr.user[15] == b + h && iop.iop_sdr.user[0] == 0x1234, "sdrdrv: out of range sets nothing")
	check(iop.sdr_user_handler(0x90f3) == b + h && iop.sdr_user_handler(0x9010) == 0 && iop.sdr_user_handler(0x9100) == 0, "sdrdrv: an RPC's handler by bits 4-15")

	// The EE's RPC: a row naming the command, the reply 0.
	buf: [64]u8
	w := ([^]u32)(&buf)
	w[0], w[1] = 0x55, 0x66
	key := core.Compat_Key{.Iop_Sdr, 0x90f0, 0}
	clear(&core.compat.calls)
	check(iop.sif.servers[0x80000701](0x90f0, buf[:], 64) && w[0] == 0 && core.compat.calls[key].n == 1, "sdrdrv: an RPC to a set slot is a row, the reply 0")
	iop.sif.servers[0x80000701](0x9010, buf[:], 64)
	check(len(core.compat.calls) == 1, "sdrdrv: an RPC to an empty slot is no row")
	iop.iop_irx = false
	iop.sif.servers[0x80000701](0x90f0, buf[:], 64)
	check(core.compat.calls[key].n == 1, "sdrdrv: none without PS_IRX")
	iop.iop_irx = true

	// The EE's callback init and quit answer 0, no row; arming a transfer
	// interrupt handler is still one.
	clear(&core.compat.calls)
	w[0] = 0x55
	check(iop.sif.servers[0x80000701](0xe620, buf[:], 64) && w[0] == 0 && iop.sif.servers[0x80000701](0xe630, buf[:], 64) && len(core.compat.calls) == 0, "sdrdrv: callback init and quit answer 0, no row")
	w[1], w[2] = 0, 0x1234
	check(!iop.sif.servers[0x80000701](0x8160, buf[:], 64), "sdrdrv: a transfer interrupt handler is unknown")

	core.snap_op, core.snap_target = .Save, &snap6
	core.snap_yield()
	if !snap6_loaded {
		set(b + sdr, 0x90f0, 0)
		snap6_loaded = true
		core.snap_op, core.snap_target = .Load, &snap6
		core.snap_yield()
	}
	check(iop.iop_sdr.user[15] == b + h && iop.iop_sdr.user[0] == 0x1234, "sdrdrv: the load restores the slots")

	// "modu" sets slot 0, over modr's, and slot 2, then fails.
	u: Asm
	usd := imports(&u, "sdrdrv", 5)
	usm := imports(&u, "sysmem", 99)
	uh := at(&u)
	put(&u, JR_RA, 0)
	entry = at(&u)
	prologue(&u)
	for cmd in ([2]u32{0x9000, 0x9020}) {
		ori(&u, A0, cmd)
		la(&u, A1, uh)
		jal(&u, usd)
	}
	jal(&u, usm)
	epilogue(&u)
	check(load_buffer(build_mod("modu", &u, entry)) == {2, 0}, "sdrdrv: modu falls back")
	check(iop.iop_sdr.user[0] == 0x1234 && iop.iop_sdr.user[2] == 0 && iop.iop_sdr.user[15] == b + h, "sdrdrv: its slots put back, modr's kept")

	fresh()
	check(iop.iop_sdr == {}, "sdrdrv: the loader's reset clears the slots")
}

snap11: core.Snapshot
snap11_loaded: bool // not emulated state

// "modk": slots 0 and 1 set to a handler that logs the command and the
// request's second word, waits on its semaphore (id 1) for 0x9010, and
// returns 0x5a5a. The module's base, the log's offset and sdrdrv's stub.
mod_k :: proc() -> (b, logp, sdr: u32) {
	a: Asm
	sdr = imports(&a, "sdrdrv", 5)
	ts := imports(&a, "thsemap", 4, 8)
	logp = log_words(&a, 16)
	sem := at(&a)
	put(&a, 0)
	semp := sema_param(&a, 0, 0)
	h := at(&a)
	prologue(&a)
	la(&a, T0, logp)
	put(&a, 0x8d090000, 0x8caa0004, 0xad240000, 0xad2a0004, 0x25290008, 0xad090000) // lw t1, 0(t0); lw t2, 4(a1); sw a0, 0(t1); sw t2, 4(t1); addiu t1, t1, 8; sw t1, 0(t0)
	ori(&a, T2, 0x9010)
	l := bne(&a, A0, T2)
	lw_at(&a, A0, sem)
	jal(&a, ts + 8)
	branch_to(&a, l)
	ori(&a, V0, 0x5a5a)
	epilogue(&a)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, ts, semp, sem)
	for cmd in ([2]u32{0x9000, 0x9010}) {
		ori(&a, A0, cmd)
		la(&a, A1, h)
		jal(&a, sdr)
	}
	li(&a, V0, 0)
	epilogue(&a)
	id, _ := iop.iop_load(build_mod("modk", &a, entry), "modk", nil)
	check(id > 0 && iop.iop_sdr.user[0] != 0 && iop.iop_sdr.user[1] != 0, "sdrdrv thread: modk sets slots 0 and 1")
	return module_base(id), logp, sdr
}

// Conditions: the EE's first sdrdrv RPC after a handler is set starts the
// sdrdrv thread, never during a load; from there each RPC runs on it in the
// order sent: a handler that waits holds back its RPC_END and the calls
// behind it, and both survive a snapshot; a slot cleared since is not
// called; a host command's reply bytes are those of the host path. With no
// memory the host answers on, the row each call; without PS_IRX nothing
// starts.
test_sdr_thread :: proc() {
	fresh()
	clear(&core.compat.calls)
	iop.iop_irx = true
	defer iop.iop_irx = false
	drop_replies()
	defer drop_replies()
	cpu.state.cycles = 0
	cpu.state.next_event = 1 << 40
	EE_RECV :: 0x00100400
	// The EE client every call is made from, which the rows name.
	EE_CLIENT :: 0x00100600
	call :: proc(rec, fno, size, recv, rsize, sd: u32) {
		send_pkt(iop.SIF_CMD_RPC_CALL, rec, 0, 0, EE_CLIENT, fno, size, recv, rsize, 0, sd)
	}
	bind :: proc() -> u32 {
		send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, iop.SDR_SID)
		hsd := reply_word(0, 9)
		drop_replies()
		iop.iop_u32(hsd + 0x104)^ = 0x77
		return hsd
	}
	d := &iop.iop_sdr
	s := &iop.iop_rpc
	b, logp, sdr := mod_k()
	check(d.thread == 0 && s.n_servers == 0, "sdrdrv thread: none when the handlers are set")
	hsd := bind()
	check(len(core.compat.calls) == 0, "sdrdrv thread: the bind is no row")

	// A user command: the handler runs on the thread with the request; the
	// reply its result, the rest of the first 64 bytes 0.
	iop.iop_u32(hsd + 0x100)^ = 0x11
	mem.wr32(EE_RECV + 4, 0xffffffff)
	call(1, 0x9003, 8, EE_RECV, 8, hsd)
	t := iop.th_find(d.thread)
	check(t != nil && t.prio == iop.SDR_PRIO && s.n_servers == 1 && s.servers[0].sid == iop.SDR_SID, "sdrdrv thread: the first call starts it, the server on it")
	check(log_equal(b, logp, {0x9003, 0x77}) && mem.rd32(EE_RECV) == 0x5a5a && mem.rd32(EE_RECV + 4) == 0, "sdrdrv thread: the handler gets the command and the request, the EE its result")
	check(call_ends(hsd, 1) && len(core.compat.calls) == 0, "sdrdrv thread: RPC_END, no row")
	drop_replies()

	// 0x9010 waits in the handler; a host command made meanwhile waits
	// behind it.
	call(2, 0x9010, 8, EE_RECV, 4, hsd)
	mem.wr32(EE_RECV + 0x10, 0xffffffff)
	iop.iop_u32(hsd + 0x100)^ = 0x33
	call(3, 0x80f0, 8, EE_RECV + 0x10, 4, hsd)
	want := []u32{0x9003, 0x77, 0x9010, 0x77}
	check(log_equal(b, logp, want) && len(iop.sif.replies) == 0 && s.n_reqs == 1 && mem.rd32(EE_RECV + 0x10) == 0xffffffff, "sdrdrv thread: a call while the handler waits is queued, no RPC_END yet")
	// Not a call that waits for the last one's end: a busy row, and its bytes
	// are in the buffer the handler is still reading, as the EE's write
	// would put them on retail.
	sbuf := iop.iop_u32(s.servers[0].sd + 8)^
	check(core.compat.calls[{.Iop_Rpc_Busy, iop.SDR_SID, 0x80f0}].n == 1 && core.compat.calls[{.Iop_Rpc_Busy, iop.SDR_SID, 0x9010}].n == 0, "sdrdrv thread: a call while the handler waits is a busy row")
	check(iop.iop_u32(sbuf)^ == 0x33, "sdrdrv thread: its bytes land in the buffer the handler reads")
	core.snap_op, core.snap_target = .Save, &snap11
	core.snap_yield()
	if !snap11_loaded {
		ids, _ := iop.iop_load(mod_s(), "mods", nil)
		check(ids > 0 && call_ends(hsd, 2, 3) && mem.rd32(EE_RECV + 0x10) == 1, "sdrdrv thread: the signal ends 0x9010, then the host command runs")
		drop_replies()
		snap11_loaded = true
		core.snap_op, core.snap_target = .Load, &snap11
		core.snap_yield()
	}
	drop_replies()
	check(log_equal(b, logp, want) && s.n_reqs == 1 && d.thread == t.id, "sdrdrv thread: the snapshot keeps the waiting call and the queued one")
	ids, _ := iop.iop_load(mod_s(), "mods", nil)
	check(ids > 0 && call_ends(hsd, 2, 3) && mem.rd32(EE_RECV) == 0x5a5a && mem.rd32(EE_RECV + 0x10) == 1, "sdrdrv thread: after the load both end as before")
	drop_replies()

	// Slot 0 cleared: 0x9000 is a host command, no handler called, no row.
	row := core.Compat_Key{.Iop_Sdr, 0x9000, 0}
	lib_call(b + sdr, {5}, 5, 0x9000, 0)
	mem.wr32(EE_RECV, 0xffffffff)
	call(4, 0x9000, 8, EE_RECV, 4, hsd)
	check(log_equal(b, logp, want) && mem.rd32(EE_RECV) == 0 && core.compat.calls[row].n == 0 && call_ends(hsd, 4), "sdrdrv thread: a slot cleared since is a host command, no handler called")
	drop_replies()

	// A host command's reply: the bytes the host path gives.
	req: [0x80]u8
	for &x, i in req {x = u8(i * 7 + 3)}
	(^u32)(&req[4])^ = 0
	copy(iop.iop_mem(hsd + 0x100, 0x80), req[:])
	host := req
	iop.sif.servers[iop.SDR_SID](0x8100, host[:], 0x80)
	call(5, 0x8100, 0x80, EE_RECV, 0x80, hsd)
	check(call_ends(hsd, 5) && string(mem.ram_slice(EE_RECV, 0x80)) == string(host[:]), "sdrdrv thread: a host command's reply bytes are the host path's")
	drop_replies()

	// Host commands as retail picks them, by fno & 0xfff0. `req` is the EE's
	// request words; the reply's words come back.
	clear(&core.compat.calls)
	host_cmd :: proc(rec, fno, hsd: u32, req: []u32, rsize: u32 = 0x40) -> []u32 {
		for x, i in req {iop.iop_u32(hsd + 0x100 + u32(i) * 4)^ = x}
		for i in u32(0) ..< rsize / 4 {mem.wr32(EE_RECV + i * 4, 0xffffffff)}
		call(rec, fno, max(0x40, u32(len(req)) * 4), EE_RECV, rsize, hsd)
		return ([^]u32)(raw_data(mem.ram_slice(EE_RECV, rsize)))[:rsize / 4]
	}
	zero :: proc(w: []u32) -> bool {
		for x in w {if x != 0 {return false}}
		return true
	}
	// 0x8131: sceSdSetEffectAttr on core 1, the attr the request; 0x8141
	// reads it back, the attr the reply. Core 0 stays as it was.
	r := host_cmd(8, 0x8131, hsd, {0, 7, 0x2345_1234, 0x40, 0x50})
	check(call_ends(hsd, 8) && zero(r), "sdrdrv thread: 0x8131 sets core 1's effect, result 0")
	drop_replies()
	r = host_cmd(9, 0x8141, hsd, {})
	check(call_ends(hsd, 9) && r[0] == 1 && r[1] == 7 && r[2] == 0x2345_1234 && r[3] == 0x40 && r[4] == 0x50 && zero(r[5:]), "sdrdrv thread: 0x8141 answers core 1's effect attr")
	drop_replies()
	r = host_cmd(10, 0x8140, hsd, {})
	check(call_ends(hsd, 10) && r[0] == 0 && r[1] == 0 && r[3] == 0, "sdrdrv thread: 0x8140 answers core 0's, untouched")
	drop_replies()
	// 0x8070: sceSdSetCoreAttr {?, entry, value}, entry and value u16: the
	// high bits are not read. Entry 3 is core 1's effect enable; 0x40 is none,
	// libsd's row.
	host_cmd(11, 0x8070, hsd, {0, 0xffff_0003, 0x1_0001})
	check(call_ends(hsd, 11) && len(core.compat.calls) == 0, "sdrdrv thread: 0x8070 sets a core attr, no row")
	drop_replies()
	host_cmd(16, 0x8070, hsd, {0, 0x40, 1})
	check(call_ends(hsd, 16) && core.compat.calls[{.Iop_Sd, 0x40, 11}].n == 1, "sdrdrv thread: 0x8070 with an entry libsd does not know, its row")
	drop_replies()
	clear(&core.compat.calls)
	// 0x8101: sceSdBlockTransStatus with the half bit, as libsd's.
	host_cmd(12, 0x80e0, hsd, {0, 1, 0x13, 0x30000, 0x4000, 0x32004})
	r = host_cmd(13, 0x8101, hsd, {0, 1, 0})
	check(call_ends(hsd, 12, 13) && r[0] == 0x32004 | 1 << 24 && zero(r[1:]), "sdrdrv thread: 0x8101 answers the position and the half")
	drop_replies()
	host_cmd(14, 0x80e0, hsd, {0, 1, 2})
	drop_replies()
	// A command sdrdrv does not know: answered 0, and a row.
	r = host_cmd(15, 0x81e0, hsd, {0, 1, 2})
	unk := core.compat.calls[{.Sif_Rpc, iop.SDR_SID, 0x81e0}]
	check(call_ends(hsd, 15) && zero(r) && unk.n == 1, "sdrdrv thread: an unknown command answers 0, a row")
	check(unk.client == EE_CLIENT && unk.pc == 0 && unk.ra == 0, "sdrdrv thread: the row names the EE client, no IOP pc")
	drop_replies()
	clear(&core.compat.calls)
	// The longest reply the EE asks, retail's int[384]: the result, then 0s,
	// none of the request's bytes nor any past the area.
	junk: [iop.SDR_BUF / 4]u32
	for &x, i in junk {x = 0x5a00_0000 | u32(i)}
	junk[0] = 0
	r = host_cmd(17, 0x80f0, hsd, junk[:], iop.SDR_RET)
	check(call_ends(hsd, 17) && r[0] == 1 && zero(r[1:]), "sdrdrv thread: a reply of SDR_RET bytes is the result, then 0s")
	drop_replies()
	// A user command's too, whatever the area held before: 0x9010 waits in
	// its handler until mod_s loads.
	res := sbuf - iop.SDR_BUF_AT + iop.SDR_RES
	for i in u32(0) ..< iop.SDR_RET / 4 {iop.iop_u32(res + i * 4)^ = 0xa5a5_a5a5}
	for i in u32(0) ..< iop.SDR_RET / 4 {mem.wr32(EE_RECV + i * 4, 0xffffffff)}
	call(18, 0x9010, 8, EE_RECV, iop.SDR_RET, hsd)
	ids, _ = iop.iop_load(mod_s(), "mods", nil)
	r = ([^]u32)(raw_data(mem.ram_slice(EE_RECV, iop.SDR_RET)))[:iop.SDR_RET / 4]
	check(ids > 0 && call_ends(hsd, 18) && r[0] == 0x5a5a && zero(r[1:]), "sdrdrv thread: a user command's reply of SDR_RET bytes is its result, then 0s")
	drop_replies()

	// During a load nothing starts; the call after does.
	fresh()
	iop.iop_irx = true
	clear(&core.compat.calls)
	b, logp, _ = mod_k()
	hsd = bind()
	iop.iop_loader.loading = 9
	call(6, 0x9000, 8, EE_RECV, 4, hsd)
	iop.iop_loader.loading = 0
	check(d.thread == 0 && core.compat.calls[row].n == 1 && call_ends(hsd, 6), "sdrdrv thread: not started during a load, the host answers with the row")
	check(core.compat.calls[row].client == EE_CLIENT && core.compat.calls[row].pc == d.user[0] && iop.sif.call_client == 0, "sdrdrv thread: the host's row names the handler and the EE client, the client cleared after")
	drop_replies()
	iop.iop_u32(hsd + 0x104)^ = 0x77 // the host's reply zeroed it
	call(7, 0x9000, 8, EE_RECV, 4, hsd)
	check(d.thread != 0 && log_equal(b, logp, {0x9000, 0x77}) && core.compat.calls[row].n == 1 && call_ends(hsd, 7), "sdrdrv thread: the call after the load starts it")
	drop_replies()

	// No memory: the host answers on, the row each call.
	fresh()
	iop.iop_irx = true
	clear(&core.compat.calls)
	b, logp, _ = mod_k()
	hsd = bind()
	for iop.sys_alloc(.Low, iop.SYS_ALIGN) != 0 {}
	call(8, 0x9000, 8, EE_RECV, 4, hsd)
	call(9, 0x9000, 8, EE_RECV, 4, hsd)
	check(d.thread == 0 && d.failed && s.n_servers == 0 && core.compat.calls[row].n == 2 && call_ends(hsd, 8, 9), "sdrdrv thread: no memory, the host answers with the row each call")
	drop_replies()

	// Without PS_IRX nothing starts.
	fresh()
	iop.iop_irx = true
	clear(&core.compat.calls)
	b, logp, _ = mod_k()
	hsd = bind()
	iop.iop_irx = false
	call(10, 0x9000, 8, EE_RECV, 4, hsd)
	iop.iop_irx = true
	check(d.thread == 0 && log_equal(b, logp, {}) && call_ends(hsd, 10), "sdrdrv thread: none without PS_IRX")
	drop_replies()
	fresh()
	clear(&core.compat.calls)
}

// Conditions: a failed start is answered as a module not run, with a row;
// it leaves no handler, fd or block transfer in the memory its undo frees;
// a module importing a library of a failed one fails and falls back too.
test_fallback :: proc() {
	dir, err := os.make_directory_temp("", "ps_iop_fb_test_*", context.allocator)
	if err != nil {
		check(false, "fallback: no temp directory")
		return
	}
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/cd.iso", dir)
	_ = os.write_entire_file(path, discimg.make_iso(discimg.CNF_PS2))
	if !iop.disc_image_open(path) {
		check(false, "fallback: the image opens")
		return
	}
	defer iop.disc_image_close() // before the directory is removed
	iop.fileio_reset()
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	l := &iop.iop_loader

	// The reply: {2, 0} as without PS_IRX, then a refusal answers the same.
	z: Asm
	sm := imports(&z, "sysmem", 99)
	entry := at(&z)
	prologue(&z)
	jal(&z, sm)
	epilogue(&z)
	fz := build_mod("modx", &z, entry)
	back := core.Compat_Key{.Iop_Fallback, core.compat_name("modx"), 0}
	clear(&core.compat.calls) // earlier tests' fallbacks
	check(!core.compat_line().fallback, "fallback: no compat line says so before")
	check(load_buffer(fz) == {2, 0} && core.compat.calls[back].n == 1, "fallback: a failed start replies {2, 0} with a row")
	check(core.compat_line().fallback, "fallback: the compat line says so")
	check(load_buffer(fz) == {2, 0} && core.compat.calls[back].n == 2, "fallback: a refused retry replies the same, another count")
	fa, _ := mod_a()
	r := load_buffer(fa)
	check(r[0] >= 3 && r[1] == 0, "fallback: a start that returns replies its id")

	// "modo", resident, holds an fd open; "modh"'s start sets sifcmd and
	// libsd handlers in itself, one over modo's, starts a block transfer
	// from its buffer, opens a file, then calls what the HLE lacks.
	fresh()
	iop.iop_irx = true
	o: Asm
	ioo := imports(&o, "ioman", ..IOMAN_FNOS[:])
	sub := str_words(&o, "cdrom0:\\DATA\\SUB.TXT;1")
	ow := at(&o)
	put(&o, 0)
	oh := at(&o)
	put(&o, JR_RA, 0)
	entry = at(&o)
	put(&o, JR_RA, 0x24020000)
	ido, _ := iop.iop_load(build_mod("modo", &o, entry), "modo", nil)
	ob := module_base(ido)
	fd := io_call(ob + ioo, 4, ob + sub, 1)
	check(ido > 0 && fd == 0, "fallback: modo loads and opens fd 0")
	iop.iop_sifcmd.sys[6] = {ob + oh, 7}

	h: Asm
	sc := imports(&h, "sifcmd", 8, 10)
	lsd := imports(&h, "libsd", 18, 26)
	hio := imports(&h, "ioman", 4)
	hsm := imports(&h, "sysmem", 99)
	big := str_words(&h, "cdrom0:\\BIG.BIN;1")
	tab := at(&h)
	put(&h, 0, 0, 0, 0)
	hh := at(&h)
	put(&h, JR_RA, 0)
	buf := at(&h)
	for _ in 0 ..< 0x40 {put(&h, 0)}
	entry = at(&h)
	put(&h, 0x27bdffe0, 0xafbf0000) // addiu sp, sp, -32; sw ra, 0(sp)
	la(&h, A0, tab)
	li(&h, A1, 2)
	jal(&h, sc)
	for cid in ([3]u32{0x80000005, 0x80000006, 1}) {
		if cid & 0x80000000 != 0 {
			put(&h, 0x3c040000 | 0x8000, 0x34840000 | cid & 0xffff) // lui a0, 0x8000; ori a0, a0, cid
		} else {
			li(&h, A0, cid)
		}
		la(&h, A1, hh)
		li(&h, A2, 0)
		jal(&h, sc + 8)
	}
	li(&h, A0, 0)
	la(&h, A1, hh)
	li(&h, A2, 0)
	jal(&h, lsd + 8)
	li(&h, A0, 0)
	li(&h, A1, 0)
	la(&h, A2, buf)
	li(&h, 7, 0x100)
	jal(&h, lsd)
	la(&h, A0, big)
	li(&h, A1, 1)
	jal(&h, hio)
	jal(&h, hsm)
	put(&h, 0x8fbf0000, JR_RA, 0x27bd0020) // lw ra, 0(sp); jr ra; addiu sp, sp, 32
	fh := build_mod("modh", &h, entry)
	cos := coroutines()
	before := slice_clone(iop.sys_blocks[:])
	r = load_buffer(fh)
	back = core.Compat_Key{.Iop_Fallback, core.compat_name("modh"), 0}
	check(r == {2, 0} && core.compat.calls[back].n == 1, "fallback: modh falls back")
	check(blocks_equal(before, iop.sys_blocks[:]) && coroutines() == cos, "fallback: modh's memory and threads undone")
	sc_ := &iop.iop_sifcmd
	check(sc_.sys[5] == {} && sc_.sys[6] == {ob + oh, 7}, "fallback: its system handler dropped, modo's put back")
	check(sc_.user_tab == 0 && sc_.user_size == 0, "fallback: its user table dropped")
	check(!iop.iop_cmd_deliver(0x80000005) && !iop.iop_cmd_deliver(1), "fallback: its commands deliver nowhere")
	check(iop.iop_sd.trans[0] == {} && iop.iop_sd.pending == 0, "fallback: its libsd handler dropped")
	iop.iop_sd.trans[0] = {ob + oh, 0}
	check(iop.sd_next_ee() == max(u64), "fallback: its block transfer stopped: none due with a handler")
	iop.iop_sd.trans[0] = {}
	check(io_call(ob + ioo, 6, 1, ob + ow, 1) == neg(9), "fallback: the fd it opened closed")
	check(io_call(ob + ioo, 6, fd, ob + ow, 1) == 1, "fallback: modo's fd still open")
	iop.iop_tick(cpu.state.cycles + 1 << 30)
	check(coroutines() == cos, "fallback: no handler runs after")

	// "modq" registers liba, then fails: modb, which calls liba, fails and
	// falls back too, its stub never patched into modq's freed image.
	fresh()
	iop.iop_irx = true
	q: Asm
	lc := imports(&q, "loadcore", 6)
	qsm := imports(&q, "sysmem", 99)
	tbl, ptr := exports(&q, "liba")
	q.w[ptr] = at(&q)
	put(&q, JR_RA, 0x24020700)
	entry = at(&q)
	prologue(&q)
	la(&q, A0, tbl)
	jal(&q, lc)
	jal(&q, qsm)
	epilogue(&q)
	check(load_buffer(build_mod("modq", &q, entry)) == {2, 0} && len(l.libs) == 0, "fallback: modq falls back, liba gone")
	imp := core.Compat_Key{.Iop_Import, core.compat_name("liba"), 0}
	back = core.Compat_Key{.Iop_Fallback, core.compat_name("modb"), 0}
	n_imp, n_back := core.compat.calls[imp].n, core.compat.calls[back].n
	fb, _ := mod_b(true)
	check(load_buffer(fb) == {2, 0}, "fallback: modb, importing liba, replies {2, 0}")
	check(core.compat.calls[imp].n == n_imp + 1 && core.compat.calls[back].n == n_back + 1, "fallback: modb's call reached no export, a row each")
	check(len(l.stubs) == 0 && len(l.pending) == 0 && len(l.modules) == 0, "fallback: nothing of modb is left")
}

snap8: core.Snapshot
snap8_loaded: bool // not emulated state

snap7: core.Snapshot
snap7_loaded: bool // not emulated state

TIMR_FNOS := [?]u32{4, 6, 10, 20, 22, 23, 24}

// timrman's ids: the timer's number from 1 in the top 4 bits, its base.
TIMER0 :: 0x1bf80110
TIMER1 :: 0x2bf80111
TIMER2 :: 0x3bf80112
TIMER3 :: 0x4bf80148
TIMER4 :: 0x5bf80149
TIMER5 :: 0x6bf8014a

// timrman: AllocHardTimer's search order and matching, FreeHardTimer, and
// each call's errors; a sysclock timer's compare handler runs at the cycle
// its compare and prescale give, its v0 the next compare, 0 stopping it; a
// timer far behind runs 16 and drops the rest; a handler that allocates
// gets -100, one that waits is stopped with a row; a 16-bit timer's compare
// is its low 16 bits, 0 a full wrap; another source is a row and never
// fires; the timers survive a snapshot, the loader's reset clears them, and
// a failed load puts back the timer it allocated.
test_timrman :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	// "modt": d {count, a0, next compare, an allocation's result}. h counts,
	// records a0 and returns d's next compare; ha allocates and returns 0;
	// hb waits.
	a: Asm
	tmo := imports(&a, "timrman", ..TIMR_FNOS[:])
	ts := imports(&a, "thbase", 24) // SleepThread
	d := at(&a)
	put(&a, 0, 0, 0, 0)
	h := at(&a)
	la(&a, T0, d)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, 0xad040004, 0x8d020008, JR_RA, 0) // sw a0, 4(t0); lw v0, 8(t0); jr ra
	ha := at(&a)
	prologue(&a)
	li(&a, A0, 1)
	li(&a, A1, 32)
	li(&a, A2, 1)
	jal(&a, tmo)
	la(&a, T0, d)
	put(&a, 0xad02000c) // sw v0, 12(t0)
	li(&a, V0, 0)
	epilogue(&a)
	hb := at(&a)
	prologue(&a)
	jal(&a, ts)
	li(&a, V0, 100)
	epilogue(&a)
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("modt", &a, entry), "modt", nil)
	b := module_base(id)
	tm :: proc(stubs, fno: u32, args: ..u32) -> u32 {return lib_call(stubs, TIMR_FNOS[:], fno, ..args)}
	t := b + tmo
	word :: proc(at: u32) -> u32 {return iop.iop_u32(at)^}
	check(id > 0 && iop.tim_next_ee() == max(u64), "timrman: the module loads, no timer due")

	check(tm(t, 4, 1, 32, 1) == TIMER5 && tm(t, 4, 1, 32, 1) == TIMER4 && tm(t, 4, 1, 32, 1) == TIMER3, "timrman: 32-bit sysclock timers in the order 5, 4, 3")
	check(tm(t, 4, 1, 32, 1) == neg(150) && tm(t, 4, 1, 32, 256) == neg(150), "timrman: none free")
	check(tm(t, 4, 1, 16, 8) == TIMER2 && tm(t, 4, 1, 16, 2) == neg(150), "timrman: timer 2 for prescale 8, none for a 16-bit prescale 2 left")
	check(tm(t, 4, 2, 16, 1) == TIMER0 && tm(t, 4, 4, 16, 1) == TIMER1, "timrman: the pixel and hline sources")
	check(tm(t, 6, 0) == neg(150) && tm(t, 6, 0x7bf80000) == neg(150) && tm(t, 6, TIMER4 + 1) == neg(150), "timrman: FreeHardTimer of no timer, or of an id that is not one")
	check(tm(t, 6, TIMER4) == 0 && tm(t, 6, TIMER3) == 0 && tm(t, 6, TIMER0) == 0 && tm(t, 6, TIMER1) == 0 && tm(t, 6, TIMER4) == neg(150), "timrman: FreeHardTimer, once")
	check(tm(t, 22, TIMER5, 1, 2, 1) == neg(405) && tm(t, 22, TIMER5, 1, 0, 3) == neg(153) && tm(t, 22, TIMER2, 1, 0, 16) == neg(153), "timrman: a bad mode, prescale")
	check(tm(t, 22, TIMER5, 2, 0, 1) == neg(152) && tm(t, 22, TIMER5, 3, 0, 1) == neg(152), "timrman: a source the timer lacks")
	check(tm(t, 23, TIMER5) == neg(155) && tm(t, 24, TIMER5) == neg(156), "timrman: start before setup, stop before start")

	// Timer 5 counts the sysclock at prescale 1: the handler at compare.
	check(tm(t, 20, TIMER5, 1000, b + h, 0x55) == 0 && tm(t, 22, TIMER5, 1, 0, 1) == 0, "timrman: handler set, set up")
	C :: 100_000
	r3000.state.cycles = C
	check(tm(t, 23, TIMER5) == 0 && iop.tim_next_ee() == (C + 1000) * 8 && iop.iop_wake_ee == (C + 1000) * 8, "timrman: started, the wake at its compare")
	check(tm(t, 23, TIMER5) == neg(154) && tm(t, 20, TIMER5, 5, b + h, 0) == neg(154) && tm(t, 22, TIMER5, 1, 0, 1) == neg(154), "timrman: busy while running")
	iop.iop_u32(b + d + 8)^ = 500
	iop.iop_tick((C + 999) * 8)
	check(word(b + d) == 0, "timrman: no handler before the compare")
	iop.iop_tick((C + 1000) * 8)
	check(word(b + d) == 1 && word(b + d + 4) == 0x55 && iop.tim_next_ee() == (C + 1500) * 8, "timrman: the handler at the compare, its arg in a0, its v0 the next compare")
	core.snap_op, core.snap_target = .Save, &snap7
	core.snap_yield()
	if !snap7_loaded {
		iop.iop_tick((C + 1500) * 8)
		check(word(b + d) == 2, "timrman: the next compare")
		snap7_loaded = true
		core.snap_op, core.snap_target = .Load, &snap7
		core.snap_yield()
	}
	check(word(b + d) == 1 && iop.iop_timr.t[5].due == C + 1500 && iop.iop_timr.armed == 1 << 5, "timrman: the load restores the timer")
	iop.iop_tick((C + 21_500) * 8)
	check(word(b + d) == 17 && iop.iop_timr.t[5].due == C + 22_000, "timrman: far behind, 16 run and the rest dropped, the grid kept")
	iop.iop_u32(b + d + 8)^ = 0
	iop.iop_tick((C + 22_000) * 8)
	check(word(b + d) == 18 && iop.iop_timr.armed == 0 && iop.tim_next_ee() == max(u64) && tm(t, 24, TIMER5) == neg(156), "timrman: v0 0 stops the timer")
	check(tm(t, 23, TIMER5) == 0 && iop.iop_timr.armed == 1 << 5 && tm(t, 24, TIMER5) == 0 && iop.iop_timr.armed == 0, "timrman: started again, stopped")

	// Handlers in interrupt context: an allocation is -100, and so is a sleep,
	// after which the handler's v0 keeps its timer going.
	tm(t, 20, TIMER5, 100, b + ha, 0)
	cur := r3000.state.cycles
	tm(t, 23, TIMER5)
	iop.iop_tick((cur + 100) * 8)
	check(word(b + d + 12) == neg(100) && iop.iop_timr.armed == 0, "timrman: AllocHardTimer in a handler is -100, its v0 0 stops it")
	tm(t, 20, TIMER5, 100, b + hb, 0)
	cur = r3000.state.cycles
	tm(t, 23, TIMER5)
	iop.iop_tick((cur + 100) * 8)
	check(core.compat.calls[core.Compat_Key{.Iop_Timer_Intr, b + hb, 0}].n == 0 && iop.iop_timr.armed == 1 << 5, "timrman: a handler that sleeps is no row, its v0 100 keeps the timer")
	check(tm(t, 24, TIMER5) == 0 && iop.iop_timr.armed == 0, "timrman: then stopped")

	// A 16-bit timer: the compare's low 16 bits, 0 a full count, by the prescale.
	tm(t, 20, TIMER2, 0x12345, b + h, 0)
	check(tm(t, 22, TIMER2, 1, 0, 8) == 0, "timrman: timer 2 at prescale 8")
	cur = r3000.state.cycles
	tm(t, 23, TIMER2)
	check(iop.tim_next_ee() == (cur + 0x2345 * 8) * 8, "timrman: a 16-bit compare's low bits")
	tm(t, 24, TIMER2)
	tm(t, 20, TIMER2, 0x10000, b + h, 0)
	tm(t, 23, TIMER2)
	check(iop.tim_next_ee() == (cur + 0x10000 * 8) * 8, "timrman: compare 0 counts the full 16 bits")
	tm(t, 24, TIMER2)

	// GetTimerCounter: counts of the prescale since the start, restarting at
	// the compare with a handler, wrapping at the width without; held when
	// stopped; an id past the six is 0 with a row.
	tm(t, 20, TIMER5, 1000, b + h, 0)
	cur = r3000.state.cycles
	tm(t, 23, TIMER5)
	r3000.state.cycles = cur + 250
	check(tm(t, 10, TIMER5) == 250, "timrman: the counter since the start")
	r3000.state.cycles = cur + 1250
	check(tm(t, 10, TIMER5) == 250, "timrman: the counter restarts at the compare")
	tm(t, 24, TIMER5)
	r3000.state.cycles = cur + 1600
	check(tm(t, 10, TIMER5) == 250, "timrman: a stopped counter holds")
	// A compare handler always sets the restart (TIMR_CMP), so a counter
	// that runs free past a compare is set by hand: after its handler at
	// 1000 it counts on from its start, not from the compare.
	tm(t, 20, TIMER5, 1000, b + h, 0)
	cur = r3000.state.cycles
	tm(t, 23, TIMER5)
	iop.iop_timr.t[5].mode &~= iop.TIMR_RESET
	iop.iop_u32(b + d + 8)^ = 1000
	iop.iop_tick((cur + 1000) * 8)
	iop.iop_u32(b + d + 8)^ = 0
	r3000.state.cycles = cur + 1250
	check(iop.iop_timr.t[5].mode != 0 && tm(t, 10, TIMER5) == 1250, "timrman: a counter without the restart runs on past a compare")
	tm(t, 24, TIMER5)
	tm(t, 20, TIMER2, 0, 0, 0)
	cur = r3000.state.cycles
	tm(t, 23, TIMER2)
	r3000.state.cycles = cur + 8 * 0x10005 + 7
	check(tm(t, 10, TIMER2) == 5, "timrman: a counter without a handler wraps at 16 bits, by the prescale")
	tm(t, 24, TIMER2)
	ck := core.Compat_Key{.Iop_Call, core.compat_name("timrman"), 10}
	check(tm(t, 10, 0x0bf80000) == 0 && core.compat.calls[ck].n == 1, "timrman: GetTimerCounter of no timer is 0, a row")

	// Another source: set up and started, never fires, a row.
	t0 := tm(t, 4, 2, 16, 1)
	tm(t, 20, t0, 10, b + h, 0)
	check(tm(t, 22, t0, 2, 0, 1) == 0 && core.compat.calls[core.Compat_Key{.Iop_Timer, 2, 0}].n == 1, "timrman: the pixel source is a row")
	check(tm(t, 23, t0) == 0 && iop.iop_timr.armed == 0, "timrman: started, never due")
	check(tm(t, 24, t0) == 0 && tm(t, 6, t0) == 0, "timrman: stopped, freed")

	// "modv" starts timer 4 with its handler, then fails: put back, timer 5 kept.
	iop.iop_u32(b + d + 8)^ = 500
	tm(t, 20, TIMER5, 500, b + h, 0)
	tm(t, 23, TIMER5)
	before := iop.iop_timr.t[4]
	v: Asm
	vt := imports(&v, "timrman", 4, 20, 22, 23)
	vsm := imports(&v, "sysmem", 99)
	vd := at(&v)
	put(&v, 0)
	vh := at(&v)
	put(&v, JR_RA, 0)
	entry = at(&v)
	prologue(&v)
	li(&v, A0, 1)
	li(&v, A1, 32)
	li(&v, A2, 1)
	jal(&v, vt)
	la(&v, T0, vd)
	put(&v, 0xad020000) // sw v0, 0(t0)
	la(&v, T0, vd)
	put(&v, 0x8d040000) // lw a0, 0(t0)
	li(&v, A1, 50)
	la(&v, A2, vh)
	li(&v, A3, 0)
	jal(&v, vt + 8)
	la(&v, T0, vd)
	put(&v, 0x8d040000)
	li(&v, A1, 1)
	li(&v, A2, 0)
	li(&v, A3, 1)
	jal(&v, vt + 16)
	la(&v, T0, vd)
	put(&v, 0x8d040000)
	jal(&v, vt + 24)
	jal(&v, vsm)
	epilogue(&v)
	check(load_buffer(build_mod("modv", &v, entry)) == {2, 0}, "timrman: modv falls back")
	check(iop.iop_timr.t[4] == before && iop.iop_timr.armed == 1 << 5 && iop.iop_timr.t[5].handler == b + h, "timrman: its timer put back, modt's kept")

	fresh()
	check(iop.iop_timr == {} && iop.tim_next_ee() == max(u64), "timrman: the loader's reset clears the timers")
}

// A timer driven through its registers, its handler on its interrupt line,
// as SNDCTLTX.IRX runs a 66-line tick: GetHardTimerIntrCode's lines and -1,
// RegisterIntrHandler's and ReleaseIntrHandler's errors; the handler runs
// only once EnableIntr enables its line, at each compare a line count of
// the NTSC line rate apart, its arg in a0; GetTimerStatus reads the mode
// and a compare flag the read clears; a v0 of 0 disables the line, which
// EnableIntr enables again; a mode without the repeat bit interrupts once;
// a counter without the restart wraps at its width before its next
// compare; ReleaseIntrHandler stops it.
test_timer_intr :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	TF := [?]u32{4, 7, 8, 11, 16}
	IF := [?]u32{4, 5, 6, 7}
	// d {count, a0, v0}: h counts, records a0 and returns d's v0.
	a: Asm
	tms := imports(&a, "timrman", ..TF[:])
	ins := imports(&a, "intrman", ..IF[:])
	d := at(&a)
	put(&a, 0, 0, 0)
	h := at(&a)
	la(&a, T0, d)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, 0xad040004, 0x8d020008, JR_RA, 0) // sw a0, 4(t0); lw v0, 8(t0); jr ra
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("modi", &a, entry), "modi", nil)
	b := module_base(id)
	tf, inf := TF, IF
	tm := proc(s: u32, tf: []u32, fno: u32, args: ..u32) -> u32 {return lib_call(s, tf, fno, ..args)}
	word :: proc(at: u32) -> u32 {return iop.iop_u32(at)^}
	t, n := b + tms, b + ins
	x := &iop.iop_timr

	check(id > 0 && tm(t, tf[:], 4, 4, 16, 1) == TIMER1, "timer intr: the 16-bit hline timer is timer 1")
	check(tm(t, tf[:], 16, TIMER1) == 5 && tm(t, tf[:], 16, TIMER3) == 14 && tm(t, tf[:], 16, TIMER5) == 16 && tm(t, tf[:], 16, 0) == 0xffff_ffff, "timer intr: GetHardTimerIntrCode's lines, -1 for no timer")
	check(tm(n, inf[:], 4, 5, 1, b + h, 0x77) == 0 && tm(n, inf[:], 4, 5, 1, b + h, 0) == neg(104), "timer intr: RegisterIntrHandler, then one already set")
	check(tm(n, inf[:], 4, 50, 1, b + h, 0) == neg(101) && tm(n, inf[:], 5, 9) == neg(105) && tm(n, inf[:], 5, 50) == neg(101), "timer intr: a bad line, none to release")

	P :: u64(66 * iop.TIMR_HLINE_CYCLES)
	C :: u64(100_000)
	r3000.state.cycles = C
	tm(t, tf[:], 11, TIMER1, 0x10042)
	check(tm(t, tf[:], 7, TIMER1, 0x158) == 0 && x.armed == 0 && iop.tim_next_ee() == max(u64), "timer intr: mode set, the line not enabled, nothing due")
	tm(n, inf[:], 6, 5)
	check(x.armed == 1 << 1 && iop.tim_next_ee() == (C + P) * 8, "timer intr: EnableIntr, due 66 lines on (the 16-bit compare)")
	iop.iop_u32(b + d + 8)^ = 1
	iop.iop_tick((C + P - 1) * 8)
	check(word(b + d) == 0, "timer intr: nothing before the compare")
	iop.iop_tick((C + P) * 8)
	check(word(b + d) == 1 && word(b + d + 4) == 0x77 && iop.tim_next_ee() == (C + 2 * P) * 8, "timer intr: the handler at the compare, its arg in a0, the next a period on")
	check(tm(t, tf[:], 8, TIMER1) == 0x958 && tm(t, tf[:], 8, TIMER1) == 0x158, "timer intr: the status's compare flag, cleared by the read")
	iop.iop_u32(b + d + 8)^ = 0
	iop.iop_tick((C + 2 * P) * 8)
	check(word(b + d) == 2 && x.armed == 0, "timer intr: v0 0 disables the line")
	iop.iop_u32(b + d + 8)^ = 1
	tm(n, inf[:], 6, 5)
	iop.iop_tick((C + 3 * P) * 8)
	check(word(b + d) == 3, "timer intr: EnableIntr again, the handler at the next compare")
	tm(n, inf[:], 7, 5, 0)
	check(x.armed == 0, "timer intr: DisableIntr stops it")
	tm(n, inf[:], 6, 5)

	// No repeat bit: once.
	cur := r3000.state.cycles
	tm(t, tf[:], 7, TIMER1, 0x118)
	iop.iop_tick((cur + P) * 8)
	check(word(b + d) == 4 && x.armed == 0, "timer intr: without the repeat bit, one interrupt")
	check(tm(n, inf[:], 5, 5) == 0 && tm(n, inf[:], 5, 5) == neg(105), "timer intr: released")
	tm(t, tf[:], 7, TIMER1, 0x158)
	check(x.armed == 0, "timer intr: released, never due")

	// Timer 2 at the sysclock, no restart: the next compare a 16-bit wrap on.
	check(tm(t, tf[:], 4, 1, 16, 8) == TIMER2 && tm(n, inf[:], 4, 6, 1, b + h, 0) == 0, "timer intr: timer 2, its handler on line 6")
	tm(n, inf[:], 6, 6)
	tm(t, tf[:], 11, TIMER2, 1000)
	cur = r3000.state.cycles
	tm(t, tf[:], 7, TIMER2, 0x50)
	iop.iop_tick((cur + 1000) * 8)
	check(word(b + d) == 5 && iop.tim_next_ee() == (cur + 1000 + 0x10000) * 8, "timer intr: without the restart, the next compare after a wrap")
	cur = r3000.state.cycles
	tm(t, tf[:], 7, TIMER2, 0x258)
	check(iop.tim_next_ee() == (cur + 8 * 1000) * 8, "timer intr: prescale 8 (0x200)")

	fresh()
	check(iop.iop_timr == {}, "timer intr: the loader's reset clears the lines")
}

// thbase 43 GetSystemTimeLow: the low word of what 34 GetSystemTime gives,
// tracking the IOP's clock past 32 bits.
test_system_time :: proc() {
	fresh()
	fnos := [?]u32{34, 43}
	a: Asm
	tb := imports(&a, "thbase", ..fnos[:])
	d := at(&a)
	put(&a, 0, 0)
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("mods", &a, entry), "mods", nil)
	b := module_base(id)
	C :: u64(0x1_2345_6789)
	r3000.state.cycles = C
	check(id > 0 && lib_call(b + tb, fnos[:], 34, b + d) == 0, "thbase: GetSystemTime")
	lo, hi := iop.iop_u32(b + d)^, iop.iop_u32(b + d + 4)^
	W :: C + iop.IOP_BOOT_TIME // the clock ran before the IOP's first instruction
	check(lo == u32(W & 0xffff_ffff) && hi == u32(W >> 32) && lib_call(b + tb, fnos[:], 43) == lo, "thbase: GetSystemTimeLow is GetSystemTime's low word")
	r3000.state.cycles = C + 1000
	check(lib_call(b + tb, fnos[:], 43) == lo + 1000, "thbase: GetSystemTimeLow tracks the clock")
}

// thbase fno with a0..a2, from the context iop_sched.intr names.
tb_call :: proc(fno: u32, a0: u32 = 0, a1: u32 = 0, a2: u32 = 0) -> u32 {
	r := &r3000.state.r
	r[4], r[5], r[6] = a0, a1, a2
	v, ok := iop.th_base(fno)
	check(ok, "thbase: a served call")
	return v
}

// thbase 35 SetAlarm against ps2sdk's thbase: a thread's call only; a clock
// under 100 microseconds raised to it and written back, one with a high word
// kept; a second alarm of the same handler and argument -104; the handler
// at the due cycle, its argument in a0, its v0 the next alarm counted from
// this one and raised to the minimum, 0 ending it; the loader's reset and a
// failed load's undo, of an alarm whose handler it frees, ending alarms.
test_alarm :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	// "moda": d {count, a0, v0, clock lo, clock hi}; h counts, records a0
	// and returns d's v0.
	a: Asm
	d := at(&a)
	put(&a, 0, 0, 0, 0, 0)
	h := at(&a)
	la(&a, T0, d)
	put(&a, 0x8d090000, 0, 0x25290001, 0xad090000) // lw t1, 0(t0); nop; addiu t1, t1, 1; sw t1, 0(t0)
	put(&a, 0xad040004, 0x8d020008, JR_RA, 0) // sw a0, 4(t0); lw v0, 8(t0); jr ra
	entry := at(&a)
	put(&a, JR_RA, 0x24020000)
	id, _ := iop.iop_load(build_mod("moda", &a, entry), "moda", nil)
	b := module_base(id)
	word :: proc(at: u32) -> u32 {return iop.iop_u32(at)^}
	clock := b + d + 12
	x := &iop.iop_timr
	MIN :: u64(iop.ALARM_MIN)
	check(id > 0 && MIN == 3686, "alarm: the module loads, the minimum 100 microseconds")

	iop.iop_sched.intr = true
	check(tb_call(35, clock, b + h, 0x55) == neg(-iop.KE_ILLEGAL_CONTEXT) && x.nalarm == 0, "alarm: SetAlarm in a handler is illegal")
	iop.iop_sched.intr = false
	C :: u64(100_000)
	r3000.state.cycles = C
	iop.iop_u32(clock)^ = 10
	check(tb_call(35, clock, b + h, 0x55) == 0 && word(clock) == u32(MIN), "alarm: set, its short clock raised and written back")
	check(x.nalarm == 1 && x.alarms[0].due == C + MIN && iop.tim_next_ee() == (C + MIN) * 8 && iop.iop_wake_ee == (C + MIN) * 8, "alarm: due at the minimum, the wake there")
	check(tb_call(35, clock, b + h, 0x55) == neg(104) && x.nalarm == 1, "alarm: the same handler and argument again is -104")
	iop.iop_u32(clock)^, iop.iop_u32(clock + 4)^ = 5, 1
	check(tb_call(35, clock, b + h, 0x66) == 0 && word(clock) == 5 && x.alarms[1].due == C + 1 << 32 + 5, "alarm: another argument; a clock with a high word kept")
	// A full table: KE_NO_MEMORY and a row; the table as it was after.
	for i in u32(2) ..< iop.ALARM_N {tb_call(35, clock, b + h, 0x100 + i)}
	fk := core.Compat_Key{.Iop_Timer_Intr, b + h, 0}
	check(x.nalarm == iop.ALARM_N && core.compat.calls[fk].n == 0, "alarm: the table filled")
	check(tb_call(35, clock, b + h, 0x77) == neg(-iop.KE_NO_MEMORY) && x.nalarm == iop.ALARM_N && core.compat.calls[fk].n == 1, "alarm: one more on a full table is KE_NO_MEMORY, a row")
	x.nalarm = 2

	iop.iop_u32(b + d + 8)^ = 10
	iop.iop_tick((C + MIN - 1) * 8)
	check(word(b + d) == 0, "alarm: no handler before it is due")
	iop.iop_tick((C + MIN) * 8)
	check(word(b + d) == 1 && word(b + d + 4) == 0x55, "alarm: the handler when due, its argument in a0")
	check(x.nalarm == 2 && iop.tim_next_ee() == (C + 2 * MIN) * 8, "alarm: a v0 under the minimum raised to it, counted from the last")
	iop.iop_u32(b + d + 8)^ = 0
	iop.iop_tick((C + 2 * MIN) * 8)
	check(word(b + d) == 2 && x.nalarm == 1 && x.alarms[0].arg == 0x66, "alarm: v0 0 ends it")
	check(tb_call(35, clock, b + h, 0x55) == 0 && x.nalarm == 2, "alarm: an ended alarm set again")

	// The undo of a load that freed the handler ends its alarms; one whose
	// handler and argument lie outside stays.
	iop.iop_u32(clock)^, iop.iop_u32(clock + 4)^ = 1000, 0
	check(tb_call(35, clock, 0x1000, 0x2000) == 0 && x.nalarm == 3, "alarm: one outside the module")
	saved := x^
	iop.tim_undo(saved, {{b, at(&a), 0}})
	check(x.nalarm == 1 && x.alarms[0].handler == 0x1000, "alarm: a failed load's undo ends the alarms of the memory it frees")

	// iSetAlarm and iCancelAlarm in a handler only, CancelAlarm on a thread
	// only; a cancel finds handler and argument both, else -105.
	iop.iop_u32(clock)^ = 1000
	check(tb_call(36, clock, b + h, 0x77) == neg(-iop.KE_ILLEGAL_CONTEXT) && x.nalarm == 1, "alarm: iSetAlarm on a thread is illegal")
	iop.iop_sched.intr = true
	check(tb_call(36, clock, b + h, 0x77) == 0 && x.nalarm == 2 && x.alarms[1].arg == 0x77, "alarm: iSetAlarm in a handler")
	check(tb_call(37, b + h, 0x77) == neg(-iop.KE_ILLEGAL_CONTEXT) && x.nalarm == 2, "alarm: CancelAlarm in a handler is illegal")
	check(tb_call(38, b + h, 0x78) == neg(105) && tb_call(38, 0x1000, 0x77) == neg(105) && x.nalarm == 2, "alarm: iCancelAlarm needs handler and argument both")
	check(tb_call(38, 0x1000, 0x2000) == 0 && x.nalarm == 1 && x.alarms[0].arg == 0x77, "alarm: iCancelAlarm ends it")
	check(tb_call(38, 0x1000, 0x2000) == neg(105), "alarm: a second cancel is -105")
	iop.iop_sched.intr = false
	check(tb_call(38, b + h, 0x77) == neg(-iop.KE_ILLEGAL_CONTEXT) && x.nalarm == 1, "alarm: iCancelAlarm on a thread is illegal")
	check(tb_call(37, b + h, 0x77) == 0 && x.nalarm == 0 && iop.tim_next_ee() == max(u64), "alarm: CancelAlarm ends it, none due")
	check(tb_call(37, b + h, 0x77) == neg(105), "alarm: CancelAlarm of none is -105")

	fresh()
	check(iop.iop_timr.nalarm == 0 && iop.tim_next_ee() == max(u64), "alarm: the loader's reset clears the alarms")
}

// thbase 27 CancelWakeupThread: a thread's call only; the thread's wakeups,
// 0 the caller's, returned and cleared; an unknown thread -407. 28
// iCancelWakeupThread: a handler's call only, thread 0 -406.
test_wakeup_cancel :: proc() {
	fresh()
	s := &iop.iop_sched
	t := iop.th_new(0x1000, 0x2000, 0x100, 0, 10)
	id := t.id
	t.wakeups = 3
	s.intr = true
	check(tb_call(27, id) == neg(-iop.KE_ILLEGAL_CONTEXT) && t.wakeups == 3, "cancel wakeup: in a handler illegal")
	s.intr = false
	check(tb_call(27, id) == 3 && t.wakeups == 0 && tb_call(27, id) == 0, "cancel wakeup: the count returned and cleared")
	check(tb_call(27, id + 1) == neg(-iop.KE_UNKNOWN_THID), "cancel wakeup: an unknown thread")
	cur := s.cur
	s.cur, t.wakeups = id, 2
	check(tb_call(27, 0) == 2 && t.wakeups == 0, "cancel wakeup: thread 0 is the caller")
	s.cur = cur
	t.wakeups = 4
	check(tb_call(28, id) == neg(-iop.KE_ILLEGAL_CONTEXT) && t.wakeups == 4, "icancel wakeup: in a thread illegal")
	s.intr = true
	check(tb_call(28, 0) == neg(-iop.KE_ILLEGAL_THID), "icancel wakeup: thread 0 illegal")
	check(tb_call(28, id) == 4 && t.wakeups == 0, "icancel wakeup: the count returned and cleared")
	s.intr = false
	fresh()
}

// thbase 4 CreateThread against this ROM's: the attr, the priority, the
// entry's alignment and the stack size checked in that order, with entry 0
// taken and attr 0x100000 refused; the stack size rounded up to 256 and
// written back, the stack 0xff but for its top 0x30. Thread id 0 is -406 on
// thbase 5, 6, 7, 10, 11, 25 and 26, and CreateSema takes no attr bit
// outside 0x101.
test_create_thread :: proc() {
	fresh()
	P :: 0x00040000
	create :: proc(attr, entry, size, prio: u32) -> u32 {
		for w, i in ([5]u32{attr, 0, entry, size, prio}) {iop.iop_u32(P + 4 * u32(i))^ = w}
		return tb_call(4, P)
	}
	ill :: proc(e: i32) -> u32 {return neg(-e)}
	check(create(0x100000, 0x1000, 0x800, 20) == ill(iop.KE_ILLEGAL_ATTR), "CreateThread: attr 0x100000 is refused")
	check(create(0x10, 0x1002, 0x10, 0) == ill(iop.KE_ILLEGAL_ATTR), "CreateThread: the attr is checked first")
	check(create(0, 0x1002, 0x10, 0) == ill(iop.KE_ILLEGAL_PRIORITY), "CreateThread: then the priority")
	check(create(0, 0x1000, 0x800, 127) == ill(iop.KE_ILLEGAL_PRIORITY), "CreateThread: no priority past the lowest")
	check(create(0, 0x1002, 0x10, 20) == ill(iop.KE_ILLEGAL_ENTRY), "CreateThread: then the entry's alignment")
	check(create(0, 0x1000, 0x12f, 20) == ill(iop.KE_ILLEGAL_STACK_SIZE), "CreateThread: then a stack under 0x130")
	check(iop.iop_u32(P + 12)^ == 0x12f, "CreateThread: a refused size is not written back")
	for size in ([3]u32{0xffffff01, 0xffffffff, iop.SYS_END - iop.SYS_BASE + 1}) {
		check(create(0, 0x1000, size, 20) == ill(iop.KE_NO_MEMORY) && iop.iop_u32(P + 12)^ == size, "CreateThread: a size past sysmem is no memory, not wrapped")
	}
	// Where the stack will go, cleared so the unfilled top shows.
	at := iop.sys_alloc(.High, 0x200)
	check(at != 0 && iop.sys_free(at), "CreateThread: a stack's place")
	for i in u32(0) ..< 0x200 / 4 {iop.iop_u32(at + 4 * i)^ = 0}
	tid := create(0x02000008, 0, 0x130, 20)
	check(i32(tid) > 0, "CreateThread: entry 0 and the least stack are taken")
	check(tb_call(22, tid, P + 0x100) == 0 && iop.iop_u32(P + 0x11c)^ == 20 && iop.iop_u32(P + 0x120)^ == 0, "CreateThread: no current priority until it is started")
	check(tb_call(46, tid) == 0x200 - 0x30, "GetThreadStackFreeSize: the fill not yet written over")
	t := iop.th_find(tid)
	check(t != nil && t.stack == at && t.stacksize == 0x200 && iop.iop_u32(P + 12)^ == 0x200, "CreateThread: the size rounded up to 256 and written back")
	top := t.stack + 0x200 - 0x30
	check(iop.iop_u32(t.stack)^ == 0xffffffff && iop.iop_u32(top - 4)^ == 0xffffffff, "CreateThread: the stack is filled with 0xff")
	check(iop.iop_u32(top)^ == 0 && iop.iop_u32(top + 0x2c)^ == 0, "CreateThread: but for its top 0x30")
	for fno in ([5]u32{5, 6, 7, 10, 25}) {check(tb_call(fno, 0) == ill(iop.KE_ILLEGAL_THID), "thbase: thread 0 is -406")}
	iop.iop_sched.intr = true
	for fno in ([2]u32{11, 26}) {check(tb_call(fno, 0) == ill(iop.KE_ILLEGAL_THID), "thbase: thread 0 is -406 from a handler")}
	iop.iop_sched.intr = false
	sema :: proc(attr: u32) -> u32 {
		for w, i in ([4]u32{attr, 0, 0, 1}) {iop.iop_u32(P + 4 * u32(i))^ = w}
		r3000.state.r[4] = P
		v, ok := iop.th_semap(4)
		check(ok, "CreateSema: served")
		return v
	}
	check(sema(2) == ill(iop.KE_ILLEGAL_ATTR) && sema(0x200) == ill(iop.KE_ILLEGAL_ATTR), "CreateSema: an attr bit outside 0x101 is refused")
	check(i32(sema(0x101)) > 0, "CreateSema: SA_THPRI and SA_IHTHPRI are taken")
	fresh()
}

// The error codes of intrman, loadcore, cdvdman and vblank where retail has
// one: CpuSuspendIntr and CpuDisableIntr -102 when interrupts were off, the
// old state stored either way, and a handler's off; RegisterLibraryEntries -1
// for no table, a bad magic and a name and major already there, and
// ReleaseLibraryEntries -1 for a table not registered; sceCdGetError none
// and sceCdDiskReady mode 8 the ready register; WaitVblank* from a handler
// -100; AddVblankHandler's no-room before its duplicate.
test_error_rows :: proc() {
	fresh()
	P :: 0x00040000
	call :: proc(lib: string, fno: u32, a0: u32 = 0, a1: u32 = 0, a2: u32 = 0, a3: u32 = 0) -> u32 {
		r := &r3000.state.r
		r[4], r[5], r[6], r[7] = a0, a1, a2, a3
		v, ok := iop.hle_fn(lib, fno)
		check(ok, fmt.tprintf("error rows: %s %d served", lib, fno))
		return v
	}
	cpudi := neg(-iop.KE_CPUDI)
	st := iop.iop_u32(P)
	st^ = 0xdead
	check(call("intrman", 17, P) == 0 && st^ == iop.INTR_ON_STATE, "intr: a suspend from on gives 0 and the on state")
	st^ = 0xdead
	check(call("intrman", 17, P) == cpudi && st^ == 0, "intr: a second suspend -102, the off state stored")
	check(call("intrman", 17, 0) == cpudi, "intr: a null state pointer is not written")
	check(call("intrman", 8) == cpudi, "intr: a disable while off -102")
	check(call("intrman", 18, iop.INTR_ON_STATE) == 0 && call("intrman", 8) == 0, "intr: resumed on, a disable gives 0")
	check(call("intrman", 9) == 0 && call("intrman", 18, 0) == 0 && call("intrman", 8) == cpudi, "intr: enable, then a resume to off")
	check(call("intrman", 18, 1) == 0 && call("intrman", 8) == 0, "intr: a resume to a literal 1 is on")
	check(call("intrman", 18, 3) == 0 && call("intrman", 17, P) == 0 && st^ == 1, "intr: any state with bit 0 is on")
	check(call("intrman", 18, 0x404) == 0 && call("intrman", 8) == cpudi, "intr: a status-like 0x404 is off, bit 0 clear")
	call("intrman", 9)
	iop.iop_sched.intr = true
	check(call("intrman", 17, P) == cpudi && st^ == 0, "intr: a handler's interrupts are off")
	iop.iop_sched.intr = false
	check(call("intrman", 8) == 0, "intr: and a handler's calls leave the thread's state")
	call("intrman", 9)

	err := neg(-iop.KE_ERROR)
	T :: P + 0x100
	words := [8]u32{0xdead, 0, 0x0102, 0, 0x74736574, 0x0000006c, 0x1000, 0} // "testl", version 1.2
	for w, i in words {iop.iop_u32(T + 4 * u32(i))^ = w}
	check(call("loadcore", 6, 0) == err && call("loadcore", 6, T) == err, "loadcore: no table, a bad magic -1")
	iop.iop_u32(T)^ = iop.IRX_EXPORT_MAGIC
	check(call("loadcore", 6, T) == 0, "loadcore: a table registered")
	check(call("loadcore", 6, T) == err, "loadcore: the same name and major again -1")
	check(call("loadcore", 7, T + 0x40) == err, "loadcore: releasing a table not registered -1")
	check(call("loadcore", 7, T) == 0 && call("loadcore", 7, T) == err, "loadcore: released once")

	check(call("cdvdman", 8) == 0, "cdvdman: sceCdGetError, none")
	check(call("cdvdman", 13, 0) == 2 && call("cdvdman", 13, 1) == 2, "cdvdman: sceCdDiskReady, ready")
	check(call("cdvdman", 13, 8) == iop.CD_READY_REG, "cdvdman: sceCdDiskReady mode 8, the ready register")

	vs, ve := iop.ee_vblank_start, iop.ee_vblank_end
	defer iop.ee_vblank_start, iop.ee_vblank_end = vs, ve
	iop.ee_vblank_start, iop.ee_vblank_end = &vbl_start, &vbl_end
	iop.iop_sched.intr = true
	for fno in u32(4) ..= 7 {check(call("vblank", fno) == neg(-iop.KE_ILLEGAL_CONTEXT), "vblank: a wait from a handler -100")}
	iop.iop_sched.intr = false
	check(call("vblank", 8, 0, 0, 0x1000, 0) == 0, "vblank: a handler added")
	check(call("vblank", 8, 0, 0, 0x1000, 0) == neg(-iop.KE_FOUND_HANDLER), "vblank: the same again -104")
	for k in u32(1) ..< iop.VBL_HANDLERS {check(call("vblank", 8, 0, 0, 0x1000 + 4 * k, 0) == 0, "vblank: room for 14")}
	check(call("vblank", 8, 0, 0, 0x1000, 0) == neg(-iop.KE_NO_MEMORY), "vblank: full is told before a duplicate")
	fresh()
}

// thbase 19 iReleaseWaitThread: a handler's call only; thread 0 -406, an
// unknown thread -407, one not waiting -416; a waiting thread, of any wait,
// ready with its wait returning KE_RELEASE_WAIT.
test_release_wait :: proc() {
	fresh()
	s := &iop.iop_sched
	t := iop.th_new(0x1000, 0x2000, 0x100, 0, 10)
	id := t.id
	t.status = .Sleep
	check(tb_call(19, id) == neg(-iop.KE_ILLEGAL_CONTEXT) && t.status == .Sleep, "release wait: on a thread illegal")
	s.intr = true
	check(tb_call(19, 0) == neg(-iop.KE_ILLEGAL_THID) && tb_call(19, id + 1) == neg(-iop.KE_UNKNOWN_THID), "release wait: thread 0, an unknown thread")
	check(tb_call(19, id) == 0 && t.status == .Ready && t.wake == neg(-iop.KE_RELEASE_WAIT), "release wait: a sleeper ready, its wait KE_RELEASE_WAIT")
	check(tb_call(19, id) == neg(-iop.KE_NOT_WAIT), "release wait: a ready thread is not waiting")
	for st in ([?]iop.Th_Status{.Wait, .Evf, .Delay, .Start}) {
		t.status, t.wake = st, 0
		check(tb_call(19, id) == 0 && t.status == .Ready && t.wake == neg(-iop.KE_RELEASE_WAIT), fmt.tprintf("release wait: a %v wait released", st))
	}
	t.status = .Dormant
	check(tb_call(19, id) == neg(-iop.KE_NOT_WAIT), "release wait: a dormant thread is not waiting")
	check(tb_call(18, id) == neg(-iop.KE_ILLEGAL_CONTEXT), "release wait: ReleaseWaitThread in a handler illegal")
	s.intr = false
	// 18 ReleaseWaitThread, the same from a thread.
	t.status, t.wake = .Sleep, 0
	check(tb_call(18, 0) == neg(-iop.KE_ILLEGAL_THID) && tb_call(18, id + 1) == neg(-iop.KE_UNKNOWN_THID), "release wait: 18 of thread 0, an unknown thread")
	s.cur = id
	check(tb_call(18, id) == neg(-iop.KE_ILLEGAL_THID), "release wait: 18 of the caller itself")
	s.cur = 0
	check(tb_call(18, id) == 0 && t.status == .Ready && t.wake == neg(-iop.KE_RELEASE_WAIT), "release wait: 18 ends a sleep")
	fresh()
}

// The EE kernel's next vblank start and end the vblank test hands the IOP
// (not emulated state: kernel_init points the IOP at the kernel's own).
vbl_start, vbl_end: u64
snap9: core.Snapshot
snap9_loaded: bool // not emulated state
snap10: core.Snapshot
snap10_loaded: bool // not emulated state

// vblank 4 and 6 wait for the next vblank start and return at once in
// vblank; 5 and 7 the same for the end, out of it; none at once before the
// first start. A waiter is a delayed thread, woken at its edge with every
// other on it; it survives a snapshot, a failed load's undo leaves none, a
// handler that calls one gets KE_ILLEGAL_CONTEXT and goes on.
test_vblank :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	s := &iop.iop_sched
	F :: cpu.CYCLES_PER_FRAME
	L :: F / 262
	iop.ee_vblank_start, iop.ee_vblank_end = &vbl_start, &vbl_end
	defer iop.ee_vblank_start, iop.ee_vblank_end = nil, nil
	// "modq": threads A and B (priority 20) wait for the end by 5 and log 1
	// and 2; C (20) waits for vblank by 6 and logs 3; handlers h4 and h7 call
	// 4 and 7.
	a: Asm
	VB_FNOS :: [4]u32{4, 5, 6, 7}
	fnos := VB_FNOS
	vb := imports(&a, "vblank", ..fnos[:])
	tb := imports(&a, "thbase", 4, 6)
	logp := log_words(&a, 4)
	ths := at(&a)
	put(&a, 0, 0, 0)
	ea := at(&a)
	prologue(&a)
	jal(&a, vb + 8)
	log_v(&a, logp, 1)
	epilogue(&a)
	eb := at(&a)
	prologue(&a)
	jal(&a, vb + 8)
	log_v(&a, logp, 2)
	epilogue(&a)
	ec := at(&a)
	prologue(&a)
	jal(&a, vb + 16)
	log_v(&a, logp, 3)
	epilogue(&a)
	h4 := at(&a)
	prologue(&a)
	jal(&a, vb)
	epilogue(&a)
	h7 := at(&a)
	prologue(&a)
	jal(&a, vb + 24)
	epilogue(&a)
	params := [3]u32{thread_param(&a, ea, 20), thread_param(&a, eb, 20), thread_param(&a, ec, 20)}
	entry := at(&a)
	prologue(&a)
	for p, i in params {
		call_addr(&a, tb, p, ths + 4 * u32(i))
		call_word(&a, tb + 8, ths + 4 * u32(i))
	}
	li(&a, V0, 0)
	epilogue(&a)

	// Called with no thread: 0 at once, KE_CAN_NOT_WAIT for a wait.
	vb_at :: proc(b, vb: u32, ee: u64) -> [4]u32 {
		r3000.state.cycles = (ee + 7) / 8
		out: [4]u32
		fnos := VB_FNOS
		for f, i in fnos {out[i] = lib_call(b + vb, fnos[:], f)}
		return out
	}
	WAIT := neg(417)
	vbl_start, vbl_end = F - 22 * L, F
	cpu.state.cycles, r3000.state.cycles = 0, 0 // a load brings the IOP's clock up to the EE's
	id, r := iop.iop_load(build_mod("modq", &a, entry), "modq", nil)
	b := module_base(id)
	check(id > 0 && r == 0, "vblank: modq loads")
	check(vb_at(b, vb, 0) == {WAIT, WAIT, WAIT, WAIT} && vb_at(b, vb, F - 22 * L - 8) == {WAIT, WAIT, WAIT, WAIT}, "vblank: before the first start every call waits")
	check(vb_at(b, vb, F - 22 * L) == {WAIT, WAIT, 0, WAIT} && vb_at(b, vb, F - 8) == {WAIT, WAIT, 0, WAIT}, "vblank: from a start, 6 at once, 4, 5 and 7 wait")
	check(vb_at(b, vb, F) == {WAIT, WAIT, WAIT, 0} && vb_at(b, vb, 2 * F - 22 * L - 8) == {WAIT, WAIT, WAIT, 0}, "vblank: from an end, 7 at once, 4, 5 and 6 wait")
	check(vb_at(b, vb, 10 * F + 1) == {WAIT, WAIT, WAIT, 0} && vb_at(b, vb, 11 * F - 21 * L) == {WAIT, WAIT, 0, WAIT}, "vblank: the IOP's clock frames past the kernel's next edges")
	vbl_start, vbl_end = 2 * F - 22 * L, 2 * F
	check(vb_at(b, vb, F + 8) == {WAIT, WAIT, WAIT, 0}, "vblank: the kernel's next edges, past its last end")

	// A call on an edge's very cycle has missed its pulse: 4 and 5 wait for the
	// following edge. 6 and 7 are up from that cycle.
	vbl_start, vbl_end = F - 22 * L, F
	edge4, set4 := iop.vblank_wait_for(4, F - 22 * L)
	edge5, set5 := iop.vblank_wait_for(5, F)
	check(edge4 == 2 * F - 22 * L && !set4, "vblank: 4 on the start's cycle waits for the following start")
	check(edge5 == 2 * F && !set5, "vblank: 5 on the end's cycle waits for the following end")
	_, set6 := iop.vblank_wait_for(6, F - 22 * L)
	_, set7 := iop.vblank_wait_for(7, F)
	check(set6 && set7, "vblank: 6 and 7 pass on the edge's cycle")

	// modq's threads, started in vblank: C passes, A and B wait for the end.
	fresh()
	vbl_start, vbl_end = 2 * F - 22 * L, F
	cpu.state.cycles = F - 21 * L
	r3000.state.cycles = cpu.state.cycles / 8
	id, r = iop.iop_load(build_mod("modq", &a, entry), "modq", nil)
	b = module_base(id)
	th :: proc(b, ths: u32, i: u32) -> ^iop.Iop_Thread {return iop.th_find(iop.iop_u32(b + ths + 4 * i)^)}
	WAKE :: (F + 7) / 8
	check(id > 0 && r == 0 && log_equal(b, logp, {3}), "vblank: in vblank a waiter by 6 passes at once")
	ta, tb2 := th(b, ths, 0), th(b, ths, 1)
	check(ta.status == .Delay && tb2.status == .Delay && ta.wake_at == WAKE && tb2.wake_at == WAKE, "vblank: the end waiters are delayed to the end")
	check(iop.iop_wake_ee == WAKE * 8 && iop.iop_wake_ee >= F, "vblank: the IOP's wake is the end, not before it")
	iop.iop_tick((F - 21 * L) & ~u64(7))
	check(log_equal(b, logp, {3}) && th(b, ths, 0).status == .Delay, "vblank: a tick short of the end runs nothing, no thread ready")
	core.snap_op, core.snap_target = .Save, &snap9
	core.snap_yield()
	if !snap9_loaded {
		iop.iop_tick(F)
		check(log_equal(b, logp, {3, 1, 2}), "vblank: at the end both waiters wake, in the order they waited")
		snap9_loaded = true
		core.snap_op, core.snap_target = .Load, &snap9
		core.snap_yield()
	}
	check(log_equal(b, logp, {3}) && th(b, ths, 0).status == .Delay && th(b, ths, 1).wake_at == WAKE, "vblank: the load puts the waiters back")
	iop.iop_tick(F)
	check(log_equal(b, logp, {3, 1, 2}), "vblank: the restored waiters wake at the end")

	// Out of vblank, a handler's call is KE_ILLEGAL_CONTEXT and it goes on,
	// whether the call would wait (4) or pass (7).
	check(iop.th_intr(b + h4, 0, 0) == .None, "vblank: a handler waiting for the start goes on")
	check(iop.th_intr(b + h7, 0, 0) == .None, "vblank: so does one whose call would pass")

	// "modz": its thread (priority 5) waits for the end, then its start
	// fails: the thread and its wait are gone.
	cpu.state.cycles = 2 * F - 21 * L
	vbl_start, vbl_end = 3 * F - 22 * L, 2 * F
	z: Asm
	zvb := imports(&z, "vblank", 5)
	ztb := imports(&z, "thbase", 4, 6)
	zsm := imports(&z, "sysmem", 99)
	zth := at(&z)
	put(&z, 0)
	ze := at(&z)
	prologue(&z)
	jal(&z, zvb)
	epilogue(&z)
	zp := thread_param(&z, ze, 5)
	entry = at(&z)
	prologue(&z)
	call_addr(&z, ztb, zp, zth)
	call_word(&z, ztb + 8, zth)
	jal(&z, zsm)
	li(&z, V0, 0)
	epilogue(&z)
	threads := len(s.threads)
	idz, _ := iop.iop_load(build_mod("modz", &z, entry), "modz", nil)
	delayed := 0
	for t in s.threads {if t.status == .Delay {delayed += 1}}
	check(idz <= 0 && len(s.threads) == threads && delayed == 0, "vblank: a failed load's waiting thread leaves no waiter")

	// "modw", started in vblank: threads of priority 30, 10 and 20 wait for the
	// end by 5 and log 1, 2 and 3; one of 40 waits by 4, in vblank already, and
	// logs 4. The end wakes the three, best priority first, and not the fourth;
	// the next start wakes it.
	fresh()
	vbl_start, vbl_end = 2 * F - 22 * L, F
	cpu.state.cycles = F - 21 * L
	r3000.state.cycles = cpu.state.cycles / 8
	w: Asm
	wvb := imports(&w, "vblank", 4, 5)
	wtb := imports(&w, "thbase", 4, 6)
	wlog := log_words(&w, 5)
	wth := at(&w)
	put(&w, 0, 0, 0, 0)
	WAITERS := [4][3]u32{{8, 1, 30}, {8, 2, 10}, {8, 3, 20}, {0, 4, 40}}
	wparams: [4]u32
	for v, i in WAITERS {
		e := at(&w)
		prologue(&w)
		jal(&w, wvb + v[0])
		log_v(&w, wlog, v[1])
		epilogue(&w)
		wparams[i] = thread_param(&w, e, v[2])
	}
	entry = at(&w)
	prologue(&w)
	for p, i in wparams {
		call_addr(&w, wtb, p, wth + 4 * u32(i))
		call_word(&w, wtb + 8, wth + 4 * u32(i))
	}
	li(&w, V0, 0)
	epilogue(&w)
	id, r = iop.iop_load(build_mod("modw", &w, entry), "modw", nil)
	b = module_base(id)
	check(id > 0 && r == 0 && log_equal(b, wlog, {}), "vblank: in vblank 4 waits like 5")
	check(th(b, wth, 3).wake_at == (2 * F - 22 * L + 7) / 8, "vblank: 4 in vblank is delayed to the next start")
	iop.iop_tick(F)
	check(log_equal(b, wlog, {2, 3, 1}), "vblank: waiters on one edge wake in priority order, 4 not among them")
	iop.iop_tick(2 * F - 22 * L)
	check(log_equal(b, wlog, {2, 3, 1, 4}), "vblank: the next start wakes the waiter by 4")
}

// vblank 8 and 9: a list per edge, lowest priority first, equal ones in the
// order added; Add refuses a duplicate and, full, is a row; Del one not
// there. A list runs once at its edge, before the threads, a handler that
// returns 0 or waits dropped; after a stall only the latest edge of each
// kind runs, in the order they fell. A handler's Add or Del is refused. It
// survives a snapshot; a failed load's undo puts back what it removed and
// drops what it added.
test_vblank_handlers :: proc() {
	fresh()
	iop.iop_irx = true
	defer iop.iop_irx = false
	F :: cpu.CYCLES_PER_FRAME
	L :: F / 262
	up8 :: proc(x: u64) -> u64 {return (x + 7) / 8 * 8}
	iop.ee_vblank_start, iop.ee_vblank_end = &vbl_start, &vbl_end
	defer iop.ee_vblank_start, iop.ee_vblank_end = nil, nil
	// "modv": thread T (priority 20) sleeps, then logs 9. Handlers h1 and h3
	// log 1 and 3 and return 1, h2 logs 2 and returns 0; hw wakes T and
	// logs 4; ha and hd log 5 and 6 after calling Add and Del, keeping what
	// they return; hb waits for the start, which a handler is refused, and
	// logs 7.
	a: Asm
	VFN :: [3]u32{4, 8, 9}
	vfn := VFN
	vb := imports(&a, "vblank", ..vfn[:])
	tb := imports(&a, "thbase", 4, 6, 24, 26)
	logp := log_words(&a, 24)
	ths := at(&a)
	put(&a, 0, 0, 0)
	out := ths + 4
	et := at(&a)
	prologue(&a)
	jal(&a, tb + 16)
	log_v(&a, logp, 9)
	li(&a, V0, 0)
	epilogue(&a)
	hv := [4]u32{}
	for v, i in ([3]u32{1, 2, 3}) {
		hv[i] = at(&a)
		prologue(&a)
		log_v(&a, logp, v)
		li(&a, V0, u32(v != 2))
		epilogue(&a)
	}
	h1, h2, h3 := hv[0], hv[1], hv[2]
	hw := at(&a)
	prologue(&a)
	lw_at(&a, A0, ths)
	jal(&a, tb + 24)
	log_v(&a, logp, 4)
	li(&a, V0, 1)
	epilogue(&a)
	ha := at(&a)
	prologue(&a)
	li(&a, A0, 0)
	li(&a, A1, 0)
	li(&a, A2, 0)
	li(&a, A3, 0)
	jal(&a, vb + 8)
	store_v0(&a, out)
	log_v(&a, logp, 5)
	li(&a, V0, 1)
	epilogue(&a)
	hd := at(&a)
	prologue(&a)
	li(&a, A0, 0)
	li(&a, A1, 0)
	jal(&a, vb + 16)
	store_v0(&a, out + 4)
	log_v(&a, logp, 6)
	li(&a, V0, 1)
	epilogue(&a)
	hb := at(&a)
	prologue(&a)
	jal(&a, vb)
	log_v(&a, logp, 7)
	li(&a, V0, 1)
	epilogue(&a)
	tp := thread_param(&a, et, 20)
	entry := at(&a)
	prologue(&a)
	call_addr(&a, tb, tp, ths)
	call_word(&a, tb + 8, ths)
	li(&a, V0, 0)
	epilogue(&a)

	vbl_start, vbl_end = F - 22 * L, F
	cpu.state.cycles, r3000.state.cycles = 0, 0
	id, r := iop.iop_load(build_mod("modv", &a, entry), "modv", nil)
	b := module_base(id)
	check(id > 0 && r == 0 && log_equal(b, logp, {}), "vblank handlers: modv loads, T sleeps")
	v := &iop.iop_vbl
	check(iop.vbl_next_ee() == max(u64), "vblank handlers: none, no wake")
	add :: proc(b, vb, end, prio, h: u32) -> u32 {
		vfn := VFN
		return lib_call(b + vb, vfn[:], 8, end, prio, h, 0)
	}
	del :: proc(b, vb, end, h: u32) -> u32 {
		vfn := VFN
		return lib_call(b + vb, vfn[:], 9, end, h)
	}
	check(add(b, vb, 1, 10, b + h1) == 0 && add(b, vb, 7, 5, b + h3) == 0 && add(b, vb, 1, 5, b + h2) == 0 && add(b, vb, 0, 0, b + hw) == 0, "vblank handlers: Add returns 0")
	order :: proc(v: ^iop.Iop_Vblank) -> (o: [iop.VBL_HANDLERS]u32) {
		for x, i in v.h[:v.n] {o[i] = x.handler}
		return
	}
	check(v.n == 4 && order(v) == {0 = b + h3, 1 = b + h2, 2 = b + h1, 3 = b + hw} && v.h[0].end == 1 && v.h[3].end == 0, "vblank handlers: lowest priority first, equal after, any nonzero edge the end")
	check(v.next == {F - 22 * L, F} && iop.vbl_next_ee() == up8(F - 22 * L), "vblank handlers: the next edges are the kernel's, the wake the start")
	check(add(b, vb, 1, 0, b + h1) == neg(-iop.KE_FOUND_HANDLER), "vblank handlers: Add of one already on the edge is KE_FOUND_HANDLER")
	check(add(b, vb, 0, 0, b + h1) == 0 && del(b, vb, 0, b + h1) == 0 && del(b, vb, 0, b + h1) == neg(-iop.KE_NOTFOUND_HANDLER) && v.n == 4, "vblank handlers: one handler on both edges; Del of one not there is KE_NOTFOUND_HANDLER")

	iop.iop_tick(up8(F - 22 * L))
	check(log_equal(b, logp, {4, 9}) && v.next[0] == 2 * F - 22 * L, "vblank handlers: at the start hw runs, the thread it wakes in that tick")
	iop.iop_tick(up8(F - 22 * L))
	check(log_equal(b, logp, {4, 9}), "vblank handlers: an edge runs once")
	core.snap_op, core.snap_target = .Save, &snap10
	core.snap_yield()
	if !snap10_loaded {
		iop.iop_tick(up8(F))
		check(log_equal(b, logp, {4, 9, 3, 2, 1}) && v.n == 3, "vblank handlers: at the end h3, h2, h1, h2 dropped on 0")
		snap10_loaded = true
		core.snap_op, core.snap_target = .Load, &snap10
		core.snap_yield()
	}
	check(log_equal(b, logp, {4, 9}) && v.n == 4 && v.next == {2 * F - 22 * L, F}, "vblank handlers: the load puts the handlers and their edges back")
	iop.iop_tick(up8(F))
	check(log_equal(b, logp, {4, 9, 3, 2, 1}) && v.n == 3 && v.next[1] == 2 * F, "vblank handlers: the restored end runs, dropping h2")
	iop.iop_tick(5 * F + 16)
	check(log_equal(b, logp, {4, 9, 3, 2, 1, 4, 3, 1}) && v.next == {6 * F - 22 * L, 6 * F}, "vblank handlers: after a stall the latest start, then the latest end, once each")
	iop.iop_tick(up8(8 * F - 22 * L))
	check(log_equal(b, logp, {4, 9, 3, 2, 1, 4, 3, 1, 3, 1, 4}) && v.next == {9 * F - 22 * L, 8 * F}, "vblank handlers: the end first when it fell first")

	rows := core.compat.calls[core.Compat_Key{.Iop_Vblank_Intr, b + hb, 0}].n
	check(del(b, vb, 0, b + hw) == 0 && add(b, vb, 0, 0, b + ha) == 0 && add(b, vb, 0, 1, b + hd) == 0 && add(b, vb, 0, 2, b + hb) == 0, "vblank handlers: ha, hd and hb added")
	iop.iop_tick(up8(9 * F - 22 * L))
	check(log_equal(b, logp, {4, 9, 3, 2, 1, 4, 3, 1, 3, 1, 4, 3, 1, 5, 6, 7}) && iop.iop_u32(b + out)^ == neg(-iop.KE_ILLEGAL_CONTEXT) && iop.iop_u32(b + out + 4)^ == neg(-iop.KE_ILLEGAL_CONTEXT), "vblank handlers: a handler's Add and Del are KE_ILLEGAL_CONTEXT")
	check(core.compat.calls[core.Compat_Key{.Iop_Vblank_Intr, b + hb, 0}].n == rows && v.n == 5 && order(v) == {0 = b + h3, 1 = b + h1, 2 = b + ha, 3 = b + hd, 4 = b + hb}, "vblank handlers: a handler whose wait is refused goes on, no row, kept")
	check(del(b, vb, 0, b + ha) == 0 && del(b, vb, 0, b + hd) == 0 && del(b, vb, 0, b + hb) == 0 && v.n == 2, "vblank handlers: ha, hd and hb removed")

	full := b + 0x10000
	for i in 0 ..< u32(iop.VBL_HANDLERS - 2) {check(add(b, vb, 0, 0, full + 4 * i) == 0, "vblank handlers: the table fills")}
	rows = core.compat.calls[core.Compat_Key{.Iop_Vblank_Intr, full + 0x100, 1}].n
	check(add(b, vb, 0, 0, full + 0x100) == neg(-iop.KE_NO_MEMORY) && v.n == iop.VBL_HANDLERS, "vblank handlers: Add to a full table is KE_NO_MEMORY")
	check(core.compat.calls[core.Compat_Key{.Iop_Vblank_Intr, full + 0x100, 1}].n == rows + 1, "vblank handlers: and a row")
	for i in 0 ..< u32(iop.VBL_HANDLERS - 2) {check(del(b, vb, 0, full + 4 * i) == 0, "vblank handlers: the table empties")}

	// "modu": its start removes h1, adds its own hu, then fails.
	u: Asm
	uvb := imports(&u, "vblank", 8, 9)
	usm := imports(&u, "sysmem", 99)
	hu := at(&u)
	put(&u, JR_RA, 0x24020001) // jr ra; li v0, 1
	entry = at(&u)
	prologue(&u)
	li(&u, A0, 1)
	put(&u, 0x3c050000 | (b + h1) >> 16, 0x34a50000 | (b + h1) & 0xffff) // lui a1, hi; ori a1, a1, lo
	jal(&u, uvb + 8)
	li(&u, A0, 1)
	li(&u, A1, 0)
	la(&u, A2, hu)
	li(&u, A3, 0)
	jal(&u, uvb)
	jal(&u, usm)
	li(&u, V0, 0)
	epilogue(&u)
	before := v^
	idu, _ := iop.iop_load(build_mod("modu", &u, entry), "modu", nil)
	check(idu <= 0 && v^ == before, "vblank handlers: a failed load's removal comes back, its own handler is dropped")

	// A module whose start deletes handler `dh` from edge `de`, adds `ah`
	// to edge `ae` (each skipped when 0), then fails.
	fails :: proc(name: string, de, dh, ae, ah: u32) -> i32 {
		u: Asm
		uvb := imports(&u, "vblank", 8, 9)
		usm := imports(&u, "sysmem", 99)
		entry := at(&u)
		prologue(&u)
		if dh != 0 {
			li(&u, A0, de)
			put(&u, 0x3c050000 | dh >> 16, 0x34a50000 | dh & 0xffff) // lui a1, hi; ori a1, a1, lo
			jal(&u, uvb + 8)
		}
		if ah != 0 {
			li(&u, A0, ae)
			li(&u, A1, 0)
			put(&u, 0x3c060000 | ah >> 16, 0x34c60000 | ah & 0xffff) // lui a2, hi; ori a2, a2, lo
			li(&u, A3, 0)
			jal(&u, uvb)
		}
		jal(&u, usm)
		li(&u, V0, 0)
		epilogue(&u)
		id, _ := iop.iop_load(build_mod(name, &u, entry), name, nil)
		return id
	}
	check(del(b, vb, 1, b + h1) == 0 && v.n == 1 && v.next[1] == 9 * F, "vblank handlers: h3 alone on the end, due at the next tick")
	before = v^
	check(fails("modd", 1, b + h3, 0, 0) <= 0 && v^ == before, "vblank handlers: a failed load that deleted an edge's only handler puts it back, its next edge unchanged")
	iop.iop_tick(up8(9 * F))
	iop.iop_tick(up8(9 * F))
	check(log_equal(b, logp, {4, 9, 3, 2, 1, 4, 3, 1, 3, 1, 4, 3, 1, 5, 6, 7, 3}) && v.next[1] == 10 * F, "vblank handlers: and it runs at that edge once")
	check(fails("moda", 0, 0, 0, b + h2) <= 0 && v.n == 2 && v.h[1] == {0, 0, b + h2, 0} && v.next[0] == 10 * F - 22 * L, "vblank handlers: a failed load's handler outside its memory stays, its new list from the kernel's next edge")
	iop.iop_tick(up8(10 * F - 22 * L))
	check(log_equal(b, logp, {4, 9, 3, 2, 1, 4, 3, 1, 3, 1, 4, 3, 1, 5, 6, 7, 3, 2}) && v.n == 1, "vblank handlers: and runs at that edge")
	for i in 0 ..< u32(iop.VBL_HANDLERS - 1) {check(add(b, vb, 0, 0, full + 4 * i) == 0, "vblank handlers: the table fills again")}
	before = v^
	rows = core.compat.calls[core.Compat_Key{.Iop_Vblank_Intr, b + h1, 1}].n
	check(fails("modf", 0, full, 0, b + h1) <= 0 && v^ == before, "vblank handlers: with no entry left, the deleted one comes back")
	check(core.compat.calls[core.Compat_Key{.Iop_Vblank_Intr, b + h1, 1}].n == rows + 1, "vblank handlers: the one added is dropped with Add's row")
}

// cdvdfsv's power-off server with PS_IRX=1: a bind gets its descriptor at
// once, no row; fn 1 stays open, no RPC_END and no row; any other fno is
// refused with a row and ends.
test_cdvd_poff :: proc() {
	POFF_SID :: 0x80000596
	drop_replies()
	defer drop_replies()
	irx := iop.iop_irx
	defer iop.iop_irx = irx
	iop.iop_irx = true
	send_pkt(iop.SIF_CMD_RPC_BIND, 1, 0, 0, 0, POFF_SID)
	sd := reply_word(0, 9)
	check(len(iop.sif.replies) == 1 && sd != 0 && iop.iop_u32(sd)^ == POFF_SID && core.compat.calls[{.Sif_Bind, POFF_SID, 0}].n == 0, "poff: a bind gets its descriptor, no row")
	drop_replies()
	send_pkt(iop.SIF_CMD_RPC_CALL, 2, 0, 0, 0, 1, 0, 0, 0, 0, sd)
	check(len(iop.sif.replies) == 0 && core.compat.calls[{.Sif_Rpc, POFF_SID, 1}].n == 0, "poff: fn 1 stays open, no RPC_END, no row")
	send_pkt(iop.SIF_CMD_RPC_CALL, 3, 0, 0, 0, 2, 0, 0, 0, 0, sd)
	check(call_ends(sd, 3) && core.compat.calls[{.Sif_Rpc, POFF_SID, 2}].n == 1, "poff: fn 2 is refused with a row and ends")
}

test_dbcman :: proc() {
	fresh()
	iop.pad_init()
	defer iop.pad_init()
	FLAGS :: 0x00100000
	PAD_A :: 0x00100100
	PAD_B :: 0x00100180
	CARD_A :: 0x00100200
	buf: [0x2090]u8
	w := ([^]u32)(&buf)
	r := ([^]i32)(&buf)
	call :: proc(buf: []u8, fno: u32, words: ..u32) {
		for &b in buf {b = 0}
		w := ([^]u32)(raw_data(buf))
		for x, i in words {w[i] = x}
		iop.sif.servers[iop.DBC_SID](0x80000000 | fno, buf, 0x90)
	}
	create :: proc(buf: []u8, type, port, a, b: u32) -> i32 {
		for &x in buf {x = 0}
		w := ([^]u32)(raw_data(buf))
		w[0], w[1], w[2], w[10], w[11] = 3, type, port, a, b
		copy(buf[0x14:], "MC2S")
		iop.sif.servers[iop.DBC_SID](0x80001301, buf, 0x90)
		return ([^]i32)(raw_data(buf))[9]
	}
	// A pad command on socket `s`: cmd, the size word, then param words.
	pad_cmd :: proc(buf: []u8, fno, s, cmd: u32, param: ..u32) -> i32 {
		for &b in buf {b = 0}
		w := ([^]u32)(raw_data(buf))
		w[0], w[1] = s, cmd
		for x, i in param {w[3 + i] = x}
		iop.sif.servers[iop.DBC_SID if fno == 0 else fno](0x80001319 if fno == 0 else 0, buf, 0x90)
		return ([^]i32)(raw_data(buf))[0x8c / 4]
	}
	flags := ([^]u32)(raw_data(mem.ram_slice(FLAGS, 64)))
	for i in 0 ..< 16 {flags[i] = 0xee}

	call(buf[:], 0x1363)
	check(w[0] == 0x310, "dbcman 0x1363: version 0x310")
	call(buf[:], 0x1304, 0x310, FLAGS)
	check(w[0] == 1 && flags[0] == 0 && flags[15] == 0, "dbcman 0x1304: 1, the flags written at once, none bound")

	// The game's sockets: pads on ports 0 and 1, cards on 2 and 3.
	check(create(buf[:], 1, 0, PAD_A, PAD_B) == 0, "dbcman 0x1301: pad port 0, socket 0")
	check(flags[0] == 1 && flags[1] == 0, "dbcman 0x1301: the flags written, socket 0 bound")
	check(create(buf[:], 1, 1, 0, 0) == 1, "dbcman 0x1301: pad port 1, socket 1")
	check(create(buf[:], 2, 2, CARD_A, CARD_A + 0x80) == 2 && create(buf[:], 2, 3, 0, 0) == 3, "dbcman 0x1301: card ports, sockets 2 and 3")
	check(flags[0] == 1 && flags[1] == 0 && flags[2] == 0 && flags[3] == 0 && flags[4] == 0, "dbcman: only the port 0 pad bound; no card")
	for _ in 4 ..< 16 {create(buf[:], 2, 9, 0, 0)}
	check(create(buf[:], 1, 0, 0, 0) == -0x15, "dbcman 0x1301: a full table, -0x15")
	for i in u32(4) ..< 16 {call(buf[:], 0x1302, i)}

	call(buf[:], 0x1303, 0)
	check(r[1] == 0, "dbcman 0x1303: socket 0 on driver 0")
	call(buf[:], 0x1303, 2)
	check(r[1] == -0xc, "dbcman 0x1303: a card socket unbound, -0xc")
	call(buf[:], 0x1303, 9)
	check(r[1] == -0x16, "dbcman 0x1303: a free socket, -0x16")
	call(buf[:], 0x1317)
	check(w[1] == 0, "dbcman 0x1317: 0")
	call(buf[:], 0x131d, 0, 0, 2, 0, 0, 0)
	check(r[1] == 0, "dbcman 0x131d: port 0's socket")
	call(buf[:], 0x131d, 0, 0, 2, 0, 2, 0)
	check(r[1] == -0xc, "dbcman 0x131d: no card driver connected, -0xc")

	// Pad commands, on the control server's 0x1319 and 0x131a.
	check(pad_cmd(buf[:], 0, 0, 0x0101800c) == 1 && w[2] == 1 && buf[0xc] == 1, "dbcman pad 0x0101800c: size 1, stable")
	buf[0] = 0
	check(pad_cmd(buf[:], 0, 0, 0x01020002) == 1 && w[2] == 4 && slice.equal(buf[0xc:][:4], []u8{0xff, 0xff, 0x0f, 0}), "dbcman pad 0x01020002: the 4 bytes after the poll bytes")
	check(pad_cmd(buf[:], 0, 0, 0x01010002) == 1 && w[2] == 4 && w[3] == 0x73, "dbcman pad 0x01010002: the pad's id")
	check(pad_cmd(buf[:], 0, 0, 0x01030002) == 1 && w[2] == 1 && buf[0xc] == 3, "dbcman pad 0x01030002: motors")
	check(pad_cmd(buf[:], 0, 0, 0x0103400b, 1, 2, 0x00030180) == 1 && iop.pads[0].small == 0 && iop.pads[0].large == 0xc0, "dbcman pad 0x0103400b: both motors")
	check(pad_cmd(buf[:], 0, 0, 0x0103400b, 1, 0, 0x01) == 1 && iop.pads[0].small == 1 && iop.pads[0].large == 0xc0, "dbcman pad 0x0103400b: the small motor")
	check(pad_cmd(buf[:], 0, 0, 0x0103400b, 1, 1, 0x0240) == 1 && iop.pads[0].large == 0x40, "dbcman pad 0x0103400b: the large motor")
	check(pad_cmd(buf[:], 0, 0, 0x0103400b, 1, 1, 0x0740) == -1, "dbcman pad 0x0103400b: a bad selector, -1")
	check(pad_cmd(buf[:], 0, 0, 0x0103400b, 1, 0x10000) == -1, "dbcman pad 0x0103400b: an offset past the buffer, -1")
	check(pad_cmd(buf[:], 0, 0, 0x0201800c) == -1, "dbcman pad: top byte not 1, -1")
	check(pad_cmd(buf[:], 0, 0, 0x0104000c) == -2, "dbcman pad: a bad group, -2")
	key := core.Compat_Key{.Sif_Rpc, iop.DBC_SID, 0x01010003}
	clear(&core.compat.calls)
	check(pad_cmd(buf[:], 0, 0, 0x01010003) == -3 && core.compat.calls[key].n == 1, "dbcman pad: an unknown sub command, a row, -3")
	check(pad_cmd(buf[:], 0, 1, 0x0101800c) == -0x17, "dbcman pad: port 1 unbound, -0x17")
	check(pad_cmd(buf[:], 0, 2, 0x0101800c) == -0x17, "dbcman: the card socket unbound, -0x17")
	check(pad_cmd(buf[:], 0, 9, 0x0101800c) == -0x16, "dbcman: a free socket, -0x16")
	for &b in buf {b = 0}
	w[0], w[1] = 0, 0x0101800c
	iop.sif.servers[iop.DBC_SID](0x8000131a, buf[:], 0x90)
	check(r[0x8c / 4] == 1 && buf[0xc] == 1, "dbcman 0x131a: the same pad command")

	// The fast servers and the large one; larger requests are not served.
	check(pad_cmd(buf[:], iop.DBC_SID_FAST0, 0, 0x0101800c) == 1 && pad_cmd(buf[:], iop.DBC_SID_FAST1, 0, 0x0101800c) == 1, "dbcman 0x8000131e/f: a driver call")
	for &b in buf {b = 0}
	w[0], w[1] = 0, 0x0101800c
	iop.sif.servers[iop.DBC_SID_FAST0](0, buf[:], 0x94)
	check(w[0x8c / 4] == 0 && buf[0xc] == 0, "dbcman 0x8000131e: over 0x90 bytes, not served")
	iop.sif.servers[iop.DBC_SID_BIG](0, buf[:], 0x2090)
	check(r[0x208c / 4] == 1 && buf[0xc] == 1, "dbcman 0x8000131c: a driver call")
	for &b in buf {b = 0}
	w[0], w[1] = 0, 0x0101800c
	iop.sif.servers[iop.DBC_SID_BIG](0, buf[:], 0x2094)
	check(w[0x208c / 4] == 0, "dbcman 0x8000131c: over 0x2090 bytes, not served")

	// Pad blocks: A, then B, with the host input; nothing at the card's A.
	iop.pads[0].buttons = {.Cross}
	iop.pads[0].axes = {1, 2, 3, 4}
	a, b := mem.ram_slice(PAD_A, 0x80), mem.ram_slice(PAD_B, 0x80)
	for &x in a {x = 0xee}
	for &x in b {x = 0xee}
	iop.dbcman_vblank()
	poll := [6]u8{0xff, 0xbf, 1, 2, 3, 4}
	check(slice.equal(a[:4], []u8{1, 10, 6, 4}) && endian.unchecked_get_u32le(a[4:]) == 1 && slice.equal(a[0x1c:][:10], []u8{0xff, 0xbf, 1, 2, 3, 4, 0xff, 0xff, 0x0f, 0}) && a[0x26] == 0 && endian.unchecked_get_u32le(a[0x7c:]) == 0 && b[0] == 0xee, "dbcman: frame 0's block at A")
	iop.dbcman_vblank()
	check(slice.equal(b[0x1c:][:6], poll[:]) && endian.unchecked_get_u32le(b[0x7c:]) == 1, "dbcman: frame 1's block at B")
	check(mem.ram_slice(CARD_A, 1)[0] == 0, "dbcman: no card block")

	// ds2u: DualShock 2 mode, the pressures after the 6 bytes, its own 4
	// bytes; the counter starts over with the driver.
	iop.dbcman_module("host0:modules/ds2u_x.irx")
	check(pad_cmd(buf[:], 0, 0, 0x01010002) == 1 && w[3] == 0x73, "dbcman: another module's name, still ds1o_d")
	iop.dbcman_module(`cdrom0:\MODULES\DS2U.IRX;1`)
	check(pad_cmd(buf[:], 0, 0, 0x01010002) == 1 && w[3] == 0x79, "dbcman ds2u 0x01010002: id 0x79")
	check(pad_cmd(buf[:], 0, 0, 0x01020002) == 1 && slice.equal(buf[0xc:][:4], []u8{0xff, 0xff, 0xff, 0xff}), "dbcman ds2u 0x01020002: its 4 bytes")
	iop.dbcman_vblank()
	press := [12]u8{6 = 0xff}
	check(slice.equal(a[:4], []u8{1, 22, 18, 4}) && endian.unchecked_get_u32le(a[4:]) == 1 && slice.equal(a[0x1c:][:6], poll[:]) && slice.equal(a[0x22:][:12], press[:]) && slice.equal(a[0x2e:][:4], []u8{0xff, 0xff, 0xff, 0xff}) && a[0x32] == 0 && endian.unchecked_get_u32le(a[0x7c:]) == 0, "dbcman ds2u: frame 0's block at A, 18 poll bytes")
	iop.dbcman_module("ds1o_d")
	check(pad_cmd(buf[:], 0, 0, 0x01010002) == 1 && w[3] == 0x73, "dbcman: the module name ds1o_d")
	// ds2u_d loaded on the IOP, as a loader module loads it: not run (id 2),
	// and the pad served as ds2u.
	fresh()
	_, _, pw := run_pldm(mod_inner("ds2u_d", false, 0))
	check(iop.iop_u32(pw)^ == 2 && pad_cmd(buf[:], 0, 0, 0x01010002) == 1 && w[3] == 0x79, "dbcman: ds2u_d from LoadModuleBuffer, not run, served as ds2u")
	iop.dbcman_module("ds1o_d")

	// Delete unbinds and writes the flags; the socket is free again.
	call(buf[:], 0x1302, 0)
	check(w[1] == 1 && flags[0] == 0, "dbcman 0x1302: 1, flag 0")
	call(buf[:], 0x1302, 0)
	check(r[1] == -0x16, "dbcman 0x1302: a free socket, -0x16")
	check(create(buf[:], 1, 0, PAD_A, PAD_B) == 0 && flags[0] == 1, "dbcman: socket 0 again, bound")

	clear(&core.compat.calls)
	call(buf[:], 0x1315, 0)
	check(core.compat.calls[{.Sif_Rpc, iop.DBC_SID, 0x80001315}].n == 1, "dbcman 0x1315: a row")

	// The server set, by the Dbc_Manager module version of the image loaded:
	// 0x301 serves the 131b set; a name alone changes nothing. Each image
	// exports dbcman 1.02, as every retail one does.
	dbc_image :: proc(version: u16) -> []u8 {
		f := build_file("Dbc_Manager", {EXPORT, 0, 0x0102, 0x6d636264, 0x00006e61, 0}, {}, 0) // "dbcman"
		endian.put_u16(f[0x74 + 24:], .Little, version)
		return f
	}
	iop.dbcman_module("dbc.irx", dbc_image(0x301))
	call(buf[:], 0x1363)
	check(w[0] == 0x310, "dbcman 131b 0x1363: version 0x310")
	for &b in buf {b = 0}
	w[0], w[1] = 0, 0x0101800c
	iop.sif.servers[iop.DBC_SID](0x8000131a, buf[:], 0x280)
	check(r[0x20c / 4] == 1 && w[2] == 1 && buf[0xc] == 1 && w[0x8c / 4] == 0, "dbcman 131b 0x131a: the result at +0x20c, the size at +8, the data at +0xc")
	clear(&core.compat.calls)
	for &b in buf {b = 0xee}
	iop.sif.servers[iop.DBC_SID](0x80001319, buf[:], 0x90)
	iop.sif.servers[iop.DBC_SID](0x80001319, buf[:], 0x90)
	check(core.compat.calls[{.Sif_Rpc, iop.DBC_SID, 0x80001319}].n == 2 && w[0x8c / 4] == 0xeeeeeeee && w[1] == 0xeeeeeeee, "dbcman 131b 0x1319: not served, a row, the buffer left")
	check(pad_cmd(buf[:], iop.DBC_SID_MID, 0, 0x0101800c) == 0 && r[0x108c / 4] == 1 && buf[0xc] == 1, "dbcman 131b 0x8000131b: a driver call, the result at +0x108c")
	for &b in buf {b = 0}
	w[0], w[1] = 0, 0x0101800c
	check(iop.sif.servers[iop.DBC_SID_MID](0, buf[:], 0x1094) && w[0x108c / 4] == 0, "dbcman 131b 0x8000131b: over 0x1090 bytes, not served")
	check(!iop.sif.servers[iop.DBC_SID_FAST0](0, buf[:], 0x90), "dbcman 131b: no fast server")
	iop.sif.servers[iop.DBC_SID_BIG](0, buf[:], 0x2090)
	check(r[0x208c / 4] == 1, "dbcman 131b 0x8000131c: a driver call")
	iop.dbcman_module("ds2o_d")
	check(pad_cmd(buf[:], iop.DBC_SID_MID, 0, 0x01010002) == 0 && r[0x108c / 4] == 1 && w[3] == 0x73, "dbcman 131b: no image, still 131b; ds2o_d served as ds1o_d")
	iop.dbcman_module("cdrom0:\\IOP\\DS2O.IRX;1")
	check(pad_cmd(buf[:], iop.DBC_SID_MID, 0, 0x01010002) == 0 && r[0x108c / 4] == 1 && w[3] == 0x79, "dbcman 131b: ds2o, after ds2o_d, served as ds2u")
	iop.dbcman_module("ds1o_d")
	mid_off :: proc(buf: []u8) -> bool {return !iop.sif.servers[iop.DBC_SID_MID](0, buf, 0x90) && pad_cmd(buf, 0, 0, 0x0101800c) == 1}
	iop.dbcman_module("dbc.irx", dbc_image(0x310))
	check(mid_off(buf[:]), "dbcman: a 0x310 image, the fast set")
	iop.dbcman_module(`cdrom0:\MODULES\DBCMAN.IRX;1`, dbc_image(0x301))
	check(!mid_off(buf[:]), "dbcman: a disc path load's image picks the 131b set")
	iop.dbcman_module("rom0:DBCMAN")
	check(mid_off(buf[:]), "dbcman: a dbcman load with no image, the fast set")
	iop.dbcman_module("dbc.irx", dbc_image(0x301))
	iop.dbcman_module("dbc.irx", dbc_image(0x320))
	check(mid_off(buf[:]), "dbcman: an unknown module version, the fast set")
	iop.dbcman_module("dbc.irx", dbc_image(0x301))
	iop.dbcman_module("rom0:SIO2MAN")
	check(!mid_off(buf[:]), "dbcman: another module's load keeps the set")

	// Through the loadfile server, PS_IRX=0: a cdrom dbcman's file is read
	// for its version, leaving the drive as it was; a rom0 or host one has no
	// image.
	load :: proc(buf: []u8, path: string) {
		for &b in buf[:0x200] {b = 0}
		copy(buf[8:][:252], path)
		iop.sif.servers[0x80000006](0, buf, 0x200)
	}
	if dir, err := os.make_directory_temp("", "ps_iop_dbc_test_*", context.allocator); err != nil {
		check(false, "dbcman: no temp directory")
	} else {
		defer os.remove_all(dir)
		saved := iop.disc_dir
		defer iop.disc_dir = saved
		iop.disc_dir = dir
		iop.iop_irx = false
		defer iop.iop_irx = true
		_ = os.write_entire_file(fmt.tprintf("%s/DBCMAN.IRX", dir), dbc_image(0x301))
		iop.dbcman_module("dbc.irx", dbc_image(0x310))
		iop.iop_cd.stopped = true
		load(buf[:], `cdrom0:\DBCMAN.IRX;1`)
		check(!mid_off(buf[:]), "dbcman: a cdrom load's file picks the 131b set")
		check(iop.iop_cd.stopped, "dbcman: a cdrom load leaves the drive stopped")
		load(buf[:], "rom0:DBCMAN")
		check(mid_off(buf[:]), "dbcman: a rom0 load through the server, the fast set")
		iop.dbcman_module("dbc.irx", dbc_image(0x301))
		load(buf[:], "host0:DBCMAN.IRX")
		check(mid_off(buf[:]), "dbcman: a host load takes no disc image, the fast set")
		iop.iop_cd.stopped = false
	}

	// LoadModuleBuffer: the image the EE copied over picks the set.
	iop.dbcman_module("dbc.irx", dbc_image(0x310))
	check(load_buffer(dbc_image(0x301)) == {2, 0} && !mid_off(buf[:]), "dbcman: a buffer load's image picks the 131b set")
	iop.dbcman_init()
	create(buf[:], 1, 0, PAD_A, PAD_B)
	check(mid_off(buf[:]), "dbcman: init serves the fast set again")
	iop.dbcman_module("dbc.irx", dbc_image(0x310))

	check(iop.iop_sony("dbcman") && iop.iop_sony("sio2d") && iop.iop_sony("ds1o_d") && iop.iop_sony("ds2o_d") && iop.iop_sony("ds2u_d") && iop.iop_sony("mc2_d") && iop.iop_sony("ds2o") && iop.iop_sony("mc2_s1"), "dbcman: the device modules are Sony ones")
}

// The 900 server set: a Dbc_Manager image of module version 0x202 serves
// dbcman on 0x80000900, the sid mtapman has in every other set, and driver
// calls on 0x8000091b.
test_dbcman_900 :: proc() {
	fresh()
	iop.pad_init()
	defer iop.pad_init()
	FLAGS :: 0x00100000
	PAD_A :: 0x00100100
	PAD_B :: 0x00100180
	buf: [0x400]u8
	w := ([^]u32)(&buf)
	r := ([^]i32)(&buf)
	call :: proc(buf: []u8, sid, fno: u32, words: ..u32) -> bool {
		for &b in buf {b = 0}
		w := ([^]u32)(raw_data(buf))
		for x, i in words {w[i] = x}
		return iop.sif.servers[sid](fno, buf, 0x400)
	}
	create :: proc(buf: []u8, type, port, a, b: u32) -> i32 {
		for &x in buf {x = 0}
		w := ([^]u32)(raw_data(buf))
		w[0], w[1], w[2], w[10], w[11] = 3, type, port, a, b
		copy(buf[0x14:], "MC2S")
		iop.sif.servers[iop.DBC_SID_900](0x80000901, buf, 0x400)
		return ([^]i32)(raw_data(buf))[9]
	}
	dbc_image :: proc(version: u16) -> []u8 {
		f := build_file("Dbc_Manager", {EXPORT, 0, 0x0101, 0x6d636264, 0x00006e61, 0}, {}, 0) // "dbcman"
		endian.put_u16(f[0x74 + 24:], .Little, version)
		return f
	}
	S :: iop.DBC_SID_900
	C :: iop.DBC_SID_900_CALL

	// No dbcman image yet, then the two 13xx ones: 0x80000900 is mtapman.
	mtap :: proc(buf: []u8) -> bool {
		w := ([^]u32)(raw_data(buf))
		ok := call(buf, S, 5) && w[0] == 0x310
		ok &&= call(buf, S, 1, 2) && w[1] == 1 && call(buf, S, 2, 2) && w[1] == 1
		return ok && !call(buf, C, C, 0, 0x0101800c)
	}
	check(mtap(buf[:]), "dbcman 900: no image, 0x80000900 is mtapman, version 0x310, a port opens; no 0x8000091b")
	iop.dbcman_module("dbc.irx", dbc_image(0x301))
	check(mtap(buf[:]) && call(buf[:], iop.DBC_SID, 0x80001363) && w[0] == 0x310 && iop.sif.servers[iop.DBC_SID_MID](0, buf[:], 0x90), "dbcman 900: a 0x301 image, the 131b set as before, mtapman on 0x80000900")
	iop.dbcman_module("dbc.irx", dbc_image(0x310))
	check(mtap(buf[:]) && call(buf[:], iop.DBC_SID, 0x80001363) && w[0] == 0x310 && iop.sif.servers[iop.DBC_SID_FAST0](0, buf[:], 0x90), "dbcman 900: a 0x310 image, the fast set as before, mtapman on 0x80000900")

	// A 0x202 image: the control calls, numbered from 0x80000901.
	iop.dbcman_module("dbc.irx", dbc_image(0x202))
	check(call(buf[:], S, 0x80000963) && w[0] == 0x202, "dbcman 900 0x963: version 0x202")
	flags := ([^]u32)(raw_data(mem.ram_slice(FLAGS, 64)))
	for i in 0 ..< 16 {flags[i] = 0xee}
	call(buf[:], S, 0x80000904, 0x202, FLAGS)
	check(w[0] == 1 && flags[0] == 0 && flags[15] == 0, "dbcman 900 0x904: 1, the 16 flags written at once")
	check(create(buf[:], 1, 0, PAD_A, PAD_B) == 0 && flags[0] == 1, "dbcman 900 0x901: socket 0 at +0x24, its flag set")
	check(create(buf[:], 2, 2, 0, 0) == 1 && flags[1] == 0, "dbcman 900 0x901: a card socket, unbound")
	call(buf[:], S, 0x80000903, 0)
	check(r[1] == 0, "dbcman 900 0x903: socket 0 on driver 0")
	call(buf[:], S, 0x80000903, 1)
	check(r[1] == -0xc, "dbcman 900 0x903: the card socket unbound, -0xc")
	call(buf[:], S, 0x80000917)
	check(w[1] == 0, "dbcman 900 0x917: 0")
	call(buf[:], S, 0x8000091a, 0, 0x0101800c)
	check(r[0x8c / 4] == 1 && w[2] == 1 && buf[0xc] == 1 && w[0x20c / 4] == 0, "dbcman 900 0x91a: the result at +0x8c")
	check(call(buf[:], C, C, 0, 0x0101800c) && r[0x8c / 4] == 1 && buf[0xc] == 1 && w[0x3fc / 4] == 0, "dbcman 900 0x8000091b: a driver call of 0x400 bytes, the result at +0x8c")
	for &b in buf {b = 0}
	w[0], w[1] = 0, 0x0101800c
	check(iop.sif.servers[C](C, buf[:], 0x404) && w[0x8c / 4] == 0, "dbcman 900 0x8000091b: over 0x400 bytes, not served")
	check(!iop.sif.servers[iop.DBC_SID_MID](0, buf[:], 0x90) && !iop.sif.servers[iop.DBC_SID_BIG](0, buf[:], 0x90) && !iop.sif.servers[iop.DBC_SID_FAST0](0, buf[:], 0x90), "dbcman 900: no 13xx driver-call server")

	// A call the set has not: a row each time, the buffer left as sent.
	// mtapman's fnos are such calls now.
	clear(&core.compat.calls)
	for fno in ([2]u32{0x80000915, 5}) {
		for &b in buf {b = 0xee}
		iop.sif.servers[S](fno, buf[:], 0x400)
		iop.sif.servers[S](fno, buf[:], 0x400)
		check(core.compat.calls[{.Sif_Rpc, S, fno}].n == 2 && w[0] == 0xeeeeeeee && w[1] == 0xeeeeeeee, "dbcman 900: a call not in the set, a row, the buffer left")
	}

	// ds2u under the set: its mode bytes, and the pad block at vblank.
	iop.dbcman_module(`cdrom0:\MODULES\DS2U.IRX;1`)
	check(call(buf[:], C, C, 0, 0x01010002) && r[0x8c / 4] == 1 && w[3] == 0x79, "dbcman 900 ds2u 0x01010002: id 0x79")
	check(call(buf[:], C, C, 0, 0x01020002) && r[0x8c / 4] == 1 && slice.equal(buf[0xc:][:4], []u8{0xff, 0xff, 0xff, 0xff}), "dbcman 900 ds2u 0x01020002: its 4 bytes")
	iop.pads[0].buttons = {.Cross}
	iop.pads[0].axes = {1, 2, 3, 4}
	a := mem.ram_slice(PAD_A, 0x80)
	for &x in a {x = 0xee}
	iop.dbcman_vblank()
	poll := [18]u8{0 = 0xff, 1 = 0xbf, 2 = 1, 3 = 2, 4 = 3, 5 = 4, 12 = 0xff}
	check(slice.equal(a[:4], []u8{1, 22, 18, 4}) && slice.equal(a[0x1c:][:18], poll[:]) && slice.equal(a[0x2e:][:4], []u8{0xff, 0xff, 0xff, 0xff}), "dbcman 900 ds2u: the block at A, 18 poll bytes at +0x1c, then ff ff ff ff")
	call(buf[:], S, 0x80000902, 0)
	check(w[1] == 1 && flags[0] == 0, "dbcman 900 0x902: 1, flag 0")

	// Init (an IOP reset) gives 0x80000900 back to mtapman; a 13xx image
	// after the 0x202 one does too.
	iop.dbcman_init()
	check(mtap(buf[:]), "dbcman 900: init, mtapman again")
	iop.dbcman_module("dbc.irx", dbc_image(0x202))
	check(load_buffer(dbc_image(0x310)) == {2, 0} && mtap(buf[:]) && call(buf[:], iop.DBC_SID, 0x80001363) && w[0] == 0x310, "dbcman 900: a 0x310 image after, the fast set and mtapman")
	check(load_buffer(dbc_image(0x202)) == {2, 0} && call(buf[:], S, 0x80000963) && w[0] == 0x202, "dbcman 900: a buffer load's 0x202 image picks the set")
	iop.dbcman_init()
}

test_card_dirty :: proc() {
	RB :: core.RB_HOOK_ID
	d: iop.Card_Dirty(u32)
	iop.card_dirty_init(&d)
	iop.card_dirty_note(&d, 7)
	iop.card_dirty_note(&d, 3)
	for _ in 0 ..< core.RB_FRAMES {iop.card_dirty_committed(&d, RB)}
	check(len(d.at) == 2, "card dirty: a key stays RB_FRAMES commits")
	keys := iop.card_dirty_rewound(&d, RB)
	check(len(keys) == 2 && keys[0] == 3 && keys[1] == 7, "card dirty: a rewind returns the keys sorted")
	check(d.at[3] == d.commits && d.at[7] == d.commits, "card dirty: a rewind restamps the keys")
	for _ in 0 ..< core.RB_FRAMES {iop.card_dirty_committed(&d, RB)}
	iop.card_dirty_note(&d, 7)
	iop.card_dirty_committed(&d, RB)
	check(len(d.at) == 1 && 7 in d.at, "card dirty: a key goes RB_FRAMES + 1 commits after its last change")
	iop.card_dirty_committed(&d, 0)
	n := d.commits
	core.host_writes_off = true
	iop.card_dirty_committed(&d, RB)
	check(d.commits == n && iop.card_dirty_rewound(&d, RB) == nil && len(d.at) == 1, "card dirty: host writes off, no commit, no rewind keys")
	core.host_writes_off = false
	check(d.commits == n, "card dirty: a save-state snapshot is not a commit")
	check(iop.card_dirty_rewound(&d, 0) == nil && len(d.at) == 0, "card dirty: a save-state load forgets every key")

	s: iop.Card_Dirty(string)
	iop.card_dirty_init(&s)
	buf := [4]u8{'a', '/', 'b', 0}
	iop.card_dirty_note(&s, string(buf[:3]))
	buf[0] = 'z'
	iop.card_dirty_note(&s, "c")
	keys2 := iop.card_dirty_rewound(&s, RB)
	check(len(keys2) == 2 && keys2[0] == "a/b" && keys2[1] == "c", "card dirty: a string key is the store's own copy")
	iop.card_dirty_rewound(&s, 0)
	check(len(s.at) == 0, "card dirty: a save-state load frees the string keys")
}

mc2_snap: core.Snapshot
mc2_loaded, mc2_rb_loaded, mc2_rb2_loaded, mc2_side_loaded: bool // not emulated state

Mc2_P :: struct {
	start, count, size, ppb, total, bk1, bk2, src, dst, ecc: i32,
}

// mc2_d's parameters for `count` pages from `start` on the 8 MiB card, ECC on.
mc2_pages :: proc(start, count: i32, bk1: i32 = 0, bk2: i32 = 0) -> Mc2_P {
	return {start = start, count = count, size = 512, ppb = 16, total = 16384, bk1 = bk1, bk2 = bk2, ecc = 1}
}

// A card command on socket `s` through the large server: the result. With
// `flush`, the card's pending blocks then go to the image, as at the next
// vblank.
mc2_cmd :: proc(buf: []u8, s, cmd: u32, p: Mc2_P = {}, data: []u8 = nil, flush := true) -> i32 {
	defer if flush {iop.mcraw_flush_all()}
	for &b in buf {b = 0}
	w := ([^]u32)(raw_data(buf))
	w[0], w[1] = s, cmd
	pp := p
	copy(buf[0xc:], ([^]u8)(&pp)[:size_of(pp)])
	copy(buf[0x34:], data)
	iop.sif.servers[iop.DBC_SID_BIG](0, buf, 0x2090)
	return ([^]i32)(raw_data(buf))[0x208c / 4]
}

mc2_socket :: proc(buf: []u8, port, a, b: u32) -> i32 {
	for &x in buf {x = 0}
	w := ([^]u32)(raw_data(buf))
	w[0], w[1], w[2], w[10], w[11] = 3, 2, port, a, b
	copy(buf[0x14:], "MC2S")
	iop.sif.servers[iop.DBC_SID](0x80001301, buf, 0x90)
	return ([^]i32)(raw_data(buf))[9]
}

// A status block in EE RAM: seq, driver, result.
mc2_status :: proc(at: u32) -> (seq: i32, drv: u32, res: i32) {
	s := mem.ram_slice(at, 12)
	return i32(endian.unchecked_get_u32le(s)), endian.unchecked_get_u32le(s[4:]), i32(endian.unchecked_get_u32le(s[8:]))
}

// Block `b` of port `port`'s card: nil when erased.
mc2_block :: proc(port, b: int) -> []u8 {
	blk := iop.mcraw[port].blocks[b]
	return blk[:] if blk != nil else nil
}

// Block `b` of an image on the host (temp allocator).
mc2_image :: proc(path: string, b: int) -> []u8 {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) != iop.MCRAW_SIZE {return nil}
	return data[b * iop.MCRAW_BLOCK:][:iop.MCRAW_BLOCK]
}

mc2_all :: proc(b: []u8, x: u8) -> bool {return b != nil && slice.all_of(b, x)}

// mc2_d on a raw card image in a temp dir: each command; the image made at
// the first write and changed blocks written in place; ECC corrected on
// read only; the backup blocks; a new card until 13; snapshots and rollback; host
// writes off; images read in, one of the wrong size refused.
test_mc_get_info_reboot :: proc() {
	OUT :: 0x00110000
	info := proc(port: u32) -> i32 {
		buf: [0x30]u8
		w := ([^]u32)(raw_data(buf[:]))
		w[1], w[5], w[7] = port, 1, OUT
		check(iop.sif.servers[0x80000400](1, buf[:], 0x30), "mc getinfo: served")
		return i32(w[0])
	}
	iop.mcserv_reboot() // what earlier tests left
	check(info(0) == -1 && info(0) == 0 && info(1) == -1 && mem.rd32(OUT) == 2, "mc getinfo: new card once per port, then the same card")
	send_pkt(iop.SIF_CMD_RESET, 0, 0, 0) // an empty path at +24
	check(info(0) == -1 && info(0) == 0 && info(1) == -1, "mc getinfo: an IOP reset makes each card new again")
}

// The ROM MCSERV's function numbers, as libmc sends them after its Init 0x70:
// a save made, listed, read back and deleted, and GetInfo's own answer.
test_mc_rom :: proc() {
	SRC, DST, INFO :: 0x00110000, 0x00111000, 0x00112000
	dir, err := os.make_directory_temp("", "ps_iop_mc_rom_*", context.allocator)
	if err != nil {
		check(false, "mc rom: no temp directory")
		return
	}
	defer os.remove_all(dir)
	root := iop.mc_root
	defer iop.mc_root = root
	iop.mc_root = dir
	iop.mcserv_reboot()
	mc :: proc(fno: u32, w: []u32, name := "") -> i32 {
		buf: [0x420]u8
		ww := ([^]u32)(raw_data(buf[:]))
		for v, i in w {ww[i] = v}
		if name != "" {copy(buf[0x14:], name)}
		check(iop.sif.servers[0x80000400](fno, buf[:], 0x420), "mc rom: served")
		return i32(ww[0])
	}
	check(mc(0x70, {0, 0, 0, 0, 0xffffff27}) == 0, "mc rom: Init")
	fill :: proc(at, n: u32) {for i in u32(0) ..< n {mem.wr8(at + i, 0xcc)}}
	fill(INFO, 0x94)
	check(mc(0x78, {0, 0, 0, 1, 1, 0, 0, INFO}) == -1 && mem.rd32(INFO) == 2 && mem.rd32(INFO + 4) == 0x2000, "mc rom: GetInfo: a new card, its type and free space")
	check(mem.rd32(INFO + 0x90) == 0xcccccccc, "mc rom: GetInfo: nothing past the 64 bytes of its answer")
	check(mc(0x71, {1, 0, iop.MC_CREATE_DIR}, "/ROMSAVE") == iop.MC_OK, "mc rom: a directory made")
	h := mc(0x71, {1, 0, iop.MC_CREAT | iop.MC_RDWR}, "/ROMSAVE/A")
	check(h >= 0, "mc rom: Open")
	copy(mem.ram_slice(SRC, 6), "SAVED!")
	check(mc(0x74, {u32(h), 0, 0, 6, 0, 0, SRC}) == 6 && mc(0x7a, {u32(h)}) == iop.MC_OK, "mc rom: Write, Flush")
	check(mc(0x75, {u32(h), 0, 0, 0, 2, 0}) == 2 && mc(0x73, {u32(h), 0, 0, 16, 0, 0, DST}) == 4 && string(mem.ram_slice(DST, 4)) == "VED!", "mc rom: Seek, Read")
	check(mc(0x72, {u32(h)}) == iop.MC_OK, "mc rom: Close")
	check(mc(0x7b, {1, 0, 0, 0, INFO}, "/ROMSAVE") == iop.MC_OK && mem.rd8(INFO) == '/', "mc rom: ChDir")
	check(mc(0x76, {1, 0, 0, 1, DST}, "A") == 1 && string(cstring(raw_data(mem.ram_slice(DST + 0x20, 2)))) == "A", "mc rom: GetDir")
	check(mc(0x79, {1, 0, 0, 0, 0}, "/ROMSAVE/A") == iop.MC_OK && mc(0x71, {1, 0, 1}, "/ROMSAVE/A") == -4, "mc rom: Delete")
	buf: [0x30]u8
	check(!iop.sif.servers[0x80000400](0x7e, buf[:], 0x30), "mc rom: raw pages are not served")
	iop.mcserv_reboot()
}

sd_loaded, mcs_loaded, mcs_back: bool // not emulated state
sd_snap, mcs_snap: core.Snapshot

// A state file names an open disc file under disc_dir by its path: with the
// host files closed, as in a new process, a read reopens the path for the
// same bytes. A load whose file cannot reopen is refused before anything is
// put in place; a read of a file gone reads 0 (and says so once); the file
// back, the fd reads on where it was.
test_state_disc :: proc() {
	REPLY :: 0x00100800
	DST :: 0x00101000
	MARK :: 0x00100c00
	dir, err := os.make_directory_temp("", "ps_iop_state_disc_*", context.allocator)
	if err != nil {
		check(false, "state disc: no temp directory")
		return
	}
	defer os.remove_all(dir)
	saved := iop.disc_dir
	defer iop.disc_dir = saved
	iop.disc_dir = dir
	defer iop.disc_host_close() // before the directory is removed
	iop.disc_image_close()
	data: [4096]u8
	for &b, i in data {b = u8(i * 7 + 3)}
	file := fmt.tprintf("%s/A.BIN", dir)
	gone := fmt.tprintf("%s/A.OLD", dir)
	state := fmt.tprintf("%s/s.state", dir)
	_ = os.write_entire_file(file, data[:])
	iop.fileio_reset()
	fio := iop.sif.servers[0x80000001]
	init: [8]u8
	(^u32)(&init[0])^ = REPLY
	check(fio(255, init[:], 8), "state disc: fileio init answers")
	open: [0x420]u8
	(^u32)(&open[12])^ = 1 // O_RDONLY in the IOP's ioman
	copy(open[0x14:], `cdrom0:\A.BIN;1`)
	check(fio(0, open[:], 0x420), "state disc: open answers")
	fd := mem.rd32(REPLY + 0x10)
	read :: proc(fio: iop.Rpc_Server, fd, n: u32) -> i32 {
		b: [0x20]u8
		w := ([^]u32)(raw_data(b[:]))
		w[3], w[4], w[5] = fd, DST, n
		check(fio(2, b[:], 0x20), "state disc: read answers")
		return i32(mem.rd32(REPLY + 0x10))
	}
	check(i32(fd) >= 0 && read(fio, fd, 16) == 16 && slice.equal(mem.ram_slice(DST, 16), data[:16]), "state disc: the file opens and reads")
	iop.disc_host_close()
	check(read(fio, fd, 16) == 16 && slice.equal(mem.ram_slice(DST, 16), data[16:32]), "state disc: the host file closed, a read reopens the path, the same bytes")

	mem.wr32(MARK, 1)
	core.snap_op, core.state_path = .State_Save, state
	core.snap_yield()
	check(!sd_loaded, "state disc: the load with the file gone is refused")
	check(os.exists(state), "state disc: the state file written")
	mem.wr32(MARK, 2)
	check(os.rename(file, gone) == nil, "state disc: the file moved away")
	iop.disc_host_close()
	if !sd_loaded {
		sd_loaded = true
		core.snap_op, core.state_path = .State_Load, state
		core.snap_yield()
	}
	check(mem.rd32(MARK) == 2, "state disc: a refused load leaves the state as it was")
	check(read(fio, fd, 16) == 0 && read(fio, fd, 16) == 0, "state disc: a read of the file gone reads 0")
	check(os.rename(gone, file) == nil, "state disc: the file back")
	check(read(fio, fd, 16) == 16 && slice.equal(mem.ram_slice(DST, 16), data[32:48]), "state disc: the file back, the fd reads on from where it was")
	cl: [0x20]u8
	(^u32)(&cl[12])^ = fd
	check(fio(1, cl[:], 0x20) && i32(mem.rd32(REPLY + 0x10)) == 0, "state disc: the fd closes")
	iop.fileio_reset()
	drop_replies()
}

// mcserv over a temp mc_root: after a save state whose card differs from
// the host directory's, guest writes go to memcard0.state-<vblank> and the
// directory keeps its bytes; after a save state whose card is the
// directory's, writes go to the directory again.
test_mc_side :: proc() {
	SRC :: 0x00110000
	dir, err := os.make_directory_temp("", "ps_iop_mc_side_*", context.allocator)
	if err != nil {
		check(false, "mc side: no temp directory")
		return
	}
	defer os.remove_all(dir)
	root := iop.mc_root
	defer iop.mc_root = root
	iop.mc_root = dir
	host := fmt.tprintf("%s/memcard0", dir)
	host_a := fmt.tprintf("%s/SAVE/A", host)
	mc :: proc(fno: u32, w: []u32, name := "") -> i32 {
		buf: [0x420]u8
		ww := ([^]u32)(raw_data(buf[:]))
		for v, i in w {ww[i] = v}
		if name != "" {copy(buf[0x14:], name)}
		check(iop.sif.servers[0x80000400](fno, buf[:], 0x420), "mc side: served")
		return i32(ww[0])
	}
	// Opens /SAVE/A on port 0 (made if new), writes s at its start, closes.
	put :: proc(s: string) -> bool {
		h := mc(2, {0, 0, iop.MC_CREAT | iop.MC_RDWR}, "/SAVE/A")
		if h < 0 {return false}
		copy(mem.ram_slice(SRC, u32(len(s))), s)
		n := mc(6, {u32(h), 0, 0, u32(len(s)), 0, 0, SRC})
		return n == i32(len(s)) && mc(3, {u32(h)}) == iop.MC_OK
	}
	text :: proc(path: string) -> string {
		b, _ := os.read_entire_file(path, context.temp_allocator)
		return string(b)
	}
	// The side copies of port 0 in dir.
	sides :: proc(dir: string) -> (names: [dynamic]string) {
		names = make([dynamic]string, context.temp_allocator)
		infos, _ := core.read_dir(dir, context.temp_allocator)
		for fi in infos {if strings.has_prefix(fi.name, "memcard0.state-") {append(&names, fi.fullpath)}}
		return
	}
	check(mc(2, {0, 0, iop.MC_CREATE_DIR}, "/SAVE") == iop.MC_OK && put("AAAA"), "mc side: /SAVE/A made")
	check(text(host_a) == "AAAA", "mc side: the write reaches the host directory")

	mcs_snap.id = 0
	core.snap_op, core.snap_target = .Save, &mcs_snap
	core.snap_yield()
	if !mcs_loaded {
		check(put("BBBB") && text(host_a) == "BBBB", "mc side: written after the save, on the host")
		mcs_loaded = true
		core.snap_op, core.snap_target = .Load, &mcs_snap
		core.snap_yield()
	}
	before, _ := core.read_dir(host, context.temp_allocator)
	check(put("CCCC"), "mc side: written after the load")
	side := sides(dir)
	check(text(host_a) == "BBBB", "mc side: the host directory's file keeps its bytes")
	after, _ := core.read_dir(host, context.temp_allocator)
	check(len(before) == len(after), "mc side: the host directory gains no entry")
	check(len(side) == 1 && text(fmt.tprintf("%s/SAVE/A", side[0])) == "CCCC", "mc side: the write goes to memcard0.state-<vblank>, the whole card")

	// The side copy taken as the host card: a state whose card is the
	// directory's writes to the directory.
	check(os.remove_all(host) == nil && os.rename(side[0], host) == nil, "mc side: the side copy taken as the host card")
	mcs_snap.id = 0
	core.snap_op, core.snap_target = .Save, &mcs_snap
	core.snap_yield()
	if !mcs_back {
		mcs_back = true
		core.snap_op, core.snap_target = .Load, &mcs_snap
		core.snap_yield()
	}
	check(put("DDDD") && text(host_a) == "DDDD" && len(sides(dir)) == 0, "mc side: a state whose card is the host's writes to the host card")
}

test_mc2 :: proc() {
	A :: 0x00110000
	B :: 0x00118000
	BLK :: iop.MCRAW_BLOCK
	PG :: iop.MCRAW_PAGE
	dir, derr := os.make_directory_temp("", "ps_iop_mc2_test_*", context.allocator)
	if derr != nil {
		check(false, "mc2: a temp dir")
		return
	}
	defer os.remove_all(dir)
	root := iop.mc_root
	defer iop.mc_root = root
	iop.mc_root = dir
	fresh()
	iop.pad_init()
	defer iop.pad_init()
	iop.mcraw_init()
	path0, path1 := strings.clone(iop.mcraw_path(0)), strings.clone(iop.mcraw_path(1))
	buf: [0x2090]u8
	check(iop.mcraw_present(0) && !iop.mcraw_present(1) && !os.exists(path0), "mc2: port 0 a blank card, no image yet; port 1 no card")
	check(mc2_socket(buf[:], 2, A, B) == 0 && mc2_socket(buf[:], 3, 0, 0) == 1, "mc2: card sockets 0 and 1")
	check(mc2_cmd(buf[:], 1, 4) == -0x17, "mc2: port 1, no card: unbound, -0x17")

	// The status: A, then B, seq counting.
	check(mc2_cmd(buf[:], 0, 4) == 2 && endian.unchecked_get_u32le(buf[8:]) == 0x2080, "mc2 4: 2, a new card; 0x2080 at +8")
	seq, drv, res := mc2_status(A)
	check(seq == 1 && drv == 2 && res == 2, "mc2 4: the status at A, seq 1, driver 2")
	check(mc2_cmd(buf[:], 0, 13) == 1, "mc2 13: 1, the card acknowledged")
	seq, drv, res = mc2_status(B)
	check(seq == 2 && res == 1, "mc2 13: the status at B, seq 2")
	check(mc2_cmd(buf[:], 0, 3) == 1, "mc2 3: 1")
	seq, _, _ = mc2_status(A)
	check(seq == 3 && slice.equal(mem.ram_slice(A + 0xc, 8), []u8{0, 2, 0x10, 0, 0, 0x40, 0, 0}), "mc2 3: the card's size in the extra bytes, at A")

	// A page written: its ECC, the image made.
	pat: [512]u8
	pat[5] = 1
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(32, 1), pat[:]) == 1, "mc2 2: one page, 1")
	b2 := mc2_block(0, 2)
	ecc := [12]u8{0x70, 0x05, 0x7a, 0x77, 0x7f, 0x7f, 0x77, 0x7f, 0x7f, 0x77, 0x7f, 0x7f}
	check(b2 != nil && slice.equal(b2[:512], pat[:]) && slice.equal(b2[512:][:12], ecc[:]) && mc2_all(b2[524:], 0xff), "mc2 2: the page, its ECC, the rest of the block erased")
	fi, _ := os.stat(path0, context.temp_allocator)
	img := mc2_image(path0, 2)
	check(fi.size == iop.MCRAW_SIZE && slice.equal(img, b2) && mc2_all(mc2_image(path0, 1), 0xff) && iop.mcraw[0].blocks[1] == nil, "mc2 2: the image made, block 2 as on the card, the rest erased")

	// Read: data at A+0x80, the status at A, no flip.
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(32, 1)) == 1 && slice.equal(mem.ram_slice(A + 0x80, 512), pat[:]), "mc2 1: the page at A+0x80")
	seq, _, res = mc2_status(A)
	check(seq == 5 && res == 1, "mc2 1: the status at A")
	mc2_cmd(buf[:], 0, 4)
	seq, _, _ = mc2_status(A)
	check(seq == 6, "mc2 1: the toggle not flipped, the next status at A too")
	b2[5] ~= 0x10
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(32, 1)) == 1 && mem.ram_slice(A + 0x80, 512)[5] == 1, "mc2 1: a flipped bit corrected in what the EE gets")
	check(b2[5] == 0x11 && mc2_image(path0, 2)[5] == 1, "mc2 1: the correction not written back, to the card or the image")
	b2[6] ~= 1
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(32, 1)) == 0 && mem.ram_slice(A + 0x80, 512)[6] == 1, "mc2 1: two flipped bits in 128 bytes, 0; the page still sent")
	b2[5] ~= 0x10
	b2[6] ~= 1
	p8 := mc2_pages(32, 1)
	p8.ecc = 0
	for &x in mem.ram_slice(A + 0x80, 641) {x = 0xee}
	check(mc2_cmd(buf[:], 0, 8, p8) == 1 && slice.equal(mem.ram_slice(A + 0x80, 524), b2[:524]) && mem.ram_slice(A + 0x80, 641)[640] == 0xee, "mc2 8: the page and its ECC, 640 bytes")
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(16380, 8)) == 0, "mc2 1: past the card, 0")
	bad := mc2_pages(0, 1, 0, 1024)
	check(mc2_cmd(buf[:], 0, 5, bad) == 0, "mc2 5: a backup block past the card, 0")

	// Block 3 whole, then page 1 again through the backup blocks.
	old: [16 * 512]u8
	for &x, i in old {x = u8(i * 7 + i >> 9)}
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(48, 16), old[:]) == 1, "mc2 2: a whole block, 1")
	b3 := slice.clone(mc2_block(0, 3), context.temp_allocator)
	whole := true
	for j in 0 ..< 16 {whole &&= slice.equal(b3[j * PG:][:512], old[j * 512:][:512])}
	check(whole, "mc2 2: each page of the block")
	big := mc2_pages(64, 1)
	big.size = 0x420 // its ECC past the driver's page buffer
	wide: [0x420]u8
	check(mc2_cmd(buf[:], 0, 2, big, wide[:]) == 0 && iop.mcraw[0].blocks[4] == nil, "mc2 2: a page and ECC too large for the page buffer fails, nothing written")
	ab: [512]u8
	for &x in ab {x = 0xab}
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(49, 1, 1022, 1023), ab[:]) == 1, "mc2 2 with backup: 1")
	n3 := mc2_block(0, 3)
	check(slice.equal(n3[PG:][:512], ab[:]) && slice.equal(n3[:PG], b3[:PG]) && slice.equal(n3[2 * PG:], b3[2 * PG:]), "mc2 2 with backup: the page new, the others restored")
	check(slice.equal(mc2_block(0, 1022), b3) && iop.mcraw[0].blocks[1023] == nil, "mc2 2 with backup: the old block in backup block 1, backup block 2 erased")
	check(slice.equal(mc2_image(path0, 3), n3) && slice.equal(mc2_image(path0, 1022), b3) && mc2_all(mc2_image(path0, 1023), 0xff), "mc2 2 with backup: the image as the card")

	// An interrupted write: both markers name block 3, which differs from
	// backup block 1.
	mark: [2 * 512]u8
	mark[0], mark[512] = 3, 3
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(1023 * 16, 2), mark[:]) == 1 && mc2_cmd(buf[:], 0, 2, mc2_pages(50, 1), ab[:]) == 1, "mc2: markers in backup block 2, block 3 changed")
	bk := mc2_pages(0, 0, 1022, 1023)
	check(mc2_cmd(buf[:], 0, 5, bk) == 2, "mc2 5: 2")
	seq, _, res = mc2_status(A)
	sa, _, _ := mc2_status(B)
	at := u32(A) if seq > sa else u32(B)
	check(endian.unchecked_get_u32le(mem.ram_slice(at + 0xc, 4)) == 3, "mc2 5: the block in the extra bytes")
	check(mc2_cmd(buf[:], 0, 6, bk) == 2 && slice.equal(mc2_block(0, 3), b3) && iop.mcraw[0].blocks[1023] == nil, "mc2 6: 2, block 3 back from backup block 1, backup block 2 erased")
	check(mc2_cmd(buf[:], 0, 5, bk) == 1, "mc2 5: nothing interrupted, 1")
	check(mc2_cmd(buf[:], 0, 6, bk) == 1, "mc2 6: nothing to restore, 1")
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(1023 * 16, 1), mark[:512]) == 1 && mc2_cmd(buf[:], 0, 5, bk) == 1 && iop.mcraw[0].blocks[1023] == nil, "mc2 5: page 0's marker alone, 1, backup block 2 erased")
	mark[0], mark[1] = 0xd0, 7
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(1023 * 16, 1), mark[:512]) == 1 && mc2_cmd(buf[:], 0, 5, bk) == 0 && iop.mcraw[0].blocks[1023] != nil, "mc2 5: a marker past the card, 0, kept")
	cp: Mc2_P = {size = 512, ppb = 16, total = 16384, ecc = 1, dst = 1023}
	check(mc2_cmd(buf[:], 0, 9, cp) == 1 && iop.mcraw[0].blocks[1023] == nil && mc2_all(mc2_image(path0, 1023), 0xff), "mc2 9: the block erased, on the image too")

	// Copy, and the fill over two blocks.
	cp.src, cp.dst = 3, 10
	check(mc2_cmd(buf[:], 0, 7, cp) == 1 && slice.equal(mc2_block(0, 10), b3), "mc2 7: block 3 copied to 10")
	cp.dst = 1024
	check(mc2_cmd(buf[:], 0, 7, cp) == 0, "mc2 7: past the card, 0")
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(177, 1), ab[:]) == 1 && mc2_cmd(buf[:], 0, 11, mc2_pages(160, 17), pat[:]) == 1, "mc2 11: 17 pages, 1")
	b10, b11 := mc2_block(0, 10), mc2_block(0, 11)
	fill := true
	for j in 0 ..< 16 {fill &&= slice.equal(b10[j * PG:][:524], b2[:524])}
	check(fill && slice.equal(b11[:524], b2[:524]) && mc2_all(b11[PG:], 0xff), "mc2 11: each page the same, block 11 erased past its first")

	check(mc2_cmd(buf[:], 0, 10) == 1, "mc2 10: 1")
	{
		seq10, _, _ := mc2_status(A)
		seq10b, _, _ := mc2_status(B)
		clk := iop.CD_CLOCK_TIME
		check(slice.equal(mem.ram_slice(A + 0xc if seq10 > seq10b else B + 0xc, iop.CD_CLOCK), clk[:]), "mc2 10: the CD clock in the extra bytes")
	}
	clear(&core.compat.calls)
	check(mc2_cmd(buf[:], 0, 99) == 1 && mc2_cmd(buf[:], 0, 99) == 1 && core.compat.calls[{.Sif_Rpc, iop.DBC_SID, 99}].n == 2, "mc2: an unknown command, 1, one row")

	// Host writes off: the card changes, the image does not.
	core.host_writes_off = true
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(96, 1), ab[:]) == 1, "mc2: host writes off, 1")
	core.host_writes_off = false
	check(slice.equal(mc2_block(0, 6)[:512], ab[:]) && mc2_all(mc2_image(path0, 6), 0xff), "mc2: host writes off, the card written, not the image")
	cp.dst = 6
	mc2_cmd(buf[:], 0, 9, cp)

	// A save state: the card restored, the image left alone; a rollback
	// rewind: the image written back from the restored card.
	mc2_cmd(buf[:], 0, 2, mc2_pages(80, 1), pat[:])
	mc2_snap.id = 0
	core.snap_op, core.snap_target = .Save, &mc2_snap
	core.snap_yield()
	if !mc2_loaded {
		check(mc2_cmd(buf[:], 0, 2, mc2_pages(80, 1), ab[:]) == 1 && slice.equal(mc2_image(path0, 5)[:512], ab[:]), "mc2 snapshot: block 5 written after the save")
		mc2_loaded = true
		core.snap_op, core.snap_target = .Load, &mc2_snap
		core.snap_yield()
	}
	check(slice.equal(mc2_block(0, 5)[:512], pat[:]) && slice.equal(mc2_image(path0, 5)[:512], ab[:]), "mc2 snapshot: block 5 the old bytes; a save state leaves the image")
	user, _ := os.read_entire_file(path0, context.temp_allocator)
	side := strings.clone(iop.mcraw_path(0), context.temp_allocator)
	check(strings.has_prefix(side, strings.concatenate({path0, ".state-"}, context.temp_allocator)), "mc2 side: the save state's card is not the image's, a side path")
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(9 * 16, 1), ab[:]) == 1, "mc2 side: block 9 written after the load")
	now, _ := os.read_entire_file(path0, context.temp_allocator)
	check(user != nil && slice.equal(now, user), "mc2 side: the image's bytes unchanged")
	check(slice.equal(mc2_image(side, 9)[:512], ab[:]) && slice.equal(mc2_image(side, 5), mc2_block(0, 5)), "mc2 side: the side copy a whole image, block 9 written, block 5 the card's")
	check(os.rename(side, path0) == nil, "mc2 side: the side copy taken as the image")
	mc2_snap.id = 0
	core.snap_op, core.snap_target = .Save, &mc2_snap
	core.snap_yield()
	if !mc2_side_loaded {
		mc2_side_loaded = true
		core.snap_op, core.snap_target = .Load, &mc2_snap
		core.snap_yield()
	}
	check(iop.mcraw_path(0) == path0, "mc2 side: a save state whose card is the image's, writes to the image")
	mc2_snap.id = core.RB_HOOK_ID
	core.snap_op, core.snap_target = .Save, &mc2_snap
	core.snap_yield()
	if !mc2_rb_loaded {
		zero: [512]u8
		check(mc2_cmd(buf[:], 0, 2, mc2_pages(80, 1), zero[:]) == 1 && mc2_all(mc2_image(path0, 5)[:512], 0), "mc2 rollback: block 5 written after the commit")
		mc2_rb_loaded = true
		core.snap_op, core.snap_target = .Load, &mc2_snap
		core.snap_yield()
	}
	check(slice.equal(mc2_block(0, 5)[:512], pat[:]) && !slice.equal(mc2_image(path0, 5), mc2_block(0, 5)), "mc2 rollback: block 5 back on the card, the image at the next flush")
	iop.mcraw_flush_all()
	check(slice.equal(mc2_image(path0, 5), mc2_block(0, 5)), "mc2 rollback: block 5 back on the image")

	// 13 again on an acknowledged card: 1, and 4 still 1.
	check(mc2_cmd(buf[:], 0, 13) == 1 && mc2_cmd(buf[:], 0, 4) == 1, "mc2 13: 1; then 4: 1, acknowledged")

	// A new card again (the driver as at boot): 4 answers 2, any command
	// but 4 and 13 gets 2 with no 0x2080 and a stale push, until 13; then
	// 4 answers 1 and the port takes commands.
	iop.pad_init()
	check(mc2_socket(buf[:], 2, A, B) == 0, "mc2 new card: socket 0 again")
	check(mc2_cmd(buf[:], 0, 4) == 2, "mc2 new card: 4, 2")
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(32, 1)) == 2 && endian.unchecked_get_u32le(buf[8:]) == 0, "mc2 new card: 1 refused, 2, no 0x2080")
	check(mc2_cmd(buf[:], 0, 12) == 2 && endian.unchecked_get_u32le(buf[8:]) == 0, "mc2 new card: 12 refused too")
	s1, _, r1 := mc2_status(A)
	s2, _, r2 := mc2_status(B)
	check(s1 == 1 && s2 == 1 && r1 == 2 && r2 == 2, "mc2 new card: the status pushed, seq not counted")
	check(mc2_cmd(buf[:], 0, 13) == 1 && mc2_cmd(buf[:], 0, 4) == 1, "mc2 new card: 13, 1; then 4, 1")
	check(mc2_cmd(buf[:], 0, 12) == 2 && mc2_cmd(buf[:], 0, 1, mc2_pages(32, 1)) == 1 && endian.unchecked_get_u32le(buf[8:]) == 0x2080, "mc2 new card: after 13 the port re-armed, 12 2 and 1 taken")

	// mc2_s1 (Burnout 3): no 13, 4 clears the mark. A new card refuses 13
	// and 3; 4 answers 2 once, then 3 gives the size and 4 answers 1. On a
	// known card 13 is an unknown command, 1. mc2_d again after it.
	iop.pad_init()
	iop.dbcman_module("cdrom0:\\MODULES\\MC2_S1.IRX;1")
	check(mc2_socket(buf[:], 2, A, B) == 0, "mc2_s1: socket 0")
	check(mc2_cmd(buf[:], 0, 13) == 2 && mc2_cmd(buf[:], 0, 3) == 2, "mc2_s1 new card: 13 and 3 refused")
	check(mc2_cmd(buf[:], 0, 4) == 2 && mc2_cmd(buf[:], 0, 4) == 1, "mc2_s1 new card: 4, 2, the mark cleared; then 4, 1")
	check(mc2_cmd(buf[:], 0, 3) == 1, "mc2_s1: 3 taken after 4")
	spec_ok := false
	for st_at in ([2]u32{A, B}) {
		sq, _, rs := mc2_status(st_at)
		x := mem.ram_slice(st_at + 0xc, 8)
		if rs == 1 && sq > 0 && slice.equal(x, []u8{0x00, 0x02, 0x10, 0x00, 0x00, 0x40, 0x00, 0x00}) {spec_ok = true}
	}
	check(spec_ok, "mc2_s1 3: 512-byte pages, 16 a block, 0x4000 pages")
	check(mc2_cmd(buf[:], 0, 13) == 1, "mc2_s1: 13 on a known card, unknown, 1")
	iop.dbcman_module("mc2_d.irx")
	iop.pad_init()
	check(mc2_socket(buf[:], 2, A, B) == 0 && mc2_cmd(buf[:], 0, 4) == 2 && mc2_cmd(buf[:], 0, 4) == 2, "mc2_d again: 4 leaves the mark")
	check(mc2_cmd(buf[:], 0, 13) == 1 && mc2_cmd(buf[:], 0, 4) == 1, "mc2_d again: 13 clears it")

	// Parameters no command may act on: each gives 0 and changes nothing.
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(0, 1), pat[:]) == 1 && iop.mcraw[0].blocks[0] != nil, "mc2 edges: block 0 written")
	b0 := slice.clone(mc2_block(0, 0), context.temp_allocator)
	edge :: proc(buf: []u8, cmd: u32, p: Mc2_P, data: []u8, b0: []u8) -> bool {
		before := iop.mcraw
		r := mc2_cmd(buf, 0, cmd, p, data)
		return r == 0 && before == iop.mcraw && slice.equal(mc2_block(0, 0), b0)
	}
	big8: [16 * 512]u8
	neg := mc2_pages(-15, 1)
	check(edge(buf[:], 2, neg, pat[:], b0), "mc2 2: a negative start, 0")
	check(edge(buf[:], 1, neg, nil, b0), "mc2 1: a negative start, 0")
	wrap := mc2_pages(0x7fffff00, 0x200)
	check(edge(buf[:], 2, wrap, big8[:], b0), "mc2 2: start + count past i32, 0")
	check(edge(buf[:], 2, mc2_pages(16, -5), pat[:], b0) && edge(buf[:], 11, mc2_pages(16, -5), pat[:], b0), "mc2 2 and 11: a negative count, 0")
	check(edge(buf[:], 11, mc2_pages(16380, 8), pat[:], b0), "mc2 11: past the card, 0")
	nbk := mc2_pages(16, 1, -1, 0)
	check(edge(buf[:], 2, nbk, pat[:], b0) && edge(buf[:], 5, nbk, nil, b0), "mc2 2 and 5: a negative backup block, 0")
	nsz := mc2_pages(16, 1)
	nsz.size = -128
	check(edge(buf[:], 1, nsz, nil, b0) && edge(buf[:], 2, nsz, pat[:], b0), "mc2 1 and 2: a negative size, 0")
	over := mc2_pages(0, 1)
	over.total = iop.MCRAW_PAGES + 16
	check(edge(buf[:], 1, over, nil, b0), "mc2 1: a card larger than the card, 0")
	z := mc2_pages(16, 1)
	z.ppb = 0
	cz: Mc2_P = {size = 512, ppb = 0, total = 16384, ecc = 1, dst = 5, src = 6}
	check(edge(buf[:], 9, cz, nil, b0) && edge(buf[:], 7, cz, nil, b0) && edge(buf[:], 2, z, pat[:], b0), "mc2 9, 7 and 2: ppb 0, 0, block 0 kept")
	cz.ppb = 8
	check(edge(buf[:], 9, cz, nil, b0), "mc2 9: blocks other than the card's 16 pages, 0")
	small_card: Mc2_P = {size = 512, ppb = 16, total = 16, ecc = 1, dst = 1}
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(16, 1), pat[:]) == 1 && edge(buf[:], 9, small_card, nil, b0) && iop.mcraw[0].blocks[1] != nil, "mc2 9: a block past the card the parameters give, 0, kept")
	small_card.dst = -1
	check(edge(buf[:], 9, small_card, nil, b0), "mc2 9: a negative block, 0")

	// Sizes: none, and one not a whole number of ECC chunks.
	sz0 := mc2_pages(32, 1)
	sz0.size = 0
	check(mc2_cmd(buf[:], 0, 2, sz0) == 1 && mc2_cmd(buf[:], 0, 1, sz0) == 1, "mc2 2 and 1: size 0, 1")
	odd := mc2_pages(48, 1)
	odd.size = 300 // two chunks of ECC, the last 44 bytes none
	o300: [300]u8
	for &x, i in o300 {x = u8(i)}
	for &x in mem.ram_slice(A + 0x80, 400) {x = 0xee}
	check(mc2_cmd(buf[:], 0, 2, odd, o300[:]) == 1 && mc2_cmd(buf[:], 0, 1, odd) == 1 && slice.equal(mem.ram_slice(A + 0x80, 300), o300[:]) && mem.ram_slice(A + 0x80, 301)[300] == 0xee, "mc2 2 and 1: 300 bytes, 300 back")
	o3 := mc2_block(0, 3)
	o3[200] ~= 4
	check(mc2_cmd(buf[:], 0, 1, odd) == 1 && mem.ram_slice(A + 0x80, 300)[200] == 200, "mc2 1: a flipped bit in the second chunk corrected")
	o3[200] ~= 4

	// ECC on read: an erased page passes; a flip in a stored ECC byte is
	// uncorrectable (mc2_d 0x2bb8).
	for &x in mem.ram_slice(A + 0x80, 512) {x = 0}
	check(iop.mcraw[0].blocks[40] == nil && mc2_cmd(buf[:], 0, 1, mc2_pages(640, 1)) == 1 && mc2_all(mem.ram_slice(A + 0x80, 512), 0xff), "mc2 1: an erased page, 1, all 0xff")
	b0[512 + 4] ~= 0x01
	copy(mc2_block(0, 0), b0)
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(0, 1)) == 0, "mc2 1: one bit flipped in a stored ECC byte, 0")
	b0[512 + 4] ~= 0x01
	copy(mc2_block(0, 0), b0)

	// No card in port 1: nothing written, no image made.
	one: [16]u8
	check(!iop.mcraw_write(1, 0, one[:]) && !iop.mcraw_erase(1, 0) && iop.mcraw[1].blocks[0] == nil, "mc2: port 1 without a card, nothing written")
	iop.mcraw_flush_all()
	check(!os.exists(path1), "mc2: port 1 without a card, no image")

	// The flush: blocks reach the image only then; a failed write keeps
	// them for the next.
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(112, 1), ab[:], flush = false) == 1 && mc2_all(mc2_image(path0, 7), 0xff), "mc2 flush: block 7 on the card, not yet the image")
	iop.mcraw_flush_all()
	check(slice.equal(mc2_image(path0, 7)[:512], ab[:]), "mc2 flush: block 7 on the image")
	check(mc2_cmd(buf[:], 0, 2, mc2_pages(128, 1), ab[:], flush = false) == 1 && os.chmod(path0, os.Permissions_Read_All) == nil, "mc2 flush: block 8 written, the image read only")
	iop.mcraw_flush_all()
	iop.mcraw_flush_all()
	check(mc2_all(mc2_image(path0, 8), 0xff), "mc2 flush: the write fails, the image unchanged")
	check(os.chmod(path0, os.Permissions_Default_File) == nil, "mc2 flush: the image writable again")
	iop.mcraw_flush_all()
	check(slice.equal(mc2_image(path0, 8)[:512], ab[:]), "mc2 flush: block 8 kept pending, written at the next flush")

	// Rollback across an erase and a block's first write: both undone on
	// the card and the image.
	b7 := slice.clone(mc2_block(0, 7), context.temp_allocator)
	mc2_snap.id = core.RB_HOOK_ID
	core.snap_op, core.snap_target = .Save, &mc2_snap
	core.snap_yield()
	if !mc2_rb2_loaded {
		e7: Mc2_P = {size = 512, ppb = 16, total = 16384, ecc = 1, dst = 7}
		check(mc2_cmd(buf[:], 0, 9, e7) == 1 && mc2_cmd(buf[:], 0, 2, mc2_pages(12 * 16, 1), ab[:]) == 1, "mc2 rollback: block 7 erased, block 12 written")
		check(mc2_all(mc2_image(path0, 7), 0xff) && slice.equal(mc2_image(path0, 12)[:512], ab[:]), "mc2 rollback: both on the image")
		mc2_rb2_loaded = true
		core.snap_op, core.snap_target = .Load, &mc2_snap
		core.snap_yield()
	}
	iop.mcraw_flush_all()
	check(slice.equal(mc2_block(0, 7), b7) && iop.mcraw[0].blocks[12] == nil, "mc2 rollback: block 7 back, block 12 erased again, on the card")
	check(slice.equal(mc2_image(path0, 7), b7) && mc2_all(mc2_image(path0, 12), 0xff), "mc2 rollback: and on the image")

	// A destination past EE RAM: 0, nothing sent, no host fatal.
	iop.pad_init()
	check(mc2_socket(buf[:], 2, mem.RAM_SIZE - 0x1000, B) == 0 && mc2_cmd(buf[:], 0, 13) == 1, "mc2 edges: socket 0 at the end of EE RAM, the card acknowledged")
	check(mc2_cmd(buf[:], 0, 1, mc2_pages(0, 64)) == 0, "mc2 1: a count past EE RAM, 0")
	iop.pad_init()
	check(mc2_socket(buf[:], 2, 0x70000000, B) == 0 && mc2_cmd(buf[:], 0, 13) == 1 && mc2_cmd(buf[:], 0, 1, mc2_pages(0, 1)) == 0, "mc2 1: to the scratchpad, 0")

	// Images read in: port 1's; port 0's of the wrong size refused.
	img1 := make([]u8, iop.MCRAW_SIZE, context.temp_allocator)
	for &x in img1 {x = 0xff}
	for &x in img1[7 * BLK:][:BLK] {x = 0x5a}
	small := [100]u8{}
	check(os.write_entire_file(path1, img1) == nil && os.remove(path0) == nil && os.write_entire_file(path0, small[:]) == nil, "mc2: images seeded")
	iop.mcraw_init()
	iop.pad_init()
	fi, _ = os.stat(path0, context.temp_allocator)
	check(!iop.mcraw_present(0) && fi.size == 100, "mc2: an image of another size refused, no card, the file kept")
	check(iop.mcraw_present(1) && iop.mcraw[1].blocks[7] != nil && mc2_all(mc2_block(1, 7), 0x5a) && iop.mcraw[1].blocks[6] == nil, "mc2: port 1's image read in, only blocks not erased held")
	check(mc2_socket(buf[:], 2, A, B) == 0 && mc2_socket(buf[:], 3, A, B) == 1, "mc2: sockets again")
	check(mc2_cmd(buf[:], 0, 4) == -0x17 && mc2_cmd(buf[:], 1, 4) == 2, "mc2: port 0 no card, unbound; port 1 a new card")

	check(os.remove(path0) == nil && os.remove(path1) == nil, "mc2: images removed")
	iop.mcraw_init()
	iop.mcraw[0].present = false
}

FMOD_FSB :: 0x1e0000 // an FSB3 bank in IOP RAM, for FSOUND_LOADMEMORY

// FMOD's Sample_Free (op 0x0b) of a stream's subsound sample leaves it to the
// stream, which still reads it: its name still answers and the stream stops.
// A load takes a new slot, not the stream's, and a load at the stream's
// slot index takes the slot but not the stream's sample. Stream_Close frees
// the stream's own sample and clears no slot another sample has taken.
test_fmod_stream_sample :: proc() {
	fresh()
	drop_replies()
	// One mono VAG subsound of 28 frames, one 16-byte block.
	b := iop.iop_mem(FMOD_FSB, 24 + 0x40 + 16)
	slice.zero(b)
	copy(b, "FSB3")
	endian.put_u32(b[4:], .Little, 1)
	endian.put_u32(b[8:], .Little, 0x40)
	endian.put_u32(b[12:], .Little, 16)
	h := b[24:]
	endian.put_u16(h, .Little, 0x40)
	copy(h[2:], "sub")
	endian.put_u32(h[32:], .Little, 28)
	endian.put_u32(h[36:], .Little, 16)
	endian.put_u32(h[44:], .Little, 27)
	endian.put_u32(h[48:], .Little, 0x800000) // FSOUND_VAG
	endian.put_u32(h[52:], .Little, 48000)
	endian.put_u16(h[62:], .Little, 1)
	// An fmod packet: op at +0x14, a reply wanted (+0x18), payload at +0x20;
	// the result comes back in word 8.
	fm :: proc(op: u32, args: ..u32) -> u32 {
		w := make([dynamic]u32, context.temp_allocator)
		append(&w, 0, op, 1, 0)
		append(&w, ..args)
		send_pkt(0x10, ..w[:])
		r := len(iop.sif.replies) == 1 ? reply_word(0, 8) : 0xdeadbeef
		drop_replies()
		return r
	}
	n := u32(len(b))
	check(fm(0x00, 0, 8, 0, 0) == 1, "fmod: init")
	st := fm(0x1c, 0x1234, FMOD_FSB, 0x8000, 0, n)
	check(st & 0xff000000 == 0x5c000000, "fmod: a stream opens from memory")
	sh := fm(0x53, st, 0)
	check(sh & 0xff000000 == 0x5a000000, "fmod: the stream's subsound has a sample handle")
	fm(0x0b, sh)
	check(fm(0x14, sh) == 1, "fmod: a free of a stream's subsound leaves it to the stream")
	check(fm(0x1f, st) == 1, "fmod: the stream stops after it")
	s2 := fm(0x09, 0xffffffff, FMOD_FSB, 0x8000, 0, n)
	check(s2 & 0xff000000 == 0x5a000000 && s2 != sh, "fmod: a load takes a new slot, not the stream's")
	check(fm(0x09, sh &~ 0xff000000, FMOD_FSB, 0x8000, 0, n) == sh, "fmod: a load at the stream's slot index takes the slot")
	fm(0x20, st)
	check(fm(0x14, s2) == 1 && fm(0x14, sh) == 1, "fmod: Stream_Close frees no sample but its own")
	fm(0x0b, sh)
	check(fm(0x14, sh) == 0, "fmod: a free of a plain sample frees it")
	fm(0x01)
	iop.fmod_vblank()
	drop_replies()
}

// ps2sdk's libcdvd probe: a CDDA read of no sectors clears the four words
// {size1, size2, dest1, dest2} of the align block and nothing past them; a
// CDDA read of sectors is still not served.
test_cd_empty_read :: proc() {
	fresh()
	AT :: 0x00100400
	block := mem.ram_slice(AT, 32)
	slice.fill(block, 0xff)
	buf: [24]u8
	endian.put_u32(buf[16:], .Little, AT)
	served := iop.sif.servers[0x80000595]
	check(served(2, buf[:], 24), "cdvd: an empty CDDA read is served")
	check(slice.all_of(block[:16], u8(0)) && slice.all_of(block[16:], u8(0xff)), "cdvd: it clears the align block's sizes")
	endian.put_u32(buf[4:], .Little, 1)
	endian.put_u32(buf[16:], .Little, AT)
	check(!served(2, buf[:], 24), "cdvd: a CDDA read of a sector is not served")
}
