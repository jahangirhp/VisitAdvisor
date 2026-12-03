"""Free content AI: Google Gemini (free API tier) plus Wikipedia search.

Same pipeline as the OpenAI path: the AI only suggests addresses, the server
downloads the pages itself and keeps exact passages, and the writer must cite
them. Sources come from Wikipedia's free search API (no key), plus Google
Search through Gemini when the key's tier allows it (the free tier often
does not; that is skipped silently).

Note: on Gemini's free tier, Google may use prompts to improve its products.
Only public web text and object names are sent, never visitor data.
"""

import asyncio
import json
import logging
from typing import Any
from urllib.parse import quote

import httpx
from pydantic import ValidationError

from app.modules.knowledge.evidence import (
    ReferencedContent,
    evidence_catalog,
    resolve_content,
)
from app.modules.knowledge.provider import PROMPT, GenerationFailure, GenerationResult
from app.modules.knowledge.research import (
    MAX_CANDIDATES,
    WebResearcher,
    describe,
)
from app.modules.knowledge.research import (
    PROMPT as RESEARCH_PROMPT,
)
from app.modules.knowledge.topics import DEFAULT_TOPICS, ContentTopic, topics_prompt

GEMINI_URL = (
    "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
)
WIKI_LANGUAGES = ("en", "nl", "de", "fr")
WIKI_RESULTS = 2


log = logging.getLogger("visitadvisor.ai")


def no_thinking(model: str) -> dict[str, Any]:
    """The lowest thinking setting for short structured answers.

    Gemini 2.x takes a token budget (0 = off); Gemini 3 and later take a
    level, where "minimal" is the lowest (a zero budget is not accepted).
    """
    if model.startswith("gemini-2"):
        return {"thinkingBudget": 0}
    return {"thinkingLevel": "minimal"}


def inline_schema(schema: dict[str, Any]) -> dict[str, Any]:
    """Pydantic's schema with every $ref replaced by its definition."""
    defs = schema.get("$defs", {})

    def walk(node: Any) -> Any:
        if isinstance(node, dict):
            if "$ref" in node:
                return walk(defs[node["$ref"].rsplit("/", 1)[-1]])
            # "title" is dropped only as schema metadata (a string), never as a
            # property name inside "properties" (e.g. Identification.title).
            return {
                k: walk(v)
                for k, v in node.items()
                if k != "$defs" and not (k == "title" and isinstance(v, str))
            }
        if isinstance(node, list):
            return [walk(v) for v in node]
        return node

    return walk(schema)


async def gemini_call(
    http: httpx.AsyncClient, model: str, payload: dict[str, Any], tries: int = 3
) -> dict[str, Any]:
    url = GEMINI_URL.format(model=quote(model, safe="-._"))
    for attempt in range(tries):
        try:
            response = await http.post(url, json=payload)
        except httpx.TransportError:
            if attempt < tries - 1:
                await asyncio.sleep(2**attempt)
                continue
            raise GenerationFailure("PROVIDER_NETWORK_ERROR") from None
        if response.status_code in (401, 403) or (
            response.status_code == 400 and "API_KEY_INVALID" in response.text
        ):
            log.warning("gemini access denied: %s", response.status_code)
            raise GenerationFailure("PROVIDER_ACCESS_DENIED")
        if response.status_code == 429 or response.status_code >= 500:
            if attempt < tries - 1:
                await asyncio.sleep(4 * (attempt + 1))
                continue
            if response.status_code == 429:
                log.warning("gemini quota exhausted: %s", response.text[:300])
                raise GenerationFailure("PROVIDER_QUOTA_EXHAUSTED")
        if response.is_error:
            # The body is Google's error text (no key in it): needed to diagnose.
            log.warning("gemini %s: %s", response.status_code, response.text[:500])
            raise GenerationFailure("PROVIDER_REQUEST_FAILED")
        try:
            data = response.json()
        except ValueError:
            raise GenerationFailure("INVALID_PROVIDER_RESPONSE") from None
        if not isinstance(data, dict):
            raise GenerationFailure("INVALID_PROVIDER_RESPONSE")
        return data
    raise GenerationFailure("PROVIDER_REQUEST_FAILED")


def response_text(data: dict[str, Any]) -> str:
    candidates = data.get("candidates") or []
    if not candidates:
        raise GenerationFailure("PROVIDER_REFUSAL")
    parts = (candidates[0].get("content") or {}).get("parts") or []
    return "".join(str(p.get("text", "")) for p in parts if not p.get("thought"))


