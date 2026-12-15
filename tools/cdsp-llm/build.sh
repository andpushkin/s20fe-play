#!/bin/sh
# Build cdsp-llm: the DSP kernel with upstream LLVM (clang + ld.lld for Hexagon) and the CPU
# library against qualcomm/fastrpc (headers in $FASTRPC/include/fastrpc, libcdsprpc in $FASTRPC/lib).
# CC / HEXAGON_CLANG / LLD can be overridden; SKIP_DSP=1 or SKIP_CPU=1 build only one side.
set -eu
FASTRPC=${FASTRPC:-/usr}
CC=${CC:-cc}
HEXAGON_CLANG=${HEXAGON_CLANG:-clang}
LLD=${LLD:-ld.lld}
cd "$(dirname "$0")"
if [ "${SKIP_DSP:-0}" != 1 ]; then
  "$HEXAGON_CLANG" --target=hexagon-unknown-none-elf -mv66 -mhvx -mhvx-length=128b -G0 -O2 -fPIC \
    -ffreestanding -fno-builtin -Wall -c cdsp_llm_skel.c -o cdsp_llm_skel.o
  "$LLD" -shared -soname libcdsp_llm_skel.so --hash-style=sysv --no-rosegment -z norelro \
    -z max-page-size=0x1000 -z separate-loadable-segments -z nognustack \
    -o libcdsp_llm_skel.so cdsp_llm_skel.o
  truncate -s %8192 libcdsp_llm_skel.so    # the DSP loader maps whole pages of the file
fi
if [ "${SKIP_CPU:-0}" != 1 ]; then
  LIBDIR=${FASTRPC_LIBDIR:-$FASTRPC/lib}
  "$CC" -O3 -Wall -fPIC -shared -I "$FASTRPC/include/fastrpc" -o libcdsp_llm.so cdsp_llm.c \
    -L "$LIBDIR" -lcdsprpc -lpthread -lm
  "$CC" -O3 -Wall -DCL_TEST -I "$FASTRPC/include/fastrpc" -o cdsp-llm-selftest cdsp_llm.c \
    -L "$LIBDIR" -lcdsprpc -lpthread -lm
fi
