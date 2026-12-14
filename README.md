# SideBot iOS

A native SideBot host for iPhone: the SideBot web UI in a `WKWebView`, and a built-in
[LiveContainer](https://github.com/LiveContainer/LiveContainer) runtime (`LiveProcess` extension) so imported `.ipa`
files are signed with your certificate and run **inside this app** — no separate `LiveContainer.app`.

Built by GitHub Actions (`.github/workflows/build-ipa.yml`) into an unsigned `SideBot.ipa` that SideStore or
AltStore Classic re-signs on install.

## What it does

The bottom bar is five native tabs:

1. **SideBot** — the project's own `sidebot.html` on the whole screen (`Resources/WebUI`, unmodified, with its
   icons), served by the app's own backend on `http://127.0.0.1:8080` so its absolute icon and config paths
   resolve. No address bar, no back/forward buttons, no second tab bar. Falls back to the bundled file.
2. **Контейнер** — import an `.ipa`, sign it with your `.p12` (ZSign, in-process), launch it in the
   `LiveProcess` extension (`com.apple.ar.viewer`) with a **Запуск + JIT** button, import `.apk`, or remove an
   app; guest data containers are kept. Its toolbar opens the App Store page, the Android/APK module and settings.
3. **App Store** — `appstore.html`: search, download and the version history, against the same local backend.
4. **Автоклікер** — `agent.html`: the AI agent and the tap scenarios.
5. **Linux** — Kernarium: a console over a real rootfs in `Documents/Kernarium`, the memory and background
   state, and a one-tap local backend. A second tap on the active tab flips it to **Andarium** (Android: the
   WebView capability probe, the host address for the LineageOS images and the APK module) and back; the tab
   takes the name and icon of what is on screen. The same rule applies to the first tab: a second tap on **SideBot**
   opens **Side by Side** (`sidebyside.html`) and back.

There is **one panel at the bottom at a time**. The global bar shows the five tabs while you choose one; picking a
tab folds it away so the section is alone at the bottom (sidebot.html's own Новини / Джерела / Огляд / Мої додатки /
Налаштування), and the small handle in the same place brings the global bar back. The gear in the header opens the
native settings from anywhere.

Linux engines, in order of what is actually linked: **SwiptermKit** (64-bit ARM64 VMM, GPL-3.0) is vendored by
`scripts/fetch-swipterm.sh` and linked when the download succeeds — the console reports whether a root image is
installed. **iSH-ARM64** (`scripts/fetch-ish.sh`, `ISH_BUILD=1`) builds a real aarch64 kernel that needs no JIT;
until then the console is a user-mode shell over the app's own file system and says so. The Alpine rootfs is packed
by `scripts/fetch-alpine-rootfs.sh`.

The gear in the header opens the native settings from every tab — background, notifications, `.p12`, LocalDev.

- **Local backend** — `LocalBotServer`, a native HTTP server on `127.0.0.1:8080`: the pages above, the
  `/miniapp-api` endpoints they call (`state`, `status`, `action`, `botlog`), `/appicon/<bundle>.png`, and
  cross-origin isolation headers for a WebAssembly guest. No Minis, no sidehost, no network needed.
- **Kernarium** — user-mode Linux environment: real files, `ls/cat/cp/mv/df/free/ps` over them, the app's real
  memory numbers, and an honest package matrix (`curl` and `git` run natively; `python3`, `ffmpeg`, `rclone`
  need a guest kernel with JIT). The mainline 6.18 kernel is the target, not a claim: `status` says so.
- **LocalDev without a VPN** — `NSBonjourServices` (`_apple-mobdev2._tcp`, `_remotepairing._tcp`,
  `_remotepairing-pairable-host._tcp`, `_http._tcp`) plus an `NWBrowser` screen and the device's own addresses;
  the loopback backend is probed directly.
- **Keep-alive (all three background modes declared)** — `UIBackgroundModes: audio, location, fetch`: silent
  looping audio, background location, `fetch`; switches in Settings.
- **Notifications** — `UNUserNotificationCenter` registration at launch; local notifications for a guest that
  started, the keep-alive mode and the local backend.
- **Live Activity / Dynamic Island** and **widgets** — certificate days, running guest, keep-alive mode.
- **Shortcuts (App Intents)** — refresh all apps, launch a guest (optional JIT), set keep-alive, check the
  certificate, install an `.ipa` from a URL, import a `.p12`.
- **URL scheme `sidebot://`** — see below.
- **JS bridge** — `window.webkit.messageHandlers.sidebot` from the page, `window.sidebotReceive(state)` back.

## URL scheme

| Route | Purpose |
|---|---|
| `sidebot://install?url=<ipa>&bundle=<id>&name=<title>` | download, sign, install an `.ipa` |
| `sidebot://launch?guest=<bundle\|name>&jit=true` | launch a guest app |
| `sidebot://refresh-all` | re-sign every installed app |
| `sidebot://keep-alive?mode=audio\|location\|off` | switch the keep-alive mode |
| `sidebot://import-cert?url=<p12>&password=<pass>` | import a certificate |
| `sidebot://open?tab=sidebot\|container\|settings` | open a tab |

