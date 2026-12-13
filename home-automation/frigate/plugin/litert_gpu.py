"""Frigate detector plugin: YOLO (Ultralytics, exported to TFLite) on the Adreno 650 GPU.

Inference runs through LiteRT's GPU accelerator, which on Linux uses WebGPU (Dawn)
on top of Vulkan, i.e. Mesa's turnip driver for the Adreno. Ops that the GPU
delegate cannot run fall back to the CPU.

Config:
  detectors:
    gpu:
      type: litert_gpu
  model:
    path: /models/yolo11n_320.tflite
    model_type: yolo-generic
    width: 320
    height: 320
    input_tensor: nhwc
    input_dtype: float          # Frigate passes RGB / 255 as float32
    labelmap_path: /labelmap/coco-80.txt
"""

import logging
from typing import Literal

import cv2
import numpy as np
from pydantic import ConfigDict, Field

from frigate.detectors.detection_api import DetectionApi
from frigate.detectors.detector_config import BaseDetectorConfig

logger = logging.getLogger(__name__)

DETECTOR_KEY = "litert_gpu"
MAX_DETECTIONS = 20


class LiteRTGpuDetectorConfig(BaseDetectorConfig):
    """LiteRT detector for YOLO TFLite models on a Vulkan GPU (WebGPU accelerator)."""

    model_config = ConfigDict(title="LiteRT GPU")

    type: Literal[DETECTOR_KEY]
    use_gpu: bool = Field(
        default=True,
        title="Use the GPU",
        description="Run on the GPU (with CPU fallback for unsupported ops). False runs on the CPU only.",
    )
    score_threshold: float = Field(
        default=0.25,
        title="Minimum score",
        description="Candidates below this score are dropped before NMS.",
    )
    iou_threshold: float = Field(
        default=0.45,
        title="NMS IoU threshold",
        description="Overlap above which boxes of the same class are merged.",
    )


class LiteRTGpu(DetectionApi):
    type_key = DETECTOR_KEY

    def __init__(self, detector_config: LiteRTGpuDetectorConfig):
        super().__init__(detector_config)
        from ai_edge_litert.compiled_model import CompiledModel
        from ai_edge_litert.hardware_accelerator import HardwareAccelerator as HA

        self.score_threshold = detector_config.score_threshold
        self.iou_threshold = detector_config.iou_threshold
        accel = (HA.GPU | HA.CPU) if detector_config.use_gpu else HA.CPU
        path = detector_config.model.path

        self.model = CompiledModel.from_file(path, hardware_accel=accel)
        self.inputs = self.model.create_input_buffers(0)
        self.outputs = self.model.create_output_buffers(0)

        # YOLOv8/11 head: (4 + classes) x anchors, anchors = sum over strides 8/16/32
        self.anchors = sum((self.height // s) * (self.width // s) for s in (8, 16, 32))
        self.output_size = self.model.get_output_buffer_requirements(0)["buffer_size"] // 4
        if self.output_size % self.anchors:
            raise ValueError(
                f"{path}: output of {self.output_size} floats does not match a YOLOv8/11 "
                f"detection head for {self.width}x{self.height} input"
            )
        logger.info(
            f"LiteRT loaded {path}: {self.width}x{self.height} -> "
            f"{self.output_size // self.anchors} x {self.anchors}, gpu={detector_config.use_gpu}"
        )

    def detect_raw(self, tensor_input: np.ndarray) -> np.ndarray:
        x = np.ascontiguousarray(tensor_input, dtype=np.float32)
        self.inputs[0].write(x.ravel())
        self.model.run_by_index(0, self.inputs, self.outputs)
        out = self.outputs[0].read(self.output_size, np.float32)
        pred = np.asarray(out, dtype=np.float32).reshape(-1, self.anchors)
        return self._postprocess(pred)

    def _postprocess(self, pred: np.ndarray) -> np.ndarray:
        """pred: (4 + classes, anchors) = cx, cy, w, h in input pixels, class scores."""
        result = np.zeros((MAX_DETECTIONS, 6), np.float32)

        scores_all = pred[4:]
        class_ids = scores_all.argmax(axis=0)
        scores = scores_all[class_ids, np.arange(scores_all.shape[1])]
        keep = scores >= self.score_threshold
        if not keep.any():
            return result

        cx, cy, bw, bh = (pred[i, keep] for i in range(4))
        scores, class_ids = scores[keep], class_ids[keep]
        x1, y1 = cx - bw / 2, cy - bh / 2

        # class-aware NMS: shift each class far apart so boxes of different classes never overlap
        offset = class_ids * 4096.0
        boxes = np.stack([x1 + offset, y1 + offset, bw, bh], axis=1).tolist()
        idx = cv2.dnn.NMSBoxes(boxes, scores.tolist(), self.score_threshold, self.iou_threshold)
        idx = np.array(idx).flatten()[:MAX_DETECTIONS]

        for row, i in enumerate(idx):
            result[row] = [
                class_ids[i],
                scores[i],
                np.clip(y1[i] / self.height, 0, 1),
                np.clip(x1[i] / self.width, 0, 1),
                np.clip((y1[i] + bh[i]) / self.height, 0, 1),
                np.clip((x1[i] + bw[i]) / self.width, 0, 1),
            ]
        return result
