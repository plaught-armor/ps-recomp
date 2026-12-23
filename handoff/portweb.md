# Ports on the web: status

Branches: ps-recomp `claude/phone-portweb` 7b73c76, bof4-recomp
`claude/browser` fd2422d. Not pushed. `site/` is the bof4 page, -o:speed,
built from 7b73c76 and bof4 38cc5a1 (fd2422d changes only tests).

## Seen running
- tests/webport (a PS1 program and port of our own), Chromium: hooks right on
  converted code, on a function left to the interpreter, and before and after
  learned code is swapped in mid-run; patch, option, wrong disc, kept file.
- The same in WebKitGTK on Linux, interpreted only: it could not store a disc
  here, so conversion, the swap and storage are not seen in that engine.
- bof4 page in Chromium on a made-up disc with none of the game: 29384
  functions converted, all features start (79 hooks), no errors. Wrong discs
  are refused with a clear line.
- 18 runs of the existing PS1 tests and the new psx_port_hook, plain and FLAT.

## Not seen
- Breath of Fire IV itself: no disc here. No phone, no iPhone, no speed.
- bof4's native build was type-checked against the pinned and the new
  engine, not built or run.
- bof4's hooked functions that switch threads, on the real loader.

## Mods (OWNER_MODS.md)
A port's hooks use the mods' tables, signed overlay entries and thunk idea,
and mods stack over them (tested). They are not mod chains: those name guest
functions and need the game's first code words, which the page must not hold.

## Merging
- web/play.js conflicts with the saves and cloud branches (playStored, the
  Start button). `play.js-merged-with-saves.js` here is a resolution, tried
  in Chromium with tests/webport.
- That branch's save states hold the game's memory, not a port's own
  variables. Untested with a port: pass `keepState: false` when PORT is set
  until someone has checked it.
- psx/bios/bios.odin with ps1exact: keep both, ending `switch_to(i, true)`.
- Until the saves branch is in, memory cards and bof4.ini are stored only when
  a run ends.
- bof4's ps-recomp submodule must move to the merged engine for port/web.
