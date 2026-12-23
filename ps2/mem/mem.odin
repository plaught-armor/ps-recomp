// EE address space: 32MB main RAM with its uncached mirrors, the 16KB
// scratchpad, VU memory, and the hardware registers (hw.odin, dispatched by
// bus.odin in package ps2).
//
// RAM accesses below 32MB take the inlined fast path; everything else goes
// through `slow_addr` or the register handlers.
package ps2_mem

import "base:intrinsics"
import "ps:core"
import cpu "../cpu"

RAM_SIZE :: 32 << 20
SPR_BASE :: 0x70000000
SPR_SIZE :: 16 << 10

ram: []u8
// The scratchpad: spr_mem, or with core.FASTMEM its page of the fastmem
// window at SPR_BASE (spr_map), where native loads reach it as RAM.
spr: ^[SPR_SIZE]u8 = &spr_mem
@(private)
spr_mem: [SPR_SIZE]u8

// Base of `ram` and the bound below which an address is plain RAM, for the
// fast path each recompiled file inlines (FAST_HELPERS in tools/recomp). The
// bound is 0 while WATCH is active so every access reaches the watch check
// here.
ram_base: [^]u8
fast_lim: u32

// WATCH: stores to [watch_lo, watch_lo+watch_len) call `trace_store`.
watch_lo, watch_len: u32 // watch_len 0: no watch
watch_on: u8 // 1 while watch_len is not 0: the one byte native code tests

// Set while the spin skip (ps2/spin.odin) has its probe armed: every store
// then compares the value it writes with the one in memory (spin_store).
// watch_on is set and fast_lim 0 meanwhile, so native and recompiled stores
// all come here.
spin_armed: bool

// Code pages: a byte per 4 KiB page of RAM, set (armed) while learned code
// whose words were compared against RAM lies in it (ps2/learned.odin). A
// write to an armed page clears it and moves code_writes, so a function
// compared at the current code_writes still has its words in RAM. Every
// way into RAM but a native store, which tests the byte itself (native_ram
// pages), comes through code_write: store, wr128, ram_slice, and the host
// code that writes ram directly. Host state, outside snapshots: a load
// clears them all (code_write_all).
CODE_PAGE_SHIFT :: 12
code_pages: [RAM_SIZE >> CODE_PAGE_SHIFT]u8
code_writes: u32 = 1
// Per page, the code_writes a write that cleared its armed byte moved it
// to, 0 never; code_all_gen, the code_writes code_write_all last moved it
// to. A function whose words compared equal at code_writes c, its pages
// armed then, still has them in RAM while code_all_gen <= c and every page
// it covers has gen <= c (code_kept): a write that clears a page's byte
// sets its gen above c, and one to a page not armed changes no code
// compared there. So a write to one armed page compares again only the
// functions on it, not every one. code_wrapped: code_writes went past
// max(u32) and started over, so a gen set since can lie below a count a
// function compared equal at before; code_kept holds for none from then
// on, and every lookup compares, as without the gens. Host state, as
// code_pages.
code_gens: [RAM_SIZE >> CODE_PAGE_SHIFT]u32
code_all_gen: u32 = 1
code_wrapped: bool

// A write of n bytes at RAM offset p: clears the armed pages it covers,
// moving code_writes when one was armed and setting those pages' gens to
// it. The span is clipped to RAM.
code_write :: proc "contextless" (p, n: u32) #no_bounds_check {
	if n == 0 || p >= RAM_SIZE {return}
	last := min(u64(p) + u64(n), RAM_SIZE) - 1
	hit: u8
	for i in p >> CODE_PAGE_SHIFT ..= u32(last) >> CODE_PAGE_SHIFT {
		if code_pages[i] != 0 {code_gens[i] = code_writes + 1}
		hit |= code_pages[i]
		code_pages[i] = 0
	}
	if hit != 0 {code_bump()}
}

// RAM changed wholesale (a snapshot load, a program load): no page is armed.
code_write_all :: proc "contextless" () {
	code_pages = {}
	code_bump()
	code_all_gen = code_writes
}

// Moves code_writes on, past 0 (never compared) when it starts over.
@(private)
code_bump :: proc "contextless" () {
	code_writes += 1
	if code_writes == 0 {code_writes, code_wrapped = 1, true}
}

