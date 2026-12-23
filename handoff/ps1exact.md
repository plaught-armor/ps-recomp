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
