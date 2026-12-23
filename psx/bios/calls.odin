// The BIOS calls that are neither events, threads, interrupts nor memory card
// files: the console (TTY), the root counters, the GPU helpers, files read
// from the disc, the Kanji font, error numbers and the ROM's strings.
// After psx-spx's kernel chapter and OpenBIOS.
package psx_bios

import "core:fmt"
import "core:strings"

import cpu "../cpu"
import io "../io"
import libc "libc"

// Files on the disc, by path (device and `;N` ignored): set by package psx
// (hooks.odin). disc_list is a directory's files, in disc order.
disc_find: proc(path: string) -> (lba, size: u32, ok: bool)
disc_read: proc(lba: u32, buf: []u8) -> bool
Disc_Entry :: struct {
	name:      string,
	lba, size: u32,
}
disc_list: proc(path: string) -> []Disc_Entry

// ---------------------------------------------------------------- ROM

ROM_SIZE :: 512 * 1024
// The Kanji font, where the retail ROM has it: glyphs from 8140h, then from
// 889Fh at KROM_LEVEL1.
@(private)
ROM_KROM :: 0x66000
@(private)
KROM_LEVEL1 :: 0x3d68
@(private = "file", rodata)
krom := #load("font/krom.raw")

@(private)
rom_init :: proc() {
	if cpu.rom == nil {cpu.rom = make([]u8, ROM_SIZE)}
	copy(cpu.rom[ROM_KROM:], krom)
	put_u32(cpu.rom, 0x100, 0x19951204)
	put_u32(cpu.rom, 0x104, 3)
	copy(cpu.rom[0x108:], "ps-recomp host-side kernel\x00")
	copy(cpu.rom[0x7ff32:], "System ROM Version 4.5 05/25/00 A\x00")
}

// The first code and glyph number of each run of the font, as the retail
// kernel's Krom2Offset has them.
@(private = "file", rodata)
krom_runs := [][2]u16 {
	{0x8140, 0x0000}, {0x8180, 0x003f}, {0x81b8, 0x006c}, {0x81c8, 0x0074}, {0x81da, 0x007b}, {0x81f0, 0x008a},
	{0x81fc, 0x0092}, {0x824f, 0x0093}, {0x8260, 0x009d}, {0x8281, 0x00b7}, {0x829f, 0x00d1}, {0x8340, 0x0124},
	{0x8380, 0x0163}, {0x839f, 0x017a}, {0x83bf, 0x0192}, {0x8440, 0x01aa}, {0x8470, 0x01cb}, {0x8480, 0x01da},
	{0x849f, 0x01ec}, {0x889f, 0x0000}, {0x8940, 0x005e}, {0x899f, 0x00bc}, {0x8a40, 0x011a}, {0x8a9f, 0x0178},
	{0x8b40, 0x01d6}, {0x8b9f, 0x0234}, {0x8c40, 0x0292}, {0x8c9f, 0x02f0}, {0x8d40, 0x034e}, {0x8d9f, 0x03ac},
	{0x8e40, 0x040a}, {0x8e9f, 0x0468}, {0x8f40, 0x04c6}, {0x8f9f, 0x0524}, {0x9040, 0x0582}, {0x909f, 0x05e0},
	{0x9140, 0x063e}, {0x919f, 0x069c}, {0x9240, 0x06fa}, {0x929f, 0x0758}, {0x9340, 0x07b6}, {0x939f, 0x0814},
	{0x9440, 0x0872}, {0x949f, 0x08d0}, {0x9540, 0x092e}, {0x959f, 0x098c}, {0x9640, 0x09ea}, {0x969f, 0x0a48},
	{0x9740, 0x0aa6}, {0x979f, 0x0b04}, {0x9840, 0x0b62},
}

// B(53h) Krom2Offset(sjis): the glyph's number in its half of the font.
@(private)
krom_offset :: proc(code: u32) -> u32 {
	c := u16(code)
	if c < 0x8140 || c > 0x9872 {return 0}
	k := 0
	for k + 1 < len(krom_runs) && krom_runs[k + 1][0] <= c {k += 1}
	// The second byte skips 7Fh, which the runs from 889Fh span.
	skip: u16 = 1 if c >= 0x889f && c & 0xff > 0x7f && krom_runs[k][0] & 0xff == 0x40 else 0
	return u32(c - krom_runs[k][0] + krom_runs[k][1] - skip)
}

// B(51h) Krom2RawAdd(sjis): the glyph's address in the ROM, -1 for a code the
// font does not have.
@(private)
krom_address :: proc(code: u32) -> u32 {
	c := code & 0xffff
	base: u32 = 0xbfc00000 + ROM_KROM
	switch {
	case c >= 0x8140 && c <= 0x84be:
	case c >= 0x889f && c <= 0x9872: base += KROM_LEVEL1
	case: return 0xffffffff
	}
	return base + krom_offset(c) * 30
}

