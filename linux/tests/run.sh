#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Tests the Linux app, including its SNMP reader against a simulated NAS on localhost.
# Works on Ubuntu and on macOS. The NAS needs snmpd (Ubuntu: sudo apt install snmpd); without
# it that part is skipped. PYTHON picks another Python, which needs the cryptography package.
set -e
cd "$(dirname "$0")/../.."
PYTHON=${PYTHON:-/usr/bin/python3}
SNMPD=$(PATH="$PATH:/usr/sbin:/usr/libexec" command -v snmpd || true)
if [ -n "$SNMPD" ]; then
  T=$(mktemp -d); trap 'kill $PID 2>/dev/null; rm -rf "$T"' EXIT
  export NAS_PORT=16171
  {
    echo "createUser monitor SHA testauth123 AES testpriv123"
    echo "rwuser monitor priv"
    for o in 1.3.6.1.4.1.6574 1.3.6.1.4.1.2021 1.3.6.1.2.1.25 1.3.6.1.2.1.31; do
      echo "pass_persist .$o /usr/bin/env python3 $PWD/Tests/fake_nas.py"
    done
  } > "$T/snmpd.conf"
  SNMP_PERSISTENT_DIR="$T" "$SNMPD" -f -Lf "$T/log" -C -c "$T/snmpd.conf" \
    -I usmConf,usmUser,usmStats,snmpEngine,vacm_conf,vacm_vars,pass,pass_persist,snmpv3mibs udp:127.0.0.1:$NAS_PORT &
  PID=$!
  sleep 1
fi
# Side by side, because the readings test has to watch the NAS for a while.
cd linux/tests
"$PYTHON" -W error -m unittest test_core & CORE=$!
"$PYTHON" -W error -m unittest test_nas.Readings.test_readings & READINGS=$!
"$PYTHON" -W error -m unittest test_nas.Readings.test_slow_readings & SLOW=$!
FAILED=0
"$PYTHON" -W error -m unittest test_nas.Logins || FAILED=1
wait $CORE || FAILED=1
wait $READINGS || FAILED=1
wait $SLOW || FAILED=1
if [ $FAILED = 1 ]; then echo "FAILED"
elif [ -z "$SNMPD" ]; then echo "PASSED, but the NAS tests were skipped: snmpd is not installed"
else echo "ALL PASSED"; fi
exit $FAILED
