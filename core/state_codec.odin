// State files: the encoding of a region that holds pointers, walked by its
// Type_Info, so another process (and in time another build) can load it.
//
// Plain parts go as their bytes. A slice, dynamic array or string goes as
// its length and its elements, a map as its count and its pairs; a load
// allocates them anew with context.allocator (state_apply sets the emulated
// heap's). A pointer, procedure or other host value with no tag must be nil
// (zero): the region is then saved with nothing for it and loads it nil,
// else the region cannot be encoded and stays process-local.
//
// A struct field's `snap` tag says otherwise:
// - "own": a pointer whose object the state owns: the object goes by value
//   the first time the region reaches it, and by its index after, so two
//   pointers to one object load as two pointers to one new object. On an
//   array, slice or dynamic array it applies to each element. A region
//   registered with snap_add_own is "own" as a whole.
// - "keep": a binding made at init that every process makes the same (a
//   slice of a fixed buffer, a renderer's entry point): nothing is saved
//   and a load leaves it as it is.
// - "drop": state the machine rebuilds as it runs (a cache): nothing is
//   saved and a load zeroes it.
//
// state_layout_hash names a type's layout (field names, offsets, tags,
// sizes, at any depth), so a load sees a region whose layout changed even
// when its size did not, and translates it field by field
// (state_xlate.odin).
package core

import "base:runtime"
import "core:mem"
import "core:reflect"

@(private)
Codec_Mode :: enum u8 {
	None,
	Own,
	Keep,
	Drop,
}

// The region's bytes so far, and, across the codec section, the owned
// objects already written by index: an object two regions point to with
// "own" is written once, and loads as one object.
@(private)
Codec_Put :: struct {
	d:     ^[dynamic]u8,
	seen:  map[rawptr]i32,
	order: [dynamic]rawptr, // seen's objects by index
	why:   string, // the path to what could not be encoded
	// When set: the start of each piece of memory the walk read through a
	// slice, dynamic array, string, map or owned pointer (a load frees the
	// heap blocks these start, as the decoded copies replace them).
	reach: ^[dynamic]rawptr,
	// When set: the non-zero words of "keep" fields, which may point into
	// the heap without the walk reaching it, and which a load leaves as
	// they are. ("drop" fields load zeroed, so none of theirs is kept.)
	kept:  ^[dynamic]rawptr,
	// When set: a walk that goes past host values (state_cross's free of a
	// native build's objects), collecting each coroutine it meets.
	cos:   ^[dynamic]^Coroutine,
}

@(private = "file")
codec_reach :: proc(c: ^Codec_Put, p: rawptr) {
	if c.reach != nil && p != nil {append(c.reach, p)}
}

// A region that does not encode leaves no owned object behind (from the
// first index it may have added, at).
@(private)
codec_put_undo :: proc(c: ^Codec_Put, at: int) {
	for obj in c.order[at:] {delete_key(&c.seen, obj)}
	resize(&c.order, at)
}

// The region's record and read position, and, across the codec section,
// the owned objects loaded so far by index. With dry set it only checks
// the record, writing nothing.
@(private)
Codec_Get :: struct {
	src:  []u8,
	pos:  int,
	dry:  bool,
	objs: [dynamic]rawptr,
}

// Bounds a decoded length: more elements than this is a corrupt record.
@(private)
CODEC_LEN_MAX :: 1 << 26

@(private)
OWN_NIL :: i32(-1)
@(private)
OWN_NEW :: i32(-2)

@(private)
codec_mode :: proc(tag: string) -> Codec_Mode {
	switch reflect.struct_tag_get(reflect.Struct_Tag(tag), "snap") {
	case "own": return .Own
	case "keep": return .Keep
	case "drop": return .Drop
	}
	return .None
}

@(private = "file")
put_raw :: proc(c: ^Codec_Put, p: rawptr, n: int) {
	append(c.d, ..([^]u8)(p)[:n])
}

@(private = "file")
put_u64 :: proc(c: ^Codec_Put, v: u64) {
	v := v
	put_raw(c, &v, 8)
}

