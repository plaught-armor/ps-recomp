# Making a port

A port turns one game into its own native program, with its own fixes and
features. It lives in its own repository. [How it works](how-it-works.md)
covers the recompiler and its options file.

The quickest start is an export (below), which writes a working port
for one disc. A port repository holds its `recomp.tsv`, a main package driving the
runtime and any hand-written replacements; the game's files come from the
user's disc. `out` is the generated package's directory: put it inside the
main package's directory (`port/rec` for a main package in `port/`) so main
can `import "rec"`. `runtime` is the import path the generated code uses
for the runtime, as `ps:psx` or `ps:ps2` through the collection. Minimal PS1
options:

```tsv
key	value
backend	r3000
exe	SLUS_000.00
out	rec
runtime	ps:psx
code_lo	80010000
code_hi	80080000
cycles_per_insn	2
```

With `disc`, the path of the user's disc image (a `.cue` sheet, or a
single-track `.bin` or `.iso`), `exe` is read from the image: it is a path
on the disc, and left out it is the executable `SYSTEM.CNF` names.

Without `code_lo` and `code_hi`, the PS-X EXE's whole text segment is
code. Without `out` no Odin source is written; `runtime`,
`cycles_per_insn` and `package_insns` have defaults, named in the
backend's header comment.

For `r5900`, give `exe` (the ELF), `out` and `runtime` (`ps:ps2`); the
code range defaults to the ELF's `.text`, or give `code_lo` and `code_hi`,
or, for code split by data, `code_ranges`: the path of a tab-separated
file with a `lo<TAB>hi` header row and one hex range per row, in
ascending order.

## PS1

The main package imports `psx "ps:psx"`. Pass the path of the disc image
(a `.cue` sheet, or a single-track `.bin` or `.iso`) and the generated
functions to `psx.run`; it reads the EXE `SYSTEM.CNF` names, or takes the
bytes given as `exe`. It sets up the runtime in order (CD, tracing,
window, functions, native code, events, SPU and XA, timers, DMA, BIOS,
memory cards), points `gp`, `sp` and `fp` at the EXE's values and calls
its entry; it returns false when a step fails, with the reason printed,
and true when the entry returns. `overlays` (`rec.register_overlays`,
generated only with `overlays`), `learned_funcs` (`rec.register_learned`,
always generated; see [PS1 overlays](#ps1-overlays)), `native` (a blob for `psx.load_native`,
which on failure prints why and keeps the Odin functions), `cards`,
`setup` and `hooks` are optional. `setup` runs before the window opens;
`hooks` runs once the functions are registered, and is where the port
replaces guest functions (`cpu.hook`, `cpu.hook_overlay`) and sets
`host.vblank_hook`, `present_hook`, `pad_hook` or `key_hook`.
`psx/hooks.odin` is the runtime's internal wiring.

```odin
package main

import "core:os"
import psx "ps:psx"
import "rec"

main :: proc() {
	if !psx.run({disc = "game.cue", title = "Game", funcs = rec.EXE_FUNCS[:]}) {
		os.exit(1)
	}
}
```

## PS2

The main package imports `"ps:ps2"`, `cpu "ps:ps2/cpu"`,
`host "ps:ps2/host"`, `iop "ps:ps2/iop"` and `mem "ps:ps2/mem"`. Open the
disc image with `iop.disc_image_open(path)` (or set `iop.disc_dir` to a
directory of the disc's files, default `.`), `ps2.init()` (maps RAM, so it
comes before anything that writes RAM), `rec.register_all()`, optionally
`ps2.load_native(path)`. `iop.disc_boot()` names the ELF `SYSTEM.CNF`
boots and `iop.disc_file(name)` reads it. `mem.load_elf(data)` copies the
ELF's `PT_LOAD` segments into RAM and returns `entry, ok`. Set
`cpu.state.r[29].d[0] = mem.RAM_SIZE - 16` and call `ps2.run(entry)`,
which never returns. `kernel.vblank_hook`, run every vblank, is where the
port presents the picture, reads input and paces. `ps2/host` does that
for a port: `host.platform_init(title)` opens the window and audio and sets
the hook, and `host.pad_hook` lets the game remap each player's input.

```odin
package main

import "core:os"
import "ps:ps2"
import cpu "ps:ps2/cpu"
import host "ps:ps2/host"
import iop "ps:ps2/iop"
import mem "ps:ps2/mem"
import "rec"

main :: proc() {
	if !iop.disc_image_open("game.iso") {
		os.exit(1)
	}
	ps2.init()
	if !host.platform_init("Game") {
		os.exit(1)
	}
	rec.register_all()
	boot, found := iop.disc_boot()
	if !found {
		os.exit(1)
	}
	data, read := iop.disc_file(boot)
	if !read {
		os.exit(1)
	}
	entry, ok := mem.load_elf(data)
	if !ok {
		os.exit(1)
	}
	cpu.state.r[29].d[0] = mem.RAM_SIZE - 16
	ps2.run(entry)
}
```

## Mods

Mods hook guest functions without changing the port. `core/mod.odin`
reads each mod's manifest (`mod.tsv`), orders the mods (dependencies,
then `before` and `after`), and builds one chain per hooked function:
before hooks in load order, at most one replacement, after hooks in
reverse load order. A hook is keyed by the function's address, the
overlay slot and id for overlay code, and the function's first four code
words, as the mod was built against.

