"""Talking to a running task: a correction replans it, a new request runs
after it, and a spoken yes or no answers its approval.

Real WebSocket frames against a scripted planner and fake speech-to-text: no
model, no network, no OS input.
"""

import asyncio

import pytest

from brain_host import as_brain_host
from freefall.server import session as session_mod
from freefall.server.session import HEADER
from test_background_recovery import planner
from test_server import DELETE, ack, client, send, until

SPEECH = b"\x00\x10\x00\xf0" * 48000  # 4 s, loud: the fake speech-to-text hears every word


async def talk(ws, s, said, *, first=None):
    """One push to talk the fake speech-to-text hears as `said`. `first`: a
    coroutine run after the first sound reached the brain, before release."""
    s.cfg.stt = f"fake:{said}"
    await ws.send(HEADER.pack(2, 0, 1) + SPEECH)
    if first is not None:
        await first
    await send(ws, "input.audio.end")


async def no_commands(ws, seconds=0.3):
    """Nothing is sent to the client for a while (until() fails on a command)."""
    with pytest.raises(TimeoutError):
        async with asyncio.timeout(seconds):
            await until(ws, "never.sent")


def run(monkeypatch, turns, script, mode="background", seen_s=0.0, **create):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, turns, seen)
    monkeypatch.setattr(session_mod, "APPROVAL_SEEN_S", seen_s)

    async def main():
        async with client(mode, platform="macos", **create) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await script(ws, s)

    asyncio.run(main())
    return seen


def test_a_typed_correction_replans_and_no_line_of_the_old_plan_runs(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="make the title italic")
        first = (await until(ws, "computer.commands"))["cmds"][0]
        assert first["line"] == "click 10 10"
        await send(ws, "input.text.append", text="make it bold instead")
        await until(ws, "computer.label.updated", label="Thinking", detail="Changing course")
        await ack(ws, first)  # it was already on its way: it ran, and stays done
        nxt = (await until(ws, "computer.commands"))["cmds"][0]
        assert nxt["line"] == "click 50 50"  # never click 20 20 or the old done
        await ack(ws, nxt)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        done = await until(ws, "task.updated", state="done")
        assert done["title"] == "make the title italic" and len(s.tasks.list()) == 1

    seen = run(
        monkeypatch,
        [["click 10 10", "click 20 20", 'done "italic"'], ["click 50 50"], ['done "bold"']],
        script,
    )
    told = seen[1][1]
    assert "Task: make the title italic\nThen the user said: make it bold instead" in told
    assert "click 10 10 (ok)" in told and "click 20 20 (skipped: the user changed the request)" in told


def test_a_spoken_correction_replans_the_same_way(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="play the first video")
        first = (await until(ws, "computer.commands"))["cmds"][0]
        await talk(ws, s, "no, the other one")
        await until(ws, "computer.label.updated", detail="Changing course")
        await ack(ws, first)
        nxt = (await until(ws, "computer.commands"))["cmds"][0]
        assert nxt["line"] == "click 50 50"
        await ack(ws, nxt)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")

    seen = run(monkeypatch, [["click 10 10", "click 20 20"], ["click 50 50"], ['done "ok"']], script)
    assert "Then the user said: no, the other one" in seen[1][1]


def test_a_new_request_joins_the_list_and_runs_after_the_task(monkeypatch):
    async def script(ws, s):
        await send(ws, "memory.set", text="Stated preferences: I use Safari")
        await send(ws, "input.text.append", text="find the newest email from Sam")
        first = (await until(ws, "computer.commands"))["cmds"][0]
        await send(ws, "input.text.append", text="and then make a note that says buy eggs")
        queued = await until(ws, "task.updated", state="queued")
        assert queued["title"] == "make a note that says buy eggs" and queued["origin"] == "user"
        await until(ws, "computer.label.updated", detail="Will do that next")
        await ack(ws, first)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done", title="find the newest email from Sam")
        await until(ws, "task.updated", state="active", task_id=queued["task_id"])
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done", task_id=queued["task_id"])

    seen = run(
        monkeypatch,
        [['open "Notes"'], ['done "opened Notes"'], ['click 30 30'], ['done "noted"']],
        script,
    )
    assert "Then the user said" not in seen[1][1]  # not a correction of the first task
    assert "Task: make a note that says buy eggs" in seen[2][1]
    assert "while the task before it ran" in seen[2][1] and "find the newest email from Sam" in seen[2][1]


