package mips

import "ps:core/coldsort"
import "core:strings"

// Symbol maps: names for an executable that lost its symbols, one
// "name 0xADDR" line per function, "#" starts a comment. The format is
// BozoEngine's (docs/specs/symbol-map.md), so maps are shared.

// addr is an instruction of img's code: an executable section's (not VU
// code), or any word of an image without sections (a PS-X EXE).
exec_addr :: proc(img: Image, addr: u32) -> bool {
	return exec_end(img, addr) != 0
}

// The end of the code addr is in (the first address past it), 0 when addr
// is not code by exec_addr's rule.
exec_end :: proc(img: Image, addr: u32) -> u64 {
	if addr & 3 != 0 {return 0}
	if len(img.sections) == 0 {
		end := u64(addr)
		for {
			if _, ok := word(img, u32(end)); !ok || end > u64(max(u32)) - 4 {break}
			end += 4
		}
		return end if end > u64(addr) else 0
	}
	for s in img.sections {
		if s.flags & SHF_EXEC == 0 || s.data == nil || strings.has_prefix(s.name, ".vu") || strings.contains(s.name, ".DVP") {
			continue
		}
		if s.addr <= addr && addr - s.addr < s.size {return u64(s.addr) + u64(s.size)}
	}
	return 0
}

// The map at path, by address (the first name read at an address). Any bad
// line refuses the whole map: not two fields, an address that is not hex,
// zero or outside img's code, a name given two addresses.
symbol_map_read :: proc(path: string, img: Image) -> (names: map[u32]string) {
	text := string(read_file(path))
	addr_of: map[string]u32
	defer delete(addr_of)
	line_no := 0
	for line in strings.split_lines_iterator(&text) {
		line_no += 1
		body := line
		if i := strings.index_byte(body, '#'); i >= 0 {body = body[:i]}
		fields := strings.fields(body)
		defer delete(fields)
		if len(fields) == 0 {continue}
		if len(fields) != 2 || !strings.has_prefix(fields[1], "0x") {
			fail("%s:%d: expected \"name 0xADDR\"", path, line_no)
		}
		addr := parse_hex(fields[1])
		if addr == 0 || !exec_addr(img, addr) {
			fail("%s:%d: %s 0x%x is not an instruction of the code", path, line_no, fields[0], addr)
		}
		if prev, seen := addr_of[fields[0]]; seen && prev != addr {
			fail("%s:%d: %s is 0x%x and 0x%x", path, line_no, fields[0], prev, addr)
		}
		addr_of[fields[0]] = addr
		if addr not_in names {names[addr] = fields[0]}
	}
	return
}

// A name without the decorations two SDK releases spell differently: a
// "ps2_" prefix, leading underscores.
canonical :: proc(name: string) -> string {
	n := strings.trim_prefix(name, "ps2_")
	return strings.trim_left(n, "_")
}

// The SDK libraries an executable links, from their "PsIIlib<name><ver>"
// strings (libgraph 2200), "name ver" sorted, one per library.
sdk_versions :: proc(raw: []u8) -> []string {
	MARK :: "PsII"
	seen: map[string]struct{}
	defer delete(seen)
	out: [dynamic]string
	s := string(raw)
	for at := 0; at < len(s); {
		i := strings.index(s[at:], MARK)
		if i < 0 {break}
		at += i + len(MARK)
		end := at
		for end < len(s) && end - at < 24 && s[end] >= ' ' && s[end] < 0x7f {end += 1}
		tag := s[at:end]
		if len(tag) < 8 || !strings.has_prefix(tag, "lib") {continue}
		ver := tag[len(tag) - 4:]
		if strings.trim_left(ver, "0123456789") != "" {continue}
		name := strings.trim_space(tag[:len(tag) - 4])
		key := strings.concatenate({name, " ", ver})
		if key in seen {
			delete(key)
			continue
		}
		seen[key] = {}
		append(&out, key)
	}
	coldsort.sort(out[:])
	return out[:]
}
