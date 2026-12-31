#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests the SNMP reader against a simulated NAS on this Mac (localhost only).
set -e
cd "$(dirname "$0")/.."
T=$(mktemp -d); trap 'kill $SNMPD 2>/dev/null; rm -rf "$T"' EXIT
PORT=16161
{
  echo "createUser monitor SHA testauth123 AES testpriv123"
  echo "rwuser monitor priv"
  for o in 1.3.6.1.4.1.6574 1.3.6.1.4.1.2021 1.3.6.1.2.1.25 1.3.6.1.2.1.31; do
    echo "pass_persist .$o /usr/bin/env python3 $PWD/Tests/fake_nas.py"
  done
} > "$T/snmpd.conf"
SNMP_PERSISTENT_DIR="$T" /usr/libexec/snmpd -f -Lf "$T/log" -C -c "$T/snmpd.conf" \
  -I usmConf,usmUser,usmStats,snmpEngine,vacm_conf,vacm_vars,pass,pass_persist,snmpv3mibs udp:127.0.0.1:$PORT &
SNMPD=$!
xcrun swiftc -O -swift-version 5 -target arm64-apple-macos15.0 \
  Sources/SNMP.swift Sources/Synology.swift Sources/Keychain.swift Sources/Model.swift Sources/Alerts.swift Sources/Banner.swift Sources/LoginItem.swift Sources/Colors.swift Sources/Problems.swift Sources/Parser.swift Sources/History.swift Sources/NewMachine.swift Sources/Releases.swift Sources/MenuBarScroll.swift Tests/main.swift -o "$T/test"
if [ -n "$1" ]; then  # optional: folder for pictures, then seconds and settings such as -menuBarColor graph
  echo '[{"name":"NAS","snmp":"127.0.0.1:'$PORT'"},{"name":"A","ssh":[]},{"name":"B","ssh":[]},{"name":"C","ssh":[]}]' > "$T/hosts.json"
  OUTPOST_CONFIG="$T/hosts.json" OUTPOST_SNMP='{"user":"monitor","auth":"testauth123","priv":"testpriv123"}' \
    "build/Outpost Monitor.app/Contents/MacOS/OutpostMonitor" --snapshot "$@" &
  APP=$!
fi
# On a busy computer the simulated NAS can take longer to start than the build.
i=0; until grep -q 'NET-SNMP version' "$T/log" 2>/dev/null || [ $i -ge 40 ]; do sleep 0.5; i=$((i + 1)); done
"$T/test" $PORT || { tail -5 "$T/log"; exit 1; }
[ -z "$APP" ] || wait $APP
