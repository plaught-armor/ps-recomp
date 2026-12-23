// State files: a save state written to disk, in named sections.
//
// Every region goes as a record of its name and its layout hash
// (state_layout_hash), so a load checks that this build registers the same
// state, laid out the same. Plain regions (type_plain finds them pointer-free)
// and the snap_area memory go as their bytes ("plain", "areas"); a region
// holding pointers goes encoded by its type ("codec", state_codec.odin) when
// every pointer in it is one the encoding covers. The rest (regions that
// cannot be encoded yet, the emulated heap, coroutine stacks) is only valid
// in the process that wrote it: it goes in the "local" section, stamped with
// a per-process nonce, and a load from another process refuses the file.
// Hooks with put/get add their GPU-side state ("hooks"). The "types"
// section holds each typed region's type table (state_xlate.odin): a region
// whose layout changed since the file loads its fields matched by name.
//
// A save or load runs from snap_serve like a snapshot (snap_op State_Save
// or State_Load, with state_path set), so it sees the same machine state at
// the same point. A refused load prints why and changes nothing.
package core

import "core:fmt"
import "core:mem"
import "core:os"
import "core:time"

// The id a state file passes to the save and load of hooks without
// put/get: below RB_HOOK_ID, so they treat it as a save state.
STATE_HOOK_ID :: RB_HOOK_ID - 1

// Set by the host before a State_Save or State_Load: the file, and for the
// header the disc's serial, GS scale and presented frame.
state_path: string
state_serial: string
state_scale: int
state_frame: u64

// 2: records carry a layout hash; the codec section. 4: the types section.
@(private = "file")
STATE_FORMAT :: u32(4)

@(private = "file")
State_Header :: struct #packed {
	magic:    [4]u8,
	format:   u32,
	flat:     u8,
	scale:    u8,
	_:        [2]u8,
	frame:    u64,
	serial:   [16]u8,
	commit:   [12]u8, // informative: a load does not check it
	nonce:    u64,
	sections: u32,
}

@(private = "file")
State_Section :: struct #packed {
	name:    [16]u8,
	version: u16,
	_:       [6]u8,
	bytes:   u64,
}

// In file order; a load wants exactly these.
@(private = "file")
STATE_SECTIONS :: [6]string{"plain", "areas", "codec", "local", "hooks", "types"}

@(private = "file")
SEC_PLAIN :: 0
@(private = "file")
SEC_AREAS :: 1
@(private = "file")
SEC_CODEC :: 2
@(private = "file")
SEC_LOCAL :: 3
@(private = "file")
SEC_HOOKS :: 4
@(private = "file")
SEC_TYPES :: 5

// Each region's type table, by region index: types are fixed, so built at
// the first save.
@(private = "file")
state_descs: [dynamic][]u8

// Names this process's local sections (0 until the first save or load).
@(private = "file")
state_nonce: u64

@(private)
state_buf: [dynamic]u8

// What state_build reserves past the regions and areas: the hooks' data (4
// MiB of GS memory), the encoded objects and the type tables.
@(private = "file")
STATE_ROOM :: 7 << 20

// One region's encoding, before it is known to succeed.
@(private = "file")
state_tmp: [dynamic]u8

// The file being loaded is a FLAT build's, into this native build (set by
// state_check for state_apply): it holds the Flat and Both regions
// (Snap_Model), and the console turns its FLAT state into coroutines
// (state_cross_check, state_cross_resume).
@(private = "file")
state_cross: bool

// A check that an encoded region's value in a state file must pass before
// a load puts anything in place (state_check): given the region as the
// file holds it, decoded into temp memory, why the file cannot load here,
// or "". The IOP's open disc files must reopen in this process, for one.
State_Check :: struct {
	region: rawptr,
	check:  proc(p: rawptr) -> string,
}

// Appended after the region's snap_add, on the host allocator.
state_checks: [dynamic]State_Check

