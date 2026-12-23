// GPU ports: GP0 command FIFO with VRAM transfers, GP1 display control,
// GPUSTAT and GPUREAD.
package psx_gpu

import "ps:core"
import io "../io"
import render "../render"

// Displayed VRAM region derived from GP1 state.
display: struct {
	x, y, w, h: i32,
	enabled:    bool,
	// 24-bit color: VRAM rows hold packed RGB888 bytes.
	depth24:    bool,
}

@(private)
Vram_Xfer :: struct {
	x, y, w, h: i32,
	// Pixel index within the rectangle.
	pos:        i32,
}

gp: struct {
	cmd:      [dynamic]u32,
	// Words still expected for the command in `cmd` (0: none in progress).
	need:     int,
	polyline: bool,
	upload:   Vram_Xfer,
	uploading: bool,
	download: Vram_Xfer,
	downloading: bool,
	read_latch: u32,
	dma_dir:  u32,
	// GP1(05..08) display registers.
	disp_x, disp_y: i32,
	hrange:   [2]i32,
	vrange:   [2]i32,
	mode:     u32,
	enabled:  bool,
	odd:      bool,
	// GP0(1F) asked for an interrupt, not yet acknowledged by GP1(02).
	irq:      bool,
}

@(private)
xfer_rect :: proc(w1, w2: u32) -> Vram_Xfer {
	w := i32(((w2 & 0xffff) - 1) & 0x3ff) + 1
	h := i32((((w2 >> 16) & 0xffff) - 1) & 0x1ff) + 1
	return {x = i32(w1 & 0x3ff), y = i32((w1 >> 16) & 0x1ff), w = w, h = h}
}

// Write pixels px of upload t from its next one on, a VRAM row's run at
// a time; how many it took and whether the upload wants more.
@(private)
upload_pixels :: proc(t: ^Vram_Xfer, px: []u16) -> (used: int, more: bool) {
	total := t.w * t.h
	for used < len(px) && t.pos < total {
		col := t.pos % t.w
		x := t.x + col
		n := min(int(t.w - col), len(px) - used, int(render.VRAM_W - (x & (render.VRAM_W - 1))))
		render.vram_put_run(x, t.y + t.pos / t.w, px[used:][:n])
		t.pos += i32(n)
		used += n
	}
	return used, t.pos < total
}

// As gp0_write for each of words in turn, an upload's pixels a run at a
// time. A word whose low pixel ends an upload has its high one dropped.
gp0_write_words :: proc(words: []u32) {
	for i := 0; i < len(words); {
		if !gp.uploading {
			gp0_write(words[i])
			i += 1
			continue
		}
		px: [512]u16
		n := min(len(words) - i, len(px) / 2)
		for w, j in words[i:][:n] {
			px[2 * j], px[2 * j + 1] = u16(w), u16(w >> 16)
		}
		used: int
		used, gp.uploading = upload_pixels(&gp.upload, px[:2 * n])
		i += (used + 1) / 2
	}
}

gp0_write :: proc(w: u32) {
	if gp.uploading {
		px := [2]u16{u16(w), u16(w >> 16)}
		_, gp.uploading = upload_pixels(&gp.upload, px[:])
		return
	}
	if gp.need == 0 && !gp.polyline {
		op := w >> 24
		clear(&gp.cmd)
		switch {
		case op >> 5 == 2 && op & 0x08 != 0:
			gp.polyline = true
		case op >> 5 == 5 || op >> 5 == 6:
			gp.need = 3
		case:
			gp.need = render.cmd_len(op)
		}
	}
	append(&gp.cmd, w)
	if gp.polyline {
		// A terminator counts after the first two vertices, where a
		// vertex's first word (its colour, in a shaded line) would be.
		at := len(gp.cmd) - 1
		shaded := gp.cmd[0] & 0x10000000 != 0
		if (at >= 4 && at & 1 == 0 if shaded else at >= 3) && w & 0xf000f000 == 0x50005000 {
			gp.polyline = false
			render.gp0_exec(gp.cmd[:])
		}
		return
	}
	gp.need -= 1
	if gp.need > 0 {
		return
	}
	gp0_command(gp.cmd[:])
}

@(private)
gp0_command :: proc(cmd: []u32) {
	if .Gpu in core.trace.active {
		core.tracef(.Gpu, "gp0 %x", cmd)
	}
	switch cmd[0] >> 29 {
	case 5:
		gp.upload = xfer_rect(cmd[1], cmd[2])
		gp.uploading = true
	case 6:
		gp.download = xfer_rect(cmd[1], cmd[2])
		gp.downloading = true
		render.hi_only_read(i32(gp.download.x), i32(gp.download.y), i32(gp.download.w), i32(gp.download.h))
	case:
		switch cmd[0] >> 24 {
		case 0x01, 0x00:
		// cache clear, nop
		case 0x1f:
			if !gp.irq {
				gp.irq = true
				io.irq_raise(.Gpu)
			}
		case:
			render.gp0_exec(cmd)
		}
	}
}

gpu_read :: proc() -> u32 {
	if !gp.downloading {
		return gp.read_latch
	}
	render.raster_sync()
	t := &gp.download
	first := t.pos == 0
	v: u32
	for k in u32(0) ..< 2 {
		if t.pos < t.w * t.h {
			v |= u32(render.vram_at(t.x + t.pos % t.w, t.y + t.pos / t.w)^) << (16 * k)
			t.pos += 1
		}
	}
	if t.pos >= t.w * t.h {
		gp.downloading = false
	}
	// Past its end a read of two words or more gives its first word again.
	if first {gp.read_latch = v}
	return v
}

