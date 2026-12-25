#!/bin/bash
# 编译出 build/NetSpeed.app（同时支持 Apple 芯片和 Intel）
set -euo pipefail
cd "$(dirname "$0")"

APP=build/NetSpeed.app
rm -rf build
mkdir -p "$APP/Contents/MacOS"

for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos13.0" Sources/main.swift -o "build/NetSpeed-$arch"
done
lipo -create build/NetSpeed-arm64 build/NetSpeed-x86_64 -output "$APP/Contents/MacOS/NetSpeed"
rm build/NetSpeed-arm64 build/NetSpeed-x86_64

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "完成：$APP"
