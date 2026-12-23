// Disc readers for web/wasi.js in a Worker: {size, read(offset, length) ->
// Uint8Array}. A picked file is read through FileReaderSync on File.slice,
// so the image is never read whole; a test page's URL is read by HTTP
// Range requests; a stored disc (below) through OPFS sync access handles.

import { opfsRoot } from "./own.js";
import { dataFiles, Journal, notFound, recover } from "./store.js";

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
const STORE_SPARE = 256 << 20;
const mib = (n) => `${Math.ceil(n / 2 ** 20)} MiB`;

async function discsDir() {
	return (await opfsRoot()).getDirectoryHandle(DISCS, { create: true });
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

// A Worker just ended holds the files it had open a moment longer, and until
// then they cannot be removed.
export async function forget(name) {
	const dir = await discsDir();
	for (let i = 0; ; i++) {
		try {
			return await dir.removeEntry(name, { recursive: true });
		} catch (e) {
			if (e.name !== "NoModificationAllowedError" || i === FORGET_TRIES) throw e;
			await new Promise((r) => setTimeout(r, 100));
		}
	}
}
const FORGET_TRIES = 30;

// Whether a disc of `total` bytes fits in the store as `name`, in place of
// the copy there, with STORE_SPARE to spare for the memory cards, native code
// and states of its runs: {fits, free}, by what the browser says it has,
// which may be more than the device does (Chrome).
export async function storeRoom(name, total) {
	const est = await navigator.storage.estimate?.().catch(() => null);
	if (!est?.quota) return { fits: true, free: Infinity };
	let free = est.quota - est.usage;
	const old = await (await discsDir()).getDirectoryHandle(name).catch(notFound);
	if (old) for await (const h of old.values()) if (h.kind === "file") free += (await h.getFile()).size;
	return { fits: total + STORE_SPARE <= free, free };
}

// The least time between two words on a copy's progress.
const PROGRESS_MS = 100;

// Copies the disc's files (picked Files, or test {name, url}) into the store
// as `name`, replacing a copy there. Workers only: it writes through sync
// access handles, the one OPFS write every engine has. Throws on a full
// quota, after removing the partial copy, and when the copy there cannot be
// removed (open in another tab); its MARK goes first, so a copy left half
// removed is never listed.
// It checks first that the disc fits (storeRoom). progress(at, total), in
// bytes, about ten times a second and at the end: false ends the copy
// (AbortError).
export async function store(name, sources, progress = () => true) {
	const root = await discsDir();
	const old = await root.getDirectoryHandle(name).catch(notFound);
	const total = sources.reduce((n, s) => n + s.size, 0);
	const { fits, free } = await storeRoom(name, total);
	if (!fits) throw new DOMException(`${mib(total)} needed and ${mib(STORE_SPARE)} to spare, ${mib(free)} free`, "QuotaExceededError");
	let copied = 0, said = 0;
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
					copied += value.length;
					const now = performance.now();
					if (now - said < PROGRESS_MS && copied < total) continue;
					said = now;
					if (!progress(copied, total)) throw new DOMException(`${name}: not stored, as asked`, "AbortError");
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
// file, through a journal (web/store.js): loaded before a run, written as
// the run writes it (web/store-worker.js), the rest after it. A blob is
// found again by the key file play wrote next to it, as natively; nothing
// else names it.

// Every stored file of /data: [path ("a/b"), bytes], with what runs cut
// short left in their journals. Workers only.
export async function dataLoad() {
	await recover();
	return dataFiles();
}

// Stores files (path -> bytes) and removes the paths gone, after a run,
// each file a change of its own, the *.key files last. A key names a
// directory's blobs only by version, commit and set, so it can be the same
// over a changed blob: a directory with a changed file has its keys removed
// before that file is written and written again after, and a save cut short
// leaves no key beside a blob it does not match. Workers only; throws on a
// full quota.
const BLOB = /^discs\/[^/]+\/[^/]+\.bin$/;
export async function dataSave(files, gone) {
	const journal = await Journal.open();
	try {
		const put = async (ops) => {
			journal.put(ops);
			await journal.settled();
		};
		if (gone.length > 0) await put(gone.map((path) => ({ path, remove: true })));
		const dirOf = (path) => path.slice(0, path.lastIndexOf("/") + 1);
		const list = [...files].sort(([a], [b]) => a.endsWith(".key") - b.endsWith(".key"));
		const touched = new Set(list.filter(([path]) => !path.endsWith(".key")).map(([path]) => dirOf(path)));
		const keys = list.filter(([path]) => path.endsWith(".key") && touched.has(dirOf(path)));
		if (keys.length > 0) await put(keys.map(([path]) => ({ path, remove: true })));
		for (const [path, bytes] of list) {
			const ops = [{ path, size: bytes.length, parts: [[0, bytes]] }];
			if (BLOB.test(path)) await journal.direct(ops);
			else await put(ops);
		}
	} finally {
		await journal.close();
	}
}

async function fetchOk(url) {
	const r = await fetch(url);
	if (!r.ok) throw new Error(`${url}: HTTP ${r.status}`);
	return r;
}

// The stored disc `name`'s files, for a look into them (web/disc-info.js).
export async function storedFiles(name) {
	const files = [];
	for await (const [file, h] of (await (await discsDir()).getDirectoryHandle(name)).entries()) {
		if (h.kind === "file" && file !== MARK) files.push(await h.getFile());
	}
	return files;
}

// How many saves each memory card of a disc holds: dir is the disc's
// directory in /data, "discs/<id>". A PS1 card is an image whose directory
// marks the first block of each save (psx/bios/memcard.odin), a PS2 one a
// directory with one for each save (ps2/iop/mcserv.odin).
export async function cardSaves(dir) {
	const out = [0, 0];
	try {
		let at = await opfsRoot();
		for (const name of `data/${dir}/cards`.split("/")) at = await at.getDirectoryHandle(name);
		for await (const [name, h] of at.entries()) {
			const [, kind, n] = /^(slot|memcard)(\d)(?:\.mcd)?$/.exec(name) ?? [];
			if (kind === "slot" && h.kind === "file") {
				const b = new Uint8Array(await (await h.getFile()).slice(0, 16 * 128).arrayBuffer());
				for (let f = 1; f < 16; f++) if (b[f * 128] === 0x51) out[n - 1]++;
			} else if (kind === "memcard" && h.kind === "directory") {
				for await (const e of h.values()) if (e.kind === "directory") out[n]++;
			}
		}
	} catch {
		// No card yet.
	}
	return out;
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
