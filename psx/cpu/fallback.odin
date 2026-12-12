// FALLBACK_COUNT: how often control leaves recompiled code, by target,
// reported when the port exits: interpreter work (the fallback) apart from
// dispatch that stays in recompiled code, and the helper calls that do one
// instruction's work. Built with -define:FALLBACK_COUNT=true; without it the
// counters compile away.
package psx_cpu

import "core:fmt"
import "core:os"
import "ps:core/coldsort"
import "core:strings"

import "ps:core"

FALLBACK_COUNT :: #config(FALLBACK_COUNT, false)

// What jump_unknown did with a jump off its function's block labels.
Jump_Outcome :: enum u8 {
	Return, // to the caller's return address
	Call,   // to a known function, or outside the function
	Interp,
}

@(private = "file", rodata)
JUMP_KINDS := [Jump_Outcome]string{.Return = "jump_return", .Call = "jump_call", .Interp = "jump_interp"}

Jump_Key :: struct {
	func, pc: u32,
	outcome:  Jump_Outcome,
}

// Interpreter work, the fallback proper: interp_run entries by start pc, and
// the instructions the interpreter ran (delay slots included; psx/interp.odin
// counts them).
fallback_interp: map[u32]u64
fallback_interp_insns: u64
// Of those, the instructions in the mod region (mod_ram.odin).
fallback_mod_insns: u64
// jump_unknown calls by function, target and outcome. Only .Interp is a
// fallback; .Return and .Call are dispatch.
fallback_jump: map[Jump_Key]u64
// Dispatch, not fallback: call_slow targets resolved to a resident overlay
// function.
dispatch_overlay: map[u32]u64
// Code demotion (watch.odin): the page demotions, the promotions back into
// the fixed table, and call_slow targets resolved to a demoted function, by
// function (every demoted one, called or not). Their calls are dispatch too,
// apart from dispatch_overlay.
demoted_pages: u64
promoted_pages: u64
dispatch_demoted: map[u32]u64

// Odin procedures that do one instruction's work for recompiled code.
Helper :: enum u8 {
	Gte_Cmd, // by command (function field)
	Gte_Read, // by register, control registers as 32-63
	Gte_Write,
}

@(private = "file", rodata)
HELPER_NAMES := [Helper]string{.Gte_Cmd = "gte_cmd", .Gte_Read = "gte_read", .Gte_Write = "gte_write"}

// Calls by helper and argument, counted at the helper's entry. The
// interpreter calls the same helpers, so its work counts here too.
helper_calls: [Helper][64]u64

@(private = "file")
Row :: struct {
	kind:     string,
	pc, from: u32,
	n:        u64,
}

// Totals on stderr, four lines: "fallback:" counts interpreter work only,
// "dispatch:" the ways out of a function that reach recompiled code (or a
// BIOS vector) without the interpreter, "demote:" the executable code moved
// out of the fixed table and the calls that reached it, "helper:" the helper
// calls; with mods loaded, a "mod:" line too, the instructions interpreted
// in the mod region and the calls its native code ran. With a
// DUMP directory, every counter as rows too (fallback_tsv, helper_tsv).
fallback_dump :: proc() {
	jumps: [Jump_Outcome]u64
	interp, overlay, demoted: u64
	for _, n in fallback_interp {interp += n}
	for k, n in fallback_jump {jumps[k.outcome] += n}
	for _, n in dispatch_overlay {overlay += n}
	for _, n in dispatch_demoted {demoted += n}
	fmt.eprintfln(
		"fallback: %d interp entries (%d instructions), %d unlabelled jumps interpreted",
		interp,
		fallback_interp_insns,
		jumps[.Interp],
	)
	fmt.eprintfln(
		"dispatch: %d unlabelled jumps returned, %d called, %d overlay resolves",
		jumps[.Return],
		jumps[.Call],
		overlay,
	)
	fmt.eprintfln(
		"demote: %d pages, %d funcs, %d calls, %d pages promoted",
		demoted_pages,
		len(dispatch_demoted),
		demoted,
		promoted_pages,
	)
	if mod_ram != nil {
		fmt.eprintfln("mod: %d instructions interpreted in the region, %d native calls", fallback_mod_insns, mod_native_hits)
	}
	helpers: [Helper]u64
	for counts, h in helper_calls {
		for n in counts {helpers[h] += n}
	}
	fmt.eprintfln(
		"helper: %d gte commands, %d gte reads, %d gte writes",
		helpers[.Gte_Cmd],
		helpers[.Gte_Read],
		helpers[.Gte_Write],
	)
	dir := core.dump_dir()
	if dir == "" {
		return
	}
	fallback, dispatch := fallback_tsv()
	tables := [?][2]string{{"fallback.tsv", fallback}, {"dispatch.tsv", dispatch}, {"helper.tsv", helper_tsv()}}
	for f in tables {
		name := fmt.tprintf("%s/%s", dir, f[0])
		if err := os.write_entire_file(name, transmute([]u8)f[1]); err != nil {
			fmt.eprintln("fallback: write failed:", name, err)
		}
	}
}

