// Learned EE functions: a run compiled to a blob (recomp/r5900/learned.odin)
// and loaded (ps2/learned.odin) runs where no function is registered, in
// place of the interpreter, only while RAM holds its words.
//
//   - Compiled, a loop leaves the registers the interpreter does.
//   - A host write over its code interprets it, and its words written back
//     run it native again.
//   - A DMA write over its code (fromSPR) does the same.
//   - A snapshot load that puts other words back interprets it; the words
//     written back run it native again.
//   - Two versions at one entry: each runs native while RAM holds its words.
//   - A data store to another function's armed page compares none of the
//     loop's words (mem.code_kept); one to the loop's own page, past its
//     words, compares them again; one over its words interprets it.
//   - Entries in one set of the find cache, more than its ways: each runs
//     its own function, and one written over is interpreted.
//   - A record stored into (.Smc, .Smc_Unknown) or too large (.Large) is not
//     compiled (core.learn_compilable).
//   - A blob of no functions loads, with no code to map.
//   - A run with a SYSCALL in a delay slot, which wasm32 leaves to the
//     interpreter at the transfer (r5900.lower's exact), is lowered: it gets
//     a span, and none is counted skipped.
//   - A run whose words end at a `jr $ra`, its delay slot past them, gets no
//     span and is counted skipped, on every arch: the slot is RAM the code
//     would depend on and nothing checks.
//   - A `jr $ra` whose delay slot writes $ra returns to $ra as it was before
//     the slot, compiled as interpreted.
//   - A switch (a computed `jr`): a case before the first `jr $ra` after it
//     is a label, one past it is not; each leaves the registers the
//     interpreter does, the second through cpu.jump_unknown.
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "ps:core"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import dma "ps:ps2/dma"
import mem "ps:ps2/mem"
import "ps:recomp/mips"
import "ps:recomp/native"
import "ps:recomp/r5900"

@(private = "file")
failed: int

@(private = "file")
check :: proc(ok: bool, what: string, loc := #caller_location) {
	if !ok {
		fmt.eprintfln("FAIL ee_learned: %s (line %d)", what, loc.line)
		failed += 1
	}
}

// v0 = a0 * a1 by a loop, a1 > 0.
@(private = "file")
LOOP :: 0x00100000
@(rodata, private = "file")
CODE_LOOP := [?]u32 {
	0x24020000, // addiu v0, zero, 0
	0x00441021, // addu v0, v0, a0
	0x24a5ffff, // addiu a1, a1, -1
	0x14a0fffd, // bne a1, zero, -3
	0x00000000,
	0x03e00008, // jr ra
	0x00000000,
}

// A return whose delay slot loads $ra with LANDING: the caller goes on with
// that $ra, and nothing runs at LANDING.
@(private = "file")
SLOT_RA :: 0x00101000
@(rodata, private = "file")
CODE_SLOT_RA := [?]u32 {
	0x24020007, // addiu v0, zero, 7
	0x03e00008, // jr ra
	0x3c1f0011, // lui ra, 0x11
}

// Run only by a return that read $ra after the slot: v1 = 1, then back to RA.
@(private = "file")
LANDING :: 0x00110000
@(rodata, private = "file")
CODE_LANDING := [?]u32 {
	0x24030001, // addiu v1, zero, 1
	0x341f0ff0, // ori ra, zero, RA
	0x03e00008, // jr ra
	0x00000000,
}

// The loop's first word changed: v0 starts at 1.
@(private = "file")
CHANGED :: 0x24020001

// v0 = 10 for a0 0, 20 for a0 1, by the jump table at SWITCH_TABLE: case 0
// before the first `jr $ra` after the `jr t1`, case 1 past it.
@(private = "file")
SWITCH :: 0x00102000
@(private = "file")
SWITCH_TABLE :: 0x00103000
@(rodata, private = "file")
CODE_SWITCH := [?]u32 {
	0x00044080, // sll t0, a0, 2
	0x3c090010, // lui t1, 0x10
	0x01284821, // addu t1, t1, t0
	0x8d293000, // lw t1, 0x3000(t1)
	0x01200008, // jr t1
	0x00000000,
	0x2402000a, // case 0: addiu v0, zero, 10
	0x03e00008, // jr ra
	0x00000000,
	0x24020014, // case 1: addiu v0, zero, 20
	0x03e00008, // jr ra
	0x00000000,
}

// Where the calls return to.
@(private = "file")
RA :: 0x00000ff0

// Written by the host.
@(private = "file")
put :: proc(addr, w: u32) {
	mem.wr32(addr, w)
}

