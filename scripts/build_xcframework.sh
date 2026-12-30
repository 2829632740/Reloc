#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUST_DIR="$ROOT_DIR/Rust/RelocDeviceBridge"
OUT_XCFRAMEWORK="$ROOT_DIR/Vendor/RelocDeviceBridge.xcframework"

export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"

echo "==> Ensuring Rust iOS targets are installed..."
rustup target add aarch64-apple-ios aarch64-apple-ios-sim

echo "==> Building RelocDeviceBridge for iOS device (aarch64-apple-ios)..."
(cd "$RUST_DIR" && cargo build --release --target aarch64-apple-ios)

echo "==> Building RelocDeviceBridge for iOS simulator (aarch64-apple-ios-sim)..."
(cd "$RUST_DIR" && cargo build --release --target aarch64-apple-ios-sim)

echo "==> Packaging Vendor/RelocDeviceBridge.xcframework..."
rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$(dirname "$OUT_XCFRAMEWORK")"

xcodebuild -create-xcframework \
  -library "$RUST_DIR/target/aarch64-apple-ios/release/libreloc_device_bridge.a" \
  -headers "$RUST_DIR/include" \
  -library "$RUST_DIR/target/aarch64-apple-ios-sim/release/libreloc_device_bridge.a" \
  -headers "$RUST_DIR/include" \
  -output "$OUT_XCFRAMEWORK"

echo "==> Successfully built $OUT_XCFRAMEWORK"
