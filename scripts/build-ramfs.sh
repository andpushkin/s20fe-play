#!/usr/bin/env bash
# The RAM system: a small Ubuntu with ssh that the phone can start from RAM, with its disk
# free (overlay/usr/local/sbin/s20fe-ram, initramfs/s20fe-root.sh).
#   work/out/rootfs-base.tar.zst, without the GPU parts and documentation -> work/out/ram.tar.gz
# The phone adds its own settings and the kernel modules. Runs in the builder container as root.
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/chroot.sh"
[ "$(id -u)" = 0 ] || die "run as root in the container"
R=/tmp/ramfs; rm -rf "$R"; mkdir -p "$R"
zstd -dc "$OUTD/rootfs-base.tar.zst" | tar -C "$R" --numeric-owner -xpf -
register_qemu_binfmt
trap 'umount_chroot "$R"' EXIT
mount_chroot "$R"
in_root() { chroot "$R" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive "$@"; }
log "removing what the RAM system does not need, adding disk tools"
mkdir -p "$R/run/systemd/resolve"; cp -L /etc/resolv.conf "$R/run/systemd/resolve/stub-resolv.conf"
in_root apt-get purge -y -qq --autoremove mesa-opencl-icd mesa-vulkan-drivers ocl-icd-libopencl1 ocl-icd-opencl-dev \
  clinfo vulkan-tools unattended-upgrades lm-sensors >/dev/null
in_root apt-get update -qq
in_root apt-get install -y -qq --no-install-recommends rsync gdisk >/dev/null
in_root apt-get clean
for t in sshd btrfs btrfs-convert mkfs.ext4 e2fsck rsync sgdisk wpa_supplicant iw zstd python3; do
  in_root sh -c "command -v $t" >/dev/null || die "the RAM system has no $t"
done
in_root systemctl disable -q s20fe-gpu.service s20fe-cdsp.service s20fe-reinstall.service s20fe-zram.service swapfile.swap
in_root systemctl mask -q apt-daily.timer apt-daily-upgrade.timer e2scrub_all.timer e2scrub_reap.service fstrim.timer
umount_chroot "$R"; trap - EXIT
echo "PARTLABEL=cache /boot/efi vfat umask=0077,noauto,nofail,x-systemd.automount 0 0" > "$R/etc/fstab"
: > "$R/etc/s20fe-ram"
cat > "$R/etc/motd" <<'M'

  *** RAM system *** The phone's disk is not in use: /dev/disk/by-partlabel/userdata
  Everything here is gone after a restart, which starts the normal system.

M
rm -rf "$R"/usr/share/{doc,man,info,locale,lintian,bug} "$R"/var/lib/apt/lists/* "$R"/var/cache/* "$R"/var/log/journal \
  "$R"/run/* "$R"/tmp/* "$R"/usr/lib/python3*/__pycache__ "$R"/lost+found
log "packing"
tar -C "$R" --format=gnu --numeric-owner -cf - . | gzip -6 > "$OUTD/ram.tar.gz.new"
mv "$OUTD/ram.tar.gz.new" "$OUTD/ram.tar.gz"
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$OUTD/ram.tar.gz"
log "RAM system ready: work/out/ram.tar.gz ($(ls -sh "$OUTD/ram.tar.gz" | cut -d' ' -f1), $(du -sm "$R" | cut -f1) MB unpacked)"
rm -rf "$R"
