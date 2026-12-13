#!/usr/bin/env bash
# Package the unsigned device xcarchive as a sideload-ready IPA: copy the .app into Payload/, sign ad hoc
# inside-out (frameworks/dylibs, then PlugIns/*.appex with its own entitlements, then the app), zip, report.
# SideStore/AltStore re-signs everything with the user's certificate on install.
#
# usage: scripts/package-ipa.sh <xcarchive> <out.ipa>
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
ARCHIVE=${1:?xcarchive}
IPA=${2:?out.ipa}
# Resolve the output path now: the zip step runs inside the staging folder, so a relative path would land there.
case "$IPA" in
  /*) ;;
  *) IPA="$PWD/$IPA" ;;
esac
STAGE="$ROOT/build/ipa-stage"
APP_NAME=SideBot.app

rm -rf "$STAGE"; mkdir -p "$STAGE/Payload"
ditto "$ARCHIVE/Products/Applications/$APP_NAME" "$STAGE/Payload/$APP_NAME"
APP="$STAGE/Payload/$APP_NAME"

# Inside-out: nested bundles/dylibs before the app itself.
find "$APP/Frameworks" -maxdepth 1 \( -name '*.dylib' -o -name '*.framework' \) -print0 2>/dev/null |
  xargs -0 -n 16 codesign -f -s - --timestamp=none
for appex in "$APP"/PlugIns/*.appex; do
  [ -d "$appex" ] || continue
  case "$(basename "$appex" .appex)" in
    LiveProcess)     ENTITLEMENTS="$ROOT/Resources/LiveProcess/LiveProcess.entitlements" ;;
    SideBotActivity) ENTITLEMENTS="" ;;
    *)               ENTITLEMENTS="" ;;
  esac
  if [ -n "$ENTITLEMENTS" ]; then
    codesign -f -s - --timestamp=none --entitlements "$ENTITLEMENTS" "$appex"
  else
    codesign -f -s - --timestamp=none "$appex"
  fi
done
codesign -f -s - --timestamp=none --entitlements "$ROOT/Resources/SideBot.entitlements" "$APP"
codesign --verify --deep --strict "$APP"

rm -f "$IPA"
(cd "$STAGE" && zip -qry -X "$IPA" Payload)
# Fallback transport: if a later workflow step fails, artifact uploads are skipped and build-log.txt is the only
# file CI still keeps. Carrying the finished IPA (and the agent dylib, when the archive produced one) there in
# base64 lets the build be recovered without rebuilding.
if [ -n "${GITHUB_ACTIONS:-}" ] && [ -f "$ROOT/build-log.txt" ]; then
  printf '\n===== SideBot.ipa base64 (fallback transport) =====\n' >> "$ROOT/build-log.txt"
  base64 < "$IPA" >> "$ROOT/build-log.txt"
  printf '\n===== end SideBot.ipa =====\n' >> "$ROOT/build-log.txt"

  for candidate in \
      "$ROOT/build/DerivedData/Build/Products/Release-iphoneos/SideBotAgent.dylib" \
      "$ROOT/build/DerivedData/Build/Intermediates.noindex/ArchiveIntermediates/SideBot/BuildProductsPath/Release-iphoneos/SideBotAgent.dylib" \
      "$ROOT/build/Release-iphoneos/SideBotAgent.dylib"; do
    if [ -f "$candidate" ]; then
      cp "$candidate" "$ROOT/SideBotAgent.dylib"
      codesign -f -s - --timestamp=none "$ROOT/SideBotAgent.dylib" 2>/dev/null || true
      printf '\n===== SideBotAgent.dylib base64 (fallback transport) =====\n' >> "$ROOT/build-log.txt"
      base64 < "$ROOT/SideBotAgent.dylib" >> "$ROOT/build-log.txt"
      printf '\n===== end SideBotAgent.dylib =====\n' >> "$ROOT/build-log.txt"
      echo "agent dylib: $candidate"
      break
    fi
  done
fi

printf 'ipa: %s\nbytes: %s\nsha256: %s\napp: %s\n' "$IPA" "$(stat -f%z "$IPA")" \
  "$(shasum -a 256 "$IPA" | cut -d' ' -f1)" "$(du -sh "$APP" | cut -f1)"
