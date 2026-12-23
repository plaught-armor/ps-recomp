#!/bin/sh
# web/speed/build.sh <out dir>
# Builds the speed page into <out dir>, ready for any static host: the page's
# files, web/native.js and web/wasi.js as the play page has them, and
# speed.wasm (tests/speed: the converter, the PS2 runtime and the guest
# programs). Its memory is not shared, so the page needs no cross-origin
# isolation. OPT=-o:minimal builds faster, for trying the page; its numbers
# do not count. wasm-opt, when on PATH, runs as in web/build.sh.
set -eu
out=${1:?usage: web/speed/build.sh <out dir>}
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$out"
odin build "$root/tests/speed" -target:wasi_wasm32 -collection:ps="$root" "${OPT:--o:speed}" \
	-source-code-locations:filename -target-features:simd128,bulk-memory \
	-extra-linker-flags:"--export-table --growable-table --export-memory --max-memory=1073741824 --export=speed_ee --export=speed_vu --export=speed_check" \
	-out:"$out/speed.wasm"
if command -v wasm-opt >/dev/null; then
	wasm-opt -O3 --enable-bulk-memory --enable-nontrapping-float-to-int --enable-sign-ext \
		--enable-mutable-globals --enable-simd "$out/speed.wasm" -o "$out/speed.wasm"
else
	echo "build.sh: no wasm-opt, speed.wasm left unoptimized" >&2
fi
for f in index.html speed.css speed.js code.js code-worker.js pace.js ways.js store-worker.js memory-worker.js device.js raster.js; do
	cp "$root/web/speed/$f" "$out/$f"
done
cp "$root/web/native.js" "$root/web/wasi.js" "$out/"
