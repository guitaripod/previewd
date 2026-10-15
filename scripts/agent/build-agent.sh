#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
AGENT_DIR="$(cd "$HERE/../../Agent" && pwd)"
OUT="${1:?usage: build-agent.sh <output-dylib-path>}"
TARGET="${AGENT_TARGET:-arm64-apple-ios18.0-simulator}"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"

mkdir -p "$(dirname "$OUT")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/previewagent.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

xcrun --sdk iphonesimulator clang \
    -target "$TARGET" -isysroot "$SDK" \
    -O2 -fno-objc-arc -Wall -Werror \
    -c "$AGENT_DIR/boot.c" -o "$WORK/boot.o"

xcrun --sdk iphonesimulator swiftc \
    -target "$TARGET" -sdk "$SDK" \
    -swift-version 5 -O -wmo \
    -module-name PreviewAgent \
    -parse-as-library \
    -emit-library \
    "$AGENT_DIR/PreviewAgent.swift" "$WORK/boot.o" \
    -Xlinker -install_name -Xlinker @rpath/libPreviewAgent.dylib \
    -o "$WORK/libPreviewAgent.dylib"

codesign --force -s - "$WORK/libPreviewAgent.dylib" >/dev/null 2>&1
mv -f "$WORK/libPreviewAgent.dylib" "$OUT"

echo "dylib: $OUT"
echo "size:  $(stat -f %z "$OUT") bytes"
