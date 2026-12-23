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
| `size(w, h, dpi: f32)` | The picture, in device pixels, and for a phone or tablet its density: `160 * devicePixelRatio`. 0 for a desktop window. |
| `device(d)` | Whose buttons to show: 0 keyboard, 1 PlayStation pad, 2 Xbox, 3 Nintendo, 4 touch. |
| `library(n)` | The games, as below. The game chosen before stays chosen, by its key. |
| `choose(game, disc)` | Select a game, and a disc of its set. |
| `cover(game, w, h)` | The game's cover, `w * h * 3` bytes of red, green, blue in the input buffer. At most 512 on a side is enough. `w` 0 takes it away. |
| `icon_ps1(game, n)` | The game's save icon from a PS1 card's file, or a save's title and icon frames alone. 1 when it reads. |
| `icon_ps2(game, sys, ico)` | From a PS2 save: `sys` bytes of `icon.sys`, then `ico` bytes of the icon it names. 1 when it reads. |
| `settings(n)` | The rows of the settings screen, as below. Give them when a command asks. |
| `saves(n)` | The lines of the Saves panel: `Memory card 1`, a tab, `3 saves`. Give them when a command asks. |
| `notice(n, bad)` | Show a line of text until the next press; `bad` 1 for an error. |
| `action(a)` | A key or a pad's button. Returns a command. |
| `pointer(kind, x, y, clicks, ms)` | The mouse or a finger, in the picture's pixels. Kind 0 down, 1 moved while down, 2 up, 3 cancelled. `clicks` 2 for the second of a double click. Returns a command. |
| `tick(ms)` | A long press comes true here. Call before `draw`. Returns a command. |
| `next(ms)` | Milliseconds until something moves, -1 when nothing will. Wait that long, or for an event, then `tick` and `draw`. |
| `draw(ms)` | Draws. Returns how many rectangles changed; 0 when the picture is as it was. |
| `rects()` | Those rectangles: `x, y, w, h` each, 32-bit. |
| `pixels()` | The picture: `w * h * 4` bytes of red, green, blue, 255. |
| `get(what)` | 0 the chosen game, 1 its disc, 2 1 when the blank disc is chosen, 3 the settings row, 4 which way it changes (-1 or 1), 5 the settings' scope (0 this disc, 1 all), 6 1 when something is open that Back closes |
| `room(n)` | Show the loading room: the step, a tab, the title. `n` 0 leaves it. While it shows, `draw` draws it and `next` says when. |
| `pad(kind, w, h, skin, held)` | One button of the touch controls, as below. Returns its address: `w * h * 4` bytes of red, green, blue, opacity, not multiplied. |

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

### The games

One line each, tabs between:

```
game	<key>	<title>	<ps1 or ps2>
disc	<serial>	<what the check said, or empty>	<flags>
```

A `game` line, then a `disc` line for each disc of its set. The key is the
host's own name for the game. Flags are a sum: 1 missing, 2 can be removed, 4 a
place is kept to go on from. A tab or a line's end in a title is a space.

### The settings

One line a row: the label, the value, where it comes from (`this disc`, `all
discs`, or empty), and `1` when it cannot be changed.

### The touch controls

Where a button is, and what answers, stays the host's. This gives its picture,
in the size asked, which must leave room for its shadow: the button itself is
`1 / 1.16` of it.

| Kind | |
|---|---|
| 0 to 3 | cross, circle, square, triangle |
| 4 to 7 | the d-pad's up, right, down, left |
| 8 to 11 | L1, R1, L2, R2 |
| 12, 13 | L3, R3 |
| 14, 15 | Select, Start |
| 16 | the hollow behind the d-pad or the face buttons |
| 17, 18 | a stick's ring, its knob |

`skin` 0 is black (a PS2 disc), 1 light grey (a PS1 disc); add 2 when it lies
over the picture. `held` 1 is pressed.

## The same picture everywhere

`tests/launcher` draws every screen at four sizes in the module and in a native
program and compares every byte. The package's own sine, cosine and arc tangent
are there for that: a system's differ in the last bit.
