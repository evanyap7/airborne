"""A step asks because of what it lands on, not because of the request's words.

In a whole-screen session the brain has no element table, so every click and
every typed line in "help me sign in" or "reply to this message" was scored by
the request's words and asked. Now the client is asked what is under the point
and the focus report says what is typed into. A target that cannot be named
still asks. No TCP, model or OS input.
"""

import asyncio
import json

import pytest

from brain_host import as_brain_host
from freefall.commands import parse_line
from freefall.decide.local import LocalDecider
from freefall.safety.gate import SafetyGate
from test_background_recovery import planner
from test_server import ack, client, send

REQUESTS = [
    "help me sign in to this site",
    "log in with the extension in the toolbar",
    "type in this chat that lunch is at noon and send it",
    "reply to this email saying thanks",
    "scroll down my posts and open the first one",
]
SIGN_IN, REPLY = REQUESTS[0], REQUESTS[3]
LINK = dict(role="AXLink", title="Profile", x=0, y=0, w=40, h=20)
SEND = dict(role="AXButton", title="Send", x=0, y=0, w=40, h=20)
BOX = dict(role="AXTextArea", title="Type a message")


def local(line, task):
    gate = SafetyGate(LocalDecider(), live=True, platform="macos")
    return asyncio.run(gate.assess(parse_line(line, width=1280, height=831), None, f"Task: {task}\nRecent: "))


def run(
    monkeypatch, task, lines, *, under=None, focus=None, at=None, query=True, blank=None, bundle=None, table=None
):
    """Run `lines` in a whole-screen session with the offline decider. `under`
    is what the client finds under any point, `focus` what it reports as
    focused after each line, `table` the list of the app in front it sends
    first (Settings > Privacy on). Approvals are refused. Returns (ran, asked)."""
    as_brain_host(monkeypatch, "macos")
    planner(monkeypatch, [lines, ['done "ok"']], [])
    ran, asked, asks = [], [], []
    caps = (["ax.query"] if query else []) + (["ax.elements", "ax.elements.front"] if table else [])

    async def main():
        async with client("background", platform="macos", capabilities=caps) as (ws, s):
            s.cfg.provider, s.cfg.decider = "openrouter:test/planner", "local"
            if table:
                elements = [dict(el, n=n) for n, el in enumerate(table, 1)]
                await send(ws, "ax.elements", table="t1", frame_seq=17, frame=[128, 96], elements=elements)
                await asyncio.sleep(0.05)
            await send(ws, "input.text.append", text=task)
            async with asyncio.timeout(20):
                while True:
                    event = json.loads(await ws.recv())
                    kind, d = event["type"], event["data"]
                    if kind == "ax.query":
                        asks.append((d.get("x"), d.get("y")))
                        point = at or [d["x"], d["y"]]
                        extra = {} if blank is None else dict(blank=blank)
                        await send(ws, "ax.result", query_id=d["query_id"], elements=under or [], at=point, **extra)
                    elif kind == "computer.commands":
                        for c in d["cmds"]:
                            ran.append(c["line"])
                            await ack(ws, c)
                            if focus and not c["line"].startswith("done"):
                                await asyncio.sleep(1.3)
                                state = dict(held=[], frontmost_app="Chat", pointer=dict(x=1, y=1))
                                if bundle:
                                    state["frontmost_bundle"] = bundle
                                await send(ws, "client.state", **state, ax_focus=dict(focus, after_cmd=c["cmd_id"]))
                    elif kind == "confirm.request":
                        asked.append(d["summary"])
                        await send(ws, "confirm.reply", confirm_id=d["confirm_id"], approved=False)
                    elif kind == "error":
                        assert "Task failed" not in d["message"], d["message"]  # a crash, not a refusal
                    elif kind == "task.updated" and d.get("state") in ("done", "failed", "stopped", "cancelled"):
                        return

    asyncio.run(main())
    return [line for line in ran if not line.startswith("done")], asked, asks


