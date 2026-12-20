# SideBot iOS 2.0

A native SideBot host for iPhone: the SideBot web UI in a `WKWebView`, a built-in
[LiveContainer](https://github.com/LiveContainer/LiveContainer) runtime (`LiveProcess` extension) so imported `.ipa`
files are signed with your certificate and run **inside this app**, and the rest of what the Telegram bot used to do,
moved into the app itself — no Minis, no sidehost, no Python.

Built by GitHub Actions (`.github/workflows/build-ipa.yml`) into an unsigned `SideBot.ipa` that SideStore or
AltStore Classic re-signs on install.

## The five tabs

1. **SideBot** — the project's own `sidebot.html`, served by the app's backend on `http://127.0.0.1:8080` so its
   absolute icon and config paths resolve, with the bundle as the fallback. A second tap opens **Side by Side**
   (`sidebyside.html`), which can also drive another iPhone picked from the device sheet.
2. **Контейнер** — rebuilt 1:1 on LiveContainer's own app list (`LCAppListView` / `LCAppBanner`): tinted banner rows
   taken from each icon's colour, badge row (IPA/APK, JIT, running, notices), the ROM profile the app's data lives
   in, a `Запустити` pill, the same context menu (containers, copy the data path, run, add to the Home Screen,
   settings, uninstall), hidden apps behind Face ID, and the header's `+`, search, sort, view switch
   (banners ↔ grid) and ROM switch. `.ipa` and `.apk` live in the same list.
3. **App Store** — `appstore.html`: search, download and the version history, against the same local backend.
4. **Автоклікер** — `agent.html`: the AI agent, the Пульт (with the other-iPhone picker) and the scenarios. Its
   `AI-Агент / Пульт / Сценарії` switcher stays at the top of the page; there is no second bottom bar.
5. **Linux** — Kernarium with three panes, all at the top: **Термінал** (the console, the one-tap local server
   control, Shell/AI switch in the input bar), **AI** (engine state, the `.gguf` model manager, chat) and **Файли**
   (a real file browser: documents, container, ROM data, tweaks, `/root`, search, preview/edit text, JSON and
   plists, images, create/rename/delete, import, export, unpack `.zip`/`.deb`). A second tap flips the tab to
   **Andarium**.

## One bottom panel

There is exactly one bottom panel in the app, and it belongs to the shell, not to any tab. A long press on it (or on
its bubble) opens **Закріпити / Відкріпити**, **Згорнути в бульбашку** and **Редагувати вкладки**; the bubble is
draggable and expands on a tap; the tab editor reorders tabs, hides them and sets what a second tap on each one does
(SideBot ↔ Side by Side, Контейнер ↔ ROM-профілі, Linux ↔ Andarium). The state is saved in `UserDefaults`.

## What v2 adds

- **Autostart without the race** — `LocalBotServer` is started in `SideBotApp.init` and in `SideBotModel.init`, and
  the web tab waits for the listener's `.ready` state (with one restart and a short retry) before it loads
  `127.0.0.1:8080`, so the `file://` fallback from the live test is gone. `LocalNetworkDiscovery` browses mDNS from
  launch and the loopback address is tried first, before any VPN.
- **One-tap local server** — the same `LocalBotControl` in Settings and at the top of the Linux tab: status
  (`127.0.0.1:8080 · Працює`), start/restart, copy the address, and the MCP toggle.
- **Local MCP server** — Streamable HTTP JSON-RPC on `http://127.0.0.1:8787/mcp` (`initialize`, `tools/list`,
  `tools/call`): status, the phone's app list, the container, ROM profiles and switching, install, launch, re-sign,
  keep-alive, tab switching, the local restart and the log.
- **«Мої додатки» is the phone's list** — `DeviceAppsStore` feeds `sidebot.html` from InstallationProxy when a
  pairing client is linked, otherwise from the sideloader's `Documents/DeviceApps/apps.json` cache. The container's
  guests are never mixed in; they appear only in the Контейнер tab and as a `containerApps` count.
- **ROM profiles** — named data-container sets with their own keychain namespace number, identity, proxy and
  location; switching writes each app's `LCDataUUID` and its `LCContainerInfo.plist`. Shared `.ipa` cache, snapshots,
  export/import of a whole profile.
- **Per-app settings** — JIT and helper flags, file-picker/notification/background fixes, data folder, snapshot and
  restore, `.deb` tweak import, iPhone model, iOS version (reaching the runtime as `spoofSDKVersion`), proxy,
  location on a map, hide, Face ID lock, and the `.ipa` inspector (size, dylibs from the Mach-O load commands,
  extensions, entitlements from the profile, cutting `.appex`).
- **Tweaks** — a real `.deb` reader: `ar` container, control file, `data.tar` (gzip through zlib), tar walk, files
  written under `Documents/Tweaks/<bundle>/<package>`, dylibs copied to the shared tweak folder. Injection needs
  `TweakLoader.dylib`, and the app says whether it is there instead of implying a tweak is live.
- **Self-refresh** — signs `Documents/SideBot.ipa` with the imported certificate and hands the refreshed `.ipa` to
  the installer; without that file it says so, because re-signing the running bundle would invalidate the process.
- **Offline AI** — the Linux tab's AI pane: Apple FoundationModels when the SDK and iOS 26 are there, a `.gguf`
  manager (SmolLM2, Qwen 2.5, Llama 3.2, Gemma, own file) with progress and cancel, and an honest engine line when
  neither engine is linked.
- **Game browser** — a full-screen `WKWebView` with no chrome, Game Mode already on in the plist, and a hand-over to
  Reynard when it is installed.
- **Multitasking** — a guest in a draggable, resizable floating window with its own Back button, a quick switcher on
  a two-finger double tap, and the Web Clip profile that puts a working guest icon on the Home Screen.
- **Settings** — one language switch for UK/RU/EN/DE, the 7-day reminder (read from `embedded.mobileprovision`, so it
  also works in the widget without an App Group), import/export of `.p12`, pairing, `.mobileprovision`,
  `.mobileconfig` and a settings backup, one-tap **Копіювати лог**, the Bonjour service types (`_utm_server`,
  `_ssh`, `_sftp-ssh`, `_rfb` on top of the device ones), tailcat relay/exit/allow with a QR handshake, and the
  deep-link catalog.
- **Optional Telegram bot** — long-polls `getUpdates` over `URLSession`, answers only the configured numeric
  `OWNER_ID`, and takes its `BOT_TOKEN` from the Keychain (never from `UserDefaults`, `SideBotDiagLog` or the
  repository). Settings pick the bot language (UK/RU/DE/EN), the toggle starts/stops it (auto-start at launch when
  left on) and «Перевірити токен» calls `getMe`; inline buttons and `/start`, `/menu`, `/status`, `/apps`,
  `/refresh`, `/diag` drive the native status readouts and the real re-sign engine (`SideBotModel.refreshAll`).
- **No emoji icons** — every new icon is an SF Symbol or a drawn vector path.

## Android on the Kernarium runtime

The `Android` screen (the second face of the Linux tab, and the `JIT` pill in the header) boots a real Android 17:
the **Kernarium** runtime (`imxieyi/Kernarium`, GPL-2.0-or-later) is a mainline 6.18 Linux kernel under User-Mode
Linux with an iSH-like streaming interpreter for the guest's programs, and the accepted LineageOS 24 image runs on
top of it.

- **Bundled, never linked.** `Frameworks/KRuntime_Android_6_18_4K.framework` and the four frameworks it wants
  (`UmlArm64Aot`, `KosmicKrisp`, `MesaGallium`, `MesaEGL`) are copied into the `.app` before signing and opened with
  `dlopen` when the screen starts (`kernarium-embed.py`, `kernarium_runtime_loader_select`). They are built for
  **iOS 26**, so the app keeps its own iOS 17 floor: on an older system the screen says what is missing and nothing
  else in the app changes.
- **No JIT.** The request states the runtime's *gadget* engine (`KERNARIUM_RUNTIME_ENGINE_GADGETS`), which every
  build carries and which needs no executable memory; the JIT is only reachable through a region a debugger prepared.
  The AOT that comes with the runtime applies as long as the image is the release it was made from.
- **The image is not in the IPA.** `Android → Образ системи` downloads the 1.02 GB `lineage24-…-r39` release into
  `Documents/Android`, expands it there with a streaming untar (`SBKernariumImage.c`, nothing of that size in
  memory), and deletes the archive; the guest's own disk lives beside it and survives a new image.
- **The screen is the guest's framebuffer**: an `MTKView` the runtime draws into, touches mapped to guest pixels,
  the kernel's console under it with one-tap Copy, `sync`/`quiesce` when the app goes to the background, and the
  draggable glass «Назад» — which powers the guest off, because the run draws into that screen and ends with it.
- **The APK module stays** for `Container`-imported `.apk` files: they run in the built-in Dalvik interpreter
  (no JIT, no executable memory), which is a different path from the Android guest and is labelled as such.

## URL scheme

| Route | Purpose |
|---|---|
| `sidebot://install?url=<ipa>&bundle=<id>&name=<title>` | download, sign, install an `.ipa` |
| `sidebot://launch?guest=<bundle\|name>&jit=true` | launch a guest app |
| `sidebot://refresh-all` | re-sign every installed app |
| `sidebot://keep-alive?mode=audio\|location\|off` | switch the keep-alive mode |
| `sidebot://import-cert?url=<p12>&password=<pass>` | import a certificate |
| `sidebot://open?tab=sidebot\|container\|appstore\|autoclicker\|linux\|settings` | open a tab |
| `sidebot://local-restart` | start or restart the local server |
| `sidebot://rom?id=<profile>` | switch the container's ROM |
| `sidebot://tailcat?relay=…&exit=…&allow=…&on=1` | hand over the P2P settings (QR) |
| `sidebot://mcp?on=1` | turn the MCP server on or off |
| `sidebot://games?url=<address>` | open the game browser |

## Build

```
scripts/fetch-lc-deps.sh     # pinned OpenSSL.xcframework for ZSign (sha256 checked)
xcodegen generate
xcodebuild -project SideBot.xcodeproj -scheme SideBot -configuration Release -sdk iphoneos \
  -destination generic/platform=iOS -archivePath build/SideBot.xcarchive archive CODE_SIGNING_ALLOWED=NO
scripts/package-ipa.sh build/SideBot.xcarchive SideBot.ipa
```

`scripts/ci-workflow-fix.md` records the one workflow change that waits on a `workflows` permission (the agent
dylib step's `xcodebuild` flags); until it is applied the job ends red at that step, while `package-ipa.sh` has
already carried the finished IPA into `build-log.txt` as base64.

### The in-process sideloader

`scripts/fetch-lc-deps.sh` also builds `vendor/sideloader/libs/libsideloader_ios.a`: the C surface of
`vendor/sideloader/include/sideloader_ios.h` over `vendor/sideloader/crate`, which pulls the tunnel and install
modules of `vendor/minis-sideloader` (MIT) in with `#[path]` and links the vendored `idevice` crate. That library
is how the app reaches its own iPhone — pair-verify, the RemotePairing tunnel, RSD, AFC and installation_proxy —
without LocalDevVPN.

The build is the real one or nothing: `cargo build --release --target aarch64-apple-ios` (needs cargo and
`rustup target add aarch64-apple-ios`), and a failure fails the run. `scripts/ci-build.sh` then checks the linked
`SideBot` binary: no `the sideloader is not in this build` text, `/PublicStaging` and `sideloader_check_connection`
present. `SIDELOADER_STUB=1 scripts/fetch-sideloader.sh` writes the C stub for a local build without a Rust
toolchain.

Which address the library is given is decided in `Sources/App/SideloaderDiscovery.swift`: `10.7.0.1:49152` while
the loopback tunnel answers, then the port `_remotepairing._tcp` / `_apple-mobdev2._tcp` advertise on the local
link (resolved to `host:port` through `NWConnection`), then this phone's own Wi-Fi address with 49152, then
loopback.

### Apple ID, certificates and signing

The same library also carries the Apple half — `vendor/sideloader/crate/src/apple.rs` over the vendored
`isideload` crate (`vendor/minis-sideloader/vendor/isideload`, MIT), the one the shell sideloader signs in with:

- **Sign-in** — GrandSlam with the password and Apple's second factor through an Anisette server. The token Apple
  issues is kept in `Documents/AppleID/<email>/session.json` beside the account's signing key, so later calls reuse
  it instead of asking for a code again (Apple rate-limits full sign-ins).
- **The second factor and the rest of the questions** — a code, which way to send it, or which certificate to
  revoke — are published as JSON by `sidebot_apple_pending` and answered by `sidebot_apple_answer`, so a call can
  wait for a person. `Sources/App/AppleIDJobs.swift` turns them into the page's job statuses (`need_2fa`,
  `need_choice`, `need_revoke`) and feeds `/miniapp-api/2fa`, `/2fa-choice` and `/revoke` back in; the onboarding
  step and the profiles screen therefore need no separate path.
- **App IDs, certificates and profiles** — `sidebot_apple_app_ids` / `sidebot_apple_certificates` read the team's
  records from the developer portal, and `sidebot_apple_sign` registers the device, asks Apple for the profile and
  signs the bundle with the account's own certificate. The signed `.app` then goes to the phone through the same
  installation_proxy path as any other install.
- **ZSign's identity** — the certificate Apple holds for the account's key comes back as a `.p12` and goes into the
  app's Keychain, so container guests and re-signs use the same identity as the phone installs.

Without a connected Apple ID the app still signs with an imported `.p12` (Settings → Import `.p12`) and says so.

## Known limits, stated rather than implied

- Guest apps must be signed with the **same certificate** SideBot itself is installed with.
- A free Apple ID gives 7-day certificates and about ten App IDs a week; SideBot says so instead of hiding it.
- Revoking a certificate is offered only when Apple refuses one more, and it stops every app signed with it.
- A real JIT attach is still a separate step (StikDebug & co.); the `JIT` flag marks and launches the guest.
- Widget numbers need an App Group a free Apple ID cannot provision; the widget then reads the profile from the bundle.
- The phone's real app list is read in-process over RemotePairing; a network that filters multicast leaves no
  advertised port, and the list then falls back to the sideloader's cache.
- `tailcat-swift` is not linked: its settings, route and QR are here, the tunnel is not.
- The iPhone-model, proxy and location switches are recorded for the runtime and shown; their hooks are not part of
  the vendored LiveContainer (the iOS version does reach `spoofSDKVersion`).
- Tweak injection needs `TweakLoader.dylib`; `.deb` extraction is complete either way.
- PiP needs an `AVPlayerLayer`; a UIKit guest window cannot use it.
- The Dalvik/JNI bridge from `yui0/lunaria` is not integrated; `.apk` runs through the vendored Husk translation
  layer and reports its honest status.
- Android needs **iOS 26 and Metal 4** (A14 or newer): the bundled runtime is built for iOS 26.0, so on an older
  system that screen explains itself instead of starting. One guest per process — after a failed start the app has
  to be reopened, and the runtime says so in `Documents/Android/session.json`.
- The Android guest has no shared folder with iOS and no adb client in this build: an `.apk` is installed from
  inside Android (its own browser), while the container's `.apk` files take the Dalvik-interpreter path.

## Licence

`vendor/LiveContainer` is AGPL-3.0-only (see `vendor/LiveContainer/LICENSES`); `TranslationLayer/` is
GPL-2.0-or-later (`TranslationLayer/Husk-LICENSE.txt`); the Android runtime in `Frameworks/` and the host code for it
(`vendor/kernarium`, `Sources/App/KernariumAndroidHost.swift`, `Sources/App/KernariumDisplay.swift`,
`Sources/App/AndariumImageStore.swift`, `Sources/App/Runtime/SBKernariumImage.c`) come from
[`imxieyi/Kernarium`](https://github.com/imxieyi/Kernarium) at commit `7c5d338` and stay GPL-2.0-or-later with their
SPDX headers; the rest of this repository is provided as-is for personal sideloading. LiveContainer, Husk, Kernarium
and Reynard are the work of their authors.
