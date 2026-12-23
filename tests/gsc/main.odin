// The compute GS on Vulkan (ps2/gs/gsc.odin) against recorded GS streams
// (.gss, docs/gs-stream.md; .gz too): every word of local memory and every
// picture must be the software GS's. Any Vulkan device does; with Mesa's
// software one:
//
//     VK_ICD_FILENAMES=.../lvp_icd.json gsc [options] <.gss or folder>...
//
//     --specialize sync|off|async   how pipelines are picked (sync)
//     --soft     the integer f32 arithmetic
//     --fast     the mode that is not exact: counts words, fails nothing
//     --whole    the pictures' submissions as the game's: no wait at each
//     --check <file>  the check a game's device must pass first, its result
//                and the driver's pipelines kept in the file
//     --cpu      times the recording alone, nothing drawn
package main

import "core:compress/deflate"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "ps:ps2/gs"

load :: proc(path: string) -> ([]u32, bool) {
	b, err := os.read_entire_file(path, context.allocator)
	if err != nil {return nil, false}
	if strings.has_suffix(path, ".gz") {
		out: [dynamic]u8
		if deflate.decompress_gzip(&out, b) != nil {return nil, false}
		delete(b)
		b = out[:]
	}
	return slice.reinterpret([]u32, b[:len(b) &~ 3]), true
}

RUNS :: 9

cpu :: proc(name: string, w: []u32) {
	g := gs.gsc_make()
	defer gs.gsc_free(g)
	g.submit = proc(g: ^gs.Gsc) {}
	g.readback = proc(g: ^gs.Gsc, pages: [^]u32, shadow: []u32) {}
	best := max(f64)
	for _ in 0 ..< RUNS {
		g.stats = {}
		t := time.tick_now()
		gs.gsc_exec(g, w)
		gs.gsc_submit(g)
		best = min(best, time.duration_milliseconds(time.tick_since(t)))
	}
	fmt.printfln("%s: %.2f ms, %.2f MB, %v", name, best, f64(len(w)) * 4e-6, g.stats)
}

main :: proc() {
	opts := gs.Gsc_Opts{specialize = .Sync, sure = true}
	files: [dynamic]string
	time_only, whole: bool
	for i := 1; i < len(os.args); i += 1 {
		a := os.args[i]
		switch a {
		case "--soft": opts.soft = true
		case "--fast": opts.fast = true
		case "--cpu": time_only = true
		case "--check":
			i += 1
			opts.sure, opts.cache = false, os.args[i]
		case "--whole": whole = true
		case "--specialize":
			i += 1
			opts.specialize = os.args[i] == "off" ? .Off : os.args[i] == "async" ? .Async : .Sync
		case:
			if !os.is_dir(a) {
				append(&files, a)
				continue
			}
			l, _ := os.read_all_directory_by_path(a, context.allocator)
			slice.sort_by(l, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
			for f in l {if strings.contains(f.name, ".gss") {append(&files, strings.clone(f.fullpath))}}
		}
	}
	if len(files) == 0 && opts.sure {
		fmt.eprintln("gsc [options] <.gss or folder>...")
		os.exit(2)
	}
	g: ^gs.Gsc
	if !time_only {
		g = gs.gsc_open(opts)
		if g == nil {os.exit(2)}
	}
	failed := 0
	for path in files {
		name := path[strings.last_index(path, "/") + 1:]
		b, ok := load(path)
		if !ok || len(b) < 2 || b[0] != 0x31535347 || b[1] != gs.VRAM_WORDS {
			fmt.printfln("%s: not a .gss file", name)
			failed += 1
			continue
		}
		defer delete(b)
		at := 2
		vram0 := b[at:][:gs.VRAM_WORDS]
		at += gs.VRAM_WORDS
		stream := b[at + 1:][:b[at]]
		at += 1 + len(stream)
		vram1 := b[at:][:gs.VRAM_WORDS]
		at += gs.VRAM_WORDS
		npics := int(b[at])
		at += 1
		if time_only {
			cpu(name, stream)
			continue
		}
		gs.gsc_fill(g, vram0)
		shadow := slice.clone(vram0)
		defer delete(shadow)
		g.shadow = shadow
		g.stats = {}
		n0, u0 := gs.gsc_gpu_n, gs.gsc_gpu_ns
		t := time.tick_now()
		pics, bad_pics, from := 0, 0, 0
		for i := 0; i < len(stream); {
			op, n := stream[i] & 255, int(stream[i] >> 8)
			if n == 0 {break}
			i += n
			if op != u32(gs.Gss_Op.Scanout) || whole {continue}
			gs.gsc_exec(g, stream[from:i])
			from = i
			if !gs.gsc_finish(g) {break}
			size := g.pic_size[g.pic]
			if size.x == 0 {continue}
			if pics >= npics {
				bad_pics += 1
				break
			}
			w, h := b[at], b[at + 1]
			want := b[at + 2:][:w * h]
			at += 2 + len(want)
			pics += 1
			got := gs.gsc_picture(g.pic)
			same := size == {w, h}
			for y := 0; same && y < int(h); y += 1 {same = slice.equal(got[y * gs.DISP_W:][:w], want[y * int(w):][:w])}
			bad_pics += int(!same)
		}
		gs.gsc_exec(g, stream[from:])
		all := [16]u32{0 ..< 16 = max(u32)}
		g.readback(g, &all[0], shadow)
		ms := time.duration_milliseconds(time.tick_since(t))
		bad, first := 0, -1
		for w, i in shadow {
			if w != vram1[i] {
				if first < 0 {first = i}
				bad += 1
			}
		}
		good := !g.lost && (opts.fast || (bad == 0 && bad_pics == 0 && (whole || pics == npics)))
		failed += int(!good)
		fmt.printf("%s: %s", name, good ? "right" : "WRONG")
		if bad != 0 {fmt.printf(", %d words, the first %x (is %08x, not %08x)", bad, first, shadow[first], vram1[first])}
		if bad_pics != 0 || (!whole && pics != npics) {fmt.printf(", %d of %d pictures wrong", bad_pics, npics)}
		fmt.printfln(", %.0f ms, GPU %.1f ms, %v", ms, f64(gs.gsc_gpu_ns - u0) / 1e6, g.stats)
		_ = n0
		if g.lost {break}
	}
	if g != nil {
		fmt.printfln("%d files, %d wrong; %d pipelines compiled, soft %v", len(files), failed, gs.gsc_compiled, g.soft)
		gs.gsc_close(g)
	}
	os.exit(failed == 0 ? 0 : 1)
}