@(private = "file")
get_raw :: proc(c: ^Codec_Get, p: rawptr, n: int) -> bool {
	if len(c.src) - c.pos < n {return false}
	if !c.dry {mem.copy(p, &c.src[c.pos], n)}
	c.pos += n
	return true
}

@(private = "file")
get_len :: proc(c: ^Codec_Get) -> (n: int, ok: bool) {
	v: u64
	dry := c.dry
	c.dry = false
	ok = get_raw(c, &v, 8)
	c.dry = dry
	if !ok || v > CODEC_LEN_MAX {return 0, false}
	return int(v), true
}

// Whether n bytes at p are all zero: a host value that must be nil.
@(private = "file")
all_zero :: proc(p: rawptr, n: int) -> bool {
	for b in ([^]u8)(p)[:n] {
		if b != 0 {return false}
	}
	return true
}

@(private = "file")
codec_fail :: proc(c: ^Codec_Put, what: string) -> bool {
	if c.why == "" {c.why = what}
	return false
}

// Append the value at p, of type ti, to c.d; false (c.why set) when it
// holds a host value no rule covers.
@(private)
codec_put :: proc(c: ^Codec_Put, p: rawptr, ti: ^runtime.Type_Info, mode: Codec_Mode) -> bool {
	switch mode {
	case .Keep:
		if c.kept != nil {
			words := ([^]rawptr)(p)[:ti.size / size_of(rawptr)]
			for w in words {
				if w != nil {append(c.kept, w)}
			}
		}
		return true
	case .Drop: return true
	case .Own: return codec_put_own(c, p, ti)
	case .None:
	}
	if type_plain(ti) {
		put_raw(c, p, ti.size)
		return true
	}
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Struct:
		// A raw union holding pointers: which field is live is unknown.
		if .raw_union in v.flags {break}
		for i in 0 ..< int(v.field_count) {
			f := rawptr(uintptr(p) + v.offsets[i])
			if !codec_put(c, f, v.types[i], codec_mode(v.tags[i])) {
				c.why = join_path(v.names[i], c.why)
				return false
			}
		}
		return true
	case ^runtime.Type_Info_Array: return codec_put_elems(c, p, v.elem, v.count)
	case ^runtime.Type_Info_Enumerated_Array: return codec_put_elems(c, p, v.elem, v.count)
	case ^runtime.Type_Info_Slice:
		s := (^runtime.Raw_Slice)(p)^
		put_u64(c, u64(s.len))
		codec_reach(c, s.data)
		return codec_put_elems(c, s.data, v.elem, s.len)
	case ^runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)^
		put_u64(c, u64(a.len))
		codec_reach(c, a.data)
		return codec_put_elems(c, a.data, v.elem, a.len)
	case ^runtime.Type_Info_String:
		if v.is_cstring {break}
		s := (^runtime.Raw_String)(p)^
		put_u64(c, u64(s.len))
		codec_reach(c, s.data)
		put_raw(c, s.data, s.len)
		return true
	case ^runtime.Type_Info_Map: return codec_put_map(c, p, ti, v)
	}
	// A pointer, procedure, cstring, any, typeid or union of them: nil only.
	if !all_zero(p, ti.size) {
		if c.cos == nil {return codec_fail(c, "a host value")}
		if ti.id == typeid_of(^Coroutine) {append(c.cos, (^^Coroutine)(p)^)}
	}
	return true
}

@(private = "file")
join_path :: proc(field, rest: string) -> string {
	if rest == "" || rest[0] == '[' {return concat(field, rest)}
	return concat(field, ".", rest)
}

@(private)
concat :: proc(parts: ..string) -> string {
	n := 0
	for s in parts {n += len(s)}
	b := make([]u8, n, context.temp_allocator)
	at := 0
	for s in parts {at += copy(b[at:], s)}
	return string(b)
}

