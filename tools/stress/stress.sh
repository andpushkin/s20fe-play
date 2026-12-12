#!/bin/bash
# stress.sh NAME SECONDS 'LOADS' : runs on the phone as root (run.sh starts it as the unit
# s20fe-stress). Starts the LOADS (a shell command list, run from this directory in their
# own session), arms wedgesamp.ko if it is here, and logs memory and disk counters to
# out/stress.log every 5 s. After SECONDS it stops the loads and the LLM server, and puts
# back the shipped sysctl. A crash reboots the phone; the log's last line dates it.
set -u
NAME=$1 DUR=$2 LOADS=$3; D=$(dirname "$(readlink -f "$0")"); U=$(stat -c %U "$D")
mkdir -p "$D/out"; cd "$D" || exit 1
exec >>out/stress.log 2>&1
echo "=== $(date +%T) $NAME start (boot $(cut -c1-8 /proc/sys/kernel/random/boot_id)): $LOADS"
[ -x memchurn ] || gcc -O2 -o memchurn memchurn.c || echo "no memchurn (gcc missing?)"
W=0
if [ -f wedgesamp.ko ] && ! lsmod | grep -q '^wedgesamp '; then
  insmod wedgesamp.ko panic_on_silent=1 && W=1 || echo "wedgesamp.ko did not load (built for another kernel?)"
fi
setsid bash -c "$LOADS" >/dev/null 2>&1 & G=$!
stop() {
  kill -- -$G 2>/dev/null; wait 2>/dev/null
  runuser -u "$U" -- env XDG_RUNTIME_DIR=/run/user/$(id -u "$U") \
    systemctl --user stop llm-serve-proxy.service llm-serve.service 2>/dev/null
  [ $W = 1 ] && rmmod wedgesamp
  sysctl -q -p /etc/sysctl.d/60-r8q-server.conf
  echo "=== $(date +%T) $NAME survived ${DUR}s"
}
trap stop EXIT
S=$(date +%s); END=$(( S + DUR ))
while [ $(date +%s) -lt $END ]; do
  echo "$(date +%T) +$(( $(date +%s) - S ))s avail $(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo) MB" \
    "swap $(awk 'NR>1{s+=$4} END{print int(s/1024)}' /proc/swaps) MB" \
    "rd $(awk '$3=="sda"{print int($6/2048)}' /proc/diskstats) MB" \
    "$(awk '$1~/^(pgscan_kswapd|pgscan_direct|pswpout)$/{printf "%s %s ", $1, $2}' /proc/vmstat)"
  sleep 5
done
