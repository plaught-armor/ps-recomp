// ------------------------------------------------------------------- bins

// Sorts a batch's primitives into cells of CELL by CELL pixels: a workgroup
// takes one of the CPU's bins of 32x32 pixels, an invocation one cell of it,
// and lists those of the bin that can reach a pixel of the cell, in order.
//
// A bin's record, eight words: x | y << 16 in bins, its list in the arena
// and that's length, its target (gs-gpu-raster.wgsl), and where its cells'
// lists go: a length for each cell, then room for all of the bin's
// primitives in each. An entry is the primitive as in the bin's list, with
// FULL when it covers all the cell.
@group(0) @binding(9) var<storage, read_write> cells_out: array<u32>;

@compute @workgroup_size(CELLS, CELLS)
fn bins(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_id) lid: vec3<u32>, @builtin(local_invocation_index) li: u32) {
	let r = (U.first >> 2u) + wid.x * 2u;
	let bin = rec[r];
	let base = rec[r + 1u].x;
	let first = vec2<i32>((vec2<u32>(bin.x & 0xffffu, bin.x >> 16u) * 32u) + lid.xy * CELL);
	let last = first + i32(CELL) - 1;
	let to = base + CELLS * CELLS + li * bin.z;
	var n = 0u;
	for (var i = 0u; i < bin.z; i++) {
		let p = arena[bin.y + i];
		let head = prim_head(p);
		let lo = vec2<i32>(vec2<u32>(head.z & 0xffffu, head.z >> 16u));
		let hi = vec2<i32>(vec2<u32>(head.w & 0xffffu, head.w >> 16u));
		if (any(last < lo) || any(first > hi)) {continue;}
		var full = all(first >= lo) && all(last <= hi);
		if (is_tri(p, head.x)) {
			let a = bitcast<vec3<i32>>(tri_rec(p, 1u).yzw);
			let b = bitcast<vec4<i32>>(tri_rec(p, 2u));
			let c = bitcast<vec4<i32>>(tri_rec(p, 3u));
			let ex = vec3<i32>(b.x, b.z, c.x);
			let ey = vec3<i32>(b.y, b.w, c.y);
			// An edge's value at the cell's first pixel, and the most and the
			// least it adds on the way to the others.
			let e = ex * first.y - ey * first.x;
			let m = i32(CELL) - 1;
			let zero = vec3<i32>(0);
			if (any(e + (max(ex, zero) - min(ey, zero)) * m < a)) {continue;}
			full = full && all(e + (min(ex, zero) - max(ey, zero)) * m >= a);
		}
		cells_out[to + n] = p | select(0u, FULL, full);
		n += 1u;
	}
	cells_out[base + li] = n;
}
