#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Standard path on a configured Xcode installation.
if /usr/bin/xcrun --sdk macosx --show-sdk-path >/dev/null 2>&1 &&
   [[ "${DEVELOPER_DIR:-$(xcode-select -p)}" != /Library/Developer/CommandLineTools ]]; then
  exec swift test "$@"
fi

# Standalone CLT lacks XCTest. Use the installed full toolchain and test
# frameworks explicitly, without changing xcode-select or accepting a license.
XCODE_DEVELOPER="${XCODE_DEVELOPER:-/Applications/Xcode.app/Contents/Developer}"
PLATFORM="$XCODE_DEVELOPER/Platforms/MacOSX.platform/Developer"
SWIFT="$XCODE_DEVELOPER/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
[[ -x "$SWIFT" && -x "$XCODE_DEVELOPER/usr/bin/xctest" ]] || {
  echo "XCTest requires full Xcode. Install/configure Xcode, then run swift test." >&2
  exit 1
}
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
"$SWIFT" build --build-tests --scratch-path .build/xcode-tests \
  --sdk "$PLATFORM/SDKs/MacOSX.sdk" \
  -Xswiftc -F -Xswiftc "$PLATFORM/Library/Frameworks" \
  -Xswiftc -I -Xswiftc "$PLATFORM/usr/lib" \
  -Xlinker -rpath -Xlinker "$PLATFORM/Library/Frameworks" \
  -Xlinker "-L$PLATFORM/usr/lib" \
  -Xlinker -rpath -Xlinker "$PLATFORM/usr/lib"
shopt -s nullglob
BUNDLES=(.build/xcode-tests/out/Products/Debug/*.xctest)
if [[ ${#BUNDLES[@]} -eq 0 ]]; then BUNDLES=(.build/xcode-tests/debug/*.xctest); fi
[[ ${#BUNDLES[@]} -gt 0 ]] || { echo "No XCTest bundles produced" >&2; exit 1; }
for bundle in "${BUNDLES[@]}"; do
  "$XCODE_DEVELOPER/usr/bin/xctest" "$@" "$bundle"
done
