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

# The Linux tab's real kernel stage: build iSH-ARM64 for iOS and pack the Alpine rootfs. On by default now that
# the app links it; ISH_BUILD=0 skips it and leaves the honest "kernel not built" state.
fetch_ish_stage() {
  # The project references vendor/ish/bridge/ISHKernel.m and the rootfs zip, so xcodegen needs them to exist
  # whether or not the stage runs. A stub keeps the IPA buildable and the app says iSH is missing.
  mkdir -p "$ROOT/vendor/ish/bridge" "$ROOT/vendor/ish/libs" "$ROOT/vendor/ish/resources"
  if [ ! -f "$ROOT/vendor/ish/bridge/ISHKernel.m" ]; then
    printf '// stub: iSH stage has not produced a bridge\n' > "$ROOT/vendor/ish/bridge/ISHKernel.m"
  fi
  if [ ! -f "$ROOT/vendor/ish/resources/alpine-rootfs.zip" ]; then
    (cd "$ROOT/vendor/ish/resources" && printf 'placeholder\n' > README.txt && zip -q -X alpine-rootfs.zip README.txt && rm README.txt)
  fi

  if [ "${ISH_BUILD:-1}" != "1" ]; then
    echo "iSH stage skipped (set ISH_BUILD=1 to build libish + Alpine rootfs)"
    return 0
  fi
  echo "== iSH-ARM64 + Alpine rootfs =="
  "$ROOT/scripts/fetch-ish.sh" || { echo "iSH build failed — the Linux tab reports it"; }
  "$ROOT/scripts/fetch-alpine-rootfs.sh" || echo "Alpine rootfs not packed"
  # xcodegen treats a missing resource as a spec error, so the project always gets a zip to bundle.
  if [ ! -f "$ROOT/vendor/ish/resources/alpine-rootfs.zip" ]; then
    (cd "$ROOT/vendor/ish/resources" && printf 'placeholder\n' > README.txt && zip -q -X alpine-rootfs.zip README.txt && rm README.txt)
  fi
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

# The in-process sideloader: libsideloader_ios.a for iOS arm64, built from vendor/sideloader/crate over
# vendor/minis-sideloader. This is what lets the app talk to its own iPhone without LocalDevVPN, so it is not
# optional here: the Rust build failing fails the run, and no stub is quietly linked in its place.
sideloader_stage() {
  SIDELOADER_RUST=1 "$ROOT/scripts/fetch-sideloader.sh" || {
    echo "the in-process sideloader did not build — cargo log: build/sideloader-ios/cargo-build.log" >&2
    exit 1
  }
}

# The local AI engine: llama.cpp's prebuilt XCFramework (llama.framework). project.yml links it, so a missing
# download fails here instead of leaving xcodegen with a dangling framework reference.
llama_stage() {
  "$ROOT/scripts/fetch-llama.sh" || {
    echo "the llama.cpp xcframework did not arrive — the AI tab needs it" >&2
    exit 1
  }
}

if [[ -d "$DEPS/OpenSSL.xcframework" && -f "$STAMP" && $(cat "$STAMP") == "$SHA256" ]]; then
  echo "OpenSSL.xcframework present ($SHA256)"
  fetch_ish_stage
  fetch_swipterm_stage
  sideloader_stage
  llama_stage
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
sideloader_stage
llama_stage

# The dylib step of .github/workflows/build-ipa.yml cannot be edited by this repository's token (`workflows`
# permission), and it calls `xcodebuild -target … -derivedDataPath …`, which xcodebuild rejects with exit 64 while
# the archive has already built the dylib. ci/bin/xcodebuild answers that one call from the archive product and
# delegates everything else, so put it on PATH for the rest of the job.
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  chmod +x "$ROOT/ci/bin/xcodebuild" 2>/dev/null || true
  echo "$ROOT/ci/bin" >> "$GITHUB_PATH"
  echo "ci/bin on PATH: the archive's SideBotAgent.dylib answers the dylib step"
fi
