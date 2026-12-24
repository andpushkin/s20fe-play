#!/usr/bin/env bash
# Build the Ubuntu arm64 root filesystem for the phone, without the kernel modules
# -> work/out/rootfs-base.tar.zst (finish-rootfs.sh adds the modules -> rootfs.tar.zst).
# Needs no kernel, so CI builds it in parallel with the kernel.
# Runs in the builder container as root (--privileged: binfmt + chroot).
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/chroot.sh"
[ "$(id -u)" = 0 ] || die "run as root in the container"
fetch_r8q_arch

register_qemu_binfmt

PKGS=(
  systemd systemd-sysv systemd-resolved systemd-timesyncd udev dbus libpam-systemd kmod
  ubuntu-keyring apt-utils locales tzdata sudo ca-certificates
  openssh-server netplan.io wpasupplicant iw wireless-regdb rfkill
  iproute2 iputils-ping netbase curl wget avahi-daemon libnss-mdns
  i2c-tools pciutils usbutils dosfstools e2fsprogs btrfs-progs zstd lm-sensors
  kbd console-setup-linux
  nano vim-tiny less htop tmux bash-completion unattended-upgrades
  mesa-opencl-icd mesa-vulkan-drivers ocl-icd-libopencl1 clinfo vulkan-tools
  # libOpenCL.so (unversioned): MNN's OpenCL backend dlopen()s that name, and without
  # it MNN silently falls back to the CPU
  ocl-icd-opencl-dev
)
R=/tmp/rootfs
rm -rf "$R"
log "mmdebstrap Ubuntu $UBUNTU_SUITE arm64"
mmdebstrap --mode=root --arch=arm64 --variant=minbase \
  --components="main restricted universe multiverse" \
  --include="$(IFS=,; echo "${PKGS[*]}")" \
  --aptopt='Acquire::Retries "3"' \
  "$UBUNTU_SUITE" "$R" \
  "deb $UBUNTU_MIRROR $UBUNTU_SUITE main restricted universe multiverse" \
  "deb $UBUNTU_MIRROR $UBUNTU_SUITE-updates main restricted universe multiverse" \
  "deb $UBUNTU_MIRROR $UBUNTU_SUITE-security main restricted universe multiverse"

trap 'umount_chroot "$R"' EXIT
mount_chroot "$R"
in_root() { chroot "$R" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 "$@"; }

# Everything this project adds to Ubuntu comes as a package, so later updates with apt
# own every file: overlay/, r8q-arch's device services, Wi-Fi and GPU firmware, and the
# apt source of this repository.
log "s20fe-addons package"
"$SRC/scripts/build-debs.sh" addons
cp "$OUTD"/debs/s20fe-addons_*.deb "$R/tmp/"
in_root sh -c 'dpkg -i /tmp/s20fe-addons_*.deb'
rm -f "$R"/tmp/s20fe-addons_*.deb

log "system configuration"
echo "$PHONE_HOSTNAME" > "$R/etc/hostname"
cat > "$R/etc/hosts" <<HOSTS
127.0.0.1 localhost
127.0.1.1 $PHONE_HOSTNAME
::1 localhost ip6-localhost ip6-loopback
HOSTS
# / as ext4; on a btrfs phone the initramfs changes that line (initramfs/s20fe-root.sh)
cat > "$R/etc/fstab" <<FSTAB
# <fs>            <mount>    <type> <options>                                  <dump> <pass>
PARTLABEL=userdata /          ext4  defaults,noatime,errors=remount-ro,x-systemd.growfs 0 1
PARTLABEL=cache    /boot/efi  vfat  umask=0077,noauto,nofail,x-systemd.automount 0 0
FSTAB
mkdir -p "$R/boot/efi"
rm -f "$R/etc/apt/sources.list"
cat > "$R/etc/apt/sources.list.d/ubuntu.sources" <<APT
Types: deb
URIs: $UBUNTU_MIRROR
Suites: $UBUNTU_SUITE $UBUNTU_SUITE-updates $UBUNTU_SUITE-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: $UBUNTU_MIRROR
Suites: $UBUNTU_SUITE-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
APT

