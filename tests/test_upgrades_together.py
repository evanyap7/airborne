"""How the upgrades work together: corrections said while a task runs,
routines, coding agent handoffs, instant commands, the never-touch list,
the voice and what a task costs.

One order sorts what the user says or types while a task runs:

  1. a stop word,
  2. an answer to the approval open now (a short yes or no),
  3. the phrases with a meaning of their own: saving the last task as a
     routine, running a saved routine, handing work to a coding agent,
     an instant command,
  4. a correction of the running task.

No model, no network, no OS input: scripted planners and a stand-in app.
"""

import asyncio
import json

import pytest

from brain_host import as_brain_host
from freefall.providers.base import StreamTiming
from freefall.providers.fake import FakeProvider
from freefall.spend import SpendTally
from freefall.telemetry import OutcomeLog
from test_instant import opened
from test_routine_steps import BUTTON, FIELD, SEND
from test_routines import app
from test_server import ack, client, send, until
from test_task_cost import HAIKU, card  # noqa: F401 (card is a fixture)

NEVER_TOUCH = "never_touch: Bank is on the never-touch list in Airborne's Settings, so Airborne does not act in it"


# --------------------------------------------------------------- the order


@pytest.mark.parametrize(
    "text, approval, offer, kind, rest",
    [
        # 1. a stop word, before anything, an open approval included
        ("stop", True, True, "stop", "stop"),
        ("Stop.", False, False, "stop", "Stop."),
        # 2. an open approval: exactly a short yes or no, or an unclear answer
        ("yes", True, False, "yes", "yes"),
        ("no", True, True, "no", "no"),
        ("um maybe", True, False, "unclear", "um maybe"),
        # without one, a yes is words for the task
        ("yes", False, False, "correct", "yes"),
        # 3. the phrases with a meaning of their own
        ("save that as Monday report", False, True, "save", "save that as Monday report"),
        ("save that as Monday report", True, True, "save", "save that as Monday report"),
        ("run weekly report", False, False, "routine", "run weekly report"),
        ("do my weekly report", True, False, "routine", "do my weekly report"),
        ("and then do my weekly report", False, False, "routine", "do my weekly report"),
        (
            "ask Claude Code to fix the failing test in my airborne project",
            False,
            False,
            "handoff",
            "ask Claude Code to fix the failing test in my airborne project",
        ),
        (
            "after that, ask Claude Code to fix the test in my airborne project",
            False,
            False,
            "handoff",
            "ask Claude Code to fix the test in my airborne project",
        ),
        ("scroll down", False, False, "instant", "scroll down"),
        ("switch to Notes", True, False, "instant", "switch to Notes"),
        ("and then scroll down", False, False, "instant", "scroll down"),
        # a new request with nothing special in it still runs after the task
        ("and then make a note that says buy eggs", False, False, "next", "make a note that says buy eggs"),
        # 4. anything else corrects the running task
        ("no, the other one", False, False, "correct", "no, the other one"),
        ("make it bold instead", True, False, "correct", "make it bold instead"),
        # with nothing to save, "save that as" is words for the task too
        ("save it as a PDF", False, False, "correct", "save it as a PDF"),
        # words that change course correct the task, even when they would
        # also be an instant command on their own
        ("open Safari instead", False, False, "correct", "open Safari instead"),
        ("switch to Chrome instead", False, False, "correct", "switch to Chrome instead"),
        ("type hi rather", False, False, "correct", "type hi rather"),
        # an open that points at the screen, not at an app, is about the task
        ("open the second one", False, False, "correct", "open the second one"),
        ("open the other result", False, False, "correct", "open the other result"),
        ("open Spotify", False, False, "instant", "open Spotify"),
    ],
)
def test_words_said_while_a_task_runs_are_sorted_in_one_order(tmp_path, monkeypatch, text, approval, offer, kind, rest):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await client.register()  # "weekly report"
            s = client.session
            s.routine_offer = (1, object(), s.clock.now()) if offer else None
            assert s.sort_words(text, approval_open=approval) == (kind, rest)

    asyncio.run(run())


# ---------------------------------------------- said while a task runs, end to end


