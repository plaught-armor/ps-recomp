// EE kernel HLE test: a thread that ends with ExitDeleteThread frees its
// slot, so a create/start/exit-delete loop runs for longer than there are
// thread ids and keeps getting the same id back. It is freed also when it
// was the last runnable thread, and the kernel idles on its coroutine until
// an alarm wakes another. _print formats its arguments from registers. Last,
// a program patches one word of its own text and ExecPS2s into itself: every
// other thread, semaphore, handler and alarm is gone, the scratchpad is
// zeroed, the function table is off, and SetupThread hands it the arguments;
// with the word back, ExecPS2 runs the native function again. Before that,
// LOADFILE's loadelf (an IOP RPC, the EE's SifLoadElf) loads ELFs from a disc
// directory: the segments' file bytes or one section, and nothing for a bad
// ELF or one out of range. SifDmaStat reports a transfer running for its
// size's worth of cycles after SifSetDma, then done, and an older id or a
// failed set's 0 as done. LOADFILE's version handshake answers with the
// version in the LOADFILE of the IOPRP image an IOP reset loads, and "3000"
// with no image or no version in it. The EE timers fire their compare and
// overflow events at the cycle the count gets there, raising their INTC only
// when the flag was clear; a flag clears where T_MODE is written 1, and
// T_ZRET resets the count at compare. SetVTLBRefillHandler and
// SetVCommonHandler store a handler only for their own causes and return it,
// or 0 for a cause out of range. SetVSyncFlag's flag and CSR pointers are
// stored through once, by the next vblank start interrupt taken, and the CSR
// only with a flag pointer. EnableCache and DisableCache set and clear Config's
// bits 16 and 17 by their mask's low two bits, in every thread's copy.
// FlushCache of the instruction cache leaves the function table on while each
// recompiled function's first word is the boot program's and turns it off,
// until an exec, once one changed; a data-cache flush checks nothing.
// GetOsdConfigParam boots English with a nonzero version, so libscf reads
// the language field; SetOsdConfigParam2 and GetOsdConfigParam2 copy
// bytes of the 0x80-byte Config2 block, cut at its end.
package main

import "core:fmt"
import mem_t "core:mem"
import "core:os"
import "core:strings"
import cpu "ps:ps2/cpu"
import iop "ps:ps2/iop"
import kernel "ps:ps2/kernel"
import mem "ps:ps2/mem"
import "ps:core"

ENTRY :: 0x00100000
IDLER :: ENTRY + 4 // a thread that blocks nobody but exits as the last one runnable
ALARM :: ENTRY + 8 // its alarm handler, which wakes the main thread
EXITER :: ENTRY + 16 // a thread that ends as the last one runnable, by ExitThread or by returning
REVIVER :: ENTRY + 20 // its alarm handler, which starts it again
EXEC :: ENTRY + 12 // the program that ExecPS2s into itself
PATCH :: ENTRY + 0x80 // the word of its text it changes
PARAM :: 0x00200000
STACK :: 0x00300000
LOOPS :: 1000 // well past the 256 thread ids

ran: int
execs: int // runs of EXEC, native or interpreted
other: i64 // a thread ExecPS2 ends

sys :: proc(n: u32, a0: u32 = 0, a1: u32 = 0, a2: u32 = 0, a3: u32 = 0) -> i64 {
	cpu.reg(&cpu.state.r, 3).d[0] = u64(n)
	cpu.reg(&cpu.state.r, 4).d[0] = u64(a0)
	cpu.reg(&cpu.state.r, 5).d[0] = u64(a1)
	cpu.reg(&cpu.state.r, 6).d[0] = u64(a2)
	cpu.reg(&cpu.state.r, 7).d[0] = u64(a3)
	kernel.syscall(ENTRY)
	return i64(cpu.reg(&cpu.state.r, 2).d[0])
}

// The thread's entry: count the run, then ExitDeleteThread.
worker :: proc() {
	ran += 1
	sys(0x24)
	fmt.eprintln("fail: ExitDeleteThread returned")
	os.exit(1)
}

idler :: proc() {
	ran += 1
	sys(0x18, 1, ALARM) // SetAlarm: one line from now
	sys(0x24) // nothing else is ready, so the kernel idles on this thread
	fmt.eprintln("fail: ExitDeleteThread returned")
	os.exit(1)
}

REVIVES :: 3000 // more than a coroutine's stack has room for, one inside the other

exiter_id: u32
exiter_returns: bool

exiter :: proc() {
	r := &cpu.state.r
	if n := int(cpu.reg(r, 4).d[0]); n != ran {fail("fail: run %d of the exiter got argument %d", ran, n)}
	if sp := cpu.reg(r, 29).d[0]; sp != STACK + 0x1000 - 16 {fail("fail: run %d of the exiter got sp %x", ran, sp)}
	ran += 1
	cpu.reg(r, 29).d[0] -= 0x40 // not the sp a start sets
	sys(0x29, exiter_id, 90) // ChangeThreadPriority: undone by a start
	sys(0x18, 1, REVIVER)
	if exiter_returns {return}
	sys(0x23)
	fail("fail: ExitThread returned")
}

reviver :: proc() {
	if ran == REVIVES {
		sys(transmute(u32)i32(-0x34), 1) // iWakeupThread(main)
	} else if r := sys(transmute(u32)i32(-0x22), exiter_id, u32(ran)); r != i64(exiter_id) {
		fail("fail: iStartThread of the thread that ended returned %d", r)
	}
}

// A thread that ended while no other could run is started again by an
// interrupt handler, over and over, from its entry with a start's registers;
// then from another thread. The calls on a dormant thread that retail
// refuses, a self-suspend that runs on, and handlers in the order asked.
thread_end_test :: proc() {
	k := &kernel.k
	mem.wr32(PARAM + 4, EXITER)
	mem.wr32(PARAM + 20, 100)
	for returns in ([2]bool{false, true}) {
		exiter_returns, ran = returns, 0
		id := u32(sys(0x20, PARAM))
		exiter_id = id
		t := k.threads[id]
		sys(0x22, id, 0)
		sys(0x32) // SleepThread: idle on the exiter's stack
		if ran != REVIVES {fail("fail: the exiter ran %d times, want %d", ran, REVIVES)}
		if t.status != .Dormant || t.prio != 100 && !returns {fail("fail: the exiter ended %v, priority %d", t.status, t.prio)}
		for n in ([5]u32{0x25, 0x33, 0x37, 0x39, 0x2d}) {
			if r := sys(n, id); r != -1 {fail("fail: syscall %x on a dormant thread returned %d", n, r)}
		}
		ran = 0
		if r := sys(0x22, id, 0); r != i64(id) {fail("fail: StartThread after the end returned %d", r)}
		sys(0x32)
		if ran != REVIVES {fail("fail: the exiter restarted ran %d times", ran)}
		if r := sys(0x21, id); r != i64(id) {fail("fail: DeleteThread after the end returned %d", r)}
	}
	t := k.current
	if r := sys(0x37, u32(t.id)); r != i64(t.id) || t.status != .Suspend {fail("fail: SuspendThread of itself returned %d, %v", r, t.status)}
	if r := sys(0x39, u32(t.id)); r != i64(t.id) || t.status != .Run {fail("fail: ResumeThread of itself returned %d, %v", r, t.status)}
	if r := sys(0x39, u32(t.id)); r != -1 {fail("fail: ResumeThread of a running thread returned %d", r)}

	saved := k.intc
	k.intc = nil
	a := sys(0x10, 2, 0x1000, transmute(u32)i32(-1))
	b := sys(0x10, 2, 0x1004, 0)
	c := sys(0x10, 2, 0x1008, u32(a))
	d := sys(0x10, 2, 0x100c, 999)
	for want, i in ([4]i64{b, c, a, d}) {
		if i64(k.intc[i].id) != want {fail("fail: handler %d is %d, want %d", i, k.intc[i].id, want)}
	}
	delete(k.intc)
	k.intc = saved
	fmt.println("ok threads end, start again and refuse; handler order")
}

