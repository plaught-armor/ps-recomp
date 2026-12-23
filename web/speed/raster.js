// A stand-in for the PS2 drawing chip on WebGPU, for the speed page: the
// shape of the real one (a tile-based compute rasterizer on one 4 MiB
// buffer), with a scene of its own. The page uses only this interface, so
// the real one can take its place:
//
//   NAME, WIDTH, HEIGHT
//   makeScene(layers) -> scene            the same on every device
//   create(device, scene) -> {frame(), timed(), picture(), info, destroy()}
//     frame() submits one whole frame; timed() too, and gives two promises,
//     {wall, gpu}: milliseconds until it was heard to be finished, and what
//     the chip's own clock says it took (null without the device feature
//     timestamp-query, or while the last few answers are still on their way);
//     picture() resolves to its pixels,
//     a Uint32Array of RGBA8, once every frame before it is done
//   reference(scene) -> Uint32Array       the pixels frame() must give
//
// A frame: bin marks every tile each triangle touches, list turns a tile's
// marks into triangle numbers in drawing order, and draw runs one workgroup
// a 16x16 tile, whose pixels each walk that list: edge test, depth test
// (greater or equal, as games on the PS2 set it), texture fetch, modulate,
// alpha test, blend, all in whole numbers, so every device must give the
// same pixels. Core WebGPU with the default limits only.

export const NAME = "stand-in tile rasterizer 1";
export const WIDTH = 640;
export const HEIGHT = 448;
const TILE = 16;
const TILES_X = WIDTH / TILE;
const TILES_Y = HEIGHT / TILE;
const LIST = 128; // words a tile: the count, then the triangles
const PRIM = 24; // words a triangle
const VRAM_WORDS = 1 << 20;
const COLOUR = 0; // word addresses in the 4 MiB
const DEPTH = WIDTH * HEIGHT;
const TEXTURE = 2 * WIDTH * HEIGHT; // 256x256

const ALWAYS = 1; // flags: no depth test
const BLEND = 2;
const CUTOUT = 4; // drop texels with alpha under 64

// A pixel's word from a buffer's start: 8x8 blocks, as the PS2 keeps its
// pixels in blocks. stride is in blocks.
const swizzle = (x, y, stride) => ((y >> 3) * stride + (x >> 3)) * 64 + (y & 7) * 8 + (x & 7);

