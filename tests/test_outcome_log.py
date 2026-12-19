"""The outcome log: which step, what happened, why. Never what was typed, asked or read on screen."""

import asyncio
import json
import os
import stat

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.telemetry import OutcomeLog
from test_background_recovery import planner, refuse
from test_server import ack, client, send, until


def rows(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def run(monkeypatch, tmp_path, turns, script, on=True):
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, turns, [])
    path = tmp_path / "outcomes.jsonl"

    async def main():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            if on:
                s.outcomes = OutcomeLog(path, s.id)
            await send(ws, "input.text.append", text="write my secret plan")
            await script(ws)

    asyncio.run(main())
    return path


def test_each_step_and_the_end_of_the_task_are_recorded_without_any_text(monkeypatch, tmp_path):
    async def script(ws):
        await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
        await refuse(ws, (await until(ws, "computer.commands"))["cmds"][0], "target_changed: Secret Window")
        await until(ws, "task.updated", state="stopped")
        await until(ws, "computer.label.updated", label="Listening")

    path = run(monkeypatch, tmp_path, [["click 10 10", 'type "hunter2"']], script)
    got = rows(path)
    steps = [(r["step"], r["gate"]) for r in got if "gate" in r]
    ran = [(r["ran"], r["ok"], r.get("error")) for r in got if "ran" in r]
    assert steps == [("click", "allow"), ("type", "allow")]
    assert ran == [("click", True, None), ("type", False, "target_changed")]
    assert all(r["ms"] >= 0 for r in got if "ran" in r)
    assert got[-1]["task"] == "stopped" or got[-1]["error"] == "stopped"
    assert any(r.get("why", "").startswith("Task stopped: ") for r in got)
    text = path.read_text()
    assert not any(secret in text for secret in ("hunter2", "secret", "Secret"))
    if os.name != "nt":  # POSIX mode bits; Windows only has a read-only flag
        assert stat.S_IMODE(path.stat().st_mode) == 0o600


def test_each_turn_records_its_tokens_only(monkeypatch, tmp_path):
    from types import SimpleNamespace

    from freefall.server.dispatch import SessionBrain

    log = OutcomeLog(tmp_path / "o.jsonl", "s")
    brain = SimpleNamespace(telemetry=None, executor=SimpleNamespace(s=SimpleNamespace(outcomes=log)))
    SessionBrain._log(brain, "turn_done", turn=2, text="click 1 1", input_tokens=900, output_tokens=None)
    SessionBrain._log(brain, "rejected", raw="secret")
    (row,) = rows(tmp_path / "o.jsonl")
    assert (row["turn"], row["tokens_in"]) == (2, 900) and "text" not in row and "tokens_out" not in row


def test_an_approval_nobody_gave_says_so(monkeypatch, tmp_path):
    async def script(ws):
        q = await until(ws, "confirm.request")
        await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
        await until(ws, "computer.label.updated", label="Listening")

    path = run(monkeypatch, tmp_path, [["press cmd+delete"]], script)
    assert [(r["step"], r["gate"], r["answer"]) for r in rows(path) if "gate" in r] == [("press", "deny", "declined")]


def test_quoted_words_never_reach_the_log(tmp_path):
    log = OutcomeLog(tmp_path / "o.jsonl", "s")
    log.stopped("stopped", 'move 1 1 inside type "a \\"b\\" c" failed on “Inbox” then "cut')
    assert rows(tmp_path / "o.jsonl")[0]["why"] == 'move 1 1 inside type "..." failed on "..." then "..."'


def test_an_old_log_is_set_aside_before_it_grows_without_end(tmp_path):
    path = tmp_path / "o.jsonl"
    path.write_text("x" * (OutcomeLog.MAX_BYTES + 1))
    OutcomeLog(path, "s").write(task="done")
    assert len(rows(path)) == 1 and (tmp_path / "o.jsonl.old").exists()


def test_it_is_off_unless_the_user_turns_it_on(monkeypatch, tmp_path):
    from freefall.server.session import Session

    assert Config().log_outcomes is False
    assert Session(Config(data_dir=str(tmp_path))).outcomes is None
    assert Session(Config(data_dir=str(tmp_path), log_outcomes=True)).outcomes.path == tmp_path / "outcomes.jsonl"


