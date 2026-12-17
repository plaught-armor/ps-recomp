package ps2_vu

// Card 212 probe (record only, never landed). P212_FROM=<vblank>,
// P212_TO=<vblank>, P212_OUT=<dir>: from vblank FROM to TO, VU1 runs in the
// interpreter and every interpreted pair is counted per (micro image hash,
// pc). Each vblank writes "vblank hash pc count" lines to <dir>/counts.tsv
// and each new image to <dir>/img-<hash>.bin.

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:strconv"
import "ps:core"

@(private)
P212 :: struct {
	init:   bool,
	from:   int,
	to:     int,
	on:     bool,
	dir:    string,
	out:    ^os.File,
	gen:    u32,
	hash:   u64,
	counts: map[[2]u64]u64,
	images: map[u64]bool,
}

@(private)
p212: P212

@(private)
p212_reset_picks :: proc() {
	for &g in vu1_table.pick_gen {g = ~u32(0)}
	vu1_table.stop_gen = ~u32(0)
}

// Called by the host at the start of each vblank's work, vb counted after it.
p212_vblank :: proc(vb: int) {
	if !p212.init {
		p212.init = true
		context.allocator = core.long_allocator()
		p212.from, _ = strconv.parse_int(core.env("P212_FROM"))
		p212.to, _ = strconv.parse_int(core.env("P212_TO"))
		p212.dir = fmt.aprintf("%s", core.env("P212_OUT"))
		p212.counts = make(map[[2]u64]u64)
		p212.images = make(map[u64]bool)
	}
	if p212.from <= 0 || p212.dir == "" {return}
	if p212.on && p212.out != nil {
		buf: [64]u8
		for k, n in p212.counts {
			s := fmt.bprintf(buf[:], "%d\t%016x\t%04x\t%d\n", vb - 1, k[0], k[1], n)
			_, _ = os.write(p212.out, transmute([]u8)s)
		}
		clear(&p212.counts)
	}
	if vb == p212.from {
		f, err := os.open(fmt.tprintf("%s/counts.tsv", p212.dir), {.Write, .Create, .Trunc}, os.Permissions_Default_File)
		if err != nil {
			fmt.eprintfln("p212: cannot open counts: %v", err)
			return
		}
		p212.out = f
		p212.on = true
		p212.gen = 0
		vu1_table.nocomp = true
		p212_reset_picks()
		fmt.eprintfln("p212: on at vblank %d", vb)
	}
	if vb == p212.to && p212.on {
		p212.on = false
		vu1_table.nocomp = false
		p212_reset_picks()
		_ = os.close(p212.out)
		p212.out = nil
		fmt.eprintfln("p212: off at vblank %d", vb)
	}
}

@(private)
p212_pair :: proc(pc: u32) {
	if p212.gen != vu1_micro_gen {
		p212.gen = vu1_micro_gen
		p212.hash = u64(xxhash.XXH3_64_default(vu1.micro))
		if p212.hash not_in p212.images {
			p212.images[p212.hash] = true
			_ = os.write_entire_file(fmt.tprintf("%s/img-%016x.bin", p212.dir, p212.hash), vu1.micro)
		}
	}
	p212.counts[{p212.hash, u64(pc)}] += 1
}