alarm :: proc() {
	sys(transmute(u32)i32(-0x34), 1) // iWakeupThread(main)
}

// Native, the first run: leave a thread, a semaphore, an alarm and a handler
// behind and the scratchpad full, change a word of the text and ExecPS2 into
// itself with two arguments. The second run is native again once the word is
// back.
exec_prog :: proc() {
	execs += 1
	if execs == 3 {
		if kernel.k.exec.text_off || cpu.lookup(EXEC) == nil {fail("fail: the table is off with the text back")}
		fmt.println("ok ExecPS2")
		os.exit(0)
	}
	if execs != 1 {fail("fail: native EXEC on run %d", execs)}
	mem.wr32(PARAM + 4, ENTRY)
	mem.wr32(PARAM + 20, 100) // ready, but below the main thread
	other = sys(0x20, PARAM)
	sys(0x22, u32(other))
	mem.wr32(PARAM + 4, 1) // max_count
	if sys(0x40, PARAM) <= 0 {fail("fail: CreateSema")}
	sys(0x18, 1000, ALARM)
	sys(0x10, 2, ALARM)
	kernel.k.current.wakeups = 3
	kernel.k.current.prio = 10
	ARGV :: PARAM + 0x300
	mem.wr32(ARGV, ARGV + 0x40)
	mem.wr32(ARGV + 4, ARGV + 0x42)
	copy(mem.ram_slice(ARGV + 0x40, 5), "a\x00bc\x00")
	for &b, i in mem.spr {b = u8(i) | 1}
	mem.wr32(PATCH, 1)
	sys(7, EXEC, 0, 2, ARGV)
	fail("fail: ExecPS2 returned")
}

// The interpreter, which the second run of EXEC lands in with the table off.
exec_interp :: proc(addr: u32) {
	execs += 1
	if execs != 2 || addr != EXEC {fail("fail: interpreted %08x on run %d", addr, execs)}
	k := &kernel.k
	if !k.exec.text_off || cpu.lookup(EXEC) != nil {fail("fail: the table is on with the text changed")}
	if cpu.reg(&cpu.state.r, 2).d[0] != EXEC {fail("fail: v0 %x, want the entry", cpu.reg(&cpu.state.r, 2).d[0])}
	t := k.current
	if t != k.threads[1] || t.prio != 0 || t.wakeups != 0 {fail("fail: thread %d prio %d wakeups %d", t.id, t.prio, t.wakeups)}
	if k.threads[other] != nil || k.thread_end != 2 {fail("fail: thread %d still allocated", other)}
	for s in k.semas {if s != nil {fail("fail: semaphore %d left", s.id)}}
	if len(k.intc) != 0 || len(k.alarms) != 0 {fail("fail: %d handlers, %d alarms left", len(k.intc), len(k.alarms))}
	if k.exec.dead_co != nil {fail("fail: the old program's coroutine not freed")}
	for x, i in mem.spr {if x != 0 {fail("fail: scratchpad byte %x left %x", i, x)}}
	ARGS :: PARAM + 0x400
	sys(0x3c, 0, STACK, 0x1000, ARGS) // SetupThread
	if mem.rd32(ARGS) != 2 {fail("fail: argc %d", mem.rd32(ARGS))}
	for want, n in ([2]string{"a", "bc"}) {
		s, _ := kernel.guest_string(mem.rd32(ARGS + 4 + u32(n) * 4), 16)
		if s != want {fail("fail: argv[%d] %q, want %q", n, s, want)}
	}
	mem.wr32(PATCH, 0)
	sys(7, EXEC)
	fail("fail: ExecPS2 returned")
}

LOAD :: 0x00400000 // the test ELF's segment
LOAD_ENTRY :: LOAD + 0x40
SECT :: 0x00410000 // its section outside the segment
FILL :: 0xaa

// An ELF of one PT_LOAD segment (16 file bytes at LOAD, memsz 32) and the
// sections .text (the segment's bytes) and .extra (8 bytes at SECT).
test_elf :: proc() -> []u8 {
	e := make([]u8, 0x140 + 4 * 40)
	w32 := proc(e: []u8, o: int, v: u32) {for i in 0 ..< 4 {e[o + i] = u8(v >> (8 * uint(i)))}}
	w16 := proc(e: []u8, o: int, v: u32) {e[o], e[o + 1] = u8(v), u8(v >> 8)}
	copy(e, "\x7fELF\x01\x01\x01")
	w16(e, 16, 2) // ET_EXEC
	w16(e, 18, 8) // EM_MIPS
	w32(e, 20, 1)
	w32(e, 24, LOAD_ENTRY)
	w32(e, 28, 0x34) // phoff
	w32(e, 32, 0x140) // shoff
	w16(e, 40, 52)
	w16(e, 42, 32)
	w16(e, 44, 1)
	w16(e, 46, 40)
	w16(e, 48, 4)
	w16(e, 50, 3) // .shstrtab
	w32(e, 0x34, 1) // PT_LOAD
	w32(e, 0x38, 0x100)
	w32(e, 0x3c, LOAD)
	w32(e, 0x44, 16)
	w32(e, 0x48, 32)
	for i in 0 ..< 24 {e[0x100 + i] = u8(i + 1)}
	names := "\x00.text\x00.extra\x00.shstrtab\x00"
	copy(e[0x120:], names)
	Sh :: struct {name, addr, off, size: u32}
	for sh, n in ([3]Sh{{1, LOAD, 0x100, 16}, {7, SECT, 0x110, 8}, {14, 0, 0x120, u32(len(names))}}) {
		o := 0x140 + (n + 1) * 40
		w32(e, o, sh.name)
		w32(e, o + 12, sh.addr)
		w32(e, o + 16, sh.off)
		w32(e, o + 20, sh.size)
	}
	return e
}

// One loadelf call; the reply's 4 words, over a buffer that held others.
loadelf_call :: proc(path, section: string) -> [4]u32 {
	buf: [0x200]u8
	w := ([^]u32)(&buf[0])
	for i in 0 ..< 4 {w[i] = 0xdeadbeef}
	copy(buf[8:], path)
	copy(buf[0x104:], section)
	if !iop.sif.servers[0x80000006](1, buf[:], len(buf)) {fail("fail: loadelf unhandled")}
	return {w[0], w[1], w[2], w[3]}
}

// RAM [a, a+n) all FILL: nothing was loaded there.
untouched :: proc(a, n: u32) -> bool {
	for b in mem.ram[a:][:n] {if b != FILL {return false}}
	return true
}

