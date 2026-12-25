// The calls a page made of launcher.wasm, made of the same file built into
// this program, and its last picture written: tests/wasi/launcher.mjs compares
// that with the page's canvas.
//
//	replay <calls.txt> <calls.bin> <picture.ppm>
//
// A line of calls.txt is `name offset length args...`, its bytes in calls.bin.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import wasm "ps:launcher/wasm"

main :: proc() {
	calls, cerr := os.read_entire_file(os.args[1], context.allocator)
	bytes, berr := os.read_entire_file(os.args[2], context.allocator)
	if cerr != nil || berr != nil {
		fmt.eprintln("replay: no calls")
		os.exit(1)
	}
	w, h: int
	rest := string(calls)
	for line in strings.split_lines_iterator(&rest) {
		f := strings.fields(line)
		if len(f) < 3 {
			continue
		}
		at, _ := strconv.parse_int(f[1])
		n, _ := strconv.parse_int(f[2])
		a: [6]f64
		for v, i in f[3:] {
			a[i], _ = strconv.parse_f64(v)
		}
		if n > 0 {
			p := ([^]u8)(wasm.input(i32(n)))
			copy(p[:n], bytes[at:][:n])
		}
		i := [6]i32{i32(a[0]), i32(a[1]), i32(a[2]), i32(a[3]), i32(a[4]), i32(a[5])}
		switch f[0] {
		case "init":
			wasm.init(i[0])
		case "size":
			wasm.size(i[0], i[1], f32(a[2]))
			w, h = int(wasm.width()), int(wasm.height())
		case "device":
			wasm.device(i[0])
		case "font":
			wasm.font(i[0])
		case "library":
			wasm.library(i[0])
		case "choose":
			wasm.choose(i[0], i[1])
		case "cover":
			wasm.cover(i[0], i[1], i[2])
		case "saves":
			wasm.saves(i[0])
		case "notice":
			wasm.notice(i[0], i[1])
		case "action":
			wasm.action(i[0])
		case "pointer":
			wasm.pointer(i[0], f32(a[1]), f32(a[2]), i[3], a[4])
		case "tick":
			wasm.tick(a[0])
		case "draw":
			wasm.draw(a[0])
		case "next":
			wasm.next(a[0])
		case "panel":
			wasm.panel(i[0])
		case "choose_row":
			wasm.choose_row(i[0])
		case "options":
			wasm.options(i[0])
		case "over":
			wasm.over(i[0])
		case "resume":
			wasm.resume(i[0], i[1], i[2])
		case "version":
			wasm.version(i[0])
		case "heading":
			wasm.heading(i[0])
		case "inset":
			wasm.inset(i[0], i[1], i[2], i[3])
		case "room":
			wasm.room(i[0])
		case "press":
			wasm.press(i[0])
		case:
			fmt.eprintln("replay: what is", f[0])
			os.exit(1)
		}
	}
	px := ([^]u8)(wasm.pixels())[:w * h * 4]
	rgb := make([]u8, w * h * 3)
	for i in 0 ..< w * h {
		copy(rgb[3 * i:][:3], px[4 * i:][:3])
	}
	_ = os.write_entire_file(os.args[3], strings.concatenate({fmt.tprintf("P6\n%d %d\n255\n", w, h), string(rgb)}))
}
