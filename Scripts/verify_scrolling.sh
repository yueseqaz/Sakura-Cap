#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
MODULE_CACHE_ARGS=()
if [ -n "${CLANG_MODULE_CACHE_PATH:-}" ]; then
    MODULE_CACHE_ARGS=(-module-cache-path "$CLANG_MODULE_CACHE_PATH")
fi

swiftc -emit-module -emit-library \
    -target "$(uname -m)-apple-macos13.0" \
    -module-name SakuraCapCore \
    -parse-as-library \
    ${MODULE_CACHE_ARGS[@]+"${MODULE_CACHE_ARGS[@]}"} \
    Sources/SakuraCapCore/ScrollingMatch.swift \
    Sources/SakuraCapCore/ScrollingStitcher.swift \
    -emit-module-path "$TEMP_DIR/SakuraCapCore.swiftmodule" \
    -o "$TEMP_DIR/libSakuraCapCore.dylib"

swiftc -target "$(uname -m)-apple-macos13.0" \
    ${MODULE_CACHE_ARGS[@]+"${MODULE_CACHE_ARGS[@]}"} \
    -I "$TEMP_DIR" -L "$TEMP_DIR" -lSakuraCapCore \
    -Xlinker -rpath -Xlinker "$TEMP_DIR" \
    Scripts/verify_scrolling.swift \
    -o "$TEMP_DIR/verify-scrolling"

"$TEMP_DIR/verify-scrolling"
