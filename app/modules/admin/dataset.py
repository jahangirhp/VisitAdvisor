"""Training footage for the recognition model (the VA Capture app).

Staff film each object in short clips (two through the glasses, one with the
phone, plus background walks). Clips go straight from the phone into a private
Cloud Storage bucket: the server starts a resumable upload with its own service
account and hands the phone only that upload's address, so no cloud keys are
ever on a phone. Every clip is recorded here with its object ID, slot, device
and time, which is the label the training uses.

Nothing is filmed for a venue until its data agreement is marked.
"""

import csv
import io
import time
from datetime import UTC, datetime
from typing import Any, Literal, Protocol
from urllib.parse import quote
from uuid import uuid4

import httpx
from bson import ObjectId
from pydantic import BaseModel, ConfigDict, Field

from app.core.exceptions import ApplicationError

Slot = Literal["A", "B", "C", "X"]  # X = background or an extra clip


class VenueDataset(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    agreement: bool
    role: Literal["train", "test"] = "train"
    note: str | None = Field(default=None, max_length=500)


class ClipStart(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    kind: Literal["object", "background"] = "object"
    object_id: str | None = None
    slot: Slot = "A"
    device: Literal["glasses", "phone"]
    recorded_at: datetime
    duration_s: float = Field(gt=0, le=600)
    width: int | None = Field(default=None, ge=1, le=8000)
    height: int | None = Field(default=None, ge=1, le=8000)
    fps: float | None = Field(default=None, gt=0, le=120)
    # What on-device recognition said when filming started (a check, not the label).
    recognised_id: str | None = None
    recognised_score: float | None = Field(default=None, ge=-1, le=1)
    lookalike_of: str | None = None
    recorder: str | None = Field(default=None, max_length=200)
    notes: str | None = Field(default=None, max_length=500)


class Storage(Protocol):
    bucket: str

    async def start_upload(self, path: str, content_type: str) -> str: ...

    async def size(self, path: str) -> int | None: ...


class GcsStorage:
    """Cloud Storage through its JSON API with the service account's token
    from the metadata server (Cloud Run). No SDK, no keys."""

    def __init__(self, bucket: str, http: httpx.AsyncClient) -> None:
        self.bucket = bucket
        self.http = http
        self._token: tuple[str, float] | None = None

    async def _auth(self) -> dict[str, str]:
        if self._token is None or self._token[1] < time.monotonic() + 60:
            response = await self.http.get(
                "http://metadata.google.internal/computeMetadata/v1/instance/"
                "service-accounts/default/token",
                headers={"Metadata-Flavor": "Google"},
            )
            if response.is_error:
                raise ApplicationError(
                    "STORAGE_UNAVAILABLE", "Cloud storage is not reachable.", 503
                )
            data = response.json()
            self._token = (
                data["access_token"],
                time.monotonic() + float(data.get("expires_in", 300)),
            )
        return {"Authorization": "Bearer " + self._token[0]}

    async def start_upload(self, path: str, content_type: str) -> str:
        response = await self.http.post(
            f"https://storage.googleapis.com/upload/storage/v1/b/{self.bucket}/o",
            params={"uploadType": "resumable", "name": path},
            headers={**await self._auth(), "X-Upload-Content-Type": content_type},
            json={"name": path, "contentType": content_type},
        )
        location = response.headers.get("location")
        if response.is_error or not location:
            raise ApplicationError(
                "STORAGE_REFUSED",
                "Cloud storage refused the upload; check the bucket and its access.",
                502,
            )
        return location

    async def size(self, path: str) -> int | None:
        response = await self.http.get(
            f"https://storage.googleapis.com/storage/v1/b/{self.bucket}/o/"
            + quote(path, safe=""),
            headers=await self._auth(),
        )
        if response.status_code == 404:
            return None
        if response.is_error:
            raise ApplicationError(
                "STORAGE_UNAVAILABLE", "Cloud storage is not reachable.", 503
            )
        return int(response.json().get("size", 0))


class DatasetService:
    def __init__(self, database: Any) -> None:
        self.db = database
        self.clips = database["dataset_clips"]
        # Agreement and train/test role, one document per venue. Kept out of the
        # venue record itself: its model is strict, and an extra field there
        # made every venue read fail (e.g. creating objects returned 500).
        self.settings = database["venue_datasets"]

    async def _venue(self, location_id: str) -> dict[str, Any]:
        venue = await self.db["locations"].find_one({"_id": ObjectId(location_id)})
        if venue is None:
            raise ApplicationError("LOCATION_NOT_FOUND", "Venue not found.", 404)
        return venue

    async def _settings(self, venue: dict[str, Any]) -> dict[str, Any]:
        location_id = str(venue["_id"])
        stored = await self.settings.find_one({"location_id": location_id})
        if stored is None and venue.get("dataset"):
            # Move settings saved by the first version out of the venue record.
            stored = {"location_id": location_id, **venue["dataset"]}
            await self.settings.insert_one(dict(stored))
            await self.db["locations"].update_one(
                {"_id": venue["_id"]}, {"$unset": {"dataset": ""}}
            )
        return stored or {}

    async def venue(self, location_id: str) -> dict[str, Any]:
        venue = await self._venue(location_id)
        dataset = await self._settings(venue)
        return {
            "agreement": bool(dataset.get("agreement")),
            "role": dataset.get("role", "train"),
            "note": dataset.get("note"),
            "updated_at": dataset.get("updated_at"),
        }

    async def set_venue(self, location_id: str, data: VenueDataset) -> dict[str, Any]:
        venue = await self._venue(location_id)
        current = await self._settings(venue)
        values = {**data.model_dump(), "updated_at": datetime.now(UTC).isoformat()}
        if current:
            await self.settings.update_one(
                {"location_id": location_id}, {"$set": values}
            )
        else:
            await self.settings.insert_one({"location_id": location_id, **values})
        return await self.venue(location_id)

    async def start(
        self, location_id: str, data: ClipStart, storage: Storage
    ) -> dict[str, Any]:
        venue = await self._venue(location_id)
        settings = await self._settings(venue)
        if not settings.get("agreement"):
            raise ApplicationError(
                "NO_DATA_AGREEMENT",
                "Mark the venue's data agreement before filming.",
                409,
            )
        if data.kind == "object":
            if not data.object_id or not ObjectId.is_valid(data.object_id):
                raise ApplicationError("OBJECT_REQUIRED", "Choose the object.", 422)
            obj = await self.db["objects"].find_one(
                {"_id": ObjectId(data.object_id), "location_id": location_id},
                {"_id": 1},
            )
            if obj is None:
                raise ApplicationError(
                    "OBJECT_NOT_FOUND", "Object not found in this venue.", 404
                )
        label = data.object_id if data.kind == "object" else "background"
        stamp = data.recorded_at.astimezone(UTC).strftime("%Y%m%d-%H%M%S")
        clip_id = uuid4().hex[:16]
        path = (
            f"venues/{location_id}/clips/{label}_{data.slot}_{data.device}_"
            f"{stamp}_{clip_id[:6]}.mp4"
        )
        upload_url = await storage.start_upload(path, "video/mp4")
        record = {
            "clip_id": clip_id,
            "location_id": location_id,
            "venue_role": settings.get("role", "train"),
            **data.model_dump(mode="json"),
            "object_id": data.object_id if data.kind == "object" else None,
            "path": path,
            "bucket": storage.bucket,
            "status": "uploading",
            "created_at": datetime.now(UTC).isoformat(),
        }
        await self.clips.insert_one(record)
        return {"clip_id": clip_id, "upload_url": upload_url, "path": path}

    async def complete(self, clip_id: str, storage: Storage) -> dict[str, Any]:
        record = await self.clips.find_one({"clip_id": clip_id})
        if record is None:
            raise ApplicationError("CLIP_NOT_FOUND", "Clip not found.", 404)
        size = await storage.size(record["path"])
        if not size:
            raise ApplicationError(
                "UPLOAD_INCOMPLETE", "The clip has not arrived yet; retry.", 409
            )
        await self.clips.update_one(
            {"clip_id": clip_id},
            {
                "$set": {
                    "status": "uploaded",
                    "size_bytes": size,
                    "uploaded_at": datetime.now(UTC).isoformat(),
                }
            },
        )
        return {"clip_id": clip_id, "status": "uploaded", "size_bytes": size}

    async def list(self, location_id: str) -> list[dict[str, Any]]:
        await self._venue(location_id)
        rows = await self.clips.find({"location_id": location_id}).to_list()
        return [
            {
                key: row.get(key)
                for key in (
                    "clip_id",
                    "kind",
                    "object_id",
                    "slot",
                    "device",
                    "recorded_at",
                    "duration_s",
                    "status",
                    "path",
                )
            }
            for row in rows
        ]

    async def csv(self, location_id: str) -> str:
        await self._venue(location_id)
        rows = await self.clips.find(
            {"location_id": location_id, "status": "uploaded"}
        ).to_list()
        out = io.StringIO()
        fields = [
            "path",
            "venue",
            "venue_role",
            "kind",
            "object",
            "slot",
            "device",
            "recorded_at",
            "duration_s",
            "width",
            "height",
            "fps",
            "recognised_id",
            "recognised_score",
            "lookalike_of",
            "recorder",
            "notes",
        ]
        writer = csv.DictWriter(out, fieldnames=fields)
        writer.writeheader()
        for row in sorted(rows, key=lambda r: str(r.get("recorded_at"))):
            writer.writerow(
                {
                    **{key: row.get(key) for key in fields},
                    "path": f"gs://{row['bucket']}/{row['path']}",
                    "venue": row["location_id"],
                    "object": row.get("object_id") or "background",
                }
            )
        return out.getvalue()
