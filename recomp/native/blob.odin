package native

import "core:os"
import "core:slice"
import "ps:core/coldsort"

// The file a program's native code goes to; the runtime's loader reads it
// (core/native.odin has the same layout). All fields are little-endian u32.
//
//   header   magic "PSRN", version, arch, n_imports, n_funcs, n_ovls,
//            n_interp, n_spans, n_ranges, n_pool, code_size, imports_at
//   imports  n_imports names, each a u16 length and the bytes
//   funcs    n_funcs of {addr, off}
//   ovls     n_ovls of {addr, slot, id, sig[4], off}
//   interp   n_interp of {entry, lo, hi}
//   spans    n_spans of {kind, entry, off, range_first, n_ranges}
//   ranges   n_ranges of {pc, n_words, at}
//   pool     n_pool words
//   code     code_size bytes; the import slots are at imports_at
//
// A span is a native function at code offset off that holds only while
// its memory has the words it was compiled from: ranges range_first up,
// each n_words words from byte pc, found at word at of the pool. Ranges
// share pool words where they agree (blob_pool). kind (Span_Kind) names the memory and
// what runs the function: a VU unit's microprogram (vu/native.odin, entry
// 0, pc in micro memory), or a processor's function entered at entry (pc
// in its address space).
//
// interp lists functions the compiler left to the interpreter on purpose,
// each its entry and its code's bytes [lo, hi), for a later compile of the
// same program to leave too, along with code inside them: a PS1 program's
// on wasm32, the functions that may switch threads, loop with no way out or
// dispatch for such a loop (recomp/r3000 thread_switches).
BLOB_MAGIC :: 0x4e525350 // "PSRN"
// core.NATIVE_VERSION, which reads it. 5: a wasm32 blob imports a shared
// memory (wasm.odin). 6: EE code takes cop0[9] as the base of Count
// (ps2/cpu count_read). 7: a PS1 `jr $ra` in a function that calls a
// routine in its own code goes on at that call's link (recomp/r3000
// local_links). 8: an EE state's header (cycles, next_event, unwinding) is
// before r (ps2/cpu Cpu). 9: x86-64 SysV EE functions have a near entry
// their calls between them take; a host entry is a call of one shared
// trampoline.
// 10: x86-64 label jumps in rel8 reach are short (x64_relax).
// 11: x86-64 SysV EE functions keep up to four GPRs in host registers.
// 13: ranges that overlap and agree share pool words (blob_pool).
// 14: x86-64 VU code's vf register points past vf (Asm.pin_bias); a wide
// load goes straight into a cached field's register (load_field).
// 15: an EE GPR's field is the slot ps2/r5900 GPR_SLOT gives it.
// 16: the header ends with the fault table's length and RAM's outside
// bits, the table after the pool; x86-64 SysV code made on Linux is arch 5
// (blob_arch), its EE loads untested (Asm.fastmem).
// 17: VU code lands Q and P at their cycles (ps2/vu Vu.pend, q_at, p_at),
// its readers first, not by a countdown each pair.
// 18: the header ends with where the slow routines start (0 on wasm32) and
// the count of shared routines (Asm.shared), whose offsets follow the fault
// table: perf_map names them.
// 19: the header ends with the vector ISA x86-64 code uses (Asm.isa, core/isa),
// 0 on the other archs.
BLOB_VERSION :: 19

// core/native.odin's Native_Kind.
Span_Kind :: enum u32 {
	Vu0,
	Vu1,
	Psx,
	Iop,
	Ee,
}

Blob_Func :: struct {
	addr, off: u32,
}

Blob_Ovl :: struct {
	addr, slot, id: u32,
	sig:            [4]u32,
	off:            u32,
}

// A function left to the interpreter: its entry and code bytes [lo, hi).
Blob_Interp :: struct {
	entry, lo, hi: u32,
}

// A range of memory a span was compiled from.
Blob_Range :: struct {
	pc:    u32,
	words: []u32,
}

Blob_Span :: struct {
	kind:       Span_Kind,
	entry, off: u32,
	ranges:     []Blob_Range,
}

// Also returns the code's size: the machine code, or the wasm32 module.
write_blob :: proc(path: string, a: ^Asm, funcs: []Blob_Func, ovls: []Blob_Ovl, spans: []Blob_Span = nil, interp: []Blob_Interp = nil) -> (code_size: int, ok: bool) {
	b := make_blob(a, funcs, ovls, spans, interp)
	defer delete(b)
	// The header's code_size, its eleventh field.
	code_size = int(u32(b[40]) | u32(b[41]) << 8 | u32(b[42]) << 16 | u32(b[43]) << 24)
	return code_size, os.write_entire_file(path, b) == nil
}

