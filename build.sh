#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds "Outpost Monitor.app" next to this script.
set -e
cd "$(dirname "$0")"
APP="build/Outpost Monitor.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library \
  Sources/*.swift -o "$APP/Contents/MacOS/OutpostMonitor"
cp Resources/Info.plist "$APP/Contents/Info.plist"
VERSION=$(cat Resources/VERSION)
for k in CFBundleShortVersionString CFBundleVersion; do /usr/libexec/PlistBuddy -c "Set :$k $VERSION" "$APP/Contents/Info.plist"; done
cp Resources/collector.sh Resources/hosts.example.json Resources/AppIcon.icns Resources/MenuBarIcon.svg "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "Built $APP"
