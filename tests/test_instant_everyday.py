"""Everyday single-step requests that run with no model: switch to an app,
reopen a closed tab, a new window, reset the zoom, the top or bottom of the
page, and more ways to say the tab, back, forward, reload and zoom keys.
Each matches only as the whole request; anything longer goes to the model.
Nothing that quits, closes, sends, deletes or pays is ever instant. No TCP,
model or real input."""

import asyncio

import pytest

from brain_host import as_brain_host
from test_instant import NoNetwork, ack, client, send, until

from freefall import instant
from freefall.commands import parse_line
from freefall.safety.gate import SafetyGate

# name -> (macOS keys, Windows and Linux keys)
KEYS = {
    "reopen_tab": (("cmd", "shift", "t"), ("control", "shift", "t")),
    "new_window": (("cmd", "n"), ("control", "n")),
    "reset_zoom": (("cmd", "0"), ("control", "0")),
    "top": (("cmd", "up"), ("control", "home")),
    "bottom": (("cmd", "down"), ("control", "end")),
    "back": (("cmd", "["), ("alt", "left")),
    "forward": (("cmd", "]"), ("alt", "right")),
    "reload": (("cmd", "r"), ("control", "r")),
    "next_tab": (("control", "tab"), ("control", "tab")),
    "previous_tab": (("control", "shift", "tab"), ("control", "shift", "tab")),
    "zoom_in": (("cmd", "="), ("control", "=")),
    "zoom_out": (("cmd", "-"), ("control", "-")),
}

# Browser keys: they mean something else in other apps (cmd+up is the
# enclosing folder in Finder, cmd+0 hides the navigator in Xcode).
BROWSER_PHRASES = [
    ("reopen closed tab", "reopen_tab"),
    ("Reopen the last closed tab.", "reopen_tab"),
    ("reopen that tab", "reopen_tab"),
    ("re-open the tab I just closed", "reopen_tab"),
    ("restore the closed tab", "reopen_tab"),
    ("bring back the last tab", "reopen_tab"),
    ("undo close tab", "reopen_tab"),
    ("open the last closed tab", "reopen_tab"),
    ("Reabre la pestaña cerrada", "reopen_tab"),
    ("new window", "new_window"),
    ("Open a new window, please", "new_window"),
    ("open a new browser window", "new_window"),
    ("nueva ventana", "new_window"),
    ("reset zoom", "reset_zoom"),
    ("reset the zoom", "reset_zoom"),
    ("actual size", "reset_zoom"),
    ("zoom back to normal", "reset_zoom"),
    ("zoom to 100%", "reset_zoom"),
    ("zoom to 100 percent", "reset_zoom"),
    ("scroll to the top", "top"),
    ("Go to the top of the page.", "top"),
    ("back to top", "top"),
    ("jump to the top", "top"),
    ("scroll all the way up", "top"),
    ("scroll to the bottom", "bottom"),
    ("go to the bottom of the page", "bottom"),
    ("scroll all the way down", "bottom"),
    ("jump to the bottom", "bottom"),
    ("go back one page", "back"),
    ("back a page", "back"),
    ("go forward a page", "forward"),
    ("forward one page", "forward"),
    ("reload it", "reload"),
    ("refresh this tab", "reload"),
]

# Not browser-only: these keys do the same in most apps with tabs or zoom.
GLOBAL_PHRASES = [
    ("switch to the tab on the right", "next_tab"),
    ("tab to the right", "next_tab"),
    ("go to the tab on the left", "previous_tab"),
    ("move to the next tab", "next_tab"),
    ("next tab over", "next_tab"),
    ("zoom in a bit", "zoom_in"),
    ("zoom out a little", "zoom_out"),
    ("zoom in more", "zoom_in"),
]


def keys(name, platform):
    mac, other = KEYS[name]
    return mac if platform == "macos" else other


@pytest.mark.parametrize("text, name", BROWSER_PHRASES + GLOBAL_PHRASES)
@pytest.mark.parametrize("platform", ["macos", "windows", "linux"])
def test_everyday_phrases_press_one_chord_in_a_browser(text, name, platform):
    got = instant.match(text, platform=platform, app="Google Chrome")
    assert got is not None and got.kind == "press", text
    assert got.keys == keys(name, platform), text


@pytest.mark.parametrize("text, name", BROWSER_PHRASES)
@pytest.mark.parametrize("app", ["Finder", "Xcode", "Mail", None])
def test_browser_phrases_go_to_the_model_anywhere_else(text, name, app):
    assert instant.match(text, platform="macos", app=app) is None, (text, app)


@pytest.mark.parametrize("text, name", GLOBAL_PHRASES)
def test_tab_and_zoom_phrases_need_no_browser(text, name):
    assert instant.match(text, platform="macos", app="Finder").keys == keys(name, "macos")


