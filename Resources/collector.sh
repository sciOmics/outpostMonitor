# SPDX-License-Identifier: GPL-3.0-or-later
# Runs on the monitored machine via `ssh host sh -s`. Read-only; exits when the
# connection closes. Only local disks are measured, so a hung NFS or cloud mount
# cannot stall it.

if [ "$(uname)" = Darwin ]; then
  cores=$(sysctl -n hw.ncpu); total=$(sysctl -n hw.memsize)
  boot=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')
  n=0
  # top prints a new reading every 2 seconds; its first one is not a live value.
  top -l 0 -s 2 -n 0 | while read -r line; do
    case "$line" in "CPU usage:"*) ;; *) continue ;; esac
    echo "@begin"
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
    if [ $((n % 15)) -eq 0 ]; then
      df -kP /System/Volumes/Data 2>/dev/null | awk 'NR==2 {print "disk", $2, $3, $4, "/"}'
    fi
    echo "@end"
    n=$((n + 1))
  done
  exit
fi

n=0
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
  for h in /sys/class/hwmon/*; do
    case "$(cat "$h/name" 2>/dev/null)" in
      k10temp|coretemp) echo "temp $(cat "$h/temp1_input" 2>/dev/null)" ;;
    esac
  done
  if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi --query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu \
      --format=csv,noheader,nounits 2>/dev/null | sed 's/,//g; s/^/gpu /'
  fi
  if [ $((n % 15)) -eq 0 ]; then
    awk '$1 ~ /^\/dev\// && $3 ~ /^(ext[234]|btrfs|xfs)$/ && !seen[$1]++ {print $2}' /proc/mounts |
      while read -r m; do df -kP "$m" 2>/dev/null | awk 'NR==2 {print "disk", $2, $3, $4, $6}'; done
  fi
  echo "@end"
  n=$((n + 1))
  sleep 2
done
