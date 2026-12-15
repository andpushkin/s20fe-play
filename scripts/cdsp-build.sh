#!/usr/bin/env bash
# Build the CPU side of FastRPC for the phone's compute DSP (cDSP), the cdsp-hello example and
# cdsp-llm (Qwen on the DSP), staged for the s20fe-cdsp package (scripts/build-debs.sh cdsp):
#   - qualcomm/fastrpc (libcdsprpc, headers, fastrpc-healthcheck), arm64 -> work/cdsp/phone
#   - tools/cdsp: the example's DSP skeleton (Hexagon v66, upstream LLVM) and its CPU side
#   - tools/cdsp-llm: the 4-bit matrix kernel for the DSP, libcdsp_llm.so and cdsp-qwen
# Runs on the host, everything in Docker: an arm64 cross build on a PC (or CI), a native
# build on the phone itself.
#
# fastrpc is pinned here (not in versions.env, which would rebuild the kernel).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
FASTRPC_REPO=https://github.com/qualcomm/fastrpc.git
FASTRPC_COMMIT=cee3789f0dad7238908acf3c6fded7d17a71ba6a
C="$HERE/work/cdsp"
IMAGE=s20fe-cdsp-build
UG="$(id -u):$(id -g)"
log() { printf '\033[1;32m[*]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

# ---- source at the pinned commit ----
mkdir -p "$C"
if [ ! -d "$C/src/.git" ]; then
  log "fetching qualcomm/fastrpc ${FASTRPC_COMMIT:0:12}"
  git init -q "$C/src"
  git -C "$C/src" remote add origin "$FASTRPC_REPO"
fi
if ! git -C "$C/src" cat-file -e "$FASTRPC_COMMIT^{commit}" 2>/dev/null; then
  git -C "$C/src" fetch -q --depth 1 origin "$FASTRPC_COMMIT"
fi
git -C "$C/src" checkout -q -f "$FASTRPC_COMMIT"
git -C "$C/src" clean -q -fdx

# ---- build image: native on an arm64 host, aarch64 cross toolchain elsewhere ----
# CDSP_CROSS=1/0 forces the cross/native build (default: native on an arm64 host)
case "${CDSP_CROSS:-}:$(uname -m)" in
  1:*) CROSS=1 ;;
  0:*|:aarch64|:arm64) CROSS=0 ;;
  *) CROSS=1 ;;
esac
log "docker image $IMAGE ($([ $CROSS = 1 ] && echo 'aarch64 cross toolchain' || echo native), clang/lld for Hexagon)"
if [ "$CROSS" = 1 ]; then
  docker build -q -t "$IMAGE" - >/dev/null <<'EOF'
