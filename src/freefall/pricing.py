"""What a model turn costs, in US dollars, from its token counts.

Every price is in prices.json, next to this file, and this module is the only
reader: the app's task cost, the daily total (spend.py) and
scripts/scorecard.py all go through `turn_usd`, so they cannot disagree.

A turn is the outcome log's row for one planner reply (server/dispatch.py):
the model spec, whether that model runs on this computer, and four counts:
tokens_in (read at full price), tokens_out, tokens_cached (served by the
provider's cache) and tokens_stored (written to it). Honesty rules:

- a model with no price in the table has no dollar figure (None), only its
  token counts; nothing is guessed from a similar model;
- a model on this computer (Ollama, LM Studio, the Demo model) costs $0;
- a count the table has no rate for (a cache read on a model listed without
  cache prices) makes the turn's price unknown rather than wrong.
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass, field
from functools import cache
from pathlib import Path
from typing import Any, Iterable

PRICES_FILE = Path(__file__).with_name("prices.json")
PER = 1_000_000  # prices are per million tokens
COUNTS = ("tokens_in", "tokens_out", "tokens_cached", "tokens_stored")
RATE_OF = {"tokens_in": "in", "tokens_out": "out", "tokens_cached": "cache_read", "tokens_stored": "cache_write"}
# Specs that wrap another spec: "structured:<spec>", "jev:<spec>" (config.WRAPPING_VENDORS).
WRAPPERS = frozenset({"structured", "jev", "typesafe"})
# Services that do not bill at the table's list prices: the ChatGPT plan (paid
# by the plan, not per token) and servers of the user's own. A listed model
# reached through one of them has no known price.
NOT_LIST_PRICED = frozenset({"chatgpt", "codex", "openai-compatible", "ollama", "lmstudio", "vllm", "nemotron"})


@cache
def _table() -> dict[str, dict[str, Any]]:
    # A missing or damaged table prices nothing: the app then shows token
    # counts, and the task it describes is never stopped by it.
    try:
        models = json.loads(PRICES_FILE.read_text(encoding="utf-8"))["models"]
    except (OSError, ValueError, KeyError, TypeError):
        return {}
    return models if isinstance(models, dict) else {}


def model_key(spec: str) -> str:
    """The table's name for a model spec: no service, no company, dots as
    dashes. "openrouter:anthropic/claude-haiku-5.5" -> "claude-haiku-5-5"."""
    vendor, sep, rest = spec.strip().partition(":")
    if sep and vendor.strip().lower() in WRAPPERS and ":" in rest:
        return model_key(rest)
    model = rest if sep else vendor
    return model.rsplit("/", 1)[-1].strip().lower().replace(".", "-")


def _service(spec: str) -> str:
    vendor, sep, rest = spec.strip().partition(":")
    vendor = vendor.strip().lower()
    if sep and vendor in WRAPPERS and ":" in rest:
        return _service(rest)
    return vendor if sep else ""


def rates(spec: str) -> dict[str, Any] | None:
    """The table row for `spec`, or None when its price is not known."""
    if _service(spec) in NOT_LIST_PRICED:
        return None
    return _table().get(model_key(spec))


def _count(value: Any) -> int:
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else 0


def turn_usd(spec: str, tokens_in=0, tokens_out=0, tokens_cached=0, tokens_stored=0) -> float | None:
    """Dollars for one turn of `spec`, or None when its price is not known."""
    row = rates(spec)
    if row is None:
        return None
    counts = dict(
        tokens_in=_count(tokens_in),
        tokens_out=_count(tokens_out),
        tokens_cached=_count(tokens_cached),
        tokens_stored=_count(tokens_stored),
    )
    long = row.get("long")
    if long and counts["tokens_in"] + counts["tokens_cached"] + counts["tokens_stored"] > long["over"]:
        row = long
    usd = 0.0
    for name, n in counts.items():
        if not n:
            continue
        rate = row.get(RATE_OF[name])
        if rate is None:
            return None
        usd += n * rate / PER
    return usd


@dataclass
class Spend:
    """What some turns cost together: one task's, or a scorecard run's."""

    usd: float = 0.0  # the priced turns only
    turns: int = 0
    unpriced_turns: int = 0
    unpriced_tokens: int = 0
    local_turns: int = 0
    tokens: dict[str, int] = field(default_factory=lambda: dict.fromkeys(COUNTS, 0))

    @classmethod
    def of(cls, rows: Iterable[dict]) -> "Spend":
        """Every turn row among `rows` (an outcome log's lines), added up."""
        spend = cls()
        for row in rows:
            if "turn" in row:
                spend.add(row)
        return spend

    def add(self, row: dict) -> None:
        counts = {k: _count(row.get(k)) for k in COUNTS}
        self.turns += 1
        for k, n in counts.items():
            self.tokens[k] += n
        if row.get("local") is True:
            self.local_turns += 1
            return
        usd = turn_usd(str(row.get("model") or ""), **counts)
        if usd is None:
            self.unpriced_turns += 1
            self.unpriced_tokens += sum(counts.values())
        else:
            self.usd += usd

    @property
    def priced(self) -> bool:
        """Every turn has a known price (a local one costs nothing)."""
        return self.unpriced_turns == 0

    def payload(self) -> dict[str, Any]:
        """task.updated `cost` (protocol TaskCost): usd is None when any turn
        has no known price; local when every turn ran on this computer."""
        return dict(
            usd=round(self.usd, 9) if self.priced else None,
            local=self.turns > 0 and self.local_turns == self.turns,
            **self.tokens,
        )


def dollars(usd: float) -> str:
    """$1.23 from a dollar up; below it two significant digits, so a sub-cent
    amount still says something: $0.043, $0.0012. Same as the app's
    CostText.dollars."""
    if usd <= 0:
        return "$0"
    if usd >= 0.995:
        return f"${usd:.2f}"
    places = min(8, max(2, 1 - math.floor(math.log10(usd))))
    text = f"{usd:.{places}f}"
    if float(text) == 0:
        return "under $0.00000001"
    whole, frac = text.split(".")
    frac = frac[:2] + frac[2:].rstrip("0")
    return f"${whole}.{frac}"
