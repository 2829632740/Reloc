#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v xcodebuild >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
  echo "Error: Xcode.app is required for local iOS builds (or push to GitHub Actions to build in the cloud)." >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Error: xcodegen not found. Install it via: brew install xcodegen" >&2
  exit 1
fi

./scripts/build_xcframework.sh
xcodegen generate

xcodebuild build \
  -project Reloc.xcodeproj \
  -scheme Reloc \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO

rm -rf build/Payload && mkdir -p build/Payload
ditto build/DerivedData/Build/Products/Release-iphoneos/Reloc.app build/Payload/Reloc.app
(cd build && rm -f Reloc-iOS27.4-Unsigned.ipa && zip -qr Reloc-iOS27.4-Unsigned.ipa Payload)

echo "==> Unsigned IPA ready at: $ROOT_DIR/build/Reloc-iOS27.4-Unsigned.ipa"
