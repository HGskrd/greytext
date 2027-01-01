#!/bin/bash
# Build with a persistent local identity, or an explicit SIGN_ID.
set -euo pipefail
cd "$(dirname "$0")/.."
# Respect an explicit toolchain; use standalone tools if Xcode is unavailable.
source scripts/toolchain.sh
CONFIGURATION="${CONFIGURATION:-debug}"
swift build -c "$CONFIGURATION"
BIN_DIR="$(swift build -c "$CONFIGURATION" --show-bin-path)"
APP="${APP:-build/Greytext.app}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Greytext" "$APP/Contents/MacOS/"
ditto "$BIN_DIR/Greytext_Greytext.bundle" "$APP/Contents/Resources/Greytext_Greytext.bundle"
cp Resources/Info.plist "$APP/Contents/"
MODEL="${MODEL:-training/out/model.gtw}"
if [ -f "$MODEL" ]; then
  cp "$MODEL" "$APP/Contents/Resources/model.gtw"
else
  echo "note: no model at $MODEL; the app can still use personal counts or an installed model"
fi
if [[ -n "${SIGN_ID:-}" ]]; then
  codesign --force --sign "$SIGN_ID" "$APP"
else
  PYTHON="${PYTHON:-$PWD/training/.venv/bin/python}"
  [[ -x "$PYTHON" ]] || PYTHON=/usr/bin/python3
  "$PYTHON" scripts/local_signing.py "$APP"
fi
codesign --verify --strict "$APP"
echo "built $APP"