@(private = "file")
codec_put_elems :: proc(c: ^Codec_Put, p: rawptr, elem: ^runtime.Type_Info, n: int, mode := Codec_Mode.None) -> bool {
	if n == 0 {return true}
	if mode == .None && type_plain(elem) {
		put_raw(c, p, elem.size * n)
		return true
	}
	for i in 0 ..< n {
		if !codec_put(c, rawptr(uintptr(p) + uintptr(i * elem.size)), elem, mode) {
			c.why = concat("[]", c.why)
			return false
		}
	}
	return true
}

// An owned pointer: nil, an index of an object written before, or the
// object itself. Owned pointers in an array, slice or dynamic array: each.
@(private = "file")
codec_put_own :: proc(c: ^Codec_Put, p: rawptr, ti: ^runtime.Type_Info) -> bool {
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Array: return codec_put_elems(c, p, v.elem, v.count, .Own)
	case ^runtime.Type_Info_Slice:
		s := (^runtime.Raw_Slice)(p)^
		put_u64(c, u64(s.len))
		codec_reach(c, s.data)
		return codec_put_elems(c, s.data, v.elem, s.len, .Own)
	case ^runtime.Type_Info_Dynamic_Array:
		a := (^runtime.Raw_Dynamic_Array)(p)^
		put_u64(c, u64(a.len))
		codec_reach(c, a.data)
		return codec_put_elems(c, a.data, v.elem, a.len, .Own)
	case ^runtime.Type_Info_Pointer:
		obj := (^rawptr)(p)^
		if obj == nil {
			tag := OWN_NIL
			put_raw(c, &tag, 4)
			return true
		}
		if idx, ok := c.seen[obj]; ok {
			put_raw(c, &idx, 4)
			return true
		}
		if v.elem == nil {return codec_fail(c, "an owned rawptr")}
		c.seen[obj] = i32(len(c.order))
		append(&c.order, obj)
		codec_reach(c, obj)
		tag := OWN_NEW
		put_raw(c, &tag, 4)
		return codec_put(c, obj, v.elem, .None)
	}
	return codec_fail(c, "\"own\" on a value that is not a pointer")
}

@(private = "file")
codec_put_map :: proc(c: ^Codec_Put, p: rawptr, ti: ^runtime.Type_Info, v: ^runtime.Type_Info_Map) -> bool {
	m := any{p, ti.id}
	put_u64(c, u64(reflect.length(m)))
	codec_reach(c, rawptr(runtime.map_data((^runtime.Raw_Map)(p)^)))
	it := 0
	for i := 0; i < CODEC_LEN_MAX; i += 1 {
		key, val, ok := reflect.iterate_map(m, &it)
		if !ok {return true}
		if !codec_put(c, key.data, v.key, .None) || !codec_put(c, val.data, v.value, .None) {
			c.why = concat("{}", c.why)
			return false
		}
	}
	return codec_fail(c, "a map past CODEC_LEN_MAX")
}

// Read the value at p, of type ti, from c.src (with c.dry, only check it);
// false when the record does not hold one.
@(private)
codec_get :: proc(c: ^Codec_Get, p: rawptr, ti: ^runtime.Type_Info, mode: Codec_Mode) -> bool {
	switch mode {
	case .Keep: return true
	case .Drop:
		if !c.dry {mem.zero(p, ti.size)}
		return true
	case .Own: return codec_get_own(c, p, ti)
	case .None:
	}
	if type_plain(ti) {return get_raw(c, p, ti.size)}
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Struct:
		if .raw_union in v.flags {break}
		for i in 0 ..< int(v.field_count) {
			f := c.dry ? nil : rawptr(uintptr(p) + v.offsets[i])
			if !codec_get(c, f, v.types[i], codec_mode(v.tags[i])) {return false}
		}
		return true
	case ^runtime.Type_Info_Array: return codec_get_elems(c, p, v.elem, v.count)
	case ^runtime.Type_Info_Enumerated_Array: return codec_get_elems(c, p, v.elem, v.count)
	case ^runtime.Type_Info_Slice:
		n, data, ok := codec_get_block(c, v.elem)
		if ok && !c.dry {(^runtime.Raw_Slice)(p)^ = {data, n}}
		return ok
	case ^runtime.Type_Info_Dynamic_Array:
		n, data, ok := codec_get_block(c, v.elem)
		if ok && !c.dry {(^runtime.Raw_Dynamic_Array)(p)^ = {data, n, n, context.allocator}}
		return ok
	case ^runtime.Type_Info_String:
		if v.is_cstring {break}
		n, data, ok := codec_get_block(c, type_info_of(u8))
		if ok && !c.dry {(^runtime.Raw_String)(p)^ = {([^]u8)(data), n}}
		return ok
	case ^runtime.Type_Info_Map: return codec_get_map(c, p, v)
	}
	if !c.dry {mem.zero(p, ti.size)}
	return true
}

