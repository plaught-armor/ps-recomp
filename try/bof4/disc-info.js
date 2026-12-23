// Whose disc an image is, for the phone's page (web/phone.js): its console
// and serial, from the SYSTEM.CNF in its file system. Only a few sectors
// are read.
const SECTOR = 2048;

const sync = (b) => b.length === 16 && b[0] === 0 && b[11] === 0 && b.subarray(1, 11).every((x) => x === 0xff);

// {system: "ps1" | "ps2", serial}, serial "" when the disc names none, or
// null when it is no such disc. image is a Blob: an .iso, or a .bin's first
// track with whole 2352-byte sectors.
async function read(image) {
	const bytes = async (at, n) => new Uint8Array(await image.slice(at, at + n).arrayBuffer());
	const head = await bytes(0, 16);
	const raw = sync(head) ? { size: 2352, skip: head[15] === 2 ? 24 : 16 } : { size: SECTOR, skip: 0 };
	const sector = (n) => bytes(n * raw.size + raw.skip, SECTOR);
	const extent = (b, at) => {
		const v = new DataView(b.buffer, b.byteOffset + at);
		return { lba: v.getUint32(2, true), size: v.getUint32(10, true) };
	};
	const text = (b) => new TextDecoder("latin1").decode(b);
	const volume = await sector(16);
	if (volume.length < SECTOR || text(volume.subarray(1, 6)) !== "CD001") return null;
	const root = extent(volume, 156);
	const files = new Map();
	for (let k = 0; k < Math.min(Math.ceil(root.size / SECTOR), 32); k++) {
		const b = await sector(root.lba + k);
		for (let at = 0; at + 33 < b.length && b[at] > 0; at += b[at]) {
			files.set(text(b.subarray(at + 33, at + 33 + b[at + 32])).replace(/;.*$/, "").toUpperCase(), extent(b, at));
		}
	}
	const cnf = files.get("SYSTEM.CNF");
	if (!cnf) return files.has("PSX.EXE") ? { system: "ps1", serial: "" } : null;
	const boot = /^\s*BOOT(2?)\s*=\s*(\S+)/im.exec(text((await sector(cnf.lba)).subarray(0, cnf.size)));
	if (!boot) return null;
	const id = /([A-Z]{4})[_-]?(\d{3})\.?(\d{2})/i.exec(boot[2]);
	return { system: boot[1] ? "ps2" : "ps1", serial: id ? `${id[1].toUpperCase()}-${id[2]}${id[3]}` : "" };
}

// The files a .cue names, in its order.
export const cueFiles = (text) => [...text.matchAll(/^\s*FILE\s+(?:"([^"]+)"|(\S+))/gim)].map((m) => (m[1] ?? m[2]).split(/[\\/]/).pop());

// The same for the disc `name` among files, its Files (a pick, or
// web/readers.js storedFiles).
export async function discInfo(name, files) {
	const file = (n) => files.find((f) => f.name.toLowerCase() === n.toLowerCase());
	try {
		let image = file(name);
		if (/\.cue$/i.test(name)) image = file(cueFiles(await image.text())[0] ?? "");
		return image ? await read(image) : null;
	} catch {
		return null; // not readable: the page shows it as a disc of no console
	}
}