// Whether RAM still holds the words [p, p+n) held when they compared equal
// at code_writes c, their pages armed then: no write cleared one of those
// pages, nor all of them, since. False for c 0 (never compared equal). One
// load per 4 KiB page of the span, where a compare reads all its n bytes.
code_kept :: proc "contextless" (p, n, c: u32) -> bool #no_bounds_check {
	if c == 0 || code_wrapped || code_all_gen > c || n == 0 || p >= RAM_SIZE {return false}
	last := min(u64(p) + u64(n), RAM_SIZE) - 1
	for i in p >> CODE_PAGE_SHIFT ..= u32(last) >> CODE_PAGE_SHIFT {
		if code_gens[i] > c {return false}
	}
	return true
}

// Arms the pages of RAM [p, p+n), learned code whose words were just
// compared there.
code_arm :: proc "contextless" (p, n: u32) #no_bounds_check {
	if n == 0 || p >= RAM_SIZE {return}
	last := min(u64(p) + u64(n), RAM_SIZE) - 1
	for i in p >> CODE_PAGE_SHIFT ..= u32(last) >> CODE_PAGE_SHIFT {code_pages[i] = 1}
}

// A store of n bytes at guest address a that slow_addr resolved: marks it
// when it is in RAM through a mirror.
@(private)
code_store_slow :: #force_inline proc "contextless" (a, n: u32) {
	switch a >> 28 {
	case 0x0, 0x2, 0x3, 0x8, 0xa:
		p := a & 0x0fffffff
		if p < RAM_SIZE {code_write(p, n)}
	}
}

// Handlers in the packages above this one, set by package ps2 at init.
hw_read: proc(a: u32, size: int) -> u64
hw_write: proc(a: u32, v: u64, size: int)
hw_read128: proc(a: u32) -> u128
hw_write128: proc(a: u32, v: u128)
vu_mem_addr: proc(a: u32) -> rawptr
trace_store: proc(a: u32, v: u128)

// Zeroed RAM. With core.FASTMEM RAM is the fastmem window's first 32 MB,
// so native code reads it at the guest address (core/fastmem.odin); a
// second call zeroes the same pages and registers them no second time.
mem_init :: proc() {
	when core.FASTMEM {
		fresh := ram == nil
		ram = core.fastmem_map(0, RAM_SIZE)
		if fresh {core.snap_area_add(ram, "ee.ram")}
		spr_map()
	} else {
		ram = core.snap_area(RAM_SIZE, "ee.ram")
	}
	ram_base = raw_data(ram)
	fast_lim = RAM_SIZE
}

// Move the scratchpad into the fastmem window, once, before anything
// registers or reads it (mem_snap runs ahead of mem_init).
@(private)
spr_map :: proc() {
	when core.FASTMEM {
		if spr == &spr_mem {spr = (^[SPR_SIZE]u8)(raw_data(core.fastmem_map(SPR_BASE, SPR_SIZE)))}
	}
}

