# The launcher

Run `play-bin` with no disc to open it:

```sh
./play-bin
```

## Your library

- **Add a disc:** drag a disc image (`.cue`, `.iso` or `.bin`) onto the
  window. Drag a folder to add every image in it.
- The launcher remembers where each image is. It never copies or moves
  the file.
- **The list looks like the PS2 memory card browser:** one item per game
  on a grey gradient, five to a row, sorted by title. The selected item
  glows. The title is the image's file name without its tags, such as
  `(USA)` or `(Disc 1)`. A name that is all tags shows the serial.
- **Each item** is a 3D object that moves while it is selected: the icon
  of the game's first save on its memory cards, else an [icon from the
  game's memory](#cover-art), else a PS2 game's [downloaded
  icon](#cover-art), else an [icon from the game's disc](#cover-art),
  else the game's case.
  A PS2 icon is lit by its save's own lights. A PS1 icon is a flat card
  that animates at the console's pace. A case has the game's cover art on
  its front, or its title when there is no cover: upright with a blue
  spine for PS2, square with a grey spine for PS1. An icon turns a full
  turn every 6 s; a case swings 60 degrees each way, so its blank back
  never shows.
  A save state's picture is never a game's picture.
- **Discs of a set** are one item, with the disc count in its corner:
  files whose names differ only in their tags, one with `(Disc N)`. Disc 1
  starts; `[` / `]` picks another.
  A `.cue` and its `.bin` are one disc.
- **One title in several regions** gets the region added, such as
  `God Hand (Japan)`.
- **A moved or deleted image** shows as missing, in red. You can take it
  off the list; its saves are kept.
- **The selected game's title** is at the top right in yellow, on up to
  two lines, with its disc's serial and its result from [the
  compatibility check](compat.md) under it. The top left shows "Library"
  and how many PS2 and PS1 games it has. The text is set in Fira Sans
  Medium ([SIL Open Font License](../play/sans_OFL.txt)), ASCII only: any
  other character shows as `?`.

## Cover art

