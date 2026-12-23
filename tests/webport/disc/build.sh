#!/bin/sh
# Builds the test's disc images into <out dir>: port.iso, the program with
# the serial TEST-00001, and other.iso, the same one as TEST-00002, which
# the port refuses. Needs clang, ld.lld, llvm-objcopy and genisoimage.
set -eu
out=${1:?usage: disc/build.sh <out dir>}
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
cd "$tmp"
cc="clang --target=mipsel-unknown-elf -mcpu=mips1 -msoft-float -mno-abicalls -fno-pic -G0 -ffreestanding -nostdlib -O2"
for o in a:2 b:3; do
	$cc -DID="${o#*:}" -c "$here/ovl.S" -o "ovl_${o%:*}.o"
	ld.lld -T "$here/ovl.ld" "ovl_${o%:*}.o" -o "ovl_${o%:*}.elf" -e 0
	llvm-objcopy -O binary -j .text "ovl_${o%:*}.elf" "ovl_${o%:*}.bin"
done
$cc -I"$tmp" -c "$here/game.S" -o game.o
$cc -c "$here/game.c" -o main.o
ld.lld -T "$here/game.ld" main.o game.o -o game.elf
llvm-objcopy -O binary game.elf game.bin
python3 - <<'PY'
import struct
b = open("game.bin", "rb").read()
b += bytes(-len(b) % 2048)
h = bytearray(2048)
h[0:8] = b"PS-X EXE"
struct.pack_into("<IIII", h, 0x10, 0x80010000, 0, 0x80010000, len(b))
struct.pack_into("<I", h, 0x30, 0x801FFF00)
open("game.exe", "wb").write(h + b)
PY
for d in port:TEST_000.01 other:TEST_000.02; do
	exe=${d#*:}
	mkdir -p "${d%:*}"
	cp game.exe "${d%:*}/$exe"
	printf 'BOOT = cdrom:\\%s;1\r\nTCB = 4\r\nEVENT = 10\r\nSTACK = 801FFF00\r\n' "$exe" > "${d%:*}/SYSTEM.CNF"
	genisoimage -quiet -sysid PLAYSTATION -o "$out/${d%:*}.iso" "${d%:*}"
done
cp game.elf "$out/"
