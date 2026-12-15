#!/usr/bin/env bash
set -euo pipefail

SWIFT_DIR="$(cd "$(dirname "$0")" && pwd)"
YUAI_CORE="${YUAI_CORE:-$SWIFT_DIR/../yuai}"
OUT="$SWIFT_DIR/build"
SOURCES=(
  "$SWIFT_DIR/Sources/YuaiSwiftUI/YuaiRuntime.swift"
  "$SWIFT_DIR/Sources/YuaiSwiftUI/YuaiView.swift"
  "$SWIFT_DIR/Examples/YuaiDemoApp.swift"
)

mkdir -p "$OUT"

if [ ! -f "$YUAI_CORE/target/demo/portable-todos.ybc" ]; then
  (cd "$YUAI_CORE" && cargo run -- compile examples/portable-todos.yuai -o target/demo)
fi

echo "==> Building macOS app (arm64)..."
MAC_APP="$OUT/YuaiDemo-macOS.app"
mkdir -p "$MAC_APP/Contents/MacOS" "$MAC_APP/Contents/Resources"
cp "$SWIFT_DIR/Examples/macOS-Info.plist" "$MAC_APP/Contents/Info.plist"
cp "$YUAI_CORE/target/demo/portable-todos.ybc" "$MAC_APP/Contents/Resources/portable-todos.ybc"

xcrun --sdk macosx swiftc \
  -target arm64-apple-macosx14.0 \
  -import-objc-header "$YUAI_CORE/include/yuai.h" \
  "${SOURCES[@]}" \
  "$YUAI_CORE/target/aarch64-apple-darwin/release/libyuai.a" \
  -o "$MAC_APP/Contents/MacOS/YuaiDemo"

echo "==> Building iOS Simulator app (arm64)..."
IOS_APP="$OUT/YuaiDemo-iOS.app"
mkdir -p "$IOS_APP"
cp "$SWIFT_DIR/Examples/iOS-Info.plist" "$IOS_APP/Info.plist"
cp "$YUAI_CORE/target/demo/portable-todos.ybc" "$IOS_APP/portable-todos.ybc"

xcrun --sdk iphonesimulator swiftc \
  -target arm64-apple-ios17.0-simulator \
  -import-objc-header "$YUAI_CORE/include/yuai.h" \
  "${SOURCES[@]}" \
  "$YUAI_CORE/target/aarch64-apple-ios-sim/release/libyuai.a" \
  -o "$IOS_APP/YuaiDemo"

echo "==> Built:"
echo "  macOS: $MAC_APP"
echo "  iOS:   $IOS_APP"
