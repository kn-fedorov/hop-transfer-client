#!/usr/bin/env bash
# Tests the Mac app. Build it first: scripts/build-macos.sh debug
# HOP_SNAPSHOTS=<folder> also saves a picture of every screen there.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOP_HOME="$(mktemp -d)"   # never the real settings
export HOP_HOME
trap 'rm -rf "$HOP_HOME"' EXIT

FLAGS=()
# Without Xcode, the Testing framework is outside the usual search paths.
DEV="$(xcode-select -p)/Library/Developer"
if [[ -d "$DEV/Frameworks/Testing.framework" ]]; then
    FLAGS=(-Xswiftc -F -Xswiftc "$DEV/Frameworks" -Xlinker -F -Xlinker "$DEV/Frameworks"
           -Xlinker -rpath -Xlinker "$DEV/Frameworks" -Xlinker -rpath -Xlinker "$DEV/usr/lib")
fi
# One at a time: they share the main thread, and on a slow computer they would hold each other up.
swift test --no-parallel --package-path "$ROOT/apple" ${FLAGS[@]+"${FLAGS[@]}"} "$@"
