// ---------------------------------------------------------------- ordered

// The pixels of one step of gs-gpu.js's ordered(): none touches a word
// another of the step writes, so they run side by side, an invocation each.
// Two words a pixel: its primitive, then x | y << 11 | live_taps << 22.
@compute @workgroup_size(64)
fn ordered(@builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) li: u32) {
	let i = wid.x * 64u + li;
	if (i >= U.count) {return;}
	let p = arena[U.first + 2u * i];
	let at = arena[U.first + 2u * i + 1u];
	let x = at & 2047u;
	let y = (at >> 11u) & 2047u;
	live_taps = at >> 22u;
	gS = 0xffffffffu;
	set_state(arena[p + 1u]);
	let f = place(S(3u), S(1u), S(2u), x, y);
	let z = place(S(7u), S(6u), S(2u), x, y);
	fraw = (vram[f.w] >> f.sh) & f.m;
	zraw = (vram[z.w] >> z.sh) & z.m;
	draw_prim(p >> 2u, arena[p], x, y);
	if (zdirty && z.m != 0u) {vram[z.w] = (vram[z.w] & ~(z.m << z.sh)) | ((zraw & z.m) << z.sh);}
	if (fdirty && f.m != 0u) {vram[f.w] = (vram[f.w] & ~(f.m << f.sh)) | ((fraw & f.m) << f.sh);}
}
