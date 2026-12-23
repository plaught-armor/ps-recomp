# Breath of Fire IV in the browser: 5-minute test

You need your own US disc (SLUS-01324) as a `.cue` with its `.bin` files. The
page holds none of the game and uploads nothing.

Serve the folder `site/` from a static host with HTTPS, or on a computer with
`python3 -m http.server 8000 --directory site` and open
http://localhost:8000. A phone needs the HTTPS address: plain http from
another computer will not do.

1. **Opens.** The heading is "Breath of Fire IV". If it says the page must
   reload, let it.
2. **Wrong disc.** Pick any other PS1 disc and press Start. A box says the
   page plays SLUS-01324 and names your disc. Skip this if you have none.
3. **Right disc.** Pick the `.cue` and all its `.bin` files together. Press
   Start. It says "Converting"; do not press Skip. Then the game starts.
   Note how long converting took.
4. **Port features.** Start a new game or load a save. In the camp menu,
   Setting should have **Extras**. On the field there is a round minimap.
5. **Options.** Open "Options" on the page, set Random battles to None,
   reload, press Play next to the disc. Walk in a dungeon: no battles.
6. **Kept.** Save in the game, wait a few seconds, reload, Play: is the save
   there? (On a page built without the saves branch, a save is kept only when
   the run ends, so this is expected to fail there.)

Please send: phone or computer and browser, the converting time, whether it
kept full speed in town and in battle, and anything that looked or sounded
wrong. If it stops, press "Save a report" and send the file.

## By itself, on your PC

In a checkout of bof4-recomp on branch `claude/browser`, with the disc there:

    python3 tests/web.py --browser --disc "Breath of Fire IV.cue" --ps-recomp <ps-recomp checkout>

It builds the page, checks that `play.wasm` holds no part of the disc, starts
a new game in Chromium, and leaves pictures and the log in `tests/local/web/`.
It needs Odin, genisoimage and Node with Playwright. The button timing at the
title was written without the disc: if its note says the route did not reach
the field, look at the pictures before calling it a fault.
