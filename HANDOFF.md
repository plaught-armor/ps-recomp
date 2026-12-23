# Handoff: the phone and browser work of 23 December 2026

For whoever works on ps-recomp next, a person or a Claude session on another
machine. It says what was made, why, what has been checked and what has not.
All of it starts from main at 25954f9. **Nothing here is in main.** The owner
playtests before anything lands.

Last updated 23 December 2026, 18:36 UTC. It is updated, and the branches are
pushed, each time a part finishes. Branches marked "in progress" move on; `git log
origin/main..origin/<branch>` is the truth, and commit messages hold the
detail. `handoff/` has the notes of single parts as their authors left them;
"(cloud session)" there is a path that existed only on that machine.

**Start here on another machine:**

```sh
git fetch origin
git show origin/claude/handoff:HANDOFF.md
```

While the cloud session is still working, do not commit to these branches:
start your own from them. If you change something here, say so in your commit
message, so the next one to read it knows why.

## Decisions, and the reasons

| Decision | Why |
|---|---|
| Goal: run every PS1 and PS2 game, on a phone too | The owner's goal. The faults list comes before any one game |
| Android gets an app, and it comes first | The app was already begun in `android/`. It may run native code and ask the phone to keep its clock up; a page cannot |
| iPhone gets the browser player only, no iOS app | The owner's choice. App Store apps may not run code made at run time, and GPL-3.0 sits badly with the store's terms |
| PS2 drawing in the browser moves to WebGPU compute | Exact GS blending needs reads of the frame being drawn. A compute rasteriser gives that without fragment interlock, which phones often lack. Same shape as the owner's own WEBGPU-GS design |
| A recorded stream between the engine and that renderer | The renderer can be tested word for word against the software GS on saved scenes, with no game |
| Saves are journalled by the game's own Worker | Main lost a save made just before the tab was killed (0 of 10 loaded). The page's thread was too late under load (7 of 10). Written by the Worker before the game goes on: 10 of 10 |
| Free PS2 and PS1 programs in `tests/homebrew` | Tests that anyone can run, with no commercial disc in the repository or in CI |
| PS1 programs with their own exception handler run in a plain interpreter | Native code cannot follow them: it has no load delays and leaves no trace of where it was. The program changes over by itself; `PS_PLAIN=1` or `0` forces it |
| The WebGPU GS has two settings | `gpu=exact` draws some large primitives that read their own frame one after another, which may be slow. `gpu=1` lets them overlap: 2.0% of changed words differed in 24 scenes made to provoke it, some by a lot. Compare both on a real GPU before choosing a default |
| A PS2 system call that is not served no longer stops the game | It writes a line to stderr, counts as a gap and returns 0, as `--compat` already did: going on may work, stopping never did. So look for `kernel: unimplemented syscall` when a game misbehaves |
| Bit-exact FPU add and multiply are off by default (`PS_FPU_EXACT=1`) | Their cost. Try it on a game whose physics or collisions go wrong |
| Cards 206 and 216 are not merged | They wait for the owner's playtest. Leave room for them |

## Branches

| Branch | What | State |
|---|---|---|
| `claude/phone-join` | The web player with saves, touch, the GS stream, the free discs and faster VU maths together | Round one done and checked at 4a72466 (`handoff/join.md`). Round two in progress: the conversion bug below, then portweb, ps1exact, ps2exact |
| `claude/android-app` | The Android app: speed helps, a phone check, a bundled free game | Builds. **Never run on a phone** |
| `claude/phone-gsgpu` | The WebGPU GS | Done at 38d51db, off by default: `play.html?gpu=1` or `?gpu=exact`. Word-exact on a CPU stand-in for a GPU. Right on a real phone too, and fast enough for most scenes there (below) |
| `claude/phone-ps1exact` | PS1: BIOS calls, plain interpreter, GPU, timers, CD, MDEC, pads, and a small free PS1 game | Done at fbc630b. No commercial game tried |
| `claude/phone-ps2exact` | PS2: PAL timing, EFU, FPU, VIF, IOP and kernel calls | Done at a25da7a. No commercial game tried |
| `claude/phone-portweb` | A port (its hooks, patch and options) as a web page | Done |
| bof4-recomp `claude/browser` | Breath of Fire IV as such a page | Done, but the real game was **not seen running**: no disc there |
| `claude/phone-speedpage` | A page that times the WebGPU GS on a device and checks its pictures, on scenes recorded from the free discs. Version 1 timed other things | Version 2 done at c1951d7. Result below. It contains `phone-gsgpu` |

Parts already inside `claude/phone-join`: the owner's card217 commit f68640f,
then `phone-saves`, `phone-touch`, `phone-gsstream`, `phone-homebrew`,
`phone-vumath`. They are not pushed separately.

## Merging, in this order

1. `phone-join` round one: done. The steps below are being done on it.
2. `phone-portweb`. `web/play.js` conflicts with the saves work; a tried
   resolution, from before the touch merge, is
   `handoff/play.js-merged-with-saves.js.txt`. Turn save states off for ports:
   a state does not hold a port's own variables.
3. `phone-ps1exact`. `psx/bios/bios.odin` conflicts with portweb: keep both,
   ending `switch_to(i, true)`. `psx/boot.odin` and `psx/cpu/interp_flat.odin`
   conflict with the saves work: keep both sides (`handoff/ps1exact.md`).