timer_test :: proc() {
	CUE :: mem.T_CUE
	CMPE :: mem.T_CMPE
	OVFE :: mem.T_OVFE
	ZRET :: mem.T_ZRET
	mode :: proc(n: u32) -> u32 {return mem.hw_reg(0x800 * n + 0x10)^}
	at :: proc(c: u64) {
		cpu.state.cycles = c
		mem.timer_events(c)
	}
	c0 := cpu.state.cycles
	mem.intc_stat = 0

	// Timer 0, bus clock (2 cycles a tick): compare at count 100.
	mem.timer_write(0, 0x00, 0)
	mem.timer_write(0, 0x20, 100)
	mem.timer_write(0, 0x10, CUE | CMPE)
	if mem.timer_next[0] != c0 + 200 {fail("fail: timer 0 compare at %d, want %d", mem.timer_next[0], c0 + 200)}
	if cpu.state.next_event > c0 + 200 {fail("fail: next_event %d past the timer's compare", cpu.state.next_event)}
	kernel.update_next_event()
	if cpu.state.next_event > c0 + 200 {fail("fail: update_next_event %d misses the timer", cpu.state.next_event)}
	at(c0 + 199)
	if mode(0) & mem.T_EQUF != 0 || mem.intc_stat != 0 {fail("fail: timer 0 compared a cycle early")}
	at(c0 + 200)
	if mode(0) & mem.T_EQUF == 0 {fail("fail: timer 0 compare set no flag")}
	if mem.intc_stat != 1 << 9 {fail("fail: timer 0 compare raised INTC %x", mem.intc_stat)}
	if mem.timer_count(0) != 100 {fail("fail: timer 0 count %d without ZRET, want 100", mem.timer_count(0))}
	// Written 0 the flag stays, written 1 it clears; the count carries on.
	mem.timer_write(0, 0x10, CUE | CMPE)
	if mode(0) & mem.T_EQUF == 0 {fail("fail: writing 0 cleared timer 0's flag")}
	mem.timer_write(0, 0x10, CUE | CMPE | mem.T_EQUF)
	if mode(0) & mem.T_EQUF != 0 {fail("fail: writing 1 left timer 0's flag")}
	if mem.timer_count(0) != 100 {fail("fail: a T_MODE write moved the count to %d", mem.timer_count(0))}

	// Timer 1, bus/16 (32 cycles a tick): overflow 16 ticks after 0xfff0.
	c1 := c0 + 200
	mem.intc_stat = 0
	mem.timer_write(1, 0x00, 0xfff0)
	mem.timer_write(1, 0x10, 1 | CUE | OVFE)
	if mem.timer_next[1] != c1 + 16 * 32 {fail("fail: timer 1 overflow at %d, want %d", mem.timer_next[1], c1 + 16 * 32)}
	at(c1 + 16 * 32)
	if mode(1) & mem.T_OVFF == 0 || mem.intc_stat != 1 << 10 {fail("fail: timer 1 overflow: mode %x INTC %x", mode(1), mem.intc_stat)}
	if mem.timer_count(1) != 0 {fail("fail: timer 1 count %d after overflow", mem.timer_count(1))}

	// Timer 2: ZRET at count 10 starts over from 0, and its second compare,
	// with the flag still set, raises no INTC.
	c2 := c1 + 16 * 32
	mem.intc_stat = 0
	mem.timer_write(2, 0x00, 0)
	mem.timer_write(2, 0x20, 10)
	mem.timer_write(2, 0x10, CUE | CMPE | ZRET)
	at(c2 + 20)
	if mode(2) & mem.T_EQUF == 0 || mem.intc_stat != 1 << 11 {fail("fail: timer 2 compare: mode %x INTC %x", mode(2), mem.intc_stat)}
	if mem.timer_count(2) != 0 {fail("fail: timer 2 count %d after ZRET, want 0", mem.timer_count(2))}
	if mem.timer_next[2] != c2 + 40 {fail("fail: timer 2 next compare at %d, want %d", mem.timer_next[2], c2 + 40)}
	mem.intc_stat = 0
	at(c2 + 40)
	if mem.intc_stat != 0 {fail("fail: timer 2 raised INTC with its flag set")}

	// Off again, flags cleared, for the tests after.
	for n in u32(0) ..< 3 {mem.timer_write(n, 0x10, mem.T_EQUF | mem.T_OVFF)}
	for t in mem.timer_next {if t != max(u64) {fail("fail: a stopped timer still has an event")}}
	mem.intc_stat, mem.intc_pending = 0, 0
	fmt.println("ok EE timers")
}

loadelf_test :: proc() {
	core.host_allocator = context.allocator // no snap_init here; the loader reads the file with it
	iop.sif_init()
	dir, err := os.make_directory_temp("", "ps_loadelf_test_*", context.allocator)
	if err != nil {fail("fail: temp dir: %v", err)}
	defer if os.remove_all(dir) != nil {fmt.eprintln("loadelf: temp dir left:", dir)}
	iop.disc_dir = dir
	put :: proc(dir, name: string, e: []u8) {
		if os.write_entire_file(fmt.tprintf("%s/%s", dir, name), e) != nil {fail("fail: write %s", name)}
	}
	le32_put :: proc(e: []u8, o: int, v: u32) {for i in 0 ..< 4 {e[o + i] = u8(v >> (8 * uint(i)))}}
	good := test_elf()
	put(dir, "GOOD.ELF", good)
	// Each bad one is the good one with a field changed.
	Bad :: struct {name: string, at: int, v: u32}
	bads := [?]Bad {
		{"NOELF.ELF", 0, 0}, // no magic
		{"MACHINE.ELF", 18, 3}, // e_machine EM_386
		{"LOW.ELF", 0x3c, 0x1000}, // below the kernel's 0x80000
		{"PASTRAM.ELF", 0x3c, mem.RAM_SIZE - 8}, // ends past main RAM
		{"PHOFF.ELF", 28, 0x10000}, // program headers past the file
	}
	for b in bads {
		e := make([]u8, len(good), context.temp_allocator)
		copy(e, good)
		le32_put(e, b.at, b.v)
		put(dir, b.name, e)
	}

	ram_fill :: proc() {
		for a in ([?]u32{0x1000, LOAD, SECT, mem.RAM_SIZE - 32}) {for &b in mem.ram[a:][:32] {b = FILL}}
	}
	ram_fill()
	r := loadelf_call("cdrom0:\\GOOD.ELF;1", "all")
	if r != ([4]u32{LOAD_ENTRY, 0, 0, 0}) {fail("fail: loadelf all replied %x", r)}
	for i in 0 ..< 16 {if mem.ram[LOAD + u32(i)] != u8(i + 1) {fail("fail: loadelf all: byte %d", i)}}
	if !untouched(LOAD + 16, 16) {fail("fail: loadelf all zeroed the memsz tail")}
	if !untouched(SECT, 32) {fail("fail: loadelf all loaded a section outside its segments")}

	ram_fill()
	r = loadelf_call("cdrom0:\\GOOD.ELF;1", ".extra")
	if r != ([4]u32{}) {fail("fail: loadelf .extra replied %x", r)}
	for i in 0 ..< 8 {if mem.ram[SECT + u32(i)] != u8(0x11 + i) {fail("fail: loadelf .extra: byte %d", i)}}
	if !untouched(SECT + 8, 24) || !untouched(LOAD, 32) {fail("fail: loadelf .extra loaded more than its section")}

	ram_fill()
	for b in bads {
		r = loadelf_call(fmt.tprintf("cdrom0:\\%s;1", b.name), "all")
		if r != ([4]u32{}) {fail("fail: loadelf %s replied %x", b.name, r)}
	}
	for c in ([?][2]string{{"cdrom0:\\NONE.ELF;1", "all"}, {"host:GOOD.ELF", "all"}, {"cdrom0:\\GOOD.ELF;1", ".nope"}}) {
		r = loadelf_call(c[0], c[1])
		if r != ([4]u32{}) {fail("fail: loadelf %s %s replied %x", c[0], c[1], r)}
	}
	if !untouched(0x1000, 32) || !untouched(LOAD, 32) || !untouched(SECT, 32) || !untouched(mem.RAM_SIZE - 32, 32) {
		fail("fail: a failed loadelf wrote RAM")
	}
	fmt.println("ok loadelf")
}

