// The origin private file system (OPFS) as a store that a page ended at any
// moment leaves whole: a phone's browser closes a page without a word, and
// so can cut any write short. Workers only (sync access handles), but for
// nothing here a frame waits on: web/store-worker.js runs it for a run.
//
// /data ("data", mirrored file for file: settings, memory cards, native
// code) is changed through journals. A change is first written whole to a
// journal with its hash, then made in the files. The next page to load the
// store makes the journals' changes again, in order, up to the first that
// is not whole: each file is then as it was before a change or after it,
// never between.
//
// A run has two, "journal/<run>" and "journal/<run>.now". The Worker the
// game runs on writes a change to .now itself (Front), before the game goes
// on: what a file handle took is the system's, and is there when the page's
// process is not. It does not flush, which waits on the disk for longer
// than a frame, so the other is for the power going: the store Worker
// (Journal) writes the same change there, flushes it, makes it in the files
// and flushes them. Each change has a number, one more than the last, and
// Journal starts with a record of none, of the last change the files have:
// what .now holds up to it is done, and may be older than the files. Both
// are locked by their handles, so a tab does not take back another's.
//
// "states/<disc>/<0-2>" are the save states a run keeps to continue from
// (StateSlots).

const DATA = "data";
const JOURNALS = "journal";
const STATES = "states";

const RECORD = 0x4a525350; // "PSRJ"
const RECORD_HEAD = 16; // magic, payload bytes, two hash words
const NOW = ".now";
// The most .now takes, past which the game's changes go to the store Worker
// alone until it has caught up.
const NOW_MAX = 32 << 20;

export const opfsRoot = () => navigator.storage.getDirectory();
const dirAt = async (name) => (await opfsRoot()).getDirectoryHandle(name, { create: true });

// For a catch: null when the entry is not there, else rethrown.
export function notFound(e) {
	if (e.name === "NotFoundError") return null;
	throw e;
}

// Two 32-bit hashes of bytes b, a view at a multiple of 4 bytes, as
// [lo, hi]. For finding a write cut short and a block that changed, not
// against an adversary.
export function hash2(b) {
	const n = b.length >> 2;
	const w = new Int32Array(b.buffer, b.byteOffset, n);
	let x = 0x9e3779b9 | 0, y = 0x7f4a7c15 | 0;
	for (let i = 0; i < n; i++) {
		x = Math.imul(x ^ w[i], 0x01000193);
		x ^= x >>> 15;
		y = Math.imul(y + w[i], 0x85ebca6b);
		y = (y << 13) | (y >>> 19);
	}
	for (let i = n * 4; i < b.length; i++) {
		x = Math.imul(x ^ b[i], 0x01000193);
		y = Math.imul(y + b[i], 0xc2b2ae35) ^ (y >>> 7);
	}
	x = Math.imul(x ^ b.length, 0x2c1b3c6d);
	y = Math.imul(y ^ b.length, 0x297a2d39);
	return [(x ^ (x >>> 16)) >>> 0, (y ^ (y >>> 15)) >>> 0];
}

function writeAll(h, bytes, at, what) {
	if (h.write(bytes, { at }) !== bytes.length) throw new DOMException(`${what}: short write`, "QuotaExceededError");
}

// ---- the journal ----

// A change is a list of ops, made together: {path, size, parts: [[at,
// bytes], ...]} writes the parts and cuts (or makes) the file `size` bytes
// long; {path, remove: true} takes a file or a whole directory away. path is
// under /data. seq is its number. The payload: seq, the length of a JSON
// text, the text, the parts' bytes.
function encode(seq, ops) {
	const list = ops.map((o) => (o.remove ? { path: o.path, remove: true } : { path: o.path, size: o.size, parts: o.parts.map(([at, b]) => [at, b.length]) }));
	const head = new TextEncoder().encode(JSON.stringify(list));
	let n = 8 + head.length;
	for (const o of ops) for (const [, b] of o.parts ?? []) n += b.length;
	const rec = new Uint8Array(RECORD_HEAD + n);
	const dv = new DataView(rec.buffer);
	dv.setUint32(RECORD_HEAD, seq, true);
	dv.setUint32(RECORD_HEAD + 4, head.length, true);
	rec.set(head, RECORD_HEAD + 8);
	let at = RECORD_HEAD + 8 + head.length;
	for (const o of ops) {
		for (const [, b] of o.parts ?? []) {
			rec.set(b, at);
			at += b.length;
		}
	}
	const [x, y] = hash2(rec.subarray(RECORD_HEAD));
	dv.setUint32(0, RECORD, true);
	dv.setUint32(4, n, true);
	dv.setUint32(8, x, true);
	dv.setUint32(12, y, true);
	return rec;
}

