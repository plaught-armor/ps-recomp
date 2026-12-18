#+build !wasi
// Cover art: each game's box front, from libretro-thumbnails
// (https://github.com/libretro-thumbnails), shown on a game's grid item when
// it has no save icon.
//
// A cover is <repo>/master/Named_Boxarts/<name>.png on raw.githubusercontent.com,
// repo Sony_-_PlayStation or Sony_-_PlayStation_2, name a Redump name with
// each of &*/:`<>?\| and '"' made '_', as the repositories name their files.
// The names asked, in order, until one is there:
//
// 1. the game's first disc's file name (no extension, no " (Disc N)" tag);
// 2. that name with the serial's region after its title (cover_region_name);
// 3. the name Redump gives the serial, from libretro-database's Redump dat
//    for the system, as it is and without its " (Disc N)" tag;
// 4. names 1 and 2 with " (Disc 1)" after them, as the repositories name a
//    set's first disc;
// 5. the closest name in the repository's Named_Boxarts listing (GitHub's
//    git trees API) with the same title before its first " (", logged.
//
// A cover the repository keeps as a link to another game's is a git symlink,
// which the raw server sends as the target's file name: that name is fetched
// in its place, once.
//
// One thread fetches the covers the data directory lacks, one game at a
// time, by running curl, so the launcher never waits on the network. It
// decodes each PNG once and keeps it shrunk to fit a COVER_BOX square, as
// <data>/covers/<id>.ppm (id: the game's first disc's), so a start reads
// small pictures and decodes no PNG. A game none of whose names is there
// (404) leaves <id>.miss holding MISS_MARK and is not asked for again; any
// other failure leaves nothing, so a later start asks again. The dat and
// the listing are fetched only when a game gets as far as needing them,
// kept as <data>/covers/<repo>.dat and <repo>.names (one name a line), and
// fetched again only when the kept one does not have what a game needs,
// once a start.
//
// The same thread fetches a PS2 game's save icon from ps2iodb
// (icon_db.odin) when its icon_dir has none, after its cover: the folder
// icon_db_pick finds for the game's name (then for the name the dat gives
// its serial) in the repository's listing, kept as
// <data>/covers/ps2iodb.names (one folder a line) and fetched again as the
// others are. A game with no folder there leaves <id>.icon.miss holding
// MISS_MARK. No curl: no covers and no icons, one line on stderr. The
// "Download covers" setting (core .Covers, "0" off) stops new fetches;
// covers and icons already kept still show.
package play

import "core:fmt"
import "core:image"
import "core:image/png"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "ps:core"

// A kept cover fits a COVER_BOX square: as large as the largest grid item
// draws a case's front, so the front is shrunk from it, never grown.
COVER_BOX :: 512

// A kept cover's file: <id> then this. Covers kept at an older, smaller
// box (<id>.ppm) are not read: each is fetched again at this one.
COVER_EXT :: ".512.ppm"

// Where covers are fetched from: each repository's directory is
// <cover_base>/<repo>. Tests point it at their own files.
cover_base := "https://raw.githubusercontent.com/libretro-thumbnails"

// Where the Redump dats are fetched from: <cover_dat_base>/<system's dat
// name>. Tests point it at their own files.
cover_dat_base := "https://raw.githubusercontent.com/libretro/libretro-database/master/metadat/redump"

// Where the repositories' listings are fetched from: a repository's
// Named_Boxarts listing is <cover_list_base>/<repo>/git/trees/master:Named_Boxarts.
// Tests point it at their own files.
cover_list_base := "https://api.github.com/repos/libretro-thumbnails"

// What a miss record holds. One without it (an older one, from before the
// dat and listing were asked) is asked again.
MISS_MARK :: "2"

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

// What the fetch thread gets a game: its cover, its icon from ps2iodb, its
// icon from its own disc (disc_icon.odin).
@(private = "file")
Cover_Want :: enum u8 {
	Cover,
	Icon,
	Disc,
}

// The fetch threads (a fetch waits on the network, not the CPU: several
// at once fill a cold start's grid several times faster).
COVER_THREADS :: 6