// SetupThread as retail: the program's sp 0x2a0 below the top, with only
// gp, sp, fp and ra written into the context frame there, and a stack of -1
// topping out 4 KiB below the end of memory; a negative heap size ends the
// heap at the stack.
setup_test :: proc() {
	FRAME :: 0x2a0
	GP :: 0x00123450
	ROOT :: 0x00100040
	SIZE :: 0x1000
	for top in ([2]u32{STACK + SIZE, mem.RAM_SIZE - 0x1000}) {
		stack: u32 = top == STACK + SIZE ? STACK : 0xffffffff
		frame := top - FRAME
		for &b in mem.ram[frame:][:FRAME] {b = FILL}
		cpu.reg(&cpu.state.r, 8).d[0] = ROOT
		if sp := u32(sys(0x3c, GP, stack, SIZE, 0)); sp != frame {fail("fail: SetupThread(%x) sp %x, want %x", stack, sp, frame)}
		want := [4]u32{GP, top - 0x20, top - 0x20, ROOT}
		for o in u32(0) ..< FRAME / 16 {
			at := frame + o * 16
			if o < 28 || o >= 32 {
				if !untouched(at, 16) {fail("fail: frame slot %d written", o)}
				continue
			}
			if got := mem.rd32(at); got != want[o - 28] {fail("fail: frame slot %d %x, want %x", o, got, want[o - 28])}
			if !untouched(at + 4, 12) {fail("fail: frame slot %d past its low word written", o)}
		}
		if end := u32(sys(0x3d, 0x00500000, 0xffffffff)); end != top - SIZE || u32(sys(0x3e)) != end {fail("fail: heap end %x, want the stack %x", end, top - SIZE)}
	}
	fmt.println("ok SetupThread")
}

// The boot program's arguments as SetupThread hands them over: argc 1 and
// argv[0] the BOOT2 value unchanged, device, backslash and `;1` kept.
boot_args_test :: proc() {
	ARGS :: PARAM + 0x400
	RAW :: "cdrom0:\\SLUS_123.45;1"
	kernel.exec_boot_args(RAW)
	sys(0x3c, 0, STACK, 0x1000, ARGS) // SetupThread
	if argc := mem.rd32(ARGS); argc != 1 {fail("fail: boot argc %d, want 1", argc)}
	if s, _ := kernel.guest_string(mem.rd32(ARGS + 4), 64); s != RAW {fail("fail: boot argv[0] %q, want %q", s, RAW)}
	fmt.println("ok boot arguments")
}

// SifSetDma (0x77) of one 0x1000-byte transfer, then SifDmaStat (0x76).
dma_stat_test :: proc() {
	LIST :: PARAM + 0x300
	for v, n in ([4]u32{PARAM, 0x40000, 0x1000, 0}) {mem.wr32(LIST + u32(n) * 4, v)}
	first := sys(0x77, LIST, 1)
	id := sys(0x77, LIST, 1)
	if id <= 0 || first <= 0 {fail("fail: SifSetDma returned %d, %d", first, id)}
	if st := sys(0x76, u32(id)); st < 0 {fail("fail: SifDmaStat %d right after the set, want >= 0", st)}
	if st := sys(0x76, u32(first)); st != -1 {fail("fail: SifDmaStat of an older id %d, want -1", st)}
	if st := sys(0x76, 0); st != -1 {fail("fail: SifDmaStat of id 0 %d, want -1", st)}
	cpu.state.cycles += 2 * 0x1000 * iop.SIF_DMA_CYCLES_PER_BYTE
	if st := sys(0x76, u32(id)); st != -1 {fail("fail: SifDmaStat %d after the transfer's cycles, want -1", st)}
	fmt.println("ok SifDmaStat")
}

// SetVSyncFlag (0x73): the next vblank start interrupt taken stores 1 through
// the flag pointer and the GS CSR through the other, once.
vsync_flag_test :: proc() {
	FLAG :: PARAM + 0x400
	CSR :: PARAM + 0x408
	MARK :: 0x1122334455667788
	vblank :: proc() {
		mem.intc_raise(mem.INTC_VBLANK_START)
		kernel.deliver_interrupts()
	}
	mark :: proc() {
		mem.wr64(FLAG, MARK)
		mem.wr64(CSR, MARK)
	}
	status, mask, csr := cpu.state.cop0[12], mem.intc_mask, mem.gs_csr
	mem.intc_pending = 0
	mem.gs_csr = 0x2008
	want := u64(0x551b2008)
	mark()
	sys(0x73, FLAG, CSR)
	if kernel.k.vsync_flag != FLAG || kernel.k.vsync_csr != CSR {fail("fail: SetVSyncFlag kept %x, %x", kernel.k.vsync_flag, kernel.k.vsync_csr)}

	// Not taken: masked in INTC_MASK, then interrupts off.
	cpu.state.cop0[12] |= 0x10001
	mem.intc_mask = 0
	vblank()
	mem.intc_mask = 1 << mem.INTC_VBLANK_START
	cpu.state.cop0[12] &~= 1
	vblank()
	if mem.rd64(FLAG) != MARK || mem.rd64(CSR) != MARK {fail("fail: a vblank not taken stored %x, %x", mem.rd64(FLAG), mem.rd64(CSR))}
	if kernel.k.vsync_flag != FLAG || kernel.k.vsync_csr != CSR {fail("fail: a vblank not taken cleared the pointers")}

	// The pointers are kernel state a snapshot holds: they come back with it.
	saved := kernel.k
	sys(0x73, 0, 0)
	kernel.k = saved

	// Taken: 32 bits of 1, 64 bits of CSR, both pointers cleared.
	cpu.state.cop0[12] |= 1
	mem.intc_pending = 0
	vblank()
	if got := mem.rd64(FLAG); got != MARK &~ 0xffffffff | 1 {fail("fail: the flag reads %x, want 32 bits of 1", got)}
	if got := mem.rd64(CSR); got != want {fail("fail: CSR stored as %x, want %x", got, want)}
	if kernel.k.vsync_flag != 0 || kernel.k.vsync_csr != 0 {fail("fail: pointers %x, %x after the vblank, want 0", kernel.k.vsync_flag, kernel.k.vsync_csr)}

	// A second vblank stores nothing.
	mark()
	vblank()
	if mem.rd64(FLAG) != MARK || mem.rd64(CSR) != MARK {fail("fail: the second vblank stored %x, %x", mem.rd64(FLAG), mem.rd64(CSR))}

	// No flag pointer: CSR is not stored.
	sys(0x73, 0, CSR)
	low := mem.rd64(0)
	vblank()
	if mem.rd64(CSR) != MARK {fail("fail: CSR stored with no flag pointer: %x", mem.rd64(CSR))}
	if mem.rd64(0) != low {fail("fail: a store through a null flag pointer")}

	// No CSR pointer: only the flag.
	sys(0x73, FLAG, 0)
	vblank()
	if mem.rd32(FLAG) != 1 || mem.rd64(CSR) != MARK || mem.rd64(0) != low {fail("fail: flag %x, CSR %x with no CSR pointer", mem.rd32(FLAG), mem.rd64(CSR))}
	if kernel.k.vsync_flag != 0 {fail("fail: flag pointer kept with no CSR pointer")}

	sys(0x73, 0, 0)
	mem.intc_pending = 0
	cpu.state.cop0[12], mem.intc_mask, mem.gs_csr = status, mask, csr
	fmt.println("ok SetVSyncFlag")
}