function decode(payload) {
	const n = new DataView(payload.buffer, payload.byteOffset).getUint32(4, true);
	const list = JSON.parse(new TextDecoder().decode(payload.subarray(8, 8 + n)));
	let at = 8 + n;
	for (const o of list) {
		if (o.remove) continue;
		o.parts = o.parts.map(([to, len]) => {
			at += len;
			return [to, payload.subarray(at - len, at)];
		});
	}
	return list;
}

// The directory holding path ("a/b") under root.
async function parentOf(root, path, create) {
	let dir = root;
	for (const name of path.split("/").slice(0, -1)) dir = await dir.getDirectoryHandle(name, { create });
	return dir;
}

// Makes the ops in the files, each flushed before the next.
async function apply(root, ops) {
	for (const o of ops) {
		const name = o.path.split("/").at(-1);
		if (o.remove) {
			const dir = await parentOf(root, o.path, false).catch(notFound);
			await dir?.removeEntry(name, { recursive: true }).catch(notFound);
			continue;
		}
		const dir = await parentOf(root, o.path, true);
		const h = await (await dir.getFileHandle(name, { create: true })).createSyncAccessHandle();
		try {
			for (const [at, bytes] of o.parts) writeAll(h, bytes, at, o.path);
			h.truncate(o.size);
			h.flush();
		} finally {
			h.close();
		}
	}
}

// Makes again what the journals of ended runs hold, and removes them.
// Returns how many records it made.
export async function recover() {
	// One at a time: a second one, of the page's list beside a run's start,
	// would pass over the journal the first has open and load /data too soon.
	if (navigator.locks === undefined) return recoverNow();
	return navigator.locks.request("ps-recomp-recover", recoverNow);
}

// A page just left holds its journal's handle a moment longer; a run in
// another tab holds its own throughout, and makes its changes itself.
const JOURNAL_TRIES = 10;
const JOURNAL_WAIT_MS = 100;

// The sync access handle of journal `name`; null when there is none,
// undefined when a run has it.
async function journalHandle(dir, name) {
	for (let i = 0; i <= JOURNAL_TRIES; i++) {
		if (i > 0) await new Promise((resolve) => setTimeout(resolve, JOURNAL_WAIT_MS));
		try {
			return await (await dir.getFileHandle(name)).createSyncAccessHandle();
		} catch (e) {
			if (e.name === "NotFoundError") return null;
			if (e.name !== "NoModificationAllowedError" && e.name !== "InvalidStateError") throw e;
		}
	}
	return undefined;
}

// The whole records from the start of journal h, number -> payload. A
// number that is not the next is what an older record left there.
function records(h) {
	const out = new Map();
	const size = h.getSize();
	let last = null;
	for (let at = 0; at + RECORD_HEAD <= size;) {
		const head = new DataView(new ArrayBuffer(RECORD_HEAD));
		h.read(head, { at });
		const n = head.getUint32(4, true);
		if (head.getUint32(0, true) !== RECORD || n < 8 || at + RECORD_HEAD + n > size) break;
		const payload = new Uint8Array(n);
		if (h.read(payload, { at: at + RECORD_HEAD }) !== n) break;
		const [x, y] = hash2(payload);
		if (x !== head.getUint32(8, true) || y !== head.getUint32(12, true)) break;
		const seq = new DataView(payload.buffer).getUint32(0, true);
		if (last !== null && seq !== last + 1) break;
		out.set(seq, payload);
		last = seq;
		at += RECORD_HEAD + n;
	}
	return out;
}