def test_with_memory_off_a_queued_request_is_not_told_the_task_before_it(monkeypatch):
    # Memory off keeps earlier tasks from the model: the one it was said
    # during too, its request and the model's summary of what it saw.
    async def script(ws, s):
        assert not s.memory
        await send(ws, "input.text.append", text="find the newest email from Sam")
        first = (await until(ws, "computer.commands"))["cmds"][0]
        await send(ws, "input.text.append", text="and then make a note that says buy eggs")
        queued = await until(ws, "task.updated", state="queued")
        await ack(ws, first)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="active", task_id=queued["task_id"])
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done", task_id=queued["task_id"])

    seen = run(
        monkeypatch,
        [['open "Notes"'], ['done "found the email about the Q3 budget"'], ['click 30 30'], ['done "noted"']],
        script,
    )
    assert "Task: make a note that says buy eggs" in seen[2][1]
    assert "newest email from Sam" not in seen[2][1] and "Q3 budget" not in seen[2][1]


def test_a_stop_drops_what_was_queued(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="find the newest email from Sam")
        await until(ws, "computer.commands")
        await send(ws, "input.text.append", text="also open Mail")
        queued = await until(ws, "task.updated", state="queued")
        await talk(ws, s, "stop")
        await until(ws, "computer.label.updated", label="Paused")
        await until(ws, "task.updated", state="stopped", task_id=queued["task_id"])
        assert not s.queued and not s.turn_busy()

    run(monkeypatch, [['open "Notes"'], ['done "ok"']], script)


def test_a_spoken_yes_completes_an_approval_gated_step(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="delete the selected file")
        await until(ws, "confirm.request")
        await talk(ws, s, "Yes.")
        c = (await until(ws, "computer.commands"))["cmds"][0]
        assert c["line"] == DELETE
        await ack(ws, c)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")

    run(monkeypatch, [[DELETE], ['done "deleted"']], script)


def test_a_spoken_no_stops_an_approval_gated_step(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="delete the selected file")
        await until(ws, "confirm.request")
        await talk(ws, s, "no")
        error = await until(ws, "error", code="stopped")
        assert error["message"] == "Task stopped: you said no to a key press"
        await until(ws, "task.updated", state="stopped")
        assert s.paused is None  # a no is final, never paused for "continue"

    run(monkeypatch, [[DELETE], ['done "deleted"']], script)


def test_a_typed_yes_answers_too(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="delete the selected file")
        await until(ws, "confirm.request")
        await send(ws, "input.text.append", text="go ahead")
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")

    run(monkeypatch, [[DELETE], ['done "deleted"']], script)


def test_a_yes_never_answers_an_approval_that_opened_after_the_user_began(monkeypatch):
    async def script(ws, s):
        async def asked():
            await until(ws, "confirm.request")  # opens while the user is already speaking

        await send(ws, "input.text.append", text="delete the selected file")
        await talk(ws, s, "yes", first=asked())
        await until(ws, "computer.label.updated", label="Waiting for you", detail="Say yes or no again")
        await no_commands(ws)
        assert s.approval is not None  # still open: the user can answer it now
        await talk(ws, s, "yes")  # began while it was open
        c = (await until(ws, "computer.commands"))["cmds"][0]
        assert c["line"] == DELETE
        await ack(ws, c)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")

    run(monkeypatch, [[DELETE], ['done "deleted"']], script)


