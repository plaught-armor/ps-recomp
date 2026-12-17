// Disc readers for web/wasi.js in a Worker: {size, read(offset, length) ->
// Uint8Array}. A picked file is read through FileReaderSync on File.slice,
// so the image is never read whole; a test page's URL is read by HTTP
// Range requests; a stored disc (below) through OPFS sync access handles.

export const fileReader = (f) => {
	const fr = new FileReaderSync();
	return { size: f.size, read: (offset, length) => new Uint8Array(fr.readAsArrayBuffer(f.slice(offset, offset + length))) };
};

export const urlReader = ({ url, size }) => ({
	size,
	read(offset, length) {
		const x = new XMLHttpRequest();
		x.open("GET", url, false);
		x.responseType = "arraybuffer";
		x.setRequestHeader("Range", `bytes=${offset}-${offset + length - 1}`);
		x.send();
		if (x.status !== 206) throw new Error(`${url}: HTTP ${x.status} for a range read`);
		return new Uint8Array(x.response);
	},
});

// The disc map for Wasi from a Worker message: picked files or test URLs.
export const discOf = ({ files, urls }) =>
	new Map(files ? files.map((f) => [f.name, fileReader(f)]) : urls.map((u) => [u.name, urlReader(u)]));

// ---- discs stored in the origin private file system (OPFS) ----
//
// Each stored disc is a directory under "discs", named after the file play
// opens (the .cue, or the only file), holding its files. MARK, written last,
// says the copy is whole; a directory without it is a broken copy.

const DISCS = "discs";
const MARK = ".stored";

async function discsDir() {
	return (await navigator.storage.getDirectory()).getDirectoryHandle(DISCS, { create: true });
}

// The names of the stored discs. A broken copy is skipped, not removed: it
// may be one another tab is still writing; storing that name replaces it.
export async function storedNames() {
	const dir = await discsDir();
	const names = [];
	for await (const [name, h] of dir.entries()) {
		if (h.kind !== "directory") continue;
		try {
			await h.getFileHandle(MARK);
			names.push(name);
		} catch {
			// no MARK: broken or still being written
		}
	}
	return names.sort();
}

export async function forget(name) {
	await (await discsDir()).removeEntry(name, { recursive: true });
}

// Copies the disc's files (picked Files, or test {name, url}) into the store
// as `name`, replacing a copy there. Workers only: it writes through sync
// access handles, the one OPFS write every engine has. Throws on a full
// quota, after removing the partial copy, and when the copy there cannot be
// removed (open in another tab); its MARK goes first, so a copy left half
// removed is never listed.
export async function store(name, sources) {
	const root = await discsDir();
	const old = await root.getDirectoryHandle(name).catch(notFound);
	await old?.removeEntry(MARK).catch(notFound);
	await root.removeEntry(name, { recursive: true }).catch((e) => {
		if (e.name === "NotFoundError") return;
		throw new DOMException(`${name}: the stored copy cannot be replaced, it may be playing in another tab (${e.name}: ${e.message})`, e.name);
	});
	const dir = await root.getDirectoryHandle(name, { create: true });
	try {
		for (const src of sources) {
			const h = await (await dir.getFileHandle(src.name, { create: true })).createSyncAccessHandle();
			try {
				const body = src instanceof Blob ? src.stream() : (await fetchOk(src.url)).body;
				const reader = body.getReader();
				let at = 0;
				for (;;) {
					const { done, value } = await reader.read();
					if (done) break;
					if (h.write(value, { at }) !== value.length) throw new DOMException(`${src.name}: short write`, "QuotaExceededError");
					at += value.length;
				}
				h.truncate(at);
				h.flush();
			} finally {
				h.close();
			}
		}
		const mark = await (await dir.getFileHandle(MARK, { create: true })).createSyncAccessHandle();
		mark.close();
	} catch (e) {
		await root.removeEntry(name, { recursive: true }).catch(() => {});
		throw e;
	}
}

// ---- play's /data stored in OPFS ----
//
// play's data directory (Wasi /data: settings, memory cards, native blobs
// and their keys, core/data.odin) is kept under "data", mirrored file for
// file: loaded before a run, written back after it. A blob is found again
// by the key file play wrote next to it, as natively; nothing else names
// it.

const DATA = "data";

// Every stored file of /data: [path ("a/b"), bytes]. Workers only.
export async function dataLoad() {
	const out = [];
	const walk = async (dir, prefix) => {
		for await (const [name, h] of dir.entries()) {
			if (h.kind === "directory") await walk(h, prefix + name + "/");
			else out.push([prefix + name, new Uint8Array(await (await h.getFile()).arrayBuffer())]);
		}
	};
	await walk(await (await navigator.storage.getDirectory()).getDirectoryHandle(DATA, { create: true }), "");
	return out;
}