export function makeScene(layers) {
	let seed = 0x5eed0b17;
	const rnd = (n) => {
		seed ^= seed << 13;
		seed ^= seed >>> 17;
		seed ^= seed << 5;
		return (seed >>> 0) % n;
	};
	const vram = new Uint32Array(VRAM_WORDS);
	for (let y = 0; y < 256; y++) {
		for (let x = 0; x < 256; x++) {
			// Tiles with rounded corners and a grain.
			const cx = (x & 31) - 16, cy = (y & 31) - 16;
			const edge = Math.max(Math.abs(cx), Math.abs(cy)) + (Math.min(Math.abs(cx), Math.abs(cy)) >> 1);
			const grain = (Math.imul(x * 71 + y * 113, 2654435761) >>> 27) & 15;
			const v = edge > 19 ? 40 : 120 + grain - (edge << 1) + ((x ^ y) & 32 ? 20 : 0);
			vram[TEXTURE + swizzle(x, y, 32)] = (edge > 19 ? 0 : 128) * 2 ** 24 + v * 0x10101;
		}
	}
	const prims = [];
	const triangle = (v, z, uv, colour, flags) => {
		let [a, b, c] = v;
		let area = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
		if (area === 0) return;
		let i = [0, 1, 2];
		if (area < 0) {
			[b, c] = [c, b];
			i = [0, 2, 1];
			area = -area;
		}
		const p = new Int32Array(PRIM);
		[[b, c], [c, a], [a, b]].forEach(([s, e], k) => {
			const A = s[1] - e[1], B = e[0] - s[0];
			// Pixels on a shared edge belong to one triangle only.
			const own = A > 0 || (A === 0 && B > 0) ? 0 : 1;
			p.set([A, B, -(A * s[0] + B * s[1]) - own], k * 3);
		});
		const plane = (at, f) => {
			const [fa, fb, fc] = i.map(f);
			const dx = ((fb - fa) * (c[1] - a[1]) - (fc - fa) * (b[1] - a[1])) / area;
			const dy = ((fc - fa) * (b[0] - a[0]) - (fb - fa) * (c[0] - a[0])) / area;
			const rx = Math.round(dx), ry = Math.round(dy);
			p.set([Math.round(fa - rx * a[0] - ry * a[1]), rx, ry], at);
		};
		plane(9, (k) => z[k]);
		plane(12, (k) => uv[k][0]);
		plane(15, (k) => uv[k][1]);
		p[18] = colour | 0;
		p[19] = flags;
		const xs = [a[0], b[0], c[0]], ys = [a[1], b[1], c[1]];
		p[20] = Math.max(0, Math.min(...xs));
		p[21] = Math.max(0, Math.min(...ys));
		p[22] = Math.min(WIDTH - 1, Math.max(...xs));
		p[23] = Math.min(HEIGHT - 1, Math.max(...ys));
		prims.push(p);
	};
	const colours = [[24, 72, 74], [196, 176, 140], [214, 92, 48], [70, 128, 118], [226, 212, 180], [150, 62, 40], [40, 98, 104], [240, 150, 90]];
	for (let l = 0; l < layers; l++) {
		// Layer 0 clears; each later one is a bumpy sheet over the whole
		// screen, nearer in some places than the ones before.
		const step = l === 0 ? 64 : 32;
		const nx = WIDTH / step, ny = HEIGHT / step;
		const at = [];
		for (let y = 0; y <= ny; y++) {
			for (let x = 0; x <= nx; x++) {
				const jx = l === 0 || x === 0 || x === nx ? 0 : rnd(15) - 7, jy = l === 0 || y === 0 || y === ny ? 0 : rnd(15) - 7;
				const wave = Math.abs(((x * 37 + y * 53 + l * 90) % 256) - 128);
				at.push({
					p: [x * step + jx, y * step + jy],
					z: l === 0 ? 0 : 300000 + l * 40000 + wave * 3500 + rnd(9000),
					t: [(x * step * 200) >> 0, (y * step * 200) >> 0],
				});
			}
		}
		const c = colours[l % colours.length];
		const flags = l === 0 ? ALWAYS : l % 4 === 3 ? BLEND : l % 4 === 2 ? CUTOUT : 0;
		for (let y = 0; y < ny; y++) {
			for (let x = 0; x < nx; x++) {
				const q = [at[y * (nx + 1) + x], at[y * (nx + 1) + x + 1], at[(y + 1) * (nx + 1) + x], at[(y + 1) * (nx + 1) + x + 1]];
				const shade = 90 + rnd(38);
				const col = (flags & BLEND ? 70 : 128) * 2 ** 24 + ((c[2] * shade) >> 7) * 65536 + ((c[1] * shade) >> 7) * 256 + ((c[0] * shade) >> 7);
				for (const t of [[0, 1, 2], [1, 3, 2]]) triangle(t.map((k) => q[k].p), t.map((k) => q[k].z), t.map((k) => q[k].t), col, flags);
			}
		}
	}
	const words = new Int32Array(prims.length * PRIM);
	prims.forEach((p, k) => words.set(p, k * PRIM));
	return { layers, triangles: prims.length, words, vram, pixels: WIDTH * HEIGHT * layers };
}

