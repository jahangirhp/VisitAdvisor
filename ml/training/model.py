"""DINOv2-small encoder with the VisitAdvisor contract, plus LoRA for training.

Contract (unchanged by fine-tuning): RGB image -> shortest edge 256 (bicubic)
-> centre crop 224 -> ImageNet normalisation -> CLS token -> L2 normalised
384-d vector. Fine-tuning only adds small LoRA matrices to the attention
query/value projections; `merge()` folds them back, so the exported graph has
exactly the shape of today's ONNX/Core ML model.
"""

from __future__ import annotations

import json
import math
import random
from pathlib import Path
from typing import Any

import numpy as np
import torch
from PIL import Image, ImageEnhance, ImageFilter

from ml.training.common import DIMENSIONS, MODEL, REVISION

MEAN = np.array([0.485, 0.456, 0.406], dtype=np.float32)
STD = np.array([0.229, 0.224, 0.225], dtype=np.float32)
SIZE = 224
RESIZE = 256
# Attention query/value projections (transformers 4.x names, then 5.x names).
LORA_TARGETS = (["query", "value"], ["q_proj", "v_proj"])


def to_tensor(image: Image.Image) -> torch.Tensor:
    array = (np.asarray(image.convert("RGB"), dtype=np.float32) / 255.0 - MEAN) / STD
    return torch.from_numpy(array.transpose(2, 0, 1).copy())


def resize_short(image: Image.Image, short: int = RESIZE) -> Image.Image:
    scale = short / min(image.size)
    return image.resize(
        (round(image.width * scale), round(image.height * scale)),
        Image.Resampling.BICUBIC,
    )


def center_crop(image: Image.Image, size: int = SIZE) -> Image.Image:
    left, top = (image.width - size) // 2, (image.height - size) // 2
    return image.crop((left, top, left + size, top + size))


def preprocess(image: Image.Image) -> torch.Tensor:
    """Exactly the camera/reference contract used at recognition time."""
    return to_tensor(center_crop(resize_short(image.convert("RGB"))))


def augment(image: Image.Image, rng: random.Random) -> torch.Tensor:
    """Training view: other framing, light, tilt and blur than the original."""
    image = resize_short(image.convert("RGB"))
    area = image.width * image.height
    for _ in range(10):
        scale, ratio = (
            rng.uniform(0.45, 1.0),
            math.exp(rng.uniform(math.log(0.8), math.log(1.25))),
        )
        width, height = (
            round(math.sqrt(area * scale * ratio)),
            round(math.sqrt(area * scale / ratio)),
        )
        if width <= image.width and height <= image.height:
            left, top = (
                rng.randint(0, image.width - width),
                rng.randint(0, image.height - height),
            )
            image = image.crop((left, top, left + width, top + height))
            break
    image = image.resize((SIZE, SIZE), Image.Resampling.BICUBIC)
    if rng.random() < 0.5:
        image = image.rotate(rng.uniform(-8, 8), resample=Image.Resampling.BILINEAR)
    for enhancer in (
        ImageEnhance.Brightness,
        ImageEnhance.Contrast,
        ImageEnhance.Color,
    ):
        image = enhancer(image).enhance(rng.uniform(0.7, 1.3))
    if rng.random() < 0.2:
        image = image.filter(ImageFilter.GaussianBlur(rng.uniform(0.5, 1.5)))
    return to_tensor(image)


class Encoder(torch.nn.Module):
    """network(pixel_values) -> L2-normalised CLS embedding."""

    def __init__(self, network: torch.nn.Module) -> None:
        super().__init__()
        self.network: Any = network  # HF model, or its PEFT wrapper while training

    @classmethod
    def pretrained(cls, download: bool = False) -> Encoder:
        from transformers import AutoModel

        network = AutoModel.from_pretrained(
            MODEL,
            revision=REVISION,
            local_files_only=not download,
            use_safetensors=True,
        )
        return cls(network.eval())

    @classmethod
    def load(
        cls, model: str, download: bool = False, base: Encoder | None = None
    ) -> Encoder:
        """`base` for the pinned model, or a run/export folder."""
        encoder = base or cls.pretrained(download)
        if model == "base":
            return encoder
        folder = Path(model)
        if (folder / "adapter").exists():
            from peft import PeftModel

            encoder.network = PeftModel.from_pretrained(
                encoder.network, str(folder / "adapter")
            ).merge_and_unload()
        elif (folder / "merged").exists():
            from transformers import AutoModel

            encoder.network = AutoModel.from_pretrained(
                str(folder / "merged"), local_files_only=True
            )
        else:
            raise SystemExit(f"{folder} has no adapter/ or merged/ model.")
        return encoder.eval()

    def forward(self, pixel_values: torch.Tensor) -> torch.Tensor:
        output = self.network(pixel_values=pixel_values).last_hidden_state[:, 0, :]
        return torch.nn.functional.normalize(output, dim=-1)

    def add_lora(self, rank: int = 8, alpha: int = 16, dropout: float = 0.1) -> int:
        from peft import LoraConfig, get_peft_model

        names = {name.rsplit(".", 1)[-1] for name, _ in self.network.named_modules()}
        targets = next((t for t in LORA_TARGETS if set(t) <= names), None)
        if targets is None:
            raise SystemExit("No attention query/value layers found for LoRA.")
        config = LoraConfig(
            r=rank,
            lora_alpha=alpha,
            lora_dropout=dropout,
            target_modules=targets,
            bias="none",
        )
        self.network = get_peft_model(self.network, config)
        return sum(p.numel() for p in self.network.parameters() if p.requires_grad)

    def merge(self) -> None:
        if hasattr(self.network, "merge_and_unload"):
            self.network = self.network.merge_and_unload()

    @torch.inference_mode()
    def embed(
        self, images: list[Image.Image], device: str = "cpu", batch: int = 32
    ) -> np.ndarray:
        self.eval().to(device)
        out = []
        for start in range(0, len(images), batch):
            tensor = torch.stack(
                [preprocess(i) for i in images[start : start + batch]]
            ).to(device)
            out.append(self(tensor).float().cpu().numpy())
        return np.concatenate(out) if out else np.zeros((0, DIMENSIONS), np.float32)


def save_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=1))
