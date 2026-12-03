"""Token-protected administration; no credentials are embedded in the UI."""

import asyncio
import io
import secrets
from datetime import UTC, datetime
from typing import Annotated, Any, Literal, cast

from bson import ObjectId
from fastapi import APIRouter, Depends, File, Form, Header, Query, Request, UploadFile
from fastapi.responses import Response
from pydantic import BaseModel, ConfigDict, Field
from pymongo.asynchronous.database import AsyncDatabase

from app.core.domain import NonBlank, validate_id
from app.core.exceptions import ApplicationError
from app.db.mongodb import get_database
from app.modules.admin.capture import (
    MAX_FOREGROUND_MASK_BYTES,
    GuidedCaptureMetadata,
    parse_capture_metadata,
)
from app.modules.admin.content import ContentService
from app.modules.admin.dataset import ClipStart, VenueDataset
from app.modules.admin.server_capture import (
    AnalysisPrompt,
    AnalysisResult,
    CaptureAnalyzer,
    failure,
)
from app.modules.admin.service import PhotoService
from app.modules.knowledge.topics import (
    MAX_TOPICS,
    ContentTopic,
    topic_key,
    venue_topics,
)
from app.modules.locations.models import Location, LocationCreate, LocationData
from app.modules.locations.repository import LocationRepository
from app.modules.locations.service import LocationService
from app.modules.objects.models import Object, ObjectCreate
from app.modules.objects.repository import ObjectRepository
from app.modules.objects.service import ObjectService
from app.modules.recognition.images import MAX_IMAGE_BYTES
from app.modules.sources.models import SourceCreate
from app.modules.sources.repository import SourceRepository
from app.modules.visual.features import DinoEncoder, ImageEncoder, VisualFailure


def require_admin(
    request: Request, authorization: Annotated[str | None, Header()] = None
) -> None:
    configured = request.app.state.settings.admin_token
    if configured is None or not configured.get_secret_value():
        raise ApplicationError("ADMIN_DISABLED", "Admin access is not configured.", 503)
    expected = "Bearer " + configured.get_secret_value()
    if not authorization or not secrets.compare_digest(
        authorization.encode(), expected.encode()
    ):
        raise ApplicationError("ADMIN_UNAUTHORIZED", "Enter a valid admin token.", 401)


router = APIRouter(
    prefix="/admin", tags=["admin photos"], dependencies=[Depends(require_admin)]
)
Database = Annotated[AsyncDatabase[dict[str, Any]], Depends(get_database)]


def service(request: Request, database: Database) -> PhotoService:
    settings = request.app.state.settings
    return PhotoService(
        database,
        settings.admin_planar_photo_target,
        settings.admin_multiview_photo_target,
    )


Service = Annotated[PhotoService, Depends(service)]


@router.post("/capture/analyze", response_model=AnalysisResult)
async def analyze_capture(
    request: Request, prompt: Annotated[AnalysisPrompt, Query()]
) -> Response:
    settings = request.app.state.settings
    if not settings.admin_capture_server_enabled:
        raise failure("DISABLED", "Server photo analysis is not enabled.", 503)
    analyzer = getattr(request.app.state, "admin_capture_analyzer", None)
    if analyzer is None:
        analyzer = CaptureAnalyzer(settings.admin_capture_model_directory)
        request.app.state.admin_capture_analyzer = analyzer
    result = await analyzer.analyze(prompt, request)
    return Response(
        result.model_dump_json(),
        media_type="application/json",
        headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"},
    )


class PhotoMetadata(BaseModel):
    viewpoint: str = Field(min_length=1, max_length=300)
    photographer: str = Field(min_length=1, max_length=200)
    capture_group: str = Field(min_length=1, max_length=200)
    rights: str = Field(min_length=1, max_length=1000)
    source_id: str
    capture_metadata: GuidedCaptureMetadata | None = None


