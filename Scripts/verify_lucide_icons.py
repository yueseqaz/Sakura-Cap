#!/usr/bin/env python3
# [INPUT]: 依赖 Lucide 图标清单、官方 SVG 与原生 Swift 源码。
# [OUTPUT]: 校验图标完整性、版本同源、生成清单与原生调用边界。
# [POS]: build.sh 的图标门禁，只使用 Python 标准库。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
import base64
import hashlib
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "ThirdParty/lucide"
manifest_data = (VENDOR / "icons.json").read_bytes()
manifest = json.loads(manifest_data)
website = json.loads((ROOT / "Website/package.json").read_text())
assert manifest["version"] == website["dependencies"]["lucide-react"], "Native/web Lucide versions differ"
assert (VENDOR / "LICENSE").read_text().startswith("ISC License"), "Missing upstream Lucide license"

sources = set()
for name, spec in manifest["icons"].items():
    path = VENDOR / "icons" / (spec["source"] + ".svg")
    assert hashlib.sha256(path.read_bytes()).hexdigest() == spec["sha256"], f"Modified upstream SVG: {path.name}"
    sources.add(path.name)
assert sources == {path.name for path in (VENDOR / "icons").glob("*.svg")}, "Unlisted or missing Lucide SVG"

generated = (ROOT / "Sources/SakuraCap/UI/LucideIconData.swift").read_text()
assert f"// Manifest SHA-256: {hashlib.sha256(manifest_data).hexdigest()}" in generated, "Regenerate LucideIconData.swift"
cases = re.findall(r'^    case (\w+) = "([^"]+)"$', generated, re.M)
payloads = dict(re.findall(r'^        case \.(\w+): return "([^"]+)"$', generated, re.M))
assert {name for name, _ in cases} == set(payloads) == set(manifest["icons"]), "Icon enum/data/manifest differ"
assert len({value for _, value in cases}) == len(cases), "Duplicate icon identifiers"
for name, payload in payloads.items():
    assert base64.b64decode(payload, validate=True).startswith(b"%PDF-"), f"Invalid vector PDF: {name}"

legacy = re.compile(
    r'\bNSImage\s*\(\s*systemSymbolName\s*:|\bImage\s*\(\s*systemName\s*:|'
    r'\bLabel\s*\([^;{}]*\bsystemImage\s*:|'
    r'\bNSImage\.SymbolConfiguration\b|\bwithSymbolConfiguration\s*\('
)
for path in (ROOT / "Sources/SakuraCap").rglob("*.swift"):
    assert not legacy.search(path.read_text()), f"Use the shared Lucide API: {path.relative_to(ROOT)}"

print(f"Lucide checks passed: {len(sources)} official SVGs, {len(cases)} native vectors, version {manifest['version']}")
