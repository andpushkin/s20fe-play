#!/usr/bin/env bash
# Add the kernel and the GPU LLM engine to the base rootfs, as packages:
#   work/out/rootfs-base.tar.zst + s20fe-kernel (+ s20fe-llm, s20fe-cdsp) -> work/out/rootfs.tar.zst
# s20fe-llm goes in when the MNN runtime is built (scripts/mnn-build.sh --runtime),
# s20fe-cdsp when FastRPC is built (scripts/cdsp-build.sh).
# Runs in the builder container as root (--privileged: binfmt + chroot).
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/chroot.sh"
[ "$(id -u)" = 0 ] || die "run as root in the container"
for f in rootfs-base.tar.zst modules.tar.zst kernel.release; do
  [ -s "$OUTD/$f" ] || die "missing work/out/$f (make rootfs-base kernel)"
done
KREL="$(cat "$OUTD/kernel.release")"
R=/tmp/rootfs-final
rm -rf "$R"; mkdir -p "$R"
TAR=(--numeric-owner --xattrs --xattrs-include='*' --acls)
zstd -dc "$OUTD/rootfs-base.tar.zst" | tar -C "$R" "${TAR[@]}" -xpf -
log "s20fe-kernel package ($KREL)"
"$SRC/scripts/build-debs.sh" kernel
DEBS=("$OUTD"/debs/s20fe-kernel_*.deb)
if [ -x "$WORK/mnn/phone/llm_demo" ]; then
  log "s20fe-llm package"
  "$SRC/scripts/build-debs.sh" llm
  DEBS+=("$OUTD"/debs/s20fe-llm_*.deb)
else
  warn "no MNN runtime in work/mnn/phone (scripts/mnn-build.sh --runtime): the image has no s20fe-llm"
fi
if [ -x "$WORK/cdsp/phone/usr/bin/cdsp-hello" ]; then
  log "s20fe-cdsp package"
  "$SRC/scripts/build-debs.sh" cdsp
  DEBS+=("$OUTD"/debs/s20fe-cdsp_*.deb)
else
  warn "no FastRPC build in work/cdsp/phone (scripts/cdsp-build.sh): the image has no s20fe-cdsp"
fi
register_qemu_binfmt
mkdir -p "$R/tmp/debs"; cp "${DEBS[@]}" "$R/tmp/debs/"
trap 'umount_chroot "$R"' EXIT
mount_chroot "$R"
# S20FE_NO_ESP: an image build, the kernel goes on the ESP when the image is installed
chroot "$R" /usr/bin/env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 S20FE_NO_ESP=1 \
  sh -c 'dpkg -i /tmp/debs/*.deb'
umount_chroot "$R"; trap - EXIT
rm -r "$R/tmp/debs"
[ -s "$R/usr/lib/modules/$KREL/modules.dep" ] || die "depmod produced no modules.dep"
echo "KERNEL=$KREL" >> "$R/etc/s20fe-release"
cp "$R/etc/s20fe-release" "$OUTD/s20fe-release"
# uid/gid 1000-59999 are the phone's users: outside /home they could change what root runs
BAD=$(find "$R" -xdev -path "$R/home" -prune -o \( -uid +999 -uid -60000 -o -gid +999 -gid -60000 \) -print | head -n 5)
[ -z "$BAD" ] || die "files outside /home are owned by a regular user (uid/gid 1000-59999), e.g.:
$BAD"
log "packing rootfs"
tar -C "$R" "${TAR[@]}" -cf - . | zstd -q -T0 -10 -f -o "$OUTD/rootfs.tar.zst"
rm -rf "$R"
chown "${HOST_UID:-0}:${HOST_GID:-0}" "$OUTD/rootfs.tar.zst" "$OUTD/s20fe-release"
log "rootfs ready: work/out/rootfs.tar.zst ($(ls -sh "$OUTD/rootfs.tar.zst" | cut -d' ' -f1))"
