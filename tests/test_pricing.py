"""What a model turn costs (src/freefall/pricing.py, prices from prices.json).
No model is called: token counts are written by hand."""

import json

import pytest

from freefall import pricing
from freefall.pricing import Spend, model_key, turn_usd

M = 1_000_000


def test_one_table_holds_every_price():
    table = json.loads(pricing.PRICES_FILE.read_text())
    assert table["models"] and all({"in", "out"} <= set(p) for p in table["models"].values())
    assert pricing.rates("anthropic:claude-haiku-5-5") == table["models"]["claude-haiku-5-5"]


@pytest.mark.parametrize(
    "spec",
    [
        "anthropic:claude-haiku-5-5",
        "openrouter:anthropic/claude-haiku-5.5",
        "vercel:anthropic/claude-haiku-5.5",
        "structured:anthropic:claude-haiku-5-5",
        "jev:openrouter:anthropic/Claude-Haiku-5.5",
    ],
)
def test_the_same_model_through_any_service_has_one_price(spec):
    assert model_key(spec) == "claude-haiku-5-5"
    assert turn_usd(spec, tokens_in=10_000, tokens_out=1000) == pytest.approx((10_000 * 0.10 + 1000 * 0.50) / M)


def test_each_kind_of_token_has_its_own_rate():
    # Opus 5.5: $4 in, $20 out, $0.20 read from the cache, $5 written to it.
    got = turn_usd("anthropic:claude-opus-5-5", tokens_in=1000, tokens_out=200, tokens_cached=9000, tokens_stored=500)
    assert got == pytest.approx((1000 * 4 + 200 * 20 + 9000 * 0.20 + 500 * 5) / M)


def test_a_long_prompt_is_priced_at_the_long_rate():
    short = turn_usd("anthropic:claude-haiku-5-5", tokens_in=100_000, tokens_out=10)
    long = turn_usd("anthropic:claude-haiku-5-5", tokens_in=90_000, tokens_out=10, tokens_cached=20_000)
    assert short == pytest.approx((100_000 * 0.10 + 10 * 0.50) / M)
    assert long == pytest.approx((90_000 * 0.50 + 10 * 2.50 + 20_000 * 0.05) / M)


def test_a_model_without_a_price_has_no_figure():
    assert turn_usd("deepseek:deepseek-flash", tokens_in=500, tokens_out=50) is None
    assert turn_usd("openrouter:x/unknown-model", tokens_in=1) is None
    # A price with no cache rate cannot price what the cache served.
    assert turn_usd("openai:gpt-6-luna", tokens_in=10, tokens_cached=5) is None
    assert turn_usd("openai:gpt-6-luna", tokens_in=10, tokens_cached=0) == pytest.approx(10 * 0.10 / M)


def test_a_task_adds_up_its_turns():
    spend = Spend()
    spend.add(dict(turn=1, model="anthropic:claude-haiku-5-5", tokens_in=4000, tokens_out=100))
    spend.add(dict(turn=2, model="anthropic:claude-haiku-5-5", tokens_in=50, tokens_out=40, tokens_cached=4000))
    assert spend.turns == 2 and spend.usd == pytest.approx((4050 * 0.10 + 140 * 0.50 + 4000 * 0.01) / M)
    assert spend.payload() == dict(
        usd=pytest.approx(spend.usd), local=False, tokens_in=4050, tokens_out=140, tokens_cached=4000, tokens_stored=0
    )


def test_a_task_with_an_unknown_price_shows_tokens_and_no_dollars():
    spend = Spend()
    spend.add(dict(turn=1, model="deepseek:deepseek-flash", tokens_in=300, tokens_out=20))
    assert spend.payload()["usd"] is None and spend.unpriced_tokens == 320
    assert spend.payload()["tokens_in"] == 300


def test_a_model_on_this_computer_is_free():
    spend = Spend()
    spend.add(dict(turn=1, model="ollama:qwen3-vl:4b-instruct", local=True, tokens_in=9000, tokens_out=90))
    assert spend.payload()["usd"] == 0 and spend.payload()["local"] is True
    assert spend.unpriced_tokens == 0


def test_missing_counts_are_zero_and_other_rows_are_skipped():
    rows = [dict(ran="click", ok=True), dict(turn=1, model="openai:gpt-6-luna", tokens_in=None), dict(task="done")]
    spend = Spend.of(rows)
    assert spend.turns == 1 and spend.usd == 0


def test_a_missing_table_prices_nothing_and_breaks_nothing(monkeypatch, tmp_path):
    monkeypatch.setattr(pricing, "PRICES_FILE", tmp_path / "none.json")
    pricing._table.cache_clear()
    try:
        assert turn_usd("anthropic:claude-haiku-5-5", tokens_in=10) is None
    finally:
        monkeypatch.undo()
        pricing._table.cache_clear()
    assert turn_usd("anthropic:claude-haiku-5-5", tokens_in=10) is not None


@pytest.mark.parametrize(
    "usd, text",
    [
        (0, "$0"),
        (0.001, "$0.001"),
        (0.00123, "$0.0012"),
        (0.0000004, "$0.0000004"),
        (0.04, "$0.04"),
        (0.043, "$0.043"),
        (0.1, "$0.10"),
        (0.999, "$1.00"),
        (1.234, "$1.23"),
        (12.5, "$12.50"),
        (1e-12, "under $0.00000001"),
    ],
)
def test_sub_cent_amounts_keep_two_significant_digits(usd, text):
    # The app shows the same text (CostText.dollars, app/Tests CostTextTests).
    assert pricing.dollars(usd) == text


@pytest.mark.parametrize(
    "spec",
    [
        "chatgpt:gpt-6-luna",  # the ChatGPT plan: paid by the plan, not per token
        "codex:gpt-6-luna",
        "structured:chatgpt:gpt-6-luna",
        "vllm:claude-haiku-5.5",  # a server of the user's own, on another computer
        "openai-compatible:gpt-6-luna",
    ],
)
def test_a_listed_model_reached_without_its_list_price_has_no_figure(spec):
    assert turn_usd(spec, tokens_in=10_000, tokens_out=1000) is None
