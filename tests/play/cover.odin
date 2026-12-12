package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "ps:core"
import "ps:play"
import "ps:tests/discimg"

// The fetches the fake fetcher was asked for, counted atomically: the
// fetch threads ask at once.
fetches: int

// A fetcher with no network: a file:// URL, its %XX undone, is copied to
// out when it is there and missing when not; a name with "Fail" in it
// fails.
fake_fetch :: proc(url, out: string) -> play.Cover_Got {
	sync.atomic_add(&fetches, 1)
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

// Make ps2iodb's folder slug in the test's fake one: an iconsys.json whose
// list icon is 01.ico, its .obj obj and its .png, 128x128, red with a blue
// bottom row.
ps2iodb_folder :: proc(slug, obj: string) -> bool {
	dir, _ := filepath.join({tmp, "iodb", slug}, context.temp_allocator)
	if os.make_directory_all(dir) != nil {
		return false
	}
	pix := make([]u8, 128 * 128 * 3, context.temp_allocator)
	for i in 0 ..< 128 * 128 {
		pix[3 * i + (2 if i >= 127 * 128 else 0)] = 0xff
	}
	sys := `{"directory":"BASLUS-00001","normal":"01.ico","light1Dir":[0,0,1,0],"light1Col":[1,1,1,0],"ambiLightCol":[0.25,0.25,0.25,0]}`
	in_dir := proc(dir, base: string) -> string {
		p, _ := filepath.join({dir, base}, context.temp_allocator)
		return p
	}
	ok := os.write_entire_file(in_dir(dir, "iconsys.json"), transmute([]u8)sys) == nil
	ok = ok && os.write_entire_file(in_dir(dir, "01.ico.obj"), transmute([]u8)obj) == nil
	return ok && core.png_write(in_dir(dir, "01.ico.png"), pix, 128, 128, 3)
}

// ps2iodb: a title's folder name, Roman numerals as digits in a second
// try, a "-save" or "-main" folder before a shorter one; an iconsys.json
// made an icon.sys; an .obj and .png made an .ico (positions -x, -y, z in
// 4096ths, colour and alpha in 255ths, texture rows bottom up), and not
// for an .obj out of corner order or a texture of another size.
test_icon_db :: proc() {
	name :: "icon_db"
	for c in ([?][3]string {
			{"Jak II", "0", "jakii"},
			{"Jak II", "1", "jak2"},
			{"Final Fantasy X-2: Last Mission", "0", "finalfantasyx2lastmission"},
			{"Grand Theft Auto III", "1", "grandtheftauto3"},
			{"I, Robot", "1", "irobot"},
			{"Ace Combat XXXIX", "1", "acecombat39"},
		}) {
		got := play.icon_db_slug(c[0], c[1] == "1", context.temp_allocator)
		check(name, got == c[2], fmt.tprintf("slug of %q: %q", c[0], got))
	}
	slugs := "acecombat5-normalsave\nacecombat5-x\nburnout3\nburnout3takedownx\njak2\njakx\nratchet-ab\nratchet-a\nratchetandclankgoingcommando\nshadowofthecolossus\n"
	for c in ([?][2]string {
			{"Jak II (USA)", "jak2"},
			{"Jak X (USA)", "jakx"},
			{"Ace Combat 5 (USA)", "acecombat5-normalsave"},
			{"Ratchet (USA)", "ratchet-a"},
			{"Shadow of the Colossus", "shadowofthecolossus"},
			{"Shadow", ""},
			{"Burnout 3 - Takedown (USA)", "burnout3"},
			{"Ratchet & Clank - Going Commando", "ratchetandclankgoingcommando"},
			{"Jak - Combat", ""},
			{"Jak", ""},
		}) {
		got := play.icon_db_pick(slugs, c[0])
		check(name, got == c[1], fmt.tprintf("pick for %q: %q", c[0], got))
	}

	_, _, normal, sok := play.icon_db_sys(transmute([]u8)string(`{"normal":"a.ico","light1Dir":[0,0,1,0]}`))
	check(name, sok && normal == "a.ico", fmt.tprint("iconsys.json:", sok, normal))
	// The background: bgOpacity and the four corners' #rrggbb.
	_, back, _, bok := play.icon_db_sys(transmute([]u8)string(`{"normal":"a.ico","bgOpacity":128,"bgColTL":"#0d4993","bgColTR":"#0d4993","bgColBL":"#116f0a","bgColBR":"#000001"}`))
	check(name, bok && back.alpha == 128 && back.col == {0x0d4993, 0x0d4993, 0x116f0a, 0x000001}, fmt.tprint("iconsys.json background:", bok, back))
	// icon_sys_make writes it where a card's icon.sys has it, marked kept.
	sys := play.icon_sys_make(play.ICON_LIGHT_FLAT, back)
	check(name, play.icon_sys_back(sys[:]) == back && sys[play.ICON_SYS_MARK] == play.ICON_SYS_KEPT, fmt.tprint("icon.sys background:", play.icon_sys_back(sys[:])))
	_, _, _, sok = play.icon_db_sys(transmute([]u8)string(`{"normal":"../a.ico"}`))
	check(name, !sok, "iconsys.json: a path is no icon name")

	obj := "v 1 2 3 0.5 1 0 #1\nv 0 0 0 1 1 1\nv -1 0.5 0 0 0 0 #0.25\nvn 0 0 1\nvn 0 0 1\nvn 0 0 1\nvt 0 0\nvt 1 0\nvt 0 1\nf 1/1/1 2/2/2 3/3/3\n"
	if !ps2iodb_folder("unit", obj) {
		check(name, false, "cannot write the folder")
		return
	}
	pic_path, _ := filepath.join({tmp, "iodb", "unit", "01.ico.png"}, context.temp_allocator)
	pic, _ := os.read_entire_file(pic_path, context.temp_allocator)
	ico, iok := play.icon_db_ico(transmute([]u8)obj, pic, context.temp_allocator)
	s16 := proc(b: []u8, at: int) -> int {return int(i16(u16(b[at]) | u16(b[at + 1]) << 8))}
	check(name, iok && len(ico) == 20 + 3 * 24 + 20 + 128 * 128 * 2, fmt.tprint("ico:", iok, len(ico)))
	if iok && len(ico) == 20 + 3 * 24 + 20 + 128 * 128 * 2 {
		check(name, s16(ico, 16) == 3 && s16(ico, 4) == 1, "ico header: 3 vertices, 1 shape")
		v := ico[20:]
		check(name, s16(v, 0) == -4096 && s16(v, 2) == -8192 && s16(v, 4) == 12288, fmt.tprint("position -x -y z:", s16(v, 0), s16(v, 2), s16(v, 4)))
		check(name, v[20] == 128 && v[21] == 255 && v[22] == 0 && v[23] == 255, fmt.tprint("colour, alpha:", v[20:24]))
		check(name, v[2 * 24 + 23] == 64 && v[24 + 23] == 128, fmt.tprint("alpha given, alpha left out:", v[2 * 24 + 23], v[24 + 23]))
		check(name, s16(v, 2 * 24 + 18) == 4096 && s16(v, 24 + 16) == 4096, "uv in 4096ths")
		tex := ico[20 + 3 * 24 + 20:]
		check(name, u16(s16(tex, 0)) == 0x8000 | 31 << 10 && u16(s16(tex, 2 * 128 * 127)) == 0x8000 | 31, fmt.tprintf("texture rows bottom up: %4x %4x", u16(s16(tex, 0)), u16(s16(tex, 2 * 128 * 127))))
		test_disc_icon(ico)
		test_harvest(ico)
	}
	_, iok = play.icon_db_ico(transmute([]u8)string("v 0 0 0 1 1 1\nv 0 0 0 1 1 1\nv 0 0 0 1 1 1\nvn 0 0 1\nvn 0 0 1\nvn 0 0 1\nvt 0 0\nvt 0 0\nvt 0 0\nf 1/1/1 3/3/3 2/2/2\n"), pic, context.temp_allocator)
	check(name, !iok, "ico: corners out of order")
	_, iok = play.icon_db_ico(transmute([]u8)obj, nil, context.temp_allocator)
	check(name, !iok, "ico: no texture")
}

// Icons off a game's disc: a PS2 disc's loose .ico, named for a save before
// the rest and never SYS_NET.ICO; a PS1 title frame inside a file, after
// other bytes or across a read's end, and not one whose palette is one
// colour, whose reserved bytes are not 0 or whose title is no Shift-JIS; none on a disc with
// neither, and Failed for no disc at all. Each kept icon is the game's icon.
@(private = "file")
test_disc_icon :: proc(ico: []u8) {
	name := "disc icons"
	data, _ := filepath.join({tmp, "disc_icon_data"}, context.temp_allocator)
	iso :: proc(file, body: string) -> string {
		img := discimg.make_iso(discimg.CNF_PS2, sub2_name = file, sub2 = body)
		path, _ := filepath.join({tmp, fmt.tprintf("disc_icon_%s.iso", file[:len(file) - 2])}, context.temp_allocator)
		_ = os.write_entire_file(path, img)
		delete(img)
		return path
	}
	broken := make([]u8, len(ico), context.temp_allocator)
	copy(broken, ico)
	broken[16] = 0xff // a vertex count past its end
	title := make([]u8, 3 * 128, context.temp_allocator)
	copy(title, "SC\x12\x01\x82\x60")
	for c in 0 ..< 16 {
		title[0x60 + 2 * c] = u8(c)
	}
	flat := make([]u8, 3 * 128, context.temp_allocator)
	copy(flat, title)
	for c in 0 ..< 16 {
		flat[0x60 + 2 * c] = 0
	}
	prefix := strings.repeat("x", 777, context.temp_allocator)
	junk := make([]u8, 3 * 128, context.temp_allocator) // reserved bytes not 0
	copy(junk, title)
	junk[0x48] = 1
	bad_title := make([]u8, 3 * 128, context.temp_allocator) // a title byte no Shift-JIS starts with
	copy(bad_title, title)
	bad_title[6] = 0xfe
	games := [?]struct {
		id, system, file, body: string,
		got:                    play.Cover_Got,
		kind:                   play.Icon_Kind,
	} {
		{"SLUS-90001", "ps2", "SAVEGAME.ICO;1", string(ico), .Got, .PS2},
		{"SLUS-90002", "ps2", "SYS_NET.ICO;1", string(ico), .Missing, .None},
		{"SLUS-90003", "ps2", "SAVEGAME.ICO;1", string(broken), .Missing, .None},
		{"SLUS-90004", "ps1", "SAVE.DAT;1", strings.concatenate({prefix, string(flat), string(title)}, context.temp_allocator), .Got, .PS1},
		{"SLUS-90005", "ps1", "SAVE.DAT;1", strings.concatenate({prefix, string(flat), string(junk), string(bad_title)}, context.temp_allocator), .Missing, .None},
		{"SLUS-90006", "ps1", "BIG.DAT;1", strings.concatenate({strings.repeat("x", 256 * 1024 - 100, context.temp_allocator), string(title)}, context.temp_allocator), .Got, .PS1},
	}
	for c in games {
		got := play.disc_icon_get(data, iso(c.file, c.body), c.id, c.system)
		discs := [?]play.Library_Disc{{id = c.id}}
		icon := play.kept_icon(data, {system = c.system, discs = {0}}, discs[:], context.temp_allocator)
		check(name, got == c.got && play.icon_kept(data, c.id) == (c.got == .Got) && icon.kind == c.kind, fmt.tprint(c.id, c.file, got, icon.kind))
		if c.kind == .PS1 {
			check(name, icon.frames == 2, fmt.tprint("PS1 title frame's icon frames:", icon.frames))
		}
	}
	missing, _ := filepath.join({tmp, "no_such.iso"}, context.temp_allocator)
	got := play.disc_icon_get(data, missing, "SLUS-90007", "ps2")
	check(name, got == .Failed, fmt.tprint("no disc:", got))
}

// Icons from RAM: a PS2 .ico that starts a word, read on past the bytes a
// step looks at, and not one whose normals are not unit length; a PS1 title
// frame, not one whose palette is one colour; an icon behind more decoys
// than one look takes, found on a later look. Each kept icon is the game's
// icon, kept over one kept before (as ps2iodb's), and a game with one kept
// from RAM looks no more. A disc 2 run keeps its icon under the set's
// first disc, which the launcher shows.
@(private = "file")
test_harvest :: proc(ico: []u8) {
	name := "icons from RAM"
	data, _ := filepath.join({tmp, "harvest_data"}, context.temp_allocator)
	decoy := make([]u8, len(ico), context.temp_allocator)
	copy(decoy, ico)
	for v in 0 ..< 3 {
		for k in 0 ..< 6 {decoy[20 + v * 24 + 8 + k] = 0} // no normal
	}
	ram := make([]u8, 256 * 1024, context.temp_allocator)
	copy(ram[0x100:], decoy)
	copy(ram[64 * 1024 - 8:], ico)
	check(name, play.harvest_init(data, "SLUS-90011", "SLUS-90011", true), "PS2: looks")
	kept := play.harvest_step(ram)
	discs := [?]play.Library_Disc{{id = "SLUS-90011"}}
	icon := play.kept_icon(data, {system = "ps2", discs = {0}}, discs[:], context.temp_allocator)
	kept_path, _ := filepath.join({play.icon_dir(data, "SLUS-90011"), play.ICON_KEPT}, context.temp_allocator)
	body, _ := os.read_entire_file(kept_path, context.temp_allocator)
	check(name, kept && icon.kind == .PS2 && string(body) == string(ico), fmt.tprint("PS2:", kept, icon.kind, len(body)))
	check(name, !play.harvest_step(ram) && !play.harvest_init(data, "SLUS-90011", "SLUS-90011", true), "PS2: kept, looks no more")
	clear := make([]u8, 256 * 1024, context.temp_allocator)
	copy(clear[0x100:], decoy)
	check(name, play.harvest_init(data, "SLUS-90012", "SLUS-90012", true), "PS2 decoy: looks")
	for _ in 0 ..< 8 {
		if play.harvest_step(clear) {break}
	}
	check(name, !play.icon_kept(data, "SLUS-90012"), "PS2 decoy: no icon kept")
	behind := make([]u8, 256 * 1024, context.temp_allocator)
	for k in 0 ..< 5 {copy(behind[0x100 + k * 0x1000:], decoy)}
	copy(behind[0x8000:], ico)
	check(name, play.harvest_init(data, "SLUS-90014", "SLUS-90014", true), "PS2 behind 5 decoys: looks")
	found := false
	for _ in 0 ..< 4 {
		if found = play.harvest_step(behind); found {break}
	}
	check(name, found && play.icon_ram_kept(data, "SLUS-90014"), "PS2 behind 5 decoys: kept")
	other := play.icon_dir(data, "SLUS-90015")
	_ = os.make_directory_all(other)
	over_sys, _ := filepath.join({other, "icon.sys"}, context.temp_allocator)
	over_path, _ := filepath.join({other, play.ICON_KEPT}, context.temp_allocator)
	_ = os.write_entire_file(over_sys, decoy)
	_ = os.write_entire_file(over_path, decoy)
	check(name, play.harvest_init(data, "SLUS-90015", "SLUS-90015", true), "PS2 over a kept icon: looks")
	over := play.harvest_step(ram)
	over_body, _ := os.read_entire_file(over_path, context.temp_allocator)
	check(name, over && string(over_body) == string(ico) && play.icon_ram_kept(data, "SLUS-90015"), "PS2 over a kept icon: RAM's wins")
	title := make([]u8, 3 * 128, context.temp_allocator)
	copy(title, "SC\x12\x01\x82\x60")
	for c in 0 ..< 16 {title[0x60 + 2 * c] = u8(c)}
	flat := make([]u8, 3 * 128, context.temp_allocator)
	copy(flat, title[:0x60])
	ps1 := make([]u8, 64 * 1024, context.temp_allocator)
	copy(ps1[100:], flat)
	copy(ps1[16 * 1024 - 50:], title)
	check(name, play.harvest_init(data, "SLUS-90017", "SLUS-90016", true), "PS2 disc 2: looks")
	two := play.harvest_step(ram)
	set_discs := [?]play.Library_Disc{{id = "SLUS-90016"}, {id = "SLUS-90017"}}
	set_icon := play.kept_icon(data, {system = "ps2", discs = {0, 1}}, set_discs[:], context.temp_allocator)
	check(name, two && set_icon.kind == .PS2 && play.icon_ram_kept(data, "SLUS-90016") && !play.icon_kept(data, "SLUS-90017"), fmt.tprint("PS2 disc 2: kept under disc 1, shown:", two, set_icon.kind))
	check(name, play.harvest_init(data, "SLUS-90013", "SLUS-90013", false), "PS1: looks")
	kept = play.harvest_step(ps1)
	discs[0].id = "SLUS-90013"
	icon = play.kept_icon(data, {system = "ps1", discs = {0}}, discs[:], context.temp_allocator)
	check(name, kept && icon.kind == .PS1 && icon.frames == 2, fmt.tprint("PS1:", kept, icon.kind, icon.frames))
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
	names := string(play.cover_list_names(transmute([]u8)pretty, allocator = context.temp_allocator))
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
	// listed name and its symlink); then ps2iodb's listing, not there yet,
	// so each game's icon is a miss.
	check(name, fetches == 30, fmt.tprint("fetches:", fetches))
	check(name, exists(covers, "SLUS-1", play.ICON_MISS) && exists(covers, "SLUS-9", play.ICON_MISS), "no ps2iodb listing: icon misses")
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

	// ps2iodb: a listing of two folders, "wide" an icon of one triangle and
	// "nope" one whose .obj does not convert; SLUS-1 (Wide) and SLUS-3
	// (Nope) asked again.
	ok = ps2iodb_folder("wide", "v 1 2 3 0.5 1 0 #1\nv 0 0 0 1 1 1\nv -1 0.5 0 0 0 0 #0.25\nvn 0 0 1\nvn 0 0 1\nvn 0 0 1\nvt 0 0\nvt 1 0\nvt 0 1\nf 1/1/1 2/2/2 3/3/3\n")
	ok = ok && ps2iodb_folder("nope", "v 0 0 0 1 1 1\nvn 0 0 1\nvt 0 0\nf 1/1/1 1/1/1 1/1/1\n")
	tree := `{"tree":[{"path":"website/public/icons/nope"},{"path":"website/public/icons/nope/iconsys.json"},{"path":"website/public/icons/wide/01.ico.obj"},{"path":"website/public/icons/wide/iconsys.json"}]}`
	ok = ok && os.write_entire_file(file(tmp, "iodb_tree.json"), transmute([]u8)tree) == nil
	check(name, ok, "ps2iodb's files")
	_ = os.remove(file(covers, "SLUS-1" + play.ICON_MISS))
	_ = os.remove(file(covers, "SLUS-3" + play.ICON_MISS))
	fetches = 0
	play.covers_start(data, games, discs[:], {})
	play.covers_wait()
	// SLUS-4's cover failure, the listing, then 3 files of each folder.
	check(name, fetches == 8, fmt.tprint("ps2iodb fetches:", fetches))
	iok := play.icon_kept(data, "SLUS-1") && os.exists(file(play.icon_dir(data, "SLUS-1"), play.ICON_KEPT))
	check(name, iok && !exists(covers, "SLUS-1", play.ICON_MISS), "a ps2iodb icon kept, its miss gone")
	// An icon.sys kept without the mark (before the background was kept) is
	// no kept icon: the cover thread gets it again.
	{
		sys_path := file(play.icon_dir(data, "SLUS-1"), "icon.sys")
		old, _ := os.read_entire_file(sys_path, context.temp_allocator)
		unmarked := slice.clone(old, context.temp_allocator)
		if len(unmarked) > play.ICON_SYS_MARK {
			unmarked[play.ICON_SYS_MARK] = 0
		}
		_ = os.write_entire_file(sys_path, unmarked)
		check(name, len(old) > play.ICON_SYS_MARK && !play.icon_kept(data, "SLUS-1"), "an unmarked icon.sys is no kept icon")
		_ = os.write_entire_file(sys_path, old)
	}
	check(name, !play.icon_kept(data, "SLUS-3") && exists(covers, "SLUS-3", play.ICON_MISS), "an icon that does not convert kept as a miss")
	inames, _ := os.read_entire_file(file(covers, "ps2iodb.names"), context.temp_allocator)
	check(name, string(inames) == "nope\nwide\n", fmt.tprintf("the ps2iodb listing kept: %q", inames))
	fetches = 0
	play.covers_start(data, games, discs[:], {})
	play.covers_wait()
	check(name, fetches == 1, fmt.tprint("a start after ps2iodb: only the failure asked again:", fetches))
	_ = os.remove(file(covers, "SLUS-3" + play.ICON_MISS))
	saved := make([]play.Save_Icon, len(games), context.temp_allocator)
	for g, i in games {
		if discs[g.discs[0]].id == "SLUS-3" {saved[i].saved = true}
	}
	fetches = 0
	play.covers_start(data, games, discs[:], {}, saved)
	play.covers_wait()
	check(name, fetches == 1 && !exists(covers, "SLUS-3", play.ICON_MISS), fmt.tprint("a game with its own save: no ps2iodb icon asked:", fetches))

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

	// Order: a save icon beats a kept icon, which beats the case; every game
	// has a case, with its cover when one is kept.
	icon := play.game_icon(data, games[1], discs[:], context.temp_allocator)
	check(name, icon.kind == .Case && icon.cover, fmt.tprint("cover icon:", icon.kind, icon.cover))
	icon = play.game_icon(data, games[0], discs[:], context.temp_allocator)
	check(name, icon.kind == .PS2 && icon.model != nil, fmt.tprint("kept icon over cover:", icon.kind))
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
