package r5900

// Names a stripped EE executable's SDK functions from reference ELFs that
// keep their symbols. A port of the exact and calls tiers of BozoEngine's
// tools/symbolmap/bozo_symbolmap.py (docs/specs/symbol-map.md):
//
//   MIT License, Copyright (c) 2026 The Bozos (boubou666 and Arzaroth).
//   Permission is hereby granted, free of charge, to any person obtaining a
//   copy of this software and associated documentation files, to deal in the
//   Software without restriction, subject to the following condition: the
//   above copyright notice and this permission notice shall be included in
//   all copies or substantial portions of the Software. THE SOFTWARE IS
//   PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND.
//
// Nothing is guessed: a name goes in only when one target function and one
// name are left. The target's functions are the ones discover finds (never
// its symbols, so --check runs a symbol-keeping ELF as if stripped).

import "core:path/filepath"
import "core:slice"
import "ps:core/coldsort"
import "core:strings"
import "../mips"

@(private = "file")
OP_J :: 2
@(private = "file")
OP_JAL :: 3
@(private = "file")
OP_LUI :: 15
@(private = "file")
GP :: 28
@(private = "file")
JR_RA :: 0x03E00008
@(private = "file")
SYSCALL :: 0x0000000C
@(private = "file")
LEAF_WORDS :: 12
@(private = "file")
CALLER_WORDS :: 24
@(private = "file")
MIN_WORDS :: 4

// Opcode classes, by the word's top six bits.
@(private = "file")
ALU_IMM :: bit_set[0 ..< 64]{8, 9, 10, 11, 12, 13, 14, 24, 25}
@(private = "file")
ADDRESS_ALU :: bit_set[0 ..< 64]{8, 9, 13, 24, 25}
@(private = "file")
GPR_LOADS :: bit_set[0 ..< 64]{26, 27, 30, 32, 33, 34, 35, 36, 37, 38, 39, 55}
@(private = "file")
MEM_OPS :: GPR_LOADS + bit_set[0 ..< 64]{49, 53, 31, 40, 41, 42, 43, 44, 45, 46, 57, 61, 63}

// A function's code with its relocated fields masked (jal/j targets, lui
// immediates, the low halves and offsets on a lui's register, $gp offsets),
// and the targets it calls.
Name_Body :: struct {
	masked: []u32,
	calls:  []u32,
}

name_body :: proc(start: u32, words: []u32) -> Name_Body {
	masked := make([]u32, len(words))
	calls: [dynamic]u32
	hi: bit_set[0 ..< 32] // registers holding a lui-built address
	end := u64(start) + 4 * u64(len(words))
	for w, i in words {
		pc := start + 4 * u32(i)
		op, rs, rt, rd := int(w >> 26), int(w >> 21 & 31), int(w >> 16 & 31), int(w >> 11 & 31)
		m := w
		switch {
		case op == OP_J || op == OP_JAL:
			m = w & 0xFC000000
			target := (pc + 4) & 0xF0000000 | (w & 0x3FFFFFF) << 2
			if op == OP_JAL || u64(target) < u64(start) || u64(target) >= end {append(&calls, target)}
		case op == OP_LUI:
			m = w & 0xFFFF0000
			if rt != 0 {hi += {rt}}
		case op in ALU_IMM:
			if rs in hi || rs == GP {
				m = w & 0xFFFF0000
				if rs in hi && op in ADDRESS_ALU && rt != 0 {hi += {rt}} else {hi -= {rt}}
			} else {
				hi -= {rt}
			}
		case op in MEM_OPS:
			if rs in hi || rs == GP {m = w & 0xFFFF0000}
			if op in GPR_LOADS {hi -= {rt}}
		case op == 0:
			funct := w & 63
			if (funct == 33 || funct == 45 || funct == 37) && (rs in hi || rt in hi) && rd != 0 {
				hi += {rd}
			} else if !slice.contains([]u32{8, 12, 13, 15, 24, 25, 26, 27}, funct) {
				hi -= {rd}
			}
		}
		masked[i] = m
	}
	return {masked, calls[:]}
}

