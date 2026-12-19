"""Handing coding work to a headless coding agent (src/freefall/handoff.py):
which requests count, which folder a spoken project name picks, which
commands are refused, and the one sentence the user hears at the end."""

import json
import os
from pathlib import Path

import pytest

from freefall import handoff
from freefall.handoff import Folder, Refusal, Settings

FOLDERS = (
    Folder("airborne", "/Homes/me/projects/airborne"),
    Folder("notebook", "/Homes/me/notebook"),
    Folder("Acme-Web-Dev", "/Homes/me/projects/Acme-Web-Dev"),
)


# ------------------------------------------------------------------ detection


@pytest.mark.parametrize(
    ("text", "task"),
    [
        (
            "ask Claude Code to fix the failing test in my airborne project",
            "fix the failing test in my airborne project",
        ),
        (
            "Ask Claude Code to fix the failing test in my airborne project.",
            "fix the failing test in my airborne project.",
        ),
        ("have Claude Code add a README in notebook", "add a README in notebook"),
        ("tell the coding agent to bump the version in my notebook repo", "bump the version in my notebook repo"),
        ("please ask claude code to run the linter in airborne", "run the linter in airborne"),
        ("can you ask Claude Code to tidy the imports in airborne", "tidy the imports in airborne"),
        ("Hey Airborne, ask Claude Code to fix the build in airborne", "fix the build in airborne"),
        ("get claude-code to rename the module in airborne", "rename the module in airborne"),
        ("ask codex to fix the typo in airborne", "fix the typo in airborne"),
        ("ask Claude Code to", ""),
    ],
)
def test_only_explicit_phrasings_hand_work_over(text, task):
    found = handoff.detect(text)
    assert found is not None
    assert found.task == task


@pytest.mark.parametrize(
    "text",
    [
        "open claude code",
        "fix the failing test in my airborne project",
        "what is claude code",
        "ask Claude to fix the failing test",  # Claude alone is not the coding agent
        "tell mum to call claude code later",
        "scroll down",
        "search for ask claude code to fix tests",
        "I want to ask Claude Code to fix it",  # not at the start: a normal request
        "have Claude Code's window go full screen",  # about the app, not work for it
        "",
    ],
)
def test_anything_else_stays_a_normal_request(text):
    assert handoff.detect(text) is None


# ------------------------------------------------------------- folder match


@pytest.mark.parametrize(
    ("task", "name"),
    [
        ("fix the failing test in my airborne project", "airborne"),
        ("fix the failing test in the Airborne repo", "airborne"),
        ("fix the failing test in airborne", "airborne"),
        ("fix the failing test in air borne", "airborne"),  # how speech splits a name
        ("bump the version for notebook", "notebook"),
        ("fix the nav bar in my acme web dev project", "Acme-Web-Dev"),
        ("in my airborne project, fix the failing test", "airborne"),
    ],
)
def test_the_spoken_project_name_picks_a_listed_folder(task, name):
    assert handoff.match_folder(task, FOLDERS).name == name


def test_no_listed_project_named_is_refused_with_the_name_heard():
    with pytest.raises(Refusal) as err:
        handoff.match_folder("fix the failing test in my telegram project", FOLDERS)
    assert "telegram" in str(err.value)
    assert "Settings > Coding agent" in str(err.value)


def test_a_request_that_names_no_project_is_refused_and_says_how():
    with pytest.raises(Refusal) as err:
        handoff.match_folder("fix the failing test", FOLDERS)
    assert "which project" in str(err.value)
    assert "airborne" in str(err.value)  # the names the user can say


def test_a_name_inside_the_task_is_not_a_project_without_in_or_project():
    # "notebook" is only part of what to do here, not where.
    with pytest.raises(Refusal):
        handoff.match_folder("rename notebook to journal", FOLDERS)


def test_an_empty_folder_list_is_refused():
    with pytest.raises(Refusal) as err:
        handoff.match_folder("fix it in airborne", ())
    assert "No project folders" in str(err.value)


def test_two_folders_with_the_same_name_are_refused():
    twins = (Folder("app", "/a/app"), Folder("app", "/b/app"))
    with pytest.raises(Refusal) as err:
        handoff.match_folder("fix it in my app project", twins)
    assert "more than one" in str(err.value)


def test_the_longest_listed_name_wins_over_a_shorter_one_inside_it():
    folders = (Folder("web", "/w"), Folder("web dev", "/wd"))
    assert handoff.match_folder("fix it in my web dev project", folders).path == "/wd"


def test_two_different_listed_projects_in_one_request_are_refused():
    # Neither name is part of the other: the agent would run in only one of
    # them, picked by name length, so nothing runs.
    with pytest.raises(Refusal) as err:
        handoff.match_folder("copy the logo from my notebook project into my airborne project", FOLDERS)
    assert "more than one" in str(err.value)
    # Folder names come from the folder itself (Settings cannot rename them):
    # the reason never asks for a rename.
    assert "Rename" not in str(err.value)


