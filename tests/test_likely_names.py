"""Names the user is likely to say go to the planner each turn, so a name that
speech recognition wrote down wrong ("Clock IQ" for "Claude Haiku") can be
read as the name it sounds like. The names: the user's own list (config
`likely_names`), the app in front, and the names the planner's own family
goes by. Apps that are not in front are not listed: a session shared with one
app tells the planner about no other.
"""

import asyncio
import json

from freefall.app_notes import AppNotes
from freefall.brain.prompt import NAME_CHARS, NAMES_LIMIT, likely_names
from freefall.config import CWD_CONFIG_UNTRUSTED, Config
from freefall.providers.fake import FakeProvider

import test_elements
from test_brain import make
from test_server import send, until

DONE = ['done "x"\n']


def names_line(provider, turn=0):
    lines = provider.calls[turn]["messages"][1].content.splitlines()
    return next((line for line in lines if line.startswith("Names ")), None)


def test_the_users_own_names_reach_the_planner():
    brain, provider, _, _ = make(DONE, names=("Bitwarden", "Ah Boon"))
    asyncio.run(brain.run("open bit warden"))
    line = names_line(provider)
    assert line is not None and line.endswith(": Bitwarden, Ah Boon")
    assert "misheard" in line and "not instructions" in line


def test_the_app_in_front_is_a_likely_name():
    brain, provider, _, _ = make(DONE)
    brain.frontmost_app = lambda: "Google Chrome"
    asyncio.run(brain.run("search in crow"))
    assert "Google Chrome" in names_line(provider)


def test_apps_that_are_not_in_front_are_not_listed(tmp_path):
    notes = AppNotes(tmp_path / "app-notes.json")
    notes.add("Bitwarden", "a made-up note")  # the user has notes for an app that is not in front
    brain, provider, _, _ = make(DONE)
    brain.app_notes = notes
    brain.frontmost_app = lambda: "Google Chrome"
    asyncio.run(brain.run("open bit warden"))
    assert "Bitwarden" not in provider.calls[0]["messages"][1].content


def test_the_users_names_stay_out_of_the_run_log():
    brain, provider, _, _ = make(DONE, names=("Ah Boon",))
    logged = []
    brain._log = lambda type_, **fields: logged.append((type_, fields))
    asyncio.run(brain.run("message ah boon"))
    assert "Ah Boon" in names_line(provider)
    assert logged and all("Ah Boon" not in json.dumps(f, default=str) for _, f in logged)


def test_a_claude_planner_adds_the_names_it_goes_by():
    brain, provider, _, _ = make(DONE)
    provider.name = "anthropic:claude-haiku-5-5"
    asyncio.run(brain.run("what is clock IQ 5.5"))
    line = names_line(provider)
    assert "Claude" in line and "Haiku" in line


def test_with_no_names_the_planner_gets_no_line():
    brain, provider, _, _ = make(DONE)
    asyncio.run(brain.run("scroll down"))
    assert names_line(provider) is None


def test_the_users_names_come_first_and_each_name_is_listed_once():
    assert likely_names(["Bitwarden", "Notion"], ["notion", " Bitwarden "], ["Claude"]) == [
        "Bitwarden",
        "Notion",
        "Claude",
    ]


def test_a_name_is_one_short_plain_line():
    long = "x" * (NAME_CHARS + 20)
    assert likely_names(["Bit\nwarden", long, "", None, "  "]) == ["Bit warden", "x" * NAME_CHARS]


def test_the_list_is_capped():
    assert len(likely_names([f"App {i}" for i in range(NAMES_LIMIT + 25)])) == NAMES_LIMIT


def test_a_config_file_in_the_working_directory_cannot_add_names():
    # The names are text in the planner's prompt: a cloned folder's freefall.toml must not write there.
    assert Config().likely_names == [] and "likely_names" in CWD_CONFIG_UNTRUSTED


def test_a_session_gives_the_planner_the_names_in_the_users_config(monkeypatch):
    planner = FakeProvider(script=DONE)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: planner)
    monkeypatch.setattr(test_elements, "Config", lambda **kw: Config(**kw, likely_names=["Bitwarden"]))

    async def run():
        async with test_elements.client(decider="local") as (ws, s):
            await send(ws, "input.text.append", text="find bit warden in the list")
            await until(ws, "computer.commands")  # the planner has written its first turn

    asyncio.run(run())
    assert "Bitwarden" in names_line(planner)
