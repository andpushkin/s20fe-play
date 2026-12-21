#!/usr/bin/env bash
# Put a kernel that worked back on a phone that no longer starts (make rescue-kernel).
# Writes only the boot partition (CACHE), in download mode: Ubuntu and its files stay.
#
#   rescue-kernel.sh [DEB]           DEB: an s20fe-kernel package, default the newest in work/rescue
#   rescue-kernel.sh --build [DEB]   only make work/rescue/esp.simg, do not flash
#
# The packages of the last builds are on the GitHub releases page. Runs in the builder
# container as root.
. "$(dirname "$0")/lib.sh"
[ "$(id -u)" = 0 ] || die "run as root in the container"
FLASH=1; [ "${1:-}" != --build ] || { FLASH=; shift; }
R=$WORK/rescue; mkdir -p "$R"
DEB=${1:-$(find "$R" -maxdepth 1 -name 's20fe-kernel_*.deb' -printf '%T@ %p\n' | sort -n | tail -1 | cut -d' ' -f2-)}
[ -s "$DEB" ] || die "no kernel package: put an s20fe-kernel_*.deb that worked into work/rescue/"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
dpkg-deb -x "$DEB" "$T"
K=$T/usr/lib/s20fe-kernel DTB=$T/usr/lib/s20fe-kernel/r8q-${DTB_VARIANT:-simpledrm}.dtb
[ -s "$K/Image" ] && [ -s "$DTB" ] || die "$DEB has no kernel or no $(basename "$DTB")"

log "boot partition with $(basename "$DEB")"
rm -f "$R/esp.img"
truncate -s $((153600 * 4096)) "$R/esp.img"      # the CACHE partition, as in make-images.sh
mkfs.vfat -F 32 -S 4096 -n R8QESP "$R/esp.img" >/dev/null
export MTOOLS_SKIP_CHECK=1
mmd   -i "$R/esp.img" ::/EFI ::/EFI/BOOT
mcopy -i "$R/esp.img" "$K/Image" ::/EFI/BOOT/BOOTAA64.EFI
mcopy -i "$R/esp.img" "$DTB" ::/r8q.dtb
mcopy -n -i "$R/esp.img" ::/EFI/BOOT/BOOTAA64.EFI "$T/check" && cmp "$T/check" "$K/Image" || die "the image is damaged"
img2simg "$R/esp.img" "$R/esp.simg" 4096
rm -f "$R/esp.img"
chown -R "${HOST_UID:-0}:${HOST_GID:-0}" "$R"
[ -n "$FLASH" ] || { log "work/rescue/esp.simg is ready"; exit 0; }

log "waiting for the phone in DOWNLOAD mode (hold Volume Down + Side until the screen goes off,"
log "then at once Volume Up + Volume Down; short-press Volume Up on the warning)"
for _ in $(seq 90); do heimdall detect >/dev/null 2>&1 && break; sleep 2; done
heimdall detect >/dev/null 2>&1 || die "no download-mode device found (make usb running?)"
heimdall flash --32 "$R/esp.simg"                # 32 = CACHE in the PIT, see flash-os.sh
log "done: the phone restarts with this kernel"
