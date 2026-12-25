// The SharedArrayBuffers between the play page (main thread), its Worker
// (web/sdl.js, web/net.js) and the audio worklet (web/audio.js). The page
// makes them all before the Worker starts. Offsets are in bytes unless named WORD.

// Control: input from the page. Main writes pads and pushes events; the
// Worker reads them when SDL_PollEvent finds its own queue empty.
export const CONTROL = {
	RING_WRITE_WORD: 0, // events pushed by main, a running count
	RING_READ_WORD: 1, // events taken by the Worker, a running count
	FOCUS_WORD: 2, // 1 while the page has keyboard focus
	// The page's display: main bumps TICK_WORD at each rAF tick after storing
	// the tick's time at TICK_AT (an i64, microseconds on the timeOrigin-based
	// clock both threads read); the Worker paces to it (ps2/host/display.odin).
	TICK_WORD: 3,
	TICK_AT: 16,
	// Main bumps it as the page is hidden: a state is wanted (web/state.js).
	SAVE_WORD: 12,
	// Main bumps it to end the disc's copy into the store: the run then
	// reads the disc where it is.
	NO_COPY_WORD: 13,
	// The page's pause (web/phone.js): main stores PAUSE_WORD 1, and the
	// Worker's next SDL_PollEvent waits until it is 0 again, with HELD_WORD 1
	// while it does.
	PAUSE_WORD: 6,
	HELD_WORD: 7,
	// The page's WebGPU GS is ready to draw a run that began without it
	// (web/gs-gpu-page.js, gpuLater in web/play-worker.js).
	GPU_WORD: 8,
	// What the touch pad has, from a PS1 game's module (psx/host/pad_wasm.odin
	// pad_page): 0 before it says, else 4, with 1 both sticks and with 2 the
	// ANALOG button. Main bumps ANALOG_WORD as that is pressed.
	PAD_WORD: 9,
	ANALOG_WORD: 10,
	// Fast-forward (core/fast_wasm.odin): main bumps FAST_WORD to switch it,
	// and the Worker stores whether it is on.
	FAST_WORD: 11,
	FAST_ON_WORD: 14,
	PADS: 64,
	PAD_SIZE: 128,
	PADS_MAX: 4,
	RING: 64 + 4 * 128,
	RING_LEN: 256, // a power of two
	EVENT_SIZE: 16, // four i32: type, a, b, c
};
CONTROL.SIZE = CONTROL.RING + CONTROL.RING_LEN * CONTROL.EVENT_SIZE;

// A pad slot, offsets from its start. Main fills it in, then stores
// CONNECTED last; a reconnect gets a new INSTANCE. BUTTONS has bit b set
// while SDL_GameControllerButton b is down; AXES are SDL's six axes.
export const PAD = {
	CONNECTED: 0,
	INSTANCE: 4,
	TYPE: 8, // SDL_GameControllerType
	BUTTONS: 12,
	AXES: 16, // 6 x i16
	RUMBLE_OK: 28, // 1 when the pad has a vibrationActuator
	RUMBLE_SEQ: 32, // bumped by the Worker for each request
	RUMBLE_LO: 36,
	RUMBLE_HI: 40,
	RUMBLE_MS: 44,
	NAME: 64, // UTF-8, NUL-terminated, 63 bytes at most
	NAME_MAX: 63,
};

// Event types in the control ring (not SDL's numbers).
export const EV = { KEYDOWN: 1, KEYUP: 2, QUIT: 3 }; // a = scancode, b = repeat

// Audio: an s16 stereo ring. WRITE and READ are running frame counts (i32,
// wrapping), so queued = WRITE - READ. The Worker owns WRITE; the worklet
// moves READ on by compare-and-swap, and the Worker drops the queue by
// storing READ = WRITE, which makes the worklet's swap in flight fail.
export const AUDIO = {
	WRITE_WORD: 0,
	READ_WORD: 1,
	PAUSED_WORD: 2,
	RATE_WORD: 3,
	RING: 16,
	RING_FRAMES: 1 << 15, // 0.68 s at 48 kHz, over AUDIO_LATENCY_MAX (250 ms)
};
AUDIO.SIZE = AUDIO.RING + AUDIO.RING_FRAMES * 4;

