#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/scripts/hotreload/refresh_hook.m"
TARGET="$ROOT/Sources/PreviewDaemon/HotReload/HotReloadSource.swift"
if grep -q '"""#' "$SOURCE"; then
  echo "refresh_hook.m contains the raw string terminator" >&2
  exit 1
fi
{
  echo 'import Foundation'
  echo
  echo '/// The refresh hook as Objective-C source, embedded so the daemon can build it on a Mac that has no'
  echo '/// checkout of this repository. Generated from `scripts/hotreload/refresh_hook.m` by'
  echo '/// `scripts/embed-hotreload.sh`; a test fails when the two differ.'
  echo 'public enum HotReloadSource {'
  echo '    public static let refreshHook = #"""'
  cat "$SOURCE"
  echo '"""#'
  echo '}'
} > "$TARGET"
echo "wrote $TARGET"