async function recoverNow() {
	const root = await dirAt(DATA);
	const dir = await dirAt(JOURNALS);
	const runs = new Set();
	for await (const name of dir.keys()) runs.add(name.endsWith(NOW) ? name.slice(0, -NOW.length) : name);
	let made = 0;
	for (const run of [...runs].sort()) {
		const j = await journalHandle(dir, run);
		const now = j === undefined ? undefined : await journalHandle(dir, run + NOW);
		try {
			if (j === undefined || now === undefined) continue;
			// No journal: its run had not started, or had ended.
			const flushed = j === null ? new Map() : records(j);
			const all = new Map([...(flushed.size > 0 && now !== null ? records(now) : []), ...flushed]);
			let [seq] = flushed.keys();
			while (all.has(++seq)) {
				await apply(root, decode(all.get(seq)));
				made++;
			}
		} finally {
			j?.close();
			now?.close();
		}
		// The journal first: .now means nothing without it.
		await dir.removeEntry(run).catch(notFound);
		await dir.removeEntry(run + NOW).catch(notFound);
	}
	return made;
}

// Makes journal `name` and gives its handle; leaves no file where the
// browser has no such handles.
async function journalMake(dir, name) {
	const file = await dir.getFileHandle(name, { create: true });
	try {
		return await file.createSyncAccessHandle();
	} catch (e) {
		await dir.removeEntry(name).catch(() => {});
		throw e;
	}
}

// Named by the time, so recover takes several in order.
const newRun = () => `${String(Date.now()).padStart(15, "0")}-${crypto.randomUUID()}`;

// Takes away a run's journals, whose changes the files have by other means.
export async function journalForget(run) {
	const dir = await dirAt(JOURNALS);
	await dir.removeEntry(run).catch(notFound);
	await dir.removeEntry(run + NOW).catch(notFound);
}

// The game's side of a run's journals: numbers its changes and keeps them
// in .now until the files have them. run names both; done, an Int32Array
// the two Workers share, is the last change the files have (Journal).
export class Front {
	// Without .now (no handle to be had) the changes are only numbered.
	static async open() {
		const run = newRun();
		let handle = null;
		try {
			handle = await journalMake(await dirAt(JOURNALS), run + NOW);
		} catch {}
		return new Front(run, handle);
	}

	constructor(run, handle) {
		this.run = run;
		this.handle = handle;
		this.done = new Int32Array(new SharedArrayBuffer(4));
		this.seq = 0;
		this.end = 0;
		this.off = handle === null; // until the files have every change
	}

	// Keeps a change, and returns its record for Journal.take. The cost is a
	// copy, a hash and a write to the system's cache.
	put(ops) {
		if (this.handle !== null && Atomics.load(this.done, 0) === this.seq) {
			this.end = 0;
			this.off = false;
		}
		const rec = encode(++this.seq, ops);
		if (this.off) return rec;
		try {
			if (this.end + rec.length > NOW_MAX) throw new DOMException("journal: full", "QuotaExceededError");
			writeAll(this.handle, rec, this.end, "journal");
			this.end += rec.length;
		} catch {
			// Never a later change without this one.
			this.off = true;
			try {
				this.handle.truncate(0);
			} catch {}
		}
		return rec;
	}

	// Once the store Worker is done. whole: whether the files have every
	// change; else recover makes them.
	async close(whole) {
		this.handle?.close();
		this.handle = null;
		this.off = true;
		if (whole) await journalForget(this.run);
	}
}

export class Journal {
	// recover() first: this journal's changes are later than theirs. front:
	// the run and done of a Front whose changes it takes; without, it stands
	// alone (put).
	static async open(front = { run: newRun(), done: new Int32Array(1) }) {
		const dir = await dirAt(JOURNALS);
		const handle = await journalMake(dir, front.run);
		const j = new Journal(await dirAt(DATA), dir, front, handle);
		j.floor(0);
		return j;
	}

	constructor(root, dir, front, handle) {
		this.root = root;
		this.dir = dir;
		this.front = front;
		this.handle = handle;
		this.seq = 0; // the last change taken
		this.end = 0;
		this.todo = []; // ops lists in the journal, not yet in the files
		this.running = null;
		this.failed = null; // the first error; the journal is kept then
		this.hole = null; // why a change could not be taken: none is after it
	}

