#!/usr/bin/env bash
# Build this project's Debian packages -> work/out/debs/
#
#   build-debs.sh addons   s20fe-addons (all): every file the project adds to Ubuntu
#                          (overlay/, the r8q-arch device services, Wi-Fi + GPU firmware,
#                          the apt source of this repository and its signing key)
#   build-debs.sh kernel   s20fe-kernel (arm64): kernel, dtbs and modules (after make kernel)
#   build-debs.sh llm      s20fe-llm (arm64): MNN for the GPU, llm-chat and llm-serve
#                          (after scripts/mnn-build.sh --runtime)
#   build-debs.sh cdsp     s20fe-cdsp (arm64): FastRPC for the compute DSP, cdsp-hello
#                          (after scripts/cdsp-build.sh)
#
# Versions come from the time of the last commit that changed a package's inputs, so a
# package that did not change keeps its version and apt does not reinstall it.
# Uncommitted changes add .local<now>. Runs in the builder container (as you or root).
. "$(dirname "$0")/lib.sh"
umask 022
P=$SRC/packaging
DEBS=$OUTD/debs
REPO=${CLOUDUPDATE_REPO:-andpushkin/s20fe-play}
mkdir -p "$DEBS"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# stamp PATH... -> YYYYMMDDHHMMSS (UTC) of the last commit touching PATH, plus .localNOW
# when PATH has uncommitted changes. CI needs the full history (fetch-depth: 0).
stamp() {
  local t
  t=$(cd "$SRC" && TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d%H%M%S -- "$@" 2>/dev/null || true)
  [ -n "$t" ] || t=0
  if [ -n "$(cd "$SRC" && git status --porcelain -- "$@" 2>/dev/null)" ]; then
    t="$t.local$(date -u +%Y%m%d%H%M%S)"
  fi
  echo "$t"
}