const WGSL = /* wgsl */ `
struct Params { prims: u32, words: u32, r0: u32, r1: u32 };
@group(0) @binding(0) var<uniform> P: Params;
@group(0) @binding(1) var<storage, read> prim: array<i32>;
@group(0) @binding(2) var<storage, read_write> bins: array<atomic<u32>>;
@group(0) @binding(3) var<storage, read_write> lists: array<u32>;
@group(0) @binding(4) var<storage, read_write> vram: array<u32>;

fn inside(p: u32, x: i32, y: i32) -> bool {
	let e = vec3i(prim[p] * x + prim[p + 1u] * y + prim[p + 2u],
		prim[p + 3u] * x + prim[p + 4u] * y + prim[p + 5u],
		prim[p + 6u] * x + prim[p + 7u] * y + prim[p + 8u]);
	return (e.x | e.y | e.z) >= 0;
}

// Whether edge k of p leaves any pixel of the tile at x, y on its inner side.
fn reaches(p: u32, k: u32, x: i32, y: i32) -> bool {
	let a = prim[p + k * 3u];
	let b = prim[p + k * 3u + 1u];
	return a * (x + select(0, ${TILE - 1}, a > 0)) + b * (y + select(0, ${TILE - 1}, b > 0)) + prim[p + k * 3u + 2u] >= 0;
}

@compute @workgroup_size(64)
fn bin(@builtin(global_invocation_id) id: vec3u) {
	let n = id.x;
	if (n >= P.prims) { return; }
	let p = n * ${PRIM}u;
	let x0 = prim[p + 20u] / ${TILE};
	let y0 = prim[p + 21u] / ${TILE};
	let x1 = prim[p + 22u] / ${TILE};
	let y1 = prim[p + 23u] / ${TILE};
	for (var y = y0; y <= y1; y++) {
		for (var x = x0; x <= x1; x++) {
			if (reaches(p, 0u, x * ${TILE}, y * ${TILE}) && reaches(p, 1u, x * ${TILE}, y * ${TILE}) && reaches(p, 2u, x * ${TILE}, y * ${TILE})) {
				atomicOr(&bins[u32(y * ${TILES_X} + x) * P.words + n / 32u], 1u << (n % 32u));
			}
		}
	}
}

@compute @workgroup_size(16)
fn list(@builtin(global_invocation_id) id: vec3u) {
	let tile = id.x;
	if (tile >= ${TILES_X * TILES_Y}u) { return; }
	var n = 0u;
	for (var w = 0u; w < P.words; w++) {
		var bits = atomicLoad(&bins[tile * P.words + w]);
		while (bits != 0u && n < ${LIST - 1}u) {
			n++;
			lists[tile * ${LIST}u + n] = w * 32u + firstTrailingBit(bits);
			bits &= bits - 1u;
		}
	}
	lists[tile * ${LIST}u] = n;
}

fn swizzle(x: u32, y: u32, stride: u32) -> u32 {
	return ((y >> 3u) * stride + (x >> 3u)) * 64u + (y & 7u) * 8u + (x & 7u);
}
fn unpack(c: u32) -> vec4i { return vec4i(vec4u(c, c >> 8u, c >> 16u, c >> 24u) & vec4u(255u)); }

@compute @workgroup_size(${TILE}, ${TILE})
fn draw(@builtin(workgroup_id) tile: vec3u, @builtin(global_invocation_id) id: vec3u) {
	let x = i32(id.x);
	let y = i32(id.y);
	let head = (tile.y * ${TILES_X}u + tile.x) * ${LIST}u;
	let at = swizzle(id.x, id.y, ${WIDTH / 8}u);
	var colour = unpack(vram[${COLOUR}u + at]);
	var depth = vram[${DEPTH}u + at];
	let n = lists[head];
	for (var k = 1u; k <= n; k++) {
		let p = lists[head + k] * ${PRIM}u;
		if (!inside(p, x, y)) { continue; }
		let flags = prim[p + 19u];
		let z = u32(prim[p + 9u] + prim[p + 10u] * x + prim[p + 11u] * y);
		if ((flags & ${ALWAYS}) == 0 && z < depth) { continue; }
		let u = u32((prim[p + 12u] + prim[p + 13u] * x + prim[p + 14u] * y) >> 8u) & 255u;
		let v = u32((prim[p + 15u] + prim[p + 16u] * x + prim[p + 17u] * y) >> 8u) & 255u;
		let texel = unpack(vram[${TEXTURE}u + swizzle(u, v, 32u)]);
		if ((flags & ${CUTOUT}) != 0 && texel.w < 64) { continue; }
		let src = min((texel * unpack(u32(prim[p + 18u]))) >> vec4u(7u), vec4i(255));
		if ((flags & ${BLEND}) != 0) {
			colour = vec4i((((src - colour) * src.w) >> vec4u(7u)) + colour);
			colour.w = src.w;
		} else {
			colour = src;
		}
		depth = z;
	}
	let c = vec4u(colour);
	vram[${COLOUR}u + at] = c.x | (c.y << 8u) | (c.z << 16u) | (c.w << 24u);
	vram[${DEPTH}u + at] = depth;
}`;