	// Starts the journal again after change seq, which the files have. The
	// record goes over the old ones before they are cut off, so there is one
	// at any moment.
	floor(seq) {
		const rec = encode(seq, []);
		writeAll(this.handle, rec, 0, "journal");
		this.handle.truncate(rec.length);
		this.handle.flush();
		this.end = rec.length;
		Atomics.store(this.front.done, 0, seq);
	}

	// The change is durable when this returns; the files follow (settled).
	// Throws, with nothing changed, when the journal cannot take it.
	put(ops) {
		return this.take(encode(this.seq + 1, ops));
	}

	// put, of a Front's record. Returns the change's ops.
	take(rec) {
		if (this.hole !== null) throw this.hole;
		const ops = decode(rec.subarray(RECORD_HEAD));
		try {
			writeAll(this.handle, rec, this.end, "journal");
			this.handle.flush();
		} catch (e) {
			this.hole = this.failed ??= e;
			try {
				this.handle.truncate(this.end);
			} catch {}
			throw e;
		}
		this.seq++;
		this.end += rec.length;
		this.todo.push(ops);
		this.running ??= this.run();
		return ops;
	}

	async run() {
		while (this.todo.length > 0) {
			const ops = this.todo[0];
			try {
				await apply(this.root, ops);
			} catch (e) {
				// The journal keeps this change and the later ones for the
				// next page to make (recover).
				this.failed ??= e;
				this.running = null;
				return;
			}
			this.todo.shift();
		}
		try {
			if (this.failed === null) this.floor(this.seq);
		} catch (e) {
			this.failed = e;
		}
		this.running = null;
	}

	// A change made in the files at once, not kept in the journal: for a file
	// too large to write twice that something else says is whole (a native
	// blob its key names, readers.js dataSave).
	async direct(ops) {
		await this.settled();
		await apply(this.root, ops);
	}

	// Once every change is in the files; throws what kept one out.
	async settled() {
		while (this.running !== null) await this.running;
		if (this.failed !== null) throw this.failed;
	}

	async close() {
		await this.settled().catch(() => {});
		this.handle.close();
		if (this.failed === null) await this.dir.removeEntry(this.front.run).catch(notFound);
	}
}

// Every stored file of /data: [path ("a/b"), bytes]. recover() first.
export async function dataFiles() {
	const out = [];
	const walk = async (dir, prefix) => {
		for await (const [name, h] of dir.entries()) {
			if (h.kind === "directory") await walk(h, prefix + name + "/");
			else out.push([prefix + name, new Uint8Array(await (await h.getFile()).arrayBuffer())]);
		}
	};
	await walk(await dirAt(DATA), "");
	return out;
}

// A stored file's text, "" when it is not there.
async function dataText(path) {
	const dir = await parentOf(await dirAt(DATA), path, false).catch(notFound);
	const h = await dir?.getFileHandle(path.split("/").at(-1)).catch(notFound);
	return h ? (await h.getFile()).text() : "";
}

// ---- save states ----
//
// A disc's states are in SLOTS files, one a state: STATE_HEAD bytes of
// header (magic, the length and hashes of a JSON text, then the text), then
// the state file's bytes (core/state_file.odin). A write takes the header
// away, writes the blocks that differ from the ones there, and puts the new
// header back last, each flushed before the next, so a header is only ever
// beside the bytes its hashes name. A write goes to the slot of the oldest
// state, so the others are whole whatever becomes of it: two are left, or
// one of the run's own when a slot is protected.
//
// The JSON: run (an id of the run that wrote it), seq (counts up over the
// disc's states), time (Date.now), frame, size, hash (of the blocks'
// hashes), dir (/data's directory of the disc, "discs/<id>") and cards (its
// memory cards' count, CARDS_VER, when the state was taken). A state holds
// the cards' contents as the game saw them: going on from one older than
// the card's last write would undo that write in the game's eyes, so such a
// state is never offered.

const SLOTS = 3;
const STATE_MAGIC = 0x54535350; // "PSST"
const STATE_HEAD = 4096;
const BLOCK = 1 << 16;
// States are kept for this many discs, those written last.
const STATE_DISCS = 3;
// Space left in the quota below which no state is written: the memory cards
// and settings come first.
const STATE_SPARE = 32 << 20;
// Blocks between two looks at the messages waiting (a card's write).
const YIELD_BLOCKS = 32;

