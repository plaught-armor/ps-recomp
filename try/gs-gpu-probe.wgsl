// The arithmetic the pipeline rests on, on this device: pairs of f32 from
// the arena through fm, fa and fdiv, and through soft_mul and soft_add,
// which the host compares with its own f32 (GsGpu.probe).
@group(0) @binding(3) var<storage, read_write> screen: array<u32>;

@compute @workgroup_size(64)
fn probe(@builtin(global_invocation_id) id: vec3<u32>) {
	if (id.x >= U.count) {return;}
	let a = bitcast<f32>(arena[id.x * 3u]);
	let b = bitcast<f32>(arena[id.x * 3u + 1u]);
	let c = bitcast<f32>(arena[id.x * 3u + 2u]);
	let o = id.x * 8u;
	screen[o] = bitcast<u32>(fm(a, b));
	screen[o + 1u] = bitcast<u32>(fa(a, c));
	screen[o + 2u] = bitcast<u32>(fdiv(a, b));
	screen[o + 3u] = bitcast<u32>(fa(fm(a, b), c));
	screen[o + 4u] = bitcast<u32>(soft_mul(a, b));
	screen[o + 5u] = bitcast<u32>(soft_add(a, c));
	screen[o + 6u] = bitcast<u32>(floor(fa(a, -fa(b, 0.0))));
	screen[o + 7u] = bitcast<u32>(soft_add(soft_mul(a, b), c));
}