4. `phone-ps2exact`, then `phone-gsgpu`. ps2exact and vumath both change
   `recomp/vu` and `recomp/r5900`: run ps2autotests again after the merge. It
   changes field-mode pictures on purpose (`SetGsCrt` sets SMODE2).
5. `android-app`. Its 6ba5c00 and a829d02 are copies of homebrew's 9fa0dcb and
   4bd2239.
6. Move bof4-recomp's `ps-recomp` submodule to the merged engine.

## What was measured

- One Android phone in Chrome, with the speed page: code 8.7 ms and drawing
  4.2 ms a frame at best. Paced at 60 Hz for 31 s both got about twice to four
  times slower (18.1 and 17.3 ms) and 1.2% of frames were on time. The likely
  reason is the phone lowering its clock when work comes in bursts. That is a
  guess; the app's performance hints are there to test it.
- **The WebGPU GS on a real phone** (Android, Chrome 161, Arm Valhall GPU, speed
  page version 2). Every picture right. A frame may take 16.7 ms:

  | Scene | GPU ms a frame | Frames on time at 60 Hz |
  |---|---|---|
  | windward, a small game | 11.3 | 99.5% |
  | field | 7.3 | 100% |
  | ct16 | 10.6 | 98.7% |
  | fill, 16 see-through layers | 18.5 | 70.8% |
  | heavy, made up | 20.6 | 78.7% |
  | rtt, reads the frame it draws: `exact` | 261 | 6.4% |
  | the same: `gpu=1` | 12.9 | 90.8% |

  Recording took the processor 5 to 17 ms a frame on top. The game's own code
  was not running, so this is the drawing alone.
- 49 PS1 and PS2 discs on 25954f9, 3,600 frames each: all start, none crash.
  14 ended on a picture that no longer changed: waiting for Start, or stuck,
  not known which.
- Saves: 120 kills at random moments, nothing lost (Chromium).
- VU and EE loops as wasm: mostly 1.5 to 2.5 times faster in Node and JSC, one
  slower in Chromium in a single noisy run. Whole discs in Chromium showed
  **no gain** so far (a busy machine, and one disc ran interpreted). To be
  measured again; it is the last merge of round one, so it reverts alone.
- The WebGPU GS against the software GS, on a CPU stand-in for a GPU: 592 of 592
  recorded scenes word-exact, then 149 of 149 its author never saw, with both
  the general and the specialised shaders. Two PS2 programs its author never saw
  (not in the repository) drew the same at three moments each.
- ps2autotests: 66 of 78 programs match the console, from 39 (interpreter and
  wasm; 65 in native x64). `tests/ps2autotests/run.py` has the reason for each
  that does not.
- PS1 hardware suites (`tools/ps1suite`): nugget 104 of 188, from 0; ps1-tests
  8 of 38, from 0. Most were stopped at the start by a missing BIOS call or
  stack before. What is left is mainly exact timing.

The machine was overloaded throughout, so treat its times as rough.

## Not tested by anyone yet

- Any of this on a real phone, except the speed page.
- Any commercial game on these branches.
- Safari on an iPhone. WebKitGTK on Linux ran the page; it has no OPFS sync
  handles, so saves and Continue were not seen in that engine.

## Known and not fixed

- **In the browser one function can stop a whole PS2 game's conversion**, on main
  too: "wasm32 entry without a block", `recomp/r5900/native.odin`. The game then
  runs interpreted, so slowly. A function was given an entry at its own end. Being
  fixed on `phone-join`. If a game is slow in the browser, look for that line.

- `tests/ps2_iop`, "mc2 flush: the write fails": fails as root on main too.
- PS1 timing is a flat 2 cycles an instruction, with no instruction cache, so
  tests of exact timing fail. No disc-change menu, `.m3u` or CHD.
- `tests/play`, "orphan: Sigterm: the child still runs 2s after its parent
  ended", failed twice on `phone-ps1exact` while the machine was overloaded.
  Repeated when it was quieter, one run at a time: main 2 of 2 pass,
  `phone-ps1exact` 2 of 2 pass. The test's 2 s limit is tight on a busy machine.
- An `-o:minimal` `play.wasm` crashed WebKit's process; `-o:size` ran.
- GitHub's `ci` workflow is switched off, so no push here was tested by it.
- PS2, not done: FMAC stall timing, a stalled VIF's FIFO, the last bit of RSQRT,
  FPU flags, CD audio and table of contents, progressive line rates. In native
  code a `jal` into its own function can return twice (one test line shows it).
- The console-exact EFU length operations cost about 40 ns each, from 3. Not
  measured in a game.
- `tests/gs_hw` was not run on `phone-ps2exact` (it takes about 7 GB).
- A save state from one build does not load in the next.
- PS2 states taken while playing stall the game 35 to 350 ms (loaded machine).
- The Android app does not resume a game Android closed.
- The APK was built with stand-ins for Google's NDK and SDK
  (`android/toolchain.sh`). Build it with the real ones before giving it out.
- Converted functions called the way `Native.warm` in `web/native.js` calls
  them crashed Chromium 159 once in a small program. Not looked into further.

## Next

1. The owner's result from the Android phone check, then tune the app by it.
2. The rest of the merges above, one web build, the full `tests/run.py`.
3. Make frames that read themselves fast without losing exactness (rtt: 261 ms),
   and bring `fill` and `heavy` under 16.7 ms.
4. Bring this renderer to the Android app: `handoff/android.md` lists what that
   takes. Then a free disc on the phone, then games.
5. Breath of Fire IV with the disc: `handoff/bof4-browser-test.md`.
