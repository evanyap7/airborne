"""Handing coding work to a coding agent from a session (server/session.py
`start_handoff`). Every test runs a fake agent written into a temporary
folder: never the real claude or codex tools."""

import asyncio
import contextlib
import json
import os
import sys
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

from freefall import handoff
from freefall.config import Config, load_config
from freefall.server.session import Session

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="process groups and #! scripts are POSIX")

REQUEST = "ask Claude Code to fix the failing test in my airborne project"

FAKE_AGENT = """#!{python}
import json, os, subprocess, sys, time
record = {record!r}
with open(record, "w") as f:
    json.dump({{"argv": sys.argv, "cwd": os.getcwd(), "env": dict(os.environ)}}, f)
behaviour = {behaviour!r}
if behaviour == "ok":
    print(json.dumps({{"type": "result", "is_error": False,
                      "result": "Fixed the failing test by updating the fixture. Then I ran the suite."}}))
elif behaviour == "fail":
    print("error: not signed in", file=sys.stderr)
    sys.exit(3)
elif behaviour == "hang":
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
    with open(record + ".child", "w") as f:
        f.write(str(child.pid))
    time.sleep(120)
"""


def write_agent(tmp_path, behaviour="ok"):
    record = tmp_path / "agent-record.json"
    exe = tmp_path / "bin" / "fake-agent"
    exe.parent.mkdir()
    exe.write_text(FAKE_AGENT.format(python=sys.executable, record=str(record), behaviour=behaviour))
    exe.chmod(0o755)
    return exe, record


def settings(tmp_path, exe, **extra):
    project = tmp_path / "projects" / "airborne"
    project.mkdir(parents=True, exist_ok=True)
    raw = {
        "enabled": True,
        "folders": [{"name": "airborne", "path": str(project)}],
        "command": [str(exe), "-p", "--output-format", "json"],
    }
    raw.update(extra)
    return raw, project


def make_session(raw, *, owner=True, mode="background", confirmations=False):
    events = []

    async def send(message):
        events.append(json.loads(message))

    cfg = Config(provider="fake", decider="fake", stt="fake")
    cfg.handoff = raw
    s = Session(cfg, ws=SimpleNamespace(send=send))
    s.owner = owner
    s.modes = {"dry-run", "background", "drive", "guide"}
    s.mode = mode
    s.confirmations = confirmations
    return s, events


def of(events, kind):
    return [e["data"] for e in events if e["type"] == kind]


async def finished(session):
    await asyncio.wait_for(session.job, 20)


def gone(pid, wait_s=5.0):
    deadline = time.monotonic() + wait_s
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.05)
    return False


# ----------------------------------------------------------------- it runs


def test_the_agent_runs_in_the_listed_folder_and_its_summary_is_spoken(tmp_path, monkeypatch):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-ant-test-not-real")
    exe, record = write_agent(tmp_path)
    raw, project = settings(tmp_path, exe)

    async def run():
        s, events = make_session(raw)
        try:
            t = await s.start(REQUEST, user=True)
            assert t["state"] == "active"
            await finished(s)
            seen = json.loads(record.read_text())
            assert Path(seen["cwd"]).resolve() == project.resolve()
            task = REQUEST.removeprefix("ask Claude Code to ")
            assert seen["argv"][1:] == ["-p", "--output-format", "json", "--", task]
            assert "ANTHROPIC_API_KEY" not in seen["env"]

            said = of(events, "say")
            summary = "fake-agent finished in airborne: Fixed the failing test by updating the fixture."
            assert said == [{"text": summary}]
            last = of(events, "task.updated")[-1]
            assert last["state"] == "done" and last["origin"] == "user"
            assert said[0]["text"] in last["notes"]
            # The full output is kept with the task (History in the app).
            assert any("Then I ran the suite." in n for n in last["notes"])
            labels = [e["label"] for e in of(events, "computer.label.updated")]
            assert "Working" in labels and labels[-1] == "Listening"
            assert not of(events, "error") and not of(events, "confirm.request")
        finally:
            await s.close()

    asyncio.run(run())


def test_a_failing_agent_is_spoken_and_the_task_is_stopped(tmp_path):
    exe, _ = write_agent(tmp_path, "fail")
    raw, _ = settings(tmp_path, exe)

    async def run():
        s, events = make_session(raw)
        try:
            t = await s.start(REQUEST, user=True)
            await finished(s)
            assert of(events, "say") == [{"text": "fake-agent did not finish in airborne: error: not signed in"}]
            last = of(events, "task.updated")[-1]
            assert last["task_id"] == t["task_id"] and last["state"] == "stopped"
            assert any("not signed in" in n for n in last["notes"])
        finally:
            await s.close()

    asyncio.run(run())


