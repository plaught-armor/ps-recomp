// Runs a test built for wasi_wasm32 whose native code is a wasm32 blob
// (tests/vu_bench, tests/ee_loops, tests/vu_round, tests/vu_native) on the
// play page's WASI shim, SDL and native imports, under Node, or under the
// JavaScriptCore shell, the engine Safari has. Also a module Worker's half of tests/vu_bench/page.mjs,
// which runs it in a browser. The build command is in main.odin.
//
//   node tests/vu_bench/run.mjs vu_bench.wasm
//   jsc -m tests/vu_bench/run.mjs -- vu_bench.wasm
const shell = typeof readFile === "function" && typeof process === "undefined"; // jsc
if (shell && typeof TextEncoder === "undefined") {
	// ASCII is all the test prints and its paths hold.
	globalThis.TextEncoder = class {
		encode(s) {
			return Uint8Array.from(s, (c) => c.charCodeAt(0) & 0x7f);
		}
	};
	globalThis.TextDecoder = class {
		decode(b) {
			let s = "";
			for (const c of b ?? []) s += String.fromCharCode(c);
			return s;
		}
	};
}
if (shell) performance.timeOrigin ??= 0;

// Run the module's bytes with args; log(text) gets what it prints. Returns
// the exit code.
export async function run(bytes, args, log) {
	const { AUDIO, CONTROL, PRESENT } = await import("../../web/layout.js");
	const { NO_BAND } = await import("../../web/band.js");
	const { NO_STATE } = await import("../../web/state.js");
	const { Native } = await import("../../web/native.js");
	const { Sdl } = await import("../../web/sdl.js");
	const { memoryImport, Wasi } = await import("../../web/wasi.js");
	const wasi = new Wasi({ args: ["test", ...args], env: {}, disc: new Map(), log: (fd, text) => log(text) });
	const sdl = new Sdl({
		control: new SharedArrayBuffer(CONTROL.SIZE),
		audio: new SharedArrayBuffer(AUDIO.SIZE),
		present: new SharedArrayBuffer(PRESENT.SIZE),
		post: (m) => m.log !== undefined && log(m.log),
	});
	const native = new Native({ log });
	const limits = memoryImport(bytes);
	const instance = new WebAssembly.Instance(new WebAssembly.Module(bytes), {
		...wasi.imports,
		...(limits && { env: { memory: new WebAssembly.Memory(limits) } }),
		"system:SDL2": sdl.imports,
		"system:ps_native": native.imports,
		"system:ps_band": NO_BAND,
		"system:ps_state": NO_STATE,
	});
	sdl.attach(instance);
	native.attach(instance);
	return wasi.run(instance);
}

if (shell) {
	let line = "";
	const code = await run(readFile(arguments[0], "binary"), arguments.slice(1), (text) => {
		line += text;
		const at = line.lastIndexOf("\n");
		if (at >= 0) {
			print(line.slice(0, at));
			line = line.slice(at + 1);
		}
	});
	quit(code);
} else if (typeof process !== "undefined") {
	const { readFileSync } = await import("node:fs");
	process.exit(await run(readFileSync(process.argv[2]), process.argv.slice(3), (text) => process.stdout.write(text)));
} else {
	onmessage = async (e) => {
		let out = "";
		try {
			const code = await run(new Uint8Array(e.data), [], (text) => (out += text));
			postMessage({ code, out });
		} catch (err) {
			postMessage({ code: -1, out: `${out}${err?.stack ?? err}` });
		}
	};
}
