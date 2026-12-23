#!/bin/bash
# Build the Android app, arm64-v8a, into build/android/ps-recomp.apk, without
# Gradle: SDL's Java activity and ours (android/src) compiled against the
# platform's android.jar, the native libraries packed beside them.
#
#   lib/<abi>/libSDL2.so   SDL 2 built from its source with ndk-build
#   lib/<abi>/libmain.so   play, a shared library; SDL calls SDL_main
#   lib/<abi>/libplay.so   android/child.c, the executable children run
#
# ABI=x86_64 builds an x86_64 APK instead, for an x86_64 emulator only: there
# an arm64 APK runs through a native bridge (libndk_translation), which
# lacks syscalls play uses and keeps a libc environment of its own.
#
# Every library is linked with 16 KiB page alignment, as Android 15 devices
# with 16K pages need. A dev build (the default) is debuggable, which turns on
# the intent extras PlayActivity reads; RELEASE=1 builds one that is not.
#
# Needs (paths through the variables below):
#   ANDROID_NDK   an NDK (r27 or later)
#   ANDROID_SDK   platforms/android-35 and build-tools/35.0.1
#   SDL2_SRC      the SDL 2.32 source
#   ODIN          an Odin with -subtarget:android (dev-2026-12 or later)
#   a JDK (javac, keytool) on PATH
# Where Google's download host cannot be reached, android/toolchain.sh makes
# a stand-in for the first two.
#   KEYSTORE      the key the APK is signed with, made when missing (password
#                 "android"; default OUT/debug.keystore). An update installs
#                 over a version signed with the same key only: keep it.
#   OPT           Odin's optimisation (default speed); minimal for a quick check
#   DISCS         a directory of free games' .iso/.bin/.cue files to put in
#                 the app (play/bundled_android.odin); none by default.
#                 Only discs whose authors let anyone pass them on.
#   CHECK_DISCS   a directory with tests/homebrew's discs, the scenes of
#                 "Check this phone"; without it the check has none
#   APP_ID        installs under another id, beside the app rather than over
#                 it, for a test build; APP_LABEL names it on the phone
# The version is 0.1.<commits>-<commit>, its code the number of commits.
# Stage selection: STAGES="native" stops after the native libraries.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=${TOOLCHAINS:-/mnt/based_backup/toolchains}
ANDROID_NDK=${ANDROID_NDK:-$T/android-ndk-r30}
ANDROID_SDK=${ANDROID_SDK:-$T/android-sdk}
SDL2_SRC=${SDL2_SRC:-$T/SDL2-2.32.10}
ODIN=${ODIN:-$T/odin-dev-2026-12/odin}
OUT=${OUT:-$ROOT/build/android}
STAGES=${STAGES:-all}
API=29
PLATFORM=35
BUILD_TOOLS=35.0.1
PAGE=-Wl,-z,max-page-size=16384
ABI=${ABI:-arm64-v8a}
case $ABI in
arm64-v8a) OTARGET=linux_arm64 CTARGET=aarch64-linux-android ;;
x86_64) OTARGET=linux_amd64 CTARGET=x86_64-linux-android ;;
*)
	echo "android/build.sh: ABI is arm64-v8a or x86_64, not $ABI" >&2
	exit 1
	;;
esac

# One ABI to an APK: another's libraries from an earlier build go.
rm -rf "${OUT:?}/apk/lib"
LIB=$OUT/apk/lib/$ABI
mkdir -p "$LIB" "$OUT/sdl" "$OUT/tmp"
# Odin's object files, hundreds of MB, go beside the output, not to /tmp.
export TMPDIR=$OUT/tmp