async def hold_first_line(client, planner, monkeypatch, request="tidy up my notes"):
    """Start `request` and hold its first line unanswered: the task runs."""
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    client.reply = None
    await client.receive("input.text.append", text=request)
    await asyncio.wait_for(client.blocked.wait(), timeout=4)
    client.blocked.clear()
    return client.commands[-1]


async def let_it_finish(client, held):
    """Answer the held line, wait for the task, then for what was queued."""
    first = client.session.job
    client.reply = {"ok": True}  # the lines after it are answered at once
    await client.receive("computer.command.results", results=[dict(cmd_id=held["cmd_id"], at=0.5, ok=True)])
    await asyncio.wait_for(first, timeout=4)
    if client.session.draining is not None:
        await asyncio.wait_for(client.session.draining, timeout=4)
    if client.session.job is not first:
        await asyncio.wait_for(client.session.job, timeout=4)


def told(planner):
    return [json.dumps([str(m) for m in call["messages"]]) for call in planner.calls]


def test_a_routine_named_mid_task_replays_after_it_and_is_never_a_correction(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await client.register()
            planner = FakeProvider(script=['click 10 10\ndone "tidied"\n'])
            held = await hold_first_line(client, planner, monkeypatch)
            heard = await client.session.steer("and then do my weekly report")
            assert heard["heard"] == "next" and heard["title"] == "do my weekly report"
            await let_it_finish(client, held)
            assert len(planner.calls) == 1  # the replay asked no planner
            assert "Then the user said" not in told(planner)[0]
            assert client.lines == ["click 10 10", 'done "tidied"', 'type #1 "Jev"', "press #2"]
            done = client.data("task.updated")[-1]
            assert done["title"] == "do my weekly report" and done["state"] == "done"

    asyncio.run(run())


def test_an_instant_command_said_mid_task_runs_after_it_with_no_model(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            planner = FakeProvider(script=['click 10 10\ndone "tidied"\n'])
            held = await hold_first_line(client, planner, monkeypatch)
            heard = await client.session.steer("scroll down")
            assert heard["heard"] == "next"
            await let_it_finish(client, held)
            assert len(planner.calls) == 1
            assert client.lines[:2] == ["click 10 10", 'done "tidied"'] and client.lines[2].startswith("scroll ")
            assert client.data("task.updated")[-1]["state"] == "done"

    asyncio.run(run())


def test_a_coding_agent_request_said_mid_task_is_a_handoff_not_a_correction(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            planner = FakeProvider(script=['click 10 10\ndone "tidied"\n'])
            held = await hold_first_line(client, planner, monkeypatch)
            heard = await client.session.steer("ask Claude Code to fix the failing test in my airborne project")
            assert heard["heard"] == "next"
            await client.session.steer("and then scroll down")
            await let_it_finish(client, held)
            assert len(planner.calls) == 1 and "Then the user said" not in told(planner)[0]
            # Handing off is off by default: it says so, and nothing is planned.
            assert any(e["code"] == "handoff" and "off" in e["message"] for e in client.data("error"))
            # What was queued after it still runs once the coding agent's turn ends.
            await asyncio.wait_for(client.session.draining, timeout=4)
            await asyncio.wait_for(client.session.job, timeout=4)
            assert client.lines[-1].startswith("scroll ")
            assert [d["state"] for d in client.data("task.updated")][-1] == "done"

    asyncio.run(run())


def test_a_correction_still_replans_the_running_task(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            planner = FakeProvider(script=['click 10 10\nclick 20 20\ndone "italic"\n', 'done "bold"\n'])
            held = await hold_first_line(client, planner, monkeypatch, "make the title italic")
            heard = await client.session.steer("make it bold instead")
            assert heard["heard"] == "correct"
            await let_it_finish(client, held)
            assert client.lines == ["click 10 10", 'done "bold"']  # never click 20 20 or done "italic"
            assert "Then the user said: make it bold instead" in told(planner)[1]

    asyncio.run(run())


# ------------------------------------------------------------- never touch


def test_a_routine_step_refused_as_never_touch_stops_the_replay_and_asks_no_planner(tmp_path, monkeypatch):
    # In Background a refused line the planner may recover from hands a
    # replay over to it. Not this one: the user keeps that app away.
    async def run():
        async with app(tmp_path, monkeypatch, mode="background") as client:
            await client.register()
            client.reply = dict(ok=False, error=NEVER_TOUCH)
            done = await client.ask("run weekly report")  # app() fails the test if a planner is made
            assert done["state"] == "stopped" and client.lines == ['type #1 "Jev"']
            assert any("never-touch" in n for n in done["notes"])

    asyncio.run(run())


def test_an_instant_open_refused_as_never_touch_is_not_handed_to_the_planner(monkeypatch):
    seen, events, last, _ = opened(monkeypatch, "Switch to Bank", NEVER_TOUCH)
    assert seen == [] and last["state"] == "stopped"
    assert any(kind == "error" and "never-touch" in d["message"] for kind, d in events)


# -------------------------------------------------------------------- cost


def tokens(turns):
    class Planner(FakeProvider):
        n = 0

        async def stream(self, messages, *a, **kw):
            lines, (tin, tout) = turns[Planner.n]
            Planner.n += 1
            self.calls.append(dict(messages=messages))
            self.timing = StreamTiming(input_tokens=tin, output_tokens=tout)
            for line in lines:
                yield line + "\n"

    return Planner


def test_a_task_corrected_part_way_costs_every_turn_it_ran(monkeypatch, tmp_path, card):  # noqa: F811
    as_brain_host(monkeypatch, "macos")
    turns = [
        (["click 10 10", "click 20 20", 'done "italic"'], (1000, 100)),
        (["click 50 50"], (500, 50)),
        (['done "bold"'], (200, 20)),
    ]
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: tokens(turns)())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")
    log = tmp_path / "outcomes.jsonl"

    async def main():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = HAIKU
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            s.outcomes = OutcomeLog(log, s.id)
            await send(ws, "input.text.append", text="make the title italic")
            first = (await until(ws, "computer.commands"))["cmds"][0]
            await send(ws, "input.text.append", text="make it bold instead")
            await until(ws, "computer.label.updated", detail="Changing course")
            await ack(ws, first)
            async with asyncio.timeout(5):
                while True:
                    event = json.loads(await ws.recv())
                    if event["type"] == "computer.commands":
                        for c in event["data"]["cmds"]:
                            await ack(ws, c)
                    elif event["type"] == "task.updated" and event["data"]["state"] in ("done", "stopped"):
                        return event["data"], len(s.tasks.list())

    done, tasks = asyncio.run(main())
    assert done["state"] == "done" and tasks == 1  # corrected, not a second task
    assert (done["cost"]["tokens_in"], done["cost"]["tokens_out"]) == (1700, 170)
    rows = [json.loads(line) for line in log.read_text().splitlines()]
    assert done["cost"]["usd"] == pytest.approx(card.measure(rows)["usd"]) and done["cost"]["usd"] > 0
    assert done["today"]["tasks"] == 1 and done["today"]["usd"] == pytest.approx(done["cost"]["usd"])


def test_a_routine_replay_costs_nothing_and_leaves_today_alone(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await client.register()
            s = client.session
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            client.after = lambda c: c.frame(dict(BUTTON, n=8))
            done = await client.ask("run weekly report")
            assert done["state"] == "done" and client.lines == ['type #1 "Jev"', "press #8"]
            assert "cost" not in done and "today" not in done
            assert s.spend_tally.today()["tasks"] == 0 and not s.costs

    asyncio.run(run())


def test_a_replay_handed_to_the_planner_costs_the_planners_turns(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch, mode="background") as client:
            await client.register()
            s = client.session
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            planner = tokens([(['done "searched"'], (300, 30))])()
            monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
            monkeypatch.setattr(s.cfg, "provider", HAIKU)
            monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")
            client.reply = dict(ok=False, error="stale_target")  # the replay hands over

            def keep_frames(c):
                c.frame(FIELD, BUTTON, SEND)
                return keep_frames

            client.after = keep_frames
            done = await client.ask("run weekly report")
            assert done["state"] == "done" and len(planner.calls) == 1
            assert (done["cost"]["tokens_in"], done["cost"]["tokens_out"]) == (300, 30)
            assert done["today"]["tasks"] == 1

    asyncio.run(run())
