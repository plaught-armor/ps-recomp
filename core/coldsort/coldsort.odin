// Small sorts for code that runs rarely: loads, reports, file lists, the
// recompiler. core:slice's sorts compile a full copy of the sort for every
// element type and, at -o:speed, every comparator; from Odin dev-2026-12
// that copy is tens of KB, about 1.5 MB in all over the project's sorts.
// Here one sort over raw bytes holds the work, and each type adds only a
// short compare: a stable merge sort, insertion sort in runs of RUN, then
// merges through a buffer of the data's size. Sorts that run every frame
// stay on core:slice.
package coldsort

import "base:intrinsics"
import "core:mem"

// Sort data in ascending order. Stable.
sort :: proc(data: $T/[]$E) where intrinsics.type_is_ordered(E) {
	sort_raw(raw_data(data), len(data), size_of(E), nil, proc(_, a, b: rawptr) -> bool {
		return (^E)(a)^ < (^E)(b)^
	})
}

// Sort data so that less(a, b) holds for no b before a. Stable, so it also
// stands for slice.stable_sort_by.
sort_by :: proc(data: $T/[]$E, less: proc(a, b: E) -> bool) {
	sort_raw(raw_data(data), len(data), size_of(E), rawptr(less), proc(less, a, b: rawptr) -> bool {
		return (proc(a, b: E) -> bool)(less)((^E)(a)^, (^E)(b)^)
	})
}

// Elements sorted by insertion before the merges start.
RUN :: 16

// What sort_raw compares with: is the element at a before the one at b.
Raw_Less :: proc(ctx, a, b: rawptr) -> bool

// Sort n elements of size bytes at data with less (given ctx). Panics if
// the merge buffer cannot be had: a cold sort is never in a place that can
// go on unsorted.
@(private)
sort_raw :: proc(data: rawptr, n, size: int, ctx: rawptr, less: Raw_Less) {
	if n < 2 || size == 0 {
		return
	}
	// The buffer: n elements for the merges, then one for insertion.
	buf, err := mem.alloc_bytes_non_zeroed((n + 1) * size)
	if err != nil {
		panic("coldsort: no memory for the merge buffer")
	}
	defer mem.free_bytes(buf)
	src, dst := ([^]u8)(data), raw_data(buf)
	tmp := raw_data(buf[n * size:])
	for lo := 0; lo < n; lo += RUN {
		insertion(src, lo, min(lo + RUN, n), size, tmp, ctx, less)
	}
	// Each pass doubles the sorted width; 64 passes outlast any int count.
	for width, pass := RUN, 0; width < n && pass < 64; width, pass = width * 2, pass + 1 {
		for lo := 0; lo < n; lo += 2 * width {
			merge(src, dst, lo, min(lo + width, n), min(lo + 2 * width, n), size, ctx, less)
		}
		src, dst = dst, src
	}
	if rawptr(src) != data {
		mem.copy_non_overlapping(data, src, n * size)
	}
}

// Insertion sort of elements [lo, hi) of a, with tmp one element of room.
@(private)
insertion :: proc(a: [^]u8, lo, hi, size: int, tmp: [^]u8, ctx: rawptr, less: Raw_Less) {
	for i in lo + 1 ..< hi {
		mem.copy_non_overlapping(tmp, &a[i * size], size)
		j := i
		for j > lo && less(ctx, tmp, &a[(j - 1) * size]) {
			j -= 1
		}
		if j < i {
			mem.copy(&a[(j + 1) * size], &a[j * size], (i - j) * size)
			mem.copy_non_overlapping(&a[j * size], tmp, size)
		}
	}
}

// Merge sorted [lo, mid) and [mid, hi) of src into the same span of dst,
// taking from the left run on ties.
@(private)
merge :: proc(src, dst: [^]u8, lo, mid, hi, size: int, ctx: rawptr, less: Raw_Less) {
	i, j := lo, mid
	for k in lo ..< hi {
		from := i
		if i >= mid || (j < hi && less(ctx, &src[j * size], &src[i * size])) {
			from = j
			j += 1
		} else {
			i += 1
		}
		mem.copy_non_overlapping(&dst[k * size], &src[from * size], size)
	}
}
