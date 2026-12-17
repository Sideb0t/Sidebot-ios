#!/usr/bin/env bash
# Fetch the pinned Kernarium Android runtime bundle into build/kernarium-runtime/.
#
# The bundle holds the five frameworks the Android runtime needs (KRuntime_Android_6_18_4K, UmlArm64Aot,
# KosmicKrisp, MesaGallium, MesaEGL) and is ~168 MiB compressed, ~521 MiB expanded. It is pinned by SHA-256:
# a build that cannot fetch the exact bundle fails here instead of shipping an IPA whose Android tab cannot start.
#
# The release asset is published in parts (part-00 … part-04, 44 MB each except the last): the same 168 MiB as one
# asset is refused by uploaders that cap a request, and a split release needs no build-time tooling beyond `cat`.
#
# input:  KERNARIUM_RUNTIME_SHA256   required; the hash of the whole, joined archive (kernarium-prep/dist/SHA256SUMS)
#         KERNARIUM_RUNTIME_URL      optional; the URL of one part, default the sidebot-dl Worker (the parts are
#                                    mirrored there because Sideb0t/Sidebot is private and CI has no token)
#         KERNARIUM_RUNTIME_PARTS    optional; how many parts, default 5
#         KERNARIUM_RUNTIME_LOCAL    optional; a local .tar.gz (or a directory of parts) used instead of the network
# output: build/kernarium-runtime/Frameworks/*.framework
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST="$ROOT/build/kernarium-runtime"
CACHE="$ROOT/build/kernarium-runtime.tar.gz"
PARTS=${KERNARIUM_RUNTIME_PARTS:-5}
FIRST_URL=${KERNARIUM_RUNTIME_URL:-https://sidebot-dl.sidebot.workers.dev/releases/download/kernarium-android-1.3-20/part-00}
# The pin: the sha256 of the whole bundle, published in kernarium-prep/dist/SHA256SUMS and in the release notes of
# the `kernarium-android-1.3-20` tag. The workflow may state it; the default is this build's own.
SHA=${KERNARIUM_RUNTIME_SHA256:-ca3a253ca055fd6349461553918998045c00ed246665a7b9880bdeaf33d79fa3}

if [ -d "$DEST/Frameworks" ]; then
  echo "kernarium: already unpacked in $DEST"
  exit 0
fi
if [ -z "$SHA" ]; then
  echo "kernarium: KERNARIUM_RUNTIME_SHA256 is empty" >&2
  exit 1
fi

mkdir -p "$ROOT/build"
rm -f "$CACHE"

if [ -n "${KERNARIUM_RUNTIME_LOCAL:-}" ] && [ -f "${KERNARIUM_RUNTIME_LOCAL}" ]; then
  cp "$KERNARIUM_RUNTIME_LOCAL" "$CACHE"
elif [ -n "${KERNARIUM_RUNTIME_LOCAL:-}" ] && [ -d "${KERNARIUM_RUNTIME_LOCAL}" ]; then
  : > "$CACHE"
  for number in $(seq 0 $((PARTS - 1))); do
    index=$(printf '%02d' "$number")
    cat "${KERNARIUM_RUNTIME_LOCAL}/part-${index}" >> "$CACHE"
  done
else
  # The URL names the first part; every other part is the same address with its own name.
  BASE=${FIRST_URL%/*}
  : > "$CACHE"
  for number in $(seq 0 $((PARTS - 1))); do
    index=$(printf '%02d' "$number")
    echo "kernarium: fetching $BASE/part-${index}"
    curl -fL --retry 3 --retry-delay 2 -o "$ROOT/build/kernarium-part-${index}" "$BASE/part-${index}"
    cat "$ROOT/build/kernarium-part-${index}" >> "$CACHE"
    rm -f "$ROOT/build/kernarium-part-${index}"
  done
fi

echo "$SHA  $CACHE" | shasum -a 256 -c -

rm -rf "$DEST"
mkdir -p "$DEST"
tar -xzf "$CACHE" -C "$DEST"
for framework in KRuntime_Android_6_18_4K UmlArm64Aot KosmicKrisp MesaGallium MesaEGL; do
  [ -f "$DEST/Frameworks/$framework.framework/$framework" ] ||
    { echo "kernarium: $framework missing from the bundle" >&2; exit 1; }
done
echo "kernarium: unpacked $(du -sh "$DEST/Frameworks" | cut -f1) into $DEST/Frameworks"
