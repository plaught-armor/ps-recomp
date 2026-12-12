// coldsort sorts like core:slice and keeps equal elements in their order:
// ints, strings and a 72-byte struct, at lengths around its insertion run
// (16) and its merge widths, including the empty and one-element slices.
//
//   odin run tests/coldsort -collection:ps=.
package test_coldsort

import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:slice"
import "ps:core/coldsort"

// A wide element whose key repeats often, so ties are many.
Rec :: struct {
	key:  int,
	at:   int,
	fill: [56]u8,
}

LENGTHS :: [?]int{0, 1, 2, 3, 15, 16, 17, 31, 32, 33, 47, 64, 100, 1000, 5000}

failed := 0

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("FAIL", what)
		failed += 1
	}
}

main :: proc() {
	r := rand.create(143)
	context.random_generator = rand.default_random_generator(&r)
	for n in LENGTHS {
		ints := make([]int, n, context.temp_allocator)
		for &x in ints {x = rand.int_max(1000) - 500}
		want := slice.clone(ints, context.temp_allocator)
		slice.sort(want)
		coldsort.sort(ints)
		check(slice.equal(ints, want), fmt.tprint("ints, length", n))

		strs := make([]string, n, context.temp_allocator)
		for &s in strs {s = fmt.tprintf("s%d", rand.int_max(50))}
		wants := slice.clone(strs, context.temp_allocator)
		slice.sort(wants)
		coldsort.sort(strs)
		check(slice.equal(strs, wants), fmt.tprint("strings, length", n))

		recs := make([]Rec, n, context.temp_allocator)
		for &x, i in recs {
			x.key, x.at = rand.int_max(7), i
			x.fill[0], x.fill[55] = u8(i), u8(i >> 8)
		}
		coldsort.sort_by(recs, proc(a, b: Rec) -> bool {return a.key < b.key})
		ok := true
		for x, i in recs {
			ok &&= x.fill[0] == u8(x.at) && x.fill[55] == u8(x.at >> 8)
			if i > 0 {
				p := recs[i - 1]
				ok &&= p.key < x.key || (p.key == x.key && p.at < x.at)
			}
		}
		check(ok, fmt.tprint("records sorted, ties in order, bytes whole, length", n))
		free_all(context.temp_allocator)
	}
	// Already sorted and reversed inputs.
	up := make([]int, 100, context.temp_allocator)
	for &x, i in up {x = i}
	down := slice.clone(up, context.temp_allocator)
	slice.reverse(down)
	coldsort.sort(up)
	coldsort.sort(down)
	check(slice.equal(up, down) && slice.is_sorted(up), "sorted and reversed inputs")
	if failed > 0 {
		os.exit(1)
	}
	fmt.println("ok coldsort")
}