// The fetch threads and their work: games' ids, systems, plain cover names
// (cover_name), serials, disc image paths and wants, heap allocated, freed
// when the threads are joined, the selected game's first. Each thread takes
// the next game (next) and does its wants in turn. index holds each
// system's dat and listings (0 PS1, 1 PS2) once a game needs them, shared
// by the threads, freed by the last to end. got counts covers and icons
// kept so far, live the threads still running, stop asks each to end after
// its current fetch, offline is set once a fetch finds no curl.
@(private = "file")
Cover_Worker :: struct {
	threads: [COVER_THREADS]^thread.Thread,
	dir:     string,
	ids:     []string,
	systems: []string,
	names:   []string,
	serials: []string,
	paths:   []string,
	wants:   []bit_set[Cover_Want],
	index:   [2]Cover_Index,
	next:    int,
	got:     int,
	live:    int,
	stop:    bool,
	offline: bool,
}

// One system's look-up files: its Redump dat, its Named_Boxarts listing (a
// name a line) and, for PS2, ps2iodb's listing (a folder a line), nil until
// a game needs them; fresh when fetched this start, so not fetched again.
// lock is held while a thread reads, fetches or looks in them, so each is
// fetched once however many threads need it.
@(private = "file")
Cover_Index :: struct {
	lock:  sync.Mutex,
	files: [Cover_File][]u8,
	fresh: [Cover_File]bool,
}

// The look-up files of the index, each a file of the data directory's
// covers folder: named for the system's repository, or ps2iodb.names.
@(private = "file")
Cover_File :: enum {
	Dat,
	Names,
	Icons,
}

// A game's record of no icon in ps2iodb: <data>/covers/<id> then this.
ICON_MISS :: ".icon.miss"

@(private = "file")
worker: Cover_Worker

// A disc image's cover name: its file name without extension and without
// a " (Disc N)" tag, each character libretro-thumbnails cannot name a file
// with made '_'.
cover_name :: proc(path: string, allocator := context.allocator) -> string {
	return cover_title_name(filepath.stem(filepath.base(path)), true, allocator)
}

// A Redump name as libretro-thumbnails names its file: each character it
// cannot name a file with made '_', spaces at either end cut, and its
// " (Disc N)" tags left out when strip.
cover_title_name :: proc(name: string, strip: bool, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(name), allocator)
	for i := 0; i < len(name); i += 1 {
		if n := disc_tag(name[i:]); strip && n > 0 {
			i += n - 1
			continue
		}
		c := name[i]
		strings.write_byte(&b, '_' if strings.index_byte("&*/:`<>?\\|\"", c) >= 0 else c)
	}
	s := strings.to_string(b)
	trimmed := strings.trim_space(s)
	if len(trimmed) == len(s) {
		return s
	}
	out := strings.clone(trimmed, allocator)
	strings.builder_destroy(&b)
	return out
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
	return fmt.aprintf("%s/%s/master/Named_Boxarts/%s.png", cover_base, cover_repo(system), url_encode(name, context.temp_allocator), allocator = allocator)
}

// The libretro-thumbnails repository of system ("ps1" or "ps2").
@(private = "file")
cover_repo :: proc(system: string) -> string {
	return "Sony_-_PlayStation_2" if system == "ps2" else "Sony_-_PlayStation"
}

// The name of the game the Redump dat dat gives serial: the first game
// block with a serial line exactly serial; "" when none has it.
cover_dat_name :: proc(dat: []u8, serial: string) -> string {
	if serial == "" {
		return ""
	}
	s := string(dat)
	at := strings.index(s, fmt.tprintf("serial \"%s\"", serial))
	if at < 0 {
		return ""
	}
	start := strings.last_index(s[:at], "game (")
	if start < 0 {
		return ""
	}
	n := strings.index(s[start:at], "name \"")
	if n < 0 {
		return ""
	}
	rest := s[start + n + len("name \""):at]
	end := strings.index_byte(rest, '"')
	return rest[:end] if end >= 0 else ""
}