class ObjectObservation(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    observer: str = Field(min_length=1, max_length=200)
    reviewed: Literal[True] | None = None


class AdminObjectCreate(ObjectCreate):
    observation: ObjectObservation | None = None


class AdminVenueCreate(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    name: NonBlank = Field(max_length=300)


@router.post("/venues", status_code=201)
async def create_venue(
    data: LocationCreate | AdminVenueCreate, database: Database
) -> Location:
    repository = LocationRepository(database)
    if isinstance(data, LocationCreate):
        return await LocationService(repository).create(data)
    return await repository.create(
        LocationData(name=data.name, slug=f"venue-{ObjectId()}", type="other")
    )


class VenueRename(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    name: NonBlank = Field(max_length=300)
    city: str | None = Field(default=None, max_length=200)


@router.patch("/venues/{location_id}")
async def rename_venue(
    location_id: str, data: VenueRename, database: Database
) -> dict[str, Any]:
    """Change a venue's name (and city). Its id, objects and photos stay; the
    visitor download gets the new name with its next version."""
    location_id = validate_id(location_id)
    changes: dict[str, Any] = {"name": data.name, "updated_at": datetime.now(UTC)}
    if "city" in data.model_fields_set:
        changes["city"] = (data.city or "").strip() or None
    result = await database["locations"].update_one(
        {"_id": ObjectId(location_id)}, {"$set": changes}
    )
    if result.matched_count == 0:
        raise ApplicationError("VENUE_NOT_FOUND", "Venue not found.", 404)
    row = await database["locations"].find_one({"_id": ObjectId(location_id)})
    return {"id": location_id, "name": row["name"], "city": row.get("city")}


@router.get("/venues")
async def venues(
    database: Database, offset: Annotated[int, Query(ge=0)] = 0
) -> list[dict[str, Any]]:
    deleted = await deleted_venue_ids(database)
    rows = (
        await database["locations"]
        .find({}, {"name": 1, "city": 1})
        .sort("_id", 1)
        .to_list()
    )
    rows = [row for row in rows if str(row["_id"]) not in deleted]
    return [
        {"id": str(row["_id"]), "name": row["name"], "city": row.get("city", "")}
        for row in rows[offset : offset + 100]
    ]


async def deleted_venue_ids(database: AsyncDatabase[dict[str, Any]]) -> set[str]:
    rows = await database["venue_deletions"].find({}, {"location_id": 1}).to_list()
    return {row["location_id"] for row in rows}


class VenueDeletion(BaseModel):
    """The admin retypes the venue name and says who is deleting it."""

    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    confirm_name: NonBlank = Field(max_length=300)
    deleted_by: NonBlank = Field(max_length=200)


@router.post("/venues/{location_id}/delete", status_code=204)
async def delete_venue(
    location_id: str,
    data: VenueDeletion,
    request: Request,
    database: Database,
    user_agent: Annotated[str | None, Header()] = None,
) -> Response:
    """Removes a venue from the admin and visitor apps, the live camera and
    offline downloads. Nothing is erased: the venue is set inactive and a
    deletion record (who, when, a snapshot) is kept, so it can be restored."""
    location_id = validate_id(location_id)
    venue = await database["locations"].find_one({"_id": ObjectId(location_id)})
    if venue is None or location_id in await deleted_venue_ids(database):
        raise ApplicationError("VENUE_NOT_FOUND", "Venue not found.", 404)
    if data.confirm_name != venue["name"].strip():
        raise ApplicationError(
            "VENUE_NAME_MISMATCH",
            "The name typed does not match the venue name.",
            409,
        )
    snapshot = {k: v for k, v in venue.items() if k != "_id"}
    now = datetime.now(UTC)
    await database["venue_deletions"].insert_one(
        {
            "location_id": location_id,
            "name": venue["name"],
            "deleted_by": data.deleted_by,
            "deleted_at": now,
            "user_agent": (user_agent or "")[:300],
            "object_count": await database["objects"].count_documents(
                {"location_id": location_id}
            ),
            "previous_status": venue.get("status", "active"),
            "venue": snapshot,
        }
    )
    await database["locations"].update_one(
        {"_id": ObjectId(location_id)},
        {"$set": {"status": "inactive", "updated_at": now}},
    )
    await refresh_camera(request, location_id, "")
    return Response(status_code=204)


class VenueTopicInput(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    key: str | None = Field(default=None, pattern=r"^[a-z0-9_]{1,40}$")
    label: NonBlank = Field(max_length=60)
    guidance: str = Field(default="", max_length=500)


class VenueTopics(BaseModel):
    model_config = ConfigDict(extra="forbid")
    topics: list[VenueTopicInput] = Field(min_length=1, max_length=MAX_TOPICS)


@router.get("/venues/{location_id}/topics")
async def get_venue_topics(location_id: str, database: Database) -> dict[str, Any]:
    """The content topics visitors can choose from (venue default if unset)."""
    location_id = validate_id(location_id)
    if not await database["locations"].find_one({"_id": ObjectId(location_id)}):
        raise ApplicationError("VENUE_NOT_FOUND", "Venue not found.", 404)
    topics = await venue_topics(database, location_id)
    return {"topics": [topic.model_dump() for topic in topics]}


@router.put("/venues/{location_id}/topics")
async def set_venue_topics(
    location_id: str, data: VenueTopics, database: Database
) -> dict[str, Any]:
    """Order matters: the spoken menu lists topics in this order. Keys stay
    stable when a topic is renamed, so written texts keep their topic."""
    location_id = validate_id(location_id)
    topics: list[ContentTopic] = []
    for item in data.topics:
        key = item.key or topic_key(item.label)
        if any(t.key == key for t in topics):
            raise ApplicationError(
                "DUPLICATE_TOPIC", f"Two topics are called {item.label}.", 422
            )
        topics.append(ContentTopic(key=key, label=item.label, guidance=item.guidance))
    result = await database["locations"].update_one(
        {"_id": ObjectId(location_id)},
        {"$set": {"content_topics": [t.model_dump() for t in topics]}},
    )
    if result.matched_count == 0:
        raise ApplicationError("VENUE_NOT_FOUND", "Venue not found.", 404)
    return {"topics": [topic.model_dump() for topic in topics]}


@router.get("/venue-deletions")
async def venue_deletions(database: Database) -> list[dict[str, Any]]:
    rows = (
        await database["venue_deletions"]
        .find(
            {},
            {
                "location_id": 1,
                "name": 1,
                "deleted_by": 1,
                "deleted_at": 1,
                "object_count": 1,
            },
        )
        .sort("deleted_at", -1)
        .limit(100)
        .to_list()
    )
    return [
        {
            "location_id": row["location_id"],
            "name": row["name"],
            "deleted_by": row["deleted_by"],
            "deleted_at": row["deleted_at"].replace(tzinfo=UTC).isoformat(),
            "object_count": row.get("object_count", 0),
        }
        for row in rows
    ]


@router.get("/venues/{location_id}/objects")
async def objects(
    location_id: str,
    service: Service,
    offset: Annotated[int, Query(ge=0)] = 0,
    limit: Annotated[int, Query(ge=1, le=50)] = 50,
) -> dict[str, Any]:
    return await service.inventory(validate_id(location_id), offset, limit)


@router.post("/venues/{location_id}/objects", status_code=201)
async def create_object(
    location_id: str, data: AdminObjectCreate, database: Database
) -> Object:
    locations = LocationService(LocationRepository(database))
    sources = SourceRepository(database)
    catalog_data = ObjectCreate.model_validate(data.model_dump(exclude={"observation"}))
    # A manual observation is the operator's assertion, never an official museum
    # or generated source. Existing catalog validation still checks every link.
    location = await locations.get(location_id)
    if data.observation is not None:
        ids = list({validate_id(value) for value in catalog_data.source_ids})
        if ids and await sources.count_for_location(ids, location.id) != len(ids):
            raise ApplicationError(
                "INVALID_SOURCE_REFERENCE", "Sources must belong to this venue.", 422
            )
        observer = data.observation.observer.strip()
        if not observer:
            raise ApplicationError("REVIEW_REQUIRED", "Enter your name.", 422)
        observation = await sources.create(
            SourceCreate(
                title=(
                    f"On-site identification: {data.name}"
                    if data.observation.reviewed
                    else f"Admin object entry: {data.name}"
                ),
                type="manual",
                publisher=observer,
            ),
            location.id,
        )
        catalog_data.source_ids = [*ids, observation.id]
    return await ObjectService(
        ObjectRepository(database),
        locations,
        sources,
    ).create(location.id, catalog_data)


@router.get("/venues/{location_id}/objects/{object_id}")
async def detail(location_id: str, object_id: str, service: Service) -> dict[str, Any]:
    return await service.detail(validate_id(location_id), validate_id(object_id))


@router.delete("/venues/{location_id}/objects/{object_id}", status_code=204)
async def delete_object(
    location_id: str, object_id: str, request: Request, service: Service
) -> Response:
    location_id, object_id = validate_id(location_id), validate_id(object_id)
    lock = request.app.state.admin_preparation_lock
    if lock.locked():
        raise ApplicationError(
            "PREPARATION_BUSY", "Photos are being saved. Retry shortly.", 409
        )
    async with lock:
        await service.delete_object(location_id, object_id)
        await refresh_camera(request, location_id, object_id)
    return Response(status_code=204)


async def refresh_camera(request: Request, location_id: str, object_id: str) -> None:
    """The camera reloads its catalogue after the next request."""
    request.app.state.visual_geometry_cache.pop(object_id, None)
    camera = request.app.state.camera.state
    for name in ("references", "venue_references"):
        references = getattr(camera, name, None)
        if references is not None and (
            references.location_id == location_id
            or object_id in getattr(references, "object_ids", [])
        ):
            await references.invalidate()


class ObjectEdit(BaseModel):
    """Only the fields sent are changed; an empty optional text clears it."""

    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    name: NonBlank | None = Field(default=None, max_length=300)
    type: NonBlank | None = Field(default=None, max_length=100)
    description: str | None = Field(default=None, max_length=10000)
    creator: str | None = Field(default=None, max_length=300)
    year: str | None = Field(default=None, max_length=300)


@router.patch("/venues/{location_id}/objects/{object_id}", status_code=204)
async def edit_object(
    location_id: str,
    object_id: str,
    edit: ObjectEdit,
    request: Request,
    service: Service,
) -> Response:
    location_id, object_id = validate_id(location_id), validate_id(object_id)
    changes: dict[str, Any] = {}
    for field in edit.model_fields_set:
        value = getattr(edit, field)
        if field in {"name", "type"}:
            if value is None:
                raise ApplicationError("REVIEW_REQUIRED", f"Enter a {field}.", 422)
            changes[field] = value
        else:
            changes[field] = value or None
    await service.edit_object(location_id, object_id, changes)
    await refresh_camera(request, location_id, object_id)
    return Response(status_code=204)


class EnabledChange(BaseModel):
    model_config = ConfigDict(extra="forbid")
    enabled: bool


@router.patch("/venues/{location_id}/objects/{object_id}/recognition", status_code=204)
async def set_object_enabled(
    location_id: str,
    object_id: str,
    change: EnabledChange,
    request: Request,
    service: Service,
) -> Response:
    """Enable/disable an object for recognition without deleting anything."""
    location_id, object_id = validate_id(location_id), validate_id(object_id)
    await service.set_object_enabled(location_id, object_id, change.enabled)
    await refresh_camera(request, location_id, object_id)
    return Response(status_code=204)


@router.patch(
    "/venues/{location_id}/objects/{object_id}/photos/{photo_id}", status_code=204
)
async def set_photo_enabled(
    location_id: str,
    object_id: str,
    photo_id: str,
    change: EnabledChange,
    request: Request,
    service: Service,
) -> Response:
    """Enable/disable one photo for recognition; the photo is kept."""
    location_id, object_id, photo_id = (
        validate_id(location_id),
        validate_id(object_id),
        validate_id(photo_id),
    )
    await service.set_photo_enabled(location_id, object_id, photo_id, change.enabled)
    await refresh_camera(request, location_id, object_id)
    return Response(status_code=204)


class AngleChange(BaseModel):
    model_config = ConfigDict(extra="forbid")
    confirmed: bool


@router.put("/venues/{location_id}/objects/{object_id}/photos/{photo_id}/angle")
async def confirm_photo_angle(
    location_id: str,
    object_id: str,
    photo_id: str,
    change: AngleChange,
    request: Request,
    service: Service,
) -> dict[str, Any]:
    """Confirm a saved photo's angle, then prepare the object again so the
    visitor app counts it (3D objects need two confirmed, different angles)."""
    location_id, object_id, photo_id = (
        validate_id(location_id),
        validate_id(object_id),
        validate_id(photo_id),
    )
    await service.confirm_angle(location_id, object_id, photo_id, change.confirmed)
    result = await prepare_object(request, service, location_id, object_id, True)
    await refresh_camera(request, location_id, object_id)
    return result


@router.post("/venues/{location_id}/objects/{object_id}/photos", status_code=201)
async def upload(
    location_id: str,
    object_id: str,
    request: Request,
    service: Service,
    image: Annotated[UploadFile, File()],
    viewpoint: Annotated[str, Form(min_length=1, max_length=300)],
    capture_group: Annotated[str, Form(min_length=1, max_length=200)],
    rights: Annotated[str, Form(min_length=1, max_length=1000)],
    photographer: Annotated[str, Form(min_length=1, max_length=200)] = "Not supplied",
    reviewed: Annotated[bool | None, Form()] = None,
    source_id: Annotated[str, Form()] = "",
    capture_metadata: Annotated[str | None, Form(max_length=32768)] = None,
    foreground_mask: Annotated[UploadFile | None, File()] = None,
) -> dict[str, str]:
    try:
        if reviewed is False or any(
            not value.strip()
            for value in (viewpoint, photographer, capture_group, rights)
        ):
            raise ApplicationError(
                "REVIEW_REQUIRED",
                "Complete the photo details or retry the upload.",
                422,
            )
        data = await image.read(MAX_IMAGE_BYTES + 1)
        metadata = PhotoMetadata(
            viewpoint=viewpoint.strip(),
            photographer=photographer.strip(),
            capture_group=capture_group.strip(),
            rights=rights.strip(),
            source_id=validate_id(source_id) if source_id else "",
            capture_metadata=parse_capture_metadata(capture_metadata),
        )
        mask = (
            await foreground_mask.read(MAX_FOREGROUND_MASK_BYTES + 1)
            if foreground_mask is not None
            else None
        )
        lock = request.app.state.admin_preparation_lock
        if lock.locked():
            raise ApplicationError(
                "PREPARATION_BUSY", "Photos are being saved. Retry shortly.", 409
            )
        async with lock:
            photo_id = await service.upload(
                validate_id(location_id),
                validate_id(object_id),
                data,
                image.content_type,
                metadata.model_dump(mode="json", exclude_none=True),
                foreground_mask=mask,
                mask_content_type=(
                    foreground_mask.content_type
                    if foreground_mask is not None
                    else None
                ),
            )
        return {"id": photo_id, "status": "saved_for_preparation"}
    finally:
        await image.close()
        if foreground_mask is not None:
            await foreground_mask.close()


def shrink_jpeg(image: bytes, max_side: int) -> bytes:
    """A smaller copy (longest side at most max_side) of a prepared JPEG."""
    from PIL import Image

    with Image.open(io.BytesIO(image)) as opened:
        if max(opened.size) <= max_side:
            return image
        small = opened.convert("RGB")
    small.thumbnail((max_side, max_side))
    out = io.BytesIO()
    small.save(out, "JPEG", quality=82)
    return out.getvalue()


@router.get("/venues/{location_id}/objects/{object_id}/photos/{photo_id}")
async def photo(
    location_id: str,
    object_id: str,
    photo_id: str,
    service: Service,
    max_side: Annotated[int | None, Query(ge=64, le=2048)] = None,
) -> Response:
    row = await service.photos.find_one(
        {
            "_id": ObjectId(validate_id(photo_id)),
            "location_id": validate_id(location_id),
            "object_id": validate_id(object_id),
        }
    )
    if row is None:
        raise ApplicationError("PHOTO_NOT_FOUND", "Photo not found.", 404)
    # Serve only validated, metadata-free JPEGs; never raw EXIF/GPS data.
    from app.modules.recognition.images import prepare_image

    image = await asyncio.to_thread(
        prepare_image, bytes(row["data"]), row["content_type"]
    )
    if max_side:  # thumbnails for staff lists
        image = await asyncio.to_thread(shrink_jpeg, image, max_side)
    return Response(
        image,
        media_type="image/jpeg",
        headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"},
    )


@router.get("/venues/{location_id}/objects/{object_id}/photos/{photo_id}/mask")
async def foreground_mask(
    location_id: str, object_id: str, photo_id: str, service: Service
) -> Response:
    row = await service.photos.find_one(
        {
            "_id": ObjectId(validate_id(photo_id)),
            "location_id": validate_id(location_id),
            "object_id": validate_id(object_id),
        },
        {"foreground_mask_data": 1},
    )
    if row is None or not row.get("foreground_mask_data"):
        raise ApplicationError("MASK_NOT_FOUND", "Foreground mask not found.", 404)
    return Response(
        bytes(row["foreground_mask_data"]),
        media_type="image/png",
        headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"},
    )


@router.delete(
    "/venues/{location_id}/objects/{object_id}/photos/{photo_id}", status_code=204
)
async def remove_photo(
    location_id: str, object_id: str, photo_id: str, request: Request, service: Service
) -> Response:
    location_id, object_id, photo_id = (
        validate_id(location_id),
        validate_id(object_id),
        validate_id(photo_id),
    )
    lock = request.app.state.admin_preparation_lock
    if lock.locked():
        raise ApplicationError(
            "PREPARATION_BUSY", "Preparation is running; retry shortly.", 409
        )
    async with lock:
        # A published photo is first removed from the active reference set.
        await service.unpublish_photo(location_id, object_id, photo_id)
        result = await service.photos.delete_one(
            {
                "_id": ObjectId(photo_id),
                "location_id": location_id,
                "object_id": object_id,
            }
        )
        if not result.deleted_count:
            raise ApplicationError("PHOTO_NOT_FOUND", "Photo not found.", 404)
        await refresh_camera(request, location_id, object_id)
        return Response(status_code=204)


@router.post("/venues/{location_id}/objects/{object_id}/save")
@router.post("/venues/{location_id}/objects/{object_id}/prepare")
async def prepare(
    location_id: str, object_id: str, request: Request, service: Service
) -> dict[str, Any]:
    return await prepare_object(
        request,
        service,
        validate_id(location_id),
        validate_id(object_id),
        request.url.path.endswith("/save"),
    )


async def prepare_object(
    request: Request,
    service: PhotoService,
    location_id: str,
    object_id: str,
    allow_existing: bool,
) -> dict[str, Any]:
    # One foreground preparation at a time, with no unbounded background queue.
    lock = request.app.state.admin_preparation_lock
    if lock.locked():
        raise ApplicationError(
            "PREPARATION_BUSY", "Another preparation is running; retry shortly.", 409
        )
    async with lock:
        try:
            encoder = getattr(request.app.state, "admin_encoder", None)
            if encoder is None:
                encoder = await asyncio.to_thread(DinoEncoder)
                request.app.state.admin_encoder = encoder
            return await service.publish(
                location_id,
                object_id,
                cast(ImageEncoder, encoder),
                allow_existing=allow_existing,
            )
        except VisualFailure:
            raise ApplicationError(
                "MODEL_UNAVAILABLE",
                "Install visual dependencies and cached model weights first.",
                503,
            ) from None


# ---------------------------------------------------------------- content


class ContentAI:
    """The configured content AI: a source finder and a writer, plus clients."""

    def __init__(
        self, provider: str, ai: Any, pages: Any, settings: Any, backup: Any = None
    ) -> None:
        from app.modules.knowledge.assist import FallbackJson, GeminiJson, OpenAIJson
        from app.modules.knowledge.free import FreeResearcher, GeminiContentGenerator
        from app.modules.knowledge.provider import OpenAIContentGenerator
        from app.modules.knowledge.research import WebResearcher

        self.ai, self.pages, self.backup = ai, pages, backup
        if provider == "gemini":
            model = settings.gemini_model
            self.researcher: Any = FreeResearcher(ai, model, pages)
            self.generator: Any = GeminiContentGenerator(ai, model)
            self.assist: Any = GeminiJson(ai, model)
            if backup is not None:  # OpenAI key also set: short answers fall back
                self.assist = FallbackJson(
                    self.assist, OpenAIJson(backup, settings.llm_model)
                )
        else:
            model = settings.llm_model
            self.researcher = WebResearcher(ai, model, pages)
            self.generator = OpenAIContentGenerator(ai, model)
            self.assist = OpenAIJson(ai, model)

    async def __aenter__(self) -> "ContentAI":
        return self

    async def __aexit__(self, *_: object) -> None:
        await self.ai.aclose()
        await self.pages.aclose()
        if self.backup is not None:
            await self.backup.aclose()


def content_ai(request: Request) -> ContentAI:
    """Gemini (free tier) when configured, else OpenAI; a credential-free
    page downloader either way."""
    import httpx

    settings = request.app.state.settings
    factory = getattr(request.app.state, "content_clients", None)
    if factory is not None:  # tests: (ai, pages) is OpenAI, or (provider, ai, pages)
        made = factory()
        provider, ai, pages = made if len(made) == 3 else ("openai", *made)
        return ContentAI(provider, ai, pages, settings)

    def has(key: Any) -> bool:
        return key is not None and bool(key.get_secret_value().strip())

    choice = settings.content_ai
    if choice == "auto":
        choice = "gemini" if has(settings.gemini_api_key) else "openai"
    pages = httpx.AsyncClient(
        timeout=10,
        follow_redirects=False,
        headers={"User-Agent": "VisitAdvisor content research (museum guide)"},
    )
    if choice == "gemini":
        if not has(settings.gemini_api_key):
            raise ApplicationError(
                "GEMINI_API_KEY_REQUIRED",
                "Content AI is set to Gemini but GEMINI_API_KEY is missing.",
                503,
            )
        ai = httpx.AsyncClient(
            timeout=120,
            headers={"x-goog-api-key": settings.gemini_api_key.get_secret_value()},
        )
        backup = None
        if has(settings.openai_api_key):
            backup = httpx.AsyncClient(
                timeout=120,
                headers={
                    "Authorization": "Bearer "
                    + settings.openai_api_key.get_secret_value()
                },
            )
        return ContentAI("gemini", ai, pages, settings, backup)
    if not has(settings.openai_api_key):
        raise ApplicationError(
            "OPENAI_API_KEY_REQUIRED",
            "Content search is not configured on the server. Set GEMINI_API_KEY "
            "(free) or OPENAI_API_KEY.",
            503,
        )
    ai = httpx.AsyncClient(
        timeout=120,
        headers={
            "Authorization": "Bearer " + settings.openai_api_key.get_secret_value()
        },
    )
    return ContentAI("openai", ai, pages, settings)


class SourceDecision(BaseModel):
    model_config = ConfigDict(extra="forbid")
    decision: Literal["accepted", "rejected"]


class ContentEdit(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    summary: NonBlank | None = Field(default=None, max_length=600)
    topics: dict[str, NonBlank] | None = Field(default=None, max_length=8)
    introduction: NonBlank | None = Field(default=None, max_length=2000)
    story: NonBlank | None = Field(default=None, max_length=4000)
    history: NonBlank | None = Field(default=None, max_length=6000)
    interesting_fact: NonBlank | None = Field(default=None, max_length=1000)
    facts: list[NonBlank] | None = Field(default=None, max_length=5)


MAX_LABEL_IMAGE_BYTES = 12_000_000
ContentPath = "/venues/{location_id}/objects/{object_id}/content"


@router.get(ContentPath)
async def content_state(
    location_id: str, object_id: str, database: Database
) -> dict[str, Any]:
    return await ContentService(database).state(
        validate_id(location_id), validate_id(object_id)
    )


@router.post(ContentPath + "/research")
async def find_content(
    location_id: str, object_id: str, request: Request, database: Database
) -> dict[str, Any]:
    """Web search (OpenAI) for pages about the object; pages are downloaded by
    the server and only passages about the object are kept for review."""
    async with content_ai(request) as ai:
        return await ContentService(database).research(
            validate_id(location_id), validate_id(object_id), ai.researcher, ai.assist
        )


class SourceURL(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    url: NonBlank = Field(max_length=2000, pattern=r"^https?://")


@router.post(ContentPath + "/sources")
async def add_content_source(
    location_id: str,
    object_id: str,
    body: SourceURL,
    request: Request,
    database: Database,
) -> dict[str, Any]:
    """Staff paste a web page's address; the server downloads it, keeps the
    passages and accepts it as a source."""
    async with content_ai(request) as ai:
        return await ContentService(database).add_source(
            validate_id(location_id), validate_id(object_id), body.url, ai.researcher
        )


@router.post(ContentPath + "/auto")
async def write_content_with_ai(
    location_id: str, object_id: str, request: Request, database: Database
) -> dict[str, Any]:
    """One tap: web search by name, accept the pages about the object, write
    the visitor text. The text stays unreviewed until staff approve it."""
    async with content_ai(request) as ai:
        return await ContentService(database).auto(
            validate_id(location_id),
            validate_id(object_id),
            ai.researcher,
            ai.generator,
            ai.assist,
        )


class LabelText(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    text: NonBlank = Field(max_length=4000)


@router.post("/venues/{location_id}/label/read")
async def read_label_text(
    location_id: str, body: LabelText, request: Request, database: Database
) -> dict[str, Any]:
    """Suggested object details from a label's text (read on the phone)."""
    from app.modules.knowledge.label import read_label
    from app.modules.knowledge.provider import GenerationFailure

    location_id = validate_id(location_id)
    if not await database["locations"].find_one({"_id": ObjectId(location_id)}):
        raise ApplicationError("LOCATION_NOT_FOUND", "Venue not found.", 404)
    async with content_ai(request) as ai:
        try:
            return await read_label(ai.assist, body.text)
        except GenerationFailure as failure:
            raise ApplicationError(
                str(failure), "Reading the label failed; fill in the fields.", 502
            ) from None


@router.put("/venues/{location_id}/objects/{object_id}/label", status_code=204)
async def save_label(
    location_id: str,
    object_id: str,
    database: Database,
    text: Annotated[str, Form(max_length=4000)] = "",
    image: Annotated[UploadFile | None, File()] = None,
) -> Response:
    """The object's label photo and its text. The photo is never used for
    recognition; the text helps the visitor app match labels and the AI search."""
    from datetime import UTC, datetime

    from app.modules.recognition.images import prepare_image

    location_id, object_id = validate_id(location_id), validate_id(object_id)
    obj = await database["objects"].find_one(
        {"_id": ObjectId(object_id), "location_id": location_id}, {"_id": 1}
    )
    if obj is None:
        raise ApplicationError(
            "OBJECT_NOT_FOUND", "Object not found in this venue.", 404
        )
    label = " ".join(text.split())[:800] or None
    if image is not None:
        data = await image.read(MAX_LABEL_IMAGE_BYTES + 1)
        await image.close()
        if len(data) > MAX_LABEL_IMAGE_BYTES:
            raise ApplicationError(
                "IMAGE_TOO_LARGE", "The label photo is too large.", 413
            )
        clean = await asyncio.to_thread(prepare_image, data, image.content_type)
        photos = database["admin_label_photos"]
        await photos.delete_one({"location_id": location_id, "object_id": object_id})
        await photos.insert_one(
            {
                "location_id": location_id,
                "object_id": object_id,
                "data": clean,
                "content_type": "image/jpeg",
                "text": label,
                "created_at": datetime.now(UTC),
            }
        )
    await database["objects"].update_one(
        {"_id": obj["_id"]}, {"$set": {"label_text": label}}
    )
    return Response(status_code=204)


@router.get("/venues/{location_id}/objects/{object_id}/label")
async def label_photo(location_id: str, object_id: str, database: Database) -> Response:
    row = await database["admin_label_photos"].find_one(
        {"location_id": validate_id(location_id), "object_id": validate_id(object_id)}
    )
    if row is None:
        raise ApplicationError("LABEL_NOT_FOUND", "No label photo.", 404)
    return Response(
        bytes(row["data"]),
        media_type="image/jpeg",
        headers={"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"},
    )


def dataset_storage(request: Request) -> Any:
    """The training-footage bucket (tests set `app.state.dataset_storage`)."""
    import httpx

    from app.modules.admin.dataset import GcsStorage

    override = getattr(request.app.state, "dataset_storage", None)
    if override is not None:
        return override
    bucket = request.app.state.settings.dataset_bucket
    if not bucket:
        raise ApplicationError(
            "DATASET_BUCKET_REQUIRED",
            "Training footage storage is not set up on the server (DATASET_BUCKET).",
            503,
        )
    return GcsStorage(bucket, httpx.AsyncClient(timeout=30))


@router.get("/venues/{location_id}/dataset")
async def venue_dataset(location_id: str, database: Database) -> dict[str, Any]:
    from app.modules.admin.dataset import DatasetService

    return await DatasetService(database).venue(validate_id(location_id))


@router.put("/venues/{location_id}/dataset")
async def set_venue_dataset(
    location_id: str, body: VenueDataset, database: Database
) -> dict[str, Any]:
    from app.modules.admin.dataset import DatasetService

    return await DatasetService(database).set_venue(validate_id(location_id), body)


@router.post("/venues/{location_id}/clips", status_code=201)
async def start_clip(
    location_id: str, body: ClipStart, request: Request, database: Database
) -> dict[str, Any]:
    """Registers a training clip and returns a one-time upload address."""
    from app.modules.admin.dataset import DatasetService

    storage = dataset_storage(request)
    return await DatasetService(database).start(validate_id(location_id), body, storage)


@router.post("/clips/{clip_id}/complete")
async def complete_clip(
    clip_id: str, request: Request, database: Database
) -> dict[str, Any]:
    from app.modules.admin.dataset import DatasetService

    if not clip_id.isalnum() or len(clip_id) > 32:
        raise ApplicationError("CLIP_NOT_FOUND", "Clip not found.", 404)
    storage = dataset_storage(request)
    return await DatasetService(database).complete(clip_id, storage)


@router.get("/venues/{location_id}/clips")
async def venue_clips(location_id: str, database: Database) -> dict[str, Any]:
    from app.modules.admin.dataset import DatasetService

    return {"clips": await DatasetService(database).list(validate_id(location_id))}


@router.get("/venues/{location_id}/clips.csv")
async def venue_clips_csv(location_id: str, database: Database) -> Response:
    from app.modules.admin.dataset import DatasetService

    text = await DatasetService(database).csv(validate_id(location_id))
    return Response(text, media_type="text/csv", headers={"Cache-Control": "no-store"})


@router.post(ContentPath + "/candidates/{candidate_id}")
async def decide_source(
    location_id: str,
    object_id: str,
    candidate_id: str,
    decision: SourceDecision,
    database: Database,
) -> dict[str, Any]:
    if not candidate_id.isalnum() or len(candidate_id) > 32:
        raise ApplicationError("SOURCE_NOT_FOUND", "Source not found.", 404)
    return await ContentService(database).decide(
        validate_id(location_id),
        validate_id(object_id),
        candidate_id,
        decision.decision,
    )


@router.post(ContentPath + "/generate")
async def write_content(
    location_id: str, object_id: str, request: Request, database: Database
) -> dict[str, Any]:
    """Visitor content from the accepted sources; every section cites them."""
    async with content_ai(request) as ai:
        return await ContentService(database).generate(
            validate_id(location_id), validate_id(object_id), ai.generator
        )


class ObjectTopics(BaseModel):
    model_config = ConfigDict(extra="forbid")
    labels: list[NonBlank] = Field(max_length=2)


@router.put(ContentPath + "/topics")
async def set_object_topics(
    location_id: str, object_id: str, topics: ObjectTopics, database: Database
) -> dict[str, Any]:
    """This object's own extra topics (at most two), on top of the venue's."""
    return await ContentService(database).set_object_topics(
        validate_id(location_id), validate_id(object_id), topics.labels
    )


class TopicRename(BaseModel):
    model_config = ConfigDict(extra="forbid")
    label: NonBlank = Field(max_length=60)


@router.patch(ContentPath + "/topics/{key}")
async def rename_object_topic(
    location_id: str, object_id: str, key: str, data: TopicRename, database: Database
) -> dict[str, Any]:
    """Rename one of this object's own topics; its written text stays."""
    return await ContentService(database).rename_object_topic(
        validate_id(location_id), validate_id(object_id), key, data.label
    )


class TranslateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    languages: list[Literal["nl", "de", "fr"]] | None = Field(
        default=None, max_length=3
    )
    # Approve the translations straight away (the English must be approved).
    approve: bool = False


@router.post(ContentPath + "/translate")
async def translate_content(
    location_id: str,
    object_id: str,
    request: Request,
    database: Database,
    body: TranslateRequest | None = None,
) -> dict[str, Any]:
    """AI translations of the English texts (Dutch, German, French)."""
    async with content_ai(request) as ai:
        return await ContentService(database).translate(
            validate_id(location_id),
            validate_id(object_id),
            ai.assist,
            list(body.languages) if body and body.languages else None,
            approve=bool(body and body.approve),
        )


class TranslationEdit(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    summary: NonBlank | None = Field(default=None, max_length=600)
    introduction: NonBlank | None = Field(default=None, max_length=2400)
    topics: dict[str, NonBlank] | None = Field(default=None, max_length=8)
    facts: list[NonBlank] | None = Field(default=None, max_length=5)


@router.patch(ContentPath + "/translations/{language}")
async def edit_translation(
    location_id: str,
    object_id: str,
    language: Literal["nl", "de", "fr"],
    edit: TranslationEdit,
    database: Database,
) -> dict[str, Any]:
    changes = {field: getattr(edit, field) for field in edit.model_fields_set}
    if any(value is None for value in changes.values()):
        raise ApplicationError("REVIEW_REQUIRED", "Sections cannot be empty.", 422)
    return await ContentService(database).edit_translation(
        validate_id(location_id), validate_id(object_id), language, changes
    )


@router.post(ContentPath + "/translations/{language}/approve")
async def approve_translation(
    location_id: str,
    object_id: str,
    language: Literal["nl", "de", "fr"],
    database: Database,
) -> dict[str, Any]:
    return await ContentService(database).approve_translation(
        validate_id(location_id), validate_id(object_id), language
    )


@router.patch(ContentPath)
async def edit_content(
    location_id: str, object_id: str, edit: ContentEdit, database: Database
) -> dict[str, Any]:
    changes = {field: getattr(edit, field) for field in edit.model_fields_set}
    if any(value is None for value in changes.values()):
        raise ApplicationError("REVIEW_REQUIRED", "Sections cannot be empty.", 422)
    return await ContentService(database).edit(
        validate_id(location_id), validate_id(object_id), changes
    )


@router.post(ContentPath + "/approve")
async def approve_content(
    location_id: str, object_id: str, database: Database
) -> dict[str, Any]:
    return await ContentService(database).approve(
        validate_id(location_id), validate_id(object_id)
    )
