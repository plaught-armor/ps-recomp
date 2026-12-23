// ------------------------------------------------------------------ tiles

// One workgroup draws one tile of a frame (TW by TH pixels, the prelude's:
// 16x16, 8x8 or 16x8), one invocation a pixel: it loads the pixel's frame and
// Z bits once, runs the tile's primitives over them in order and stores what
// changed. A tile holds whole blocks of every frame format it is used with,
// so no two workgroups of a dispatch touch one word; the host puts
// primitives that would in different dispatches. In a 16-bit buffer pixels x
// and x + 8 share a word, so the left one stores for both.
//
// A primitive is drawn in two halves: whether it is seen at the pixel, and
// its colour. A pixel goes down the list keeping the last primitive seen
// (`pend`) and works out a colour only when the next one needs it, or at
// the end: what an opaque one hides is never coloured, and pixels side by
// side in different small triangles are coloured together.
//
// PART, for finding out where the time goes: 0 draws; 1 only loads and
// stores the pixels; 2 looks for what is seen but works out no colours.
//
// A tile's record: tx | ty << 16, its list's offset and length, and its
// target: FBP / 32 | ZBP / 32 << 9 | FBW << 18. A list's entry: the
// primitive's offset / 4 or its triangle's number (TRI_BASE), and above it in 12 bits its box in the tile, in
// eighths of the tile: x0, y0, x1, y1.
var<workgroup> halves: array<u32, TW * TH>;
var<workgroup> zhalves: array<u32, TW * TH>;

const NONE = 0xffffffffu;

@compute @workgroup_size(TW, TH)
fn raster(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) li: u32) {
	let r = U.first + wid.x * 4u;
	let tile = rec[r >> 2u];
	// Hardware runs neighbours in li together: QUADS makes 16 of them a
	// square of 4x4 pixels, not a row.
	var l = vec2<u32>(li % TW, li / TW);
	if (QUADS) {
		l = vec2<u32>((li & 3u) | (((li >> 4u) % (TW / 4u)) << 2u), ((li >> 2u) & 3u) | (((li >> 4u) / (TW / 4u)) << 2u));
	}
	let x = (tile.x & 0xffffu) * TW + l.x;
	let y = (tile.x >> 16u) * TH + l.y;
	let fbp = (tile.w & 511u) * 32u;
	let zbp = ((tile.w >> 9u) & 511u) * 32u;
	let bw = (tile.w >> 18u) & 63u;

	let f16 = (F_FPSM() & 2u) != 0u;
	let z16 = (F_ZPSM() & 6u) == 2u;
	let fzx = select(0u, 24u, (F_FPSM() & 4u) != 0u);
	var fw: u32; // the frame pixel's word
	var fsh = 0u;
	var fold = 0u; // the word as it was
	own_w = NONE;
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

	gS = NONE;
	let in_tile = l * 8u / vec2<u32>(TW, TH);
	let end = select(tile.y + tile.z, tile.y, PART == 1u);
	fdirty = PART == 1u; // to have the stores
	zdirty = PART == 1u;
	var i = tile.y;
	loop {
		var pend = NONE;
		var state: u32;
		var head: u32;
		var z: u32;
		while (i < end) {
			let en = arena[i];
			let box = vec4<u32>(en >> 20u, en >> 23u, en >> 26u, en >> 29u) & vec4<u32>(7u);
			if (any(in_tile < box.xy) || any(in_tile > box.zw)) {
				i += 1u;
				continue;
			}
			let p = en & 0xfffffu;
			let a = prim_head(p);
			if (TW * TH > 64u) {
				if (x < (a.z & 0xffffu) || y < (a.z >> 16u) || x > (a.w & 0xffffu) || y > (a.w >> 16u)) {
					i += 1u;
					continue;
				}
			}
			set_state(a.y);
			if (!covers(p, a.x, x, y) || !z_test(cover_z)) {
				i += 1u;
				continue;
			}
			// A texture that may read this pixel (SNAP) needs what is under it.
			let late = LATE && (a.x & P_LATE) != 0u;
			let hides = LATE && (a.x & P_COVER) != 0u && !(SNAP && F_TME() != 0u);
			if (pend != NONE && !hides) {break;}
			i += 1u;
			if (!late && !date_test()) {continue;}
			pend = p;
			state = a.y;
			head = a.x;
			z = cover_z;
			if (!late) {break;}
			if (F_ZWR() != 0u) {
				zraw = z;
				zdirty = true;
			}
		}
		if (pend == NONE || PART == 1u) {break;}
		if (PART == 2u) {
			fraw ^= pend ^ z;
			fdirty = true;
			continue;
		}
		set_state(state);
		shade(pend, head, z, x, y);
	}

	let at = l.y * TW + l.x;
	if (f16) {
		halves[at] = fraw | select(0u, 0x10000u, fdirty);
	} else if (fdirty) {
		if (F_FB24() != 0u) {fraw |= fold & 0xff000000u;}
		vram[fw] = fraw;
	}
	if (NEEDZ()) {
		if (z16) {
			zhalves[at] = zraw | select(0u, 0x10000u, zdirty);
		} else if (F_ZPSM() < 2u && zdirty) {
			if (F_ZPSM() == 1u) {zraw |= zold & 0xff000000u;}
			vram[zw] = zraw;
		}
	}
	if (f16 || (NEEDZ() && z16)) {
		workgroupBarrier();
		if ((l.x & 8u) == 0u) {
			let to = min(at + 8u, TW * TH - 1u);
			if (f16) {store_pair(fw, halves[at], halves[to]);}
			if (NEEDZ() && z16) {store_pair(zw, zhalves[at], zhalves[to]);}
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
