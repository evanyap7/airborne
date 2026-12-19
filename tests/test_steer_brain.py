"""A correction while a task runs: the plan written before it is dropped, the
next turn plans from the screen as it is, and what already ran stays done.
A scripted planner and the dry-run backend: no model, no OS input."""

import asyncio

from freefall.brain import loop
from freefall.decide.fake import FakeDecider
from freefall.providers.fake import FakeProvider
from test_brain import _live
from test_one_conversation import Talker


def live(scripts, provider=None):
    believed = FakeDecider({"risk": 0, "step_done": 0.9})
    brain, p, backend, _ = _live(scripts, decider=believed, early_done_threshold=None)
    if provider is not None:
        brain.provider = p = provider
    return brain, p, backend


def ran(brain):
    """Record the lines that reached the executor (were posted), in order."""
    brain.ran = []
    run = brain.executor.execute

    async def execute(cmd, frame):
        brain.ran.append(cmd.raw)
        res = await run(cmd, frame)
        if brain.steer_after == len(brain.ran):
            brain.steer(brain.saying)  # heard while that line ran
        return res

    brain.executor.execute = execute
    brain.steer_after = None


def steer_after_first_line(brain, text):
    ran(brain)
    brain.steer_after, brain.saying = 1, text


def test_lines_of_the_old_plan_never_run_after_a_correction():
    old = 'click 100 200\nclick 300 400\ntype "italic"\ndone "made it italic"\n'
    brain, provider, backend = live([old, "click 500 500\n", 'done "made it bold"\n'])
    steer_after_first_line(brain, "make it bold instead")
    result = asyncio.run(brain.run("make the title italic"))
    assert result.status == "done" and result.summary == "made it bold"
    assert brain.ran == ["click 100 200", "click 500 500", 'done "made it bold"']
    told = provider.calls[1]["messages"][-1].content
    assert "Task: make the title italic\nThen the user said: make it bold instead" in told
    assert loop.STEERED_NOTE in told
    # What ran is named as done, what was dropped as never run.
    assert "click 100 200 (ok)" in told
    assert "click 300 400 (skipped: the user changed the request)" in told
    assert 'done "made it italic" (skipped: the user changed the request)' in told


def test_a_reply_still_streaming_is_cut_at_the_correction():
    heard = asyncio.Event()

    class Planner(FakeProvider):
        async def stream(self, messages, **kw):
            self.calls.append({"messages": messages})
            if len(self.calls) == 1:
                yield "click 100 200\n"
                await heard.wait()
                yield "click 300 400\n"
            else:
                yield 'done "ok"\n'

    brain, provider, backend = live([], Planner())
    steer_after_first_line(brain, "no, the other one")
    steer = brain.steer
    brain.steer = lambda text: (steer(text), heard.set())
    result = asyncio.run(brain.run("open the first result"))
    assert result.status == "done" and brain.ran == ["click 100 200", 'done "ok"']
    assert len(provider.calls) == 2


def test_the_correction_joins_the_one_kept_conversation():
    # The Claude planner keeps one cached conversation per task: the turn cut
    # by the correction stays in it as it was, and the correction is the next
    # user turn, so the model sees what it said and what happened.
    p = Talker(script=["click 100 200\nclick 300 400\n", 'done "the other one"\n'])
    brain, provider, backend = live([], p)
    steer_after_first_line(brain, "no, the other one")
    result = asyncio.run(brain.run("open the first result"))
    assert result.status == "done" and brain.ran == ["click 100 200", 'done "the other one"']
    second = p.calls[1]["messages"]
    assert [m.role for m in second] == ["system", "user", "assistant", "user"]
    assert second[2].content == "click 100 200\nclick 300 400\n"
    assert second[1].content == p.calls[0]["messages"][1].content  # the earlier turn is sent as it was
    assert "Then the user said: no, the other one" in second[3].content


def test_a_done_written_before_the_correction_does_not_end_the_task():
    brain, provider, backend = live(['click 100 200\ndone "opened the first"\n', "click 500 500\n", 'done "opened"\n'])
    steer_after_first_line(brain, "no, the second one")
    result = asyncio.run(brain.run("open the first result"))
    assert result.status == "done" and result.summary == "opened" and len(provider.calls) == 3
    assert brain.ran == ["click 100 200", "click 500 500", 'done "opened"']


def test_the_gate_and_the_done_check_read_the_correction():
    brain, provider, backend = live(["click 100 200\nclick 1 1\n", 'done "sent"\n'])
    seen = []
    assess = brain.gate.assess

    async def spy(cmd, frame=None, context="", **kw):
        seen.append(context)
        return await assess(cmd, frame, context, **kw)

    brain.gate.assess = spy
    steer_after_first_line(brain, "send it to Sam instead")
    asyncio.run(brain.run("write to Bob"))
    assert "Then the user said: send it to Sam instead" in brain.task
    assert any("send it to Sam instead" in c for c in seen[2:])  # lines planned after it


def test_a_correction_no_turn_planned_on_is_left_for_the_session():
    brain, provider, backend = live(['done "opened"\n'])
    asyncio.run(brain.run("open the first result"))
    assert brain.unplanned() == []
    brain.steer("and the second")
    assert brain.unplanned() == ["and the second"]