# locale + timezone
sed -i "s/^# *\($LOCALE\)/\1/" "$R/etc/locale.gen"
grep -q "^$LOCALE" "$R/etc/locale.gen" || echo "$LOCALE ${LOCALE#*.}" >> "$R/etc/locale.gen"
in_root locale-gen >/dev/null
echo "LANG=$LOCALE" > "$R/etc/default/locale"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$R/etc/localtime"
echo "$TIMEZONE" > "$R/etc/timezone"

# admin user (render: the GPU's /dev/dri/renderD128)
in_root groupadd -f -r render
in_root useradd -m -s /bin/bash -G sudo,adm,dialout,plugdev,render,video "$PHONE_USER"
echo "$PHONE_USER:$PHONE_PASSWORD" | in_root chpasswd
in_root passwd -l root >/dev/null
SSHD="$R/home/$PHONE_USER/.ssh"
install -d -m700 "$SSHD"
: > "$SSHD/authorized_keys"
# the project key (make config); absent in CI builds
[ -f "$WORK/ssh/id_ed25519.pub" ] && cat "$WORK/ssh/id_ed25519.pub" >> "$SSHD/authorized_keys"
if [ -n "${SSH_AUTHORIZED_KEYS_FILE:-}" ] && [ -f "/hostkeys/$(basename "$SSH_AUTHORIZED_KEYS_FILE")" ]; then
  cat "/hostkeys/$(basename "$SSH_AUTHORIZED_KEYS_FILE")" >> "$SSHD/authorized_keys"
fi
chmod 600 "$SSHD/authorized_keys"
in_root chown -R "$PHONE_USER:$PHONE_USER" "/home/$PHONE_USER/.ssh"
# this phone's own setting, so not in the s20fe-addons package
printf "PasswordAuthentication %s\nKbdInteractiveAuthentication %s\n" "${SSH_PASSWORD_AUTH:-yes}" "${SSH_PASSWORD_AUTH:-yes}" > "$R/etc/ssh/sshd_config.d/20-s20fe-auth.conf"
# fresh host keys for this build
rm -f "$R"/etc/ssh/ssh_host_*
in_root ssh-keygen -A >/dev/null

# networking: systemd-networkd via netplan (Wi-Fi) + r8q's static usb0 gadget
ln -sf ../run/systemd/resolve/stub-resolv.conf "$R/etc/resolv.conf"
if [ -n "${WIFI_SSID:-}" ]; then
  # netplan's networkd backend cannot match Wi-Fi by driver, so a .link file gives
  # the QCA6390 a fixed name and a fixed MAC (ath11k picks a random one per boot
  # on this phone, which would change the DHCP address every boot).
  cat > "$R/etc/systemd/network/10-r8q-wlan.link" <<LINK
[Match]
Driver=ath11k_pci

[Link]
Name=wlan0
MACAddress=$WIFI_MAC
LINK
  python3 - "$R/etc/netplan/50-wifi.yaml" <<'PY'
import json, os, sys
e = os.environ
y = f"""network:
  version: 2
  renderer: networkd
  wifis:
    wlan0:
      regulatory-domain: {json.dumps(e.get('WIFI_COUNTRY') or 'US')}
      dhcp4: true
      optional: true
      access-points:
        {json.dumps(e['WIFI_SSID'])}:
          password: {json.dumps(e['WIFI_PASSWORD'])}
"""
open(sys.argv[1], "w").write(y)
PY
  chmod 600 "$R/etc/netplan/50-wifi.yaml"
else
  warn "WIFI_SSID is empty: no Wi-Fi config (USB networking only). Set it in config.env and rebuild."
fi

# services (s20fe-addons enabled its own)
echo "SSH_USER=$PHONE_USER" > "$R/etc/s20fe/ssh-user.conf"
in_root systemctl enable systemd-networkd systemd-resolved systemd-timesyncd avahi-daemon >/dev/null 2>&1
in_root systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target \
  suspend-then-hibernate.target >/dev/null 2>&1
mkdir -p "$R/var/log/journal"