// The paths in a GitHub git trees answer (JSON) that start with prefix and
// end with suffix, without them, one a line: by default the names of its
// .png files. A path with an escape in it is left out (the repositories
// make '"' and '\' '_'), and so is one with a '/' left.
cover_list_names :: proc(json: []u8, prefix := "", suffix := ".png", allocator := context.allocator) -> []u8 {
	b := strings.builder_make(0, len(json) / 8, allocator)
	s := string(json)
	for {
		at := strings.index(s, "\"path\":")
		if at < 0 {
			break
		}
		s = strings.trim_left(s[at + len("\"path\":"):], " \t\r\n")
		if !strings.has_prefix(s, "\"") {
			continue
		}
		s = s[1:]
		end := strings.index_byte(s, '"')
		if end < 0 {
			break
		}
		name := s[:end]
		s = s[end + 1:]
		if len(name) <= len(prefix) + len(suffix) || !strings.has_prefix(name, prefix) || !strings.has_suffix(name, suffix) {
			continue
		}
		name = name[len(prefix):len(name) - len(suffix)]
		if strings.index_byte(name, '\\') < 0 && strings.index_byte(name, '/') < 0 {
			strings.write_string(&b, name)
			strings.write_byte(&b, '\n')
		}
	}
	return b.buf[:]
}

// The name in names (one a line) closest to the game named title with
// serial: one with the same title before its first " (", case aside; of
// those, one with the serial's region, then one that is no set's later
// disc, then one that is no demo or test disc, then the shortest. "" when
// none has the title.
cover_list_pick :: proc(names, title, serial: string) -> string {
	lead := cover_lead(title)
	if lead == "" {
		return ""
	}
	region := serial_region(serial)
	best, best_score := "", min(int)
	rest := names
	for line in strings.split_lines_iterator(&rest) {
		if !strings.equal_fold(cover_lead(line), lead) {
			continue
		}
		score := 0
		if region != "" && strings.contains(line, region) {
			score += 4
		}
		if at := strings.index(line, " (Disc "); at >= 0 && !strings.has_prefix(line[at:], " (Disc 1)") {
			score -= 8
		}
		for word in ([?]string{"Demo", "Beta", "Proto", "Taikenban", "Kiosk", "Preview", "Trial"}) {
			if strings.contains(line, word) {
				score -= 2
				break
			}
		}
		if score > best_score || (score == best_score && len(line) < len(best)) {
			best, best_score = line, score
		}
	}
	return best
}

// name's title: the part before its first " (", spaces cut.
@(private)
cover_lead :: proc(name: string) -> string {
	cut := strings.index(name, " (")
	return strings.trim_space(name[:cut if cut >= 0 else len(name)])
}

// s with every byte but A-Z a-z 0-9 - . _ ~ written %XX.
@(private)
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

