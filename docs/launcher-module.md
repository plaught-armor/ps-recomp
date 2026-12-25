# The launcher as a module

There is one launcher: the package `launcher/`. It holds what is on the screen,
what each press does, where things are, and every pixel: letters, cases, save
icons, panels, the foot, the loading room and the buttons of the touch
controls. It knows no platform: no files, no clock, no threads, no window. A
host gives it those.

| Host | Where | Runs |
|---|---|---|
| Desktop and the Android app | `play/launcher*.odin` | the package, in `play` |
| The web page | `web/` | `launcher.wasm`, built from `launcher/wasm` |

What it looks like is [the look](look.md).

## Build

```sh
sh launcher/wasm/build.sh out/launcher.wasm
```

The module imports nothing. It holds Inter; the Japanese font
(`core/fonts/MPLUS1p-Regular.ttf`, 1.3 MB) is the host's to give when
`needs_font()` says a title wants it.

## What it exports

Numbers are `i32` unless said. Text is UTF-8. `ms` is any clock in milliseconds
that only goes forward (`performance.now()`), as `f64`.

Bytes go in through one buffer: call `input(n)`, write `n` bytes at the address
it returns, then the call that reads them. The memory can grow in any call, so
make the views on `memory.buffer` again after each.

| Export | Does |
|---|---|
| `memory` | |
| `init(flags)` | Starts, or starts again with nothing. Flags: 1 there is a file picker, 2 settings, 4 settings for all discs, 8 export. An item whose flag is not set is left out. |
| `input(n)` | Room for `n` bytes. Returns the address. |
| `font(n)` | The font for characters Inter lacks. 1 when it reads. |
| `needs_font()` | 1 once something to draw had such a character and `font` was not called. Ask after `library`. |
| `inset(top, right, bottom, left)` | Device pixels a phone's notch and bars take. Both sides keep the larger of left and right, so the picture stays in the middle. |
| `size(w, h, dpi: f32)` | The canvas on the screen, in device pixels, and for a phone or tablet its density: `160 * devicePixelRatio`. 0 for a desktop window. The module then chooses its picture's size, smaller. |
| `width()`, `height()` | The picture's size: a canvas's `width` and `height`. Its style stays the size on the screen, and the browser stretches it, smoothed. **Every other place, of the pointer, `rects` and `words`, is in this picture's pixels.** |
| `device(d)` | Whose buttons to show: 0 keyboard, 1 PlayStation pad, 2 Xbox, 3 Nintendo, 4 touch. |
| `library(n)` | The games, as below. The game chosen before stays chosen, by its key. |
| `choose(game, disc)` | Select a game, and a disc of its set; game -1 is the Continue row. |
| `cover(game, w, h)` | The game's cover, `w * h * 3` bytes of red, green, blue in the input buffer. At most 512 on a side is enough. `w` 0 takes it away. |
| `icon_ps1(game, n)` | The game's save icon from a PS1 card's file, or a save's title and icon frames alone. 1 when it reads. |
| `icon_ps2(game, sys, ico)` | From a PS2 save: `sys` bytes of `icon.sys`, then `ico` bytes of the icon it names. 1 when it reads. |
| `settings(n)` | The rows of the settings screen, as below. Give them when a command asks. |
| `saves(n)` | The lines of the Saves panel: `Memory card 1`, a tab, `3 saves`. Give them when a command asks. |
| `options(n)` | The host's own rows in Options, before Back: `row` lines, as below. |
| `panel(n)` | A panel of the host's own, as below; `n` 0 closes it. |
| `choose_row(id)` | Choose a row of the open panel, by the host's id. |
| `over(on)` | 1: a panel stands over the game's own picture. `pixels` then holds the panel and the dark round it with their opacity (not multiplied) and nothing of the library. |
| `resume(n, w, h)` | The place to go on from, under the grid: its title, a tab, when it was left; then `w * h * 3` bytes of its last picture. `n` 0 takes it away. |
| `version(n)` | A steady line above the foot, or at its right. `n` 0 for none. |
| `heading(n)` | The words at the header's left. `n` 0 for `Your games`. |
| `notice(n, bad)` | Show a line of text until the next press; `bad` 1 for an error. |
| `action(a)` | A key or a pad's button. Returns a command. |
| `pointer(kind, x, y, clicks, ms)` | The mouse or a finger, in the picture's pixels. Kind 0 down, 1 moved while down, 2 up, 3 cancelled. `clicks` 2 for the second of a double click. Returns a command. |
| `tick(ms)` | A long press comes true here. Call before `draw`. Returns a command. |
| `next(ms)` | Milliseconds until something moves, -1 when nothing will. Wait that long, or for an event, then `tick` and `draw`. |
| `draw(ms)` | Draws. Returns how many rectangles changed; 0 when the picture is as it was. |
| `rects()` | Those rectangles: `x, y, w, h` each, 32-bit. |
| `pixels()` | The picture: `w * h * 4` bytes of red, green, blue, 255. |
| `get(what)` | 0 the chosen game, 1 its disc, 2 1 when the blank disc is chosen, 3 the settings row, 4 which way it changes (-1 or 1), 5 the settings' scope (0 this disc, 1 all), 6 1 when something is open that Back closes, 7 the id of the host's row, 8 which way that changes (-1, 0 chosen, 1) |
| `room(n)` | The loading room, shown instead of everything else, as below; `n` 0 leaves it. |
| `words()`, `words_len()` | What can be read and pressed now, as below: the address, and then how many bytes. |
| `words_rev()` | Another number when that list has changed. |
| `press(id)` | Does what a tap on that word does. A game already chosen plays, and a setting changes. Returns a command. |
| `place(w, h, top, right, bottom, left, density, size, sticks)` | Where the touch controls are when the player has not moved them, as below. All `f32` but `sticks`. |
| `pad(kind, w, h, skin, held)` | One part of the touch controls, as below. Returns its address: `w * h * 4` bytes of red, green, blue, opacity, not multiplied. |
| `fault()` | After a call trapped: the address of a line, ended by a 0, that says why. |