# ----------------------------------------------------------------- settings


def test_settings_are_off_unless_enabled():
    assert handoff.parse_settings(None) is None
    assert handoff.parse_settings({}) is None
    assert handoff.parse_settings({"enabled": False, "folders": [{"name": "a", "path": "/a"}]}) is None


def test_settings_take_folders_a_command_and_a_time_limit():
    s = handoff.parse_settings(
        {
            "enabled": True,
            "folders": [{"name": " airborne ", "path": "/Homes/me/airborne"}, {"path": "/Homes/me/notebook"}],
            "command": ["codex", "exec", "--sandbox", "workspace-write"],
            "timeout_s": 120,
        }
    )
    assert s == Settings(
        folders=(Folder("airborne", "/Homes/me/airborne"), Folder("notebook", "/Homes/me/notebook")),
        command=("codex", "exec", "--sandbox", "workspace-write"),
        timeout_s=120.0,
    )


def test_settings_default_to_claude_code_in_print_mode_with_edits_in_the_folder_only():
    s = handoff.parse_settings({"enabled": True, "folders": []})
    assert s.command == handoff.DEFAULT_COMMAND
    assert s.command[:2] == ("claude", "-p")
    assert "acceptEdits" in s.command
    assert handoff.check_command(s.command) is None
    assert s.timeout_s == handoff.DEFAULT_TIMEOUT_S


@pytest.mark.parametrize(
    "raw",
    [
        {"enabled": True, "folders": [{"name": "a", "path": "relative/path"}]},
        {"enabled": True, "folders": "/a"},
        {"enabled": True, "folders": [], "command": "claude -p"},
        {"enabled": True, "folders": [], "command": []},
        {"enabled": True, "folders": [], "command": ["claude", 3]},
        {"enabled": True, "folders": [], "timeout_s": "soon"},
        {"enabled": True, "folders": [], "unknown": 1},
        {"enabled": "yes", "folders": []},
    ],
)
def test_malformed_settings_are_rejected(raw):
    with pytest.raises(ValueError):
        handoff.parse_settings(raw)


def test_the_time_limit_is_kept_within_bounds():
    low = handoff.parse_settings({"enabled": True, "folders": [], "timeout_s": 1})
    high = handoff.parse_settings({"enabled": True, "folders": [], "timeout_s": 10**9})
    assert low.timeout_s == handoff.MIN_TIMEOUT_S
    assert high.timeout_s == handoff.MAX_TIMEOUT_S


def test_settings_from_the_command_line_are_json():
    raw = json.dumps({"enabled": True, "folders": [{"name": "a", "path": "/a"}]})
    assert handoff.settings_from_arg(raw).folders == (Folder("a", "/a"),)
    assert handoff.settings_from_arg("off") is None
    with pytest.raises(ValueError):
        handoff.settings_from_arg("{not json")


# ------------------------------------------------------------------ command


@pytest.mark.parametrize(
    "command",
    [
        ("claude", "-p", "--dangerously-skip-permissions"),
        ("claude", "-p", "--permission-mode", "bypassPermissions"),
        ("claude", "-p", "--permission-mode=bypassPermissions"),
        ("codex", "exec", "--dangerously-bypass-approvals-and-sandbox"),
        ("codex", "exec", "--yolo"),
        ("codex", "exec", "--sandbox", "danger-full-access"),
        # Quoted or nested values ("-c" config, a settings JSON) are caught too.
        ("codex", "exec", "-c", 'sandbox_mode="danger-full-access"'),
        ("claude", "-p", "--settings", '{"permissions": {"defaultMode": "bypassPermissions"}}'),
        ("/bin/sh", "-c", "claude -p"),
        ("bash", "-c", "claude"),
        ("env", "claude", "-p"),
        ("",),
    ],
)
def test_commands_that_skip_permission_checks_or_run_a_shell_are_refused(command):
    assert handoff.check_command(command) is not None


def test_the_request_is_one_argument_after_end_of_options():
    hostile = '--dangerously-skip-permissions; rm -rf ~ $(touch pwned) `id` "quoted"\nnext line'
    argv = handoff.build_argv(("claude", "-p"), "/usr/local/bin/claude", hostile)
    assert argv == ["/usr/local/bin/claude", "-p", "--", hostile]
    # A command that already ends its options is not given a second "--".
    assert handoff.build_argv(("x", "--"), "/bin/x", "t") == ["/bin/x", "--", "t"]


