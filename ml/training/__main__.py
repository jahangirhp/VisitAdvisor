"""python -m ml.training <pull|frames|eval|train|report|export> --help"""

from __future__ import annotations

import argparse
import importlib
from pathlib import Path

from ml.training.common import WORKSPACE


def parser() -> argparse.ArgumentParser:
    root = argparse.ArgumentParser(prog="python -m ml.training", description=__doc__)
    root.add_argument("--workspace", type=Path, default=WORKSPACE)
    steps = root.add_subparsers(dest="step", required=True)

    pull = steps.add_parser("pull", help="download clips and reference photos")
    pull.add_argument(
        "--api", default="https://visitadvisor-api-t4ckjib5aq-ez.a.run.app"
    )
    pull.add_argument("--bucket", help="defaults to $DATASET_BUCKET")
    pull.add_argument("--venue", action="append", help="only these venue ids")

    frames = steps.add_parser("frames", help="sharp, distinct frames per clip")
    frames.add_argument("--fps", type=float, default=2.0)

    evaluate = steps.add_parser("eval", help="score a model on a venue role")
    evaluate.add_argument("--model", default="base", help="'base' or a run folder")
    evaluate.add_argument("--role", default="test", choices=["test", "train"])
    evaluate.add_argument("--venue", action="append")
    evaluate.add_argument("--device", default="cpu")
    evaluate.add_argument(
        "--download", action="store_true", help="fetch the base model once"
    )

    train = steps.add_parser("train", help="LoRA fine-tune on the training venues")
    train.add_argument("--epochs", type=int, default=10)
    train.add_argument(
        "--steps", type=int, default=0, help="batches per epoch (0 = auto)"
    )
    train.add_argument("--p", type=int, default=16, help="objects per batch")
    train.add_argument("--k", type=int, default=4, help="images per object per batch")
    train.add_argument(
        "--background", type=int, default=8, help="background frames per batch"
    )
    train.add_argument("--rank", type=int, default=8)
    train.add_argument("--alpha", type=int, default=16)
    train.add_argument("--lr", type=float, default=2e-4)
    train.add_argument("--temperature", type=float, default=0.05)
    train.add_argument("--workers", type=int, default=4)
    train.add_argument("--seed", type=int, default=0)
    train.add_argument("--device", default="")
    train.add_argument("--skip-eval", action="store_true", help="no test venue yet")
    train.add_argument("--download", action="store_true")

    report = steps.add_parser("report", help="before/after report for a run")
    report.add_argument("run", type=Path)

    export = steps.add_parser("export", help="merged weights + ONNX for a run")
    export.add_argument("run", type=Path)
    export.add_argument("--no-onnx", action="store_true")
    export.add_argument("--download", action="store_true")
    return root


def main() -> None:
    args = parser().parse_args()
    module = {"eval": "evaluate"}.get(args.step, args.step)
    importlib.import_module(f"ml.training.{module}").main(args)


if __name__ == "__main__":
    main()
