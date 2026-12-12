#+build !wasi
// Cover art: each game's box front, from libretro-thumbnails
// (https://github.com/libretro-thumbnails), shown on a game's block when it
// has no save icon and in the details panel.
//
// A cover is <repo>/master/Named_Boxarts/<name>.png on raw.githubusercontent.com,
// repo Sony_-_PlayStation or Sony_-_PlayStation_2, name the game's first disc's
// file name as Redump names it (no extension, no " (Disc N)" tag) with each
// of &*/:`<>?\| and '"' made '_', as the repositories name their files. A
// cover the repository keeps as a link to another game's is a git symlink,
// which the raw server sends as the target's file name: that name is fetched
// in its place, once.
//
// One thread fetches the covers the data directory lacks, one game at a
// time, by running curl, so the launcher never waits on the network. It
// decodes each PNG once and keeps it shrunk to fit a COVER_BOX square, as
// <data>/covers/<id>.ppm (id: the game's first disc's), so a start reads
// small pictures and decodes no PNG. A cover the repository does not have
// (404) leaves <id>.miss and is not asked for again; any other failure
// leaves nothing, so a later start asks again. No curl: no covers, one line
// on stderr. The "Download covers" setting (core .Covers, "0" off) stops new
// fetches; covers already kept still show.
package play

import "base:runtime"
import "core:fmt"
import "core:image"
import "core:image/png"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "ps:core"

// A kept cover fits a COVER_BOX square, a grid item's ICON_PS2 square
// shrunk from it.
COVER_BOX :: core.THUMB_W

// Where covers are fetched from: each repository's directory is
// <cover_base>/<repo>. Tests point it at their own files.
cover_base := "https://raw.githubusercontent.com/libretro-thumbnails"

// What one fetch did.
Cover_Got :: enum {
	Got, // the body is in the file
	Missing, // the server has no such file (404)
	Failed, // anything else: asked again on a later start
	No_Tool, // nothing to fetch with: no more fetches this start
}

// Fetch url into the file out. Tests put in their own.
cover_fetch: proc(url, out: string) -> Cover_Got = curl_fetch

// The longest body read as a symlink's target name.
@(private = "file")
COVER_LINK_MAX :: 256

// The fetch thread and its work: games' ids, cover URLs and the URLs asked
// when those are not there (alts, "" for none), heap allocated, freed when
// the thread is joined. got counts covers kept so far, busy is
// set while the thread runs, stop asks it to end after its current fetch.
@(private = "file")
Cover_Worker :: struct {
	thread: ^thread.Thread,
	dir:    string,
	ids:    []string,
	urls:   []string,
	alts:   []string,
	got:    int,
	busy:   bool,
	stop:   bool,
}

@(private = "file")
worker: Cover_Worker

// A disc image's cover name: its file name without extension and without
// a " (Disc N)" tag, each character libretro-thumbnails cannot name a file
// with made '_'.
cover_name :: proc(path: string, allocator := context.allocator) -> string {
	stem := filepath.stem(filepath.base(path))
	b := strings.builder_make(0, len(stem), allocator)
	for i := 0; i < len(stem); i += 1 {
		if n := disc_tag(stem[i:]); n > 0 {
			i += n - 1
			continue
		}
		c := stem[i]
		strings.write_byte(&b, '_' if strings.index_byte("&*/:`<>?\\|\"", c) >= 0 else c)
	}
	return strings.to_string(b)
}

// The length of a " (Disc N)" tag at the start of s, N one or more digits,
// "disc" in any case; 0 when s does not start with one.
@(private = "file")
disc_tag :: proc(s: string) -> int {
	if len(s) < len(" (Disc 0)") || !strings.equal_fold(s[:len(" (Disc ")], " (Disc ") {
		return 0
	}
	n := len(" (Disc ")
	digits := n
	for n < len(s) && s[n] >= '0' && s[n] <= '9' {
		n += 1
	}
	if n == digits || n >= len(s) || s[n] != ')' {
		return 0
	}
	return n + 1
}

