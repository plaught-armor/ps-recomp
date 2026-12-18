// State files across builds: a region whose layout changed since the file
// was written loads field by field, its fields matched by name, from the
// type table the file carries for it ("types" section).
//
// - A field only the file has is dropped; one only this build has loads
//   zeroed (a "keep" field is left as it is). The load lists both, as
//   "<record><path>: dropped" and "<record><path>: added", a path being the
//   field names from the region down, "[]" for an element.
// - A field of the same name whose kind or size changed refuses the load,
//   naming it ("<record><path>: its type changed"), as does a changed snap
//   tag or a changed array length.
// - Structs, arrays, slices, dynamic arrays, maps and owned objects follow
//   these rules at any depth. An enum loads as its backing integer: a value
//   renamed or reordered since the file is not caught. A union whose layout
//   changed refuses.
// - A field named "_" (padding) never matches: it loads zeroed.
// - Regions themselves still match by name in build order: a region added
//   or removed refuses the file.
//
// A region whose layout hash is unchanged never comes here: it loads as
// before, so the translation costs nothing when the build did not change.
package core

import "base:runtime"
import "core:mem"

// The type of a region as a state file records it: entry 0 is the region's
// type, and entries refer to each other by index (DESC_NONE for none).
@(private)
Desc_Type :: struct {
	kind:     u8, // layout_kind
	flags:    u8, // DESC_PLAIN, DESC_RAW_UNION
	size:     u32,
	hash:     u64, // state_layout_hash
	count:    u32, // an array's elements
	a, b:     u32, // the element type, or a map's key and value types
	fields:   []Desc_Field,
	variants: []u32,
}

@(private)
Desc_Field :: struct {
	name:   string,
	mode:   Codec_Mode,
	offset: u32,
	type:   u32,
}

@(private)
Desc :: struct {
	mode:  Codec_Mode, // the region's as a whole (snap_add_own: Own)
	types: []Desc_Type,
}

@(private)
DESC_PLAIN :: u8(1)
@(private)
DESC_RAW_UNION :: u8(2)
@(private)
DESC_NONE :: max(u32)

// Bounds how deep a translation goes (through owned objects as well), so a
// corrupt type table cannot recurse forever.
@(private = "file")
XLATE_DEPTH_MAX :: 1024

// The type table of ti, for a region encoded as mode, in context.allocator.
@(private)
desc_build :: proc(ti: ^runtime.Type_Info, mode: Codec_Mode) -> []u8 {
	types := make([dynamic]Desc_Type, context.temp_allocator)
	index := make(map[^runtime.Type_Info]u32, context.temp_allocator)
	desc_add(&types, &index, ti)
	out: [dynamic]u8
	append(&out, u8(mode))
	desc_put(&out, u32(len(types)))
	for t in types {
		append(&out, t.kind, t.flags)
		desc_put(&out, t.size)
		desc_put(&out, t.hash)
		switch t.kind {
		case DESC_STRUCT:
			desc_put(&out, u32(len(t.fields)))
			for f in t.fields {
				desc_put(&out, u16(len(f.name)))
				append(&out, f.name)
				append(&out, u8(f.mode))
				desc_put(&out, f.offset)
				desc_put(&out, f.type)
			}
		case DESC_ARRAY, DESC_ENUM_ARRAY:
			desc_put(&out, t.count)
			desc_put(&out, t.a)
		case DESC_PTR, DESC_SLICE, DESC_DYN: desc_put(&out, t.a)
		case DESC_MAP:
			desc_put(&out, t.a)
			desc_put(&out, t.b)
		case DESC_UNION:
			desc_put(&out, u32(len(t.variants)))
			for v in t.variants {desc_put(&out, v)}
		}
	}
	return out[:]
}

