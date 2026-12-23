# Join: status, round one

Branch `claude/phone-join` at 4a72466 (worktree join).
`site/` is that commit built by web/build.sh (-o:speed, no wasm-opt). It needs
the owner's playtest before main.

## In it
| part | commit |
| --- | --- |
| saves | a03fcc8 |
| touch | 461e396 |
| gsstream (PS_GSGPU off, no page turns it on) | 84c81dc |
| homebrew | d712c2b |
| vumath (last merge, revert 4a72466 to take it out alone) | 87cf406 |

Not in yet, cleared for round two in this order: portweb 7b73c76, ps1exact
fbc630b, ps2exact a25da7a, then tests/run.py whole.

## What the join itself changed
- Leaving or pausing the phone page stores the state and card writes before the
  run is held. One copy-progress path. Continue and Start over on the phone.
- The Node test runners lacked the save state imports (a fault of the saves
  part): fixed in all nine and in vumath's.
- tests/ee_loops crashed on x86-64: it called code at offsets from before the
  code is moved. A fault of the test, fixed inside the vumath merge.

## Run on this build (4a72466)
- save.mjs 6 of 6; kill.mjs 30 kills, nothing lost; leave.mjs 24 of 24 (PS1 and
  PS2); touch.mjs 175 of 175; touch-webkit.mjs 9 of 9.
- state.mjs: PS1 the same machine; PS2 (tris) 480 hashes, 0 differ.
- play.mjs, 240 vblanks: field, tris (PS2) and Cube (PS1) hash the same as main
  25954f9. field, tris and pal the same with and without vumath.
- windward playing itself (autoplay.iso), Chromium, phone size and desktop:
  from power on to its ending, 0:56.10 as the native build. Interpreted, see below.
- WebKitGTK on Linux: tris picked and drawn on the desktop page (screenshot).

## Run on the build before vumath (ee121d4), not repeated
- Cube started and drawn in Chromium at both sizes, and in WebKitGTK.
- save.mjs, kill.mjs (40), leave, touch, touch-webkit, state: all passed.
- Native: iop_learned, wasm_sigs, state_flat, rollback, gs_stream, gs_scanout,
  gs_pixel, psx_bios, psx_flat_switch pass. ps2_iop stops at "mc2 flush", as
  on main (it needs a user that is not root).

## vumath
- Native: vu_round, ee_loops, vu_native, ee_native, vu_macro, vu_micro,
  ee_learned, ee_unwind, ee_emit pass. Wasm: vu_round (30 million results),
  ee_loops pass. vu_programs is a shared package, not a test.
- Frames in 40 s of tris, Chromium, runs alternating on a busy machine:
  without 238 429 402 362 (mean 358), with 436 475 323 365 (mean 400). The
  runs spread more than the means differ: no gain or loss shown.
- Node CPU seconds, one run each, without / with: tris 32.0 / 39.9,
  field 16.2 / 17.7, pal 23.8 / 23.6. Also noisy, and no gain.

## Known wrong
- On main too: windward and autoplay do not convert in the browser ("wasm32
  entry without a block", recomp/r5900/native.odin:2006). The function
  00110000..00110008 is given an entry at 00110008, its own end, by
  interior_entries, and the assert ends the whole conversion. The page falls
  back to the interpreter, so the game plays but slower. Real games may hit
  it. Not fixed here. With the assert skipped, 525 functions converted; that
  code was not run.
- windward-ps1 stops with "unimplemented BIOS B(04h)" until ps1exact is in. So
  no PS1 disc has been played to an ending.

## Not seen
- Any iPhone or Android phone; speed on a phone; a commercial game.
- Storage, conversion and Continue in WebKitGTK: it has no OPFS access handles.
