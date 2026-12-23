// The picture on the canvas: the resolved screen (gs-gpu-mem.wgsl,
// scanout), scaled by whole texels with the remainder of the scale filtered
// over one canvas pixel at each texel's edge, so texels keep one size and
// their edges stay sharp. In interlaced frame mode each picture is shown
// averaged with the one before (display.odin, frame_fields).
struct Show {
	rect: vec4<f32>, // the picture on the canvas, x, y, w, h in pixels
	w: u32,
	h: u32,
	cur: u32, // the word of screen each picture starts at
	prev: u32,
	blend: u32,
	sharp: u32, // 1: as above; 0: plain bilinear; 2: nearest
	pad0: u32,
	pad1: u32,
}

@group(0) @binding(0) var<storage, read> screen: array<u32>;
@group(0) @binding(1) var<uniform> V: Show;

@vertex
fn vs(@builtin(vertex_index) i: u32) -> @builtin(position) vec4<f32> {
	return vec4<f32>(f32((i << 1u) & 2u) * 2.0 - 1.0, 1.0 - f32(i & 2u) * 2.0, 0.0, 1.0);
}

fn at(p: vec2<i32>) -> vec3<f32> {
	let q = vec2<u32>(clamp(p, vec2<i32>(0), vec2<i32>(i32(V.w), i32(V.h)) - 1));
	let i = q.y * 640u + q.x;
	let c = unpack4x8unorm(screen[V.cur + i]).rgb;
	if (V.blend == 0u) {return c;}
	return (c + unpack4x8unorm(screen[V.prev + i]).rgb) * 0.5;
}

@fragment
fn fs(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
	let r = (pos.xy - V.rect.xy) / V.rect.zw;
	if (V.w == 0u || any(r < vec2<f32>(0.0)) || any(r >= vec2<f32>(1.0))) {return vec4<f32>(0.0, 0.0, 0.0, 1.0);}
	let size = vec2<f32>(f32(V.w), f32(V.h));
	let p = r * size;
	if (V.sharp == 2u) {return vec4<f32>(at(vec2<i32>(p)), 1.0);}
	let b = floor(p - 0.5);
	var f = p - 0.5 - b;
	if (V.sharp == 1u) {
		let k = max(floor(V.rect.zw / size), vec2<f32>(1.0));
		f = clamp((f - 0.5) * k + 0.5, vec2<f32>(0.0), vec2<f32>(1.0));
	}
	let i = vec2<i32>(b);
	let top = mix(at(i), at(i + vec2<i32>(1, 0)), f.x);
	let bot = mix(at(i + vec2<i32>(0, 1)), at(i + vec2<i32>(1, 1)), f.x);
	return vec4<f32>(mix(top, bot, f.y), 1.0);
}
