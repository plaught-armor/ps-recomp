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
- **The list looks like the PS2 memory card browser:** one item per game,
  five to a row, sorted by title. It is drawn as a console of the time drew
  its menus ([the look](look.md)): few polygons, soft textures, a small
  picture shown as large as the window. The selected item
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
  turn every 6 s; a case swings 26 degrees each way. After a minute with
  nothing pressed it stands still, and nothing is drawn.
  A save state's picture is never a game's picture.
- **Discs of a set** are one item, with the disc count in its corner:
  files whose names differ only in their tags, one with `(Disc N)`. Disc 1
  starts; `[` / `]` picks another.
  A `.cue` and its `.bin` are one disc.
- **One title in several regions** gets the region added, such as
  `God Hand (Japan)`.
- **A moved or deleted image** shows as missing. You can take it off the
  list; its saves are kept.
- **After the last game** is a blank disc, **Insert a disc**. It opens the file
  picker on Android; a desktop window has none, and says to drop a file.
- **The selected game's title** is at the top right, with its disc's
  serial under it, and how its last [automatic check](compat.md) ended:
  **Not tried yet** for a game neither checked nor played.
  The top left shows how many games the library has.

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

The first start of a disc converts its code, which takes from seconds to
minutes. A loading screen shows meanwhile; **Stop** or Esc goes back to the
list. The bar is how much of the disc's code is compiled. It is empty while
that code is being found, and full while the result is stored.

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

The foot of the picture shows the buttons of the device used last: a keyboard,
a PlayStation, Xbox or Nintendo controller, or a finger. Each is also a button
for the mouse and a finger.

| Action | Keyboard | Controller | Mouse or finger |
|---|---|---|---|
| Move between games (list) | Arrows | D-pad or left stick | Wheel (a row at a time), or drag |
| Move up or down (settings) | Up / Down | D-pad or left stick | Wheel |
| Move a page | Page Up / Page Down | L2 / R2 (LT / RT) | |
| Play the disc (list) | Return | A (cross) | **Play**, or double-click the game |
| Play the disc (either screen) | | Start | |
| Pick another disc of a set (list) | [ / ] | L1 / R1 (LB / RB) | |
| Options: settings, export, remove, insert | S | Y (triangle) | **Options**, or a long press on a game |
| What the memory cards hold | A | X (square) | **Saves** |
| Open the settings (list) | Tab | in Options | in Options |
| Switch this disc / all discs (settings) | Tab | X (square) | **This disc**, **All discs** |
| Change a setting | Left / Right, or Return for the next choice | D-pad or left stick left / right, or A | Double-click the row |
| Clear a setting (settings) | Delete | Y (triangle) | **Clear** |
| Export the disc (list) | X | in Options | in Options |
| Take a missing disc off the list | Delete | in Options | in Options |
| Back to the list | Esc or Backspace | B (circle) | **Back**, or beside a panel |

## Not yet tested

- The controller column is read from the code; it has not been tried with
  a controller.
- Dropping a folder has been tested only by the automated tests.
- The launcher has only been run on Linux. On Windows and macOS it is
  untested, and so are exports and the ports they hold.