class GeminiContentGenerator:
    provider = "gemini"

    def __init__(self, http: httpx.AsyncClient, model: str) -> None:
        self.http = http  # Gemini, with the API key
        self.model = model

    async def generate(
        self, evidence: str, topics: list[ContentTopic] | None = None
    ) -> GenerationResult:
        catalog = evidence_catalog(evidence)
        if not catalog:
            raise GenerationFailure("INSUFFICIENT_EVIDENCE")
        payload = {
            "systemInstruction": {
                "parts": [
                    {"text": PROMPT + "\n" + topics_prompt(topics or DEFAULT_TOPICS)}
                ]
            },
            "contents": [
                {
                    "role": "user",
                    "parts": [{"text": json.dumps(catalog, ensure_ascii=False)}],
                }
            ],
            "generationConfig": {
                "responseMimeType": "application/json",
                "responseJsonSchema": inline_schema(
                    ReferencedContent.model_json_schema()
                ),
                "maxOutputTokens": 8000,
                "temperature": 0.3,
            },
        }
        data = await gemini_call(self.http, self.model, payload)
        try:
            content = resolve_content(
                ReferencedContent.model_validate_json(response_text(data)), catalog
            )
        except (ValueError, KeyError, TypeError, ValidationError):
            raise GenerationFailure("INVALID_GENERATION") from None
        usage = data.get("usageMetadata") or {}
        return GenerationResult(
            content,
            str(data.get("modelVersion") or self.model),
            int(usage.get("promptTokenCount", 0)),
            int(usage.get("candidatesTokenCount", 0)),
        )


class FreeResearcher(WebResearcher):
    """Wikipedia search (free, no key) plus Gemini's Google Search if allowed."""

    provider = "gemini"

    def __init__(
        self,
        http: httpx.AsyncClient | None,
        model: str,
        fetcher: httpx.AsyncClient,
    ) -> None:
        super().__init__(http, model, fetcher)  # type: ignore[arg-type]

    async def wikipedia(self, obj: dict[str, Any]) -> list[tuple[str, str]]:
        from app.modules.knowledge.label import is_placeholder

        name = (
            ""
            if is_placeholder(obj.get("name"))
            else str(obj.get("name") or "").strip()
        )
        creator = str(obj.get("creator") or "").strip()
        queries = [f"{name} {creator}".strip(), name] if creator else [name]
        seen = (obj.get("content_identification") or {}).get("result") or {}
        if seen.get("confidence") in ("high", "medium"):
            title = " ".join(
                str(v) for v in (seen.get("title"), seen.get("maker")) if v
            ).strip()
            queries = [q for q in (title, *queries) if q]
        queries = list(dict.fromkeys(q for q in queries if q))
        found: dict[str, str] = {}
        for language in WIKI_LANGUAGES:
            for query in queries:
                try:
                    response = await self.fetcher.get(
                        f"https://{language}.wikipedia.org/w/api.php",
                        params={
                            "action": "query",
                            "list": "search",
                            "srsearch": query,
                            "srlimit": WIKI_RESULTS,
                            "format": "json",
                        },
                    )
                    hits = (
                        response.json()["query"]["search"]
                        if response.is_success
                        else []
                    )
                except (httpx.HTTPError, ValueError, KeyError, TypeError):
                    hits = []
                for hit in hits:
                    title = str(hit.get("title", "")).replace(" ", "_")
                    if title:
                        url = f"https://{language}.wikipedia.org/wiki/{quote(title)}"
                        found.setdefault(url, f"Wikipedia ({language})")
                if hits:
                    break  # the more specific query found something
        return list(found.items())

    async def google(
        self, obj: dict[str, Any], venue: dict[str, Any] | None
    ) -> list[tuple[str, str]]:
        if self.http is None:
            return []
        payload = {
            "systemInstruction": {"parts": [{"text": RESEARCH_PROMPT}]},
            "contents": [{"role": "user", "parts": [{"text": describe(obj, venue)}]}],
            "tools": [{"google_search": {}}],
        }
        try:
            data = await gemini_call(self.http, self.model, payload, tries=1)
        except GenerationFailure as failure:
            if str(failure) == "PROVIDER_ACCESS_DENIED":
                raise
            return []  # search grounding not in this tier or quota: Wikipedia only
        found: dict[str, str] = {}
        for candidate in data.get("candidates") or []:
            metadata = candidate.get("groundingMetadata") or {}
            for chunk in metadata.get("groundingChunks") or []:
                web = chunk.get("web") or {}
                if web.get("uri"):
                    found.setdefault(web["uri"], web.get("title") or "")
        return list(found.items())

    async def suggest(
        self, obj: dict[str, Any], venue: dict[str, Any] | None
    ) -> list[tuple[str, str]]:
        google, wiki = await asyncio.gather(
            self.google(obj, venue), self.wikipedia(obj)
        )
        merged = dict(google)
        for url, reason in wiki:
            merged.setdefault(url, reason)
        return list(merged.items())[: MAX_CANDIDATES + 2]
