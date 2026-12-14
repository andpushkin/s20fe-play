#!/bin/sh
# Build the cDSP example: the DSP skeleton with upstream LLVM (clang + ld.lld, e.g. in the
# s20fe builder container) and the CPU side against qualcomm/fastrpc installed in $FASTRPC.
# Run on the phone:  DSP_LIBRARY_PATH="$PWD;/usr/lib/dsp/cdsp" ./npuhello
set -eu
FASTRPC=${FASTRPC:-/usr/local}
cd "$(dirname "$0")"
if command -v clang >/dev/null && command -v ld.lld >/dev/null; then
  clang --target=hexagon-unknown-none-elf -mv66 -mhvx -mhvx-length=128b -G0 -O2 -fPIC \
    -ffreestanding -fno-builtin -c npuhello_skel.c -o npuhello_skel.o
  ld.lld -shared -soname libnpuhello_skel.so --hash-style=sysv --no-rosegment -z norelro \
    -z max-page-size=0x1000 -z separate-loadable-segments -z nognustack \
    -o libnpuhello_skel.so npuhello_skel.o
  truncate -s %8192 libnpuhello_skel.so    # the DSP loader maps whole pages of the file
fi
if [ -r "$FASTRPC/include/fastrpc/remote.h" ]; then
  cc -O2 -I "$FASTRPC/include/fastrpc" -o npuhello npuhello.c -L "$FASTRPC/lib" -lcdsprpc \
    -Wl,-rpath,"$FASTRPC/lib"
fi