FROM ubuntu:26.04
RUN sed -i 's/^Types: deb$/Types: deb\nArchitectures: amd64/' /etc/apt/sources.list.d/ubuntu.sources && \
    printf 'Types: deb\nURIs: http://ports.ubuntu.com/ubuntu-ports\nSuites: resolute resolute-updates resolute-security\nComponents: main universe\nArchitectures: arm64\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' \
      > /etc/apt/sources.list.d/ports.sources && dpkg --add-architecture arm64 && \
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      gcc-aarch64-linux-gnu libc6-dev-arm64-cross make autoconf automake libtool pkg-config \
      libyaml-dev:arm64 libbsd-dev:arm64 clang lld >/dev/null && rm -rf /var/lib/apt/lists/*
EOF
  HOSTCFG="--host=aarch64-linux-gnu"
  CC_ARM=aarch64-linux-gnu-gcc
  PKGCFG="PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig"
else
  docker build -q -t "$IMAGE" - >/dev/null <<'EOF'
FROM ubuntu:26.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      gcc libc6-dev make autoconf automake libtool pkg-config libyaml-dev libbsd-dev clang lld \
      >/dev/null && rm -rf /var/lib/apt/lists/*
EOF
  HOSTCFG=""
  CC_ARM=gcc
  PKGCFG=""
fi

# ---- qualcomm/fastrpc ----
log "building qualcomm/fastrpc (arm64)"
rm -rf "$C/stage"
docker run --rm -u "$UG" -v "$C:/c" -w /c/src "$IMAGE" sh -ec "
  autoreconf -is >/c/autoreconf.log 2>&1
  env $PKGCFG CFLAGS='-O2 -Wall -pipe' ./configure $HOSTCFG --prefix=/usr \
    --libdir=/usr/lib/aarch64-linux-gnu --sysconfdir=/etc >/c/configure.log
  make -j\$(nproc) >/c/build.log 2>&1
  make install DESTDIR=/c/stage >/c/install.log 2>&1" \
  || die "fastrpc build failed, see work/cdsp/{autoreconf,configure,build,install}.log"

# ---- cdsp-hello: the DSP skeleton (Hexagon v66) and the CPU side, against the staged library ----
log "building cdsp-hello (tools/cdsp)"
rm -rf "$C/hello" && mkdir -p "$C/hello" && cp "$HERE"/tools/cdsp/*.c "$C/hello/"
docker run --rm -u "$UG" -v "$C:/c" -w /c/hello "$IMAGE" sh -ec "
  clang --target=hexagon-unknown-none-elf -mv66 -mhvx -mhvx-length=128b -G0 -O2 -fPIC \
    -ffreestanding -fno-builtin -c npuhello_skel.c -o npuhello_skel.o
  ld.lld -shared -soname libnpuhello_skel.so --hash-style=sysv --no-rosegment -z norelro \
    -z max-page-size=0x1000 -z separate-loadable-segments -z nognustack \
    -o libnpuhello_skel.so npuhello_skel.o
  truncate -s %8192 libnpuhello_skel.so
  $CC_ARM -O2 -I/c/stage/usr/include/fastrpc -o npuhello npuhello.c \
    -L/c/stage/usr/lib/aarch64-linux-gnu -lcdsprpc" \
  || die "cdsp-hello build failed"

# ---- cdsp-llm: the DSP matrix kernel and the CPU library (driven by cdsp-qwen) ----
log "building cdsp-llm (tools/cdsp-llm)"
rm -rf "$C/llm" && mkdir -p "$C/llm" && cp "$HERE"/tools/cdsp-llm/{*.c,build.sh} "$C/llm/"
docker run --rm -u "$UG" -v "$C:/c" -w /c/llm "$IMAGE" sh -ec "
  CC=$CC_ARM FASTRPC=/c/stage/usr FASTRPC_LIBDIR=/c/stage/usr/lib/aarch64-linux-gnu ./build.sh" \
  || die "cdsp-llm build failed"

# ---- stage the package contents ----
P="$C/phone"
rm -rf "$P" && mkdir -p "$P/usr/lib/aarch64-linux-gnu" "$P/usr/include" "$P/usr/bin" "$P/usr/lib/s20fe-cdsp"
S="$C/stage/usr"
for l in cdsprpc adsprpc sdsprpc cdsp_default_listener adsp_default_listener sdsp_default_listener; do
  cp -a "$S"/lib/aarch64-linux-gnu/lib$l.so* "$P/usr/lib/aarch64-linux-gnu/"
done
cp -a "$S/include/fastrpc" "$P/usr/include/"
install -m755 "$S/bin/fastrpc-healthcheck" "$P/usr/bin/"
install -m755 "$C/hello/npuhello" "$P/usr/lib/s20fe-cdsp/cdsp-hello"
install -m644 "$C/hello/libnpuhello_skel.so" "$P/usr/lib/s20fe-cdsp/"
install -m644 "$C/llm/libcdsp_llm.so" "$C/llm/libcdsp_llm_skel.so" "$P/usr/lib/s20fe-cdsp/"
install -m755 "$C/llm/cdsp-llm-selftest" "$P/usr/lib/s20fe-cdsp/"
install -m755 "$HERE/tools/cdsp-llm/cdsp-qwen" "$P/usr/bin/"
cat > "$P/usr/bin/cdsp-hello" <<'EOF'
#!/bin/sh
# Run a scalar sum and an HVX vector add on the compute DSP and check the results.
export DSP_LIBRARY_PATH="/usr/lib/s20fe-cdsp;/usr/lib/dsp/cdsp${DSP_LIBRARY_PATH:+;$DSP_LIBRARY_PATH}"
exec /usr/lib/s20fe-cdsp/cdsp-hello "$@"
EOF
chmod 755 "$P/usr/bin/cdsp-hello"
file "$P/usr/lib/aarch64-linux-gnu/libcdsprpc.so.1.0.0" | grep -q 'ARM aarch64' || die "libcdsprpc is not arm64"
file "$P/usr/lib/s20fe-cdsp/libcdsp_llm.so" | grep -q 'ARM aarch64' || die "libcdsp_llm is not arm64"
log "staged in work/cdsp/phone: $(cd "$P" && find . -type f | wc -l) files"
