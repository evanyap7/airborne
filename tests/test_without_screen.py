"""A request made while the app sends no screen.

A question that needs no screen is answered at once. Anything else waits for
the picture to come back and then runs, without being asked again. Nothing is
ever planned on an old picture.

Synthetic frames and a fake planner: no capture, model or OS input.
"""

import asyncio

import pytest

from brain_host import as_brain_host
from freefall.brain.prompt import BLIND_PROMPT
from freefall.providers.fake import FakeProvider
from freefall.server import dispatch, session
from test_frame_hold_recovery import clear, hold
from test_server import ack, client, frame, send, until


@pytest.fixture(autouse=True)
def quick(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")  # stand-in planner: no real key
    monkeypatch.setattr(dispatch, "BLIND_AFTER_S", 0.05, raising=False)


def planner(monkeypatch, blind, turns):
    """Answers `blind` without pictures, `turns` in order with them; returns what it was sent."""
    calls = []

    class Planner(FakeProvider):
        async def stream(self, messages, images=(), **kw):
            calls.append((messages[0].content, messages[-1].content, len(images)))
            if not images:
                if isinstance(blind, Exception):
                    raise blind
                yield blind
                return
            for line in turns.pop(0):
                yield line + "\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    return calls


def test_a_question_is_answered_while_the_screen_is_away(monkeypatch):
    calls = planner(monkeypatch, 'say "Canberra."\ndone "Canberra"', [])

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await hold(ws, s)
            await send(ws, "input.text.append", text="what is the capital of Australia")
            assert (await until(ws, "say"))["text"] == "Canberra."
            await until(ws, "task.updated", state="done")
            assert s.frames_held is not None  # it never needed the screen

    asyncio.run(run())
    (system, context, images) = calls[0]
    assert len(calls) == 1 and images == 0 and system.startswith(BLIND_PROMPT)
    assert "what is the capital of Australia" in context


@pytest.mark.parametrize(
    "blind",
    [
        "needs_screen",
        'open "Safari"',  # only words are taken from a reply that saw nothing
        'say "Opening it."\nopen "Safari"',
        "I cannot see the screen.",
        "",
        RuntimeError("model down"),
    ],
)
def test_anything_else_waits_for_the_screen_and_then_runs(monkeypatch, blind):
    calls = planner(monkeypatch, blind, [['open "Safari"'], ['done "opened Safari"']])

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await hold(ws, s)
            await send(ws, "input.text.append", text="open Safari and look up kites")
            async with asyncio.timeout(3):
                while not calls:
                    await asyncio.sleep(0.005)
            await clear(ws, s)
            await ws.send(frame(18))
            c = (await until(ws, "computer.commands"))["cmds"][0]
            assert c["line"] == 'open "Safari"'
            await ack(ws, c)
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert [n > 0 for _, _, n in calls] == [False, True, True]


def test_a_short_gap_costs_no_extra_model_call(monkeypatch):
    monkeypatch.setattr(dispatch, "BLIND_AFTER_S", 2)
    calls = planner(monkeypatch, "needs_screen", [['done "ok"']])

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await hold(ws, s)
            await send(ws, "input.text.append", text="open Safari and look up kites")
            await clear(ws, s)
            await ws.send(frame(18))
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert len(calls) == 1 and calls[0][2] > 0


@pytest.mark.parametrize("blind, state", [('say "Four."', "done"), ("needs_screen", "stopped")])
def test_a_screen_that_went_away_without_a_word(monkeypatch, blind, state):
    monkeypatch.setattr(session, "FRESH_WAIT_S", 0.05, raising=False)
    calls = planner(monkeypatch, blind, [])

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.fresh_after = s.clock.now()  # as after a stop: only a newer picture counts
            await send(ws, "input.text.append", text="what is two plus two")
            if state == "stopped":
                message = (await until(ws, "error", code="error"))["message"]
                assert (
                    message.startswith("Task failed: no new picture of the screen came") and "ValueError" not in message
                )
            await until(ws, "task.updated", state=state)

    asyncio.run(run())
    assert [n for _, _, n in calls] == [0]
