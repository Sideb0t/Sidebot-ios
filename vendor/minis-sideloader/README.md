# minis-sideloader

Власний підписувач і встановлювач IPA для iPhone, який працює **на самому iPhone**
у [Open Minis](https://apps.apple.com/app/open-minis/id6751459424) — без
комп'ютера, без платного сертифіката і без SideInstaller.

`~/.sideloader/bin/sideloader App.ipa` — підписує будь-який `.ipa` твоїм Apple
Account і ставить його на цей iPhone через LocalDevVPN.

Під капотом те саме, що робить SideInstaller і `siboot`: `idevice` (RPPairing,
CDTunnel, software TCP stack, RSD, AFC, `installation_proxy`) та `isideload`
(вхід в Apple Account, портал розробника, підпис). Від `siboot` відрізняється
тим, що це **не** інсталятор SideInstaller: він бере будь-який IPA, який йому
дали, і нічого не завантажує без прохання.

## Що потрібно

- iOS 27 або новіше, Developer Mode увімкнений.
- Wi-Fi і застосунок **LocalDevVPN** (App Store) з підключеним VPN: він повертає
  адресу `10.7.0.1` на сам iPhone, тому тунель іде на власний пристрій.
- Файл спарювання. З iOS 27 iPhone спаровується тільки з хостом, який сам
  знайшов через `_remotepairing-pairable-host._tcp`. Такий хост — це сам
  `sideloader pair` (**Open Minis 1.16+**, у ньому є міст `minis-bonjour`):

  ```sh
  sideloader pair        # або sidebot-pair
  ```

  Він публікує в Параметрах «Pair with SideBot», приймає підключення з
  Settings › Privacy & Security › Developer Mode, показує 6-значний код і
  зберігає `rp_pairing_file.plist` у `~/.sidebot` (і туди, куди скаже `--out`).
  Поки чекає, тримай Minis на екрані: у фоні iOS прибирає оголошення, і
  `sideloader` повертає його, щойно Minis знову спереду.

  Старий шлях через **rootshell** (App Store, програма `siboot-pair`) теж
  працює, якщо файл уже є або Minis старіший. У rootshell, по одному рядку:

  ```sh
  curl -fsSLO https://raw.githubusercontent.com/FrizzleM/siboot/main/rootshell/bin/siboot-pair.wasm
  ifconfig en0 > ifconfig.txt
  ./siboot-pair.wasm
  ```

## Встановлення

Артефакт з GitHub Actions: `sidebot-minis-aarch64-unknown-linux-musl.tar.gz` —
два статичні aarch64-бінарники (`sideloader-aarch64`, `sidebot-pair-aarch64`),
саме те, що запускає Alpine/iSH у Minis.

У Minis, в терміналі:

```sh
mkdir -p ~/.sideloader/bin
cd ~/.sideloader/bin
# завантажити архів зі сторінки релізу або з artifacts останнього run
tar xzf sidebot-minis-aarch64-unknown-linux-musl.tar.gz
mv sideloader-aarch64 sideloader
mv sidebot-pair-aarch64 sidebot-pair
chmod +x sideloader sidebot-pair
./sideloader --version
```

## Використання

```sh
sideloader pair                         # спарувати цей iPhone із собою → «Pair with SideBot»
sideloader App.ipa                      # підписати й поставити
sideloader https://…/App.ipa            # те саме, але спершу завантажити
sideloader sideinstaller                # скорочення: SideInstaller з релізу
sideloader check                        # чи готові VPN, iPhone та інтернет
sideloader connect                      # тільки спарювання й тунель
sidebot-pair                            # те саме, що `sideloader pair`, окремим бінарником
```

`sideloader pair` приймає ще `--out PATH` (друга копія файлу: файл або тека),
`--pairing-file PATH` (узяти особу хоста з цього файлу), `--name`,
`--model`, `--port`, `--timeout SECS`, `--no-advertise` і `--no-keepalive`
(`sidebot-pair --help`).

Корисні опції:

| Опція | Що робить |
| --- | --- |
| `--ipa PATH\|URL` | те саме, що перший аргумент |
| `--apple-id EMAIL` | Apple Account (інакше `SIDELOADER_APPLE_ID`, `SIBOOT_APPLE_ID`, або запитає) |
| `--team TEAMID` | яка команда розробника підписує, якщо їх кілька |
| `--revoke SERIAL` | який сертифікат відкликати, коли акаунт уже на ліміті Apple |
| `--yes` | не перепитувати перед відкликанням |
| `--anisette URL` | тільки цей anisette-сервер |
| `--device-ip`, `--port` | адреса RPPairing (типово `10.7.0.1:49152`) |
| `--pairing-file` | свій файл спарювання (типово `~/.sideloader/rp_pairing_file.plist`, а якщо його немає — `~/.siboot/rp_pairing_file.plist`) |
| `--home DIR` | робоча тека (типово `~/.sideloader`) |
| `-v`, `--verbose` | показати помилки протоколу й бібліотек |
| `--plain` | по одному машинному рядку на подію (`OK signed X as Y`, `OK X installed (bundle)`) — для бота |

Пароль ніколи не зберігається і не потрапляє в лог: він іде тільки до Apple як
SRP-доказ. Токен розробника й ключ підпису лежать у `~/.sideloader/isideload`,
тому другий запуск уже не питає пароль, поки токен живий.

## Запуск без людини (бот, скрипт)

Усе, що програма питає, читається зі stdin по одному рядку в такому порядку:
Apple ID, пароль, код двофакторної перевірки, код передачі з rootshell. Тому
бот може просто подати рядки на вхід і розібрати вивід:

```sh
printf '%s\n' "$APPLE_ID" "$PASSWORD" "$CODE_2FA" "$TRANSFER_CODE" |
  sideloader App.ipa --apple-id "$APPLE_ID"
```

Змінні середовища: `SIDELOADER_APPLE_ID`, `SIDELOADER_PASSWORD`,
`SIDELOADER_TEAM`, `SIDELOADER_HOME`, а також `SIBOOT_APPLE_ID` і
`SIBOOT_PASSWORD` — щоб уже налаштована інтеграція з `siboot` працювала без
переписування.

Коди виходу: `0` — успіх, `1` — помилка (з поясненням у виводі), `2` —
неправильні аргументи.

## Збірка

Локально (Linux або WSL, потрібні Rust, Zig і CMake):

```sh
rustup target add aarch64-unknown-linux-musl
export ZIG=/шлях/до/zig
export ZIG_CC_TARGET=aarch64-linux-musl
export CC_aarch64_unknown_linux_musl="$PWD/scripts/zig-cc"
export CXX_aarch64_unknown_linux_musl="$PWD/scripts/zig-cxx"
export AR_aarch64_unknown_linux_musl="$PWD/scripts/zig-ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$PWD/scripts/rust-lld-ld"
cargo build --release --locked --target aarch64-unknown-linux-musl
```

Те саме робить `.github/workflows/build.yml` на `ubuntu-latest` і викладає
`tar.gz` як artifact (а на тег `v*` — у реліз).

> У цьому репозиторії той самий файл лежить як `ci/github-workflow-build.yml`:
> GitHub App, яким керує Pickle, не має права писати в `.github/workflows`, і
> пуш такого файлу відхиляється. Щоб увімкнути CI, перейменуй його в
> `.github/workflows/build.yml` (у вебі GitHub: Add file → Create new file,
> вставити вміст) — або дай застосунку право `Workflows`, і тоді файл покладу
> туди я.

`vendor/` — це текучі копії `idevice`, `isideload` і `apple-codesign-quick` з
[FrizzleM/SideInstaller](https://github.com/FrizzleM/SideInstaller) (там їхні
виправлення: OPACK back-references, підпис розширень у `Extensions/`,
`fs-storage` замість keyring). Тому репозиторій збирається сам, без клонування
сусідніх тек.

## Ліцензія

MIT. Код `idevice`, `isideload`, `apple-codesign-quick` — під їхніми MIT
ліцензіями, див. `vendor/*/LICENSE*`.
