# How it works

`recomp` translates a game's MIPS machine code (R3000A for PS1, R5900 for
PS2) into Odin source, one procedure per guest function (a function in the
game's code). The game is then built as a native program against the
runtime packages here, which emulate the rest of the console: memory, DMA,
the GPU or GS (the PS2's graphics chip), sound, controllers, memory cards
and the BIOS or kernel calls the game makes. `recomp` can also emit x86-64
(SysV or Win64) or arm64 machine code alongside the Odin source
(`native_arch`, `native_out`).

`play` uses the machine-code route, so it needs no Odin source and no port.
A port lives in its own repository: it supplies the game's executable (from
a disc the user owns), a `recomp` options file, and any per-game code. See
[Making a port](porting.md).

## Layout

| Path | What |
|---|---|
| `recomp/` | The recompiler: `mips/` (shared decoding and function discovery), `r3000/`, `r5900/`, `vu/` backends, `native/` machine-code emitter |
| `play/` | `play`: runs a game from its disc image, converting it to native code on its first run |
| `core/` | Console-independent runtime: coroutines, save states and rollback, netplay, input and rebinding, audio, recording and replay, Vulkan device, capture; `disc` (disc images, ISO9660 and disc ids); the user data directory; compatibility counters and the COMPAT line |
| `psx/` | PS1 runtime: `cpu`, `gte`, `gpu` and `render`, `spu`, `mdec`, `bios`, `io`, `native` (the names native code imports), `host` (SDL2 window, pacing, input), and the interpreter, checkpoints and hooks |
| `ps2/` | PS2 runtime: `cpu`, `mem`, `dma`, `gif`, `gs` (Vulkan), `vu`, `ipu`, `iop` (HLE IOP modules, memory cards), `kernel`, `r5900` (EE instruction decoder), `host` (SDL2 window, audio, input, net), and the interpreter and bus |
| `web/` | The browser pages (convert and play), their build and deploy scripts |
| `mods/` | `build.sh`: builds a mod from C or Odin against a game's mod API |
| `tools/` | `gamedata` (checks, places and ranks game data files), `hle_scan` (the calls into Sony code a disc makes, and which of them the HLE serves) |
| `.github/` | Workflows: `ci`, switched off, and `game-data`, which turns a labelled game data issue into a pull request |
| `tests/` | The tests; see [Tests](testing.md) |
| `docs/` | These pages |

## Settings in the code

Settings are environment variables, read with `core.env`. The full list is
wherever each setting is read; see `core/env.odin` for how names are built.
`play` reads them with the `PS_` prefix. A port chooses its own prefix when
it is built (`-define:ENV_PREFIX=GAME_` makes settings read `GAME_*`).
Debug aids such as scripted input (`INPUT`, `STICK`), replays and memory
pokes are described where they are read.

## The play program

`play <disc image>` converts the disc's executable to native code for the
host on its first run, in a child process (`play --convert`), and keeps it
in the disc's folder under the user data directory. A build made without
`-define:COMMIT=<hash>` is a development build and converts every time.
When the conversion fails, the game runs in the interpreter.

`play --compat` runs each disc in a child of the same executable as `play`
would run it, headless, unpaced and as a COMPAT run (`core/compat.odin`), and
keeps one row per disc id in `compat.tsv`. `play/compat.odin` describes
each column.

## Using the recompiler

```sh
odin build recomp -collection:ps=. -out:recomp-bin
./recomp-bin path/to/recomp.tsv
./recomp-bin [--arch <x64_sysv|x64_win|arm64>] path/to/game.cue [source dir]
./recomp-bin --mod-api path/to/recomp.tsv <out dir>
```

Given a disc image (a `.cue` sheet, or a single-track `.bin` or `.iso`) in
place of an options file, recomp needs no options: it compiles the
executable `SYSTEM.CNF` names (`PSX.EXE` on a PS1 disc without one) to
machine code for the host (or for the `--arch` given), into
`<serial>.<arch>.bin` in the working directory, and to Odin source too when given a source directory. Code the
executable loads from other files (PS1 overlays) is not found; an ELF
without `.text` has its executable sections compiled whole, data in them
included.

`--mod-api` writes a PS1 or PS2 program's mod API, `mod_api.h` and `mod.ld`, for
building mods (see [porting](porting.md)).

recomp also builds for `wasi_wasm32`, where it reads only what WASI
preopens. That build is the web converter: `web/` is a static page that
converts a disc in the browser, with nothing sent anywhere. A Worker runs
`recomp.wasm` on `web/wasi.js`, a WASI shim that provides only the imports
recomp has. The shim reads the picked disc files in slices
(`FileReaderSync` on `File.slice`, through a 64 KiB block cache), so the
image is never read whole, and the blob comes back as a download.
`web/build.sh <out dir>` builds `recomp.wasm` (then shrinks it with
`wasm-opt -O3` when binaryen is installed) and copies the page files
next to it with `commit.txt`. The page shows that commit: use the blob
with the player built from the same commit. Serve the out dir from
any static host, with `.wasm` as `application/wasm`. The host should also
send the page's Content Security Policy (the one in `index.html`'s meta
tag) as a `Content-Security-Policy` header: a Worker takes its policy from
its own response's headers only, so the meta tag does not cover it.

`web/deploy.sh` rebuilds the page from a clean checkout and commits it to
the local `gh-pages` branch (the out dir plus `.nojekyll`), which GitHub
Pages serves. It never pushes. Pages cannot send headers, so there the
meta tag is the only policy.

`tests/wasi/run.mjs` runs the same build on the same shim under Node 24 or
newer (a development harness, no npm packages); its blob for an arch is
the host build's byte for byte:

