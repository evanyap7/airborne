"""What a task cost, sent to the app with its last task.updated, and today's
total, kept whether or not the outcome log is on. No model is called: a
scripted planner reports the token counts a provider would."""

import asyncio
import importlib.util
import json
from pathlib import Path

import pytest

from brain_host import as_brain_host
from freefall.pricing import Spend
from freefall.providers.base import StreamTiming
from freefall.providers.fake import FakeProvider
from freefall.spend import SpendTally
from freefall.telemetry import OutcomeLog
from test_server import ack, client, send

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "scorecard.py"
HAIKU = "openrouter:anthropic/claude-haiku-5.5"
# Each turn: lines, then (tokens_in, tokens_out, cache_read, cache_write).
TURNS = [
    (["wait 10"], (4100, 160, None, 3900)),
    (['done "found it"'], (300, 45, 3900, None)),
]


def planner(monkeypatch, turns):
    class Planner(FakeProvider):
        n = 0

        async def stream(self, messages, *a, **kw):
            lines, (tin, tout, read, write) = turns[Planner.n % len(turns)]  # the same turns in each task
            Planner.n += 1
            self.timing = StreamTiming(
                input_tokens=tin, output_tokens=tout, cache_read_tokens=read, cache_write_tokens=write
            )
            for line in lines:
                yield line + "\n"

    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    for key in ("OPENROUTER_API_KEY", "DEEPSEEK_API_KEY"):
        monkeypatch.setenv(key, "test-key")  # a task's start checks that one is set


async def finished(ws):
    """The task's last task.updated, acknowledging each command on the way."""
    async with asyncio.timeout(5):
        while True:
            event = json.loads(await ws.recv())
            if event["type"] == "computer.commands":
                for c in event["data"]["cmds"]:
                    await ack(ws, c)
            elif event["type"] == "task.updated" and event["data"]["state"] in ("done", "stopped"):
                return event["data"]


def run_task(monkeypatch, tmp_path, *, provider=HAIKU, outcomes=True, turns=TURNS):
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, turns)
    log = tmp_path / "outcomes.jsonl"
    got = {}

    async def main():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = provider
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            if outcomes:
                s.outcomes = OutcomeLog(log, s.id)
            for n in (1, 2):
                await send(ws, "input.text.append", text=f"find my secret page {n}")
                got[n] = await finished(ws)

    asyncio.run(main())
    return got, log