// Host pointer for a guest address that is plain memory, or nil for a
// register.
slow_addr :: proc(a: u32) -> rawptr {
	switch a >> 28 {
	case 0x0, 0x2, 0x3, 0x8, 0xa:
		p := a & 0x0fffffff
		if p < RAM_SIZE {#no_bounds_check return &ram[p]}
		// The mod region (mod_ram.odin); empty with no mods.
		if p - MOD_BASE < u32(len(mod_ram)) {#no_bounds_check return &mod_ram[p - MOD_BASE]}
	case 0x7:
		// The test keeps the index in range, so it is not checked again.
		if a - SPR_BASE < SPR_SIZE {#no_bounds_check return &spr[a - SPR_BASE]}
	case 0x1:
		return vu_mem_addr(a)
	}
	return nil
}

// load, store, rd128 and wr128 index ram only below RAM_SIZE, its length,
// so they run without bounds checks. As before, a wide access in the last
// bytes of RAM is not caught.
@(private)
load :: #force_inline proc(a: u32, $T: typeid) -> T #no_bounds_check {
	if a < RAM_SIZE {
		return intrinsics.unaligned_load((^T)(&ram[a]))
	}
	if p := slow_addr(a); p != nil {
		return intrinsics.unaligned_load((^T)(p))
	}
	if !spin_clean_read(a) {cpu.spin_dirty |= cpu.SPIN_SIDE}
	return T(hw_read(a, size_of(T)))
}

// A register read is a side effect to the spin probe, but these: reading
// one changes nothing, the value read lands in the state the probe
// compares, and only an event (run_events) or an EE write changes it.
// INTC_STAT; the CHCR of each DMA channel but the IPU's two, whose read
// pumps the IPU; and D_STAT, whose read pumps the IPU too, so hw_read
// marks that read itself when the pump has work. GS_CSR too: vblank and a
// held FINISH set its bits in events, a packet's SIGNAL or FINISH inside the
// EE's own store that feeds it.
@(private)
spin_clean_read :: #force_inline proc(a: u32) -> bool {
	switch (a & 0x1fffffff) &~ 3 {
	case INTC_STAT, D_STAT, GS_CSR, 0x10008000, 0x10009000, 0x1000a000, 0x1000c000, 0x1000c400, 0x1000c800, 0x1000d000, 0x1000d400:
		return true
	}
	return false
}

// What a load of size bytes (1, 2, 4 or 8) at a reads, zero-extended, when
// reading it changes nothing and an EE store or an event is all that can
// change it (the spin skip's counted loops, ps2/spin_affine.odin): memory,
// and the registers spin_clean_read names but D_STAT, whose read may pump
// the IPU. ok is false for any other address, and for an unaligned one.
spin_peek :: proc(a: u32, size: int) -> (v: u64, ok: bool) {
	if a & u32(size - 1) != 0 {return}
	if a < RAM_SIZE || slow_addr(a) != nil {
		switch size {
		case 1: return u64(load(a, u8)), true
		case 2: return u64(load(a, u16)), true
		case 4: return u64(load(a, u32)), true
		case 8: return load(a, u64), true
		}
		return
	}
	if size != 4 || (a & 0x1fffffff) == D_STAT || !spin_clean_read(a) {return}
	return hw_read(a, 4), true
}

@(private)
store :: #force_inline proc(a: u32, v: $T) #no_bounds_check {
	if (a & 0x0fffffff) - watch_lo < watch_len {trace_store(a, u128(v))}
	if spin_armed {spin_store(a, u128(v), size_of(T))}
	if a < RAM_SIZE {
		if code_pages[a >> CODE_PAGE_SHIFT] != 0 {code_write(a, size_of(T))}
		intrinsics.unaligned_store((^T)(&ram[a]), v)
		return
	}
	if p := slow_store_addr(a, size_of(T)); p != nil {
		code_store_slow(a, size_of(T))
		intrinsics.unaligned_store((^T)(p), v)
		return
	}
	hw_write(a, u64(v), size_of(T))
}

rd8 :: #force_inline proc(a: u32) -> u8 {return load(a, u8)}
rd16 :: #force_inline proc(a: u32) -> u16 {return load(a, u16)}
rd32 :: #force_inline proc(a: u32) -> u32 {return load(a, u32)}
rd64 :: #force_inline proc(a: u32) -> u64 {return load(a, u64)}
wr8 :: #force_inline proc(a: u32, v: u8) {store(a, v)}
wr16 :: #force_inline proc(a: u32, v: u16) {store(a, v)}
wr32 :: #force_inline proc(a: u32, v: u32) {store(a, v)}
wr64 :: #force_inline proc(a: u32, v: u64) {store(a, v)}

rd128 :: proc(addr: u32) -> u128 #no_bounds_check {
	a := addr &~ 15
	if a < RAM_SIZE {return (^u128)(&ram[a])^}
	if p := slow_addr(a); p != nil {return intrinsics.unaligned_load((^u128)(p))}
	cpu.spin_dirty |= cpu.SPIN_SIDE
	return hw_read128(a)
}

wr128 :: proc(addr: u32, v: u128) #no_bounds_check {
	a := addr &~ 15
	if watch_len != 0 && (a & 0x0fffffff) + 16 > watch_lo && (a & 0x0fffffff) < watch_lo + watch_len {trace_store(a, v)}
	if spin_armed {spin_store(a, v, 16)}
	if a < RAM_SIZE {
		if code_pages[a >> CODE_PAGE_SHIFT] != 0 {code_write(a, 16)}
		(^u128)(&ram[a])^ = v
		return
	}
	if p := slow_store_addr(a, 16); p != nil {
		code_store_slow(a, 16)
		intrinsics.unaligned_store((^u128)(p), v)
		return
	}
	hw_write128(a, v)
}

