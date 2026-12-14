#!/bin/sh
# Pulls the finished SideBot.ipa out of a run's build-log artifact (package-ipa.sh carries it as base64 so a failed
# later step cannot lose the build) and checks the archive. usage: scripts/ci-fetch-ipa.sh <run-id> [out.ipa]
set -e
RUN=${1:?run id}
OUT=${2:-/workspace/downloads/SideBot.ipa}
DIR=/workspace/scratch/logs/$RUN
rm -rf "$DIR"
mkdir -p "$DIR"
gh run download "$RUN" -R Sideb0t/Sidebot-ios -n build-log -D "$DIR"
python3 - "$DIR/build-log.txt" "$OUT" <<'PY'
import base64, re, sys, zipfile, plistlib
log, out = sys.argv[1], sys.argv[2]
data = open(log, 'rb').read()
m = re.search(rb'===== SideBot\.ipa base64 \(fallback transport\) =====\n(.*?)\n===== end SideBot\.ipa =====', data, re.S)
if not m:
    raise SystemExit('no IPA block in build-log.txt')
raw = base64.b64decode(m.group(1))
open(out, 'wb').write(raw)
z = zipfile.ZipFile(out)
print('ipa:', out, len(raw), 'bytes, integrity', 'ok' if z.testzip() is None else 'BROKEN')
info = plistlib.loads(z.read('Payload/SideBot.app/Info.plist'))
print('bundle:', info.get('CFBundleIdentifier'), 'version:', info.get('CFBundleShortVersionString'),
      'build:', info.get('CFBundleVersion'))
print('entries:', len(z.namelist()))
PY