// name with the region tag of a disc's serial (export.odin) after its title,
// the part before its first " (" ("Breath of Fire IV" from SLUS-01324 is
// "Breath of Fire IV (USA)"); "" when the serial names no region or name
// has that tag already.
cover_region_name :: proc(name, serial: string, allocator := context.allocator) -> string {
	region := serial_region(serial)
	if region == "" || strings.contains(name, fmt.tprintf("(%s", region)) {
		return ""
	}
	cut := strings.index(name, " (")
	if cut < 0 {
		cut = len(name)
	}
	return fmt.aprintf("%s (%s)%s", strings.trim_right_space(name[:cut]), region, name[cut:], allocator = allocator)
}

// The URL of the cover named name for system ("ps1" or "ps2"), the name
// percent-encoded.
cover_url :: proc(system, name: string, allocator := context.allocator) -> string {
	repo := "Sony_-_PlayStation_2" if system == "ps2" else "Sony_-_PlayStation"
	return fmt.aprintf("%s/%s/master/Named_Boxarts/%s.png", cover_base, repo, url_encode(name, context.temp_allocator), allocator = allocator)
}

// s with every byte but A-Z a-z 0-9 - . _ ~ written %XX.
@(private = "file")
url_encode :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(s) * 3, allocator)
	for c in transmute([]u8)s {
		if (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' || c == '~' {
			strings.write_byte(&b, c)
		} else {
			fmt.sbprintf(&b, "%%%02X", c)
		}
	}
	return strings.to_string(b)
}

// <data>/covers/<id>.<ext>.
@(private = "file")
cover_path :: proc(data, id, ext: string, allocator := context.temp_allocator) -> string {
	p, _ := filepath.join({data, "covers", strings.concatenate({id, ext}, context.temp_allocator)}, allocator)
	return p
}

// A game's cover id: its first disc's id.
cover_id :: proc(g: Game, discs: []Library_Disc) -> string {
	return discs[g.discs[0]].id
}

// Start fetching the covers of games that have neither a kept cover nor a
// miss record, unless covers are off or the last fetch is still running.
covers_start :: proc(data: string, games: []Game, discs: []Library_Disc, global: core.Settings) {
	if worker.thread != nil {
		if sync.atomic_load(&worker.busy) {
			return
		}
		covers_wait()
	}
	if !covers_on(global) {
		return
	}
	ids := make([dynamic]string)
	urls := make([dynamic]string)
	alts := make([dynamic]string)
	for g in games {
		id := cover_id(g, discs)
		if os.exists(cover_path(data, id, ".ppm")) || os.exists(cover_path(data, id, ".miss")) {
			continue
		}
		d := discs[g.discs[0]]
		append(&ids, strings.clone(id))
		plain := cover_name(d.info[.Path], context.temp_allocator)
		append(&urls, cover_url(d.info[.System], plain))
		tagged := cover_region_name(plain, d.info[.Serial], context.temp_allocator)
		append(&alts, cover_url(d.info[.System], tagged) if tagged != "" else "")
	}
	if len(ids) == 0 {
		delete(ids)
		delete(urls)
		delete(alts)
		return
	}
	dir, _ := filepath.join({data, "covers"})
	if err := os.make_directory_all(dir); err != nil && !(err == .Exist && os.is_dir(dir)) {
		fmt.eprintln("play: cannot make", dir)
		delete(dir)
		free_strings(ids[:], urls[:], alts[:])
		return
	}
	worker.dir, worker.ids, worker.urls, worker.alts = dir, ids[:], urls[:], alts[:]
	sync.atomic_store(&worker.stop, false)
	sync.atomic_store(&worker.busy, true)
	worker.thread = thread.create_and_start_with_data(&worker, cover_work)
}

// Whether the "Download covers" setting (all discs' settings, or the
// environment) leaves fetching on.
@(private = "file")
covers_on :: proc(global: core.Settings) -> bool {
	value, _ := core.settings_resolve({}, global)
	return value[.Covers] != "0"
}

// Whether the fetch thread is running.
covers_busy :: proc() -> bool {
	return sync.atomic_load(&worker.busy)
}

