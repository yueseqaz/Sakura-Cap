#!/usr/bin/env python3
# ============================================================
# 本地化对账：翻译键与代码用键一致性校验（构建前跑，缺一条直接拦下）
#
# 本项目以源码中的中文原文作为 key：
#   - Resources/en.lproj、ja.lproj 必须覆盖同一套键（互相兜底）；
#   - zh-Hans 为源语言，键即中文，查不到回退为 key，允许为空；
#   - 代码里 L("...") / SwiftUI 字面量（Text/Button/Toggle/Picker/Label）
#     用到的每个键，都必须能在 en 与 ja 中查到，否则该语言界面会漏出中文；
#   - key 与译文中的格式占位符（%@、%d、%.1f…）序列必须一致，
#     否则 String(format:) 会输出错乱甚至崩溃。
#
# 用法：python3 Scripts/verify_localization.py [Resources 目录]
# 退出码：0 = 通过（可有警告）；1 = 有错误，构建应失败
# ============================================================
import json
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "Resources"
SOURCES = ROOT / "Sources"

LANGS = ["en", "ja"]          # 必须互相键集合一致的两本字典
SOURCE_LANG = "zh-Hans"       # 源语言，允许为空，但已有的键也必须在 LANGS 里

# 刻意不翻译的键（品牌名、符号等），查不到字典也属正常
ALLOWED_UNTRANSLATED = {"Sakura-Cap", "/"}

# Swift 字符串字面量（单行、不含插值），捕获组 1 为字面量内容
RE_L_CALL = re.compile(r'\bL\(\s*"((?:[^"\\\n]|\\.)*)"')
RE_NSL_KEY = re.compile(r'NSLocalizedString\(\s*"((?:[^"\\\n]|\\.)*)"')
RE_SWIFTUI_FIRST_ARG = re.compile(r'\b(?:Text|Button|Toggle|Picker|Label)\(\s*"((?:[^"\\\n]|\\.)*)"')
RE_STRINGS_ENTRY = re.compile(r'^\s*"((?:[^"\\]|\\.)*)"\s*=')

# printf 风格占位符（%% 是转义百分号，不算参数）
RE_SPEC = re.compile(r'%(?:(\d+)\$)?[#0\- +\']*(\d+|\*)?(?:\.(\d+|\*))?(?:hh|h|ll|l|L|z|t|j)?([@diuofFeEgGxXscpaA])')

errors: list[str] = []
warnings: list[str] = []


def err(msg: str) -> None:
    errors.append(msg)


def warn(msg: str) -> None:
    warnings.append(msg)


def unescape_swift(literal: str) -> str:
    """把 Swift 字面量里的转义还原成真实字符（\\n、\\"、\\\\ 等）。"""
    out, i = [], 0
    table = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\", "'": "'", "0": "\0"}
    while i < len(literal):
        c = literal[i]
        if c == "\\" and i + 1 < len(literal):
            nxt = literal[i + 1]
            if nxt in table:
                out.append(table[nxt]); i += 2; continue
            if nxt == "u" and literal[i + 2:i + 3] == "{":
                end = literal.find("}", i + 3)
                if end != -1:
                    try:
                        out.append(chr(int(literal[i + 3:end], 16)))
                        i = end + 1; continue
                    except ValueError:
                        pass
            out.append(c); out.append(nxt); i += 2; continue
        out.append(c); i += 1
    return "".join(out)


def strip_comments(line: str) -> str:
    """去掉行内注释（追踪字符串字面量边界，不动字面量里的 //）。"""
    out, in_string, i = [], False, 0
    while i < len(line):
        c = line[i]
        if in_string:
            out.append(c)
            if c == "\\" and i + 1 < len(line):
                out.append(line[i + 1]); i += 2; continue
            if c == '"':
                in_string = False
            i += 1; continue
        if c == '"':
            in_string = True; out.append(c); i += 1; continue
        if line.startswith("//", i):
            break
        out.append(c); i += 1
    return "".join(out)


