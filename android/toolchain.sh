#!/bin/bash
# A stand-in for the Android NDK and SDK, arm64 only, for a machine that
# cannot reach Google's download host (dl.google.com). It makes, from public
# sources, the few parts android/build.sh uses, laid out as the NDK and the
# SDK lay them out. With the real ones at hand, use those.
#
#   C headers, crt files, libc/libm/libdl    bionic, the AOSP release tag
#   libandroid's symbols                     frameworks/base, the same tag
#   log, native window and sensor headers    Ubuntu's android-platform packages
#   compiler-rt's builtins                   LLVM 18, as the host's clang
#   d8                                       r8.jar, Google's release bucket
#   aapt2, zipalign, apksigner               Ubuntu
#   android.jar                              Robolectric's android-all (Maven)
#
# Both AOSP tags are checked against the Android Open Source Project's own
# signing key. The shared libraries made here are stubs: names and versions
# from the .map.txt files, no code. The phone's own libraries run.
#
#   android/toolchain.sh <dir>    makes <dir>/ndk and <dir>/sdk
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
D=$(mkdir -p "$1" && cd "$1" && pwd)
API=29
TAG=android-15.0.0_r9
KEY=4340D13570EF945E83810964E8AD3F819AB10E78
# Android 13's, whose resource table Ubuntu's aapt2 can read (15's is packed
# another way). The app uses no newer class or attribute.
JAR=13-robolectric-9030017
JAR_SHA1=6f1de3639fb19379abaa68b9f29d10cd6653047f
R8=8.7.18
R8_SHA256=badba8e0fd96dc9f41f53a0686f20fc08f1172a9816461fec13b6635b7c883fa
LLVM=/usr/lib/llvm-18
DL=$D/dl
mkdir -p "$DL"
export GNUPGHOME=$D/gpg
mkdir -p -m 700 "$GNUPGHOME"

clone() { # dir url tag args...
	[ -d "$DL/$1" ] || git -c advice.detachedHead=false clone -q --depth 1 -b "$3" "${@:4}" "$2" "$DL/$1"
}
gpg --batch -q --list-keys $KEY >/dev/null 2>&1 || {
	curl -sSf "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$KEY" | gpg --batch -q --import
}
clone bionic https://github.com/aosp-mirror/platform_bionic $TAG
clone base https://github.com/aosp-mirror/platform_frameworks_base $TAG --filter=blob:none --no-checkout
for r in bionic base; do
	# --raw's VALIDSIG names the key's whole fingerprint.
	git -C "$DL/$r" verify-tag --raw $TAG 2>&1 | grep -q "VALIDSIG $KEY" || {
		echo "toolchain.sh: $r's tag $TAG is not signed by AOSP's key" >&2
		exit 1
	}
	[ "$(git -C "$DL/$r" rev-parse HEAD)" = "$(git -C "$DL/$r" rev-parse "$TAG^{commit}")" ]
