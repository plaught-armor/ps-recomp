#+build !wasi
// PS_TEXTURE_PACK=<dir>: the GPU GS samples PNGs from dir in place of the
// textures they replace, found by the name PS_TEXTURE_DUMP gives a texture
// (texdump.odin), so a dumped file edited and put in dir replaces its
// texture:
//
//   <image>-<clut>-<psm>-<w>x<h>.png               the whole texture
//   <image>-<clut>-<psm>-<w>x<h>@<u>,<v>,<pw>x<ph>.png
//                                                  a patch: texels u..u+pw,
//                                                  v..v+ph of it, the rest
//                                                  as the game has them
//
// A file holds 2^k times the texels a side of what it replaces (k 0..3:
// 1x, 2x, 4x or 8x), RGBA with the dump's alpha (0..255 for the PS2's
// 0..0x80, tex_pack_alpha_in). A texture's files share one k. Only dir
// itself is read, not folders in it.
//
// Lazily: at a texture's first bind (tdump_bind, by its name) its files go
// to the pack's threads, which read and decode them and box-filter mipmap
// levels 1..7 from level 0; the game's texels stand until the vblank after
// they finish, when it is uploaded. It stays in tpack.buf until quit, and
// the vblank's draws pay only the upload. PS_TEXTURE_PACK_MB sizes it,
// 256 MB by default. A texture with no room left stays unpacked (the rest
// are not evicted): logged once, its binds counted at quit.
//
// The files are user input: a name that does not parse, a PSM that is not
// a texture format, a file whose size is not 2^k times its texture's or
// patch's (k as its other files), a patch outside its texture, or bytes
// that do not decode to 8-bit RGB(A) is logged by name and skipped. The
// size is read from the PNG header before anything is decoded.
package ps2_gs

import "base:intrinsics"
import "core:fmt"
import "core:image"
import "core:image/png"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"
import vk "vendor:vulkan"
import "ps:core"

// Tdump_Tex.pack below TPACK_FIRST: 0 not looked up yet, or one of these.
@(private)
TPACK_NONE :: 1 // no file, or none usable
@(private)
TPACK_FULL :: 2 // no room left in tpack.buf
@(private)
TPACK_WAIT :: 3 // its files with the pack's threads
@(private)
TPACK_THREADS :: 2
@(private)
TPACK_FIRST :: 16 // first offset of a replacement
@(private)
TPACK_LEVELS :: 8 // levels kept: MXL reaches 7

// A file name of the pack, parsed.
Tex_Pack_File :: struct {
	image, clut: u64,
	psm, w, h:   u32,
	patch:       bool,
	rect:        [4]u32, // a patch's u, v, width and height in the texture's texels
}

// A dumped texel's alpha (texdump.odin): the PS2's 0..0x80 doubled,
// clamped to 255.
tex_pack_alpha_out :: #force_inline proc(a: u32) -> u32 {
	return min(a * 2, 255)
}

// A pack texel's alpha back to the PS2's: tex_pack_alpha_out inverted for
// 0..0x80, the nearest value between.
tex_pack_alpha_in :: #force_inline proc(a8: u32) -> u32 {
	return (a8 * 128 + 127) / 255
}

