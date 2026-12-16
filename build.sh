#!/bin/bash
# Build Mstats.app. Usage: ./build.sh [destination.app]
set -euo pipefail
cd "$(dirname "$0")"
APP="${1:-$HOME/Applications/Mstats.app}"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 \
    -target "$(uname -m)-apple-macosx14.0" \
    Sources/main.swift -o "$APP/Contents/MacOS/Mstats"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built $APP"
