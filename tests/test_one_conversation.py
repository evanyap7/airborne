"""A planner that keeps a conversation is sent the earlier turns of the task
with each request, so it can see what it already tried. The turns go back
exactly as they were and only ever grow at the end: Claude's current models
check that, and the provider's cache needs it."""

import asyncio
import json

import pytest

from freefall.brain import loop
from freefall.config import Config
from freefall.providers import get_provider
from freefall.providers.base import ProviderError
from freefall.providers.fake import FakeProvider
import test_providers
from test_brain import FakeDecider, _live
from test_providers import sse

mock = test_providers.mock  # the fixture that answers HTTP requests in memory

STEPS = ["click 100 200\n", "click 300 400\n", 'done "opened"\n']


class Talker(FakeProvider):
    """A scripted planner that keeps a conversation, as the Claude provider does."""

    keeps_conversation = True

    def __init__(self, *a, finishes=True, **kw):
        super().__init__(*a, **kw)
        self.finishes = finishes
        self.reply = None
        self.cached = []
        self.before = lambda n: None  # called with the request's number before it is answered

    async def stream(self, messages, *, cache=False, **kw):
        self.before(len(self.calls) + 1)
        self.cached.append(cache)
        self.reply = None
        text = ""
        async for piece in super().stream(messages, **kw):
            text += piece
            yield piece
        if self.finishes:
            thought = {"type": "thinking", "thinking": "", "signature": f"sig-{len(self.calls)}"}
            self.reply = (thought, {"type": "text", "text": text})


def brain_for(provider, steps=STEPS, **cfg):
    done_is_believed = FakeDecider({"risk": 0, "step_done": 0.9})
    brain, _, _, _ = _live(steps, decider=done_is_believed, early_done_threshold=None, **cfg)
    brain.provider = provider
    return brain


def run(provider, task="open the video", **cfg):
    brain = brain_for(provider, **cfg)
    result = asyncio.run(brain.run(task))
    return brain, result


def sent(provider, n):
    return provider.calls[n - 1]["messages"]


def test_the_second_request_carries_the_first_turn():
    p = Talker(script=STEPS)
    _, result = run(p)
    assert result.status == "done" and len(p.calls) == 3
    first, second = sent(p, 1), sent(p, 2)
    assert [m.role for m in first] == ["system", "user"]
    assert [m.role for m in second] == ["system", "user", "assistant", "user"]
    assert second[1].content == first[1].content and len(second[1].images) == 1
    assert second[2].content == "click 100 200\n"
    thought = {"type": "thinking", "thinking": "", "signature": "sig-1"}
    assert second[2].blocks == (thought, {"type": "text", "text": "click 100 200\n"})
    assert "Turn 2 of" in second[3].content


def test_the_newest_screen_is_named_as_the_one_to_act_on():
    # Element numbers and coordinates in an earlier turn are for a screen
    # that has since changed.
    p = Talker(script=STEPS)
    run(p)
    assert "earlier" not in sent(p, 1)[1].content.lower()
    assert sent(p, 2)[3].content.startswith(loop.EARLIER_TURNS_NOTE)
    assert sent(p, 3)[1].content == sent(p, 1)[1].content  # the kept turn is not given the note afterwards


def test_earlier_turns_are_never_rewritten_only_added_to():
    p = Talker(script=STEPS)
    run(p)
    for n in (2, 3):
        before, now = sent(p, n - 1), sent(p, n)
        kept = now[: len(before)]
        assert [(m.role, m.content) for m in kept] == [(m.role, m.content) for m in before]
        assert len(now) == len(before) + 2  # the reply, and the new screen


def test_each_request_of_the_conversation_asks_for_the_cache():
    p = Talker(script=STEPS)
    run(p)
    assert p.cached == [True, True, True]


def test_a_planner_that_keeps_no_conversation_gets_one_screen_at_a_time():
    p = FakeProvider(script=STEPS, chunk=5)
    run(p)
    assert all([m.role for m in call["messages"]] == ["system", "user"] for call in p.calls)


def test_a_new_task_starts_a_new_conversation():
    p = Talker(script=STEPS + STEPS)
    brain, _ = run(p)
    asyncio.run(brain.run("open the other video"))
    assert [m.role for m in sent(p, 4)] == ["system", "user"]
    assert "open the other video" in sent(p, 4)[1].content


def test_a_reply_that_was_cut_short_is_kept_as_its_text():
    p = Talker(script=STEPS, finishes=False)
    run(p)
    reply = sent(p, 2)[2]
    assert reply.content == "click 100 200\n" and reply.blocks is None


def test_kept_blocks_that_are_not_the_words_that_were_read_go_back_as_text():
    # The blocks carry a signature for one exact reply: sent back with another
    # turn's words they would be refused, so the words alone are kept.
    class Muddled(Talker):
        async def stream(self, messages, **kw):
            async for piece in super().stream(messages, **kw):
                yield piece
            self.reply = ({"type": "text", "text": "some other reply\n"},)

    p = Muddled(script=STEPS)
    run(p)
    reply = sent(p, 2)[2]
    assert reply.content == "click 100 200\n" and reply.blocks is None


def test_changed_instructions_start_the_conversation_again():
    # The fixed instructions come first in every request: sending earlier
    # turns after different ones would rewrite what those turns followed.
    p = Talker(script=STEPS)
    brain = brain_for(p)
    # The setting changes while the first request is being answered, so the second is built under it.
    p.before = lambda n: setattr(brain.cfg, "language", "fr") if n == 1 else None
    asyncio.run(brain.run("open the video"))
    assert [m.role for m in sent(p, 2)] == ["system", "user"]
    assert sent(p, 2)[0].content != sent(p, 1)[0].content
    assert [m.role for m in sent(p, 3)] == ["system", "user", "assistant", "user"]