// The counters as two tables (temp allocator), columns kind, pc, from (the
// jumping function), count; rows by kind, then count down, pc, from.
// fallback: interp_insns, then interp and jump_interp rows. dispatch:
// demoted, jump_call, jump_return and overlay rows.
fallback_tsv :: proc() -> (fallback, dispatch: string) {
	fb := make([dynamic]Row, context.temp_allocator)
	dp := make([dynamic]Row, context.temp_allocator)
	for pc, n in fallback_interp {
		append(&fb, Row{"interp", pc, 0, n})
	}
	for k, n in fallback_jump {
		append(k.outcome == .Interp ? &fb : &dp, Row{JUMP_KINDS[k.outcome], k.pc, k.func, n})
	}
	for pc, n in dispatch_overlay {
		append(&dp, Row{"overlay", pc, 0, n})
	}
	for pc, n in dispatch_demoted {
		append(&dp, Row{"demoted", pc, 0, n})
	}
	first := fmt.tprintf("interp_insns\t-\t-\t%d\n", fallback_interp_insns)
	if mod_ram != nil {
		first = fmt.tprintf("%smod_interp_insns\t-\t-\t%d\nmod_native_calls\t-\t-\t%d\n", first, fallback_mod_insns, mod_native_hits)
	}
	return tsv(fb[:], first), tsv(dp[:], "")
}

@(private = "file")
tsv :: proc(rows: []Row, first: string) -> string {
	coldsort.sort_by(rows, proc(a, b: Row) -> bool {
		if a.kind != b.kind {return a.kind < b.kind}
		if a.n != b.n {return a.n > b.n}
		if a.pc != b.pc {return a.pc < b.pc}
		return a.from < b.from
	})
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(&b, "kind\tpc\tfrom\tcount")
	strings.write_string(&b, first)
	for r in rows {
		from := r.from == 0 ? "-" : fmt.tprintf("%08x", r.from)
		fmt.sbprintfln(&b, "%s\t%08x\t%s\t%d", r.kind, r.pc, from, r.n)
	}
	return strings.to_string(b)
}

// The helper calls as a table (temp allocator), columns helper, arg (the
// command or register), count; rows by count down, then helper, arg.
helper_tsv :: proc() -> string {
	Helper_Row :: struct {
		h:   Helper,
		arg: u32,
		n:   u64,
	}
	rows := make([dynamic]Helper_Row, context.temp_allocator)
	for counts, h in helper_calls {
		for n, arg in counts {
			if n != 0 {append(&rows, Helper_Row{h, u32(arg), n})}
		}
	}
	coldsort.sort_by(rows[:], proc(a, b: Helper_Row) -> bool {
		if a.n != b.n {return a.n > b.n}
		if a.h != b.h {return HELPER_NAMES[a.h] < HELPER_NAMES[b.h]}
		return a.arg < b.arg
	})
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(&b, "helper\targ\tcount")
	for r in rows {
		fmt.sbprintfln(&b, "%s\t%02x\t%d", HELPER_NAMES[r.h], r.arg, r.n)
	}
	return strings.to_string(b)
}
