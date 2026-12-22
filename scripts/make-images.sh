#!/usr/bin/env bash
# Partition images for flashing in Samsung download mode (no UEFI mass storage needed):
#   esp.img       -> CACHE    (FAT32, 4K sectors: EFI/BOOT/BOOTAA64.EFI = kernel, r8q.dtb)
#   userdata.simg -> USERDATA (ext4 or btrfs (ROOT_FS) with Ubuntu, Android sparse; grown to the whole
#                              partition on first boot by systemd-growfs)
# Runs in the builder container as root.
. "$(dirname "$0")/lib.sh"
[ "$(id -u)" = 0 ] || die "run as root in the container"
for f in Image r8q-simpledrm.dtb r8q-msm.dtb rootfs.tar.zst; do
  [ -f "$OUTD/$f" ] || die "missing work/out/$f (make build)"
done
CACHE_BYTES=$((153600 * 4096))     # CACHE partition size from the phone's PIT
ROOT_SIZE=${ROOT_IMAGE_SIZE:-16G}  # initial filesystem size; grows on first boot

log "ESP image ($((CACHE_BYTES / 1048576)) MiB FAT32)"
rm -f "$OUTD/esp.img"
truncate -s "$CACHE_BYTES" "$OUTD/esp.img"
mkfs.vfat -F 32 -S 4096 -n R8QESP "$OUTD/esp.img" >/dev/null
export MTOOLS_SKIP_CHECK=1
mmd   -i "$OUTD/esp.img" ::/EFI ::/EFI/BOOT
mcopy -i "$OUTD/esp.img" "$OUTD/Image" ::/EFI/BOOT/BOOTAA64.EFI
mcopy -i "$OUTD/esp.img" "$OUTD/r8q-${DTB_VARIANT:-simpledrm}.dtb" ::/r8q.dtb
mcopy -i "$OUTD/esp.img" "$OUTD/r8q-${DTB_VARIANT:-simpledrm}.dtb" ::/r8q.dtb.bak
mcopy -i "$OUTD/esp.img" "$OUTD/r8q-simpledrm.dtb" "$OUTD/r8q-msm.dtb" ::/
mdir  -i "$OUTD/esp.img" -/ :: | grep -E 'BOOTAA64|r8q' || true
img2simg "$OUTD/esp.img" "$OUTD/esp.simg" 4096

FS=$(root_fs)
log "userdata image ($FS $ROOT_SIZE, sparse)"
R=/tmp/rootfs; rm -rf "$R"; mkdir -p "$R"
zstd -dc "$OUTD/rootfs.tar.zst" | tar -C "$R" --numeric-owner --xattrs --xattrs-include='*' --acls -xpf -
# images built before x-systemd.growfs was added to build-rootfs.sh
sed -i 's|errors=remount-ro  |errors=remount-ro,x-systemd.growfs |; s|errors=remount-ro\s\+0 1|errors=remount-ro,x-systemd.growfs 0 1|' "$R/etc/fstab"
grep -q x-systemd.growfs "$R/etc/fstab" || die "fstab: growfs option missing"
rm -f /tmp/userdata.img
if [ "$FS" = btrfs ]; then
  truncate -s "$ROOT_SIZE" /tmp/userdata.img
  mkfs.btrfs -q -f -L ubuntu --rootdir "$R" --compress zstd:1 /tmp/userdata.img
else
  mkfs.ext4 -q -F -L ubuntu -b 4096 -d "$R" /tmp/userdata.img "$ROOT_SIZE"
fi
rm -rf "$R"
img2simg /tmp/userdata.img "$OUTD/userdata.simg" 4096
rm -f /tmp/userdata.img
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$OUTD/esp.img" "$OUTD/esp.simg" "$OUTD/userdata.simg"
log "images ready: esp.simg ($(ls -sh "$OUTD/esp.simg" | cut -d' ' -f1)), userdata.simg ($(ls -sh "$OUTD/userdata.simg" | cut -d' ' -f1))"
