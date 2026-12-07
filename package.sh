#!/bin/bash
# Builds a copy to hand to other people: runs on both Apple Silicon and Intel Macs, and is
# zipped into dist/. It is ad-hoc signed, so nobody's developer identity is embedded in it.
# For your own machine use ./build.sh instead.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
STAGE="dist/stage"
APP="$STAGE/ChatPal.app"
rm -rf dist
mkdir -p "$APP/Contents/MacOS"

for ARCH in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$ARCH-apple-macos14.0" Sources/*.swift -o "$STAGE/ChatPal-$ARCH"
done
lipo -create "$STAGE/ChatPal-arm64" "$STAGE/ChatPal-x86_64" -output "$APP/Contents/MacOS/ChatPal"
rm "$STAGE/ChatPal-arm64" "$STAGE/ChatPal-x86_64"

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"

# ditto keeps the bundle intact inside the zip (plain zip can drop metadata the signature covers).
ditto -c -k --keepParent "$APP" "dist/ChatPal-$VERSION.zip"
rm -rf "$STAGE"
echo "Packaged dist/ChatPal-$VERSION.zip"
