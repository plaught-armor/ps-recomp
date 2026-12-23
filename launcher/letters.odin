// Smooth letters for host text: outlines read from the TrueType fonts in
// core/fonts, filled with the exact share of each pixel they cover, at any
// size, and kept once made. The launcher, its loading room and the touch
// controls use it; the on-screen display keeps the 8x8 font (font.odin).
//
// A font here has quadratic outlines, a format 4 character map and nothing to
// hint or shape with (core/fonts/make.sh). A character no font has is drawn as
// Inter's empty box.
package launcher

import "core:math"
import "core:math/linalg"
import "core:unicode/utf8"

@(private = "file", rodata)
INTER := #load("../core/fonts/Inter-Regular.ttf")
@(private = "file", rodata)
INTER_BOLD := #load("../core/fonts/Inter-Bold.ttf")

// A font file and where its tables are.
Letter_Face :: struct {
	data:                         []u8,
	cmap, glyf, loca, hmtx, head: int, // table offsets
	long_loca:                    bool,
	glyphs, metrics:              int, // glyphs, and how many have an advance of their own
	em:                           f32, // font units in an em
	rise, drop:                   f32, // above and below the baseline, of an em
}

// Letter space added after each letter, of the size.
LETTER_SPACE :: 0.02
// A capital's height in Inter, of the size.
LETTER_CAP :: 0.728

// The letters made, let go when they take more than this many bytes.
@(private = "file")
LETTERS_KEPT :: 8 << 20
// Positions between two pixels a letter is made for.
@(private = "file")
LETTER_PHASES :: 4

@(private = "file")
Letter_Key :: struct {
	face:  u8,
	phase: u8,
	glyph: u16,
	size:  u32, // in 64ths of a pixel
}

// A letter: how much of each pixel it covers, w by h, its top left x, y from
// the pen.
Letter :: struct {
	cover:      []u8,
	w, h, x, y: int,
}

// Regular, bold, then a font for what they lack (letters_add).
@(private = "file")
letters: struct {
	face:  [3]Letter_Face,
	ready: bool,
	lacks: bool, // a character no font here has was asked for
	made:  map[Letter_Key]Letter,
	bytes: int,
}

@(private = "file")
be16 :: proc(b: []u8, o: int) -> int {return int(b[o]) << 8 | int(b[o + 1]) if o >= 0 && o + 2 <= len(b) else 0}
@(private = "file")
bes16 :: proc(b: []u8, o: int) -> int {return int(i16(be16(b, o)))}
@(private = "file")
be32 :: proc(b: []u8, o: int) -> int {return be16(b, o) << 16 | be16(b, o + 2)}

// The font in a TrueType file; false for one without the tables read here.
letter_face :: proc(data: []u8) -> (f: Letter_Face, ok: bool) {
	f.data = data
	hhea, maxp: int
	for i in 0 ..< be16(data, 4) {
		r := 12 + 16 * i
		if r + 16 > len(data) {
			return
		}
		at := be32(data, r + 8)
		switch string(data[r:][:4]) {
		case "cmap":
			// The Unicode table, format 4: the last one kept.
			for t in 0 ..< be16(data, at + 2) {
				if sub := at + be32(data, at + 4 + 8 * t + 4); be16(data, sub) == 4 {
					f.cmap = sub
				}
			}
		case "glyf":
			f.glyf = at
		case "loca":
			f.loca = at
		case "hmtx":
			f.hmtx = at
		case "head":
			f.head = at
		case "hhea":
			hhea = at
		case "maxp":
			maxp = at
		}
	}
	if f.cmap == 0 || f.glyf == 0 || f.loca == 0 || f.hmtx == 0 || f.head == 0 || hhea == 0 || maxp == 0 {
		return
	}
	f.em, f.long_loca = f32(max(be16(data, f.head + 18), 1)), be16(data, f.head + 50) != 0
	f.rise, f.drop = f32(bes16(data, hhea + 4)) / f.em, -f32(bes16(data, hhea + 6)) / f.em
	f.metrics, f.glyphs = max(be16(data, hhea + 34), 1), be16(data, maxp + 4)
	return f, true
}