// layout_kind's numbers for the kinds a type table says more of.
@(private = "file")
DESC_PTR :: 8
@(private = "file")
DESC_ARRAY :: 11
@(private = "file")
DESC_ENUM_ARRAY :: 12
@(private = "file")
DESC_SLICE :: 13
@(private = "file")
DESC_DYN :: 14
@(private = "file")
DESC_STRING :: 7
@(private = "file")
DESC_MAP :: 15
@(private = "file")
DESC_STRUCT :: 16
@(private = "file")
DESC_UNION :: 17

@(private = "file")
desc_put :: proc(d: ^[dynamic]u8, v: $T) {
	v := v
	append(d, ..mem.ptr_to_bytes(&v))
}

// The index of ti's entry, added (with what it refers to) if new.
@(private = "file")
desc_add :: proc(types: ^[dynamic]Desc_Type, index: ^map[^runtime.Type_Info]u32, ti: ^runtime.Type_Info) -> u32 {
	if ti == nil {return DESC_NONE}
	b := runtime.type_info_base(ti)
	if i, ok := index[b]; ok {return i}
	i := u32(len(types))
	index[b] = i
	t := Desc_Type {
		kind = u8(layout_kind(b)),
		size = u32(b.size),
		hash = state_layout_hash(b),
		a    = DESC_NONE,
		b    = DESC_NONE,
	}
	if type_plain(b) {t.flags |= DESC_PLAIN}
	append(types, t)
	// types grows below, moving its entries: t's parts are gathered first,
	// then stored by index (types[i].a = desc_add(...) can write the old
	// array, its address taken before the call).
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Struct:
		t.fields = make([]Desc_Field, int(v.field_count), context.temp_allocator)
		for k in 0 ..< int(v.field_count) {
			t.fields[k] = {v.names[k], codec_mode(v.tags[k]), u32(v.offsets[k]), desc_add(types, index, v.types[k])}
		}
		if .raw_union in v.flags {t.flags |= DESC_RAW_UNION}
	case ^runtime.Type_Info_Array:
		t.count = u32(v.count)
		t.a = desc_add(types, index, v.elem)
	case ^runtime.Type_Info_Enumerated_Array:
		t.count = u32(v.count)
		t.a = desc_add(types, index, v.elem)
	case ^runtime.Type_Info_Pointer: t.a = desc_add(types, index, v.elem)
	case ^runtime.Type_Info_Slice: t.a = desc_add(types, index, v.elem)
	case ^runtime.Type_Info_Dynamic_Array: t.a = desc_add(types, index, v.elem)
	case ^runtime.Type_Info_Map:
		t.a = desc_add(types, index, v.key)
		t.b = desc_add(types, index, v.value)
	case ^runtime.Type_Info_Union:
		t.variants = make([]u32, len(v.variants), context.temp_allocator)
		for vt, k in v.variants {t.variants[k] = desc_add(types, index, vt)}
	}
	types[i] = t
	return i
}

@(private = "file")
Desc_Reader :: struct {
	b:   []u8,
	pos: int,
	ok:  bool,
}

@(private = "file")
desc_take :: proc(r: ^Desc_Reader, $T: typeid) -> (v: T) {
	if !r.ok || len(r.b) - r.pos < size_of(T) {
		r.ok = false
		return
	}
	mem.copy(&v, &r.b[r.pos], size_of(T))
	r.pos += size_of(T)
	return
}

