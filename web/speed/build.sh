#!/bin/sh
# web/speed/build.sh <out dir>
# Puts the speed page together in <out dir>, ready for any static host with
# no headers of its own: the page, the WebGPU GS as the play page has it,
# its shaders in one module, the packed streams, and the reference GS that
# looks into a wrong picture. Needs no toolchain.
set -eu
out=${1:?usage: web/speed/build.sh <out dir>}
root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$out"
for f in index.html speed.css speed.js rig.js streams.js poster.jpg; do
	cp "$root/web/speed/$f" "$out/$f"
done
cp "$root/web/gs-gpu.js" "$out/"
cp "$root/tests/gs_stream/gs.mjs" "$out/gs-ref.js"
for f in "$root"/web/speed/streams/*.gsp; do
	cp "$f" "$out/$(basename "$f" .gsp).bin"
done
{
	echo "// The .wgsl files of web/gs-gpu*.wgsl, as web/speed/build.sh joined them."
	echo "export const SHADERS = {"
	for f in "$root"/web/gs-gpu-*.wgsl; do
		n=$(basename "$f" .wgsl)
		printf '%s: `' "${n#gs-gpu-}"
		sed 's/[`\\$]/\\&/g' "$f"
		echo '`,'
	done
	echo "};"
} > "$out/shaders.js"
