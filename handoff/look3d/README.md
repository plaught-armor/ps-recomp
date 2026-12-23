# The look, as a working model

`phone.jpg` (menu and loading) and `computer.jpg` show it, `touch.jpg` the touch
controls. `pad4.html?2` draws the PS2 controller, `pad4.html?1` the PS1 one
(`&d=x,L1` pressed, `&t` a tilted stick), `menu.html`
the menu, `menu.html?room` the loading room. Serve the folder, with
`delaunator.min.js` from npm's delaunator 5.1.0 (ISC) put beside the pages.

It is a model to build from, not code to ship: the launcher gets its own
renderer. The pictures of the game are our own free disc's, Windward Light.

**The touch controls are `parts.html`** (`touch.jpg`; `?1` for PS1, `&full` over a
filled screen, `&d=x,L1` pressed, `&t` a tilted stick): separate buttons and
sticks laid out as most emulators do. The owner tried a whole controller first
(`pad4.html`) and dropped it for touch: "Just keep the style of the buttons and
analog sticks is all". The controllers in `phone.jpg` are older still. `pad4.js`
stays because `parts.js` uses a function of it.

The finished thing, from the real launcher: `launcher-phone.jpg`,
`launcher-computer.jpg` and `touch.jpg`. `docs/look.md` on `claude/launcher-look`
is the reference now; the models here are how it was agreed.
