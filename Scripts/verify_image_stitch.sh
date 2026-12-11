#!/bin/bash
# [INPUT]: 依赖拼接画布、窗口策略与 Lucide 适配层。
# [OUTPUT]: 编译并运行中英文图片拼接回归。
# [POS]: Scripts 的图片拼接验证入口。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" -framework SwiftUI \
    Sources/SakuraCapCore/ImageStitching.swift \
    Sources/SakuraCap/UI/LucideIcon{,Data}.swift \
    Sources/SakuraCap/UI/Motion.swift \
    Sources/SakuraCap/UI/SettingsAppearance.swift \
    Sources/SakuraCap/Support/Toast.swift \
    Sources/SakuraCap/Platform/WindowPresentation.swift \
    Sources/SakuraCap/Support/OutputDirectoryPicker.swift \
    Sources/SakuraCap/Support/FileName.swift \
    Sources/SakuraCap/UI/ImageStitchWindow.swift \
    Scripts/verify_image_stitch.swift -o "$TEMP_DIR/verify-image-stitch"
for language in zh en; do
    completion="$TEMP_DIR/completed-$language"
    SAKURA_TEST_LANGUAGE="$language" SAKURA_TEST_COMPLETION_FILE="$completion" "$TEMP_DIR/verify-image-stitch"
    test -s "$completion" || { echo "Stitch checks exited without completing ($language)" >&2; exit 1; }
done