def test_a_yes_to_an_approval_that_only_just_appeared_is_not_taken(monkeypatch):
    # The user cannot have seen it yet: the same rule as the pill's own settle time.
    async def script(ws, s):
        await send(ws, "input.text.append", text="delete the selected file")
        await until(ws, "confirm.request")
        await send(ws, "input.text.append", text="yes")
        await until(ws, "computer.label.updated", detail="Say yes or no again")
        assert s.approval is not None

    run(monkeypatch, [[DELETE]], script, seen_s=30)


def test_a_spoken_yes_waits_at_least_as_long_as_a_click_on_the_pill():
    # The brain times a spoken yes from the first sound it receives, after
    # the microphone has started, so it never takes less than the pill does.
    import re
    from pathlib import Path

    swift = (Path(__file__).resolve().parents[1] / "app/Sources/FreefallClient/UI/BuddyModel.swift").read_text()
    settle = float(re.search(r"static let approveSettle = ([\d.]+)", swift).group(1))
    assert session_mod.APPROVAL_SEEN_S >= settle


@pytest.mark.parametrize("said", ["maybe", "yes no", "um okay"])
def test_an_unclear_answer_leaves_the_approval_open(monkeypatch, said):
    async def script(ws, s):
        await send(ws, "input.text.append", text="delete the selected file")
        q = await until(ws, "confirm.request")
        await talk(ws, s, said)
        await until(ws, "computer.label.updated", label="Waiting for you", detail="Say yes or no")
        await no_commands(ws)
        await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)  # the pill still answers
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")

    run(monkeypatch, [[DELETE], ['done "deleted"']], script)


def test_a_correction_closes_the_open_approval_and_its_line_never_runs(monkeypatch):
    async def script(ws, s):
        await send(ws, "input.text.append", text="delete the selected file")
        first = await until(ws, "confirm.request")
        await talk(ws, s, "no, delete the other file")
        await until(ws, "computer.label.updated", label="Thinking", detail="Changing course")
        assert s.approval is None or s.approval[0] != first["confirm_id"]
        nxt = (await until(ws, "computer.commands"))["cmds"][0]
        assert nxt["line"] == "click 50 50"  # the first plan's delete was dropped, not run
        await ack(ws, nxt)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")
        assert s.paused is None

    seen = run(monkeypatch, [[DELETE], ["click 50 50"], ['done "deleted the other"']], script)
    assert f"{DELETE} (skipped: the user changed the request)" in seen[1][1]


def test_with_approvals_off_a_correction_still_replans_and_a_yes_is_only_words(monkeypatch):
    async def script(ws, s):
        assert s.confirmations is False
        await send(ws, "input.text.append", text="delete the selected file")
        c = (await until(ws, "computer.commands"))["cmds"][0]
        assert c["line"] == DELETE  # nothing asked first
        await talk(ws, s, "yes")  # no approval to answer: told to the planner like any change
        await until(ws, "computer.label.updated", detail="Changing course")
        await ack(ws, c)
        nxt = (await until(ws, "computer.commands"))["cmds"][0]
        assert nxt["line"] == "click 50 50"
        await ack(ws, nxt)
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await until(ws, "task.updated", state="done")

    seen = run(
        monkeypatch,
        [[DELETE, "click 20 20"], ["click 50 50"], ['done "ok"']],
        script,
        confirmations=False,
    )
    assert "Then the user said: yes" in seen[1][1] and "click 20 20 (skipped" in seen[1][1]


def test_the_control_socket_can_correct_but_never_approve(monkeypatch):
    async def script(ws, s):
        with pytest.raises(ValueError, match="no task is running"):
            await s.call("steer", text="make it bold")
        await send(ws, "input.text.append", text="delete the selected file")
        await until(ws, "confirm.request")
        with pytest.raises(ValueError, match="approvals are answered in the app"):
            await s.call("steer", text="yes")
        assert s.approval is not None
        heard = await s.call("steer", text="delete the other file")
        assert heard["heard"] == "correct"
        await until(ws, "computer.label.updated", detail="Changing course")

    run(monkeypatch, [[DELETE], ["click 50 50"]], script)
