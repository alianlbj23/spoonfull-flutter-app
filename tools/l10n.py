#!/usr/bin/env python3
"""多語翻譯表的工具。

  python3 tools/l10n.py extract   掃 lib/ 裡所有 tr('…') 的原文,寫到 l10n/keys.json
  python3 tools/l10n.py build     l10n/<語言>.json → lib/l10n/translations.g.dart
  python3 tools/l10n.py check     每個語言都要翻到每一句、佔位符 {名稱} 要一致;有問題回 1

原文 (繁體中文) 就是鍵。l10n/<語言>.json 是 {"原文": "譯文"} 的物件。
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
L10N = ROOT / "l10n"
LANGS = ["en", "id", "fil", "vi", "th"]
OUT = ROOT / "lib" / "l10n" / "translations.g.dart"

# tr( 後面接一個單引號或雙引號的字串常值 (可含跳脫字元)。
CALL = re.compile(r"""(?<![\w.])tr\(\s*(?:'((?:[^'\\\n]|\\.)*)'|"((?:[^"\\\n]|\\.)*)")""")
PLACEHOLDER = re.compile(r"\{(\w+)\}")
ESCAPES = {"n": "\n", "t": "\t", "'": "'", '"': '"', "\\": "\\", "$": "$"}


def unescape(s: str) -> str:
    return re.sub(r"\\(.)", lambda m: ESCAPES.get(m[1], m[1]), s)


def extract() -> list[str]:
    keys: dict[str, None] = {}
    for path in sorted((ROOT / "lib").rglob("*.dart")):
        if path.name.endswith(".g.dart"):
            continue
        for m in CALL.finditer(path.read_text(encoding="utf-8")):
            keys.setdefault(unescape(m[1] if m[1] is not None else m[2]))
    return list(keys)


def load(lang: str) -> dict[str, str]:
    path = L10N / f"{lang}.json"
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}


def dart(s: str) -> str:
    out = s.replace("\\", "\\\\").replace("'", "\\'").replace("$", "\\$")
    return "'" + out.replace("\n", "\\n").replace("\t", "\\t") + "'"


def build() -> None:
    keys = extract()
    lines = [
        "// 由 tools/l10n.py 產生,不要手改。翻譯在 l10n/<語言>.json。",
        "// dart format off",
        "",
        "const Map<String, Map<String, String>> translations = {",
    ]
    for lang in LANGS:
        table = load(lang)
        lines.append(f"  '{lang}': {{")
        for key in keys:
            if table.get(key):
                lines.append(f"    {dart(key)}: {dart(table[key])},")
        lines.append("  },")
    lines.append("};")
    OUT.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"{OUT.relative_to(ROOT)}: {len(keys)} keys x {len(LANGS)} languages")


def check() -> int:
    keys = extract()
    bad = 0
    for lang in LANGS:
        table = load(lang)
        missing = [k for k in keys if not table.get(k)]
        wrong = [
            k for k in keys
            if table.get(k) and sorted(PLACEHOLDER.findall(k)) != sorted(PLACEHOLDER.findall(table[k]))
        ]
        unused = [k for k in table if k not in keys]
        print(f"{lang}: {len(keys) - len(missing)}/{len(keys)} translated, "
              f"{len(wrong)} placeholder mismatches, {len(unused)} unused")
        for k in missing[:20]:
            print(f"  missing: {k!r}")
        for k in wrong:
            print(f"  placeholders: {k!r} -> {table[k]!r}")
        bad += len(missing) + len(wrong)
    return 1 if bad else 0


def main() -> int:
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "extract":
        L10N.mkdir(exist_ok=True)
        keys = extract()
        (L10N / "keys.json").write_text(
            json.dumps(keys, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        print(f"l10n/keys.json: {len(keys)} keys")
        return 0
    if cmd == "build":
        build()
        return 0
    if cmd == "check":
        return check()
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
