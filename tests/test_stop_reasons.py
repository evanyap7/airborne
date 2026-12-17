"""A task that stops on a refused line names the reason, in plain words.

It used to end with "command failed or denied" whatever happened: a no, an
approval nobody answered, a safety rule and a client refusal all read the same.
The reason never quotes typed text or the name of something on screen: it goes
to History and brain.log.

No TCP, model or OS input: real WebSocket frames against a fake planner.
"""

import asyncio

import pytest

from brain_host import as_brain_host
from freefall.commands import MUTATING
from freefall.server import dispatch
from freefall.server.dispatch import ACTION_WORDS
from test_background_recovery import planner, refuse
from test_server import DELETE, client, send, until


def stopped_with(monkeypatch, lines, script, mode="background"):
    """Run one task to its stop; return the message the user sees."""
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, [lines], [])

    async def run():
        async with client(mode, platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="tidy my desk")
            await script(ws)
            return (await until(ws, "error", code="stopped"))["message"]

    return asyncio.run(run())


def test_a_no_is_named(monkeypatch):
    async def script(ws):
        q = await until(ws, "confirm.request")
        await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)

    assert stopped_with(monkeypatch, [DELETE], script) == "Task stopped: you said no to a key press"


def test_an_unanswered_approval_is_not_a_no(monkeypatch):
    monkeypatch.setattr(dispatch, "CONFIRM_WAIT_S", 0.05, raising=False)

    async def script(ws):
        await until(ws, "confirm.request")

    assert stopped_with(monkeypatch, [DELETE], script) == (
        "Task stopped: a key press needed your approval and nobody answered. Say continue to pick it up again"
    )


def test_a_safety_rule_is_named_without_the_typed_text(monkeypatch):
    async def script(ws):
        pass

    message = stopped_with(monkeypatch, ['type "sudo rm -rf /"'], script)
    assert message == "Task stopped: a safety rule blocked typing (dangerous shell text)"


@pytest.mark.parametrize(
    "error, message",
    [
        ("target_changed", "Task stopped: a click was refused because the app changed while it ran"),
        ("open_failed", "Task stopped: a click was refused because the app or folder did not open"),
        ("something new: 'my secret'", "Task stopped: the app refused a click (something new)"),
        ("Weird <b>my secret</b>", "Task stopped: the app refused a click"),
    ],
)
def test_a_client_refusal_is_named(monkeypatch, error, message):
    async def script(ws):
        await refuse(ws, (await until(ws, "computer.commands"))["cmds"][0], error)

    assert stopped_with(monkeypatch, ["click 10 10"], script) == message


def test_every_acting_verb_has_words():
    assert MUTATING <= set(ACTION_WORDS)
