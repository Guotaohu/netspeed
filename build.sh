#!/bin/bash
# 编译 build/NetSpeed.app
set -euo pipefail
cd "$(dirname "$0")"

APP=build/NetSpeed.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -target arm64-apple-macos13.0 Sources/main.swift -o "$APP/Contents/MacOS/NetSpeed"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
