// The launcher as a module (launcher/wasm) against the same file built into
// this program: every screen at four sizes, each picture and answer. This side
// makes the calls and writes them down with what it got; run.mjs makes the same
// calls of launcher.wasm and compares, picture for picture, byte for byte.
//
//	odin run tests/launcher -collection:ps=. -- <directory>
//	node tests/launcher/run.mjs launcher.wasm <directory>
package main

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import wasm "ps:launcher/wasm"

out: strings.Builder
bytes: [dynamic]u8
shots, w, h: int
dir: string
failed: bool

// One line of the script: the call, what it gave, its numbers, and where its
// bytes are.
said :: proc(name: string, got: i32, data: []u8, args: ..f64) {
	fmt.sbprintf(&out, "%s %d %d %d", name, got, len(bytes), len(data))
	append(&bytes, ..data)
	for a in args {
		fmt.sbprintf(&out, " %.3f", a)
	}
	strings.write_byte(&out, '\n')
}

give :: proc(data: []u8) {
	p := ([^]u8)(wasm.input(i32(len(data))))
	copy(p[:len(data)], data)
}

draw :: proc(ms: f64) {
	n := wasm.draw(ms)
	r := ([^][4]i32)(wasm.rects())[:n]
	px := ([^]u8)(wasm.pixels())[:w * h * 4]
	b := make([dynamic]u8, context.temp_allocator)
	for v in r {
		for c in v {
			c := c
			append(&b, ..(cast([^]u8)&c)[:4])
		}
	}
	sum := hash.hash_bytes(.SHA256, px, context.temp_allocator)
	append(&b, ..sum)
	said("draw", n, b[:], ms)
	said("next", wasm.next(ms), nil, ms)
	shots += 1
	if len(os.args) > 2 {
		rgb := make([]u8, w * h * 3, context.temp_allocator)
		for i in 0 ..< w * h {
			copy(rgb[3 * i:][:3], px[4 * i:][:3])
		}
		head := fmt.tprintf("P6\n%d %d\n255\n", w, h)
		p, _ := filepath.join({dir, fmt.tprintf("%03d.ppm", shots)}, context.temp_allocator)
		_ = os.write_entire_file(p, strings.concatenate({head, string(rgb)}, context.temp_allocator))
	}
}

act :: proc(a: i32) -> i32 {
	c := wasm.action(a)
	said("action", c, nil, f64(a))
	return c
}

point :: proc(kind: i32, x, y: f32, ms: f64, clicks: i32 = 1) {
	said("pointer", wasm.pointer(kind, x, y, clicks, ms), nil, f64(kind), f64(x), f64(y), f64(clicks), ms)
}

library :: proc(str: string) {
	give(transmute([]u8)str)
	wasm.library(i32(len(str)))
	said("library", 0, transmute([]u8)str, f64(len(str)))
}

TITLES := [?]string{"Windward Light", "Harbour Lights", "The Long Walk Home from the Lighthouse at the End of the Sea", "\u98a8\u306e\u3068\u3082\u3057\u3073", "\u00c9clair \u00e0 No\u00ebl", "Cinder Road", "\u041d\u043e\u0447\u043d\u043e\u0439 \u043f\u043e\u0435\u0437\u0434"}

games :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		fmt.sbprintf(&b, "game\tg%d\t%s\t%s\n", i, TITLES[i % len(TITLES)], "ps1" if i % 2 == 1 else "ps2")
		fmt.sbprintf(&b, "disc\tSLUS-%05d\t%s\t%d\n", i, "ok at frame 300" if i == 4 else "", 3 if i == 2 else 2)
		if i == 3 {
			fmt.sbprintf(&b, "disc\tSLUS-%05d\t\t0\n", 900 + i)
		}
	}
	return strings.to_string(b)
}

// A picture that is nowhere flat.
cover :: proc(game, cw, ch: int) {
	b := make([]u8, cw * ch * 3, context.temp_allocator)
	for y in 0 ..< ch {
		for x in 0 ..< cw {
			copy(b[(y * cw + x) * 3:], []u8{u8(x * 5 + game * 40), u8(y * 3), u8(x * y / 7)})
		}
	}
	give(b)
	wasm.cover(i32(game), i32(cw), i32(ch))
	said("cover", 0, b, f64(game), f64(cw), f64(ch))
}

// A save icon of each kind, made up: a PS1 card's, and a PS2 model of a few
// triangles that lean every way.
icons :: proc() {
	card := make([]u8, 128 * 1024, context.temp_allocator)
	card[0], card[1], card[128] = 'M', 'C', 0x51
	b := card[8192:]
	b[0], b[1], b[2] = 'S', 'C', 0x13
	for i in 0 ..< 16 {
		endian.put_u16(b[0x60 + 2 * i:], .Little, u16(i * 0x0861))
	}
	for i in 0 ..< 3 * 128 {
		b[128 + i] = u8(i * 7 + i / 8)
	}
	give(card)
	said("icon_ps1", wasm.icon_ps1(1, i32(len(card))), card, 1, f64(len(card)))

	ico := make([dynamic]u8, context.temp_allocator)
	put32 :: proc(b: ^[dynamic]u8, values: ..u32) {
		for v in values {
			w: [4]u8
			endian.put_u32(w[:], .Little, v)
			append(b, ..w[:])
		}
	}
	VERTS :: 36
	put32(&ico, 0x00010000, 1, 0x07, 0x3f800000, VERTS)
	for i in 0 ..< VERTS {
		v := [12]i16{i16(i * 977 % 4001 - 2000), i16(-i * 1361 % 4001), i16(i * 577 % 3001 - 1500), 1024, i16(i * 331 % 8001 - 4000), i16(i * 773 % 8001 - 4000), i16(i * 191 % 8001 - 4000), 0, i16(i * 521 % 4096), i16(i * 911 % 4096), 0, 0}
		for c in v[:10] {
			t: [2]u8
			endian.put_i16(t[:], .Little, c)
			append(&ico, ..t[:])
		}
		append(&ico, u8(128 + i), u8(255 - i), 200, 0x80)
	}
	put32(&ico, 1, 0, 0, 0, 1, 0, 1, 0, 0)
	for i in 0 ..< 128 * 128 {
		t: [2]u8
		endian.put_u16(t[:], .Little, u16(i * 31 + i / 128 * 97))
		append(&ico, ..t[:])
	}
	give(ico[:])
	said("icon_ps2", wasm.icon_ps2(0, 0, i32(len(ico))), ico[:], 0, 0, f64(len(ico)))
}

