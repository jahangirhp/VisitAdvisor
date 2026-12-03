import json

import httpx
import pytest

import app.modules.knowledge.research as research
from tests.test_admin_photos import HEADERS, PATH, setup  # noqa: F401 - fixture

CONTENT = PATH + "/content"
PAGE = """<html><head><title>Santa train | Toy Museum</title>
<script>ignore()</script></head>
<body><nav>Menu Home Visit</nav>
<p>The Santa train is a tin clockwork toy made in Nuremberg around 1925.</p>
<p>Opening hours: Tuesday to Sunday.</p>
<p>Collectors prize the Santa train for its hand-painted carriages and bells.</p>
</body></html>"""


ASSIST_ANSWERS = {
    "labelfields": {
        "name": "Santa  train",
        "creator": "Märklin",
        "year": "c. 1925",
        "type": "artifact",
        "description": "Tin clockwork toy.",
        "confidence": "high",
    },
    "identification": {
        "title": "Santa train",
        "maker": "Märklin",
        "date": "c. 1925",
        "object_type": "toy",
        "label_text": "Santa train, Nuremberg, c. 1925",
        "search_query": "Santa train clockwork toy Nuremberg",
        "confidence": "high",
    },
    "topicsuggestions": {
        "topics": [
            {"label": "How it works", "guidance": "The clockwork. At most 150 words."},
            {"label": "History", "guidance": "Duplicate of a venue topic."},
        ]
    },
}


