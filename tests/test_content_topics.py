"""Venue content topics, approved guide text and the offline package tables."""

from datetime import UTC, datetime

from app.modules.knowledge.topics import DEFAULT_TOPICS, ContentTopic, guide_content
from tests.test_admin_photos import HEADERS, LOCATION, setup  # noqa: F401


def prepared(status="approved", **content):
    citation = [{"source_id": "s", "quote": "q"}]
    base = {
        "introduction": {"text": "Screen intro.", "citations": citation},
        "facts": [],
        "story": None,
        "history": None,
        "interesting_fact": None,
    }
    for key, value in content.items():
        base[key] = value
    return {
        "content": base,
        "source_ids": ["s"],
        "evidence_hash": "h",
        "provider": "p",
        "model": "m",
        "requested_model": "m",
        "prompt_version": "v",
        "generated_at": datetime.now(UTC),
        "input_tokens": 0,
        "output_tokens": 0,
        "review_status": status,
    }


def test_guide_offers_approved_topics_in_venue_order():
    citation = [{"source_id": "s", "quote": "q"}]
    content = prepared(
        summary={"text": "A tin clockwork train.", "citations": citation},
        topics=[
            {"key": "story", "text": "Story text.", "citations": citation},
            {"key": "history", "text": "History text.", "citations": citation},
        ],
    )
    guide = guide_content(content, DEFAULT_TOPICS)
    assert guide == {
        "intro": "A tin clockwork train.",
        "topics": [
            {"key": "history", "label": "History", "text": "History text."},
            {"key": "story", "label": "Story", "text": "Story text."},
        ],
    }
    assert guide_content(prepared("unreviewed"), DEFAULT_TOPICS) is None
    custom = [ContentTopic(key="story", label="The tale")]
    assert guide_content(content, custom)["topics"] == [
        {"key": "story", "label": "The tale", "text": "Story text."}
    ]


def test_legacy_content_maps_to_default_topics():
    citation = [{"source_id": "s", "quote": "q"}]
    guide = guide_content(
        prepared(
            story={"text": "Old story.", "citations": citation},
            facts=[{"text": "Fact one.", "citations": citation}],
            interesting_fact={"text": "Odd one.", "citations": citation},
        ),
        DEFAULT_TOPICS,
    )
    assert guide["intro"] == "Screen intro."
    assert [(t["key"], t["text"]) for t in guide["topics"]] == [
        ("fun_facts", "Fact one. Odd one."),
        ("story", "Old story."),
    ]


def test_admin_defines_venue_topics(setup):  # noqa: F811
    client, _, db, *_ = setup
    path = f"/api/v1/admin/venues/{LOCATION}/topics"
    assert client.get(path).status_code == 401
    defaults = client.get(path, headers=HEADERS).json()["topics"]
    assert [t["key"] for t in defaults] == ["history", "fun_facts", "story"]
    response = client.put(
        path,
        headers=HEADERS,
        json={"topics": [{"label": "Fun facts"}, {"label": "Behind the scenes"}]},
    )
    assert response.status_code == 200, response.text
    assert [t["key"] for t in response.json()["topics"]] == [
        "fun_facts",
        "behind_the_scenes",
    ]
    assert db["locations"].rows[0]["content_topics"][1]["label"] == (
        "Behind the scenes"
    )
    # Renaming keeps the key, so existing texts stay with their topic.
    renamed = client.put(
        path,
        headers=HEADERS,
        json={"topics": [{"key": "fun_facts", "label": "Did you know?"}]},
    ).json()["topics"]
    assert renamed == [{"key": "fun_facts", "label": "Did you know?", "guidance": ""}]
    duplicate = client.put(
        path, headers=HEADERS, json={"topics": [{"label": "A"}, {"label": "a"}]}
    )
    assert duplicate.status_code == 422
    assert client.put(path, headers=HEADERS, json={"topics": []}).status_code == 422