// The loop's words, its first one first.
@(private = "file")
put_loop :: proc(first: u32) {
	loop := CODE_LOOP
	loop[0] = first
	for w, k in loop {put(LOOP + 4 * u32(k), w)}
}

// Call LOOP with a0 3 and a1 5: v0, and whether a learned function ran it.
@(private = "file")
run :: proc() -> (u32, bool) {
	return run_at(LOOP)
}

// run of a copy of the loop at at.
@(private = "file")
run_at :: proc(at: u32) -> (u32, bool) {
	cpu.state.r = {}
	cpu.reg(&cpu.state.r, 4).d[0], cpu.reg(&cpu.state.r, 5).d[0], cpu.reg(&cpu.state.r, 29).d[0], cpu.reg(&cpu.state.r, 31).d[0] = 3, 5, 0x001ff000, RA
	calls := cpu.learned_calls
	cpu.call(at)
	return u32(cpu.reg(&cpu.state.r, 2).d[0]), cpu.learned_calls != calls
}

// Copies of the loop, each v0 a different start, at entries 16 KiB apart,
// the span of ps2's learned_cache sets: one set, more of them than its ways.
@(private = "file")
SAME_SET := [?]u32{0x00104000, 0x00108000, 0x0010c000, 0x00114000}

// Call SLOT_RA: the registers it leaves, and whether a learned function ran it.
@(private = "file")
run_slot_ra :: proc() -> (type_of(cpu.state.r), bool) {
	cpu.state.r = {}
	cpu.reg(&cpu.state.r, 29).d[0], cpu.reg(&cpu.state.r, 31).d[0] = 0x001ff000, RA
	calls := cpu.learned_calls
	cpu.call(SLOT_RA)
	return cpu.state.r, cpu.learned_calls != calls
}

// Call SWITCH with a0 = c: v0, and whether a learned function ran it.
@(private = "file")
run_switch :: proc(c: u64) -> (u32, bool) {
	cpu.state.r = {}
	cpu.reg(&cpu.state.r, 4).d[0], cpu.reg(&cpu.state.r, 29).d[0], cpu.reg(&cpu.state.r, 31).d[0] = c, 0x001ff000, RA
	calls := cpu.learned_calls
	cpu.call(SWITCH)
	return u32(cpu.reg(&cpu.state.r, 2).d[0]), cpu.learned_calls != calls
}

// The switch's run discovered (r5900.learned_func): case 0 a label, case 1
// past the first `jr $ra` none, and no word in between walked.
@(private = "file")
test_switch_labels :: proc() {
	code := CODE_SWITCH
	f := r5900.learned_func({SWITCH, SWITCH, code[:]})
	defer mips.func_free(f)
	check(f.computed, "switch not computed")
	check(SWITCH + 0x18 in f.labels, "case 0 before the first jr ra not a label")
	check(SWITCH + 0x24 not_in f.labels && SWITCH + 0x24 not_in f.insns, "case 1 past the first jr ra discovered")
}

// fromSPR: the quadword at the scratchpad's start to LOOP, its first word w.
@(private = "file")
dma_first :: proc(w: u32) {
	qw := [1][4]u32{{w, CODE_LOOP[1], CODE_LOOP[2], CODE_LOOP[3]}}
	copy(mem.spr[:], slice.to_bytes(qw[:]))
	mem.dma_reg(mem.DMA_FROM_SPR, 0x00)^ = 0x100
	mem.dma_reg(mem.DMA_FROM_SPR, 0x10)^ = LOOP
	mem.dma_reg(mem.DMA_FROM_SPR, 0x20)^ = 1
	mem.dma_reg(mem.DMA_FROM_SPR, 0x80)^ = 0
	dma.dma_from_spr()
}

@(private = "file")
rec :: proc(flags: core.Learn_Flags, entry: u32, words: []u32, hash: u64) -> core.Learn_Record {
	return {cpu = .Ee, flags = flags, entry = entry, lo = entry, hash = hash, words = words}
}

@(private = "file")
test_compilable :: proc() {
	loop := CODE_LOOP
	recs := [?]core.Learn_Record {
		rec({}, LOOP, loop[:], 1),
		rec({.Smc}, LOOP + 0x100, loop[:], 2),
		rec({.Smc_Unknown}, LOOP + 0x200, loop[:], 3),
		rec({.Large}, LOOP + 0x300, nil, 4),
	}
	out, large, smc := core.learn_compilable(recs[:], .Ee, context.temp_allocator)
	check(len(out) == 1 && out[0].entry == LOOP, fmt.tprintf("compiled %v, want the loop only", out[:]))
	check(large == 1, fmt.tprintf("large %d, want 1", large))
	check(smc == 2, fmt.tprintf("stored into %d, want 2", smc))
}