// ---------------------------------------------------------------- console

@(private = "file")
tty_line: [dynamic]u8

// One byte to the console, which shows whole lines.
@(private)
tty_put :: proc(c: u8) {
	switch c {
	case '\n':
		tty_flush()
	case '\r':
	case:
		append(&tty_line, c)
		if len(tty_line) >= 1024 {tty_flush()}
	}
}

@(private)
tty_flush :: proc() {
	fmt.eprintln("[tty]", string(tty_line[:]))
	clear(&tty_line)
}

@(private)
tty_write :: proc(s: string) {
	for i in 0 ..< len(s) {tty_put(s[i])}
}

// printf's text for the format at f, first the index of its first vararg.
@(private)
bios_format :: proc(f: string, first: u32) -> string {
	b := strings.builder_make(context.temp_allocator)
	n := first
	next :: proc(n: ^u32) -> u32 {
		n^ += 1
		return arg(n^ - 1)
	}
	for i := 0; i < len(f); {
		ch := f[i]
		i += 1
		if ch != '%' {
			strings.write_byte(&b, ch)
			continue
		}
		left, zero, alt: bool
		sign: u8
		flags: for ; i < len(f); i += 1 {
			switch f[i] {
			case '-': left = true
			case '0': zero = true
			case '#': alt = true
			case '+': sign = '+'
			case ' ': sign = max(sign, ' ')
			case: break flags
			}
		}
		number :: proc(f: string, i: ^int, n: ^u32) -> int {
			if i^ < len(f) && f[i^] == '*' {
				i^ += 1
				return int(i32(next(n)))
			}
			v := 0
			for ; i^ < len(f) && f[i^] >= '0' && f[i^] <= '9'; i^ += 1 {v = min(v * 10 + int(f[i^] - '0'), 4096)}
			return v
		}
		width := number(f, &i, &n)
		if width < 0 {left, width = true, -width}
		prec := -1
		if i < len(f) && f[i] == '.' {
			i += 1
			prec = number(f, &i, &n)
		}
		half := false
		for ; i < len(f) && (f[i] == 'h' || f[i] == 'l' || f[i] == 'L'); i += 1 {half |= f[i] == 'h'}
		if i >= len(f) {break}
		conv := f[i]
		i += 1
		buf: [40]u8
		text, prefix: string
		switch conv {
		case 'd', 'i', 'u', 'x', 'X', 'o', 'p':
			v := next(&n)
			if half {v = u32(i32(i16(v))) if conv == 'd' || conv == 'i' else v & 0xffff}
			if (conv == 'd' || conv == 'i') {
				switch {
				case i32(v) < 0: prefix, v = "-", -v
				case sign == '+': prefix = "+"
				case sign == ' ': prefix = " "
				}
			}
			base: u32 = 10
			switch conv {
			case 'x', 'X', 'p': base = 16
			case 'o': base = 8
			}
			digits := conv == 'X' ? "0123456789ABCDEF" : "0123456789abcdef"
			at := len(buf)
			for q := v; q != 0 || at == len(buf); q /= base {
				at -= 1
				buf[at] = digits[q % base]
			}
			for at > 0 && len(buf) - at < prec {
				at -= 1
				buf[at] = '0'
			}
			text = string(buf[at:])
			if alt && base == 16 && v != 0 {prefix = conv == 'X' ? "0X" : "0x"}
			if prec >= 0 {zero = false}
		case 'c':
			buf[0] = u8(next(&n))
			text = string(buf[:1])
			zero = false
		case 's':
			a := next(&n)
			text = a == 0 ? "<NULL>" : cpu.mem_cstring(a, 1024)
			if prec >= 0 && len(text) > prec {text = text[:prec]}
			zero = false
		case 'n':
			cpu.w32(next(&n), u32(strings.builder_len(b)))
			continue
		case:
			strings.write_byte(&b, conv)
			continue
		}
		fill := width - len(prefix) - len(text)
		if !left && !zero {for _ in 0 ..< fill {strings.write_byte(&b, ' ')}}
		strings.write_string(&b, prefix)
		if !left && zero {for _ in 0 ..< fill {strings.write_byte(&b, '0')}}
		strings.write_string(&b, text)
		if left {for _ in 0 ..< fill {strings.write_byte(&b, ' ')}}
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------- counters

// B(02h) init_timer(t, target, flags).
@(private)
timer_init :: proc(t_, target, flags: u32) -> u32 {
	t := t_ & 0xffff
	if t > 2 {return 0}
	at := 0x1f801100 + t * 0x10
	cpu.io_write(at + 4, 0, 2)
	cpu.io_write(at + 8, target & 0xffff, 2)
	mode: u32 = 0x49 if flags & 0x10 != 0 else 0x48
	if flags & 1 == 0 {mode |= 0x100}
	if flags & 0x1000 != 0 {mode |= 0x10}
	cpu.io_write(at + 4, mode, 2)
	return 1
}

// B(03h) get_timer(t) and B(06h) restart_timer(t).
@(private)
timer_get :: proc(t_: u32) -> u32 {
	t := t_ & 0xffff
	return cpu.io_read(0x1f801100 + t * 0x10, 2) & 0xffff if t <= 2 else 0
}

@(private)
timer_restart :: proc(t_: u32) -> u32 {
	t := t_ & 0xffff
	if t > 2 {return 0}
	cpu.io_write(0x1f801100 + t * 0x10, 0, 2)
	return 1
}

// B(04h) enable_timer_irq(t) and B(05h) disable_timer_irq(t); 3 is vblank.
@(private)
timer_irq :: proc(t_: u32, on: bool) -> u32 {
	t := t_ & 0xffff
	bit: u32 = 1 if t == 3 else 1 << ((t + 4) & 31)
	mask := io.irq_regs.mask
	cpu.io_write(0x1f801074, mask | bit if on else mask &~ bit, 4)
	return 0 if on && t == 3 else 1
}

// ---------------------------------------------------------------- GPU

@(private = "file")
GP0 :: 0x1f801810
@(private = "file")
GP1 :: 0x1f801814

// A(46h) GPU_dw and A(47h) gpu_send_dma (x, y, w, h, src): an image to VRAM.
@(private)
gpu_image :: proc(x, y, w, h, src: u32) {
	gp0_write(0xa0000000)
	gp0_write(y << 16 | x & 0xffff)
	gp0_write(h << 16 | w & 0xffff)
	for i in 0 ..< w * h / 2 {
		gp0_write(cpu.r32(src + 4 * i))
	}
}

// A(4Bh) gpu_send_linked_list(list).
@(private)
gpu_list :: proc(list: u32) {
	cpu.io_write(GP1, 0x04000002, 4)
	cpu.io_write(0x1f8010f0, cpu.io_read(0x1f8010f0, 4) | 0x800, 4)
	cpu.io_write(0x1f8010a0, list, 4)
	cpu.io_write(0x1f8010a4, 0, 4)
	cpu.io_write(0x1f8010a8, 0x01000401, 4)
}

// A(4Ch) gpu_abort_dma.
@(private)
gpu_abort :: proc() {
	cpu.io_write(0x1f8010a8, 0x401, 4)
	for v in ([]u32{0x04000000, 0x02000000, 0x01000000}) {cpu.io_write(GP1, v, 4)}
}

// A(4Eh) gpu_sync: every transfer here is over when its write returns, so
// only the DMA direction is left to put back.
@(private)
gpu_sync :: proc() -> u32 {
	if cpu.io_read(GP1, 4) & 0x60000000 != 0 {cpu.io_write(GP1, 0x04000000, 4)}
	return 0
}

// ---------------------------------------------------------------- disc files

// Errors, as B(54h) and B(55h) give them.
@(private)
E_NOENT :: 2
@(private)
E_BADF :: 9
@(private)
E_NODEV :: 19
@(private)
E_INVAL :: 22

// Whether a path's device is one the kernel has. A path without one is the
// current directory's.
@(private)
known_device :: proc(path: string) -> bool {
	p := strings.trim_left(path, " ")
	i := strings.index_byte(p, ':')
	if i < 0 {return true}
	name := strings.trim_right(p[:i], "0123456789abcdefABCDEF")
	switch name {
	case "cdrom", "CDROM", "bu", "tty":
		return true
	}
	return strings.has_prefix(p, "bu") || strings.has_prefix(p, "cdrom")
}

// Whether fd is an open memory card file.
@(private)
card_owns :: proc(fd: u32) -> bool {
	i := int(fd) - FD_BASE
	return i >= 0 && i < MAX_FDS && card.files[i].used
}

// Descriptors of files on the disc follow the memory cards'.
@(private)
CD_FD_BASE :: FD_BASE + MAX_FDS
@(private)
CD_FDS :: 6

@(private)
Cd_File :: struct {
	used:           bool,
	lba, size, pos: u32,
}

// A path kept as bytes, so that bios holds no pointer.
@(private)
Cd_Path :: struct {
	b: [128]u8,
	n: int,
}

@(private = "file")
path_set :: proc(p: ^Cd_Path, s: string) {
	p^ = {}
	p.n = copy(p.b[:], s)
}

@(private = "file")
path_of :: proc(p: ^Cd_Path) -> string {return string(p.b[:p.n])}

// A path that names the disc: "cdrom:" or "cdrom0:".
@(private)
cd_path :: proc(path: string) -> (rest: string, ok: bool) {
	p := strings.trim_left(path, " ")
	if len(p) < 6 || !strings.equal_fold(p[:5], "cdrom") {return "", false}
	i := strings.index_byte(p, ':')
	return p[i + 1:], i >= 0
}

@(private = "file")
cd_full :: proc(rest: string) -> string {
	if bios.cd.dir.n == 0 || strings.has_prefix(rest, "\\") || strings.has_prefix(rest, "/") {return rest}
	return strings.concatenate({path_of(&bios.cd.dir), "\\", rest}, context.temp_allocator)
}

@(private)
cd_open :: proc(rest: string) -> u32 {
	lba, size, ok := disc_find(cd_full(rest))
	if !ok {
		bios.last_error = E_NOENT
		return 0xffffffff
	}
	for &f, i in bios.cd.files {
		if !f.used {
			f = {true, lba, size, 0}
			return u32(CD_FD_BASE + i)
		}
	}
	return 0xffffffff
}

@(private = "file")
cd_file :: proc(fd: u32) -> ^Cd_File {
	i := int(fd) - CD_FD_BASE
	if i < 0 || i >= CD_FDS || !bios.cd.files[i].used {return nil}
	return &bios.cd.files[i]
}

// Whether fd is a file on the disc.
@(private)
cd_owns :: proc(fd: u32) -> bool {return cd_file(fd) != nil}

@(private)
cd_close :: proc(fd: u32) -> u32 {
	cd_file(fd)^ = {}
	return fd
}

@(private)
cd_seek :: proc(fd, offset, whence: u32) -> u32 {
	f := cd_file(fd)
	switch whence {
	case 0: f.pos = offset
	case 1: f.pos += offset
	case 2:
	case:
		bios.last_error = E_INVAL
		return 0xffffffff
	}
	return f.pos
}

// read: whole sectors from a sector's start, cut at the file's end.
@(private)
cd_read :: proc(fd, buf, length: u32) -> u32 {
	f := cd_file(fd)
	if length & 0x7ff != 0 || f.pos & 0x7ff != 0 || i32(length) < 0 || f.pos >= f.size || length > cpu.RAM_SIZE {
		bios.last_error = E_INVAL
		return 0xffffffff
	}
	n := min(length, f.size - f.pos)
	sector: [2048]u8
	for done: u32 = 0; done < n; done += 2048 {
		if !disc_read(f.lba + (f.pos + done) / 2048, sector[:]) {
			bios.last_error = 16 // EBUSY
			return 0xffffffff
		}
		// The drive fills whole sectors, past the file's end too.
		copy(ram_span(buf + done, 2048), sector[:])
	}
	f.pos += n
	return n
}

// B(40h) chdir(path).
@(private)
cd_chdir :: proc(path: string) -> u32 {
	rest := cd_path(path) or_else path
	path_set(&bios.cd.dir, strings.trim_right(rest, "\\"))
	return 1
}

// firstfile and nextfile over a directory of the disc.
@(private)
cd_nextfile :: proc(dst: u32, first: bool, rest: string = "") -> u32 {
	if first {
		path_set(&bios.cd.search, rest)
		bios.cd.next = 0
	}
	dir, pattern := path_of(&bios.cd.dir), path_of(&bios.cd.search)
	if i := strings.last_index_any(pattern, "\\/"); i >= 0 {
		dir, pattern = pattern[:i], pattern[i + 1:]
	}
	want := card_pattern(strings.to_upper(pattern, context.temp_allocator))
	defer delete(want)
	entries := disc_list(dir)
	for bios.cd.next < len(entries) {
		e := entries[bios.cd.next]
		bios.cd.next += 1
		if !wildcard_match(want, e.name) {continue}
		libc.memset(dst, 0, 40)
		n := min(len(e.name), 19)
		copy(cpu.mem_slice(dst, u32(n)), e.name[:n])
		cpu.w32(dst + 0x18, e.size)
		cpu.w32(dst + 0x20, e.lba)
		return dst
	}
	bios.last_error = E_NOENT
	return 0
}

// A(A5h) CdReadSector(count, lba, buf).
@(private)
cd_sectors :: proc(count, lba, buf: u32) -> u32 {
	sector: [2048]u8
	for i in 0 ..< min(count, cpu.RAM_SIZE / 2048) {
		if !disc_read(lba + i, sector[:]) {return i}
		copy(ram_span(buf + i * 2048, 2048), sector[:])
	}
	return count
}

// A(B4h) GetSystemInfo(index): the kernel's date, its flags or its name.
@(private)
system_info :: proc(index: u32) -> u32 {
	switch index {
	case 0, 1: return get_u32(cpu.rom, int(0x100 + 4 * index))
	case 2: return 0xbfc00108
	}
	return 0
}
