#!/bin/sh
# Usage: web/build.sh <out dir> [<port web dir>]
#
# Builds the converter page (index.html) and the play page (play.html) into
# <out dir>: recomp.wasm and play.wasm (wasi_wasm32), the page files and
# commit.txt (the ps-recomp commit, shown on the pages). Serve the out dir
# from any static host; .wasm must be served as application/wasm. The play
# page needs cross-origin isolation: a host that cannot send the headers
# gets them through sw.js, which also caches the build for offline play.
# With binaryen's wasm-opt on PATH, each .wasm is also run through
# wasm-opt -O3 (about 14% smaller, same output); without it the step is
# skipped.
# -source-code-locations:filename keeps only the file name in panic and
# assert locations (`emit.odin(4:2) runtime assertion: ...`), so the build
# does not depend on the checkout path: two checkouts give the same bytes.
# play exports its function table, growable, for web/native.js to put a
# wasm32 native blob's functions in.
# play's memory is shared and imported (-target-features atomics and
# bulk-memory, --shared-memory --import-memory), so the software GS's band
# workers (PS_BANDS) run on Workers with instances of their own on the
# same memory (web/band.js); it exports the memory still, and the symbols a
# Worker's instance sets up its stack and TLS with. Its maximum is 4 GiB,
# wasm32's whole range: a shared memory is reserved up front only in
# address space, not in pages.
# Both are built with -target-features:simd128. play's #simd code (the
# software GS's sampling, blending and attribute math) runs as wasm SIMD
# instead of being split into scalar lanes: sp and gh with a native blob
# run 15% and 27% faster per frame, the frame hashes are unchanged, and
# play.wasm is 2% smaller. recomp has little #simd code (a few VU helpers
# in recomp/vu/vu.odin), so for it the flag mostly lets LLVM vectorize
# loops. Its converted blobs are byte-identical
# to a scalar build's, on 7 discs and every arch. It runs 0.4-2.4% fewer
# instructions per conversion (13 disc and arch pairs, none more), and
# recomp.wasm is 1.9% smaller. It needs Chrome 91+, Firefox 89+ or Safari
# 16.4+.
# Both are built with -define:COMMIT=<commit hash>, the commit play keys
# its stored blobs with (core.blob_cached), as a native build is
# (README.md); a tree with changes gets "dev", whose blobs are never taken
# as cached, and commit.txt says -dirty.
#
# With a port's web package (docs/porting.md, "On the web"), a directory
# holding its main package and port.json, play.wasm is that package's build
# instead and the page is the port's: index.html is the play page too, and
# there is no converter page. commit.txt then has the port's own version
# after ps-recomp's commit (`<commit>+<hash>`): its git commit, with a hash
# of its changes in a tree that has some, so that each build is a new one
# to sw.js.
#
# WEB_OPT is the optimization level (speed), and WEB_FLAGS more odin flags,
# for a quicker or a test build.
#
# WEB_TRY=<name> (lower-case letters, digits and dashes) makes a test
# version, to be served from a folder of its own beside the normal player,
# as in /ps-recomp/try/ (docs/browser.md, "A test version"). It keeps its
# discs, saves, settings and caches under that name, installs as an app of
# its own, and says on the page that it is a test version. Two test versions
# on one site need two names. index.html is the play page, with no converter
# page. WEB_FREE=<dir> then offers free games: <dir>/free.json is a list of
# {name, disc, system, serial, cover, files: [names]} (web/try.js), and the
# files are beside it. was: [hashes] there names its earlier versions, the
# first 16 digits of the SHA-256 of all their files in that order: a stored
# one is replaced when it is next played (web/phone.js renew). sw.js caches the covers, not the discs; a game is
# stored once played.
set -eu
out=${1:?usage: web/build.sh <out dir> [<port web dir>]}
port=${2:-}
try=${WEB_TRY:-}
case $try in *[!a-z0-9-]*) echo "build.sh: WEB_TRY=$try: lower-case letters, digits and dashes only" >&2; exit 1 ;; esac
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
commit=$(git -C "$root" rev-parse HEAD)
define=$commit
if ! git -C "$root" diff --quiet HEAD; then
	commit="$commit-dirty"
	define=dev
fi
port_json=null
programs="recomp play"
[ -z "$try" ] || programs=play
if [ -n "$port" ]; then
	port=$(cd "$port" && pwd)
	port_json=$(cat "$port/port.json")
	programs=play
	version=$(git -C "$port" rev-parse HEAD)
	changes=$(git -C "$port" diff HEAD | sha256sum | cut -c1-8)
	[ "$changes" = e3b0c442 ] || version=$version$changes
	commit="$commit+$version"
fi
for p in $programs; do
	src=$root/$p
	[ -n "$port" ] && src=$port
	# play exports its function table for native blobs (web/native.js);
	# odin refuses an empty -extra-linker-flags, so recomp passes none.
	set -- -target-features:simd128
	[ "$p" = play ] && set -- -target-features:simd128,atomics,bulk-memory \
		-extra-linker-flags:"--export-table --growable-table --shared-memory --import-memory --export-memory --max-memory=4294967296 --export=__wasm_init_tls --export=__tls_size --export=__tls_align --export=__stack_pointer"
	# shellcheck disable=SC2086 # WEB_FLAGS is a list
	odin build "$src" -target:wasi_wasm32 -collection:ps="$root" -o:"${WEB_OPT:-speed}" \
		-source-code-locations:filename -define:COMMIT="$define" ${WEB_FLAGS:-} "$@" -out:"$out/$p.wasm"
	if command -v wasm-opt >/dev/null; then
		wasm-opt -O3 --enable-bulk-memory --enable-nontrapping-float-to-int --enable-sign-ext \
			--enable-mutable-globals --enable-simd --enable-threads "$out/$p.wasm" -o "$out/$p.wasm"
	else
		echo "build.sh: no wasm-opt, $p.wasm left unoptimized" >&2
	fi
