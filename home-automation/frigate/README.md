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
| LiteRT Qualcomm NPU | needs Qualcomm QNN and the CDSP, which is disabled |

## Notes

- CPU inference on this big.LITTLE SoC must use the 4 big cores only: spreading over all
  8 is about 8 × slower.
- Frigate's motion detector calibrates only while less than 5 % of the frame moves.
  A test video that moves everywhere from the first frame never gets object detection.
- Frigate saves tracked objects only when `snapshots` or `record` is enabled.
- YOLO11 weights are AGPL-3.0 (Ultralytics).
