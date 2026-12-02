"""LoRA fine-tune of DINOv2-small on the training venues' clips.

Each batch holds P objects x K images (one reference photo when the object has
one, the rest clip frames) plus a few background frames. The loss (supervised
contrastive) pulls every view of the same object together and pushes other
objects and background away. Background frames are never a positive for
anything; they only appear as negatives, so "not an exhibit" stays far from
every exhibit.

After each epoch the held-out test venue is scored with `evaluate`; the best
epoch's adapter is kept. The test venue is never used for training.
"""

from __future__ import annotations

import json
import random
import time
from collections import defaultdict
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import torch
from PIL import Image

from ml.training.common import Frame, read_frames
from ml.training.evaluate import evaluate, summary
from ml.training.model import Encoder, augment, save_json


def supcon(
    embeddings: torch.Tensor, labels: torch.Tensor, temperature: float = 0.05
) -> torch.Tensor:
    """Supervised contrastive loss; label -1 marks negatives-only (background)."""
    similarity = embeddings @ embeddings.T / temperature
    n = len(labels)
    eye = torch.eye(n, dtype=torch.bool, device=embeddings.device)
    similarity = similarity.masked_fill(eye, float("-inf"))
    log_prob = similarity - torch.logsumexp(similarity, dim=1, keepdim=True)
    positives = (labels[:, None] == labels[None, :]) & ~eye & (labels[:, None] >= 0)
    count = positives.sum(1)
    anchors = count > 0
    if not anchors.any():
        return embeddings.sum() * 0
    per_anchor = -(log_prob.masked_fill(~positives, 0).sum(1)[anchors]) / count[anchors]
    return per_anchor.mean()


class Images(torch.utils.data.Dataset[tuple[torch.Tensor, int]]):
    def __init__(self, workspace: Path, frames: list[Frame], labels: list[int]) -> None:
        self.workspace, self.frames, self.labels = workspace, frames, labels

    def __len__(self) -> int:
        return len(self.frames)

    def __getitem__(self, index: int) -> tuple[torch.Tensor, int]:
        with Image.open(self.workspace / self.frames[index].path) as image:
            return augment(image, random.Random()), self.labels[index]


class Batches(torch.utils.data.Sampler[list[int]]):
    """P objects x K images (+ background) per batch."""

    def __init__(
        self,
        frames: list[Frame],
        labels: list[int],
        p: int,
        k: int,
        background: int,
        steps: int,
        seed: int = 0,
    ):
        self.p, self.k, self.background, self.steps = p, k, background, steps
        self.rng = random.Random(seed)
        self.clips: dict[int, list[int]] = defaultdict(list)
        self.refs: dict[int, list[int]] = defaultdict(list)
        self.negatives = [i for i, label in enumerate(labels) if label < 0]
        for i, (frame, label) in enumerate(zip(frames, labels, strict=True)):
            if label >= 0:
                (self.refs if frame.source == "reference" else self.clips)[
                    label
                ].append(i)
        self.objects = [
            o for o in self.clips if len(self.clips[o]) + len(self.refs[o]) >= 2
        ]
        if len(self.objects) < 2:
            raise SystemExit("Need clips of at least 2 objects in the training venues.")

    def __len__(self) -> int:
        return self.steps

    def __iter__(self) -> Iterator[list[int]]:
        for _ in range(self.steps):
            batch: list[int] = []
            for obj in self.rng.sample(self.objects, min(self.p, len(self.objects))):
                pool = self.clips[obj]
                if self.refs[obj]:
                    batch.append(self.rng.choice(self.refs[obj]))
                need = self.k - (1 if self.refs[obj] else 0)
                batch += (
                    self.rng.sample(pool, need)
                    if len(pool) >= need
                    else self.rng.choices(pool, k=need)
                )
            if self.negatives:
                batch += self.rng.sample(
                    self.negatives, min(self.background, len(self.negatives))
                )
            yield batch


def device_name() -> str:
    if torch.cuda.is_available():
        return "cuda"
    if torch.backends.mps.is_available():
        return "mps"
    return "cpu"


