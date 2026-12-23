# ps-recomp for Android: status

**Not run on any phone or emulator.** Everything below was checked on Linux only.

## The APK

`(cloud session) android/ps-recomp-1207-540bc82.apk`

- 7,681,187 bytes, SHA-256 `64895751ab9993fa4b256d9335856e0e6ce9b046579505508b6b66ea028d1e6f`
- commit 540bc82 of claude/android-app, built optimised (-o:speed), version 0.1.1207-540bc82

- arm64 only, Android 10 (API 29) or newer. Installs as `org.psrecomp.play`; allow "install unknown apps" for the app that opens the file.
- Debuggable build (`RELEASE=1` turns that off). No speed is claimed.
- Signing key: `signing.keystore` in this folder, made here, never committed. **Keep it**: a version signed with another key only installs after removing the app, which deletes its memory cards. Its password is build.sh's fixed one ("android"), so whoever has the file can sign as this app.
- Version: `0.1.<commit count>-<commit>`; the commit count is Android's version code. A build from a branch with fewer commits will not install over this one.

## What is in it

- **Windward Light** (our own free game) appears in the library by itself. No PS1 game: none existed when this was built.
- **Check this phone** (button in the library): windward, triangles with three sets of helps, fill, render to texture. About a minute of measuring plus loading; the app restarts between scenes. It shows frames on time, work per frame, parts, cores, clock where readable, heat, Vulkan facts and the app's last crashes, with "Share result" (plain text; phone model, no files or accounts). All scenes draw in software, so results compare. A crash in a scene closes the app: open it again and the check goes on. The windward scene is its title view; nothing presses Start.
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

## PS2 graphics on the phone's GPU (branch claude/phone-gsgpu)

Now: the PS2 Vulkan renderer needs fragment shader interlock; without it the game draws in software. PS1 defaults to software on Android because the Vulkan target drew wrong on Mali. The log now also says what compute offers (subgroup size, workgroup limits, storage buffers, queues).

That branch draws the GS in compute shaders (7 WGSL files, about 1,100 lines) from a command stream (`docs/gs-stream.md`). It needs 4 storage buffers and 5 bindings, no interlock, so the phone's Vulkan should be able to run it; its browser reported 16 storage buffers. To run it in the app:

1. A live native reader of the stream: native builds only write it to files today.
2. The WGSL turned into SPIR-V at build time (naga or tint), with its specialised pipelines as specialisation constants.
3. `web/gs-gpu.js`'s work (about 1,700 lines: batches, hazards, tile bins, uploads, readbacks) in Odin on `core/vulkan.odin`.
4. Presenting its `screen` buffer, and falling back to software when the device is lost.
5. The recorded streams of `tests/gs_stream` and `tests/gsgpu` replayed through it, compared word for word with the software GS.

I read its stream document, the head of gs-gpu.js and the shaders' bindings, not every shader.

## For the merge

- 6ba5c00 and a829d02 are copies of the homebrew branch's 9fa0dcb and 4bd2239.
- Cards 216, 206 and 217 were left alone. The web branch's state-keeping (`core/state_host.odin`) is where a resume for Android would start.
- To build: `android/toolchain.sh <dir>`, then `android/build.sh` with the variables its header lists (`DISCS`, `CHECK_DISCS`, `KEYSTORE`).