// A file name as the pack names files (above), or false. Strict: the hashes
// 1 to 16 hex digits, psm 2 hex digits of a texture format, w and h powers
// of 2 up to 1024, a patch non-empty and inside the texture.
tex_pack_parse :: proc(name: string) -> (f: Tex_Pack_File, ok: bool) {
	stem := strings.trim_suffix(name, ".png")
	if len(stem) == len(name) {return}
	parts: [4]string
	rest := stem
	for i in 0 ..< 3 {
		at := strings.index_byte(rest, '-')
		if at < 0 {return}
		parts[i], rest = rest[:at], rest[at + 1:]
	}
	parts[3] = rest
	f.image = tpack_hex(parts[0], 16) or_return
	f.clut = tpack_hex(parts[1], 16) or_return
	if len(parts[2]) != 2 {return}
	psm := tpack_hex(parts[2], 2) or_return
	f.psm = u32(psm)
	switch f.psm {
	case PSMCT32, PSMCT24, PSMCT16, PSMCT16S, PSMT8, PSMT4, PSMT8H, PSMT4HL, PSMT4HH:
	case: return
	}
	size := parts[3]
	if at := strings.index_byte(size, '@'); at >= 0 {
		f.patch = true
		patch := size[at + 1:]
		size = size[:at]
		c0 := strings.index_byte(patch, ',')
		if c0 < 0 {return}
		c1 := strings.index_byte(patch[c0 + 1:], ',')
		if c1 < 0 {return}
		f.rect[0] = tpack_dec(patch[:c0]) or_return
		f.rect[1] = tpack_dec(patch[c0 + 1:][:c1]) or_return
		f.rect[2], f.rect[3] = tpack_dims(patch[c0 + 1:][c1 + 1:]) or_return
	}
	f.w, f.h = tpack_dims(size) or_return
	for v in ([2]u32{f.w, f.h}) {
		if v == 0 || v > 1024 || v & (v - 1) != 0 {return}
	}
	if f.patch {
		r := f.rect
		if r[2] == 0 || r[3] == 0 || r[0] + r[2] > f.w || r[1] + r[3] > f.h {return}
	} else {
		f.rect = {0, 0, f.w, f.h}
	}
	return f, true
}

// 1..n lowercase or uppercase hex digits.
@(private)
tpack_hex :: proc(s: string, n: int) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > n {return}
	for c in transmute([]u8)s {
		d: u64
		switch c {
		case '0' ..= '9': d = u64(c - '0')
		case 'a' ..= 'f': d = u64(c - 'a' + 10)
		case 'A' ..= 'F': d = u64(c - 'A' + 10)
		case: return
		}
		v = v << 4 | d
	}
	return v, true
}

// 1..5 decimal digits.
@(private)
tpack_dec :: proc(s: string) -> (v: u32, ok: bool) {
	if len(s) == 0 || len(s) > 5 {return}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return}
		v = v * 10 + u32(c - '0')
	}
	return v, true
}

// <w>x<h>, decimal.
@(private)
tpack_dims :: proc(s: string) -> (w, h: u32, ok: bool) {
	at := strings.index_byte(s, 'x')
	if at < 0 {return}
	w = tpack_dec(s[:at]) or_return
	h = tpack_dec(s[at + 1:]) or_return
	return w, h, true
}

// A file of a texture: its path and the rect it covers, in the texture's
// texels (the whole texture for its full file).
@(private)
Tpack_Src :: struct {
	path: string,
	rect: [4]u32,
}

// A texture the pack has files for: psm, w, h of its name, its full file's
// path ("" for none) and its patches.
@(private)
Tpack_Name :: struct {
	psm, w, h: u32,
	full:      string,
	patches:   [dynamic]Tpack_Src,
}

@(private)
tpack: struct {
	buf:         core.Vk_Buf, // replacements, all levels each, at Tdump_Tex.pack
	top, cap:    u32, // words
	mb:          int,
	names:       map[[2]u64]Tpack_Name,
	full_logged: bool,
	files:       int, // pack files found at init
	skipped:     int, // files skipped: name, size or bytes
	loaded:      int, // textures replaced
	full:        int, // textures with no room
	full_binds:  int, // binds of those
	// The threads that read and decode files, their jobs not yet taken back
	// (tpack_poll), and the allocator of the jobs: host memory, safe across
	// threads, not the emulated heap. Jobs are numbered as handed out (sent)
	// and placed in tpack.buf in that order (placed; done holds the ones
	// finished ahead of their turn), so where each replacement lies does not
	// depend on which thread finishes first.
	pool:        thread.Pool,
	waiting:     int,
	alloc:       mem.Allocator,
	sent:        int,
	placed:      int,
	done:        [dynamic]^Tpack_Job,
	// Binds that drew the game's texels while their replacement decoded,
	// and the vblank of the last.
	wait_binds:  int,
	wait_last:   u64,
	// Time this vblank's draws spent on the pack (TSC ticks, tdump_ms) and
	// its uploads; vblanks with 2 ms or more of it (vblank, uploads, time);
	// the worst.
	cost:        u64,
	loads:       int,
	hitches:     [dynamic]Tpack_Hitch,
	worst:       u64,
	worst_at:    u64,
}

