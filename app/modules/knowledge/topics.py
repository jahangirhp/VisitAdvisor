"""Per-venue content topics: what a visitor can choose to hear about an object.

A venue defines its topics (e.g. History, Fun facts, Story). The content writer
fills one text per topic for each object, and the audio guide offers the
topics an object has as a spoken menu after a short intro.
"""

import re
from typing import Any

from bson import ObjectId
from pydantic import BaseModel, ConfigDict, Field, ValidationError

from app.core.domain import NonBlank
from app.modules.knowledge.models import PreparedContent

MAX_TOPICS = 6
TOPIC_MAX_WORDS = 250


class ContentTopic(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    key: str = Field(pattern=r"^[a-z0-9_]{1,40}$")
    label: NonBlank = Field(max_length=60)
    guidance: str = Field(default="", max_length=500)


DEFAULT_TOPICS = [
    ContentTopic(
        key="history",
        label="History",
        guidance="When, where and by whom it was made, and what happened to it "
        "since. At most 200 words.",
    ),
    ContentTopic(
        key="fun_facts",
        label="Fun facts",
        guidance="Two to four surprising, verifiable details, told in a lively "
        "way. At most 120 words.",
    ),
    ContentTopic(
        key="story",
        label="Story",
        guidance="The story around the object, such as how it was made or used, "
        "told as a short narrative. At most 180 words.",
    ),
]


def topic_key(label: str) -> str:
    key = re.sub(r"[^a-z0-9]+", "_", label.lower()).strip("_")[:40]
    return key or "topic"


async def venue_topics(database: Any, location_id: str) -> list[ContentTopic]:
    location = await database["locations"].find_one(
        {"_id": ObjectId(location_id)}, {"content_topics": 1}
    )
    stored = (location or {}).get("content_topics")
    if not stored:
        return list(DEFAULT_TOPICS)
    try:
        return [ContentTopic.model_validate(topic) for topic in stored]
    except ValidationError:
        return list(DEFAULT_TOPICS)


MAX_OBJECT_TOPICS = 2


def object_topics(obj: dict[str, Any]) -> list[ContentTopic]:
    """Extra topics for one object only (AI-suggested or added by staff)."""
    try:
        return [
            ContentTopic.model_validate(topic)
            for topic in (obj.get("object_topics") or [])[:MAX_OBJECT_TOPICS]
        ]
    except ValidationError:
        return []


def all_topics(
    venue: list[ContentTopic], obj: dict[str, Any] | None
) -> list[ContentTopic]:
    """The venue's topics, then the object's own, without duplicate keys."""
    keys = {topic.key for topic in venue}
    extra = [t for t in object_topics(obj or {}) if t.key not in keys]
    return [*venue, *extra][:8]


def topics_prompt(topics: list[ContentTopic]) -> str:
    lines = [
        "Topics: write one entry in `topics` for each topic below that the "
        "evidence supports, using its exact key; leave out unsupported topics. "
        f"Each topic text at most {TOPIC_MAX_WORDS} words, does not repeat the "
        "intro or another topic, and is written to be listened to."
    ]
    for topic in topics:
        guidance = f": {topic.guidance}" if topic.guidance else ""
        lines.append(f"- key `{topic.key}`, {topic.label}{guidance}")
    return "\n".join(lines)


def guide_content(
    prepared: dict[str, Any] | None, topics: list[ContentTopic]
) -> dict[str, Any] | None:
    """What the audio guide may say about an object: the intro and the venue's
    topics that have text, in venue order. Approved content only."""
    if not prepared:
        return None
    try:
        model = PreparedContent.model_validate(prepared)
    except ValidationError:
        return None
    if model.review_status != "approved":
        return None
    content = model.content
    texts = {topic.key: topic.text for topic in content.topics}
    if not content.topics:
        # Content written before topics existed.
        legacy_fun = [fact.text for fact in content.facts]
        if content.interesting_fact:
            legacy_fun.append(content.interesting_fact.text)
        texts = {
            key: value
            for key, value in {
                "history": content.history.text if content.history else None,
                "story": content.story.text if content.story else None,
                "fun_facts": " ".join(legacy_fun) or None,
            }.items()
            if value
        }
    intro = content.summary or content.introduction
    chosen = [
        {"key": topic.key, "label": topic.label, "text": texts[topic.key]}
        for topic in topics
        if texts.get(topic.key)
    ]
    if intro is None and not chosen:
        return None
    return {"intro": intro.text if intro else None, "topics": chosen}
