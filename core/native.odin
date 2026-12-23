// Native code from the recompiler, the file recomp/native/blob.odin writes:
// its code mapped executable with each import slot filled by name (on
// wasm32, a module the host instantiates with each slot a global). The
// console package (psx/native.odin) names the imports and puts the
// functions in its dispatch tables.
package core

import "core:fmt"
@(require) import "core:mem/virtual" // unused on wasi
import "core:os"
import "core:slice"
import "ps:core/coldsort"
import "ps:core/isa"
import "core:strconv"
import "core:strings"

// The blob file at path, in pages of its own that blob_free gives back to
// the system: a blob is read once, copied out by native_load and freed,
// and from the heap one of tens of MB stayed resident after its free
// (glibc keeps a freed chunk under 32 MiB in the heap: Nicktoons' 31.8 MiB
// blob held about 50 MiB of RSS). On WASI, from context.allocator.
blob_read :: proc(path: string) -> (blob: []u8, err: os.Error) {
	when ODIN_OS == .WASI {
		return os.read_entire_file(path, context.allocator)
	} else {
		f := os.open(path) or_return
		defer os.close(f)
		size := os.file_size(f) or_return
		if size <= 0 {return nil, nil}
		data := virtual.reserve_and_commit(uint(size)) or_return
		if _, err = os.read_full(f, data); err != nil {
			virtual.release(raw_data(data), uint(len(data)))
			return nil, err
		}
		return data, nil
	}
}

// Free a blob_read blob.
blob_free :: proc(blob: []u8) {
	when ODIN_OS == .WASI {
		delete(blob)
	} else {
		if blob != nil {virtual.release(raw_data(blob), uint(len(blob)))}
	}
}

Native_Func :: struct {
	addr, off: u32,
}

Native_Ovl :: struct {
	addr, slot, id: u32,
	sig:            [4]u32,
	off:            u32,
}

// What a span's code runs: a VU unit's microprogram, or a processor's
// function compiled from words it interpreted (core/learn.odin).
Native_Kind :: enum u32 {
	Vu0,
	Vu1,
	Psx,
	Iop,
	Ee,
}

// A native function valid only while its memory holds the words it was
// compiled from, ranges[range_first:][:n_ranges]: VU micro memory for a
// microprogram (entry 0), the processor's address space for a function
// (entered at entry).
Native_Span :: struct {
	kind:                  Native_Kind,
	entry, off:            u32,
	range_first, n_ranges: u32,
}

// n_words words from byte pc of the span's memory, at word at of the pool.
Native_Range :: struct {
	pc, n_words, at: u32,
}

// A function the blob's compiler left to the interpreter: its entry and
// its code's bytes [lo, hi).
Native_Interp :: struct {
	entry, lo, hi: u32,
}

Native_Code :: struct {
	base:   uintptr, // a function is at base + off (wasm32: table index)
	size:   int, // bytes of code at base, for unmap_code (wasm32: functions)
	funcs:  []Native_Func,
	ovls:   []Native_Ovl,
	spans:  []Native_Span,
	ranges: []Native_Range,
	pool:   []u32,
	// Fastmem (fastmem.odin): the loads that may fault, by site, the RAM
	// test their thunks make (address & outside == 0), and the bytes of
	// thunk room mapped after the code's code_size(size).
	faults:  []Native_Fault,
	outside: u32,
	room:    int,
	// Where the functions end and the compiler's slow routines start, and
	// the offset of each x86-64 shared routine after them (recomp/native
	// call_shared), rising: for perf_map alone. routines is 0 on wasm32.
	routines: u32,
	shared:   []u32,
}

NATIVE_MAGIC :: 0x4e525350 // "PSRN"
// 5: a wasm32 blob imports a shared memory (recomp/native/wasm.odin).
// 6: EE code takes cop0[9] as the base of Count (ps2/cpu count_read).
// 7: a PS1 `jr $ra` in a function that calls a routine in its own code goes
// on at that call's link (recomp/r3000 local_links).
// 8: an EE state's header (cycles, next_event, unwinding) is before r
// (ps2/cpu Cpu).
// 9: x86-64 SysV EE functions have a near entry their calls between them
// take; a host entry is a call of one shared trampoline.
// 10: x86-64 label jumps in rel8 reach are short.
// 11: x86-64 SysV EE functions keep up to four GPRs in host registers.
// 13: ranges that overlap and agree share pool words.
// 14: x86-64 VU code's vf register points past vf; an EE load goes
// straight into a cached GPR's register.
// 15: an EE GPR's field is the slot r5900.GPR_SLOT gives it.
// 16: the header counts fault sites (Native_Fault) and gives their RAM
// test; an x86-64 SysV blob made on Linux is arch 5 (fastmem.odin).
// 17: VU code lands Q and P at their cycles (ps2/vu Vu.pend, q_at, p_at),
// not by a countdown each pair.
// 18: the header ends with where the slow routines start and the count of
// shared routines, whose offsets follow the fault table.
// 19: the header ends with the vector ISA of x86-64 code (core/isa), 0 on
// the other archs; a blob made for another ISA is converted again.
NATIVE_VERSION :: 19
// Bytes of the header: magic, version, arch, then the counts and sizes,
// and last the ISA word (NATIVE_ISA_AT).
NATIVE_HEADER :: 68
NATIVE_ISA_AT :: 64