// A record of the types section read back (names point into b), in the
// temp allocator; ok false when it does not parse.
@(private)
desc_parse :: proc(b: []u8) -> (d: Desc, ok: bool) {
	r := Desc_Reader {
		b  = b,
		ok = true,
	}
	d.mode = Codec_Mode(desc_take(&r, u8))
	n := int(desc_take(&r, u32))
	// Each entry takes at least 14 bytes.
	if !r.ok || n == 0 || n > len(b) / 14 || d.mode > .Drop {return}
	types := make([]Desc_Type, n, context.temp_allocator)
	refs_ok :: proc(t: Desc_Type, n: int) -> bool {
		if t.a != DESC_NONE && int(t.a) >= n {return false}
		if t.b != DESC_NONE && int(t.b) >= n {return false}
		for f in t.fields {
			if int(f.type) >= n || f.mode > .Drop {return false}
		}
		for v in t.variants {
			if int(v) >= n {return false}
		}
		return true
	}
	for &t in types {
		t.kind = desc_take(&r, u8)
		t.flags = desc_take(&r, u8)
		t.size = desc_take(&r, u32)
		t.hash = desc_take(&r, u64)
		t.a, t.b = DESC_NONE, DESC_NONE
		switch t.kind {
		case DESC_STRUCT:
			nf := int(desc_take(&r, u32))
			if !r.ok || nf > len(b) - r.pos {return}
			t.fields = make([]Desc_Field, nf, context.temp_allocator)
			for &f in t.fields {
				nl := int(desc_take(&r, u16))
				if !r.ok || nl > len(b) - r.pos {return}
				f.name = string(b[r.pos:][:nl])
				r.pos += nl
				f.mode = Codec_Mode(desc_take(&r, u8))
				f.offset = desc_take(&r, u32)
				f.type = desc_take(&r, u32)
			}
		case DESC_ARRAY, DESC_ENUM_ARRAY:
			t.count = desc_take(&r, u32)
			t.a = desc_take(&r, u32)
		case DESC_PTR, DESC_SLICE, DESC_DYN: t.a = desc_take(&r, u32)
		case DESC_MAP:
			t.a = desc_take(&r, u32)
			t.b = desc_take(&r, u32)
		case DESC_UNION:
			nv := int(desc_take(&r, u32))
			if !r.ok || nv > (len(b) - r.pos) / 4 {return}
			t.variants = make([]u32, nv, context.temp_allocator)
			for &v in t.variants {v = desc_take(&r, u32)}
		}
		if !r.ok || !refs_ok(t, n) {return}
	}
	if r.pos != len(b) {return}
	d.types = types
	return d, true
}

// One region's translation: the file's types, the record's name for what
// it says, and what it found.
@(private)
Xlate :: struct {
	types:  []Desc_Type,
	rec:    string,
	// The fields added and dropped, once each (xlate_list).
	notes:  ^[dynamic]string,
	seen:   map[string]struct{},
	listed: map[[2]uintptr]struct{}, // (file entry, build type) pairs listed
	why:    string, // what refused it, "<record><path>: ..."
	hashes: map[^runtime.Type_Info]u64,
	depth:  int,
}

@(private = "file")
xlate_note :: proc(x: ^Xlate, path, name, what: string) {
	if x.notes == nil {return}
	s := concat(x.rec, path, ".", name, ": ", what)
	if s in x.seen {return}
	if x.seen == nil {x.seen = make(map[string]struct{}, context.temp_allocator)}
	x.seen[s] = {}
	append(x.notes, s)
}

@(private = "file")
xlate_fail :: proc(x: ^Xlate, path, what: string) -> bool {
	if x.why == "" {x.why = concat(x.rec, path, ": ", what)}
	return false
}

// Whether the file's entry fi is ti as this build lays it out.
@(private = "file")
xlate_same :: proc(x: ^Xlate, fi: u32, ti: ^runtime.Type_Info) -> bool {
	if x.hashes == nil {x.hashes = make(map[^runtime.Type_Info]u64, context.temp_allocator)}
	h, ok := x.hashes[ti]
	if !ok {
		h = state_layout_hash(ti)
		x.hashes[ti] = h
	}
	fd := &x.types[fi]
	return fd.hash == h && int(fd.size) == ti.size && (fd.flags & DESC_PLAIN != 0) == type_plain(ti)
}

