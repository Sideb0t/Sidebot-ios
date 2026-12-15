#!/usr/bin/env python3
"""Install Alpine packages into a rootfs tree without running apk.

The CI runner is macOS: it has no aarch64 Linux kernel and no apk, so `apk add` cannot run there.
An .apk is a gzipped tar with the package's files plus .PKGINFO, so this resolves the dependency
graph from the repository indexes and unpacks the archives directly into the root tree. The
post-install scripts are skipped — they configure services, which this guest does not boot.

usage: alpine-packages.py <rootfs-dir> <packages...>
env:   ALPINE_BRANCH (v3.21), ALPINE_ARCH (aarch64), ALPINE_MIRROR
"""
import gzip
import io
import os
import re
import sys
import tarfile
import urllib.request

BRANCH = os.environ.get("ALPINE_BRANCH", "v3.21")
ARCH = os.environ.get("ALPINE_ARCH", "aarch64")
MIRROR = os.environ.get("ALPINE_MIRROR", "https://dl-cdn.alpinelinux.org/alpine")
REPOS = ["main", "community"]


def fetch(url: str) -> bytes:
    for attempt in range(3):
        try:
            with urllib.request.urlopen(url, timeout=60) as response:
                return response.read()
        except Exception as error:  # noqa: BLE001 - retried, then reported
            if attempt == 2:
                raise
            print(f"  retry {url}: {error}", file=sys.stderr)
    raise RuntimeError(url)


def index_for(repo: str) -> dict:
    url = f"{MIRROR}/{BRANCH}/{repo}/{ARCH}/APKINDEX.tar.gz"
    print(f"== index {url}")
    raw = fetch(url)
    packages = {}
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:gz") as tar:
        member = tar.extractfile("APKINDEX")
        if member is None:
            return packages
        text = member.read().decode("utf-8", "replace")
    for block in text.split("\n\n"):
        record = {}
        for line in block.splitlines():
            if len(line) > 2 and line[1] == ":":
                record.setdefault(line[0], []).append(line[2:])
        if "P" not in record:
            continue
        record["repo"] = repo
        packages.setdefault(record["P"][0], []).append(record)
    return packages


def version_key(version: str):
    return [int(part) if part.isdigit() else part
            for part in re.split(r"[.\-]", version)]


def best(candidates):
    return sorted(candidates, key=lambda r: version_key(r.get("V", ["0"])[0]))[-1]


def provides_map(packages: dict) -> dict:
    provided = {}
    for name, records in packages.items():
        for record in records:
            for entry in " ".join(record.get("p", [])).split():
                token = entry.split("=")[0]
                provided.setdefault(token, []).append(record)
    return provided


def parse_dep(token: str):
    token = token.strip()
    if not token or token.startswith("!"):
        return None
    match = re.match(r"^([^<>=~]+)([<>=~]+)(.+)$", token)
    if match:
        return match.group(1), match.group(2), match.group(3)
    return token, None, None


def satisfies(record, operator, wanted) -> bool:
    if operator is None:
        return True
    actual = record.get("V", ["0"])[0]
    a, b = version_key(actual), version_key(wanted)
    if operator.startswith(">"):
        return a > b
    if operator.startswith("<"):
        return a < b
    if operator.startswith("="):
        return a == b
    return True


def resolve(names, packages, provided, installed, order, missing):
    for name in names:
        parsed = parse_dep(name)
        if parsed is None:
            continue
        dep, operator, wanted = parsed
        if dep in installed:
            continue
        candidates = packages.get(dep)
        if not candidates:
            candidates = provided.get(dep, [])
        candidates = [r for r in candidates if satisfies(r, operator, wanted)]
        if not candidates:
            missing.add(dep)
            continue
        record = best(candidates)
        if record["P"][0] in installed:
            continue
        installed.add(record["P"][0])
        for entry in record.get("D", []):
            resolve(entry.split(), packages, provided, installed, order, missing)
        order.append(record)


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    rootfs = sys.argv[1]
    wanted = sys.argv[2:]
    packages, provided = {}, {}
    for repo in REPOS:
        packages.update({k: v for k, v in index_for(repo).items() if k not in packages})
    provided = provides_map(packages)

    installed, order, missing = set(), [], set()
    resolve(wanted, packages, provided, installed, order, missing)
    print(f"== {len(order)} packages, missing: {sorted(missing) or 'none'}")

    for record in order:
        name = record["P"][0]
        version = record.get("V", ["0"])[0]
        url = f"{MIRROR}/{BRANCH}/{record['repo']}/{ARCH}/{name}-{version}.apk"
        data = fetch(url)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
            # Directories and files first, links last: an absolute symlink such as /bin/sh → /bin/busybox
            # would otherwise make a later write follow it out of the root (macOS then answers EROFS).
            members = [m for m in tar.getmembers() if not m.name.startswith(".SIGN.")
                       and m.name not in (".PKGINFO",)]
            dirs = [m for m in members if m.isdir()]
            files = [m for m in members if m.isfile()]
            links = [m for m in members if m.issym()]
            hard = [m for m in members if m.islnk()]

            for m in dirs:
                path = os.path.join(rootfs, m.name)
                os.makedirs(path, exist_ok=True)
                os.chmod(path, (m.mode & 0o777) | 0o700)

            for m in files:
                path = os.path.join(rootfs, m.name)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                if os.path.lexists(path):
                    os.unlink(path)
                source = tar.extractfile(m)
                if source is None:
                    continue
                with open(path, "wb") as out:
                    out.write(source.read())
                os.chmod(path, m.mode & 0o777)

            for m in links:
                path = os.path.join(rootfs, m.name)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                if os.path.lexists(path):
                    os.unlink(path)
                os.symlink(m.linkname, path)

            for m in hard:
                path = os.path.join(rootfs, m.name)
                target = os.path.join(rootfs, m.linkname)
                if os.path.exists(target) and not os.path.lexists(path):
                    os.makedirs(os.path.dirname(path), exist_ok=True)
                    os.link(target, path)
        print(f"   {name}-{version}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
