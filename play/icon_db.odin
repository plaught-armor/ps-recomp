#+build !wasi
// Save icons from ps2iodb (https://github.com/issung/ps2iodb), a collection
// of PS2 save icons taken off memory cards, for a PS2 game with no save icon
// of its own. Each game is a folder of website/public/icons/ named by its
// slug: its title's letters and digits, lower case ("finalfantasyx"); a
// game with several saves' icons has one folder each, the slug then "-"
// and a word ("acecombat5-normalsave"). A folder holds iconsys.json (the
// icon.sys's fields) and each icon as Wavefront files: <name>.obj, its
// first shape, a vertex per triangle corner in the .ico's order, and
// <name>.png, its 128x128 texture.
//
// The repository has no licence, so nothing of it is shipped: the cover
// thread (cover.odin) fetches a game's files, only when the "Download
// covers" setting is on, and keeps them as a card keeps a save's, an
// icon.sys and an .ico in the game's icon_dir, read the way a save's are.
package play

import "core:encoding/json"
import "core:fmt"
import "core:image"
import "core:image/png"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// Where the games' folders are fetched from: <icon_db_base>/<slug>/<file>.
// Tests point it at their own files.
icon_db_base := "https://raw.githubusercontent.com/issung/ps2iodb/main/website/public/icons"

// Where the repository's listing is fetched from (GitHub's git trees API,
// every path). Tests point it at their own file.
icon_db_list := "https://api.github.com/repos/issung/ps2iodb/git/trees/main?recursive=1"

// The listing's path of a game's folder: this, the slug, then
// ICON_DB_SYS.
ICON_DB_PREFIX :: "website/public/icons/"
ICON_DB_SYS :: "/iconsys.json"

// The name a kept icon's .ico has in its icon_dir.
ICON_KEPT :: "list.ico"

// The most vertices a converted icon has: more is no save icon.
@(private = "file")
ICON_DB_VERTS :: 1 << 16

// What ps2iodb's iconsys.json gives that the launcher reads: the list
// icon's name and the icon.sys's lights, each [x, y, z, w].
@(private = "file")
Icon_Db_Sys :: struct {
	normal:  string,
	ambient: [4]f32 `json:"ambiLightCol"`,
	light1:  [4]f32 `json:"light1Dir"`,
	light2:  [4]f32 `json:"light2Dir"`,
	light3:  [4]f32 `json:"light3Dir"`,
	col1:    [4]f32 `json:"light1Col"`,
	col2:    [4]f32 `json:"light2Col"`,
	col3:    [4]f32 `json:"light3Col"`,
}

