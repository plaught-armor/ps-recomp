# Handoff: the phone and browser work of 23 December 2026

For whoever works on ps-recomp next, a person or a Claude session on another
machine. It says what was made, why, what has been checked and what has not.
All of it starts from main at 25954f9. **Nothing here is in main.** The owner
playtests before anything lands.

Last updated 1 January 2027, 23:08 UTC. It is updated, and the branches are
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

The owner may carry on from their own computer from here. Nothing is half done:
the app, the launcher and the browser player are one branch, `claude/one-version`.
VU1 on a core of its own (`claude/phone-vu1thread`, 41c2a9d) is exact but gains
only a few percent: off, not merged.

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
| The app and the launcher are 1 to 1: one launcher on the computer, Android and the web. The web page runs the launcher's own code as a small wasm module (`launcher.wasm`, from `claude/launcher-look`, hosted on `claude/phone-try`) and no longer copies it in HTML | The owner's words: "It should be 1 to 1". A copy drifts. Platforms differ only where they must, such as picking a file or touch controls; `docs/look.md` holds the design |
| One look for the launcher, the web player and the ports' pages: real low-poly 3D scenes drawn the way each console would (small textures, vertex lighting, low resolution; PS1 with dither and whole-pixel corners). The menu is the PS2 memory card browser, loading is a dark room of glass cubes, and the touch controls are laid out as most emulators do, with buttons and sticks as textured plastic models, black for PS2 discs and grey for PS1. The working model is in `handoff/look3d/` | The owner found flat drawing "too cartoonish" and glossy buttons wrong, and asked for a real controller's texture and the consoles' own style, "with the poly count etc". Our own shapes only: no Sony logos, sounds or fonts |
| Cards 206 and 216 are not merged | They wait for the owner's playtest. Leave room for them |

## Branches

