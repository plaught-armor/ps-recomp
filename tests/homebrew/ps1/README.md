# Windward Light, for the PS1

A small free game in the world of the PS2 test disc `windward`: a caped
traveller carries ten shards along a cliff coast to a dark lighthouse. All of
it is made by the code here, under the license of the homebrew test discs
(BSD Zero Clause).

The D-pad or the left stick runs, Cross jumps and, held, glides, L1 and R1 or
the right stick look around, Start begins. The lighthouse takes the ten
shards; the best time is kept until power off. Select shows the primitives of
a frame and the frame rate.

What a run exercises: textured and shaded triangles and quads through the GTE
(perspective, normal clipping, depth cueing, ordering tables by DMA6 and
DMA2), 4-bit textures with palettes, semi-transparency, SPU voices
with looped samples, two songs of XA audio on one file's
interleaved channels, played by the drive alone, and a DualShock read through
SIO0 with its sticks and motors.

## Build

    ./build.sh <out dir>

needs a MIPS compiler (`gcc-mipsel-linux-gnu`, or `CROSS=<prefix>`) and
python3 with numpy. It writes `windward-ps1.cue` and `.bin`.
`DEFINES=-DWALK` builds one that plays itself once started, `DEFINES=-DPROF`
one that times its parts in scanlines.

## Run

    PS_GPU=sw PS_HEADLESS=1 PS_FRAMES=900 PS_DUMP=shots PS_DUMP_EVERY=150 \
        PS_PRESS="Start@330,Up@360+3000" play windward-ps1.cue
