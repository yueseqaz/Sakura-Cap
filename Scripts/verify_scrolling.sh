#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
MODULE_CACHE_ARGS=()
if [ -n "${CLANG_MODULE_CACHE_PATH:-}" ]; then
    MODULE_CACHE_ARGS=(-module-cache-path "$CLANG_MODULE_CACHE_PATH")
fi

cp Scripts/verify_scrolling.swift "$TEMP_DIR/main.swift"
swiftc -target "$(uname -m)-apple-macos13.0" \
    ${MODULE_CACHE_ARGS[@]+"${MODULE_CACHE_ARGS[@]}"} \
    Sources/SakuraCap/Screenshot/Scrolling/*.swift \
    "$TEMP_DIR/main.swift" \
    -o "$TEMP_DIR/verify-scrolling"

"$TEMP_DIR/verify-scrolling"