// List in x.notes the fields added and dropped between the file's type fi
// and this build's ti, wherever a load would translate them (owned: ti's
// pointers are owned objects, which load; other pointers load nil). It
// goes by the types, not the values, so a field in an empty dynamic array's
// element type is listed too.
@(private)
xlate_list :: proc(x: ^Xlate, fi: u32, ti: ^runtime.Type_Info, owned: bool, path: string) {
	if fi == DESC_NONE || ti == nil || x.depth > XLATE_DEPTH_MAX || xlate_same(x, fi, ti) {return}
	key := [2]uintptr{uintptr(fi), uintptr(ti)}
	if key in x.listed {return}
	if x.listed == nil {x.listed = make(map[[2]uintptr]struct{}, context.temp_allocator)}
	x.listed[key] = {}
	fd := &x.types[fi]
	b := runtime.type_info_base(ti)
	if int(fd.kind) != layout_kind(b) {return} // the load refuses, naming it
	x.depth += 1
	defer x.depth -= 1
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Struct:
		if .raw_union in v.flags || fd.flags & DESC_RAW_UNION != 0 {return}
		for f in fd.fields {
			if f.name != "_" && field_of(v, f.name) < 0 {xlate_note(x, path, f.name, "dropped")}
		}
		for k in 0 ..< int(v.field_count) {
			f := file_field_of(fd, v.names[k])
			if f == nil {
				if v.names[k] != "_" {xlate_note(x, path, v.names[k], "added")}
				continue
			}
			mode := codec_mode(v.tags[k])
			if mode == .Keep || mode == .Drop {continue}
			xlate_list(x, f.type, v.types[k], mode == .Own, concat(path, ".", f.name))
		}
	case ^runtime.Type_Info_Array: xlate_list(x, fd.a, v.elem, owned, concat(path, "[]"))
	case ^runtime.Type_Info_Enumerated_Array: xlate_list(x, fd.a, v.elem, owned, concat(path, "[]"))
	case ^runtime.Type_Info_Slice: xlate_list(x, fd.a, v.elem, owned, concat(path, "[]"))
	case ^runtime.Type_Info_Dynamic_Array: xlate_list(x, fd.a, v.elem, owned, concat(path, "[]"))
	case ^runtime.Type_Info_Map:
		xlate_list(x, fd.a, v.key, false, concat(path, "{}"))
		xlate_list(x, fd.b, v.value, false, concat(path, "{}"))
	case ^runtime.Type_Info_Pointer: if owned {xlate_list(x, fd.a, v.elem, false, path)}
	}
}

// The build field named name in v, or -1 ("_" never matches).
@(private = "file")
field_of :: proc(v: ^runtime.Type_Info_Struct, name: string) -> int {
	if name == "_" {return -1}
	for k in 0 ..< int(v.field_count) {
		if v.names[k] == name {return k}
	}
	return -1
}

@(private = "file")
file_field_of :: proc(fd: ^Desc_Type, name: string) -> ^Desc_Field {
	if name == "_" {return nil}
	for &f in fd.fields {
		if f.name == name {return &f}
	}
	return nil
}

@(private = "file")
at :: proc(p: rawptr, off: uintptr) -> rawptr {
	return nil if p == nil else rawptr(uintptr(p) + off)
}

