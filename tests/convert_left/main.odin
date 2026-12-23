// What a conversion (recomp/r5900 and recomp/r3000 generate) does with a
// function whose entry list or code goes wrong, on hand-made programs, for
// each arch a blob is made for:
//
//   - Windward's case: two functions of `jr $ra` and a delay slot back to
//     back, X and Y, with X's slot and Y both addresses the program builds.
//     discover labels the word after a labelled delay slot, which is Y, so X
//     once had an entry at its own end; wasm32 has no block there, and the
//     assert ended the conversion. Every entry is one function's: Y's is Y.
//   - The option native_skip leaves exactly the functions it names: no entry
//     in the blob, the others all there, and on the PS1 the blob's interp
//     list names them, so no learned code is made of them either. A direct
//     call to one goes through the runtime (the blob would not finish with a
//     label bound to nothing).
//
// That a function which cannot be compiled is left like that, and not the
// whole conversion, is the host's part: tests/wasi/convert_left.mjs.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "ps:recomp/mips"
import "ps:recomp/r3000"
import "ps:recomp/r5900"

TEXT :: u32(0x0010_0000)
X :: u32(0x40)
Y :: u32(0x48)
JR_RA :: u32(0x03e0_0008)
NOP :: u32(0)

la :: proc(reg, at: u32) -> [2]u32 {
	return {0x0f << 26 | reg << 16 | (at + 0x8000) >> 16, 0x09 << 26 | reg << 21 | reg << 16 | at & 0xffff}
}
jal :: proc(at: u32) -> u32 {return 0x03 << 26 | at >> 2 & 0x03ff_ffff}
li_v0 :: proc(v: u32) -> u32 {return 0x2402_0000 | v}

// The program at base: main builds X + 4 and Y, and calls X and Y.
program :: proc(base: u32) -> (w: [24]u32) {
	a, b := la(4, base + X + 4), la(5, base + Y)
	head := [?]u32{
		0x27bd_fff0, 0xafbf_0000, a[0], a[1], b[0], b[1], // addiu sp, sw ra
		jal(base + X), NOP, jal(base + Y), NOP,
		0x8fbf_0000, NOP, JR_RA, 0x27bd_0010,
	}
	copy(w[:], head[:])
	w[X / 4], w[X / 4 + 1] = JR_RA, li_v0(1)
	w[Y / 4], w[Y / 4 + 1] = JR_RA, li_v0(2)
	return
}

put32 :: proc(b: []u8, o: int, v: u32) {(^u32le)(&b[o])^ = u32le(v)}
put16 :: proc(b: []u8, o: int, v: u16) {(^u16le)(&b[o])^ = u16le(v)}

// A PS2 executable of one .text section.
elf :: proc() -> []u8 {
	code := program(TEXT)
	OFF :: 0x40
	names := "\x00.text\x00.shstrtab\x00"
	str := OFF + size_of(code)
	sh := (str + len(names) + 3) &~ 3
	b := make([]u8, sh + 3 * 40)
	copy(b, "\x7fELF\x01\x01\x01")
	put16(b, 16, 2)
	put16(b, 18, 8)
	put32(b, 20, 1)
	put32(b, 24, TEXT)
	put32(b, 32, u32(sh))
	put16(b, 40, 52)
	put16(b, 46, 40)
	put16(b, 48, 3)
	put16(b, 50, 2)
	for w, k in code {put32(b, OFF + 4 * k, w)}
	copy(b[str:], names)
	for v, k in ([?]u32{1, 1, 6, TEXT, OFF, size_of(code), 0, 0, 4}) {put32(b, sh + 40 + 4 * k, v)}
	for v, k in ([?]u32{7, 3, 0, 0, u32(str), u32(len(names)), 0, 0, 1}) {put32(b, sh + 80 + 4 * k, v)}
	return b
}

// A PS-X EXE.
PSX_TEXT :: u32(0x8001_0000)
psx_exe :: proc() -> []u8 {
	code := program(PSX_TEXT)
	b := make([]u8, 0x800 + 0x800)
	copy(b, "PS-X EXE")
	put32(b, 0x10, PSX_TEXT)
	put32(b, 0x18, PSX_TEXT)
	put32(b, 0x1c, 0x800)
	put32(b, 0x30, 0x801f_fff0)
	for w, k in code {put32(b, 0x800 + 4 * k, w)}
	return b
}

