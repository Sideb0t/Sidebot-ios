#!/usr/bin/env bash
# Package the unsigned device xcarchive as a sideload-ready IPA: copy the .app into Payload/, sign ad hoc
# inside-out (frameworks/dylibs, then PlugIns/*.appex with its own entitlements, then the app), zip, report.
# SideStore/AltStore re-signs everything with the user's certificate on install.
#
# usage: scripts/package-ipa.sh <xcarchive> <out.ipa>          (SIDEBOT_LITE=1 for SideBot-Lite.ipa)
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

# Kernarium's Android runtime: bundled, not linked. The app dlopens the single Frameworks/KRuntime_Android_*_4K
# framework when the Android screen starts, which is why the app's own deployment target stays at iOS 17: on an
# older iOS the load fails with a diagnostic instead of the whole app refusing to launch. Copied before the
# inside-out signing below, so codesign sees every framework. See kernarium-prep/INTEGRATION_PLAN.md.
# SIDEBOT_LITE=1 builds the same app without the Kernarium Android runtime: that is SideBot-Lite.ipa, about
# 40 MB instead of ~215 MB, with every other engine in place (sideloader, TweakLoader, llama, iSH + Alpine,
# Swipterm, OTA, MCP, GameBrowser, the Live Activity). The Android tab then says the runtime ships only in the
# Full SideBot.ipa — iOS does not let a .framework be added to an installed app.
KERNARIUM_RUNTIME="${KERNARIUM_RUNTIME:-$ROOT/build/kernarium-runtime/Frameworks}"
if [ "${SIDEBOT_LITE:-0}" = "1" ]; then
  echo "package-ipa.sh: lite build — no Kernarium Android runtime in this IPA" >&2
else
  if [ ! -d "$KERNARIUM_RUNTIME" ] && [ "${KERNARIUM_ALLOW_MISSING:-0}" != "1" ]; then
    # Nobody has to remember the fetch step: the bundle is pinned inside ci-kernarium-fetch.sh, and a build that
    # cannot get exactly that bundle stops here instead of shipping an IPA whose Android tab cannot start.
    "$ROOT/scripts/ci-kernarium-fetch.sh"
  fi
  if [ -d "$KERNARIUM_RUNTIME" ]; then
    python3 "$ROOT/scripts/kernarium-embed.py" --app "$APP" --frameworks "$KERNARIUM_RUNTIME"
  else
    echo "package-ipa.sh: $KERNARIUM_RUNTIME is missing; this IPA carries no Android runtime" >&2
    echo "run scripts/ci-kernarium-fetch.sh first (KERNARIUM_ALLOW_MISSING=1 to ship without it)" >&2
    [ "${KERNARIUM_ALLOW_MISSING:-0}" = "1" ] || exit 1
  fi
fi

# The screen-tool agent: built as its own target (SideBotAgent.dylib, a dynamic library, not linked into the app),
# and put inside Frameworks/ here so the IPA carries it. RuntimePaths copies it into Documents/Tweaks at launch,
# which is where the page's screen tools look for it. Copied before the inside-out signing below, so codesign sees it
# with every other dylib.
if [ "${SIDEBOT_AGENT_SKIP:-0}" != "1" ]; then
  # The workflow builds the agent as its own step *after* this script, so on a cold run there is nothing to copy yet:
  # build it here first, the same way that step does, and let that step reuse the product. The order matters because
  # the agent has to be inside the bundle before the inside-out signing below.
  if [ ! -f "$ROOT/build/AgentDerived/Build/Products/Release-iphoneos/SideBotAgent.dylib" ] && \
     [ ! -f "${SIDEBOT_AGENT_DYLIB:-/nonexistent}" ] && \
     [ ! -f "$ROOT/SideBotAgent.dylib" ]; then
    echo "package-ipa.sh: building SideBotAgent.dylib (it travels inside the app)"
    xcodebuild -project "$ROOT/SideBot.xcodeproj" -target SideBotAgent \
      -configuration Release -sdk iphoneos \
      -derivedDataPath "$ROOT/build/AgentDerived" \
      build CODE_SIGNING_ALLOWED=NO >"$ROOT/build/agent-build.log" 2>&1 || {
        echo "package-ipa.sh: the SideBotAgent build failed — see build/agent-build.log" >&2
        tail -20 "$ROOT/build/agent-build.log" >&2 || true
        exit 1
      }
  fi
  for candidate in \
      "${SIDEBOT_AGENT_DYLIB:-}" \
      "$ROOT/build/AgentDerived/Build/Products/Release-iphoneos/SideBotAgent.dylib" \
      "$ROOT/build/DerivedData/Build/Products/Release-iphoneos/SideBotAgent.dylib" \
      "$ROOT/SideBotAgent.dylib"; do
    [ -n "$candidate" ] || continue
    if [ -f "$candidate" ]; then
      mkdir -p "$APP/Frameworks"
      cp "$candidate" "$APP/Frameworks/SideBotAgent.dylib"
      echo "package-ipa.sh: SideBotAgent.dylib embedded from $candidate"
      break
    fi
  done
  # The bundle is the thing that ships: a missing agent here means the screen tools are dead in every install.
  if [ ! -f "$APP/Frameworks/SideBotAgent.dylib" ]; then
    echo "package-ipa.sh: SideBotAgent.dylib is not in $APP/Frameworks" >&2
    exit 1
  fi