// A plain value of the file's type fi, its bytes src, into dst (of this
// build's type ti; nil: only check it).
@(private)
xlate_plain :: proc(x: ^Xlate, src: []u8, fi: u32, dst: rawptr, ti: ^runtime.Type_Info, path: string) -> bool {
	fd := &x.types[fi]
	if len(src) != int(fd.size) || x.depth > XLATE_DEPTH_MAX {return xlate_fail(x, path, "its record does not decode")}
	if xlate_same(x, fi, ti) {
		if dst != nil {mem.copy(dst, raw_data(src), len(src))}
		return true
	}
	for c in state_converts {
		if c.to == ti && xlate_same(x, fi, c.from) {
			if dst != nil {c.convert(dst, raw_data(src))}
			return true
		}
	}
	b := runtime.type_info_base(ti)
	if int(fd.kind) != layout_kind(b) {return xlate_fail(x, path, "its type changed")}
	x.depth += 1
	defer x.depth -= 1
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Struct:
		if .raw_union in v.flags || fd.flags & DESC_RAW_UNION != 0 {return xlate_fail(x, path, "its type changed")}
		if dst != nil {mem.zero(dst, b.size)}
		for k in 0 ..< int(v.field_count) {
			f := file_field_of(fd, v.names[k])
			if f == nil {continue}
			p := concat(path, ".", f.name)
			size := int(x.types[f.type].size)
			if int(f.offset) + size > len(src) {return xlate_fail(x, p, "its record does not decode")}
			xlate_plain(x, src[f.offset:][:size], f.type, at(dst, v.offsets[k]), v.types[k], p) or_return
		}
		return true
	case ^runtime.Type_Info_Array: return xlate_plain_elems(x, src, fd, dst, v.elem, v.count, path)
	case ^runtime.Type_Info_Enumerated_Array: return xlate_plain_elems(x, src, fd, dst, v.elem, v.count, path)
	case ^runtime.Type_Info_Union: return xlate_fail(x, path, "its type changed")
	}
	// A number, enum (as its backing integer), bit set and the like.
	if int(fd.size) != b.size {return xlate_fail(x, path, "its type changed")}
	if dst != nil {mem.copy(dst, raw_data(src), len(src))}
	return true
}

// A plain value whose type changed in a way matching names cannot follow
// (state_convert).
@(private = "file")
State_Convert :: struct {
	to, from: ^runtime.Type_Info,
	convert:  proc(dst, src: rawptr),
}
@(private = "file")
state_converts: [dynamic]State_Convert

// Load a value of type To that a state file holds as type From (the file's
// layout of it the same as this build's From) through convert: for a type
// that changed in a way the rules above refuse, such as the same registers
// in another order. Both types plain; registered before any load.
state_convert :: proc($To, $From: typeid, convert: proc(dst: ^To, src: ^From)) {
	assert(type_plain(type_info_of(To)) && type_plain(type_info_of(From)), "state_convert: a type is not plain")
	append(&state_converts, State_Convert{to = type_info_of(To), from = type_info_of(From), convert = transmute(proc(dst, src: rawptr))convert})
}

@(private = "file")
xlate_plain_elems :: proc(x: ^Xlate, src: []u8, fd: ^Desc_Type, dst: rawptr, elem: ^runtime.Type_Info, n: int, path: string) -> bool {
	if int(fd.count) != n {return xlate_fail(x, path, "its length changed")}
	if fd.a == DESC_NONE || int(x.types[fd.a].size) * n > len(src) {return xlate_fail(x, path, "its record does not decode")}
	es := int(x.types[fd.a].size)
	p := concat(path, "[]")
	for i in 0 ..< n {
		xlate_plain(x, src[i * es:][:es], fd.a, at(dst, uintptr(i * elem.size)), elem, p) or_return
	}
	return true
}

@(private = "file")
take :: proc(g: ^Codec_Get, n: int) -> (b: []u8, ok: bool) {
	if n < 0 || len(g.src) - g.pos < n {return}
	b = g.src[g.pos:][:n]
	g.pos += n
	return b, true
}

@(private = "file")
take_len :: proc(g: ^Codec_Get) -> (n: int, ok: bool) {
	b := take(g, 8) or_return
	v := (^u64le)(raw_data(b))^
	if v > CODEC_LEN_MAX {return}
	return int(v), true
}

// New memory for n elements (nil when dry or n is 0).
@(private = "file")
xlate_alloc :: proc(g: ^Codec_Get, elem: ^runtime.Type_Info, n: int) -> (data: rawptr, ok: bool) {
	if g.dry || n == 0 {return nil, true}
	err: mem.Allocator_Error
	data, err = mem.alloc(elem.size * n, elem.align)
	return data, err == nil
}

