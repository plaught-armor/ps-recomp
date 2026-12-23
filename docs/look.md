# The look

One design for everything people see: the native launcher (desktop and the
Android app, one code), its touch controls, and the web page. The launcher is
its source. The console's memory card browser and a glass room are the idea;
every shape is drawn by this project. No maker's logo, sound, font or startup
sequence. Say **PS1 disc** and **PS2 disc**.

Desktop, Android and web differ only in the number of columns, the size, the
touch controls, and what a platform cannot do. What a platform cannot do is
left out, never shown disabled or faked.

## Sizes

All sizes are in points. A phone's point is its density-independent pixel (a
CSS pixel, Android's dp). A window's point is `min(width / 1366, height / 768)`
pixels, at least 0.6.

- **Narrow**: under 600 points wide. 3 columns.
- **Wide**: 5 columns.
- **Large text**: wide, and at least 560 points high (every desktop window).

| | Small text (phones) | Large text |
|---|---|---|
| Side margin | 22 | 56 |
| Top margin | 22 | 34 |
| Heading left, body | 17 | 20 |
| Second line left, details right | 14 | 20 |
| Selected title | 24, line 1.15 | 38, line 1.15 |
| Foot words | 18 | 22 |
| Foot button, across | 30 | 30 |
| Foot, tall enough to tap | 48 | 48 |
| Caption under a disc | 14 | 18 |
| Panel heading | 22 | 26 |
| Panel row, high | 48 | 48 |

## Letters

[Inter](../core/fonts/README.md) Regular; Bold only on a case with no cover.
Letter spacing 0.02 em. M PLUS 1p for what Inter lacks (Japanese). A character
neither has is an empty box, never nothing.

Files: `core/fonts/Inter-Regular.ttf`, `core/fonts/Inter-Bold.ttf`,
`core/fonts/MPLUS1p-Regular.ttf`.

On the grey, letters have a hard shadow `#18181a` 2 down (1 under 16 points)
and a soft one, black at half, 6 wide. A title too long is cut with an
ellipsis, on its second line.

Text is at least 4.5 to 1 against what is behind it, its shadow not counted.

## Colours

| Name | Colour | Where |
|---|---|---|
| Text | `#e8e8e8` | words on the grey and on panels |
| Soft | `#dcdcd6` | second lines, details |
| Title | `#f0d048` | the selected title, panel headings, the chosen row's edge |
| Bad | `#ffc4c4` | a missing disc, Remove, an error |
| Cross | `#86a8f2` | |
| Circle | `#f0626a` | |
| Square | `#e58fc4` | |
| Triangle | `#4fc9a4` | |

## The library

**Background.** One smooth gradient at 170 degrees, with no bands: `#575752` at
0, `#4c4c49` at 34 %, `#3a3a3a` at 72 %, `#282828` at the end. Over it a soft
light: white at 5 %, 75 % by 32 % of the picture, at 34 %, 52 %. Dithered. It is
dark enough for every word on it (4.5 to 1), so nothing is laid behind the
header or the foot.

**Header.** Left: `Your games`, then the count: `4 PS2, 3 PS1`, or with one
kind `7 PS2 discs`, and `0 discs`. A set of discs is one. Right: the selected
game's title in yellow, up to 2 lines (one that needs more is written at 78 %
first), then `PS2 disc` or `PS1 disc`, the serial, `disc 1 of 2`, the check's
result (`compat: not run`, `compat: ...`; not on the web, which has no check),
`missing`. Two spaces and no comma between them; on a narrow picture 2 lines.

**Grid.** Cells share the width inside the margin (10 on a phone, 192 a cell at
most in a window, centred on the picture). A cell is 138 high on a phone with
12 between rows; 200 with 32 between in large text. When the games need more
rows than fit, a wide window makes the cells smaller until 3 rows fit.

**Case.** PS2: 82 by 117, blue. PS1: 104 by 104, a black left edge. Times 1.5
in large text. Depth 12.

- PS2 front: a band `#101c50` 9 high on top, the cover under it. Its sides
  `#3558d0` to `#1e3c9c`, top to bottom.
- PS1 front: a strip `#26272b` 12 wide on the left. Left side `#3a3b40`, right
  side `#cfd2da`.
- An inner shadow 14 wide, black at 30 %, and a line of white at 14 % round the
  front.
- A PS2 cover is shown whole and brings its own top strip, so the launcher draws
  the band only on a front without a cover. (The web page may keep it.)
- No cover: a dark front, `#2b2c32` to `#222328`, the title in Bold in the
  middle.

**Swing.** The selected case only: seen from a little above (4 degrees), 30
degrees each way and back in 6 s, easing at the ends, in perspective from 620
away. Save icons turn a full turn in 6 s. The others face front and do not
move.