# SDL without ndk-build: android/toolchain.sh's stand-in for the NDK has none.
# The files are those of SDL's Android.mk. Without the OpenSL ES driver, whose
# header the stand-in lacks: AAudio, which SDL tries first, is on every
# Android this app runs on (API 27). Without the OpenGL ES 1 renderer, which
# comes after the ES 2 one. hid.cpp is all of its C++: no exceptions, and
# new and delete from toolchain/new.cpp, so there is no libc++ to bring.
sdl_by_hand() {
	local o=$OUT/sdl/obj/$ABI cc=$ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
	mkdir -p "$o" "$OUT/sdl/include" "$OUT/sdl/libs/$ABI"
	cp "$SDL2_SRC"/include/*.h "$OUT/sdl/include/"
	sed -i '/SDL_AUDIO_DRIVER_OPENSLES/d; /SDL_VIDEO_RENDER_OGL_ES /d; /SDL_VIDEO_RENDER_OGL_ES\t/d' "$OUT/sdl/include/SDL_config_android.h"
	(
		cd "$SDL2_SRC/src"
		shopt -s nullglob
		printf '%s\n' *.c {audio,audio/android,audio/dummy,audio/aaudio,atomic,core/android,cpuinfo,dynapi,events,file,haptic,haptic/android,hidapi,hidapi/android,joystick,joystick/android,joystick/dummy,joystick/hidapi,joystick/virtual,loadso/dlopen,locale,locale/android,misc,misc/android,power,power/android,filesystem/android,sensor,sensor/android,render,render/*,stdlib,thread,thread/pthread,timer,timer/unix,video,video/android,video/yuv2rgb}/*.{c,cpp}
	) | sort -u | while read -r f; do echo "$f" "$(echo "$f" | tr / _).o"; done |
		xargs -P "${JOBS:-4}" -n 2 sh -c '"$0/clang" --target='$CTARGET$API' -O2 -fPIC -w -fno-exceptions -fno-rtti -DGL_GLEXT_PROTOTYPES \
			-I"'"$OUT"'/sdl/include" -I"'"$SDL2_SRC"'/src" -c "'"$SDL2_SRC"'/src/$1" -o "'"$o"'/$2"' "$cc"
	"$cc/clang" --target=$CTARGET$API -O2 -fPIC -fvisibility=hidden -c "$ROOT/android/toolchain/new.cpp" -o "$o/new.o"
	"$cc/clang" --target=$CTARGET$API -shared -Wl,--no-undefined -Wl,-soname,libSDL2.so $PAGE "$o"/*.o \
		-ldl -lm -llog -landroid -lGLESv2 -o "$OUT/sdl/libs/$ABI/libSDL2.so"
}

# 1. libSDL2.so, built once.
if [ ! -f "$OUT/sdl/libs/$ABI/libSDL2.so" ]; then
	if [ -x "$ANDROID_NDK/ndk-build" ]; then
		"$ANDROID_NDK/ndk-build" -j8 NDK_PROJECT_PATH="$OUT/sdl" APP_BUILD_SCRIPT="$SDL2_SRC/Android.mk" \
			APP_ABI=$ABI APP_PLATFORM=android-$API APP_LDFLAGS="$PAGE" \
			NDK_OUT="$OUT/sdl/obj" NDK_LIBS_OUT="$OUT/sdl/libs"
	else
		sdl_by_hand
	fi
fi
cp "$OUT/sdl/libs/$ABI/libSDL2.so" "$LIB/"

# 2. libmain.so: the whole of play.
COMMIT=$(git -C "$ROOT" rev-parse HEAD)
ODIN_ANDROID_NDK=$ANDROID_NDK "$ODIN" build "$ROOT/play" -collection:ps="$ROOT" -o:"${OPT:-speed}" \
	-build-mode:shared -target:$OTARGET -subtarget:android -minimum-os-version:$API \
	-define:COMMIT="$COMMIT" -out:"$LIB/libmain.so" \
	-extra-linker-flags:"-L$LIB $PAGE"

# 3. libplay.so: the child executable, entering libmain.so. Its runpath
# finds libmain.so, but a runpath is not inherited: libmain.so's own need
# of libSDL2.so would search only the system, so libplay.so needs libSDL2.so
# itself first, and the linker then finds it already loaded.
CC=$ANDROID_NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/clang
"$CC" --target=$CTARGET$API -O2 -fPIE -pie "$ROOT/android/child.c" \
	-L"$LIB" -Wl,--no-as-needed -lSDL2 -lmain -Wl,-rpath,'$ORIGIN' "$PAGE" -o "$LIB/libplay.so"

if [ "$STAGES" = native ]; then
	exit 0
fi

# 4. The Java side and the APK.
JAR=$ANDROID_SDK/platforms/android-$PLATFORM/android.jar
BT=$ANDROID_SDK/build-tools/$BUILD_TOOLS
for f in "$JAR" "$BT/d8" "$BT/aapt2" "$BT/zipalign" "$BT/apksigner"; do
	if [ ! -e "$f" ]; then
		echo "android/build.sh: missing $f (install platforms;android-$PLATFORM and build-tools;$BUILD_TOOLS)" >&2
		exit 1
	fi
done
rm -rf "$OUT/classes" "$OUT/dex" "$OUT/assets"
mkdir -p "$OUT/classes" "$OUT/dex"
javac --release 17 -nowarn -cp "$JAR" -d "$OUT/classes" \
	"$SDL2_SRC"/android-project/app/src/main/java/org/libsdl/app/*.java \
	"$ROOT"/android/src/org/psrecomp/play/*.java
"$BT/d8" --min-api $API --lib "$JAR" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')

DEBUG=--debug-mode
if [ "${RELEASE:-0}" = 1 ]; then
	DEBUG=
fi
"$BT/aapt2" compile --dir "$ROOT/android/res" -o "$OUT/res.zip"
# The phone check's scenes, assets/check (play/check_android.odin).
if [ -n "${CHECK_DISCS:-}" ]; then
	mkdir -p "$OUT/assets/check"
	for f in windward tris fill rtt; do cp "$CHECK_DISCS/$f.iso" "$OUT/assets/check/"; done
fi
# The free games: the files under assets/discs, named in its index.txt.
mkdir -p "$OUT/assets/discs"
if [ -n "${DISCS:-}" ]; then
	for f in "$DISCS"/*; do
		case $f in *.iso | *.bin | *.cue) cp "$f" "$OUT/assets/discs/" ;; esac
	done
fi
(cd "$OUT/assets/discs" && { ls ./*.* 2>/dev/null || true; } | sed 's,^\./,,' | grep -v '^index.txt$' >index.txt || true)
VERSION_CODE=$(git -C "$ROOT" rev-list --count HEAD)
VERSION_NAME=0.1.$VERSION_CODE-${COMMIT:0:7}
MANIFEST=$ROOT/android/AndroidManifest.xml
if [ -n "${APP_LABEL:-}" ]; then
	sed "s/android:label=\"ps-recomp\"/android:label=\"$APP_LABEL\"/" "$MANIFEST" >"$OUT/AndroidManifest.xml"
	MANIFEST=$OUT/AndroidManifest.xml
fi
"$BT/aapt2" link $DEBUG ${APP_ID:+--rename-manifest-package "$APP_ID"} -I "$JAR" -A "$OUT/assets" "$OUT/res.zip" --version-code "$VERSION_CODE" --version-name "$VERSION_NAME" --manifest "$MANIFEST" \
	--min-sdk-version $API --target-sdk-version $PLATFORM -o "$OUT/base.apk"
cp "$OUT/dex/classes.dex" "$OUT/apk/"
(cd "$OUT/apk" && zip -q -r "$OUT/base.apk" classes.dex lib)
# -P 16: shared libraries on 16 KiB boundaries, as 16K-page devices load them.
"$BT/zipalign" -f -P 16 4 "$OUT/base.apk" "$OUT/aligned.apk"

KS=${KEYSTORE:-$OUT/debug.keystore}
if [ ! -f "$KS" ]; then
	keytool -genkeypair -keystore "$KS" -storepass android -keypass android -alias debug \
		-keyalg RSA -keysize 2048 -validity 10000 -dname "CN=ps-recomp debug"
fi
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --out "$OUT/ps-recomp.apk" "$OUT/aligned.apk"
echo "android/build.sh: $OUT/ps-recomp.apk, version $VERSION_NAME"
