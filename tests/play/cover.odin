package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "ps:core"
import "ps:play"

// The fetches the fake fetcher was asked for.
fetches: int

// A fetcher with no network: a file:// URL, its %XX undone, is copied to
// out when it is there and missing when not; a name with "Fail" in it
// fails.
fake_fetch :: proc(url, out: string) -> play.Cover_Got {
	fetches += 1
	if !strings.has_prefix(url, "file://") {
		return .Failed
	}
	path := url[len("file://"):]
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(path); i += 1 {
		if path[i] == '%' && i + 2 < len(path) {
			v := 0
			for c in transmute([]u8)path[i + 1:i + 3] {
				v = v * 16 + int(c - '0' if c <= '9' else c - 'A' + 10)
			}
			strings.write_byte(&b, u8(v))
			i += 2
		} else {
			strings.write_byte(&b, path[i])
		}
	}
	file := strings.to_string(b)
	if strings.contains(file, "Fail") {
		return .Failed
	}
	body, err := os.read_entire_file(file, context.temp_allocator)
	if err != nil {
		return .Missing
	}
	if os.write_entire_file(out, body) != nil {
		return .Failed
	}
	return .Got
}

// Cover art. Names: the file name without its extension and " (Disc N)"
// tag, the characters libretro swaps made '_', the URL %-encoded under the
// system's repository; a serial's name from a Redump dat; the closest name
// in a repository listing. The fetch (a fake one, from a file:// repository,
// dat and listing): a cover kept as <id>COVER_EXT within COVER_BOX, a
// symlink followed, a cover found under the region, dat, Disc 1 and listed
// names in turn, the dat and listing fetched once and kept, a 404 under
// every name kept as <id>.miss and not asked again (an older, empty miss
// asked again), a failure leaving nothing and asked again, the setting off
// asking for nothing. Order: a save icon
// before the cover, the cover before the title; a game with no cover shows
// its title in its grid item.
test_covers :: proc() {
	name :: "covers"
	for c in ([?][2]string {
			{"/g/Final Fantasy VII (USA) (Disc 2).cue", "Final Fantasy VII (USA)"},
			{"Ratchet & Clank: Up Your Arsenal (USA).iso", "Ratchet _ Clank_ Up Your Arsenal (USA)"},
			{"a*`<>?|\"b.chd", "a_______b"},
			{"Xenogears (USA) (disc 12) (Rev 1).bin", "Xenogears (USA) (Rev 1)"},
			{"Odd (Disc X) (Disc).iso", "Odd (Disc X) (Disc)"},
		}) {
		got := play.cover_name(c[0], context.temp_allocator)
		check(name, got == c[1], fmt.tprintf("name of %q: %q", c[0], got))
	}
	for c in ([?][3]string {
			{"Breath of Fire IV", "SLUS-01324", "Breath of Fire IV (USA)"},
			{"Jak and Daxter - The Precursor Legacy ", "SCUS-97124", "Jak and Daxter - The Precursor Legacy (USA)"},
			{"God Hand (En,Fr)", "SLES-54490", "God Hand (Europe) (En,Fr)"},
			{"Final Fantasy X (USA)", "SLUS-20312", ""},
			{"Final Fantasy X (USA, Canada)", "SLUS-20312", ""},
			{"Homebrew", "HBRW-00001", ""},
		}) {
		got := play.cover_region_name(c[0], c[1], context.temp_allocator)
		check(name, got == c[2], fmt.tprintf("region name of %q %s: %q", c[0], c[1], got))
	}
	url := play.cover_url("ps2", "Ratchet _ Clank (USA)", context.temp_allocator)
	check(name, url == fmt.tprintf("%s/Sony_-_PlayStation_2/master/Named_Boxarts/Ratchet%%20_%%20Clank%%20%%28USA%%29.png", play.cover_base), fmt.tprint("ps2 url:", url))
	url = play.cover_url("ps1", "A~b.c-d", context.temp_allocator)
	check(name, url == fmt.tprintf("%s/Sony_-_PlayStation/master/Named_Boxarts/A~b.c-d.png", play.cover_base), fmt.tprint("ps1 url:", url))

	// A repository of two covers, one of them a symlink to the other.
	repo, _ := filepath.join({tmp, "covers_repo", "Sony_-_PlayStation_2", "master", "Named_Boxarts"}, context.temp_allocator)
	if os.make_directory_all(repo) != nil {
		check(name, false, "cannot make the repository")
		return
	}
	// 200 x 100, red, then a blue column on the right.
	W_ :: 200
	H_ :: 100
	pix := make([]u8, W_ * H_ * 3, context.temp_allocator)
	for i in 0 ..< W_ * H_ {
		pix[3 * i] = 0xff
		if i % W_ >= W_ - 10 {
			pix[3 * i], pix[3 * i + 2] = 0, 0xff
		}
	}
	file := proc(dir, base: string) -> string {
		p, _ := filepath.join({dir, base}, context.temp_allocator)
		return p
	}
	ok := core.png_write(file(repo, "Wide (USA).png"), pix, W_, H_, 3)
	link := transmute([]u8)string("Wide (USA).png")
	ok = ok && os.write_entire_file(file(repo, "Wide (Europe).png"), link) == nil
	ok = ok && os.write_entire_file(file(repo, "Dat Name (USA, Canada).png"), link) == nil
	ok = ok && os.write_entire_file(file(repo, "Set (USA) (Disc 1).png"), link) == nil
	ok = ok && os.write_entire_file(file(repo, "Listed Game (USA) (Rev 2).png"), link) == nil
	// The Redump dat and the repository's listing.
	dat_dir, _ := filepath.join({tmp, "covers_dat"}, context.temp_allocator)
	list_dir, _ := filepath.join({tmp, "covers_list", "Sony_-_PlayStation_2", "git", "trees"}, context.temp_allocator)
	ok = ok && os.make_directory_all(dat_dir) == nil && os.make_directory_all(list_dir) == nil
	dat := "clrmamepro (\n\tname \"Sony - PlayStation 2\"\n)\n\ngame (\n\tname \"Dat Name (USA, Canada)\"\n\tserial \"SLUS-7\"\n\trom ( name \"Dat Name (USA, Canada).iso\" serial \"SLUS-7\" )\n)\n"
	ok = ok && os.write_entire_file(file(dat_dir, "Sony - PlayStation 2.dat"), transmute([]u8)dat) == nil
	listing := `{"tree":[{"path":"Listed Game (Japan).png"},{"path":"Listed Game (USA) (Disc 2).png"},{"path":"Listed Game (USA) (Rev 2).png"},{"path":"Wide (USA).png"}],"truncated":false}`
	ok = ok && os.write_entire_file(file(list_dir, "master:Named_Boxarts"), transmute([]u8)listing) == nil
	check(name, ok, "the repository's files")

	// The look-ups on their own.
	check(name, play.cover_dat_name(transmute([]u8)dat, "SLUS-7") == "Dat Name (USA, Canada)", "dat name by serial")
	check(name, play.cover_dat_name(transmute([]u8)dat, "SLUS-") == "" && play.cover_dat_name(transmute([]u8)dat, "") == "", "dat: a serial's start or none is no match")
	pretty := "{\n  \"tree\": [\n    {\n      \"path\": \"A (USA).png\",\n      \"mode\": \"100644\"\n    },\n    {\n      \"path\": \"Q \\\"x\\\".png\"\n    },\n    {\n      \"path\": \"notes.txt\"\n    }\n  ]\n}"
	names := string(play.cover_list_names(transmute([]u8)pretty, context.temp_allocator))
	check(name, names == "A (USA)\n", fmt.tprintf("listing names: %q", names))
	for c in ([?][3]string {
			{"Listed Game", "SLUS-9", "Listed Game (USA) (Rev 2)"},
			{"Listed Game", "SLPM-9", "Listed Game (Japan)"},
			{"listed game (Europe)", "SLES-9", "Listed Game (Japan)"},
			{"Listed", "SLUS-9", ""},
		}) {
		got := play.cover_list_pick("Listed Game (Japan)\nListed Game (USA) (Disc 2)\nListed Game (USA) (Rev 2)\nListed Game (USA) (Demo)\n", c[0], c[1])
		check(name, got == c[2], fmt.tprintf("listing pick for %q %s: %q", c[0], c[1], got))
	}

	data, _ := filepath.join({tmp, "cover_data"}, context.temp_allocator)
	// SLUS-5 has its cover only under its serial's region; SLES-6 has none
	// under any name; SLUS-7 only under its dat name, SLUS-8 only as a
	// set's first disc under its region, SLUS-9 only under a listed name.
	discs := [?]play.Library_Disc{{id = "SLUS-1"}, {id = "SLES-2"}, {id = "SLUS-3"}, {id = "SLUS-4"}, {id = "SLUS-5"}, {id = "SLES-6"}, {id = "SLUS-7"}, {id = "SLUS-8"}, {id = "SLUS-9"}}
	paths := [?]string{"/d/Wide (USA).iso", "/d/Wide (Europe).iso", "/d/Nope (USA).iso", "/d/Fail (USA).iso", "/d/Wide.iso", "/d/Nope.iso", "/d/Something.iso", "/d/Set (Disc 1).iso", "/d/Listed Game.iso"}
	games := make([]play.Game, len(discs), context.temp_allocator)
	for &d, i in discs {
		d.info[.System], d.info[.Path], d.info[.Serial] = "ps2", paths[i], d.id
		games[i] = {title = fmt.tprint("Game", i), system = "ps2", discs = slice.clone([]int{i}, context.temp_allocator)}
	}
	covers, _ := filepath.join({data, "covers"}, context.temp_allocator)
	exists := proc(dir, id, ext: string) -> bool {return os.exists(fmt.tprintf("%s/%s%s", dir, id, ext))}

	// SLUS-7 starts with an older, empty miss record, which its cover replaces.
	_ = os.make_directory(covers)
	_ = os.write_entire_file(file(covers, "SLUS-7.miss"), nil)
	fetches = 0
	play.covers_start(data, games, discs[:], {})
	play.covers_wait()
	// SLUS-1 1, SLES-2 2 (the symlink), SLUS-3 4 (its name, its Disc 1
	// name, then the dat and the listing, fetched once for all), SLUS-4 1,
	// SLUS-5 2, SLES-6 4 (4 names), SLUS-7 4 (2 names, the dat name and its
	// symlink), SLUS-8 5 (4 names, a symlink), SLUS-9 6 (4 names, the
	// listed name and its symlink).
	check(name, fetches == 29, fmt.tprint("fetches:", fetches))
	check(name, exists(covers, "SLUS-5", play.COVER_EXT) && !exists(covers, "SLUS-5", ".miss"), "a cover found under the serial's region")
	check(name, exists(covers, "SLES-6", ".miss"), "a miss under every name")
	check(name, exists(covers, "SLUS-7", play.COVER_EXT) && !exists(covers, "SLUS-7", ".miss"), "a cover found under the dat's name, its old miss gone")
	check(name, exists(covers, "SLUS-8", play.COVER_EXT), "a cover found under a set's first disc's name")
	check(name, exists(covers, "SLUS-9", play.COVER_EXT), "a cover found under the closest listed name")
	kept, _ := os.read_entire_file(file(covers, "Sony_-_PlayStation_2.names"), context.temp_allocator)
	check(name, string(kept) == "Listed Game (Japan)\nListed Game (USA) (Disc 2)\nListed Game (USA) (Rev 2)\nWide (USA)\n" && exists(covers, "Sony_-_PlayStation_2", ".dat"), fmt.tprintf("the look-ups kept: %q", kept))
	// A miss recorded before the dat and listing were asked is asked again;
	// their kept copies lack the game, so each is fetched again, once.
	_ = os.write_entire_file(file(covers, "SLES-6.miss"), nil)
	fetches = 0
	play.covers_start(data, games, discs[:], {})
	play.covers_wait()
	check(name, fetches == 7, fmt.tprint("an old miss asked again, and the failure:", fetches))
	check(name, exists(covers, "SLUS-1", play.COVER_EXT) && exists(covers, "SLES-2", play.COVER_EXT), "a cover and a symlinked one kept")
	check(name, exists(covers, "SLUS-3", ".miss") && !exists(covers, "SLUS-3", play.COVER_EXT), "a 404 kept as a miss")
	check(name, !exists(covers, "SLUS-4", ".miss") && !exists(covers, "SLUS-4", play.COVER_EXT) && !exists(covers, "SLUS-4", ".part"), "a failure leaves nothing")
	if body, err := os.read_entire_file(file(covers, "SLUS-1" + play.COVER_EXT), context.temp_allocator); err == nil {
		w, h, _, pok := core.ppm_parse(body)
		check(name, pok && w == W_ && h == H_, fmt.tprint("kept size, within the box:", w, h))
	} else {
		check(name, false, "no SLUS-1 cover")
	}
	fetches = 0
	play.covers_start(data, games, discs[:], {})
	play.covers_wait()
	check(name, fetches == 1, fmt.tprint("a start after: only the failure asked again:", fetches))
	off: core.Settings
	off.set, off.value[.Covers] = {.Covers}, "0"
	_ = os.remove(file(covers, "SLUS-3.miss"))
	fetches = 0
	play.covers_start(data, games, discs[:], off)
	play.covers_wait()
	check(name, fetches == 0, fmt.tprint("setting off:", fetches))

	// A kept cover read back and made a case's front: each pixel its box's
	// average, opaque.
	cw, ch, crgb, cok := play.cover_read(data, "SLUS-1")
	check(name, cok && cw == W_ && ch == H_, fmt.tprint("cover read:", cok, cw, ch))
	if cok {
		px := play.cover_fit(crgb, cw, ch, 20, 10, context.temp_allocator)
		check(name, len(px) == 200 && px[5 * 20 + 1] == 0xffff0000 && px[5 * 20 + 19] == 0xff0000ff, fmt.tprintf("cover front: %8x %8x", px[5 * 20 + 1], px[5 * 20 + 19]))
	}
	_, _, _, cok = play.cover_read(data, "SLUS-3")
	check(name, !cok && play.cover_kept(data, "SLUS-1") && !play.cover_kept(data, "SLUS-3"), "no cover, none read")

	// Order: a save icon beats the case; every game has a case, with its
	// cover when one is kept.
	icon := play.game_icon(data, games[0], discs[:], context.temp_allocator)
	check(name, icon.kind == .Case && icon.cover, fmt.tprint("cover icon:", icon.kind, icon.cover))
	icon = play.game_icon(data, games[2], discs[:], context.temp_allocator)
	check(name, icon.kind == .Case && !icon.cover, fmt.tprint("no cover:", icon.kind, icon.cover))
	cards, _ := filepath.join({data, "discs", discs[0].id}, context.temp_allocator)
	cards = core.disc_path(cards, .Cards, context.temp_allocator)
	games[0].system = "ps1"
	if os.make_directory_all(cards) == nil && os.write_entire_file(file(cards, "slot1.mcd"), ps1_card()) == nil {
		icon = play.game_icon(data, games[0], discs[:], context.temp_allocator)
		check(name, icon.kind == .PS1, fmt.tprint("save icon over cover:", icon.kind))
	} else {
		check(name, false, "cannot write the card")
	}
}
