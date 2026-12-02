"""Download training clips (bucket) and reference photos (admin API).

Needs the admin token in ADMIN_TOKEN and Google credentials that can read the
dataset bucket (`gcloud auth application-default login` on your own machine).
Only venues whose data agreement is recorded are pulled; files already on disk
with the right size are skipped, so the command can be re-run after every visit.
"""

from __future__ import annotations

import json
import os
from collections.abc import Callable
from pathlib import Path
from typing import Any

import httpx

DEFAULT_API = "https://visitadvisor-api-t4ckjib5aq-ez.a.run.app"


class AdminClient:
    def __init__(self, base_url: str, token: str, client: httpx.Client | None = None):
        self.client = client or httpx.Client(timeout=60)
        self.base = base_url.rstrip("/") + "/api/v1/admin/"
        self.headers = {"Authorization": f"Bearer {token}"}

    def _get(self, path: str) -> httpx.Response:
        response = self.client.get(self.base + path, headers=self.headers)
        response.raise_for_status()
        return response

    def venues(self) -> list[dict[str, Any]]:
        result: list[dict[str, Any]] = self._get("venues").json()
        return result

    def dataset(self, venue_id: str) -> dict[str, Any]:
        result: dict[str, Any] = self._get(f"venues/{venue_id}/dataset").json()
        return result

    def clips(self, venue_id: str) -> list[dict[str, Any]]:
        result: list[dict[str, Any]] = self._get(f"venues/{venue_id}/clips").json()[
            "clips"
        ]
        return result

    def objects(self, venue_id: str) -> list[dict[str, Any]]:
        rows: list[dict[str, Any]] = []
        while True:
            page = self._get(
                f"venues/{venue_id}/objects?offset={len(rows)}&limit=50"
            ).json()
            rows += page["objects"]
            if len(page["objects"]) < 50:
                return rows

    def detail(self, venue_id: str, object_id: str) -> dict[str, Any]:
        result: dict[str, Any] = self._get(
            f"venues/{venue_id}/objects/{object_id}"
        ).json()
        return result

    def photo(self, venue_id: str, object_id: str, photo_id: str) -> bytes:
        return self._get(
            f"venues/{venue_id}/objects/{object_id}/photos/{photo_id}"
        ).content


Downloader = Callable[[str, Path], None]  # (bucket path, local file)


def gcs_downloader(bucket_name: str) -> Downloader:
    from google.cloud import (
        storage,  # type: ignore[import-untyped,import-not-found,attr-defined,unused-ignore]
    )

    bucket = storage.Client().bucket(bucket_name)

    def download(path: str, target: Path) -> None:
        target.parent.mkdir(parents=True, exist_ok=True)
        partial = target.with_suffix(target.suffix + ".part")
        bucket.blob(path).download_to_filename(str(partial))
        partial.replace(target)

    return download


def pull(
    api: AdminClient,
    download: Downloader,
    workspace: Path,
    venue_ids: list[str] | None = None,
    log: Callable[[str], None] = print,
) -> dict[str, Any]:
    summary = {"venues": 0, "clips": 0, "downloaded": 0, "references": 0}
    for venue in api.venues():
        if venue_ids and venue["id"] not in venue_ids:
            continue
        dataset = api.dataset(venue["id"])
        if not dataset.get("agreement"):
            log(f"skip {venue['name']}: no data agreement recorded")
            continue
        clips = [c for c in api.clips(venue["id"]) if c.get("status") == "uploaded"]
        if not clips:
            log(f"skip {venue['name']}: no uploaded clips yet")
            continue
        for clip in clips:
            target = workspace / "clips" / clip["path"]
            if not target.exists():
                download(clip["path"], target)
                summary["downloaded"] += 1
            clip["file"] = str(target.relative_to(workspace))
        objects = []
        for row in api.objects(venue["id"]):
            detail = api.detail(venue["id"], row["id"])
            photos = []
            for photo in detail.get("photos", []):
                file = (
                    workspace
                    / "references"
                    / venue["id"]
                    / row["id"]
                    / f"{photo['_id']}.jpg"
                )
                if not file.exists():
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.write_bytes(api.photo(venue["id"], row["id"], photo["_id"]))
                photos.append(str(file.relative_to(workspace)))
            summary["references"] += len(photos)
            objects.append(
                {
                    "id": row["id"],
                    "name": row["name"],
                    "type": row.get("type"),
                    "references": photos,
                }
            )
        record = {
            "id": venue["id"],
            "name": venue["name"],
            "role": dataset.get("role", "train"),
            "objects": objects,
            "clips": clips,
        }
        (workspace / "venues").mkdir(parents=True, exist_ok=True)
        (workspace / "venues" / f"{venue['id']}.json").write_text(
            json.dumps(record, indent=1)
        )
        summary["venues"] += 1
        summary["clips"] += len(clips)
        log(
            f"{venue['name']} ({record['role']}): "
            f"{len(clips)} clips, {len(objects)} objects"
        )
    return summary


def main(args: Any) -> None:
    token = os.environ.get("ADMIN_TOKEN")
    bucket = args.bucket or os.environ.get("DATASET_BUCKET")
    if not token or not bucket:
        raise SystemExit("Set ADMIN_TOKEN and DATASET_BUCKET (or --bucket).")
    summary = pull(
        AdminClient(args.api, token), gcs_downloader(bucket), args.workspace, args.venue
    )
    print(json.dumps(summary))