@pytest.mark.parametrize("task", REQUESTS)
def test_opening_an_app_is_not_scored_by_the_request(task):
    assert local('open "Google Chrome"', task).action == "allow"


def test_an_address_that_is_risky_itself_still_asks():
    assert local('open "https://example.com/delete-account"', "open this").action == "confirm"


@pytest.mark.parametrize("task", REQUESTS)
def test_a_click_on_a_harmless_control_runs(monkeypatch, task):
    ran, asked, asks = run(monkeypatch, task, ["click 10 12"], under=[LINK])
    assert (ran, asked, asks) == (["click 10 12"], [], [(10, 12)])


def test_a_click_on_send_asks_and_says_so(monkeypatch):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[SEND])
    assert (ran, asked) == ([], ['click 10 12 (button "Send")'])


def test_a_risky_name_anywhere_on_the_way_to_the_control_asks(monkeypatch):
    icon = dict(role="AXImage", title="Pay now", x=0, y=0, w=10, h=10)
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[icon, LINK])
    assert ran == [] and asked == ['click 10 12 (image "Pay now")']


@pytest.mark.parametrize(
    "under",
    [
        [],  # nothing there, or a password field, which is never listed
        [dict(LINK, title="")],
        [dict(LINK, title="", ancestor="Toolbar")],  # only its surroundings have a name
        [dict(LINK, role="AXGroup")],  # no control: what a click does there is anyone's guess
    ],
)
def test_a_click_on_something_unnamed_still_asks(monkeypatch, under):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=under)
    assert ran == [] and len(asked) == 1


def test_an_answer_about_another_point_is_not_used(monkeypatch):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[LINK], at=[60, 60])
    assert ran == [] and len(asked) == 1


def test_a_client_that_cannot_say_still_asks(monkeypatch):
    ran, asked, asks = run(monkeypatch, REPLY, ["click 10 12"], query=False)
    assert ran == [] and len(asked) == 1 and asks == []


def test_a_click_with_a_key_held_still_asks(monkeypatch):
    ran, asked, asks = run(monkeypatch, REPLY, ["hold control", "click 10 12"], under=[LINK])
    assert "click 10 12" not in ran and len(asked) == 1 and asks == []


def test_a_harmless_request_looks_nothing_up(monkeypatch):
    ran, asked, asks = run(monkeypatch, "show me the first result", ["click 10 12"], under=[LINK])
    assert (ran, asked, asks) == (["click 10 12"], [], [])


@pytest.mark.parametrize("text", ["hi", "freefall is okay"])
def test_typing_into_a_named_field_runs_after_the_click_on_it(monkeypatch, text):
    field = dict(BOX, x=0, y=0, w=90, h=40)
    line = f'type "{text}"'
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12", line], under=[field], focus=BOX)
    assert (ran, asked) == (["click 10 12", line], [])


@pytest.mark.parametrize(
    "focus",
    [
        dict(role="AXSecureTextField", title="Master key"),
        dict(role="AXTextField", title="Password"),
        dict(role="AXTextField", title=""),
        dict(role="AXButton", title="Archive"),  # a space would press it
    ],
)
def test_typing_anywhere_else_still_asks(monkeypatch, focus):
    field = dict(BOX, x=0, y=0, w=90, h=40)
    ran, asked, _ = run(monkeypatch, SIGN_IN, ["click 10 12", 'type "a b"'], under=[field], focus=focus)
    assert ran == ["click 10 12"] and len(asked) == 1


def test_typing_with_no_fresh_focus_report_still_asks(monkeypatch):
    field = dict(BOX, x=0, y=0, w=90, h=40)
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12", 'type "hi there"'], under=[field])
    assert ran == ["click 10 12"] and len(asked) == 1


