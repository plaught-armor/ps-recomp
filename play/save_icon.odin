// The save icons of the launcher's grid from files: each game's first save on
// its own memory cards, read once per launcher_reload. What a card and an icon
// hold is launcher/icon.odin's.
package play

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "ps:core"
import "ps:core/coldsort"
import ui "ps:launcher"

Save_Icon :: ui.Save_Icon
Icon_Light :: ui.Icon_Light

// The most saves of one PS2 card looked at.
@(private = "file")
PS2_SAVES :: 64

// <data>/icons/<id>: the icon kept for the game whose first disc is id when
// its cards have none: a PS2 icon as a save keeps one (icon.sys and the
// .ico it names), a PS1 icon as its save's title and icon frames
// (ICON_PS1_KEPT). The cover thread keeps ps2iodb's there (icon_db.odin),
// and the disc's own (disc_icon.odin).
icon_dir :: proc(data, id: string, allocator := context.temp_allocator) -> string {
	p, _ := filepath.join({data, "icons", id}, allocator)
	return p
}

// The name of a kept PS1 icon's frames in its icon_dir.
ICON_PS1_KEPT :: "ps1.title"

// Whether id's icon_dir has an icon.sys or a PS1 icon's frames: an icon is
// kept there.
icon_kept :: proc(data, id: string) -> bool {
	dir := icon_dir(data, id)
	p, _ := filepath.join({dir, "icon.sys"}, context.temp_allocator)
	q, _ := filepath.join({dir, ICON_PS1_KEPT}, context.temp_allocator)
	return os.exists(p) || os.exists(q)
}

// The icon of the first save on the cards of disc id of system (ps1 or
// ps2), None without one.
disc_card_icon :: proc(data, id, system: string, allocator := context.allocator) -> Save_Icon {
	disc_dir, _ := filepath.join({data, "discs", id}, context.temp_allocator)
	dir := core.disc_path(disc_dir, .Cards, context.temp_allocator)
	if system == "ps2" {
		for port in ([?]string{"memcard0", "memcard1"}) {
			saves, _ := filepath.join({dir, port}, context.temp_allocator)
			if icon, ok := ps2_card_icon(saves, allocator); ok {
				return icon
			}
		}
		return {}
	}
	for slot in ([?]string{"slot1.mcd", "slot2.mcd"}) {
		path, _ := filepath.join({dir, slot}, context.temp_allocator)
		card, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			continue
		}
		defer delete(card)
		icon, found, bad := ui.ps1_icon(card, allocator)
		if bad {
			fmt.eprintln("launcher: not a PS1 memory card, no icon from it:", path)
		}
		if found {
			return icon
		}
	}
	return {}
}

// How many saves memory card i (0 or 1) in directory dir holds: a PS2 card's
// saves are directories, a PS1 card's the first blocks its directory marks. 0
// for no card.
card_saves :: proc(dir: string, ps2_disc: bool, i: int) -> (n: int) {
	path, _ := filepath.join({dir, fmt.tprintf("memcard%d", i) if ps2_disc else fmt.tprintf("slot%d.mcd", i + 1)}, context.temp_allocator)
	if ps2_disc {
		infos, err := core.read_dir(path, context.allocator)
		if err != nil {
			return
		}
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			n += 1 if info.type == .Directory else 0
		}
		return
	}
	card, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return
	}
	defer delete(card)
	return ui.ps1_saves(card)
}

// The icon of the first save, by directory name, of the PS2 card whose
// saves are the directories under dir.
@(private = "file")
ps2_card_icon :: proc(dir: string, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	infos, err := core.read_dir(dir, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	coldsort.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for info in infos[:min(len(infos), PS2_SAVES)] {
		if info.type != .Directory {
			continue
		}
		if icon, ok = ps2_save_icon(info.fullpath, allocator); ok {
			return
		}
	}
	return
}

// The list icon of the PS2 save in dir, its icon.sys's light on it. A dir
// without an icon.sys is no icon, quietly; one whose files do not decode is
// logged.
ps2_save_icon :: proc(dir: string, allocator := context.allocator) -> (icon: Save_Icon, ok: bool) {
	sys_path, _ := filepath.join({dir, "icon.sys"}, context.temp_allocator)
	sys, serr := os.read_entire_file(sys_path, context.allocator)
	if serr != nil {
		return
	}
	defer delete(sys)
	name, nok := ui.icon_sys_list(sys)
	if !nok {
		fmt.eprintln("launcher: not an icon.sys, no icon from it:", sys_path)
		return
	}
	ico_path, _ := filepath.join({dir, name}, context.temp_allocator)
	ico, ierr := os.read_entire_file(ico_path, context.allocator)
	if ierr != nil {
		fmt.eprintln("launcher: icon.sys names a missing icon:", ico_path)
		return
	}
	defer delete(ico)
	if icon, ok = ui.ps2_icon(ico, ui.icon_sys_light(sys), allocator); !ok {
		fmt.eprintln("launcher: not a PS2 icon, no icon from it:", ico_path)
	}
	return
}