when !FLAT {
	// Set by a native console that loads a FLAT build's state file. check:
	// why the state just put in place cannot go on here ("" when it can),
	// before the hooks load; a refusal puts back the state before the load.
	// resume: once the coroutines of the state before are gone and the
	// Native regions zeroed, make the console's coroutines from the Flat
	// regions and return the one to run; the Flat regions are freed and
	// zeroed after it.
	state_cross_check: proc() -> string
	state_cross_resume: proc() -> ^Coroutine

	// The native state before a FLAT build's file goes in (host memory).
	@(private = "file")
	state_pre: [dynamic]u8

	@(private = "file")
	state_pre_save :: proc() {
		d := &state_pre
		clear(d)
		put_regions(d)
		for a in snap_areas {append(d, ..a)}
		put_heap(d)
		co_stacks_put(d)
	}

	// Put it back. The Flat regions it does not hold are zeroed: what the
	// file put there is on the heap it replaces.
	@(private = "file")
	state_pre_load :: proc() {
		d := state_pre[:]
		pos := 0
		take_regions(d, &pos)
		for a in snap_areas {copy(a, take(d, &pos, len(a)))}
		take_heap(d, &pos)
		co_stacks_take(d, &pos)
		assert(pos == len(d), "state: the state before a load changed size")
		state_zero(.Flat)
		delete(state_pre)
		state_pre = nil
	}

	// After the hooks: the coroutines of the state before go (those of the
	// pool, and those state_free_reached met, cos, never started), then the
	// console makes its own (state_cross_resume).
	@(private = "file")
	state_cross_finish :: proc(cos: []^Coroutine) {
		delete(state_pre)
		state_pre = nil
		kill: [dynamic]^Coroutine
		defer delete(kill)
		for co in co_stack_owner {
			if co != nil {append(&kill, co)}
		}
		outer: for co in cos {
			for k in kill {
				if k == co {continue outer}
			}
			append(&kill, co)
		}
		for co in kill {co_kill(co, emu_allocator())}
		state_zero(.Native)
		snap_resume = state_cross_resume()
		state_free_reached(flat_only = true)
		state_zero(.Flat)
	}
}

@(private = "file")
state_zero :: proc(m: Snap_Model) {
	for r, i in snap_regions {
		if snap_region_info[i].model == m {mem.zero_slice(r)}
	}
}

// Whether region i is in the state files read or written now: one of this
// build's model, or of a FLAT build's in state_cross (never Host).
@(private = "file")
region_in :: proc(i: int) -> bool {
	m := snap_region_info[i].model
	return m == .Both || m == (Snap_Model.Flat if state_cross else Snap_Model.Native)
}

// Whether a plain record is of the press script's regions, which a file
// saved before they were host input (Snap_Model.Host) holds: a load skips it.
@(private = "file")
host_record :: proc(name: string) -> bool {
	return name == "core/input.odin:&input.watch" || name == "core/input.odin:input.script"
}

// The next plain record, past any host_record.
@(private = "file")
take_plain :: proc(sec: []u8, pos: ^int) -> (r: State_Record, ok: bool) {
	for {
		r = take_record(sec, pos) or_return
		if !host_record(r.name) {return r, true}
	}
}

@(private = "file")
state_nonce_get :: proc() -> u64 {
	if state_nonce == 0 {state_nonce = u64(time.now()._nsec) | 1}
	return state_nonce
}

@(private = "file")
state_header :: proc() -> State_Header {
	h := State_Header {
		magic    = {'P', 'S', 'R', 'S'},
		format   = STATE_FORMAT,
		flat     = u8(FLAT),
		scale    = u8(state_scale),
		frame    = state_frame,
		nonce    = state_nonce_get(),
		sections = len(STATE_SECTIONS),
	}
	copy(h.serial[:], state_serial)
	copy(h.commit[:], COMMIT)
	return h
}

// The layout hash of region i (0 for bytes of no stated type).
@(private = "file")
region_hash :: proc(i: int) -> u64 {
	info := snap_region_info[i]
	if info.ti == nil {return 0}
	h := state_layout_hash(info.ti)
	return info.own ? h ~ 0x6f776e : h // "own"
}

// How a state file encodes region i as a whole.
@(private = "file")
region_mode :: proc(i: int) -> Codec_Mode {
	return snap_region_info[i].own ? .Own : .None
}

@(private = "file")
put_value :: proc(d: ^[dynamic]u8, p: ^$T) {
	append(d, ..mem.ptr_to_bytes(p))
}

// A named record: name length u16, name, layout hash u64, size u64, bytes.
@(private = "file")
put_record :: proc(d: ^[dynamic]u8, name: string, hash: u64, b: []u8) {
	n, h, size := u16(len(name)), hash, u64(len(b))
	put_value(d, &n)
	append(d, name)
	put_value(d, &h)
	put_value(d, &size)
	append(d, ..b)
}

@(private = "file")
State_Record :: struct {
	name: string,
	hash: u64,
	b:    []u8,
}

