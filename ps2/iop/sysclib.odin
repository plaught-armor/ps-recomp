// stdio and sysclib: the C library IOP modules import from the kernel.
// Numbers as the PS2SDK's export tables order them.
package ps2_iop

import "core:fmt"
import "core:strings"
import "ps:core"
import cpu "../cpu"
import r3000 "ps:psx/cpu"

// `n` bytes of IOP RAM from `a`, fewer where RAM ends, only read.
@(private)
ram :: proc(a, n: u32) -> []u8 {
	w := a & (IOP_RAM_SIZE - 1)
	return iop_ram[w:][:min(n, IOP_RAM_SIZE - w)]
}

// ram's bytes, to be written: as iop_mem, their pages are touched first.
@(private)
ram_w :: proc(a, n: u32) -> []u8 {
	b := ram(a, n)
	r3000.ram_touch(a & (IOP_RAM_SIZE - 1), u32(len(b)))
	return b
}

// The NUL-terminated string at `a`, cut where RAM ends.
@(private)
cstr :: proc(a: u32) -> string {
	return strings.truncate_to_byte(string(ram(a, IOP_RAM_SIZE)), 0)
}

// Gets what modules print, for a test (tests/ps2autotests); nil none.
stdio_hook: proc(s: string)

// Function fno of stdio, reading a0..a3; v0, or false when the HLE lacks it.
// What a module prints shows under PS_DEBUG, and goes to stdio_hook.
stdio_fn :: proc(fno: u32) -> (v0: u32, ok: bool) {
	switch fno {
	case 4: // printf(format, ...)
		s, n := iop_format(cstr(r3000.state.r[4]))
		if cpu.debug >= 1 {fmt.eprint("iop printf: ", s, sep = "")}
		if stdio_hook != nil {stdio_hook(s)}
		return n, true
	case 6, 11: // putchar(c), fdputc(c, fd): the character
		c := r3000.state.r[4] & 0xff
		b := [1]u8{u8(c)}
		if cpu.debug >= 1 {fmt.eprint(string(b[:]))}
		if stdio_hook != nil {stdio_hook(string(b[:]))}
		return c, true
	case 9: // fdprintf(fd, format, ...)
		s, n := iop_format(cstr(r3000.state.r[5]), 2)
		if cpu.debug >= 1 {fmt.eprint("iop printf: ", s, sep = "")}
		if stdio_hook != nil {stdio_hook(s)}
		return n, true
	case 12: // fdputs(s, fd)
		s := cstr(r3000.state.r[4])
		if cpu.debug >= 1 {fmt.eprint(s)}
		if stdio_hook != nil {stdio_hook(s)}
		return 0, true
	case 7: // puts(s)
		s := cstr(r3000.state.r[4])
		if cpu.debug >= 1 {fmt.eprintln("iop puts:", s)}
		if stdio_hook != nil {
			stdio_hook(s)
			stdio_hook("\n")
		}
		return 0, true
	}
	return 0, false
}

