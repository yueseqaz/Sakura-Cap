#!/bin/bash
# [INPUT]: 依赖Lucide 适配层、窗口策略与回归断言。
# [OUTPUT]: 编译并运行图标和窗口呈现回归。
# [POS]: Scripts 的窗口及矢量图标验证入口。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" -framework SwiftUI \
    Sources/SakuraCap/UI/LucideIcon{,Data}.swift \
    Sources/SakuraCap/UI/Motion.swift \
    Sources/SakuraCap/UI/SettingsAppearance.swift \
    Sources/SakuraCap/Platform/WindowPresentation.swift \
    Sources/SakuraCap/Support/ModalAlert.swift \
    Scripts/verify_window_presentation.swift -o "$TEMP_DIR/verify-window-presentation"
"$TEMP_DIR/verify-window-presentation"
