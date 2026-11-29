#!/usr/bin/env bash
set -euo pipefail

# Idempotent background starter for `scripts/watch_wasm_ios.sh`.
# Usage: ./scripts/ensure_wasm_watcher.sh [--listen|--host <ip>|--stop]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PID_FILE="/tmp/lightning_wasm_watcher.pid"
LOG_FILE="/tmp/lightning_wasm_watcher.log"

if [[ "${1:-}" == "--stop" ]]; then
    if [[ -f "$PID_FILE" ]]; then
        OLD_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
            kill "$OLD_PID" 2>/dev/null || true
            echo "Stopped wasm watcher (pid $OLD_PID)"
        fi
        rm -f "$PID_FILE"
    fi
    exit 0
fi

if [[ -f "$PID_FILE" ]]; then
    EXISTING_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [[ -n "$EXISTING_PID" ]] && kill -0 "$EXISTING_PID" 2>/dev/null; then
        echo "Lightning wasm watcher already running (pid $EXISTING_PID)"
        exit 0
    fi
    rm -f "$PID_FILE"
fi

nohup "${ROOT_DIR}/scripts/watch_wasm_ios.sh" "$@" >"$LOG_FILE" 2>&1 &
NEW_PID=$!
echo "$NEW_PID" >"$PID_FILE"
echo "Started Lightning wasm watcher in background (pid $NEW_PID, log: $LOG_FILE)"
