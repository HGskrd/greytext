#!/bin/bash
# Build a stripped, path-sanitized, ad-hoc-signed release bundle and DMG.
# Ad-hoc signing embeds no personal certificate, Apple ID, or Team ID.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/toolchain.sh

VERSION="${VERSION:-0.1.0}"
ARCH="$(uname -m)"
OUT_DIR="${OUT_DIR:-build/release}"
APP="$OUT_DIR/Greytext.app"
DMG="$OUT_DIR/Greytext-${VERSION}-${ARCH}.dmg"
MODEL="${MODEL:-training/out/enron-v2/model.gtw}"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# Remap source paths so local workspace directories are not embedded in the binary.
swift build -c release \
  -Xswiftc -file-prefix-map -Xswiftc "$PWD=."

BIN_DIR="$(swift build -c release --show-bin-path)"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Greytext" "$APP/Contents/MacOS/Greytext"
strip -x "$APP/Contents/MacOS/Greytext"
ditto "$BIN_DIR/Greytext_Greytext.bundle" "$APP/Contents/Resources/Greytext_Greytext.bundle"
cp Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"

if [[ -f "$MODEL" ]]; then
  cp "$MODEL" "$APP/Contents/Resources/model.gtw"
  echo "Bundled model: $MODEL"
else
  echo "Note: no model at $MODEL; building app with ∞-gram recall only"
fi

# Strip extended attributes / Finder metadata before signing.
xattr -cr "$APP"

# Ad-hoc sign only (required for Apple Silicon execution; embeds zero identity).
codesign --force --deep --sign - --identifier "app.greytext.Greytext" "$APP"
codesign --verify --strict --verbose=2 "$APP"

# Create a clean drag-to-Applications DMG without Finder metadata.
STAGE="$OUT_DIR/dmg-stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/Greytext.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create \
  -volname "Greytext $VERSION" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG"
rm -rf "$STAGE"

echo "Built release DMG: $DMG ($(stat -f%z "$DMG") bytes)"
