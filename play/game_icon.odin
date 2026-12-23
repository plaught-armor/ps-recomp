#+build !wasi
// The picture the launcher's block grid shows for a game: its own save's
// icon, else the one kept for it in its icon_dir, else its case.
package play

import "core:os"
import "core:path/filepath"
import ui "ps:launcher"

// The icon of game g's first save, looking at each of its discs' cards in
// turn: a PS1 game's slot1.mcd then slot2.mcd, a PS2 game's memcard0 then
// memcard1 saves by name (ps2/iop/mcserv.odin). A file that is there but
// does not decode is logged and passed over. With no save icon, the game's
// case, with its cover when one is kept. A save state's thumbnail is never
// a game's picture.
game_icon :: proc(data: string, g: Game, discs: []Library_Disc, allocator := context.allocator) -> Save_Icon {
	if icon := card_icon(data, g, discs, allocator); icon.kind != .None {
		return icon
	}
	if icon := kept_icon(data, g, discs, allocator); icon.kind != .None {
		return icon
	}
	return {kind = .Case, frames = 1, cover = cover_kept(data, cover_id(g, discs))}
}

// The icon kept for game g in its icon_dir, None without one.
kept_icon :: proc(data: string, g: Game, discs: []Library_Disc, allocator := context.allocator) -> Save_Icon {
	dir := icon_dir(data, cover_id(g, discs))
	switch g.system {
	case "ps2":
		icon, _ := ps2_save_icon(dir, allocator)
		return icon
	case "ps1":
		p, _ := filepath.join({dir, ICON_PS1_KEPT}, context.temp_allocator)
		b, err := os.read_entire_file(p, context.temp_allocator)
		if err != nil {
			return {}
		}
		icon, _ := ui.ps1_title_icon(b, allocator)
		return icon
	}
	return {}
}

// The icon of game g's first save on its discs' cards, None without one.
@(private = "file")
card_icon :: proc(data: string, g: Game, discs: []Library_Disc, allocator := context.allocator) -> Save_Icon {
	for k in g.discs {
		if icon := disc_card_icon(data, discs[k].id, g.system, allocator); icon.kind != .None {
			icon.saved = true
			return icon
		}
	}
	return {}
}
