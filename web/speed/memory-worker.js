// How far one WebAssembly.Memory grows. Every size is filled with numbers
// that do not compress, as a phone counts only memory in use. {try: mb} in,
// one size at a time, each asked for only once the page has noted that it is
// being tried: a phone that closes the page for it leaves that note.
// {limits: true} asks what may be declared, which uses nothing.
let memory = null;
const MB = 1 << 20;

function declared(shared) {
	for (const mb of [4096, 3072, 2048, 1024, 512, 256]) {
		try {
			new WebAssembly.Memory({ initial: 1, maximum: mb * 16, shared });
			return mb;
		} catch {}
	}
	return 0;
}

onmessage = ({ data }) => {
	if (data.limits) {
		postMessage({ limits: { plain: declared(false), shared: declared(true) } });
		return;
	}
	try {
		memory ??= new WebAssembly.Memory({ initial: 16 });
		const had = memory.buffer.byteLength;
		const t = performance.now();
		memory.grow((data.try * MB - had) / 65536);
		const w = new Uint32Array(memory.buffer, had);
		for (let i = 0; i < w.length; i++) w[i] = Math.imul(i + had, 2654435761) ^ (i >>> 7);
		const last = w.length - 1;
		if (w[last] !== (Math.imul(last + had, 2654435761) ^ (last >>> 7)) >>> 0) throw new Error("read back wrong");
		postMessage({ held: data.try, ms: performance.now() - t });
	} catch (e) {
		postMessage({ refused: data.try, message: String(e?.message ?? e).slice(0, 120) });
	}
};
postMessage({ ready: true });