// An encoded value of the file's type fi, read from g, into dst (of this
// build's type ti, encoded as mode; nil when g.dry).
@(private)
xlate :: proc(x: ^Xlate, g: ^Codec_Get, fi: u32, dst: rawptr, ti: ^runtime.Type_Info, mode: Codec_Mode, path: string) -> bool {
	switch mode {
	case .Keep: return true
	case .Drop:
		if !g.dry {mem.zero(dst, ti.size)}
		return true
	case .Own: return xlate_own(x, g, fi, dst, ti, path)
	case .None:
	}
	if xlate_same(x, fi, ti) {return codec_get(g, dst, ti, .None) || xlate_fail(x, path, "its record does not decode")}
	fd := &x.types[fi]
	if fd.flags & DESC_PLAIN != 0 {
		src, ok := take(g, int(fd.size))
		if !ok {return xlate_fail(x, path, "its record does not decode")}
		return xlate_plain(x, src, fi, dst, ti, path)
	}
	b := runtime.type_info_base(ti)
	if int(fd.kind) != layout_kind(b) {return xlate_fail(x, path, "its type changed")}
	if x.depth > XLATE_DEPTH_MAX {return xlate_fail(x, path, "its record does not decode")}
	x.depth += 1
	defer x.depth -= 1
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Struct:
		raw := .raw_union in v.flags
		if raw != (fd.flags & DESC_RAW_UNION != 0) {return xlate_fail(x, path, "its type changed")}
		if raw {break} // nothing in the record: it loads zeroed
		matched := make([]bool, int(v.field_count), context.temp_allocator)
		for f in fd.fields {
			k := field_of(v, f.name)
			if k < 0 {
				xlate_skip(x, g, f.type, f.mode) or_return
				continue
			}
			p := concat(path, ".", f.name)
			if f.mode != codec_mode(v.tags[k]) {return xlate_fail(x, p, "its snap tag changed")}
			matched[k] = true
			xlate(x, g, f.type, at(dst, v.offsets[k]), v.types[k], f.mode, p) or_return
		}
		for k in 0 ..< int(v.field_count) {
			if matched[k] {continue}
			if !g.dry && codec_mode(v.tags[k]) != .Keep {mem.zero(at(dst, v.offsets[k]), v.types[k].size)}
		}
		return true
	case ^runtime.Type_Info_Array: return xlate_elems(x, g, fd, dst, v.elem, v.count, .None, path)
	case ^runtime.Type_Info_Enumerated_Array: return xlate_elems(x, g, fd, dst, v.elem, v.count, .None, path)
	case ^runtime.Type_Info_Slice:
		n, data, ok := xlate_block(x, g, fd, v.elem, .None, path)
		if ok && !g.dry {(^runtime.Raw_Slice)(dst)^ = {data, n}}
		return ok
	case ^runtime.Type_Info_Dynamic_Array:
		n, data, ok := xlate_block(x, g, fd, v.elem, .None, path)
		if ok && !g.dry {(^runtime.Raw_Dynamic_Array)(dst)^ = {data, n, n, context.allocator}}
		return ok
	case ^runtime.Type_Info_Map: return xlate_map(x, g, fd, dst, v, path)
	}
	// A pointer, procedure, cstring, union holding them: nothing in the record.
	if !g.dry {mem.zero(dst, ti.size)}
	return true
}

// n elements of the file's element type into dst, an array of this build's.
@(private = "file")
xlate_elems :: proc(x: ^Xlate, g: ^Codec_Get, fd: ^Desc_Type, dst: rawptr, elem: ^runtime.Type_Info, n: int, mode: Codec_Mode, path: string) -> bool {
	if int(fd.count) != n {return xlate_fail(x, path, "its length changed")}
	return xlate_each(x, g, fd.a, dst, elem, n, mode, path)
}

@(private = "file")
xlate_each :: proc(x: ^Xlate, g: ^Codec_Get, fe: u32, dst: rawptr, elem: ^runtime.Type_Info, n: int, mode: Codec_Mode, path: string) -> bool {
	if fe == DESC_NONE {return xlate_fail(x, path, "its record does not decode")}
	p := concat(path, "[]")
	for i in 0 ..< n {
		e := at(dst, uintptr(i * elem.size))
		ok := xlate_own(x, g, fe, e, elem, p) if mode == .Own else xlate(x, g, fe, e, elem, .None, p)
		if !ok {return false}
	}
	return true
}

