# The look

One design for everything people see: the native launcher (desktop and the
Android app, one code), its touch controls, and the web page, which runs the
same launcher as [a module](launcher-module.md). `launcher/` is its source.

It is drawn as a console of the time drew its own menu: a real scene of few
polygons, lit at their corners, with small soft textures, in a small picture
shown as large as the screen. The console's memory card browser and a glass room
are the idea; every shape is drawn by this project. No maker's logo, sound, font
or startup sequence. Say **PS1 disc** and **PS2 disc**.

Desktop, Android and web differ only in the number of columns, the size, the
touch controls, and what a platform cannot do. What a platform cannot do is
left out, never shown disabled or faked.

## The renderer

`launcher/scene.odin` draws everything that is not a letter or a flat panel:
triangles with a colour at each corner, a texture of 64 to 128 on a side, and
perspective. No image files: grain, fog, smoke and glass are made by code.

| | PS2 | PS1 |
|---|---|---|
| Where | the menu, the loading room, a PS2 disc's touch controls | a PS1 disc's touch controls |
| Corners | where they are | on whole pixels |
| Textures | smoothed | not smoothed, and bent (no perspective) |
| Colours | 24 bits | 15 bits, dithered 4 by 4 |
| A round thing | 20 to 28 sides | 12 sides |

Edges are not smoothed: faint steps are part of it. Open seams are not.

**The picture** is about as large as a console's, not the screen's: 512 across
on a phone upright, 854 or so when wide, more where the smallest letters would
need it (`picture_size`). The host shows it over the whole window, smoothed.
Letters are drawn into the same picture.

**Cost.** The menu's ground, its words, each case and the disc are drawn once and
kept; a frame redraws the rectangle that changed, and at rest nothing. One
desktop core took 0.3 to 0.7 ms a frame while a case swings, 0.6 to 1.2 ms after
a key, and 0.7 to 3.8 ms a frame in the loading room (`-o:speed`). It has not
been timed on a phone.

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

Letters have one hard shadow, `#18181a`, 2 pixels of the small picture right and
down, and nothing soft. A title too long is cut with an ellipsis, on its second
line.

Text is at least 4.5 to 1 against what is behind it, its shadow not counted; a button's coloured shape 3 to 1.

## Colours

| Name | Colour | Where |
|---|---|---|
| Text | `#e8e8e8` | words on the grey and on panels |
| Soft | `#dcdcd6` | second lines, details |
| Title | `#f0d048` | the selected title, panel headings, the chosen row's edge |
| Bad | `#ffc4c4` | a missing disc, Remove, an error |
| Cross | `#86a8f2` | |
| Circle | `#f26d73` | |
| Square | `#e58fc4` | |
| Triangle | `#4fc9a4` | |

## The library

**Background.** Fog on a sheet of 8 by 12 squares, lit at their corners from the
upper left, darker to the lower right. It is as light as the words on it can
stand (4.5 to 1), so nothing is laid behind the header or the foot. It does not
move.

**Header.** Left: `Your games`, then the count: `4 PS2, 3 PS1`, or with one
kind `7 PS2 discs`, and `0 discs`. A set of discs is one. Right: the selected
game's title in yellow, up to 2 lines (one that needs more is written at 78 %
first), then `PS2 disc` or `PS1 disc`, the serial, `disc 1 of 2`, how its
[check](compat.md) ended in plain words (`Not tried yet`, `Ran in the automatic
check`, `Froze in the automatic check`; nothing for a game that was played but
never checked, nor on the web, which has no check), `missing`. Two spaces and no comma between them; on a narrow picture 2 lines.

**Grid.** Cells share the width inside the margin (10 on a phone, 192 a cell at
most in a window, centred on the picture). A cell is 138 high on a phone with
12 between rows; 200 with 32 between in large text. When the games need more
rows than fit, a wide window makes the cells smaller until 3 rows fit.

**Case.** A box with a front, four sides and a back. PS2: 84 by 120 and 13 deep,
blue. PS1: 104 by 104 and 9 deep, light grey, a black strip with ridges down the
front's left. Times 1.5 in large text.

- The front is the cover, whole. A PS2 front without one has a band `#14235e`
  on top; a front without a cover is dark, `#2b2c32` to `#222328`, with the title
  in Bold in the middle.
- A thin line of the case's colour is round the front.

**Swing.** The selected case only: 26 degrees each way and back in 6 s, easing at
the ends, in perspective from 900 away. Save icons turn a full turn in 6 s. The
others stand turned 14 degrees, so that a side shows, and do not move.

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

**Insert a disc.** Always the last item: a blank disc of 28 sides,
leaning a little, two fans of colours on it, a hub, a hole. Its caption `Insert a disc` is under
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

Every button is a piece of black plastic: a low solid with cut corners, a grain,
lit softly from the upper left, never glossy (an earlier build had bright spots
and a rim, and looked it). It goes down while a finger holds it.

A button of the foot is 30 across, 20 sides, the shape on it in its colour with
round ends. A letter is in the pad's colour. A keyboard key is a slab of the same
plastic. The buttons are those of the device used last. Each is a button for a
finger and the mouse as well.

A phone puts them across the width; a window from the left margin, 42 apart.

## Panels

Options, Saves, settings, the action list, questions, errors and notices are
one panel of dark smoke, 93 % opaque, square corners, a light line along its top
and left and a faint one along the others, a hard shadow; everything behind it
under black at 65 %. 18 inside. At most 480 wide. The heading is yellow; the line
under it, soft, is the game. A row is 48 high; the chosen one is white at 12 % with a yellow bar 3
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

