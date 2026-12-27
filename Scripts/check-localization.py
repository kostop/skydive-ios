#!/usr/bin/env python3
"""Check localization resources for parity, valid syntax, and format placeholders.

Run with no arguments to validate source `.strings` files across the app and
extensions. Pass a DerivedData directory to also validate packaged resources and
Xcode compiler-extracted `.stringsdata` keys for an iPhone Debug build.
"""
import argparse
import json
import plistlib
import re
from pathlib import Path


FORMATS = re.compile(r"%(?:([1-9][0-9]*)\$)?(?:[-+#0 ']*)(?:\d+)?(?:\.\d+)?(lld|llu|ld|lu|lf|zu|@|d|i|u|f|g|s|%)")
STRINGS_ENTRY = re.compile(
    r'^\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;\s*$'
)
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.DOTALL)
LINE_COMMENT = re.compile(r"//[^\n]*")


def unescape_strings_literal(value: str) -> str:
    out = []
    i = 0
    while i < len(value):
        ch = value[i]
        if ch == "\\" and i + 1 < len(value):
            nxt = value[i + 1]
            if nxt == "n":
                out.append("\n")
            elif nxt == "r":
                out.append("\r")
            elif nxt == "t":
                out.append("\t")
            elif nxt == '"':
                out.append('"')
            elif nxt == "\\":
                out.append("\\")
            elif nxt == "U" and i + 5 < len(value):
                hex_part = value[i + 2 : i + 6]
                out.append(chr(int(hex_part, 16)))
                i += 6
                continue
            else:
                out.append(nxt)
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def parse_strings_file(path: Path) -> dict[str, str]:
    raw = path.read_bytes()
    if raw.startswith(b"<?xml") or raw.startswith(b"bplist"):
        return plistlib.loads(raw)
    text = raw.decode("utf-8")
    # Strip /* ... */ and // ... comments outside quotes cleanly.
    cleaned = []
    i = 0
    n = len(text)
    in_string = False
    while i < n:
        ch = text[i]
        if in_string:
            cleaned.append(ch)
            if ch == "\\" and i + 1 < n:
                cleaned.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
        else:
            if ch == '"':
                in_string = True
                cleaned.append(ch)
                i += 1
            elif text.startswith("/*", i):
                end = text.find("*/", i + 2)
                if end == -1:
                    raise ValueError(f"{path}: unterminated block comment")
                i = end + 2
            elif text.startswith("//", i):
                end = text.find("\n", i + 2)
                if end == -1:
                    break
                i = end
            else:
                cleaned.append(ch)
                i += 1
    body = "".join(cleaned)
    entries: dict[str, str] = {}
    pos = 0
    length = len(body)
    pattern = re.compile(r'\s*"((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;')
    while pos < length:
        if body[pos:].strip() == "":
            break
        match = pattern.match(body, pos)
        if not match:
            snippet = body[pos : pos + 80].replace("\n", "\\n")
            raise ValueError(f"{path}: syntax error near {snippet!r}")
        key = unescape_strings_literal(match.group(1))
        val = unescape_strings_literal(match.group(2))
        if key in entries:
            raise ValueError(f"{path}: duplicate key {key!r}")
        entries[key] = val
        pos = match.end()
    return entries


def signature(text: str):
    arguments = []
    for position, kind in FORMATS.findall(text):
        if kind != "%":
            arguments.append((int(position or len(arguments) + 1), kind))
    return sorted(arguments)