The launcher downloads each game's box front from
[libretro-thumbnails](https://github.com/libretro-thumbnails), once, in
the background, six games at a time, the selected game first. It never
waits for the download.

- **This sends your game titles to GitHub.** Each request asks
  `raw.githubusercontent.com` for a file named after the disc image's
  file name, without its `(Disc N)` tag. Turn it off with the
  **Download covers** setting on the all discs screen, or `PS_COVERS=0`.
- The repository uses [Redump](http://redump.org) names, such as
  `Gran Turismo 4 (USA) (v2.00)`. The launcher asks for these names in
  turn and stops at the first that has a cover:
  1. the file name;
  2. the file name with the region of the disc's serial after it, so
     `Breath of Fire IV.cue` from a USA disc finds `Breath of Fire IV (USA)`;
  3. the Redump name for the disc's serial, from the system's dat in
     [libretro-database](https://github.com/libretro/libretro-database);
  4. the first two with `(Disc 1)` after them;
  5. the closest name in the repository's list of covers: the same title,
     the same region when there is one. The log says which name it took.
- The dat and the cover list are downloaded only when a game needs them,
  and kept in `covers/`. They are downloaded again, once a start, only
  when the kept copy lacks a game.
- Covers are kept in `covers/` in the data folder, as
  `<disc id>.512.ppm`, at most 512 pixels on a side. Covers kept by
  older versions as `<disc id>.ppm` are smaller; each is downloaded
  again, and the old file can be deleted.
  A game the repository has no cover for under any of these names leaves
  `<disc id>.miss`, and is not asked for again. Delete that file to ask
  again. A failed download is tried again at the next start.
- **PS2 save icons** come from [ps2iodb](https://github.com/issung/ps2iodb),
  for a game with no save of its own yet. **This sends your game titles
  to a second host**: the launcher downloads ps2iodb's folder list from
  `api.github.com` once, then asks `raw.githubusercontent.com` for the
  folder named after the title, such as `jak2` for `Jak II`. The same
  **Download covers** setting turns it off.
- **Icons from the disc:** a game with no other icon is read for one
  once, even with **Download covers** off: nothing is sent. On a PS2 disc,
  a loose `.ICO` or `.ICN` file, such as Jak and Daxter's
  `DRIVERS/SAVEGAME.ICO`; it is lit with the default lights. On a PS1
  disc, a save's title block and icon frames inside a file, as the game
  writes them to the card, smallest file first. A PS1 disc is read
  whole at worst, which takes seconds.
- **Icons from the game's memory:** while a game plays with no save of
  its own on the disc's cards, and no icon found this way before, its
  console RAM is read a little each frame for a save icon the game has
  loaded: a PS2 `.ico`, or a PS1 save's title block and icon frames.
  The first one found is the game's own icon: it is kept in place of a
  downloaded or disc icon, and the launcher shows it from then on. The
  web build reads RAM too, and keeps the icon in its stored data.
- An icon is kept in `icons/<disc id>/` in the data folder, as a memory
  card keeps a save's icon. A game ps2iodb has no icon for leaves
  `covers/<disc id>.icon.miss`, and a disc with none leaves
  `covers/<disc id>.disc.miss`. Delete that file to ask again.
- The download runs `curl`. Without it there are no covers or icons
  from the network. The web build has none.

## Playing

Start a disc and the launcher hides until the game ends. If the game
fails, the launcher shows the last line it printed. Everything it printed
is kept in `play.log` (see [Where your files go](settings.md#where-your-files-go)).

## Settings screen

Changes [settings](settings.md) for the selected disc, or, after a switch,
for all discs. A change is saved at once. Each row says where its value
comes from:

| Shown | Where the value comes from |
|---|---|
| `(set by PS_...)` | An environment variable. It wins over everything, and the launcher cannot change it. |
| `(this disc)` | This disc's own setting. It wins over all discs. |
| `(all discs)` | The setting for all discs. |
| nothing | The default. |

Clearing a row removes the setting from the screen you are on, so the next
one down holds.

## Export

Export makes a new git-ready folder for the selected disc, to study the
game and tune it by hand.

- It goes in `ps-recomp-ports` in your home folder, named after the disc
  (with ` 2`, ` 3` and so on if the name is taken). The launcher says where.
- It holds notes, the disc's settings, its last picture and a port of the
  game to build. See [Start from an export](porting.md#start-from-an-export).
- The disc image stays where it is and is never copied.

From the command line, `./play-bin --export <disc image> <folder>` does the
same into a folder you name. The folder must be missing or empty.

## Keys

| Action | Keyboard | Controller | Mouse | Touch |
|---|---|---|---|---|
| Move between games (list) | Arrows | D-pad or left stick | Click a block; wheel (a row at a time) | Tap a block; drag the grid up or down |
| Move up or down (settings) | Up / Down | D-pad or left stick | Click a row; wheel | Tap a row |
| Move a page | Page Up / Page Down | L2 / R2 (LT / RT) | Click the page button | Tap the page button |
| Play the disc (list) | Return | A | Click the selected block, or double-click a block | Tap the selected block |
| Play the disc (either screen) | | Start | Click the play button | Tap the play button |
| Pick another disc of a set (list) | [ / ] | L1 / R1 (LB / RB) | Click the disc button | Tap the disc button |
| Open the settings (list) | Tab | X | Click the settings button | Tap the settings button |
| Switch this disc / all discs (settings) | Tab | X | Click the scope button | Tap the scope button |
| Change a setting | Left / Right, or Return for the next choice | D-pad or left stick left / right, or A | Click the selected row, or its < or > | Tap the selected row, or its < or > |
| Clear a setting (settings) | Delete | Y | Click the clear button | Tap the clear button |
| Export the disc (list) | X | Y | Click the export button | Tap the export button |
| Take a missing disc off the list | Delete | Y | Click the remove button | Tap the remove button |
| Back to the list | Esc or Backspace | B | Right-click, or click the back button | Tap the back button |

The hints along the bottom of each screen are the buttons. A button shows
only where its action applies: the disc buttons for a set, export for a
disc that is there, remove for one that is missing. Each hint shows the
button for the device you last used, and switches when another one sends
input (plugging in a controller is not enough):

- **Keyboard:** the key, such as `Enter`, `Tab` or `Esc`.
- **Mouse or touch:** the action's name alone, as a button.
- **Controller:** its own face buttons. A PlayStation controller shows
  cross, circle, square and triangle with L1/R1/L2/R2 and Options; a
  Nintendo Switch Pro controller shows A/B/X/Y as printed on it, with
  L/R/ZL/ZR and +; any other controller shows Xbox buttons (A/B/X/Y,
  LB/RB/LT/RT, Menu). The table's controller column names the Xbox
  buttons.

A window too narrow for every hint drops the action names from the left,
keeping the buttons. A click or tap acts
when it is let go over what it pressed. A tap that moves more than a line
scrolls instead and selects nothing; on release the grid settles on the
nearer row. Only the first finger down counts.

## Not yet tested

- The controller column is read from the code; it has not been tried with
  a controller.
- Dropping a folder has been tested only by the automated tests.
- Touch has been tested only by the automated tests, with made-up finger
  events.
- The launcher has only been run on Linux. On Windows and macOS it is
  untested, and so are exports and the ports they hold.