// How many covers the fetch thread has kept since the program started.
covers_got :: proc() -> int {
	return sync.atomic_load(&worker.got)
}

// Ask the fetch thread to end after its current fetch, without waiting.
covers_stop :: proc() {
	sync.atomic_store(&worker.stop, true)
}

// Wait for the fetch thread to end and free its work.
covers_wait :: proc() {
	if worker.thread == nil {
		return
	}
	thread.destroy(worker.thread)
	free_strings(worker.ids, worker.urls, worker.alts)
	delete(worker.dir)
	worker.thread, worker.dir, worker.ids, worker.urls, worker.alts = nil, "", nil, nil, nil
}

@(private = "file")
free_strings :: proc(lists: ..[]string) {
	for list in lists {
		for s in list {
			delete(s)
		}
		delete(list)
	}
}

// The fetch thread: each game's cover in turn.
@(private = "file")
cover_work :: proc(p: rawptr) {
	w := (^Cover_Worker)(p)
	defer sync.atomic_store(&w.busy, false)
	for id, i in w.ids {
		if sync.atomic_load(&w.stop) {
			break
		}
		got := cover_get(w.dir, id, w.urls[i], w.alts[i])
		free_all(context.temp_allocator)
		if got == .No_Tool {
			fmt.eprintln("play: no curl to fetch cover art with")
			break
		}
		if got == .Got {
			sync.atomic_add(&w.got, 1)
		}
	}
}

// Fetch one game's cover into dir as <id>.ppm, from url, else from alt when
// url is not there; record its miss as <id>.miss when neither is.
@(private = "file")
cover_get :: proc(dir, id, url, alt: string) -> Cover_Got {
	part, _ := filepath.join({dir, strings.concatenate({id, ".part"}, context.temp_allocator)}, context.temp_allocator)
	defer os.remove(part)
	body, got := cover_png(url, part)
	if got == .Missing && alt != "" {
		body, got = cover_png(alt, part)
	}
	if got == .Got {
		w, h, rgb, ok := png_fit(body, COVER_BOX)
		if !ok {
			got = .Missing
		} else {
			out, _ := filepath.join({dir, strings.concatenate({id, ".ppm"}, context.temp_allocator)}, context.temp_allocator)
			tmp := strings.concatenate({out, ".tmp"}, context.temp_allocator)
			if os.write_entire_file(tmp, core.ppm_encode(w, h, rgb)) != nil || os.rename(tmp, out) != nil {
				_ = os.remove(tmp)
				return .Failed
			}
			return .Got
		}
	}
	if got == .Missing {
		miss, _ := filepath.join({dir, strings.concatenate({id, ".miss"}, context.temp_allocator)}, context.temp_allocator)
		_ = os.write_entire_file(miss, nil)
	}
	return got
}

// Fetch the PNG at url through the file part, following a symlink one hop:
// its body in temp memory when got is Got. A body that is neither a PNG
// nor a symlink is Missing.
@(private = "file")
cover_png :: proc(url, part: string) -> (body: []u8, got: Cover_Got) {
	got = cover_fetch(url, part)
	if got != .Got {
		return nil, got
	}
	body, _ = os.read_entire_file(part, context.temp_allocator)
	if is_png(body) {
		return body, .Got
	}
	// A symlink: the body is the target's file name, beside this one.
	target := strings.trim_space(string(body))
	if len(body) > COVER_LINK_MAX || !strings.has_suffix(target, ".png") || strings.contains_any(target, "/\\") {
		return nil, .Missing
	}
	got = cover_fetch(fmt.tprintf("%s%s.png", url[:strings.last_index_byte(url, '/') + 1], url_encode(target[:len(target) - len(".png")], context.temp_allocator)), part)
	if got != .Got {
		return nil, got
	}
	body, _ = os.read_entire_file(part, context.temp_allocator)
	return body, .Got
}

@(private = "file")
is_png :: proc(b: []u8) -> bool {
	return len(b) >= 8 && string(b[:8]) == "\x89PNG\r\n\x1a\n"
}

