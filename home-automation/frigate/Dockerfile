# Frigate with YOLO object detection on the Adreno 650 GPU (LiteRT -> WebGPU -> Vulkan -> Mesa turnip).
#
#   docker build -t frigate-adreno .
#   docker build -t frigate-adreno --build-arg MODELS="yolo11n:320 yolo11n:640" .
#
# Stage 1 exports the YOLO models (needs PyTorch + TensorFlow, about 4 GB, not kept).
# Stage 2 is the official Frigate image plus LiteRT and the litert_gpu detector plugin.

ARG FRIGATE_IMAGE=ghcr.io/blakeblackshear/frigate:0.18.4

FROM python:3.11-slim-bookworm AS models
RUN apt-get update && apt-get install -y --no-install-recommends libgl1 libglib2.0-0 \
    && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir --index-url https://download.pytorch.org/whl/cpu \
        --extra-index-url https://pypi.org/simple torch torchvision \
    && pip install --no-cache-dir ultralytics onnxslim onnxruntime \
        "tensorflow==2.19.*" "tf_keras==2.19.*" "onnx2tf==1.28.8" "onnx==1.17.0" "ai-edge-litert==2.4.1" \
        onnx_graphsurgeon sng4onnx onnxsim psutil "numpy<2"
ARG MODELS="yolo11n:320 yolo11s:320"
COPY tools/export_models.py /export_models.py
WORKDIR /work
RUN python /export_models.py /models ${MODELS}

FROM ${FRIGATE_IMAGE}
# Frigate's image already ships Mesa's freedreno (turnip) Vulkan driver; only LiteRT is added.
# Pin numpy so pip never touches Frigate's own version.
RUN pip install --no-cache-dir --break-system-packages ai-edge-litert==2.4.1 "numpy==$(python3 -c 'import numpy; print(numpy.__version__)')"
COPY plugin/litert_gpu.py /opt/frigate/frigate/detectors/plugins/litert_gpu.py
COPY --from=models /models /models
