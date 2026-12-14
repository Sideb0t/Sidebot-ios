#!/usr/bin/env bash
# Fetch LiveContainer's binary dependency (OpenSSL.xcframework) into vendor/LiveContainer/Dependencies/,
# verifying a pinned sha256. Idempotent: a present, stamped copy is left alone.
#
# usage: scripts/fetch-lc-deps.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEPS="$ROOT/vendor/LiveContainer/Dependencies"
URL=https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.5000/OpenSSL.xcframework.zip
SHA256=f50188506490c643715489217d32e458d06cee5579399ff616f0ce2038169fea
STAMP="$DEPS/OpenSSL.xcframework.sha256"  # outside the bundle: the xcframework is code-signed

# The Linux tab's real kernel stage: build iSH-ARM64 for iOS and pack the Alpine rootfs. Both are optional —
# a failure leaves the app building with its user-mode environment instead of failing the IPA.
fetch_ish_stage() {
  # Off by default: the build takes 10-20 minutes and the app does not link the libraries yet, so the IPA would
  # pay the time for nothing. Set ISH_BUILD=1 (the workflow can pass it through) to run the stage, and wire the
  # outputs into project.yml in the same commit that turns the Linux tab over to the guest kernel.
  if [ "${ISH_BUILD:-0}" != "1" ]; then
    echo "iSH stage skipped (set ISH_BUILD=1 to build libish + Alpine rootfs)"
    return 0
  fi
  echo "== iSH-ARM64 + Alpine rootfs (optional) =="
  "$ROOT/scripts/fetch-ish.sh" || { echo "iSH build skipped/failed — the Linux tab keeps its user-mode shell"; return 0; }
  "$ROOT/scripts/fetch-alpine-rootfs.sh" || echo "Alpine rootfs not packed"
  return 0
}

# SwiptermKit: the 64-bit ARM64 Linux VMM (GPL-3.0). Optional the same way — no package, no module, and the
# Swift side compiles its fallback instead.
fetch_swipterm_stage() {
  if [ "${SWIPTERM:-1}" != "1" ]; then
    echo "SwiptermKit stage skipped (SWIPTERM=0)"
    return 0
  fi
  "$ROOT/scripts/fetch-swipterm.sh" || echo "SwiptermKit not vendored — Linux tab stays on its user-mode shell"
  return 0
}

if [[ -d "$DEPS/OpenSSL.xcframework" && -f "$STAMP" && $(cat "$STAMP") == "$SHA256" ]]; then
  echo "OpenSSL.xcframework present ($SHA256)"
  fetch_ish_stage
  fetch_swipterm_stage
  exit 0
fi

mkdir -p "$DEPS"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
curl -fsSL --retry 3 -o "$TMP/OpenSSL.xcframework.zip" "$URL"
GOT=$(shasum -a 256 "$TMP/OpenSSL.xcframework.zip" | cut -d' ' -f1)
if [[ $GOT != "$SHA256" ]]; then
  echo "OpenSSL.xcframework.zip sha256 mismatch: got $GOT, want $SHA256" >&2; exit 1
fi
(cd "$TMP" && unzip -q OpenSSL.xcframework.zip)
rm -rf "$DEPS/OpenSSL.xcframework"
mv "$TMP/OpenSSL.xcframework" "$DEPS/OpenSSL.xcframework"
echo "$SHA256" > "$STAMP"
echo "OpenSSL.xcframework fetched and verified ($SHA256)"
fetch_ish_stage
fetch_swipterm_stage
