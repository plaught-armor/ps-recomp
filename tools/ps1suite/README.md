# PS1 hardware test suites

`run.py` runs PS1 test programs whose expected results were recorded on real
consoles, and scores ps-recomp against them. `disc.py` puts each program on a
disc image with an ISO9660 volume and a SYSTEM.CNF, so it is loaded, and gets
its stack, the way the BIOS boots a game.

The programs are not part of this repository:

- **nugget** (https://github.com/grumpycoders/pcsx-redux, `src/mips/tests`):
  suites for the CPU, COP0, DMA, GPU, timers, CD-ROM and the kernel. Build
  with `gcc-mipsel-linux-gnu`; `--nugget <src/mips>`. Each suite prints how
  many of its checks passed; it passes when all did.
- **ps1-tests** (https://github.com/JaCzekanski/ps1-tests): `--ps1-tests
  <source> <directory of the .exe files>`. Scored by the lines of `psx.log`
  that the run printed as well and, where there is a `vram.png`, by the
  pixels that differ. A program with neither is not scored.

```sh
odin build play -collection:ps=. -o:minimal -out:play-bin
python3 tools/ps1suite/run.py --play play-bin --work out \
    --nugget ../pcsx-redux/src/mips --ps1-tests ../ps1-tests ../ps1-exes
```

`out/results.tsv` has a line for each program, and `--baseline <file>` fails
when one that passed in an earlier file does not any more. `--plain` runs
everything in the plain interpreter (`PS_PLAIN=1`). Other programs run with
`--exe`, which prints what they say.
