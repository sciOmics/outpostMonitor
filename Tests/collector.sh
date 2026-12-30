#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs the collector on this computer for a few readings and checks what it prints.
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
sh -s < Resources/collector.sh > "$T/out" 2> "$T/err" &
PID=$!
i=0; until [ "$(grep -c '^@end' "$T/out")" -ge 4 ] || [ $i -ge 60 ]; do sleep 0.5; i=$((i + 1)); done
# Its children first: they would go on writing to the file.
pkill -P $PID 2>/dev/null; kill $PID 2>/dev/null
wait $PID 2>/dev/null

failed=0
expect() {  # name, pattern
  if grep -Eq "$2" "$T/out"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi
}
expect "four readings" '^@end'
[ "$(grep -c '^@end' "$T/out")" -ge 4 ] || { echo "FAIL fewer than four readings"; failed=1; }
expect "cores" '^cores [1-9][0-9]*$'
expect "memory" '^mem MemTotal: +[1-9][0-9]*'
expect "load" '^load +[0-9]'
expect "uptime" '^uptime [0-9]+\.[0-9]+'
expect "space on /" '^disk [0-9]+ [0-9]+ [0-9]+ /$'
expect "programs" '^proc [0-9.]+ [0-9]+ [0-9]+ [^ ]'
if [ "$(uname)" = Darwin ]; then expect "processor" '^cpupct [0-9]'; else
  expect "processor" '^cpu +[0-9]'
  expect "network" '^net [0-9]+ [0-9]+$'
  expect "upkeep" '^upkeep$'
fi
# Anything else would be a new kind of line, or an error that ended up in the output.
if grep -Ev '^(@begin|@end|cpu|cpupct|cores|mem|load|uptime|net|io|temp|gpu|disk|proc|gproc|array|containers|container|cuse|upkeep|restart|updates|services|failed)( |$)' "$T/out"; then echo "FAIL unknown lines"; failed=1; fi
[ -s "$T/err" ] && { echo "Errors it printed:"; head -20 "$T/err"; }
if [ $failed = 0 ]; then echo "ALL PASSED"; else echo "--- output"; head -60 "$T/out"; fi
exit $failed
