#!/usr/bin/env bash
# Vendor SwiptermKit — a 64-bit ARM64 Linux VMM with a libghostty terminal for iOS (GPL-3.0) — and wire it into
# project.yml for this build.
#
# The package's Package.swift points at `Frameworks/LibSwipterm.xcframework` and
# `Frameworks/LibSwiptermKernel.xcframework`, which are not in its repository: they ship as assets of the
# `binary.<sha>` pre-release that each versioned release names in its body. This script resolves that pair,
# downloads both, clones the matching tag, and only then adds the package to the app target. If anything fails it
# leaves project.yml untouched, so the IPA still builds with the Linux tab's user-mode environment.
#
# usage: scripts/fetch-swipterm.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST="$ROOT/vendor/SwiptermKit"
PROJECT="$ROOT/project.yml"
API=https://api.github.com/repos/swipt-automation/SwiptermKit

echo "== SwiptermKit =="
if [ -d "$DEST/Frameworks/LibSwipterm.xcframework" ] && grep -q "path: vendor/SwiptermKit" "$PROJECT" 2>/dev/null; then
  echo "SwiptermKit present and wired"; exit 0
fi

# The unauthenticated REST API is rate-limited hard on shared runner IPs (403), so the latest release is resolved
# from the /releases/latest redirect and its page, both of which are plain web URLs.
TAG=""
if [ -n "${GITHUB_TOKEN:-}" ]; then
  TAG=$(curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" "$API/releases/latest" \
        | python3 -c 'import sys,json; print(json.load(sys.stdin)["tag_name"])' 2>/dev/null || true)
fi
if [ -z "$TAG" ]; then
  TAG=$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/swipt-automation/SwiptermKit/releases/latest | sed 's|.*/||')
fi
[ -n "$TAG" ] || { echo "could not resolve the latest release tag" >&2; exit 1; }

BINARY_TAG=""
PAGE=$(curl -fsSL "https://github.com/swipt-automation/SwiptermKit/releases/tag/$TAG" || true)
BINARY_TAG=$(printf '%s' "$PAGE" | grep -oE 'binary\.[0-9a-f]{8,}' | head -1)
if [ -z "$BINARY_TAG" ] && [ -n "${GITHUB_TOKEN:-}" ]; then
  BINARY_TAG=$(curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" "$API/releases/tags/$TAG" \
    | python3 -c 'import sys,json; import re; b=json.load(sys.stdin).get("body","") or ""; m=re.search(r"binary\.[0-9a-f]+", b); print(m.group(0) if m else "")')
fi
if [ -z "$BINARY_TAG" ]; then
  echo "no binary.<sha> tag for release $TAG" >&2; exit 1
fi
echo "release $TAG → binaries $BINARY_TAG"

rm -rf "$DEST"; mkdir -p "$DEST"
git clone --depth 1 --branch "$TAG" https://github.com/swipt-automation/SwiptermKit.git "$DEST"

# The zips have the .xcframework directories at their root; Package.swift expects them under Frameworks/.
mkdir -p "$DEST/Frameworks"
for asset in LibSwipterm.xcframework.zip LibSwiptermKernel.xcframework.zip; do
  url="https://github.com/swipt-automation/SwiptermKit/releases/download/$BINARY_TAG/$asset"
  echo "downloading $asset"
  curl -fsSL --retry 3 ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} -o "$DEST/$asset" "$url"
  unzip -q -o "$DEST/$asset" -d "$DEST/Frameworks"
  rm -f "$DEST/$asset"
done

[ -d "$DEST/Frameworks/LibSwipterm.xcframework" ] || { echo "LibSwipterm.xcframework missing" >&2; exit 1; }
[ -d "$DEST/Frameworks/LibSwiptermKernel.xcframework" ] || { echo "LibSwiptermKernel.xcframework missing" >&2; exit 1; }
rm -rf "$DEST/.git"

# Wire it into the generated project. Swift code guards itself with `#if canImport(SwiptermKit)`, so a build
# without this step still compiles; this only decides whether the module is there to import.
if ! grep -q "path: vendor/SwiptermKit" "$PROJECT"; then
  python3 - "$PROJECT" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path).read()
if "SwiptermKit:" not in text:
    text = text.replace("packages:\n", "packages:\n  SwiptermKit:\n    path: vendor/SwiptermKit\n", 1)
if "product: SwiptermKernel" not in text:
    # Both products: SwiptermKit (VMM, LinuxRootImage, OCI client) and SwiptermKernel (the bundled no-JIT kernel
    # that boots an OCI rootfs which carries no kernel of its own).
    text = text.replace("""    dependencies:
      - package: ZIPFoundation""",
"""    dependencies:
      - package: ZIPFoundation
      - package: SwiptermKit
      - package: SwiptermKit
        product: SwiptermKernel""", 1)
open(path, "w").write(text)
print("project.yml: SwiptermKit wired")
PY
fi

printf 'SwiptermKit %s (binaries %s), GPL-3.0\nfetched: %s\n' "$TAG" "$BINARY_TAG" "$(date -u +%FT%TZ)" > "$DEST/UPSTREAM.md"
du -sh "$DEST/Frameworks" 2>/dev/null || true
echo "SwiptermKit vendored into $DEST"