# -------------------------------------------------------------- refusals


def refused(raw, text=REQUEST, record=None, user=True, **session):
    async def run():
        s, events = make_session(raw, **session)
        try:
            t = await s.start(text, user=user)
            await finished(s)
            errors = of(events, "error")
            assert len(errors) == 1 and errors[0]["code"] == "handoff"
            assert of(events, "task.updated")[-1]["state"] == "stopped"
            assert s.describe(s.tasks.get(t["task_id"]))["state"] == "stopped"
            assert not of(events, "say")
            return errors[0]["message"]
        finally:
            await s.close()

    message = asyncio.run(run())
    if record is not None:
        assert not record.exists(), "the agent must not have run"
    return message


def test_it_is_off_until_turned_on(tmp_path):
    exe, record = write_agent(tmp_path)
    message = refused({}, record=record)
    assert "off" in message and "Settings > Coding agent" in message
    raw, _ = settings(tmp_path, exe, enabled=False)
    assert "off" in refused(raw, record=record)


def test_a_config_file_cannot_turn_it_on(tmp_path):
    cfg_file = tmp_path / "config.toml"
    cfg_file.write_text('[handoff]\nenabled = true\nfolders = [{name = "x", path = "/tmp"}]\n')
    assert load_config(cfg_file).handoff == {}


def test_only_the_app_that_started_the_brain_can_use_it(tmp_path):
    exe, record = write_agent(tmp_path)
    raw, _ = settings(tmp_path, exe)
    assert "app that started" in refused(raw, record=record, owner=False)


def test_requests_not_typed_or_said_by_the_user_are_refused(tmp_path):
    # An MCP client, the Live model or a History replay starts tasks with user=False.
    exe, record = write_agent(tmp_path)
    raw, _ = settings(tmp_path, exe)
    assert "type or say" in refused(raw, record=record, user=False)


def test_a_project_that_is_not_listed_is_refused(tmp_path):
    exe, record = write_agent(tmp_path)
    raw, _ = settings(tmp_path, exe)
    message = refused(raw, "ask Claude Code to delete everything in my home project", record=record)
    assert "No project called home" in message
    message = refused(raw, "ask Claude Code to fix the failing test", record=record)
    assert "Say which project" in message


def test_a_listed_folder_that_is_gone_is_refused(tmp_path):
    exe, record = write_agent(tmp_path)
    raw, project = settings(tmp_path, exe)
    project.rmdir()
    assert "missing" in refused(raw, record=record)


def test_a_command_that_skips_permission_checks_is_refused(tmp_path):
    exe, record = write_agent(tmp_path)
    raw, _ = settings(tmp_path, exe, command=[str(exe), "-p", "--dangerously-skip-permissions"])
    assert "permission checks" in refused(raw, record=record)


def test_a_missing_agent_program_is_refused(tmp_path):
    raw, _ = settings(tmp_path, tmp_path / "nowhere" / "claude")
    assert "Could not find" in refused(raw)


def test_dry_run_and_guide_never_start_the_agent(tmp_path):
    exe, record = write_agent(tmp_path)
    raw, _ = settings(tmp_path, exe)
    assert "Dry run" in refused(raw, record=record, mode="dry-run")
    assert "Guide" in refused(raw, record=record, mode="guide")


# -------------------------------------------------------------- approval


def approval(tmp_path, reply, monkeypatch=None):
    exe, record = write_agent(tmp_path)
    raw, project = settings(tmp_path, exe)

    async def run():
        s, events = make_session(raw, confirmations=True)
        try:
            await s.start(REQUEST, user=True)
            for _ in range(200):
                if of(events, "confirm.request"):
                    break
                await asyncio.sleep(0.01)
            ask = of(events, "confirm.request")
            assert len(ask) == 1
            assert str(project) in ask[0]["summary"] and "fix the failing test" in ask[0]["summary"]
            assert ask[0]["cmd_id"] is None
            labels = [e["label"] for e in of(events, "computer.label.updated")]
            assert labels[-1] == "Waiting for you"
            assert not record.exists(), "nothing runs before the answer"
            if reply is not None:
                data = {"confirm_id": ask[0]["confirm_id"], "approved": reply}
                await s.receive(json.dumps({"type": "confirm.reply", "data": data}))
            await finished(s)
            return events
        finally:
            await s.close()

    return asyncio.run(run()), record


def test_with_approvals_on_it_asks_first_and_runs_on_yes(tmp_path):
    events, record = approval(tmp_path, True)
    assert record.exists()
    assert of(events, "say")[0]["text"].startswith("fake-agent finished in airborne")


def test_with_approvals_on_a_no_never_starts_the_agent(tmp_path):
    events, record = approval(tmp_path, False)
    assert not record.exists()
    assert "Not approved" in of(events, "error")[0]["message"]


