#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" \
    Sources/SakuraCapCore/Logger.swift \
    Sources/SakuraCap/OCR/OCR.swift \
    Sources/SakuraCap/OCR/OCRImagePreprocessor.swift \
    Sources/SakuraCap/OCR/OCRTextFormatter.swift \
    Sources/SakuraCap/OCR/OCRWorkerProtocol.swift \
    Sources/SakuraCap/OCR/Barcode.swift \
    Sources/SakuraCap/OCR/OCRWorker.swift \
    Scripts/verify_ocr.swift -o "$TEMP_DIR/verify-ocr"
"$TEMP_DIR/verify-ocr"
