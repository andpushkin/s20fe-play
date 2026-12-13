#!/usr/bin/env bash
# A small Qwen3.5 LLM on the GPU (MNN, OpenCL) that fits next to Frigate. Runs on the phone.
# Ornith-1.5-9B needs about 5.4 GB of the 7 GB RAM and does not fit while Frigate runs;
# Qwen3.5-2B leaves 2 GB free and Qwen3.5-4B about 0.4 GB (see README.md).
#
#   ./qwen.sh get [SIZE]           download Qwen3.5-SIZE-MNN (already 4-bit MNN, from
#                                  huggingface.co/taobao-mnn) to ~/models and write gpu.json
#                                  for OpenCL. SIZE: 0.8B, 2B (default), 4B
#   ./qwen.sh chat [SIZE] [QUESTION]   chat on the GPU (llm-chat; one answer with QUESTION)
#   ./qwen.sh run [SIZE] PROMPT_FILE   one answer with llm_demo and gpu.json, i.e. by hand
#   ./qwen.sh serve [SIZE]         make the llm-serve service (port 8000, OpenAI API) load this
#                                  model instead of Ornith; "./qwen.sh serve ornith" undoes it
#   ./qwen.sh bench [SIZE] [SECONDS]   Frigate alone, then Frigate with the LLM nonstop on the
#                                  GPU (llm_bench pp512+tg128): YOLO ms, detections/s, LLM tok/s,
#                                  free RAM, temperature. Results in ~/frigate/bench/<time>/
#
# To convert a model yourself instead (on the PC, any Hugging Face model, 4-bit):
#   make llm-convert MODEL=Qwen/Qwen3.5-2B      (scripts/llm-convert.sh)
set -euo pipefail
cmd=${1:-}; [ $# -gt 0 ] && shift
SIZE=2B
case "${1:-}" in 0.8B|2B|4B|9B|ornith) SIZE=$1; shift ;; esac
NAME=Qwen3.5-$SIZE-MNN
D=~/models/$NAME
L=/usr/lib/s20fe-llm
log() { printf '\033[1;32m[*]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
need_model() { [ -f "$D/gpu.json" ] || die "no $D/gpu.json: run ./qwen.sh get $SIZE first"; }
llm_loaded() { pgrep -x mnncli >/dev/null || pgrep -x llm_demo >/dev/null || pgrep -x llm_bench >/dev/null; }

get() {
  mkdir -p "$D"
  local repo=taobao-mnn/$NAME
  curl -fsS "https://huggingface.co/api/models/$repo/tree/main?recursive=true" \
    | python3 -c 'import json,sys
for f in json.load(sys.stdin):
    if f["type"] == "file" and f["path"] not in (".gitattributes", "README.md", "LICENSE"):
        print(f["size"], f["path"])' > "$D/.files.txt" || die "cannot list $repo"
  log "downloading $repo ($(awk '{s+=$1} END {printf "%.1f GB", s/1e9}' "$D/.files.txt")) to $D"
  while read -r size path; do
    f="$D/$path"
    [ -f "$f" ] && [ "$(stat -c %s "$f")" = "$size" ] && continue
    echo "  $path"
    curl -fL -sS -C - -o "$f.part" "https://huggingface.co/$repo/resolve/main/$path"
    [ "$(stat -c %s "$f.part")" = "$size" ] || die "$path: size mismatch after download"
    mv "$f.part" "$f"
  done < "$D/.files.txt"
  # OpenCL settings (README "GPU and local LLMs"): backend opencl, fp16, 4-bit weights in memory,
  # thread_num 4 = OpenCL "wide" tuning with buffer memory. Thinking off: the small models loop.
  python3 - "$D" <<'EOF'
import json, os, sys
d = sys.argv[1]
c = json.load(open(os.path.join(d, "config.json")))
c.update(backend_type="opencl", thread_num=4, precision="low", memory="low")
c.setdefault("jinja", {}).setdefault("context", {})["enable_thinking"] = False
json.dump(c, open(os.path.join(d, "gpu.json"), "w"), indent=2)
EOF
  log "done: ./qwen.sh chat $SIZE"
}

case "$cmd" in
  get) get ;;
  chat) need_model; exec llm-chat -m "$NAME" "$@" ;;
  run)
    need_model; p=$(realpath "${1:?usage: qwen.sh run [SIZE] PROMPT_FILE}")
    cd "$D"
    # LD_PRELOAD loads the OpenCL backend; without it MNN quietly runs on the CPU
    LD_LIBRARY_PATH=$L LD_PRELOAD=$L/libMNN_CL.so exec $L/llm_demo gpu.json "$p" ;;
  serve)
    if [ "$SIZE" = ornith ]; then args=""; else need_model
      # a shorter context keeps the KV cache small: the 4B leaves little RAM next to Frigate
      args="-m $NAME"; [ "$SIZE" = 4B ] && args="$args -x 4096"; fi
    mkdir -p ~/.config && printf 'LLM_SERVE_ARGS=%s\n' "$args" > ~/.config/llm-serve.conf
    systemctl --user stop llm-serve-proxy llm-serve 2>/dev/null || true   # unload the old model
    systemctl --user enable -q --now llm-serve.socket
    log "port 8000 now loads ${args:-Ornith-1.5-9B-MNN (the default)} on the first request" ;;
  bench)
    need_model; SECS=${1:-150}
    llm_loaded && die "another LLM is running (llm-chat or llm-serve: systemctl --user stop llm-serve)"
    curl -sf -m 2 localhost:5000/api/stats >/dev/null || die "Frigate is not running (./run.sh)"
    O=${FRIGATE_HOME:-$HOME/frigate}/bench/$(date +%Y%m%d-%H%M%S); mkdir -p "$O"
    sampler() {  # sampler FILE SECONDS: every 2 s free RAM, CPU busy %, GPU MHz, max temp, Frigate stats
      local out=$1 end=$(( $(date +%s) + $2 )) a b c d e f g busy tot busy0 tot0
      read -r _ a b c d e f g _ < /proc/stat; busy0=$((a+b+c+f+g)) tot0=$((a+b+c+d+e+f+g))
      echo "time memavail_mb cpu_busy gpu_mhz temp yolo_ms det_fps" > "$out"
      while [ "$(date +%s)" -lt "$end" ]; do
        sleep 2; read -r _ a b c d e f g _ < /proc/stat; busy=$((a+b+c+f+g)) tot=$((a+b+c+d+e+f+g))
        st=$(curl -s -m 1 localhost:5000/api/stats | python3 -c 'import json,sys
try: d=json.load(sys.stdin); print(next(iter(d["detectors"].values()))["inference_speed"], d["cameras"][next(iter(d["cameras"]))]["detection_fps"])
except Exception: print("- -")')
        echo "$(date +%T) $(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo) $(( 100*(busy-busy0)/(tot-tot0) ))" \
          "$(( $(cat /sys/class/devfreq/3d00000.gpu/cur_freq)/1000000 ))" \
          "$(cat /sys/class/thermal/thermal_zone*/temp | sort -n | tail -1 | awk '{print int($1/1000)}') $st" >> "$out"
        sync; busy0=$busy tot0=$tot   # sync: the phone can freeze under memory pressure
      done
    }
    summary() {
      python3 - "$1" <<'EOF'
import sys
r = [x for x in (l.split() for l in open(sys.argv[1]).read().splitlines()[1:]) if len(x) == 7 and x[5] != "-"]
if not r: sys.exit(print("  no samples"))
col = lambda i: [float(x[i]) for x in r]
ms = col(5)
print(f"  YOLO {sum(ms)/len(ms):.1f} ms (max {max(ms):.0f}), {sum(col(6))/len(r):.1f} detections/s, "
      f"CPU {sum(col(2))/len(r):.0f} %, GPU {sum(col(3))/len(r):.0f} MHz, max {max(col(4)):.0f} C, "
      f"min free RAM {min(col(1)):.0f} MB")
EOF
    }
    log "Frigate alone, $SECS s"; sampler "$O/frigate-alone.txt" "$SECS"; summary "$O/frigate-alone.txt"
    log "Frigate + $NAME on the GPU, $SECS s"; sampler "$O/frigate-llm.txt" "$SECS" & s=$!
    cd "$D"
    while kill -0 $s 2>/dev/null; do
      LD_LIBRARY_PATH=$L LD_PRELOAD=$L/libMNN_CL.so $L/llm_bench -m gpu.json -a opencl -pg 512,128 -rep 1 -load false 2>&1 \
        | grep "pp512+tg128" | sed 's/.*| *\([0-9.]*\) ± [0-9.]*<br>\([0-9.]*\).*/  LLM: prefill \1 tok\/s, generation \2 tok\/s/' \
        | tee -a "$O/llm.txt"
    done
    summary "$O/frigate-llm.txt"; log "results in $O" ;;
  *) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; [ "$cmd" = -h ] || exit 1 ;;
esac