size :: proc(sw, sh: int, dpi: f32) {
	w, h = sw, sh
	wasm.size(i32(w), i32(h), dpi)
	said("size", 0, nil, f64(w), f64(h), f64(dpi))
}

rows :: proc(name, str: string, call: proc "c" (n: i32)) {
	give(transmute([]u8)str)
	call(i32(len(str)))
	said(name, 0, transmute([]u8)str, f64(len(str)))
}

main :: proc() {
	dir = os.args[1]
	// Its own: the module lets go of the default one in each call.
	temp := runtime.Arena{backing_allocator = context.allocator}
	context.temp_allocator = runtime.arena_allocator(&temp)
	font := #load("../../core/fonts/MPLUS1p-Regular.ttf")
	ms: f64
	for s, si in ([?][3]int{{1280, 720, 0}, {1920, 1080, 0}, {1080, 2340, 420}, {2340, 1080, 420}, {481, 363, 0}}) {
		wasm.init(15)
		said("init", 0, nil, 15)
		size(s[0], s[1], f32(s[2]))
		dev := i32(4 if s[2] > 0 else si)
		wasm.device(dev)
		said("device", 0, nil, f64(dev))
		draw(ms) // no games
		library(games(7))
		said("needs_font", wasm.needs_font(), nil)
		if si == 0 {
			give(font)
			said("font", wasm.font(i32(len(font))), font, f64(len(font)))
		}
		cover(4, 200, 283)
		cover(5, 150, 150)
		// The swing, and both kinds of icon through a turn.
		for i in 0 ..< 6 {
			draw(ms + f64(i) * 340)
		}
		icons()
		for i in 0 ..< 6 {
			draw(ms + f64(i) * 940)
		}
		for _ in 0 ..< 4 {
			act(4)
			draw(ms)
		}
		act(20) // Options, with a key's marks
		draw(ms)
		act(2)
		draw(ms)
		act(10)
		act(17)
		rows("saves", "Memory card 1\t3 saves\nMemory card 2\tNo saves yet", wasm.saves)
		draw(ms)
		act(10)
		act(11)
		rows("settings", "Renderer\tdefault (Vulkan)\t\t0\nScale (Vulkan)\t8x\tthis disc\t0\nIOP modules\tHLE\tset by PS_IRX\t1\nCode\tdefault (native)\tall discs\t0", wasm.settings)
		act(2)
		act(4)
		draw(ms)
		act(20)
		act(10)
		rows("notice", "Cannot save the setting (see the terminal).", proc "c" (n: i32) {wasm.notice(n, 1)})
		draw(ms)
		act(10)
		wasm.choose(2, 0)
		said("choose", 0, nil, 2, 0)
		act(12)
		draw(ms)
		wasm.choose(3, 1)
		said("choose", 0, nil, 3, 1)
		draw(ms)
		act(16)
		act(1)
		act(1)
		act(7)
		draw(ms) // the question
		act(10)
		// Many, a press held on one, a drag, and the last: the blank disc.
		library(games(60))
		draw(ms)
		x, y := f32(s[0]) / 2, f32(s[1]) / 2
		point(0, x, y, ms + 100)
		said("next", wasm.next(ms + 200), nil, ms + 200)
		said("tick", wasm.tick(ms + 650), nil, ms + 650)
		draw(ms + 700)
		act(10)
		point(0, x, y, ms + 800)
		point(1, x, y - f32(s[1]) / 3, ms + 850)
		point(1, x, y - f32(s[1]) / 3, ms + 860)
		point(2, x, y - f32(s[1]) / 3, ms + 900)
		draw(ms + 900)
		for _ in 0 ..< 30 {
			act(6)
		}
		act(4)
		draw(ms + 1000)
		act(7)
		draw(ms + 1100)
		for i in 0 ..< 8 {
			said("get", wasm.get(i32(i)), nil, f64(i))
		}
		ms += 61_000
		said("tick", wasm.tick(ms), nil, ms)
		draw(ms) // at rest
		free_all(context.temp_allocator)
	}
	calls, _ := filepath.join({dir, "calls.txt"}, context.temp_allocator)
	data, _ := filepath.join({dir, "calls.bin"}, context.temp_allocator)
	if os.write_entire_file(calls, out.buf[:]) != nil || os.write_entire_file(data, bytes[:]) != nil {
		fmt.eprintln("launcher: cannot write to", dir)
		os.exit(1)
	}
	sum := hash.hash_bytes(.SHA256, bytes[:], context.temp_allocator)
	fmt.printfln("launcher: %d pictures, %s", shots, hex.encode(sum[:8], context.temp_allocator))
}
