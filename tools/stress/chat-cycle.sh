#!/bin/bash
# chat-cycle.sh [N] : N cycles against the LLM server on port 8000 (llm-serve.socket): the
# first request loads the model on the GPU, then two short questions and two long answers
# (512 tokens, timed), then the server is stopped so the next cycle loads it again.
D=$(dirname "$(readlink -f "$0")"); U=$(stat -c %U "$D")
q() { curl -s -m 900 localhost:8000/v1/chat/completions -H 'Content-Type: application/json' \
  -d "{\"messages\":[{\"role\":\"user\",\"content\":\"$1\"}],\"max_tokens\":$2}" | python3 -c '
import json, sys
try:
    r = json.load(sys.stdin); c = r["choices"][0]["message"]["content"]; u = r.get("usage", {})
    print(c[:50].replace("\n", " ") + " [%s tokens, %d words]" % (u.get("completion_tokens", "?"), len(c.split())))
except Exception as e:
    print("ERROR", e)'; }
for i in $(seq "${1:-20}"); do
  t=$(date +%s)
  a=$(q "What is the capital of France? One word." 16)
  b=$(q "What is 17 times 23?" 64)
  echo "$(date +%T) cycle $i: loaded + 2 answers in $(( $(date +%s) - t ))s | $a | $b"
  for p in "Write a 400 word story about a lighthouse keeper." "Explain in detail how a refrigerator works."; do
    s=$(date +%s%N); r=$(q "$p" 512); e=$(date +%s%N)
    echo "$(date +%T)   long answer in $(( (e - s) / 1000000000 ))s | $r"
  done
  if [ "$(id -u)" = 0 ]; then
    runuser -u "$U" -- env XDG_RUNTIME_DIR=/run/user/$(id -u "$U") systemctl --user stop llm-serve-proxy.service llm-serve.service
  else systemctl --user stop llm-serve-proxy.service llm-serve.service; fi 2>/dev/null
  sleep 10
done