// SetVTLBRefillHandler (0x0d) takes causes 1-3, SetVCommonHandler (0x0e)
// causes 4-13; each returns the handler it stored, or 0 and stores nothing.
exc_handler_test :: proc() {
	FN :: 0x00140000
	for n in u32(0) ..= 15 {
		for sc in ([2]u32{0x0d, 0x0e}) {
			fn := FN + n * 0x10 + sc
			before := n <= kernel.EXC_LAST ? kernel.k.exc_handlers[n] : 0
			want: u32 = 0
			if sc == 0x0d && n >= 1 && n <= 3 || sc == 0x0e && n >= 4 && n <= 13 {want = fn}
			if got := sys(sc, n, fn); got != i64(want) {fail("fail: syscall %x cause %d returned %x, want %x", sc, n, got, want)}
			if n > kernel.EXC_LAST {continue}
			after := kernel.k.exc_handlers[n]
			if want != 0 && after != fn {fail("fail: syscall %x cause %d stored %x, want %x", sc, n, after, fn)}
			if want == 0 && after != before {fail("fail: syscall %x cause %d changed the table to %x", sc, n, after)}
		}
	}
	// A second call replaces the first, still returning the new handler.
	if got := sys(0x0e, 9, FN); got != FN || kernel.k.exc_handlers[9] != FN {fail("fail: replacing cause 9 returned %x", got)}
	fmt.println("ok exception handlers")
}

// EnableCache (0x61) sets Config's bits 16 and 17 by the mask's bits 0 and 1,
// DisableCache (0x62) clears them; the rest of Config and of the mask is left
// alone, and a thread not running reads the same Config when it next runs.
cache_test :: proc() {
	CONFIG :: 16
	ICE_DCE :: 3 << 16
	c := &cpu.state.cop0[CONFIG]
	c^ = 0x0440 // some other bits, which stay
	mem.wr32(PARAM + 4, ENTRY)
	mem.wr32(PARAM + 20, 100) // below the main thread: it does not run here
	parked := kernel.k.threads[sys(0x20, PARAM)]
	sys(0x22, u32(parked.id))
	sys(0x61, 0xfffffffe)
	if c^ != 0x0440 | 2 << 16 {fail("fail: EnableCache(2) left Config %x", c^)}
	sys(0x61, 1)
	if c^ != 0x0440 | ICE_DCE || sys(0x63, CONFIG) != i64(c^) {fail("fail: EnableCache(1) left Config %x", c^)}
	if parked.regs.cop0[CONFIG] != c^ {fail("fail: a parked thread's Config is %x, want %x", parked.regs.cop0[CONFIG], c^)}
	sys(0x62, 0xfffffffd)
	if c^ != 0x0440 | 2 << 16 {fail("fail: DisableCache(1) left Config %x", c^)}
	sys(0x62, 3)
	if c^ != 0x0440 || parked.regs.cop0[CONFIG] != c^ {fail("fail: DisableCache(3) left Config %x", c^)}
	sys(0x25, u32(parked.id))
	sys(0x21, u32(parked.id))
	c^ = 0
	fmt.println("ok EnableCache, DisableCache")
}

// An IOP reset to `path`, a packet SifSetDma (0x77) sends to the IOP's
// command buffer, then LOADFILE's version handshake (fno 255).
// An instruction-cache FlushCache (modes 2 and 3) with the functions' first
// words as booted keeps the table, whatever else in the range changed: a
// word past a function's first, a word no function holds. With a first
// word changed (code loaded over the program, no exec) it turns the table
// off, and a later flush with the word back does not turn it on. A
// data-cache flush (modes 0 and 1) checks nothing. The state is the
// kernel's, so a copy of it brings the table back as it was.
flush_text_test :: proc() {
	e := &kernel.k.exec
	saved := kernel.k
	sys(0x64, 2)
	sys(0x68, 3)
	if e.text_off || cpu.lookup(EXEC) == nil {fail("fail: FlushCache turned the table off with the text unchanged")}
	mem.wr32(PATCH, 1)
	mem.wr32(ENTRY + 0xfc, 1)
	sys(0x64, 2)
	sys(0x68, 3)
	if e.text_off || cpu.lookup(EXEC) == nil {fail("fail: FlushCache turned the table off for a word that starts no function")}
	mem.wr32(PATCH, 0)
	mem.wr32(ENTRY + 0xfc, 0)
	was := mem.rd32(EXEC)
	mem.wr32(EXEC, was + 1)
	sys(0x64, 0)
	sys(0x68, 1)
	if e.text_off || cpu.lookup(EXEC) == nil {fail("fail: a data-cache FlushCache turned the table off")}
	sys(0x64, 2)
	if !e.text_off {fail("fail: FlushCache did not mark the text changed")}
	if cpu.lookup(EXEC) != nil {fail("fail: FlushCache left the table on with the text changed")}
	off := kernel.k
	mem.wr32(EXEC, was)
	sys(0x68, 3)
	if !e.text_off || cpu.lookup(EXEC) != nil {fail("fail: a later FlushCache turned the table back on")}
	// As a snapshot's load does (kernel_snap): the table follows text_off.
	kernel.k = saved
	cpu.dispatch_set(!e.text_off)
	if e.text_off || cpu.lookup(EXEC) == nil {fail("fail: the state from before the flush left the table off")}
	kernel.k = off
	cpu.dispatch_set(!e.text_off)
	if !e.text_off || cpu.lookup(EXEC) != nil {fail("fail: the state from after the flush left the table on")}
	kernel.k = saved
	cpu.dispatch_set(!e.text_off)
	fmt.println("ok FlushCache text check")
}
reset_version :: proc(path: string) -> (loadfile, fileio: string) {
	LIST :: PARAM + 0x300
	PKT :: PARAM + 0x400
	for &b in mem.ram_slice(PKT, 0x100) {b = 0}
	mem.wr32(PKT + 8, iop.SIF_CMD_RESET)
	copy(mem.ram_slice(PKT + 24, 0x100 - 24), path)
	for v, n in ([4]u32{PKT, iop.IOP_CMDBUF, 0x100, 0}) {mem.wr32(LIST + u32(n) * 4, v)}
	if sys(0x77, LIST, 1) <= 0 {fail("fail: SifSetDma of the reset failed")}
	buf: [16]u8
	if !iop.sif.servers[0x80000006](255, buf[:], 4) {fail("fail: loadfile fno 255 unhandled")}
	loadfile = strings.clone(string(buf[:4]), context.temp_allocator)
	buf = {}
	if !iop.sif.servers[0x80000001](255, buf[:], 8) {fail("fail: fileio fno 255 unhandled")}
	fileio = strings.clone(string(buf[:4]), context.temp_allocator)
	return
}