// Makes the store match files (path -> bytes, /data after a run), given
// before (what dataLoad gave): files gone from /data are removed, then the
// new and changed ones written, the *.key files last. A key names a
// directory's blobs only by version, commit and set, so it can be the same
// over a changed blob: a directory with a changed file has its keys removed
// before that file is written and written again after, and a sync cut short
// leaves no key beside a blob it does not match. Workers only; throws on a
// full quota.
export async function dataSave(files, before) {
	const root = await dataRoot();
	const parent = (path, create) => dataParent(root, path, create);
	const old = new Map(before);
	for (const path of old.keys()) {
		if (files.has(path)) continue;
		const dir = await parent(path, false).catch(notFound);
		await dir?.removeEntry(path.split("/").at(-1)).catch(notFound);
	}
	// Four bytes a step where both views share an alignment: a run's /data
	// is megabytes, and this runs before the run's done goes to the page.
	const same = (a, b) => {
		if (a === undefined || a.length !== b.length) return false;
		const n = a.length;
		let i = 0;
		if (a.byteOffset % 4 === b.byteOffset % 4) {
			for (; i < n && (a.byteOffset + i) % 4 !== 0; i++) if (a[i] !== b[i]) return false;
			const w = (n - i) >> 2;
			const a32 = new Int32Array(a.buffer, a.byteOffset + i, w);
			const b32 = new Int32Array(b.buffer, b.byteOffset + i, w);
			for (let k = 0; k < w; k++) if (a32[k] !== b32[k]) return false;
			i += 4 * w;
		}
		for (; i < n; i++) if (a[i] !== b[i]) return false;
		return true;
	};
	const changed = [...files].filter(([path, bytes]) => !same(old.get(path), bytes));
	const dirOf = (path) => path.slice(0, path.lastIndexOf("/") + 1);
	const touched = new Set(changed.filter(([path]) => !path.endsWith(".key")).map(([path]) => dirOf(path)));
	const keys = [...files].filter(([path]) => path.endsWith(".key") && touched.has(dirOf(path)));
	for (const [path] of keys) {
		if (!old.has(path)) continue;
		const dir = await parent(path, false).catch(notFound);
		await dir?.removeEntry(path.split("/").at(-1)).catch(notFound);
	}
	const writing = new Set(changed.map(([path]) => path));
	changed.push(...keys.filter(([path]) => !writing.has(path)));
	changed.sort(([a], [b]) => a.endsWith(".key") - b.endsWith(".key"));
	for (const [path, bytes] of changed) await dataWrite(await parent(path, true), path, bytes);
}

// One path of the store made what the run has, for the files a run stores
// as it writes them (web/store-worker.js): bytes written at byte `at` of a
// file then cut to `size` bytes, or with bytes null the entry (a whole
// directory) removed. Workers only; throws on a full quota.
export async function dataPut(path, bytes, at, size) {
	const root = await dataRoot();
	if (bytes !== null) {
		await dataWrite(await dataParent(root, path, true), path, bytes, at, size);
		return;
	}
	const dir = await dataParent(root, path, false).catch(notFound);
	await dir?.removeEntry(path.split("/").at(-1), { recursive: true }).catch(notFound);
}

const dataRoot = async () => (await navigator.storage.getDirectory()).getDirectoryHandle(DATA, { create: true });

// The directory holding `path` ("a/b") under the store's root.
async function dataParent(root, path, create) {
	let dir = root;
	for (const name of path.split("/").slice(0, -1)) dir = await dir.getDirectoryHandle(name, { create });
	return dir;
}

async function dataWrite(dir, path, bytes, at = 0, size = bytes.length) {
	const h = await (await dir.getFileHandle(path.split("/").at(-1), { create: true })).createSyncAccessHandle();
	try {
		if (h.write(bytes, { at }) !== bytes.length) throw new DOMException(`${path}: short write`, "QuotaExceededError");
		h.truncate(size);
		h.flush();
	} finally {
		h.close();
	}
}

// For a catch: null when the entry is not there, else rethrown.
function notFound(e) {
	if (e.name === "NotFoundError") return null;
	throw e;
}

async function fetchOk(url) {
	const r = await fetch(url);
	if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
	return r;
}

// The stored disc `name` for Wasi: {disc: Map of name -> reader, close()},
// read through sync access handles (Workers only).
export async function openStored(name) {
	const dir = await (await discsDir()).getDirectoryHandle(name);
	const handles = [];
	const disc = new Map();
	try {
		for await (const [file, h] of dir.entries()) {
			if (h.kind !== "file" || file === MARK) continue;
			const sync = await h.createSyncAccessHandle();
			handles.push(sync);
			disc.set(file, {
				size: sync.getSize(),
				read(offset, length) {
					const b = new Uint8Array(length);
					const n = sync.read(b, { at: offset });
					return n === length ? b : b.subarray(0, n);
				},
			});
		}
	} catch (e) {
		for (const h of handles) h.close();
		throw e;
	}
	return { disc, close: () => handles.forEach((h) => h.close()) };
}