// The font's glyph for character r, 0 without one.
letter_glyph :: proc(f: Letter_Face, r: rune) -> int {
	b, t := f.data, f.cmap
	c := int(r)
	if t == 0 || c > 0xffff {
		return 0
	}
	n := be16(b, t + 6) / 2
	ends := t + 14
	lo, hi := 0, n
	for lo < hi {
		mid := (lo + hi) / 2
		if be16(b, ends + 2 * mid) < c {lo = mid + 1} else {hi = mid}
	}
	if lo == n {
		return 0
	}
	starts, deltas, ranges := ends + 2 * n + 2, ends + 4 * n + 2, ends + 6 * n + 2
	start := be16(b, starts + 2 * lo)
	if c < start {
		return 0
	}
	delta, range := be16(b, deltas + 2 * lo), be16(b, ranges + 2 * lo)
	g := c
	if range != 0 {
		g = be16(b, ranges + 2 * lo + range + 2 * (c - start))
		if g == 0 {
			return 0
		}
	}
	g = (g + delta) & 0xffff
	return g if g < f.glyphs else 0
}

// The glyph's outline bytes, empty for a space.
@(private = "file")
letter_outline :: proc(f: Letter_Face, g: int) -> []u8 {
	if g < 0 || g >= f.glyphs {
		return nil
	}
	a, z: int
	if f.long_loca {
		a, z = be32(f.data, f.loca + 4 * g), be32(f.data, f.loca + 4 * g + 4)
	} else {
		a, z = 2 * be16(f.data, f.loca + 2 * g), 2 * be16(f.data, f.loca + 2 * g + 2)
	}
	if z <= a || f.glyf + z > len(f.data) {
		return nil
	}
	return f.data[f.glyf + a:f.glyf + z]
}

// Glyph g's outline as straight lines from point to point, through m (x' =
// m[0] x + m[1] y + m[4]; y' = m[2] x + m[3] y + m[5]), appended to out.
@(private = "file")
letter_lines :: proc(f: Letter_Face, g: int, m: [6]f32, out: ^[dynamic][2][2]f32, depth := 0) {
	b := letter_outline(f, g)
	if len(b) < 10 || depth > 4 {
		return
	}
	n := bes16(b, 0)
	at := 10
	if n < 0 {
		// Of other glyphs: an accented letter.
		for _ in 0 ..< 8 {
			flags, part := be16(b, at), be16(b, at + 2)
			at += 4
			dx, dy: f32
			if flags & 1 != 0 {
				dx, dy = f32(bes16(b, at)), f32(bes16(b, at + 2))
				at += 4
			} else if at + 2 <= len(b) {
				dx, dy = f32(i8(b[at])), f32(i8(b[at + 1]))
				at += 2
			}
			s := [4]f32{1, 0, 0, 1}
			unit :: proc(b: []u8, o: int) -> f32 {return f32(bes16(b, o)) / 16384}
			switch {
			case flags & 0x8 != 0:
				s[0] = unit(b, at)
				s[3] = s[0]
				at += 2
			case flags & 0x40 != 0:
				s[0], s[3] = unit(b, at), unit(b, at + 2)
				at += 4
			case flags & 0x80 != 0:
				// The file's order: xx, yx, xy, yy.
				s[0], s[2], s[1], s[3] = unit(b, at), unit(b, at + 2), unit(b, at + 4), unit(b, at + 6)
				at += 8
			}
			t := [6]f32 {
				m[0] * s[0] + m[1] * s[2], m[0] * s[1] + m[1] * s[3],
				m[2] * s[0] + m[3] * s[2], m[2] * s[1] + m[3] * s[3],
				m[0] * dx + m[1] * dy + m[4], m[2] * dx + m[3] * dy + m[5],
			}
			letter_lines(f, part, t, out, depth + 1)
			if flags & 0x20 == 0 {
				break
			}
		}
		return
	}
	ends := at
	at += 2 * n
	points := be16(b, ends + 2 * (n - 1)) + 1 if n > 0 else 0
	at += 2 + be16(b, at)
	flags := make([]u8, points, context.temp_allocator)
	for i := 0; i < points && at < len(b); {
		v := b[at]
		at += 1
		times := 1
		if v & 8 != 0 && at < len(b) {
			times += int(b[at])
			at += 1
		}
		// The count first: a range's end is read again each pass.
		times = min(times, points - i)
		for _ in 0 ..< times {
			flags[i] = v
			i += 1
		}
	}
	pt := make([][2]f32, points, context.temp_allocator)
	for axis in 0 ..< 2 {
		short, same := u8(2) << u8(axis), u8(16) << u8(axis)
		v := 0
		for i in 0 ..< points {
			if flags[i] & short != 0 {
				if at < len(b) {
					v += int(b[at]) if flags[i] & same != 0 else -int(b[at])
				}
				at += 1
			} else if flags[i] & same == 0 {
				v += bes16(b, at)
				at += 2
			}
			pt[i][axis] = f32(v)
		}
	}
	for &p in pt {
		p = {m[0] * p.x + m[1] * p.y + m[4], m[2] * p.x + m[3] * p.y + m[5]}
	}
	first := 0
	for c in 0 ..< n {
		last := be16(b, ends + 2 * c)
		if last >= points || last < first {
			return
		}
		loop, on := pt[first:last + 1], flags[first:last + 1]
		first = last + 1
		k := len(loop)
		// Start on a point of the outline, or half way between two off it.
		start, from := loop[0], 0
		if on[0] & 1 == 0 {
			if on[k - 1] & 1 != 0 {
				start, from = loop[k - 1], k - 1
			} else {
				start, from = (loop[0] + loop[k - 1]) / 2, k - 1
			}
		}
		pen, off := start, start
		bent := false
		curve :: proc(out: ^[dynamic][2][2]f32, a, b, c: [2]f32) {
			// Enough pieces that none is a tenth of a pixel off.
			d := a - 2 * b + c
			steps := clamp(int(math.ceil(math.sqrt(math.hypot(d.x, d.y) * 2.5))), 1, 16)
			p := a
			for i in 1 ..= steps {
				t := f32(i) / f32(steps)
				q := a * (1 - t) * (1 - t) + b * 2 * t * (1 - t) + c * t * t
				append(out, [2][2]f32{p, q})
				p = q
			}
		}
		for i in 1 ..= k {
			j := (from + i) % k
			p := loop[j]
			if on[j] & 1 != 0 {
				if bent {curve(out, pen, off, p)} else {append(out, [2][2]f32{pen, p})}
				pen, bent = p, false
			} else {
				if bent {
					mid := (off + p) / 2
					curve(out, pen, off, mid)
					pen = mid
				}
				off, bent = p, true
			}
		}
		if bent {curve(out, pen, off, start)} else {append(out, [2][2]f32{pen, start})}
	}
}