// wasm32 leaves a SYSCALL in a delay slot to the interpreter at the
// transfer (r5900.lower's exact): that run gets a span beside the loop's,
// and none is skipped.
@(private = "file")
test_wasm_slot :: proc() {
	loop := CODE_LOOP
	slot := [?]u32 {
		0x03e00008, // jr ra
		0x0000000c, // syscall
	}
	blob, skipped := r5900.learned_blob({{LOOP, LOOP, loop[:]}, {LOOP + 0x100, LOOP + 0x100, slot[:]}}, .Wasm32)
	defer delete(blob)
	check(skipped == 0, fmt.tprintf("wasm32 skipped %d runs, want 0", skipped))
	// The header's n_spans, its eighth field (recomp/native/blob.odin).
	n_spans := len(blob) < 32 ? -1 : int(u32(blob[28]) | u32(blob[29]) << 8 | u32(blob[30]) << 16 | u32(blob[31]) << 24)
	check(n_spans == 2, fmt.tprintf("wasm32 blob has %d spans, want 2", n_spans))
	// Its functions are the spans' blocks, the header's n_funcs (its fifth
	// field): one at least for each span's entry.
	n_funcs := int(u32(blob[16]) | u32(blob[17]) << 8 | u32(blob[18]) << 16 | u32(blob[19]) << 24)
	check(n_funcs >= 2, fmt.tprintf("wasm32 blob has %d functions, want the spans' blocks", n_funcs))
	native_blob, _ := r5900.learned_blob({{LOOP, LOOP, loop[:]}}, native.Arch(core.NATIVE_ARCH))
	defer delete(native_blob)
	check(native_blob[16] | native_blob[17] | native_blob[18] | native_blob[19] == 0, "the host blob has functions, want none")
}

// A run of one word, a `jr $ra` whose delay slot is past its words: no
// span for it, beside the loop's, and it is counted skipped.
@(private = "file")
test_slot_past_words :: proc() {
	loop := CODE_LOOP
	jr := [?]u32{0x03e00008} // jr ra
	for arch in ([?]native.Arch{native.Arch(core.NATIVE_ARCH), .Wasm32}) {
		blob, skipped := r5900.learned_blob({{LOOP, LOOP, loop[:]}, {LOOP + 0x100, LOOP + 0x100, jr[:]}}, arch)
		defer delete(blob)
		check(skipped == 1, fmt.tprintf("%v skipped %d runs, want 1", arch, skipped))
		n_spans := len(blob) < 32 ? -1 : int(u32(blob[28]) | u32(blob[29]) << 8 | u32(blob[30]) << 16 | u32(blob[31]) << 24)
		check(n_spans == 1, fmt.tprintf("%v blob has %d spans, want 1", arch, n_spans))
	}
}

@(private = "file")
write_blob :: proc(dir, name: string, runs: []r5900.Learned) -> string {
	path, _ := filepath.join({dir, name}, context.allocator)
	blob, skipped := r5900.learned_blob(runs, native.Arch(core.NATIVE_ARCH))
	check(skipped == 0, fmt.tprintf("%s: %d runs skipped", name, skipped))
	check(os.write_entire_file(path, blob) == nil, fmt.tprintf("write %s", path))
	return path
}

// Not in the snapshot: whether it was loaded.
@(private = "file")
loaded: bool

@(private = "file")
snap: core.Snapshot

@(private = "file")
tmp: string