def test_a_turn_records_what_the_cache_served_and_stored(tmp_path):
    # With a cache, tokens_in is only the part read at full price.
    from types import SimpleNamespace

    from freefall.server.dispatch import SessionBrain

    log = OutcomeLog(tmp_path / "o.jsonl", "s")
    brain = SimpleNamespace(telemetry=None, executor=SimpleNamespace(s=SimpleNamespace(outcomes=log)))
    counts = dict(input_tokens=40, output_tokens=9, cache_read_tokens=900, cache_write_tokens=60)
    SessionBrain._log(brain, "turn_done", turn=3, text="click 1 1", **counts)
    (row,) = rows(tmp_path / "o.jsonl")
    assert (row["tokens_in"], row["tokens_cached"], row["tokens_stored"]) == (40, 900, 60)


# ------------------------------------------------- why a task ended in error
#
# The scorecard's switch-app request ended with why "error" and nothing else:
# the planner's second turn came back empty, and the log kept only the code.
# The reason is now kept in the log's own words, never the provider's text,
# which may quote anything.


def test_an_empty_reply_says_so_and_how_the_model_stopped(monkeypatch, tmp_path):
    from freefall.providers.fake import FakeProvider

    class Planner(FakeProvider):
        async def stream(self, messages, *a, **kw):
            self.timing.stop_reason = None
            if len(self.calls) == 0:
                self.calls.append(messages)
                yield 'open "Google Chrome"\n'
            else:
                self.calls.append(messages)
                self.timing.stop_reason = "end_turn"

    as_brain_host(monkeypatch, "macos")
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Planner())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")
    path = tmp_path / "outcomes.jsonl"

    async def main():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.outcomes = OutcomeLog(path, s.id)
            await send(ws, "input.text.append", text="bring up my browser")
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "task.updated", state="stopped")
            await until(ws, "computer.label.updated", label="Listening")

    asyncio.run(main())
    (end,) = [r for r in rows(path) if "error" in r and "ran" not in r]
    assert end["error"] == "error"
    assert end["why"] == "the planner returned no text (the model stopped with end_turn)"


@pytest.mark.parametrize(
    "message, why",
    [
        (
            "Model call failed (anthropic:claude-haiku-5-5): the planner returned no text",
            "the planner returned no text",
        ),
        (
            "Model call failed (x): the planner returned no text (the model stopped with max_tokens)",
            "the planner returned no text (the model stopped with max_tokens)",
        ),
        ("Model call failed (x): Claude declined this request (cyber)", "the model declined the request"),
        ("Model call failed (x): HTTP 529 from api.anthropic.com: Overloaded", "the model call failed (HTTP 529)"),
        ("Model call failed (x): ReadTimeout: timed out", "the model call timed out"),
        ("Model call failed (x): my secret plan leaked into an error", "the model call failed"),
        ("Task failed: the app stopped sending the screen: display asleep", "the app stopped sending the screen"),
        ("Task failed: no new picture of the screen came, so nothing was done.", "no new picture of the screen came"),
        ("Task failed: KeyError('my secret plan')", "the task failed"),
    ],
)
def test_an_error_is_kept_in_the_logs_own_words(tmp_path, message, why):
    log = OutcomeLog(tmp_path / "o.jsonl", "s")
    log.stopped("error", message)
    assert rows(tmp_path / "o.jsonl")[0]["why"] == why


def test_a_turn_planned_again_after_an_empty_reply_is_recorded(monkeypatch, tmp_path):
    # Inside a kept conversation an empty reply is asked for once more
    # (test_one_conversation.py). The log says it happened, and why.
    from freefall.providers.fake import FakeProvider

    turns = [['open "Google Chrome"'], [], ['done "Chrome is in front"']]

    class Talker(FakeProvider):
        keeps_conversation = True

        async def stream(self, messages, *a, **kw):
            self.calls.append(messages)
            for line in turns[min(len(self.calls), len(turns)) - 1]:
                yield line + "\n"

    as_brain_host(monkeypatch, "macos")
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: Talker())
    monkeypatch.setenv("OPENROUTER_API_KEY", "test-key")
    path = tmp_path / "outcomes.jsonl"

    async def main():
        async with client("background", platform="macos") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.outcomes = OutcomeLog(path, s.id)
            await send(ws, "input.text.append", text="bring up my browser")
            async with asyncio.timeout(10):
                while True:
                    event = json.loads(await ws.recv())
                    if event["type"] == "computer.commands":
                        for c in event["data"]["cmds"]:
                            await ack(ws, c)
                    elif event["type"] == "task.updated" and event["data"].get("state") in ("done", "stopped"):
                        return

    asyncio.run(main())
    assert [(r["retry"], r["why"]) for r in rows(path) if "retry" in r] == [(2, "the planner returned no text")]
    assert not any("error" in r and "ran" not in r for r in rows(path))


