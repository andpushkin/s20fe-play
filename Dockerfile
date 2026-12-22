# Builder/flasher image for turning a Galaxy S20 FE 5G (Snapdragon, r8q) into an
# Ubuntu server. Contains every tool the Makefile needs: kernel + UEFI toolchains,
# Heimdall (Samsung download mode), adb, avbtool, mmdebstrap + qemu (arm64 rootfs),
# and filesystem tools. Sources are NOT baked in: they live in ./work (bind mount).
FROM ubuntu:26.04

ARG DEBIAN_FRONTEND=noninteractive
ARG HEIMDALL_REF=v2.2.2

# Allow arm64 packages from ports.ubuntu.com (only used for busybox-static:arm64,
# the initramfs shell).
RUN sed -i '/^Components:/a Architectures: amd64' /etc/apt/sources.list.d/ubuntu.sources \
 && printf 'Types: deb\nURIs: http://ports.ubuntu.com/ubuntu-ports\nSuites: resolute resolute-updates resolute-security\nComponents: main universe\nArchitectures: arm64\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n' \
      > /etc/apt/sources.list.d/ports.sources \
 && dpkg --add-architecture arm64

RUN apt-get update && apt-get install -y --no-install-recommends \
      # general
      ca-certificates curl wget git xz-utils zstd bzip2 cpio file rsync patch \
      sudo less nano jq python3 python3-venv python3-pip python3-git openssl \
      # kernel (LLVM=1)
      build-essential bc bison flex libssl-dev libelf-dev kmod dwarves \
      clang lld llvm device-tree-compiler \
      # Mu-Silicium UEFI (edk2 / stuart)
      mono-devel uuid-dev nasm gcc-aarch64-linux-gnu gettext locales gnupg \
      # phone tools
      adb fastboot usbutils libusb-1.0-0 \
      # rootfs + install
      mmdebstrap qemu-user arch-test ubuntu-keyring \
      dosfstools e2fsprogs btrfs-progs mtools util-linux fdisk gdisk parted \
      # networking to the phone over USB
      iproute2 iptables iputils-ping openssh-client sshpass \
 && apt-get install -y --no-install-recommends busybox-static:arm64 \
 && rm -rf /var/lib/apt/lists/* \
 && locale-gen en_US.UTF-8

# Heimdall (Grimler fork). 2.2.2+ is needed for 2020+ Samsung bootloaders; Ubuntu ships 2.1.
RUN apt-get update && apt-get install -y --no-install-recommends cmake libusb-1.0-0-dev zlib1g-dev pkg-config \
 && git clone --depth 1 -b ${HEIMDALL_REF} https://git.sr.ht/~grimler/Heimdall /tmp/heimdall \
 # Over usbipd (Windows->WSL) the 100 ms timeout for zero-length packets between 30 MiB
 # sequences is too short while the phone writes to flash; give them 5 s.
 && sed -i 's/kDefaultTimeoutEmptyTransfer = 100/kDefaultTimeoutEmptyTransfer = 5000/' /tmp/heimdall/heimdall/source/BridgeManager.h \
 && grep -q 'kDefaultTimeoutEmptyTransfer = 5000' /tmp/heimdall/heimdall/source/BridgeManager.h \
 && cmake -S /tmp/heimdall -B /tmp/heimdall/build -DCMAKE_BUILD_TYPE=Release -DDISABLE_FRONTEND=ON \
 && cmake --build /tmp/heimdall/build -j"$(nproc)" \
 && install -m755 /tmp/heimdall/build/bin/heimdall /usr/local/bin/heimdall \
 && rm -rf /tmp/heimdall /var/lib/apt/lists/*

# avbtool (AOSP) to build a verification-disabled vbmeta image.
RUN curl -fsSL 'https://android.googlesource.com/platform/external/avb/+/refs/heads/main/avbtool.py?format=TEXT' \
      | base64 -d > /usr/local/bin/avbtool && chmod 755 /usr/local/bin/avbtool \
 && avbtool version

# Python env for Mu-Silicium's edk2 pytools (same pins as its pip-requirements.txt).
RUN python3 -m venv /opt/venv \
 && /opt/venv/bin/pip install --no-cache-dir \
      'edk2-pytool-library~=0.23.17' 'edk2-pytool-extensions~=0.31.2' \
      'antlr4-python3-runtime==4.13.2' 'regex==2026.9.29' 'pefile~=2024.8.26' coloredlogs \
      GitPython

# Static arm64 busybox for the kernel's embedded initramfs.
RUN f=$(dpkg -L busybox-static:arm64 | grep -E '/bin/busybox$' | head -1); \
    install -Dm755 "$f" /opt/arm64/busybox && file /opt/arm64/busybox | grep -q aarch64

# Mono's TLS (BTLS) does not use the system CA store and Ubuntu 26.04 dropped
# ca-certificates-mono/cert-sync: give it the OpenSSL-hashed system certs directly.
# (Mu-Silicium fetches nasm/iasl through NuGet over HTTPS.)
RUN mkdir -p /usr/share/.mono/new-certs/Trust \
 && cp -L /etc/ssl/certs/*.[0-9] /usr/share/.mono/new-certs/Trust/

# img2simg: Android sparse images, so download mode can write the OS partitions directly.
RUN apt-get update && apt-get install -y --no-install-recommends android-sdk-libsparse-utils \
 && rm -rf /var/lib/apt/lists/*

ENV LANG=en_US.UTF-8 CLANGPDB_AARCH64_PREFIX=aarch64-linux-gnu- PATH=/opt/venv/bin:$PATH
WORKDIR /src
