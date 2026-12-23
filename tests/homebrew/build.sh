#!/bin/bash
# Builds the homebrew test discs (README.md): build.sh <out dir> [disc ...]
# Needs PS2DEV and PS2SDK (the ps2dev toolchain), python3 with numpy and
# Pillow, and genisoimage. A disc is SYSTEM.CNF, the program, the archive of
# generated assets and the sound driver.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$(mkdir -p "$1" && cd "$1" && pwd)
shift
: "${PS2DEV:?}" "${PS2SDK:?}"
export PATH="$PS2DEV/ee/bin:$PS2DEV/iop/bin:$PS2DEV/dvp/bin:$PS2SDK/bin:$PATH" SOURCE_DATE_EPOCH=0
ee=mips64r5900el-ps2-elf- iop=mipsel-none-elf-
tmp=$out/obj
mkdir -p "$tmp"

cflags=(-D_EE -G0 -O2 -ffast-math -fno-math-errno -Wall -Wextra -Wno-unused-parameter -I"$PS2SDK/ee/include" -I"$PS2SDK/common/include")
libs=(-L"$PS2SDK/ee/lib" -Wl,-zmax-page-size=128 -lpadx -lmc -lcdvd -lkernel)
[ -e "$PS2SDK/ee/lib/libpadx.a" ] || libs=("${libs[@]/-lpadx/-lpad}")

assets() { # <script> <pak>
	[ "$tmp/$2" -nt "$here/assets/$1" ] && [ "$tmp/$2" -nt "$here/assets/cape.py" ] && [ "$tmp/$2" -nt "$here/assets/kit.py" ] || python3 -B "$here/assets/$1" "$tmp/$2"
}

driver() {
	local f=(-D_IOP -G0 -O2 -Wall -msoft-float -mno-explicit-relocs -fno-toplevel-reorder -fno-builtin -I"$PS2SDK/iop/include" -I"$PS2SDK/common/include" -I"$here/iop")
	# No tail call into sceSifRpcLoop: players up to 25954f9 lose the server once it is learned.
	${iop}gcc "${f[@]}" -fno-optimize-sibling-calls -c "$here/iop/wind.c" -o "$tmp/wind.o"
	${iop}gcc "${f[@]}" -Wno-implicit -c "$here/iop/imports.c" -o "$tmp/imports.o"
	${iop}gcc "${f[@]}" -nostdlib -nostartfiles -T"$PS2SDK/iop/startup/linkfile" -Wl,-dc -Wl,-r -Wl,-d -o "$tmp/wind.elf" "$tmp/wind.o" "$tmp/imports.o" -lgcc
	${iop}strip --strip-unneeded --remove-section=.pdr --remove-section=.comment --remove-section=.mdebug.abi32 --remove-section=.gnu.attributes "$tmp/wind.elf"
	iopfixup --rb --irx1 --allow-zero-text -o "$tmp/WIND.IRX" "$tmp/wind.elf"
}

disc() { # <name> <serial, AAAA_NNN.NN> <pak> <vmode> <source or -D flag ...>
	local name=$1 elf=$2 pak=$3 vmode=$4 o=() s root=$tmp/$1.disc
	shift 4
	dvp-as "$here/engine/vu1.vsm" -o "$tmp/vu1.o"
	local flags=() src=("$here"/engine/*.c)
	for s in "$@"; do case $s in -*) flags+=("$s") ;; /*) src+=("$s") ;; *) src+=("$here/$s") ;; esac done
	for s in "${src[@]}"; do
		${ee}gcc "${cflags[@]}" "${flags[@]}" -c "$s" -o "$tmp/$name.$(basename "$s").o"
		o+=("$tmp/$name.$(basename "$s").o")
	done
	${ee}gcc -T"$PS2SDK/ee/startup/linkfile" -O2 -o "$tmp/$name.elf" "${o[@]}" "$tmp/vu1.o" "${libs[@]}"
	mkdir -p "$root"
	${ee}strip -o "$root/$elf" "$tmp/$name.elf"
	printf 'BOOT2 = cdrom0:\\%s;1\r\nVER = 1.00\r\nVMODE = %s\r\n' "$elf" "$vmode" >"$root/SYSTEM.CNF"
	cp "$tmp/$pak" "$root/CAPE.PAK"
	cp "$tmp/WIND.IRX" "$here/LICENSE" "$root/"
	touch -d @0 "$root"/*
	(cd "$root" && genisoimage -quiet -l -iso-level 2 -allow-lowercase -V "${name^^}" -o "$out/$name.iso" SYSTEM.CNF "$elf" CAPE.PAK WIND.IRX LICENSE)
	echo "$out/$name.iso"
}

want() { [ ${#pick[@]} -eq 0 ] || [[ " ${pick[*]} " == *" $1 "* ]]; }
pick=("$@")
driver
assets cape.py cape.pak
assets stress.py stress.pak
want windward && disc windward HOME_000.01 cape.pak NTSC game/main.c
[[ " ${pick[*]} " == *" autoplay "* ]] && disc autoplay HOME_000.99 cape.pak NTSC -DAUTOPLAY game/main.c # plays itself, for tests; only when named
want fill && disc fill HOME_000.02 stress.pak NTSC stress/tour.c stress/fill.c
want rtt && disc rtt HOME_000.03 stress.pak NTSC stress/tour.c stress/rtt.c
want tris && disc tris HOME_000.04 stress.pak NTSC stress/tour.c stress/tris.c
want field && disc field HOME_000.05 stress.pak NTSC -DFIELD stress/tour.c stress/modes.c
want pal && disc pal HOME_500.06 stress.pak PAL -DPAL stress/tour.c stress/modes.c
want ct16 && disc ct16 HOME_000.07 stress.pak NTSC stress/tour.c stress/modes.c
true