// Start fetching the covers and icons of games that have neither one kept
// nor a miss record, unless the last fetch is still running: from the
// network only when covers are on, from each game's own disc always. No
// icon is fetched for a game whose icons (game_icon's, by games) say it has
// its own save. The games from first on are fetched first, then the ones
// before it: the selected game's screen fills first.
covers_start :: proc(data: string, games: []Game, discs: []Library_Disc, global: core.Settings, icons: []Save_Icon = nil, first := 0) {
	if worker.threads[0] != nil {
		if covers_busy() {
			return
		}
		covers_wait()
	}
	on := covers_on(global)
	ids := make([dynamic]string)
	systems := make([dynamic]string)
	names := make([dynamic]string)
	serials := make([dynamic]string)
	paths := make([dynamic]string)
	wants := make([dynamic]bit_set[Cover_Want])
	missed :: proc(data, id, ext: string) -> bool {
		mark, err := os.read_entire_file(cover_path(data, id, ext), context.temp_allocator)
		return err == nil && string(mark) == MISS_MARK
	}
	for k in 0 ..< len(games) {
		i := (clamp(first, 0, len(games) - 1) + k) % len(games)
		g := games[i]
		id := cover_id(g, discs)
		want: bit_set[Cover_Want]
		if on && !cover_kept(data, id) && !missed(data, id, ".miss") {
			want += {.Cover}
		}
		saved := i < len(icons) && icons[i].saved
		if (g.system == "ps1" || g.system == "ps2") && !saved && !icon_kept(data, id) {
			if on && g.system == "ps2" && !missed(data, id, ICON_MISS) {
				want += {.Icon}
			}
			if !missed(data, id, DISC_MISS) {
				want += {.Disc}
			}
		}
		if want == {} {
			continue
		}
		d := discs[g.discs[0]]
		append(&ids, strings.clone(id))
		append(&systems, strings.clone(d.info[.System]))
		append(&names, cover_name(image_name(d.info[.Path])))
		append(&serials, strings.clone(d.info[.Serial]))
		append(&paths, strings.clone(d.info[.Path]))
		append(&wants, want)
	}
	if len(ids) == 0 {
		free_strings(ids[:], systems[:], names[:], serials[:], paths[:])
		delete(wants)
		return
	}
	dir, _ := filepath.join({data, "covers"})
	if err := core.make_dir_all(dir); err != nil && !(err == .Exist && os.is_dir(dir)) {
		fmt.eprintln("play: cannot make", dir)
		delete(dir)
		free_strings(ids[:], systems[:], names[:], serials[:], paths[:])
		delete(wants)
		return
	}
	worker.dir, worker.ids, worker.systems, worker.names, worker.serials, worker.paths, worker.wants = dir, ids[:], systems[:], names[:], serials[:], paths[:], wants[:]
	sync.atomic_store(&worker.stop, false)
	sync.atomic_store(&worker.offline, false)
	sync.atomic_store(&worker.next, 0)
	n := min(COVER_THREADS, len(ids))
	sync.atomic_store(&worker.live, n)
	for t in 0 ..< n {
		worker.threads[t] = thread.create_and_start_with_data(&worker, cover_work)
	}
}

// Whether the "Download covers" setting (all discs' settings, or the
// environment) leaves fetching on.
@(private = "file")
covers_on :: proc(global: core.Settings) -> bool {
	value, _ := core.settings_resolve({}, global)
	return value[.Covers] != "0"
}

// Whether a fetch thread is running.
covers_busy :: proc() -> bool {
	return sync.atomic_load(&worker.live) > 0
}

// How many covers the fetch threads have kept since the program started.
covers_got :: proc() -> int {
	return sync.atomic_load(&worker.got)
}

// Ask the fetch threads to end after their current fetches, without
// waiting.
covers_stop :: proc() {
	sync.atomic_store(&worker.stop, true)
}

