#!/bin/bash
# [INPUT]: 依赖图像工具、取色覆盖层与 Lucide 适配层。
# [OUTPUT]: 编译并运行中英日文工具窗口回归。
# [POS]: Scripts 的图像转换与取色验证入口。
# [PROTOCOL]: 变更时更新此头部，然后检查 CLAUDE.md
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
swift build --product SakuraWebP
BIN_DIR="$(swift build --show-bin-path)"
swiftc -parse-as-library -framework SwiftUI -I ThirdParty/libwebp/include \
    Sources/SakuraCap/UI/LucideIcon{,Data}.swift \
    Sources/SakuraCap/UI/Motion.swift \
    Sources/SakuraCap/UI/SettingsAppearance.swift \
    Sources/SakuraCap/Platform/WindowPresentation.swift \
    Sources/SakuraCap/Support/OutputDirectoryPicker.swift \
    Sources/SakuraCap/UI/ImageConvertWindow.swift \
    Sources/SakuraCap/UI/ColorPickerOverlay.swift \
    Sources/SakuraCapCore/ImageConversion.swift \
    Sources/SakuraCapCore/ScreenCoordinateKit.swift \
    Sources/SakuraCap/Platform/PermissionCenter.swift \
    Sources/SakuraCapCore/Logger.swift \
    Scripts/verify_tools.swift "$BIN_DIR/libSakuraWebP.a" -o "$TEMP_DIR/verify-tools"
for language in zh-Hans en ja; do
    completion="$TEMP_DIR/completed-$language"
    SAKURA_TEST_LANGUAGE="$language" SAKURA_TEST_COMPLETION_FILE="$completion" "$TEMP_DIR/verify-tools"
    test -s "$completion" || { echo "Regression checks exited without completing ($language)" >&2; exit 1; }
done