// title's slug: its words of letters and digits, lower case, run together,
// each '&' as "and"; with digits each word that is a Roman numeral from II
// to XXXIX (upper case) as its number ("Jak II" is "jak2").
icon_db_slug :: proc(title: string, digits: bool, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(title), allocator)
	rest := title
	for len(rest) > 0 {
		n := 0
		for n < len(rest) && is_alnum(rest[n]) {
			n += 1
		}
		if n == 0 {
			if rest[0] == '&' {
				strings.write_string(&b, "and")
			}
			rest = rest[1:]
			continue
		}
		word := rest[:n]
		rest = rest[n:]
		if v := roman(word); digits && v > 0 {
			fmt.sbprint(&b, v)
			continue
		}
		for c in transmute([]u8)word {
			strings.write_byte(&b, c | 0x20 if c >= 'A' && c <= 'Z' else c)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
is_alnum :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

// The value of word as an upper case Roman numeral from II to XXXIX written
// the usual way; 0 for any other word ("I" is a word more often than one).
@(private = "file")
roman :: proc(word: string) -> int {
	if len(word) > len("XXXVIII") {
		return 0
	}
	TENS :: [4]string{"", "X", "XX", "XXX"}
	ONES :: [10]string{"", "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX"}
	tens := TENS
	ones := ONES
	for v in 2 ..= 39 {
		t, o := tens[v / 10], ones[v % 10]
		if len(t) + len(o) == len(word) && strings.has_prefix(word, t) && word[len(t):] == o {
			return v
		}
	}
	return 0
}

// The folder in slugs (one a line) for the game titled title (its part
// before the first " (" counts): the title's slug, else its folders
// "<slug>-<word>", one whose word holds "main" or "save" first, then the
// shortest; then the same with Roman numerals as digits; then all of that
// for the title's part before " - ", without its subtitle ("Burnout 3 -
// Takedown" is "burnout3"). "" when none is there.
icon_db_pick :: proc(slugs, title: string) -> string {
	full := cover_lead(title)
	short := full
	if cut := strings.index(full, " - "); cut > 0 {
		short = full[:cut]
	}
	leads := [2]string{full, short}
	for lead in leads[:1 if short == full else 2] {
		if found := icon_db_find(slugs, lead); found != "" {
			return found
		}
	}
	return ""
}

// icon_db_pick's tries for one title: its slug, then with digits.
@(private = "file")
icon_db_find :: proc(slugs, lead: string) -> string {
	base := icon_db_slug(lead, false, context.temp_allocator)
	for digits in ([?]bool{false, true}) {
		slug := icon_db_slug(lead, true, context.temp_allocator) if digits else base
		if slug == "" || (digits && slug == base) {
			continue
		}
		best, best_score := "", -1
		rest := slugs
		for line in strings.split_lines_iterator(&rest) {
			if line == slug {
				return line
			}
			if len(line) <= len(slug) || !strings.has_prefix(line, slug) || line[len(slug)] != '-' {
				continue
			}
			word := line[len(slug):]
			score := 1 if strings.contains(word, "main") || strings.contains(word, "save") else 0
			if score > best_score || (score == best_score && len(line) < len(best)) {
				best, best_score = line, score
			}
		}
		if best != "" {
			return best
		}
	}
	return ""
}

// The lights of ps2iodb's iconsys.json, and its list icon's name in the
// folder. Not ok for a body that is not such a file.
icon_db_sys :: proc(body: []u8) -> (light: Icon_Light, normal: string, ok: bool) {
	v: Icon_Db_Sys
	if json.unmarshal(body, &v, allocator = context.temp_allocator) != nil || !plain_name(v.normal) {
		return
	}
	dirs := [3][4]f32{v.light1, v.light2, v.light3}
	cols := [3][4]f32{v.col1, v.col2, v.col3}
	for i in 0 ..< 3 {
		light.dir[i], light.col[i] = dirs[i].xyz, cols[i].xyz
	}
	light.ambient = v.ambient.xyz
	return light, v.normal, true
}

// An icon.sys naming ICON_KEPT as its icons, with light's lights. Only what
// the launcher reads is written: no title, no background.
icon_sys_make :: proc(light: Icon_Light) -> (sys: [ICON_SYS_BYTES]u8) {
	copy(sys[:], "PS2D")
	for i in 0 ..< 3 {
		for k in 0 ..< 3 {
			put32(sys[:], SYS_LIGHT_DIR + i * 16 + 4 * k, transmute(u32)light.dir[i][k])
			put32(sys[:], SYS_LIGHT_COL + i * 16 + 4 * k, transmute(u32)light.col[i][k])
		}
	}
	for k in 0 ..< 3 {
		put32(sys[:], SYS_AMBIENT + 4 * k, transmute(u32)light.ambient[k])
	}
	// The list, copy and delete icons, one after another.
	for k in 0 ..< 3 {
		copy(sys[ICON_SYS_LIST + k * ICON_NAME:], ICON_KEPT)
	}
	return sys
}

// Keep ico, lit by light, as game id's icon in icon_dir: ICON_KEPT, then
// the icon.sys (last: an icon_dir with one has its icon), each through a
// .tmp.
@(private)
icon_keep :: proc(data, id: string, ico: []u8, light: Icon_Light) -> bool {
	dir := icon_dir_make(data, id) or_return
	sys := icon_sys_make(light)
	return keep_file(dir, ICON_KEPT, ico) && keep_file(dir, "icon.sys", sys[:])
}

// Game id's icon_dir, made if it is not there.
@(private)
icon_dir_make :: proc(data, id: string) -> (dir: string, ok: bool) {
	dir = icon_dir(data, id)
	if err := os.make_directory_all(dir); err != nil && !(err == .Exist && os.is_dir(dir)) {
		fmt.eprintln("play: cannot make", dir)
		return dir, false
	}
	return dir, true
}

// A PS2 .ico of one shape from ps2iodb's .obj of an icon and its .png
// texture: the .obj's position (-x, -y, z), normal and texture coordinates
// in 4096ths, its colour (and the alpha after '#') in 255ths, and the
// texture's rows bottom up, raw RGB555. Not ok for an .obj that is not a
// vertex per triangle corner in order, or a texture not 128x128 RGB.
icon_db_ico :: proc(obj, pic: []u8, allocator := context.allocator) -> (ico: []u8, ok: bool) {
	img, err := png.load_from_bytes(pic, {.alpha_drop_if_present}, context.temp_allocator)
	if err != nil {
		return
	}
	defer image.destroy(img, context.temp_allocator)
	if img.width != ICO_TEX || img.height != ICO_TEX || img.depth != 8 || img.channels != 3 {
		return
	}
	pos := make([dynamic][7]f32, context.temp_allocator) // x y z r g b a
	nrm := make([dynamic][3]f32, context.temp_allocator)
	uv := make([dynamic][2]f32, context.temp_allocator)
	corners := 0
	rest := string(obj)
	for line in strings.split_lines_iterator(&rest) {
		s := line
		tag, _ := strings.fields_iterator(&s)
		switch tag {
		case "v":
			p: [7]f32
			floats(&s, p[:6]) or_return
			p[6] = 128.0 / 255
			if a, has := strings.fields_iterator(&s); has && strings.has_prefix(a, "#") {
				p[6] = strconv.parse_f32(a[1:]) or_return
			}
			append(&pos, p)
		case "vn":
			n: [3]f32
			floats(&s, n[:]) or_return
			append(&nrm, n)
		case "vt":
			t: [2]f32
			floats(&s, t[:]) or_return
			append(&uv, t)
		case "f":
			for _ in 0 ..< 3 {
				corner, has := strings.fields_iterator(&s)
				if !has {
					return
				}
				corners += 1
				for part in strings.split_iterator(&corner, "/") {
					if i, iok := strconv.parse_int(part, 10); !iok || i != corners {
						return
					}
				}
			}
			if _, more := strings.fields_iterator(&s); more {
				return
			}
		}
	}
	n := len(pos)
	if n < 3 || n % 3 != 0 || n > ICON_DB_VERTS || len(nrm) != n || len(uv) != n || corners != n {
		return
	}
	stride :: 8 + 16
	at := ICO_HEADER + n * stride
	ico = make([]u8, at + 20 + ICO_TEX * ICO_TEX * 2, allocator)
	defer if !ok {
		delete(ico, allocator)
		ico = nil
	}
	put32(ico, 0, ICO_MAGIC)
	put32(ico, 4, 1)
	put32(ico, 8, 0x07) // texture, raw
	put32(ico, 12, transmute(u32)f32(1))
	put32(ico, 16, u32(n))
	for i in 0 ..< n {
		v := ico[ICO_HEADER + i * stride:][:stride]
		p, q, t := pos[i], nrm[i], uv[i]
		fix := [8]f32{-p[0], -p[1], p[2], q[0], q[1], q[2], t[0], t[1]}
		// x y z, w; the normal's x y z, w; u v; then the colour.
		offs := [8]int{0, 2, 4, 8, 10, 12, 16, 18}
		for k in 0 ..< 8 {
			r := math.round(fix[k] * 4096)
			if !(r >= -32768 && r <= 32767) {
				return
			}
			put16(v, offs[k], u16(i16(r)))
		}
		for k in 0 ..< 4 {
			v[20 + k] = u8(clamp(math.round(p[3 + k] * 255), 0, 255))
		}
	}
	// The animation header, of no frames: the shape as it is.
	put32(ico, at, 1)
	put32(ico, at + 4, 1)
	put32(ico, at + 8, transmute(u32)f32(1))
	tex := ico[at + 20:]
	src := img.pixels.buf[:]
	for y in 0 ..< ICO_TEX {
		row := src[(ICO_TEX - 1 - y) * ICO_TEX * 3:]
		for x in 0 ..< ICO_TEX {
			r, g, b := u16(row[3 * x]), u16(row[3 * x + 1]), u16(row[3 * x + 2])
			put16(tex, 2 * (y * ICO_TEX + x), r >> 3 | g >> 3 << 5 | b >> 3 << 10 | 0x8000)
		}
	}
	return ico, true
}

// Fetch ps2iodb's folder slug's list icon and keep it, as icon.sys and
// ICON_KEPT, in icon_dir(data, id), each file through a .tmp; files are
// fetched through the file part. Missing for a folder that is not there or
// whose icon does not convert.
icon_db_get :: proc(data, part, id, slug: string) -> Cover_Got {
	folder := fmt.tprintf("%s/%s/", icon_db_base, url_encode(slug, context.temp_allocator))
	body, got := icon_db_fetch(strings.concatenate({folder, ICON_DB_SYS[1:]}, context.temp_allocator), part)
	if got != .Got {
		return got
	}
	light, normal, ok := icon_db_sys(body)
	if !ok {
		fmt.eprintfln("play: ps2iodb's %s: no icon in its iconsys.json", slug)
		return .Missing
	}
	name := url_encode(normal, context.temp_allocator)
	obj, pic: []u8
	if obj, got = icon_db_fetch(fmt.tprintf("%s%s.obj", folder, name), part); got != .Got {
		return got
	}
	if pic, got = icon_db_fetch(fmt.tprintf("%s%s.png", folder, name), part); got != .Got {
		return got
	}
	ico, iok := icon_db_ico(obj, pic, context.temp_allocator)
	if iok {
		_, iok = ps2_icon(ico, ICON_LIGHT_FLAT, context.temp_allocator)
	}
	if !iok {
		fmt.eprintfln("play: ps2iodb's %s/%s is not an icon the launcher draws", slug, normal)
		return .Missing
	}
	if !icon_keep(data, id, ico, light) {
		return .Failed
	}
	fmt.eprintfln("play: icon for %s from ps2iodb's %s/%s, %d vertices", id, slug, normal, ico_verts(ico))
	return .Got
}

// Fetch url through the file part: its body in temp memory.
@(private = "file")
icon_db_fetch :: proc(url, part: string) -> (body: []u8, got: Cover_Got) {
	if got = cover_fetch(url, part); got != .Got {
		return
	}
	err: os.Error
	if body, err = os.read_entire_file(part, context.temp_allocator); err != nil {
		return nil, .Failed
	}
	return body, .Got
}

// Write body as dir's file name, through name.tmp.
@(private)
keep_file :: proc(dir, name: string, body: []u8) -> bool {
	out, _ := filepath.join({dir, name}, context.temp_allocator)
	tmp := strings.concatenate({out, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, body) != nil || os.rename(tmp, out) != nil {
		_ = os.remove(tmp)
		fmt.eprintln("play: cannot keep", out)
		return false
	}
	return true
}

// Read len(out) numbers off s's fields.
@(private = "file")
floats :: proc(s: ^string, out: []f32) -> bool {
	for &v in out {
		field, has := strings.fields_iterator(s)
		if !has {
			return false
		}
		v = strconv.parse_f32(field) or_return
	}
	return true
}

@(private = "file")
put16 :: proc(b: []u8, o: int, v: u16) {
	b[o], b[o + 1] = u8(v), u8(v >> 8)
}

@(private = "file")
put32 :: proc(b: []u8, o: int, v: u32) {
	put16(b, o, u16(v))
	put16(b, o + 2, u16(v >> 16))
}

// An .ico's vertex count, from its header.
@(private)
ico_verts :: proc(ico: []u8) -> int {
	return int(ico[16]) | int(ico[17]) << 8 | int(ico[18]) << 16 | int(ico[19]) << 24
}
