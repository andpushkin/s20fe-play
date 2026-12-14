# Frigate NVR with YOLO on the Adreno 650 GPU

[Frigate](https://frigate.video) camera recorder with object detection (YOLO11) running
on the phone's GPU. Everything Frigate needs is in one Docker image, `frigate-adreno`:
the official Frigate image plus Google LiteRT and a small detector plugin.

```sh
cd home-automation/frigate
./run.sh               # builds the image the first time (about 20 min), then starts Frigate
./run.sh test-video    # optional: a moving test scene for the example camera
```

Then open `https://<phone-ip>:8971`. Config and recordings live in `~/frigate`
(`FRIGATE_HOME`); `run.sh` copies [config/config.yml](config/config.yml) there the
first time. Put your camera's RTSP URL in place of `test_cam`.

## How the GPU is used

```
Frigate ──► litert_gpu plugin ──► LiteRT (WebGPU accelerator) ──► Dawn ──► Vulkan ──► Mesa turnip ──► Adreno 650
```

Frigate 0.18 has no detector for Adreno: its ONNX Runtime is CPU-only, OpenVINO,
TensorRT, ROCm, RKNN and Hailo need other hardware, and its Teflon delegate supports
only etnaviv NPUs. LiteRT 2.x (the successor of TensorFlow Lite) ships a GPU
accelerator built on WebGPU, which on Linux runs on Vulkan, so it works with turnip.

- [plugin/litert_gpu.py](plugin/litert_gpu.py) is a Frigate detector (`type: litert_gpu`).
  Frigate finds it in `frigate/detectors/plugins/`. It runs the model and turns the
  YOLO output into Frigate's 20 x 6 detections (class-aware NMS).
- [tools/export_models.py](tools/export_models.py) makes the `.tflite` models during the
  build: Ultralytics `.pt` → ONNX → TFLite (onnx2tf). Ultralytics' own TFLite export
  does not run on Linux arm64. Default `MODELS="yolo11n:320 yolo11s:320"`.
- The container gets the GPU with `--device /dev/dri/renderD128` and the `render` group.

## Speed

YOLO11, inference only, Adreno 650 at 587 MHz, Mesa 26.2:

| model | LiteRT GPU | MNN Vulkan | ncnn Vulkan | ncnn CPU (4 × A77) |
|---|---|---|---|---|
| yolo11n 320 | **17.7 ms** | 23 ms | 44–64 ms | 10–12 ms |
| yolo11n 640 | **48.6 ms** | | 155 ms | 39 ms |
| yolo11s 320 | **36.2 ms** | | 131 ms | 27 ms |
| yolo11m 320 | **77.2 ms** | | 317 ms | 76 ms |

In Frigate, yolo11n 320 runs at 17–27 ms per detection, about 14 detections/s on one
camera, and the detector uses about a third of one CPU core. The GPU is about as fast
as the four big CPU cores, but leaves them free for video decoding, which has no
hardware support here (the Venus decoder is disabled in the device tree).

Also tried, slower or not working:

| | |
|---|---|
| ncnn Vulkan | works, 2.5–4 × slower than LiteRT |
| MNN Vulkan (built from source) | 23 ms; not packaged for Python |
| MNN OpenCL (rusticl) | 75 ms (758 ms with Mesa 25) |
| OpenCV DNN OpenCL (rusticl) | kernels fail to build or launch |
| MNN / ONNX Runtime pip wheels | CPU only |
| LiteRT Qualcomm NPU | needs Qualcomm QNN HTP, which supports Hexagon v68 and newer; this cDSP is v66 |

## Sharing the phone with an LLM

Ornith-1.5-9B needs about 5.4 GB of the 7 GB RAM and does not fit while Frigate runs.
[qwen.sh](qwen.sh) sets up a smaller Qwen3.5 on the GPU (MNN, OpenCL) that does:

```sh
./qwen.sh get 2B            # taobao-mnn/Qwen3.5-2B-MNN (1.3 GB, already 4-bit MNN) -> ~/models,
                            # plus gpu.json: backend opencl, thinking off
./qwen.sh chat 2B           # chat on the GPU (llm-chat); add a question for one answer
./qwen.sh run 2B prompt.txt # llm_demo with gpu.json and the OpenCL library, by hand
./qwen.sh serve 2B          # the llm-serve service on port 8000 loads Qwen3.5-2B instead of Ornith
./qwen.sh serve ornith      # back to Ornith (stop Frigate first)
./qwen.sh bench 2B          # Frigate alone vs Frigate + the LLM nonstop, 150 s each
```

Sizes: `0.8B`, `2B` (default), `4B`. To convert a model yourself instead of downloading
a converted one, use `make llm-convert MODEL=Qwen/Qwen3.5-2B` on the PC
([main README](../../README.md#build-and-convert-from-the-pc-qwen35-and-ornith-models)).

| | Qwen3.5-2B | Qwen3.5-4B | Ornith-1.5-9B |
|---|---|---|---|
| prefill / generation, GPU, Frigate stopped | 101 / 12.1 tok/s | | 20–22 / 3.7 tok/s |
| generation with Frigate running | 10–12 tok/s | 5.6–5.8 tok/s | does not fit |
| lowest free RAM with Frigate | 2.0 GB | 0.4 GB (use `-x 4096`) | |
| 28 test questions, thinking off | 20 / 28 (90 s) | | 22 / 28 (447 s) |

Thinking mode is off for the small models: Qwen3.5-2B tends to loop when it thinks.

### YOLO on the GPU or the CPU

Frigate (test camera, yolo11n 320) for 150 s, alone and with Qwen3.5-2B (MNN, OpenCL
on the GPU, llm_bench pp512+tg128 in a loop). Times are Frigate's own detector times.

| YOLO on | LLM | YOLO ms | detections/s | LLM prefill / generation tok/s | max temp |
|---|---|---|---|---|---|
| GPU | none | 33 | 7.6 | | 50 °C |
| GPU | GPU | 74 (peaks 235) | 6.3 | 95 / 9.7–10.6 | 63 °C |
| CPU, 4 big cores | none | 68 | 7.0 | | 59 °C |
| CPU, 4 big cores | GPU | 55 | 6.5 | 100 / 12.2 | 77 °C |

Qwen3.5-2B alone: 101 / 12.1 tok/s. No objects were missed in any run.

- **YOLO on the GPU** is twice as fast while nothing else uses the GPU, but when the LLM
  runs both share the GPU: YOLO slows down with long peaks, and the LLM loses about 20 %.
- **YOLO on the CPU** (`use_gpu: false`, `cpu_threads: 4`, `cpu_affinity: [4, 5, 6, 7]`)
  leaves the GPU to the LLM, which then runs at full speed.
- In Frigate the CPU detector is 2 × slower than a nonstop benchmark (30 ms): Frigate
  sends a few frames a second, and the `schedutil` governor keeps the big cores at
  0.7–1.4 GHz instead of 2.4 GHz. It gets *faster* when the LLM keeps the CPU busy.
  Fixing this needs root (governor or minimum frequency); the kernel has no `uclamp`.
  2 threads on cores 6–7 were slower (60–110 ms).
- Do not run YOLO on the GPU and the LLM on the CPU: the phone froze and rebooted.
- Ornith-9B does not fit next to Frigate: it needs about 5.4 GB of the 7 GB RAM.

## Notes

- CPU inference on this big.LITTLE SoC must use the 4 big cores only: spreading over all
  8 is about 8 × slower.
- Frigate's motion detector calibrates only while less than 5 % of the frame moves.
  A test video that moves everywhere from the first frame never gets object detection.
- Frigate saves tracked objects only when `snapshots` or `record` is enabled.
- YOLO11 weights are AGPL-3.0 (Ultralytics).
