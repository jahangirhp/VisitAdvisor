"""Turn clips into a frame manifest: ~2 sharp, distinct frames per second.

Blurry frames (motion while walking) and near-duplicates (standing still) are
dropped, so a 20 s clip yields roughly 20-40 useful frames. Reference photos
are added to the same manifest, so training and evaluation read one file.
"""

from __future__ import annotations

from collections.abc import Iterator
from pathlib import Path
from typing import Any

import cv2
import numpy as np

from ml.training.common import Frame, venues, write_frames

SHORT_EDGE = 320  # enough for the 256 -> 224 camera crop, with room to augment


def sharpness(gray: np.ndarray) -> float:
    return float(cv2.Laplacian(gray, cv2.CV_64F).var())


def signature(gray: np.ndarray) -> np.ndarray:
    return cv2.resize(gray, (16, 16), interpolation=cv2.INTER_AREA).astype(np.float32)


def resize_short(image: np.ndarray, short: int = SHORT_EDGE) -> np.ndarray:
    height, width = image.shape[:2]
    scale = short / min(height, width)
    if scale >= 1:
        return image
    return cv2.resize(
        image,
        (round(width * scale), round(height * scale)),
        interpolation=cv2.INTER_AREA,
    )


def sample(
    video: Path,
    fps: float = 2.0,
    blur_ratio: float = 0.4,
    min_sharpness: float = 15.0,
    min_change: float = 4.0,
) -> list[np.ndarray]:
    """Sharp, distinct BGR frames from one clip, in order."""
    capture = cv2.VideoCapture(str(video))
    native = capture.get(cv2.CAP_PROP_FPS) or 30.0
    step = max(1, round(native / fps))
    candidates: list[tuple[float, np.ndarray, np.ndarray]] = []
    index = 0
    while True:
        ok, frame = capture.read()
        if not ok:
            break
        if index % step == 0:
            frame = resize_short(frame)
            gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
            candidates.append((sharpness(gray), signature(gray), frame))
        index += 1
    capture.release()
    if not candidates:
        return []
    median = float(np.median([c[0] for c in candidates]))
    floor = max(min_sharpness, blur_ratio * median)
    kept: list[np.ndarray] = []
    last: np.ndarray | None = None
    for score, sig, frame in candidates:
        if score < floor:
            continue
        if last is not None and float(np.mean(np.abs(sig - last))) < min_change:
            continue
        kept.append(frame)
        last = sig
    return kept


def extract(workspace: Path, fps: float = 2.0, log: Any = print) -> int:
    rows: list[Frame] = []
    for venue in venues(workspace):
        for obj in venue["objects"]:
            rows += [
                Frame(
                    path=p,
                    venue_id=venue["id"],
                    role=venue["role"],
                    source="reference",
                    object_id=obj["id"],
                )
                for p in obj["references"]
            ]
        for clip in venue["clips"]:
            rows += list(clip_frames(workspace, venue, clip, fps))
        log(f"{venue['name']}: {sum(r.venue_id == venue['id'] for r in rows)} images")
    return write_frames(workspace / "frames.csv", rows)


def clip_frames(
    workspace: Path, venue: dict[str, Any], clip: dict[str, Any], fps: float
) -> Iterator[Frame]:
    folder = workspace / "frames" / venue["id"] / clip["clip_id"]
    existing = sorted(folder.glob("*.jpg"))
    if not existing:
        folder.mkdir(parents=True, exist_ok=True)
        for n, frame in enumerate(sample(workspace / clip["file"], fps)):
            cv2.imwrite(
                str(folder / f"{n:04d}.jpg"), frame, [cv2.IMWRITE_JPEG_QUALITY, 92]
            )
        existing = sorted(folder.glob("*.jpg"))
    for file in existing:
        yield Frame(
            path=str(file.relative_to(workspace)),
            venue_id=venue["id"],
            role=venue["role"],
            source="clip",
            object_id=""
            if clip.get("kind") == "background"
            else (clip.get("object_id") or ""),
            clip_id=clip["clip_id"],
            slot=clip.get("slot") or "",
            device=clip.get("device") or "",
        )


def main(args: Any) -> None:
    print(
        f"{extract(args.workspace, args.fps)} images in {args.workspace / 'frames.csv'}"
    )
