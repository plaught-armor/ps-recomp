# ps1exact: status

Branch claude/phone-ps1exact. Fixes, each with its own commit:

- **Plain interpreter** (`psx/cpu/plain.odin`, `psx/bios/plain.odin`): a pc-based CPU with load delays,
  exceptions through the vector and nothing on the host's stack. A program changes over to it by itself
  when it installs its own exception handler or does what native code cannot follow. `PS_PLAIN=1|0`.
- **BIOS**: the missing A, B and C calls (files on the disc, firstfile/nextfile, printf, events, GPU
  helpers, async CD calls and others), replaced table entries are called, SYSTEM.CNF's stack and events,
  short executables, error codes.
- **Native code** (affects the web most): loops across two returns are one function
  (`recomp/mips/discover.odin`), code after a `b` before data is walked, a branch to native code of the
  same function keeps its return address.
- **GPU**: GPUSTAT and IRQ, masked copies, raw flat rectangles were black, mirrored sprites were one
  texel off, line pixels, overlapping VRAM copies.
- **Timers, DMA**: counter flags and sync modes, DMA registers, IRQ and list errors.
- **CD**: CD-DA tracks, MODE2/2336, .sbi files, XA music no longer stops at a data sector left alone.
- **MDEC**: blocks with no end code, the data port's word order, 15-bit rounding.
- **Pads**: DualShock (sticks, motors) by default on both ports, multitap, `PS_MULTITAP`, `PS_PLAYERS`.
- **Game**: `tests/homebrew/ps1`, discs/windward-ps1.cue and .bin. **Harness**: `tools/ps1suite`.

Evidence and scores: see the end of this file.

## Evidence (all on a machine shared by many jobs; no speed is claimed)

- ps1-tests with r9 (`ps1-tests.tsv`): 8 of 38 programs match the console exactly, 10 have no recorded
  result. origin/main: 0 of 38, mostly because the programs got no stack. The last VRAM copy and MDEC rounding
  fixes came after that run; mdec/frame still differs by one level in about 12% of its values.
- nugget suites with r9 (`nugget.tsv`): 104 of 188 pass. origin/main: 0 of the 181 it was run on, most stopped
  at "unimplemented BIOS B(3dh)".
- Repo tests run and passing after the changes: the psx_* ones in out/tests3.txt, discover, names, learn, spu,
  disc, lower, native, and the new psx_plain, psx_pads, psx_mdec, psx_cdrom_audio. FLAT: psx_flat_switch,
  psx_local_link, psx_jr, psx_rfe, psx_mod. `tests/play` fails on this loaded machine at "orphan: Sigterm: the
  child still runs 2s after its parent ended", code this branch does not touch; run it again when idle.
  The whole tests/run.py was not run.
- Game: a self-playing build (-DWALK) took all ten shards and lit the lamp at 1:54 (native, headless, software GPU).
  In the web build merged with the saves branch: 420 presents in WebKitGTK on Linux with pictures (sound was
  suspended: no user gesture there), 483 in headless Chromium with sound. An `-o:minimal` play.wasm crashed the
  WebKit process; the `-o:size` one ran. No phone was used.
- The saves branch's web build without this branch stops the game with "unimplemented BIOS B(04h)".

## Merging with the saves branch

Trial merge in merge/ (scratch): two conflicts, psx/boot.odin and psx/cpu/interp_flat.odin, both keep both
sides (`x.goto_owed, x.goto_own, x.goto_next = true, own, pc + 8` then `event_pc = target`; the PLAIN and MULTITAP
lines stay before flat_main). tests/wasi/state.mjs on the game: a state of vblank 500 loaded and run to 560 is
the same machine, byte for byte.

## Not done, or known wrong

- Save states: only what the saves branch has (web, FLAT). None on native, and none while the plain interpreter runs.
- Changing discs: `spu.cdrom_change` exists, but no menu, .m3u or CHD.
- CPU cycles are 2 an instruction by design, so tests of exact timing (timers, access-time, bandwidth,
  chopping, cdrom/timing) fail. No instruction cache. CLUT cache and texture coordinate stepping differ.
- No commercial game was available, so none was tried. Multitap and rumble were tested by script, not with controllers.
