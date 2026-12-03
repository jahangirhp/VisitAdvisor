"""Training tool: frames, scoring, pull and (when torch is installed) a tiny
end-to-end LoRA run on a randomly initialised DINOv2 — no downloads."""

from __future__ import annotations

import json
from pathlib import Path
from types import SimpleNamespace

import cv2
import httpx
import numpy as np
import pytest

from ml.training.common import Frame, read_frames, write_frames
from ml.training.evaluate import score
from ml.training.frames import extract, sample
from ml.training.pull import AdminClient, pull


def pattern(seed: int, size: int = 360) -> np.ndarray:
    rng = np.random.default_rng(seed)
    tile = rng.integers(0, 255, (12, 12, 3), dtype=np.uint8)
    return cv2.resize(tile, (size, size), interpolation=cv2.INTER_NEAREST)


def write_video(path: Path, frames: list[np.ndarray], fps: int = 10) -> None:
    height, width = frames[0].shape[:2]
    writer = cv2.VideoWriter(
        str(path), cv2.VideoWriter.fourcc(*"MJPG"), fps, (width, height)
    )
    for frame in frames:
        writer.write(frame)
    writer.release()


def test_sample_drops_blurry_and_duplicate_frames(tmp_path: Path) -> None:
    sharp = [pattern(n) for n in range(6)]
    frames = []
    for n, image in enumerate(sharp):
        frames += [image] * 5  # 0.5 s each at 10 fps -> one sample per image at 2 fps
        if n == 2:
            frames += [cv2.GaussianBlur(image, (31, 31), 12)] * 5  # walking blur
        if n == 4:
            frames += [image] * 5  # standing still: duplicate
    video = tmp_path / "clip.avi"
    write_video(video, frames)
    kept = sample(video, fps=2)
    assert len(kept) == 6
    assert min(k.shape[0] for k in kept) == 320  # short edge for the 256/224 crop


def test_score_reports_app_style_decisions() -> None:
    a, b, c = np.eye(3, dtype=np.float32)
    gallery = np.stack([a, b, c * 0.9 + a * 0.1])
    gallery /= np.linalg.norm(gallery, axis=1, keepdims=True)
    queries = np.stack([a, a, b, c, (a + b) / np.sqrt(2)]).astype(np.float32)
    result = score(
        queries,
        ["A", "A", "B", "C", ""],
        ["c1", "c1", "c2", "c3", "bg"],
        gallery,
        ["A", "B", "C"],
    )
    assert result["frames"] == 4 and result["background_frames"] == 1
    assert result["top1"] == 1.0 and result["clip_top1"] == 1.0
    assert result["wrong_decided"] == 0.0
    assert result["background_accepted"] == 0.0  # A and B tie: no margin, no decision


def test_score_counts_wrong_decisions_and_confusions() -> None:
    a, b = np.eye(2, dtype=np.float32)
    result = score(
        np.stack([a, a]), ["B", "A"], ["c1", "c2"], np.stack([a, b]), ["A", "B"]
    )
    assert result["top1"] == 0.5
    assert result["wrong_decided"] == 0.5
    assert result["confusions"] == [["B", "A", 1]]


def fake_api() -> AdminClient:
    venue, obj = "v" * 24, "o" * 24

    def handler(request: httpx.Request) -> httpx.Response:
        assert request.headers["Authorization"] == "Bearer secret"
        path = request.url.path.removeprefix("/api/v1/admin/")
        routes = {
            "venues": [
                {"id": venue, "name": "Museum"},
                {"id": "w" * 24, "name": "No agreement"},
            ],
            f"venues/{venue}/dataset": {"agreement": True, "role": "test"},
            f"venues/{'w' * 24}/dataset": {"agreement": False, "role": "train"},
            f"venues/{venue}/clips": {
                "clips": [
                    {
                        "clip_id": "c1",
                        "kind": "object",
                        "object_id": obj,
                        "slot": "A",
                        "device": "glasses",
                        "status": "uploaded",
                        "path": "venues/v/clips/a.mp4",
                    },
                    {
                        "clip_id": "c2",
                        "kind": "object",
                        "object_id": obj,
                        "slot": "B",
                        "device": "glasses",
                        "status": "uploading",
                        "path": "venues/v/clips/b.mp4",
                    },
                ]
            },
            f"venues/{venue}/objects": {
                "objects": [{"id": obj, "name": "Vase", "type": "artifact"}]
            },
            f"venues/{venue}/objects/{obj}": {"photos": [{"_id": "p" * 24}]},
        }
        if path.endswith("/photos/" + "p" * 24):
            return httpx.Response(200, content=b"jpeg")
        return httpx.Response(200, json=routes[path])

    return AdminClient(
        "https://api.test",
        "secret",
        httpx.Client(transport=httpx.MockTransport(handler)),
    )