### Actions

| | | | |
|---|---|---|---|
| 1 Up | 2 Down | 3 Left | 4 Right |
| 5 Page up | 6 Page down | 7 Ok (Enter, cross) | 8 Launch (Start) |
| 9 Add (Insert) | 10 Back (Esc, Backspace, circle) | 11 Menu (Tab) | 12 Remove (Delete) |
| 13 Export (X) | 14 Previous disc ([, L1) | 15 Next disc (], R1) | 16 Options (S) |
| 17 Saves (A) | 18 Scroll up | 19 Scroll down | 20 Triangle |
| 21 Square | | | |

A pad's triangle (Y) and square (X) are 20 and 21: what they do depends on the
screen. The wheel is Up and Down.

### Commands

What the host does now, after `action`, `pointer` or `tick`:

| | Command | The host |
|---|---|---|
| 0 | None | nothing |
| 1 | Quit | |
| 2 | Launch | plays the chosen disc, from where it was left if a place is kept |
| 3 | Restart | plays it from its start (`Start over`, after the question) |
| 4 | Add | opens the file picker |
| 5 | Export | |
| 6 | Remove | takes the chosen disc away (the question was answered), then `library` |
| 7 | Settings | gives the rows for the scope `get(5)`: the screen opened, or changed scope |
| 8 | Change | changes row `get(3)` by `get(4)`, then `settings`, and `notice` if it cannot |
| 9 | Clear | clears row `get(3)`, then `settings` |
| 10 | Saves | gives the lines of the panel with `saves` |
| 11 | Select | another disc is chosen; nothing need be done |
| 12 | Row | the host's own row `get(7)` was chosen, or changed by `get(8)` |
| 13 | Closed | the host's own panel was closed |
| 14 | Continue | goes on from the place given with `resume` |

A page may open a picker, start sound or fill the screen only when a finger is
lifted or a key pressed. So 2, 3, 4, 5, 12 and 14 never come from `pointer` kind
0 or from `tick`: a press that asks for one gives it at kind 2.

### The games

One line each, tabs between:

```
game	<key>	<title>	<ps1 or ps2>
disc	<serial>	<what the check said, or empty>	<flags>	<a word of the host's own>
```

