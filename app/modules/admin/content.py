"""Admin content workflow for one object.

Find content (web research) → staff accept/reject sources → write visitor
content from accepted sources (citations checked) → staff edit and approve.

Web sources are stored as *content sources* (`content_source_ids`), never in
`source_ids`: those feed the recognition evidence fingerprint, and changing
them would make the object's prepared photos outdated for the camera.
"""

import logging
from datetime import UTC, datetime
from typing import TYPE_CHECKING, Any, Literal
from uuid import uuid4

from bson import ObjectId
from pymongo.asynchronous.database import AsyncDatabase

from app.core.exceptions import ApplicationError
from app.modules.knowledge.models import PreparedContent
from app.modules.knowledge.provider import ContentGenerator, GenerationFailure
from app.modules.knowledge.research import RESEARCH_VERSION, WebResearcher
from app.modules.knowledge.topics import (
    MAX_OBJECT_TOPICS,
    ContentTopic,
    all_topics,
    object_topics,
    topic_key,
    venue_topics,
)
from app.modules.knowledge.translate import (
    LANGUAGES,
    english_source,
    new_record,
    source_hash,
    status,
)
from app.modules.knowledge.translate import translate as translate_text

if TYPE_CHECKING:
    from app.modules.knowledge.assist import JsonAI

SECTIONS = ("summary", "introduction", "story", "history", "interesting_fact")
AUTO_SOURCES = 4  # sources the one-tap AI button accepts at first
AUTO_STALE_SECONDS = 600  # a "running" job older than this has died


