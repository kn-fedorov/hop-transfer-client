#!/usr/bin/env bash
# Turns this Mac's Wi-Fi off twice (12 s, then 1 s) during real transfers, using the
# app's own network watcher. The servers run on this Mac, at its network address, and
# hang up on every other computer. Needs scripts/test.sh servers to have run once.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEVICE="$(networksetup -listallhardwareports | awk '/Hardware Port: Wi-Fi/{getline; print $2}')"
HOST="$(ipconfig getifaddr "$DEVICE")"
HOME_DIR="$(mktemp -d)"
mkfifo "$HOME_DIR/keep"

# Whatever happens to this script, Wi-Fi comes back on.
nohup bash -c "for i in 60 60 60; do sleep \$i; networksetup -setairportpower '$DEVICE' on; done" >/dev/null 2>&1 &
GUARD=$!
SERVERS=""
finish() {
    networksetup -setairportpower "$DEVICE" on
    exec 3>&- || true
    kill "$GUARD" 2>/dev/null || true
    [[ -n "$SERVERS" ]] && wait "$SERVERS" 2>/dev/null || true
    rm -rf "$HOME_DIR"
}
trap finish EXIT

HOP_TEST_WIFI=1 "$ROOT/target/test-servers/bin/python" "$ROOT/tests/servers/servers.py" "$HOME_DIR" <"$HOME_DIR/keep" >"$HOME_DIR/ports" &
SERVERS=$!
exec 3>"$HOME_DIR/keep"   # the servers stop when this closes
for _ in {1..100}; do [[ -s "$HOME_DIR/ports" ]] && break; sleep 0.2; done
export HOP_WIFI_TEST="{\"host\":\"$HOST\",\"home\":\"$HOME_DIR\",\"device\":\"$DEVICE\",\"ports\":$(cat "$HOME_DIR/ports")}"
"$ROOT/scripts/test-app.sh" --filter WifiTests