def test_the_first_action_of_a_request_is_timed_once_from_when_it_arrived(monkeypatch, tmp_path):
    # A spoken reply or a note changes nothing on screen: the first click does.
    async def script(ws):
        lines = []
        async with asyncio.timeout(5):
            while True:
                event = json.loads(await ws.recv())
                if event["type"] == "computer.commands":
                    c = event["data"]["cmds"][0]
                    lines.append(c["line"])
                    await ack(ws, c)
                elif event["type"] == "computer.label.updated" and event["data"]["label"] == "Listening":
                    break
        assert lines[:3] == ['say "on it"', "click 10 10", "click 20 20"], lines

    turn = ['say "on it"', "click 10 10", "click 20 20", 'done "ok"']
    got = rows(run(monkeypatch, tmp_path, [turn], script))
    timed = [r for r in got if "first_action_ms" in r]
    assert len(timed) == 1
    (first,) = timed
    assert first["first_action_ms"] >= 0 and (first["via"], first["instant"]) == ("text", False)
    assert got[got.index(first) - 1]["ran"] == "click"
    assert first["id"] == next(r["id"] for r in got if r.get("task"))


def test_a_failed_step_is_not_the_first_action(monkeypatch, tmp_path):
    async def script(ws):
        await refuse(ws, (await until(ws, "computer.commands"))["cmds"][0], "target_changed: Secret Window")
        await until(ws, "computer.label.updated", label="Listening")

    got = rows(run(monkeypatch, tmp_path, [["click 10 10"]], script))
    assert not [r for r in got if "first_action_ms" in r]


def test_a_spoken_request_is_timed_from_the_release_of_the_talk_keys(monkeypatch, tmp_path):
    # The app's on-device transcript arrives after the brain's own speech
    # failed: the wait for it is part of the time the user waits.
    from test_instant import NoNetwork
    from test_instant import client as instant_client

    as_brain_host(monkeypatch, "macos")
    NoNetwork(monkeypatch)
    path = tmp_path / "outcomes.jsonl"

    async def main():
        async with instant_client("dry-run") as (ws, s):
            s.outcomes = OutcomeLog(path, s.id)
            await send(ws, "input.audio.end")
            await until(ws, "error", code="audio_empty")
            await asyncio.sleep(0.2)
            await send(ws, "input.text.append", text="scroll down", spoken=True)
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "computer.label.updated", label="Listening")
            # A typed request after it counts from its own arrival.
            await send(ws, "input.text.append", text="scroll up")
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "computer.label.updated", label="Listening")

    asyncio.run(main())
    spoken, typed = [r for r in rows(path) if "first_action_ms" in r]
    assert spoken["first_action_ms"] >= 200 and (spoken["via"], spoken["instant"]) == ("voice", True)
    assert typed["first_action_ms"] < 200 and (typed["via"], typed["instant"]) == ("text", True)


def test_a_second_press_while_transcribing_keeps_the_first_requests_end_of_speech(monkeypatch, tmp_path):
    # The second press is refused (audio_busy): its release must not become
    # the end of speech of the request still being transcribed.
    from test_instant import NoNetwork
    from test_instant import client as instant_client
    from test_issue264_ptt import voiced

    from freefall.server.session import HEADER

    as_brain_host(monkeypatch, "macos")
    NoNetwork(monkeypatch)
    path = tmp_path / "outcomes.jsonl"
    gate = asyncio.Event()

    class SlowSTT:
        name = "fake:slow"

        async def transcribe(self, pcm, rate):
            await gate.wait()
            return "scroll down"

    monkeypatch.setattr("freefall.server.session.make_stt", lambda *a, **kw: SlowSTT())

    async def main():
        async with instant_client("dry-run") as (ws, s):
            s.outcomes = OutcomeLog(path, s.id)
            await ws.send(HEADER.pack(2, 0, 1) + voiced(160))
            await send(ws, "input.audio.end")
            await asyncio.sleep(0.3)
            await ws.send(HEADER.pack(2, 0, 2) + voiced(160))
            await send(ws, "input.audio.end")
            await until(ws, "error", code="audio_busy")
            gate.set()
            await ack(ws, (await until(ws, "computer.commands"))["cmds"][0])
            await until(ws, "computer.label.updated", label="Listening")

    asyncio.run(main())
    (spoken,) = [r for r in rows(path) if "first_action_ms" in r]
    # Counted from the first release, about 300 ms back, never the second
    # (close to 0). Windows' 15.6 ms timer can wake the 0.3 s sleep a little early.
    assert spoken["via"] == "voice" and spoken["first_action_ms"] >= 250, spoken