def test_the_agent_gets_no_api_keys_and_no_brain_settings():
    env = handoff.child_env(
        {
            "PATH": "/usr/bin",
            "HOME": "/Homes/me",
            "ANTHROPIC_API_KEY": "sk-ant-x",
            "OPENAI_API_KEY": "sk-x",
            "CLAUDE_API_KEY": "c",
            "ANTHROPIC_AUTH_TOKEN": "t",
            "FREEFALL_OWNER_TOKEN": "o",
            "FREEFALL_APP_KEYS": "OPENAI_API_KEY",
            "LANG": "en_US.UTF-8",
        }
    )
    assert env["HOME"] == "/Homes/me" and env["LANG"] == "en_US.UTF-8"
    assert not [k for k in env if k.endswith("_API_KEY") or k.startswith("FREEFALL_") or k == "ANTHROPIC_AUTH_TOKEN"]
    # Where agent command line tools usually live, so the app's short PATH still finds them.
    assert env["PATH"].split(os.pathsep)[0] == "/usr/bin"
    assert "/Homes/me/.local/bin" in env["PATH"].split(os.pathsep)


def test_the_program_is_found_on_the_path_or_must_be_an_executable_file(tmp_path):
    exe = tmp_path / "agent"
    exe.write_text("#!/bin/sh\n")
    exe.chmod(0o755)
    plain = tmp_path / "notes.txt"
    plain.write_text("")
    assert handoff.find_program(str(exe), {"PATH": ""}) == str(exe)
    assert handoff.find_program("agent", {"PATH": str(tmp_path)}) == str(exe)
    if os.name != "nt":  # Windows has no execute bit: every file passes os.access(X_OK)
        assert handoff.find_program(str(plain), {"PATH": ""}) is None
    assert handoff.find_program("no-such-agent-here", {"PATH": str(tmp_path)}) is None
    # A relative PATH entry (the working folder) is never searched.
    assert handoff.find_program("agent", {"PATH": "."}) is None


def test_a_folder_that_holds_the_home_folder_is_refused(tmp_path, monkeypatch):
    home = tmp_path / "Users" / "me"
    project = home / "projects" / "airborne"
    project.mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("USERPROFILE", str(home))  # Path.home() reads this on Windows
    assert handoff.check_folder(Folder("airborne", str(project))) is None
    for wide in (home, tmp_path / "Users", Path("/")):
        assert "home folder" in handoff.check_folder(Folder("x", str(wide)))


def test_agent_names_for_the_spoken_summary():
    assert handoff.agent_name(("claude", "-p")) == "Claude Code"
    assert handoff.agent_name(("/opt/homebrew/bin/codex", "exec")) == "Codex"
    assert handoff.agent_name(("/tmp/fake-agent",)) == "fake-agent"


# ------------------------------------------------------------------ summary


def test_claude_json_output_gives_its_first_sentence():
    out = json.dumps(
        {
            "type": "result",
            "subtype": "success",
            "is_error": False,
            "result": "Fixed the failing test by updating the fixture path. I also ran the suite.\n\n- tests pass",
        }
    )
    r = handoff.summarize(out, "", 0)
    assert r.ok
    assert r.sentence == "Fixed the failing test by updating the fixture path."
    assert "I also ran the suite" in r.output


def test_markdown_is_dropped_from_the_spoken_sentence():
    r = handoff.summarize("## Summary\n\n**Renamed** `foo` to `bar` in `src/x.py`.\nMore.", "", 0)
    assert r.sentence == "Renamed foo to bar in src/x.py."


def test_a_long_first_sentence_is_cut_at_a_word():
    r = handoff.summarize("word " * 200, "", 0)
    assert len(r.sentence) <= handoff.SENTENCE_CHARS
    assert r.sentence.endswith("...")


def test_an_error_result_or_exit_code_is_not_ok():
    err = json.dumps({"type": "result", "subtype": "error_max_turns", "is_error": True, "result": "Ran out of turns."})
    assert not handoff.summarize(err, "", 0).ok
    bad = handoff.summarize("", "error: not logged in\n", 1)
    assert not bad.ok
    assert bad.sentence == "error: not logged in"
    assert "not logged in" in bad.output


def test_jsonl_output_uses_the_last_result_or_agent_message():
    lines = [
        json.dumps({"type": "thread.started"}),
        json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": "Bumped the version to 2.1."}}),
    ]
    assert handoff.summarize("\n".join(lines), "", 0).sentence == "Bumped the version to 2.1."


def test_the_history_copy_of_the_output_is_capped():
    r = handoff.summarize("x" * (handoff.HISTORY_CHARS * 3), "", 0)
    assert len(r.output) <= handoff.HISTORY_CHARS + 40


def test_the_json_the_mac_app_sends_reads_as_on():
    # app/Sources/FreefallCore/CodingAgent.swift serveArguments: sorted keys, no timeout.
    sent = (
        '{"command":["claude","-p","--output-format","json","--permission-mode","acceptEdits"],'
        '"enabled":true,"folders":[{"name":"airborne","path":"/Homes/me/projects/airborne"}]}'
    )
    s = handoff.settings_from_arg(sent)
    assert s == Settings(folders=(Folder("airborne", "/Homes/me/projects/airborne"),), command=handoff.DEFAULT_COMMAND)