def test_a_long_task_starts_again_instead_of_dropping_turns_from_the_middle(monkeypatch):
    monkeypatch.setattr(loop, "CONVO_TURNS", 2)
    steps = [f"click {100 + 10 * i} 200\n" for i in range(4)] + ['done "ok"\n']
    p = Talker(script=steps)
    brain = brain_for(p, steps)
    asyncio.run(brain.run("click along"))
    assert [len(sent(p, n)) for n in (1, 2, 3, 4)] == [2, 4, 6, 2]


def test_a_request_that_failed_leaves_no_turn_behind(monkeypatch):
    monkeypatch.setattr(loop, "blip_delay", lambda exc: 0.0)

    class Blips(Talker):
        async def stream(self, messages, **kw):
            if len(self.calls) == 1 and not getattr(self, "blipped", False):
                self.blipped = True
                self.calls.append({"messages": messages, "images": 0})
                raise ProviderError("overloaded", status=529)
                yield ""  # pragma: no cover
            async for piece in super().stream(messages, **kw):
                yield piece

    p = Blips(script=STEPS)
    _, result = run(p)
    assert result.status == "done"
    # Request 2 failed; request 3 is the same turn again, with the same one earlier turn.
    assert [len(c["messages"]) for c in p.calls[:3]] == [2, 4, 4]


@pytest.mark.parametrize("words", ["", "   \n"])
def test_an_empty_reply_is_not_kept(words):
    p = Talker(script=[words, 'done "ok"\n'])
    brain = brain_for(p)
    asyncio.run(brain.run("open the video"))
    for call in p.calls:
        assert all(m.content.strip() for m in call["messages"] if m.role == "assistant")


# ------------------------------------------------------- an empty reply
#
# With its own earlier turns in front of it, Claude can end a reply without
# a word, as if there were nothing left to say. Nothing of that turn ran.


def test_an_empty_reply_after_earlier_turns_is_asked_for_once_more():
    p = Talker(script=["click 100 200\n", "", 'done "opened"\n'])
    _, result = run(p)
    assert result.status == "done" and len(p.calls) == 3
    # The empty turn left nothing behind: the same one earlier turn, and a word about it.
    assert [m.role for m in sent(p, 3)] == ["system", "user", "assistant", "user"]
    assert "Your last reply was empty" in sent(p, 3)[3].content
    assert "Your last reply was empty" not in sent(p, 2)[3].content


def test_a_second_empty_reply_ends_the_task():
    p = Talker(script=["click 100 200\n", "", ""])
    _, result = run(p)
    assert result.status == "error" and len(p.calls) == 3
    assert result.error == "the planner returned no text" and result.failed_model == p.name


def test_an_empty_first_reply_still_ends_the_task_at_once():
    p = Talker(script=["", 'done "never"\n'])
    _, result = run(p)
    assert result.status == "error" and len(p.calls) == 1


# ------------------------------------------- the brain and Claude together


def said_by_claude(text, signature):
    return [
        {"type": "message_start", "message": {"usage": {"input_tokens": 40}}},
        {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}},
        {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": signature}},
        {"type": "content_block_stop", "index": 0},
        {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}},
        {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": text}},
        {"type": "content_block_stop", "index": 1},
        {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 9}},
        {"type": "message_stop"},
    ]


def unmarked(blocks):
    return [{k: v for k, v in b.items() if k != "cache_control"} for b in blocks]


def test_claude_gets_its_first_turn_back_unchanged_with_the_second_screen(mock, monkeypatch):
    replies = [said_by_claude("click 100 200\n", "sig-1"), said_by_claude('done "opened"\n', "sig-2")]
    seen = mock(lambda r: sse(replies[min(len(seen), len(replies)) - 1]))
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k")
    brain = brain_for(get_provider("anthropic:claude-haiku-5-5", Config()))
    result = asyncio.run(brain.run("open the video"))
    assert result.status == "done" and len(seen) == 2
    first, second = (json.loads(r.content) for r in seen)
    assert [m["role"] for m in second["messages"]] == ["user", "assistant", "user"]
    # The first screen and its words, byte for byte, then the reply with its thinking block.
    assert second["messages"][0]["content"] == unmarked(first["messages"][0]["content"])
    assert second["messages"][1]["content"] == [
        {"type": "thinking", "thinking": "", "signature": "sig-1"},
        {"type": "text", "text": "click 100 200\n"},
    ]
    assert second["system"] == first["system"]
    # Two marks: the fixed instructions, and the end of the newest turn.
    marks = [b for m in second["messages"] for b in m["content"] if "cache_control" in b]
    assert marks == [second["messages"][-1]["content"][-1]] and "cache_control" in second["system"][0]


def test_an_empty_reply_from_claude_says_how_it_ended(mock, monkeypatch):
    only_thought = [e for e in said_by_claude("", "sig-2") if e.get("index") != 1]
    replies = [said_by_claude("click 100 200\n", "sig-1"), only_thought, only_thought]
    seen = mock(lambda r: sse(replies[min(len(seen), len(replies)) - 1]))
    monkeypatch.setenv("ANTHROPIC_API_KEY", "k")
    brain = brain_for(get_provider("anthropic:claude-haiku-5-5", Config()))
    result = asyncio.run(brain.run("open the video"))
    assert result.status == "error" and len(seen) == 3
    assert result.error == "the planner returned no text (the model stopped with end_turn)"
