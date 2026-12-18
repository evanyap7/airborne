"""Today's running total (src/freefall/spend.py): amounts and token counts in
the data folder, kept whether or not the outcome log is on."""

import json
import stat
import sys

import pytest

from freefall.pricing import Spend
from freefall.spend import SpendTally


def spend(**counts):
    s = Spend()
    s.add(dict(turn=1, model="anthropic:claude-haiku-5-5", **counts))
    return s


def test_tasks_of_one_day_add_up(tmp_path):
    tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
    assert tally.today() == dict(usd=0, tasks=0, unpriced_tokens=0)
    assert not (tmp_path / "spend.json").exists(), "reading creates nothing"
    tally.add(spend(tokens_in=10_000, tokens_out=100))
    got = tally.add(spend(tokens_in=20_000, tokens_out=200))
    assert got["tasks"] == 2 and got["usd"] == pytest.approx((30_000 * 0.10 + 300 * 0.50) / 1e6)
    assert SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19").today() == got


def test_only_numbers_are_kept(tmp_path):
    tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
    tally.add(spend(tokens_in=5, tokens_out=5))
    day = json.loads((tmp_path / "spend.json").read_text())["days"]["2026-12-19"]
    assert set(day) == {"usd", "tasks", "unpriced_tokens", "tokens_in", "tokens_out", "tokens_cached", "tokens_stored"}
    assert all(isinstance(v, (int, float)) for v in day.values())
    if sys.platform != "win32":
        assert stat.S_IMODE((tmp_path / "spend.json").stat().st_mode) == 0o600


def test_a_new_day_starts_from_zero_and_old_days_are_dropped(tmp_path):
    day = ["2026-11-01"]
    tally = SpendTally(tmp_path / "spend.json", today=lambda: day[0])
    tally.add(spend(tokens_in=1000))
    day[0] = "2026-12-19"
    assert tally.today()["tasks"] == 0
    tally.add(spend(tokens_in=1000))
    assert list(json.loads((tmp_path / "spend.json").read_text())["days"]) == ["2026-12-19"]


def test_tokens_with_no_known_price_are_counted_apart(tmp_path):
    tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
    unknown = Spend()
    unknown.add(dict(turn=1, model="deepseek:deepseek-flash", tokens_in=300, tokens_out=20))
    got = tally.add(unknown)
    assert got == dict(usd=0, tasks=1, unpriced_tokens=320)


def test_a_damaged_or_unwritable_file_never_stops_a_task(tmp_path):
    (tmp_path / "spend.json").write_text("{not json")
    tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
    assert tally.add(spend(tokens_in=10))["tasks"] == 1
    blocked = SpendTally(tmp_path / "file" / "spend.json", today=lambda: "2026-12-19")
    (tmp_path / "file").write_text("a file where the folder should be")
    assert blocked.add(spend(tokens_in=10))["tasks"] == 1


def test_it_lives_in_the_data_folder(tmp_path):
    assert SpendTally.in_data_dir(tmp_path).path == tmp_path / "spend.json"


def test_a_hand_edited_day_starts_again(tmp_path):
    (tmp_path / "spend.json").write_text(json.dumps({"days": {"2026-12-19": {"usd": "lots", "tasks": None}}}))
    tally = SpendTally(tmp_path / "spend.json", today=lambda: "2026-12-19")
    assert tally.today() == dict(usd=0, tasks=0, unpriced_tokens=0)
    assert tally.add(spend(tokens_in=10))["tasks"] == 1
