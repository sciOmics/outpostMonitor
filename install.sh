#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Builds Outpost Monitor, puts it in ~/Applications and starts it.
set -e
cd "$(dirname "$0")"
./build.sh
pkill -x OutpostMonitor && sleep 1 || true
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/Outpost Monitor.app"
cp -R "build/Outpost Monitor.app" "$HOME/Applications/"
# Notifications look up the app's icon by its ID, so macOS should know only the installed copy.
REGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$REGISTER" -u "$PWD/build/Outpost Monitor.app" >/dev/null 2>&1 || true
"$REGISTER" -f "$HOME/Applications/Outpost Monitor.app" || true
open "$HOME/Applications/Outpost Monitor.app"
echo "Installed in ~/Applications"