**Glow.** Behind the selected item: white, 69 % in the middle, 23 % at 45 % of
the way, none at the edge; 24 higher and lower than the cell, 14 wider.

**Shadow.** Under each item, an ellipse 86 by 14 (times the case's), black at
53 % fading to none.

**A missing disc** is dark, with `Missing` on a pill under it. **A set** has
`2 discs` on one.

**More games than fit.** A thin bar at the right edge says where the rows shown
are. A finger drags the rows.

**At rest.** After a minute with nothing pressed the case stops when it next
faces front, and nothing is drawn until something is pressed.

**Insert a disc.** Always the last item: a blank disc 100 across (times 1.5),
light blue sectors, a grey hub, a hole. Its caption `Insert a disc` is under
it on a dark pill, `#1c1c1e` at 88 %. It opens the file picker. A desktop
window has none, and says:
`Drop a disc image (.cue, .iso or .bin), or a folder of them, on this window.`

When it is selected the header's right shows `Insert a disc`, and Play, Options
and Saves give way to one button, `Insert a disc`.

**Continue.** A row under the grid, only in a build that can go on from where
the game was left. Today that is the web page. The native launcher has none.

**A version notice** (`Test version. ...`) is above the foot on a phone, at its
right in a wide window.

## The foot

In this order, always: Play, Options, Saves. A set of discs adds Disc, and more
rows than fit add Page where there is room and no finger to drag with.

| Word | Touch or PlayStation pad | Xbox | Nintendo | Keyboard |
|---|---|---|---|---|
| `Play` | cross | A | B place, its letter | Enter |
| `Options` | triangle | Y | its letter | S |
| `Saves` | square | X | its letter | A |
| `Disc` | L1 R1 | LB RB | L R | [ ] |
| `Page` | L2 R2 | LT RT | ZL ZR | PgUp PgDn |
| `Back` | circle | B | its letter | Esc |

Every button is matte plastic: one flat colour, a thin dark edge (1 point of
black at half), and a small soft shadow (2 down, 3 soft, black at a third). No
bright spot and no light rim; an earlier build had both and looked glossy.

A button of the foot is a disc 30 across, `#26272a`, and the shape in its
colour with round ends, 2.6 of 24 thick. A letter is in the pad's colour. A
keyboard key is the same material with a corner of 6. The buttons are those of
the device used last. Each is a button for a finger and the mouse as well.

A phone puts them across the width; a window from the left margin, 42 apart.

## Panels

Options, Saves, settings, the action list, questions, errors and notices are
one panel: `#19191b` to `#151517`, 95 % opaque, a line of white at 18 % round
it, corners of 3, a soft shadow; everything behind it under black at 65 %. 18
inside. At most 480 wide. The heading is yellow; the line under it, soft, is the
game. A row is 48 high; the chosen one is white at 12 % with a yellow bar 3
wide on its left. Rows that remove something are in the Bad colour.

**Options** (heading `Options`, then the game's title). Rows, each where the
platform has it, in this order:

1. `Start over` (web)
2. `Settings` (native)
3. `Settings for all discs` (native)
4. `Export` (native)
5. `Remove this disc`
6. `Insert a disc` (Android)
7. `Back`

A long press on a game opens the same panel. With a keyboard in use a row shows
the key that does the same without the panel.

**Remove.** Heading `Remove this disc?`, the game's title, then:
`The disc image and the saves are kept.` where that is so, or what is lost.
Rows: `Keep`, `Remove`. Keep is chosen first.

**Saves** (heading `Saves`, then the game's title). `Place in the game` where
there is one, then each memory card: `Memory card 1` and `3 saves`, `1 save` or
`No saves yet`. Then `Back`.

**Settings** (heading `Settings`, then the game's title or `All discs`). A row
is the name at the left, the value at the right, and beside the value, small,
where it comes from (under it on a narrow picture). Its foot: `Change` (cross),
`This disc` or `All discs` (square), `Clear` (triangle), `Back` (circle). With
no room for all, Clear goes first; it is in the action list too.

**Leaving a game.** Heading `Back to the library?`, `Play since your last save
is lost.`, then `Keep playing` and `Library`. On the web, where the place is
kept, the pause panel stands for it.

**A notice** is a small panel above the foot, one or two lines, until the next
press.

**An error** is a notice with the Bad colour on its line: what happened, then
what to do. A game that stopped: `The game stopped: ` and the last line it
printed.

## The loading room

Shown while a disc is read or made ready, and only then. Dark blue, a light in
the middle: `#2a5fd0` at 0, `#12307c` at 30 %, `#060f33` at 62 %, `#01030d` at
the end, 60 % by 34 % of the picture, at 50 %, 46 %; on a picture wider than
high, 34 % by 60 %. Seven cubes of glass, one large in the middle, turn slowly,
a turn in 14 to 32 s. A face is `#dff1ff` at 40 % to `#7fb2ff` at 13 % to
`#1c4bb0` at 33 %, corner to corner, with a line `#cfe6ff` at 40 %.

Under them, on a phone or in a window: the step at 19 points in `#dcebff` with
a blue glow, and the title at 14 in `#8fb2e8`.

| Step | When |
|---|---|
| `Reading the disc` | a disc is copied or looked at |
| `Getting the game ready` | its code is converted |
| `Starting the game` | the game's own window is next |

A progress line only where the progress is known. The work comes first: the
room takes at most 3 % of one processor core, by drawing less often.

## The controllers

Where the buttons are, and where they answer, is each platform's own (natively
`core/touch.odin`, on the web `web/pad.js`). Only this is shared.

| | PS2 disc | PS1 disc |
|---|---|---|
| Body (upright) | `#2a2b2f` to `#17181b` at 40 % to `#0e0f11` | `#d2d1cd` to `#bdbcb8` at 45 % to `#a3a29e` |
| Button, top to bottom | `#303135` to `#2a2b2e` | `#4b4b4f` to `#444448` |
| Button held | `#141416` | `#232326` |
| Words and arrows on a button | `#d2d3d9` | `#d2d3d9` |
| Words on the body | `#c6c8cf` | `#34343a` |

- The d-pad is four keys, each pointing at the middle, with a small full arrow;
  they and the face buttons, with the shapes in their colours, are each in a
  shallow round well: black at 11 %, and the shadow of its upper edge.
- A stick's knob is `#2b2c2f` on both, all but flat: a faint ring of `#35363a`
  at 80 % of the way out is its dish.
- Menu is a small red bar, `#e23b34`, with little of its light round it.
- L1, L2, R1, R2 have corners of 9. Select is a small bar, Start a small
  triangle pointing right. L3 and R3 are round.
- **Pressed**: the button is darker and a point lower, its shadow is gone, and
  its shape is larger and stronger, its word white.
- **Over the picture** (a phone on its side, or a picture that leaves the pad no
  room): no body, and the game shows through the buttons: a black one is at
  74 %, a grey one at 60 %, a pressed one at 88 %. Shapes and words are at 92 %:
  on the black beside a 4:3 picture they could not be made out. A PS1 disc's
  buttons there are light grey (`#cac9c5` to `#c0bfbb`, held `#4a4a47`), their
  shapes with a black edge and their words black, as there is no grey body to
  tell them by.
- **Upright**, where the picture leaves room above and below, the body is all
  round it. Where Select stands over Start, their words are under them, and
  there are no wells: they would meet.

## Decided

Where the first drawing and the launcher disagreed:

- **One mapping for a pad.** The launcher had settings on Square and export on
  Triangle; the drawing had Options on Triangle and Saves on Square. The
  drawing's, on every platform. Export and Remove are rows in Options. Every
  keyboard key the launcher had still works.
- **Buttons follow the device.** The drawing had coloured shapes always. A
  player with an Xbox pad or a keyboard has no cross to press.
- **A darker grey.** White on the drawing's light grey is 2.4 to 1. A dark band
  behind the header was tried and showed as a stripe; the whole gradient is
  darker instead.
- **Swing 30 degrees**, as the launcher had, not the drawing's 38, which hides a
  PS1 cover.
- **Cases smaller when there are many games**, so a large library is not two
  rows at a time.
- **Inter**, which the drawing was set in, not the visitor's own font, so that
  the web page and the launcher have the same letters.

## Where the old footer and header went

The launcher's footer had `Tab settings`, `X export` and `PgUp PgDn page`, and
its header the counts and the check's result. Nothing is gone, and every old key
does what it did:

| Before | Now | Its old key |
|---|---|---|
| settings | `Settings` in Options | Tab |
| export | `Export` in Options | X |
| remove (a missing disc) | `Remove this disc` in Options | Delete |
| page | `Page` in the foot when there is more than fits | Page Up, Page Down, L2, R2 |
| disc | `Disc` in the foot of a set | [ ], L1, R1 |
| `Library: 7 games`, `4 PS2, 3 PS1` | `Your games`, `4 PS2, 3 PS1` | |
| `compat: not run` | the same, under the title | |

`S` (Options) and `A` (Saves) had no use before. An Xbox pad's `A` is a round
button and the key a square cap, and only one device's are shown at a time. On a
controller two buttons changed: X had settings and Y export (Y also removed a
missing disc); X is Saves now and Y Options, whose first row is `Settings`. On
the settings screen both do what they did.