// printf's output for `format`, its arguments from register a<first> on:
// up to a3, then the caller's stack past the argument registers' home. As
// the formatter of sysclib 1.4, which discs carry in their IOPRP:
// conversions d i u o x X p c s n, D O U as ld lo lu, flags # 0 - + and
// space, a width and a precision, each a number or * (an argument), and the
// size letters h l L, which it ignores. Precision zeros count the sign and
// 0x prefix as digits; 0 pads %s and %c too; %p has no prefix, # or not. Any
// other character after the flags is printed as itself, %% so too.
// Widths and precisions are 32-bit as the kernel's: a run of digits wraps,
// a negative precision is none, a negative width from digits pads nothing.
// Output past IOP_RAM_SIZE characters, more than any buffer in IOP RAM
// holds, is counted and not kept: `n` is the count the kernel returns, its
// 32 bits wrapping as its counter does. `out` holds until the next call.
// With a `list` (vsprintf's va_list), the arguments are the words from that
// address on instead.
iop_format :: proc(format: string, first := 1, list: Maybe(u32) = nil) -> (out: string, n: u32) {
	o := Fmt_Out{b = strings.builder_from_bytes(fmt_buf[:])}
	arg := first
	if list != nil {arg = 0}
	next :: proc(arg: ^int, list: Maybe(u32)) -> u32 {
		r := &r3000.state.r
		i := arg^
		arg^ += 1
		if l, ok := list.?; ok {return r32(l + 4 * u32(i))}
		return r[4 + i] if i < 4 else r32(r[29] + 4 * u32(i))
	}
	for i := 0; i < len(format); i += 1 {
		if format[i] != '%' {
			fmt_put(&o, format[i])
			continue
		}
		left, zero, alt: bool
		sign: u8
		width, prec: i32 = 0, -1
		i += 1
		flags: for ; i < len(format); i += 1 {
			switch format[i] {
			case '-': left = true
			case '0': zero = true
			case '+': sign = '+'
			case ' ': if sign == 0 {sign = ' '}
			case '#': alt = true
			case 'h', 'l', 'L':
			case '*':
				width = i32(next(&arg, list))
				if width < 0 {width, left = -width, true}
			case '1' ..= '9':
				width = 0
				for ; i < len(format) && format[i] >= '0' && format[i] <= '9'; i += 1 {width = width * 10 + i32(format[i] - '0')}
				i -= 1
			case '.':
				i += 1
				if i < len(format) && format[i] == '*' {
					prec = max(i32(next(&arg, list)), -1)
					continue
				}
				prec = 0
				for ; i < len(format) && format[i] >= '0' && format[i] <= '9'; i += 1 {prec = prec * 10 + i32(format[i] - '0')}
				prec = max(prec, -1)
				i -= 1
			case: break flags
			}
		}
		if i >= len(format) {break}
		body: string
		prefix := ""
		dprec := -1 // a number's precision
		switch c := format[i]; c {
		case 'd', 'i', 'D', 'u', 'U', 'o', 'O', 'x', 'X', 'p':
			v := next(&arg, list)
			base: u32 = 16
			switch c {
			case 'd', 'i', 'D':
				base = 10
				if i32(v) < 0 {v, sign = -v, '-'}
			case 'u', 'U': base, sign = 10, 0
			case 'o', 'O': base, sign = 8, 0
			case: sign = 0
			}
			if prec >= 0 {dprec, zero = int(prec), false}
			digits := "0123456789ABCDEF" if c == 'X' else "0123456789abcdef"
			buf: [12]u8
			n := len(buf)
			for x := v; x != 0 || (n == len(buf) && dprec != 0); x /= base {
				n -= 1
				buf[n] = digits[x % base]
			}
			if alt && base == 8 && n < len(buf) && buf[n] != '0' {
				n -= 1
				buf[n] = '0'
			}
			if alt && (c == 'x' || c == 'X') && v != 0 {prefix = "0x" if c == 'x' else "0X"}
			body = strings.clone(string(buf[n:]), context.temp_allocator)
		case 'c':
			sign = 0
			body = strings.clone(string([]u8{u8(next(&arg, list))}), context.temp_allocator)
		case 's':
			sign = 0
			p := next(&arg, list)
			body = "(null)" if p == 0 else cstr(p)
			if prec >= 0 && int(prec) < len(body) {body = body[:prec]}
		case 'n':
			w := o.n
			copy(ram_w(next(&arg, list), 4), ([^]u8)(&w)[:4])
			continue
		case:
			fmt_put(&o, c)
			continue
		}
		size := len(body) + len(prefix) + (sign != 0 ? 1 : 0)
		real := max(size, dprec)
		if !left && !zero {fmt_put(&o, ' ', int(width) - real)}
		if sign != 0 {fmt_put(&o, sign)}
		fmt_str(&o, prefix)
		if !left && zero {fmt_put(&o, '0', int(width) - real)}
		fmt_put(&o, '0', dprec - size)
		fmt_str(&o, body)
		if left {fmt_put(&o, ' ', int(width) - real)}
	}
	return strings.to_string(o.b), o.n
}

// iop_format's output: what it keeps, in fmt_buf, and the count of all it
// wrote.
@(private = "file")
Fmt_Out :: struct {
	b: strings.Builder,
	n: u32,
}

