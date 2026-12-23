# Homebrew test discs

Free PlayStation 2 discs that load a player the way real games do, for
testing where no commercial game may be used. Everything on them is made by
the scripts and code here (LICENSE).

| disc | serial | what it does |
| --- | --- | --- |
| windward | HOME-00001 | A small complete game: a caped traveller carries ten shards along a cliff coast to a dark lighthouse |
| fill | HOME-00002 | 16 full screens of alpha over the coast |
| rtt | HOME-00003 | A shadow map, heat haze and bloom, all drawn to and read back from GS memory |
| tris | HOME-00004 | About 32,000 small textured, lit triangles a frame |
| field | HOME-00005 | 512x224 field rendering, interlaced |
| pal | HOME-50006 | PAL, 512x512 at 50 Hz |
| ct16 | HOME-00007 | 640x448 in 16 bits, dithered, with a 16-bit depth buffer |
| autoplay | HOME-00099 | windward playing itself from power on (built only when named) |

windward: left stick or pad runs, Cross jumps, right stick looks, Start
begins and pauses. A save on memory card 1 keeps the shards and the best
time. The title plays a demo when left alone for 20 seconds.

The programs share `engine/`: a VIF1 chain a frame, VU1 programs that
transform, light, fog and clip and kick double-buffered GIF packets on
PATH1, palette textures with mipmaps, a memory card save, and `iop/wind.c`,
an IOP driver that plays notes and samples on the SPU2 through LIBSD.

## Build

    PS2DEV=... PS2SDK=... ./build.sh <out dir> [disc ...]

needs the ps2dev toolchain (https://github.com/ps2dev/ps2dev), python3 with
numpy and Pillow, and genisoimage. `assets/*.py` generate every texture,
mesh, sample and tune.

## Run

    PS_SW=1 PS_HEADLESS=1 PS_FRAMES=900 PS_SHOT=300,900 \
        PS_PRESS="Start@200,LUp@240+840" play windward.iso
    python3 tests/wasi/serve.py <web build> out.json windward.iso \
        --play play.wasm --seconds 90 --no-input --convert --env PS_SW=1