// Present: three slots, each one whole frame (header, commands, then every
// texture the commands use, with the pixels they show of it). The Worker writes a slot that
// is neither LATEST nor READING, then stores LATEST. Main stores READING =
// LATEST, then checks LATEST again before it reads, so the Worker never
// writes the slot being read.
export const PRESENT = {
	LATEST_WORD: 0, // -1 before the first frame
	READING_WORD: 1, // -1 when main reads nothing
	FRAMES_WORD: 2, // frames presented, a running count
	SLOTS: 64,
	SLOT_COUNT: 3,
	SLOT_SIZE: 12 << 20,
	// Slot layout, offsets from the slot's start.
	W_WORD: 0, // output (logical) size
	H_WORD: 1,
	NCMD_WORD: 2,
	NTEX_WORD: 3,
	INTEGER_WORD: 4, // 1: scale by whole multiples only
	FRAME_WORD: 5,
	// Present timing, measured by the Worker: STAMP_BYTE an f64, the
	// publish time (performance.timeOrigin + now(), ms); COST_BYTE an f64,
	// present()'s own ms; IMAGE_BYTE an f64, the STAMP of the first present
	// that carried a texture version this one carries; COPIED_WORD the
	// texture bytes it copied.
	STAMP_BYTE: 24,
	COST_BYTE: 32,
	IMAGE_BYTE: 40,
	COPIED_WORD: 12,
	CMDS: 64,
	CMD_WORDS: 16,
	CMDS_MAX: 64,
	// id, kind, w, h, version, scale mode, then the area whose pixels follow
	// (x, y, w, h), row after row.
	TEX_HEADER: 48,
};
PRESENT.TEXTURES = PRESENT.CMDS + PRESENT.CMD_WORDS * 4 * PRESENT.CMDS_MAX;
PRESENT.SIZE = PRESENT.SLOTS + PRESENT.SLOT_COUNT * PRESENT.SLOT_SIZE;

// Net: netplay's datagrams, between the module's ps_net imports and the
// link to the peer (web/net.js). The module writes CONFIG ("bind\npeer",
// CONFIG_LEN bytes) and stores STATE = ASKED; the link stores OPEN or
// FAILED, and the module stores CLOSED at the end. OUT (module to link) and
// IN (link to module) are rings of SLOTS datagrams, each slot a u32 length
// then the bytes; WRITE and READ are running counts, each moved by one side.
// A full ring drops the datagram, as a socket would.
export const NET = {
	STATE_WORD: 0,
	CONFIG_LEN_WORD: 1,
	OUT_WRITE_WORD: 2,
	OUT_READ_WORD: 3,
	IN_WRITE_WORD: 4,
	IN_READ_WORD: 5,
	HEADER: 64,
	CONFIG: 64,
	CONFIG_MAX: 448,
	OUT: 512,
	SLOTS: 256, // a power of two
	SLOT_SIZE: 1536,
	DATAGRAM_MAX: 1532, // core/net.odin DATAGRAM_MAX
	// STATE values.
	IDLE: 0,
	ASKED: 1,
	OPEN: 2,
	FAILED: 3,
	CLOSED: 4,
	OPEN_MS: 60000, // how long open waits for the link
};
NET.IN = NET.OUT + NET.SLOTS * NET.SLOT_SIZE;
NET.SIZE = NET.IN + NET.SLOTS * NET.SLOT_SIZE;

// Learn: a mid-run learned compile's blob, from the page (or Node's
// learnlink.mjs) to the play Worker (web/learn.js). STATE_WORD guards the
// blob: only the deliverer writes it, from EMPTY, and the Worker reads it
// only once READY. GEN_WORD names the compile in flight: a blob delivered
// for another is dropped. The play Worker makes the buffer at its first
// compile, so a run that compiles nothing mid-run has none.
export const LEARN = {
	STATE_WORD: 0, // EMPTY, WRITING, READY or TAKEN (web/learn.js)
	LEN_WORD: 1, // the blob's size, or FAILED or OVERSIZED
	// word 2 unused
	GEN_WORD: 3, // the compile in flight, counted from 1
	BLOB_GEN_WORD: 4, // the compile the blob is from
	DATA: 32,
	DATA_MAX: 16 * 1024 * 1024,
};
LEARN.SIZE = LEARN.DATA + LEARN.DATA_MAX;

// Commands: CLEAR r g b a; FILL r g b a blend x y w h; COPY texture alpha
// blend sx sy sw sh dx dy dw dh.
export const CMD = { CLEAR: 1, FILL: 2, COPY: 3 };

// Texture pixel kinds, from the SDL format: the bytes in memory order.
export const KIND = { BGRX: 0, BGRA: 1, RGBA: 2 };

// SDL_BlendMode.
export const BLEND = { NONE: 0, BLEND: 1, ADD: 2, MOD: 4, MUL: 8 };

// An error for a log: its stack, which in Safari's engine (JavaScriptCore)
// does not say what the error was.
export function errorText(e) {
	const stack = e?.stack;
	if (!stack) return String(e);
	return String(stack).includes(e.message) ? stack : `${e.name}: ${e.message}\n${stack}`;
}
