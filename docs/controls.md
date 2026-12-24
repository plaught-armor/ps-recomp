# Controls

## Controller

A game controller works with the usual layout. Buttons map by position:

| Controller | PlayStation |
|---|---|
| A / B / X / Y | Cross / Circle / Square / Triangle |
| LB / RB | L1 / R1 |
| Triggers | L2 / R2 |
| Stick clicks | L3 / R3 (PS2) |
| Back | Select |
| Start | Start |

Controllers can be plugged in or out while a game runs.

On the PS1 the first controller is a DualShock in port 1 and the second one is
in port 2. From the third on, all are on a multitap in port 1. `PS_MULTITAP=1`
or `2` puts a multitap in that port however many there are, for a game that
looks for one when it starts, and `PS_PLAYERS=1` has every controller drive
player 1.

On PS1 the left stick is the d-pad while the pad is in digital mode, so it
walks in games older than the DualShock. In analog mode the game reads it.

On a touch screen the PS1 pad shows both sticks when the game switches the
DualShock to analog mode, else the left one. A game that leaves that to the
player has an ANALOG button, as the pad does: it lights red with both sticks on.
Older games that know only the first pad may stop answering while it is on;
press it again.

## Keyboard

The defaults differ by console:

| PlayStation button | PS1 | PS2 |
|---|---|---|
| D-pad | Arrow keys or W A S D | Arrow keys |
| Cross | E | Z |
| Circle | Esc or left Shift | X |
| Square | Tab | A |
| Triangle | Space | S |
| L1 / R1 | Mouse wheel | Q / W |
| L2 / R2 | Q / R | 1 / 2 |
| Start | Return | Return |
| Select | Backspace | Right Shift |

On PS1, the left and right mouse buttons are also Cross and Circle.

## Window keys (PS1)

| Key | Does |
|---|---|
| F11 or Alt+Return | Fullscreen on or off |
| P or Pause | Pause or resume |

## State keys (PS2, FLAT build)

| Key | Does |
|---|---|
| F5 | Save the slot |
| F6 | Next slot (1 to 9) |
| F9 | Load the slot |

A slot is `<data dir>/states/<serial>-<slot>.state`. Each save or load
prints its path and time to stderr. `PS_STATE=-1,<frame>,<file>` loads a
state file at that frame. A native build loads a FLAT build's state file
(its load line says `(a FLAT build's)`) but saves none: F5 prints
`state: saving needs the FLAT build (S6); F9 loads its files`. Netplay
turns the keys off.

A key the game's layout already uses for a button (such as P) keeps that
button instead.

The [launcher](launcher.md#keys) has its own keys.
