"""scripts/scorecard.py, with a stand-in for the running app: no model is called."""

import asyncio
import importlib.util
import json
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "scorecard.py"
pytestmark = pytest.mark.skipif(not SCRIPT.exists(), reason="needs scripts/scorecard.py")


@pytest.fixture(scope="module")
def card():
    spec = importlib.util.spec_from_file_location("scorecard", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_there_are_twenty_five_tasks_each_with_a_way_to_judge_it(card):
    tasks = json.loads(card.TASKS.read_text())
    assert len({t["id"] for t in tasks}) == len(tasks) == 25
    assert all(t["ask"] and t["setup"] and t["done"] for t in tasks)


def test_five_tasks_change_course_with_words_heard_as_a_correction(card):
    from freefall.steer import classify

    then = [t["then"] for t in json.loads(card.TASKS.read_text()) if "then" in t]
    assert len(then) == 5
    # Even with an approval open, none of them is taken as a yes or a no.
    assert {classify(w, approval_open=True).kind for w in then} == {"correct"}


def test_a_task_that_changes_course_is_planned_not_an_instant_command(card):
    # An instant command plans nothing, so a correction to it only queues
    # (Session.steer): the request must reach the planner to be steered.
    from freefall import instant

    for t in json.loads(card.TASKS.read_text()):
        if "then" in t:
            assert instant.match(t["ask"], last_scroll=None, now=0.0, platform="macos", app="Safari") is None, t["id"]


def test_the_follow_up_is_said_once_the_first_step_has_run(card, tmp_path):
    log = tmp_path / "outcomes.jsonl"
    ops = []
    states = ["active", "active", "active", "done"]

    async def call(op, **args):
        ops.append((op, args.get("text")))
        if op == "run_task":
            return dict(task_id=1, state="active")
        if op == "steer":
            return dict(heard="correct", task_id=1)
        if len(states) == 3:  # the first step lands in the log
            log.write_text(json.dumps(dict(ran="click", ok=True)) + "\n")
        return dict(state=states.pop(0))

    task = dict(id="x", ask="go to example.com", then="actually, wikipedia.org")
    run = asyncio.run(card.run_one(task, log, call, then_s=60))
    assert [o for o in ops if o[0] == "steer"] == [("steer", "actually, wikipedia.org")]
    # Not before the step: the status poll that saw no step came first.
    assert [o[0] for o in ops[:4]] == ["run_task", "task_status", "task_status", "steer"]
    assert (run["state"], run["then"], run["why"]) == ("done", "correct", None)


def test_a_follow_up_is_said_after_a_while_even_without_a_step(card, tmp_path):
    states = ["active", "done"]

    async def call(op, **args):
        if op == "run_task":
            return dict(task_id=1, state="active")
        if op == "steer":
            return dict(heard="correct", task_id=1)
        return dict(state=states.pop(0))

    run = asyncio.run(card.run_one(dict(id="x", ask="a", then="b"), tmp_path / "none", call, then_s=0))
    assert run["then"] == "correct"


def test_a_task_that_ends_before_its_follow_up_says_so(card, tmp_path):
    async def call(op, **args):
        if op == "steer":
            raise ValueError("no task is running")
        return dict(task_id=1, state="done")

    run = asyncio.run(card.run_one(dict(id="x", ask="a", then="b"), tmp_path / "none", call, then_s=0))
    assert run["then"] is None and run["why"] == "It ended before the follow-up was said."


def test_a_follow_up_that_comes_too_late_is_recorded(card, tmp_path):
    states = ["active", "done"]

    async def call(op, **args):
        if op == "run_task":
            return dict(task_id=1, state="active")
        if op == "steer":
            raise ValueError("no task is running")
        return dict(state=states.pop(0))

    run = asyncio.run(card.run_one(dict(id="x", ask="a", then="b"), tmp_path / "none", call, then_s=0))
    assert (run["state"], run["then"]) == ("done", "missed: no task is running")


def test_tasks_without_a_follow_up_never_steer(card, tmp_path):
    ops = []

    async def call(op, **args):
        ops.append(op)
        return dict(task_id=1, state="done")

    run = asyncio.run(card.run_one(dict(id="x", ask="a"), tmp_path / "none", call, then_s=0))
    assert "steer" not in ops and "then" not in run


def test_nothing_runs_without_paid(card, monkeypatch, capsys):
    monkeypatch.setattr(card.asyncio, "run", lambda *_: pytest.fail("called the app"))
    assert card.main(["--only", "open-site", "--runs", "2"]) == 0
    assert "2 runs would call your model" in capsys.readouterr().out


def test_a_run_is_measured_from_the_rows_it_added(card, tmp_path):
    log = tmp_path / "outcomes.jsonl"
    log.write_text(json.dumps(dict(ran="click", ok=True)) + "\n")  # an earlier task
    states = ["active", "stopped"]
    added = [
        dict(step="click", gate="allow", asked=True),
        dict(ran="click", ok=True, ms=4),
        dict(ran="type", ok=False, error="target_changed", ms=4),
        dict(ran="say", ok=True, ms=0),
        dict(turn=1, tokens_in=900, tokens_out=20),
        dict(error="stopped", why="Task stopped: the app changed while it ran"),
    ]

    async def call(op, **args):
        if op == "run_task":
            with log.open("a") as fh:
                fh.writelines(json.dumps(r) + "\n" for r in added)
            return dict(task_id=1, state="active")
        return dict(state=states.pop(0))

    run = asyncio.run(card.run_one(dict(id="x", ask="do it"), log, call))
    assert (run["state"], run["steps"], run["failed_steps"], run["approvals"]) == ("stopped", 2, 1, 1)
    assert (run["tokens_in"], run["tokens_out"]) == (900, 20)
    assert run["why"] == "Task stopped: the app changed while it ran"


def test_a_task_that_never_ends_is_stopped(card, tmp_path):
    ops = []

    async def call(op, **args):
        ops.append(op)
        return dict(task_id=1, state="active")

    run = asyncio.run(card.run_one(dict(id="x", ask="do it"), tmp_path / "none", call, limit_s=0))
    assert run["state"] == "timeout" and ops[-1] == "stop"


def test_the_summary_counts_what_ended_without_a_reason(card):
    base = dict(id="a", seconds=2.0, approvals=1, tokens_in=10, tokens_out=1, steps=1, failed_steps=0)
    text = card.summary(
        [
            dict(base, worked=True, state="done", why=None),
            dict(base, worked=False, state="stopped", why=None),
            dict(base, worked=False, state="stopped", why="Task stopped: you said no to a click"),
        ]
    )
    assert "a                1/3  Task stopped: you said no to a click" in text
    assert "1 of 3 worked (33%)" in text and "1 ended without a reason" in text


def answers(card, monkeypatch, tmp_path, logs=True):
    """main() with its questions, waits and runs recorded instead of real."""
    seen = []
    monkeypatch.setattr(card, "DATA", tmp_path)
    monkeypatch.setattr(card, "logging_on", lambda: logs)
    monkeypatch.setattr("builtins.input", lambda _: seen.append("asked") or "y")
    monkeypatch.setattr(card.time, "sleep", lambda s: seen.append(s))

    async def run_one(task, log):
        seen.append(task["id"])
        log.write_text("{}\n")
        base = dict(id=task["id"], state="done", seconds=1.0, why=None, approvals=0)
        return dict(base, tokens_in=1, tokens_out=1, steps=1, failed_steps=0)

    monkeypatch.setattr(card, "run_one", run_one)
    return seen


def test_there_is_time_to_bring_the_right_window_forward(card, monkeypatch, tmp_path):
    # Return is pressed in the terminal, which would otherwise be the app acted on.
    seen = answers(card, monkeypatch, tmp_path)
    assert card.main(["--paid", "--only", "open-site", "--runs", "1", "--wait", "3"]) == 0
    assert seen == ["asked", 1, 1, 1, "open-site", "asked"]


def test_the_request_after_sleep_is_sent_at_once(card, monkeypatch, tmp_path):
    seen = answers(card, monkeypatch, tmp_path)
    assert card.main(["--paid", "--only", "after-sleep", "--runs", "1"]) == 0
    assert seen == ["asked", "after-sleep", "asked"]


def test_a_first_run_needs_the_log_setting_not_an_earlier_log(card, monkeypatch, tmp_path, capsys):
    seen = answers(card, monkeypatch, tmp_path, logs=False)
    assert card.main(["--paid", "--only", "open-site", "--runs", "1"]) == 1
    assert seen == [] and "log_outcomes = true" in capsys.readouterr().err


def test_tokens_the_cache_served_and_stored_are_counted_apart(card):
    # They are billed at other rates than tokens_in, so cost needs all three.
    rows = [dict(turn=1, tokens_in=40, tokens_out=9, tokens_stored=960), dict(turn=2, tokens_in=50, tokens_cached=960)]
    got = card.measure(rows)
    assert (got["tokens_in"], got["tokens_cached"], got["tokens_stored"]) == (90, 960, 960)
    run = dict(got, id="a", seconds=2.0, worked=True, state="done")
    assert "90 tokens in (and 960 from the cache, 960 stored in it) and 9 out" in card.summary([run])


def test_a_card_from_before_the_cache_counts_still_shows(card):
    old = dict(id="a", seconds=2.0, approvals=0, tokens_in=10, tokens_out=1, steps=1, failed_steps=0)
    text = card.summary([dict(old, worked=True, state="done", why=None)])
    assert "10 tokens in and 1 out" in text


def test_a_task_that_ended_in_error_says_why_and_turns_planned_again_are_counted(card):
    rows = [
        dict(turn=1, tokens_in=4, tokens_out=175),
        dict(retry=2, why="the planner returned no text (the model stopped with end_turn)"),
        dict(error="error", why="the planner returned no text (the model stopped with end_turn)"),
    ]
    got = card.measure(rows)
    assert got["why"] == "the planner returned no text (the model stopped with end_turn)" and got["retries"] == 1
    assert card.measure([dict(turn=1, tokens_in=1, tokens_out=1)])["retries"] == 0


def test_the_time_to_the_first_action_is_read_from_its_row(card):
    rows = [
        dict(step="click", gate="allow"),
        dict(ran="click", ok=True, ms=4),
        dict(first_action_ms=1250, id=3, via="text", instant=False),
        dict(ran="click", ok=True, ms=4),
    ]
    got = card.measure(rows)
    assert got["first_action_s"] == 1.25 and got["steps"] == 2
    assert card.measure([dict(ran="click", ok=True, ms=4)])["first_action_s"] is None


def test_the_summary_gives_the_median_first_action_next_to_the_median_time(card):
    base = dict(id="a", approvals=0, tokens_in=10, tokens_out=1, steps=1, failed_steps=0, worked=True, state="done")
    runs = [
        dict(base, seconds=4.0, first_action_s=0.5),
        dict(base, seconds=6.0, first_action_s=1.5),
        dict(base, seconds=8.0, first_action_s=None),  # it never acted: not in that median
    ]
    assert "median 6.0 s (first action 1.0 s)," in card.summary(runs)


def test_a_card_from_before_first_action_times_still_shows(card):
    old = dict(id="a", seconds=2.0, approvals=0, tokens_in=10, tokens_out=1, steps=1, failed_steps=0)
    text = card.summary([dict(old, worked=True, state="done", why=None)])
    assert "median 2.0 s, 0 approvals" in text and "first action" not in text


def test_a_run_is_priced_by_the_same_table_as_the_app(card):
    from freefall.pricing import Spend

    rows = [
        dict(turn=1, model="openrouter:anthropic/claude-haiku-5.5", tokens_in=4000, tokens_out=120, tokens_stored=3000),
        dict(ran="click", ok=True, ms=3),
        dict(turn=2, model="openrouter:anthropic/claude-haiku-5.5", tokens_in=200, tokens_out=40, tokens_cached=3000),
    ]
    got = card.measure(rows)
    assert got["usd"] == Spend.of(rows).usd > 0 and got["unpriced_tokens"] == 0
    run = dict(got, id="a", seconds=2.0, worked=True, state="done")
    assert "$0.0009 in all" in card.summary([run])


def test_a_model_with_no_price_is_counted_in_tokens_not_dollars(card):
    got = card.measure([dict(turn=1, model="deepseek:deepseek-flash", tokens_in=300, tokens_out=20)])
    assert got["usd"] is None and got["unpriced_tokens"] == 320
    run = dict(got, id="a", seconds=2.0, worked=True, state="done", why=None)
    text = card.summary([run])
    assert "$" not in text and "1 run with no known price" in text