def test_with_approvals_on_no_answer_never_starts_the_agent(tmp_path, monkeypatch):
    monkeypatch.setattr("freefall.server.session.CONFIRM_WAIT_S", 0.3)
    events, record = approval(tmp_path, None)
    assert not record.exists()
    assert "No answer" in of(events, "error")[0]["message"]


# ------------------------------------------------- stop, timeout, busy


def test_a_stop_word_ends_the_agent_and_its_children(tmp_path):
    exe, record = write_agent(tmp_path, "hang")
    raw, _ = settings(tmp_path, exe)
    child_file = Path(str(record) + ".child")

    async def run():
        s, events = make_session(raw)
        try:
            t = await s.start(REQUEST, user=True)
            for _ in range(500):
                if child_file.exists() and child_file.read_text():
                    break
                await asyncio.sleep(0.02)
            child = int(child_file.read_text())
            with pytest.raises(ValueError, match="busy"):
                await s.start("ask Claude Code to do more in airborne", user=True)
            started = time.monotonic()
            await s.heard("stop")  # the app's on-device transcript, handled like spoken words
            assert time.monotonic() - started < 10
            assert s.job.done()
            assert s.describe(s.tasks.get(t["task_id"]))["state"] == "stopped"
            assert not handoff._running
            assert not of(events, "say")
            return child
        finally:
            await s.close()

    child = asyncio.run(run())
    assert gone(child), "the agent's child process must end with it"


def test_the_agent_is_stopped_at_its_time_limit(tmp_path, monkeypatch):
    monkeypatch.setattr(handoff, "MIN_TIMEOUT_S", 0.0)
    exe, record = write_agent(tmp_path, "hang")
    raw, _ = settings(tmp_path, exe, timeout_s=1.0)
    child_file = Path(str(record) + ".child")

    async def run():
        s, events = make_session(raw)
        try:
            t = await s.start(REQUEST, user=True)
            await finished(s)
            said = of(events, "say")
            assert len(said) == 1 and "time limit" in said[0]["text"]
            assert s.describe(s.tasks.get(t["task_id"]))["state"] == "stopped"
            assert not handoff._running
        finally:
            await s.close()

    asyncio.run(run())
    assert gone(int(child_file.read_text()))


# ---------------------------------------------------------- argument safety


@pytest.mark.parametrize(
    "task",
    [
        "--dangerously-skip-permissions fix it in my airborne project",
        "fix it in my airborne project; touch pwned-semicolon",
        "fix it in my airborne project $(touch pwned-subshell) `touch pwned-backtick`",
        "fix it in my airborne project' && touch pwned-quote && echo '",
        'fix it in my airborne project" | touch pwned-pipe #',
        "fix it in my airborne project\ntouch pwned-newline",
    ],
)
def test_hostile_request_text_is_one_argument_and_never_runs(tmp_path, task):
    exe, record = write_agent(tmp_path)
    raw, project = settings(tmp_path, exe)

    async def run():
        s, events = make_session(raw)
        try:
            await s.start("ask Claude Code to " + task, user=True)
            await finished(s)
            return events
        finally:
            await s.close()

    events = asyncio.run(run())
    argv = json.loads(record.read_text())["argv"]
    assert argv[-2:] == ["--", task]
    for place in (tmp_path, project, Path.cwd()):
        assert not list(place.glob("pwned*"))
    assert of(events, "say")


# ------------------------------------------------------------- serve flag


def test_serve_takes_the_settings_from_the_app_as_json():
    from freefall.cli import build_parser, handoff_note

    raw = {"enabled": True, "folders": [{"name": "airborne", "path": "/Homes/me/airborne"}]}
    args = build_parser().parse_args(["serve", "--handoff", json.dumps(raw)])
    cfg = Config()
    assert handoff_note(cfg, args.handoff) == "a coding agent can be handed work in 1 listed folder"
    assert cfg.handoff == raw
    assert build_parser().parse_args(["serve"]).handoff is None


def test_serve_keeps_it_off_when_the_settings_cannot_be_read():
    from freefall.cli import handoff_note

    cfg = Config()
    note = handoff_note(cfg, "{broken")
    assert note.startswith("handing work to a coding agent is off:")
    assert cfg.handoff == {}
    assert handoff_note(cfg, "off") is None and cfg.handoff == {}


