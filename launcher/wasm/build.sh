#!/bin/sh
# Build launcher.wasm: sh launcher/wasm/build.sh <out.wasm>
set -e
root=$(cd "$(dirname "$0")/../.." && pwd)
odin build "$root/launcher/wasm" -target:freestanding_wasm32 -collection:ps="$root" \
	-no-entry-point -source-code-locations:filename -o:"${OPT:-speed}" -out:"$1" \
	-extra-linker-flags:"--strip-all"
