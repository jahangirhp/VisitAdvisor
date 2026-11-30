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


def openai_handler(calls):
    def handle(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        calls.append(body)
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
    assert (
        client.patch(
            CONTENT, headers=HEADERS, json={"topics": {"fun_facts": "x"}}
        ).status_code
        == 422
    )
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
