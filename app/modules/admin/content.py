"""Admin content workflow for one object.

Find content (web research) → staff accept/reject sources → write visitor
content from accepted sources (citations checked) → staff edit and approve.

Web sources are stored as *content sources* (`content_source_ids`), never in
`source_ids`: those feed the recognition evidence fingerprint, and changing
them would make the object's prepared photos outdated for the camera.
"""

from datetime import UTC, datetime
from typing import Any, Literal
from uuid import uuid4

from bson import ObjectId
from pymongo.asynchronous.database import AsyncDatabase

from app.core.exceptions import ApplicationError
from app.modules.knowledge.models import PreparedContent
from app.modules.knowledge.provider import ContentGenerator, GenerationFailure
from app.modules.knowledge.research import RESEARCH_VERSION, WebResearcher
from app.modules.knowledge.topics import venue_topics

SECTIONS = ("summary", "introduction", "story", "history", "interesting_fact")


class ContentService:
    def __init__(self, database: AsyncDatabase[dict[str, Any]]) -> None:
        self.db = database
        self.objects = database["objects"]
        self.sources = database["sources"]

    async def _object(self, location_id: str, object_id: str) -> dict[str, Any]:
        obj = await self.objects.find_one(
            {"_id": ObjectId(object_id), "location_id": location_id}
        )
        if obj is None:
            raise ApplicationError(
                "OBJECT_NOT_FOUND", "Object not found in this venue.", 404
            )
        return obj

    async def state(self, location_id: str, object_id: str) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        research = obj.get("content_research") or {}
        prepared = obj.get("prepared_content")
        content = None
        if prepared:
            model = PreparedContent.model_validate(prepared)
            content = {
                "sections": model.content.model_dump(mode="json"),
                "review_status": model.review_status,
                "edited": model.edited,
                "generated_at": model.generated_at.isoformat(),
                "source_ids": model.source_ids,
            }
        topics = await venue_topics(self.db, location_id)
        return {
            "topics": [topic.model_dump() for topic in topics],
            "research": {
                "status": research.get("status", "none"),
                "researched_at": research.get("researched_at"),
                "error": research.get("error"),
                "candidates": research.get("candidates", []),
            },
            "accepted_source_ids": obj.get("content_source_ids", []),
            "content": content,
        }

    async def research(
        self, location_id: str, object_id: str, researcher: WebResearcher
    ) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        venue = await self.db["locations"].find_one(
            {"_id": ObjectId(location_id)}, {"name": 1, "city": 1, "country": 1}
        )
        previous = (obj.get("content_research") or {}).get("candidates", [])
        # Accepted sources survive a new search; pending/rejected are replaced.
        kept = [c for c in previous if c.get("decision") == "accepted"]
        known = {c["url"] for c in kept}
        try:
            found = await researcher.research(obj, venue)
            status, error = "done", None
        except GenerationFailure as failure:
            found, status, error = [], "failed", str(failure)
        candidates = kept + [
            {**c.as_record(), "id": uuid4().hex[:12], "decision": "pending"}
            for c in found
            if c.url not in known
        ]
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {
                "$set": {
                    "content_research": {
                        "status": status,
                        "error": error,
                        "version": RESEARCH_VERSION,
                        "model": researcher.model,
                        "researched_at": datetime.now(UTC).isoformat(),
                        "candidates": candidates,
                    }
                }
            },
        )
        return await self.state(location_id, object_id)

    async def decide(
        self,
        location_id: str,
        object_id: str,
        candidate_id: str,
        decision: Literal["accepted", "rejected"],
    ) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        research = obj.get("content_research") or {}
        candidates = research.get("candidates", [])
        candidate = next((c for c in candidates if c.get("id") == candidate_id), None)
        if candidate is None:
            raise ApplicationError("SOURCE_NOT_FOUND", "Source not found.", 404)
        content_ids = list(obj.get("content_source_ids", []))
        if decision == "accepted" and not candidate.get("source_id"):
            host = candidate.get("publisher", "")
            source_type = (
                "wikipedia"
                if host.endswith("wikipedia.org")
                else "official_website"
                if "museum" in host
                else "other"
            )
            now = datetime.now(UTC)
            result = await self.sources.insert_one(
                {
                    "location_id": location_id,
                    "title": candidate["title"][:300] or host,
                    "url": candidate["url"],
                    "publisher": host or None,
                    "type": source_type,
                    "import_provider": RESEARCH_VERSION,
                    # Exact text from the downloaded page; citations must quote it.
                    "raw_record": {
                        "title": candidate["title"],
                        "url": candidate["url"],
                        "passages": candidate["passages"],
                    },
                    "last_fetched_at": now,
                    "created_at": now,
                    "updated_at": now,
                }
            )
            candidate["source_id"] = str(result.inserted_id)
        source_id = candidate.get("source_id")
        if decision == "accepted" and source_id and source_id not in content_ids:
            content_ids.append(source_id)
        if decision == "rejected" and source_id in content_ids:
            content_ids.remove(source_id)
        candidate["decision"] = decision
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {
                "$set": {
                    "content_research": {**research, "candidates": candidates},
                    "content_source_ids": content_ids,
                }
            },
        )
        return await self.state(location_id, object_id)

    async def generate(
        self, location_id: str, object_id: str, generator: ContentGenerator
    ) -> dict[str, Any]:
        from app.modules.knowledge.service import KnowledgeService

        obj = await self._object(location_id, object_id)
        content_ids = list(obj.get("content_source_ids", []))
        if not content_ids:
            raise ApplicationError(
                "NO_ACCEPTED_SOURCES", "Accept at least one source first.", 409
            )
        own: list[str] = []
        for sid in obj.get("source_ids", []):
            if not ObjectId.is_valid(sid):
                continue
            source = await self.sources.find_one(
                {"_id": ObjectId(sid)}, {"raw_record": 1}
            )
            if source and isinstance(source.get("raw_record"), dict):
                own.append(sid)  # imported museum records count as evidence too
        try:
            await KnowledgeService(self.db).prepare(
                object_id,
                generator,
                force=True,
                source_ids=own + content_ids,
                topics=await venue_topics(self.db, location_id),
            )
        except GenerationFailure as failure:
            messages = {
                "INSUFFICIENT_EVIDENCE": (
                    "The accepted sources do not say enough about this object."
                ),
                "INVALID_EVIDENCE_CITATION": (
                    "The AI cited text that is not in the sources; try again."
                ),
                "PROVIDER_ACCESS_DENIED": "The OpenAI key was refused.",
                "PROVIDER_QUOTA_EXHAUSTED": (
                    "The OpenAI account has no remaining quota."
                ),
                "EVIDENCE_TOO_LARGE": "Too much source text; reject some sources.",
            }
            code = str(failure)
            raise ApplicationError(
                code, messages.get(code, "Writing the content failed; try again."), 502
            ) from None
        return await self.state(location_id, object_id)

    async def edit(
        self, location_id: str, object_id: str, changes: dict[str, Any]
    ) -> dict[str, Any]:
        """Edits the wording; citations stay attached. Edited text is unreviewed."""
        obj = await self._object(location_id, object_id)
        prepared = obj.get("prepared_content")
        if not prepared:
            raise ApplicationError(
                "CONTENT_NOT_PREPARED", "Write the content first.", 409
            )
        content = dict(prepared["content"])
        for section in SECTIONS:
            if section in changes:
                if not content.get(section):
                    raise ApplicationError(
                        "SECTION_MISSING", f"There is no {section} to edit.", 422
                    )
                content[section] = {**content[section], "text": changes[section]}
        if changes.get("topics"):
            texts = dict(changes["topics"])
            topics = []
            for topic in content.get("topics", []):
                if topic["key"] in texts:
                    topic = {**topic, "text": texts.pop(topic["key"])}
                topics.append(topic)
            if texts:
                raise ApplicationError(
                    "SECTION_MISSING",
                    "Only topics the content writer filled can be edited; "
                    "rewrite to add others.",
                    422,
                )
            content["topics"] = topics
        if "facts" in changes:
            facts = list(content.get("facts", []))
            if len(changes["facts"]) != len(facts):
                raise ApplicationError(
                    "FACTS_MISMATCH", "Edit the existing facts only.", 422
                )
            content["facts"] = [
                {**fact, "text": text}
                for fact, text in zip(facts, changes["facts"], strict=True)
            ]
        updated = {
            **prepared,
            "content": content,
            "edited": True,
            "review_status": "unreviewed",
            "reviewed_at": None,
        }
        PreparedContent.model_validate(updated)
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {"$set": {"prepared_content": updated}},
        )
        return await self.state(location_id, object_id)

    async def approve(self, location_id: str, object_id: str) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        prepared = obj.get("prepared_content")
        if not prepared:
            raise ApplicationError(
                "CONTENT_NOT_PREPARED", "Write the content first.", 409
            )
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {
                "$set": {
                    "prepared_content": {
                        **prepared,
                        "review_status": "approved",
                        "reviewed_at": datetime.now(UTC),
                    }
                }
            },
        )
        return await self.state(location_id, object_id)
