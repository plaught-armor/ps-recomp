// The MDEC's block ends and word order (psx/mdec), against what a console
// does (JaCzekanski's ps1-tests mdec/frame, whose stream has both):
//
// - a block ends at its last coefficient (63), and an end code only pads
//   the next one: two 8-bit grey blocks, the first filled up to 63 with no
//   end code after it, the second one level throughout;
// - the data port gives a colour macroblock's four 8x8 blocks one after the
//   other, in 15 and 24 bits, and DMA1 its 16 rows: a macroblock of four
//   levels, one a block, read both ways.
package main

import "core:fmt"
import "core:math"
import "core:os"
import cpu "ps:psx/cpu"
import io "ps:psx/io"
import mdec "ps:psx/mdec"

END :: u16(0xfe00)
OUT :: u32(0x1000)

check :: proc(ok: bool, what: string, args: ..any) {
	if !ok {
		fmt.eprint("FAIL psx_mdec: ")
		fmt.eprintfln(what, ..args)
		os.exit(1)
	}
}

// A decode command and its codes, filled up with end codes to whole words.
decode :: proc(cmd: u32, codes: []u16) {
	n := (len(codes) + 1) / 2
	mdec.mdec_write_cmd(1 << 29 | cmd | u32(n))
	for i in 0 ..< n {
		hi := 2 * i + 1 < len(codes) ? codes[2 * i + 1] : END
		mdec.mdec_write_cmd(u32(codes[2 * i]) | u32(hi) << 16)
	}
}

level :: proc(v: i32) -> u16 {return 1 << 10 | u16(v & 0x3ff)}

main :: proc() {
	mdec.mdec_write_ctrl(1 << 31)
	mdec.mdec_write_cmd(2 << 29 | 1)
	for _ in 0 ..< 32 {mdec.mdec_write_cmd(0x02020202)}
	mdec.mdec_write_cmd(3 << 29)
	table: [64]i16
	for u in 0 ..< 8 {
		for x in 0 ..< 8 {
			k := u == 0 ? math.sqrt(f64(0.5)) : math.cos(f64((2 * x + 1) * u) * math.PI / 16)
			table[u * 8 + x] = i16(math.floor(k * 32767))
		}
	}
	for i in 0 ..< 32 {mdec.mdec_write_cmd(u32(u16(table[2 * i])) | u32(u16(table[2 * i + 1])) << 16)}

	// 62 coefficients of 0 skipped after the first, one at 63.
	decode(1 << 27, {level(100), 62 << 10 | 0, level(200), END})
	words: [dynamic]u32
	for mdec.mdec_read_status() >> 31 == 0 {append(&words, mdec.mdec_read_data())}
	check(len(words) == 32, "two grey blocks gave %d words, want 32", len(words))
	first, second := words[0] & 0xff, words[16] & 0xff
	for w, i in words {
		want := (i < 16 ? first : second) * 0x01010101
		check(w == want, "grey word %d is %08x, want %08x", i, w, want)
	}
	check(second > first && first > 128, "grey levels %d and %d", first, second)

	for depth in ([2]u32{2, 3}) {
		codes := [?]u16{level(0), END, level(0), END, level(-200), END, level(-60), END, level(60), END, level(200), END}
		row := depth == 2 ? 6 : 4 // words
		decode(depth << 27, codes[:])
		port: [192]u32
		for i in 0 ..< row * 32 {
			check(mdec.mdec_read_status() >> 31 == 0, "%d-bit: %d words, want %d", depth == 2 ? 24 : 15, i, row * 32)
			port[i] = mdec.mdec_read_data()
		}
		decode(depth << 27, codes[:])
		c := io.Dma_Channel{madr = OUT, bcr = u32(row * 32), chcr = 0x01000000}
		check(mdec.dma_mdec_out(&c), "DMA1 waits")
		for i in 0 ..< row * 32 {
			block, y, x := i / (row * 8), i / row % 8, i % row
			at := (y + block / 2 * 8) * row * 2 + block % 2 * row + x
			got := cpu.r32(OUT + u32(at) * 4)
			check(got == port[i], "%d-bit: port word %d is %08x, DMA's %d %08x", depth == 2 ? 24 : 15, i, port[i], at, got)
			check(port[i] == port[block * row * 8], "%d-bit: port word %d is not of block %d", depth == 2 ? 24 : 15, i, block)
		}
		check(port[0] != port[row * 8] && port[row * 8] != port[row * 16], "the blocks are one level")
	}
	fmt.println("ok psx_mdec")
}
