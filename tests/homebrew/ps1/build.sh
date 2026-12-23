#!/bin/bash
# Builds the PS1 homebrew game (README.md): build.sh <out dir>
# Needs a MIPS compiler (Debian's gcc-mipsel-linux-gnu, or CROSS=<prefix>)
# and python3 with numpy. Writes windward-ps1.cue and .bin.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$(mkdir -p "$1" && cd "$1" && pwd)
cross=${CROSS:-mipsel-linux-gnu-}
tmp=$out/obj-ps1
mkdir -p "$tmp"
[ "$tmp/ASSETS.BIN" -nt "$here/assets.py" ] || python3 -B "$here/assets.py" "$tmp"
flags=(-O2 -G0 -EL -march=r3000 -mtune=r3000 -mabi=32 -msoft-float -mno-abicalls -fno-pic -mno-shared -ffreestanding -fno-builtin -fno-stack-protector -fno-strict-aliasing -Wall -Wextra -Wno-parentheses -Wno-misleading-indentation -Wno-sign-compare -I"$tmp" -I"$here")
"${cross}gcc" "${flags[@]}" -Wa,-I"$tmp" -c "$here/start.S" -o "$tmp/start.o"
"${cross}gcc" "${flags[@]}" ${DEFINES:-} -c "$here/main.c" -o "$tmp/main.o"
"${cross}ld" -EL -T "$here/link.ld" -nostdlib -o "$tmp/game.elf" "$tmp/start.o" "$tmp/main.o"
"${cross}objcopy" -O binary "$tmp/game.elf" "$tmp/MAIN.EXE"
python3 -B - "$here/../../../tools/ps1suite" "$tmp" "$out/windward-ps1" <<'P'
import struct
import sys

sys.path.insert(0, sys.argv[1])
import disc

tmp, path = sys.argv[2:]
exe = bytearray(open(tmp + "/MAIN.EXE", "rb").read())
exe += bytes(-len(exe) % 2048)
xa = open(tmp + "/MUSIC.XA", "rb").read()
files = {"MAIN.EXE": exe, "MUSIC.XA": disc.Raw([xa[i:i + 2336] for i in range(0, len(xa), 2336)])}
at = 22 + 1 + 1 + len(exe) // 2048  # the root, SYSTEM.CNF, the program
mark = exe.find(b"MUSI\0\0\0\0")
exe[mark + 4:mark + 8] = struct.pack("<I", at)
print(disc.game(path, bytes(exe), {"MUSIC.XA": files["MUSIC.XA"]}, name="WINDWARD"))
P
