#!/usr/bin/env bash
# Build iSH-ARM64 (a real Linux kernel that runs aarch64 Alpine inside the app process) for iOS arm64.
#
# This is the "real Linux" stage of the Linux tab. Its upstream is the OpenMinis fork of iSH, branch
# `feature-arm64` (https://github.com/OpenMinis/ish-arm64): iSH's kernel + Asbestos interpreter emulating an
# aarch64 guest, which is exactly what an unsigned SideStore build can host — no JIT entitlement and no ptrace
# needed, unlike a UML kernel.
#
# Output: vendor/ish/libs/{libish.a,libish_emu.a,libfakefs.a}, vendor/ish/include/ish/..., vendor/ish/resources/.
# When every piece is present the caller may link the app against it; when anything fails this script exits
# non-zero and the caller carries on without it, so the IPA still builds.
#
# usage: scripts/fetch-ish.sh [release|debug]
# Requires (macOS runner): Xcode, python3 + meson, ninja, git (with submodules), optionally LLVM for the VDSO.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ISH_SRC="$ROOT/build/ish-src"
OUT="$ROOT/vendor/ish"
REPO=https://github.com/OpenMinis/ish-arm64.git
BRANCH=feature-arm64
BUILD_TYPE=${1:-release}
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
DEPLOYMENT_TARGET=15.0

echo "== iSH-ARM64 ($BUILD_TYPE) =="
command -v meson >/dev/null 2>&1 || python3 -m pip install --quiet meson
command -v ninja >/dev/null 2>&1 || python3 -m pip install --quiet ninja
command -v meson >/dev/null 2>&1 || { echo "meson is missing"; exit 1; }
command -v ninja >/dev/null 2>&1 || { echo "ninja is missing"; exit 1; }

rm -rf "$ISH_SRC"
git clone --depth 1 --branch "$BRANCH" --recurse-submodules --shallow-submodules "$REPO" "$ISH_SRC"

BUILD="$ISH_SRC/build-ios"
mkdir -p "$BUILD"
cat > "$BUILD/ios-cross.txt" <<EOF
[binaries]
c = ['clang', '-arch', 'arm64', '-isysroot', '$SDK', '-miphoneos-version-min=$DEPLOYMENT_TARGET']
ar = 'ar'
strip = 'strip'
pkg-config = 'false'

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'

[built-in options]
c_link_args = ['-L$SDK/usr/lib']

[properties]
needs_exe_wrapper = true
sys_root = '$SDK'
EOF

BUILDTYPE=release; NDEBUG=true
if [ "$BUILD_TYPE" = "debug" ]; then BUILDTYPE=debug; NDEBUG=false; fi

(cd "$ISH_SRC" && meson setup "$BUILD" \
  --cross-file "$BUILD/ios-cross.txt" \
  --buildtype="$BUILDTYPE" \
  -Db_ndebug="$NDEBUG" \
  -Dlog="" -Dlog_handler=nslog \
  -Dkernel=ish -Dengine=asbestos -Dguest_arch=arm64)

ninja -C "$BUILD" libish.a libish_emu.a libfakefs.a
ninja -C "$BUILD" vdso/arm64/libvdso.so.elf || echo "VDSO build failed (optional)"

rm -rf "$OUT"
mkdir -p "$OUT/libs" "$OUT/resources" "$OUT/include"
cp "$BUILD/libish.a" "$BUILD/libish_emu.a" "$BUILD/libfakefs.a" "$OUT/libs/"
[ -f "$BUILD/vdso/arm64/libvdso.so.elf" ] && cp "$BUILD/vdso/arm64/libvdso.so.elf" "$OUT/resources/"

# Headers, flattened the way ISHKernel.m imports them ("ish/kernel/…", "ish/fs/…", …).
mkdir -p "$OUT/include/ish"
for dir in emu kernel fs util platform asbestos; do
  mkdir -p "$OUT/include/ish/$dir"
  find "$ISH_SRC/$dir" -name '*.h' -maxdepth 3 -exec cp {} "$OUT/include/ish/$dir/" \; 2>/dev/null || true
done
for header in debug.h misc.h xX_main_Xx.h; do
  [ -f "$ISH_SRC/$header" ] && cp "$ISH_SRC/$header" "$OUT/include/ish/"
done
cp "$ISH_SRC"/deps/*.h "$OUT/include/ish/" 2>/dev/null || true
[ -f "$BUILD/cpu-offsets.h" ] && cp "$BUILD/cpu-offsets.h" "$OUT/include/ish/"

# The bridge from the nanoMuse project (same fork, same API): it boots the fakefs root, runs a shell, exposes
# bind mounts and DNS. Vendored under its licence, see vendor/ish/UPSTREAM.md.
mkdir -p "$OUT/bridge"
for file in ISHKernel.h ISHKernel.m ISHShellExecutor.h ISHShellExecutor.m CurrentRoot.h CurrentRoot.m; do
  curl -fsSL --retry 3 -o "$OUT/bridge/$file" \
    "https://raw.githubusercontent.com/nano-muse/nanoMuse/main/android/src/ios/iSH/$file" || echo "missing $file"
done

printf 'iSH-ARM64 (%s) from %s@%s\nbuilt: %s\n' "$BUILD_TYPE" "$REPO" "$BRANCH" "$(date -u +%FT%TZ)" > "$OUT/UPSTREAM.md"
echo "iSH built into $OUT"
ls -la "$OUT/libs"