// Glyph g at size pixels an em, its pen dx past a pixel's left edge.
letter_make :: proc(f: Letter_Face, g: int, size, dx: f32, allocator := context.allocator) -> (l: Letter) {
	lines := make([dynamic][2][2]f32, context.temp_allocator)
	k := size / f.em
	letter_lines(f, g, {k, 0, 0, -k, dx, 0}, &lines)
	if len(lines) == 0 {
		return
	}
	lo, hi := lines[0][0], lines[0][0]
	for s in lines {
		for p in s {
			lo, hi = linalg.min(lo, p), linalg.max(hi, p)
		}
	}
	l.x, l.y = int(math.floor(lo.x)), int(math.floor(lo.y))
	l.w, l.h = int(math.ceil(hi.x)) - l.x + 1, int(math.ceil(hi.y)) - l.y + 1
	if l.w > 4096 || l.h > 4096 {
		return {}
	}
	// Each line adds to its row's pixels the change in cover it makes; the
	// sum along a row is then the cover.
	acc := make([]f32, l.w * l.h + 2, context.temp_allocator)
	o := [2]f32{f32(l.x), f32(l.y)}
	for s in lines {
		a, b := s[0] - o, s[1] - o
		if a.y == b.y {
			continue
		}
		dir := f32(1)
		if a.y > b.y {
			a, b, dir = b, a, -1
		}
		slope := (b.x - a.x) / (b.y - a.y)
		x := a.x
		for y in int(a.y) ..< min(l.h, int(math.ceil(b.y))) {
			row := acc[y * l.w:]
			dy := min(f32(y + 1), b.y) - max(f32(y), a.y)
			next := x + slope * dy
			d := dy * dir
			x0, x1 := min(x, next), max(x, next)
			i := int(x0)
			end := int(math.ceil(x1))
			if end <= i + 1 {
				mid := (x0 + x1) / 2 - f32(i)
				row[i] += d - d * mid
				row[i + 1] += d * mid
			} else {
				inv := 1 / (x1 - x0)
				left := 1 - (x0 - f32(i))
				a0 := 0.5 * inv * left * left
				right := x1 - f32(end) + 1
				am := 0.5 * inv * right * right
				row[i] += d * a0
				if end == i + 2 {
					row[i + 1] += d * (1 - a0 - am)
				} else {
					a1 := inv * (1.5 - (x0 - f32(i)))
					row[i + 1] += d * (a1 - a0)
					for q in i + 2 ..< end - 1 {
						row[q] += d * inv
					}
					a2 := a1 + f32(end - i - 3) * inv
					row[end - 1] += d * (1 - a2 - am)
				}
				row[end] += d * am
			}
			x = next
		}
	}
	l.cover = make([]u8, l.w * l.h, allocator)
	for y in 0 ..< l.h {
		sum: f32
		for x in 0 ..< l.w {
			sum += acc[y * l.w + x]
			l.cover[y * l.w + x] = u8(min(abs(sum), 1) * 255 + 0.5)
		}
	}
	return
}

