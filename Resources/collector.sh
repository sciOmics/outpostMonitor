# SPDX-License-Identifier: GPL-3.0-or-later
# Runs on the monitored machine via `ssh host sh -s`. Read-only; exits when the
# connection closes. Only local disks are measured, so a hung NFS or cloud mount
# cannot stall it. Programs are reported by name only, never with their arguments,
# which can hold passwords.

# "pid cpu-seconds memory-KB name" lines in; the biggest users of each out, as
# "proc <CPU in percent of one core> <memory KB> <how many> <name>".
biggest='
  function top(v, i, n, k, best) {
    for (n = 0; n < 15; n++) {
      best = ""
      for (k in count) if (!(k in done) && v[k] > 0 && (best == "" || v[k] > v[best])) best = k
      if (best == "") break
      done[best]; pick[best]
    }
    for (k in done) delete done[k]
  }
  END { top(cpu); top(mem); for (k in pick) printf "proc %.1f %.0f %d %s\n", cpu[k], mem[k], count[k], k }'

if [ "$(uname)" = Darwin ]; then
  cores=$(sysctl -n hw.ncpu); total=$(sysctl -n hw.memsize)
  boot=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')
  n=0
  # top prints a new reading every 2 seconds; its first one is not a live value.
  top -l 0 -s 2 -n 0 | while read -r line; do
    case "$line" in "CPU usage:"*) ;; *) continue ;; esac
    echo "@begin" || exit  # nothing is reading any more
    [ "$n" -gt 0 ] && echo "$line" | awk '{sub("%", "", $7); print "cpupct", 100 - $7}'
    echo "cores $cores"
    # Same idea as Activity Monitor's "Memory Used": apps + wired + compressed.
    vm_stat | awk -v total="$total" '
      /page size of/ {for (i = 1; i < NF; i++) if ($i == "of") size = $(i + 1)}
      /^Anonymous pages/ {used += $NF} /^Pages wired down/ {used += $NF}
      /^Pages occupied by compressor/ {used += $NF} /^Pages purgeable/ {used -= $NF}
      END {printf "mem MemTotal: %.0f\nmem MemAvailable: %.0f\n", total / 1024, (total - used * size) / 1024}'
    echo "load $(sysctl -n vm.loadavg | tr -d '{}')"
    now=$(perl -MTime::HiRes=time -e 'printf "%.2f", time' 2>/dev/null || date +%s)
    echo "uptime $(echo "$now $boot" | awk '{printf "%.2f", $1 - $2}')"
    # Physical ports (en*) only, counted once each. Some have no hardware address,
    # so the byte columns are counted from the right.
    netstat -ibn | awk '$1 ~ /^en[0-9]+$/ && $3 ~ /^<Link/ {print "net", $(NF - 4), $(NF - 1)}'
    if [ $((n % 3)) -eq 0 ]; then
      ps -Aceo pcpu=,rss=,comm= | awk '
        { c = $1; m = $2; sub(/^ *[^ ]+ +[^ ]+ +/, ""); cpu[$0] += c; mem[$0] += m; count[$0]++ }'"$biggest"
    fi
    if [ $((n % 15)) -eq 0 ]; then
      df -kP /System/Volumes/Data 2>/dev/null | awk 'NR==2 {print "disk", $2, $3, $4, "/"}'
    fi
    echo "@end"
    n=$((n + 1))
  done
  exit
fi

# "pid start-time ticks memory-pages name" for every process.
processes() {
  cat /proc/[0-9]*/stat 2>/dev/null | awk '{
    pid = $1; name = $0; sub(/^[^(]*\(/, "", name); rest = name
    while ((i = index(rest, ")")) > 0) rest = substr(rest, i + 1)
    name = substr(name, 1, length(name) - length(rest) - 1); split(rest, f, " ")
    print pid, f[20], f[12] + f[13], f[22], name }'
}
page=$(getconf PAGESIZE 2>/dev/null || echo 4096); tick=$(getconf CLK_TCK 2>/dev/null || echo 100)
containers=
for c in docker podman; do command -v $c >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 && { containers=$c; break; }; done

n=0; before=
while :; do
  echo "@begin"
  head -1 /proc/stat
  echo "cores $(grep -c '^cpu[0-9]' /proc/stat)"
  awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ {print "mem", $1, $2}' /proc/meminfo
  echo "load $(cat /proc/loadavg)"
  echo "uptime $(cat /proc/uptime)"
  for d in /sys/class/net/*; do
    # Physical interfaces only: bridges, bonds and VPNs would count traffic twice.
    [ -e "$d/device" ] && echo "net $(cat "$d/statistics/rx_bytes") $(cat "$d/statistics/tx_bytes")"
  done
  for d in /sys/block/*; do
    # Physical drives only: RAID and encrypted volumes would count the same data twice.
    case "$d" in */sr*|*/fd*) continue ;; esac
    [ -e "$d/device" ] && awk -v d="${d##*/}" '{printf "io %s %.0f %.0f %.0f\n", d, $3 * 512, $7 * 512, $10}' "$d/stat"
  done
  for h in /sys/class/hwmon/*; do
    case "$(cat "$h/name" 2>/dev/null)" in
      k10temp|coretemp) echo "temp $(cat "$h/temp1_input" 2>/dev/null)" ;;
    esac
  done
  if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi --query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu \
      --format=csv,noheader,nounits 2>/dev/null | sed 's/,//g; s/^/gpu /'
    if [ $((n % 3)) -eq 0 ]; then
      nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null | tr -d , |
        while read -r pid mib; do echo "gproc $mib $(cat "/proc/$pid/comm" 2>/dev/null || echo "process $pid")"; done
    fi
  fi
  if [ $((n % 3)) -eq 0 ]; then
    at=$(cut -d' ' -f1 /proc/uptime); now=$(processes)
    # Use since the last look, for processes that were there both times.
    [ -n "$before" ] && { echo "$before"; echo "=="; echo "$now"; } | awk -v s="$(echo "$at $last" | awk '{print $1 - $2}')" -v page="$page" -v tick="$tick" '
      $0 == "==" { second = 1; next }
      !second { was[$1 " " $2] = $3; next }
      { id = $1 " " $2; t = $3; m = $4; sub(/^[^ ]+ [^ ]+ [^ ]+ [^ ]+ /, "")
        if (id in was && s > 0) cpu[$0] += (t - was[id]) / tick / s * 100
        mem[$0] += m * page / 1024; count[$0]++ }'"$biggest"
    before=$now; last=$at
  fi
  # "[UU]" is a healthy software RAID; a missing drive shows as "_".
  awk '/^md/ {name = $1} match($0, /\[[U_]+\]/) {print "array", name, substr($0, RSTART, RLENGTH) ~ /_/ ? "DEGRADED" : "ok"}' /proc/mdstat 2>/dev/null
  if [ $((n % 15)) -eq 0 ]; then
    if [ -n "$containers" ] && list=$(timeout 5 $containers ps -a --format '{{.State}}|{{.Status}}|{{.Names}}' 2>/dev/null); then
      # The first line says that listing them worked, even if there are none.
      echo "containers"; [ -n "$list" ] && echo "$list" | sed 's/^/container /'
    fi
    awk '$1 ~ /^\/dev\// && $3 ~ /^(ext[234]|btrfs|xfs)$/ && !seen[$1]++ {print $2}' /proc/mounts |
      while read -r m; do df -kP "$m" 2>/dev/null | awk 'NR==2 {print "disk", $2, $3, $4, $6}'; done
  fi
  echo "@end"
  n=$((n + 1))
  sleep 2
done