// A slice's or dynamic array's length and elements, in new memory.
@(private = "file")
xlate_block :: proc(x: ^Xlate, g: ^Codec_Get, fd: ^Desc_Type, elem: ^runtime.Type_Info, mode: Codec_Mode, path: string) -> (n: int, data: rawptr, ok: bool) {
	n, ok = take_len(g)
	if !ok {return 0, nil, xlate_fail(x, path, "its record does not decode")}
	data, ok = xlate_alloc(g, elem, n)
	if !ok {return 0, nil, xlate_fail(x, path, "out of memory")}
	return n, data, xlate_each(x, g, fd.a, data, elem, n, mode, path)
}

@(private = "file")
xlate_map :: proc(x: ^Xlate, g: ^Codec_Get, fd: ^Desc_Type, dst: rawptr, v: ^runtime.Type_Info_Map, path: string) -> bool {
	n, ok := take_len(g)
	if !ok || fd.a == DESC_NONE || fd.b == DESC_NONE {return xlate_fail(x, path, "its record does not decode")}
	m := runtime.Raw_Map {
		allocator = context.allocator,
	}
	key, val: rawptr
	if !g.dry {
		key = mem.alloc(v.key.size, v.key.align, context.temp_allocator) or_else nil
		val = mem.alloc(v.value.size, v.value.align, context.temp_allocator) or_else nil
		if key == nil || val == nil {return xlate_fail(x, path, "out of memory")}
	}
	p := concat(path, "{}")
	for _ in 0 ..< n {
		xlate(x, g, fd.a, key, v.key, .None, p) or_return
		xlate(x, g, fd.b, val, v.value, .None, p) or_return
		if !g.dry {
			if _, err := runtime.__dynamic_map_set_without_hash(&m, v.map_info, key, val); err != nil {return xlate_fail(x, path, "out of memory")}
		}
	}
	if !g.dry {(^runtime.Raw_Map)(dst)^ = m}
	return true
}

// An owned pointer (or an array, slice or dynamic array of them): nil, the
// index of an object loaded before, or the object, translated.
@(private = "file")
xlate_own :: proc(x: ^Xlate, g: ^Codec_Get, fi: u32, dst: rawptr, ti: ^runtime.Type_Info, path: string) -> bool {
	fd := &x.types[fi]
	b := runtime.type_info_base(ti)
	if int(fd.kind) != layout_kind(b) {return xlate_fail(x, path, "its type changed")}
	if x.depth > XLATE_DEPTH_MAX {return xlate_fail(x, path, "its record does not decode")}
	x.depth += 1
	defer x.depth -= 1
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Array: return xlate_elems(x, g, fd, dst, v.elem, v.count, .Own, path)
	case ^runtime.Type_Info_Slice:
		n, data, ok := xlate_block(x, g, fd, v.elem, .Own, path)
		if ok && !g.dry {(^runtime.Raw_Slice)(dst)^ = {data, n}}
		return ok
	case ^runtime.Type_Info_Dynamic_Array:
		n, data, ok := xlate_block(x, g, fd, v.elem, .Own, path)
		if ok && !g.dry {(^runtime.Raw_Dynamic_Array)(dst)^ = {data, n, n, context.allocator}}
		return ok
	case ^runtime.Type_Info_Pointer:
		tb, ok := take(g, 4)
		if !ok || v.elem == nil || fd.a == DESC_NONE {return xlate_fail(x, path, "its record does not decode")}
		tag := i32((^i32le)(raw_data(tb))^)
		obj: rawptr
		switch {
		case tag == OWN_NIL:
		case tag >= 0:
			if int(tag) >= len(g.objs) {return xlate_fail(x, path, "its record does not decode")}
			obj = g.objs[tag]
		case tag == OWN_NEW:
			obj, ok = xlate_alloc(g, v.elem, 1)
			if !ok {return xlate_fail(x, path, "out of memory")}
			append(&g.objs, obj)
			xlate(x, g, fd.a, obj, v.elem, .None, path) or_return
		case: return xlate_fail(x, path, "its record does not decode")
		}
		if !g.dry {(^rawptr)(dst)^ = obj}
		return true
	}
	return xlate_fail(x, path, "its record does not decode")
}

