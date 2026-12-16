#!/usr/bin/env bash
# Fetches the prebuilt llama.cpp XCFramework (llama.framework: the library, llama.h/ggml.h headers and the module
# map) into vendor/llama/llama.xcframework. The app links it as `llama` and generates local answers with the .gguf
# models the AI tab downloads — no second source tree, no Metal shader build step of our own.
#
# The archive is pinned by release tag and sha256 and verified before it is unpacked. A failure fails the run:
# project.yml references the framework, so a silent miss would only surface later as a confusing xcodegen error.
#
# usage: scripts/fetch-llama.sh
#   LLAMA_TAG=b13373   release tag to fetch
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/vendor/llama"
TAG="${LLAMA_TAG:-b13373}"
URL="https://github.com/ggml-org/llama.cpp/releases/download/${TAG}/llama-${TAG}-xcframework.zip"
SHA256="3f30c9d7c8f0da4c8b138e6020a0825043c6ee1d3fd2dd608577a56988655426"
TARGET="$OUT/llama.xcframework"
STAMP="$OUT/.sha256"

mkdir -p "$OUT"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$SHA256" ] && [ -f "$TARGET/ios-arm64/llama.framework/llama" ]; then
  echo "llama.xcframework present ($TAG, $SHA256)"
  exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
echo "== llama.cpp xcframework ($TAG) =="
curl -fsSL --retry 3 --retry-delay 2 -o "$TMP/llama.zip" "$URL"
GOT=$(shasum -a 256 "$TMP/llama.zip" | cut -d' ' -f1)
if [ "$GOT" != "$SHA256" ]; then
  echo "llama xcframework sha256 mismatch: got $GOT, want $SHA256" >&2
  exit 1
fi
if ! command -v unzip >/dev/null 2>&1; then
  echo "unzip is required to unpack the llama xcframework" >&2
  exit 1
fi
(cd "$TMP" && unzip -q llama.zip)
FRAMEWORK="$TMP/build-apple/llama.xcframework"
if [ ! -f "$FRAMEWORK/ios-arm64/llama.framework/llama" ]; then
  # The archive layout has changed between releases before; accept any single top-level llama.xcframework.
  FOUND=$(find "$TMP" -maxdepth 3 -type d -name llama.xcframework | head -1)
  FRAMEWORK="$FOUND"
fi
if [ -z "${FRAMEWORK:-}" ] || [ ! -f "$FRAMEWORK/ios-arm64/llama.framework/llama" ]; then
  echo "the archive has no ios-arm64 llama.framework" >&2
  find "$TMP" -maxdepth 4 | head -40 >&2 || true
  exit 1
fi
rm -rf "$TARGET"
mv "$FRAMEWORK" "$TARGET"
echo "$SHA256" > "$STAMP"
SIZE=$(wc -c < "$TARGET/ios-arm64/llama.framework/llama" | tr -d ' ')
if [ "$SIZE" -lt 5000000 ]; then
  echo "llama.framework binary is only $SIZE bytes — not a real build" >&2
  exit 1
fi
echo "verified: llama.xcframework ios-arm64 ($SIZE bytes, $SHA256)"
