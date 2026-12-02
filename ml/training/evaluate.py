"""Score an encoder the way the visitor app uses it.

Per venue, every object's reference photos form the gallery; each clip frame is
a query. An object's score is its best-matching reference view (cosine), as on
the phone. Reported:

- top1 / top5: right object ranked first / in the first five
- decided: top score >= floor AND ahead of the runner-up by the margin
- wrong_decided: decided, but on the wrong object (the costly error)
- background_accepted: background frames that would wrongly decide an object
- clip_top1: per clip, the object most frames vote for (closer to the app's
  "3 agreeing frames" rule)
"""

from __future__ import annotations

import json
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

import numpy as np

from ml.training.common import FLOOR, MARGIN, Frame, read_frames, venues


def object_scores(
    queries: np.ndarray, gallery: np.ndarray, gallery_labels: list[str]
) -> tuple[list[str], np.ndarray]:
    """[queries x objects] best-view cosine per object."""
    objects = sorted(set(gallery_labels))
    similarity = queries @ gallery.T
    scores = np.full((len(queries), len(objects)), -1.0, dtype=np.float32)
    for column, obj in enumerate(objects):
        mask = np.array([label == obj for label in gallery_labels])
        scores[:, column] = similarity[:, mask].max(axis=1)
    return objects, scores


def score(
    queries: np.ndarray,
    labels: list[str],
    clips: list[str],
    gallery: np.ndarray,
    gallery_labels: list[str],
    floor: float = FLOOR,
    margin: float = MARGIN,
) -> dict[str, Any]:
    """labels: object id per query, "" for background frames."""
    objects, scores = object_scores(queries, gallery, gallery_labels)
    order = np.argsort(-scores, axis=1)
    top = scores[np.arange(len(scores)), order[:, 0]]
    second = (
        scores[np.arange(len(scores)), order[:, 1]]
        if len(objects) > 1
        else np.zeros(len(scores))
    )
    decided = (top >= floor) & (top - second >= margin)
    predicted = [objects[i] for i in order[:, 0]]
    known = [i for i, label in enumerate(labels) if label in objects]
    background = [i for i, label in enumerate(labels) if not label]
    result: dict[str, Any] = {
        "frames": len(known),
        "background_frames": len(background),
    }
    if known:
        rank_hits = [labels[i] in [objects[j] for j in order[i, :5]] for i in known]
        result.update(
            top1=float(np.mean([predicted[i] == labels[i] for i in known])),
            top5=float(np.mean(rank_hits)),
            decided=float(np.mean([decided[i] for i in known])),
            wrong_decided=float(
                np.mean([decided[i] and predicted[i] != labels[i] for i in known])
            ),
            mean_margin=float(np.mean([top[i] - second[i] for i in known])),
        )
        votes: dict[str, Counter[str]] = defaultdict(Counter)
        truth: dict[str, str] = {}
        for i in known:
            votes[clips[i]][predicted[i]] += 1
            truth[clips[i]] = labels[i]
        result["clips"] = len(votes)
        result["clip_top1"] = float(
            np.mean([votes[c].most_common(1)[0][0] == truth[c] for c in votes])
        )
        confusions = Counter(
            (labels[i], predicted[i]) for i in known if predicted[i] != labels[i]
        )
        result["confusions"] = [[a, b, n] for (a, b), n in confusions.most_common(10)]
        per_object: dict[str, list[int]] = defaultdict(lambda: [0, 0])
        for i in known:
            per_object[labels[i]][0] += int(predicted[i] == labels[i])
            per_object[labels[i]][1] += 1
        result["objects"] = {k: v for k, v in sorted(per_object.items())}
    if background:
        result["background_accepted"] = float(np.mean([decided[i] for i in background]))
    return result


def evaluate(
    encoder: Any,
    workspace: Path,
    role: str = "test",
    device: str = "cpu",
    venue_ids: list[str] | None = None,
) -> dict[str, Any]:
    from PIL import Image

    frames = read_frames(workspace / "frames.csv")
    names = {o["id"]: o["name"] for v in venues(workspace) for o in v["objects"]}
    report: dict[str, Any] = {}
    by_venue: dict[str, list[Frame]] = defaultdict(list)
    for frame in frames:
        if (venue_ids and frame.venue_id in venue_ids) or (
            not venue_ids and frame.role == role
        ):
            by_venue[frame.venue_id].append(frame)
    for venue_id, rows in by_venue.items():
        refs = [f for f in rows if f.source == "reference"]
        queries = [f for f in rows if f.source == "clip"]
        if not refs or not queries:
            continue

        def load(items: list[Frame]) -> np.ndarray:
            vectors: np.ndarray = encoder.embed(
                [Image.open(workspace / f.path) for f in items], device
            )
            return vectors

        result = score(
            load(queries),
            [f.object_id for f in queries],
            [f.clip_id for f in queries],
            load(refs),
            [f.object_id for f in refs],
        )
        result["confusions"] = [
            [names.get(a, a), names.get(b, b), n]
            for a, b, n in result.get("confusions", [])
        ]
        result["objects"] = {
            names.get(k, k): v for k, v in result.get("objects", {}).items()
        }
        result["name"] = next(
            (v["name"] for v in venues(workspace) if v["id"] == venue_id), venue_id
        )
        for device_name in ("glasses", "phone"):
            subset = [i for i, f in enumerate(queries) if f.device == device_name]
            result[f"{device_name}_frames"] = len(subset)
        report[venue_id] = result
    return report


def summary(report: dict[str, Any]) -> str:
    lines = []
    for venue_id, r in report.items():
        if "top1" not in r:
            continue
        lines.append(
            f"{venue_id}: top1 {r['top1']:.1%}  top5 {r['top5']:.1%}  "
            f"clip {r['clip_top1']:.1%}  decided {r['decided']:.1%}  "
            f"wrong {r['wrong_decided']:.1%}  "
            f"background accepted {r.get('background_accepted', 0):.1%}  "
            f"({r['frames']} frames)"
        )
    return (
        "\n".join(lines)
        or "Nothing to evaluate: run pull and frames, and mark a test venue."
    )


def main(args: Any) -> None:
    from ml.training.model import Encoder

    encoder = Encoder.load(args.model, args.download)
    report = evaluate(encoder, args.workspace, args.role, args.device, args.venue)
    target = args.workspace / "reports" / f"{Path(args.model).name}-{args.role}.json"
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(report, indent=1))
    print(summary(report))
    print(f"Full report: {target}")
