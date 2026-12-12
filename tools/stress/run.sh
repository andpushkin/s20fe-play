#!/usr/bin/env bash
# run.sh NAME SECONDS 'LOADS' : runs on the host. Copies this directory (and
# tools/wedge/memchurn.c, and wedgesamp.ko if it is built) to ~/stress on the phone, runs
# the LOADS there as root for SECONDS under stress.sh, and waits. Prints "survived" at the
# end, or "CRASHED" with the stall summary from the crash record when the phone reboots.
# The sudo password comes from config.env (SUDO_PASSWORD, else PHONE_PASSWORD).
set -u
HERE="$(cd "$(dirname "$0")/../.." && pwd)"; SSH=$HERE/scripts/ssh.sh
[ $# = 3 ] || { sed -n '2,6p' "$0" | cut -c3-; exit 1; }
NAME=$1 DUR=$2 LOADS=$3
set -a; . "$HERE/config.env"; set +a; PW="${SUDO_PASSWORD:-$PHONE_PASSWORD}"
W=(); [ -f "$HERE/tools/wedge/wedgesamp.ko" ] && W=(wedgesamp.ko)
tar -cf - -C "$HERE/tools/stress" --exclude=out . -C "$HERE/tools/wedge" memchurn.c "${W[@]}" |
  "$SSH" 'mkdir -p stress/out && tar -C stress -xf -' || exit 1
H=$("$SSH" 'echo $HOME')
root() { printf '%s\n%s\n' "$PW" "$1" | timeout 60 "$SSH" 'sudo -S -p "" sh -s'; }
B0=$(root "cat /proc/sys/kernel/random/boot_id; systemd-run --unit=s20fe-stress --collect $H/stress/stress.sh $(printf '%q %q %q' "$NAME" "$DUR" "$LOADS") >/dev/null" | head -1)
[ -n "$B0" ] || { echo "could not start the test on the phone" >&2; exit 1; }
T0=$(date +%s)
while :; do
  timeout 15 tail -f /dev/null 2>/dev/null
  b=$(timeout 10 "$SSH" -o ConnectTimeout=6 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)
  if [ -n "$b" ] && [ "$b" != "$B0" ]; then
    timeout 45 tail -f /dev/null 2>/dev/null   # systemd-pstore saves the record after boot
    last=$(timeout 20 "$SSH" "grep -a -A100000 '=== .* $NAME start' stress/out/stress.log | grep -o '+[0-9]*s' | tail -1")
    echo "$NAME: CRASHED (last log line at ${last:-?}, seen by the host after $(( $(date +%s) - T0 ))s)"
    root 'F=$(ls -t /var/lib/systemd/pstore/*/dmesg-ramoops-* /var/lib/systemd/pstore/dmesg-ramoops-* 2>/dev/null | head -1)
      if [ -n "$F" ] && [ $(( $(date +%s) - $(stat -c %Y "$F") )) -lt 900 ]; then echo "crash record: $F"
        grep -a -E "rcu: +[0-9]+-|detected by|still haven|failed to stop|wedgesamp|^ECC" "$F" | head -12
      else echo "(no new crash record)"; fi'
    exit 2
  fi
  if [ -n "$b" ] && ! timeout 10 "$SSH" 'systemctl is-active -q s20fe-stress' 2>/dev/null; then
    echo "$NAME: $(timeout 10 "$SSH" 'tail -1 stress/out/stress.log')"; exit 0
  fi
done
