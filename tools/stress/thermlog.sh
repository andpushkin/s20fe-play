#!/bin/bash
# thermlog.sh [SECONDS] : every 5 s one line of temperatures (°C), clocks (MHz), the
# thermal cooling states (0 = not throttled) and available memory (MB).
T=/sys/class/thermal; C=/sys/devices/system/cpu/cpufreq
zone() { grep -lx "$1" $T/thermal_zone*/type | head -1 | xargs dirname; }
t() { echo $(( $(cat "$(zone "$1")/temp") / 1000 )); }
cool() { for c in $T/cooling_device*; do [ "$(cat $c/type)" = "$1" ] && cat $c/cur_state; done; }
CPUS=$(for f in $T/thermal_zone*/type; do grep -qx 'cpu[0-9].*' "$f" && dirname "$f"; done)
echo "time cpu_max cluster0 cluster1 gpu_top gpu_bottom mem battery | gpu cpu0/4/7 | throttle cpu0,cpu4,cpu7,gpu | avail"
END=$(( $(date +%s) + ${1:-1800} ))
while [ $(date +%s) -lt $END ]; do
  m=0; for z in $CPUS; do v=$(( $(cat $z/temp) / 1000 )); [ $v -gt $m ] && m=$v; done
  echo "$(date +%T) $m $(t cluster0-thermal) $(t cluster1-thermal) $(t gpu-top-thermal)" \
    "$(t gpu-bottom-thermal) $(t mem-thermal) $(t max170xx_battery) |" \
    "$(( $(cat /sys/class/devfreq/3d00000.gpu/cur_freq) / 1000000 ))" \
    "$(( $(cat $C/policy0/scaling_cur_freq) / 1000 ))/$(( $(cat $C/policy4/scaling_cur_freq) / 1000 ))/$(( $(cat $C/policy7/scaling_cur_freq) / 1000 )) |" \
    "$(cool cpufreq-cpu0),$(cool cpufreq-cpu4),$(cool cpufreq-cpu7),$(cool devfreq-3d00000.gpu) |" \
    "$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)"
  sleep 5
done
