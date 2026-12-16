#!/usr/bin/env python3
"""Embed the Kernarium Android runtime frameworks into a staged SideBot.app.

The app does not link them: `kernarium_runtime_loader_select()` finds the single
`KRuntime_Android_*_4K.framework` under `Contents/Frameworks` (the bundle's
private frameworks directory) and `dlopen`s it, so the frameworks are bundled
resources that dyld only opens when the Android screen starts. That is what
keeps the app's own deployment target (iOS 17) intact: on iOS < 26 the load
fails with a clear diagnostic instead of the app refusing to launch.

Run it on the staged `.app` before `codesign` signs it (in SideBot's
`scripts/package-ipa.sh`, right after `ditto` and before the inside-out signing
loop). With `--sign` it also signs on macOS, inside out, and verifies.

    embed_kernarium_into_app.py --app build/ipa-stage/Payload/SideBot.app
    embed_kernarium_into_app.py --app build/ipa-stage/Payload/SideBot.app --sign
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import struct
import subprocess
import sys

FRAMEWORKS = (
    "KRuntime_Android_6_18_4K",
    "UmlArm64Aot",
    "KosmicKrisp",
    "MesaGallium",
    "MesaEGL",
)
RUNTIME_PREFIX = "KRuntime_Android_"
RUNTIME_SUFFIX = "_4K.framework"


def major_minor(version):
    parts = (version or "0.0.0").split(".")
    return tuple(int(p) for p in (parts + ["0", "0"])[:2])


def macho_minos(path):
    with open(path, "rb") as f:
        head = f.read(1 << 16)
    if struct.unpack("<I", head[:4])[0] != 0xFEEDFACF:
        return None, None
    cputype = struct.unpack("<i", head[4:8])[0]
    ncmds = struct.unpack("<I", head[16:20])[0]
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", head[off:off + 8])
        if cmd == 0x32:
            _, minos, _ = struct.unpack("<III", head[off + 8:off + 20])
            return cputype, "%d.%d.%d" % ((minos >> 16) & 0xFFFF, (minos >> 8) & 0xFF, minos & 0xFF)
        off += cmdsize
    return cputype, None


def tree_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for name in files:
            total += os.path.getsize(os.path.join(root, name))
    return total


def embed(app, source_dir, report_path=None, sign=False):
    frameworks_dir = os.path.join(app, "Frameworks")
    os.makedirs(frameworks_dir, exist_ok=True)
    added = 0
    for framework in FRAMEWORKS:
        src = os.path.join(source_dir, framework + ".framework")
        if not os.path.isdir(src):
            raise SystemExit("missing %s" % src)
        dst = os.path.join(frameworks_dir, framework + ".framework")
        if os.path.isdir(dst):
            shutil.rmtree(dst)
        shutil.copytree(src, dst, symlinks=True)
        added += tree_bytes(dst)
        print("embedded %-24s %8.1f MiB" % (framework, tree_bytes(dst) / 1048576.0))

    problems = verify(app)
    if sign:
        print("== codesign (inside out) ==")
        for framework in FRAMEWORKS:
            path = os.path.join(frameworks_dir, framework + ".framework")
            subprocess.run(["codesign", "-f", "-s", "-", "--timestamp=none", path], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        print("codesign: ok")
    if report_path:
        with open(report_path, "w") as f:
            json.dump({"app": app, "frameworks": list(FRAMEWORKS), "added_bytes": added,
                       "problems": problems}, f, indent=2)
            f.write("\n")
    print("added %.1f MiB to %s" % (added / 1048576.0, app))
    if problems:
        print("PROBLEMS:", file=sys.stderr)
        for problem in problems:
            print("  - " + problem, file=sys.stderr)
        return 1
    return 0


def verify(app):
    problems = []
    frameworks_dir = os.path.join(app, "Frameworks")
    matches = [n for n in os.listdir(frameworks_dir)
               if n.startswith(RUNTIME_PREFIX) and n.endswith(RUNTIME_SUFFIX)] \
        if os.path.isdir(frameworks_dir) else []
    if len(matches) != 1:
        problems.append("expected one %s*%s under Frameworks, found %d"
                        % (RUNTIME_PREFIX, RUNTIME_SUFFIX, len(matches)))
    for framework in FRAMEWORKS:
        fw_dir = os.path.join(frameworks_dir, framework + ".framework")
        info_path = os.path.join(fw_dir, "Info.plist")
        exe_path = os.path.join(fw_dir, framework)
        if not os.path.isfile(info_path) or not os.path.isfile(exe_path):
            problems.append("%s.framework is incomplete" % framework)
            continue
        with open(info_path, "rb") as f:
            info = plistlib.load(f)
        cputype, minos = macho_minos(exe_path)
        if cputype != 0x0100000C:
            problems.append("%s is not an arm64 Mach-O" % framework)
        if major_minor(minos) != (26, 0) or major_minor(info.get("MinimumOSVersion")) != (26, 0):
            problems.append("%s: minimum iOS %s / Mach-O %s, expected 26.0"
                            % (framework, info.get("MinimumOSVersion"), minos))
        if not os.path.isfile(os.path.join(fw_dir, "PrivacyInfo.xcprivacy")):
            problems.append("%s carries no PrivacyInfo.xcprivacy" % framework)

    app_info = os.path.join(app, "Info.plist")
    if os.path.isfile(app_info):
        with open(app_info, "rb") as f:
            info = plistlib.load(f)
        if not info.get("NSLocalNetworkUsageDescription"):
            problems.append("the app's Info.plist has no NSLocalNetworkUsageDescription "
                            "(the guest's user network talks to the local network)")
        if "audio" not in (info.get("UIBackgroundModes") or []):
            problems.append("the app's Info.plist does not keep the audio background mode")
        if "metal" not in (info.get("UIRequiredDeviceCapabilities") or []):
            problems.append("the app's Info.plist does not list the metal device capability")
    return problems


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--app", required=True, help="staged Payload/SideBot.app")
    ap.add_argument("--frameworks", default="frameworks/Frameworks",
                    help="directory holding the five .framework bundles")
    ap.add_argument("--report", help="write a JSON report here")
    ap.add_argument("--sign", action="store_true", help="codesign inside out (macOS only)")
    ap.add_argument("--verify-only", action="store_true", help="check an already embedded app")
    args = ap.parse_args()
    if not os.path.isdir(args.app):
        raise SystemExit("%s is not a directory" % args.app)
    if args.verify_only:
        problems = verify(args.app)
        for problem in problems:
            print("  - " + problem, file=sys.stderr)
        print("verify: %s" % ("ok" if not problems else "failed"))
        return 0 if not problems else 1
    return embed(args.app, args.frameworks, args.report, args.sign)


if __name__ == "__main__":
    raise SystemExit(main())
