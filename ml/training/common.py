"""Shared paths, constants and the on-disk manifest of the training workspace."""

from __future__ import annotations

import csv
import json
from collections.abc import Iterable, Iterator
from dataclasses import asdict, dataclass, fields
from pathlib import Path
from typing import Any

# Same pinned encoder and contract as the server, the ONNX export and Core ML.
from app.modules.visual.features import DIMENSIONS, MODEL, REVISION

__all__ = ["DIMENSIONS", "MODEL", "REVISION"]

WORKSPACE = Path(".local/training")
# Visitor-app decision rule (DecisionPolicy defaults) used to report "would decide".
FLOOR = 0.55
MARGIN = 0.04


@dataclass(frozen=True)
class Frame:
    """One training/evaluation image: a clip frame or a reference photo."""

    path: str  # relative to the workspace
    venue_id: str
    role: str  # train | test
    source: str  # clip | reference
    object_id: str  # "" for background
    clip_id: str = ""
    slot: str = ""
    device: str = ""

    @property
    def background(self) -> bool:
        return not self.object_id


def write_frames(path: Path, frames: Iterable[Frame]) -> int:
    rows = list(frames)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="") as handle:
        writer = csv.DictWriter(handle, [f.name for f in fields(Frame)])
        writer.writeheader()
        writer.writerows(asdict(row) for row in rows)
    return len(rows)


def read_frames(path: Path) -> list[Frame]:
    with path.open(newline="") as handle:
        return [Frame(**row) for row in csv.DictReader(handle)]


def venues(workspace: Path) -> Iterator[dict[str, Any]]:
    """Venue files written by `pull` (role, objects, clips)."""
    for file in sorted((workspace / "venues").glob("*.json")):
        yield json.loads(file.read_text())