// The EE kernel call a body makes (li v1,N just before syscall).
@(private)
syscall_number :: proc(masked: []u32) -> (n: i16, ok: bool) {
	for i in 1 ..< max(len(masked), 1) {
		if masked[i] == SYSCALL && masked[i - 1] >> 16 == 0x2403 {return i16(masked[i - 1] & 0xFFFF), true}
	}
	return
}

@(private)
words_at :: proc(img: mips.Image, a: u32, n: int) -> []u32 {
	out := make([dynamic]u32, 0, n)
	for i in 0 ..< n {
		w, ok := mips.word(img, a + 4 * u32(i))
		if !ok {break}
		append(&out, w)
	}
	return out[:]
}

@(private)
key_of :: proc(words: []u32) -> string {
	return string(slice.to_bytes(words))
}

Name_Ref :: struct {
	path:   string,
	img:    mips.Image,
	names:  map[u32][dynamic]string,
	bodies: map[u32]Name_Body,
	order:  [dynamic]u32, // body addresses, symbol table order
}

// The reference's FUNC symbols in its code, with their sizes (a size 0 runs
// to the next symbol, less padding that is not a return's delay slot).
name_ref_load :: proc(path: string) -> (r: Name_Ref) {
	o: mips.Options
	o.path, o.values["exe"], o.values["backend"] = path, path, "r5900"
	r.path, r.img = path, mips.load_elf(o)
	raw := mips.read_file(path)
	syms := mips.elf_symtab(raw)
	starts: mips.Set
	for s in syms {
		if mips.exec_addr(r.img, s.value) {starts[s.value] = {}}
	}
	sorted := mips.sorted_keys(starts)
	sizes: map[u32]u32
	for s in syms {
		if s.kind != mips.STT_FUNC || !mips.exec_addr(r.img, s.value) {continue}
		if strings.has_prefix(s.name, "gcc2_compiled") || strings.has_prefix(s.name, "__gnu_compiled") {continue}
		size := s.size
		if size == 0 {
			i, _ := slice.binary_search(sorted, s.value)
			if i + 1 < len(sorted) {size = sorted[i + 1] - s.value}
			for size > 4 && word0(r.img, s.value + size - 4) == 0 && word0(r.img, s.value + size - 8) != JR_RA {size -= 4}
		}
		if size < 4 {continue}
		if s.value not_in r.names {
			r.names[s.value] = {}
			append(&r.order, s.value)
		}
		append(&r.names[s.value], s.name)
		sizes[s.value] = max(sizes[s.value], size)
	}
	for a in r.order {
		r.bodies[a] = name_body(a, words_at(r.img, a, int(sizes[a] / 4)))
	}
	return
}

@(private)
word0 :: proc(img: mips.Image, a: u32) -> u32 {
	w, _ := mips.word(img, a)
	return w
}

// Of a function's names, the plainest: no leading "_", then the shortest.
@(private)
ref_name :: proc(r: ^Name_Ref, a: u32) -> string {
	best := ""
	for n in r.names[a] {
		if best == "" || name_less(n, best) {best = n}
	}
	return best
}

@(private)
name_less :: proc(a, b: string) -> bool {
	ua, ub := strings.has_prefix(a, "_"), strings.has_prefix(b, "_")
	if ua != ub {return !ua}
	if len(a) != len(b) {return len(a) < len(b)}
	return a < b
}

// The stripped executable: discovery's entries, each running to the next.
Name_Target :: struct {
	img:    mips.Image,
	starts: []u32,
	ends:   map[u32]u32,
	cache:  map[[2]u32]Name_Body,
}