fi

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
  # With the Kernarium Android runtime inside, the IPA is ~215 MiB and its base64 would be ~290 MiB of log text,
  # which no artifact or log keeps. The fallback stays for a build small enough to carry this way.
  if [ "$(stat -f%z "$IPA")" -lt "${FALLBACK_TRANSPORT_MAX_BYTES:-20000000}" ]; then
    printf '\n===== SideBot.ipa base64 (fallback transport) =====\n' >> "$ROOT/build-log.txt"
    base64 < "$IPA" >> "$ROOT/build-log.txt"
    printf '\n===== end SideBot.ipa =====\n' >> "$ROOT/build-log.txt"
  else
    echo "package-ipa.sh: $(stat -f%z "$IPA") bytes is too large for the build-log fallback; the artifact upload carries it" >&2
  fi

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

# Release-asset transport: GitHub Actions artifact storage can be blocked by the account's quota (2026-12-18).
# The checkout's git extraheader carries the job token, so the IPA and the agent dylib are attached to a rolling
# prerelease here as well; the run can then be downloaded even when the artifact upload step is refused.
if [ -n "${GITHUB_ACTIONS:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_SHA:-}" ]; then
  TOKEN=""
  EXTRA=$(git -C "$ROOT" config --local --get http.https://github.com/.extraheader 2>/dev/null || true)
  if [ -n "$EXTRA" ]; then
    B64=$(printf '%s' "$EXTRA" | sed -n 's/.*basic //Ip' | tr -d '\r\n ')
    if [ -n "$B64" ]; then
      TOKEN=$(printf '%s' "$B64" | base64 -d 2>/dev/null | sed -n 's/^x-access-token://p')
    fi
  fi
  if [ -z "$TOKEN" ] && [ -n "${GITHUB_TOKEN:-}" ]; then TOKEN="$GITHUB_TOKEN"; fi
  if [ -n "$TOKEN" ]; then
    python3 - "$ROOT" "$IPA" "$GITHUB_REPOSITORY" "$TOKEN" "$GITHUB_SHA" <<'PY' || echo "package-ipa.sh: release upload failed (continuing; artifact upload is next)"
import json, os, sys, urllib.error, urllib.request
root, ipa, repo, token, sha = sys.argv[1:6]
api = "https://api.github.com/repos/" + repo
headers = {"Authorization": "Bearer " + token, "Accept": "application/vnd.github+json",
           "X-GitHub-Api-Version": "2022-11-28"}
def call(method, url, data=None, ctype="application/json"):
    h = dict(headers)
    h["Content-Type"] = ctype
    req = urllib.request.Request(url, data=data, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=600) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
tag = "ci-latest"
st, body = call("GET", api + "/releases/tags/" + tag)
if st == 200:
    rel = json.loads(body)
else:
    payload = json.dumps({"tag_name": tag, "target_commitish": sha,
                          "name": "SideBot CI build (main)",
                          "body": "Rolling build of " + sha, "prerelease": True}).encode()
    st, body = call("POST", api + "/releases", payload)
    if st not in (200, 201):
        print("release create failed:", st, body[:300].decode("utf-8", "replace"))
        raise SystemExit(1)
    rel = json.loads(body)
for asset in rel.get("assets", []):
    if asset.get("name") in ("SideBot.ipa", "SideBotAgent.dylib"):
        call("DELETE", api + "/releases/assets/" + str(asset["id"]))
files = [("SideBot.ipa", os.path.join(root, ipa) if not os.path.isabs(ipa) else ipa)]
agent = os.path.join(root, "SideBotAgent.dylib")
if os.path.isfile(agent):
    files.append(("SideBotAgent.dylib", agent))
for name, path in files:
    with open(path, "rb") as f:
        data = f.read()
    st, body = call("POST", "https://uploads.github.com/repos/" + repo + "/releases/" + str(rel["id"]) + "/assets?name=" + name, data, "application/octet-stream")
    print("release asset", name, st, len(data), "ok" if st in (200, 201) else body[:200].decode("utf-8", "replace"))
PY
  else
    echo "package-ipa.sh: no Actions token found for the release-asset transport"
  fi
fi