A `game` line, then a `disc` line for each disc of its set. The key is the
host's own name for the game. Flags are a sum: 1 missing, 2 can be removed, 4 a
place is kept to go on from (Options then has `Start over`), 8 removing it
deletes the host's own copy of the image, which the question says. The host's word
stands after the serial (`kept today 12:30`). A tab or a line's end in a title is
a space.

Icons, covers and the chosen game go with the games: give the icons and covers
again after each `library`.

### The settings

One line a row: the label, the value, where it comes from (`this disc`, `all
discs`, or empty), and `1` when it cannot be changed.

### The host's own panels

One line each, tabs between; `panel` and `options` read the same `row`:

```
head	<heading>
sub	<the line under it>
text	<a paragraph; one with a tab has what follows it at the right>
row	<id>	<label>	<value, or empty>	<flags>
```

Flags are a sum: 1 the Bad colour, 2 cannot be chosen, 4 one of two values (the
value `On` is the second), 8 left and right change it, 16 chosen first. With no
row there is `Back`. A panel too high for the picture scrolls. It stays open
after a row is chosen, until `panel` is called again, which keeps the chosen row,
by its id; a row of the host's in Options closes Options.

### The loading room

```
step	<what is being done>
title	<the game>
detail	<text>
note	<text>
progress	<0 to 1; no such line when it is not known>
button	<id>	<label>
still	1
```

At most two buttons; one chosen gives the command Row. `still` stops the cubes:
`next` is -1 then and nothing is drawn until something is given or pressed.

### The words

One line each, tabs between, in reading order; an open panel's alone:

```
<kind>	<id>	<label>	<x>	<y>	<w>	<h>	<flags>
```

Kinds: `heading`, `text`, `button`, `game`, `row`, `disc` (the blank disc). The
id is for `press`, 0 for what cannot be pressed. A game scrolled away has no
size. Flags are a sum: 1 chosen, 2 cannot be chosen, 4 on, 8 the Bad colour.

### The touch controls

`place` gives their places on a screen of `w` by `h` with a safe area's insets,
in any one unit; `density` is how many of it are in a CSS pixel (1 when it is
the CSS pixel), `size` the player's own size of the controls, `sticks` 0 for a
pad that has none. It returns the address of 25 rows of four `f32`: a middle x
and y, half the width, half the height. The rows are by the kinds below, but 16 is
the whole d-pad, 17 the left stick's ring and 18 the right's, and 20 the game's
picture. No size: not shown. Row 24 is the pixels of one of the look's sizes, and
how far outside a part a finger still has it.

`pad` gives a part's picture, in the size asked, which must leave room for its
shadow: the part itself is `1 / 1.4` of it. Ask for it small, at `560 / (the
screen's short side)` of the device pixels it covers (400 for a PS1 disc, never
more than 1), and let the page stretch it. That is the look, and quick.

| Kind | |
|---|---|
| 0 to 3 | cross, circle, square, triangle |
| 4 to 7 | the d-pad's up, right, down, left |
| 8 to 11 | L1, R1, L2, R2 |
| 12, 13 | L3, R3 |
| 14, 15 | Select, Start |
| 16 | nothing |
| 17, 18 | a stick's ring, its cap (0.62 of the ring's radius) |
| 19 | the Menu button |
| 20 | the ground beside or under the picture, one colour |
| 21, 22 | the PS1 pad's ANALOG, its lamp dark, lit |
| 23 | the Menu button while the game is fast-forwarded: two arrows |

`skin` 0 is black (a PS2 disc), 1 light grey (a PS1 disc); add 2 when it
touches the picture. `held` 1 is pressed.

## The same picture everywhere

`tests/launcher` makes the same calls of the module and of the same file built
into a native program: every screen at five sizes, every part of the pad, every
list of words. Each must be the same bytes. The package's own sine and cosine are
there for that: a system's differ in the last bit.

```sh
sh launcher/wasm/build.sh launcher.wasm
odin run tests/launcher -collection:ps=. -- <directory>
node tests/launcher/run.mjs launcher.wasm <directory>
```
