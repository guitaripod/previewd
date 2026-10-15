#!/bin/bash
set -euo pipefail
ROOT="${1:?scratch root}"
UDID="$(cat /tmp/injset/UDID)"
S="xcrun simctl --set /tmp/injset"
W="$ROOT/work"
if [ -f "$W/server.pid" ]; then kill "$(cat "$W/server.pid")" 2>/dev/null || true; fi
sleep 0.5
nohup python3 "$W/inject_server.py" --log-dir "$ROOT/dd/Logs/Build" --module PhotoNotes --watch "$ROOT/PN/Sources/Metrics.swift" "$ROOT/PN/Sources/SaveButton.swift" "$ROOT/PN/Sources/NotesViewController.swift" > "$W/server.log" 2>&1 &
echo $! > "$W/server.pid"
$S terminate "$UDID" dev.guitaripod.photonotes 2>/dev/null || true
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$ROOT/lib/libInjectionClient.dylib:$ROOT/lib/libRefreshHook.dylib" $S launch "$UDID" dev.guitaripod.photonotes | tee "$W/pid.txt"
sleep 4
grep -c "hook connected" "$W/server.log" || true