@(private = "file")
letters_ready :: proc() {
	if letters.ready {
		return
	}
	letters.ready = true
	ok: [2]bool
	letters.face[0], ok[0] = letter_face(INTER)
	letters.face[1], ok[1] = letter_face(INTER_BOLD)
	assert(ok[0] && ok[1], "the fonts in core/fonts read")
}

// Take what Inter lacks from the font file data, which stays. False for a file
// that is not one read here.
letters_add :: proc(data: []u8) -> bool {
	letters_ready()
	f := letter_face(data) or_return
	letters.face[2] = f
	return true
}

// Whether a character was wanted that no font has, so a host can fetch one
// (letters_add) only then.
letters_lacking :: proc() -> bool {
	return letters.lacks && letters.face[2].data == nil
}

// The font and glyph for r: Inter's, the added font's, else Inter's empty box.
@(private = "file")
letter_find :: proc(r: rune, bold: bool) -> (face, glyph: int) {
	letters_ready()
	face = 1 if bold else 0
	if glyph = letter_glyph(letters.face[face], r); glyph != 0 {
		return
	}
	if letters.face[2].data != nil {
		if glyph = letter_glyph(letters.face[2], r); glyph != 0 {
			return 2, glyph
		}
	}
	letters.lacks ||= r > ' '
	return
}

@(private = "file")
letter_step :: proc(face, glyph: int, size: f32) -> f32 {
	f := letters.face[face]
	i := min(glyph, f.metrics - 1)
	return f32(be16(f.data, f.hmtx + 4 * i)) * size / f.em + LETTER_SPACE * size
}

// How wide str is at size pixels an em.
letters_width :: proc(str: string, size: f32, bold := false) -> (w: f32) {
	for r in str {
		face, glyph := letter_find(r, bold)
		w += letter_step(face, glyph, size)
	}
	return
}

// str cut to width at size, an ellipsis in place of what is cut, in temp
// memory when it is.
letters_fit :: proc(str: string, size, width: f32, bold := false) -> string {
	if letters_width(str, size, bold) <= width {
		return str
	}
	room := width - letters_width("…", size, bold)
	w: f32
	cut := 0
	for r, at in str {
		face, glyph := letter_find(r, bold)
		w += letter_step(face, glyph, size)
		if w > room {
			break
		}
		cut = at + utf8.rune_size(r) if r != utf8.RUNE_ERROR else at + 1
	}
	for cut > 0 && str[cut - 1] == ' ' {
		cut -= 1
	}
	out := make([]u8, cut + len("…"), context.temp_allocator)
	copy(out, str[:cut])
	copy(out[cut:], "…")
	return string(out)
}

// What letters_draw calls for each letter: its cover, and its top left.
Letter_Put :: proc(user: rawptr, l: Letter, x, y: int)

// Give put each letter of str, the pen at x, y (the baseline), size pixels an
// em. Where the pen ends.
letters_draw :: proc(str: string, x: f32, y: int, size: f32, bold: bool, user: rawptr, put: Letter_Put) -> f32 {
	pen := x
	for r in str {
		face, glyph := letter_find(r, bold)
		at := math.floor(pen)
		phase := int((pen - at) * LETTER_PHASES)
		key := Letter_Key{u8(face), u8(phase), u16(glyph), u32(size * 64)}
		l, made := letters.made[key]
		if !made {
			if letters.bytes > LETTERS_KEPT {
				for _, v in letters.made {delete(v.cover)}
				clear(&letters.made)
				letters.bytes = 0
			}
			l = letter_make(letters.face[face], glyph, size, f32(phase) / LETTER_PHASES)
			letters.made[key] = l
			letters.bytes += len(l.cover)
		}
		if len(l.cover) > 0 {
			put(user, l, int(at) + l.x, y + l.y)
		}
		pen += letter_step(face, glyph, size)
	}
	return pen
}
