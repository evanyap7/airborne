"""Never-touch apps: the Mac client refuses every line aimed at an app the
user put on the never-touch list (Settings > Privacy), with the error code
`never_touch`. The planner is told why, in plain words, and told not to try
that app again; it is never handed the app's name. In Drive mode, or when it
keeps trying, the task stops with a reason the user can read.

No TCP, model or OS input: real WebSocket frames against a fake planner.
"""

import asyncio

from freefall.commands import parse_line
from freefall.server.dispatch import RECOVERY_HINTS, REFUSED_BECAUSE, recoverable, stop_reason
from freefall.server.session import Session

from brain_host import as_brain_host
from test_background_recovery import planner, refuse
from test_server import ack, client, send, until

# What the Mac client sends (app/Sources/FreefallCore/NeverTouch.swift).
REFUSAL = "never_touch: Bank is on the never-touch list in Airborne's Settings, so Airborne does not act in it"


def test_a_never_touch_refusal_has_a_plain_reason_and_says_not_to_try_again():
    hint = recoverable(REFUSAL, "background")
    assert hint == RECOVERY_HINTS["never_touch"]
    assert "never-touch list" in hint and "not try" in hint and "say" in hint
    assert recoverable(REFUSAL, "dry-run") == hint
    assert recoverable(REFUSAL, "drive") is None  # Drive stops at once
    why = stop_reason(parse_line("click 10 10", width=100, height=100), REFUSAL)
    assert why == "a click was refused because " + REFUSED_BECAUSE["never_touch"]
    assert "never-touch list" in why and "Bank" not in why
    assert "never-touch list" in Session.INSTANT_ERRORS["never_touch"]


def test_the_planner_is_told_why_without_the_apps_name_and_can_tell_the_user(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    said = 'say "Bank is on your never-touch list, so please do that part yourself"'
    planner(monkeypatch, [["click 10 10"], [said]], seen)

    async def run():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="pay the electricity bill in my bank app")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            assert first["line"] == "click 10 10"
            await refuse(ws, first, REFUSAL)
            second = (await until(ws, "computer.commands"))["cmds"][0]
            assert second["line"].startswith("say ")
            await ack(ws, second)

    asyncio.run(run())
    feedback = seen[1][1]
    assert "click 10 10 did not run (never_touch)" in feedback
    assert RECOVERY_HINTS["never_touch"] in feedback
    assert "Bank" not in feedback.split("did not run (never_touch)")[1].split("\n")[0]


def test_in_drive_mode_the_task_stops_with_the_reason(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    seen = []
    planner(monkeypatch, [["click 10 10"], ['done "never"']], seen)

    async def run():
        async with client("drive", platform="macos", drive_consent=True) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="pay the electricity bill in my bank app")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await refuse(ws, first, REFUSAL)
            stopped = await until(ws, "task.updated", state="stopped")
            return stopped

    stopped = asyncio.run(run())
    assert len(seen) == 1  # no second turn
    assert REFUSED_BECAUSE["never_touch"] in str(stopped)
