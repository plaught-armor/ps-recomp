// ------------------------------------------------------------------ tiles

// One workgroup draws one 16x16 tile of a frame, one invocation a pixel: it
// loads the pixel's frame and Z bits once, runs the tile's primitives over
// them in order and stores what changed. A tile holds whole blocks of every
// frame format, so no two workgroups of a dispatch touch one word; the host
// puts primitives that would in different dispatches. In a 16-bit buffer
// pixels x and x + 8 share a word, so the left one stores for both.
//
// A tile's record: tx | ty << 16, its list's offset and length, and its
// target: FBP / 32 | ZBP / 32 << 9 | FBW << 18.
var<workgroup> halves: array<u32, 256>;
var<workgroup> zhalves: array<u32, 256>;

@compute @workgroup_size(16, 16)
fn raster(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_id) lid: vec3<u32>, @builtin(local_invocation_index) li: u32) {
	let r = U.first + wid.x * 4u;
	let org = arena[r];
	let list = arena[r + 1u];
	let n = arena[r + 2u];
	let target_ = arena[r + 3u];
	let x = (org & 0xffffu) * 16u + lid.x;
	let y = (org >> 16u) * 16u + lid.y;
	let fbp = (target_ & 511u) * 32u;
	let zbp = ((target_ >> 9u) & 511u) * 32u;
	let bw = (target_ >> 18u) & 63u;

	let f16 = (F_FPSM() & 2u) != 0u;
	let z16 = (F_ZPSM() & 6u) == 2u;
	let fzx = select(0u, 24u, (F_FPSM() & 4u) != 0u);
	var fw: u32; // the frame pixel's word
	var fsh = 0u;
	var fold = 0u; // the word as it was
	own_w = 0xffffffffu;
	if (f16) {
		let a = addr16(fzx, (F_FPSM() & 1u) != 0u, fbp, bw, x, y);
		fw = a >> 1u;
		fsh = (a & 1u) * 16u;
		if (NEEDF()) {fraw = (vram[fw] >> fsh) & 0xffffu;}
	} else {
		fw = addr32(fzx, fbp, bw, x, y);
		if (NEEDF()) {
			fold = vram[fw];
			fraw = fold;
			if (F_FB24() != 0u) {fraw &= 0xffffffu;}
			own_w = fw;
			own_hi = fold & ~fraw;
		}
	}
	var zw: u32;
	var zsh = 0u;
	var zold = 0u;
	if (NEEDZ()) {
		if (z16) {
			let a = addr16(24u, (F_ZPSM() & 1u) != 0u, zbp, bw, x, y);
			zw = a >> 1u;
			zsh = (a & 1u) * 16u;
			zraw = (vram[zw] >> zsh) & 0xffffu;
		} else if (F_ZPSM() < 2u) {
			zw = addr32(24u, zbp, bw, x, y);
			zold = vram[zw];
			zraw = zold;
			if (F_ZPSM() == 1u) {zraw &= 0xffffffu;}
		}
	}

	gS = 0xffffffffu;
	for (var i = 0u; i < n; i++) {
		let p = arena[list + i];
		let lo = arena[p + 2u];
		let hi = arena[p + 3u];
		if (x < (lo & 0xffffu) || y < (lo >> 16u) || x > (hi & 0xffffu) || y > (hi >> 16u)) {continue;}
		set_state(p);
		draw_prim(p, arena[p], x, y);
	}

	if (f16) {
		halves[li] = fraw | select(0u, 0x10000u, fdirty);
	} else if (fdirty) {
		if (F_FB24() != 0u) {fraw |= fold & 0xff000000u;}
		vram[fw] = fraw;
	}
	if (NEEDZ()) {
		if (z16) {
			zhalves[li] = zraw | select(0u, 0x10000u, zdirty);
		} else if (F_ZPSM() < 2u && zdirty) {
			if (F_ZPSM() == 1u) {zraw |= zold & 0xff000000u;}
			vram[zw] = zraw;
		}
	}
	if (f16 || (NEEDZ() && z16)) {
		workgroupBarrier();
		if ((lid.x & 8u) == 0u) {
			if (f16) {store_pair(fw, halves[li], halves[li + 8u]);}
			if (NEEDZ() && z16) {store_pair(zw, zhalves[li], zhalves[li + 8u]);}
		}
	}
}

// Word w's halves, each where its bit 16 says it was written.
fn store_pair(w: u32, a: u32, b: u32) {
	if (((a | b) & 0x10000u) == 0u) {return;}
	var v = vram[w];
	if ((a & 0x10000u) != 0u) {v = (v & 0xffff0000u) | (a & 0xffffu);}
	if ((b & 0x10000u) != 0u) {v = (v & 0xffffu) | (b << 16u);}
	vram[w] = v;
}
