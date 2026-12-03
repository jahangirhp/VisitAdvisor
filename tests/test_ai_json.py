"""Structured AI answers: schema, Gemini settings and provider fallback."""

import asyncio
import json

import httpx
import pytest

from app.modules.knowledge.assist import (
    FallbackJson,
    GeminiJson,
    Identification,
    OpenAIJson,
)
from app.modules.knowledge.free import inline_schema
from app.modules.knowledge.label import LabelFields, read_label
from app.modules.knowledge.provider import GenerationFailure

LABEL = {
    "name": "Sunny day",
    "creator": "Joan",
    "year": "1992",
    "type": "painting",
    "description": None,
    "confidence": "high",
}


def test_schema_keeps_a_property_named_title() -> None:
    schema = inline_schema(Identification.model_json_schema())
    assert "title" in schema["properties"]  # was dropped with the metadata titles
    assert set(schema["required"]) == set(schema["properties"])
    assert "title" not in schema  # metadata title still removed


def gemini(
    answer: str | None, status: int = 200, seen: list | None = None
) -> GeminiJson:
    def handler(request: httpx.Request) -> httpx.Response:
        if seen is not None:
            seen.append(json.loads(request.content))
        if status != 200:
            return httpx.Response(status, text="bad request")
        parts = [] if answer is None else [{"text": answer}]
        return httpx.Response(
            200,
            json={
                "candidates": [
                    {"content": {"parts": parts}, "finishReason": "MAX_TOKENS"}
                ]
            },
        )

    return GeminiJson(
        httpx.AsyncClient(transport=httpx.MockTransport(handler)), "gemini-2.5-flash"
    )


def openai(answer: dict) -> OpenAIJson:
    def handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "output": [
                    {
                        "type": "message",
                        "content": [
                            {"type": "output_text", "text": json.dumps(answer)}
                        ],
                    }
                ],
            },
        )

    return OpenAIJson(
        httpx.AsyncClient(transport=httpx.MockTransport(handler)), "gpt-4.1-mini"
    )


def test_gemini_label_reading_turns_thinking_off() -> None:
    seen: list = []
    result = asyncio.run(
        read_label(gemini(json.dumps(LABEL), seen=seen), "Sunny day\nby Joan\n1992")
    )
    assert result["name"] == "Sunny day" and result["creator"] == "Joan"
    config = seen[0]["generationConfig"]
    assert config["thinkingConfig"] == {"thinkingBudget": 0}
    assert set(config["responseJsonSchema"]["required"]) == set(
        LabelFields.model_fields
    )


def test_empty_gemini_answer_falls_back_to_openai() -> None:
    ai = FallbackJson(gemini(None), openai(LABEL))
    result = asyncio.run(read_label(ai, "Sunny day\nby Joan\n1992"))
    assert result["year"] == "1992"
    assert ai.provider == "openai"


def test_fallback_reports_the_model_that_answered() -> None:
    # Photo reading and translations record ai.model with each result.
    ai = FallbackJson(gemini(None), openai(LABEL))
    assert ai.model == ai.primary.model
    asyncio.run(read_label(ai, "x"))
    assert ai.model == ai.secondary.model


def test_gemini_request_error_falls_back_to_openai() -> None:
    ai = FallbackJson(gemini(None, status=400), openai(LABEL))
    assert asyncio.run(read_label(ai, "x"))["name"] == "Sunny day"


def test_without_backup_the_failure_is_reported() -> None:
    with pytest.raises(GenerationFailure, match="INVALID_GENERATION"):
        asyncio.run(read_label(gemini(None), "x"))


def test_gemini_3_models_get_a_thinking_level_not_a_budget() -> None:
    from app.modules.knowledge.free import no_thinking

    assert no_thinking("gemini-2.5-flash") == {"thinkingBudget": 0}
    assert no_thinking("gemini-3.5-flash-lite") == {"thinkingLevel": "minimal"}
    seen: list = []
    ai = gemini(json.dumps(LABEL), seen=seen)
    ai.model = "gemini-3.5-flash-lite"
    asyncio.run(read_label(ai, "Sunny day"))
    assert seen[0]["generationConfig"]["thinkingConfig"] == {"thinkingLevel": "minimal"}