@(private = "file")
take_record :: proc(sec: []u8, pos: ^int) -> (r: State_Record, ok: bool) {
	if len(sec) - pos^ < 2 {return}
	n := int((^u16le)(&sec[pos^])^)
	pos^ += 2
	if len(sec) - pos^ < n + 16 {return}
	r.name = string(sec[pos^:][:n])
	pos^ += n
	r.hash = u64((^u64le)(&sec[pos^])^)
	size := u64((^u64le)(&sec[pos^ + 8])^)
	pos^ += 16
	if u64(len(sec) - pos^) < size {return}
	r.b = sec[pos^:][:size]
	pos^ += int(size)
	return r, true
}

// Start a section; returns where its header is, for state_section_end.
@(private = "file")
state_section_begin :: proc(d: ^[dynamic]u8, name: string) -> int {
	s: State_Section
	copy(s.name[:], name)
	s.version = 1
	at := len(d)
	put_value(d, &s)
	return at
}

@(private = "file")
state_section_end :: proc(d: ^[dynamic]u8, at: int) {
	s := (^State_Section)(&d[at])
	s.bytes = u64(len(d) - at - size_of(State_Section))
}

// From snap_serve, with the host's allocator set.
@(private)
state_save :: proc(path: string) {
	t := time.tick_now()
	d := state_build()
	if err := os.write_entire_file(path, d); err != nil {
		fmt.eprintfln("state: cannot write %s: %v", path, err)
		return
	}
	// The vblank too: FRAMES and shots count vblanks, PS_STATE presented frames.
	fmt.eprintfln("state: saved %s at frame %d (vblank %d), %d KiB in %.2f ms", path, state_frame, vblank, len(d) >> 10,
		time.duration_milliseconds(time.tick_since(t)))
}

// A state file's bytes for the machine as it is now, in state_buf until the
// next one.
@(private)
state_build :: proc() -> []u8 {
	snap_quiet()
	d := &state_buf
	clear(d)
	// Room for the whole file at once: grown by doubling, the buffer would
	// take twice its size, and wasm memory never shrinks.
	if cap(d) == 0 {
		n := STATE_ROOM
		for a in snap_areas {n += len(a)}
		for r in snap_regions {n += len(r)}
		reserve(d, n)
	}
	h := state_header()
	put_value(d, &h)
	s := state_section_begin(d, "plain")
	for r, i in snap_regions {
		if snap_region_info[i].plain && region_in(i) {put_record(d, snap_region_info[i].name, region_hash(i), r)}
	}
	state_section_end(d, s)
	s = state_section_begin(d, "areas")
	for a, i in snap_areas {put_record(d, snap_area_names[i], 0, a)}
	state_section_end(d, s)
	local := state_put_codec(d)
	defer delete(local)
	state_put_local(d, local[:])
	s = state_section_begin(d, "hooks")
	for hk in snap_hooks {
		if hk.put != nil {hk.put(d)} else {hk.save(STATE_HOOK_ID)}
	}
	state_section_end(d, s)
	s = state_section_begin(d, "types")
	for len(state_descs) < len(snap_regions) {
		info := snap_region_info[len(state_descs)]
		append(&state_descs, desc_build(info.ti, region_mode(len(state_descs))) if info.ti != nil else nil)
	}
	for i in 0 ..< len(snap_regions) {
		if snap_region_info[i].ti != nil && region_in(i) {put_record(d, snap_region_info[i].name, region_hash(i), state_descs[i])}
	}
	state_section_end(d, s)
	return d[:]
}

// The codec section: every region that holds pointers and encodes. Returns
// the ones that do not, for the local section.
@(private = "file")
state_put_codec :: proc(d: ^[dynamic]u8) -> (local: [dynamic]int) {
	census := env("STATE_CENSUS") == "1"
	s := state_section_begin(d, "codec")
	coded, coded_bytes := 0, 0
	reach, kept: [dynamic]rawptr
	defer {
		delete(reach)
		delete(kept)
	}
	c := Codec_Put {
		d = &state_tmp,
	}
	if census {
		c.reach = &reach
		c.kept = &kept
	}
	defer {
		delete(c.seen)
		delete(c.order)
	}
	for r, i in snap_regions {
		info := snap_region_info[i]
		if info.plain || !region_in(i) {continue}
		clear(&state_tmp)
		c.why = ""
		at := len(c.order)
		if !codec_put(&c, raw_data(r), info.ti, region_mode(i)) {
			codec_put_undo(&c, at)
			append(&local, i)
			if census {fmt.eprintfln("  local %s %d: %s", info.name, len(r), c.why)}
			continue
		}
		if census && len(c.order) > at {fmt.eprintfln("  own %s: %d objects", info.name, len(c.order) - at)}
		put_record(d, info.name, region_hash(i), state_tmp[:])
		coded += 1
		coded_bytes += len(state_tmp)
	}
	state_section_end(d, s)
	if census {
		state_census(coded, coded_bytes, local[:])
		state_heap_census(reach[:], kept[:])
	}
	return
}

