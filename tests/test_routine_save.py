"""Routines the user makes by doing: save the task that just finished by
saying "save that as <name>", then "do my <name>" or "run <name>" replays it
through the safety gate. The app owns the file; the brain only asks it to
save (task.updated save_as) and replays what the app supplies (routines.set).
"""

import asyncio

import pytest

from freefall.providers.fake import FakeProvider
from freefall.server import routines
from test_routine_steps import BUTTON, FIELD, SEND
from test_routines import app

RESULTS = dict(BUTTON, n=4, title="Results", y=40)


async def record(client, monkeypatch, script, request):
    planner = FakeProvider(script=[script])
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    done = await client.ask(request)
    assert done["state"] == "done" and done["routine"], done
    return done, planner


async def say(client, text):
    """Typed or spoken text that starts no task (no job is awaited)."""
    before = len(client.events)
    await client.receive("input.text.append", text=text)
    return client.events[before:]


async def supply(client):
    """What the app does with a save_as: store it, then supply the whole list."""
    saved = [d for d in client.data("task.updated") if "save_as" in d]
    rows = {d["save_as"]: d["routine"] for d in saved}
    await client.receive("routines.set", routines=[dict(name=n, plan=p) for n, p in rows.items()])


@pytest.mark.parametrize(
    "text, name",
    [
        ("save that as Monday report", "Monday report"),
        ("Save this as Monday report.", "Monday report"),
        ("save it as a routine called Monday report", "Monday report"),
        ("save that routine as 'Monday report'", "Monday report"),
        ("save that as   Monday   report  ", "Monday report"),
    ],
)
def test_save_name_reads_the_name_the_user_gave(text, name):
    assert routines.save_name(text) == name


@pytest.mark.parametrize(
    "text",
    ["save the file", "save that", "save that as", "save that as .", "save as draft please" + "x" * 80, "open safari"],
)
def test_save_name_is_none_for_anything_else(text):
    assert routines.save_name(text) is None


def test_do_my_and_run_both_name_a_saved_routine():
    plan = routines.catalog(
        dict(
            routines=[
                dict(name="Monday report", plan=dict(request="r", target="T", steps=[dict(action="plan")])),
                dict(name="my files", plan=dict(request="f", target="T", steps=[dict(action="plan")])),
            ]
        )
    )
    for text in ("run Monday report", "do my Monday report", "Do my monday report.", "run my Monday report"):
        assert routines.match(plan, text) is plan["monday report"], text
    assert routines.match(plan, "run my files") is plan["my files"]
    assert routines.match(plan, "do Monday report") is plan["monday report"]
    for text in ("do my homework", "monday report", "please run Monday report", "do my"):
        assert routines.match(plan, text) is None, text
    # The Run button: the exact name only.
    assert routines.match(plan, "run Monday report", exact=True) is plan["monday report"]
    assert routines.match(plan, "do my Monday report", exact=True) is None


