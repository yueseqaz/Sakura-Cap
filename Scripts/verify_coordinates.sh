#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
MODULE_CACHE_ARGS=()
if [ -n "${CLANG_MODULE_CACHE_PATH:-}" ]; then
    MODULE_CACHE_ARGS=(-module-cache-path "$CLANG_MODULE_CACHE_PATH")
fi

# macOS 自带 bash 3.2 在 set -u 下展开空数组会报 unbound variable，
# 用 ${arr[@]+...} 只在非空时展开。
swiftc -emit-module -emit-library \
    -target "$(uname -m)-apple-macos13.0" \
    -module-name SakuraCapCore \
    -parse-as-library \
    ${MODULE_CACHE_ARGS[@]+"${MODULE_CACHE_ARGS[@]}"} \
    Sources/SakuraCapCore/Localization.swift \
    Sources/SakuraCapCore/ScreenCoordinateKit.swift \
    Sources/SakuraCapCore/ScrollingMatch.swift \
    Sources/SakuraCapCore/UpdatePackage.swift \
    -emit-module-path "$TEMP_DIR/SakuraCapCore.swiftmodule" \
    -o "$TEMP_DIR/libSakuraCapCore.dylib"

swiftc -target "$(uname -m)-apple-macos13.0" \
    ${MODULE_CACHE_ARGS[@]+"${MODULE_CACHE_ARGS[@]}"} \
    -I "$TEMP_DIR" -L "$TEMP_DIR" -lSakuraCapCore \
    -Xlinker -rpath -Xlinker "$TEMP_DIR" \
    Scripts/verify_coordinates.swift \
    -o "$TEMP_DIR/verify-coordinates"

"$TEMP_DIR/verify-coordinates"