// The local section: a count of raw region records, then the emulated heap
// and the coroutine stacks as snap_save writes them. Under FLAT with every
// region encoded it is the count alone: the heap's state is the encoded
// regions' objects, and another process can load the file.
@(private = "file")
state_put_local :: proc(d: ^[dynamic]u8, local: []int) {
	s := state_section_begin(d, "local")
	n := u32(len(local))
	put_value(d, &n)
	for i in local {put_record(d, snap_region_info[i].name, 0, snap_regions[i])}
	if state_has_heap(n) {put_heap(d)}
	when !FLAT {co_stacks_put(d)}
	state_section_end(d, s)
}

// Whether a local section of n raw regions carries the heap.
@(private = "file")
state_has_heap :: proc(n: u32) -> bool {
	return !FLAT || n > 0
}

// Each used block of the emulated heap, by address, and its data's start.
@(private = "file")
heap_blocks :: proc() -> (blocks: [dynamic]^mem.Buddy_Block) {
	for b := emu_heap.head; b < emu_heap.tail; b = mem.buddy_block_next(b) {
		if !b.is_free {append(&blocks, b)}
	}
	return
}

@(private = "file")
block_data :: proc(b: ^mem.Buddy_Block) -> rawptr {
	return rawptr(uintptr(b) + uintptr(emu_heap.alignment))
}

// The index in blocks (by address) of the block p points into, or -1.
@(private = "file")
block_find :: proc(blocks: []^mem.Buddy_Block, p: rawptr) -> int {
	lo, hi := 0, len(blocks)
	for lo < hi {
		m := (lo + hi) / 2
		if uintptr(blocks[m]) + uintptr(blocks[m].size) <= uintptr(p) {lo = m + 1} else {hi = m}
	}
	if lo < len(blocks) && uintptr(p) >= uintptr(blocks[lo]) {return lo}
	return -1
}

// The heap blocks the encoded regions reach (data start or inside), those
// only a "keep" word points into, those both reach (a load would free them
// under the keep word: state_free_reached leaves them, and says so), and
// the rest, by call site.
@(private = "file")
state_heap_census :: proc(reach, kept: []rawptr) {
	blocks := heap_blocks()
	defer delete(blocks)
	mark := make([]u8, len(blocks)) // bit 0 reached, bit 1 kept
	defer delete(mark)
	for p in reach {
		if i := block_find(blocks[:], p); i >= 0 {mark[i] |= 1}
	}
	for p in kept {
		if i := block_find(blocks[:], p); i >= 0 {mark[i] |= 2}
	}
	n, bytes: [4]int
	Site :: struct {
		n, bytes: int,
	}
	sites: map[string]Site
	defer delete(sites)
	for b, i in blocks {
		n[mark[i]] += 1
		bytes[mark[i]] += int(b.size)
		if mark[i] == 1 {continue}
		loc, ok := heap_sites[block_data(b)]
		key := ok ? fmt.tprintf("%s:%d %s", loc.file_path, loc.line, loc.procedure) : "(before census)"
		if mark[i] == 2 {key = fmt.tprintf("kept %s", key)}
		if mark[i] == 3 {key = fmt.tprintf("REACHED AND KEPT %s", key)}
		s := sites[key]
		sites[key] = {s.n + 1, s.bytes + int(b.size)}
	}
	fmt.eprintfln("state census heap: %d blocks reached (%d bytes), %d kept (%d bytes), %d both (%d bytes), %d unreached (%d bytes)",
		n[1], bytes[1], n[2], bytes[2], n[3], bytes[3], n[0], bytes[0])
	for key, s in sites {fmt.eprintfln("  heap %s: %d blocks, %d bytes", key, s.n, s.bytes)}
}