// The ISA word of the blobs this host runs: the one core/isa picks, read
// once (its setting is read at start, as the arch is fixed at build).
native_isa :: proc() -> u32 {
	@(static) got: u32
	@(static) done: bool
	if !done {
		got = u32(isa.host())
		done = true
	}
	return got
}

// The blob arch of a wasm build (recomp/native Arch .Wasm32): its code is
// a module whose functions the host puts in the runtime's function table
// (core/code_wasi.odin), and another host's machine code is refused.
NATIVE_ARCH_WASM32 :: 4

// The blob arch of a FASTMEM build: x86-64 SysV code whose EE loads may
// fault into the handler, so no other host runs it, and this one runs no
// blob of the checked form.
NATIVE_ARCH_FASTMEM :: 5

// The code this build runs (recomp/native Arch, or NATIVE_ARCH_WASM32),
// and its name there.
NATIVE_ARCH :: NATIVE_ARCH_WASM32 when ODIN_ARCH == .wasm32 else (3 when ODIN_ARCH == .arm64 else (2 when ODIN_OS == .Windows else 1))

// The arch word of the blobs this build runs: NATIVE_ARCH, or
// NATIVE_ARCH_FASTMEM for its x86-64 SysV code on a FASTMEM host
// (recomp/native blob_arch).
NATIVE_BLOB_ARCH :: NATIVE_ARCH_FASTMEM when FASTMEM else NATIVE_ARCH
NATIVE_ARCH_NAME :: "wasm32" when ODIN_ARCH == .wasm32 else ("arm64" when ODIN_ARCH == .arm64 else ("x64_win" when ODIN_OS == .Windows else "x64_sysv"))

// Executable memory is mapped in 64K units, a page on every host.
@(private)
code_size :: proc(n: int) -> int {
	return (n + 0xffff) &~ 0xffff
}

// Each of slots, 8 bytes little-endian, into text from at on: a blob's
// import slots, written while map_code's pages are still writable.
@(private)
code_slots :: proc(text: []u8, slots: []u64, at: int) {
	for v, k in slots {
		p := text[at + 8 * k:][:8]
		for b in 0 ..< 8 {p[b] = u8(v >> (8 * uint(b)))}
	}
}

// The blob's header words and import slot names (temp allocated, into
// blob), and the offset past them; err when it is no blob of this version
// and arch.
native_slots :: proc(blob: []u8) -> (h: [NATIVE_HEADER / 4]u32, slots: []string, at: int, err: string) {
	for &v in h {
		if at + 4 > len(blob) {return h, nil, 0, "short header"}
		v = u32(blob[at]) | u32(blob[at + 1]) << 8 | u32(blob[at + 2]) << 16 | u32(blob[at + 3]) << 24
		at += 4
	}
	if h[0] != NATIVE_MAGIC || h[1] != NATIVE_VERSION {
		return h, nil, 0, "not a native code file of this version"
	}
	if h[2] != NATIVE_BLOB_ARCH {
		return h, nil, 0, fmt.tprintf("built for arch %d, this host runs %d", h[2], NATIVE_BLOB_ARCH)
	}
	if h[NATIVE_ISA_AT / 4] != native_isa() {
		return h, nil, 0, fmt.tprintf("built for ISA %d, this host runs %d", h[NATIVE_ISA_AT / 4], native_isa())
	}
	if u64(h[3]) > u64(len(blob)) {return h, nil, 0, "short import table"}
	slots = make([]string, h[3], context.temp_allocator)
	for &name in slots {
		if at + 2 > len(blob) {return h, nil, 0, "short import table"}
		n := int(blob[at]) | int(blob[at + 1]) << 8
		at += 2
		if at + n > len(blob) {return h, nil, 0, "short import table"}
		name = string(blob[at:at + n])
		at += n
	}
	return h, slots, at, ""
}

