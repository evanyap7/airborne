"""A task is checked before it is called done.

With no hosted safety checker (no OpenAI key), the offline checker answered
the "is it done" question with a flat 0.5, which counts as done: nothing ever
looked. A Claude planner now gets a checker of its own for that one question:
Claude Haiku 5.5 on the same Anthropic key, shown the screen before the task
and the screen now, plus what was done. Not done: the planner gets another
turn, or the task ends as not verified.
"""

from freefall.config import CWD_CONFIG_UNTRUSTED, Config
from freefall.decide import get_done_checker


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