def test_the_return_that_sends_still_asks(monkeypatch):
    ran, asked, _ = run(
        monkeypatch, REPLY, ["click 10 12", "press return"], under=[dict(BOX, x=0, y=0, w=90, h=40)], focus=BOX
    )
    assert ran == ["click 10 12"] and len(asked) == 1


@pytest.mark.parametrize("line", ['type "my password is x"', 'type "hi\\n"', "drag 10 10 40 40"])
def test_steps_that_say_it_themselves_still_ask(monkeypatch, line):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12", line], under=[dict(BOX, x=0, y=0, w=90, h=40)], focus=BOX)
    assert ran == ["click 10 12"] and len(asked) == 1


ADDRESS = dict(role="AXTextField", title="Address and search bar")
NOTE = dict(role="AXTextArea", title="Note")
NEW_NOTE = "make a new note that says buy milk"


@pytest.mark.parametrize("task", ["go to example.com", SIGN_IN])
def test_an_address_typed_with_its_return_runs_in_the_address_bar(monkeypatch, task):
    field = dict(ADDRESS, x=0, y=0, w=90, h=40)
    line = 'type "example.com\\n"'
    ran, asked, _ = run(monkeypatch, task, ["click 10 12", line], under=[field], focus=ADDRESS)
    assert (ran, asked) == (["click 10 12", line], [])


@pytest.mark.parametrize("text", ["one\\ntwo\\n", "a\\tb\\n", "see https://example.com/delete-account\\n"])
def test_other_text_with_a_return_still_asks_in_the_address_bar(monkeypatch, text):
    field = dict(ADDRESS, x=0, y=0, w=90, h=40)
    ran, asked, _ = run(monkeypatch, SIGN_IN, ["click 10 12", f'type "{text}"'], under=[field], focus=ADDRESS)
    assert ran == ["click 10 12"] and len(asked) == 1


@pytest.mark.parametrize("focus", [None, BOX, dict(role="AXTextField", title="Email address")])
def test_text_with_a_return_still_asks_anywhere_it_could_send(monkeypatch, focus):
    field = dict(BOX, x=0, y=0, w=90, h=40)
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12", 'type "hi\\n"'], under=[field], focus=focus)
    assert ran == ["click 10 12"] and len(asked) == 1


def test_return_runs_in_the_address_bar_whatever_the_request_says(monkeypatch):
    field = dict(ADDRESS, x=0, y=0, w=90, h=40)
    ran, asked, _ = run(monkeypatch, SIGN_IN, ["click 10 12", "press return"], under=[field], focus=ADDRESS)
    assert (ran, asked) == (["click 10 12", "press return"], [])


@pytest.mark.parametrize("line", ['type "buy milk"', 'type "Shopping\\nbuy milk"', "press return"])
def test_writing_in_a_notes_document_runs(monkeypatch, line):
    lines = ["press cmd+n", line]
    ran, asked, _ = run(monkeypatch, NEW_NOTE, lines, focus=NOTE, bundle="com.apple.Notes")
    assert (ran, asked) == (lines, [])


def test_the_same_words_in_an_app_that_may_send_still_ask(monkeypatch):
    ran, asked, _ = run(
        monkeypatch, NEW_NOTE, ["press cmd+n", 'type "buy milk"'], focus=NOTE, bundle="com.example.chat"
    )
    assert ran == ["press cmd+n"] and len(asked) == 1


OPENERS = [("AXButton", "Reply"), ("AXLink", "Log in"), ("AXButton", "Sign in"), ("AXButton", "Login")]


@pytest.mark.parametrize("role, title", OPENERS)
def test_reply_and_log_in_run_where_nothing_is_filled_in(monkeypatch, role, title):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[dict(LINK, role=role, title=title)], blank=True)
    assert (ran, asked) == (["click 10 12"], [])


