// A machine's state as bytes, written and read by the same procs, for the
// PS1's states (psx/state.odin): each package passes its globals in turn,
// and load says which way they go.
package core

import "core:mem"
import "core:strings"

State_Stream :: struct {
	load: bool,
	out:  ^[dynamic]u8, // written to, when not load
	src:  []u8, // read from at pos, when load
	pos:  int,
	bad:  bool, // src ended early
}

stream_bytes :: proc(s: ^State_Stream, b: []u8) {
	if !s.load {
		append(s.out, ..b)
		return
	}
	if s.bad || s.pos + len(b) > len(s.src) {
		s.bad = true
		return
	}
	copy(b, s.src[s.pos:][:len(b)])
	s.pos += len(b)
}

// A global of a type that holds no pointer (type_plain), as its bytes.
stream_plain :: proc(s: ^State_Stream, p: ^$T, loc := #caller_location) {
	assert(type_plain(type_info_of(T)), "a state's global holds a pointer", loc)
	stream_bytes(s, mem.ptr_to_bytes(p))
}

// A global whose pointers (its dynamic arrays, a host handle) are the ones
// keep names: the rest goes as bytes, and a load leaves those as they were.
stream_struct :: proc(s: ^State_Stream, p: ^$T, keep: ..[]u8) {
	base := uintptr(p)
	held := make([dynamic]u8, context.temp_allocator)
	for k in keep {append(&held, ..k)}
	// Zeroed on the way out, so no host address is written.
	if !s.load {for k in keep {mem.zero_slice(k)}}
	stream_bytes(s, mem.ptr_to_bytes(p))
	at := 0
	for k in keep {
		assert(uintptr(raw_data(k)) - base < size_of(T))
		copy(k, held[at:][:len(k)])
		at += len(k)
	}
}

// A dynamic array of plain elements: its length, then their bytes.
stream_dyn :: proc(s: ^State_Stream, p: ^[dynamic]$E, loc := #caller_location) {
	assert(type_plain(type_info_of(E)), "a state's array holds pointers", loc)
	n := u32(len(p))
	stream_plain(s, &n)
	if s.load {
		if s.bad || int(n) * size_of(E) > len(s.src) - s.pos {
			s.bad = true
			return
		}
		resize(p, int(n))
	}
	stream_bytes(s, ([^]u8)(raw_data(p^))[:int(n) * size_of(E)])
}

// A string a load puts in a global, which keeps it.
state_string :: proc(t: string) -> string {
	return strings.clone(t, long_allocator())
}