// An 8-bit PNG decoded and shrunk to fit a box x box square (kept as it is
// when it fits), as RGB888 in the temp allocator. Not ok for another depth
// or one that does not decode.
@(private = "file")
png_fit :: proc(data: []u8, box: int) -> (w, h: int, rgb: []u8, ok: bool) {
	img, err := png.load_from_bytes(data, {.alpha_drop_if_present}, context.temp_allocator)
	if err != nil || img.depth != 8 || (img.channels != 1 && img.channels != 3) || img.width <= 0 || img.height <= 0 {
		return
	}
	defer image.destroy(img, context.temp_allocator)
	w, h = fit(img.width, img.height, box)
	rgb = make([]u8, w * h * 3, context.temp_allocator)
	shrink(img.pixels.buf[:], img.width, img.height, img.channels, rgb, w, h)
	return w, h, rgb, true
}

// A sw x sh picture's size fitted to a box x box square, never larger
// than it is.
@(private = "file")
fit :: proc(sw, sh, box: int) -> (w, h: int) {
	if sw <= box && sh <= box {
		return sw, sh
	}
	if sw >= sh {
		return box, max(sh * box / sw, 1)
	}
	return max(sw * box / sh, 1), box
}

// src (sw x sh, ch bytes a pixel, its grey or RGB) to dst (w x h RGB888),
// each pixel the average of its box.
@(private = "file")
shrink :: proc(src: []u8, sw, sh, ch: int, dst: []u8, w, h: int) {
	for ty in 0 ..< h {
		y0 := ty * sh / h
		y1 := max((ty + 1) * sh / h, y0 + 1)
		for tx in 0 ..< w {
			x0 := tx * sw / w
			x1 := max((tx + 1) * sw / w, x0 + 1)
			sum: [3]int
			for y in y0 ..< y1 {
				for x in x0 ..< x1 {
					o := (y * sw + x) * ch
					sum += {int(src[o]), int(src[o + min(1, ch - 1)]), int(src[o + min(2, ch - 1)])}
				}
			}
			k := (y1 - y0) * (x1 - x0)
			o := (ty * w + tx) * 3
			dst[o], dst[o + 1], dst[o + 2] = u8(sum[0] / k), u8(sum[1] / k), u8(sum[2] / k)
		}
	}
}

// Game id's kept cover fitted to a side x side square, centred, ARGB with
// the space around it clear; nil without one.
cover_load :: proc(data, id: string, side: int, allocator := context.allocator) -> []u32 {
	// The file and its fitting are let go here, so a reload of many covers
	// does not grow the temp allocator by each one.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	file, err := os.read_entire_file(cover_path(data, id, ".ppm"), context.temp_allocator)
	if err != nil {
		return nil
	}
	sw, sh, rgb, ok := core.ppm_parse(file)
	if !ok || sw <= 0 || sh <= 0 {
		return nil
	}
	// Shrunk or grown: the cover's longer side is the square's.
	w, h := side, max(sh * side / sw, 1)
	if sw < sh {
		w, h = max(sw * side / sh, 1), side
	}
	fitted := make([]u8, w * h * 3, context.temp_allocator)
	shrink(rgb, sw, sh, 3, fitted, w, h)
	px := make([]u32, side * side, allocator)
	x0, y0 := (side - w) / 2, (side - h) / 2
	for y in 0 ..< h {
		for x in 0 ..< w {
			o := (y * w + x) * 3
			px[(y0 + y) * side + x0 + x] = 0xff000000 | u32(fitted[o]) << 16 | u32(fitted[o + 1]) << 8 | u32(fitted[o + 2])
		}
	}
	return px
}

// Fetch url into out with curl: its HTTP status says what it got.
@(private = "file")
curl_fetch :: proc(url, out: string) -> Cover_Got {
	_, stdout, _, err := os.process_exec({command = {"curl", "-sL", "--connect-timeout", "10", "--max-time", "60", "-o", out, "-w", "%{http_code}", url}}, context.temp_allocator)
	if err != nil {
		return .No_Tool
	}
	switch string(stdout) {
	case "200":
		return .Got
	case "404":
		return .Missing
	}
	return .Failed
}