// Whether the tables the header h counts fill the blob's n bytes from at.
// In u64, each count first checked against n: int is 32 bits on wasm32,
// where a product or the sum would wrap.
@(private = "file")
native_tables_fit :: proc(h: [NATIVE_HEADER / 4]u32, at, n: int) -> bool {
	for k in ([?]int{4, 5, 6, 7, 8, 9, 10, 12, 15}) {
		if u64(h[k]) > u64(n) {return false}
	}
	sum := 8 * u64(h[4]) + 32 * u64(h[5]) + 12 * u64(h[6]) + 20 * u64(h[7]) + 12 * u64(h[8]) + 4 * u64(h[9]) + 12 * u64(h[12]) + 4 * u64(h[15]) + u64(h[10])
	return sum == u64(n - at)
}

// The functions the blob's compiler left to the interpreter on purpose
// (recomp/native/blob.odin), temp allocated; err as native_slots, or for
// tables that do not fit the blob.
native_interp :: proc(blob: []u8) -> (interp: []Native_Interp, err: string) {
	h, _, at, serr := native_slots(blob)
	if serr != "" {return nil, serr}
	if !native_tables_fit(h, at, len(blob)) {return nil, "bad table sizes"}
	at += 8 * int(h[4]) + 32 * int(h[5])
	interp = make([]Native_Interp, h[6], context.temp_allocator)
	word :: proc(b: []u8) -> u32 {return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24}
	for &v, k in interp {
		b := blob[at + 12 * k:]
		v = {word(b), word(b[4:]), word(b[8:])}
	}
	return interp, ""
}

// Whether a wasm32 host compiles a blob's functions ahead of their first
// call, in idle time (web/native.js warm), and in what order: all First
// blobs' before any After one's. A function first called mid-game compiles
// inside that frame otherwise.
Native_Warm :: enum u32 {
	None,
	First, // learned EE code: first run mid-game, a few hundred functions
	After, // the native blob: its functions first run through the run
}

// A slot named "<import>+<bias>", the bias in decimal: the import's value
// plus the bias (recomp/native state_bias, an x86-64 state base).
@(private = "file")
biased_import :: proc(imports: map[string]u64, name: string) -> (u64, bool) {
	i := strings.last_index_byte(name, '+')
	if i <= 0 {return 0, false}
	v, ok := imports[name[:i]]
	bias, bok := strconv.parse_uint(name[i + 1:], 10)
	if !ok || !bok {return 0, false}
	return v + u64(bias), true
}

