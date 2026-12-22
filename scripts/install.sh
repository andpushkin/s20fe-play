#!/usr/bin/env bash
# With the phone in Mu-Silicium MASS-STORAGE mode: format `cache` as the ESP and put the
# kernel + DTB on it, format `userdata` (ROOT_FS: ext4 or btrfs) and unpack Ubuntu onto it.
# DESTROYS everything on userdata. Runs in the builder container as root.
. "$(dirname "$0")/lib.sh"
[ "$(id -u)" = 0 ] || die "run as root in the container"
for f in Image r8q-simpledrm.dtb r8q-msm.dtb rootfs.tar.zst; do
  [ -f "$OUTD/$f" ] || die "missing work/out/$f (make build)"
done
FS=$(root_fs)
modprobe usb-storage 2>/dev/null || true; modprobe uas 2>/dev/null || true

log "waiting for the phone's UFS over USB mass storage"
for i in $(seq 90); do
  ESP=$(find_part cache || true); ROOT=$(find_part userdata || true)
  [ -n "$ESP" ] && [ -n "$ROOT" ] && break; sleep 2
done
[ -n "$ESP" ] && [ -n "$ROOT" ] || { lsblk -o NAME,SIZE,TRAN,MODEL 2>/dev/null || true; die "cache/userdata not found. Is the phone in mass-storage mode and attached (make usb-status)?"; }
for p in "$ESP" "$ROOT"; do readlink -f "/sys/class/block/${p#/dev/}" | grep -q '/usb' || die "$p is not a USB disk, refusing"; done
ESP_MB=$(( $(blockdev --getsize64 "$ESP") / 1048576 )); ROOT_GB=$(( $(blockdev --getsize64 "$ROOT") / 1073741824 ))
log "ESP  = $ESP (cache, ${ESP_MB} MiB)"
log "root = $ROOT (userdata, ${ROOT_GB} GiB)"
[ "$ROOT_GB" -ge 20 ] || die "userdata looks too small (${ROOT_GB} GiB), refusing"
if [ "${CONFIRM:-}" != YES ]; then
  read -rp "Erase $ROOT (userdata) and $ESP (cache)? Type YES: " ok; [ "$ok" = YES ] || die "aborted"
fi

MNT=/mnt/phone; mkdir -p $MNT
cleanup() { umount $MNT 2>/dev/null || true; }
trap cleanup EXIT

log "formatting ESP (vfat, 4K sectors)"
mkfs.vfat -F 32 -S 4096 -n R8QESP "$ESP" >/dev/null
mount "$ESP" $MNT
mkdir -p $MNT/EFI/BOOT
cp "$OUTD/Image" $MNT/EFI/BOOT/BOOTAA64.EFI
cp "$OUTD/r8q-${DTB_VARIANT:-simpledrm}.dtb" $MNT/r8q.dtb
cp "$OUTD/r8q-simpledrm.dtb" "$OUTD/r8q-msm.dtb" $MNT/
cp $MNT/r8q.dtb $MNT/r8q.dtb.bak
sync; umount $MNT

log "formatting userdata ($FS) and unpacking Ubuntu"
if [ "$FS" = btrfs ]; then
  mkfs.btrfs -q -f -L ubuntu "$ROOT"
  mount -t btrfs -o noatime,compress=zstd:1 "$ROOT" $MNT
else
  mkfs.ext4 -q -F -L ubuntu -b 4096 "$ROOT"
  mount "$ROOT" $MNT
fi
zstd -dc "$OUTD/rootfs.tar.zst" | tar -C $MNT --numeric-owner --xattrs --xattrs-include='*' --acls -xpf -
sync; umount $MNT
log "installed. Leave mass-storage mode / reboot the phone: it boots Ubuntu."