def test_using_the_mac_while_the_agent_works_is_not_a_takeover_but_esc_twice_stops_it(tmp_path):
    # Drive and Dry-run clients report any key or click during "Working" as a
    # takeover. The agent works in files, so only Esc twice, Stop or a stop
    # word end it.
    exe, record = write_agent(tmp_path, "hang")
    raw, _ = settings(tmp_path, exe)
    child_file = Path(str(record) + ".child")

    async def run():
        s, events = make_session(raw, mode="drive")
        s.consent = True
        try:
            t = await s.start(REQUEST, user=True)
            for _ in range(500):
                if child_file.exists() and child_file.read_text():
                    break
                await asyncio.sleep(0.02)
            nack = {"scope": "user-input", "cmd_ids": [], "released": []}
            await s.receive(json.dumps({"type": "computer.input.nack", "data": nack}))
            await asyncio.sleep(0.2)
            assert not s.job.done() and handoff._running
            nack = {"scope": "escape", "cmd_ids": [], "released": []}
            await s.receive(json.dumps({"type": "computer.input.nack", "data": nack}))
            assert s.job.done() and not handoff._running
            assert s.describe(s.tasks.get(t["task_id"]))["state"] == "stopped"
        finally:
            await s.close()

    asyncio.run(run())
    assert gone(int(child_file.read_text()))


BRAIN = """
import asyncio, sys
from freefall import handoff
asyncio.run(handoff.run([sys.argv[1]], sys.argv[2], {{"PATH": "/usr/bin:/bin"}}, 120))
"""

HANGING_AGENT = """#!{python}
import os, subprocess, sys, time
child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
with open({pids!r} + ".tmp", "w") as f:
    f.write(f"{{os.getpid()}} {{child.pid}}")
os.rename({pids!r} + ".tmp", {pids!r})
time.sleep(120)
"""


def test_the_agent_ends_when_the_brain_is_sent_sigterm(tmp_path):
    # The app stops its brain with SIGTERM (Quit, or a restart for new
    # settings). The agent runs in its own process group, so it must be ended
    # on the way out, or it keeps changing files with no time limit.
    import signal
    import subprocess

    pids = tmp_path / "agent.pids"
    exe = tmp_path / "hanging-agent"
    exe.write_text(HANGING_AGENT.format(python=sys.executable, pids=str(pids)))
    exe.chmod(0o755)
    brain_py = tmp_path / "brain.py"
    brain_py.write_text(BRAIN.format())
    src = str(Path(handoff.__file__).resolve().parent.parent)
    env = {**os.environ, "PYTHONPATH": src}
    brain = subprocess.Popen([sys.executable, str(brain_py), str(exe), str(tmp_path)], env=env)
    try:
        deadline = time.monotonic() + 20
        while not pids.exists() and time.monotonic() < deadline and brain.poll() is None:
            time.sleep(0.05)
        assert pids.exists(), "the fake agent never started"
        agent, child = (int(p) for p in pids.read_text().split())
        brain.send_signal(signal.SIGTERM)
        brain.wait(10)
        assert brain.returncode == -signal.SIGTERM  # still ends as SIGTERM always did
        assert gone(agent) and gone(child), "the agent and its child must end with the brain"
    finally:
        if brain.poll() is None:
            brain.kill()
        if pids.exists():
            for pid in (int(p) for p in pids.read_text().split()):
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)


STUBBORN_AGENT = """#!{python}
import os, signal, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
with open({pid!r} + ".tmp", "w") as f:
    f.write(str(os.getpid()))
os.rename({pid!r} + ".tmp", {pid!r})
time.sleep(120)
"""


def test_a_second_stop_while_the_first_is_ending_the_agent_still_ends_it(tmp_path):
    # Stop, then a stop word a moment later: the second cancel lands while the
    # first waits out SIGTERM. An agent that ignores SIGTERM must still end.
    pid_file = tmp_path / "agent.pid"
    exe = tmp_path / "stubborn-agent"
    exe.write_text(STUBBORN_AGENT.format(python=sys.executable, pid=str(pid_file)))
    exe.chmod(0o755)

    async def run():
        job = asyncio.create_task(handoff.run([str(exe)], str(tmp_path), {"PATH": "/usr/bin:/bin"}, 120))
        for _ in range(500):
            if pid_file.exists():
                break
            await asyncio.sleep(0.02)
        job.cancel()
        await asyncio.sleep(0.3)  # inside the SIGTERM grace
        job.cancel()
        with pytest.raises(asyncio.CancelledError):
            await job
        return int(pid_file.read_text())

    agent = asyncio.run(run())
    try:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:  # killed but maybe not yet reaped: reap it here
            with contextlib.suppress(ChildProcessError):
                if os.waitpid(agent, os.WNOHANG)[0] == agent:
                    break
            time.sleep(0.05)
        assert gone(agent, 0.5), "an agent that ignores SIGTERM must still be killed"
        assert not handoff._running
    finally:
        with contextlib.suppress(ProcessLookupError):
            os.kill(agent, 9)