def test_pull_downloads_only_agreed_uploaded_clips(tmp_path: Path) -> None:
    downloaded: list[str] = []

    def download(path: str, target: Path) -> None:
        downloaded.append(path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"mp4")

    summary = pull(fake_api(), download, tmp_path, log=lambda _: None)
    assert summary == {"venues": 1, "clips": 1, "downloaded": 1, "references": 1}
    assert downloaded == ["venues/v/clips/a.mp4"]
    record = json.loads((tmp_path / "venues" / ("v" * 24 + ".json")).read_text())
    assert (
        record["role"] == "test"
        and record["clips"][0]["file"] == "clips/venues/v/clips/a.mp4"
    )
    assert (
        pull(fake_api(), download, tmp_path, log=lambda _: None)["downloaded"] == 0
    )  # re-run skips


def synthetic_workspace(root: Path, objects: int = 3) -> Path:
    """Two venues (train + test), each object: one reference photo + one clip."""
    for role, venue in (("train", "t" * 24), ("test", "e" * 24)):
        objects_: list[dict[str, object]] = []
        clips: list[dict[str, object]] = []
        record = {
            "id": venue,
            "name": role,
            "role": role,
            "objects": objects_,
            "clips": clips,
        }
        for n in range(objects):
            obj = f"{role}{n}".ljust(24, "x")
            image = pattern(n + (0 if role == "train" else 50), 300)
            ref = root / "references" / venue / obj / "r.jpg"
            ref.parent.mkdir(parents=True, exist_ok=True)
            cv2.imwrite(str(ref), image)
            clip = root / "clips" / venue / f"{obj}.avi"
            clip.parent.mkdir(parents=True, exist_ok=True)
            write_video(
                clip,
                [
                    np.roll(image, s * 7, axis=1)
                    for s in range(0, 40, 5)
                    for _ in range(5)
                ],
            )
            objects_.append(
                {
                    "id": obj,
                    "name": obj,
                    "type": "painting",
                    "references": [str(ref.relative_to(root))],
                }
            )
            clips.append(
                {
                    "clip_id": f"{venue}{n}",
                    "kind": "object",
                    "object_id": obj,
                    "slot": "A",
                    "device": "glasses",
                    "file": str(clip.relative_to(root)),
                }
            )
        (root / "venues").mkdir(parents=True, exist_ok=True)
        (root / "venues" / f"{venue}.json").write_text(json.dumps(record))
    return root


def test_frames_manifest_has_references_and_clip_frames(tmp_path: Path) -> None:
    workspace = synthetic_workspace(tmp_path)
    count = extract(workspace, log=lambda _: None)
    rows = read_frames(workspace / "frames.csv")
    assert count == len(rows) > 6
    assert {r.source for r in rows} == {"reference", "clip"}
    assert {r.role for r in rows} == {"train", "test"}
    write_frames(tmp_path / "copy.csv", rows)
    assert read_frames(tmp_path / "copy.csv") == rows


def test_supcon_prefers_grouped_embeddings() -> None:
    torch = pytest.importorskip("torch")
    from ml.training.train import supcon

    labels = torch.tensor([0, 0, 1, 1, -1])
    grouped = torch.nn.functional.normalize(
        torch.tensor([[1.0, 0], [1, 0.05], [0, 1], [0.05, 1], [-1, -1]]), dim=1
    )
    mixed = torch.nn.functional.normalize(
        torch.tensor([[1.0, 0], [0, 1], [1, 0.05], [0.05, 1], [-1, -1]]), dim=1
    )
    assert supcon(grouped, labels) < supcon(mixed, labels)


def tiny_encoder() -> object:
    torch = pytest.importorskip("torch")
    pytest.importorskip("peft")
    transformers = pytest.importorskip("transformers")
    from ml.training.model import Encoder

    torch.manual_seed(0)
    config = transformers.Dinov2Config(
        hidden_size=32,
        num_hidden_layers=1,
        num_attention_heads=2,
        intermediate_size=64,
        image_size=224,
        patch_size=14,
    )
    return Encoder(transformers.Dinov2Model(config).eval())


