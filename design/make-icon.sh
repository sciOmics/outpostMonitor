#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Redraws the app and menu bar icons after changing icon.py.
set -e
cd "$(dirname "$0")"
T=$(mktemp -d); mkdir "$T/AppIcon.iconset"
python3 icon.py icon.svg ../Resources/MenuBarIcon.svg
xcrun swiftc png.swift -o "$T/png"
"$T/png" icon.svg "$T/AppIcon.iconset"
iconutil -c icns "$T/AppIcon.iconset" -o ../Resources/AppIcon.icns
echo "Icons written"