**A notice** is a small panel above the foot, or on a phone above the version
notice, one or two lines, until the next press.

**An error** is a notice with the Bad colour on its line: what happened, then
what to do. A game that stopped: `The game stopped: ` and the last line it
printed.

## The loading room

Shown while a disc is read or made ready, and only then. Smoke in a dark blue
light. Seven cubes of glass, one large in the middle, turn slowly, a turn in 14
to 32 s. They are light added to light: each side a cloudy texture that slides as
the cube turns, brighter the more it faces the light, with a bright strip along
its edges.

Under them, on a phone or in a window: the step at 20 points in `#dcebff`, and
the title at 14 in `#8fb2e8`, with a hard shadow.

| Step | When |
|---|---|
| `Reading the disc` | a disc is copied or looked at |
| `Getting the game ready` | its code is converted |
| `Starting the game` | the game's own window is next |

A progress line only where the progress is known. A conversion counts the code it
has compiled, of all it found: the line is empty until that is known. The work
comes first: the room takes at most 4 % of one processor core, by drawing less often. Natively
`play/loading.odin` shows it while a game is converted (its **Stop** and Esc go
back to the list).

## The touch controls

`launcher/place.odin` says where they are and `launcher/pad.odin` draws them, for
the Android app and the page alike. The page's editor moves them from there. A
finger's rules are each platform's own (`core/touch.odin`, `web/pad.js`).

**Upright**, from the top: the game's picture, clear of a cutout; L2 L1 and R1
R2; the d-pad and the four buttons; the two sticks right under those, with L3 and
R3 outside them; Select, Menu and Start in a row. The room a tall phone has left
goes above and below the whole. A short phone has smaller sticks first, then
smaller parts, and only then a smaller picture.

**On its side**: L2 L1 and R1 R2 in the upper corners, the d-pad and the buttons
under them, the sticks right under those, L3 and R3 in the lower corners, Select and Start low
in the middle. Where the strips beside a 4:3 picture have room (108 points and
the edge), everything but Select and Start is off the picture.

- No part is over another, and a finger has at least 44 points for each.
- A stick's ring is 8 points under the d-pad or the buttons, so that a thumb goes
  from one to the other without the hand moving.
- The sticks are always there. A finger anywhere on a side's half that is on no
  button takes that side's stick from where it lands: nothing leans until it
  moves. Near the stick it leans where it stands; far from it, it is drawn under
  the finger until lifted. A pad without sticks has none, nor L3 and R3.
- **MENU** is in the middle: at the bottom between Select and Start upright, at
  the top on its side. It acts when the finger is lifted on it, and does what Android's
  Back does in a game: the game waits, and the player picks fast-forward, a
  report or the library, or plays on. While the game is fast-forwarded it shows
  two arrows instead, and brings back normal speed at once.
- A port's own buttons ([porting](porting.md)) keep the d-pad and the picture
  where they were laid out for.

**The parts** are the buttons and sticks of a controller, without its body: small
models in plastic with a grain, black for a PS2 disc, grey for a PS1 disc, lit from
the upper left. They are drawn once for each state, 560 pixels to the screen's
short side (400 for PS1), and shown larger.

- **Pressed**, a part goes down and its shadow shrinks. A stick's cap moves over
  its ring.
- **Beside or under the picture** they are solid on a plain dark ground, `#0b0b0c`.
- **Over the picture** the game shows through: a black part is at 74 %, a grey one
  at 60 %, a pressed one at 88 %, what is written on it at 92 %. On a grey one
  the words there are light with a dark edge, as what is behind may be black or
  bright; else they are dark.
- L1, L2, R1, R2, Select, Start and Menu are slabs with their word on them.

## Decided

Where the first drawing and the launcher disagreed:

- **One mapping for a pad.** The launcher had settings on Square and export on
  Triangle; the drawing had Options on Triangle and Saves on Square. The
  drawing's, on every platform. Export and Remove are rows in Options. Every
  keyboard key the launcher had still works.
- **Buttons follow the device.** The drawing had coloured shapes always. A
  player with an Xbox pad or a keyboard has no cross to press.
- **Models, not flat shapes.** Flat drawings of the pad, first with shine and then
  matte, looked like a cartoon beside a real controller.
- **No controller's body** round the touch controls. A whole one, at an angle, was
  drawn; its real proportions do not fit thumbs on a screen.
- **Sticks that show.** They were drawn only under a finger, and nobody could
  know they were there.
- **Sticks close to the buttons.** Upright they were at the bottom of the screen,
  146 points under the buttons on a common phone. The owner tried it and wanted
  them near.
- **A darker grey.** White on the drawing's light grey is 2.4 to 1. A dark band
  behind the header was tried and showed as a stripe; the whole gradient is
  darker instead.
- **Swing 26 degrees**, not the drawing's 38, which hides a PS1 cover.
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
| `compat: not run` | `Not tried yet`, under the title | |

`S` (Options) and `A` (Saves) had no use before. An Xbox pad's `A` is a round
button and the key a square cap, and only one device's are shown at a time. On a
controller two buttons changed: X had settings and Y export (Y also removed a
missing disc); X is Saves now and Y Options, whose first row is `Settings`. On
the settings screen both do what they did.