@(private = "file")
fmt_buf: [IOP_RAM_SIZE]u8

// `k` of char `c` to `o` (none for k <= 0), kept while fmt_buf has room.
@(private = "file")
fmt_put :: proc(o: ^Fmt_Out, c: u8, k := 1) {
	if k <= 0 {return}
	o.n += u32(k)
	keep := min(k, IOP_RAM_SIZE - len(o.b.buf))
	for _ in 0 ..< keep {strings.write_byte(&o.b, c)}
}

@(private = "file")
fmt_str :: proc(o: ^Fmt_Out, s: string) {
	o.n += u32(len(s))
	strings.write_string(&o.b, s[:min(len(s), IOP_RAM_SIZE - len(o.b.buf))])
}

// Function fno of sysclib, as stdio_fn.
sysclib_fn :: proc(fno: u32) -> (v0: u32, ok: bool) {
	r := &r3000.state.r
	a0, a1, a2 := r[4], r[5], r[6]
	switch fno {
	case 4: // setjmp(jmp_buf {ra, sp, fp, s0..s7, gp}): 0
		w32(a0, r[31])
		w32(a0 + 4, r[29])
		w32(a0 + 8, r[30])
		for i in u32(0) ..< 8 {w32(a0 + 12 + i * 4, r[16 + i])}
		w32(a0 + 44, r[28])
		return 0, true
	case 5: // longjmp(jmp_buf, v): setjmp's caller goes on at its return with v (1 for 0)
		// The thread goes on there on a new host stack (th_longjmp); not
		// served where that is refused.
		v := a1 == 0 ? 1 : a1
		ra, sp := r32(a0), r32(a0 + 4)
		saved := r^
		r[31], r[29], r[30] = ra, sp, r32(a0 + 8)
		for i in u32(0) ..< 8 {r[16 + i] = r32(a0 + 12 + i * 4)}
		r[28] = r32(a0 + 44)
		r[2] = v
		if !th_longjmp(ra, sp) {
			r3000.no_returns += 1
			r^ = saved
			return 0, false
		}
		return v, true
	case 8: // look_ctype_table(c): its class bits
		// Past -1..158 the kernel reads its own code and data: a row, and 0.
		c := i32(a0)
		if c < -1 || c > 158 {core.compat_unknown(.Iop_Call, core.compat_name("sysclib"), fno, pc = r[31])}
		return u32(ctype(c)), true
	case 10: // memchr(p, c, n): the first (char)c in n bytes, 0 for none or a null p
		if a0 == 0 {return 0, true}
		for b, i in ram(a0, u32(max(i32(a2), 0))) {
			if b == u8(a1) {return a0 + u32(i), true}
		}
		return 0, true
	case 11, 15: // memcmp(a, b, n), bcmp: -1, 0 or 1 by the first unequal byte; n <= 0 compares none
		n := u32(max(i32(a2), 0))
		x, y := ram(a0, n), ram(a1, n)
		for i in 0 ..< min(len(x), len(y)) {
			if x[i] != y[i] {return x[i] < y[i] ? ke(-1) : 1, true}
		}
		return 0, true
	case 12: // memcpy(dst, src, n): dst; a null dst copies none and gives 0, n <= 0 copies none
		// The kernel's word path, taken when dst, src and n are all
		// multiples of 4, counts n/4 unsigned, so a negative n there runs
		// over RAM; its byte path copies none. Here neither copies.
		if a0 == 0 {return 0, true}
		src := ram(a1, u32(max(i32(a2), 0)))
		copy(ram_w(a0, u32(len(src))), src)
		return a0, true
	case 13, 16: // memmove(dst, src, n), bcopy(src, dst, n): an overlapping copy as if through a buffer; n <= 0 copies none. A null dst copies none and gives 0
		if fno == 16 {a0, a1 = a1, a0}
		if a0 == 0 {return 0, true}
		src := ram(a1, u32(max(i32(a2), 0)))
		copy(ram_w(a0, u32(len(src))), src)
		return a0, true
	case 14: // memset(dst, c, n): dst; a null dst or n <= 0 sets none
		// As memcpy, the kernel's word path (c 0, dst and n multiples of 4)
		// would run over RAM for a negative n; here it sets none.
		for &b in ram_w(a0, a0 == 0 ? 0 : u32(max(i32(a2), 0))) {b = u8(a1)}
		return a0, true
	case 17: // bzero(p, n)
		for &b in ram_w(a0, u32(max(i32(a1), 0))) {b = 0}
		return 0, true
	case 19, 42: // sprintf(buf, format, ...), vsprintf(buf, format, va_list): the characters written, not counting the NUL
		if a1 == 0 {return 0, true}
		out, count := iop_format(cstr(a1), 2, a2 if fno == 42 else nil)
		dst := ram_w(a0, u32(len(out)) + 1)
		n := copy(dst, out)
		if n < len(dst) {dst[n] = 0}
		return count, true
	case 6: // toupper(c)
		c := i32(a0)
		return u32(c - 0x20 if c >= 'a' && c <= 'z' else c), true
	case 7: // tolower(c)
		c := i32(a0)
		return u32(c + 0x20 if c >= 'A' && c <= 'Z' else c), true
	case 20: // strcat(dst, src): dst; 0 when either is null or both end at one address
		if a0 == 0 || a1 == 0 {return 0, true}
		end, src := a0 + u32(len(cstr(a0))), cstr(a1)
		if end == a1 + u32(len(src)) {return 0, true}
		str_put(end, src)
		return a0, true
	case 28: // strncat(dst, src, n): dst; at most n characters of src, then a NUL; 0 when either is null
		if a0 == 0 || a1 == 0 {return 0, true}
		src := cstr(a1)
		str_put(a0 + u32(len(cstr(a0))), src[:min(len(src), int(max(i32(a2), 0)))])
		return a0, true
	case 21, 25: // strchr(s, c), index: the first (char)c in s, its NUL for 0; 0 for null s or none
		if a0 == 0 {return 0, true}
		str, c := cstr(a0), u8(a1)
		if c == 0 {return a0 + u32(len(str)), true}
		i := strings.index_byte(str, c)
		return i < 0 ? 0 : a0 + u32(i), true
	case 24, 33: // strcspn(s, set), strspn: how many characters s begins with that are none of set's, or all are
		return str_span(a0, a1, fno == 33), true
	case 31: // strpbrk(s, set): the first character of s that is one of set's, 0 for none
		if a0 == 0 {return 0, true}
		p := a0 + str_span(a0, a1, false)
		return p if ram(p, 1)[0] != 0 else 0, true
	case 35: // strtok(s, set): see iop_strtok; its place is the kernel's own
		return iop_strtok(a0, a1, &iop_sched.strtok), true
	case 43: // strtok_r(s, set, char **place)
		place := r32(a2)
		v := iop_strtok(a0, a1, &place)
		w32(a2, place)
		return v, true
	case 22: // strcmp(a, b)
		return str_cmp(a0, a1, max(int)), true
	case 23: // strcpy(dst, src): dst, 0 when either is null
		if a0 == 0 || a1 == 0 {return 0, true}
		str_put(a0, cstr(a1))
		return a0, true
	case 27: // strlen(s): 0 for null
		return a0 == 0 ? 0 : u32(len(cstr(a0))), true
	case 29: // strncmp(a, b, n)
		return str_cmp(a0, a1, int(i32(a2))), true
	case 30: // strncpy(dst, src, n): dst, 0 when either is null; NUL-pads to n
		if a0 == 0 || a1 == 0 {return 0, true}
		src := cstr(a1)
		dst := ram_w(a0, u32(max(i32(a2), 0)))
		k := copy(dst, src)
		for &b in dst[k:] {b = 0}
		return a0, true
	case 26, 32: // rindex(s, c), strrchr: the last (char)c in s, its NUL for 0; 0 for null s or none
		if a0 == 0 {return 0, true}
		str, c := cstr(a0), u8(a1)
		if c == 0 {return a0 + u32(len(str)), true}
		i := strings.last_index_byte(str, c)
		return i < 0 ? 0 : a0 + u32(i), true
	case 34: // strstr(hay, needle)
		return iop_strstr(a0, a1), true
	case 37: // atob(s, int *v): v gets s's number in base 10; where it ends
		v, end := iop_strtol(a0, 10)
		w32(a1, v)
		return end, true
	case 36, 38: // strtol(s, char **end, base), strtoul: see iop_strtol; a null s gives 0 and leaves *end
		if a0 == 0 {return 0, true}
		v, end := iop_strtol(a0, a2)
		if a1 != 0 {w32(a1, end)}
		return v, true
	case 40: // wmemcopy(dst, src, n): dst; n/4 words copied forward, n's low 2 bits dropped
		// The kernel copies the first (n/4)%4 words one at a time, then four
		// at a time, reading all four before writing any: an overlapping copy
		// follows that order. An unaligned dst or src faults there; here it is
		// copied as given with a row.
		if (a0 | a1) & 3 != 0 {core.compat_unknown(.Iop_Call, core.compat_name("sysclib"), fno, pc = r[31])}
		dst := ram_w(a0, a2 & ~u32(3))
		src := ram(a1, a2 & ~u32(3))
		words := min(len(dst), len(src)) / 4
		i := 0
		for ; i < words % 4; i += 1 {copy(dst[i * 4:][:4], src[i * 4:][:4])}
		for ; i < words; i += 4 {
			g: [16]u8
			copy(g[:], src[i * 4:][:16])
			copy(dst[i * 4:][:16], g[:])
		}
		return a0, true
	case 41: // wmemset(dst, word, n): dst; n/4 words of `word`, n's low 2 bits dropped
		// The kernel stores words: an unaligned dst faults there, here it is
		// written as given with a row.
		if a0 & 3 != 0 {core.compat_unknown(.Iop_Call, core.compat_name("sysclib"), fno, pc = r[31])}
		dst := ram_w(a0, a2)
		for i := 0; i + 4 <= len(dst); i += 4 {
			dst[i], dst[i + 1], dst[i + 2], dst[i + 3] = u8(a1), u8(a1 >> 8), u8(a1 >> 16), u8(a1 >> 24)
		}
		return a0, true
	}
	return 0, false
}

