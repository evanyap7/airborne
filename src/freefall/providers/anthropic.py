"""Anthropic Messages API (streaming SSE) over httpx."""

from __future__ import annotations

import re
from typing import AsyncIterator, Sequence

from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

API_VERSION = "2023-06-01"

# Models that take an effort level (`output_config.effort`); the others answer
# a request that names one with an error.
_TAKES_EFFORT = re.compile(r"^claude-(haiku-5|sonnet-5|sonnet-4-6|opus-5|opus-4-[5-8]|fable|mythos)")
# Models that think unless told otherwise. Their thinking is counted against
# max_tokens, so a limit sized for a few command lines can be spent before the
# first line: the request asks for this much more.
_THINKS_UNASKED = re.compile(r"^claude-(haiku-5|sonnet-5|opus-5|fable|mythos)")
THINKING_ROOM = 2048

CACHE_MARK = {"type": "ephemeral"}
# What a finished reply is kept as, to send back unchanged on the next turn.
_KEPT_BLOCKS = ("thinking", "redacted_thinking", "text")


def _pictures(images: Sequence[Frame]) -> list[dict]:
    return [{"type": "image", "source": {"type": "base64", "media_type": f.mime, "data": f.b64()}} for f in images]


def build_payload(
    model: str,
    messages: list[Message],
    images: Sequence[Frame],
    max_tokens: int,
    *,
    effort: str = "",
    cache: bool = False,
) -> dict:
    """`messages` may hold earlier turns of one conversation: a user turn with
    the pictures it was sent with, an assistant turn with its content blocks as
    they came back. They are sent again exactly as they were, which is what
    lets the cache serve them and keeps their thinking blocks valid. `cache`
    marks the fixed instructions and the newest turn, so the next request of
    the conversation reads everything up to here from the cache."""
    system = "\n\n".join(m.content for m in messages if m.role == "system")
    convo: list[dict] = []
    for m in messages:
        if m.role == "system":
            continue
        if m.role == "assistant" and m.blocks:
            content = [dict(b) for b in m.blocks]
        else:
            content = [{"type": "text", "text": m.content}]
        if m.role == "user" and m.images:
            content = _pictures(m.images) + content
        convo.append({"role": m.role, "content": content})
    if images:
        if not convo or convo[-1]["role"] != "user":
            convo.append({"role": "user", "content": []})
        # Images before the text of the last user turn, as Anthropic recommends.
        convo[-1]["content"] = _pictures(images) + convo[-1]["content"]
    if _THINKS_UNASKED.match(model):
        max_tokens += THINKING_ROOM
    payload = {"model": model, "max_tokens": max_tokens, "messages": convo, "stream": True}
    if effort and _TAKES_EFFORT.match(model):
        payload["output_config"] = {"effort": effort}
    if system:
        payload["system"] = [{"type": "text", "text": system, "cache_control": dict(CACHE_MARK)}] if cache else system
    if cache and convo and convo[-1]["role"] == "user" and convo[-1]["content"]:
        convo[-1]["content"][-1] = {**convo[-1]["content"][-1], "cache_control": dict(CACHE_MARK)}
    return payload


class AnthropicProvider:
    supports_images = True
    supports_audio_in = False
    # The brain may send the earlier turns of a task with each request, and
    # ask for them to be cached (`stream(..., cache=True)`).
    keeps_conversation = True

    def __init__(self, model: str, api_key: str | None, base_url: str, effort: str = ""):
        self.model = model
        self.name = f"anthropic:{model}"
        self._key = api_key
        self.base_url = base_url
        self.effort = effort
        self.timing = StreamTiming()
        # The last reply's content blocks, whole, once its stream has finished;
        # None while it runs and when it ends early.
        self.reply: tuple[dict, ...] | None = None

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
        cache: bool = False,
    ) -> AsyncIterator[str]:
        if not self._key:
            raise ProviderError("no Anthropic API key (set ANTHROPIC_API_KEY)")
        self.timing = StreamTiming()
        self.reply = None
        blocks: dict[int, dict] = {}
        headers = {"x-api-key": self._key, "anthropic-version": API_VERSION, "content-type": "application/json"}
        payload = build_payload(self.model, messages, images, max_tokens, effort=self.effort, cache=cache)
        async for ev in sse_json(
            f"{self.base_url}/messages",
            headers=headers,
            payload=payload,
            timing=self.timing,
            base_url=self.base_url,
            model_spec=self.name,
        ):
            kind = ev.get("type")
            if kind == "content_block_start":
                block = ev.get("content_block")
                if isinstance(block, dict) and isinstance(ev.get("index"), int):
                    blocks[ev["index"]] = dict(block)
            elif kind == "content_block_delta":
                delta = ev.get("delta")
                if not isinstance(delta, dict):
                    raise ProviderError("Anthropic sent an invalid content block delta")
                index = ev.get("index") if isinstance(ev.get("index"), int) else 0
                part = delta.get("type")
                if part in ("thinking_delta", "signature_delta"):
                    field = "thinking" if part == "thinking_delta" else "signature"
                    piece = delta.get(field)
                    if isinstance(piece, str) and index in blocks:
                        blocks[index][field] = str(blocks[index].get(field) or "") + piece
                    continue
                if part != "text_delta":
                    continue
                text = delta.get("text")
                if not isinstance(text, str):
                    raise ProviderError("Anthropic sent an invalid content block delta")
                if text:
                    block = blocks.setdefault(index, {"type": "text", "text": ""})
                    block["text"] = str(block.get("text") or "") + text
                    self.timing.mark_token()
                    yield text
            elif kind == "message_start":
                usage = ev.get("message", {}).get("usage", {})
                self.timing.input_tokens = usage.get("input_tokens")
                self.timing.cache_read_tokens = usage.get("cache_read_input_tokens")
                self.timing.cache_write_tokens = usage.get("cache_creation_input_tokens")
            elif kind == "message_delta":
                self.timing.output_tokens = ev.get("usage", {}).get("output_tokens")
                stop = (ev.get("delta") or {}).get("stop_reason")
                if isinstance(stop, str):
                    self.timing.stop_reason = stop
                if stop == "max_tokens":
                    self.timing.truncated = True
                elif stop == "refusal":
                    category = ((ev.get("delta") or {}).get("stop_details") or {}).get("category")
                    why = f" ({category})" if isinstance(category, str) and category else ""
                    raise ProviderError(f"Claude declined this request{why}")
            elif kind == "error":
                raise ProviderError(f"Anthropic error: {ev.get('error', {}).get('type', 'unknown')}")
            elif kind == "message_stop":
                self.timing.mark_done()
                self.reply = tuple(
                    b
                    for _, b in sorted(blocks.items())
                    if b.get("type") in _KEPT_BLOCKS and (b.get("type") != "text" or b.get("text"))
                )
                return
        raise ProviderError("Anthropic stream ended before message_stop")


def create(model: str, config) -> AnthropicProvider:
    return AnthropicProvider(
        model, config.api_key("anthropic"), config.base_url("anthropic"), effort=getattr(config, "claude_effort", "")
    )