// Map the blob's code; `imports` gives each slot's value (an address or a
// constant). The tables are allocated with context.allocator. warm: see
// Native_Warm; the blob's code is the same either way.
native_load :: proc(blob: []u8, imports: map[string]u64, warm := Native_Warm.None) -> (code: Native_Code, err: string) {
	word :: proc(blob: []u8, at: ^int) -> (u32, bool) {
		if at^ + 4 > len(blob) {return 0, false}
		b := blob[at^:]
		at^ += 4
		return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24, true
	}
	h, slots, at, serr := native_slots(blob)
	if serr != "" {return {}, serr}
	n_imports, n_funcs, n_ovls, n_interp := h[3], h[4], h[5], h[6]
	n_spans, n_ranges, n_pool, size, imports_at := h[7], h[8], h[9], h[10], h[11]
	n_faults := h[12]
	if !native_tables_fit(h, at, len(blob)) {return {}, "bad table sizes"}
	// A function's offset is below imports_at; on wasm32 there is no slot
	// table (imports_at is 0), and offsets are checked once the module says
	// how many functions it has.
	limit := imports_at
	when ODIN_ARCH == .wasm32 {
		if imports_at != 0 {return {}, "bad import slots"}
		limit = max(u32)
	} else {
		if imports_at % 16 != 0 || int(imports_at) + 8 * int(n_imports) != int(size) {
			return {}, "bad import slots"
		}
	}
	defer if err != "" {
		delete(code.funcs)
		delete(code.ovls)
		delete(code.spans)
		delete(code.ranges)
		delete(code.pool)
		delete(code.faults)
		delete(code.shared)
		code = {}
	}
	code.funcs = make([]Native_Func, n_funcs)
	for &f in code.funcs {
		f.addr, _ = word(blob, &at)
		f.off, _ = word(blob, &at)
		if f.off >= limit {return code, "function outside the code"}
	}
	code.ovls = make([]Native_Ovl, n_ovls)
	for &o in code.ovls {
		o.addr, _ = word(blob, &at)
		o.slot, _ = word(blob, &at)
		o.id, _ = word(blob, &at)
		for &w in o.sig {w, _ = word(blob, &at)}
		o.off, _ = word(blob, &at)
		if o.off >= limit {return code, "function outside the code"}
	}
	at += 12 * int(n_interp) // for compilers only (native_interp)
	code.spans = make([]Native_Span, n_spans)
	for &s in code.spans {
		kind, _ := word(blob, &at)
		s.entry, _ = word(blob, &at)
		s.off, _ = word(blob, &at)
		s.range_first, _ = word(blob, &at)
		s.n_ranges, _ = word(blob, &at)
		if kind > u32(max(Native_Kind)) {return code, "bad span kind"}
		s.kind = Native_Kind(kind)
		if s.off >= limit {return code, "function outside the code"}
		if u64(s.range_first) + u64(s.n_ranges) > u64(n_ranges) {return code, "bad span ranges"}
	}
	code.ranges = make([]Native_Range, n_ranges)
	for &r in code.ranges {
		r.pc, _ = word(blob, &at)
		r.n_words, _ = word(blob, &at)
		r.at, _ = word(blob, &at)
		if r.pc % 4 != 0 || u64(r.at) + u64(r.n_words) > u64(n_pool) {return code, "bad span range"}
	}
	code.pool = make([]u32, n_pool)
	for &w in code.pool {w, _ = word(blob, &at)}
	// Fault sites rise, and each one's load, slow routine and done are in
	// the code: the handler searches them and jumps to what they say.
	if n_faults != 0 && !FASTMEM {return code, "fastmem code on a host without fastmem"}
	code.outside = h[13]
	code.faults = make([]Native_Fault, n_faults)
	for &f, k in code.faults {
		f.site, _ = word(blob, &at)
		f.slow, _ = word(blob, &at)
		done, _ := word(blob, &at)
		if done > 255 || f.site >= limit || f.slow >= limit || u64(f.site) + u64(done) > u64(limit) {return code, "fault site outside the code"}
		if k > 0 && f.site <= code.faults[k - 1].site {return code, "fault sites out of order"}
		f.done = u8(done)
	}
	// The routines after the functions (perf_map), each shared one in
	// order past the last.
	code.routines = h[14]
	if code.routines > limit {return code, "routines outside the code"}
	code.shared = make([]u32, h[15])
	for &s, k in code.shared {
		s, _ = word(blob, &at)
		if s < code.routines || s >= limit || (k > 0 && s <= code.shared[k - 1]) {return code, "bad shared routine"}
	}
	// No code (a learned blob of no functions): nothing to map, and no
	// function can point into it (its offsets are below limit, 0).
	if size == 0 {return code, ""}
	when ODIN_ARCH == .wasm32 {
		// The same of a disc the recompiler found no function in (a small
		// homebrew program, all left to the interpreter): its module is not
		// empty, but it puts nothing in the table.
		if len(code.funcs) == 0 && len(code.ovls) == 0 && len(code.spans) == 0 {return code, ""}
		vals := make([]u32, n_imports, context.temp_allocator)
		for name, k in slots {
			v, ok := imports[name]
			if !ok {return code, fmt.tprintf("the runtime has no %s", name)}
			if v > u64(max(u32)) {return code, fmt.tprintf("%s does not fit a wasm32 slot", name)}
			vals[k] = u32(v)
		}
		n: u32
		base := wasm_instantiate(raw_data(blob[at:]), size, raw_data(vals), n_imports, &n, warm)
		if base == 0 {return code, "the host cannot instantiate wasm32 code"}
		code.base, code.size = uintptr(base), int(n)
		outside := false
		for f in code.funcs {outside ||= f.off >= n}
		for o in code.ovls {outside ||= o.off >= n}
		for s in code.spans {outside ||= s.off >= n}
		if outside {
			// Released here: the caller's native_free must not again.
			wasm_release(base)
			code.base, code.size = 0, 0
			return code, "function outside the code"
		}
		return code, ""
	}
	slot_vals := make([]u64, n_imports, context.temp_allocator)
	for name, k in slots {
		v, ok := imports[name]
		if !ok {v, ok = biased_import(imports, name)}
		if !ok {return code, fmt.tprintf("the runtime has no %s", name)}
		slot_vals[k] = v
	}
	// Straight from the blob into the code's own pages: a copy of tens of
	// MB on the heap stayed resident after its free.
	when FASTMEM {
		// Thunk room after the code for a blob with fault sites.
		if n_faults != 0 {code.room = FASTMEM_ROOM}
		code.base = uintptr(map_code(blob[at:][:size], slot_vals, int(imports_at), code.room))
		code.size = int(size)
		fastmem_add(&code)
	} else {
		code.base = uintptr(map_code(blob[at:][:size], slot_vals, int(imports_at)))
		code.size = int(size)
	}
	when ODIN_OS == .Linux {
		if env("PERF_MAP") == "1" {perf_map(code, int(imports_at))}
	}
	return code, ""
}

