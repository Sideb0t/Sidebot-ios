#!/usr/bin/env bash
# Build the Alpine aarch64 root filesystem the iSH kernel boots, as a fakefs tree packed into
# vendor/ish/resources/alpine-rootfs.zip.
#
# This is the real userland: sh/bash, apk, python3, pip, curl, git, nano, openssh-client are installed
# into it here (scripts/alpine-packages.py unpacks the signed .apk archives because the macOS runner has
# no aarch64 kernel to run `apk add` in), and iSH's own fakefsify converts the tree to the `data/` +
# `meta.db` layout the kernel mounts.
#
# usage: scripts/fetch-alpine-rootfs.sh
set -euo pipefail

# fakefsify (libarchive) converts guest paths from UTF-8; a C locale on the runner makes it fail.
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/vendor/ish"
ROOTFS="$OUT/rootfs"
ZIP="$OUT/resources/alpine-rootfs.zip"
FAKEFSIFY="$OUT/bin/fakefsify"
ALPINE_BRANCH=${ALPINE_BRANCH:-v3.21}
ARCH=aarch64
MIRROR=${ALPINE_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}
EXTRA_PACKAGES=${ISH_EXTRA_PACKAGES:-"bash curl git python3 py3-pip ca-certificates nano openssh-client gzip tar"}

echo "== Alpine $ALPINE_BRANCH $ARCH rootfs =="
mkdir -p "$OUT/resources"
LISTING=$(curl -fsSL "$MIRROR/$ALPINE_BRANCH/releases/$ARCH/")
FILE=$(printf '%s\n' "$LISTING" | grep -oE "alpine-minirootfs-[0-9.]+-$ARCH\.tar\.gz" | head -1)
[ -n "$FILE" ] || { echo "no minirootfs in $MIRROR/$ALPINE_BRANCH/releases/$ARCH/" >&2; exit 1; }
URL="$MIRROR/$ALPINE_BRANCH/releases/$ARCH/$FILE"
echo "downloading $URL"

rm -rf "$ROOTFS"; mkdir -p "$ROOTFS"
curl -fsSL --retry 3 -o "$OUT/$FILE" "$URL"
tar -xzf "$OUT/$FILE" -C "$ROOTFS"
rm -f "$OUT/$FILE"

# The packages the Linux tab promises, unpacked from the Alpine archives.
python3 "$ROOT/scripts/alpine-packages.py" "$ROOTFS" $EXTRA_PACKAGES

# A rootfs iSH can boot and a shell that behaves like a Linux box.
printf '%s/%s/main\n%s/%s/community\n' "$MIRROR" "$ALPINE_BRANCH" "$MIRROR" "$ALPINE_BRANCH" \
  > "$ROOTFS/etc/apk/repositories"
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$ROOTFS/etc/resolv.conf"
mkdir -p "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/tmp" "$ROOTFS/run" \
         "$ROOTFS/root" "$ROOTFS/home" "$ROOTFS/var/log" "$ROOTFS/var/cache/apk"
chmod 1777 "$ROOTFS/tmp" 2>/dev/null || true
sed -i.bak 's|^root:.*|root:x:0:0:root:/root:/bin/sh|' "$ROOTFS/etc/passwd" 2>/dev/null || true
rm -f "$ROOTFS/etc/passwd.bak"
cat >> "$ROOTFS/etc/profile" <<'EOF'

export PS1='\u@sidebot:\w\$ '
export TERM=xterm-256color
export HOME=/root
export LANG=C.UTF-8
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
cd ~
EOF
printf 'sidebot\n' > "$ROOTFS/etc/hostname"

# minis-bonjour: the Bonjour bridge `sideloader pair` calls inside the guest. It forwards advertise/stop/list/types
# to the app's local server (NetService publishes from the app process; the guest cannot send multicast).
mkdir -p "$ROOTFS/usr/local/bin"
if [ -f "$ROOT/scripts/minis-bonjour.sh" ]; then
  cp "$ROOT/scripts/minis-bonjour.sh" "$ROOTFS/usr/local/bin/minis-bonjour"
  chmod 0755 "$ROOTFS/usr/local/bin/minis-bonjour"
fi

if [ ! -x "$FAKEFSIFY" ]; then
  echo "fakefsify is missing ($FAKEFSIFY) — iSH was not built; leaving the tar rootfs in place" >&2
  (cd "$ROOTFS" && zip -qry -X "$ZIP" .)
  echo "rootfs packed without fakefs: $ZIP"
  exit 0
fi

echo "== fakefsify =="
TAR="$OUT/rootfs.tar.gz"
rm -rf "$OUT/rootfs-fakefs"
tar -czf "$TAR" -C "$ROOTFS" .
LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 "$FAKEFSIFY" "$TAR" "$OUT/rootfs-fakefs"
rm -f "$TAR"
[ -f "$OUT/rootfs-fakefs/meta.db" ] || { echo "fakefsify produced no meta.db" >&2; exit 1; }

rm -f "$ZIP"
(cd "$OUT/rootfs-fakefs" && zip -qry -X "$ZIP" .)
echo "rootfs packed: $ZIP ($(stat -f%z "$ZIP" 2>/dev/null || stat -c%s "$ZIP") bytes)"