done
clone llvm https://github.com/llvm/llvm-project llvmorg-18.1.3 --filter=blob:none --sparse
git -C "$DL/llvm" sparse-checkout set compiler-rt/lib/builtins
mkdir -p "$DL/debs" "$DL/hdr"
if [ ! -e "$DL/hdr/usr/include/KHR" ]; then
	(cd "$DL/debs" && apt-get download -qq android-platform-frameworks-native-headers android-liblog-dev \
		android-libnativehelper-dev libgles-dev libegl-dev libgl-dev 2>/dev/null)
	for f in "$DL"/debs/*.deb; do dpkg-deb -x "$f" "$DL/hdr"; done
fi
[ -e "$DL/r8.jar" ] || curl -sSf -o "$DL/r8.jar" "https://storage.googleapis.com/r8-releases/raw/$R8/r8.jar"
echo "$R8_SHA256  $DL/r8.jar" | sha256sum -c --quiet
[ -e "$DL/android-all-$JAR.jar" ] || curl -sSf -o "$DL/android-all-$JAR.jar" \
	"https://repo1.maven.org/maven2/org/robolectric/android-all/$JAR/android-all-$JAR.jar"
echo "$JAR_SHA1  $DL/android-all-$JAR.jar" | sha1sum -c --quiet

# The NDK's shape.
T=$D/ndk/toolchains/llvm/prebuilt/linux-x86_64
S=$T/sysroot/usr
L=$S/lib/aarch64-linux-android/$API
RES=$T/lib/clang/18
rm -rf "$D/ndk"
mkdir -p "$T/bin" "$S/include" "$L" "$RES/lib/linux" "$D/obj"
ln -s $LLVM/lib/clang/18/include "$RES/include"
for c in clang clang++; do
	printf '#!/bin/sh\nexec %s/bin/%s --sysroot="%s/sysroot" -resource-dir="%s" -fuse-ld=lld -rtlib=compiler-rt -unwindlib=none -Qunused-arguments "$@"\n' \
		$LLVM $c "$T" "$RES" >"$T/bin/$c"
	chmod +x "$T/bin/$c"
done
for t in llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip; do ln -s $LLVM/bin/$t "$T/bin/$t"; done
B=$DL/bionic/libc
cp -r "$B/include/." "$S/include/"
cp -r "$B/kernel/uapi/." "$S/include/"
cp -r --update=none "$B/kernel/android/uapi/." "$S/include/"
mkdir -p "$S/include/aarch64-linux-android"
cp -r "$B/kernel/uapi/asm-arm64/asm" "$S/include/aarch64-linux-android/"
H=$DL/hdr/usr/include
cp -r "$H/EGL" "$H/GLES" "$H/GLES2" "$H/GLES3" "$H/KHR" "$S/include/"
cp -r --update=none "$H/android/android/." "$S/include/android/"
cp "$H/android/log.h" "$S/include/android/log.h"
# Ubuntu's sensor.h is from before the macro took a message.
sed -i 's/#define __DEPRECATED_IN(api_level, msg)/#define __DEPRECATED_IN(api_level, ...)/; s/deprecated=api_level, message=msg/deprecated=api_level/' \
	"$S/include/android/versioning.h"
cp "$H/android/jni.h" "$S/include/jni.h"
cp -r "$HERE/toolchain/include/." "$S/include/"

CC="$T/bin/clang --target=aarch64-linux-android$API"
CRT="$CC -O2 -fPIC -I$B -I$B/include -DPLATFORM_SDK_VERSION=$API"
A=$B/arch-common/bionic
for f in crtbegin_so.c crtbegin.c crtbrand.S crtend.S crtend_so.S; do
	$CRT -c "$A/$f" -o "$D/obj/${f%.*}.o"
done
ld.lld -r "$D/obj/crtbegin_so.o" "$D/obj/crtbrand.o" -o "$L/crtbegin_so.o"
ld.lld -r "$D/obj/crtbegin.o" "$D/obj/crtbrand.o" -o "$L/crtbegin_dynamic.o"
cp "$D/obj/crtend_so.o" "$L/crtend_so.o"
cp "$D/obj/crtend.o" "$L/crtend_android.o"

# Stub libraries.
git -C "$DL/base" show HEAD:native/android/libandroid.map.txt >"$D/obj/libandroid.map.txt"
stub() { # name map
	python3 -I "$HERE/toolchain/stubs.py" "$2" $API "$D/obj/$1"
	$CC -nostdlib -shared -Wl,-soname,"lib$1.so" -Wl,--version-script="$D/obj/$1.ver" "$D/obj/$1.S" -o "$L/lib$1.so"
}
stub c "$B/libc.map.txt"
stub m "$DL/bionic/libm/libm.map.txt"
stub dl "$DL/bionic/libdl/libdl.map.txt"
stub android "$D/obj/libandroid.map.txt"
# Without a .map.txt: the names alone, unversioned, which bind to whatever
# version the phone's library gives them.
plain() { # name symbols...
	for s in "${@:2}"; do
		printf '.text\n.globl %s\n.type %s,%%function\n%s: ret\n' "$s" "$s" "$s"
	done >"$D/obj/$1.S"
	$CC -nostdlib -shared -Wl,-soname,"lib$1.so" "$D/obj/$1.S" -o "$L/lib$1.so"
}
gl() { # the functions a Khronos core header declares
	grep -E 'GL_API' "$1" | grep -oE '\bgl[A-Z][A-Za-z0-9]*' | sort -u
}
plain log __android_log_assert __android_log_print __android_log_vprint __android_log_write
plain GLESv2 $(gl "$H/GLES2/gl2.h")

# compiler-rt's builtins: the generic C files and arm64's atomics. Not its
# 80-bit floats, x86's, nor atomic_flag_* and atomic_*_fence, which clash with bionic's stdatomic.h.
R=$DL/llvm/compiler-rt/lib/builtins
rm -rf "$D/obj/rt" && mkdir -p "$D/obj/rt"
for f in $(sed -n '/set(GENERIC_SOURCES/,/^)/p; /set(GENERIC_TF_SOURCES/,/^)/p' "$R/CMakeLists.txt" | grep -oE '[a-z0-9_]+\.c' | grep -vE '^(atomic_|eprintf|emutls|x86)|xf|xc3|ti_lib') clear_cache.c; do
	$CC -O2 -fPIC -fvisibility=hidden -std=c11 -w -c "$R/$f" -o "$D/obj/rt/${f%.c}.o"
done
$CC -O2 -fPIC -fvisibility=hidden -w -c "$R/cpu_model/aarch64.c" -I"$R" -o "$D/obj/rt/cpu_model.o"
for op in cas swp ldadd ldclr ldeor ldset; do
	for size in 1 2 4 8 16; do
		if [ $size = 16 ] && [ $op != cas ]; then continue; fi
		for m in 1 2 3 4 5; do
			$CC -c -DL_$op -DSIZE=$size -DMODEL=$m -DVISIBILITY_HIDDEN -DHAS_ASM_LSE -I"$R" "$R/aarch64/lse.S" -o "$D/obj/rt/$op-$size-$m.o"
		done
	done
done
$LLVM/bin/llvm-ar rcs "$RES/lib/linux/libclang_rt.builtins-aarch64-android.a" "$D"/obj/rt/*.o

# The SDK's shape.
BT=$D/sdk/build-tools/35.0.1
mkdir -p "$BT" "$D/sdk/platforms/android-35"
ln -sf "$DL/android-all-$JAR.jar" "$D/sdk/platforms/android-35/android.jar"
printf '#!/bin/sh\nexec java -cp "%s" com.android.tools.r8.D8 "$@"\n' "$DL/r8.jar" >"$BT/d8"
chmod +x "$BT/d8"
# Ubuntu's zipalign has no -P: with -p it aligns to 4 KiB. The APK's libraries
# are compressed and extracted at install (extractNativeLibs), so where they
# lie in the file does not matter; their segments are the linker's (PAGE).
printf '#!/bin/sh\nif [ "$1 $2" = "-f -P" ]; then shift 3; set -- -f -p "$@"; fi\nexec zipalign "$@"\n' >"$BT/zipalign"
chmod +x "$BT/zipalign"
for t in aapt2 apksigner; do ln -sf "$(command -v $t)" "$BT/$t"; done
echo "toolchain.sh: ANDROID_NDK=$D/ndk ANDROID_SDK=$D/sdk"