// Before a load decodes the file's regions into new objects: free this
// process's objects they replace, found by walking its regions as a save
// does. A block reached only part way in (a slice of it) stays, as its
// start is held elsewhere; so does one a "keep" word points into, as the
// load leaves that word as it is (said on stderr: the keep field then holds
// this process's object, not the file's).
// state_cross: the walk goes past host values, collecting the coroutines it
// meets in cos (a native build's state is not all encodable); flat_only
// walks only the Flat regions, done with (state_cross_finish).
@(private = "file")
state_free_reached :: proc(cos: ^[dynamic]^Coroutine = nil, flat_only := false) {
	reach, kept: [dynamic]rawptr
	defer {
		delete(reach)
		delete(kept)
	}
	met: [dynamic]^Coroutine
	defer delete(met)
	c := Codec_Put {
		d     = &state_tmp,
		reach = &reach,
		kept  = &kept,
		cos   = cos if cos != nil || !flat_only else &met,
	}
	defer {
		delete(c.seen)
		delete(c.order)
	}
	for r, i in snap_regions {
		info := snap_region_info[i]
		if info.plain || !(info.model == .Flat if flat_only else region_in(i)) {continue}
		clear(&state_tmp)
		_ = codec_put(&c, raw_data(r), info.ti, region_mode(i))
	}
	starts: map[rawptr]struct{}
	defer delete(starts)
	for p in reach {starts[p] = {}}
	blocks := heap_blocks()
	defer delete(blocks)
	held := make([]bool, len(blocks))
	defer delete(held)
	for p in kept {
		if i := block_find(blocks[:], p); i >= 0 {held[i] = true}
	}
	free_list: [dynamic]rawptr
	defer delete(free_list)
	for b, i in blocks {
		if block_data(b) not_in starts {continue}
		if held[i] {
			loc, _ := heap_sites[block_data(b)]
			fmt.eprintfln("state load: a keep field points into a heap block the file replaces (%p, %d bytes, %s:%d); left unfreed",
				block_data(b), b.size, loc.file_path, loc.line)
			continue
		}
		append(&free_list, block_data(b))
	}
	for p in free_list {free(p, emu_allocator())}
}

// The regions a state file carries as bytes, encoded, and the ones only
// this process can load (state_put_codec lists those with why).
@(private = "file")
state_census :: proc(coded, coded_bytes: int, local: []int) {
	plain, nplain := 0, 0
	for r, i in snap_regions {
		if !snap_region_info[i].plain || !region_in(i) {continue}
		plain += len(r)
		nplain += 1
	}
	local_bytes := 0
	for i in local {local_bytes += len(snap_regions[i])}
	areas := 0
	for a in snap_areas {areas += len(a)}
	fmt.eprintfln("state census: %d regions, %d plain (%d bytes), %d encoded (%d bytes), %d local (%d bytes); %d areas (%d bytes)",
		len(snap_regions), nplain, plain, coded, coded_bytes, len(local), local_bytes, len(snap_areas), areas)
}

// A state file's sections, located and checked against this build.
@(private = "file")
State_Parts :: struct {
	sec:   [len(STATE_SECTIONS)][]u8,
	heap:  int, // where the heap starts in the local section
	// The fields added and dropped by regions whose layout changed
	// (temp allocator).
	notes: [dynamic]string,
}

// Why the file cannot load here, or "" when it can.
@(private = "file")
state_check :: proc(data: []u8, parts: ^State_Parts) -> string {
	if len(data) < size_of(State_Header) {return "too short"}
	h := (^State_Header)(raw_data(data))^
	want := state_header()
	switch {
	case h.magic != want.magic: return "not a state file"
	case h.format != STATE_FORMAT: return fmt.tprintf("format %d, this build reads %d", h.format, STATE_FORMAT)
	case h.flat != want.flat && !state_cross_can(h.flat): return "saved by the other CPU model (FLAT or native)"
	case h.serial != want.serial: return fmt.tprintf("saved from disc %s", string(cstring(raw_data(h.serial[:]))))
	case h.sections != want.sections: return fmt.tprintf("%d sections, want %d", h.sections, want.sections)
	}
	state_cross = h.flat != want.flat
	pos := size_of(State_Header)
	for name, i in STATE_SECTIONS {
		if len(data) - pos < size_of(State_Section) {return "truncated"}
		s := (^State_Section)(&data[pos])^
		pos += size_of(State_Section)
		if string(cstring(raw_data(s.name[:]))) != name {return fmt.tprintf("section %d is not %s", i, name)}
		if u64(len(data) - pos) < s.bytes {return fmt.tprintf("section %s truncated", name)}
		parts.sec[i] = data[pos:][:s.bytes]
		pos += int(s.bytes)
	}
	if pos != len(data) {return "bytes after the last section"}
	parts.notes = make([dynamic]string, context.temp_allocator)
	if why := state_check_plain(parts, parts.sec[SEC_PLAIN], true); why != "" {return why}
	if why := state_check_plain(parts, parts.sec[SEC_AREAS], false); why != "" {return why}
	if why := state_check_pointers(parts); why != "" {return why}
	if len(parts.sec[SEC_LOCAL]) > 4 && h.nonce != want.nonce {
		return "its local section (regions not encoded, heap, stacks) is from another process (PS_STATE_CENSUS=1 at save lists the regions)"
	}
	return ""
}

