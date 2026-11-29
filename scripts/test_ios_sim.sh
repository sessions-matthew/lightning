#!/usr/bin/env bash
set -euo pipefail

# End-to-End iOS Simulator Runtime & Metal Rendering Smoke Test
# Builds `Lightning.app` for `aarch64-ios-simulator`, boots an iOS Simulator if needed,
# installs and launches the app with `LIGHTNING_TEST_MAX_FRAMES=5`, and verifies:
#   1. UIKit `UIScene` lifecycle connects (`SkoreAppDelegate` -> `SkoreSceneDelegate`)
#   2. `+[SkoreMetalView layerClass]` returns `CAMetalLayer` and binds `MTLDevice`
#   3. Skia `DirectContext` + `Surface.initMetalLayer` renders and presents 5 GPU frames
#   4. Zero Objective-C `NSException` or UIKit runtime crashes occur

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

./scripts/package_ios.sh sim

APP_BUNDLE="zig-out/ios-sim/Lightning.app"
BUNDLE_ID="com.lightning.editor"

# Find a booted simulator, or boot an available iPad / iPhone simulator
BOOTED_UDID="$(xcrun simctl list devices booted | grep -E '\([0-9A-F-]{36}\) \(Booted\)' | head -n 1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)"

if [[ -z "$BOOTED_UDID" ]]; then
    CANDIDATE_UDID="$(xcrun simctl list devices available | grep -E 'iPad.*\([0-9A-F-]{36}\)' | head -n 1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)"
    if [[ -z "$CANDIDATE_UDID" ]]; then
        CANDIDATE_UDID="$(xcrun simctl list devices available | grep -E 'iPhone.*\([0-9A-F-]{36}\)' | head -n 1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/' || true)"
    fi
    if [[ -z "$CANDIDATE_UDID" ]]; then
        echo "ERROR: No available iOS Simulator device found." >&2
        exit 1
    fi
    echo "Booting iOS Simulator $CANDIDATE_UDID..."
    xcrun simctl boot "$CANDIDATE_UDID" || true
    xcrun simctl bootstatus "$CANDIDATE_UDID" -b
    BOOTED_UDID="$CANDIDATE_UDID"
fi

echo "Installing $APP_BUNDLE on Simulator $BOOTED_UDID..."
xcrun simctl terminate "$BOOTED_UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$BOOTED_UDID" "$APP_BUNDLE"

echo "Launching $BUNDLE_ID with LIGHTNING_TEST_MAX_FRAMES=5..."
OUT_LOG="$(mktemp -t lightning_ios_smoke.XXXXXX)"
trap 'rm -f "$OUT_LOG"' EXIT

SIMCTL_CHILD_LIGHTNING_TEST_MAX_FRAMES=5 \
    xcrun simctl launch --console-pty --terminate-running-process "$BOOTED_UDID" "$BUNDLE_ID" >"$OUT_LOG" 2>&1 &
LAUNCH_PID=$!

# Wait up to 20 seconds for the smoke test marker or process exit
ELAPSED=0
while kill -0 "$LAUNCH_PID" 2>/dev/null; do
    if grep -q "\[LIGHTNING_IOS_SMOKE_OK\]" "$OUT_LOG" 2>/dev/null; then
        break
    fi
    sleep 0.5
    ELAPSED=$((ELAPSED + 1))
    if [[ $ELAPSED -ge 40 ]]; then
        echo "ERROR: Timed out waiting for Lightning iOS Simulator smoke test." >&2
        cat "$OUT_LOG" >&2
        kill -9 "$LAUNCH_PID" 2>/dev/null || true
        exit 1
    fi
done

wait "$LAUNCH_PID" 2>/dev/null || true

cat "$OUT_LOG"

if grep -q "Terminating app due to uncaught exception" "$OUT_LOG"; then
    echo "FAIL: Uncaught Objective-C exception during iOS Simulator launch." >&2
    exit 1
fi

if ! grep -q "\[LIGHTNING_IOS_SMOKE_OK\]" "$OUT_LOG"; then
    echo "FAIL: Did not observe [LIGHTNING_IOS_SMOKE_OK] marker in Simulator output." >&2
    exit 1
fi

echo "PASS: iOS Simulator UIKit UIScene + CAMetalLayer + Skia GPU smoke test succeeded."
