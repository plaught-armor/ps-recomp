// The guest fields a wasm32 function keeps in locals (Mirror), as recomp/vu
// does a VU's registers: read from memory at the function's start, written
// back at its return, and round a runtime call only those the call uses. The
// wasm engine gives the locals of a loop registers, which a load and a store
// in memory never get.
//
// Which fields a function uses is known only at its end, so a sync is an
// item of the function's (Wasm_Item), written out when it is laid out: out,
// the used fields the function writes anywhere; in, every used one.
package native

import "core:fmt"

@(private)
MIRROR_ALL := [1]Mirror_Range{{0, MIRROR_SIZE}}

// wasm32 only: the functions begun from here keep m's fields in locals,
// until the next call; {} for none. m's slices must outlive them.
mirror_begin :: proc(a: ^Asm, m: Mirror) {
	assert(a.arch == .Wasm32, "native: a mirror off wasm32")
	a.mirror = m
}

// The next call of the runtime's uses only the mirrored fields of ranges,
// whatever Mirror.calls says of its procedure. Nothing off wasm32.
mirror_touch :: proc(a: ^Asm, ranges: ..Mirror_Range) {
	if a.arch != .Wasm32 || a.wa.mirror.base == "" {return}
	clear(&a.wa.touched)
	append(&a.wa.touched, ..ranges)
	a.wa.has_touched = true
}

@(private)
mir_touched :: proc(a: ^Asm, name: string) -> []Mirror_Range {
	w := &a.wa
	if w.has_touched {
		w.has_touched = false
		return w.touched[:]
	}
	for c in w.mirror.calls {if c.name == name {return c.ranges}}
	return MIRROR_ALL[:]
}

@(private)
mir_sync :: proc(a: ^Asm, ranges: []Mirror_Range, kind: Wasm_Item_Kind) {
	w := &a.wa
	if w.mirror.base == "" || len(ranges) == 0 {return}
	wa_flush(a)
	lo := len(w.syncs)
	append(&w.syncs, ..ranges)
	append(&w.items, Wasm_Item{kind = kind, lo = lo, hi = len(w.syncs)})
}

@(private = "file")
mir_is_vec :: proc(m: ^Mirror, off: u32) -> bool {
	at := off &~ 15
	return off < m.word_at && off &~ 31 != m.halves || at == m.vecs[0] || at == m.vecs[1]
}

@(private = "file")
mir_half :: proc(m: ^Mirror, off: u32) -> bool {return off &~ 31 == m.halves}

// The local of the 16-byte field at off from import base, or 0.
@(private)
mir_vec :: proc(a: ^Asm, base: string, off: u32, store: bool) -> int {
	w := &a.wa
	if base == "" || w.mirror.base == "" {return 0}
	if base == w.mirror.scratch {
		assert(off % 16 == 0 && off < 48, "native: mirrored scratch field")
		l := &w.mir.scratch[off / 16]
		if l^ == 0 {l^ = wa_new_local(a, V128)}
		return l^
	}
	if base != w.mirror.base || off >= MIRROR_SIZE {return 0}
	fmt.assertf(off % 16 == 0 && mir_is_vec(&w.mirror, off), "native: mirrored field at %d is not 16 bytes", off)
	return mir_field(a, off, V128, store)
}

@(private = "file")
mir_field :: proc(a: ^Asm, off: u32, type: u8, store: bool) -> int {
	m := &a.wa.mir
	if m.at[off / 4] == 0 {m.at[off / 4] = wa_new_local(a, type)}
	if store {m.dirty[off / 4] = true}
	return m.at[off / 4]
}

// The local of the 32-bit word at off, or 0.
@(private)
mir_word :: proc(a: ^Asm, base: string, off: u32, store: bool) -> int {
	w := &a.wa
	if base == "" || w.mirror.base == "" {return 0}
	if base == w.mirror.scratch && off == 32 {
		if w.mir.scratch_word == 0 {w.mir.scratch_word = wa_new_local(a, I32)}
		return w.mir.scratch_word
	}
	if base != w.mirror.base || off >= MIRROR_SIZE {return 0}
	fmt.assertf(off % 4 == 0 && !mir_is_vec(&w.mirror, off) && !mir_half(&w.mirror, off), "native: mirrored field at %d is not a word", off)
	return mir_field(a, off, I32, store)
}

