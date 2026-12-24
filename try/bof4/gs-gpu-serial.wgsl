// ----------------------------------------------------------------- serial

// One invocation draws primitives pixel by pixel in the GS's order, each
// pixel's stores made before the next one's reads: for a primitive whose
// pixels reach each other's words (a texture on its own frame, a frame on
// its Z buffer, a buffer narrower than the drawing) and for frame formats
// that are none. Slow, so the host sends only those here.
@compute @workgroup_size(1)
fn serial() {
	gS = 0xffffffffu;
	for (var i = 0u; i < U.count; i++) {
		let p = arena[U.first + i];
		set_state(arena[p + 1u]);
		let head = arena[p];
		let lo = arena[p + 2u];
		let hi = arena[p + 3u];
		let fpsm = S(3u);
		let zpsm = S(7u);
		let bw = S(2u);
		for (var y = max(lo >> 16u, U.y0); y <= min(hi >> 16u, U.y1); y++) {
			for (var x = lo & 0xffffu; x <= (hi & 0xffffu); x++) {
				let f = place(fpsm, S(1u), bw, x, y);
				let z = place(zpsm, S(6u), bw, x, y);
				fraw = (vram[f.w] >> f.sh) & f.m;
				zraw = (vram[z.w] >> z.sh) & z.m;
				fdirty = false;
				zdirty = false;
				draw_prim(p >> 2u, head, x, y);
				if (zdirty && z.m != 0u) {vram[z.w] = (vram[z.w] & ~(z.m << z.sh)) | ((zraw & z.m) << z.sh);}
				if (fdirty && f.m != 0u) {vram[f.w] = (vram[f.w] & ~(f.m << f.sh)) | ((fraw & f.m) << f.sh);}
			}
		}
	}
}