export async function create(device, scene) {
	const usage = GPUBufferUsage;
	const buffer = (size, u) => device.createBuffer({ size, usage: u });
	const words = Math.ceil(scene.triangles / 32);
	const params = buffer(16, usage.UNIFORM | usage.COPY_DST);
	const prims = buffer(scene.words.byteLength, usage.STORAGE | usage.COPY_DST);
	const bins = buffer(words * TILES_X * TILES_Y * 4, usage.STORAGE | usage.COPY_DST);
	const lists = buffer(LIST * TILES_X * TILES_Y * 4, usage.STORAGE);
	const vram = buffer(VRAM_WORDS * 4, usage.STORAGE | usage.COPY_DST | usage.COPY_SRC);
	device.queue.writeBuffer(params, 0, new Uint32Array([scene.triangles, words, 0, 0]));
	device.queue.writeBuffer(prims, 0, scene.words);
	device.queue.writeBuffer(vram, 0, scene.vram);
	const t0 = performance.now();
	const module = device.createShaderModule({ code: WGSL });
	const type = ["uniform", "read-only-storage", "storage", "storage", "storage"];
	const layout = device.createBindGroupLayout({ entries: type.map((t, binding) => ({ binding, visibility: GPUShaderStage.COMPUTE, buffer: { type: t } })) });
	const pipelineLayout = device.createPipelineLayout({ bindGroupLayouts: [layout] });
	const [bin, list, draw] = await Promise.all(["bin", "list", "draw"].map((entryPoint) =>
		device.createComputePipelineAsync({ layout: pipelineLayout, compute: { module, entryPoint } })));
	const compileMs = performance.now() - t0;
	const group = device.createBindGroup({ layout, entries: [params, prims, bins, lists, vram].map((b, binding) => ({ binding, resource: { buffer: b } })) });
	const watch = device.features.has("timestamp-query") ? stopwatch(device, buffer) : null;
	const submit = (time) => {
		const e = device.createCommandEncoder();
		e.clearBuffer(bins);
		const pass = e.beginComputePass(time ? { timestampWrites: time.writes } : undefined);
		pass.setBindGroup(0, group);
		pass.setPipeline(bin);
		pass.dispatchWorkgroups(Math.ceil(scene.triangles / 64));
		pass.setPipeline(list);
		pass.dispatchWorkgroups(Math.ceil((TILES_X * TILES_Y) / 16));
		pass.setPipeline(draw);
		pass.dispatchWorkgroups(TILES_X, TILES_Y);
		pass.end();
		time?.copy(e);
		device.queue.submit([e.finish()]);
	};
	return {
		info: { compileMs, triangles: scene.triangles, layers: scene.layers, clock: watch !== null },
		frame: () => submit(null),
		timed() {
			const time = watch?.take() ?? null;
			const from = performance.now();
			submit(time);
			return { wall: device.queue.onSubmittedWorkDone().then(() => performance.now() - from), gpu: time?.read() ?? Promise.resolve(null) };
		},
		async picture() {
			const size = WIDTH * HEIGHT * 4;
			const back = buffer(size, usage.COPY_DST | usage.MAP_READ);
			const e = device.createCommandEncoder();
			e.copyBufferToBuffer(vram, COLOUR * 4, back, 0, size);
			device.queue.submit([e.finish()]);
			await back.mapAsync(GPUMapMode.READ);
			const px = unblock(new Uint32Array(back.getMappedRange()));
			back.unmap();
			back.destroy();
			return px;
		},
		destroy() {
			for (const b of [params, prims, bins, lists, vram]) b.destroy();
			watch?.destroy();
		},
	};
}

