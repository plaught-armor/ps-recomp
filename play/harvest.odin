// Icons a run finds in the console's RAM, for a game with no save of its
// own on this disc's cards and no icon found in RAM before: a PS2 .ico, or
// a PS1 save's title and icon frames, which a game puts in RAM to draw its
// save screens or before it saves. Each vblank looks at the next
// HARVEST_PS2 or HARVEST_PS1 bytes of RAM, round and round, until a
// candidate decodes; that one is the game's own icon, kept in its icon_dir
// in place of ps2iodb's or the disc's (icon_keep, ICON_RAM_KEPT), the
// launcher shows it from then on, and the look stops. On the web the page
// shows no icons, but the run keeps it in its data all the same. It only reads RAM:
// the run plays, rolls back and saves state as it would without it.
//
// A PS2 candidate is a word ICO_MAGIC whose .ico fits RAM (ico_size), most
// of whose vertices have a normal near unit length and texture coordinates
// in the texture (HARVEST_FIT), and whose texture unpacks: bytes that only
// start as an .ico's do are passed over. A PS1 candidate is a title frame
// ps1_title_at takes, as on a disc. At most HARVEST_CHECKS candidates a
// vblank (HARVEST_CHECKS * 64 PS1 ones) are looked at past the magic; the
// next vblank goes on from the first one not looked at.
//
// With game data on, the kept icon is its icon row (core/gamedata.odin).
package play

import "core:fmt"
import "core:hash/xxhash"
import "core:slice"
import "core:strings"
import "ps:core"
import ps2_mem "ps:ps2/mem"
import psx_cpu "ps:psx/cpu"
import ui "ps:launcher"

// The bytes of RAM a vblank looks at: a PS2's 32 MB in about 8.5 s, a
// PS1's 2 MB in about 2 s, at 60 vblanks a second.
HARVEST_PS2 :: 64 * 1024
HARVEST_PS1 :: 16 * 1024

// The most candidates a vblank decodes past their first test.
HARVEST_CHECKS :: 4

// The 16ths of a PS2 candidate's vertices that must have a normal of
// length near 4096 (1.0 in 4.12 fixed point) and texture coordinates in
// 0 to 4096. Icons off cards and discs have all of them.
HARVEST_FIT :: 14

@(private = "file")
hv: struct {
	data, id: string,
	ps2:      bool,
	on:       bool,
	at:       int, // the next byte of RAM looked at
	vblank:   u64,
	// The kept icon, for its game data row.
	hash:     u64,
	bytes:    int,
	verts:    int,
	shapes:   int, // a PS1 icon's frames
	found:    u64, // the vblank it was found at
}

// Look for the icon of disc id's game in RAM this run, kept under set (the
// id the launcher keeps the game's pictures under, cover_id: its first
// disc's), unless id's cards in data have a save with one or a run found
// one before. True when harvest_vblank is to be called each vblank.
harvest_init :: proc(data, id, set: string, ps2: bool) -> bool {
	if icon_ram_kept(data, set) || disc_card_icon(data, id, "ps2" if ps2 else "ps1", context.temp_allocator).kind != .None {
		return false
	}
	hv = {data = strings.clone(data), id = strings.clone(set), ps2 = ps2, on = true}
	return true
}

// harvest_step on the run's RAM.
harvest_vblank :: proc() {
	harvest_step(ps2_mem.ram if hv.ps2 else psx_cpu.ram[:])
}

// Look at the next bytes of ram, until an icon is kept: true on the step
// that keeps it.
harvest_step :: proc(ram: []u8) -> bool {
	if !hv.on {
		return false
	}
	hv.vblank += 1
	if len(ram) == 0 {
		return false
	}
	if hv.at >= len(ram) {
		hv.at = 0
	}
	end := min(hv.at + (HARVEST_PS2 if hv.ps2 else HARVEST_PS1), len(ram))
	kept: bool
	next: int
	if hv.ps2 {
		kept, next = harvest_ps2(ram, hv.at, end)
	} else {
		kept, next = harvest_ps1(ram, hv.at, end)
	}
	hv.at = next
	if !kept {
		return false
	}
	hv.on, hv.found = false, hv.vblank
	if core.gamedata.on {
		append(&core.gamedata_kinds, core.Gamedata_Kind{"icon", 1, harvest_rows})
	}
	return true
}

