#!/usr/bin/env bash
# Put the RAM system (work/out/ram.tar.gz, make ramfs) on the running phone's boot partition.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
set -a; . "$HERE/config.env"; set +a
F=$HERE/work/out/ram.tar.gz
[ -s "$F" ] || { echo "no $F: run make ramfs first" >&2; exit 1; }
S() { "$HERE/scripts/ssh.sh" "$@"; }
echo "[*] uploading the RAM system ($(du -h "$F" | cut -f1))"
S 'cat > ~/.s20fe-ram.tar.gz' < "$F"
# $HOME is expanded before sudo (whose ~ is root's)
printf '%s\n' "${SUDO_PASSWORD:-$PHONE_PASSWORD}" | S "sudo -k -S -p '' s20fe-ram install \$HOME/.s20fe-ram.tar.gz"
S 'rm -f ~/.s20fe-ram.tar.gz'