@(private)
Tpack_Hitch :: struct {
	frame: u64,
	loads: int,
	cost:  u64,
}

// Turn the pack on, reading file names from dir. The host calls it once at
// start, after hw_init.
tex_pack_init :: proc(dir: string) -> bool {
	if !hw_on {
		fmt.eprintln("texture pack: the GPU GS only (not with SW=1)")
		return false
	}
	tpack.mb = 256
	if s := core.env("TEXTURE_PACK_MB"); s != "" {
		mb, ok := strconv.parse_int(s, 10)
		if !ok || mb < 1 || mb > 4095 {
			fmt.eprintln("texture pack: PS_TEXTURE_PACK_MB must be 1..4095 (MB), not", s)
			return false
		}
		tpack.mb = mb
	}
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		fmt.eprintln("texture pack: cannot read", dir, err)
		return false
	}
	for fi in infos {
		if fi.type != .Regular || !strings.has_suffix(fi.name, ".png") {continue}
		f, ok := tex_pack_parse(fi.name)
		if !ok {
			fmt.eprintln("texture pack: skipped, not a pack name:", fi.fullpath)
			tpack.skipped += 1
			continue
		}
		_, n, fresh, _ := map_entry(&tpack.names, [2]u64{f.image, f.clut})
		if fresh {
			n^ = {psm = f.psm, w = f.w, h = f.h}
		} else if n.psm != f.psm || n.w != f.w || n.h != f.h {
			fmt.eprintln("texture pack: skipped, another file names its texture with another psm or size:", fi.fullpath)
			tpack.skipped += 1
			continue
		}
		path := strings.clone(fi.fullpath) // fullpath is in the temp arena, freed each vblank
		if f.patch {
			append(&n.patches, Tpack_Src{path, f.rect})
		} else {
			n.full = path
		}
		tpack.files += 1
	}
	tpack.cap = u32(tpack.mb) << 18
	tpack.top = TPACK_FIRST
	tpack.buf = core.vk_buf_create(int(tpack.cap) * 4, {.STORAGE_BUFFER, .TRANSFER_DST}, {.DEVICE_LOCAL})
	hw_prim_create(true)
	tpack.alloc = core.host_allocator.procedure != nil ? core.host_allocator : context.allocator
	thread.pool_init(&tpack.pool, tpack.alloc, TPACK_THREADS)
	thread.pool_start(&tpack.pool)
	fmt.eprintf("texpack: %d files for %d textures in %s (%d skipped), %d MB\n", tpack.files, len(tpack.names), dir, tpack.skipped, tpack.mb)
	tdump_start()
	tex_pack_on = true
	return true
}

// At quit (from tex_dump_print): the summary, and each vblank that spent
// 2 ms or more on the pack.
@(private)
tpack_print :: proc() {
	for h in tpack.hitches {
		fmt.eprintf("texpack: load hitch at vblank %d: %d uploads, %.3f ms\n", h.frame, h.loads, tdump_ms(h.cost))
	}
	fmt.eprintf("texpack: %d textures replaced, %.1f of %d MB; %d still decoding, %d binds while decoding (last at vblank %d); %d files skipped; %d textures, %d binds pack full; %d binds CLUT gone; worst load vblank %.3f ms at vblank %d; worst rehash vblank %d binds at vblank %d\n",
		tpack.loaded, f64(tpack.top) / f64(1 << 18), tpack.mb, tpack.waiting, tpack.wait_binds, tpack.wait_last, tpack.skipped, tpack.full, tpack.full_binds, tdump.clut_gone,
		tdump_ms(tpack.worst), tpack.worst_at, tdump.rehash_max, tdump.rehash_at)
}