def openai_handler(calls):
    def handle(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        calls.append(body)
        name = ((body.get("text") or {}).get("format") or {}).get("name")
        if name == "translation":
            source = json.loads(body["input"][0]["content"][0]["text"])
            answer = {
                "summary": source["summary"] and "NL " + source["summary"],
                "introduction": source["introduction"]
                and "NL " + source["introduction"],
                "facts": ["NL " + f for f in source["facts"]],
                "topics": [
                    {
                        "key": t["key"],
                        "label": "NL " + t["label"],
                        "text": "NL " + t["text"],
                    }
                    for t in source["topics"]
                ],
            }
            return httpx.Response(
                200,
                json={
                    "output": [
                        {
                            "type": "message",
                            "content": [
                                {"type": "output_text", "text": json.dumps(answer)}
                            ],
                        }
                    ]
                },
            )
        if name in ASSIST_ANSWERS:
            return httpx.Response(
                200,
                json={
                    "output": [
                        {
                            "type": "message",
                            "content": [
                                {
                                    "type": "output_text",
                                    "text": json.dumps(ASSIST_ANSWERS[name]),
                                }
                            ],
                        }
                    ]
                },
            )
        if body.get("tools"):
            text = (
                "https://museum.example/santa — the museum's collection page\n"
                "http://10.0.0.1/x — internal"
            )
            return httpx.Response(
                200,
                json={
                    "output": [
                        {
                            "type": "message",
                            "content": [
                                {
                                    "type": "output_text",
                                    "text": text,
                                    "annotations": [
                                        {
                                            "type": "url_citation",
                                            "url": "https://museum.example/santa",
                                            "title": "Santa",
                                        }
                                    ],
                                }
                            ],
                        }
                    ]
                },
            )
        catalog = json.loads(body["input"])
        first = next(e["id"] for e in catalog if "Nuremberg" in e["quote"])
        content = {
            "summary": {
                "text": "The Santa Train, a clockwork toy from Nuremberg.",
                "evidence_ids": [first],
            },
            "introduction": {
                "text": "A clockwork Santa train from Nuremberg.",
                "evidence_ids": [first],
            },
            "topics": [
                {
                    "key": "story",
                    "text": "A train for Christmas.",
                    "evidence_ids": [first],
                },
                {"key": "unknown", "text": "Dropped.", "evidence_ids": [first]},
                {
                    "key": "how_it_works",
                    "text": "A spring drives the wheels.",
                    "evidence_ids": [first],
                },
                {
                    "key": "history",
                    "text": "Made in Nuremberg.",
                    "evidence_ids": [first],
                },
            ],
            "facts": [{"text": "It was made around 1925.", "evidence_ids": [first]}],
            "story": None,
            "history": None,
            "interesting_fact": None,
        }
        return httpx.Response(
            200,
            json={
                "status": "completed",
                "model": "test-model",
                "output": [
                    {
                        "type": "message",
                        "content": [
                            {"type": "output_text", "text": json.dumps(content)}
                        ],
                    }
                ],
                "usage": {"input_tokens": 1, "output_tokens": 1},
            },
        )

    return handle


def pages_handler(request: httpx.Request) -> httpx.Response:
    if request.url.host == "museum.example":
        return httpx.Response(
            200, text=PAGE, headers={"content-type": "text/html; charset=utf-8"}
        )
    return httpx.Response(404)


@pytest.fixture
def content(setup, monkeypatch):  # noqa: F811 - fixture
    client, _, db, obj, _ = setup
    obj["name"] = "Santa train"
    db["objects"].rows[0]["name"] = "Santa train"
    calls: list[dict] = []
    client.app.state.content_clients = lambda: (
        httpx.AsyncClient(transport=httpx.MockTransport(openai_handler(calls))),
        httpx.AsyncClient(transport=httpx.MockTransport(pages_handler)),
    )
    # Test hosts do not resolve; keep the private-address rule itself.
    monkeypatch.setattr(
        research,
        "public_http_url",
        lambda url: None if "10.0.0.1" in url else url,
    )
    return client, db, calls


def test_public_http_url_blocks_private_and_odd_addresses():
    assert research.public_http_url("http://127.0.0.1/") is None
    assert research.public_http_url("http://169.254.169.254/latest/meta-data") is None
    assert research.public_http_url("http://10.1.2.3/") is None
    assert research.public_http_url("ftp://93.184.216.34/") is None
    assert research.public_http_url("http://user@93.184.216.34/") is None
    assert research.public_http_url("http://93.184.216.34:8080/") is None
    assert (
        research.public_http_url("https://93.184.216.34/page#x")
        == "https://93.184.216.34/page"
    )


def test_page_text_keeps_only_object_passages():
    title, blocks = research.page_text(PAGE)
    assert title == "Santa train | Toy Museum"
    assert not any("ignore()" in b or "Menu" in b for b in blocks)
    passages = research.relevant_passages(blocks, {"name": "Santa train"})
    assert len(passages) == 2 and all("Santa train" in p for p in passages)


def test_find_accept_write_edit_approve(content):
    client, db, calls = content
    assert client.post(CONTENT + "/research").status_code == 401
    state = client.post(CONTENT + "/research", headers=HEADERS).json()
    candidates = state["research"]["candidates"]
    # Only the safe, relevant page; passages are exact page text.
    assert [c["url"] for c in candidates] == ["https://museum.example/santa"]
    assert candidates[0]["decision"] == "pending"
    assert all("Santa train" in p for p in candidates[0]["passages"])
    assert calls[0]["tools"] == [{"type": "web_search"}]

    # Writing needs an accepted source.
    assert client.post(CONTENT + "/generate", headers=HEADERS).status_code == 409
    cid = candidates[0]["id"]
    state = client.post(
        CONTENT + f"/candidates/{cid}", headers=HEADERS, json={"decision": "accepted"}
    ).json()
    obj = db["objects"].rows[0]
    source_id = state["accepted_source_ids"][0]
    # Content sources never touch the recognition evidence.
    assert source_id not in obj["source_ids"]
    assert obj["content_source_ids"] == [source_id]
    stored = next(s for s in db["sources"].rows if str(s["_id"]) == source_id)
    assert stored["raw_record"]["passages"] == candidates[0]["passages"]

    state = client.post(CONTENT + "/generate", headers=HEADERS).json()
    assert state["content"]["sections"]["introduction"]["text"].startswith(
        "A clockwork"
    )
    assert state["content"]["sections"]["summary"]["text"].startswith("The Santa")
    # Venue topics only, in the venue's order (default: history, fun facts, story).
    sections = state["content"]["sections"]
    assert [t["key"] for t in sections["topics"]] == ["history", "story"]
    assert [t["key"] for t in state["topics"]] == ["history", "fun_facts", "story"]
    assert state["content"]["review_status"] == "unreviewed"
    citation = state["content"]["sections"]["introduction"]["citations"][0]
    assert citation["source_id"] == source_id and "Nuremberg" in citation["quote"]

    edited = client.patch(
        CONTENT,
        headers=HEADERS,
        json={
            "summary": "The Santa Train, a tin toy.",
            "introduction": "A tin Santa train.",
            "facts": ["Made c. 1925."],
        },
    ).json()
    edited = client.patch(
        CONTENT,
        headers=HEADERS,
        json={"topics": {"story": "A tin Christmas train."}},
    ).json()
    story = edited["content"]["sections"]["topics"][1]
    assert story["key"] == "story" and story["text"] == "A tin Christmas train."
    assert story["citations"]  # citations stay attached
    # A topic the sources did not cover: staff write it, without citations.
    written = client.patch(
        CONTENT, headers=HEADERS, json={"topics": {"fun_facts": "It has bells."}}
    ).json()
    topics = written["content"]["sections"]["topics"]
    assert [t["key"] for t in topics] == ["history", "fun_facts", "story"]
    assert topics[1]["by_staff"] is True and topics[1]["citations"] == []
    assert (
        client.patch(
            CONTENT, headers=HEADERS, json={"topics": {"nonsense": "x"}}
        ).status_code
        == 422
    )
    # A rewrite keeps it, since the AI still leaves that topic empty.
    rewritten = client.post(CONTENT + "/generate", headers=HEADERS).json()
    keys = [t["key"] for t in rewritten["content"]["sections"]["topics"]]
    assert keys == ["history", "fun_facts", "story"]
    summary = edited["content"]["sections"]["summary"]["text"]
    assert summary == "The Santa Train, a tin toy."
    assert edited["content"]["edited"] is True
    assert edited["content"]["sections"]["introduction"]["citations"] == [citation]
    assert (
        client.patch(CONTENT, headers=HEADERS, json={"story": "New"}).status_code == 422
    )
    assert (
        client.patch(CONTENT, headers=HEADERS, json={"facts": ["a", "b"]}).status_code
        == 422
    )

    approved = client.post(CONTENT + "/approve", headers=HEADERS).json()
    assert approved["content"]["review_status"] == "approved"

    # Rejecting unlinks the source again; a new search keeps accepted ones.
    state = client.post(
        CONTENT + f"/candidates/{cid}", headers=HEADERS, json={"decision": "rejected"}
    ).json()
    assert state["accepted_source_ids"] == []


def test_research_failure_is_reported_not_raised(content):
    client, _, _ = content
    client.app.state.content_clients = lambda: (
        httpx.AsyncClient(transport=httpx.MockTransport(lambda r: httpx.Response(401))),
        httpx.AsyncClient(transport=httpx.MockTransport(pages_handler)),
    )
    state = client.post(CONTENT + "/research", headers=HEADERS).json()
    assert state["research"]["status"] == "failed"
    assert state["research"]["error"] == "PROVIDER_ACCESS_DENIED"


def test_content_search_needs_a_server_key(setup):  # noqa: F811 - fixture
    client, *_ = setup
    response = client.post(CONTENT + "/research", headers=HEADERS)
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "OPENAI_API_KEY_REQUIRED"


def test_one_tap_ai_finds_accepts_and_writes(content):
    client, db, calls = content
    assert client.post(CONTENT + "/auto").status_code == 401
    state = client.post(CONTENT + "/auto", headers=HEADERS).json()
    candidate = state["research"]["candidates"][0]
    assert candidate["decision"] == "accepted" and candidate["auto"] is True
    assert state["accepted_source_ids"] == db["objects"].rows[0]["content_source_ids"]
    assert state["content"]["sections"]["summary"]["text"].startswith("The Santa")
    # Still needs a person to approve it before visitors hear it.
    assert state["content"]["review_status"] == "unreviewed"
    assert state["auto"]["status"] == "done"
    assert calls[0]["tools"] == [{"type": "web_search"}]


def test_one_tap_ai_reports_no_sources(content):
    client, db, _ = content
    client.app.state.content_clients = lambda: (
        httpx.AsyncClient(transport=httpx.MockTransport(openai_handler([]))),
        httpx.AsyncClient(transport=httpx.MockTransport(lambda r: httpx.Response(404))),
    )
    response = client.post(CONTENT + "/auto", headers=HEADERS)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "NO_SOURCES_FOUND"
    state = client.get(CONTENT, headers=HEADERS).json()
    assert state["auto"]["status"] == "failed"
    assert "No web pages" in state["auto"]["error"]


def test_one_tap_ai_reports_search_failure(content):
    client, _, _ = content
    client.app.state.content_clients = lambda: (
        httpx.AsyncClient(transport=httpx.MockTransport(lambda r: httpx.Response(401))),
        httpx.AsyncClient(transport=httpx.MockTransport(pages_handler)),
    )
    response = client.post(CONTENT + "/auto", headers=HEADERS)
    assert response.status_code == 502
    assert response.json()["error"]["code"] == "RESEARCH_FAILED"


def gemini_handler(calls, grounding=True):
    openai = openai_handler([])

    def handle(request: httpx.Request) -> httpx.Response:
        assert request.headers["x-goog-api-key"] == "free-key"
        assert "generativelanguage.googleapis.com" in str(request.url)
        body = json.loads(request.content)
        calls.append(body)
        if body.get("tools"):
            if not grounding:
                return httpx.Response(429, json={"error": {"code": 429}})
            chunks = [{"web": {"uri": "https://museum.example/santa", "title": "S"}}]
            return httpx.Response(
                200,
                json={
                    "candidates": [{"groundingMetadata": {"groundingChunks": chunks}}]
                },
            )
        schema = body["generationConfig"]["responseJsonSchema"]
        assert "$ref" not in json.dumps(schema)
        if "label_text" in schema.get("properties", {}):
            answer = ASSIST_ANSWERS["identification"]
        elif "topics" in schema.get("properties", {}) and "summary" not in schema.get(
            "properties", {}
        ):
            answer = ASSIST_ANSWERS["topicsuggestions"]
        else:
            answer = None
        if answer is not None:
            return httpx.Response(
                200,
                json={
                    "candidates": [
                        {"content": {"parts": [{"text": json.dumps(answer)}]}}
                    ]
                },
            )
        # Reuse the OpenAI fake's answer for the same evidence catalog.
        fake = openai(
            httpx.Request(
                "POST",
                "https://api.openai.com/v1/responses",
                json={"input": body["contents"][0]["parts"][0]["text"]},
            )
        ).json()
        text = fake["output"][0]["content"][0]["text"]
        return httpx.Response(
            200,
            json={
                "candidates": [{"content": {"parts": [{"text": text}]}}],
                "modelVersion": "gemini-2.5-flash",
                "usageMetadata": {"promptTokenCount": 5, "candidatesTokenCount": 7},
            },
        )

    return handle


def free_pages(request: httpx.Request) -> httpx.Response:
    if request.url.path == "/w/api.php":
        hits = (
            [{"title": "Santa train"}] if request.url.host == "en.wikipedia.org" else []
        )
        return httpx.Response(200, json={"query": {"search": hits}})
    if request.url.host == "en.wikipedia.org":
        return httpx.Response(
            200,
            text="<html><title>Santa train - Wikipedia</title><body><p>The Santa train"
            " is a German clockwork toy from Nuremberg.</p></body></html>",
            headers={"content-type": "text/html"},
        )
    return pages_handler(request)


def test_free_gemini_writes_with_wikipedia_and_google(content):
    client, db, _ = content
    calls: list[dict] = []
    client.app.state.content_clients = lambda: (
        "gemini",
        httpx.AsyncClient(
            transport=httpx.MockTransport(gemini_handler(calls)),
            headers={"x-goog-api-key": "free-key"},
        ),
        httpx.AsyncClient(transport=httpx.MockTransport(free_pages)),
    )
    state = client.post(CONTENT + "/auto", headers=HEADERS).json()
    urls = {c["url"] for c in state["research"]["candidates"]}
    assert urls == {
        "https://museum.example/santa",
        "https://en.wikipedia.org/wiki/Santa_train",
    }
    assert state["content"]["sections"]["summary"]["text"].startswith("The Santa")
    assert db["objects"].rows[0]["prepared_content"]["model"] == "gemini-2.5-flash"
    assert calls[0]["tools"] == [{"google_search": {}}]


def test_free_gemini_without_search_grounding_uses_wikipedia(content):
    client, _, _ = content
    client.app.state.content_clients = lambda: (
        "gemini",
        httpx.AsyncClient(
            transport=httpx.MockTransport(gemini_handler([], grounding=False)),
            headers={"x-goog-api-key": "free-key"},
        ),
        httpx.AsyncClient(transport=httpx.MockTransport(free_pages)),
    )
    state = client.post(CONTENT + "/research", headers=HEADERS).json()
    assert state["research"]["status"] == "done"
    assert [c["url"] for c in state["research"]["candidates"]] == [
        "https://en.wikipedia.org/wiki/Santa_train"
    ]


def test_gemini_is_chosen_when_its_key_is_set(setup):  # noqa: F811 - fixture
    from pydantic import SecretStr

    from app.modules.admin.router import content_ai

    client, *_ = setup
    settings = client.app.state.settings
    settings.gemini_api_key = SecretStr("free-key")
    request = type("R", (), {"app": client.app})()
    ai = content_ai(request)
    assert ai.generator.provider == "gemini" and ai.researcher.provider == "gemini"
    settings.gemini_api_key = None


def test_photo_and_object_topics(content):
    from tests.test_admin_photos import jpeg

    client, db, calls = content
    db["admin_reference_photos"].rows.append(
        {
            "_id": __import__("bson").ObjectId(),
            "location_id": db["objects"].rows[0]["location_id"],
            "object_id": str(db["objects"].rows[0]["_id"]),
            "slot": 0,
            "data": jpeg(),
            "content_type": "image/jpeg",
        }
    )
    state = client.post(CONTENT + "/auto", headers=HEADERS).json()
    # The photo is read first and only improves the search.
    seen = state["identification"]
    assert seen["status"] == "done" and seen["result"]["maker"] == "Märklin"
    image_call = next(
        c for c in calls if c["text"]["format"]["name"] == "identification"
    )
    image = image_call["input"][0]["content"][1]
    assert image["type"] == "input_image"
    assert image["image_url"].startswith("data:image/jpeg;base64,")
    search = next(c for c in calls if c.get("tools"))
    assert "Märklin" in search["input"] and "Label text" in search["input"]
    # One extra topic for this object; a duplicate of a venue topic is dropped.
    topics = [(t["key"], t["object_only"]) for t in state["topics"]]
    assert topics[-1] == ("how_it_works", True)
    assert [k for k, _ in topics].count("history") == 1
    keys = [t["key"] for t in state["content"]["sections"]["topics"]]
    assert keys == ["history", "story", "how_it_works"]

    # Staff remove it and add their own; the AI does not suggest again.
    state = client.put(
        CONTENT + "/topics", headers=HEADERS, json={"labels": ["The maker"]}
    ).json()
    assert [t["key"] for t in state["topics"] if t["object_only"]] == ["the_maker"]
    assert (
        client.put(
            CONTENT + "/topics", headers=HEADERS, json={"labels": ["History"]}
        ).status_code
        == 422
    )
    calls.clear()
    client.post(CONTENT + "/auto", headers=HEADERS)
    names = [(c.get("text") or {}).get("format", {}).get("name") for c in calls]
    assert "topicsuggestions" not in names
    assert "identification" not in names  # same photo: not read again


def test_object_topic_rename_keeps_its_text(content):
    client, db, _ = content
    state = client.put(
        CONTENT + "/topics", headers=HEADERS, json={"labels": ["How it works"]}
    ).json()
    key = next(t["key"] for t in state["topics"] if t["object_only"])
    renamed = client.patch(
        CONTENT + f"/topics/{key}", headers=HEADERS, json={"label": "  How it prints "}
    )
    assert renamed.status_code == 200, renamed.text
    own = [t for t in renamed.json()["topics"] if t["object_only"]]
    assert [(t["key"], t["label"]) for t in own] == [(key, "How it prints")]
    clash = client.patch(
        CONTENT + f"/topics/{key}", headers=HEADERS, json={"label": "history"}
    )
    assert clash.json()["error"]["code"] == "DUPLICATE_TOPIC"
    missing = client.patch(
        CONTENT + "/topics/nope", headers=HEADERS, json={"label": "X"}
    )
    assert missing.status_code == 404


def test_package_guide_includes_object_topics():
    from app.modules.knowledge.topics import DEFAULT_TOPICS, all_topics, guide_content

    prepared = {
        "content": {
            "summary": None,
            "introduction": {"text": "Intro.", "citations": []},
            "topics": [
                {"key": "history", "text": "Old.", "citations": []},
                {"key": "how_it_works", "text": "Springs.", "citations": []},
            ],
            "facts": [],
            "story": None,
            "history": None,
            "interesting_fact": None,
        },
    }
    obj = {
        "object_topics": [
            {"key": "how_it_works", "label": "How it works", "guidance": ""}
        ]
    }
    topics = all_topics(DEFAULT_TOPICS, obj)
    assert [t.key for t in topics][-1] == "how_it_works"
    assert all_topics(DEFAULT_TOPICS, {})[-1].key == "story"
    assert guide_content(prepared, topics) is None  # not approved: nothing


def test_translations_need_their_own_approval(content):
    from app.modules.knowledge.topics import DEFAULT_TOPICS, all_topics
    from app.modules.knowledge.translate import guide_translations

    client, db, _ = content
    assert client.post(CONTENT + "/translate", headers=HEADERS).status_code == 409
    client.post(CONTENT + "/auto", headers=HEADERS)
    state = client.post(CONTENT + "/translate", headers=HEADERS).json()
    assert [lang["code"] for lang in state["languages"]] == ["nl", "de", "fr"]
    nl = state["translations"]["nl"]
    assert nl["status"] == "unreviewed"
    assert nl["content"]["topics"][0]["label"].startswith("NL ")
    obj = db["objects"].rows[0]
    topics = all_topics(DEFAULT_TOPICS, obj)
    client.post(CONTENT + "/approve", headers=HEADERS)
    assert guide_translations(db["objects"].rows[0], topics) == {}  # not approved yet

    state = client.post(CONTENT + "/translations/nl/approve", headers=HEADERS).json()
    assert state["translations"]["nl"]["status"] == "approved"
    found = guide_translations(db["objects"].rows[0], topics)
    assert list(found) == ["nl"] and found["nl"]["intro"].startswith("NL ")

    # Editing a translation needs approval again.
    edited = client.patch(
        CONTENT + "/translations/nl", headers=HEADERS, json={"summary": "Een trein."}
    ).json()
    assert edited["translations"]["nl"]["status"] == "unreviewed"
    client.post(CONTENT + "/translations/nl/approve", headers=HEADERS)

    # Changing the English text makes every translation outdated.
    state = client.patch(
        CONTENT, headers=HEADERS, json={"summary": "The Santa Train, a tin toy."}
    ).json()
    assert {s["status"] for s in state["translations"].values()} == {"outdated"}
    assert (
        client.post(CONTENT + "/translations/nl/approve", headers=HEADERS).status_code
        == 409
    )


def test_translate_and_approve_together(content):
    client, _, _ = content
    client.post(CONTENT + "/auto", headers=HEADERS)
    response = client.post(
        CONTENT + "/translate", headers=HEADERS, json={"approve": True}
    )
    assert response.json()["error"]["code"] == "CONTENT_NOT_APPROVED"
    client.post(CONTENT + "/approve", headers=HEADERS)
    state = client.post(
        CONTENT + "/translate", headers=HEADERS, json={"approve": True}
    ).json()
    assert {t["status"] for t in state["translations"].values()} == {"approved"}


def test_label_read_and_save(content):
    from tests.test_admin_photos import LOCATION, jpeg

    client, db, calls = content
    db["admin_label_photos"] = type(db["objects"])([])
    read = client.post(
        f"/api/v1/admin/venues/{LOCATION}/label/read",
        headers=HEADERS,
        json={"text": "SANTA TRAIN\nMärklin, c. 1925\nInv. 1234"},
    ).json()
    assert read["name"] == "Santa train" and read["type"] == "artifact"
    assert "SANTA TRAIN" in calls[-1]["input"][0]["content"][0]["text"]

    response = client.put(
        CONTENT.removesuffix("/content") + "/label",
        headers=HEADERS,
        data={"text": "SANTA TRAIN  Märklin, c. 1925"},
        files={"image": ("label.jpg", jpeg(), "image/jpeg")},
    )
    assert response.status_code == 204
    assert db["objects"].rows[0]["label_text"] == "SANTA TRAIN Märklin, c. 1925"
    assert db["admin_label_photos"].rows[0]["text"] == "SANTA TRAIN Märklin, c. 1925"
    photo = client.get(CONTENT.removesuffix("/content") + "/label", headers=HEADERS)
    assert photo.status_code == 200 and photo.content.startswith(b"\xff\xd8")


def test_placeholder_name_is_not_searched():
    from app.modules.knowledge.research import describe, keywords

    obj = {"name": "Unnamed object 3", "type": "sculpture", "label_text": "Bronze head"}
    text = describe(obj, None)
    assert "name not known" in text and "Museum label: Bronze head" in text
    assert keywords(obj) == set()


class FakeStorage:
    bucket = "va-dataset"

    def __init__(self):
        self.started: list[str] = []
        self.sizes: dict[str, int] = {}

    async def start_upload(self, path, content_type):
        self.started.append(path)
        return "https://storage.googleapis.com/upload/session/" + str(len(self.started))

    async def size(self, path):
        return self.sizes.get(path)


def test_training_clips_need_agreement_and_record_labels(content):
    from tests.test_admin_photos import LOCATION, OBJECT

    client, db, _ = content
    db["dataset_clips"] = type(db["objects"])([])
    db["venue_datasets"] = type(db["objects"])([])
    storage = FakeStorage()
    client.app.state.dataset_storage = storage
    venue = f"/api/v1/admin/venues/{LOCATION}"
    clip = {
        "object_id": OBJECT,
        "slot": "A",
        "device": "glasses",
        "recorded_at": "2027-01-15T10:30:00Z",
        "duration_s": 18.5,
        "recognised_id": OBJECT,
        "recognised_score": 0.81,
    }
    refused = client.post(venue + "/clips", headers=HEADERS, json=clip)
    assert refused.json()["error"]["code"] == "NO_DATA_AGREEMENT"

    state = client.put(
        venue + "/dataset", headers=HEADERS, json={"agreement": True, "role": "test"}
    ).json()
    assert state["agreement"] is True and state["role"] == "test"
    started = client.post(venue + "/clips", headers=HEADERS, json=clip).json()
    assert started["upload_url"].startswith("https://storage.googleapis.com/")
    path = started["path"]
    assert path.startswith(
        f"venues/{LOCATION}/clips/{OBJECT}_A_glasses_20270115-103000_"
    )

    background = client.post(
        venue + "/clips",
        headers=HEADERS,
        json={**clip, "kind": "background", "object_id": None, "slot": "X"},
    ).json()
    assert "/clips/background_X_glasses_" in background["path"]

    clip_id = started["clip_id"]
    incomplete = client.post(f"/api/v1/admin/clips/{clip_id}/complete", headers=HEADERS)
    assert incomplete.json()["error"]["code"] == "UPLOAD_INCOMPLETE"
    storage.sizes[path] = 4_200_000
    done = client.post(f"/api/v1/admin/clips/{clip_id}/complete", headers=HEADERS)
    assert done.json()["status"] == "uploaded"

    listed = client.get(venue + "/clips", headers=HEADERS).json()["clips"]
    assert {c["status"] for c in listed} == {"uploaded", "uploading"}
    table = client.get(venue + "/clips.csv", headers=HEADERS).text
    assert f"gs://va-dataset/{path}" in table and ",test,object," in table
    assert table.count("\n") == 2  # header + the one uploaded clip


def test_training_clips_need_a_bucket(setup):  # noqa: F811 - fixture
    from tests.test_admin_photos import LOCATION

    client, *_ = setup
    response = client.post(
        f"/api/v1/admin/venues/{LOCATION}/clips",
        headers=HEADERS,
        json={
            "slot": "A",
            "device": "phone",
            "recorded_at": "2027-01-15T10:30:00Z",
            "duration_s": 10,
            "object_id": None,
            "kind": "background",
        },
    )
    assert response.json()["error"]["code"] == "DATASET_BUCKET_REQUIRED"


def test_venue_with_old_dataset_field_still_works(content):
    """The first VA Capture version stored the agreement on the venue record,
    which the strict venue model refused: creating objects returned 500."""
    from tests.test_admin_photos import LOCATION

    client, db, _ = content
    db["venue_datasets"] = type(db["objects"])([])
    db["dataset_clips"] = type(db["objects"])([])
    from datetime import UTC, datetime

    db["locations"].rows[0].update(
        slug="museum",
        type="museum",
        created_at=datetime.now(UTC),
        updated_at=datetime.now(UTC),
        dataset={"agreement": True, "role": "test"},  # as the first version stored it
        content_topics=[{"key": "how", "label": "How it works", "guidance": ""}],
    )
    venue = f"/api/v1/admin/venues/{LOCATION}"
    created = client.post(
        venue + "/objects",
        headers=HEADERS,
        json={"name": "Ultimaker S5", "type": "artifact", "creator": "Ultimaker"},
    )
    assert created.status_code == 201, created.text
    state = client.get(venue + "/dataset", headers=HEADERS).json()
    assert state.get("agreement") is True and state["role"] == "test", state
    assert db["venue_datasets"].rows[0]["location_id"] == LOCATION
    changed = client.put(
        venue + "/dataset", headers=HEADERS, json={"agreement": True, "role": "train"}
    ).json()
    assert changed["role"] == "train" and len(db["venue_datasets"].rows) == 1


def test_staff_can_add_a_source_by_its_address(content):
    client, db, _ = content
    url = "https://museum.example/santa"
    assert client.post(CONTENT + "/sources", json={"url": url}).status_code == 401
    bad = client.post(CONTENT + "/sources", headers=HEADERS, json={"url": "museum"})
    assert bad.status_code == 422
    state = client.post(CONTENT + "/sources", headers=HEADERS, json={"url": url}).json()
    [candidate] = state["research"]["candidates"]
    assert candidate["url"] == url and candidate["decision"] == "accepted"
    assert candidate["reason"] == "Added by staff"
    assert state["accepted_source_ids"] == db["objects"].rows[0]["content_source_ids"]
    # The same page again changes nothing.
    again = client.post(CONTENT + "/sources", headers=HEADERS, json={"url": url}).json()
    assert len(again["research"]["candidates"]) == 1
    assert again["accepted_source_ids"] == state["accepted_source_ids"]
    # A page that cannot be downloaded is explained.
    missing = client.post(
        CONTENT + "/sources", headers=HEADERS, json={"url": "https://other.example/x"}
    )
    assert missing.status_code == 422
    assert missing.json()["error"]["code"] == "SOURCE_UNREADABLE"


def test_a_page_staff_chose_keeps_its_text_without_the_name():
    blocks = ["A long paragraph about a clockwork toy made in Germany around 1925."]
    assert research.relevant_passages(blocks, {"name": "Santa train"}) == []
    assert research.relevant_passages(blocks, {"name": "Santa train"}, True) == blocks


def test_a_new_search_replaces_what_the_last_one_found(content):
    client, db, _ = content
    state = client.post(CONTENT + "/research", headers=HEADERS).json()
    [found] = state["research"]["candidates"]
    state = client.post(
        CONTENT + f"/candidates/{found['id']}",
        headers=HEADERS,
        json={"decision": "accepted"},
    ).json()
    assert state["accepted_source_ids"]
    staff = client.post(
        CONTENT + "/sources",
        headers=HEADERS,
        json={"url": "https://museum.example/our-page"},
    ).json()
    staff_ids = set(staff["accepted_source_ids"]) - set(state["accepted_source_ids"])
    # The new search drops the earlier result, even an accepted one; the page
    # staff added stays.
    state = client.post(CONTENT + "/research", headers=HEADERS).json()
    candidates = state["research"]["candidates"]
    staff_page = [c for c in candidates if c["url"].endswith("/our-page")]
    assert len(staff_page) == 1 and staff_page[0]["decision"] == "accepted"
    assert [c["decision"] for c in candidates if c is not staff_page[0]] == ["pending"]
    assert set(state["accepted_source_ids"]) == staff_ids


def test_write_with_ai_uses_only_the_pages_staff_added(content):
    client, db, calls = content
    client.post(CONTENT + "/research", headers=HEADERS)  # an earlier search
    client.post(
        CONTENT + "/sources",
        headers=HEADERS,
        json={"url": "https://museum.example/our-page"},
    )
    searches = sum(1 for c in calls if c.get("tools"))
    state = client.post(CONTENT + "/auto", headers=HEADERS).json()
    assert sum(1 for c in calls if c.get("tools")) == searches  # no web search
    candidates = state["research"]["candidates"]
    assert [c["url"] for c in candidates] == ["https://museum.example/our-page"]
    assert len(state["accepted_source_ids"]) == 1
    assert state["content"] is not None and state["auto"]["status"] == "done"