def load_strings(path: Path) -> dict[str, str]:
    if not path.exists():
        err(f"缺少本地化文件：{path}")
        return {}
    result = subprocess.run(
        ["plutil", "-convert", "json", "-o", "-", str(path)],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        err(f"{path} 解析失败（多为引号/编码问题）：\n{result.stderr.strip()}")
        return {}
    return json.loads(result.stdout)


def check_duplicates(lang: str, path: Path) -> None:
    seen: dict[str, int] = {}
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        m = RE_STRINGS_ENTRY.match(line)
        if m:
            key = m.group(1)
            if key in seen:
                warn(f"{lang}: 键重复（第 {seen[key]} 与 {lineno} 行，后者生效）：“{key[:40]}”")
            seen[key] = lineno


def specs(text: str) -> list[str]:
    """提取占位符序列（只留转换符，宽度/精度差异不报，参数个数错才是真危险）。"""
    # %% 是转义百分号，不占参数；不先去掉会被 "% larger" 这类尾巴骗到
    return [m.group(4) for m in RE_SPEC.finditer(text.replace("%%", ""))]


def check_specifiers(lang: str, key: str, value: str) -> None:
    for label, text in (("key", key), ("译文", value)):
        if "%" in text and not specs(text):
            warn(f"{lang}: “{label}”里有 % 但解析不出占位符，请人工确认：“{text[:50]}”")
    if specs(key) != specs(value):
        err(f"{lang}: 占位符不一致 key={specs(key)} 译文={specs(value)}\n"
            f"    key：“{key}”\n    译文：“{value}”")
    if value.strip() == "":
        err(f"{lang}: 译文为空字符串：“{key}”")


def main() -> int:
    tables: dict[str, dict[str, str]] = {}
    for lang in [SOURCE_LANG] + LANGS:
        path = RESOURCES / f"{lang}.lproj" / "Localizable.strings"
        tables[lang] = load_strings(path)
        if tables[lang] or path.exists():
            check_duplicates(lang, path)

    # 1) 两本翻译字典键集合必须一致
    en_keys, ja_keys = set(tables["en"]), set(tables["ja"])
    only_en, only_ja = en_keys - ja_keys, ja_keys - en_keys
    for key in sorted(only_en):
        err(f"en 有而 ja 缺少：“{key}”")
    for key in sorted(only_ja):
        err(f"ja 有而 en 缺少：“{key}”")

    # 2) 源语言里出现的键也必须已翻译
    for key in sorted(set(tables[SOURCE_LANG]) - en_keys):
        err(f"{SOURCE_LANG} 有而 en/ja 缺少：“{key}”")

    # 3) 占位符与空译文检查
    for lang in LANGS:
        for key, value in tables[lang].items():
            check_specifiers(lang, key, value)

    # 4) 代码里用到的键必须能在两本字典里查到
    code_keys: Counter[str] = Counter()
    for swift in sorted(SOURCES.rglob("*.swift")):
        for lineno, line in enumerate(swift.read_text(encoding="utf-8").splitlines(), 1):
            for m in RE_L_CALL.finditer(strip_comments(line)):
                code_keys[unescape_swift(m.group(1))] += 1
            for m in RE_NSL_KEY.finditer(strip_comments(line)):
                code_keys[unescape_swift(m.group(1))] += 1
            for m in RE_SWIFTUI_FIRST_ARG.finditer(strip_comments(line)):
                literal = m.group(1)
                if "\\(" in literal:      # 插值字面量是 LocalizedStringKey 模板，键形如“xxx %lld”，无法静态对账
                    continue
                code_keys[unescape_swift(literal)] += 1

    for key, count in sorted(code_keys.items()):
        if not key or key in ALLOWED_UNTRANSLATED:
            continue
        missing = [lang for lang in LANGS if key not in tables[lang]]
        if missing:
            err(f"代码用到但 {('、'.join(missing))} 缺少（漏了会漏出中文）：{count} 处 “{key}”")

    # 汇总
    print(f"==> 本地化对账：en {len(en_keys)} 键 / ja {len(ja_keys)} 键，"
          f"代码引用 {len(code_keys)} 个键")
    for w in warnings:
        print(f"⚠️  {w}")
    if errors:
        for e in errors:
            print(f"❌ {e}")
        print(f"==> 本地化对账失败：{len(errors)} 个错误")
        return 1
    print("✅ 本地化对账通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