// The file's bytes, in context.allocator; finishes a. The code offsets in
// funcs, ovls and spans are as emitted: finish's moves apply here.
make_blob :: proc(a: ^Asm, funcs: []Blob_Func, ovls: []Blob_Ovl, spans: []Blob_Span = nil, interp: []Blob_Interp = nil) -> []u8 {
	code, imports_at := finish(a)
	pool, at, n_ranges := blob_pool(spans)
	defer delete(pool)
	defer delete(at)
	b: [dynamic]u8
	put :: proc(b: ^[dynamic]u8, v: u32) {
		append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
	}
	outside := a.ram.outside if len(a.faults) > 0 else 0
	routines := u32(code_offset(a, a.routines)) if a.arch != .Wasm32 else 0
	for v in ([?]u32{BLOB_MAGIC, BLOB_VERSION, blob_arch(a.arch), u32(len(a.imports)), u32(len(funcs)), u32(len(ovls)), u32(len(interp)), u32(len(spans)), u32(n_ranges), u32(len(pool)), u32(len(code)), u32(imports_at), u32(len(a.faults)), outside, routines, u32(len(a.shared)), u32(a.isa)}) {
		put(&b, v)
	}
	for name in a.imports {
		append(&b, u8(len(name)), u8(len(name) >> 8))
		append(&b, name)
	}
	for f in funcs {
		put(&b, f.addr)
		put(&b, u32(code_offset(a, int(f.off))))
	}
	for o in ovls {
		put(&b, o.addr)
		put(&b, o.slot)
		put(&b, o.id)
		for w in o.sig {put(&b, w)}
		put(&b, u32(code_offset(a, int(o.off))))
	}
	for v in interp {
		put(&b, v.entry)
		put(&b, v.lo)
		put(&b, v.hi)
	}
	first := 0
	for s in spans {
		put(&b, u32(s.kind))
		put(&b, s.entry)
		put(&b, u32(code_offset(a, int(s.off))))
		put(&b, u32(first))
		put(&b, u32(len(s.ranges)))
		first += len(s.ranges)
	}
	for s in spans {
		for r in s.ranges {
			put(&b, r.pc)
			put(&b, u32(len(r.words)))
			put(&b, at[string(slice.to_bytes(r.words))])
		}
	}
	for w in pool {put(&b, w)}
	// The fault table (Asm.faults): site, slow routine, and done less site.
	for f in a.faults {
		site := code_offset(a, f.site)
		put(&b, u32(site))
		put(&b, u32(a.labels[f.slow]))
		put(&b, u32(code_offset(a, f.done) - site))
	}
	// The shared routines' offsets, rising (emit_shared binds them in turn).
	for s in a.shared {put(&b, u32(a.labels[s.at]))}
	append(&b, ..code)
	return b[:]
}

// A blob's arch word: x86-64 SysV code made on Linux is for core's fastmem
// host (core.NATIVE_ARCH_FASTMEM), its EE loads fault sites or not; the
// recompiler runs on the host that loads its blobs.
@(private)
blob_arch :: proc(arch: Arch) -> u32 {
	return 5 if arch == .X64_SysV && ODIN_OS == .Linux else u32(arch)
}

// The pool, and each range's word in it keyed by the range's bytes. A range
// equal to an earlier one shares its words. One that starts inside a run of
// the pool, or at its end, and has the words that run has for the addresses
// both cover goes on from it: the loader needs only a range's words at its
// at. Ranges go in pc order, the longer first at one pc, so a run covers
// the ones it contains. A game's learned functions overlap a lot (several
// entries into one function's code); merging them shrinks the pool by more
// than half.
@(private)
blob_pool :: proc(spans: []Blob_Span) -> (pool: [dynamic]u32, at: map[string]u32, n_ranges: int) {
	order: [dynamic]Blob_Range
	defer delete(order)
	for s in spans {
		append(&order, ..s.ranges)
	}
	n_ranges = len(order)
	coldsort.sort_by(order[:], proc(x, y: Blob_Range) -> bool {
		return x.pc < y.pc || x.pc == y.pc && len(x.words) > len(y.words)
	})
	Run :: struct {
		pc:    u32,
		words: [dynamic]u32,
	}
	runs: [dynamic]Run
	defer {
		for r in runs {delete(r.words)}
		delete(runs)
	}
	// The run and word each placed range's bytes start at.
	place := make(map[string][2]int)
	defer delete(place)
	// The runs that reach the current pc, the newest last.
	open: [dynamic]int
	defer delete(open)
	for r in order {
		key := string(slice.to_bytes(r.words))
		if key in place {continue}
		for k := len(open) - 1; k >= 0; k -= 1 {
			o := runs[open[k]]
			if u64(o.pc) + 4 * u64(len(o.words)) < u64(r.pc) {ordered_remove(&open, k)}
		}
		placed := false
		for k := len(open) - 1; k >= 0 && !placed; k -= 1 {
			o := &runs[open[k]]
			if r.pc < o.pc || (r.pc - o.pc) % 4 != 0 {continue}
			off := int(r.pc - o.pc) / 4
			n := min(len(o.words) - off, len(r.words))
			if !slice.equal(o.words[off:][:n], r.words[:n]) {continue}
			append(&o.words, ..r.words[n:])
			place[key] = {open[k], off}
			placed = true
		}
		if placed {continue}
		append(&runs, Run{pc = r.pc})
		append(&runs[len(runs) - 1].words, ..r.words)
		append(&open, len(runs) - 1)
		place[key] = {len(runs) - 1, 0}
	}
	base := make([]u32, len(runs))
	defer delete(base)
	for r, k in runs {
		base[k] = u32(len(pool))
		append(&pool, ..r.words[:])
	}
	at = make(map[string]u32, len(place))
	for key, p in place {at[key] = base[p[0]] + u32(p[1])}
	return
}
