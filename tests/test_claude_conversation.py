"""Claude as the planner: low effort with room to think, one growing
conversation per task, and the cached part of each request counted.

Claude Haiku 5.5 thinks unless told otherwise, and its thinking counts
against the reply's token limit. It also checks that the turns sent back with
a thinking block are the turns it was written after, so earlier turns are
sent again exactly as they were."""

import asyncio
import json

import pytest

from freefall.config import Config, load_config
from freefall.providers import get_provider
from freefall.providers.anthropic import THINKING_ROOM, build_payload
from freefall.providers.base import Message, ProviderError
from freefall.types import Frame
import test_providers
from test_providers import sse

mock = test_providers.mock  # the fixture that answers HTTP requests in memory

FIRST = Frame(b"first", 4, 2, 0.0)
SECOND = Frame(b"second", 4, 2, 1.0)
THOUGHT = {"type": "thinking", "thinking": "", "signature": "sig-1"}
SAID = {"type": "text", "text": "click 1 2\n"}

REPLY = [
    {
        "type": "message_start",
        "message": {"usage": {"input_tokens": 40, "cache_read_input_tokens": 900, "cache_creation_input_tokens": 60}},
    },
    {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}},
    {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "sig-1"}},
    {"type": "content_block_stop", "index": 0},
    {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}},
    {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "click 1 "}},
    {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "2\n"}},
    {"type": "content_block_stop", "index": 1},
    {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 9}},
    {"type": "message_stop"},
]


def ask(provider, messages=None, **kw):
    messages = messages or [Message("system", "sys"), Message("user", "do it")]

    async def go():
        return "".join([c async for c in provider.stream(messages, images=(SECOND,), max_tokens=600, **kw)])

    return asyncio.run(go())


def claude(monkeypatch, model="claude-haiku-5-5", **settings):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k")
    return get_provider(f"anthropic:{model}", Config(**settings))


# ---------------------------------------------------------------- effort


def test_haiku_plans_at_low_effort_with_room_to_think(mock, monkeypatch):
    seen = mock(lambda r: sse(REPLY))
    ask(claude(monkeypatch))
    body = json.loads(seen[0].content)
    assert body["output_config"] == {"effort": "low"}
    # Thinking is counted against the limit: the reply keeps its own 600.
    assert body["max_tokens"] == 600 + THINKING_ROOM
    assert "thinking" not in body and "temperature" not in body


def test_the_user_can_pick_another_effort_or_the_models_own(mock, monkeypatch):
    seen = mock(lambda r: sse(REPLY))
    ask(claude(monkeypatch, claude_effort="medium"))
    ask(claude(monkeypatch, claude_effort=""))
    assert json.loads(seen[0].content)["output_config"] == {"effort": "medium"}
    assert "output_config" not in json.loads(seen[1].content)


def test_a_model_without_effort_levels_is_not_sent_one(mock, monkeypatch):
    seen = mock(lambda r: sse(REPLY))
    ask(claude(monkeypatch, model="claude-haiku-4-5"))
    body = json.loads(seen[0].content)
    assert "output_config" not in body and body["max_tokens"] == 600


def test_a_config_file_in_the_working_directory_cannot_raise_the_effort(tmp_path, monkeypatch):
    # A higher effort bills more tokens on the user's key.
    monkeypatch.chdir(tmp_path)
    (tmp_path / "freefall.toml").write_text('claude_effort = "max"\n', encoding="utf-8")
    assert load_config().claude_effort == "low"


# ---------------------------------------------------------------- one conversation


def earlier_turns():
    return [
        Message("system", "sys"),
        Message("user", "screen one", images=(FIRST,)),
        Message("assistant", "click 1 2\n", blocks=(THOUGHT, SAID)),
        Message("user", "screen two"),
    ]