// Keep the first PS2 icon that starts a word of ram[lo:hi]; next is where
// the next look starts: hi, or the first candidate not looked at.
@(private = "file")
harvest_ps2 :: proc(ram: []u8, lo, hi: int) -> (kept: bool, next: int) {
	words := slice.reinterpret([]u32le, ram[lo:hi])
	checks := 0
	for w, i in words {
		if w != ui.ICO_MAGIC {
			continue
		}
		b := ram[lo + 4 * i:]
		size := ui.ico_size(b)
		if size == 0 {
			continue
		}
		if checks += 1; checks > HARVEST_CHECKS {
			return false, lo + 4 * i
		}
		ico := b[:size]
		shapes, verts, _, _ := ui.ico_layout(ico)
		if !harvest_fits(ico, shapes, verts) {
			continue
		}
		if _, ok := ui.ps2_icon(ico, ui.ICON_LIGHT_OBJECT, context.temp_allocator); !ok {
			continue
		}
		if !icon_keep(hv.data, hv.id, ico, ui.ICON_LIGHT_OBJECT, ram = true) {
			hv.on = false
			return false, hi
		}
		hv.hash, hv.bytes, hv.verts, hv.shapes = xxhash.XXH3_64_default(ico), size, verts, shapes
		fmt.eprintfln("play: icon for %s from RAM at %08x, %d vertices", hv.id, lo + 4 * i, verts)
		return true, hi
	}
	return false, hi
}

// Whether HARVEST_FIT 16ths of an .ico's vertices have a unit normal and
// texture coordinates in its texture.
@(private = "file")
harvest_fits :: proc(ico: []u8, shapes, verts: int) -> bool {
	stride := shapes * 8 + 16
	n := 0
	for i in 0 ..< verts {
		v := ico[ui.ICO_HEADER + i * stride:][:stride]
		x, y, z := int(ui.s16le(v, shapes * 8)), int(ui.s16le(v, shapes * 8 + 2)), int(ui.s16le(v, shapes * 8 + 4))
		l := x * x + y * y + z * z
		u, t := ui.s16le(v, shapes * 8 + 8), ui.s16le(v, shapes * 8 + 10)
		if l > 3000 * 3000 && l < 5200 * 5200 && u >= 0 && u <= 4096 && t >= 0 && t <= 4096 {
			n += 1
		}
	}
	return n * 16 >= verts * HARVEST_FIT
}

// Keep the first PS1 title frame that starts a byte of ram[lo:hi]; next as
// harvest_ps2's.
@(private = "file")
harvest_ps1 :: proc(ram: []u8, lo, hi: int) -> (kept: bool, next: int) {
	checks := 0
	for i in lo ..< min(hi, len(ram) - 2 * ui.CARD_FRAME + 1) {
		if ram[i] != 'S' || ram[i + 1] != 'C' {
			continue
		}
		if checks += 1; checks > HARVEST_CHECKS * 64 {
			return false, i
		}
		size := ui.ps1_title_at(ram[i:])
		if size == 0 {
			continue
		}
		title := ram[i:][:size]
		if !icon_keep_ps1(hv.data, hv.id, title, ram = true) {
			hv.on = false
			return false, hi
		}
		hv.hash, hv.bytes, hv.shapes = xxhash.XXH3_64_default(title), size, size / ui.CARD_FRAME - 1
		fmt.eprintfln("play: icon for %s from RAM at %08x, %d frames", hv.id, i, hv.shapes)
		return true, hi
	}
	return false, hi
}

@(private = "file")
harvest_rows :: proc(rows: ^[dynamic]string) {
	h := core.gamedata_hash(hv.hash, hv.bytes / 4)
	append(rows, fmt.tprintf("icon\tram\t%s\t%016x\t%d\t%d\t%d\t%d", "ps2" if hv.ps2 else "ps1", h, hv.bytes, hv.verts, hv.shapes, hv.found))
}