// IOPRP images built here: a ROMDIR table of RESET, ROMDIR, a placeholder
// module, LOADFILE and FILEIO, whose bytes are placeholders around the
// version (FILEIO's after a space-padded name, as IOPRP 2.55's).
loadfile_version_test :: proc() {
	dir, err := os.make_directory_temp("", "ps_ioprp_test_*", context.allocator)
	if err != nil {fail("fail: temp dir: %v", err)}
	defer if os.remove_all(dir) != nil {fmt.eprintln("ioprp: temp dir left:", dir)}
	iop.disc_dir = dir
	image :: proc(dir, name: string, loadfile, fileio: []u8) {
		Entry :: struct {name: string, size: int}
		entries := [?]Entry{{"RESET", 0}, {"ROMDIR", 6 * 16}, {"OTHER", 0x23}, {"LOADFILE", len(loadfile)}, {"FILEIO", len(fileio)}}
		img: [dynamic]u8
		defer delete(img)
		for e in entries {
			row: [16]u8
			copy(row[:10], e.name)
			(^u32)(&row[12])^ = u32(e.size)
			append(&img, ..row[:])
		}
		append(&img, ..make([]u8, 16, context.temp_allocator)) // the zero name ending the table
		other := make([]u8, 0x30, context.temp_allocator) // 0x23 bytes, aligned
		for &b in other[:0x23] {b = 0xee}
		append(&img, ..other)
		append(&img, ..loadfile)
		append(&img, ..fileio)
		if os.write_entire_file(fmt.tprintf("%s/%s", dir, name), img[:]) != nil {fail("fail: write %s", name)}
	}
	with: [dynamic]u8
	defer delete(with)
	append(&with, ..make([]u8, 0x40, context.temp_allocator))
	append(&with, "PsIIloadfile3210")
	append(&with, ..make([]u8, 0x10, context.temp_allocator))
	fio := make([]u8, 0x30, context.temp_allocator)
	copy(fio[0x10:], "PsIIfileio  2550")
	image(dir, "NEW.IMG", with[:], fio)
	without := make([]u8, 0x50, context.temp_allocator)
	copy(without[0x40:], "PsIIloadfileXY")
	fio_without := make([]u8, 0x20, context.temp_allocator)
	copy(fio_without[0x10:], "PsIIfileio  25")
	image(dir, "OLD.IMG", without, fio_without)

	Case :: struct {path, loadfile, fileio: string}
	cases := [?]Case {
		{"rom0:UDNL cdrom0:\\NEW.IMG;1", "3210", "2550"},
		{"", "3000", "3000"}, // no image: rom0's modules again
		{"rom0:UDNL cdrom0:\\NEW.IMG;1", "3210", "2550"},
		{"rom0:UDNL cdrom0:\\OLD.IMG;1", "3000", "3000"}, // no version after the marker
		{"rom0:UDNL cdrom0:\\NONE.IMG;1", "3000", "3000"},
	}
	for c in cases {
		lf, fio := reset_version(c.path)
		if lf != c.loadfile || fio != c.fileio {
			fail("fail: versions after reset %q are %q %q, want %q %q", c.path, lf, fio, c.loadfile, c.fileio)
		}
	}
	fmt.println("ok LOADFILE and FILEIO versions")
}

// exec_boot with a packed executable's code (mem.unpacked_code): code that
// starts past the recompiled range (a blob compiled without it) leaves the
// hash RAM's, and code that starts inside it and runs past its end counts
// for the part inside, as if the stub had written it.
exec_boot_packed :: proc() {
	h0 := kernel.k.exec.text_hash
	code := [16]u8{0 ..< 16 = 0xaa}
	mem.unpacked_code = code[:]
	mem.unpacked_at = ENTRY + 0x1000
	kernel.exec_boot()
	if kernel.k.exec.text_hash != h0 {fail("fail: packed code past the range changed the text hash")}
	mem.unpacked_at = ENTRY + 0xf8
	kernel.exec_boot()
	h1 := kernel.k.exec.text_hash
	if h1 == h0 {fail("fail: packed code inside the range left the text hash")}
	mem.unpacked_code = nil
	keep: [8]u8
	copy(keep[:], mem.ram[ENTRY + 0xf8:][:8])
	copy(mem.ram[ENTRY + 0xf8:], code[:8])
	kernel.exec_boot()
	if kernel.k.exec.text_hash != h1 {fail("fail: packed code is not hashed as RAM that holds it")}
	copy(mem.ram[ENTRY + 0xf8:], keep[:])
	kernel.exec_boot()
	if kernel.k.exec.text_hash != h0 {fail("fail: the text hash did not come back")}
	fmt.println("ok exec_boot packed")
}

fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprintfln(format, ..args)
	os.exit(1)
}

// CreateSema and DeleteSema 10k times: a deleted Sema is reused, zeroed,
// so the heap's block count and bytes stay flat and the id stays the
// lowest free one.
SEMA_LOOPS :: 10_000

sema_reuse :: proc() {
	track: mem_t.Tracking_Allocator
	mem_t.tracking_allocator_init(&track, context.allocator)
	defer mem_t.tracking_allocator_destroy(&track)
	context.allocator = mem_t.tracking_allocator(&track)
	mem.wr32(PARAM + 4, 3) // max_count
	mem.wr32(PARAM + 8, 1) // init_count
	first := sys(0x40, PARAM)
	if first <= 0 {fail("fail: CreateSema returned %d", first)}
	if sys(0x41, u32(first)) != first {fail("fail: DeleteSema %d", first)}
	live, bytes := len(track.allocation_map), track.current_memory_allocated
	for i in 0 ..< SEMA_LOOPS {
		id := sys(0x40, PARAM)
		if id != first {fail("fail: sema loop %d got id %d, want %d", i, id, first)}
		s := kernel.sema(i32(id))
		if s.waiters != 0 || s.count != 1 || s.max != 3 {fail("fail: sema loop %d reused unzeroed: waiters %d count %d max %d", i, s.waiters, s.count, s.max)}
		s.waiters = 7 // a stale field the next create must clear
		s.count = 2
		if sys(0x41, u32(id)) != id {fail("fail: sema loop %d DeleteSema", i)}
	}
	n, b := len(track.allocation_map), track.current_memory_allocated
	if n != live || b != bytes {fail("fail: sema heap grew: %d blocks %d bytes, was %d %d", n, b, live, bytes)}
	fmt.println("ok sema-reuse", SEMA_LOOPS, "semas, id", first, "blocks", n, "bytes", b)
}