def training_set(workspace: Path) -> tuple[list[Frame], list[int], dict[str, int]]:
    frames = [f for f in read_frames(workspace / "frames.csv") if f.role == "train"]
    ids = sorted({f.object_id for f in frames if f.object_id})
    index = {object_id: n for n, object_id in enumerate(ids)}
    return frames, [index[f.object_id] if f.object_id else -1 for f in frames], index


def score_key(report: dict[str, Any]) -> float:
    """Higher is better: clip accuracy first, wrong decisions cost double."""
    rows = [r for r in report.values() if "top1" in r]
    if not rows:
        return 0.0
    return sum(r["clip_top1"] + r["top1"] - 2 * r["wrong_decided"] for r in rows) / len(
        rows
    )


def train(args: Any, encoder: Encoder | None = None) -> Path:
    workspace: Path = args.workspace
    frames, labels, index = training_set(workspace)
    device = args.device or device_name()
    encoder = encoder or Encoder.pretrained(args.download)
    trainable = encoder.add_lora(args.rank, args.alpha)
    encoder.to(device)
    steps = args.steps or max(50, len(frames) // (args.p * args.k))
    loader = torch.utils.data.DataLoader(
        Images(workspace, frames, labels),
        batch_sampler=Batches(
            frames, labels, args.p, args.k, args.background, steps, args.seed
        ),
        num_workers=args.workers,
    )
    parameters = [p for p in encoder.parameters() if p.requires_grad]
    optimizer = torch.optim.AdamW(parameters, lr=args.lr, weight_decay=0.01)
    total = steps * args.epochs
    scheduler = torch.optim.lr_scheduler.OneCycleLR(
        optimizer, max_lr=args.lr, total_steps=total, pct_start=0.1
    )
    run = workspace / "runs" / time.strftime("%Y%m%d-%H%M%S")
    history: list[dict[str, Any]] = []
    best = float("-inf")
    baseline = None
    if not args.skip_eval:
        baseline = evaluate(
            encoder, workspace, "test", device
        )  # LoRA starts at zero = base model
        print("baseline\n" + summary(baseline))
        best = score_key(baseline)
    save_json(
        run / "config.json",
        {
            **{k: str(v) for k, v in vars(args).items()},
            "objects": len(index),
            "images": len(frames),
            "trainable_parameters": trainable,
        },
    )
    for epoch in range(1, args.epochs + 1):
        encoder.train()
        losses = []
        for images, batch_labels in loader:
            with torch.autocast(
                device_type="cuda", dtype=torch.bfloat16, enabled=device == "cuda"
            ):
                embeddings = encoder(images.to(device))
            loss = supcon(embeddings.float(), batch_labels.to(device), args.temperature)
            optimizer.zero_grad()
            loss.backward()
            torch.nn.utils.clip_grad_norm_(parameters, 1.0)
            optimizer.step()
            scheduler.step()
            losses.append(loss.item())
        entry: dict[str, Any] = {"epoch": epoch, "loss": sum(losses) / len(losses)}
        if not args.skip_eval:
            report = evaluate(encoder, workspace, "test", device)
            entry["test"] = report
            key = score_key(report)
            print(f"epoch {epoch} loss {entry['loss']:.4f}\n" + summary(report))
            if key > best:
                best = key
                encoder.network.save_pretrained(str(run / "adapter"))
                entry["saved"] = True
        else:
            print(f"epoch {epoch} loss {entry['loss']:.4f}")
            encoder.network.save_pretrained(str(run / "adapter"))
        history.append(entry)
        save_json(run / "history.json", {"baseline": baseline, "epochs": history})
    if not (run / "adapter").exists():
        print("No epoch beat the base model on the test venue; nothing to export.")
    (run / "objects.json").write_text(json.dumps(index))
    if not args.skip_eval:
        from ml.training.report import render

        (run / "report.html").write_text(render(run))
        print(f"Before/after report: {run / 'report.html'}")
    print(f"Run folder: {run}")
    return run


def main(args: Any) -> None:
    train(args)
