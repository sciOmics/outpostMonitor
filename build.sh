#!/bin/sh
# Builds "Outpost.app" next to this script.
set -e
cd "$(dirname "$0")"
APP="build/Outpost.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library \
  Sources/*.swift -o "$APP/Contents/MacOS/Outpost"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/collector.sh Resources/hosts.example.json "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Built $APP"
