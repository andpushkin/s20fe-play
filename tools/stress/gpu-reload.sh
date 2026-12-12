#!/bin/bash
# gpu-reload.sh [N] : loads a model onto the GPU N times with MNN's llm_bench (512-token
# prompt, 64 tokens out, -load true), with hog.py holding available memory near 600 MB
# (HOG=0: no hog). MODEL= a model folder in ~/models (default Ornith-1.5-9B-MNN).
# Model loading is when the crashes used to hit. Run as root, it runs as the owner of
# this directory.
set -u
D=$(dirname "$(readlink -f "$0")")
[ "$(id -u)" = 0 ] && exec runuser -u "$(stat -c %U "$D")" -- env HOME="$(getent passwd "$(stat -c %U "$D")" | cut -d: -f6)" HOG="${HOG:-1}" MODEL="${MODEL:-}" "$0" "$@"
N=${1:-25}; M=~/models/${MODEL:-Ornith-1.5-9B-MNN}; MNN=/usr/lib/s20fe-llm
[ -f "$M/config.json" ] || { echo "no model $M" >&2; exit 1; }
H=""; [ "${HOG:-1}" = 1 ] && { python3 "$D/hog.py" 86400 600 & H=$!; }
trap '[ -n "$H" ] && kill $H 2>/dev/null' EXIT
for i in $(seq "$N"); do
  r=$(cd "$M" && LD_LIBRARY_PATH=$MNN LD_PRELOAD=$MNN/libMNN_CL.so $MNN/llm_bench -m config.json -a opencl -p 512 -n 64 -rep 1 -load true 2>&1 |
    grep -E '^\| ' | grep -v -E '^\| *(model|:?-)' | awk -F'|' '{print $7 $8}' | tr -s ' ' | tr '\n' ' ')
  echo "$(date +%T) load $i/$N: $r"
done
echo "$(date +%T) all $N loads done"
