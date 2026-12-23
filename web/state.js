// The "system:ps_state" imports of play.wasm (core/state_host.odin): the
// save states the page keeps so a run can be continued after it ends
// (web/store.js), as a phone's browser ends one with no word. The module
// asks at each vblank whether one is due. One is: when the page is hidden
// (CONTROL.SAVE_WORD), a moment after the game last wrote its memory card,
// and every KEEP_MS. The state's bytes stay in the module's memory, from
// where the store Worker writes them; none is asked for until it is done.
import { CONTROL } from "./layout.js";

const KEEP_MS = 60000;
// How long the memory cards rest before a state is due for them: a game
// writes a save in many steps.
const CARDS_REST_MS = 1000;
// A new start keeps no state in its first moments: started by mistake and
// left at once, it would push out one worth more.
const FRESH_MS = 20000;
// After a refusal, until the next vblank it is asked again.
const REFUSED_MS = 500;

// The imports of a host that keeps no states.
export const NO_STATE = { poll: () => 0, put: () => {}, size: () => 0, get: () => 0, loaded: () => {}, refuse: () => {} };

export class HostState {
	// control: the page's buffer. held: the state to go on from (stateOpen),
	// or null. keep(ptr, len, frame): takes a state's bytes to the store,
	// and the word of busy (an Int32Array) is cleared once they are read. every: KEEP_MS, for tests.
	// post(message): to the page.
	constructor({ control, held, keep, busy, every = KEEP_MS, post }) {
		this.ctl = new Int32Array(control);
		this.held = held;
		this.keep = keep;
		this.busy = busy;
		this.every = every;
		this.post = post;
		this.asked = Atomics.load(this.ctl, CONTROL.SAVE_WORD);
		this.last = performance.now(); // of the last state asked for
		this.from = held === null && every === KEEP_MS ? performance.now() + FRESH_MS : 0;
		this.cardsAt = 0; // the last card write not in a state, 0 none
		this.refusedAt = 0;
		this.saidRefused = false;
		this.memory = null;
		this.imports = {
			poll: () => this.poll(),
			put: (ptr, len, frame) => this.keep(ptr, len, frame),
			size: () => this.held?.size ?? 0,
			get: (ptr, len) => this.get(ptr, len),
			loaded: (ok) => this.loaded(ok !== 0),
			refuse: (ptr, len) => this.refuse(ptr, len),
		};
	}

	attach(instance) {
		this.memory = instance.exports.memory;
	}

	// The game wrote a memory card.
	cards() {
		this.cardsAt = performance.now();
	}

	poll() {
		if (this.held !== null) return 2;
		if (Atomics.load(this.busy, 0) !== 0) return 0;
		const now = performance.now();
		if (now - this.refusedAt < REFUSED_MS && this.refusedAt > 0) return 0;
		const asked = Atomics.load(this.ctl, CONTROL.SAVE_WORD);
		const cards = this.cardsAt > 0 && now - this.cardsAt >= CARDS_REST_MS;
		if (asked === this.asked && !cards && now - this.last < this.every) return 0;
		if (now < this.from && !cards) {
			this.asked = asked;
			return 0;
		}
		this.was = [this.asked, this.cardsAt, this.last];
		this.asked = asked;
		this.last = now;
		this.cardsAt = 0;
		return 1;
	}

	get(ptr, len) {
		try {
			this.held.get(new Uint8Array(this.memory.buffer, ptr, len));
			return len;
		} catch (e) {
			this.post({ log: `play: the state cannot be read (${e.name}: ${e.message})\n` });
			return 0;
		}
	}

	loaded(ok) {
		const frame = this.held.meta.frame;
		this.held.close();
		this.held = null;
		this.last = performance.now();
		this.post({ continued: { ok, frame } });
	}

	// No state could be taken: what asked for it stands.
	refuse(ptr, len) {
		[this.asked, this.cardsAt, this.last] = this.was;
		this.refusedAt = performance.now();
		if (this.saidRefused) return;
		this.saidRefused = true;
		this.post({ unkept: new TextDecoder().decode(new Uint8Array(this.memory.buffer, ptr, len).slice()) });
	}
}
