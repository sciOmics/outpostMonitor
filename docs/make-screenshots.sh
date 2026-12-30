#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Remakes the README pictures with made-up machines (Sources/Demo.swift). Run ./build.sh first.
# The settings given here are used for this run only; your own are not changed.
set -e
cd "$(dirname "$0")/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
shot() {  # folder, style
  mkdir "$T/$1"
  "build/Outpost Monitor.app/Contents/MacOS/OutpostMonitor" --snapshot "$T/$1" 1 --demo \
    -menuBarStyle "$2" -menuBarColor graph -menuBarHidden '()' -offlineAlerts YES -offlineAlertsMuted '(Laptop)' -panelHidden '{}' -menuBarColors '{}' \
    -menuBarMachineGraphs '{Desktop=(cpu,memory,gpu);"Web server"=(cpu,memory);NAS=(cpu,disk,space);Laptop=(cpu);}' >/dev/null
}
shot bars bars & shot lines lines & shot numbers numbers & wait
cp "$T/bars/panel.png" "$T/bars/panel-dark.png" "$T/bars/settings.png" docs/
for s in bars lines numbers; do cp "$T/$s/icon.png" "docs/menubar-$s.png"; done
echo "Pictures written to docs"