```sh
web/build.sh <out dir>
node tests/wasi/run.mjs <out dir>/recomp.wasm <blob dir> --arch arm64 path/to/game.cue
```

`tests/wasi/serve.py` checks the page itself in a browser. It serves the
out dir and the named disc files, and prints a URL for the page's test
mode (`index.html?test=<disc url>&arch=<arch>`). Open that URL in any
browser: the page converts the disc, read by HTTP Range requests rather
than a picked file, and posts the blob and a report (sha256, size, time,
user agent, errors, any CSP violation). The server writes them out and
exits. With `--pick` and no disc, the URL opens pick mode
(`index.html?pick=1`) instead: pick the disc in the page as a user does,
read through `File.slice`, press Convert, and the page posts the same
report. serve.py sends the CSP header on every response:

```sh
python3 tests/wasi/serve.py <out dir> result.json path/to/game.iso --arch x64_sysv
python3 tests/wasi/serve.py <out dir> result.json --pick --arch x64_sysv
```

play builds for `wasi_wasm32` too, and `play.html` on the same out dir runs
a disc in the tab. `play.wasm` is built with wasm SIMD (`simd128`), so it
needs Chrome 91+, Firefox 89+ or Safari 16.4+. A Worker runs `play.wasm` on `web/wasi.js` and
`web/sdl.js`, which provides the SDL 2 calls play makes (the
`system:SDL2` imports). The Worker never yields while the game runs, so it
shares three `SharedArrayBuffer`s with the page (`web/layout.js`): control
(the page writes the gamepads, read from the Gamepad API, and pushes key
events), audio (a ring of s16 frames that an AudioWorklet, `web/audio.js`,
plays) and present (three slots; the Worker writes each frame's draw
commands and textures into a free slot, and the page replays the newest
one with WebGL2 on each animation frame, `web/present.js`).
`SharedArrayBuffer` needs a cross-origin isolated page: a host that sends
`Cross-Origin-Opener-Policy: same-origin` and
`Cross-Origin-Embedder-Policy: require-corp` gives that directly, and on
one that cannot (GitHub Pages) the page registers `web/sw.js`, a service
worker that adds the headers, and reloads once. WebKitGTK isolates a page
through the service worker; whether Safari does is not verified.
The service worker also keeps the build's own files (the pages, their
scripts, both .wasm and commit.txt) in a cache named for the build's
commit, so once a page has loaded, it loads again with no network, and a
stored disc plays offline. Each navigation checks commit.txt with the
network (2 s at most); a newer deployed build is served from the network
at once and replaces the cache. A build from a tree with changes caches
nothing.

The page keeps two things in the origin private file system (OPFS),
`web/readers.js`. A disc that is started is copied there, so it can be
played again without picking it; the Worker reads it through sync access
handles. play's data directory (`GetPrefPath` is `/data/`: settings,
memory cards, and any wasm32 native blobs and their keys) is mirrored
there file for file: loaded before a run and written back when the
module exits or fails. A run that the tab's closing cuts short stores
nothing. Play on a stored disc first runs `play --convert-store` in a
Worker, which puts the disc's wasm32 blob in the store unless this
build's is there already; a disc just picked starts without that step.
During a run, learned code and VU microprograms are compiled in Workers
of their own. Test mode starts from an empty `/data` and stores nothing,
so its runs compare with native ones, unless `convert=1` converts and
stores first. The wasm build has no GPU GS, so a PS2 game draws in
software. Netplay works only between two pages on one machine, through
the test server's signalling (`tests/wasi/serve.py --net`); the public
page has no signalling server.

With a finger as the main pointer (`?phone=1` or `0` says so for a test) the
page is `web/phone.js`'s: a library, the play stage and a menu. The library,
its panels, the loading room and the touch controls' pictures are drawn by the
launcher itself, built as `launcher.wasm`
([launcher-module.md](launcher-module.md)); `web/launcher.js` is its host. The
page draws only when it asks, and not at all while a game runs. The page's
panels stay HTML, which the module is told of and which a press in it presses;
without the module, or by `?launcher=0`, that HTML is what shows. Its
touch pad (`web/pad.js`) is one more gamepad: each touch event writes the
buttons and sticks into the control buffer's first pad slot, which a real
gamepad takes when there is one. A picked disc is copied into the store by
`web/disc-worker.js` before it runs, so it is converted before its first run
too. Paused or hidden, the page sets `CONTROL.PAUSE_WORD`, and the Worker
waits in its next `SDL_PollEvent`.

Tested: headless Brave and Firefox on Linux (`tests/wasi/serve.py --play`,
see [testing](testing.md)). Other browsers and phones are untested. Some
games run slowly in the page.

The options file is tab-separated: a `key<TAB>value` header row, then one
option per row; lines starting with `#` are comments. `backend` (`r3000` or
`r5900`) picks the console; the backend's header comment lists the rest of
its options (`exe`, `disc`, `out`, `runtime`, `code_lo`/`code_hi`,
`cycles_per_insn`, `native_arch`/`native_out`, ...). Numbers are hex where
the header says so. File and directory paths in it are opened as given, so
relative ones are relative to the directory recomp runs in.

A port imports the runtime through the `ps` collection, for example
`odin build port -collection:ps=<path to ps-recomp> -use-separate-modules
-o:speed`. `-use-separate-modules` lets a generated program of many packages
build in parallel (a few minutes for a PS2 game of about 20 packages, much
longer without it). Generated code is not vetted: check it without `-vet`.

`glslc` is needed only to rebuild the shaders
(`ps2/gs/shaders/build.sh`, `psx/render/shaders/build.sh`); the compiled
`.spv` files are committed.