def test_saying_save_that_as_right_after_a_task_asks_the_app_to_save_it(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            done, planner = await record(
                client, monkeypatch, 'type #1 "Jev"\npress #2\ndone "searched"\n', "search for Jev"
            )
            tasks = len(client.session.tasks.list())
            events = await say(client, "save that as Monday report")
            updates = [e["data"] for e in events if e["type"] == "task.updated"]
            # The task sent again keeps its cost, but today's total went out
            # once, when the task ended (test_task_cost.py).
            again = {k: v for k, v in done.items() if k != "today"}
            assert "cost" in again
            assert updates == [dict(again, save_as="Monday report")]
            # No new task, no planner request, nothing sent to the screen.
            assert len(client.session.tasks.list()) == tasks and len(planner.calls) == 1
            assert client.session.job.done() and len(client.commands) == 3  # the recording's lines and done
            # Once only: saying it again plans it like any other request.
            await client.ask("save that as Monday report")
            assert len(planner.calls) == 2

    asyncio.run(run())


def test_spoken_save_strips_the_final_period(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            done, _ = await record(client, monkeypatch, 'type #1 "Jev"\npress #2\ndone "searched"\n', "search for Jev")
            before = len(client.events)
            await client.session.heard("Save that as Monday report.")
            updates = [e["data"] for e in client.events[before:] if e["type"] == "task.updated"]
            assert [u.get("save_as") for u in updates] == ["Monday report"]
            assert updates[0]["task_id"] == done["task_id"]

    asyncio.run(run())


def test_without_a_task_to_save_the_words_are_an_ordinary_request(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            planner = FakeProvider(script=['done "saved the file"'])
            monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
            done = await client.ask("save that as Monday report")
            assert len(planner.calls) == 1 and "save_as" not in done

    asyncio.run(run())


def test_a_later_task_or_a_failed_one_leaves_nothing_to_save(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await record(client, monkeypatch, 'type #1 "Jev"\npress #2\ndone "searched"\n', "search for Jev")
            planner = FakeProvider(script=['done "nothing to do"', 'done "saved the file"'])
            monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
            await client.ask("say hello")
            done = await client.ask("save that as Monday report")
            assert len(planner.calls) == 2 and "save_as" not in done
            assert not any("save_as" in d for d in client.data("task.updated"))

    asyncio.run(run())


def test_the_offer_expires(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await record(client, monkeypatch, 'type #1 "Jev"\npress #2\ndone "searched"\n', "search for Jev")
            client.session.clock.t0_mono -= routines.OFFER_TTL_S + 1
            planner = FakeProvider(script=['done "saved the file"'])
            monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
            await client.ask("save that as Monday report")
            assert len(planner.calls) == 1

    asyncio.run(run())


def test_a_client_without_routines_never_gets_a_save(tmp_path, monkeypatch):
    async def run():
        async with app(tmp_path, monkeypatch, enabled=False) as client:
            planner = FakeProvider(script=['type #1 "Jev"\npress #2\ndone "searched"\n', 'done "saved"'])
            monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
            assert "routine" not in await client.ask("search for Jev")
            assert "save_as" not in await client.ask("save that as Monday report")
            assert len(planner.calls) == 2

    asyncio.run(run())


THREE = 'type #1 "Jev"\npress #2\npress #4\ndone "opened the results"\n'


def keep_frames(client):
    """FixtureApp's stand-in: a new frame after every acknowledged line."""
    client.frame(dict(FIELD, n=11), dict(BUTTON, n=12), dict(RESULTS, n=13), dict(SEND, n=14))
    return keep_frames


@pytest.mark.parametrize("phrase", ["do my Monday report", "run Monday report"])
def test_a_three_step_routine_replays_the_same_way_five_times_in_a_row(tmp_path, monkeypatch, phrase):
    async def run():
        async with app(tmp_path, monkeypatch, mode="background") as client:
            client.frame(FIELD, BUTTON, RESULTS, SEND)
            done, planner = await record(client, monkeypatch, THREE, "search for Jev")
            assert [s["label"] for s in done["routine"]["steps"]] == ["Search", "Search", "Results"]
            await say(client, "save that as Monday report")
            await supply(client)
            assert list(client.session.routines) == ["monday report"]
            asked = len(planner.calls)

            def unexpected(*_):
                pytest.fail("a clean replay never asks the planner")

            monkeypatch.setattr("freefall.server.session.get_provider", unexpected)
            for attempt in range(5):
                client.commands.clear()
                client.frame(
                    dict(FIELD, n=1 + 20 * attempt),
                    dict(BUTTON, n=2 + 20 * attempt),
                    dict(RESULTS, n=3 + 20 * attempt),
                    dict(SEND, n=4 + 20 * attempt),
                )
                client.after = keep_frames
                replay = await client.ask(phrase)
                assert replay["state"] == "done" and "routine" not in replay, (attempt, replay)
                assert client.lines == [f'type #{1 + 20 * attempt} "Jev"', "press #12", "press #13"], attempt
                assert all(c["mode"] == "background" for c in client.commands)
            assert len(planner.calls) == asked and not client.data("confirm.request")

    asyncio.run(run())


@pytest.mark.parametrize("approved", [True, False])
def test_a_risky_step_in_a_saved_routine_still_asks(tmp_path, monkeypatch, approved):
    async def run():
        async with app(tmp_path, monkeypatch, mode="background") as client:
            client.approve = True
            done, _ = await record(
                client, monkeypatch, 'type #1 "Jev"\npress #2\npress #3\ndone "sent"\n', "search for Jev"
            )
            assert len(client.data("confirm.request")) == 1  # the yes while recording
            await say(client, "save that as Monday report")
            await supply(client)

            client.commands.clear()
            client.frame(FIELD, BUTTON, SEND)
            client.after = lambda c: (c.frame(FIELD, BUTTON, SEND), keep_send)[1]
            client.approve = approved
            replay = await client.ask("do my Monday report")
            asks = client.data("confirm.request")
            assert len(asks) == 2 and "Send" in asks[-1]["summary"]
            assert replay["state"] == ("done" if approved else "stopped")
            assert client.lines == ['type #1 "Jev"', "press #2"] + (["press #3"] if approved else [])

    asyncio.run(run())


def keep_send(client):
    client.frame(FIELD, BUTTON, SEND)
    return keep_send


@pytest.mark.parametrize("how", ["brain speech", "on device"])
def test_saying_do_my_routine_replays_it(tmp_path, monkeypatch, how):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await record(client, monkeypatch, 'type #1 "Jev"\npress #2\ndone "searched"\n', "search for Jev")
            await client.session.heard("Save that as Monday report.")
            await supply(client)

            def unexpected(*_):
                pytest.fail("a clean replay never asks the planner")

            monkeypatch.setattr("freefall.server.session.get_provider", unexpected)
            client.commands.clear()
            client.frame(dict(FIELD, n=9), dict(BUTTON, n=7))
            client.after = lambda c: c.frame(dict(BUTTON, n=8))
            if how == "brain speech":
                client.session.cfg.stt = "fake:Do my Monday report."
                await client.session.listen(b"\x00\x30" * 48000)  # 2 s: the fake hears all four words
            else:
                await client.receive("input.text.append", text="do my monday report", spoken=True)
            await asyncio.wait_for(client.session.job, timeout=4)
            assert client.data("task.updated")[-1]["state"] == "done"
            assert client.lines == ['type #9 "Jev"', "press #8"]

    asyncio.run(run())