// The chip's clock at a pass's start and end, read back through a few
// buffers in turn, as each takes a frame or two to arrive.
function stopwatch(device, buffer) {
	const query = device.createQuerySet({ type: "timestamp", count: 2 });
	const usage = GPUBufferUsage;
	const raw = buffer(16, usage.QUERY_RESOLVE | usage.COPY_SRC);
	const all = Array.from({ length: 4 }, () => buffer(16, usage.COPY_DST | usage.MAP_READ));
	const free = [...all];
	return {
		take() {
			const b = free.pop();
			if (!b) return null;
			return {
				writes: { querySet: query, beginningOfPassWriteIndex: 0, endOfPassWriteIndex: 1 },
				copy(e) {
					e.resolveQuerySet(query, 0, 2, raw, 0);
					e.copyBufferToBuffer(raw, 0, b, 0, 16);
				},
				async read() {
					try {
						await b.mapAsync(GPUMapMode.READ);
						const [from, to] = new BigUint64Array(b.getMappedRange());
						b.unmap();
						free.push(b);
						return to > from ? Number(to - from) / 1e6 : null;
					} catch {
						return null; // the device went
					}
				},
			};
		},
		destroy() {
			query.destroy();
			for (const b of [raw, ...all]) b.destroy();
		},
	};
}

function unblock(blocks) {
	const px = new Uint32Array(WIDTH * HEIGHT);
	for (let y = 0; y < HEIGHT; y++) for (let x = 0; x < WIDTH; x++) px[y * WIDTH + x] = blocks[swizzle(x, y, WIDTH / 8)];
	return px;
}

// The same picture drawn by plain JavaScript, one triangle after another.
export function reference(scene) {
	const { words: w, vram } = scene;
	const px = new Uint32Array(WIDTH * HEIGHT), depth = new Uint32Array(WIDTH * HEIGHT);
	for (let p = 0; p < w.length; p += PRIM) {
		const flags = w[p + 19], col = w[p + 18];
		for (let y = w[p + 21]; y <= w[p + 23]; y++) {
			for (let x = w[p + 20]; x <= w[p + 22]; x++) {
				if (((w[p] * x + w[p + 1] * y + w[p + 2]) | (w[p + 3] * x + w[p + 4] * y + w[p + 5]) | (w[p + 6] * x + w[p + 7] * y + w[p + 8])) < 0) continue;
				const at = y * WIDTH + x;
				const z = (w[p + 9] + w[p + 10] * x + w[p + 11] * y) >>> 0;
				if (!(flags & ALWAYS) && z < depth[at]) continue;
				const u = ((w[p + 12] + w[p + 13] * x + w[p + 14] * y) >> 8) & 255;
				const v = ((w[p + 15] + w[p + 16] * x + w[p + 17] * y) >> 8) & 255;
				const t = vram[TEXTURE + swizzle(u, v, 32)];
				if (flags & CUTOUT && t >>> 24 < 64) continue;
				const src = (s) => Math.min((((t >>> s) & 255) * ((col >>> s) & 255)) >> 7, 255);
				const a = src(24);
				let out = 0;
				for (const s of [0, 8, 16]) {
					const d = (px[at] >>> s) & 255;
					out |= (flags & BLEND ? (((src(s) - d) * a) >> 7) + d : src(s)) << s;
				}
				px[at] = (out | (a << 24)) >>> 0;
				depth[at] = z;
			}
		}
	}
	return px;
}
