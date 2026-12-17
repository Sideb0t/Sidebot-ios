#!/usr/bin/env python3
"""Keep `Sources/Shared/L10nGenerated.swift` honest for the two-argument `L10n.t(uk, en)` calls.

`L10n.t` falls back to Ukrainian for Russian and to English for German when a call carries no `ru:`/`de:` argument
and the generated table has no entry for its Ukrainian text — which is how a Russian interface ended up showing
Ukrainian. This script finds every such call and reports which of them the table does not cover.

usage:
  scripts/l10n-generate.py                 the worklist: calls whose Ukrainian text has no ru/de entry
  scripts/l10n-generate.py --write         add/refresh the entries in scripts/l10n-ru-de.json, then re-sort the table
  scripts/l10n-generate.py --check         exit 1 when anything is missing (for CI)

New entries are appended to each dictionary, not merged into its alphabetical order: the table is read by key, so
the order only matters to a reader.

`scripts/l10n-ru-de.json` is the sidecar of translations, keyed by the Ukrainian text exactly as it is written in
the call (a `\\(…)` interpolation stays as it is), each value `{"ru": …, "de": …}`. Entries already in
`L10nGenerated.swift` stay; the sidecar only adds and corrects.
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATED = os.path.join(ROOT, "Sources/Shared/L10nGenerated.swift")
SIDECAR = os.path.join(ROOT, "scripts/l10n-ru-de.json")


def calls(text):
    """Every `L10n.t(` call with its argument text, found with real string/paren awareness."""
    found = []
    for match in re.finditer(r"L10n\.t\(", text):
        i = match.end()
        depth = 1
        start = i
        in_string = False
        escaped = False
        while i < len(text) and depth:
            ch = text[i]
            if in_string:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == '"':
                    in_string = False
            else:
                if ch == '"':
                    in_string = True
                elif ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
            i += 1
        found.append((text[: match.start()].count("\n") + 1, text[start : i - 1]))
    return found


def two_argument_keys(paths):
    """(file, line, uk-key) for every call that has neither `ru:` nor `de:` and a literal Ukrainian first argument."""
    keys = []
    for path in paths:
        text = open(path, encoding="utf-8").read()
        for line, body in calls(text):
            if "ru:" in body and "de:" in body:
                continue
            match = re.match(r'\s*("(?:[^"\\]|\\.)*")', body, re.S)
            if not match:
                continue
            literal = match.group(1)
            if not re.search(r"[А-Яа-яІіЇїЄєҐґ]", literal):
                continue
            keys.append((path, line, literal[1:-1]))
    return keys


def table():
    """The generated file split where an entry has to go: (head, ru body, de body, tail)."""
    text = open(GENERATED, encoding="utf-8").read()
    ru_header = "    static let ru: [String: String] = [\n"
    de_header = "    static let de: [String: String] = [\n"
    ru_at = text.index(ru_header) + len(ru_header)
    ru_end = text.index("    ]\n", ru_at)
    de_at = text.index(de_header, ru_end) + len(de_header)
    de_end = text.index("    ]\n", de_at)
    # The tail keeps the closing bracket of the German dictionary and everything after it.
    return text[:ru_at], text[ru_at:ru_end], text[de_at:de_end], text[de_end + len("    ]\n"):]


def swift_literal(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def add_entries(ru_body, de_body, entries):
    """Append every sidecar entry that the table does not carry yet, one line each, keeping the file's shape."""
    for key, value in entries.items():
        literal = swift_literal(key)
        if literal + ":" not in ru_body:
            ru_body += "        %s: %s,\n" % (literal, swift_literal(value["ru"]))
        if literal + ":" not in de_body:
            de_body += "        %s: %s,\n" % (literal, swift_literal(value["de"]))
    return ru_body, de_body


def main(argv):
    paths = glob.glob(os.path.join(ROOT, "Sources/App/*.swift")) + glob.glob(
        os.path.join(ROOT, "Sources/Shared/*.swift")
    )
    head, ru_body, de_body, tail = table()
    keys = two_argument_keys(paths)
    generated = ru_body + de_body
    missing = [(path, line, key) for path, line, key in keys if swift_literal(key) + ":" not in generated]
    # The same key is often used by several call sites: the worklist is the distinct texts.
    distinct = sorted({key for _, _, key in missing})
    print("%d two-argument call(s), %d distinct Ukrainian text(s) without ru/de" % (len(keys), len(distinct)))
    for key in distinct[:60]:
        print("   ", key[:100])
    if len(distinct) > 60:
        print("    … and %d more" % (len(distinct) - 60))

    if "--check" in argv:
        return 1 if distinct else 0
    if "--write" not in argv:
        return 0
    if not os.path.exists(SIDECAR):
        print("no sidecar at %s — nothing to write" % SIDECAR)
        return 0
    entries = json.load(open(SIDECAR, encoding="utf-8"))
    ru_body, de_body = add_entries(ru_body, de_body, entries)
    open(GENERATED, "w", encoding="utf-8").write(
        head + ru_body + "    ]\n\n    static let de: [String: String] = [\n" + de_body + "    ]\n" + tail
    )
    print("wrote %d sidecar entr(ies) into %s" % (len(entries), os.path.relpath(GENERATED, ROOT)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