// At each vblank (from tex_dump_frame, before tdump.frame moves on): the
// finished textures uploaded, then the vblank's cost logged.
@(private)
tpack_frame :: proc() {
	tpack_poll()
	if tdump_ms(tpack.cost) >= 2 {append(&tpack.hitches, Tpack_Hitch{tdump.frame, tpack.loads, tpack.cost})}
	if tpack.cost > tpack.worst {tpack.worst, tpack.worst_at = tpack.cost, tdump.frame}
	tpack.cost, tpack.loads = 0, 0
}

@(private)
tpack_skip :: proc(path, why: string) {
	fmt.eprintln("texture pack: skipped", path, why)
	tpack.skipped += 1
}

// The k of a PNG whose header gives a size 2^k times w x h, k 0..3, or false.
// Nothing is decoded.
@(private)
tpack_header_k :: proc(data: []u8, w, h: u32) -> (k: u32, ok: bool) {
	SIG :: [8]u8{137, 80, 78, 71, 13, 10, 26, 10}
	if len(data) < 33 || ([^][8]u8)(raw_data(data))[0] != SIG || string(data[12:16]) != "IHDR" {return}
	be :: proc(b: []u8) -> u32 {return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])}
	pw, ph := be(data[16:20]), be(data[20:24])
	for kk in u32(0) ..= 3 {
		if pw == w << kk && ph == h << kk {return kk, true}
	}
	return
}

// Texture e (texs entry at)'s replacement, at its first bind (t its texels
// in local memory): TPACK_NONE, or TPACK_WAIT with its files handed to the
// pack's threads (tpack_job), the game's texels standing until tpack_poll
// uploads it.
@(private)
tpack_load :: proc(e: ^Tdump_Tex, at: int, t: ^Tex) -> u32 {
	n, ok := &tpack.names[{e.image, e.clut}]
	if !ok {return TPACK_NONE}
	if n.psm != e.psm || n.w != e.w || n.h != e.h {
		// The image hash covers psm, w and h: a file renamed by hand.
		tpack_skip(n.full != "" ? n.full : "(patches)", "names a texture of another psm or size")
		return TPACK_NONE
	}
	t0 := tdump_now()
	defer tpack.cost += tdump_now() - t0
	context.allocator = tpack.alloc
	j := new(Tpack_Job)
	j.at, j.w, j.h, j.seq = at, e.w, e.h, tpack.sent
	tpack.sent += 1
	// The paths stay in tpack.names until quit.
	j.srcs = make([]Tpack_Src, (n.full != "" ? 1 : 0) + len(n.patches))
	i := 0
	if n.full != "" {
		j.srcs[0] = {n.full, {0, 0, e.w, e.h}}
		i = 1
	}
	copy(j.srcs[i:], n.patches[:])
	// Patches lie on the game's texels, read now: the threads read no
	// local memory.
	if len(n.patches) != 0 {
		tdump_rgba(t)
		j.game = slice.clone(tdump.rgba[:])
	}
	thread.pool_add_task(&tpack.pool, tpack.alloc, tpack_job, j)
	tpack.waiting += 1
	return TPACK_WAIT
}

// A texture's files to read and decode on one of the pack's threads, and
// what that made: all levels in out, each 2^k times its texels a side, ok
// false for none usable; skips, the files skipped and why. Only the thread
// touches it until it is done.
@(private)
Tpack_Job :: struct {
	at:    int, // its tdump.texs entry
	seq:   int, // its number (tpack.sent)
	w, h:  u32,
	srcs:  []Tpack_Src, // the full file first, then the patches
	game:  []u32, // the game's texels (RGBA, dump alpha) under patches, or nil
	out:   []u32,
	k:     u32,
	ok:    bool,
	skips: [dynamic]string,
}