def test_earlier_turns_go_back_exactly_as_they_were():
    body = build_payload("claude-haiku-5-5", earlier_turns(), (SECOND,), 600)
    first, reply, now = body["messages"]
    assert [b["type"] for b in first["content"]] == ["image", "text"]
    assert first["content"][0]["source"]["data"] == FIRST.b64() and first["content"][1]["text"] == "screen one"
    assert reply == {"role": "assistant", "content": [THOUGHT, SAID]}
    assert now["content"][0]["source"]["data"] == SECOND.b64() and now["content"][1]["text"] == "screen two"


def test_a_reply_kept_as_text_only_goes_back_as_text():
    turns = [Message("system", "sys"), Message("user", "one"), Message("assistant", "wait 1\n"), Message("user", "two")]
    body = build_payload("claude-haiku-5-5", turns, (), 600)
    assert body["messages"][1] == {"role": "assistant", "content": [{"type": "text", "text": "wait 1\n"}]}


def test_the_finished_reply_is_kept_whole_for_the_next_request(mock, monkeypatch):
    mock(lambda r: sse(REPLY))
    p = claude(monkeypatch)
    assert ask(p) == "click 1 2\n"
    assert p.reply == (THOUGHT, SAID)


def test_a_reply_that_did_not_finish_is_not_kept(mock, monkeypatch):
    mock(lambda r: sse(REPLY[:6]))
    p = claude(monkeypatch)
    with pytest.raises(ProviderError):
        ask(p)
    assert p.reply is None


def test_a_reply_with_no_block_markers_is_still_kept_as_text(mock, monkeypatch):
    # Some gateways send the text deltas alone.
    events = [e for e in REPLY if e["type"] in ("message_start", "message_delta", "message_stop")]
    events[1:1] = [{"type": "content_block_delta", "delta": {"type": "text_delta", "text": "wait 1\n"}}]
    mock(lambda r: sse(events))
    p = claude(monkeypatch)
    assert ask(p) == "wait 1\n"
    assert p.reply == ({"type": "text", "text": "wait 1\n"},)


def test_a_declined_request_says_so(mock, monkeypatch):
    events = [REPLY[0], {"type": "message_delta", "delta": {"stop_reason": "refusal"}, "usage": {"output_tokens": 0}}]
    mock(lambda r: sse(events + [{"type": "message_stop"}]))
    with pytest.raises(ProviderError, match="declined"):
        ask(claude(monkeypatch))


# ---------------------------------------------------------------- the cache


def test_a_conversation_marks_the_fixed_instructions_and_the_newest_turn_for_the_cache():
    body = build_payload("claude-haiku-5-5", earlier_turns(), (SECOND,), 600, cache=True)
    mark = {"type": "ephemeral"}
    assert body["system"] == [{"type": "text", "text": "sys", "cache_control": mark}]
    assert body["messages"][-1]["content"][-1] == {"type": "text", "text": "screen two", "cache_control": mark}
    marked = [b for m in body["messages"] for b in m["content"] if "cache_control" in b]
    assert len(marked) == 1  # earlier turns are sent as they were, with no mark of their own


def test_a_single_request_is_not_marked():
    body = build_payload("claude-haiku-5-5", earlier_turns(), (SECOND,), 600)
    assert body["system"] == "sys"
    assert not [b for m in body["messages"] for b in m["content"] if "cache_control" in b]


def test_marking_one_request_leaves_the_kept_turns_alone():
    turns = earlier_turns()
    build_payload("claude-haiku-5-5", turns, (SECOND,), 600, cache=True)
    assert turns[2].blocks == (THOUGHT, SAID) and "cache_control" not in SAID


def test_what_the_cache_served_and_stored_is_counted(mock, monkeypatch):
    mock(lambda r: sse(REPLY))
    p = claude(monkeypatch)
    ask(p, cache=True)
    t = p.timing
    assert (t.input_tokens, t.cache_read_tokens, t.cache_write_tokens, t.output_tokens) == (40, 900, 60, 9)
