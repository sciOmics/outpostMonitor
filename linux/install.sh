#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Installs Outpost Monitor for the current user and starts it. Needs no administrator rights.
#   linux/install.sh            install, or update
#   linux/install.sh --remove   remove it again; the machine list and logins are kept
set -e
cd "$(dirname "$0")/.."
ID=io.github.sciomics.OutpostMonitor
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
APP="$DATA/outpost-monitor"
DESKTOP="$DATA/applications/$ID.desktop"
ICON="$DATA/icons/hicolor/scalable/apps/$ID.svg"
BIN="$HOME/.local/bin/outpost-monitor"

if [ "$1" != --remove ] && ! /usr/bin/python3 - 2>/dev/null <<'PY'
import cairo, cryptography, gi
for name, version in ("Gtk", "4.0"), ("Adw", "1"), ("Secret", "1"):
    gi.require_version(name, version)
gi.require_foreign("cairo")
PY
then
  echo "Some libraries are missing. Install them with:"
  echo "  sudo apt install python3-gi python3-gi-cairo python3-cryptography gir1.2-gtk-4.0 gir1.2-adw-1 gir1.2-secret-1"
  exit 1
fi

# Ask a running copy to quit.
gdbus call --session --dest "$ID" --object-path /io/github/sciomics/OutpostMonitor \
  --method org.gtk.Actions.Activate quit '[]' '{}' >/dev/null 2>&1 && sleep 1 || true
rm -rf "$APP"

if [ "$1" = --remove ]; then
  rm -f "$DESKTOP" "$ICON" "$BIN" "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/$ID.desktop"
  echo "Removed. Your machine list and settings are still in ~/.config/outpost-monitor, and saved readings in ~/.local/state/outpost-monitor."
  exit
fi

mkdir -p "$APP/outpost_monitor" "$APP/Resources" "$(dirname "$DESKTOP")" "$(dirname "$ICON")" "$(dirname "$BIN")"
cp linux/outpost-monitor "$APP/"
cp linux/outpost_monitor/*.py "$APP/outpost_monitor/"
cp Resources/collector.sh Resources/MenuBarIcon.svg Resources/VERSION "$APP/Resources/"
cp design/icon.svg "$ICON"
ln -sf "$APP/outpost-monitor" "$BIN"
cat > "$DESKTOP" <<END
[Desktop Entry]
Type=Application
Name=Outpost Monitor
Comment=Live stats for your other computers
Icon=$ID
Exec="$APP/outpost-monitor"
Categories=System;Monitor;
StartupNotify=true
END
echo "Installed. Outpost Monitor is in your list of apps."
if [ -n "$WAYLAND_DISPLAY$DISPLAY" ]; then
  setsid "$APP/outpost-monitor" >/dev/null 2>&1 </dev/null &
fi
