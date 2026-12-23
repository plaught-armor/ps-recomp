#!/bin/sh
# Make the fonts here from their releases: sh core/fonts/make.sh <dir>, with
# fontTools (pip install fonttools) for pyftsubset. <dir> holds
#   Inter-Regular.ttf, Inter-Bold.ttf   extras/ttf in Inter-4.0.zip of
#     https://github.com/rsms/inter/releases/tag/v4.0
#   MPLUS1p-Regular.ttf                 ofl/mplus1p in
#     https://github.com/google/fonts
# Each keeps the characters listed, no hinting and no layout tables: the
# launcher draws outlines (core/letters.odin) and reads nothing else.
set -e
cd "$(dirname "$0")"
OPTS="--drop-tables+=GSUB,GPOS,GDEF,BASE,kern,DSIG,STAT,MVAR,meta,vhea,vmtx,VORG --no-hinting --layout-features= --name-IDs=0,1,2,3,4,5,6,13,14 --notdef-outline"
LATIN=U+0020-007E,U+00A0-024F,U+0259,U+02C6,U+02DA,U+02DC,U+0370-03FF,U+0400-045F,U+0490-0491,U+1E00-1EFF,U+2010-2015,U+2018-201E,U+2020-2022,U+2026,U+2030,U+2039,U+203A,U+2044,U+20AC,U+2116,U+2122,U+2190-2193,U+2212,U+2260,U+2605,U+2606,U+266A,U+FFFD
pyftsubset "$1/Inter-Regular.ttf" --unicodes=$LATIN $OPTS --output-file=Inter-Regular.ttf
pyftsubset "$1/Inter-Bold.ttf" --unicodes=$LATIN $OPTS --output-file=Inter-Bold.ttf
# JIS X 0208 (what a Japanese title is written in), all kana and the
# full-width and half-width forms.
python3 - > "$1/jis.txt" <<'P'
u = {ord(c) for hi in [*range(0x81, 0xA0), *range(0xE0, 0xEB)] for lo in range(0x40, 0xFD) for c in bytes([hi, lo]).decode("shift_jis", "ignore")[:1]}
u |= set(range(0x3040, 0x3100)) | set(range(0xFF00, 0xFFE7))
print("\n".join("U+%04X" % c for c in sorted(u) if c >= 0x2000))
P
pyftsubset "$1/MPLUS1p-Regular.ttf" --unicodes-file="$1/jis.txt" $OPTS --output-file=MPLUS1p-Regular.ttf
