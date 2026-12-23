# ps-recomp for Android: status

**Not run on any phone or emulator.** Everything below was checked on Linux only.

## The APK

`(cloud session) android/ps-recomp-1247-edcf53b.apk`

- 7,898,275 bytes, SHA-256 `47352b3bfd4c6debc2471a1d5cd5e440b230942d8890f6c5e942a682aca4f702`
- commit edcf53b of claude/android-app, -o:speed, version 0.1.1247-edcf53b, version code 1247
- id `org.psrecomp.play.test`, label "ps-recomp test", the same signing key as the 1207 test build: installs over it
- **New: PS2 games draw on the graphics chip** in the web's compute renderer (claude/phone-gsgpu up to 79f07d4, whose renderer files equal those of a9c4757), once the phone draws its test scenes right; else in software

- arm64 only, Android 10 (API 29) or newer. Allow "install unknown apps" for the app that opens the file.
- Debuggable build (`RELEASE=1` turns that off). No speed is claimed.
- Signing key: `signing.keystore` in this folder, made here, never committed. **Keep it**: a version signed with another key only installs after removing the app, which deletes its memory cards.
- Version: `0.1.<commit count>-<commit>`; the commit count is Android's version code. A build from a branch with fewer commits will not install over this one.

## What is in it

- **Windward Light** (our own free game) appears in the library by itself. No PS1 game: none existed when this was built.
- **Check this phone** (button in the library): ten runs: windward, triangles, fill and render to texture in software and on the graphics chip in turn, and triangles with other sets of helps. Under two minutes of measuring plus loading; the app restarts between scenes. It shows frames on time, work per frame, parts, cores, clock where readable, heat, Vulkan facts and the app's last crashes, with "Share result" (plain text; phone model, no files or accounts). A chip scene also shows GS_RECORD (processor) and GPU, ms a frame, or says the chip did not draw. A crash in a scene closes the app: open it again and the check goes on. The windward scene is its title view; nothing presses Start.
- **Phone speed** (settings for all discs, or `PS_PERF`): `hints` (ADPF session), `cores` (big cores only), `rate` are on; `spin` (awake for the last 2 ms) and `sustained` are off until measured. Guesses until the check has run on the phone.
- **Saves**: PS1 cards and PS2 save folders are written and synced as the game writes; a PS2 raw card by the next vblank. This was already so; it was read in the code, not tested by killing the app.
- **After the phone closes the app**: the library opens on that game with a message. **The game does not resume where it was.** A native build cannot reload its own state in a new process (`ps2/host/state_keys.odin`); that needs the FLAT build or new work. So "state on pause" is **not done**.

## Checked

| Check | Result |
|---|---|
| `apksigner verify` | verifies (scheme v3) |
| 16 KB alignment of every library's segments | pass |
| Undefined symbols against API 29's own symbol lists | none missing |
| Writable and executable segments, text relocations | none |
| Writable and executable memory at run time | none on arm64 by reading the code: mapped writable, then made executable. The one place that uses both at once (fastmem) is x86-64 only |
| Programs run only from the native library folder | by design (`extractNativeLibs`, `libplay.so`); read, not run |
| The four scenes on Linux, headless, software GS, the check's frame counts | all exit 0; windward and triangles looked at, both draw |
| Tests: play, gs_band (both), psx_gpu_upload, core, spu, host_frames, ps2_iop, iop_learned | pass, except one check in ps2_iop: "mc2 flush: the write fails". It makes a file read-only, which root ignores; the base commit 25954f9 fails the same single check here. play, gs_band, psx_gpu_upload, core, spu and host_frames ran just before or around the last Android-only commit |

## Not run

- The app itself: launch, touch, sound, Vulkan, the check, sharing, relaunch, hint sessions, thermal readings. No emulator: Google's come from `dl.google.com`, which is blocked here, and there is no KVM.
- The rest of the test suite (run.py names 126 lines affected by the change).
- The phone code on Android 17 in particular.

## The toolchain is a stand-in

Google's NDK and SDK are only on `dl.google.com`, which this session may not reach. **For the real ones, allow that host.** `android/toolchain.sh` makes the parts needed from:

- bionic and frameworks/base at `android-15.0.0_r9`, GitHub mirror, tags checked against the AOSP key `4340D13570EF945E83810964E8AD3F819AB10E78`. The key came from keyserver.ubuntu.com; its fingerprint could not be compared with source.android.com (blocked).
- d8 from Google's own release bucket. The SHA-256 is pinned from the first download, not from a published value.
- `android.jar`: Robolectric's Android 13 jar from Maven Central. SHA-1 matches Maven's; its PGP signature was not checked.
- clang, aapt2, zipalign, apksigner, headers: Ubuntu packages. LLVM 18's builtins: GitHub, tag, not signature-checked. SDL 2.32.10: GitHub, tag, unsigned.
- Two small headers written here (AAudio, native window), our own `new`/`delete`, and SDL without its OpenSL ES and OpenGL ES 1 parts.

The system libraries are empty stubs to link against; the phone's own run. A build with the real NDK is the safer one to give to others.

## PS2 graphics on the phone's GPU

`ps2/gs/gsc*.odin`: gs-gpu.js's work in Odin on Vulkan 1.1, compute only, no optional feature, no interlock. `PS_GSGPU` = `auto` (Android's default: only on a device that passes the self-check), `1`, `0`; a launcher row on Android. On Linux it is off unless asked for.

- Shaders: `ps2/gs/shaders/gsc/build.sh` compiles `web/gs-gpu-*.wgsl` themselves with naga; the .spv are checked in. Run it after any change to those files or to SPEC in gs-gpu.js. The CPU half has to be ported by hand when gs-gpu.js changes what it writes.
- Self-check: 24 scenes against the software GS, with the generic pipelines and 6 specialised ones; the result and the driver's cache are in `<data>/gsc-cache`. Begun three times and never ended counts as failed.

Checked, with software Vulkan and validation on (nothing reported):

| Check | Result |
|---|---|
| 592 files of phone/gss and 26 edge streams, every word: generic pipelines on lavapipe and on SwiftShader | 618 of 618 each |
| the same, a pipeline of its own for each batch kind, lavapipe | 618 of 618 |
| the same, integer float arithmetic, SwiftShader | 618 files, 0 wrong; 0 pipelines compiled, soft true |
| 7 discs in the app, 4 pictures each, against software drawing | the same |
| device lost on purpose at submission 100, three thread settings | software goes on, pictures the same |
| state save and load, windward and rtt | pictures the same |
| touch pad over the picture (Xvfb) | looked at, right |
| gs_stream, gs_band, gs_scanout, gs_upload, gs_clut, core, play, host_frames; wasm type check | pass |

Recording costs 0.3 to 0.4 ms a frame alone on this machine (0.4 to 1.4 ms inside a game with all cores busy). That is no phone figure.

Not checked, or limits:
- No real GPU driver has run it, on a phone or a desktop. tests/gs_hw did not finish within 300 s on lavapipe.
- The driver-cache reuse (software drivers keep next to nothing in it).
- Pipelines compiled in the background after the check, beyond the 6 it tries.
- Native resolution only; the picture shows one frame late; not with the texture dump or pack.
- An intermediate version of the shaders (f3c2398) crashed lavapipe on mipmapped scenes with specialised pipelines, inside its own compiled code; SwiftShader drew them right, and the final shaders do not crash it. Taken as a lavapipe fault, not proven.
- phone/gss-heldout and phone/heldout-discs were not touched.

## For the merge

- claude/phone-gsgpu is merged up to 79f07d4; the only conflict was the test table in docs/testing.md. a9c4757 and later touch the speed page only.
- New: setting `Gsgpu` (core/settings.odin), row GSGPU_CHOICE (play/launcher.odin).
- 6ba5c00 and a829d02 are copies of the homebrew branch's 9fa0dcb and 4bd2239.
- Cards 216, 206 and 217 were left alone. The web branch's state-keeping (`core/state_host.odin`) is where a resume for Android would start.
- To build: `android/toolchain.sh <dir>`, then `android/build.sh` with the variables its header lists (`DISCS`, `CHECK_DISCS`, `KEYSTORE`).

## App-only screens to restyle at the merge (claude/launcher-look has the one design)
Left as they are here; the launcher and touch controls are redrawn there.
- The launcher's extra rows and entries on Android: "Add a game", "Check this phone", the "Phone speed" setting and the PS2 graphics setting (play/launcher.odin, play/launcher_window.odin: small additions, expect conflicts there).
- PhoneCheck.java: the "This phone" result dialog (text, Share).
- PlayActivity.java dialogs: "Back to the library?", "Opening ...", "Keep a copy on this phone?", "Delete the copy?", "Not enough space", "Copying ...", plain messages with OK.
- main_android.odin: SDL's message box for a game that stopped with an error.