On PS1, `cpu.mod_install` puts the chains in the dispatch tables, after
the port's own hooks (`hooks`), with `cpu.mod_sp` set to the top of the
mods' stack. Recompiled executable functions are wrapped through
`cpu.hook`, so a port hook still runs inside the mods'. Recompiled
overlay functions have their entry replaced, and interpreted functions
get an entry whose original is the interpreter. A chain runs only while
its code is in RAM: the overlay's id at its slot and the function's
first words; otherwise the call runs as if no mod were loaded.

Before and after hooks run on the mods' stack with time frozen: every
register, the cycle count and cop0 included, is put back when a hook
returns, so a hook changes the game only through memory. No event or
interrupt is handled inside a hook; one that comes due there is handled
as soon as the hook returns. An event a hook schedules counts its delay
from the hook's own cycle count, so it lands later in game time by the
hook's length. After hooks see the arguments (a0-a3) and the results
(v0, v1). The replacement runs on the game's stack and in game time,
except when it is called from inside a hook: then it runs in that hook's
frozen time. A replacement runs the function it replaces through
`mod_call_original()` (cast to the function's type): the innermost running
replacement's original, recompiled or interpreted, without its hooks;
the replacements running are per thread, so an original may switch threads.
It is fatal, with the same message on every build, when called from a
hook (or a hook inside a replacement), from code an original runs, from
guest code the BIOS calls back (an interrupt or event handler, a
`qsort` compare function), from a program `Exec` or `LoadExec` started,
or with no replacement running: none of that code is inside the
replacement, unless it is a replacement itself. A replacement may tail-call
it (`return mod_call_original(x)`, a `jr`). When the function's code is no
longer in RAM (another overlay loaded at its slot meanwhile), it is fatal
too, naming the overlay. `Exec` or `LoadExec` inside a hook is fatal.
An install error leaves nothing installed.

On PS1, `play` loads the mods in the disc's data directory, `mods/`
(`psx.mods_identify` reads them once, `psx.mods_load` installs that set
after the port's `hooks`): every subdirectory with a
`mod.tsv` is a mod, its code in `mod.elf` beside it. An optional
`mods/mods.tsv` lists mod ids, one a line, in the order the user wants
them; dependencies and `before`/`after` still come first. A manifest's
`disc`, when set, names the disc id or its serial; another disc gets a
warning and the mod loads anyway. Any load error stops the boot.

`mod.elf` is a 32-bit little-endian MIPS executable linked inside the mod
region, 0x1f400000 up to 4 MiB (physical; expansion 1, which no PS1 game
uses). Its `.mod_hooks` section holds nine-word records: the kind (0
before, 1 after, 2 replace), the hooked function's key (slot, id,
address, four code words) and the mod function's address, which must lie
in the ELF's segments. The region holds the mods' images where they are
linked, a guard word, then the 16 KiB mods' stack; two mods whose images
overlap are a load error naming both. With no mods there is no region and
the bus is as before. LEARN skips mod code. A checkpoint pass saves and
puts back the whole region; RAM dumps leave it out. A hook that writes the
guard (overflows the stack) is fatal when it returns.

The mods' functions run as native code. Each `STT_FUNC` symbol of the
ELF's `.symtab` with a size, inside an executable segment, is a function;
`play` compiles them all in a child (`play --mods <mods directory>
<out>`, recomp/r3000's `learned_blob`) to `mods.<arch>.bin` in the disc's
data directory, keyed by `core.mod_set_hash`: the mod API, then each mod
in load order, its id, `mod.tsv` and `mod.elf`. An edited, added or
removed mod, another order or another build compiles it again. At load
`native.load_mods` checks every function's words against the region; a
blob that does not match is refused with a message, its key removed, and
the mods are interpreted. A call to a mod function's first word runs its
native code (`cpu.mod_funcs`); a branch out of it is interpreted, as in
learned code. A mod ELF with no `.symtab` runs interpreted, with a
message. `NATIVE=0`, `MOD_NATIVE=0`, `FLAT` builds and ports (which do not
compile) interpret mod code.

Mod code must not change: a store into a mod function's code is fatal,
naming the mod and the address, interpreted or native. Self-modifying mod
code is unsupported. Data segments stay writable.

A PS1 mod is C, built against the game's mod API.
`recomp --mod-api <options.tsv> <out dir>` reads the options file's
`exe`, `overlays` and `funcs` and writes `mod_api.h` and `mod.ld`. Each
function in `funcs` is named `<space>_<entry>` (`ram_80012345`, or the
overlay file's name and the entry). The row's `name` is an alias when it
is a C name used by that one function only, is not a keyword or a
reserved name, and does not start like a `<space>_` name. Rows whose entry does not have
four words in its image are left out, with a count. The header declares
each function `long_call`: a `jal` from the mod region cannot reach the
game's code, and ld.lld links a wrong target there without an error. It
also gives `MOD_BEFORE(target, fn)`, `MOD_AFTER` and `MOD_REPLACE`, which
emit a `.mod_hooks` record keyed by the function as the game has it, and
`mod_call_original`, at an address `mod.ld` reserves below the region. Then
`mods/build.sh <api dir> <mod dir> [--origin <hex>]` compiles every `.c`
in the mod directory with `mods/rt.c` (memcpy, memset, memmove and memcmp,
so the mod never calls the game for them) into `<mod dir>/mod.elf`. It
needs clang, ld.lld and llvm-nm. The image is linked at the region's
base, or at `--origin` (hex, 16-byte aligned, in the region) for a second
mod that loads with the first. The build fails when the mod defines a name
`mod_api.h` gives a game function or the runtime (the script's address
would win over the mod's own definition, silently), when a loaded section is not one `mod.ld`
places (`--orphan-handling=error`), and when the image runs past the
region's guard word and stack. An overlay file too short for its id word
is an error.

A PS1 mod can be Odin instead: `.odin` files in the mod directory are one
package, built against `game/game.odin` (written beside `mod_api.h`),
which it imports as `"api:game"`. Each game function is a `game.Fn` named
as `mod_api.h` names it, called through a proc type the mod gives it
(`game.call(proc "c" (u32) -> u32, game.ram_80012345)(x)`); a hook is a
global `game.Hook(type_of(fn)){kind, target, fn}` marked
`@(export, link_section = ".mod_hooks")`, and
`game.original` is `mod_call_original`. Odin has no MIPS target, so
build.sh compiles the package to LLVM IR for 32-bit ARM (little endian,
32-bit pointers, as the R3000), with no entry point, allocator, RTTI or
thread locals, retargets the IR to mipsel, compiles it with llc
(`-mcpu=mips1`, soft float) and links it as a C mod, `--gc-sections`
dropping what the runtime adds and the mod does not use. It needs odin
and llc too. The code runs on no Odin runtime: no `context`, no
allocator, no startup code. The IR follows the ARM ABI, so a hook or a
`game.call` passes and returns integers and pointers only. A global whose
initializer Odin cannot place at link time (inside a struct, a `rawptr`
of a proc or the address of a variable) is set by startup code the mod
does not run; build.sh compiles the package once unoptimized, one module
per package, to find those stores, and fails naming the global. C and
Odin files can share a mod.

A mod's settings are ints the user picks. In C, `MOD_SETTING(var, def,
min, max, step, label)` defines `struct mod_setting var` in
`.mod_settings`, whose `var.value` the mod reads; in Odin, a global
`game.Setting{def, min, max, step, "name", "label"}` marked
`@(export, link_section = ".mod_settings")`. A record is six words: the value (the
ELF's is the default), the range and step, and the addresses of the name
and label strings in the image. A default outside the range, or a step
below 1, fails a C build. `mod_elf_read` gives them as
`Mod_Image.settings`, in declaration order, each with its record's
address, and refuses a bad range or step, strings not in the image's
file bytes, a name that is not a C identifier, or a name that repeats. The user's
values are in `settings.tsv` in the mods directory, beside `mods.tsv`:
lines of a mod id, a setting's name and a decimal value, tab separated.
A setting without a line has its default. A line for a mod not loaded is
kept for when it is; a malformed line, an unknown setting or a value out
of range gets a warning and is skipped. After the images load, the
console writes each value over its record's value word in the region
(`core.mod_values_write`), so the mod's code reads it as any global.
Values take effect at boot. `core.run_settings` lists the loaded mods'
settings (load order, then declaration order) with the value the run uses
and the one saved, for a port's menu; `core.mod_setting_save` writes a
new value to `settings.tsv` for the next run, keeping the other lines,
with no line for a default. `core.run_mods`, which input records and
netplay carry, is `core.mod_run_hash`: `mod_set_hash` while every value
is its default, otherwise a hash of it and every value off its default.
The mods blob stays keyed by `mod_set_hash`, so a changed value does not
compile it again.

A PS2 mod's API comes the same way from an EE options file (`exe`, and
`disc`): its functions are the ones recomp finds, in one space, `ram`,
keyed by slot 0 and the boot program's id (the low word of the XXH3-64 of
its ELF file, as the kernel names it), with the signature words of the ELF
as loaded, before a `words` patch. The mod region shares the game's
256 MiB segment, so game functions are plain calls. Mods use the n32 ABI:
integer arguments in a0-a7 and then on the stack, as the game passes them,
but floats by position where the game's EABI counts them apart, so a mod
must not hook or call a game function that takes or returns a float
(`mod_api.h` says so, and how to wrap one). `mods/build.sh` builds for
the console `mod_api.h` names (`MOD_ARCH`): an EE mod is MIPS III n32
code with single floats only, and needs llvm-objdump too. The R5900 has
no 64-bit multiply or divide, no LL/SC, no double floats and only part of
the MIPS III float operations (build.sh lists the ones it has), so the
build fails, naming the function and the instruction, when the linked mod
has another, and names the compiler routine a double or a 64-bit integer
to or from float would call. `(int)f` is one: it compiles to `trunc.w.s`,
so convert with `mod_f2i` (in `mod_api.h`) or keep to integer math. On the
EE, after hooks see a0-a7 as the function was called with. n32 code saves
only the low 64 bits of the registers a callee keeps ($16-$23, $28,
$30) and only the even float registers of $f20-$f31, while the game keeps
all 128 bits and all twelve, so the runtime puts their upper halves and
$f20-$f31 back when a replacement returns, as it puts every register
back after a hook.

Limits:

- Only calls are hooked. A jump the interpreter steps into enters the
  function without its hooks: a `j` past a run's first word, or a `jr`
  through a register other than `$ra` to a target not in the fixed table.
  Recompiled code turns every jump out of a function into a call.
- A hook must not switch threads (`ChangeTh` inside one is fatal) or
  wait for an event (none comes while time is frozen).
- `FLAT` builds install mods too. A guest call to a hooked function runs
  its chain as a continuation of the flat run: the replacement or an
  interpreted original may switch threads or wait, as with no mod. A call
  from host code (a hook's own call, an HLE stub's) runs its chain nested,
  where a thread switch or a wait is fatal. A hooked function recursing
  more than 4 deep runs nested; a stop inside it is fatal. So does every
  hook in an executable that Exec or LoadExec started.
- The running replacements and hooks (`cpu.mod_inner`, `mod_depth`,
  `mod_held`) are not in a save state; they become state when PS1
  snapshots land.
- IOP hooks are untested.

A run's mods are part of what it ran. `psx.mods_identify` and
`ps2.mods_read` note the set (`core.mods_note`: `core.run_mods`, the
`mod_set_hash` the mods blob is keyed by) before the input record opens,
and print `psx: mod set <hash> (<n> mods)` (`ps2:` on the PS2).
With mods loaded, the compat line's build column is the commit with
`+mods.<hash>` after it, and an input record's second line is
`X <hash>`. A replay refuses a record made with another set, with mods
on a run without, and without mods on a run with them. A netplay HELLO
(version 3) carries the set and a hash of the disc id (`core.run_disc`,
which `ps2.boot` and `psx.run` set, ports included); a peer with a
different one is refused, and so is a peer of another protocol version,
before any other field is read. Snapshots, `PS_DUMP_HASH` and blob keys do not
carry the set.

## On the web

A PS1 port's web build is a page that plays the player's own disc with the
port's features. It is the web player ([Play in the browser](browser.md))
with the port's `setup` and `hooks` added, and it holds no code or data of
the game: the page converts the player's disc itself. Do not import `rec`
or `#load` anything taken from a disc in it.

Put a small main package and a `port.json` in a directory of their own, and
keep the port's features in a package both mains import:

```odin
package main

import "core:os"
import "ps:play"
import "../src/features"

PORT := play.Port {
	name     = "Game",
	serial   = "SLUS-00000",
	release  = "the US release",
	exe_sha1 = "...", // of the executable the port's addresses are for
	recomp   = #load("../../tools/recomp.tsv", string),
	funcs    = #load("../../tools/funcs.tsv", string),
	patches  = #load("../../tools/patches.tsv", string),
	setup    = features.boot,
	hooks    = features.init,
}

main :: proc() {
	os.exit(play.run_port(os.args, &PORT))
}
```

```json
{
	"name": "Game",
	"disc": "the US release, SLUS-00000",
	"about": "A line for the page.",
	"options": [
		{ "key": "battle.speed", "label": "Battle speed", "choices": [["1", "Normal"], ["2", "2x"]] }
	]
}
```

```sh
ps-recomp/web/build.sh <out dir> port/web
```

Serve the out dir as any static site; several ports can share a host, each
in its own directory. What the build does differently from a native port:

- **Discs.** A disc with another serial, or whose executable has another
  SHA-1, is refused on the page, which names both. It is not kept.
- **Tables.** Of the recompiler's options the page takes `code_lo`,
  `code_hi`, `funcs` and `patches`, as text. List each function of the
  executable that you hook in `funcs`, so that the conversion starts a
  function there. The tables are part of the converted code's key: a build
  with other tables converts again.
- **Hooks.** `cpu.hook` and `cpu.hook_overlay` take a function that is in no
  table yet (`psx/cpu/hook.odin`). The hook stands while the function is
  interpreted, once it is converted, and after learned code is swapped in
  mid-run; the original runs the function as it is at that moment. So a
  wrong address is not an error, as it is natively: `PS_HOOK_LIST=1` prints
  what was hooked, to hold against `funcs`. Only code present as a call's
  target is hooked, as natively. Mods go over the port's hooks.
- **Patches** hold only in converted code, never in the interpreter, so the
  page converts a new disc before its first run. A player can press Skip,
  or the conversion can fail: do not rely on a patch for more than looks.
- **32 bits.** `int` and pointers have 32 bits in wasm32. Keep guest
  addresses in `u32` and print them as `u32`.
- **Maths.** There is no C library: LLVM's calls to one are answered by
  `core/libm_wasi.odin`, and one it does not have leaves the page unable to
  start (`Import "env" "<name>"`). Add it there.
- **No `fork`, threads or Vulkan.** `host.preload_fork` returns false;
  work done ahead in a child must also work when needed. The picture is
  drawn on the CPU: leave `render.hardware_renderer` false.
- **Files.** Keep the port's own files in `play.port_dir()`, the disc's
  directory, which the page keeps in the browser's storage with the memory
  cards. Read what the port needs of the game from the disc at run time.
- **Options.** The page shows each of `port.json`'s options, first "As set
  in the game". `play.port_settings()` gives `setup` the ones picked.

`tests/webport` is a whole example, on a program of our own.

## Settings and memory cards

Build with `-define:ENV_PREFIX=GAME_` so settings read `GAME_*`. PS1 cards
are 128 KiB images, `slot1.mcd` and `slot2.mcd` in the working directory
(`MCD`, `MCD2`, or `bios.card_files` before `memcard_init`). PS2 cards are
directories, `memcard0/` and `memcard1/` in the working directory or in `MC`.

## Start from an export

`play --export <disc image> <dir>`, or Export in the launcher, writes a
repository for the disc into a missing or empty directory. Next to the
notes, settings and picture it holds a port that builds as it is:

| File | What it is |
|---|---|
| `tools/recomp.tsv` | The recompiler's options, `out` set to `port/src/rec`; `setup.sh` adds the disc row. |
| `setup.sh` | Builds `recomp` from the `ps-recomp` submodule, recompiles the disc `local.tsv` names, then runs `port/build.sh`; `sh setup.sh rec` stops after the recompile and prints the size of `port/src/rec`. |
| `port/build.sh` | Builds `port/game` with `COMMIT` set to the submodule's commit. |
| `port/src/main.odin` | Boots the disc with the generated code, as the player does. Change the game here. |
| `port/src/local.odin` | Reads `local.tsv`: the disc image, the player's data for the disc, its settings, memory cards and learned code. |
| `tests/run.sh` | A headless compatibility run of `port/game`, `press.txt` as its input, to a frame count (3600 by default), on the player's memory cards for the disc. |
| `local.tsv` | Where the disc image and the player's data are. Git ignores it. |
| `.recomp.json` | The port's row on [recomp.fyi](https://recomp.fyi/add.html), read from the root of a public repository: game, system, serial, `status` `exploring`, `targets` `Linux`. Move `status` on as the port grows; add `region`, `maintainers` and `notes` there. It never names the disc image: the site refuses a file that mentions a ROM or an ISO. |

The README gives the commands: add ps-recomp as a submodule at the
commit of the player that wrote the export, then `sh setup.sh`. The
learned code the player compiled for the disc is used only while the
submodule is at that commit, and only when the player was built with
`-define:COMMIT=$(git rev-parse HEAD)`: the full hash, as
`port/build.sh` passes. A player built with a short hash or with no
`COMMIT` writes learned code the port cannot use. When the port does not
use it, it says why and interprets what it did not recompile.

`tests/run.sh` runs on the player's memory cards for the disc, as
`COMPAT_CARDS=keep` does, not on the blank ones a player compatibility
run starts with, so a game with saves can take another route. To compare
its compat line with the row in the export's `docs/notes.md`, make that
row with `COMPAT_CARDS=keep play --compat <disc image>`. The line gives
`interp_insns`; the row's `interp_share` is `interp_insns *
cycles_per_insn / cycles`, at most 1. The generated `port/src/rec` is ignored by git, so a
fresh clone runs `setup.sh` again. Mods are not exported. The scripts need a POSIX shell and have
only been run on Linux; Windows and macOS are untested.

### Memory for the build

`port/build.sh` needs much more memory than the generated source is large.
The Odin front end parses and checks every package of `port/src/rec` and
holds all of their syntax trees at once, so the peak grows with the size of
the generated source. The number of packages, `-thread-count` and `-o:none`
do not change it. Measured peaks:

| Generated source | Build peak |
|---|---|
| 2.6 MB (a PS1 executable, no overlays) | 1.14 GB (12.6 s) |
| 29 MB | 6.7 GB |
| 30.7 MB | 6.82 GB |
| 53 MB | over 9.0 GB (stopped there, not a full peak) |
| 145 MB | over 10.2 GB (stopped there, not a full peak) |

Run the build with no other large jobs on the machine. On a system with
less memory than the peak, it is stopped by the out-of-memory killer.

`sh setup.sh rec` recompiles without building: it writes
`port/src/rec` and prints its size, so the peak can be judged before
`sh setup.sh` (or `sh port/build.sh`) builds.

### PS1 overlays

The recompiler compiles the PS-X EXE. Code the game loads from other files
at run time (overlays) is interpreted unless the options give it, in one of
two ways.

`overlays` names a directory holding the overlay files and a
`manifest.tsv` with a `file<TAB>slot` header row: each file's name in that
directory, and the hex address it loads at. The files are read from the
directory, never from the disc, so the port has to extract them itself
(how a game packs its overlays is its own). Each overlay is recompiled into
`ovl_NN` packages that `rec.register_overlays` registers; a function runs
while its overlay's first word (its id) is at its slot and its first words
match. In `funcs`, an overlay's space is its file name less `.bin`.

`learned` names a LEARN file: the code the player interpreted, recorded
as it plays (by default, or with `PS_LEARN=1`) in the disc's directory as
`learn/psx.bin`
(core/learn.odin). Each run in it that never stored into its own code is
recompiled into `lrn_NN` packages that `rec.register_learned` registers.
A learned function runs only while RAM holds the words it was recompiled
from, so it needs no knowledge of how the game loads its code, and code
the player never ran stays interpreted. Recording covers what the run
played: run the player through the parts of the game to cover, then
recompile. The file holds the game's code, so keep it out of
git. `learned.odin` is written with or without the option, registering
nothing without it. When the player's learned blob is also loaded (psx.Boot
`learned`), a function for the same code that the port recompiled wins.

### VU microcode

The recompiler compiles the VU programs in the ELF's `.vutext` section.
Microcode the game builds in data and uploads at run time (VIF MPG
packets) is not in the ELF; it is found only by running the game with a
capture, and without one it runs in the interpreter.

The player captures it as the game runs: it records both VUs' microcode
that has no native code in the disc's directory (`vu0-capture.bin`,
`vu1-capture.bin`; ps2/vu/capture.odin). The VUs run the native code they
have, so capturing does not slow the game, and a run over parts already
covered appends nothing. Each run appends what it saw, so the files grow
with every run and cover every part played. `PS_VU_CAPTURE=0` turns
capturing off; it is never a saved setting. A FLAT build captures only
when asked, as does a `PS_COMPAT` run's child, so a compat row comes from
the environment alone.

`PS_VU_CAPTURE=1` captures everything a VU runs, the microcode with native
code too: the VUs then run only in the interpreter, so the run is slower.

A run need not wait for the next one to run what it captured natively:
once the captures have stopped growing for 60 frames, or for a second when
the game runs slower than that, the player converts their microcode in a child process (`play --convert-vu`) and
loads the programs it did not have at the next frame after the child
ends (play/midload.odin). The child's blob is a temporary file, removed
once loaded; the disc's stored blob is compiled again on the next run, as
before. A load that would bring a program reading the VU1 status flags
beside a stored blob compiled without them is skipped (once, said in the
log) and waits for that run. `PS_MIDLOAD=0` turns it off;
`PS_MIDLOAD_WAIT=1` waits for the child at the frame that starts it, so
the load comes at the same frame on every run, and so does a run with
`PS_DUMP` or `PS_SHOT`, whose output is compared with another run's.
Netplay and rollback runs (`PS_NET_PEER`, `PS_SNAPTEST`, `PS_RBTEST`)
never load mid-run. A child converting for over 5 minutes is stopped; on
Linux it dies with its run, and a run removes the temporary files
(`ps-vu-<pid>-*.bin` in `TMPDIR`) of runs that were killed before
removing theirs.

A PS1 game's run that records its code and runs learned code loads its
new records the same way (play/midload_learned.odin), and so does a PS2
game's EE in a native build, beside its VU job: once they have stopped
growing for 60 frames (or a second), or for the EE after 120 frames (or two
seconds) of growing, the records no loaded blob covers, at most 480
per compile (2048 for the EE), go to a child (`play --learned-midload <psx | ee> <records>
<out> <run pid>`) through a temporary file (`ps-learn-<pid>-*` in
`TMPDIR`), and the run loads the blob the child writes. A PS2 game's IOP
code is not loaded mid-run; its next run compiles it. Nothing is
stored; the next run compiles its own set as before. The same switches
apply: `PS_MIDLOAD=0`, `PS_MIDLOAD_WAIT=1`, a `PS_DUMP` or `PS_SHOT` run
waits, and netplay and rollback runs never load mid-run. Only Linux is
tested; a macOS build compiles it, unrun, and Windows is unchecked.

Only one run at a time captures into a file: a run locks each file it
opens or makes until it ends, and a second run that finds the file locked
does not capture. The lock is taken on Linux and macOS, not on Windows,
where a second run is not caught. A run stopped
mid-write leaves its last record cut short; readers stop there and keep
the rest, and the next capture cuts it off. Each VU's file holds at most
2048 micro memory images; past that a run says so once and records no new
ones, and the programs they hold stay in the interpreter.

The player uses the captures too. Its next run converts the disc again
with them, so the VU programs (the captured ones and those of
`.vutext`) run as native code in the player as well. It converts again
only when a capture gains a program entry it did not have; runs that
repeat what is already recorded keep the stored code.

Then export the disc again (`play --export`): `local.tsv` names the
capture files that exist, and `setup.sh` adds each one still there to
`build/recomp.tsv`, so the recompiler compiles that microcode too. The
files hold the game's code, so they stay in the player's data, out of the
repository. Without them, a fresh clone builds the same as before, and
that microcode runs in the interpreter.

`PS_VU0_CAPTURE=<file>` and `PS_VU1_CAPTURE=<file>` capture one VU into a
file of your own (each wins over `PS_VU_CAPTURE` for its VU, and with
`PS_VU_CAPTURE` unset only that VU is captured, in full); name such a file
in `tools/recomp.tsv` by hand:

```
vu1_capture	build/vu1.cap
vu0_capture	build/vu0.cap
```

A capture file that is missing is a warning. The options are listed at
the top of recomp/r5900/gen.odin.
