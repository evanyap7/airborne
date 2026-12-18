"""A task is checked before it is called done.

With no hosted safety checker (no OpenAI key), the offline checker answered
the "is it done" question with a flat 0.5, which counts as done: nothing ever
looked. A Claude planner now gets a checker of its own for that one question:
Claude Haiku 5.5 on the same Anthropic key, shown the screen before the task
and the screen now, plus what was done. Not done: the planner gets another
turn, or the task ends as not verified.
"""

import asyncio

from freefall.config import CWD_CONFIG_UNTRUSTED, Config
from freefall.decide import get_done_checker
from freefall.decide.base import Answer
from freefall.decide.fake import FakeDecider

from freefall.providers.fake import FakeProvider

from test_brain import _screen_moves_after_each_action, clicks, make
from test_elements import FIELD, RESULT, SEARCH, client, payload
from test_server import frame, send, until


class Checker(FakeDecider):
    """Answers with each probability in turn (the last one repeats). None: no answer (the request failed)."""

    def __init__(self, *ps):
        super().__init__()
        self.ps = list(ps)

    async def decide(self, questions, *, text="", images=(), state=None):
        self.calls.append({"questions": [q.name for q in questions], "text": text, "images": list(images)})
        p = self.ps.pop(0) if len(self.ps) > 1 else self.ps[0]
        if p is None:
            raise RuntimeError("no network")
        return [Answer(q.name, q.kind, probability=p, backend="checker") for q in questions]


def live(script, checker, **cfg):
    brain, provider, backend, decider = make(script, app_response_timeout_s=0.05, early_done_threshold=None, **cfg)
    brain.cfg.dry_run = False
    brain.done_checker = checker
    _screen_moves_after_each_action(brain)
    return brain, provider, backend, decider


def told(call):
    return "\n".join(str(m.content) for m in call["messages"])


def test_the_checker_sees_the_screen_before_the_task_and_now():
    checker = Checker(0.9)
    brain, provider, backend, decider = live(["click 10 10\n", 'done "opened the page"\n'], checker)
    before = brain.ring.newest()
    result = asyncio.run(brain.run("open the pricing page"))
    assert result.status == "done" and result.verified_p == 0.9
    (call,) = checker.calls
    assert call["questions"] == ["done_check"]
    assert len(call["images"]) == 2
    assert (
        call["images"][0] is before and call["images"][1] is brain.ring.newest() and before is not brain.ring.newest()
    )
    assert "open the pricing page" in call["text"]  # the task
    assert "opened the page" in call["text"]  # what the planner says it did
    assert "click 10 10" in call["text"]  # what was actually done
    # The ordinary checker is not asked the same thing again.
    assert not any("step_done" in c["questions"] for c in decider.calls)


def test_a_task_the_checker_calls_not_done_gets_another_turn():
    checker = Checker(0.1, 0.9)
    brain, provider, backend, _ = live(['click 10 10\ndone "sent"\n', 'click 20 20\ndone "sent"\n'], checker)
    result = asyncio.run(brain.run("t"))
    assert result.status == "done" and result.turns == 2 and result.verified_p == 0.9
    assert len(clicks(backend)) == 2
    assert "not done" in told(provider.calls[1])


def test_not_done_with_no_turns_left_ends_as_not_verified():
    checker = Checker(0.1)
    brain, provider, backend, _ = live(['click 10 10\ndone "sent"\n'], checker, max_turns=1)
    result = asyncio.run(brain.run("t"))
    assert result.status == "unverified" and result.verified_p == 0.1
    assert "no turns left" in result.error


def test_a_checker_that_gives_no_answer_leaves_the_usual_check():
    checker = Checker(None)
    brain, provider, backend, decider = live(["click 10 10\n", 'done "x"\n'], checker)
    result = asyncio.run(brain.run("t"))
    assert len(checker.calls) == 1
    assert result.status == "done" and result.verified_p == 0.9  # the ordinary checker's step_done
    assert any("step_done" in c["questions"] for c in decider.calls)


def test_dry_run_never_asks_the_checker():
    checker = Checker(0.1)
    brain, provider, backend, _ = make(['done "x"\n'])
    brain.done_checker = checker
    result = asyncio.run(brain.run("t"))
    assert checker.calls == [] and result.status == "done"


def test_a_task_with_one_frame_is_judged_on_that_frame():
    # Nothing acted and no new frame came: one picture, not the same one twice.
    checker = Checker(0.9)
    brain, provider, backend, _ = make(
        ['done "already open"\n'], app_response_timeout_s=0.05, early_done_threshold=None
    )
    brain.cfg.dry_run = False
    brain.done_checker = checker
    result = asyncio.run(brain.run("t"))
    assert result.status == "done" and len(checker.calls[0]["images"]) == 1


# ------------------------------------------------------------ in a session
def test_a_session_task_is_checked_before_it_is_called_done(monkeypatch):
    planner = FakeProvider(script=["press #2\n", 'done "searched"\n', 'done "searched"\n'])
    checker = Checker(0.1, 0.9)
    asked = []
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    monkeypatch.setattr(
        "freefall.server.session.get_done_checker", lambda cfg, provider=None, decider=None: asked.append(1) or checker
    )

    async def run():
        async with client(decider="local") as (ws, s):
            await send(ws, "ax.elements", **payload(FIELD, SEARCH, RESULT))
            await asyncio.sleep(0.05)
            await send(ws, "input.text.append", text="press search")
            seq = 18
            for _ in range(3):
                c = (await until(ws, "computer.commands"))["cmds"][0]
                await ws.send(frame(seq, "red" if seq % 2 == 0 else "blue"))  # the screen moves after each line
                seq += 1
                await send(ws, "computer.command.results", results=[dict(cmd_id=c["cmd_id"], at=1, ok=True)])
            done = await until(ws, "task.updated", state="done")
            assert done["notes"] == ["searched"]

    asyncio.run(run())
    assert asked and len(checker.calls) == 2  # not done the first time, done the second
    assert all(c["questions"] == ["done_check"] and len(c["images"]) == 2 for c in checker.calls)
    assert "not done" in told(planner.calls[2])


# ------------------------------------------------------------ which checker
def claude(**kw):
    return Config(**{"provider": "anthropic:claude-opus-5-5", "decider": "local", **kw})


def test_a_claude_planner_with_the_offline_checker_gets_haiku():
    d = get_done_checker(claude())
    assert d is not None and d.name == "structured:anthropic:claude-haiku-5-5"
    assert get_done_checker(claude(decider="heuristic")) is not None


def test_no_done_checker_in_any_other_setup():
    assert get_done_checker(claude(decider="openai:gpt-6-luna")) is None  # a hosted checker already looks
    assert get_done_checker(claude(provider="openai:gpt-6")) is None  # no new company gets the screen
    assert get_done_checker(claude(provider="openrouter:anthropic/claude-haiku-5.5")) is None  # not the Anthropic key
    assert get_done_checker(claude(provider="fake")) is None
    assert get_done_checker(claude(done_check="off")) is None


def test_a_config_file_in_the_working_directory_cannot_turn_the_check_off():
    assert Config().done_check == "auto" and "done_check" in CWD_CONFIG_UNTRUSTED


def test_the_setting_only_takes_auto_or_off():
    # A model spec here could send the screen to a company the app's privacy text does not name.
    assert get_done_checker(claude(done_check="openai:gpt-6")) is None
    assert get_done_checker(claude(done_check=" AUTO ")) is not None