# AMOLED: console off after SCREEN_OFF_MINUTES, on by touch / button (s20fe-screen)
cat > "$R/etc/s20fe/screen.conf" <<SCR
SCREEN_OFF_MINUTES=${SCREEN_OFF_MINUTES:-1}
SCREEN_ROTATE=${SCREEN_ROTATE:-1}
CONSOLE_FONT=${CONSOLE_FONT:-Uni2-TerminusBold24x12}
CONSOLE_FONT_DOUBLE=${CONSOLE_FONT_DOUBLE:-yes}
SCR

# swap: zram (s20fe-zram.service) and the swap file /swapfile (s20fe-mkswap.service);
# both read /etc/s20fe/swap.conf at boot, so editing it and rebooting changes them
printf 'SWAP_SIZE=%s\nZRAM_SIZE=%s\n' "${SWAP_SIZE:-0}" "${ZRAM_SIZE:-50%}" > "$R/etc/s20fe/swap.conf"
in_root systemctl enable swapfile.swap s20fe-zram.service >/dev/null 2>&1

# battery charge limit: initial values for the max77705_charger thresholds
# (changeable at runtime in /sys/class/power_supply/max77705-charger/)
CL=${CHARGE_LIMIT:-80}; [ "$CL" -ge 1 ] && [ "$CL" -le 100 ] || CL=100
CR=${CHARGE_RESUME:-$((CL - 5))}; [ "$CR" -lt "$CL" ] || CR=0
cat > "$R/etc/modprobe.d/s20fe-charge-limit.conf" <<MOD
# Stop charging at charge_end_threshold %, resume at charge_start_threshold %
# (set from CHARGE_LIMIT / CHARGE_RESUME in config.env). 100 = no limit.
options max77705_charger charge_end_threshold=$CL charge_start_threshold=$CR
MOD
# 9 V charging and the charge current limit in mA (read by r8q-battery.service at boot)
printf 'FAST_CHARGE=%s\nCHARGE_CURRENT=%s\n' "${FAST_CHARGE:-yes}" "${CHARGE_CURRENT:-3150}" > "$R/etc/s20fe/charge.conf"

# device settings and cloudupdate source
printf 'DTB_VARIANT=%s\nGPU=%s\nCDSP=%s\n' "${DTB_VARIANT:-simpledrm}" "${GPU:-yes}" "${CDSP:-yes}" > "$R/etc/s20fe/device.conf"
echo "REPO=${CLOUDUPDATE_REPO:-andpushkin/s20fe-play}" > "$R/etc/s20fe/cloudupdate.conf"
# cloudupdate installs only releases signed with this key (ssh-keygen -Y verify)
SIGNPUB="$SRC/${RELEASE_SIGNING_PUBKEY:-keys/release-signing.pub}"
if [ -s "$SIGNPUB" ]; then
  printf 's20fe-release namespaces="s20fe-release" %s\n' "$(cut -d' ' -f1,2 "$SIGNPUB")" > "$R/etc/s20fe/release-signers"
else
  warn "no release signing key ($SIGNPUB): cloudupdate will refuse every release"
fi

# build stamp (lets `make update` / cloudupdate tell which build is running)
cat > "$R/etc/s20fe-release" <<REL
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BUILD_GIT=$(git -C "$SRC" describe --always --dirty 2>/dev/null || echo unknown)
REL

# first-boot identity + cleanup
: > "$R/etc/machine-id"
rm -f "$R/var/lib/dbus/machine-id"
in_root apt-get clean
rm -rf "$R/var/lib/apt/lists/"* "$R/tmp/"* "$R/root/.bash_history"

umount_chroot "$R"; trap - EXIT
log "packing rootfs"
tar -C "$R" --numeric-owner --xattrs --xattrs-include='*' --acls -cf - . | zstd -q -T0 -10 -f -o "$OUTD/rootfs-base.tar.zst"
rm -rf "$R"
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$OUTD/rootfs-base.tar.zst"
log "base rootfs ready: work/out/rootfs-base.tar.zst ($(ls -sh "$OUTD/rootfs-base.tar.zst" | cut -d' ' -f1))"
