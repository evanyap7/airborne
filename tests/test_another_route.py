"""After an action that changed nothing, the planner is told another way to
reach the same thing: the numbered element when it clicked by position, a
click by position when the press by number did nothing, and, after two misses
in a row in Background mode, to say that Drive mode can do it.
"""

import asyncio

from freefall.commands import parse_line
from freefall.decide.fake import FakeDecider
from freefall.elements import ElementStore, parse_table
from freefall.types import Frame

from test_brain import DISPLAY, _live

W, H = 1280, 831
FIELD = dict(n=1, role="AXTextField", placeholder="Search", x=4, y=10, w=80, h=16)
SEARCH = dict(n=2, role="AXButton", title="Search", x=90, y=10, w=30, h=16)  # centre 105,18
# Text around both: never the thing to press, though it covers the point too.
PANEL = dict(n=3, role="AXStaticText", value="Results", x=0, y=0, w=400, h=200)
OFF = dict(n=4, role="AXButton", title="Later", enabled=False, x=200, y=10, w=30, h=16)  # centre 215,18


def the_table(brain, *els):
    return parse_table(
        dict(table="t1", frame_seq=brain.ring.newest().seq, frame=[W, H], elements=[dict(e) for e in els])
    )


def brain_with(script, *els, **cfg):
    brain, provider, backend, _ = _live(
        script, decider=FakeDecider({"risk": 0, "step_done": 0.9}), early_done_threshold=None, **cfg
    )
    if els:
        brain.elements = ElementStore()
        brain.elements.put(the_table(brain, *els))
    return brain, provider, backend


def told(provider, turn):
    return provider.calls[turn]["messages"][1].content


def test_a_click_that_did_nothing_on_a_listed_button_points_to_its_number():
    brain, provider, _ = brain_with(["click 105 18\n", 'done "x"\n'], FIELD, SEARCH, PANEL)
    asyncio.run(brain.run("search"))
    note = told(provider, 1)
    assert "No visible screen change after click 105 18" in note
    assert 'The element list has #2 button "Search" at that point: use press #2' in note


def test_a_click_that_did_nothing_elsewhere_still_points_to_the_list():
    brain, provider, _ = brain_with(["click 600 400\n", 'done "x"\n'], FIELD, SEARCH, PANEL)
    asyncio.run(brain.run("search"))
    note = told(provider, 1)
    assert "No visible screen change after click 600 400" in note
    assert "If the control is in the element list, use press #N" in note
    assert "at that point" not in note  # no number is suggested


def test_a_click_that_did_nothing_on_a_listed_field_points_to_typing_by_number():
    brain, provider, _ = brain_with(["click 44 18\n", 'done "x"\n'], FIELD, SEARCH, PANEL)
    asyncio.run(brain.run("search"))
    note = told(provider, 1)
    assert 'The element list has #1 textfield "Search" at that point: use type #1 "text"' in note
    assert "press #1" not in note


def test_a_disabled_button_is_never_suggested():
    brain, provider, _ = brain_with(["click 215 18\n", 'done "x"\n'], SEARCH, OFF)
    asyncio.run(brain.run("search"))
    note = told(provider, 1)
    assert "No visible screen change after click 215 18" in note
    assert "at that point" not in note


def test_without_a_list_the_note_is_as_before():
    brain, provider, _ = brain_with(["click 105 18\n", 'done "x"\n'])
    asyncio.run(brain.run("search"))
    note = told(provider, 1)
    assert "No visible screen change after click 105 18. Verify the target position or try a different control." in note
    assert "press #" not in note


def test_a_press_by_number_that_did_nothing_points_to_a_click_at_its_centre():
    brain, _, _ = brain_with(['done "x"\n'], FIELD, SEARCH)
    brain.table = the_table(brain, FIELD, SEARCH)
    route = brain._another_route(parse_line("press #2", elements=brain.table))
    assert "click 105 18" in route
    brain.space = "norm1000"  # the model writes a 0-1000 grid: 105/1280 and 18/831
    assert "click 82 22" in brain._another_route(parse_line("press #2", elements=brain.table))


DRIVE = "Drive mode"


def test_two_misses_in_a_row_in_background_offer_drive_mode():
    brain, provider, _ = brain_with(["click 600 400\n", "click 700 500\n", 'done "x"\n'], background=True)
    asyncio.run(brain.run("open it"))
    assert DRIVE not in told(provider, 1)  # one miss: just try another way
    assert DRIVE in told(provider, 2) and "say" in told(provider, 2)


def test_drive_mode_is_not_offered_outside_background():
    brain, provider, _ = brain_with(["click 600 400\n", "click 700 500\n", 'done "x"\n'])
    asyncio.run(brain.run("open it"))
    assert DRIVE not in told(provider, 2)


def test_an_action_that_worked_in_between_starts_the_count_again():
    brain, provider, _ = brain_with(
        ["click 600 400\n", "click 650 450\n", "click 700 500\n", 'done "x"\n'], background=True
    )
    run = brain.executor.execute
    clicks = 0

    async def execute(cmd, frame):
        nonlocal clicks
        res = await run(cmd, frame)
        if cmd.verb == "click":
            clicks += 1
            if clicks == 2:  # only the second click moves the screen
                brain.ring.push(
                    Frame(b"\xff\xd8moved" + bytes([brain.ring.seq]), W, H, brain.ring.newest().t, display=DISPLAY)
                )
        return res

    brain.executor.execute = execute
    asyncio.run(brain.run("open it"))
    assert len(provider.calls) == 4
    assert all(DRIVE not in told(provider, t) for t in (1, 2, 3))