// Whether a file saved by a build with header flat loads here, though of
// the other model: a FLAT build's, into a native one that can (state_cross).
@(private = "file")
state_cross_can :: proc(flat: u8) -> bool {
	when FLAT {return false} else {return flat == 1 && state_cross_resume != nil && state_cross_check != nil}
}

// The records must be this build's plain regions (or areas) in order,
// with the same names; a typed region whose layout or size changed must
// translate (state_plain_xlate), an area must be the same size.
@(private = "file")
state_check_plain :: proc(parts: ^State_Parts, sec: []u8, regions: bool) -> string {
	pos, i := 0, 0
	for pos < len(sec) {
		r, ok := take_record(sec, &pos)
		if !ok {return "a record runs past its section"}
		if regions && host_record(r.name) {continue}
		want, j, found := state_nth(regions, i)
		if !found {return fmt.tprintf("file has %s, this build does not", r.name)}
		i += 1
		if r.name == want.name && r.hash == want.hash && len(r.b) == len(want.b) {continue}
		if r.name != want.name || j < 0 || snap_region_info[j].ti == nil {
			if r.name != want.name || len(r.b) != len(want.b) {
				return fmt.tprintf("record %d: file %s %d bytes, build %s %d bytes", i - 1, r.name, len(r.b), want.name, len(want.b))
			}
			return fmt.tprintf("%s: its layout changed", r.name)
		}
		if why := state_plain_xlate(parts, r, j, nil); why != "" {return why}
	}
	if want, _, found := state_nth(regions, i); found {return fmt.tprintf("file lacks %s", want.name)}
	return ""
}

// The i-th plain region or area of this build, as a record would hold it,
// and the region's index (-1 for an area).
@(private = "file")
state_nth :: proc(regions: bool, i: int) -> (r: State_Record, j: int, found: bool) {
	if !regions {
		if i >= len(snap_areas) {return}
		return {snap_area_names[i], 0, snap_areas[i]}, -1, true
	}
	n := 0
	for b, k in snap_regions {
		if !snap_region_info[k].plain || !region_in(k) {continue}
		if n == i {return {snap_region_info[k].name, region_hash(k), b}, k, true}
		n += 1
	}
	return
}

// The file's type table for the region named name.
@(private = "file")
state_desc_of :: proc(parts: ^State_Parts, name: string) -> (d: Desc, ok: bool) {
	sec := parts.sec[SEC_TYPES]
	pos := 0
	for pos < len(sec) {
		r := take_record(sec, &pos) or_return
		if r.name == name {return desc_parse(r.b)}
	}
	return
}

// Plain region j from record r, whose layout changed, into dst (nil: only
// check it, listing the fields added and dropped in parts.notes). Why it
// cannot, or "".
@(private = "file")
state_plain_xlate :: proc(parts: ^State_Parts, r: State_Record, j: int, dst: []u8) -> string {
	info := snap_region_info[j]
	d, ok := state_desc_of(parts, r.name)
	if !ok {return fmt.tprintf("%s: its layout changed", r.name)}
	if d.mode != region_mode(j) {return fmt.tprintf("%s: its snap tag changed", r.name)}
	// A region of bytes holds whole elements of its type: as many as before.
	fsz, bsz := int(d.types[0].size), info.ti.size
	if fsz == 0 || len(r.b) % fsz != 0 {return fmt.tprintf("%s: its record does not decode", r.name)}
	if len(r.b) / fsz != len(snap_regions[j]) / bsz {
		return fmt.tprintf("%s: its length changed (%d, build %d)", r.name, len(r.b) / fsz, len(snap_regions[j]) / bsz)
	}
	x := Xlate {
		types = d.types,
		rec   = r.name,
	}
	if dst == nil {
		x.notes = &parts.notes
		xlate_list(&x, 0, info.ti, false, "")
	}
	for e in 0 ..< len(r.b) / fsz {
		to := rawptr(nil) if dst == nil else rawptr(&dst[e * bsz])
		if !xlate_plain(&x, r.b[e * fsz:][:fsz], 0, to, info.ti, "") {return x.why}
	}
	return ""
}

