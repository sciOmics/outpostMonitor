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
open "$HOME/Applications/Outpost Monitor.app"
echo "Installed in ~/Applications"