// Step over a value of the file's type fi (a field this build dropped).
// An owned object in it still takes its index, so later indices hold; a
// pointer to it from a field this build kept loads nil.
@(private = "file")
xlate_skip :: proc(x: ^Xlate, g: ^Codec_Get, fi: u32, mode: Codec_Mode) -> bool {
	if mode == .Keep || mode == .Drop {return true}
	fd := &x.types[fi]
	if x.depth > XLATE_DEPTH_MAX {return xlate_fail(x, "", "its record does not decode")}
	x.depth += 1
	defer x.depth -= 1
	if mode == .Own {
		switch fd.kind {
		case DESC_ARRAY: return xlate_skip_n(x, g, fd.a, int(fd.count), .Own)
		case DESC_SLICE, DESC_DYN:
			n, ok := take_len(g)
			return ok && xlate_skip_n(x, g, fd.a, n, .Own) || xlate_fail(x, "", "its record does not decode")
		case DESC_PTR:
			tb, ok := take(g, 4)
			if !ok || fd.a == DESC_NONE {return xlate_fail(x, "", "its record does not decode")}
			tag := i32((^i32le)(raw_data(tb))^)
			switch {
			case tag == OWN_NIL: return true
			case tag >= 0: return int(tag) < len(g.objs) || xlate_fail(x, "", "its record does not decode")
			case tag == OWN_NEW:
				append(&g.objs, nil)
				return xlate_skip(x, g, fd.a, .None)
			}
		}
		return xlate_fail(x, "", "its record does not decode")
	}
	if fd.flags & DESC_PLAIN != 0 {
		_, ok := take(g, int(fd.size))
		return ok || xlate_fail(x, "", "its record does not decode")
	}
	switch fd.kind {
	case DESC_STRUCT:
		if fd.flags & DESC_RAW_UNION != 0 {return true}
		for f in fd.fields {xlate_skip(x, g, f.type, f.mode) or_return}
	case DESC_ARRAY, DESC_ENUM_ARRAY: return xlate_skip_n(x, g, fd.a, int(fd.count), .None)
	case DESC_SLICE, DESC_DYN:
		n, ok := take_len(g)
		return ok && xlate_skip_n(x, g, fd.a, n, .None) || xlate_fail(x, "", "its record does not decode")
	case DESC_STRING:
		n, ok := take_len(g)
		_, ok2 := take(g, n)
		return ok && ok2 || xlate_fail(x, "", "its record does not decode")
	case DESC_MAP:
		n, ok := take_len(g)
		if !ok || fd.a == DESC_NONE || fd.b == DESC_NONE {return xlate_fail(x, "", "its record does not decode")}
		for _ in 0 ..< n {
			xlate_skip(x, g, fd.a, .None) or_return
			xlate_skip(x, g, fd.b, .None) or_return
		}
	}
	return true
}

@(private = "file")
xlate_skip_n :: proc(x: ^Xlate, g: ^Codec_Get, fe: u32, n: int, mode: Codec_Mode) -> bool {
	if n == 0 {return true}
	if fe == DESC_NONE {return xlate_fail(x, "", "its record does not decode")}
	if mode == .None && x.types[fe].flags & DESC_PLAIN != 0 {
		_, ok := take(g, int(x.types[fe].size) * n)
		return ok || xlate_fail(x, "", "its record does not decode")
	}
	for _ in 0 ..< n {xlate_skip(x, g, fe, mode) or_return}
	return true
}
