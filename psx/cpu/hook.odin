// A port's hooks on functions no recompiled code stands for. A native port
// recompiles the game before it is built, so cpu.hook and cpu.hook_overlay
// find every function in the dispatch tables. The web build of one has no
// recompiled code in it (docs/porting.md, "On the web"): the page converts
// the player's disc, and until it has, or for an overlay's function always,
// the interpreter or a learned function (learned.odin) runs what the port
// hooks. With hook_unseen set (psx.run, for a game that runs so) both take
// such a function too:
//
//   - the executable's: its fixed slot holds the hook, as a recompiled
//     function's does;
//   - an overlay's: the hook waits by its address, the overlay's slot and
//     id. The first call that finds the overlay in RAM makes its signed entry
//     (hook_adopt), from the function's first words there; from then on it is
//     as one recompiled.
//
// The original handed back runs the function as it stands then: its learned
// code once a blob compiled mid-run has it, else the interpreter. The entry
// is the hook before a load, during and after, so a swap never unhooks.
//
// A mod's hooks (mod.odin) go over a port's: both are in the same tables,
// and mod_install wraps what it finds there. They are not made of mod
// chains, whose hooks are guest functions a mod brings, and whose keys hold
// the hooked function's first words, which a page with none of the game's
// code cannot: a port's hooks are procedures of the build itself.
//
// Only calls are hooked, and jumps to a hooked function from another, as in
// recompiled code; a jump back to a function's own first word stays inside
// it (interp_flat.odin flat_fn_target).
package psx_cpu

import "core:fmt"

// Whether hook and hook_overlay take a function that is in no table. Set
// before the port's hooks step, and only for a game whose code is not
// compiled in, where an address no code was recompiled for is an error.
hook_unseen: bool

// Functions hooked so at most: an original for each, made at compile time.
HOOK_SITES :: 512

@(private = "file")
Hook_Site :: struct {
	// slot 0: the executable's, in the fixed table.
	addr, slot, id: u32,
	// An overlay's hook until its entry is made, the one set last.
	fn:             Func_Proc,
	adopted:        bool,
	// The next site at addr plus one, 0 none.
	next:           int,
}

@(private = "file")
hook_sites: [dynamic]Hook_Site

// The first overlay site at an address, plus one.
@(private = "file")
hook_first: map[u32]int

// A bit per RAM word: an overlay site is there.
@(private = "file")
hook_words: [FN_TABLE_SIZE / 32]u32

// Whether any overlay site is set.
@(private)
hook_overlays: bool

@(private = "file")
hook_originals: [HOOK_SITES]Func_Proc

@(private = "file")
hook_original :: proc($K: int) -> Func_Proc {
	return proc() {call_guest(hook_sites[K].addr)}
}

@(private = "file")
hook_originals_fill :: proc($LO, $HI: int) {
	when HI - LO == 1 {
		hook_originals[LO] = hook_original(LO)
	} else {
		hook_originals_fill(LO, (LO + HI) / 2)
		hook_originals_fill((LO + HI) / 2, HI)
	}
}

// A new site, its index; false with the table full.
@(private = "file")
hook_site :: proc(addr, slot, id: u32, fn: Func_Proc) -> (k: int, ok: bool) {
	if len(hook_sites) == HOOK_SITES {return 0, false}
	if hook_originals[0] == nil {hook_originals_fill(0, HOOK_SITES)}
	append(&hook_sites, Hook_Site{addr = addr, slot = slot, id = id, fn = fn})
	return len(hook_sites) - 1, true
}

// hook on an executable function in no table: false for an address that
// holds no code now (a zero word), as the executable is in RAM.
@(private)
hook_exe :: proc(addr: u32, fn: Func_Proc) -> (original: Func_Proc, ok: bool) {
	if !hook_unseen || !is_ram_addr(addr) || addr & 3 != 0 || r32(addr) == 0 {return nil, false}
	k := hook_site(addr, 0, 0, fn) or_return
	register_funcs({{addr, fn}})
	return hook_originals[k], true
}

// hook_overlay on a function in no table.
@(private)
hook_late :: proc(addr, slot, id: u32, fn: Func_Proc) -> (original: Func_Proc, ok: bool) {
	if !hook_unseen || !is_ram_addr(addr) || addr & 3 != 0 || !is_ram_addr(slot) || slot >= addr {return nil, false}
	for k := hook_first[addr]; k != 0; k = hook_sites[k - 1].next {
		s := &hook_sites[k - 1]
		if s.slot == slot && s.id == id && !s.adopted {
			original, s.fn = s.fn, fn
			return original, true
		}
	}
	k := hook_site(addr, slot, id, fn) or_return
	hook_sites[k].next = hook_first[addr]
	hook_first[addr] = k + 1
	w := fn_index(addr)
	hook_words[w / 32] |= 1 << (w % 32)
	hook_overlays = true
	return hook_originals[k], true
}

// A call to addr that found no entry resident: the entry of the overlay
// site there whose overlay is in RAM, made now; nil none.
@(private)
hook_adopt :: proc(addr: u32) -> ^Ovl_Entry {
	if !is_ram_addr(addr) || !hook_word(addr) {return nil}
	for k := hook_first[addr]; k != 0; k = hook_sites[k - 1].next {
		s := &hook_sites[k - 1]
		if s.adopted || r32(s.slot) != s.id {continue}
		e := Ovl_Entry{addr = addr, slot = s.slot, id = s.id, fn = s.fn}
		for &w, i in e.sig {w = r32(addr + u32(i) * 4)}
		register_overlay_funcs({e})
		s.adopted = true
		list := dispatch.overlay[addr]
		return &list[len(list) - 1]
	}
	return nil
}

// The entry of the overlay site at addr, slot and id, for code that starts
// with the words sig, made now rather than at its first call (mod_install).
@(private)
hook_sign :: proc(addr, slot, id: u32, sig: [4]u32) {
	for k := hook_first[addr]; k != 0; k = hook_sites[k - 1].next {
		s := &hook_sites[k - 1]
		if s.adopted || s.slot != slot || s.id != id {continue}
		register_overlay_funcs({{addr = addr, slot = slot, id = id, sig = sig, fn = s.fn}})
		s.adopted = true
		return
	}
}

@(private = "file")
hook_word :: #force_inline proc(addr: u32) -> bool {
	w := fn_index(addr)
	return hook_words[w / 32] & (1 << (w % 32)) != 0
}

// Whether a jump to addr enters a hooked overlay function whose overlay is
// in RAM.
@(private)
hook_overlay_at :: proc(addr: u32) -> bool {
	return is_ram_addr(addr) && hook_word(addr) && resolve_overlay(addr) != nil
}

// Print the functions hooked so, a line each: `hook <addr> <slot> <id>`,
// slot and id 0 for the executable's (PS_HOOK_LIST=1, psx/boot.odin). A
// port's test holds them against its funcs file.
hook_list :: proc() {
	for s in hook_sites {fmt.eprintfln("hook %08x %08x %d", s.addr, s.slot, s.id)}
}

// Whether a hook of these stands at addr, for tests.
hook_is_unseen :: proc(addr: u32) -> bool {
	for s in hook_sites {
		if s.addr == addr {return true}
	}
	return false
}