// The ROM's rarer calls: each returns, and what one stores another reads.
rom_calls :: proc() {
	OUT :: PARAM + 0x100
	want :: proc(got, v: i64, what: string) {
		if got != v {fail("fail: %s gave %d, want %d", what, got, v)}
	}
	// ResetEE, whose resets are writes to the units' registers.
	@(static) resets: [dynamic]u32
	saved, saved_vu := mem.hw_write, mem.vu_mem_addr
	mem.vu_mem_addr = proc(a: u32) -> rawptr {return nil}
	mem.hw_write = proc(a: u32, v: u64, size: int) {if v != 0 {append(&resets, a)}}
	sys(0x01, 0x7f)
	mem.hw_write, mem.vu_mem_addr = saved, saved_vu
	if fmt.tprint(resets) != fmt.tprint([]u32{0x10003c10, 0x10003000, 0x10003810, 0x10002010}) {fail("fail: ResetEE wrote %v", resets)}
	want(sys(0x0a, 3, 0x100000), 3, "AddSbusIntcHandler")
	want(sys(0x0a, 3, 0x100000), -1, "AddSbusIntcHandler of a cause that has one")
	want(sys(0x0a, 16, 0x100000), -1, "AddSbusIntcHandler of no cause")
	want(sys(0x0b, 3), 3, "RemoveSbusIntcHandler")
	want(sys(0x0a, 3, 0x100000), 3, "AddSbusIntcHandler after it")
	sys(0x0b, 3)
	mem.wr32(PARAM + 4, 1)
	mem.wr32(PARAM + 8, 0)
	id := sys(0x40, PARAM) // CreateSema
	want(sys(0x47, u32(id), OUT), id, "ReferSemaStatus")
	want(sys(0x49, u32(id)), id, "iDeleteSema")
	want(sys(0x47, u32(id), OUT), -408, "ReferSemaStatus of a deleted one")
	for set, i in ([2]u32{0x4e, 0x4f}) { // SetGsHParam, SetGsVParam
		b := u32(i) * 16
		sys(set, b + 1, b + 2, b + 3, b + 4)
	}
	for get, i in ([2]u32{0x4c, 0x4d}) {
		sys(get, OUT, OUT + 4, OUT + 8, OUT + 12)
		for j in u32(0) ..< 4 {want(i64(mem.rd32(OUT + 4 * j)), i64(u32(i) * 16 + j + 1), "GetGsParam")}
	}
	old := sys(0x63, 16) // GetCop0(Config)
	want(sys(0x60, 2), old, "KSeg0")
	want(sys(0x63, 16), old &~ 7 | 2, "Config after KSeg0")
	want(sys(0x66, u32(old)), old &~ 7 | 2, "CpuConfig")
	want(sys(0x63, 16), old, "Config after CpuConfig")
	mem.wr32(OUT, 9)
	cpu.reg(&cpu.state.r, 8).d[0] = OUT + 12
	sys(0x80, 2, OUT, OUT + 4, OUT + 8) // _GetGsDxDyOffset
	want(i64(mem.rd32(OUT)), 0, "_GetGsDxDyOffset")
	want(sys(0x82), 0, "_InitTLB")
	// One not implemented is a gap, and the program goes on.
	key := core.Compat_Key{.Syscall, 0x72, 0}
	n := core.compat.calls[key].n
	want(sys(0x72, 1), 0, "SetPgifHandler")
	want(i64(core.compat.calls[key].n - n), 1, "SetPgifHandler's compat rows")
	fmt.println("ok rom calls")
}

main :: proc() {
	mem.mem_init()
	kernel.kernel_init()
	main_t := kernel.k.threads[1]
	main_t.co = &core.co_main_thread
	main_t.prio = 64
	cpu.text_range(ENTRY, ENTRY + 0x100)
	cpu.register(ENTRY, worker)
	cpu.register(IDLER, idler)
	cpu.register(ALARM, alarm)
	cpu.register(EXEC, exec_prog)
	cpu.register(EXITER, exiter)
	cpu.register(REVIVER, reviver)
	cpu.interp_hook = exec_interp
	kernel.exec_boot()
	exec_boot_packed()
	rom_calls()
	sema_reuse()

	mem.wr32(PARAM + 4, ENTRY)
	mem.wr32(PARAM + 8, STACK)
	mem.wr32(PARAM + 12, 0x1000)
	mem.wr32(PARAM + 20, 1) // runs ahead of the main thread
	first: i64 = -1
	for i in 0 ..< LOOPS {
		id := sys(0x20, PARAM) // CreateThread
		if id <= 0 {fail("fail: CreateThread returned %d on loop %d", id, i)}
		if first < 0 {first = id}
		if id != first {fail("fail: loop %d got id %d, want %d", i, id, first)}
		sys(0x22, u32(id)) // StartThread: the worker runs and deletes itself
		if kernel.k.threads[id] != nil {fail("fail: thread %d still allocated", id)}
	}
	if ran != LOOPS {fail("fail: worker ran %d times, want %d", ran, LOOPS)}
	if kernel.k.dead != nil {fail("fail: deleted thread not freed")}
	fmt.println("ok exit-delete", LOOPS, "threads, id", first)

	// The main thread sleeps, leaving the idler as the only thread, and the
	// slot it frees is reused at once.
	mem.wr32(PARAM + 4, IDLER)
	mem.wr32(PARAM + 20, 100) // runs only once the main thread sleeps
	ran = 0
	for i in 0 ..< 3 {
		id := sys(0x20, PARAM)
		if id != first {fail("fail: idle loop %d got id %d, want %d", i, id, first)}
		sys(0x22, u32(id))
		if ran != i {fail("fail: idler ran before the main thread slept")}
		// SleepThread: the alarm wakes us, and it returns our id.
		if r := sys(0x32); r != i64(main_t.id) {fail("fail: SleepThread woken returned %d, want %d", r, main_t.id)}
		if ran != i + 1 {fail("fail: idler ran %d times, want %d", ran, i + 1)}
		if kernel.k.threads[id] != nil {fail("fail: idler %d still allocated", id)}
		if kernel.k.dead != nil {fail("fail: idler not freed after the main thread resumed")}
	}
	fmt.println("ok exit-delete while idle")

	// A wakeup the running thread gets from an interrupt is pending: the
	// next SleepThread uses it up and returns the id at once.
	cpu.in_interrupt = true
	sys(transmute(u32)i32(-0x34), u32(main_t.id)) // iWakeupThread(main)
	cpu.in_interrupt = false
	if main_t.wakeups != 1 {fail("fail: iWakeupThread of the running thread left %d wakeups, want 1", main_t.wakeups)}
	if r := sys(0x32); r != i64(main_t.id) || main_t.wakeups != 0 {
		fail("fail: SleepThread with a wakeup pending returned %d (wakeups %d), want %d", r, main_t.wakeups, main_t.id)
	}
	fmt.println("ok SleepThread returns the id")

	thread_end_test()

	// _print: the format in a0, then a1-a3 and t0-t3.
	FMT :: PARAM + 0x100
	STR :: PARAM + 0x200
	f := "%s %d %u %08x %-3c| %lx %% %X %d\n"
	copy(mem.ram_slice(FMT, u32(len(f)) + 1), f)
	copy(mem.ram_slice(STR, 4), "ab\x00\x00")
	args := [7]u64{STR, u64(transmute(u32)i32(-5)), 0xffffffff, 0xbeef, 'z', 0x123456789, 0xabc}
	for v, n in args {cpu.reg(&cpu.state.r, 5 + n).d[0] = v}
	want := "ab -5 4294967295 0000beef z  | 123456789 % ABC ?\n"
	if got := kernel.print_format(f, 5); got != want {fail("fail: _print gave %q, want %q", got, want)}
	// The guest controls the format: widths clamp, %n and unknown
	// conversions are copied out, and a pointer past RAM prints `?`.
	f = "%99999d|%s|%.1s|%n|%q"
	args = {7, 0x0f000000, STR, 0, 0, 0, 0}
	for v, n in args {cpu.reg(&cpu.state.r, 5 + n).d[0] = v}
	want = fmt.tprintf("%64d|?|a|%%n|%%q", 7)
	if got := kernel.print_format(f, 5); got != want {fail("fail: _print gave %q, want %q", got, want)}
	sys(0x75, FMT) // must print, not stop the run
	sys(0x75, 0x0f000000) // a format past RAM prints `?`
	fmt.println("ok _print")

	timer_test()
	loadelf_test()
	setup_test()
	boot_args_test()
	dma_stat_test()
	exc_handler_test()
	cache_test()
	flush_text_test()
	vsync_flag_test()
	loadfile_version_test()
	osd_config_test()
	video_test()

	// ExecPS2 frees the coroutine the program ran on, so it is not the host's.
	main_t.co = core.co_create(proc(_: rawptr) {exec_prog()}, nil)
	core.co_switch(main_t.co)
	fail("fail: the program's coroutine returned")
}

