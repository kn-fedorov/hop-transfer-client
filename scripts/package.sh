#!/usr/bin/env bash
# Builds Hop.app and packs it for a release, with checksums.
# Usage: scripts/package.sh [vX.Y.Z]   With a tag, stops unless it matches Cargo.toml.
# Writes to dist/: Hop-X.Y.Z-arm64.zip, SHA256SUMS.txt and notes.md (from CHANGELOG.md).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/Cargo.toml" | head -1)"
TAG="${1:-v$VERSION}"

if [[ "$TAG" != "v$VERSION" ]]; then
    echo "The tag is $TAG, but Cargo.toml says $VERSION." >&2
    exit 1
fi
NOTES="$(awk -v v="$VERSION" '/^## /{on = ($2 == v); next} on' "$ROOT/CHANGELOG.md")"
if [[ -z "${NOTES//[[:space:]]/}" ]]; then
    echo "CHANGELOG.md has nothing under \"## $VERSION\"." >&2
    exit 1
fi

"$ROOT/scripts/build-macos.sh" release
APP="$ROOT/build/Hop.app"
codesign --verify --strict "$APP"
if LC_ALL=C grep -raqF -e "$HOME/" -e "$ROOT/" "$APP"; then
    echo "The app names folders of this computer. scripts/build-macos.sh should leave them out." >&2
    exit 1
fi

ZIP="Hop-$VERSION-arm64.zip"
rm -rf "$DIST"
mkdir -p "$DIST"
ditto -c -k --keepParent "$APP" "$DIST/$ZIP"
(cd "$DIST" && shasum -a 256 "$ZIP" > SHA256SUMS.txt)
ZIP_SUM="$(cut -d' ' -f1 "$DIST/SHA256SUMS.txt")"
APP_SUM="$(shasum -a 256 "$APP/Contents/MacOS/Hop" | cut -d' ' -f1)"

cat > "$DIST/notes.md" <<EOF
$NOTES

## Checksums (SHA-256)

| | |
|---|---|
| Download, \`$ZIP\` | \`$ZIP_SUM\` |
| App, as shown in Hop > About Hop | \`$APP_SUM\` |

For Macs with Apple silicon, macOS 14.4 or later. Hop isn't notarized by Apple yet, so
[the first launch takes an extra step](https://github.com/kn-fedorov/hop-transfer-client#download).
EOF

echo "==> Done: $DIST/$ZIP"
