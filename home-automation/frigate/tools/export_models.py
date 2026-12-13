"""Export Ultralytics YOLO models to TFLite for the litert_gpu Frigate detector.

    python export_models.py OUT_DIR yolo11n:320 [yolo11s:320 yolo11n:640 ...]

Path: .pt -> ONNX (Ultralytics) -> TFLite float32, NHWC input (onnx2tf).
Ultralytics' own TFLite export refuses to run on Linux arm64, so onnx2tf is
called directly. Output: OUT_DIR/<model>_<size>.tflite
"""

import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np


def export_onnx(model: str, size: int, workdir: str) -> str:
    subprocess.run(
        ["yolo", "export", f"model={model}.pt", "format=onnx", f"imgsz={size}",
         "opset=12", "simplify=True"],
        cwd=workdir, check=True,
    )
    return os.path.join(workdir, f"{model}.onnx")


def onnx_to_tflite(onnx_path: str, out_path: str) -> None:
    import onnx2tf.onnx2tf as o2t
    import onnx2tf.utils.common_functions as cf

    # onnx2tf downloads a calibration sample at start-up even when it does not
    # quantize; that download is not reachable from every build network.
    def fake_sample():
        return np.random.rand(20, 128, 128, 3).astype(np.float32)

    cf.download_test_image_data = fake_sample
    o2t.download_test_image_data = fake_sample

    with tempfile.TemporaryDirectory() as tmp:
        o2t.convert(
            input_onnx_file_path=onnx_path,
            output_folder_path=tmp,
            non_verbose=True,
            output_signaturedefs=True,  # YOLO11 attention op names break saved_model otherwise
        )
        name = os.path.splitext(os.path.basename(onnx_path))[0]
        shutil.copy(os.path.join(tmp, f"{name}_float32.tflite"), out_path)


def main() -> None:
    out_dir, specs = sys.argv[1], sys.argv[2:]
    os.makedirs(out_dir, exist_ok=True)
    for spec in specs:
        model, size = spec.split(":")
        with tempfile.TemporaryDirectory() as work:
            onnx_path = export_onnx(model, int(size), work)
            out = os.path.join(out_dir, f"{model}_{size}.tflite")
            onnx_to_tflite(onnx_path, out)
            print(f"exported {out} ({os.path.getsize(out) // 1024} KiB)", flush=True)


if __name__ == "__main__":
    main()