// SetGsCrt moves the vblanks, the scan line clocks and the sound of a vblank
// between NTSC's rate and PAL's, both ways, asked for in a field and in a
// blank; NTSC to NTSC leaves every edge where it was.
video_test :: proc() {
	k := &kernel.k
	NTSC, PAL := cpu.VIDEO_NTSC, cpu.VIDEO_PAL
	saved := k.intc
	k.intc = nil // no handler of an earlier test runs in the frames below
	defer k.intc = saved
	// To the next edge, vblank start or end, and past its events.
	edge :: proc() -> (at: u64, start: bool) {
		k := &kernel.k
		at, start = min(k.vblank_start, k.vblank_end), k.vblank_start < k.vblank_end
		cpu.state.cycles = at
		kernel.run_events()
		return
	}
	// Ten frames' starts a frame apart, each a blank before its end, and each
	// vblank's sound its own frame's.
	frames :: proc(v: cpu.Video, what: string) {
		for {if _, start := edge(); !start {break}} // to an end
		last: u64
		for i in 0 ..< 10 {
			s, ok := edge()
			from, to := kernel.mix_span()
			e, is_start := edge()
			if !ok || is_start || e - s != v.blank {fail("fail: %s: blank of %d cycles, want %d", what, e - s, v.blank)}
			if i > 0 && s - last != v.frame {fail("fail: %s: frame of %d cycles, want %d", what, s - last, v.frame)}
			if from != to || to != e {fail("fail: %s: sound mixed to %d, want %d", what, from, e)}
			last = s
		}
	}
	frames(NTSC, "NTSC at boot")
	s0, e0 := k.vblank_start, k.vblank_end
	sys(0x02, 1, 2, 1)
	if k.vblank_start != s0 || k.vblank_end != e0 || cpu.video != NTSC {fail("fail: SetGsCrt NTSC on NTSC moved the schedule")}

	// Timer 3 counts lines and keeps its count at the switch.
	mem.timer_write(3, 0x10, 0x83)
	mem.timer_write(3, 0x00, 0)
	cpu.state.cycles += 10 * NTSC.line
	sys(0x02, 1, 3, 1)
	if n := mem.timer_count(3); n != 10 {fail("fail: %d lines counted as SetGsCrt went to PAL, want 10", n)}
	cpu.state.cycles += 5 * PAL.line
	if n := mem.timer_count(3); n != 15 {fail("fail: %d lines counted after 5 PAL ones, want 15", n)}
	if PAL.frame * 50 != cpu.EE_CLOCK {fail("fail: PAL is not 50 Hz")}
	frames(PAL, "PAL from a field")
	if _, start := edge(); !start {fail("fail: no vblank start")}
	end := k.vblank_end
	sys(0x02, 1, 0x50, 0) // 480p, in the blank
	if k.vblank_end != end {fail("fail: a mode set in the blank moved its end")}
	frames(NTSC, "480p from a blank")
	edge()
	sys(0x02, 0, 0x53, 0)
	frames(PAL, "576p from a blank")
	sys(0x02, 1, 2, 1)
	frames(NTSC, "NTSC from PAL")

	// SMODE2: INT and FFMD as asked, in any mode, what it held gone; a
	// program's own write after the call stands until the next.
	smode2 := (^u64)(&mem.gsregs[0x20])
	for c in ([?][4]u32{{1, 2, 1, 3}, {1, 2, 0, 1}, {0, 2, 1, 2}, {0, 0x50, 0, 0}, {1, 3, 1, 3}, {1, 0x51, 0, 1}, {1, 2, 1, 3}}) {
		smode2^ = 0xf
		sys(0x02, c[0], c[1], c[2])
		if smode2^ != u64(c[3]) {fail("fail: SetGsCrt(%d, %x, %d): SMODE2 %x, want %x", c[0], c[1], c[2], smode2^, c[3])}
	}
	fmt.println("ok PAL and NTSC timing")
}

// libscf's sceScfGetLanguage: (param >> 16) & 0x1f when the version (bits
// 13-15) is not 0, else the japLanguage bit 4. Both say English (1) at boot.
// The timezone (bits 21-31, signed) is 540, which libscf's local time takes
// back off. Config2 holds what a Set wrote; a range past 0x80 is cut there,
// and a size whose sum with the offset wraps copies nothing.
osd_config_test :: proc() {
	sys(0x4b, PARAM)
	param := mem.rd32(PARAM)
	if (param >> 13) & 7 == 0 || (param >> 16) & 0x1f != 1 || (param >> 4) & 1 != 1 {
		fail("fail: GetOsdConfigParam %x, want version != 0, language 1, japLanguage 1", param)
	}
	if tz := i32(param) >> 21; tz != 540 {fail("fail: GetOsdConfigParam timezone %d, want 540", tz)}
	saved := param
	mem.wr32(PARAM, 0x12345678)
	sys(0x4a, PARAM)
	mem.wr32(PARAM, 0)
	sys(0x4b, PARAM)
	if got := mem.rd32(PARAM); got != 0x12345678 {fail("fail: GetOsdConfigParam %x after a Set of 12345678", got)}
	mem.wr32(PARAM, saved)
	sys(0x4a, PARAM)

	for i in u32(0) ..< 4 {mem.wr8(PARAM + i, u8(0xa0 + i))}
	sys(0x6e, PARAM, 2, 1) // bytes 1 and 2
	sys(0x6e, PARAM, 4, 0x7e) // only 0x7e and 0x7f: cut at the end
	sys(0x6e, PARAM, 4, 0x90) // past the end: nothing
	for i in u32(0) ..< 8 {mem.wr8(PARAM + i, 0xff)}
	sys(0x6f, PARAM, 4, 0)
	if got := mem.rd32(PARAM); got != 0x00a1a000 {fail("fail: Config2 bytes 0-3 %08x, want 00a1a000", got)}
	sys(0x6f, PARAM + 4, 4, 0x7e)
	if got := mem.rd32(PARAM + 4); got != 0xffffa1a0 {fail("fail: Config2 bytes 7e-7f %08x, want a1a0 below ffff", got)}
	for i in u32(0) ..< 4 {mem.wr8(PARAM + i, u8(0xb0 + i))}
	sys(0x6e, PARAM, 0xfffffff0, 0x20) // size + offset wraps: nothing
	mem.wr32(PARAM + 8, 0xffffffff)
	sys(0x6f, PARAM + 8, 4, 0x20)
	if got := mem.rd32(PARAM + 8); got != 0 {fail("fail: Config2 bytes 20-23 %08x after a wrapping Set, want 0", got)}
	sys(0x6e, PARAM, 1, 0x20)
	mem.wr32(PARAM + 12, 0xffffffff)
	sys(0x6f, PARAM + 12, 0xfffffff0, 0x20) // wraps: nothing
	if got := mem.rd32(PARAM + 12); got != 0xffffffff {fail("fail: a wrapping Get of Config2 wrote %08x", got)}
	kernel.k.osd_config2 = {}
	fmt.println("ok OsdConfigParam, OsdConfigParam2")
}