// On a pack thread: read, check and decode job j's files and build its
// levels. Every file is read and its size checked from its header before
// any is decoded; the full file first.
@(private)
tpack_job :: proc(task: thread.Task) {
	j := (^Tpack_Job)(task.data)
	skip :: proc(j: ^Tpack_Job, path, why: string) {append(&j.skips, fmt.aprint(path, why))}
	Got :: struct {
		src:  Tpack_Src,
		data: []u8,
	}
	got := make([dynamic]Got)
	defer {
		for g in got {delete(g.data)}
		delete(got)
	}
	k: u32
	have_k := false
	for s in j.srcs {
		data, err := os.read_entire_file_from_path(s.path, context.allocator)
		if err != nil {
			skip(j, s.path, "cannot be read")
			continue
		}
		fk, fok := tpack_header_k(data, s.rect[2], s.rect[3])
		if !fok || (have_k && fk != k) {
			skip(j, s.path, fok ? "is not at the scale of its texture's other files" : "is not a PNG 1, 2, 4 or 8 times its texture's size")
			delete(data)
			continue
		}
		k, have_k = fk, true
		append(&got, Got{s, data})
	}
	if len(got) == 0 {return}
	dims, need := tpack_levels(j.w, j.h, k)
	out := make([]u32, need)
	w0, h0 := dims[0].x, dims[0].y
	base := out[:w0 * h0]
	// Level 0: the game's texels, nearest-upscaled, under the files; a full
	// file that decodes covers them all. empty until a file is applied.
	empty := true
	for g in got {
		px, pw, ph, dok := tpack_decode(g.data)
		defer if px != nil {delete(px)}
		r := g.src.rect
		if !dok || pw != r[2] << k || ph != r[3] << k {
			skip(j, g.src.path, "does not decode to an 8-bit RGB or RGBA image of its size")
			continue
		}
		if empty && pw * ph != w0 * h0 {
			for y in 0 ..< h0 {
				for x in 0 ..< w0 {base[y * w0 + x] = j.game[(y >> k) * j.w + (x >> k)]}
			}
		}
		empty = false
		for y in 0 ..< ph {
			copy(base[((r[1] << k) + y) * w0 + (r[0] << k):][:pw], px[y * pw:][:pw])
		}
	}
	if empty {
		delete(out)
		return
	}
	for &c in base {c = c & 0xffffff | tex_pack_alpha_in(c >> 24) << 24}
	// Levels 1 on: each the mean of the 2x2 (or 2x1, 1x2) texels of the
	// level above.
	at: u32
	for l in 1 ..< TPACK_LEVELS {
		sw, sh := dims[l - 1].x, dims[l - 1].y
		dw, dh := dims[l].x, dims[l].y
		src := out[at:][:sw * sh]
		at += sw * sh
		dst := out[at:][:dw * dh]
		fx, fy := sw / dw, sh / dh
		for y in 0 ..< dh {
			for x in 0 ..< dw {
				sum: [4]u32
				for yy in 0 ..< fy {
					for xx in 0 ..< fx {
						c := src[(y * fy + yy) * sw + x * fx + xx]
						sum += {c & 0xff, c >> 8 & 0xff, c >> 16 & 0xff, c >> 24}
					}
				}
				m := fx * fy
				sum = (sum + m / 2) / m
				dst[y * dw + x] = sum[0] | sum[1] << 8 | sum[2] << 16 | sum[3] << 24
			}
		}
	}
	j.out, j.k, j.ok = out, k, true
}

// The size of each level of a w x h texture at 2^k times its texels a
// side, and of all of them, in words.
@(private)
tpack_levels :: proc(w, h, k: u32) -> (dims: [TPACK_LEVELS][2]u32, need: u32) {
	for l in 0 ..< TPACK_LEVELS {
		dims[l] = {max(w >> u32(l), 1) << k, max(h >> u32(l), 1) << k}
		need += dims[l].x * dims[l].y
	}
	return
}