// The file in a disc's /data directory counting the writes of its cards.
export const CARDS_VER = "cards.ver";

function headOf(meta) {
	const text = new TextEncoder().encode(JSON.stringify(meta));
	const b = new Uint8Array(STATE_HEAD);
	if (text.length + 16 > STATE_HEAD) throw new Error("state: header too long");
	b.set(text, 16);
	const [x, y] = hash2(b.subarray(16, 16 + text.length));
	const dv = new DataView(b.buffer);
	dv.setUint32(0, STATE_MAGIC, true);
	dv.setUint32(4, text.length, true);
	dv.setUint32(8, x, true);
	dv.setUint32(12, y, true);
	return b;
}

// A header's JSON, or null when it is not whole.
function metaOf(b) {
	if (b.length < STATE_HEAD) return null;
	const dv = new DataView(b.buffer, b.byteOffset);
	const n = dv.getUint32(4, true);
	if (dv.getUint32(0, true) !== STATE_MAGIC || n + 16 > STATE_HEAD) return null;
	const text = b.slice(16, 16 + n);
	const [x, y] = hash2(text);
	if (x !== dv.getUint32(8, true) || y !== dv.getUint32(12, true)) return null;
	return JSON.parse(new TextDecoder().decode(text));
}

const stateDir = async (disc, create) => (await dirAt(STATES)).getDirectoryHandle(disc, { create });

// The whole headers of a disc's slots: [{slot, ...meta}], newest first.
async function stateHeads(dir) {
	const out = [];
	for (let slot = 0; slot < SLOTS; slot++) {
		const h = await dir.getFileHandle(String(slot)).catch(notFound);
		if (!h) continue;
		const meta = metaOf(new Uint8Array(await (await h.getFile()).slice(0, STATE_HEAD).arrayBuffer()));
		if (meta) out.push({ slot, ...meta });
	}
	return out.sort((a, b) => b.seq - a.seq);
}

// What can be continued: [{disc, run, slot, time, frame, seq}], each disc's
// newest state of each run, newest first, but none older than its cards.
// stale: those left out for that, by disc. recover() first.
export async function statesList() {
	const list = [];
	const stale = new Set();
	for await (const [disc, dir] of (await dirAt(STATES)).entries()) {
		if (dir.kind !== "directory") continue;
		const runs = new Set();
		for (const m of await stateHeads(dir)) {
			if (runs.has(m.run)) continue;
			if (!m.dir || m.cards !== await cardsVer(m.dir)) {
				stale.add(disc);
				continue;
			}
			runs.add(m.run);
			list.push({ disc, run: m.run, slot: m.slot, time: m.time, frame: m.frame, seq: m.seq });
		}
	}
	return { list: list.sort((a, b) => b.time - a.time), stale: [...stale] };
}

const cardsVer = async (dir) => (dir ? Number(await dataText(`${dir}/${CARDS_VER}`)) || 0 : 0);

export async function statesForget(disc) {
	await (await dirAt(STATES)).removeEntry(disc, { recursive: true }).catch(notFound);
}

// The hash of the hashes of a state's blocks, read by read(at, n).
function stateHash(size, read) {
	const sums = new Uint32Array(Math.ceil(size / BLOCK) * 2);
	for (let i = 0; i * BLOCK < size; i++) {
		const [x, y] = hash2(read(i * BLOCK, Math.min(BLOCK, size - i * BLOCK)));
		sums[i * 2] = x;
		sums[i * 2 + 1] = y;
	}
	return sums;
}
const sumHash = (sums) => hash2(new Uint8Array(sums.buffer)).join(",");

// A disc's state to go on from: run's newest that is whole, or an older one
// of it, checked byte for byte. {meta, size, get(dst), close()}, or null.
// log(text) says what was passed over.
export async function stateOpen(disc, run, log) {
	const dir = await stateDir(disc, false).catch(notFound);
	if (!dir) return null;
	for (const m of await stateHeads(dir)) {
		if (m.run !== run || !m.dir || m.cards !== await cardsVer(m.dir)) continue;
		const h = await (await dir.getFileHandle(String(m.slot))).createSyncAccessHandle();
		const buf = new Uint8Array(BLOCK);
		const read = (at, n) => {
			const b = buf.subarray(0, n);
			if (h.read(b, { at: STATE_HEAD + at }) !== n) b.fill(0);
			return b;
		};
		if (sumHash(stateHash(m.size, read)) === m.hash) {
			return {
				meta: m,
				size: m.size,
				get(dst) {
					for (let at = 0; at < m.size; at += BLOCK) dst.set(read(at, Math.min(BLOCK, m.size - at)), at);
				},
				close: () => h.close(),
			};
		}
		h.close();
		log(`state: the one of frame ${m.frame} is damaged and is not used\n`);
	}
	return null;
}

