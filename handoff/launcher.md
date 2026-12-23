# Launcher and touch controls: status

Branch `claude/launcher-look`, all committed. The design is in `docs/look.md`.

## Pictures

- `before-<size>`: the old launcher. `after-`, `empty-`, `many-`, `options-`, `saves-`, `settings-`, `room-<size>`: now.
  The build draws a smaller picture and stretches it to the window; so are these.
- `pad-<size>-ps2`, `-ps1`: the touch controls over one homebrew scene. `pad-2340x1080-ps2-wide-picture`: over a full-width picture.

## Cost (one core of this computer, -o:speed, not a phone)

| | old | new |
|---|---|---|
| 1280x720, a frame / after a key | 0.64 / 1.57 ms | 0.56 / 0.94 ms |
| 1920x1080 | 1.10 / 4.32 | 0.54 / 1.01 |
| 1080x2340 | 1.76 / 7.02 | 0.61 / 1.00 |
| 2340x1080 | 1.47 / 6.83 | 0.36 / 0.89 |
| loading room, seven sizes | - | 0.9 to 3.9 ms a frame |

At rest (a minute without a press) the window used no processor time in 10 s.
Its case swinging, the whole process used about 40 % of a core here, where a software renderer also
puts the picture on the screen.
A conversion on all cores took as long with the room as without. On one core: 12.5 to 15.0 s against 12.1 to 12.8 s.

## Checked

- tests: play, core, host_frames, psx_pads, psx_wide_*, psx_mod*, psx_port_hook, compat, data, learn, rollback, state_flat, ps2_kernel, ps2_interp, read_dir, mod_api pass (28 jobs with ps2_iop).
- 230 launcher pictures, every pad part and every place are the same bytes from the wasm module, x64 and (before MENU, launcher/ unchanged since) arm64 under qemu.
- Pad places: 13 screens, both ways, cutouts, three sizes: nothing overlaps, 44 points for a finger.
- A real window (Xvfb): keys, mouse, Options, Saves, Settings, Play, Stop and Esc in the loading room, a game started and ended.
- PS1 and PS2 homebrew with a phone-sized window: the picture on top, Start begins, a stick makes the character run, MENU answers.
- Type checks: x64, arm64, Android, wasi, Windows, macOS; javac against android-35.

## Faults and what is not checked

- `ps2_iop` fails here, and the same on the base commit (run as root: "the write fails").
- `play`'s `orphan` test fails now and then on this busy computer ("the child still runs 2s after its parent ended"); it passed in the last run. Not looked into.
- The whole test list was not finished: it was stopped among the GPU tests, which nothing here touches.
- Nothing has run on a phone or tablet: not the cost, the cutout, nor MENU's question. No APK was built from this branch.
- No controller was tried in the real window (the play tests drive one).
- The loading room does not say how far a conversion is.

## Merging

- Files outside launcher/, fonts and touch drawing: play/ (13 files), core/{touch,input}.odin, psx/host/{touch,touch_layout,window,platform}.odin, ps2/host/{touch,platform}.odin, Look.java, PlayActivity.java, ci.yml, docs, tests/play, tests/launcher.
- The Android branch's check (Action/Command .Check, PERF_CHOICE, a button beside the removed "add" one) fits as a row in Options; PhoneCheck.java's AlertDialog should go through Look.show; main.odin's perf_init.
- Controller buttons in the list are now X (square) Saves, Y (triangle) Options.
- PlayActivity.MENU is COMMAND_USER + 16, as the Android branch has + 3. Both add a case to onUnhandledMessage.

## After the merge (claude/launcher-look 26598e1)

- claude/android-app 5608fac merged. "Check this phone" is a row in Options; its questions and its result are in the look.
- Loading room: the bar is the instructions compiled, of all found. On the 24,523-function test disc: 2.5 s to find them (empty), 6.8 s compiling (even), 1.7 s storing (full).
- Orphans: the compat child ended in time, but this machine's first process reaps orphans up to 2 s late and the test counted that as running. A game's conversion, though, really did run on to its end after the run was killed (seen: 8 s more); it now dies with the run, with a test.
- Tests: play, core, launcher, host_frames, psx_pads, ee_spin*, native, learn, convert_left, ps2_kernel, gs_* and 28 others pass. ps2_iop fails one check when run as root, as before the merge. gsc: 618 streams, 0 wrong. gs_hw: the six parts one after another, 29 to 134 s each, all pass (all at once is too much for this machine).
- APK 1388: signed with the same key, VIBRATE only, 16 KiB segments, no symbol missing from API 29. The same source built for arm64 Linux converts and plays the four bundled discs under qemu, 16 pictures equal to software on x64; the compute GS on lavapipe draws the same 16.
- Not run: the APK itself, on any phone or emulator; its own child binary (it needs Android's linker); how a run ends its child on Android; the wasm tests; tests/ps2autotests.
