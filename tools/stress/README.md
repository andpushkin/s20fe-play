# Stress and heat tests on the phone

The test runs behind the README sections "Crashes when memory runs out" and "Heat". Each
run starts from the host and runs on the phone as root, in a systemd unit, so it outlives
the ssh session and a crash cannot leave it half-done:

```sh
tools/stress/run.sh NAME SECONDS 'LOADS'
```

`run.sh` copies this directory to `~/stress` on the phone (with `tools/wedge/memchurn.c`,
and `tools/wedge/wedgesamp.ko` if it is built), starts `stress.sh`, and waits. `stress.sh`
runs the LOADS (shell commands, from `~/stress`, in their own session), arms
`wedgesamp.ko` so a frozen core's last moments land in the crash record, and logs
available memory, swap, disk reads and reclaim counters to `~/stress/out/stress.log` every
5 s. After SECONDS it stops the loads and the LLM server, unloads the module and puts the
shipped sysctl back. `run.sh` then prints `survived`, or `CRASHED` with the stall summary
from the crash record if the phone rebooted (exit status 2). The sudo password comes from
`config.env`.

| Script | What it does |
|---|---|
| `thermlog.sh [SECONDS]` | Every 5 s: the hottest CPU sensor, both CPU clusters, the GPU (top, bottom), memory and battery (°C), the GPU and CPU clocks (MHz), the cooling states (0 = not throttled) and available memory (MB). |
| `chat-cycle.sh [N]` | N cycles against the LLM server on port 8000: the first request loads the model on the GPU, then two short questions and two timed 512-token answers, then the server is stopped so the next cycle loads it again. |
| `gpu-reload.sh [N]` | Loads a model onto the GPU N times with MNN's `llm_bench -load true` (512-token prompt, 64 tokens out), with `hog.py` holding available memory near 600 MB (`HOG=0`: without it; `MODEL=`: another folder in `~/models`). One load takes about 5 minutes. |
| `hog.py SECONDS MB` | Holds available memory near MB by growing and shrinking 64 MB blocks and touching them, so the kernel keeps reclaiming; backs off past 1 GB of swap. First in line for the OOM killer. |
| `memchurn` (from `tools/wedge/memchurn.c`, built on the phone) | `memchurn CYCLES NBUF MB [half]`: writes and frees NBUF blocks of MB megabytes, over and over. |
| `seqread.py`, `rndread.py`, `cacheread.py` | Disk readers: sequential `O_DIRECT` 4 MB reads, random `O_DIRECT` reads, and buffered reads that drop each 64 MB from the page cache at once. |

Runs used for the README (the sysctl line switches the shipped memory reserve off, which
made the crash come sooner):

```sh
RAW='sysctl -q vm.min_free_kbytes=45056 vm.watermark_scale_factor=10'
# swap storm (with a swap file on the disk; with only zram, add "half")
tools/stress/run.sh storm 900 "$RAW; ./memchurn 100000 120 64"
# repeated GPU model loads with a memory hog
tools/stress/run.sh gpuload 2700 "$RAW; ./gpu-reload.sh 25 > out/gpuload.log 2>&1"
# chat with the shipped settings, with a temperature log
tools/stress/run.sh chat 1800 './thermlog.sh 1800 > out/therm.log & ./chat-cycle.sh 100 > out/chat.log; wait'
```

Results with the UEFI RAM reserved ([patch](https://github.com/andpushkin/linux-snapdragon865/commit/33b749d10286c8c89538ee4c5edd236bd25be386)): the swap storm
ran 15 minutes, the GPU loads 45 minutes (8 loads), and the chat run 30 minutes (5 loads,
10 long answers at 3.5 tokens/s) without a crash. Without the reservation, the storm
crashed within 5-150 s and the GPU loads within about 3.5 minutes. In the chat run the
GPU peaked at 84 °C (trip point 85 °C) and throttled one step for about 2 minutes in
all; the CPUs peaked at 83 °C and never throttled.