fail :: proc(args: ..any) -> ! {
	fmt.eprintln(..args)
	fmt.eprintln("FAIL convert_left")
	os.exit(1)
}

// The blob's functions, address -> offset, each address once, and the
// entries of its interp list (these programs have no overlay between them).
functions :: proc(what: string, blob: []u8) -> (out: map[u32]u32, interp: map[u32]bool) {
	word :: proc(b: []u8, at: int) -> u32 {return u32((^u32le)(&b[at])^)}
	HEAD :: 17 * 4 // recomp/native/blob.odin make_blob
	n_imports, n_funcs := int(word(blob, 12)), int(word(blob, 16))
	at := HEAD
	for _ in 0 ..< n_imports {at += 2 + int(blob[at]) + int(blob[at + 1]) << 8}
	for k in 0 ..< n_funcs {
		pc, off := word(blob, at + 8 * k), word(blob, at + 8 * k + 4)
		if pc in out {fail(what, fmt.tprintf("%08x is the entry of two functions", pc))}
		out[pc] = off
	}
	at += 8 * n_funcs
	if word(blob, 20) != 0 {fail(what, "an overlay")}
	for k in 0 ..< int(word(blob, 24)) {interp[word(blob, at + 12 * k)] = true}
	return
}

convert :: proc(dir, backend, exe, arch, skip: string) -> []u8 {
	out := strings.concatenate({dir, "/", backend, ".", arch, ".bin"})
	o := mips.Options{path = exe}
	for kv in ([?][2]string{{"backend", backend}, {"exe", exe}, {"quiet", "true"}, {"native_arch", arch}, {"native_out", out}, {"native_skip", skip}}) {
		if kv[1] != "" {o.values[kv[0]] = kv[1]}
	}
	if backend == "r5900" {r5900.generate(o)} else {r3000.generate(o)}
	blob, err := os.read_entire_file(out, context.allocator)
	if err != nil {fail(out, err)}
	return blob
}

main :: proc() {
	tmp, terr := os.temp_dir(context.allocator)
	if terr != nil {fail(terr)}
	dir := fmt.aprintf("%s/ps_convert_left_%d", tmp, os.get_pid())
	os.make_directory(dir)
	defer os.remove_all(dir)
	checks := 0
	for backend in ([?]string{"r5900", "r3000"}) {
		exe := strings.concatenate({dir, "/", backend, ".exe"})
		base := TEXT if backend == "r5900" else PSX_TEXT
		if os.write_entire_file(exe, elf() if backend == "r5900" else psx_exe()) != nil {fail("cannot write", exe)}
		for arch in ([?]string{"wasm32", "x64_sysv", "x64_win", "arm64"}) {
			what := fmt.tprint(backend, arch)
			whole, _ := functions(what, convert(dir, backend, exe, arch, ""))
			for pc in ([?]u32{0, X, Y}) {
				if base + pc not_in whole {fail(what, fmt.tprintf("%08x has no function", base + pc))}
			}
			if whole[base + X] == whole[base + Y] {fail(what, "Y is an entry of X")}
			// X left out, as the host asks, then both.
			for list in ([?][]u32{{base + X}, {base + X, base + Y}}) {
				skip := fmt.tprintf("%x", list[0])
				if len(list) == 2 {skip = fmt.tprintf("%s,%x", skip, list[1])}
				blob := convert(dir, backend, exe, arch, strings.clone(skip))
				fs, interp := functions(what, blob)
				for pc in list {
					if pc in fs {fail(what, fmt.tprintf("%08x is compiled, not left", pc))}
				}
				n := 0
				for pc in whole {
					// X's other entry goes with it.
					if pc in fs {n += 1} else if pc != base + X && pc != base + X + 4 && pc != base + Y {fail(what, fmt.tprintf("%08x is left too", pc))}
				}
				if len(list) == 1 && base + Y not_in fs {fail(what, "Y is left with X")}
				if n != len(fs) {fail(what, "a function of no use")}
				for pc in list {
					if backend == "r3000" && pc not_in interp {fail(what, fmt.tprintf("%08x is not in the interp list", pc))}
				}
			}
			checks += 1
		}
	}
	fmt.printfln("ok convert_left: %d backends and arches: each entry one function's, and native_skip leaves what it names", checks)
}
