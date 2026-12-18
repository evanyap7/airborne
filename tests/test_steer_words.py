"""What the user says while a task runs: stop, an answer, a next request or a
correction. Fixed rules, no model: freefall/steer.py."""

import pytest

from freefall.steer import classify


@pytest.mark.parametrize("text", ["stop", "Stop!", "cancel", "stop that", "never mind"])
def test_a_stop_word_stops_with_or_without_an_approval(text):
    assert classify(text).kind == "stop"
    assert classify(text, approval_open=True).kind == "stop"


@pytest.mark.parametrize("text", ["yes", "Yeah.", "yep", "Go ahead", "do it", "approve", "yes please", "OK yes"])
def test_exactly_a_short_yes_answers_an_open_approval(text):
    assert classify(text, approval_open=True).kind == "yes"


@pytest.mark.parametrize("text", ["no", "Nope", "do not", "don't", "no thanks", "don't do it"])
def test_exactly_a_short_no_answers_an_open_approval(text):
    assert classify(text, approval_open=True).kind == "no"


@pytest.mark.parametrize("text", ["yes no", "maybe", "um", "okay", "I don't know", "yeah maybe", "wait"])
def test_an_unclear_answer_leaves_the_approval_open(text):
    assert classify(text, approval_open=True).kind == "unclear"


@pytest.mark.parametrize("text", ["yes, send it to Sam", "no, the other one", "yes but make it bold first"])
def test_an_answer_with_more_in_it_is_a_correction_never_an_approval(text):
    assert classify(text, approval_open=True).kind == "correct"


def test_without_an_approval_open_yes_and_no_are_corrections():
    # Nothing to answer: the planner is told what the user said, like any change.
    assert classify("yes").kind == "correct"
    assert classify("no").kind == "correct"


@pytest.mark.parametrize(
    "text, ask",
    [
        ("Also, open Mail", "open Mail"),
        ("and then make a new note that says buy eggs", "make a new note that says buy eggs"),
        ("After that close the tab.", "close the tab."),
        ("Next: open Calendar", "open Calendar"),
        ("When you are done, text Sam", "text Sam"),
        ("when you're finished with that play some music", "play some music"),
        ("OK, also check the weather", "check the weather"),
    ],
)
def test_a_new_request_runs_next_without_its_lead_words(text, ask):
    heard = classify(text)
    assert (heard.kind, heard.text) == ("next", ask)
    assert classify(text, approval_open=True).kind == "next"


@pytest.mark.parametrize(
    "text",
    ["next tab", "next page", "also", "and then", "make it bold instead", "no, the other one", "alsoran"],
)
def test_anything_else_is_a_correction(text):
    heard = classify(text)
    assert (heard.kind, heard.text) == ("correct", text)
