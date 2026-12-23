// Storage speed: a file in this site's own private storage, written, read
// back, checked and deleted. {go: true} in; {progress}, then {done} or
// {fail} out. 64 MB, and 256 MB where 64 took under a second.
const MB = 1 << 20;
const CHUNK = 4 * MB;
const NAME = "speed-test.tmp";

onmessage = async () => {
	let root, handle, file;
	try {
		root = await navigator.storage.getDirectory();
		await root.removeEntry(NAME).catch(() => {}); // left by a closed page
		file = await root.getFileHandle(NAME, { create: true });
		if (file.createSyncAccessHandle === undefined) throw new Error("no fast file access");
		handle = await file.createSyncAccessHandle();
		const chunk = new Uint32Array(CHUNK / 4);
		for (let i = 0; i < chunk.length; i++) chunk[i] = Math.imul(i + 1, 2654435761);
		const write = (from, to) => {
			const t = performance.now();
			for (let k = from; k < to; k++) {
				chunk[0] = k;
				if (handle.write(chunk, { at: k * CHUNK }) !== CHUNK) throw new Error(`the write stopped at ${k * 4} MB`);
				if (k % 4 === 3) postMessage({ progress: "write", mb: (k + 1) * 4 });
			}
			handle.flush();
			return performance.now() - t;
		};
		let n = 16;
		let took = write(0, n);
		if (took < 1000) took += write(n, 64), (n = 64);
		const back = new Uint32Array(CHUNK / 4);
		let bad = 0;
		const t = performance.now();
		for (let k = 0; k < n; k++) {
			if (handle.read(back, { at: k * CHUNK }) !== CHUNK || back[0] !== k || back[CHUNK / 4 - 1] !== chunk[CHUNK / 4 - 1]) bad++;
			if (k % 4 === 3) postMessage({ progress: "read", mb: (k + 1) * 4 });
		}
		const read = performance.now() - t;
		if (bad > 0) throw new Error(`${bad} parts read back wrong`);
		postMessage({ done: true, mb: n * 4, writeMBs: (n * 4000) / took, readMBs: (n * 4000) / read });
	} catch (e) {
		postMessage({ fail: String(e?.message ?? e).slice(0, 200) });
	} finally {
		try {
			handle?.close();
			await root?.removeEntry(NAME);
		} catch {}
		postMessage({ closed: true });
	}
};
postMessage({ ready: true });