name_target_load :: proc(o: mips.Options) -> (t: Name_Target) {
	t.img = mips.load_elf(o)
	funcs, _, _, _ := discover(o, t.img)
	set: mips.Set
	for f in funcs {
		if mips.exec_addr(t.img, f.entry) {set[f.entry] = {}}
	}
	t.starts = mips.sorted_keys(set)
	for s, i in t.starts {
		end := mips.exec_end(t.img, s)
		if i + 1 < len(t.starts) {end = min(end, u64(t.starts[i + 1]))}
		t.ends[s] = u32(end)
	}
	return
}

WHOLE :: max(u32)

// The masked code at start: n words, or WHOLE: up to the next start, less
// trailing zero words.
target_body :: proc(t: ^Name_Target, start: u32, n: u32) -> Name_Body {
	if b, ok := t.cache[{start, n}]; ok {return b}
	count := int(n)
	if n == WHOLE {
		count = int((t.ends[start] - start) / 4) if start in t.ends else 0
	}
	words := words_at(t.img, start, count)
	for n == WHOLE && len(words) > 1 && words[len(words) - 1] == 0 {words = words[:len(words) - 1]}
	b := name_body(start, words)
	t.cache[{start, n}] = b
	return b
}

// Code of n words at start ends there: past the code, at a start, or at a
// zero word.
@(private)
boundary_ok :: proc(t: ^Name_Target, start: u32, n: int) -> bool {
	after := start + 4 * u32(n)
	if !mips.exec_addr(t.img, after) || after in t.ends {return true}
	return word0(t.img, after) == 0
}

Named :: struct {
	name, how, detail: string,
}

Unnamed :: struct {
	reason: string,
	cands:  []u32,
}

Name_Group :: struct {
	names: []string,
	hits:  []u32,
	words: int,
}

Matcher :: struct {
	t:         ^Name_Target,
	refs:      []Name_Ref,
	named:     map[u32]Named,
	by_name:   map[string]u32,
	ambiguous: map[string]Unnamed,
	ref_of:    map[string][2]int, // name: reference index, index in its order
	by_length: [dynamic]Len_Name,
	groups:    [dynamic]Name_Group,
}

Len_Name :: struct {
	words: int,
	name:  string,
}

matcher_make :: proc(t: ^Name_Target, refs: []Name_Ref) -> (m: Matcher) {
	m.t, m.refs = t, refs
	for &r, ri in refs {
		for a, k in r.order {
			n := ref_name(&r, a)
			if n not_in m.ref_of {m.ref_of[n] = {ri, k}}
		}
	}
	for n, _ in m.ref_of {
		append(&m.by_length, Len_Name{len(ref_body(&m, n).masked), n})
	}
	coldsort.sort_by(m.by_length[:], proc(a, b: Len_Name) -> bool {return a.words < b.words || a.words == b.words && a.name < b.name})
	return
}

@(private)
ref_body :: proc(m: ^Matcher, name: string) -> Name_Body {
	at := m.ref_of[name]
	r := &m.refs[at[0]]
	return r.bodies[r.order[at[1]]]
}

@(private)
ref_file :: proc(m: ^Matcher, name: string) -> string {
	return filepath.base(m.refs[m.ref_of[name][0]].path)
}

@(private)
set_ambiguous :: proc(m: ^Matcher, name, reason: string, cands: []u32, keep_old: bool) {
	if keep_old && name in m.ambiguous {return}
	m.ambiguous[name] = {reason, slice.clone(cands)}
}

// Long enough that sharing the code means being the same function: a kernel
// call wrapper, a leaf of LEAF_WORDS or more, a caller of CALLER_WORDS or more.
@(private)
specific :: proc(sig: []u32) -> bool {
	if _, ok := syscall_number(sig); ok {return len(sig) >= MIN_WORDS}
	calls := 0
	for w in sig {
		if w >> 26 == OP_J || w >> 26 == OP_JAL {calls += 1}
	}
	return len(sig) >= (calls > 0 ? CALLER_WORDS : LEAF_WORDS)
}
