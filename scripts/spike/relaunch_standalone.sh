#!/bin/bash
set -euo pipefail
ROOT="${1:?scratch root}"
UDID="$(cat /tmp/injset/UDID)"
S="xcrun simctl --set /tmp/injset"
W="$ROOT/work"
if [ -f "$W/server.pid" ]; then kill "$(cat "$W/server.pid")" 2>/dev/null || true; fi
LOG="$(ls -t "$ROOT"/dd/Logs/Build/*.xcactivitylog | head -1)"
rm -f "$W/probe.txt"
$S terminate "$UDID" dev.guitaripod.photonotes 2>/dev/null || true
SIMCTL_CHILD_INJECTION_DIRECTORIES="$ROOT,$HOME/Library" \
SIMCTL_CHILD_PREVIEWD_REFRESH_ON_LOAD=1 \
SIMCTL_CHILD_PREVIEWD_PROBE_FILE="$W/probe.txt" \
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$ROOT/lib/libInjectionClient.dylib:$ROOT/lib/libRefreshHook.dylib" \
$S launch "$UDID" dev.guitaripod.photonotes -HotReloadingBuildLogsDir "$LOG" | tee "$W/pid.txt"
sleep 5
