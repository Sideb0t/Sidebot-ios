#!/usr/bin/env bash
# Fetch the Alpine aarch64 root filesystem the iSH kernel boots, and pack it as `alpine-rootfs.zip` for the app
# bundle. This is the real userland: apk, python3, pip, bash, curl, git, ffmpeg, rclone are installed into it with
# `apk add` — nothing here is a shim.
#
# Output: vendor/ish/rootfs/ (the unpacked tree) and vendor/ish/resources/alpine-rootfs.zip (what RootfsManager
# extracts into Documents/alpine-rootfs on first launch).
#
# usage: scripts/fetch-alpine-rootfs.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/vendor/ish"
ROOTFS="$OUT/rootfs"
ZIP="$OUT/resources/alpine-rootfs.zip"
ALPINE_BRANCH=${ALPINE_BRANCH:-v3.21}
ARCH=aarch64
MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}

mkdir -p "$OUT/resources"
if [ -f "$ZIP" ]; then
  echo "alpine-rootfs.zip present ($(stat -f%z "$ZIP" 2>/dev/null || stat -c%s "$ZIP") bytes)"
  exit 0
fi

echo "== Alpine $ALPINE_BRANCH $ARCH minirootfs =="
LISTING=$(curl -fsSL "$MIRROR/$ALPINE_BRANCH/releases/$ARCH/")
FILE=$(printf '%s\n' "$LISTING" | grep -oE "alpine-minirootfs-[0-9.]+-$ARCH\.tar\.gz" | head -1)
[ -n "$FILE" ] || { echo "no minirootfs in $MIRROR/$ALPINE_BRANCH/releases/$ARCH/" >&2; exit 1; }
URL="$MIRROR/$ALPINE_BRANCH/releases/$ARCH/$FILE"
echo "downloading $URL"

rm -rf "$ROOTFS"; mkdir -p "$ROOTFS"
curl -fsSL --retry 3 -o "$OUT/$FILE" "$URL"
tar -xzf "$OUT/$FILE" -C "$ROOTFS"
rm -f "$OUT/$FILE"

# A rootfs iSH can boot: the guest's own /etc/apk/repositories and a data dir for the fakefs.
printf '%s/%s/main\n%s/%s/community\n' "$MIRROR" "$ALPINE_BRANCH" "$MIRROR" "$ALPINE_BRANCH" \
  > "$ROOTFS/etc/apk/repositories"
mkdir -p "$ROOTFS/data" "$ROOTFS/root" "$ROOTFS/tmp" "$ROOTFS/var/log"
chmod 1777 "$ROOTFS/tmp" 2>/dev/null || true

EXTRA_PACKAGES=${ISH_EXTRA_PACKAGES:-"python3 py3-pip bash curl git ffmpeg rclone nano openssh-client"}
if command -v apk >/dev/null 2>&1; then
  # On a Linux runner we can pre-install the packages into the rootfs; on macOS we only ship the base system and
  # the guest installs them with `apk add` on first use.
  apk --root "$ROOTFS" --arch "$ARCH" --repositories-file "$ROOTFS/etc/apk/repositories" \
      --allow-untrusted --initdb add $EXTRA_PACKAGES || echo "apk add failed; shipping the base rootfs"
fi

# The zip RootfsManager extracts: paths relative to the rootfs root.
(cd "$ROOTFS" && zip -qry -X "$ZIP" .)
echo "rootfs packed: $ZIP ($(stat -f%z "$ZIP" 2>/dev/null || stat -c%s "$ZIP") bytes)"
