#!/usr/bin/env python3
# [INPUT]: 依赖已校验的 Lucide SVG、图标清单、svglib 与 ReportLab。
# [OUTPUT]: 生成内嵌矢量 PDF 的 LucideIconData.swift。
# [POS]: 原生图标的离线生成入口；应用构建直接编译生成文件。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
"""Run with the versions in lucide-requirements.txt. No network access is used."""
import base64
import hashlib
import io
import json
from pathlib import Path
import xml.etree.ElementTree as ET

from reportlab.graphics import renderPDF
from reportlab.pdfgen.canvas import Canvas
from svglib.svglib import svg2rlg

ROOT = Path(__file__).resolve().parents[1]
VENDOR = ROOT / "ThirdParty/lucide"
OUTPUT = ROOT / "Sources/SakuraCap/UI/LucideIconData.swift"


def vector_pdf(spec):
    source = (VENDOR / "icons" / (spec["source"] + ".svg")).read_bytes()
    assert hashlib.sha256(source).hexdigest() == spec["sha256"], spec["source"]
    svg = ET.fromstring(source)
    # Lucide uses a 24-point canvas, a 2-point round stroke, and currentColor.
    # Native templates use black as the alpha mask; controls supply their tint.
    svg.set("stroke", "#000000")
    if spec.get("filled", False):
        svg.set("fill", "#000000")
    drawing = svg2rlg(io.BytesIO(ET.tostring(svg)))
    assert drawing is not None and drawing.width == drawing.height == 24
    output = io.BytesIO()
    canvas = Canvas(output, pagesize=(24, 24), invariant=1, pageCompression=1)
    renderPDF.draw(drawing, canvas, 0, 0)
    canvas.showPage()
    canvas.save()
    return base64.b64encode(output.getvalue()).decode("ascii")


def main():
    manifest = json.loads((VENDOR / "icons.json").read_text())
    manifest_hash = hashlib.sha256((VENDOR / "icons.json").read_bytes()).hexdigest()
    lines = [
        "// [INPUT]: 依赖 Lucide 0.468.0 官方 SVG 与 icons.json 的填充变体。",
        "// [OUTPUT]: 提供 LucideIcon 类型与对应的内嵌矢量 PDF。",
        "// [POS]: UI 图标数据，由 Scripts/generate_lucide_icons.py 生成。",
        "// [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md",
        f"// Manifest SHA-256: {manifest_hash}",
        "// Lucide ISC license: ThirdParty/lucide/LICENSE.",
        "",
        "enum LucideIcon: String, CaseIterable {",
    ]
    icons = sorted(manifest["icons"].items())
    for name, spec in icons:
        raw_value = spec["source"] + ("-filled" if spec.get("filled", False) else "")
        lines.append(f'    case {name} = "{raw_value}"')
    lines += ["", "    var pdfBase64: String {", "        switch self {"]
    for name, spec in icons:
        lines.append(f'        case .{name}: return "{vector_pdf(spec)}"')
    lines += ["        }", "    }", "}", ""]
    OUTPUT.write_text("\n".join(lines))
    print(f"Generated {len(icons)} Lucide vectors: {OUTPUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
