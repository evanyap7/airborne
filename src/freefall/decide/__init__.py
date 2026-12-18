"""Decider registry.

Specs:
  local                          offline heuristics (default, no network)
  openai:gpt-6-luna              OpenAI Decisions API
  gemini-decision[:<model>]      Google Gemini Decisions API (gemini-decision-2
                                 by default, or gemini-decision-1); also
                                 spelled gemini:gemini-decision-2
  structured:<provider spec>     JSON answers from any provider, e.g.
                                 structured:openrouter:google/gemini-2.5-flash
  jev[:<model>]                  TypeSafe Jev (optional)
  jev:openrouter:<model>         Jev through OpenRouter's Decisions API,
                                 e.g. jev:openrouter:typesafe/jev-1.14
  nemotron[:<model>]             NVIDIA Nemotron 3.5 Decision on your own
                                 vLLM or SGLang server (text only, no key)
"""

from __future__ import annotations

import importlib

from ..config import Config, ConfigError, split_spec
from ..providers import instantiate
from .base import Answer, Decider, Question

__all__ = ["get_decider", "get_done_checker", "Answer", "Decider", "Question", "DECIDERS", "DONE_CHECKER"]

# The model that judges "is the task really done" for a Claude planner.
DONE_CHECKER = "anthropic:claude-haiku-5-5"
# Checkers that answer that question with a flat 0.5 (decide/local.py).
_NO_LOOK = frozenset({"local", "heuristic", "none"})

DECIDERS: dict[str, str] = {
    "local": "local",
    "heuristic": "local",
    "none": "local",
    "fake": "fake",
    "openai": "openai_decisions",
    "openai-decisions": "openai_decisions",
    "decisions": "openai_decisions",
    "gemini-decision": "gemini_decisions",
    # gemini:gemini-decision-2, spelled like openai:gpt-6-luna (public #1564, VIKSIT-GARG).
    "gemini": "gemini_decisions",
    "structured": "structured",
    "jev": "jev",
    "typesafe": "jev",
    "nemotron": "nemotron",
}


def get_decider(spec: str, config: Config | None = None) -> Decider:
    config = config or Config()
    kind, rest = split_spec(spec)
    mod_name = DECIDERS.get(kind)
    if mod_name is None:
        raise ConfigError(f"unknown decider {kind!r}; known: {', '.join(sorted(DECIDERS))}")
    try:
        module = importlib.import_module(f"{__name__}.{mod_name}")
    except ModuleNotFoundError as exc:
        raise ConfigError(f"decider {kind!r} is not available in this build ({exc.name})") from exc
    return instantiate(module, "Decider", rest, config)


def get_done_checker(config: Config, provider: str | None = None, decider: str | None = None) -> Decider | None:
    """Who checks a task before it is called done, besides the decider, or None.

    Only for a Claude planner on the Anthropic key whose decider is the
    offline one (no OpenAI key): that decider never looks at the screen, so
    Claude Haiku 5.5 does, on the same key. No other setup gets one, so the
    screen never goes to a company the planner does not already send it to.
    `done_check = "off"` turns it off. `provider` and `decider`: the specs a
    session runs with when they differ from the config's.
    """
    if (config.done_check or "auto").strip().lower() != "auto":
        return None
    if split_spec(provider or config.provider)[0] != "anthropic":
        return None
    if split_spec(decider or config.decider)[0] not in _NO_LOOK:
        return None
    from ..providers import get_provider
    from .structured import StructuredDecider

    return StructuredDecider(get_provider(DONE_CHECKER, config))