// Wait for the fetch threads to end and free their work.
covers_wait :: proc() {
	if worker.threads[0] == nil {
		return
	}
	for &t in worker.threads {
		if t != nil {
			thread.destroy(t)
			t = nil
		}
	}
	free_strings(worker.ids, worker.systems, worker.names, worker.serials, worker.paths)
	delete(worker.wants)
	delete(worker.dir)
	worker.dir = ""
	worker.ids, worker.systems, worker.names, worker.serials, worker.paths, worker.wants = nil, nil, nil, nil, nil, nil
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

// A fetch thread: the next game's cover, then its icon from ps2iodb, then,
// when that found none, its icon from its disc, in turn, until no game is
// left. With no curl, the discs are still read. The last thread to end
// frees the index.
@(private = "file")
cover_work :: proc(p: rawptr) {
	w := (^Cover_Worker)(p)
	defer if sync.atomic_sub(&w.live, 1) == 1 {
		for &x in w.index {
			for b in x.files {
				delete(b)
			}
			x = {}
		}
	}
	games: for {
		i := sync.atomic_add(&w.next, 1)
		if i >= len(w.ids) {
			break
		}
		for want in w.wants[i] {
			if sync.atomic_load(&w.stop) {
				break games
			}
			got: Cover_Got
			switch want {
			case .Cover, .Icon:
				if sync.atomic_load(&w.offline) {
					continue
				}
				got = cover_get(w, i) if want == .Cover else icon_get(w, i)
			case .Disc:
				if icon_kept(filepath.dir(w.dir), w.ids[i]) {
					continue
				}
				got = disc_get(w, i)
			}
			free_all(context.temp_allocator)
			if got == .No_Tool {
				if _, swapped := sync.atomic_compare_exchange_strong(&w.offline, false, true); swapped {
					fmt.eprintln("play: no curl to fetch cover art with")
				}
			}
			if got == .Got {
				sync.atomic_add(&w.got, 1)
			}
		}
	}
}

// Keep game i of the work's icon from its disc image (disc_icon_get);
// record its miss as <id>.disc.miss when the disc has none.
@(private = "file")
disc_get :: proc(work: ^Cover_Worker, i: int) -> Cover_Got {
	miss := cover_path(filepath.dir(work.dir), work.ids[i], DISC_MISS)
	got := disc_icon_get(filepath.dir(work.dir), work.paths[i], work.ids[i], work.systems[i])
	if got == .Missing {
		_ = os.write_entire_file(miss, transmute([]u8)string(MISS_MARK))
	}
	return got
}

// Fetch game i of the work's icon from ps2iodb into its icon_dir, from the
// folder icon_db_pick finds for its name, else for the name the dat gives
// its serial; record its miss as <id>.icon.miss when there is none or it
// does not convert. A fetch that fails another way leaves no record.
@(private = "file")
icon_get :: proc(work: ^Cover_Worker, i: int) -> Cover_Got {
	dir, id, plain, serial := work.dir, work.ids[i], work.names[i], work.serials[i]
	part, _ := filepath.join({dir, strings.concatenate({id, ".icon.part"}, context.temp_allocator)}, context.temp_allocator)
	defer os.remove(part)
	miss, _ := filepath.join({dir, strings.concatenate({id, ICON_MISS}, context.temp_allocator)}, context.temp_allocator)
	pick :: proc(slugs, title, _: string) -> string {return icon_db_pick(slugs, title)}
	slug := cover_index_find(work, "ps2", .Icons, plain, "", pick)
	if slug == "" {
		if dat := cover_index_name(work, "ps2", serial); dat != "" {
			slug = cover_index_find(work, "ps2", .Icons, dat, "", pick)
		}
	}
	got := Cover_Got.Missing
	if slug != "" {
		got = icon_db_get(filepath.dir(dir), part, id, slug)
	}
	if got == .Missing {
		_ = os.write_entire_file(miss, transmute([]u8)string(MISS_MARK))
	} else if got == .Got {
		_ = os.remove(miss)
	}
	return got
}

// Fetch game i of the work's cover into its folder as <id>.ppm, asking its
// names in the order the file's doc gives until one is there; record its
// miss as <id>.miss when none is. A fetch that fails another way ends the
// asking and leaves no record.
@(private = "file")
cover_get :: proc(work: ^Cover_Worker, i: int) -> Cover_Got {
	dir, id, system, plain, serial := work.dir, work.ids[i], work.systems[i], work.names[i], work.serials[i]
	part, _ := filepath.join({dir, strings.concatenate({id, ".part"}, context.temp_allocator)}, context.temp_allocator)
	defer os.remove(part)
	miss, _ := filepath.join({dir, strings.concatenate({id, ".miss"}, context.temp_allocator)}, context.temp_allocator)
	region := cover_region_name(plain, serial, context.temp_allocator)
	asked := make([dynamic]string, 0, 8, context.temp_allocator)
	body: []u8
	got := Cover_Got.Missing
	found := ""
	stages: for stage in 0 ..< 4 {
		names: [2]string
		switch stage {
		case 0:
			names = {plain, region}
		case 1:
			if dat := cover_index_name(work, system, serial); dat != "" {
				names = {cover_title_name(dat, false, context.temp_allocator), cover_title_name(dat, true, context.temp_allocator)}
			}
		case 2:
			if plain != "" {
				names = {fmt.tprintf("%s (Disc 1)", plain), fmt.tprintf("%s (Disc 1)", region) if region != "" else ""}
			}
		case 3:
			names[0] = cover_index_pick(work, id, system, plain, serial)
		}
		for name in names {
			if name == "" || slice.contains(asked[:], name) {
				continue
			}
			append(&asked, name)
			body, got = cover_png(cover_url(system, name, context.temp_allocator), part)
			if got != .Missing {
				found = name
				break stages
			}
		}
	}
	if got == .Got {
		if found != plain {
			fmt.eprintfln("play: cover for %s found as %q", id, found)
		}
		w, h, rgb, sw, sh, ok := png_fit(body, COVER_BOX)
		if !ok {
			got = .Missing
		} else {
			// The source's own size: a small one draws a soft front.
			fmt.eprintfln("play: cover for %s is %dx%d", id, sw, sh)
			out, _ := filepath.join({dir, strings.concatenate({id, COVER_EXT}, context.temp_allocator)}, context.temp_allocator)
			tmp := strings.concatenate({out, ".tmp"}, context.temp_allocator)
			if os.write_entire_file(tmp, core.ppm_encode(w, h, rgb)) != nil || os.rename(tmp, out) != nil {
				_ = os.remove(tmp)
				return .Failed
			}
			// An older miss record for it is now wrong.
			_ = os.remove(miss)
			return .Got
		}
	}
	if got == .Missing {
		_ = os.write_entire_file(miss, transmute([]u8)string(MISS_MARK))
	}
	return got
}

// The name the system's Redump dat gives serial (cover_index_find); "" when
// the dat does not have it.
@(private = "file")
cover_index_name :: proc(work: ^Cover_Worker, system, serial: string) -> string {
	if serial == "" {
		return ""
	}
	find :: proc(dat, _, serial: string) -> string {return cover_dat_name(transmute([]u8)dat, serial)}
	return cover_index_find(work, system, .Dat, "", serial, find)
}

// The closest name to plain in the system's Named_Boxarts listing
// (cover_list_pick, cover_index_find), logged with the game's id; "" when
// the listing has none.
@(private = "file")
cover_index_pick :: proc(work: ^Cover_Worker, id, system, plain, serial: string) -> string {
	pick := cover_index_find(work, system, .Names, plain, serial, cover_list_pick)
	if pick != "" {
		fmt.eprintfln("play: cover for %s: closest listed name to %q is %q", id, plain, pick)
	}
	return pick
}

// What find finds for name and serial in the system's look-up file, read
// from the kept file, fetched when there is none or the kept one has no
// match (once a start); "" when the file has none. The index is the
// threads' own, so the answer is a copy in the temp allocator.
@(private = "file")
cover_index_find :: proc(work: ^Cover_Worker, system: string, file: Cover_File, name, serial: string, find: proc(body, name, serial: string) -> string) -> string {
	x := &work.index[1 if system == "ps2" else 0]
	sync.mutex_lock(&x.lock)
	defer sync.mutex_unlock(&x.lock)
	if x.files[file] == nil {
		x.files[file] = cover_index_read(work.dir, system, file)
	}
	found := find(string(x.files[file]), name, serial)
	if found == "" && !x.fresh[file] {
		x.fresh[file] = true
		if fresh := cover_index_fetch(work.dir, system, file); fresh != nil {
			delete(x.files[file])
			x.files[file] = fresh
			found = find(string(x.files[file]), name, serial)
		}
	}
	return strings.clone(found, context.temp_allocator)
}

// <dir>/<repo>.dat or <repo>.names for system, or <dir>/ps2iodb.names.
@(private = "file")
cover_index_path :: proc(dir, system: string, file: Cover_File) -> string {
	base: string
	switch file {
	case .Dat:
		base = strings.concatenate({cover_repo(system), ".dat"}, context.temp_allocator)
	case .Names:
		base = strings.concatenate({cover_repo(system), ".names"}, context.temp_allocator)
	case .Icons:
		base = "ps2iodb.names"
	}
	p, _ := filepath.join({dir, base}, context.temp_allocator)
	return p
}

// The kept look-up file, heap allocated; nil when there is none.
@(private = "file")
cover_index_read :: proc(dir, system: string, file: Cover_File) -> []u8 {
	body, err := os.read_entire_file(cover_index_path(dir, system, file), context.allocator)
	return body if err == nil else nil
}

// Fetch the look-up file and keep it (a listing as cover_list_names makes
// it): its body, heap allocated; nil when the fetch fails.
@(private = "file")
cover_index_fetch :: proc(dir, system: string, file: Cover_File) -> []u8 {
	path := cover_index_path(dir, system, file)
	part := strings.concatenate({path, ".part"}, context.temp_allocator)
	defer os.remove(part)
	url: string
	switch file {
	case .Dat:
		url = fmt.tprintf("%s/%s.dat", cover_dat_base, url_encode("Sony - PlayStation 2" if system == "ps2" else "Sony - PlayStation", context.temp_allocator))
	case .Names:
		url = fmt.tprintf("%s/%s/git/trees/master:Named_Boxarts", cover_list_base, cover_repo(system))
	case .Icons:
		url = icon_db_list
	}
	if cover_fetch(url, part) != .Got {
		return nil
	}
	body, err := os.read_entire_file(part, context.allocator)
	if err != nil {
		return nil
	}
	switch file {
	case .Dat:
	case .Names:
		names := cover_list_names(body)
		delete(body)
		body = names
	case .Icons:
		names := cover_list_names(body, ICON_DB_PREFIX, ICON_DB_SYS)
		delete(body)
		body = names
	}
	if os.write_entire_file(path, body) != nil {
		fmt.eprintln("play: cannot keep", path)
	}
	return body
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
// when it fits), as RGB888 in the temp allocator, and its own size sw x
// sh. Not ok for another depth or one that does not decode.
@(private = "file")
png_fit :: proc(data: []u8, box: int) -> (w, h: int, rgb: []u8, sw, sh: int, ok: bool) {
	img, err := png.load_from_bytes(data, {.alpha_drop_if_present}, context.temp_allocator)
	if err != nil || img.depth != 8 || (img.channels != 1 && img.channels != 3) || img.width <= 0 || img.height <= 0 {
		return
	}
	defer image.destroy(img, context.temp_allocator)
	w, h = fit(img.width, img.height, box)
	rgb = make([]u8, w * h * 3, context.temp_allocator)
	shrink(image_bytes(img), img.width, img.height, img.channels, rgb, w, h)
	return w, h, rgb, img.width, img.height, true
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

// Whether game id has a kept cover.
cover_kept :: proc(data, id: string) -> bool {
	return os.exists(cover_path(data, id, COVER_EXT))
}

// Game id's kept cover, w x h RGB888 in the temp allocator; not ok
// without one.
cover_read :: proc(data, id: string) -> (w, h: int, rgb: []u8, ok: bool) {
	file, err := os.read_entire_file(cover_path(data, id, COVER_EXT), context.temp_allocator)
	if err != nil {
		return
	}
	w, h, rgb, ok = core.ppm_parse(file)
	if !ok || w <= 0 || h <= 0 || len(rgb) < w * h * 3 {
		return 0, 0, nil, false
	}
	return w, h, rgb, true
}

// A sw x sh RGB888 cover made w x h, each pixel the average of its box (a
// grown one's pixels repeated), opaque ARGB in allocator.
cover_fit :: proc(rgb: []u8, sw, sh, w, h: int, allocator := context.allocator) -> []u32 {
	fitted := make([]u8, w * h * 3, context.temp_allocator)
	shrink(rgb, sw, sh, 3, fitted, w, h)
	px := make([]u32, w * h, allocator)
	for &p, i in px {
		p = 0xff000000 | u32(fitted[3 * i]) << 16 | u32(fitted[3 * i + 1]) << 8 | u32(fitted[3 * i + 2])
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

// The pixels of a loaded image.
image_bytes :: proc(img: ^image.Image) -> []u8 {
	return img.pixels[:]
}