// A store of the low n bytes of v at a while the spin probe is armed: one
// that changes memory, or reaches a register, is a side effect.
@(private)
spin_store :: proc(a: u32, v: u128, n: int) {
	p := ([^]u8)(slow_addr(a))
	if p == nil {
		cpu.spin_dirty |= cpu.SPIN_SIDE
		return
	}
	b := transmute([16]u8)v
	for i in 0 ..< n {
		if p[i] != b[i] {
			cpu.spin_dirty |= cpu.SPIN_SIDE
			return
		}
	}
}

// Host slice over guest RAM, for kernel and DMA code. It may be written, so
// its pages count as written (code_write), reads included: a read costs
// learned code over it one more compare.
ram_slice :: proc(a: u32, n: u32, loc := #caller_location) -> []u8 {
	p := a & 0x0fffffff
	if a >> 28 == 7 {
		return spr[a - SPR_BASE:][:n]
	}
	if p + n > RAM_SIZE {cpu.fatal("ram_slice %08x+%x out of range%s (%v)", a, n, mod_region_note(a), loc)}
	code_write(p, n)
	return ram[p:][:n]
}

read_cstring :: proc(a: u32) -> string {
	if a == 0 {return ""}
	p := a & 0x0fffffff
	n := p
	for n < RAM_SIZE && ram[n] != 0 {n += 1}
	return string(ram[p:n])
}

// ------------------------------------------------- unaligned loads/stores

LWL :: proc(a: u32, rt: u64) -> u64 {
	s := a & 3
	m := rd32(a &~ 3)
	return cpu.sx32((u32(rt) & (0x00ffffff >> (s * 8))) | (m << (24 - s * 8)))
}

LWR :: proc(a: u32, rt: u64) -> u64 {
	s := a & 3
	m := rd32(a &~ 3)
	if s == 0 {return cpu.sx32(m)}
	v := (u32(rt) & (0xffffffff << (32 - s * 8))) | (m >> (s * 8))
	return (rt & 0xffffffff_00000000) | u64(v)
}

SWL :: proc(a: u32, rt: u64) {
	s := a & 3
	m := rd32(a &~ 3)
	mask := s == 3 ? 0 : u32(0xffffff00) << (s * 8)
	wr32(a &~ 3, (m & mask) | (u32(rt) >> (24 - s * 8)))
}

SWR :: proc(a: u32, rt: u64) {
	s := a & 3
	m := rd32(a &~ 3)
	mask := s == 0 ? 0 : u32(0xffffffff) >> (32 - s * 8)
	wr32(a &~ 3, (m & mask) | (u32(rt) << (s * 8)))
}

LDL :: proc(a: u32, rt: u64) -> u64 {
	s := u64(a & 7)
	m := rd64(a &~ 7)
	return (rt & (0x00ffffff_ffffffff >> (s * 8))) | (m << (56 - s * 8))
}

LDR :: proc(a: u32, rt: u64) -> u64 {
	s := u64(a & 7)
	m := rd64(a &~ 7)
	mask := s == 0 ? 0 : u64(0xffffffff_ffffffff) << (64 - s * 8)
	return (rt & mask) | (m >> (s * 8))
}

SDL :: proc(a: u32, rt: u64) {
	s := u64(a & 7)
	m := rd64(a &~ 7)
	mask := s == 7 ? 0 : u64(0xffffffff_ffffff00) << (s * 8)
	wr64(a &~ 7, (m & mask) | (rt >> (56 - s * 8)))
}

SDR :: proc(a: u32, rt: u64) {
	s := u64(a & 7)
	m := rd64(a &~ 7)
	mask := s == 0 ? 0 : u64(0xffffffff_ffffffff) >> (64 - s * 8)
	wr64(a &~ 7, (m & mask) | (rt << (s * 8)))
}

// Emulated state, saved and restored by snapshots (snap.odin).
mem_snap :: proc() {
	spr_map()
	core.snap_add(spr, "&spr")
}
