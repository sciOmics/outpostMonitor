#!/bin/sh
# Builds Outpost, puts it in ~/Applications and starts it.
set -e
cd "$(dirname "$0")"
./build.sh
pkill -x Outpost && sleep 1 || true
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/Outpost.app"
cp -R "build/Outpost.app" "$HOME/Applications/"
open "$HOME/Applications/Outpost.app"
echo "Installed in ~/Applications"