game :: proc(_: rawptr) {
	if !loaded {
		test_compilable()
		test_wasm_slot()
		test_slot_past_words()
		put_loop(CODE_LOOP[0])
		v0, native_ran := run()
		check(v0 == 15 && !native_ran, "interpreted loop")

		err: os.Error
		tmp, err = os.make_directory_temp("", "ps_ee_learned_test_*", context.allocator)
		if err != nil {
			fmt.eprintln("FAIL ee_learned: no temp directory:", err)
			os.exit(1)
		}
		// A blob of no functions (every record stored into) has no code.
		check(ps2.load_learned(write_blob(tmp, "empty.bin", {})), "load empty")
		loop := CODE_LOOP
		check(ps2.load_learned(write_blob(tmp, "a.bin", {{LOOP, LOOP, loop[:]}})), "load")
		v0, native_ran = run()
		check(v0 == 15 && native_ran, "learned loop not run native")

		put(LOOP, CHANGED)
		v0, native_ran = run()
		check(v0 == 16 && !native_ran, "loop written by the host ran native")
		put(LOOP, CODE_LOOP[0])
		v0, native_ran = run()
		check(v0 == 15 && native_ran, "loop with its word written back not run native")

		dma_first(CHANGED)
		v0, native_ran = run()
		check(v0 == 16 && !native_ran, "loop written by DMA ran native")
		dma_first(CODE_LOOP[0])
		v0, native_ran = run()
		check(v0 == 15 && native_ran, "loop written back by DMA not run native")

		put(LOOP, CHANGED)
		core.snap_op, core.snap_target = .Save, &snap
		core.snap_yield()
	}
	// Here after the save, and again after the load.
	if !loaded {
		put(LOOP, CODE_LOOP[0])
		v0, native_ran := run()
		check(v0 == 15 && native_ran, "loop written back before the load not run native")
		loaded = true
		core.snap_op, core.snap_target = .Load, &snap
		core.snap_yield()
	}
	v0, native_ran := run()
	check(v0 == 16 && !native_ran, "loop the load changed ran native")
	put(LOOP, CODE_LOOP[0])
	v0, native_ran = run()
	check(v0 == 15 && native_ran, "loop written back after the load not run native")

	// A second version at the same entry: each runs while RAM holds it.
	changed := CODE_LOOP
	changed[0] = CHANGED
	check(ps2.load_learned(write_blob(tmp, "b.bin", {{LOOP, LOOP, changed[:]}})), "load the second version")
	put(LOOP, CHANGED)
	v0, native_ran = run()
	check(v0 == 16 && native_ran, "second version not run native")
	put(LOOP, CODE_LOOP[0])
	v0, native_ran = run()
	check(v0 == 15 && native_ran, "first version not run native beside the second")
	put(LOOP, 0x24020002) // addiu v0, zero, 2: neither
	v0, native_ran = run()
	check(v0 == 17 && !native_ran, "code neither version holds ran native")

	// Entries sharing a cache set, more than its ways: each finds its own
	// function, found twice round, and one written finds none.
	same: [len(SAME_SET)]r5900.Learned
	same_words: [len(SAME_SET)][len(CODE_LOOP)]u32
	for at, k in SAME_SET {
		same_words[k] = CODE_LOOP
		same_words[k][0] = 0x24020000 | u32(16 * (k + 1)) // addiu v0, zero, 16(k+1)
		for w, j in same_words[k] {put(at + 4 * u32(j), w)}
		same[k] = {at, at, same_words[k][:]}
	}
	check(ps2.load_learned(write_blob(tmp, "same.bin", same[:])), "load the loops sharing a set")
	for round in 0 ..< 2 {
		for at, k in SAME_SET {
			v0, native_ran = run_at(at)
			check(v0 == 15 + 16 * u32(k + 1) && native_ran, fmt.tprintf("round %d: loop %x sharing a set gave v0 %d native %v", round, at, v0, native_ran))
		}
	}
	put(SAME_SET[1], CHANGED)
	v0, native_ran = run_at(SAME_SET[1])
	check(v0 == 16 && !native_ran, "loop sharing a set written by the host ran native")
	for at, k in SAME_SET {
		if k == 1 {continue}
		v0, native_ran = run_at(at)
		check(v0 == 15 + 16 * u32(k + 1) && native_ran, fmt.tprintf("loop %x beside the written one gave v0 %d native %v", at, v0, native_ran))
	}

	// A data store to another function's armed page moves code_writes but
	// compares none of LOOP's words; one to LOOP's own page, past its
	// words, compares them again; one over its words interprets it.
	put(LOOP, CODE_LOOP[0])
	v0, native_ran = run()
	check(v0 == 15 && native_ran, "loop before the data stores not run native")
	words, kept, bumps := cpu.learned_words, cpu.learned_kept, mem.code_writes
	put(SAME_SET[0] + 0x100, 0x12345678)
	check(mem.code_writes != bumps, "store to another function's armed page left code_writes")
	v0, native_ran = run()
	check(v0 == 15 && native_ran && cpu.learned_words == words && cpu.learned_kept == kept + 1, fmt.tprintf("loop after a store to another page: v0 %d native %v, %d words compared, %d kept; want 15, native, 0, 1", v0, native_ran, cpu.learned_words - words, cpu.learned_kept - kept))
	put(LOOP + 0x100, 0x12345678)
	v0, native_ran = run()
	check(v0 == 15 && native_ran && cpu.learned_words == words + len(CODE_LOOP), fmt.tprintf("loop after a store to its own page: v0 %d native %v, %d words compared; want 15, native, %d", v0, native_ran, cpu.learned_words - words, len(CODE_LOOP)))
	put(LOOP, 0x24020002) // addiu v0, zero, 2: neither version
	v0, native_ran = run()
	check(v0 == 17 && !native_ran, "loop stored over after the data stores ran native")
	put(LOOP, CODE_LOOP[0])
	v0, native_ran = run()
	check(v0 == 15 && native_ran, "loop written back after the data stores not run native")

	// A return whose delay slot writes $ra, interpreted and then learned.
	for w, k in CODE_SLOT_RA {put(SLOT_RA + 4 * u32(k), w)}
	for w, k in CODE_LANDING {put(LANDING + 4 * u32(k), w)}
	want, slot_native := run_slot_ra()
	check(!slot_native && cpu.reg(&want, 2).d[0] == 7 && cpu.reg(&want, 3).d[0] == 0 && cpu.reg(&want, 31).d[0] == LANDING,"interpreted jr ra with ra written in its delay slot")
	slot_ra := CODE_SLOT_RA
	check(ps2.load_learned(write_blob(tmp, "c.bin", {{SLOT_RA, SLOT_RA, slot_ra[:]}})), "load the return with ra written in its delay slot")
	got, slot_ran := run_slot_ra()
	check(slot_ran, "return with ra written in its delay slot not run native")
	check(got == want, fmt.tprintf("learned jr ra with ra written in its delay slot: v0 %x v1 %x ra %x, interpreted v0 %x v1 %x ra %x", cpu.reg(&got, 2).d[0], cpu.reg(&got, 3).d[0], cpu.reg(&got, 31).d[0], cpu.reg(&want, 2).d[0], cpu.reg(&want, 3).d[0], cpu.reg(&want, 31).d[0]))

	// A switch, interpreted and then learned: each case as interpreted.
	for w, k in CODE_SWITCH {put(SWITCH + 4 * u32(k), w)}
	put(SWITCH_TABLE, SWITCH + 0x18)
	put(SWITCH_TABLE + 4, SWITCH + 0x24)
	want0, ran0 := run_switch(0)
	want1, ran1 := run_switch(1)
	check(want0 == 10 && want1 == 20 && !ran0 && !ran1, fmt.tprintf("interpreted switch: %d %d", want0, want1))
	switch_code := CODE_SWITCH
	check(ps2.load_learned(write_blob(tmp, "d.bin", {{SWITCH, SWITCH, switch_code[:]}})), "load the switch")
	got0, nat0 := run_switch(0)
	check(nat0 && got0 == want0, fmt.tprintf("learned switch case 0 (a label): v0 %d native %v, want %d", got0, nat0, want0))
	got1, nat1 := run_switch(1)
	check(nat1 && got1 == want1, fmt.tprintf("learned switch case 1 (through jump_unknown): v0 %d native %v, want %d", got1, nat1, want1))

	// code_writes starting over: a gen set from then on (0 here) lies below
	// the count LOOP compared equal at, so a store to its page past its
	// words compares them again, as before the gens.
	put(LOOP, CODE_LOOP[0])
	v0, native_ran = run()
	mem.code_writes = max(u32)
	v0, native_ran = run()
	check(v0 == 15 && native_ran && !mem.code_wrapped, "loop at the last code_writes not run native")
	words = cpu.learned_words
	put(LOOP + 0x100, 0x12345678)
	check(mem.code_writes == 1 && mem.code_wrapped, fmt.tprintf("store past max code_writes: code_writes %d wrapped %v; want 1, true", mem.code_writes, mem.code_wrapped))
	v0, native_ran = run()
	check(v0 == 15 && native_ran && cpu.learned_words == words + len(CODE_LOOP), fmt.tprintf("loop after code_writes started over: v0 %d native %v, %d words compared; want 15, native, %d", v0, native_ran, cpu.learned_words - words, len(CODE_LOOP)))

	if os.remove_all(tmp) != nil {
		check(false, fmt.tprintf("cannot remove %s", tmp))
	}
	if failed != 0 {
		os.exit(1)
	}
	fmt.println("ok ee_learned: learned EE code runs native only while RAM holds its words, through host and DMA writes and snapshot loads, one version per code at an entry; a return whose delay slot writes $ra goes where the interpreter's does; a switch's case past its first jr ra runs as interpreted")
	os.exit(0)
}

main :: proc() {
	core.snap_init(64 << 20)
	mem.mem_init()
	cpu.state.next_event = max(u64)
	cpu.interp_hook = ps2.interp_call
	context.allocator = core.emu_allocator()
	core.co_allocator = context.allocator
	core.snap_run(core.co_create(game, nil))
}