// Encoded region j from record c, whose layout changed, through g (dry:
// only check it, listing the fields added and dropped in parts.notes),
// into the region or, when into is set, into that copy of it.
@(private = "file")
state_codec_xlate :: proc(parts: ^State_Parts, c: State_Record, j: int, g: ^Codec_Get, into: rawptr = nil) -> string {
	d, ok := state_desc_of(parts, c.name)
	if !ok {return fmt.tprintf("%s: its layout changed", c.name)}
	if d.mode != region_mode(j) {return fmt.tprintf("%s: its snap tag changed", c.name)}
	x := Xlate {
		types = d.types,
		rec   = c.name,
	}
	if g.dry {
		x.notes = &parts.notes
		xlate_list(&x, 0, snap_region_info[j].ti, d.mode == .Own, "")
	}
	g.src, g.pos = c.b, 0
	dst := rawptr(nil) if g.dry else (into if into != nil else rawptr(raw_data(snap_regions[j])))
	if !xlate(&x, g, 0, dst, snap_region_info[j].ti, d.mode, "") {return x.why}
	if g.pos != len(c.b) {return fmt.tprintf("%s: its record does not decode", c.name)}
	return ""
}

// Encoded region j from record c through each of its state_checks, decoded
// (or translated) into a copy in temp memory: why the file cannot load, or "".
@(private = "file")
state_region_check :: proc(parts: ^State_Parts, c: State_Record, j: int) -> string {
	for k in state_checks {
		if k.region != raw_data(snap_regions[j]) {continue}
		context.allocator = context.temp_allocator
		tmp := make([]u8, len(snap_regions[j]))
		g := Codec_Get {
			src = c.b,
		}
		if c.hash != region_hash(j) {
			if why := state_codec_xlate(parts, c, j, &g, raw_data(tmp)); why != "" {return why}
		} else if !codec_get(&g, raw_data(tmp), snap_region_info[j].ti, region_mode(j)) {
			return fmt.tprintf("%s: its record does not decode", c.name)
		}
		if why := k.check(raw_data(tmp)); why != "" {return why}
	}
	return ""
}

// Every region holding pointers, in build order, must be in the codec
// section (same layout, a record that decodes) or the local one (same size).
@(private = "file")
state_check_pointers :: proc(parts: ^State_Parts) -> string {
	codec, local := parts.sec[SEC_CODEC], parts.sec[SEC_LOCAL]
	if len(local) < 4 {return "local section truncated"}
	nlocal := int((^u32le)(raw_data(local))^)
	// The heap and stacks of another model's process are of no use here.
	if state_cross && nlocal != 0 {return "a FLAT build's file with regions not encoded (local)"}
	cpos, lpos := 0, 4
	g := Codec_Get {
		dry = true,
	}
	defer delete(g.objs)
	for r, j in snap_regions {
		info := snap_region_info[j]
		if info.plain || !region_in(j) {continue}
		at := cpos
		if c, ok := take_record(codec, &cpos); ok && c.name == info.name {
			if c.hash != region_hash(j) {
				if why := state_codec_xlate(parts, c, j, &g); why != "" {return why}
				if why := state_region_check(parts, c, j); why != "" {return why}
				continue
			}
			g.src, g.pos = c.b, 0
			ok = codec_get(&g, nil, info.ti, region_mode(j)) && g.pos == len(c.b)
			if !ok {return fmt.tprintf("%s: its record does not decode", c.name)}
			if why := state_region_check(parts, c, j); why != "" {return why}
			continue
		}
		cpos = at
		if nlocal == 0 {return fmt.tprintf("file lacks %s", info.name)}
		l, ok := take_record(local, &lpos)
		if !ok || l.name != info.name || len(l.b) != len(r) {return fmt.tprintf("file lacks %s, or it changed size", info.name)}
		nlocal -= 1
	}
	if cpos != len(codec) || nlocal != 0 {return "file has a region holding pointers this build does not"}
	parts.heap = lpos
	return ""
}

// From snap_serve, with the host's allocator set.
@(private)
state_load :: proc(path: string) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("state: cannot read %s: %v", path, err)
		return
	}
	defer delete(data)
	state_load_bytes(path, data)
}