def run_args(workspace: Path, skip_eval: bool) -> SimpleNamespace:
    return SimpleNamespace(
        workspace=workspace,
        rank=4,
        alpha=8,
        device="cpu",
        steps=3,
        p=3,
        k=2,
        background=0,
        seed=0,
        workers=0,
        lr=5e-3,
        epochs=2,
        temperature=0.1,
        skip_eval=skip_eval,
        download=False,
    )


def test_tiny_lora_run_trains_and_exports_onnx(tmp_path: Path) -> None:
    pytest.importorskip("onnxruntime")
    pytest.importorskip("onnx")
    from ml.training.export import export
    from ml.training.train import train

    workspace = synthetic_workspace(tmp_path)
    extract(workspace, log=lambda _: None)
    run = train(run_args(workspace, skip_eval=True), tiny_encoder())  # type: ignore[arg-type]
    history = json.loads((run / "history.json").read_text())
    assert len(history["epochs"]) == 2 and history["epochs"][0]["loss"] > 0
    info = export(run, base=tiny_encoder())  # type: ignore[arg-type]
    assert (run / "merged" / "config.json").exists()
    assert info["onnx"]["max_abs_error"] <= 1e-4
    assert info["model_id"] == f"dinov2-small-cls-l2-ft-{run.name}"


def test_training_scores_the_test_venue_and_keeps_only_improvements(
    tmp_path: Path,
) -> None:
    from ml.training.train import train

    workspace = synthetic_workspace(tmp_path)
    extract(workspace, log=lambda _: None)
    run = train(run_args(workspace, skip_eval=False), tiny_encoder())  # type: ignore[arg-type]
    history = json.loads((run / "history.json").read_text())
    assert "top1" in next(iter(history["baseline"].values()))
    assert all("test" in epoch for epoch in history["epochs"])
    saved = any(epoch.get("saved") for epoch in history["epochs"])
    assert (run / "adapter").exists() == saved
    # Test-venue objects never enter training.
    assert all(
        key.startswith("train")
        for key in json.loads((run / "objects.json").read_text())
    )
    assert "Fine-tuning report" in (run / "report.html").read_text()


def test_frame_background_flag() -> None:
    assert Frame("p", "v", "train", "clip", "").background
    assert not Frame("p", "v", "train", "clip", "o").background


def history_run(tmp_path: Path, after: dict | None) -> Path:
    before = {
        "name": "Test venue",
        "frames": 100,
        "clips": 10,
        "top1": 0.7,
        "top5": 0.85,
        "clip_top1": 0.8,
        "decided": 0.6,
        "wrong_decided": 0.06,
        "background_accepted": 0.04,
        "objects": {"Vase": [14, 20], "Jug": [18, 20]},
        "confusions": [["Vase", "Jug", 6]],
    }
    epochs = [
        {
            "epoch": 1,
            "loss": 1.0,
            "test": {"v": after or before},
            "saved": after is not None,
        }
    ]
    run = tmp_path / "run"
    run.mkdir()
    (run / "history.json").write_text(
        json.dumps({"baseline": {"v": before}, "epochs": epochs})
    )
    return run


def test_report_says_ship_when_wrong_answers_drop(tmp_path: Path) -> None:
    from ml.training.report import render, text_summary

    after = {
        "name": "Test venue",
        "top1": 0.82,
        "top5": 0.95,
        "clip_top1": 0.9,
        "decided": 0.7,
        "wrong_decided": 0.03,
        "background_accepted": 0.03,
        "objects": {"Vase": [19, 20], "Jug": [18, 20]},
        "confusions": [],
    }
    run = history_run(tmp_path, after)
    page = render(run)
    assert 'class="verdict ship"' in page
    assert "Vase" in page and "70% → 95%" in page  # object that got better
    assert "−3.0 pts" in page  # wrong announcements change
    assert "Worth shipping" in text_summary(run)


def test_report_says_keep_when_nothing_improved(tmp_path: Path) -> None:
    from ml.training.report import render

    assert 'class="verdict keep"' in render(history_run(tmp_path, None))


def test_report_flags_more_wrong_answers(tmp_path: Path) -> None:
    from ml.training.report import verdict

    before = {"wrong_decided": 0.05, "clip_top1": 0.8}
    assert verdict(before, {"wrong_decided": 0.07, "clip_top1": 0.85})[0] == "keep"
    assert verdict(before, {"wrong_decided": 0.05, "clip_top1": 0.85})[0] == "mixed"
