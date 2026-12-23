#!/bin/sh
# Compiles game.c for the R5900 (clang, lld, llvm-nm and llvm-objcopy) into
# game.words, the words at 0x00100000, and game.txt, each function's address
# and size and its name. Both are checked in, so only a change to game.c
# needs clang. MIPS II with single floats only: the R5900 runs that subset
# but for the words game.c writes itself.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/ld" <<'L'
SECTIONS {
	. = 0x00100000;
	.text : { *(.text.entry) *(.text*) *(.rodata*) *(.data*) *(.lit*) }
	. = 0x00200000;
	.bss (NOLOAD) : { *(.bss*) *(.sbss*) *(COMMON) }
	/DISCARD/ : { *(.reginfo) *(.MIPS*) *(.pdr) *(.comment) *(.note*) *(.gnu*) }
}
L
clang -target mipsel-none-elf -march=mips2 -msingle-float -mno-abicalls -fno-pic -G0 -O2 -ffreestanding \
	-fno-builtin -ffast-math -fno-jump-tables -fno-vectorize -fno-unroll-loops -Wall -Wextra -S game.c -o "$tmp/in.s"
# The R5900's floats have no NaN, and its compares only the ordered forms.
sed 's/c\.ult\.s/c.olt.s/; s/c\.ule\.s/c.ole.s/' "$tmp/in.s" > "$tmp/s.s"
clang -target mipsel-none-elf -march=mips2 -msingle-float -mno-abicalls -fno-pic -G0 -c "$tmp/s.s" -o "$tmp/o"
ld.lld -T "$tmp/ld" -e logic "$tmp/o" -o "$tmp/elf"
llvm-objcopy -O binary -j .text "$tmp/elf" game.words
llvm-nm -S --defined-only "$tmp/elf" | awk '$2 != "00000000" && ($3 == "T" || $3 == "t") {print $1, $2, $4}' > game.txt
[ -z "${KEEP:-}" ] || cp "$tmp/elf" "$KEEP"
