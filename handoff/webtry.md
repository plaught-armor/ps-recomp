# The test version for phones

Now 0cea757 on gh-pages 30a8b49 (HANDOFF.md has what changed). On gh-pages since 92769b0, 23 December 2026; since b6115de, 24 December, it is 2a57944: PS2 discs go to the graphics chip by themselves once a picture check passes, and the sticks stand by the buttons; since 9e9c57d, the same day, 2593175: a first start waits for that check; since 218ef43, 26f5d9a: a newer free disc replaces the stored one; since 87230e0, 00fea74: PS1 drawing on threads; since 6dcafd5, 3591775: PS1 sticks and ANALOG as in the app, and try/bof4 rebuilt on the same code (39c2599 on claude/browser-join there; opened, not played with the game's disc). What is written below was for e41bda7. The branches are pushed. Folders named here were on the cloud session.

## What is here

| | |
|---|---|
| `site/try/` | the player, for `/ps-recomp/try/` (28 MB with our two free discs) |
| `site/try/bof4/` | the Breath of Fire IV page, for `/ps-recomp/try/bof4/` |
| `shots/` | library, first run, loading, both controllers, menu, options, saves, an error; `portrait-`, `landscape-`, `1366-` |
| `fallback/try/` | the version without the launcher module, commit b4468fd (HTML library), with its own `bof4/` |

- ps-recomp: branch `claude/phone-try`, e41bda7, in `/home/user/wt/try`.
- bof4: branch `claude/browser-join`, 7430bd9, one commit, in `/home/user/wt/bof4`. Its ps-recomp is e41bda7, not 311398c as asked: the own store and the new look exist only on `claude/phone-try`.
- The branch holds card206 through `claude/launcher-look` (up to 96fcf09, before the Android merge). The owner has not playtested it. It must not reach main or `claude/phone-join` before that.
- Not taken in: what `claude/launcher-look` got later (the Android app and new PS2 graphics code). `launcher/` is the same in both.

To serve it: any static host, no headers needed. Try it with `python3 -m http.server` from a folder where `site/` is called `ps-recomp`, then open `/ps-recomp/try/`.

## Before it goes online

- `deploy.sh` empties gh-pages before it copies, so the next normal deploy removes `try/`.
- Storage space is counted for the whole site, and a browser's "clear site data" clears both players. Nothing in the page can change that.

## What was checked, on these files

On this Linux machine, in Chromium unless it says otherwise.

| Check | Result |
|---|---|
| Apart from the normal player: discs, cards, worker, caches; after Forget and an update of either; offline; no headers (`tests/wasi/try.mjs`) | 46 of 46 beside 25954f9's build; beside gh-pages' files 46 of 46 three times, and one run before those stopped at 21 of 22 |
| The page is the native launcher's picture, point for point, at 3 sizes; controls, saves, Continue, a broken or missing module (`launcher.mjs`) | 83 of 83 |
| Breath of Fire IV's own test, on its made-up disc | all pass, 29384 converted functions |

The run that stopped: the *normal* player's own page did not load within 30 s after its update, with other jobs on the machine. It did not come back; why it happened is not known.

On the same commit, built without the test version's own store:

| Check | Result |
|---|---|
| Touch (`touch.mjs`), places of the controls (`pad.mjs`) | 208 of 208, 8045 of 8045 |
| Saves after a kill, leaving the page | 6 of 6, 24 of 24 |
| A port's page (`tests/webport`) | all pass |
| WebKitGTK on Linux | 10 of 10 |

- The launcher takes 1.8 ms a picture here. It draws nothing while a game runs.
- First load: 2.16 MB packed, main's is 1.73 MB, so 0.43 MB more (free discs and the Japanese font come only when needed).

"Point for point" is the launcher's canvas. It is drawn small on purpose and stretched by the browser, as the app does it.

## Not checked

- Any real phone, Safari, or a real graphics chip. No speed on a phone is known for this page.
- Breath of Fire IV with the real disc. Its search of the build for the disc's data needs that disc, so it did not run; its check that no source file carries game data did pass.
- The new graphics switch is off by default. Here it was only switched on and off; no game was played with it in this round.

## Found and mended at the end

- `play.wasm` did not start after the last launcher merge: two SDL calls were missing in `web/sdl.js`.
- A wrong disc was refused without a word on the page the launcher draws.
- The menu button could not be moved in the editor.
