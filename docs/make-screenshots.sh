#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Remakes the README pictures with made-up machines (Sources/Demo.swift). Run ./build.sh first.
# The settings given here are used for this run only; your own are not changed.
set -e
cd "$(dirname "$0")/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
shot() {  # folder, style
  mkdir "$T/$1"
  # Only the first needs the made-up history, which takes a while to write.
  [ "$1" = bars ] && export OUTPOST_HISTORY="$T/history"
  "build/Outpost Monitor.app/Contents/MacOS/OutpostMonitor" --snapshot "$T/$1" 1 --demo \
    -menuBarStyle "$2" -menuBarColor graph -menuBarHidden '()' -offlineAlerts YES -offlineAlertsMuted '(Laptop)' -panelHidden '{}' -panelCollapsed '()' -dismissedMessages '{}' -panelColumns 0 -panelClick window -rememberPanelPlace NO -menuBarNamePlace beside -menuBarNameHeat off -menuBarNameMetric temperature -menuBarMost 0 -menuBarLabels '{}' -alertLimits '{}' -healthAlertsMuted '()' -menuBarColors '{}' -updateEvery 2 -checkForUpdates NO -updateFound "" \
    -menuBarMachineGraphs '{Desktop=(cpu,memory,gpu,vram,temperature);"Web server"=(cpu,memory);NAS=(cpu,disk,space);Laptop=(cpu);}' >/dev/null
}
shot bars bars & shot lines lines & shot numbers numbers & wait
cp "$T/bars/panel.png" "$T/bars/panel-dark.png" docs/
cp "$T/bars/settings-menuBar.png" docs/settings.png; cp "$T/bars/settings-alerts.png" docs/settings-alerts.png
cp "$T/bars/pinned.png" docs/
cp "$T/bars/machine-Web server-Health.png" docs/machine-health.png
cp "$T/bars/machine-Desktop-Programs.png" docs/machine-programs.png; cp "$T/bars/machine-Desktop-History.png" docs/machine-history.png
for s in bars lines numbers; do cp "$T/$s/icon.png" "docs/menubar-$s.png"; done
echo "Pictures written to docs"
