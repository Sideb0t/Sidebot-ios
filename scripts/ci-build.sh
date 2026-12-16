#!/usr/bin/env bash
# The whole CI build, so the workflow file itself rarely needs edits (the GitHub App that pushes this repo may not
# have the `workflows` permission). Runs on a macOS runner with Xcode installed.
#
# Outputs: SideBot.ipa, SideBotAgent.dylib, build-log.txt, agent-build-log.txt
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== Xcode =="
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-version

if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi
xcodegen --version

echo "== OpenSSL for ZSign =="
./scripts/fetch-lc-deps.sh

echo "== Project =="
xcodegen generate

echo "== Swift packages =="
set -o pipefail
xcodebuild -project SideBot.xcodeproj -scheme SideBot -resolvePackageDependencies 2>&1 | tail -20

echo "== Archive SideBot (unsigned) =="
xcodebuild -project SideBot.xcodeproj -scheme SideBot \
  -configuration Release -sdk iphoneos -destination generic/platform=iOS \
  -derivedDataPath build/DerivedData \
  -archivePath build/SideBot.xcarchive \
  archive CODE_SIGNING_ALLOWED=NO 2>&1 | tee build-log.txt | tail -80

echo "== Kernarium Android runtime =="
# The Android runtime is bundled, not linked (scripts/kernarium-embed.py); fetch the pinned bundle now so
# package-ipa.sh can copy it into the app before signing it.
./scripts/ci-kernarium-fetch.sh

echo "== Package IPA =="
./scripts/package-ipa.sh build/SideBot.xcarchive SideBot.ipa

echo "== SideBotAgent.dylib =="
# The archive already builds the dylib (target SideBotAgent is part of the app scheme with link:false), and
# package-ipa.sh copies it out of the archive products into a fallback in build-log.txt. The separate
# `xcodebuild -target` here used to rebuild it from scratch and was the step that failed CI while the dylib
# itself was fine, so it is only a fallback now.
if [ ! -f SideBotAgent.dylib ]; then
  cp build/DerivedData/Build/Products/Release-iphoneos/SideBotAgent.dylib SideBotAgent.dylib 2>/dev/null || \
  cp build/DerivedData/Build/Intermediates.noindex/ArchiveIntermediates/SideBot/BuildProductsPath/Release-iphoneos/SideBotAgent.dylib SideBotAgent.dylib 2>/dev/null || \
  xcodebuild -project SideBot.xcodeproj -target SideBotAgent \
    -configuration Release -sdk iphoneos \
    -derivedDataPath build/AgentDerived \
    build CODE_SIGNING_ALLOWED=NO 2>&1 | tee agent-build-log.txt | tail -40
fi
if [ ! -f SideBotAgent.dylib ] && [ -f build/AgentDerived/Build/Products/Release-iphoneos/SideBotAgent.dylib ]; then
  cp build/AgentDerived/Build/Products/Release-iphoneos/SideBotAgent.dylib SideBotAgent.dylib
fi
[ -f SideBotAgent.dylib ] || { echo "SideBotAgent.dylib was not produced by the archive"; exit 1; }
codesign -f -s - --timestamp=none SideBotAgent.dylib
file SideBotAgent.dylib

echo "== Verify IPA layout =="
unzip -l SideBot.ipa | grep -E 'Payload/SideBot.app/(SideBot|Info.plist)$'
unzip -l SideBot.ipa | grep 'PlugIns/LiveProcess.appex/LiveProcess$'
unzip -l SideBot.ipa | grep 'PlugIns/SideBotActivity.appex/SideBotActivity$'
unzip -l SideBot.ipa | grep 'Frameworks/LiveContainerShared.framework/LiveContainerShared$'
unzip -l SideBot.ipa | grep 'Frameworks/ZSign.dylib$'
rm -rf verify && mkdir verify && ditto -x -k SideBot.ipa verify
file verify/Payload/SideBot.app/SideBot
file verify/Payload/SideBot.app/PlugIns/LiveProcess.appex/LiveProcess
/usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' verify/Payload/SideBot.app/Info.plist
/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' verify/Payload/SideBot.app/Info.plist
/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' verify/Payload/SideBot.app/PlugIns/LiveProcess.appex/Info.plist
/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' verify/Payload/SideBot.app/PlugIns/SideBotActivity.appex/Info.plist

echo "== Verify the in-process sideloader is in the app binary =="
# scripts/fetch-sideloader.sh already refused to hand over a stub; this checks the linked product itself, which is
# what the phone runs. The stub's answer is a string in its object file, so its absence is what proves the Rust
# library is inside; `grep -a` reads the Mach-O as bytes and sees the string constants and the symbol table.
if grep -a -q -F 'the sideloader is not in this build' verify/Payload/SideBot.app/SideBot; then
  echo "the SideBot binary carries the sideloader stub" >&2
  exit 1
fi
if ! grep -a -q -F '/PublicStaging' verify/Payload/SideBot.app/SideBot; then
  echo "the in-process sideloader (install.rs) is not in the SideBot binary" >&2
  exit 1
fi
if ! grep -a -q -F 'sideloader_check_connection' verify/Payload/SideBot.app/SideBot; then
  echo "sideloader_check_connection is not in the SideBot binary" >&2
  exit 1
fi
echo "sideloader: Rust build is linked (no stub text, /PublicStaging and the C surface present)"

echo "== Done =="
ls -l SideBot.ipa SideBotAgent.dylib