// Whether this process has started its perf map: the first load writes it
// anew, over a file a past process of the same pid left; each later load
// (blob, learned code, mods) adds its own lines.
@(private = "file")
perf_map_started: bool

// /tmp/perf-<pid>.map, which Linux perf reads to name the functions in
// mapped code: one line per function, up to the next one. The slow routines
// after the last function end it: "routines" up to the first shared one, then
// one shared_<k> line each (the k-th call_shared routine in the blob).
@(private = "file")
perf_map :: proc(code: Native_Code, end: int) {
	offs := make([dynamic]int, 0, len(code.funcs) + len(code.ovls) + len(code.spans) + len(code.shared) + 2, context.temp_allocator)
	for f in code.funcs {append(&offs, int(f.off))}
	for o in code.ovls {append(&offs, int(o.off))}
	for s in code.spans {append(&offs, int(s.off))}
	if code.routines != 0 {append(&offs, int(code.routines))}
	for s in code.shared {append(&offs, int(s))}
	coldsort.sort(offs[:])
	append(&offs, end)
	sb := strings.builder_make(context.temp_allocator)
	for f in code.funcs {
		next, _ := slice.binary_search(offs[:], int(f.off))
		for offs[next] == int(f.off) {next += 1}
		fmt.sbprintfln(&sb, "%x %x fn_%08x", code.base + uintptr(f.off), offs[next] - int(f.off), f.addr)
	}
	for o in code.ovls {
		next, _ := slice.binary_search(offs[:], int(o.off))
		for offs[next] == int(o.off) {next += 1}
		fmt.sbprintfln(&sb, "%x %x ovl_%08x", code.base + uintptr(o.off), offs[next] - int(o.off), o.addr)
	}
	for s, k in code.spans {
		next, _ := slice.binary_search(offs[:], int(s.off))
		for offs[next] == int(s.off) {next += 1}
		fmt.sbprintfln(&sb, "%x %x %v_%d_%08x", code.base + uintptr(s.off), offs[next] - int(s.off), s.kind, k, s.entry)
	}
	if code.routines != 0 {
		next, _ := slice.binary_search(offs[:], int(code.routines))
		for offs[next] == int(code.routines) {next += 1}
		if offs[next] > int(code.routines) {
			fmt.sbprintfln(&sb, "%x %x routines", code.base + uintptr(code.routines), offs[next] - int(code.routines))
		}
	}
	for s, k in code.shared {
		next, _ := slice.binary_search(offs[:], int(s))
		for offs[next] == int(s) {next += 1}
		fmt.sbprintfln(&sb, "%x %x shared_%d", code.base + uintptr(s), offs[next] - int(s), k)
	}
	path := fmt.tprintf("/tmp/perf-%d.map", os.get_pid())
	flags := perf_map_started ? os.File_Flags{.Write, .Create, .Append} : os.File_Flags{.Write, .Create, .Trunc}
	perf_map_started = true
	f, err := os.open(path, flags, os.Permissions_Default_File)
	if err == nil {
		_, err = os.write(f, sb.buf[:])
		os.close(f)
	}
	if err != nil {
		fmt.eprintfln("native: %s: %v", path, err)
	}
}

// Free what native_load returned: the mapped code and the tables.
native_free :: proc(code: ^Native_Code) {
	if code.base != 0 {
		when ODIN_ARCH == .wasm32 {
			wasm_release(u32(code.base))
		} else when FASTMEM {
			fastmem_remove(code)
			unmap_code(rawptr(code.base), code.size, code.room)
		} else {
			unmap_code(rawptr(code.base), code.size)
		}
	}
	delete(code.funcs)
	delete(code.ovls)
	delete(code.spans)
	delete(code.ranges)
	delete(code.pool)
	delete(code.faults)
	delete(code.shared)
	code^ = {}
}