gpu_stat :: proc() -> u32 {
	s: u32 = 0x14000000 // ready for a command and a DMA block
	s |= u32(render.gpu.tex_x / 64) | u32(render.gpu.tex_y / 256) << 4 | render.gpu.abr << 5 | render.gpu.tp << 7
	s |= (gp.mode & 0x3f) << 17 | ((gp.mode >> 6) & 1) << 16 | ((gp.mode >> 7) & 1) << 14
	bit :: proc(on: bool, n: u32) -> u32 {return u32(on) << n}
	s |= bit(render.gpu.dither, 9) | bit(render.gpu.draw_shown, 10) | bit(render.gpu.set_mask, 11) |
		bit(render.gpu.check_mask, 12) | bit(render.gpu.no_texture, 15) | bit(!gp.enabled, 23) |
		bit(gp.irq, 24) | bit(gp.downloading, 27)
	// Bit 13 is the field an interlaced picture shows, 1 when there is none.
	s |= bit(gp.mode & 0x20 == 0 || gp.odd, 13)
	s |= gp.dma_dir << 29
	switch gp.dma_dir {
	case 1, 2:
		s |= 1 << 25
	case 3:
		s |= bit(gp.downloading, 25)
	}
	// Bit 31: the odd field of an interlaced picture, or the odd line of the
	// beam; 0 in the vblank.
	if line, blank := io.beam(); !blank {
		s |= bit(gp.odd if gp.mode & 0x20 != 0 else line & 1 != 0, 31)
	}
	return s
}

gp1_write :: proc(v: u32) {
	if .Gpu in core.trace.active {
		core.tracef(.Gpu, "gp1 %08x", v)
	}
	// Commands 40h to FFh are 00h to 3Fh again.
	switch v >> 24 & 0x3f {
	case 0x00:
		gp.enabled = false
		gp.irq = false
		gp.mode = 0
		gp.disp_x, gp.disp_y = 0, 0
		gp.hrange, gp.vrange = {0x200, 0xc00}, {0x10, 0x100}
		gp.dma_dir = 0
		gp.need = 0
		gp.polyline = false
		gp.uploading = false
		gp.downloading = false
		render.gpu = {}
		render.gpu.x2, render.gpu.y2 = 1023, 511
	case 0x01:
		gp.need = 0
		gp.polyline = false
		gp.uploading = false
	case 0x02:
		gp.irq = false
	case 0x03:
		gp.enabled = v & 1 == 0
	case 0x04:
		gp.dma_dir = v & 3
	case 0x05:
		gp.disp_x = i32(v & 0x3fe)
		gp.disp_y = i32((v >> 10) & 0x1ff)
	case 0x06:
		gp.hrange = {i32(v & 0xfff), i32((v >> 12) & 0xfff)}
	case 0x07:
		gp.vrange = {i32(v & 0x3ff), i32((v >> 10) & 0x3ff)}
	case 0x08:
		gp.mode = v & 0xff
	case 0x10 ..= 0x1f:
		// A register's answer leaves the bits it has none of as they were.
		if width, ok := info_bits(v & 0xf); ok {
			mask := u32(1) << width - 1
			gp.read_latch = gp.read_latch &~ mask | gpu_info(v & 0xf) & mask
		} else {
			gp.read_latch = gpu_info(v & 0xf)
		}
	}
	update_display()
}

// The width of GP1(10)'s answer `what`, for the drawing registers.
@(private)
info_bits :: proc(what: u32) -> (n: u32, ok: bool) {
	switch what {
	case 2, 3, 4: return 20, true
	case 5: return 22, true
	}
	return 0, false
}

@(private)
gpu_info :: proc(what: u32) -> u32 {
	switch what {
	case 2:
		return render.gpu.tw_mask_x | render.gpu.tw_mask_y << 5 | render.gpu.tw_off_x << 10 | render.gpu.tw_off_y << 15
	case 3:
		return u32(render.gpu.x1) | u32(render.gpu.y1) << 10
	case 4:
		return u32(render.gpu.x2) | u32(render.gpu.y2) << 10
	case 5:
		return (u32(render.gpu.off_x) & 0x7ff) | (u32(render.gpu.off_y) & 0x7ff) << 11
	case 7:
		return 2
	}
	return gp.read_latch
}

// Set the display start, as GP1 0x05 does: a switch of machine puts back the
// one its world was noted with.
display_start :: proc(x, y: i32) {
	gp.disp_x, gp.disp_y = x & 0x3fe, y & 0x1ff
	update_display()
}

@(private)
update_display :: proc() {
	dots := [4]u64{10, 8, 5, 4}
	io.video_dots(gp.mode & 0x40 != 0 ? 7 : dots[gp.mode & 3])
	widths := [4]i32{256, 320, 512, 640}
	w := widths[gp.mode & 3]
	if gp.mode & 0x40 != 0 {
		w = 368
	}
	lines := gp.vrange[1] - gp.vrange[0]
	if lines <= 0 || lines > 256 {
		lines = 240
	}
	if gp.mode & 0x24 == 0x24 {
		lines *= 2
	}
	display.x = gp.disp_x
	display.y = gp.disp_y
	display.w = w
	display.h = lines
	display.enabled = gp.enabled
	display.depth24 = gp.mode & 0x10 != 0
}

gpu_vblank :: proc() {
	gp.odd = !gp.odd
}
