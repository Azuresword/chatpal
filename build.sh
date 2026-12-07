#!/bin/bash
# Builds build/ChatPal.app from Sources/. Needs only the Xcode command-line tools.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/ChatPal.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 \
    -target "$(uname -m)-apple-macos14.0" \
    Sources/*.swift \
    -o "$APP/Contents/MacOS/ChatPal"

cp Info.plist "$APP/Contents/Info.plist"

# Sign with a development certificate when there is one: macOS ties the Screen Recording
# permission to the signature, and an ad-hoc signature changes on every build, which would
# mean granting the permission again each time.
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ { print $2; exit }')"
if [ -n "$IDENTITY" ] && codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null; then
    echo "Built $APP (signed with a development certificate)"
else
    codesign --force --sign - "$APP" 2>/dev/null
    echo "Built $APP (ad-hoc signed: re-grant Screen Recording after each rebuild)"
fi