done
files="index.html page.css page.js worker.js readers.js wasi.js
	play.html play.js play-worker.js store-worker.js store.js state.js band.js band-worker.js learn.js native.js sdl.js net.js keys.js layout.js present.js audio.js
	own.js try.js disc-info.js launcher.js phone.js rate.js phone.css pad.js disc-worker.js manifest.webmanifest icon-180.png icon-192.png icon-512.png icon-maskable.png
	gs-gpu.js gs-gpu-page.js gs-gpu-worker.js gs-gpu-check.js gs-gpu-trust.js gs-gpu-bench.js gs-gpu-core.wgsl gs-gpu-pixel.wgsl gs-gpu-setup.wgsl gs-gpu-bin.wgsl gs-gpu-raster.wgsl
	gs-gpu-serial.wgsl gs-gpu-ordered.wgsl gs-gpu-mem.wgsl gs-gpu-probe.wgsl gs-gpu-show.wgsl"
for f in $files; do
	cp "$root/web/$f" "$out/$f"
done
# port.js gets PORT, the port's port.json or null, written at its top.
{
	printf 'const PORT = %s;\n' "$port_json"
	cat "$root/web/port.js"
} > "$out/port.js"
# The page's letters (docs/look.md). The Japanese ones are loaded only for a
# title that has some, so sw.js does not cache them ahead.
cp "$root"/core/fonts/Inter-Regular.ttf "$root"/core/fonts/Inter-Bold.ttf "$root"/core/fonts/MPLUS1p-Regular.ttf \
	"$root"/core/fonts/OFL-Inter.txt "$root"/core/fonts/OFL-MPLUS1p.txt "$out/"
files="$files port.js Inter-Regular.ttf Inter-Bold.ttf OFL-Inter.txt OFL-MPLUS1p.txt"
# own.js gets TRY, the test version's name and free games or null, and sw.js
# OWN, the name.
try_json=null
if [ -n "$try" ]; then
	free='[]'
	if [ -n "${WEB_FREE:-}" ]; then
		mkdir -p "$out/free"
		free=$(python3 - "$WEB_FREE" "$out/free" <<'P'
import json, os, shutil, sys
src, out = sys.argv[1:]
games = json.load(open(os.path.join(src, "free.json")))
for g in games:
    shutil.copy(os.path.join(src, g["cover"]), out)
    g["files"] = [{"name": n, "size": os.path.getsize(shutil.copy(os.path.join(src, n), out))} for n in g["files"]]
print(json.dumps(games))
P
)
		files="$files $(cd "$out" && ls free/*.jpg)"
	fi
	try_json="{ name: \"$try\", free: $free }"
	name="ps-recomp test"
	[ -z "$port" ] || name="$(sed -n 's/^[[:space:]{]*"name": *"\([^"]*\)".*/\1/p' "$port/port.json" | head -n 1) test"
	# The id is what a browser tells installed apps apart by, and it is
	# resolved against the site alone, not the folder.
	sed -e "s/^\(\t\"id\": \).*/\1\"ps-recomp-$try\",/" -e "s/^\(\t\"\(short_\)\{0,1\}name\": \).*/\1\"$name\",/" \
		"$root/web/manifest.webmanifest" > "$out/manifest.webmanifest"
	sed -e "s/\(app[a-z-]*-title\" content=\"\)[^\"]*/\1$name/" -e "s|<title>.*</title>|<title>$name</title>|" "$root/web/play.html" > "$out/play.html"
	cp "$out/play.html" "$out/index.html"
fi
{
	printf 'const TRY = %s;\n' "$try_json"
	cat "$root/web/own.js"
} > "$out/own.js"
if [ -n "$port$try" ]; then
	cp "$out/play.html" "$out/index.html"
	rm "$out/page.js" "$out/worker.js" # the converter page's
	files=$(printf '%s\n' $files | grep -vx -e page.js -e worker.js)
fi
# The launcher's own drawing for the phone's page (docs/launcher-module.md).
OPT=${WEB_OPT:-speed} sh "$root/launcher/wasm/build.sh" "$out/launcher.wasm"
files="$files launcher.wasm"
wasms=
for p in $programs; do wasms="$wasms $p.wasm"; done
printf '%s\n' "$commit" > "$out/commit.txt"
# sw.js caches the build's files for offline play, under the commit: it
# gets COMMIT and SHELL (every file above, the two .wasm and commit.txt)
# written at its top, so each build's sw.js differs and is installed anew.
{
	printf 'const COMMIT = "%s";\nconst OWN = "%s";\nconst SHELL = [' "$commit" "$try"
	for f in $files $wasms commit.txt; do printf '"%s", ' "$f"; done
	printf '];\n'
	cat "$root/web/sw.js"
} > "$out/sw.js"