def check_bundle_pair(name: str, bundle: Path, problems: list[str], required_tables: set[str]):
    en_dir = bundle / "en.lproj"
    zh_dir = bundle / "zh-Hans.lproj"
    english = {p.name for p in en_dir.glob("*.strings")} if en_dir.is_dir() else set()
    chinese = {p.name for p in zh_dir.glob("*.strings")} if zh_dir.is_dir() else set()
    # AppShortcuts.strings may exist only in zh-Hans if English uses inline phrases.
    comparable = english & chinese
    if (english - chinese) or (chinese - english - {"AppShortcuts.strings"}) or not required_tables <= chinese:
        problems.append(f"{name}: differing or absent localization tables (en={sorted(english)}, zh-Hans={sorted(chinese)})")
    tables: dict[str, dict[str, str]] = {}
    for filename in sorted(comparable):
        try:
            en = parse_strings_file(en_dir / filename)
            zh = parse_strings_file(zh_dir / filename)
        except Exception as exc:
            problems.append(f"{name}/{filename}: parse error: {exc}")
            continue
        tables[Path(filename).stem] = zh
        missing_in_zh = sorted(en.keys() - zh.keys())
        extra_in_zh = sorted(zh.keys() - en.keys())
        if missing_in_zh:
            problems.append(f"{name}/{filename}: missing in zh-Hans: {missing_in_zh[:5]} (total {len(missing_in_zh)})")
        if extra_in_zh:
            problems.append(f"{name}/{filename}: extra in zh-Hans: {extra_in_zh[:5]} (total {len(extra_in_zh)})")
        for key in sorted(en.keys() & zh.keys()):
            if not en[key] or not zh[key] or signature(en[key]) != signature(zh[key]):
                problems.append(f"{name}/{filename}: invalid translation or placeholders for {key!r}")
            if filename == "AppShortcuts.strings" and en[key].count("${applicationName}") != zh[key].count("${applicationName}"):
                problems.append(f"{name}: missing Siri applicationName token")
    for filename in sorted(chinese - english):
        try:
            zh = parse_strings_file(zh_dir / filename)
            tables[Path(filename).stem] = zh
        except Exception as exc:
            problems.append(f"{name}/{filename}: parse error: {exc}")
    return tables


def check_sources(root: Path):
    problems: list[str] = []
    for name, rel in [
        ("CellUseDemo", "Examples/CellUseDemo"),
        ("SkydiveActivity", "Examples/SkydiveActivity"),
        ("GlideTunnel", "Templates/EmbeddedTunnel"),
    ]:
        tables = check_bundle_pair(name, root / rel, problems, {"Localizable.strings", "InfoPlist.strings"})
        print(f"{name} (source): {len(tables.get('Localizable', {}))} Localizable keys")
    if problems:
        raise SystemExit("\n".join(problems))


def check_derived_data(derived_data: Path):
    app = derived_data / "Build/Products/Debug-iphoneos/CellUseDemo.app"
    targets = derived_data / "Build/Intermediates.noindex/CellUseDemo.build/Debug-iphoneos"
    problems: list[str] = []
    bundles = [
        ("CellUseDemo", app),
        ("SkydiveActivity", app / "PlugIns/SkydiveActivity.appex"),
    ]
    tunnel = app / "PlugIns/GlideTunnel.appex"
    if tunnel.is_dir():
        bundles.append(("GlideTunnel", tunnel))
    for name, bundle in bundles:
        tables = check_bundle_pair(name, bundle, problems, {"Localizable.strings", "InfoPlist.strings"})
        seen = set()
        for p in sorted((targets / f"{name}.build" / "Objects-normal/arm64").glob("*.stringsdata")):
            for table, entries in json.loads(p.read_text(encoding="utf-8")).get("tables", {}).items():
                for item in entries:
                    for key in [item["key"], *item.get("values", [])]:
                        if not key:
                            continue
                        seen.add((table, key))
                        if key not in tables.get(table, {}):
                            problems.append(f"{name}/{p.stem}/{table}: missing {key!r}")
        if name != "GlideTunnel" and not seen:
            problems.append(f"{name}: no compiler-extracted strings found; enable SWIFT_EMIT_LOC_STRINGS")
        print(f"{name}: {len(seen)} extracted, {len(tables.get('Localizable', {}))} packaged Localizable keys")
    if problems:
        raise SystemExit("\n".join(sorted(set(problems))))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("derived_data", nargs="?", type=Path, help="Optional DerivedData directory for packaged check")
    args = parser.parse_args()
    if args.derived_data is None:
        check_sources(Path(__file__).resolve().parent.parent)
    else:
        check_derived_data(args.derived_data)
