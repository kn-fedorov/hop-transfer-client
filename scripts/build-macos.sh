#!/usr/bin/env bash
# Builds Hop.app: Rust core (static lib) + Swift bindings + SwiftUI app.
# Usage: scripts/build-macos.sh [debug|release]   (default release)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-release}"
APPLE="$ROOT/apple"
OUT="$ROOT/build"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.4

CARGO_FLAGS=()
[[ "$CONFIG" == "release" ]] && CARGO_FLAGS=(--release)
RUST_OUT="$ROOT/target/$CONFIG"

# A release names no folder of the computer it was built on.
SWIFT_FLAGS=()
if [[ "$CONFIG" == "release" ]]; then
    CARGO_DIR="${CARGO_HOME:-$HOME/.cargo}"
    SEP=$'\x1f'
    export CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$HOME=/home${SEP}--remap-path-prefix=$CARGO_DIR=/cargo${SEP}--remap-path-prefix=$ROOT=/hop"
    MAPS="-ffile-prefix-map=$HOME=/home -ffile-prefix-map=$CARGO_DIR=/cargo -ffile-prefix-map=$ROOT=/hop"
    export CFLAGS="${CFLAGS:-} $MAPS" CXXFLAGS="${CXXFLAGS:-} $MAPS"
    SWIFT_FLAGS=(-Xswiftc -file-prefix-map -Xswiftc "$ROOT=/hop" -Xswiftc -debug-prefix-map -Xswiftc "$ROOT=/hop")
fi

echo "==> Building Rust core ($CONFIG)"
cargo build ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"} -p hop-core --manifest-path "$ROOT/Cargo.toml"

echo "==> Generating Swift bindings"
GEN="$(mktemp -d)"
cargo run -q ${CARGO_FLAGS[@]+"${CARGO_FLAGS[@]}"} -p uniffi-bindgen --manifest-path "$ROOT/Cargo.toml" -- \
    generate --library "$RUST_OUT/libhop_core.dylib" --language swift --out-dir "$GEN"
cp "$GEN/hop_core.swift" "$APPLE/Sources/Hop/Generated/hop_core.swift"
cp "$GEN/hop_coreFFI.h" "$APPLE/Sources/hop_coreFFI/include/hop_coreFFI.h"
cp "$GEN/hop_coreFFI.modulemap" "$APPLE/Sources/hop_coreFFI/include/module.modulemap"
rm -rf "$GEN"

mkdir -p "$APPLE/lib"
cp "$RUST_OUT/libhop_core.a" "$APPLE/lib/libhop_core.a"

echo "==> Building Swift app ($CONFIG)"
swift build -c "$CONFIG" --package-path "$APPLE" ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
BIN="$(swift build -c "$CONFIG" --package-path "$APPLE" --show-bin-path)/Hop"

echo "==> Assembling Hop.app"
APP="$OUT/Hop.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Hop"
# Debugging notes, which list the folders of every object file. Function names stay.
[[ "$CONFIG" == "release" ]] && strip -S "$APP/Contents/MacOS/Hop"
cp "$APPLE/Support/Info.plist" "$APP/Contents/Info.plist"
# Build facts for the About window: build number, commit, licence.
PLIST="$APP/Contents/Info.plist"
BUILD_NO="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 0)"
COMMIT="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
git -C "$ROOT" diff --quiet HEAD 2>/dev/null || COMMIT="$COMMIT+"
LICENSE="$(sed -n 's/^license = "\(.*\)"/\1/p' "$ROOT/Cargo.toml" | head -1)"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/Cargo.toml" | head -1)"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NO" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :HopCommit string $COMMIT" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :HopLicense string ${LICENSE:-UNLICENSED}" "$PLIST"
[[ -f "$APPLE/Support/AppIcon.icns" ]] && cp "$APPLE/Support/AppIcon.icns" "$APP/Contents/Resources/"

# Xcode 26+ can compile the layered Hop icon. Until it has been compared with the flat one
# in every appearance, it is only used with HOP_LAYERED_ICON=1.
if [[ -n "${HOP_LAYERED_ICON:-}" ]] && xcrun --find actool >/dev/null 2>&1 && [[ "$(xcodebuild -version | awk '/^Xcode / {print int($2)}')" -ge 26 ]]; then
    ICON_OUT="$(mktemp -d)"
    if xcrun actool "$APPLE/Support/Hop/AppIcon.icon" --compile "$ICON_OUT" \
        --platform macosx --minimum-deployment-target "$MACOSX_DEPLOYMENT_TARGET" \
        --target-device mac --app-icon AppIcon --output-partial-info-plist "$ICON_OUT/icons.plist" \
        && [[ -f "$ICON_OUT/Assets.car" ]]; then
        cp "$ICON_OUT/Assets.car" "$APP/Contents/Resources/"
        plutil -replace CFBundleIconName -string AppIcon "$PLIST"
    else
        echo "Warning: layered icon unavailable, using static Hop icon." >&2
    fi
fi

# Ad-hoc signature with the hardened runtime. Use a Developer ID identity
# (HOP_SIGN_IDENTITY) to distribute outside this Mac.
codesign --force --options runtime --timestamp=none \
    --sign "${HOP_SIGN_IDENTITY:--}" "$APP"

echo "==> Done: $APP"