def is_staff(candidate: dict[str, Any]) -> bool:
    """A page staff added by its address (not found by the web search)."""
    return bool(candidate.get("staff")) or candidate.get("reason") == "Added by staff"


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
        venue = await venue_topics(self.db, location_id)
        own = {t.key for t in object_topics(obj)}
        topics = all_topics(venue, obj)
        seen = obj.get("content_identification") or {}
        auto = obj.get("content_auto") or {}
        auto_status = auto.get("status", "none")
        started = auto.get("started_at")
        if auto_status == "running" and isinstance(started, str):
            age = datetime.now(UTC) - datetime.fromisoformat(started)
            if age.total_seconds() > AUTO_STALE_SECONDS:
                auto_status = "failed"
        return {
            "topics": [
                {**topic.model_dump(), "object_only": topic.key in own}
                for topic in topics
            ],
            "identification": {
                "status": seen.get("status", "none"),
                "error": seen.get("error"),
                "result": seen.get("result"),
                "photo_id": seen.get("photo_id"),
            },
            "auto": {
                "status": auto_status,
                "error": auto.get("error"),
                "started_at": started,
            },
            "research": {
                "status": research.get("status", "none"),
                "researched_at": research.get("researched_at"),
                "error": research.get("error"),
                "candidates": research.get("candidates", []),
            },
            "accepted_source_ids": obj.get("content_source_ids", []),
            "content": content,
            "languages": [
                {"code": code, "name": name} for code, name in LANGUAGES.items()
            ],
            "translations": self._translation_state(obj, topics),
        }

    def _translation_state(
        self, obj: dict[str, Any], topics: list[ContentTopic]
    ) -> dict[str, Any]:
        source = english_source(obj.get("prepared_content"), topics)
        digest = source_hash(source) if source else None
        states: dict[str, Any] = {}
        for code in LANGUAGES:
            record = (obj.get("translations") or {}).get(code)
            states[code] = {
                "status": status(record, digest),
                "edited": bool((record or {}).get("edited")),
                "content": (record or {}).get("content"),
            }
        return states

    async def translate(
        self,
        location_id: str,
        object_id: str,
        ai: "JsonAI",
        languages: list[str] | None = None,
        approve: bool = False,
    ) -> dict[str, Any]:
        """AI translations of the English texts, one language at a time. Each
        needs its own review and approval before visitors hear it, unless staff
        chose to approve them together with the (approved) English text."""
        obj = await self._object(location_id, object_id)
        topics = all_topics(await venue_topics(self.db, location_id), obj)
        source = english_source(obj.get("prepared_content"), topics)
        if source is None:
            raise ApplicationError(
                "CONTENT_NOT_PREPARED", "Write the English content first.", 409
            )
        digest = source_hash(source)
        if approve and (obj.get("prepared_content") or {}).get("review_status") != (
            "approved"
        ):
            raise ApplicationError(
                "CONTENT_NOT_APPROVED", "Approve the English text first.", 409
            )
        failures: list[str] = []
        done = 0
        for code in languages or list(LANGUAGES):
            if code not in LANGUAGES:
                raise ApplicationError("UNKNOWN_LANGUAGE", "Unknown language.", 422)
            try:
                content = await translate_text(ai, source, code)
            except GenerationFailure as failure:
                failures.append(f"{LANGUAGES[code]}: {failure}")
                if str(failure) in ("PROVIDER_ACCESS_DENIED",):
                    break
                continue
            record = new_record(content, digest, ai.model)
            if approve:
                record["review_status"] = "approved"
                record["approved_with_english"] = True
            await self._set_translation(obj["_id"], code, record)
            done += 1
        if not done:
            raise ApplicationError(
                "TRANSLATION_FAILED",
                "Translating failed: " + "; ".join(failures) + ". Try again.",
                502,
            )
        state = await self.state(location_id, object_id)
        if failures:
            state["warning"] = "Not translated: " + "; ".join(failures)
        return state

    async def edit_translation(
        self, location_id: str, object_id: str, code: str, changes: dict[str, Any]
    ) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        record = (obj.get("translations") or {}).get(code)
        if code not in LANGUAGES or not record:
            raise ApplicationError("TRANSLATION_MISSING", "Translate first.", 409)
        content = dict(record["content"])
        for field in ("summary", "introduction"):
            if field in changes:
                if not content.get(field):
                    raise ApplicationError(
                        "SECTION_MISSING", f"There is no {field} to edit.", 422
                    )
                content[field] = changes[field]
        if changes.get("topics"):
            texts = dict(changes["topics"])
            topics = []
            for topic in content.get("topics", []):
                if topic["key"] in texts:
                    topic = {**topic, "text": texts.pop(topic["key"])}
                topics.append(topic)
            if texts:
                raise ApplicationError(
                    "SECTION_MISSING", "Translate again to add that topic.", 422
                )
            content["topics"] = topics
        if "facts" in changes:
            if len(changes["facts"]) != len(content.get("facts", [])):
                raise ApplicationError(
                    "FACTS_MISMATCH", "Edit the existing facts only.", 422
                )
            content["facts"] = list(changes["facts"])
        await self._set_translation(
            obj["_id"],
            code,
            {
                **record,
                "content": content,
                "edited": True,
                "review_status": "unreviewed",
            },
        )
        return await self.state(location_id, object_id)

    async def approve_translation(
        self, location_id: str, object_id: str, code: str
    ) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        topics = all_topics(await venue_topics(self.db, location_id), obj)
        record = (obj.get("translations") or {}).get(code)
        source = english_source(obj.get("prepared_content"), topics)
        if code not in LANGUAGES or not record:
            raise ApplicationError("TRANSLATION_MISSING", "Translate first.", 409)
        if status(record, source_hash(source) if source else None) == "outdated":
            raise ApplicationError(
                "TRANSLATION_OUTDATED",
                "The English text changed since this translation; translate again.",
                409,
            )
        await self._set_translation(
            obj["_id"], code, {**record, "review_status": "approved"}
        )
        return await self.state(location_id, object_id)

    async def _set_translation(
        self, object_key: Any, code: str, record: dict[str, Any]
    ) -> None:
        current = await self.objects.find_one({"_id": object_key}, {"translations": 1})
        translations = dict((current or {}).get("translations") or {})
        translations[code] = record
        await self.objects.update_one(
            {"_id": object_key}, {"$set": {"translations": translations}}
        )

    async def identify(self, location_id: str, object_id: str, ai: "JsonAI") -> None:
        """Reads the object's first photo (label text, title, maker) to give the
        web search better terms. Never fails the search: errors are recorded."""
        from app.modules.knowledge.assist import identify
        from app.modules.knowledge.research import describe

        obj = await self._object(location_id, object_id)
        photos = await (
            self.db["admin_reference_photos"]
            .find({"location_id": location_id, "object_id": object_id})
            .sort("slot", 1)
            .to_list()
        )
        photo = next((p for p in photos if not p.get("disabled")), None)
        if photo is None:
            return
        photo_id = str(photo["_id"])
        previous = obj.get("content_identification") or {}
        if previous.get("photo_id") == photo_id and previous.get("status") == "done":
            return
        record: dict[str, Any] = {
            "photo_id": photo_id,
            "model": ai.model,
            "identified_at": datetime.now(UTC).isoformat(),
        }
        try:
            found = await identify(
                ai, bytes(photo["data"]), photo.get("content_type"), describe(obj, None)
            )
            record |= {"status": "done", "error": None, "result": found.model_dump()}
        except GenerationFailure as failure:
            record |= {"status": "failed", "error": str(failure), "result": None}
        except ApplicationError as error:  # unreadable image
            record |= {"status": "failed", "error": error.code, "result": None}
        except Exception:  # optional step: never stop the web search
            logging.getLogger("visitadvisor.ai").exception("photo reading failed")
            record |= {
                "status": "failed",
                "error": "PHOTO_READING_FAILED",
                "result": None,
            }
        await self.objects.update_one(
            {"_id": obj["_id"]}, {"$set": {"content_identification": record}}
        )

    async def suggest_topics(
        self, location_id: str, object_id: str, ai: "JsonAI"
    ) -> None:
        """Once per object: up to two extra topics that suit this object and that
        its accepted sources support. Staff can remove or add them later."""
        from app.modules.knowledge.assist import suggest_topics
        from app.modules.knowledge.research import describe

        obj = await self._object(location_id, object_id)
        if "object_topics" in obj:
            return  # already decided (by the AI or by staff)
        passages: list[str] = []
        for sid in obj.get("content_source_ids", []):
            if ObjectId.is_valid(sid):
                source = await self.sources.find_one(
                    {"_id": ObjectId(sid)}, {"raw_record": 1}
                )
                record = (source or {}).get("raw_record") or {}
                passages.extend(str(p) for p in record.get("passages", []))
        if not passages:
            return
        try:
            topics = await suggest_topics(
                ai,
                describe(obj, None),
                passages,
                await venue_topics(self.db, location_id),
            )
        except GenerationFailure:
            return  # optional: the venue topics are enough
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {"$set": {"object_topics": [t.model_dump() for t in topics]}},
        )

    async def set_object_topics(
        self, location_id: str, object_id: str, labels: list[str]
    ) -> dict[str, Any]:
        obj = await self._object(location_id, object_id)
        venue = await venue_topics(self.db, location_id)
        current = {t.label.lower(): t for t in object_topics(obj)}
        taken = {t.key for t in venue}
        topics: list[ContentTopic] = []
        for label in labels[:MAX_OBJECT_TOPICS]:
            label = " ".join(label.split())[:60]
            key = topic_key(label)
            if not label or key in taken:
                raise ApplicationError(
                    "DUPLICATE_TOPIC", f"“{label}” is already a topic.", 422
                )
            taken.add(key)
            keep = current.get(label.lower())
            topics.append(
                keep
                or ContentTopic(
                    key=key,
                    label=label,
                    guidance=f"What the sources say about {label.lower()}. "
                    "At most 150 words.",
                )
            )
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {"$set": {"object_topics": [t.model_dump() for t in topics]}},
        )
        return await self.state(location_id, object_id)

    async def rename_object_topic(
        self, location_id: str, object_id: str, key: str, label: str
    ) -> dict[str, Any]:
        """New name for one of this object's own topics. The key stays, so the
        text already written for the topic stays with it."""
        obj = await self._object(location_id, object_id)
        label = " ".join(label.split())[:60]
        topics = object_topics(obj)
        target = next((t for t in topics if t.key == key), None)
        if target is None:
            raise ApplicationError("TOPIC_NOT_FOUND", "Topic not found.", 404)
        others = {t.label.lower() for t in await venue_topics(self.db, location_id)}
        others |= {t.label.lower() for t in topics if t.key != key}
        if not label or label.lower() in others:
            raise ApplicationError(
                "DUPLICATE_TOPIC", f"“{label}” is already a topic.", 422
            )
        renamed = [
            t.model_copy(update={"label": label}) if t.key == key else t for t in topics
        ]
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {"$set": {"object_topics": [t.model_dump() for t in renamed]}},
        )
        return await self.state(location_id, object_id)

    async def research(
        self,
        location_id: str,
        object_id: str,
        researcher: WebResearcher,
        assist: "JsonAI | None" = None,
    ) -> dict[str, Any]:
        if assist is not None:
            await self.identify(location_id, object_id, assist)
        obj = await self._object(location_id, object_id)
        venue = await self.db["locations"].find_one(
            {"_id": ObjectId(location_id)}, {"name": 1, "city": 1, "country": 1}
        )
        previous = (obj.get("content_research") or {}).get("candidates", [])
        # A new search replaces everything the previous one found (accepted
        # or not); pages staff added themselves stay.
        kept = [c for c in previous if is_staff(c)]
        await self._drop_sources(obj, [c for c in previous if not is_staff(c)])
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

    async def _drop_sources(
        self, obj: dict[str, Any], dropped: list[dict[str, Any]]
    ) -> None:
        """Stops using the sources of dropped search results for writing."""
        gone = {c.get("source_id") for c in dropped if c.get("source_id")}
        if not gone:
            return
        content_ids = [
            sid for sid in obj.get("content_source_ids", []) if sid not in gone
        ]
        await self.objects.update_one(
            {"_id": obj["_id"]}, {"$set": {"content_source_ids": content_ids}}
        )
        obj["content_source_ids"] = content_ids

    async def _staff_only(self, location_id: str, object_id: str) -> bool:
        """When staff added pages: drop the search results and use those pages
        only (accepted). False when there are none."""
        obj = await self._object(location_id, object_id)
        research = obj.get("content_research") or {}
        candidates = research.get("candidates", [])
        staff = [c for c in candidates if is_staff(c)]
        if not staff:
            return False
        await self._drop_sources(obj, [c for c in candidates if not is_staff(c)])
        await self.objects.update_one(
            {"_id": obj["_id"]},
            {"$set": {"content_research": {**research, "candidates": staff}}},
        )
        for candidate in staff:
            if candidate.get("decision") != "accepted":
                await self.decide(location_id, object_id, candidate["id"], "accepted")
        return True

    async def add_source(
        self,
        location_id: str,
        object_id: str,
        url: str,
        researcher: WebResearcher,
    ) -> dict[str, Any]:
        """A web page staff found themselves: downloaded by the server like a
        search result and accepted. While staff pages exist, Write with AI
        writes from them only (no web search)."""
        obj = await self._object(location_id, object_id)
        research = obj.get("content_research") or {}
        candidates = list(research.get("candidates", []))
        known = next((c for c in candidates if c.get("url") == url), None)
        if known is None:
            found = await researcher.fetch(url, obj, "Added by staff", any_text=True)
            if found is None:
                raise ApplicationError(
                    "SOURCE_UNREADABLE",
                    "That page could not be used: check the address, and that it "
                    "is a public web page (not a PDF or a page behind a login).",
                    422,
                )
            known = next((c for c in candidates if c.get("url") == found.url), None)
            if known is None:
                known = {
                    **found.as_record(),
                    "id": uuid4().hex[:12],
                    "decision": "pending",
                    "staff": True,
                }
                candidates.append(known)
                await self.objects.update_one(
                    {"_id": obj["_id"]},
                    {
                        "$set": {
                            "content_research": {
                                "status": "done",
                                **{k: v for k, v in research.items() if k != "status"},
                                "candidates": candidates,
                            }
                        }
                    },
                )
        return await self.decide(location_id, object_id, known["id"], "accepted")

    async def decide(
        self,
        location_id: str,
        object_id: str,
        candidate_id: str,
        decision: Literal["accepted", "rejected"],
        auto: bool = False,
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
        candidate["auto"] = auto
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
        staff_topics = [
            t
            for t in ((obj.get("prepared_content") or {}).get("content") or {}).get(
                "topics", []
            )
            if t.get("by_staff")
        ]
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
                topics=all_topics(await venue_topics(self.db, location_id), obj),
            )
        except GenerationFailure as failure:
            messages = {
                "INSUFFICIENT_EVIDENCE": (
                    "The accepted sources do not say enough about this object."
                ),
                "INVALID_EVIDENCE_CITATION": (
                    "The AI cited text that is not in the sources; try again."
                ),
                "PROVIDER_ACCESS_DENIED": "The AI key was refused.",
                "PROVIDER_QUOTA_EXHAUSTED": (
                    "The AI account has no quota left (free tier: wait a minute "
                    "or until tomorrow)."
                ),
                "EVIDENCE_TOO_LARGE": "Too much source text; reject some sources.",
            }
            code = str(failure)
            raise ApplicationError(
                code, messages.get(code, "Writing the content failed; try again."), 502
            ) from None
        if staff_topics:
            await self._keep_staff_topics(location_id, object_id, staff_topics)
        return await self.state(location_id, object_id)

    async def _keep_staff_topics(
        self, location_id: str, object_id: str, staff: list[dict[str, Any]]
    ) -> None:
        """A rewrite keeps topics staff wrote that the AI still left empty."""
        obj = await self._object(location_id, object_id)
        prepared = obj.get("prepared_content")
        if not prepared:
            return
        topics = list(prepared["content"].get("topics", []))
        have = {t["key"] for t in topics}
        order = [
            t.key for t in all_topics(await venue_topics(self.db, location_id), obj)
        ]
        topics += [t for t in staff if t["key"] not in have and t["key"] in order]
        rank = {key: i for i, key in enumerate(order)}
        topics.sort(key=lambda t: rank.get(t["key"], len(rank)))
        updated = {**prepared, "content": {**prepared["content"], "topics": topics}}
        PreparedContent.model_validate(updated)
        await self.objects.update_one(
            {"_id": obj["_id"]}, {"$set": {"prepared_content": updated}}
        )

    async def auto(
        self,
        location_id: str,
        object_id: str,
        researcher: WebResearcher,
        generator: ContentGenerator,
        assist: "JsonAI | None" = None,
    ) -> dict[str, Any]:
        """One tap: search the web by the object's name, accept the pages that
        hold passages about it, and write the visitor text from them.

        The result is unreviewed: staff still read and approve it, so nothing
        reaches visitors unchecked. Staff can reject a source and rewrite.
        """
        obj = await self._object(location_id, object_id)

        async def mark(status: str, error: str | None = None) -> None:
            record: dict[str, Any] = {"status": status, "error": error}
            if status == "running":
                record["started_at"] = datetime.now(UTC).isoformat()
            else:
                record["started_at"] = (obj.get("content_auto") or {}).get("started_at")
                record["finished_at"] = datetime.now(UTC).isoformat()
            await self.objects.update_one(
                {"_id": obj["_id"]}, {"$set": {"content_auto": record}}
            )

        await mark("running")
        try:
            if await self._staff_only(location_id, object_id):
                # Staff gave the pages to use: no web search.
                if assist is not None:
                    await self.suggest_topics(location_id, object_id, assist)
                await self.generate(location_id, object_id, generator)
                await mark("done")
                return await self.state(location_id, object_id)
            state = await self.research(location_id, object_id, researcher, assist)
            if state["research"]["status"] == "failed":
                raise ApplicationError(
                    "RESEARCH_FAILED",
                    "The web search failed: "
                    + str(state["research"]["error"] or "unknown error"),
                    502,
                )
            pending = [
                c
                for c in state["research"]["candidates"]
                if c.get("decision") == "pending" and c.get("passages")
            ]
            if not state["accepted_source_ids"] and not pending:
                raise ApplicationError(
                    "NO_SOURCES_FOUND",
                    "No web pages about this object were found. Add the maker, "
                    "year or a short description and try again.",
                    422,
                )
            for candidate in pending[:AUTO_SOURCES]:
                await self.decide(
                    location_id, object_id, candidate["id"], "accepted", auto=True
                )
            if assist is not None:
                await self.suggest_topics(location_id, object_id, assist)
            try:
                state = await self.generate(location_id, object_id, generator)
            except ApplicationError as error:
                rest = pending[AUTO_SOURCES:]
                if error.code != "INSUFFICIENT_EVIDENCE" or not rest:
                    raise
                for candidate in rest:  # not enough yet: use every page found
                    await self.decide(
                        location_id, object_id, candidate["id"], "accepted", auto=True
                    )
                state = await self.generate(location_id, object_id, generator)
        except ApplicationError as error:
            await mark("failed", error.message)
            raise
        except Exception:
            await mark("failed", "Something went wrong; try again.")
            raise
        await mark("done")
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
            # A topic the sources did not cover: staff write it themselves.
            order = [
                t.key for t in all_topics(await venue_topics(self.db, location_id), obj)
            ]
            unknown = [key for key in texts if key not in order]
            if unknown:
                raise ApplicationError(
                    "SECTION_MISSING", "That topic is not in this object's menu.", 422
                )
            for key, text in texts.items():
                topics.append(
                    {"key": key, "text": text, "citations": [], "by_staff": True}
                )
            rank = {key: i for i, key in enumerate(order)}
            topics.sort(key=lambda t: rank.get(t["key"], len(rank)))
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