// At each vblank: upload the textures the pack's threads have finished, in
// the order they were handed out, and point their entries at them
// (TPACK_NONE for none usable, TPACK_FULL for no room). The next draw state
// looks its texture up again.
@(private)
tpack_poll :: proc() {
	if tpack.waiting == 0 {return}
	t0 := tdump_now()
	defer tpack.cost += tdump_now() - t0
	context.allocator = tpack.alloc
	for {
		task := thread.pool_pop_done(&tpack.pool) or_break
		append(&tpack.done, (^Tpack_Job)(task.data))
	}
	for {
		next := -1
		for d, i in tpack.done {
			if d.seq == tpack.placed {next = i}
		}
		if next < 0 {break}
		j := tpack.done[next]
		unordered_remove(&tpack.done, next)
		tpack.placed += 1
		tpack.waiting -= 1
		for s in j.skips {
			fmt.eprintln("texture pack: skipped", s)
			tpack.skipped += 1
			delete(s)
		}
		e := &tdump.texs[j.at]
		e.pack, e.shift = TPACK_NONE, 0
		if j.ok {
			if tpack.cap - tpack.top < u32(len(j.out)) {
				if !tpack.full_logged {
					fmt.eprintf("texture pack: no room left (PS_TEXTURE_PACK_MB=%d): %s and textures after it stay as the game has them\n", tpack.mb, j.srcs[0].path)
					tpack.full_logged = true
				}
				tpack.full += 1
				e.pack = TPACK_FULL
			} else {
				e.pack, e.shift = tpack.top, j.k
				tpack.top += u32(len(j.out))
				tpack_upload(e.pack, j.out)
				tpack.loaded += 1
				tpack.loads += 1
			}
		}
		delete(j.skips)
		delete(j.srcs)
		delete(j.game)
		delete(j.out)
		free(j)
		hw.state_ok = false
	}
}

// A PNG's pixels as RGBA words (R in the low byte), or false: only 8-bit
// RGB or RGBA (grayscale and indexed expand to it).
@(private)
tpack_decode :: proc(data: []u8) -> (px: []u32, w, h: u32, ok: bool) {
	img, err := png.load_from_bytes(data, {.alpha_add_if_missing})
	if err != nil {return}
	defer png.destroy(img)
	if img.depth != 8 || img.channels != 4 || img.width <= 0 || img.height <= 0 {return}
	// img.pixels: a [dynamic]u8 on Odin dev-2026-12, a bytes.Buffer before
	when intrinsics.type_is_dynamic_array(type_of(image.Image{}.pixels)) {
		b := img.pixels[:]
	} else {
		b := img.pixels.buf[:]
	}
	if len(b) != img.width * img.height * 4 {return}
	px = make([]u32, img.width * img.height)
	copy(slice.to_bytes(px), b)
	return px, u32(img.width), u32(img.height), true
}

// Copy words into tpack.buf at off, through the slot's upload ring, ahead of
// every command after.
@(private)
tpack_upload :: proc(off: u32, words: []u32) {
	hw_flush_upload()
	hw_close_pass()
	done := 0
	for done < len(words) {
		s := &hw.slots[hw.cur]
		if s.nup == UP_CAP {
			hw_overflow()
			hw_end_render()
			continue
		}
		n := min(len(words) - done, UP_CAP - s.nup)
		copy(([^]u32)(s.up.ptr)[s.nup:][:n], words[done:][:n])
		r := vk.BufferCopy{vk.DeviceSize(s.nup * 4), vk.DeviceSize((int(off) + done) * 4), vk.DeviceSize(n * 4)}
		vk.CmdCopyBuffer(s.cmd, s.up.buf, tpack.buf.buf, 1, &r)
		s.nup += n
		done += n
	}
	hw.barrier_due, hw.op_due = true, false
}
