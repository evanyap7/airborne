"""An approval nobody answers pauses the task; "continue" picks it up.

The question is asked again then: an old one is never taken as a yes.
No TCP, model or OS input: real WebSocket frames against a fake planner.
"""

import asyncio

import pytest

from brain_host import as_brain_host
from freefall.audio.utterance import is_continue
from test_background_recovery import planner
from test_server import DELETE, ack, client, send, until

PAUSED = "Task stopped: a key press needed your approval and nobody answered. Say continue to pick it up again"


async def expire(ws):
    q = await until(ws, "confirm.request")
    await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False, expired=True)


def run(monkeypatch, turns, script):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, turns, seen)

    async def main():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="delete the selected file")
            await script(ws, s)

    asyncio.run(main())
    return seen


def test_an_expired_approval_is_not_a_no_and_the_task_can_go_on(monkeypatch):
    async def script(ws, s):
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await expire(ws)
        assert (await until(ws, "error", code="stopped"))["message"] == PAUSED
        stopped = await until(ws, "task.updated", state="stopped")
        await until(ws, "computer.label.updated", label="Listening")
        await send(ws, "input.text.append", text="Continue.")
        q = await until(ws, "confirm.request")  # asked again, nothing posted before
        await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
        c = (await until(ws, "computer.commands"))["cmds"][0]
        assert c["line"] == DELETE
        await ack(ws, c)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        done = await until(ws, "task.updated", state="done")
        assert done["task_id"] == stopped["task_id"] and done["title"] == "delete the selected file"

    seen = run(monkeypatch, [["click 10 10", DELETE], [DELETE], ['done "deleted"']], script)
    assert "delete the selected file" in seen[1][1]
    assert "paused" in seen[1][1] and "click 10 10 (ok)" in seen[1][1]  # what was already done


def test_a_no_is_final(monkeypatch):
    async def script(ws, s):
        q = await until(ws, "confirm.request")
        await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
        assert (await until(ws, "error", code="stopped"))["message"] == "Task stopped: you said no to a key press"
        assert s.paused is None

    run(monkeypatch, [[DELETE]], script)


def test_another_request_forgets_the_paused_one(monkeypatch):
    async def script(ws, s):
        await expire(ws)
        await until(ws, "task.updated", state="stopped")
        await until(ws, "computer.label.updated", label="Listening")
        assert s.paused is not None
        await send(ws, "input.text.append", text="write a haiku about kites")
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")
        assert s.paused is None

    run(monkeypatch, [[DELETE], ['done "ok"']], script)


@pytest.mark.parametrize(
    "text, yes",
    [
        ("Continue.", True),
        ("okay, go on", True),
        ("resume please", True),
        ("continue the report", False),
        ("yes", False),
    ],
)
def test_only_the_bare_word_continues(text, yes):
    assert is_continue(text) is yes