@pytest.mark.parametrize(
    "text, app_name",
    [
        ("switch to Spotify", "Spotify"),
        ("Switch to Safari.", "Safari"),
        ("switch over to Slack", "Slack"),
        ("switch to the Notes app", "Notes"),
        ("switch to my Downloads folder", "Downloads"),
        ("launch Spotify", "Spotify"),
        ("Launch System Settings", "System Settings"),
        ("open up Mail", "Mail"),
        ("please switch to Visual Studio Code", "Visual Studio Code"),
        ("can you launch Xcode", "Xcode"),
        ("switch to Google Chrome, please", "Google Chrome"),
    ],
)
def test_switch_to_or_launch_an_app_opens_it(text, app_name):
    # `open` brings a running app to the front, and the client tells the
    # planner when nothing by that name is on this computer.
    got = instant.match(text, platform="macos")
    assert got == instant.Intent("open", text=app_name), text


@pytest.mark.parametrize(
    "text",
    [
        # Only the whole request: anything after the app or the key is a task.
        "open Spotify and play my liked songs",
        "switch to Spotify and play my liked songs",
        "switch to Slack then message Anna",
        "launch Spotify, then play jazz",
        "open up Mail to check my inbox",
        "switch to Safari to search for kites",
        "reopen the closed tab and scroll down",
        "reopen the tab with my email",
        "new window with gmail",
        "new private window",
        "new incognito window",
        "reset zoom in Figma",
        "scroll to the top and click sign in",
        "scroll to the top of the comments",
        "go to the bottom of the list",
        "go back one page and click the second result",
        "reload it in five minutes",
        "zoom in on the chart",
        "zoom in a lot more on the map",
        "tab to the right of the inbox",
        # Not an app: the tab, window and mode keys, or the model.
        "switch to the next tab and close it",
        "switch to tab 3",
        "switch to dark mode",
        "switch to a new window",
        "switch to my work account",
        "switch to desktop 2",
        "switch to the other window",
        "switch to",
        "launch",
        "launch it",
        "switch to this",
        "switch to that",
        "switch on the lights",
        "switch off dark mode",
        # Quoted words are text, never a shortcut.
        '"reopen closed tab"',
        "search 'new window'",
    ],
)
def test_longer_or_other_requests_go_to_the_model(text):
    assert instant.match(text, platform="macos", app="Safari") is None, text


@pytest.mark.parametrize(
    "text",
    [
        # What the safety gate treats as risky is never instant, in any app.
        "close the tab",
        "close this tab",
        "close tab",
        "close the window",
        "close window",
        "close it",
        "quit",
        "quit Spotify",
        "quit the app",
        "force quit Safari",
        "send it",
        "send",
        "send the email",
        "send message",
        "delete it",
        "delete this",
        "delete the file",
        "empty the trash",
        "pay",
        "pay now",
        "buy it",
        "place the order",
        "submit",
        "log out",
        "sign out",
        "shut down",
        "restart",
        "switch to Spotify and quit it",
        "launch Terminal and delete my files",
    ],
)
@pytest.mark.parametrize("app", ["Safari", "Finder", None])
def test_nothing_risky_is_ever_instant(text, app):
    assert instant.match(text, platform="macos", app=app) is None, (text, app)


@pytest.mark.parametrize("platform", ["macos", "windows", "linux"])
def test_every_new_line_gets_the_gate_verdict_a_model_line_gets(monkeypatch, platform):
    """Each plan is ordinary lines, decided by the same gate as a model's,
    and the gate allows them (none quits, closes, sends, deletes or pays)."""
    as_brain_host(monkeypatch, platform)
    gate = SafetyGate(platform=platform)
    texts = [t for t, _ in BROWSER_PHRASES + GLOBAL_PHRASES] + ["switch to Spotify", "launch Notes"]
    for text in texts:
        lines = instant.plan(instant.match(text, platform=platform, app="Firefox"), 640, 400)
        assert len(lines) == 1, text
        cmd = parse_line(lines[0], width=640, height=400)
        assert asyncio.run(gate.check(cmd)).action == "allow", (text, lines)


def test_switch_to_an_app_runs_with_no_model_and_through_the_gate(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    net = NoNetwork(monkeypatch)

    async def run():
        async with client("background") as (ws, s):
            await send(ws, "input.text.append", text="Switch to Spotify.")
            assert (await until(ws, "computer.safety.finished"))["outcome"] == "allow"
            c = (await until(ws, "computer.commands"))["cmds"][0]
            assert c["line"] == 'open "Spotify"' and c["mode"] == "background"
            await ack(ws, c)
            assert (await until(ws, "task.updated", state="done"))["title"] == "Switch to Spotify."
            await asyncio.wait_for(s.job, 1)

    asyncio.run(run())
    assert net.calls == []


def test_reopen_a_closed_tab_runs_locally_with_a_browser_in_front(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    net = NoNetwork(monkeypatch)

    async def run():
        async with client("background") as (ws, s):
            await send(ws, "client.state", held=[], frontmost_app="Safari")
            await send(ws, "input.text.append", text="reopen the last closed tab")
            c = (await until(ws, "computer.commands"))["cmds"][0]
            assert c["line"] == "press cmd+shift+t"
            await ack(ws, c)
            await until(ws, "task.updated", state="done")
            await asyncio.wait_for(s.job, 1)

    asyncio.run(run())
    assert net.calls == []