// wasm_imp_ldst of a mirrored field; false: it is not one.
@(private)
mir_imp_ldst :: proc(a: ^Asm, r: Reg, base: string, store: bool, off: u32, width: Width, signed: bool) -> bool {
	EXTRACT, REPLACE :: 0x1b, 0x1c // i32x4
	w := &a.wa
	if w.mirror.base == "" {return false}
	if base == w.mirror.scratch {
		if width == .B16 || off < 32 || off >= 48 {return false}
		if store {
			assert(off == 32, "native: mirrored scratch word")
			wa_get(a, wa_reg(r))
			wa_set(a, mir_word(a, base, off, true))
			return true
		}
		wa_get(a, mir_vec(a, base, 32, false))
		wa_simd(a, EXTRACT)
		emit8(a, u8(off % 16 / 4))
		wa_set(a, wa_reg(r))
		return true
	}
	if base != w.mirror.base || off >= MIRROR_SIZE {return false}
	if width == .B16 {
		fmt.assertf(mir_half(&w.mirror, off) && off % 2 == 0, "native: mirrored field at %d is not a halfword", off)
		k := int(off % 32 / 2)
		m := &w.mir
		if m.half[k] == 0 {m.half[k] = wa_new_local(a, I32)}
		if store {
			// Held zero-extended.
			m.half_dirty += {k}
			wa_get(a, wa_reg(r))
			wa_i32(a, 0xffff)
			emit8(a, I32_AND)
			wa_set(a, m.half[k])
			return true
		}
		wa_get(a, m.half[k])
		if signed {emit8(a, 0xc1)} // i32.extend16_s
		wa_set(a, wa_reg(r))
		return true
	}
	if mir_is_vec(&w.mirror, off) {
		l := mir_field(a, off &~ 15, V128, store)
		wa_get(a, l)
		if store {wa_get(a, wa_reg(r))}
		wa_simd(a, REPLACE if store else EXTRACT)
		emit8(a, u8(off % 16 / 4))
		wa_set(a, l if store else wa_reg(r))
		return true
	}
	l := mir_word(a, base, off, store)
	wa_get(a, wa_reg(r) if store else l)
	wa_set(a, l if store else wa_reg(r))
	return true
}

// The code that moves the used fields of ranges to memory (out, those the
// function writes) or from it.
@(private)
mir_emit :: proc(w: ^Wasm, body: ^[dynamic]u8, ranges: []Mirror_Range, out: bool) {
	if w.mirror.base == "" {return}
	put :: proc(body: ^[dynamic]u8, base, l: int, out: bool, op: [2]u8, simd: bool, align: u8, off: u32) {
		append(body, 0x23)
		wa_uleb(body, u64(base))
		if out {
			append(body, 0x20)
			wa_uleb(body, u64(l))
		}
		if simd {append(body, 0xfd)}
		append(body, op[0 if out else 1], align)
		wa_uleb(body, u64(off))
		if !out {
			append(body, 0x21)
			wa_uleb(body, u64(l))
		}
	}
	m := &w.mir
	for r in ranges {
		for off := r.lo &~ 3; off < r.hi; off += 4 {
			if mir_half(&w.mirror, off) {
				for k in int(off % 32 / 2) ..< int(off % 32 / 2) + 2 {
					h := w.mirror.halves + 2 * u32(k)
					if h < r.lo || h >= r.hi || m.half[k] == 0 || (out && k not_in m.half_dirty) {continue}
					put(body, w.mirror_k, m.half[k], out, {I32_STORE16, I32_LOAD16_U}, false, 1, h)
				}
				continue
			}
			l := m.at[off / 4]
			if l == 0 || (out && !m.dirty[off / 4]) {continue}
			if mir_is_vec(&w.mirror, off) {
				put(body, w.mirror_k, l, out, {V_STORE, V_LOAD}, true, 4, off)
			} else {
				put(body, w.mirror_k, l, out, {I32_STORE, I32_LOAD}, false, 2, off)
			}
		}
	}
}
