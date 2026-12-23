# Join: status, round two

Branch `claude/phone-join` at 311398c (worktree join).
`site/` is that commit built by web/build.sh (-o:speed, no wasm-opt), 47 files.
It needs the owner's playtest before main. `site-r1/` is round one's build.

## In it, in merge order
saves a03fcc8, touch 461e396, gsstream 84c81dc, homebrew d712c2b, vumath
87cf406, portweb 7b73c76, ps1exact fbc630b, ps2exact a25da7a, gsgpu 38d51db.
Each is a merge commit of its own.

## Fixed this round
- "wasm32 entry without a block" ended the conversion of windward: two `jr ra`
  functions back to back, the first given an entry at its own end. (4338b94)
- A function that cannot be compiled no longer costs the game its native code.
  The page asks the module which one it was and converts again without it, up
  to 12 times; the log names and counts them. PS1 and PS2. (386676d)
- Merge faults, found by tests and fixed in the merges:
  - vumath + ps2exact: compiled VU code on wasm gave the EFU a stale register
    (vu_native as wasm failed; it is in the suite now). The EE's multiply-add
    lacked ps2exact's overflow rule on wasm.
  - gsgpu + saves: a run the WebGPU GS draws keeps no state and continues
    none, as the GS's memory is then the GPU's.
  - portweb + touch: the phone's page shows the port's name, text and options
    and refuses a wrong disc; a port keeps no states and offers no Continue.
- A refused disc could stay in the store: Forget now waits for its files.

## Functions converted for the browser (none had to be left out)
PS2: windward 1405, autoplay 525, tris 1385, field, pal, ct16 and fill 1386,
rtt 1389. PS1: windward-ps1 45 of 49, Cube 0 of 1; the rest may switch threads
and are interpreted, as before.

## Run on this code
- PS2 windward playing itself (autoplay.iso), converted, in Chromium with
  site/: to its ending, 0:56.10. 42 pictures (every 100 vblanks) and 3360
  memory hashes the same as native. Before the last four merges the same held
  for interpreted wasm, and it was seen to the ending on the phone page.
- PS1 windward playing itself, converted, in Chromium: to its ending, 1:54.45,
  453 hashes (pictures every 20 vblanks) the same as native. Its title screen
  drawn in WebKitGTK on Linux.
- tests/run.py whole: 145 of 146 jobs, gs_hw alone. The other, ps2_iop, fails
  only for root ("mc2 flush"); run as another user it passes.
- ps2autotests, wasm, converted: 66 of 78 programs, 9463 lines, ps2exact's own.
- Seven free PS2 discs, native, 600 vblanks: pictures and memory the same as
  ps2exact's branch.
- tests/webport in Chromium: 32 of 32, a killed browser included.
- save 6 of 6, kill (30) nothing lost, leave 24 of 24 for Cube and tris and 24
  of 24 for windward PS1 and PS2, touch 175 of 175, touch-webkit 9 of 9, state
  on PS1 and PS2.
- gsgpu, every 20th file: 30 of 30 exact, on SwiftShader. gs_stream passes.
  `?gpu=1` without WebGPU: software draws, phone and desktop page. With it
  (SwiftShader) it draws on both. When the device was lost, software went on.

## vumath, measured again (at 386676d)
windward converted, VU programs compiled, drawing skipped, 3000 vblanks, 5
alternating pairs, Node's CPU profile, medians without / with, in seconds:
EE and VU code 14.8 / 10.9, the two largest functions of it 9.4 / 5.5, the
whole run 19.3 / 15.5. Every pair went the same way. That is V8, on a busy
machine; WebKit's engine was not measured.

## Correction to round one
Round one called PS2 hashes the same. Those files hold memory and cycles and
no picture. This round compares real pictures (PS_SHOT), and state.mjs does too.

## Not seen
- Any iPhone or Android phone, Safari, a real GPU, a commercial game.
- Storage, conversion and Continue in WebKitGTK (no OPFS access handles there).
- webport in WebKitGTK on this code. The kill test of a port covers its own
  file; memory cards take the same path and are covered by kill.mjs.