`onOpenURL` also accepts `file://` handoffs ("Open in SideBot") for `.ipa`, `.p12` and `.mobiledevicepairing`
(`CFBundleDocumentTypes` + `LSSupportsOpeningDocumentsInPlace`).

## JS bridge

```js
window.sidebot.keepAlive('audio');      // 'off' | 'audio' | 'location' | 'both'
window.sidebot.launch('com.example.app', true);
window.sidebot.install('https://example.com/App.ipa');
window.sidebot.refreshAll();
window.sidebot.openTab('container');
window.sidebot.onState(function (state) { console.log(state); }); // or window 'sidebot-state' event
```

## Android / APK (Husk translation layer)

`TranslationLayer/` is [Leviidev/Husk](https://github.com/Leviidev/Husk)'s `src/translation-layer/` at the
commit this was copied from (GPL-2.0-or-later, `TranslationLayer/Husk-LICENSE.txt`): the APK scanner, the ELF/Dex
readers, the JIT-memory loader, the bionic shim, the blitter and the NativeActivity host. It is compiled into the
app as a static library and reached through `husk-tl.h`:

- `husk_tl_scan` — the report the **Android / APK** tab shows for an imported `.apk` (ABIs, Dex, every arm64
  library's page layout, relocations and imports).
- `husk_tl_attempt_start` / `_frames` / `_log` / `_frame_acquire` — the experimental in-process run, shown
  full-screen with the guest's frames and touches forwarded by `husk_tl_send_touch`.

Husk's own documentation states the layer is experimental and that most apps do not open yet; the tab reports what
the scan found and shows the attempt's log rather than claiming a run succeeded.

## SideBotAgent.dylib

`AgentDylib/` builds a standalone `arm64` iOS dylib with no CydiaSubstrate: a constructor starts an HTTP server on
`127.0.0.1:8788` and puts a draggable, semi-transparent “AI” pill over the app.

| Endpoint | Purpose |
|---|---|
| `GET /` · `GET /health` | status / liveness |
| `GET /screenshot?format=png\|jpg&scale=1` | key-window snapshot (`UIGraphicsImageRenderer`) |
| `POST /tap {"x":…,"y":…}` | single tap (window points, or 0…1 fractions) |
| `POST /swipe {"x1":…,"y1":…,"x2":…,"y2":…,"duration":…}` | drag |
| `POST /button {"visible":false}` | hide/show the pill |

Touch synthesis uses UIKit's private `UITouch`/`UIEvent` plumbing (`_addTouch:forDelayedDelivery:` +
`-[UIApplication sendEvent:]`), the same in-process route TouchSynth-style tweaks use; every step is guarded and a
failure comes back as `{"ok":false,"error":…}` instead of pretending. It needs a device test, as with any private-API
input path.

## Build

```
scripts/fetch-lc-deps.sh     # pinned OpenSSL.xcframework for ZSign (sha256 checked)
xcodegen generate
xcodebuild -project SideBot.xcodeproj -scheme SideBot -configuration Release -sdk iphoneos \
  -destination generic/platform=iOS -archivePath build/SideBot.xcarchive archive CODE_SIGNING_ALLOWED=NO
scripts/package-ipa.sh build/SideBot.xcarchive SideBot.ipa
xcodebuild -project SideBot.xcodeproj -target SideBotAgent -configuration Release -sdk iphoneos \
  -derivedDataPath build/AgentDerived build CODE_SIGNING_ALLOWED=NO
cp build/AgentDerived/Build/Products/Release-iphoneos/SideBotAgent.dylib .
```

## Runtime

`vendor/LiveContainer` is LiveContainer at `f7965ef` (litehook `a7e9f59`), trimmed the same way as
[blackpaw-studio/appwright](https://github.com/blackpaw-studio/appwright) — see
`vendor/LiveContainer/PATCHES.md`. The appwright-only hooks baked into the vendored `LCBootstrap.m` (crash capture,
screenshots, agent diagnostics, guest notifications) are inert stubs in `Stubs/`.

## Known limits

- Guest apps must be signed with the **same certificate** SideBot itself is installed with, otherwise the guest
  images cannot be loaded into the extension process.
- The `JIT` flag marks the guest (`LCAppInfo.isJITNeeded`) and launches it; attaching a real JIT/debugger is still
  a separate step (StikDebug & co.), as with any sideloaded JIT enabler.
- Widget numbers need an App Group (`group.com.sidebot.ios`), which a free Apple ID cannot provision; without it the
  widget shows `—` and still opens SideBot. The Live Activity carries the live numbers without any entitlement.
- The pairing file is stored (`Documents/Pairing`) but not consumed: SideStore's XPC/iDevice support is not vendored.

## Licence

`vendor/LiveContainer` is AGPL-3.0-only (see `vendor/LiveContainer/LICENSES`); the rest of this repository is
provided as-is for personal sideloading. LiveContainer and appwright are the work of their authors.