@(private = "file")
codec_get_elems :: proc(c: ^Codec_Get, p: rawptr, elem: ^runtime.Type_Info, n: int, mode := Codec_Mode.None) -> bool {
	if n == 0 {return true}
	if mode == .None && type_plain(elem) {return get_raw(c, p, elem.size * n)}
	for i in 0 ..< n {
		e := c.dry ? nil : rawptr(uintptr(p) + uintptr(i * elem.size))
		if !codec_get(c, e, elem, mode) {return false}
	}
	return true
}

// A length and that many elements, in new memory (nil when dry or empty).
@(private = "file")
codec_get_block :: proc(c: ^Codec_Get, elem: ^runtime.Type_Info, mode := Codec_Mode.None) -> (n: int, data: rawptr, ok: bool) {
	n = get_len(c) or_return
	if n == 0 {return 0, nil, true}
	if !c.dry {
		err: mem.Allocator_Error
		data, err = mem.alloc(elem.size * n, elem.align)
		if err != nil {return}
	}
	return n, data, codec_get_elems(c, data, elem, n, mode)
}

@(private = "file")
codec_get_own :: proc(c: ^Codec_Get, p: rawptr, ti: ^runtime.Type_Info) -> bool {
	#partial switch v in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Array: return codec_get_elems(c, p, v.elem, v.count, .Own)
	case ^runtime.Type_Info_Slice:
		n, data, ok := codec_get_block(c, v.elem, .Own)
		if ok && !c.dry {(^runtime.Raw_Slice)(p)^ = {data, n}}
		return ok
	case ^runtime.Type_Info_Dynamic_Array:
		n, data, ok := codec_get_block(c, v.elem, .Own)
		if ok && !c.dry {(^runtime.Raw_Dynamic_Array)(p)^ = {data, n, n, context.allocator}}
		return ok
	case ^runtime.Type_Info_Pointer:
		tag: i32
		dry := c.dry
		c.dry = false
		ok := get_raw(c, &tag, 4)
		c.dry = dry
		if !ok || v.elem == nil {return false}
		obj: rawptr
		switch {
		case tag == OWN_NIL:
		case tag >= 0:
			if int(tag) >= len(c.objs) {return false}
			obj = c.objs[tag]
		case tag == OWN_NEW:
			if !c.dry {
				err: mem.Allocator_Error
				obj, err = mem.alloc(v.elem.size, v.elem.align)
				if err != nil {return false}
			}
			append(&c.objs, obj)
			if !codec_get(c, obj, v.elem, .None) {return false}
		case: return false
		}
		if !c.dry {(^rawptr)(p)^ = obj}
		return true
	}
	return false
}

@(private = "file")
codec_get_map :: proc(c: ^Codec_Get, p: rawptr, v: ^runtime.Type_Info_Map) -> bool {
	n := get_len(c) or_return
	m := runtime.Raw_Map {
		allocator = context.allocator,
	}
	key, val: rawptr
	if !c.dry {
		key = mem.alloc(v.key.size, v.key.align, context.temp_allocator) or_else nil
		val = mem.alloc(v.value.size, v.value.align, context.temp_allocator) or_else nil
		if key == nil || val == nil {return false}
	}
	for _ in 0 ..< n {
		if !codec_get(c, key, v.key, .None) || !codec_get(c, val, v.value, .None) {return false}
		if !c.dry {
			if _, err := runtime.__dynamic_map_set_without_hash(&m, v.map_info, key, val); err != nil {return false}
		}
	}
	if !c.dry {(^runtime.Raw_Map)(p)^ = m}
	return true
}

