#!/usr/bin/env bash
# Builds libsideloader_ios.a — the C surface in vendor/sideloader/include/sideloader_ios.h — for iOS arm64.
#
# The implementation is vendor/sideloader/crate: the vendored `idevice` crate plus the tunnel and install modules
# of the Rust sideloader in vendor/minis-sideloader (MIT), pulled in with `#[path]` so pair-verify → RemotePairing
# tunnel → RSD → AFC → installation_proxy is one implementation, not two that drift apart. With it inside the app,
# SideBot.ipa reaches its own iPhone without LocalDevVPN sending 10.7.0.1 back to the loopback address.
#
# usage: scripts/fetch-sideloader.sh
#   SIDELOADER_RUST=1   build the real library (the default when nothing else is asked for)
#   SIDELOADER_STUB=1   build the C stub instead (a local build without a Rust toolchain; CI never does this)
#   SIDELOADER_SRC=…    the vendored Rust source (default vendor/minis-sideloader)
#   SIDELOADER_TARGET=… cargo target (default aarch64-apple-ios)
#
# A failed Rust build is a failure, not a quiet stub: CI must not go green on an archive that only answers "the
# sideloader is not in this build". The stub is still written when it is asked for by name.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/vendor/sideloader"
LIBS="$OUT/libs"
CRATE="$OUT/crate"
SRC="${SIDELOADER_SRC:-$ROOT/vendor/minis-sideloader}"
TARGET="${SIDELOADER_TARGET:-aarch64-apple-ios}"
WORK="$ROOT/build/sideloader-ios"
ARCHIVE="$LIBS/libsideloader_ios.a"

mkdir -p "$LIBS" "$OUT/include" "$OUT/stub" "$WORK"
[ -f "$OUT/include/sideloader_ios.h" ] || { echo "vendor/sideloader/include/sideloader_ios.h is missing" >&2; exit 1; }

build_stub() {
  echo "== sideloader: C stub =="
  local sdk
  sdk=$(xcrun --sdk iphoneos --show-sdk-path)
  if ! xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot "$sdk" \
        -I"$OUT/include" -O2 -c "$OUT/stub/sideloader_ios_stub.c" -o "$WORK/stub.o" 2>"$WORK/stub-build.log"; then
    echo "the stub did not compile; see $WORK/stub-build.log" >&2
    cat "$WORK/stub-build.log" >&2 || true
    return 1
  fi
  rm -f "$ARCHIVE"
  ar rcs "$ARCHIVE" "$WORK/stub.o"
  printf 'sideloader: stub (%s)\n' "$(date -u +%FT%TZ)" > "$OUT/STATUS"
  return 0
}

# What the archive must contain to be worth linking: the three C entry points, the install staging path of
# install.rs, the remote_pairing request type, and no stub text anywhere in it. `grep -a` reads the archive as
# bytes, so it sees the symbol table and the string constants whether the archive is Apple's or GNU's — which is
# why it, and not `nm`, decides: Xcode's nm prints nothing for an archive this size.
verify_real() {
  local archive="$1" size marker
  size=$(wc -c < "$archive" | tr -d ' ')
  if [ "$size" -lt 500000 ]; then
    echo "the Rust archive is only $size bytes — that is not a real build" >&2
    return 1
  fi
  if grep -a -q -F 'the sideloader is not in this build' "$archive"; then
    echo "the stub text is inside $archive" >&2
    return 1
  fi
  for marker in sideloader_check_connection sideloader_list_apps sideloader_install_app sideloader_pair_host \
                _remotepairing-pairable-host /PublicStaging createListener sidebot_apple_sign_in sidebot_apple_sign; do
    if ! grep -a -q -F "$marker" "$archive"; then
      echo "$marker is not in $archive ($size bytes)" >&2
      return 1
    fi
  done
  echo "verified: $size bytes, the C surface, remote_pairing and install.rs are inside (no stub text)"
  return 0
}

# The real build: cargo, the iOS target, and the crate in vendor/sideloader/crate. The crate is built in place
# (`#[path]` reaches vendor/minis-sideloader), with the target directory under build/ so nothing lands in the tree.
build_real() {
  echo "== sideloader: Rust + vendored idevice for $TARGET =="
  command -v cargo >/dev/null 2>&1 || { echo "cargo is not installed" >&2; return 1; }
  if command -v rustup >/dev/null 2>&1 && ! rustup target list --installed 2>/dev/null | grep -qx "$TARGET"; then
    echo "adding the $TARGET target"
    rustup target add "$TARGET" >/dev/null 2>&1 || { echo "rustup could not add $TARGET" >&2; return 1; }
  fi
  [ -f "$CRATE/Cargo.toml" ] || { echo "no crate at $CRATE" >&2; return 1; }
  [ -d "$SRC/vendor/idevice" ] || { echo "no vendored idevice at $SRC/vendor/idevice" >&2; return 1; }
  [ -f "$SRC/src/tunnel.rs" ] && [ -f "$SRC/src/install.rs" ] && [ -f "$SRC/src/fail.rs" ] && [ -f "$SRC/src/error_text.rs" ] ||
    { echo "$SRC is missing tunnel.rs / install.rs / fail.rs / error_text.rs" >&2; return 1; }
  # The Apple half: the account, the portal and the signature live in the vendored isideload this crate depends on
  # by path, beside the vendored idevice.
  [ -d "$SRC/vendor/isideload/src" ] || { echo "no vendored isideload at $SRC/vendor/isideload" >&2; return 1; }
  [ -d "$SRC/vendor/apple-codesign-quick/src" ] || { echo "no vendored apple-codesign-quick at $SRC/vendor/apple-codesign-quick" >&2; return 1; }

  local log="$WORK/cargo-build.log" built="$WORK/target/$TARGET/release/libsideloader_ios.a"
  echo "cargo build --release --target $TARGET (log: $log)"
  if ! ( cd "$CRATE" && cargo build --release --target "$TARGET" --target-dir "$WORK/target" ) >"$log" 2>&1; then
    echo "cargo failed — the last lines of $log:" >&2
    tail -60 "$log" >&2 || true
    return 1
  fi
  tail -5 "$log" || true
  [ -f "$built" ] || { echo "cargo did not produce $built" >&2; return 1; }
  verify_real "$built" || return 1

  rm -f "$ARCHIVE"
  cp "$built" "$ARCHIVE"
  printf 'sideloader: rust %s (%s)\n' "$TARGET" "$(date -u +%FT%TZ)" > "$OUT/STATUS"
  return 0
}

if [ "${SIDELOADER_STUB:-0}" = "1" ] || [ "${SIDELOADER_RUST:-1}" = "0" ]; then
  build_stub || exit 1
else
  build_real || {
    echo "!! the Rust sideloader did not build; no stub is written in its place (SIDELOADER_STUB=1 asks for one)" >&2
    exit 1
  }
fi

ls -l "$ARCHIVE"
shasum -a 256 "$ARCHIVE" 2>/dev/null || sha256sum "$ARCHIVE"
cat "$OUT/STATUS"
