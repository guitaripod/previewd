#!/bin/bash
set -euo pipefail
ROOT="${1:?scratch root, e.g. ~/pvtest/spike-inject}"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
mkdir -p "$ROOT/lib"
xcrun --sdk iphonesimulator clang -arch arm64 -mios-simulator-version-min=18.0 -isysroot "$SDK" \
  -dynamiclib -fobjc-arc -framework UIKit -framework QuartzCore -framework Foundation \
  "$(dirname "$0")/refresh_hook.m" -o "$ROOT/lib/libRefreshHook.dylib"
codesign -f -s - "$ROOT/lib/libRefreshHook.dylib"