// FNV-1a of a type's layout: kind, size and alignment at every level, and
// a struct's field names, offsets and tags. Named types count by their base
// type, so a rename alone keeps it.
state_layout_hash :: proc(ti: ^runtime.Type_Info) -> u64 {
	h := u64(0xcbf29ce484222325)
	layout_mix_type(&h, ti, 0)
	return h
}

@(private = "file")
LAYOUT_DEPTH_MAX :: 12

@(private = "file")
layout_mix :: proc(h: ^u64, b: []u8) {
	for x in b {h^ = (h^ ~ u64(x)) * 0x100000001b3}
}

@(private = "file")
layout_mix_int :: proc(h: ^u64, v: int) {
	v := u64(v)
	layout_mix(h, mem.ptr_to_bytes(&v))
}

@(private = "file")
layout_mix_type :: proc(h: ^u64, ti: ^runtime.Type_Info, depth: int) {
	if ti == nil || depth > LAYOUT_DEPTH_MAX {
		layout_mix_int(h, -1)
		return
	}
	b := runtime.type_info_base(ti)
	layout_mix_int(h, layout_kind(b))
	layout_mix_int(h, b.size)
	layout_mix_int(h, b.align)
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Struct:
		layout_mix_int(h, int(v.field_count))
		for i in 0 ..< int(v.field_count) {
			layout_mix(h, transmute([]u8)v.names[i])
			layout_mix_int(h, int(v.offsets[i]))
			layout_mix(h, transmute([]u8)v.tags[i])
			layout_mix_type(h, v.types[i], depth + 1)
		}
	case ^runtime.Type_Info_Union:
		layout_mix_int(h, len(v.variants))
		for t in v.variants {layout_mix_type(h, t, depth + 1)}
	case ^runtime.Type_Info_Array: layout_mix_type(h, v.elem, depth + 1)
	case ^runtime.Type_Info_Enumerated_Array: layout_mix_type(h, v.elem, depth + 1)
	case ^runtime.Type_Info_Slice: layout_mix_type(h, v.elem, depth + 1)
	case ^runtime.Type_Info_Dynamic_Array: layout_mix_type(h, v.elem, depth + 1)
	case ^runtime.Type_Info_Pointer: layout_mix_type(h, v.elem, depth + 1)
	case ^runtime.Type_Info_Map:
		layout_mix_type(h, v.key, depth + 1)
		layout_mix_type(h, v.value, depth + 1)
	}
}

// A number per kind of type, fixed here so it does not follow the order of
// runtime.Type_Info's variants.
@(private)
layout_kind :: proc(b: ^runtime.Type_Info) -> int {
	#partial switch v in b.variant {
	case ^runtime.Type_Info_Integer: return 1 if v.signed else 2
	case ^runtime.Type_Info_Float: return 3
	case ^runtime.Type_Info_Boolean: return 4
	case ^runtime.Type_Info_Rune: return 5
	case ^runtime.Type_Info_String: return 6 if v.is_cstring else 7
	case ^runtime.Type_Info_Pointer: return 8
	case ^runtime.Type_Info_Multi_Pointer: return 9
	case ^runtime.Type_Info_Procedure: return 10
	case ^runtime.Type_Info_Array: return 11
	case ^runtime.Type_Info_Enumerated_Array: return 12
	case ^runtime.Type_Info_Slice: return 13
	case ^runtime.Type_Info_Dynamic_Array: return 14
	case ^runtime.Type_Info_Map: return 15
	case ^runtime.Type_Info_Struct: return 16
	case ^runtime.Type_Info_Union: return 17
	case ^runtime.Type_Info_Enum: return 18
	case ^runtime.Type_Info_Bit_Set: return 19
	case ^runtime.Type_Info_Simd_Vector: return 20
	case ^runtime.Type_Info_Matrix: return 21
	case ^runtime.Type_Info_Bit_Field: return 22
	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array: return 23
	}
	return 0
}