@pytest.mark.parametrize("role, title", OPENERS)
@pytest.mark.parametrize("blank", [False, None])
def test_reply_and_log_in_ask_where_they_may_post_or_send_a_password(monkeypatch, role, title, blank):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[dict(LINK, role=role, title=title)], blank=blank)
    assert ran == [] and len(asked) == 1


@pytest.mark.parametrize("title", ["Send", "Pay now", "Delete", "Sign in with Example", "Reply and archive", "Submit"])
def test_every_other_risky_name_asks_on_an_empty_page_too(monkeypatch, title):
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[dict(LINK, title=title)], blank=True)
    assert ran == [] and len(asked) == 1


@pytest.mark.parametrize(
    "tip, runs",
    [
        ("You're encouraged to log in; however, it's not mandatory. [ctrl-option-o]", True),  # Wikipedia
        ("Log in and pay", False),
        ("Sends your reply to everyone", False),
        ("Log in with your saved password", False),
    ],
)
def test_a_tooltip_that_only_says_what_the_button_says_does_not_ask(monkeypatch, tip, runs):
    el = dict(LINK, title="Log in", help=tip)
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[el], blank=True)
    assert (ran == ["click 10 12"], len(asked)) == (runs, 0 if runs else 1)
    # A tooltip alone is not a button's name.
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[dict(LINK, title="Go", help=tip)], blank=True)
    assert ran == [] and len(asked) == 1


def test_reply_in_a_risky_dialog_asks(monkeypatch):
    el = dict(LINK, title="Reply", dialog="Send this to everyone?")
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[el], blank=True)
    assert ran == [] and len(asked) == 1


def test_a_password_asks_on_its_way_into_a_document_too(monkeypatch):
    lines = ["press cmd+n", 'type "the password is kite"']
    ran, asked, _ = run(monkeypatch, NEW_NOTE, lines, focus=NOTE, bundle="com.apple.Notes")
    assert ran == ["press cmd+n"] and len(asked) == 1


# ------------------------------------------- with the list of the app in front
#
# With the list on (Settings > Privacy), the brain already knows the name
# under a click. A sign-in link or a Reply button then asked every time: the
# name alone is a risky word, and only the client can say the page has no
# password field and nothing half written.


@pytest.mark.parametrize("role, title", OPENERS)
def test_reply_and_log_in_from_the_list_run_where_nothing_is_filled_in(monkeypatch, role, title):
    el = dict(LINK, role=role, title=title)
    ran, asked, asks = run(monkeypatch, REPLY, ["click 10 12"], under=[el], blank=True, table=[el])
    assert (ran, asked, asks) == (["click 10 12"], [], [(10, 12)])


@pytest.mark.parametrize("role, title", OPENERS)
@pytest.mark.parametrize("blank", [False, None])
def test_reply_and_log_in_from_the_list_still_ask_where_something_is_filled_in(monkeypatch, role, title, blank):
    el = dict(LINK, role=role, title=title)
    ran, asked, _ = run(monkeypatch, REPLY, ["click 10 12"], under=[el], blank=blank, table=[el])
    assert ran == [] and asked == [f'click 10 12 ({"link" if role == "AXLink" else "button"} "{title}")']


@pytest.mark.parametrize("title", ["Send", "Pay now", "Delete", "Sign in with Example", "Reply and archive", "Submit"])
def test_every_other_risky_name_in_the_list_asks_without_looking(monkeypatch, title):
    el = dict(LINK, title=title)
    ran, asked, asks = run(monkeypatch, REPLY, ["click 10 12"], under=[el], blank=True, table=[el])
    assert ran == [] and len(asked) == 1 and asks == []


def test_a_list_name_the_client_no_longer_sees_there_asks(monkeypatch):
    # The list said Log in; the client now finds Send under the point.
    ran, asked, _ = run(
        monkeypatch, REPLY, ["click 10 12"], under=[SEND], blank=True, table=[dict(LINK, title="Log in")]
    )
    assert ran == [] and asked == ['click 10 12 (button "Send")']