// How many characters the string at `s` begins with that are all in the
// string at `set`, or all out of it; a null set has none, and a null s none.
@(private = "file")
str_span :: proc(s, set: u32, all: bool) -> u32 {
	if s == 0 {return 0}
	str := cstr(s)
	chars := cstr(set) if set != 0 else ""
	for i in 0 ..< len(str) {
		if (strings.index_byte(chars, str[i]) >= 0) != all {return u32(i)}
	}
	return u32(len(str))
}

// strtok: the next piece of the string at `s`, or of the one `place` is in
// when s is null, between characters of `set`, its end written over with a
// NUL; 0 when none is left. A null set splits nothing: the whole string is
// the one piece.
@(private = "file")
iop_strtok :: proc(s, set: u32, place: ^u32) -> u32 {
	p := s if s != 0 else place^
	place^ = 0
	if p == 0 {return 0}
	p += str_span(p, set, true)
	n := str_span(p, set, false)
	if n == 0 {return 0}
	end := ram_w(p + n, 1)
	if len(end) == 1 && end[0] != 0 {
		end[0] = 0
		place^ = p + n + 1
	}
	return p
}

// strstr as the kernel's sysclib runs it, which is not C's: one pass over
// `hay` that never backs up. A mismatch restarts the needle at the next
// character, and that character is not tried against the needle's first, so
// "aab" does not find "ab". An empty needle matches nothing (0), and null is
// not checked: it reads from address 0. The match's address, or 0.
iop_strstr :: proc(hay, needle: u32) -> u32 {
	h, n := cstr(hay), cstr(needle)
	if len(n) == 0 {return 0}
	k := 0 // needle characters matched so far
	for i in 0 ..< len(h) {
		if h[i] != n[k] {
			k = 0
			continue
		}
		k += 1
		if k == len(n) {return hay + u32(i + 1 - k)}
	}
	return 0
}