| Branch | What | State |
|---|---|---|
| `claude/one-version` | **Start from this one.** Everything in one: `phone-join`, `android-app`, `launcher-look`, `touch-close`, `phone-gsgpu` and `phone-try` (each row below says what it brought). New in it: fast-forward in the browser too (`core/fast_wasm.odin`, MENU), and the browser's menu no longer moves under a finger as "Your place is kept" appears | 8ecf094: e4b99df with main's afa9164 and repairs from odin-lint (`handoff/requests.md`), 144 of 145 jobs right, `ps2_iop` only as root. Test APK 1468 (e4b99df) given to the owner; the test page is e4b99df too (gh-pages 0a19515, only `try/`; `try/bof4` is still 0cea757). On the owner's phone 1466 fast-forwarded Okami at only 1.5 times: it never flips but copies each picture into the one buffer it shows, so every frame was still drawn and its thread waited 8 ms a vblank for the GS. e4b99df leaves draws out there too (`hurry_copy` in ps2/gs/hurry.odin), right on four free discs made to copy; not yet tried with Okami. `tests/run.py`: 146 jobs right, `ps2_iop` fails only as root (`mc2 flush`). Browser checks right: launcher 92, touch 208, sticks 76, try 40, leave 24, renew 10, graphics, save, kill. It holds card206, so it must not reach main or `phone-join` before the owner has played it |
| `claude/phone-join` | The engine and the web player with every finished part in it: saves, touch, the free discs, faster VU maths, ports as pages, the PS1 and PS2 fixes and the WebGPU GS | Done at 311398c and checked (`handoff/join.md`). Waits for the owner's playtest before main |
| `claude/android-app` | The Android app, now drawing PS2 games on the graphics chip (the WebGPU GS's shaders on Vulkan 1.1) once a self-check on the phone passes, else in software | Done at edcf53b, a test APK given to the owner. 767 recorded scenes and 9 discs exact on software Vulkan. Since then, at 5608fac: a loop that polls GS_CSR is skipped (`tris` 10.3 to 5.7 ms a frame on Linux with the software GS, same pictures on three discs) and the phone check goes on after a scene however it ended; not run on Android yet. At 65c8691 arm64 runs VU and FPU code with the constants and registers x86-64 already kept: instructions a frame, whole player under qemu with the software GS, `tris` 108 to 48 million, `windward` 45 to 23. Counts, not times. `tests/vu_exact`: every VU op, mask and broadcast and the EE FPU give the same hash on arm64 as on x86-64, which equals the interpreter; seven PS2 discs have the same state and pictures. PS1 on arm64 was not checked. Edcf53b run on one phone: the free game and two of three stress scenes run at full speed (below). `tests/gs_hw` timed out after 300 s, no result |
| `claude/phone-gsgpu` | The WebGPU GS | Done at 38d51db, off by default: `play.html?gpu=1` or `?gpu=exact`. Word-exact on a CPU stand-in for a GPU. Right on a real phone too, and fast enough for most scenes there (below) |
| `claude/phone-ps1exact` | PS1: BIOS calls, plain interpreter, GPU, timers, CD, MDEC, pads, and a small free PS1 game | Done at fbc630b. No commercial game tried |
| `claude/phone-ps2exact` | PS2: PAL timing, EFU, FPU, VIF, IOP and kernel calls | Done at a25da7a. No commercial game tried |
| `claude/phone-portweb` | A port (its hooks, patch and options) as a web page | Done |
| bof4-recomp `claude/browser` | Breath of Fire IV as such a page | Done, but the real game was **not seen running**: no disc there |
| `claude/phone-speedpage` | A page that times the WebGPU GS on a device and checks its pictures, on scenes recorded from the free discs. Version 1 timed other things | Version 2 done at c1951d7. Result below. It contains `phone-gsgpu` |
| `claude/launcher-look` | The console look: the launcher as a platform-free package drawn as low-poly 3D (menu, loading room, panels), the same bytes native and as `launcher.wasm`; touch controls in the common emulator layout with a MENU button | Done at 26598e1 with `android-app` 5608fac merged in, see `handoff/launcher.md`. On top of phone-join and card206. Now at edffd36: `android-app` 65c8691 (the faster VU code) and `touch-close` 8381a5b are in it. Test APK 1396 given to the owner. 1395 ran on the owner's phone but the free game was missing from its library: `bundled_discs` used `os.make_directory_all`, which Android refuses there (`core/mkdir.odin`); fixed in ca8733d and tested on Linux under folders with Android's rights. 1396 ran on the owner's phone: the game shows and plays. The owner saw the sky flash while moving, a fault of the disc itself (tests/homebrew, fixed in 460aea3, merged here); test APK 1398 brought the fixed disc. 1401 (d04399a) adds `claude/phone-present` 50e8ab8: a frame's end is recorded and sent on the GS's thread unless the GPU is behind, only the picture's rows are uploaded, and overlapping GPU time is no longer counted twice, so the GPU figures of phone checks before 1401 may be too high. Its window pictures equal the software GS's on 3 discs, 199 of 199 frames each; not run on Android, no race detector. e93eae2 (test APK 1402), asked for by the owner: Insert a disc offers Find my games, a scan of the phone's storage by what is on each disc (`Scan.java`, tried on a made-up folder with plain Java), with Android's "All files access", off until the player switches it on. The scan's list can be shared, and names files not opened yet (.chd, .zip and so on): the scan worked on the owner's phone and found Crash Bandicoot, Jak and Daxter and Okami: the first commercial discs to be tried on a phone, no result yet. 5a1bf89 (test APK 1403), asked for by the owner: a PS1 game's touch pad has the sticks while the game has the DualShock in analog mode, and an ANALOG button with a red lamp while the game leaves the mode to the player; the page has the same since 6dcafd5. 5e2bb76 (test APK 1404): MENU has Save a report, as do the dialog of a game that stopped and Options (core/report.odin, play/report.odin; text only, shared by the player); a PS1 pad in digital mode shows its left stick, which is the d-pad, and in analog mode the stick no longer presses the d-pad too. The report worked on the owner's phone the same day (Pixel 8 Pro, Tensor G3), with the first two retail games: Crash Bandicoot ran at 200% and more, as a PS1 game followed SDL's vsync at the start's 60 Hz while the display ran at 120; Okami's menus ran at full speed, its scenes at 16 to 80%, the worst part interpreting EE and VU code until the mid-run conversion came, after 200 vblanks or 13 s. 9832d65 (test APK 1405): on Android the host always keeps a PS1 game's time, elsewhere it takes over from a display that does not (reproduced on Linux with a display that never waits: 145% before, 100% after half a second), the waits before a mid-run conversion are at most 1 s of quiet or 2 s of growth, and the report names the PS2's sections and the GPU's time. On the owner's phone 1405 took Okami's 16% stretch away (menus 98 to 100%), and the owner says Crash is fine now (25 December). The slow scene held 46 to 57%: of 31 ms a vblank the EE's thread waited 20, 12 for the GS's thread and 9 for the GPU, whose own work was 17. 36644a0 (test APK 1406): the EE's thread hands the scanout to the GS's thread and goes on (`gsc_ahead`, ps2/gs/gsc_live.odin; `PS_GS_AHEAD=0` is the old way), shows the picture before last while the GPU is slower than a vblank, and a thread waits for the submissions (`gsc_watch`). On seven free discs on software Vulkan the pictures shown and the game's memory are the same as before at every vblank, and the wait for the GS's thread went from 8 ms to under 1. On the owner's phone (25 December) it runs Okami at 100%, the slow scene and nine minutes of the opening: the game's thread works 8.5 ms a vblank and the GPU 9. The report gives submissions, dispatches, ordered steps and read-backs by cause per frame; Okami reads drawn pages back for a CLUT 0.4 times a vblank, which costs its GS thread 4 ms. edffd36 (test APK 1407), asked for because Okami's opening cannot be skipped on the PS2 disc: fast-forward for every game (core/fast.odin, docs/look.md), from Android's menu, off with one tap on MENU, F4 on a desktop, `PS_FORWARD` in tests, at most 8 times. On PS2 most frames are then not drawn (ps2/gs/hurry.odin): on seven free discs every picture shown is one normal play shows, in order, and the game's memory is the same. How fast it gets on a phone is not known; the report says. The browser player has it on `one-version`. ps2_iop's `mc2 flush` check fails for root, who can write a read only file. Its source as arm64 Linux under qemu: seven PS2 discs and two hidden ones have the same state every frame as on x86-64. 149 hidden scenes exact on software Vulkan. The loading room shows how far a conversion is, and a conversion now ends with the run it is for |
| `claude/touch-close` | The sticks right under the d-pad and the buttons, asked for by the owner after trying the page | Done at 8381a5b, in `launcher-look` and `phone-try` |
| `claude/phone-try` | The web player with the launcher itself as its library, panels and loading room, and a test version with a store of its own that can sit beside the normal player | Done at 4b96518, live as 0cea757 (gh-pages 30a8b49: an older PS1 game has the left stick, which is the d-pad; a PS1 game's pad has the sticks and ANALOG by the app's own rule, run in the module; PS1 pictures drawn on up to 4 threads: on a processor slowed 4x the free PS1 disc went from about 17 to 29 fps, 6x from 12 to 20, not tried on a phone; a stored copy of one of our own free discs is replaced by the site's newer one, the memory card kept; PS2 discs on the graphics chip by themselves after a picture check; Automatic, On or Off in Options; the first start waits for that check, 6 s at most, as it took 3.8 s on the owner's phone with the game crawling beside it; back to software when the chip finishes nothing for 2 s; the report says who draws and what the chip finished), live in `try/` since gh-pages 218ef43. The owner's phone (Arm Valhall, 8 cores) with 2593175: Windward Light PS2 at 60 fps, first picture after 3.7 s, 11.3 ms of the chip a frame, 15.8 at most, see `handoff/webtry.md`. The picture equals the native launcher's. Contains card206, so not for main or `phone-join` before the owner's playtest. Has `launcher-look` up to 96fcf09 only. With the owner's yes it is on gh-pages at 92769b0, as `try/` and `try/bof4/`, beside the normal player, which is unchanged. **A normal `deploy.sh` run empties gh-pages first and would delete `try/`: ask the owner before running it** |
| bof4-recomp `claude/browser-join` | Breath of Fire IV on that page | Done at 7430bd9; the real disc was not there, so the game was not seen running |

Inside `claude/phone-join`, each a merge commit of its own: the owner's card217
commit f68640f with `phone-saves`, then `phone-touch`, `phone-gsstream`,
`phone-homebrew`, `phone-vumath`, `phone-portweb`, `phone-ps1exact`,
`phone-ps2exact`, `phone-gsgpu` at 38d51db. The branches listed above show each
part by itself; later work on `phone-gsgpu` is not in it yet.

`claude/phone-gsgpu` is now at its second round (faster; the glow scene that took
261 ms on the phone no longer has its slow path). Checked: 592 recorded scenes, 149 hidden ones
and two hidden discs, every picture exact. Not timed on a phone yet.

## Still to merge

1. `claude/one-version` into main, once the owner has played it with real discs.
2. Move bof4-recomp's `ps-recomp` submodule (now 0cea757) to it.

## Windward Light, the free game

The owner likes the small game and the test scenes and thinks they could become
a real game: keep all of it. Source, PS2 and PS1: `tests/homebrew` on
`claude/phone-join` (its README says how to build). The owner also has a zip of
the playable discs, source and pictures. It is under BSD Zero Clause, free for
anyone. A bigger game the owner wants to keep closed should start outside this
public repository. Parked: the
owner said not to work on it yet. Where it should go in the end, in the owner's
words: a world people can run around in, kind of like Animal Crossing, with
variants of the caped character.

## What was measured

- **The app on a real phone** (`handoff/appcheck1-android.txt` and
  `appcheck2-android.txt`; Android 17, Arm GPU, build edcf53b). Frames a second,
  drawn in software and on the graphics chip:

  | Scene | Software | Chip | On time, chip |
  |---|---|---|---|
  | windward, the free game | 58.7, 58.6 | 60.0, 60.0 | 99.8%, 99.0% |
  | fill, many see-through layers | 12.2 | 59.9 | 100% |
  | rtt, shadows, haze and glow | 26.0 | 59.9 | 100% |
  | tris, a triangle stress test | 35.7, 35.6 | 50.8, 32.0 | 0% |

  tris differs that much between the two checks because the phone ran its core
  slower the second time (2,049 against 2,850 MHz seen), with no heat reported.
  What is left there is VU1, on one core while the others idle: 13.4 and 18.0 ms
  of a frame. The performance hints helped in check 2 and hurt in check 1, so
  that is open. Check 1 stopped at its seventh run, check 2 did not.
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
- VU and EE code as wasm: loops mostly 1.5 to 2.5 times faster in Node and JSC.
  A whole small game (windward, drawing skipped): 14.8 to 10.9 s of processor
  time in EE and VU code, in five pairs of runs in Node. An earlier line here
  said "no gain": that disc was running interpreted, because of the bug below.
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

- Fixed on `phone-join`, still in main: in the browser one function could stop a
  whole PS2 game's conversion ("wasm32 entry without a block"), and the game ran
  interpreted, so slowly. A function that cannot be converted is now left out by
  itself, and the log names it.

- `tests/ps2_iop`, "mc2 flush: the write fails": fails as root on main too, and
  is right as an ordinary user.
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

1. The owner's report from fast-forwarding Okami on APK 1468: how fast it gets, and the line "Hurried through N frames", which 1466's lacked.
2. The owner's playtest of `one-version`, with real discs, then main.
3. Join main (f2d62b3, pull requests 15 to 21) into `one-version`, and make the
   new drawing features work with the phone's compute GS: `handoff/requests.md`.
4. Make frames that read themselves fast without losing exactness (rtt: 261 ms),
   and bring `fill` and `heavy` under 16.7 ms.
5. Okami's read-backs of drawn pages for a CLUT (4 ms a frame of its GS thread).
6. Breath of Fire IV with the disc: `handoff/bof4-browser-test.md`.
