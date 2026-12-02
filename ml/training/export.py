"""Turn a training run into deployable models.

Writes into the run folder:

- merged/      full DINOv2-small weights with the LoRA folded in (Hugging Face)
- model.onnx   same graph and names as the server export (pixel_values ->
               embedding), checked against PyTorch to 1e-4
- export.json  model id, source run, test scores and checksums

Core ML for the phones is produced on a Mac with the existing script:

    python -m scripts.convert_dinov2_coreml --weights <run>/merged --output <run>/coreml

A fine-tuned model is a new embedding space: every venue's reference photos
must be re-embedded with it, and phones and server must switch together. Its
id ("dinov2-small-cls-l2-ft-<run>") is what keeps the two from mixing.
"""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
from typing import Any

import numpy as np
import torch

from ml.training.common import DIMENSIONS, MODEL, REVISION
from ml.training.model import SIZE, Encoder, save_json

PARITY_LIMIT = 1e-4


def export_onnx(encoder: Encoder, target: Path) -> dict[str, Any]:
    import onnxruntime as ort  # type: ignore[import-untyped,unused-ignore]

    encoder.eval().cpu()
    torch.manual_seed(0)
    sample = torch.randn(1, 3, SIZE, SIZE)
    with torch.inference_mode():
        torch.onnx.export(
            encoder,
            (sample,),
            str(target),
            input_names=["pixel_values"],
            output_names=["embedding"],
            opset_version=17,
            dynamo=False,
        )
    session = ort.InferenceSession(str(target), providers=["CPUExecutionProvider"])
    error = 0.0
    for tensor in (sample, torch.zeros_like(sample), torch.ones_like(sample)):
        with torch.inference_mode():
            expected = encoder(tensor).numpy()
        actual = session.run(None, {"pixel_values": tensor.numpy()})[0]
        error = max(error, float(np.max(np.abs(expected - actual))))
    if error > PARITY_LIMIT:
        raise SystemExit(f"ONNX parity failed: {error:.2e}")
    return {
        "file": target.name,
        "sha256": hashlib.sha256(target.read_bytes()).hexdigest(),
        "max_abs_error": error,
    }


def export(
    run: Path, download: bool = False, onnx: bool = True, base: Encoder | None = None
) -> dict[str, Any]:
    if not (run / "adapter").exists():
        raise SystemExit(f"{run} has no adapter/ (no epoch beat the base model).")
    encoder = Encoder.load(str(run), download, base)
    with torch.inference_mode():
        out = encoder(torch.zeros(1, 3, SIZE, SIZE))
    if base is None and out.shape != (1, DIMENSIONS):
        raise SystemExit("Unexpected embedding shape.")
    encoder.network.save_pretrained(str(run / "merged"), safe_serialization=True)
    history = (
        json.loads((run / "history.json").read_text())
        if (run / "history.json").exists()
        else {}
    )
    saved = [e for e in history.get("epochs", []) if e.get("saved")]
    info: dict[str, Any] = {
        "model_id": f"dinov2-small-cls-l2-ft-{run.name}",
        "base_model": f"{MODEL}@{REVISION}",
        "dimensions": DIMENSIONS,
        "preprocessing_contract": "camera-preprocessing-v1",
        "baseline_test": history.get("baseline"),
        "finetuned_test": saved[-1]["test"] if saved else None,
        "epoch": saved[-1]["epoch"] if saved else None,
    }
    if onnx:
        info["onnx"] = export_onnx(encoder, run / "model.onnx")
    save_json(run / "export.json", info)
    return info


def main(args: Any) -> None:
    info = export(args.run, args.download, not args.no_onnx)
    print(
        json.dumps({k: v for k, v in info.items() if not k.endswith("_test")}, indent=1)
    )
    print(
        "Core ML (on a Mac): python -m scripts.convert_dinov2_coreml "
        f"--weights {args.run / 'merged'} --output {args.run / 'coreml'}"
    )