# build_deb DIR NAME VERSION ARCH [KEY=VALUE...]: fill in DIR/DEBIAN/control and the
# maintainer scripts, write md5sums, and build work/out/debs/NAME_VERSION_ARCH.deb
build_deb() {
  local d=$1 name=$2 ver=$3 arch=$4; shift 4
  local size f kv
  find "$d" -type d -exec chmod 755 {} +
  size=$(du -sk --exclude=DEBIAN "$d" | cut -f1)
  for f in "$d"/DEBIAN/*; do
    sed -i "s|@VERSION@|$ver|g; s|@SIZE@|$size|g; s|@REPO@|$REPO|g" "$f"
    for kv in "$@"; do sed -i "s|@${kv%%=*}@|${kv#*=}|g" "$f"; done
    ! grep -q '@[A-Z_]*@' "$f" || die "$f: unfilled placeholder $(grep -o '@[A-Z_]*@' "$f" | head -1)"
  done
  (cd "$d" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | sort -z | xargs -0 -r md5sum) > "$d/DEBIAN/md5sums"
  rm -f "$DEBS/${name}_"*.deb
  # GitHub renames release assets with characters like + or ~, so keep the file name plain
  local out="$DEBS/${name}_${ver//[^A-Za-z0-9.-]/.}_${arch}.deb"
  dpkg-deb --root-owner-group -Zxz --build "$d" "$out" >/dev/null
  log "$(basename "$out") ($(du -h "$out" | cut -f1))"
}

addons() {
  fetch_r8q_arch
  local D=$T/s20fe-addons RO
  mkdir -p "$D/DEBIAN"
  cp -a --no-preserve=ownership "$SRC/overlay/." "$D/"

  # device services from r8q-arch, with the Ubuntu paths and ordering
  RO="$R8Q/rootfs"
  install -Dm644 "$RO/etc/systemd/system/r8q-wifi.service"       "$D/etc/systemd/system/r8q-wifi.service"
  install -Dm644 "$RO/etc/systemd/system/r8q-usb-gadget.service" "$D/etc/systemd/system/r8q-usb-gadget.service"
  install -Dm755 "$RO/usr/local/sbin/r8q-usb-gadget-up.sh"       "$D/usr/local/sbin/r8q-usb-gadget-up.sh"
  install -Dm644 "$RO/etc/modprobe.d/r8q-wifi-blacklist.conf"    "$D/etc/modprobe.d/r8q-wifi-blacklist.conf"
  install -Dm644 "$RO/etc/modprobe.d/r8q-camera-blacklist.conf"  "$D/etc/modprobe.d/r8q-camera-blacklist.conf"
  install -Dm644 "$RO/etc/tmpfiles.d/50-r8q-cpuidle.conf"        "$D/etc/tmpfiles.d/50-r8q-cpuidle.conf"
  install -Dm644 "$RO/etc/sysctl.d/50-r8q-printk.conf"           "$D/etc/sysctl.d/50-r8q-printk.conf"
  install -Dm644 "$RO/etc/systemd/journald.conf.d/r8q-sync.conf" "$D/etc/systemd/journald.conf.d/r8q-sync.conf"
  install -Dm644 "$RO/etc/systemd/network/20-usb0.network"       "$D/etc/systemd/network/20-usb0.network"
  install -Dm755 "$RO/usr/local/sbin/r8q-noidle.sh"              "$D/usr/local/sbin/r8q-noidle.sh"
  install -Dm644 "$RO/etc/systemd/system/r8q-noidle.service"     "$D/etc/systemd/system/r8q-noidle.service"
  sed -i 's|/usr/bin/modprobe|/usr/sbin/modprobe|g; s|^After=r8q-battery.service r8q-touch.service|After=r8q-battery.service|' \
    "$D/etc/systemd/system/r8q-wifi.service"
  sed -i 's|^After=multi-user.target|After=r8q-battery.service\nWants=r8q-battery.service|' \
    "$D/etc/systemd/system/r8q-usb-gadget.service"
  printf '\n[Link]\nRequiredForOnline=no\n' >> "$D/etc/systemd/network/20-usb0.network"

  # Wi-Fi and GPU firmware. Under firmware/updates/, which the kernel searches first, so
  # it does not clash with Ubuntu's linux-firmware package if that is installed.
  local f FW=$D/usr/lib/firmware/updates
  for f in amss.bin board-2.bin m3.bin; do
    [ -s "$WORK/fw/$f" ] || curl -fsSL --create-dirs -o "$WORK/fw/$f" "$LINUX_FIRMWARE_URL/ath11k/QCA6390/hw2.0/$f"
    install -Dm644 "$WORK/fw/$f" "$FW/ath11k/QCA6390/hw2.0/$f"
  done
  for f in a650_sqe.fw a650_gmu.bin; do
    [ -s "$WORK/fw/$f" ] || curl -fsSL --create-dirs -o "$WORK/fw/$f" "$LINUX_FIRMWARE_URL/qcom/$f"
    install -Dm644 "$WORK/fw/$f" "$FW/qcom/$f"
  done

  # apt source: the latest GitHub release of this repository is a signed apt repository
  local KEY=$SRC/${APT_SIGNING_PUBKEY:-keys/apt-signing.asc}
  [ -s "$KEY" ] || die "no apt signing key $KEY (see README, Forks and new keys)"
  mkdir -p "$D/usr/share/keyrings" "$D/etc/apt/sources.list.d"
  gpg --dearmor < "$KEY" > "$D/usr/share/keyrings/s20fe-archive-keyring.gpg"
  cat > "$D/etc/apt/sources.list.d/s20fe.sources" <<SRC
# The phone's own packages (s20fe-addons, s20fe-kernel, s20fe-llm), built by GitHub CI
# and published with each release of https://github.com/$REPO
Types: deb
URIs: https://github.com/$REPO/releases/latest/download/
Suites: /
Signed-By: /usr/share/keyrings/s20fe-archive-keyring.gpg
SRC

  # files in /etc are configuration files: apt asks before replacing ones you edited
  (cd "$D" && find etc -type f | sed 's|^|/|' | sort) > "$D/DEBIAN/conffiles"
  local sums
  sums=$(cd "$D" && find etc -type f | sort | while read -r f; do echo "$(md5sum < "$f" | cut -d' ' -f1) /$f"; done)
  install -m644 "$P/addons/control" "$D/DEBIAN/control"
  install -m755 "$P/addons/postinst" "$P/addons/prerm" "$D/DEBIAN/"
  # the checksums go into preinst (a multi-line value, so not through sed)
  awk -v s="$sums" '$0 == "@CONFFILE_MD5SUMS@" { print s; next } { print }' "$P/addons/preinst" > "$D/DEBIAN/preinst"
  chmod 755 "$D/DEBIAN/preinst"
  build_deb "$D" s20fe-addons \
    "1.$(stamp overlay packaging/addons scripts/build-debs.sh versions.env keys)" all
}

kernel() {
  for f in Image r8q-simpledrm.dtb r8q-msm.dtb modules.tar.zst kernel.release; do
    [ -s "$OUTD/$f" ] || die "missing work/out/$f (make kernel)"
  done
  local KREL D=$T/s20fe-kernel
  KREL=$(cat "$OUTD/kernel.release")
  mkdir -p "$D/DEBIAN" "$D/usr/lib/s20fe-kernel"
  zstd -dc "$OUTD/modules.tar.zst" | tar -C "$D/usr" --no-same-owner -xf -
  [ -d "$D/usr/lib/modules/$KREL/kernel" ] || die "modules.tar.zst has no lib/modules/$KREL"
  # depmod's index files are made on the phone by postinst
  find "$D/usr/lib/modules/$KREL" -maxdepth 1 -name 'modules.*' \
    ! -name modules.order ! -name modules.builtin ! -name modules.builtin.modinfo -delete
  install -m644 "$OUTD/Image" "$OUTD/r8q-simpledrm.dtb" "$OUTD/r8q-msm.dtb" "$D/usr/lib/s20fe-kernel/"
  echo "$KREL" > "$D/usr/lib/s20fe-kernel/kernel.release"
  install -m644 "$P/kernel/control" "$D/DEBIAN/control"
  install -m755 "$P/kernel/preinst" "$P/kernel/postinst" "$P/kernel/postrm" "$D/DEBIAN/"
  # keeps a new kernel once it works, or goes back to the previous one
  install -m755 "$P/kernel/kernel-check" "$D/usr/lib/s20fe-kernel/"
  install -Dm644 "$P/kernel/s20fe-kernel-check.service" "$D/usr/lib/systemd/system/s20fe-kernel-check.service"
  mkdir -p "$D/usr/lib/systemd/system/multi-user.target.wants"
  ln -s ../s20fe-kernel-check.service "$D/usr/lib/systemd/system/multi-user.target.wants/"
  # a kernel release like 7.4.0-rc1 sorts before 7.4.0 when written 7.4.0~rc1
  build_deb "$D" s20fe-kernel \
    "${KREL//-/\~}.s20fe$(stamp linux-snapdragon865 versions.env config/server.config initramfs scripts/build-kernel.sh scripts/lib.sh Dockerfile packaging/kernel scripts/build-debs.sh)" \
    arm64 "KREL=$KREL"
}

llm() {
  local M=$WORK/mnn/phone D=$T/s20fe-llm MNN f
  [ -x "$M/llm_demo" ] || die "missing work/mnn/phone/llm_demo (scripts/mnn-build.sh --runtime)"
  MNN=$(sed -n 's/^MNN_COMMIT=//p' "$SRC/scripts/mnn-build.sh")
  [ -x "$M/mnncli" ] || die "missing work/mnn/phone/mnncli (scripts/mnn-build.sh --runtime)"
  mkdir -p "$D/DEBIAN" "$D/usr/lib/s20fe-llm" "$D/usr/bin" "$D/usr/lib/systemd/user"
  for f in llm_demo llm_bench mnncli; do install -m755 "$M/$f" "$D/usr/lib/s20fe-llm/"; done
  for f in "$M"/lib*.so; do install -m644 "$f" "$D/usr/lib/s20fe-llm/"; done
  install -m755 "$SRC/scripts/llm-chat.sh" "$D/usr/bin/llm-chat"
  install -m755 "$SRC/scripts/llm-serve.sh" "$D/usr/bin/llm-serve"
  for f in llm-serve.socket llm-serve-proxy.service llm-serve.service; do
    install -m644 "$P/llm/$f" "$D/usr/lib/systemd/user/"
  done
  install -m644 "$P/llm/control" "$D/DEBIAN/control"
  install -m755 "$P/llm/postinst" "$D/DEBIAN/postinst"
  build_deb "$D" s20fe-llm \
    "1.$(stamp scripts/mnn-build.sh scripts/mnn scripts/llm-chat.sh scripts/llm-serve.sh packaging/llm scripts/build-debs.sh)" \
    arm64 "MNN=${MNN:0:12}"
}

cdsp() {
  local C=$WORK/cdsp/phone D=$T/s20fe-cdsp FR
  [ -x "$C/usr/bin/cdsp-hello" ] || die "missing work/cdsp/phone (scripts/cdsp-build.sh)"
  FR=$(sed -n 's/^FASTRPC_COMMIT=//p' "$SRC/scripts/cdsp-build.sh")
  mkdir -p "$D/DEBIAN"
  cp -a --no-preserve=ownership "$C/." "$D/"
  install -m644 "$P/cdsp/control" "$D/DEBIAN/control"
  install -m755 "$P/cdsp/postinst" "$P/cdsp/postrm" "$D/DEBIAN/"
  build_deb "$D" s20fe-cdsp \
    "1.$(stamp scripts/cdsp-build.sh tools/cdsp tools/cdsp-llm packaging/cdsp scripts/build-debs.sh)" \
    arm64 "FASTRPC=${FR:0:12}"
}

case "${1:-}" in
  addons|kernel|llm|cdsp) "$1" ;;
  *) die "usage: build-debs.sh addons|kernel|llm|cdsp" ;;
esac