// Load a state file's bytes, named name in what is printed; false, after
// saying why, with nothing changed.
@(private)
state_load_bytes :: proc(name: string, data: []u8) -> bool {
	snap_quiet()
	t := time.tick_now()
	defer state_cross = false
	parts: State_Parts
	if why := state_check(data, &parts); why != "" {
		fmt.eprintfln("state: %s not loaded: %s", name, why)
		return false
	}
	for n in parts.notes {fmt.eprintfln("state: %s", n)}
	if why := state_apply(&parts); why != "" {
		fmt.eprintfln("state: %s not loaded: %s", name, why)
		return false
	}
	fmt.eprintfln("state: loaded %s%s, %d KiB in %.2f ms", name, " (a FLAT build's)" if state_cross else "", len(data) >> 10,
		time.duration_milliseconds(time.tick_since(t)))
	return true
}

// Put a checked file's state in place: records in build order (checked),
// then the local section as snap_load reads a snapshot, then the encoded
// regions (new objects, on the heap just put back), then the hooks. In
// state_cross it is refused (why) when the console cannot go on from what
// the file holds, with the state before put back.
@(private = "file")
state_apply :: proc(parts: ^State_Parts) -> string {
	when !FLAT {if state_cross {state_pre_save()}}
	pos := 0
	for r, j in snap_regions {
		if !snap_region_info[j].plain || !region_in(j) {continue}
		rec, _ := take_plain(parts.sec[SEC_PLAIN], &pos)
		if rec.hash == region_hash(j) && len(rec.b) == len(r) {
			copy(r, rec.b)
			continue
		}
		why := state_plain_xlate(parts, rec, j, r)
		assert(why == "", "state file: a plain region changed after its check")
	}
	pos = 0
	for a in snap_areas {
		rec, _ := take_record(parts.sec[SEC_AREAS], &pos)
		copy(a, rec.b)
	}
	cos: [dynamic]^Coroutine
	defer delete(cos)
	state_apply_pointers(parts, &cos)
	when !FLAT {
		if state_cross {
			if why := state_cross_check(); why != "" {
				state_pre_load()
				return why
			}
		}
	}
	rb.count = 0 // as snap_load: the frames rollback holds are of the run before
	hooks := parts.sec[SEC_HOOKS]
	pos = 0
	for hk in snap_hooks {
		if hk.get != nil {hk.get(hooks, &pos)} else {hk.load(STATE_HOOK_ID)}
	}
	assert(pos == len(hooks), "state file: hooks section size mismatch")
	when !FLAT {if state_cross {state_cross_finish(cos[:])}}
	return ""
}

// The regions holding pointers: raw ones and the heap from the local
// section, then the encoded ones, allocated on the emulated heap. In
// state_cross the objects of this process's state are freed as under FLAT,
// and its coroutines collected in cos.
@(private = "file")
state_apply_pointers :: proc(parts: ^State_Parts, cos: ^[dynamic]^Coroutine) {
	codec, local := parts.sec[SEC_CODEC], parts.sec[SEC_LOCAL]
	lpos := 4
	for r, j in snap_regions {
		if snap_region_info[j].plain || !region_in(j) || lpos == parts.heap {continue}
		at := lpos
		l, _ := take_record(local, &lpos)
		if l.name == snap_region_info[j].name {copy(r, l.b)} else {lpos = at}
	}
	if state_cross {
		state_free_reached(cos)
	} else if state_has_heap(u32((^u32le)(raw_data(local))^)) {
		take_heap(local, &lpos)
	} else {
		state_free_reached()
	}
	when !FLAT {if !state_cross {co_stacks_take(local, &lpos)}}
	assert(lpos == len(local), "state file: local section size mismatch")
	context.allocator = emu_allocator()
	cpos := 0
	g: Codec_Get
	defer delete(g.objs)
	for r, j in snap_regions {
		info := snap_region_info[j]
		if info.plain || !region_in(j) || cpos == len(codec) {continue}
		at := cpos
		c, _ := take_record(codec, &cpos)
		if c.name != info.name {
			cpos = at
			continue
		}
		if c.hash != region_hash(j) {
			why := state_codec_xlate(parts, c, j, &g)
			assert(why == "", "state file: an encoded region changed after its check")
			continue
		}
		g.src, g.pos = c.b, 0
		ok := codec_get(&g, raw_data(r), info.ti, region_mode(j))
		assert(ok && g.pos == len(c.b), "state file: an encoded region changed after its check")
	}
}
