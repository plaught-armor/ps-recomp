# Pull requests 15 to 21, merged

In main as f2d62b3 since 1 January 2027, on the owner's word: one merge commit
each, with the contributor's commits kept. Nothing was written on the requests.
Settled while merging: the overlay and `gs.output` live in `present_sdl`
(`ps2/host/hold.odin`), `quit` has its comment back, and the docs say that both
netplay hosts need the same `PS_ASPECT` (nothing checks it: the HELLO could).
They are **not in `one-version` yet**: see the end of this part.

All seven together: type-checks for Linux, Windows, macOS, arm64 and wasm, and
`tests/run.py` right (130 jobs; `ps2_iop` fails only as root, and `play`'s
"orphan" only where pid 1 is slow to reap: right under `unshare -pf`). A
player that used each of them while a free disc ran did what it should, on the
Vulkan GS (lavapipe) and the software GS: 16:9, the overlay, the scale 1 to 2,
FSR 1 and its sharpness, and a hold of 4 s with the overlay moving over it.
#15 has its own test; #17 was read and type-checked only.

| Request | What it adds | Noted before the merge |
|---|---|---|
| 15 | `entries`: functions discovery misses | nothing |
| 16 | `PS_ASPECT=16:9` | Two netplay hosts with different settings go apart: the game reads it. Say so in the docs, or compare it at the start |
| 17 | `host.window_fit` | nothing |
| 18 | `PS_SHARPNESS`, `host.output_scaling` | nothing |
| 19 | `gs.overlay` | nothing on main. With `one-version`, see below |
| 20 | `host.hold` | Conflicts with 18 and 19: the software GS's present moved to `present_sdl`, where the overlay and `gs.output` then belong |
| 21 | `host.output_scale` | `output_scale` was put between `quit` and `quit`'s comment |

16, 18, 19 and 20 touch `hw_present_record`, so each merged after the first
conflicts a little.

With `one-version`: 15, 16, 18, 19 and 20 conflict in text, 17 and 21 do not. The
phone draws with the compute GS (`gsc`), which these do not know: there 18, 19
and 21 do nothing yet, and 16 and 20 want a look. Its scanout also runs on the GS
thread after the vblank hook, so `gs.overlay` would be read while a port sets it;
on main the vblank waits for that thread first.

# odin-lint

github.com/crusher-corp/odin-lint (72702f8) over all 159 packages of
`one-version`, main, and bof4-recomp: about 510 reports in `one-version`, 395 of
them an error dropped on purpose or harmlessly (281 in tests), and 55 leaks, most
in the recompiler and tests, which end soon after. Mended in `one-version`:

- a thread the system refuses (main's afa9164, which it also finds);
- `th_stop` and DeleteThread kept a pointer into the thread list while a failed
  module start could delete from it;
- a memory card directory or file that cannot be read was shown to the game as
  empty, without a word; it is logged now;
- a block doubled in `core/touch.odin` by the join.

Not faults, read one by one: `launcher/wasm/exports.odin` (`c^ = {}` clears it
first), `pad_player` in `dbcman.odin` (port 1 never binds), `cd_file` in
`psx/bios/calls.odin` (asked only after `cd_owns`), `th_find` of the running
thread. Not checked by it: `tests/mod_api/odin`, `tests/wasi/kill`, and in
bof4-recomp `port/src` and the mod, which need generated code.
