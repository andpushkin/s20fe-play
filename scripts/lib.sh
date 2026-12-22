# Common settings for the scripts that run inside the builder container.
# shellcheck shell=bash
set -euo pipefail
SRC=/src
WORK=$SRC/work
OUTD=$WORK/out
# shellcheck disable=SC1091
. "$SRC/versions.env"
if [ -f "$SRC/config.env" ]; then set -a; . "$SRC/config.env"; set +a; fi
# root containers read repos owned by the host user
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="*"
R8Q=$WORK/r8q-arch
KSRC=$SRC/linux-s20fe5g
KOUT=$WORK/kbuild
MUSIL=$WORK/Mu-Silicium
mkdir -p "$OUTD"

log()  { printf '\033[1;32m[*]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# Fetch r8q-arch at the pinned commit (patches, DT, initramfs, services).
fetch_r8q_arch() {
  if [ ! -d "$R8Q/.git" ]; then
    git clone -q "$R8Q_ARCH_REPO" "$R8Q"
  fi
  if [ "$(git -C "$R8Q" rev-parse HEAD)" != "$R8Q_ARCH_COMMIT" ]; then
    git -C "$R8Q" fetch -q origin
    git -C "$R8Q" checkout -q "$R8Q_ARCH_COMMIT"
  fi
}

# Block devices that belong to the phone: USB-attached disks only (WSL's own
# virtual disks are on Hyper-V SCSI and are never matched).
phone_disks() {
  local b
  for b in /sys/block/sd*; do
    [ -e "$b" ] || continue
    readlink -f "$b" | grep -q '/usb[0-9]*/' && echo "/dev/${b##*/}"
  done
}

# root filesystem for a new installation (config.env)
root_fs() {
  case "${ROOT_FS:-ext4}" in
    ext4|btrfs) echo "${ROOT_FS:-ext4}" ;;
    *) die "ROOT_FS=$ROOT_FS: use ext4 or btrfs" ;;
  esac
}

# find_part NAME -> /dev/sdXN of the phone's GPT partition called NAME
find_part() {
  local d p
  for d in $(phone_disks); do
    for p in "$d"[0-9]*; do
      [ -b "$p" ] || continue
      local n; n="$(blkid -p -s PART_ENTRY_NAME -o value "$p" 2>/dev/null)"
      if [ "${n,,}" = "${1,,}" ]; then
        echo "$p"; return 0
      fi
    done
  done
  return 1
}
