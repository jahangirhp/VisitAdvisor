from datetime import datetime
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field

from app.core.domain import NonBlank


class Citation(BaseModel):
    model_config = ConfigDict(extra="forbid")
    source_id: NonBlank
    quote: NonBlank


class SupportedText(BaseModel):
    model_config = ConfigDict(extra="forbid")
    text: NonBlank
    citations: list[Citation] = Field(min_length=1, max_length=10)


class TopicText(SupportedText):
    """Text for one of the venue's content topics (history, fun facts, …).

    The AI's text always cites its sources. Staff may write a topic the
    sources did not cover; that text has no citations and `by_staff` set."""

    key: str = Field(pattern=r"^[a-z0-9_]{1,40}$")
    citations: list[Citation] = Field(default_factory=list, max_length=10)
    by_staff: bool = False


class VisitorContent(BaseModel):
    model_config = ConfigDict(extra="forbid")
    # The audio guide's short spoken intro (~5 s), said after "This is … by …";
    # older content has none and the guide uses the introduction.
    summary: SupportedText | None = None
    # One text per venue topic; older content uses story/history/facts instead.
    topics: list[TopicText] = Field(default_factory=list, max_length=8)
    introduction: SupportedText | None
    facts: list[SupportedText] = Field(max_length=5)
    story: SupportedText | None
    history: SupportedText | None
    interesting_fact: SupportedText | None


class PreparedContent(BaseModel):
    model_config = ConfigDict(extra="forbid")
    content: VisitorContent
    source_ids: list[str]
    evidence_hash: str
    provider: str
    model: str
    requested_model: str
    prompt_version: str
    generated_at: datetime
    input_tokens: int
    output_tokens: int
    # "approved": a staff member reviewed (and possibly edited) the text.
    review_status: Literal["unreviewed", "approved"] = "unreviewed"
    edited: bool = False
    reviewed_at: datetime | None = None