// A run's writer of its disc's states.
export class StateSlots {
	// fresh: the run did not continue from a state, so the newest one there,
	// of a run before, stays until a later run.
	static async open(disc, run, fresh) {
		// The discs' states written longest ago go first.
		const root = await dirAt(STATES);
		const others = [];
		for await (const [name, dir] of root.entries()) {
			if (name === disc || dir.kind !== "directory") continue;
			others.push([(await stateHeads(dir))[0]?.time ?? 0, name]);
		}
		others.sort(([a], [b]) => b - a);
		for (const [, name] of others.slice(STATE_DISCS - 1)) await statesForget(name);
		const dir = await stateDir(disc, true);
		const heads = await stateHeads(dir);
		const seqs = Array(SLOTS).fill(0);
		for (const m of heads) seqs[m.slot] = m.seq;
		return new StateSlots(dir, run, seqs, fresh && heads.length > 0 ? heads[0].slot : -1);
	}

	constructor(dir, run, seqs, keep) {
		this.dir = dir;
		this.run = run;
		this.seqs = seqs; // each slot's state's seq, 0 none
		this.keep = keep; // the slot not written, -1 none
		this.seq = Math.max(...seqs);
		this.sums = Array(SLOTS).fill(null); // the hashes of each slot's blocks, when this run wrote it
	}

	// Writes the state at src (a view, shared memory or not) with meta
	// {time, frame, dir, cards}. Returns the bytes written. pause(): awaited
	// every few blocks.
	async write(src, meta, pause) {
		let slot = -1;
		for (let i = 0; i < SLOTS; i++) if (i !== this.keep && (slot < 0 || this.seqs[i] < this.seqs[slot])) slot = i;
		const h = await (await this.dir.getFileHandle(String(slot), { create: true })).createSyncAccessHandle();
		try {
			const need = STATE_HEAD + src.length - h.getSize();
			const est = need > 0 ? await navigator.storage.estimate?.().catch(() => null) : null;
			if (est && est.quota - est.usage < need + STATE_SPARE) throw new DOMException("too little storage is left", "QuotaExceededError");
			const old = this.sums[slot];
			this.sums[slot] = null;
			this.seqs[slot] = 0;
			if (h.getSize() > 0) {
				writeAll(h, new Uint8Array(STATE_HEAD), 0, "state");
				h.flush();
			}
			const blocks = Math.ceil(src.length / BLOCK);
			const sums = new Uint32Array(blocks * 2);
			const buf = new Uint8Array(BLOCK);
			let wrote = STATE_HEAD;
			for (let i = 0; i < blocks; i++) {
				if (i % YIELD_BLOCKS === YIELD_BLOCKS - 1) await pause();
				// A copy: neither the hash nor the write takes shared memory
				// everywhere.
				const from = src.subarray(i * BLOCK, Math.min(src.length, (i + 1) * BLOCK));
				const b = buf.subarray(0, from.length);
				b.set(from);
				const [x, y] = hash2(b);
				sums[i * 2] = x;
				sums[i * 2 + 1] = y;
				if (old !== null && old.length === sums.length && old[i * 2] === x && old[i * 2 + 1] === y) continue;
				writeAll(h, b, STATE_HEAD + i * BLOCK, "state");
				wrote += b.length;
			}
			h.truncate(STATE_HEAD + src.length);
			h.flush();
			const seq = this.seq + 1;
			writeAll(h, headOf({ ...meta, run: this.run, seq, size: src.length, hash: sumHash(sums) }), 0, "state");
			h.flush();
			this.seq = this.seqs[slot] = seq;
			this.sums[slot] = sums;
			return wrote;
		} finally {
			h.close();
		}
	}
}
