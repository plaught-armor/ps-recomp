package mips

import "ps:core/coldsort"

// Python difflib.SequenceMatcher over u32 words, without junk (autojunk
// False): the matching blocks, ratio, quick_ratio, real_quick_ratio and the
// opcodes, with its tie rules, so that thresholds measured with difflib
// (tools/symbolmap in BozoEngine) mean the same here. Allocates in the temp
// allocator.

Block :: struct {
	a, b, size: int,
}

Op_Tag :: enum u8 {
	Equal,
	Replace,
	Delete,
	Insert,
}

Opcode :: struct {
	tag:            Op_Tag,
	i1, i2, j1, j2: int,
}

// b's positions per word, ascending.
@(private = "file")
b2j_build :: proc(b: []u32) -> map[u32][dynamic]int {
	m := make(map[u32][dynamic]int, context.temp_allocator)
	for w, j in b {
		list, ok := &m[w]
		if !ok {
			m[w] = make([dynamic]int, 0, 4, context.temp_allocator)
			list = &m[w]
		}
		append(list, j)
	}
	return m
}

// The longest block a[i:i+k] == b[j:j+k] in the ranges, lowest i, then
// lowest j, on ties (difflib find_longest_match with no junk). cur and
// prev are scratch rows of len(b) + 1 zeros, left zeroed; touched lists
// cur's nonzero entries.
@(private = "file")
longest :: proc(a: []u32, b2j: map[u32][dynamic]int, alo, ahi, blo, bhi: int, cur, prev: ^[]int, touched: ^[dynamic]int) -> Block {
	best := Block{alo, blo, 0}
	prev_touched := make([dynamic]int, 0, 16, context.temp_allocator)
	for i in alo ..< ahi {
		clear(touched)
		if js, ok := b2j[a[i]]; ok {
			for j in js {
				if j < blo {continue}
				if j >= bhi {break}
				k := (j > 0 ? prev[j - 1] : 0) + 1
				cur[j] = k
				append(touched, j)
				if k > best.size {
					best = {i - k + 1, j - k + 1, k}
				}
			}
		}
		for j in prev_touched {
			prev[j] = 0
		}
		cur^, prev^ = prev^, cur^
		clear(&prev_touched)
		append(&prev_touched, ..touched[:])
	}
	for j in prev_touched {
		prev[j] = 0
	}
	return best
}

matching_blocks :: proc(a, b: []u32) -> []Block {
	b2j := b2j_build(b)
	row_a := make([]int, len(b) + 1, context.temp_allocator)
	row_b := make([]int, len(b) + 1, context.temp_allocator)
	touched := make([dynamic]int, 0, 16, context.temp_allocator)
	found := make([dynamic]Block, 0, 16, context.temp_allocator)
	queue := make([dynamic][4]int, 0, 16, context.temp_allocator)
	append(&queue, [4]int{0, len(a), 0, len(b)})
	// Each step takes one span off and adds at most two smaller ones, with a
	// block of size >= 1 between them: at most len(a) blocks.
	for step := 0; len(queue) > 0 && step <= 2 * len(a) + 1; step += 1 {
		q := pop(&queue)
		alo, ahi, blo, bhi := q[0], q[1], q[2], q[3]
		m := longest(a, b2j, alo, ahi, blo, bhi, &row_a, &row_b, &touched)
		if m.size == 0 {continue}
		append(&found, m)
		if alo < m.a && blo < m.b {
			append(&queue, [4]int{alo, m.a, blo, m.b})
		}
		if m.a + m.size < ahi && m.b + m.size < bhi {
			append(&queue, [4]int{m.a + m.size, ahi, m.b + m.size, bhi})
		}
	}
	coldsort.sort_by(found[:], proc(x, y: Block) -> bool {return x.a < y.a || x.a == y.a && x.b < y.b})
	// Adjacent blocks merged, then the sentinel.
	out := make([dynamic]Block, 0, len(found) + 1, context.temp_allocator)
	for blk in found {
		if n := len(out); n > 0 && out[n - 1].a + out[n - 1].size == blk.a && out[n - 1].b + out[n - 1].size == blk.b {
			out[n - 1].size += blk.size
			continue
		}
		append(&out, blk)
	}
	append(&out, Block{len(a), len(b), 0})
	return out[:]
}

ratio :: proc(a, b: []u32) -> f64 {
	if len(a) + len(b) == 0 {return 1}
	m := 0
	for blk in matching_blocks(a, b) {
		m += blk.size
	}
	return 2 * f64(m) / f64(len(a) + len(b))
}

// Upper bound of ratio: the words both hold, as multisets.
quick_ratio :: proc(a, b: []u32) -> f64 {
	if len(a) + len(b) == 0 {return 1}
	avail := make(map[u32]int, context.temp_allocator)
	for w in b {
		avail[w] += 1
	}
	m := 0
	for w in a {
		if n := avail[w]; n > 0 {
			avail[w] = n - 1
			m += 1
		}
	}
	return 2 * f64(m) / f64(len(a) + len(b))
}

real_quick_ratio :: proc(a, b: []u32) -> f64 {
	if len(a) + len(b) == 0 {return 1}
	return 2 * f64(min(len(a), len(b))) / f64(len(a) + len(b))
}

opcodes :: proc(a, b: []u32) -> []Opcode {
	out := make([dynamic]Opcode, 0, 16, context.temp_allocator)
	i, j := 0, 0
	for blk in matching_blocks(a, b) {
		switch {
		case i < blk.a && j < blk.b:
			append(&out, Opcode{.Replace, i, blk.a, j, blk.b})
		case i < blk.a:
			append(&out, Opcode{.Delete, i, blk.a, j, blk.b})
		case j < blk.b:
			append(&out, Opcode{.Insert, i, blk.a, j, blk.b})
		}
		i, j = blk.a + blk.size, blk.b + blk.size
		if blk.size > 0 {
			append(&out, Opcode{.Equal, blk.a, i, blk.b, j})
		}
	}
	return out[:]
}