// strtol as the kernel's sysclib runs it, which is not C's. White space is
// skipped, then each '-' flips the sign; '+' is no sign, so it ends the
// number at once. A base outside 2..36, 0 among them, is 10: there is no
// octal guess. Then, whatever the base: a leading '0' is taken, and an x or
// X after it makes the base 16, a b or B makes it 2, the letter taken too;
// a first character o or O (with no '0' before it) makes the base 8 and is
// taken. Digits build the value in 32 bits, wrapping, with no clamp. `end`
// is the first character not taken, even when no digit was: white space,
// signs and a prefix stay taken.
iop_strtol :: proc(a, base: u32) -> (v: u32, end: u32) {
	ch :: proc(p: u32) -> u8 {return ram(p, 1)[0]}
	p := a
	for ctype(i32(i8(ch(p)))) & CT_SPACE != 0 {p += 1}
	sign: u32 = 1
	for ; ch(p) == '-'; p += 1 {sign = ~sign + 1}
	base := base if base >= 2 && base <= 36 else 10
	if ch(p) == '0' {
		p += 1
		switch ch(p) {
		case 'x', 'X':
			base = 16
			p += 1
		case 'b', 'B':
			base = 2
			p += 1
		}
	} else if ch(p) | 0x20 == 'o' {
		base = 8
		p += 1
	}
	for d := digit(ch(p)); d < base; d = digit(ch(p)) {
		v = v * base + d
		p += 1
	}
	return v * sign, p
}

