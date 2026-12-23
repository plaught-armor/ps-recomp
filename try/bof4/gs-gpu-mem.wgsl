// Transfers and the read circuit, on gs-gpu-core.wgsl's local memory.

@group(0) @binding(3) var<storage, read_write> screen: array<u32>;

// UPLOAD: a workgroup a block, whose {block, 64 words, 64 of mask} lie
// where the list at U.first says.
@compute @workgroup_size(64)
fn upload(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) i: u32) {
	let r = arena[U.first + wid.x];
	let w = ((arena[r] << 6u) | i) & VMASK;
	let m = arena[r + 65u + i];
	if (m == 0u) {return;}
	let d = arena[r + 1u + i];
	if (m == 0xffffffffu) {
		vram[w] = d;
	} else {
		vram[w] = (vram[w] & ~m) | (d & m);
	}
}

var<workgroup> cp_data: array<atomic<u32>, 64>;
var<workgroup> cp_mask: array<atomic<u32>, 64>;
var<workgroup> cp_base: atomic<u32>;

// COPY: a workgroup a destination block, its pixels read from the source
// and gathered into the block's words. v[0]: sbp, sbw, spsm, sx | sy << 16;
// v[1]: dbp, dbw, dpsm, dx | dy << 16; v[2]: w, h, a block's width and
// height in pixels.
@compute @workgroup_size(64)
fn copy(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) i: u32) {
	let s = U.v[0];
	let d = U.v[1];
	let bw = U.v[2].z;
	let bh = U.v[2].w;
	let dx = d.w & 0xffffu;
	let dy = d.w >> 16u;
	let ox = ((dx / bw + wid.x) * bw) & 2047u;
	let oy = ((dy / bh + wid.y) * bh) & 2047u;
	for (var k = i; k < bw * bh; k += 64u) {
		let x = ox + k % bw;
		let y = oy + k / bw;
		let rx = (x - dx) & 2047u;
		let ry = (y - dy) & 2047u;
		let p = place(d.z, d.x, d.y, x, y);
		if (k == 0u) {atomicStore(&cp_base, p.w & ~63u);}
		if (rx >= U.v[2].x || ry >= U.v[2].y) {continue;}
		let v = read_raw(s.z, s.x, s.y, ((s.w & 0xffffu) + rx) & 2047u, ((s.w >> 16u) + ry) & 2047u);
		atomicOr(&cp_data[p.w & 63u], (v & p.m) << p.sh);
		atomicOr(&cp_mask[p.w & 63u], p.m << p.sh);
	}
	workgroupBarrier();
	let m = atomicLoad(&cp_mask[i]);
	if (m == 0u) {return;}
	let w = atomicLoad(&cp_base) + i;
	vram[w] = (vram[w] & ~m) | atomicLoad(&cp_data[i]);
}

// SCANOUT: the read circuit's rectangle as RGBA8888, 640 words a row, from
// word U.a of screen. v[0]: psm, fbp, fbw; v[1]: dbx, dby, w, h.
@compute @workgroup_size(8, 8)
fn scanout(@builtin(global_invocation_id) id: vec3<u32>) {
	if (id.x >= U.v[1].z || id.y >= U.v[1].w) {return;}
	let psm = U.v[0].x;
	var c = read_raw(psm, U.v[0].y, U.v[0].z, U.v[1].x + id.x, U.v[1].y + id.y);
	if (psm == 2u || psm == 10u) {c = ((c & 0x1fu) << 3u) | ((c & 0x3e0u) << 6u) | ((c & 0x7c00u) << 9u);}
	screen[U.a + id.y * 640u + id.x] = c | 0xff000000u;
}
