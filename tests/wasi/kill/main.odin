// The writer tests/wasi/kill.mjs ends at random moments, in play.wasm's
// place in the play page's Worker: it stores what play stores, the ways play
// does, with contents a reader can check by themselves.
//
//   settings.tsv               core.write_file_atomic, one line
//   cards/slot1.mcd            core.write_file_atomic, 128 KiB (a PS1 card)
//   cards/memcard0.ps2         ps2/iop/mcraw.odin's raw PS2 card: erase
//                              blocks written, then its vblank's flush
//   a state                    core/state_host.odin's imports, STATE_SIZE
//
// Round n writes each with n (fill, write_image), prints "wrote <n> <ms> <card
// us> <image us>" once the last flush returned, with the time the two cards
// took of the thread the game runs on, and rests; every REST_EVERY rounds it rests long
// enough for a state to be kept.
package kill

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"

import "ps:core"
import iop "ps:ps2/iop"

foreign import ps_state "system:ps_state"

@(default_calling_convention = "contextless")
foreign ps_state {
	@(link_name = "poll")
	host_poll :: proc() -> i32 ---
	@(link_name = "put")
	host_put :: proc(p: [^]u8, n: i32, frame: i32) ---
	@(link_name = "size")
	host_size :: proc() -> i32 ---
	@(link_name = "get")
	host_get :: proc(p: [^]u8, n: i32) -> i32 ---
	@(link_name = "loaded")
	host_loaded :: proc(ok: i32) ---
	@(link_name = "refuse")
	host_refuse :: proc(p: [^]u8, n: i32) ---
}

DIR :: "/data/discs/kill"
CARD_SIZE :: 128 << 10
ROUND_BLOCKS :: 6
STATE_SIZE :: 48 << 20
REST_EVERY :: 12
// Of the state's words, the ones that change from one to the next: a third.
STATE_CHANGES :: 3

// The word at i of a file or block of round n, never of another round.
word :: proc(n, i: u32) -> u32 {
	x := n * 0x9e3779b1 + i * 0x85ebca6b
	x = (x ~ (x >> 15)) * 0x2c1b3c6d
	return x ~ (x >> 13)
}

fill :: proc(b: []u8, n: u32) {
	w := ([^]u32)(raw_data(b))[:len(b) / 4]
	for &x, i in w {x = word(n, u32(i))}
	w[0] = n
}

// The state of round n: every STATE_CHANGES'th 64 KiB is the round's, the
// rest of round 0.
fill_state :: proc(b: []u8, n: u32) {
	PART :: 64 << 10
	for at := 0; at < len(b); at += PART {
		fill(b[at:][:PART], n if at / PART % STATE_CHANGES == 0 else 0)
	}
}

check :: proc(what: string, err: os.Error) {
	if err != nil {
		fmt.eprintfln("kill: %s: %v", what, err)
		os.exit(1)
	}
}

write_image :: proc(n: u32) {
	block: [iop.MCRAW_BLOCK]u8
	fill(block[:], n)
	// Block 0, then the round's others: kill.mjs works out which.
	for k in 0 ..< u32(ROUND_BLOCKS) {
		b := 0 if k == 0 else 1 + word(n, k) % (iop.MCRAW_BLOCKS - 1)
		for p in 0 ..< u32(iop.MCRAW_PPB) {
			if !iop.mcraw_write(0, b * iop.MCRAW_PPB + p, block[p * iop.MCRAW_PAGE:][:iop.MCRAW_PAGE]) {
				fmt.eprintln("kill: no raw card in port 0")
				os.exit(1)
			}
		}
	}
	iop.mcraw_flush_all()
}

main :: proc() {
	n := u32(0)
	if len(os.args) > 1 {
		v, _ := strconv.parse_uint(os.args[1])
		n = u32(v)
	}
	if err := core.make_dir_all(DIR + "/cards"); err != .Exist {check("cards", err)}
	core.snap_init(16 << 20)
	iop.mc_root = DIR + "/cards"
	iop.mcraw_init()
	card := make([]u8, CARD_SIZE)
	state := make([]u8, STATE_SIZE)
	for {
		n += 1
		fill(card, n)
		check("settings", core.write_file_atomic("/data/settings.tsv", transmute([]u8)fmt.tprintf("round\t%d\t%d\n", n, word(n, 1))))
		t := time.tick_now()
		check("card", core.write_file_atomic(DIR + "/cards/slot1.mcd", card))
		card_us := time.duration_microseconds(time.tick_lap_time(&t))
		write_image(n)
		image_us := time.duration_microseconds(time.tick_lap_time(&t))
		fmt.printfln("wrote %d %d %d %d", n, time.to_unix_nanoseconds(time.now()) / 1e6, int(card_us), int(image_us))
		free_all(context.temp_allocator)
		rest := 120 if n % REST_EVERY != 0 else 3000
		for _ in 0 ..< rest / 15 {
			switch host_poll() {
			case 1:
				fill_state(state, n)
				host_put(raw_data(state), STATE_SIZE, i32(n))
				fmt.printfln("state %d", n)
			case 2:
				size := int(host_size())
				ok := size == STATE_SIZE && host_get(raw_data(state), i32(size)) == i32(size)
				fmt.printfln("loaded %d %v", n, ok)
				host_loaded(1 if ok else 0)
			}
			time.sleep(15 * time.Millisecond)
		}
	}
}