@(private = "file")
digit :: proc(c: u8) -> u32 {
	switch c {
	case '0' ..= '9': return u32(c - '0')
	case 'a' ..= 'z': return u32(c - 'a') + 10
	case 'A' ..= 'Z': return u32(c - 'A') + 10
	}
	return 99
}

// Writes `src` and its NUL at `a`, as far as RAM goes, a byte at a time
// from the front as the kernel's loop does. Its length is fixed first: where
// `a` lies inside src, the kernel's loop would run on over what it wrote,
// this stops at that length.
@(private = "file")
str_put :: proc(a: u32, src: string) {
	dst := ram_w(a, u32(len(src)) + 1)
	for i in 0 ..< len(dst) {dst[i] = i < len(src) ? src[i] : 0}
}

// strncmp over the strings at `a` and `b`: 0 for the same address, else -1
// when `a` is null, 1 when `b` is; else the signed difference of the first
// unequal chars within `n` (n <= 0 compares none), 0 when they end together.
@(private = "file")
str_cmp :: proc(a, b: u32, n: int) -> u32 {
	if a == 0 || b == 0 {
		return 0 if a == b else ke(-1) if a == 0 else 1
	}
	x, y := ram(a, IOP_RAM_SIZE), ram(b, IOP_RAM_SIZE)
	for i in 0 ..< min(n, len(x), len(y)) {
		if x[i] != y[i] {return u32(i32(i8(x[i])) - i32(i8(y[i])))}
		if x[i] == 0 {break}
	}
	return 0
}

// The kernel's class bits of char `c`: its table covers -1 (EOF) to 127,
// and 0 bytes follow it up to 158.
@(private = "file")
ctype :: proc(c: i32) -> u8 {
	if c >= 'A' && c <= 'Z' {return CT_UPPER | (c <= 'F' ? CT_HEX : 0)}
	if c >= 'a' && c <= 'z' {return CT_LOWER | (c <= 'f' ? CT_HEX : 0)}
	if c >= '0' && c <= '9' {return CT_DIGIT}
	if c >= '\t' && c <= '\r' {return CT_SPACE}
	if c == ' ' {return CT_SPACE | CT_PUNCT}
	if c >= 0 && c < ' ' || c == 127 {return CT_CTRL}
	if c > ' ' && c < 127 {return CT_PUNCT}
	return 0
}

CT_UPPER :: 0x01
CT_LOWER :: 0x02
CT_DIGIT :: 0x04
CT_SPACE :: 0x08
CT_PUNCT :: 0x10
CT_CTRL :: 0x20
CT_HEX :: 0x40