@pytest.fixture(scope="module")
def card():
    spec = importlib.util.spec_from_file_location("scorecard", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_the_app_and_the_scorecard_agree_on_what_logged_turns_cost(monkeypatch, tmp_path, card):
    got, log = run_task(monkeypatch, tmp_path)
    rows = [json.loads(line) for line in log.read_text().splitlines()]
    turns = [r for r in rows if "turn" in r]
    assert len(turns) == 4 and all(r["model"] == HAIKU for r in turns)
    app = got[1]["cost"]["usd"] + got[2]["cost"]["usd"]
    scored = card.measure(rows)["usd"]
    assert scored > 0 and abs(app - scored) < 0.01
    assert app == pytest.approx(scored)
    # By hand: Haiku 5.5, $0.10 in, $0.50 out, $0.01 cache read, $0.125 cache write.
    per_task = (4400 * 0.10 + 205 * 0.50 + 3900 * 0.01 + 3900 * 0.125) / 1e6
    assert got[1]["cost"] == dict(
        usd=pytest.approx(per_task), local=False, tokens_in=4400, tokens_out=205, tokens_cached=3900, tokens_stored=3900
    )
    assert got[1]["today"] == dict(usd=pytest.approx(per_task), tasks=1, unpriced_tokens=0)
    assert got[2]["today"] == dict(usd=pytest.approx(2 * per_task), tasks=2, unpriced_tokens=0)


def test_today_is_counted_with_the_outcome_log_off_and_holds_no_text(monkeypatch, tmp_path):
    got, log = run_task(monkeypatch, tmp_path, outcomes=False)
    assert not log.exists()
    assert got[2]["today"]["tasks"] == 2 and got[2]["today"]["usd"] > 0
    text = (tmp_path / "spend.json").read_text()
    assert "secret" not in text and "found it" not in text and "wait" not in text


def test_a_model_with_no_price_sends_tokens_and_no_dollars(monkeypatch, tmp_path):
    got, _ = run_task(monkeypatch, tmp_path, provider="deepseek:deepseek-flash")
    assert got[1]["cost"]["usd"] is None and got[1]["cost"]["tokens_in"] == 4400
    assert got[2]["today"] == dict(usd=0, tasks=2, unpriced_tokens=2 * (4400 + 205 + 3900 + 3900))


def test_a_model_on_this_mac_is_free(monkeypatch, tmp_path):
    got, _ = run_task(monkeypatch, tmp_path, provider="ollama:qwen3-vl:4b-instruct")
    assert got[1]["cost"]["usd"] == 0 and got[1]["cost"]["local"] is True
    assert got[2]["today"] == dict(usd=0, tasks=2, unpriced_tokens=0)


def test_a_task_that_called_no_model_has_no_cost(monkeypatch, tmp_path):
    as_brain_host(monkeypatch, "macos")

    async def main():
        async with client("dry-run", platform="macos") as (ws, s):
            s.spend_tally = SpendTally(tmp_path / "spend.json")
            await send(ws, "input.text.append", text="scroll down")  # an instant command
            return await finished(ws)

    done = asyncio.run(main())
    assert "cost" not in done and "today" not in done
    assert not (tmp_path / "spend.json").exists()


def test_the_spend_of_a_turn_row_is_what_the_task_reports():
    rows = [dict(turn=1, model=HAIKU, tokens_in=10, tokens_out=1)]
    assert Spend.of(rows).payload()["usd"] == pytest.approx((10 * 0.10 + 1 * 0.50) / 1e6)


def test_a_test_never_counts_in_the_real_data_folder():
    from freefall.config import Config
    from freefall.server.session import Session

    real = Path(Config().data_dir).expanduser().resolve()
    assert Session(Config()).spend_tally.path.parent.resolve() != real


def test_a_task_stopped_part_way_still_counts_the_turns_it_ran(monkeypatch, tmp_path):
    # Stop lands in the second turn: the first turn's tokens were reported and
    # count. A turn cut off before its provider reported usage has no counts
    # to price (the outcome log does not have them either).
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, [(["wait 10"], (4100, 160, None, None)), (["wait 10"], (300, 45, None, None))])

    async def main():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = HAIKU
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            await send(ws, "input.text.append", text="find my page")
            seen = 0
            async with asyncio.timeout(5):
                while seen < 2:
                    event = json.loads(await ws.recv())
                    if event["type"] == "computer.commands":
                        seen += 1
                        if seen == 1:
                            await ack(ws, event["data"]["cmds"][0])
            await send(ws, "computer.input.nack", scope="user-input", cmd_ids=[])  # Esc twice
            return await finished(ws)

    stopped = asyncio.run(main())
    assert stopped["state"] == "stopped" and stopped["cost"]["tokens_in"] == 4100
    assert stopped["today"] == dict(usd=pytest.approx((4100 * 0.10 + 160 * 0.50) / 1e6), tasks=1, unpriced_tokens=0)


def test_an_open_that_falls_to_the_planner_counts_the_planners_turns(monkeypatch, tmp_path):
    # "open the first result" is an instant command; when the client finds no
    # app by that name, the planner looks at the screen: its turns are paid.
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, [(['done "opened it"'], (4100, 160, None, None))])

    async def main():
        async with client("background", decider="fake") as (ws, s):
            s.cfg.provider = HAIKU
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            await send(ws, "input.text.append", text="Open the first result")
            async with asyncio.timeout(5):
                while True:
                    event = json.loads(await ws.recv())
                    if event["type"] == "computer.commands":
                        result = dict(cmd_id=event["data"]["cmds"][0]["cmd_id"], at=1, ok=False, error="open_not_found")
                        await send(ws, "computer.command.results", results=[result])
                        break
            return await finished(ws)

    done = asyncio.run(main())
    assert done["state"] == "done" and done["cost"]["tokens_in"] == 4100
    assert done["today"] == dict(usd=pytest.approx((4100 * 0.10 + 160 * 0.50) / 1e6), tasks=1, unpriced_tokens=0)


def test_an_earlier_task_sent_again_never_turns_today_back(monkeypatch, tmp_path):
    # A new note on task 1 sends it again after task 2 ended: the app keeps
    # the newest total, so that update must not carry task 1's old one.
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, TURNS)

    async def main():
        async with client("dry-run", platform="macos") as (ws, s):
            s.cfg.provider = HAIKU
            s.spend_tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
            for n in (1, 2):
                await send(ws, "input.text.append", text=f"find page {n}")
                await finished(ws)
            first = s.tasks.list()[0].id
            s.tasks.note("seen again", first)
            await s.publish_tasks()
            async with asyncio.timeout(5):
                while True:
                    event = json.loads(await ws.recv())
                    if event["type"] == "task.updated" and event["data"]["task_id"] == first:
                        return event["data"]

    again = asyncio.run(main())
    assert again["cost"]["tokens_in"] == 4400
    assert again.get("today", {}).get("tasks", 2) == 2
