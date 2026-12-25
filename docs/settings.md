# Settings

Settings are environment variables whose names start with `PS_`. Put one
before the command:

```sh
PS_GPU=sw ./play-bin path/to/game.cue
```

The most used ones can also be set in the [launcher](launcher.md#settings-screen)
(marked **L** below). It keeps them in `settings.tsv` files: one for all
discs in the data folder, and one in each disc's folder. An environment
variable always wins over both.

## Graphics

| Setting | Console | What it does |
|---|---|---|
| `PS_GPU` **L** | PS1 | `vk` draws with Vulkan (the default). `sw` draws in software. |
| `PS_SW` **L** | PS2 | `1` draws in software. Otherwise Vulkan, except the wasm build, which always draws in software. |
| `PS_PERF` **L** | Android | What a game asks of the phone, a comma-separated list: `hints` (a performance hint session), `cores` (the big cores only), `spin` (stays awake for the last 2 ms of a frame), `sustained` (a clock the phone can hold), `rate` (tells the display the game's rate). `hints,cores,rate` when unset, `off` for none. Not yet played on a phone. |
| `PS_BANDS` | PS2 | Software drawing only. The number of threads that draw, each a band of rows, 1 to 16. The default, 1, draws on the emulator's own thread. The play page's default is one fewer than the CPUs, at most 8. |
| `PS_GSGPU` **L** | PS2 | `1` draws in compute shaders, at the console's resolution, on any device with Vulkan 1.1 (no fragment shader interlock needed). `auto`, the default on Android, uses it only on a device that first draws a few test scenes as the software GS does. `0` is off, the default elsewhere. `PS_SW=1` wins over it. Not with the texture dump or pack. In the wasm build `1` sends the drawing to the page's GPU consumer (docs/gs-stream.md) when it has one. Without a device, or once it is lost, the software GS draws. Not yet played on a phone. In the launcher on Android only. |
| `PS_GS_AHEAD` | PS2 | With `PS_GSGPU` in a window: `0` makes the game wait at each vblank for the drawing of its frame to be handed to the device. The default lets it go on, so the game, the GS and the device work side by side, and shows the picture before last while the device is slower than a frame. It is off by itself in netplay and in runs that replay or compare. |
| `PS_FORWARD` | both | `<from>-<to>`: fast-forward between these vblanks, for tests. A player switches it with F4, or in the Android app's menu. |
| `PS_SCALE` **L** | PS2 | Window size as a multiple of the console's resolution, 1 to 8. Default 3. |
| `PS_UPSCALER` | PS2 | Vulkan only. `fsr1` uses AMD FidelityFX Super Resolution 1 EASU and RCAS when the window is larger than the internal picture. Otherwise output uses linear scaling. |

## How the game runs

| Setting | Console | What it does |
|---|---|---|
| `PS_NATIVE` **L** | Both | `0` runs the game through the interpreter instead of as native code. Slower; for checking a bug. |
| `PS_PLAIN` | PS1 | `1` runs the whole game in the plain interpreter, which follows the console's CPU most closely and is much slower. Without it, a game changes over by itself when it does something native code cannot follow, such as an exception handler of its own; `0` refuses to, and the game stops there. |
| `PS_FPU_EXACT` | PS2 | `1` makes the main processor's float adds, subtracts and multiplies come out as the console's to the last bit. Without it a result is now and then one unit of the last place off, which few games notice: try it when a character walks through a wall, a recorded demo goes its own way or a scripted scene never ends. It is slower: an add costs two to four times as much and a multiply more. Put it in the disc's own `settings.tsv`. The vector units are not affected. |
| `PS_IRX` **L** | PS2 | A game's own sound and I/O modules run on an emulated copy of the console's I/O processor. `0` turns that off: each module is answered as loaded, without running. |
| `PS_HOLD_VU1` | PS2 | A VIF1 transfer to the vector unit ends, and a GS FINISH it sends raises, only once the vector unit has run that long, as on the console. Games that wait on that pace their frames by it. `0` ends them at once. |
| `PS_LEARN` | Both | See [Learned code](#learned-code). |
| `PS_COVERS` **L** | Both | Launcher only. `0` stops downloading [cover art](launcher.md#cover-art), which sends game titles to GitHub. Covers already downloaded still show. |
| `PS_VU_CAPTURE` | PS2 | See [Learned code](#learned-code). |

## Learned code

The converter cannot see all of a game's code ahead of time. Some is only
loaded as the game runs. ps-recomp records that code in the disc's folder
and compiles it to native code for later runs.

- **`PS_LEARN`** covers code run through the interpreter: a PS1 game's
  overlays, and a PS2 game's I/O processor modules and interpreted main
  CPU code. This is on by default. `1` records the code every processor
  interprets. `0` records nothing and uses no learned code.
- **`PS_VU_CAPTURE`** covers a PS2 game's vector unit microcode that has no
  native code yet. It runs as native code later in the same run (once the
  recording has been quiet for a while) and in later runs, and a
  [port](porting.md#vu-microcode) compiles it too. Each run adds to the
  record. `1` records all of it, with the vector units run through the
  interpreter, so the game is slower. `0` records nothing.

## Play over the network (PS2)

Two players can play a PS2 game together over the network, with rollback
netplay. Both computers must run the same build and mods on the same disc,
from the same boot and memory card.

| Setting | What it does |
|---|---|
| `PS_NET_PEER` | `host:port` of the other player. Setting it starts netplay. |
| `PS_NET_BIND` | The address to listen on. Default `0.0.0.0:7000`. |
| `PS_NET_PLAYER` | Your player number, `1` or `2`. Default `1`. |
| `PS_NET_DELAY` | Frames of input delay. Default `2`. |
| `PS_NET_HASH` | Check that both games still agree every this many vblanks. Default `60`. |

For example, on each computer, with the other's address:

```sh
PS_NET_PEER=192.168.1.20:7000 PS_NET_PLAYER=1 ./play-bin game.cue   # computer A
PS_NET_PEER=192.168.1.10:7000 PS_NET_PLAYER=2 ./play-bin game.cue   # computer B
```

Netplay has only been run on Linux, like the rest of the project.

## Where your files go

All your files live in one user data folder:

| System | Default location |
|---|---|
| Linux | `~/.local/share/ps-recomp` |
| macOS | `~/Library/Application Support/ps-recomp` |
| Windows | `%APPDATA%\ps-recomp` |

Set `PS_DATA` to use a different folder.

| File | What it is |
|---|---|
| `library.tsv` | The launcher's list of discs. |
| `settings.tsv` | Settings for all discs. |
| `compat.tsv` | [Compatibility](compat.md) results, one row per disc. |
| `discs/<disc id>/` | One folder per disc: saves, memory cards, converted and learned code. |
| `discs/<disc id>/cards-<tag>/` | Memory cards of a run with `PS_CARD_TAG=<tag>`: a test run on its own cards. |
| `discs/<disc id>/settings.tsv` | The disc's own launcher settings. |
| `discs/<disc id>/thumb.ppm` | The disc's picture from the last time you quit. |
| `covers/<disc id>.512.ppm` | A game's [cover art](launcher.md#cover-art); `.miss` when there is none. |
| `icons/<disc id>/` | A game's [downloaded icon, or icon from its disc or from its memory](launcher.md#cover-art); `covers/<disc id>.icon.miss` or `.disc.miss` when there is none. |
| `discs/<disc id>/play.log` | What the disc's last launcher run printed. |

## Other settings

More settings exist, mostly for debugging. Each is described in the code
where it is read; see [how it works](how-it-works.md#settings-in-the-code).
`PS_TTY`, `PS_SET` (the id of the set's first disc, which a game's icons are
kept under) and `PS_LOADING` (where the launcher's window is and the game's
title, for the loading screen) are not settings: the launcher sets them for the
games it starts.
