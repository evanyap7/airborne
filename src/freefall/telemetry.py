"""Local-only JSONL log of timings and events. Nothing ever leaves the machine.

One file per session under `runs/`. Each line is a JSON object with `t`
(session seconds), `type` and fields. Frames are not stored, only their
sizes and timestamps. Typed text is stored, so treat runs/ as private.
"""

from __future__ import annotations

import json
import os
import re
import time
import uuid
from codecs import BOM_UTF8
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from .clock import SessionClock


class Telemetry:
    def __init__(self, runs_dir: str | Path, clock: SessionClock, session_id: str | None = None, enabled: bool = True):
        self.clock = clock
        self.session_id = session_id or time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]
        self.enabled = enabled
        self.path: Path | None = None
        self._fh = None
        if enabled:
            d = Path(runs_dir)
            # Typed text lands here: a new runs dir and every log are owner-only.
            # An existing dir keeps the mode its owner gave it.
            d.mkdir(mode=0o700, parents=True, exist_ok=True)
            self.path = d / f"{self.session_id}.jsonl"
            fd = os.open(self.path, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
            self._fh = os.fdopen(fd, "a", encoding="utf-8")

    def event(self, type_: str, **fields: Any) -> None:
        if not self._fh:
            return
        rec = {"t": round(self.clock.now(), 4), "type": type_, **fields}
        self._fh.write(json.dumps(rec, default=str) + "\n")
        self._fh.flush()

    def close(self) -> None:
        if self._fh:
            self._fh.close()
            self._fh = None


QUOTED = re.compile(r'"(?:\\.|[^"\\])*(?:"|$)|“[^”]*(?:”|$)')


# Why a task ended in error, in the log's own words. The message itself may
# quote a provider's reply or an exception, which can hold anything, so only
# these fixed reasons are kept; the stop reason is a provider's own word.
_ERROR_REASONS = (
    (re.compile(r"the planner returned no text(?: \(the model stopped with ([a-z_]{1,40})\))?"), None),
    (re.compile(r"Claude declined this request|the model (?:declined|refused)"), "the model declined the request"),
    (re.compile(r"the app stopped sending the screen"), "the app stopped sending the screen"),
    (re.compile(r"no new picture of the screen came"), "no new picture of the screen came"),
    (re.compile(r"\btime(?:d)? ?out\b|Timeout", re.I), "the model call timed out"),
    (re.compile(r"\bHTTP ([1-5]\d\d)\b"), "the model call failed (HTTP {})"),
)


def error_reason(message: str) -> str:
    """Why a task ended with code "error", as a fixed phrase."""
    for rx, phrase in _ERROR_REASONS:
        if m := rx.search(message):
            if phrase is None:
                return "the planner returned no text" + (f" (the model stopped with {m[1]})" if m[1] else "")
            return phrase.format(*m.groups())
    return "the model call failed" if message.startswith("Model call failed") else "the task failed"


class OutcomeLog:
    """What each step did and why a task ended, one JSON line each, so "it did
    nothing" can be looked up later. Unlike `Telemetry` it holds no request,
    typed text, reply or on-screen name: verbs, results, error codes, times."""

    MAX_BYTES = 2_000_000

    def __init__(self, path: str | Path, session: str):
        self.path, self.session = Path(path), session
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if self.path.exists() and self.path.stat().st_size > self.MAX_BYTES:
            self.path.replace(self.path.with_name(self.path.name + ".old"))

    def write(self, **fields: Any) -> None:
        row = {"at": time.strftime("%Y-%m-%dT%H:%M:%S"), "session": self.session, **fields}
        try:
            fd = os.open(self.path, os.O_CREAT | os.O_APPEND | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "a", encoding="utf-8") as fh:
                fh.write(json.dumps({k: v for k, v in row.items() if v is not None}) + "\n")
        except OSError:
            pass  # a full disk must not stop the task it describes

    def ran(self, verb: str, error: str | None, seconds: float) -> None:
        code = (error or "").split(":")[0].strip()
        if error and not re.fullmatch(r"[a-z][a-z_ ]{0,39}", code):
            code = "other"
        self.write(ran=verb, ok=not error, error=code or None, ms=round(seconds * 1000))

    def stopped(self, code: str, message: str) -> None:
        """Only the stop's own sentence is kept, without what it quotes. An
        error keeps a fixed reason (`error_reason`)."""
        why = QUOTED.sub('"..."', message) if code == "stopped" else error_reason(message) if code == "error" else None
        self.write(error=code, why=why)


class RunRecordError(ValueError):
    def __init__(self, line: int, message: str, *, unterminated: bool = False) -> None:
        super().__init__(f"line {line}: {message}")
        self.unterminated = unterminated


def iter_run(path: str | Path) -> Iterator[dict[str, Any]]:
    """Read events in order, identifying a possibly interrupted final write."""
    path = Path(path)
    if path.exists() and not path.is_file():
        # A device such as /dev/zero, or a FIFO: reading it never ends, so it
        # is not a run log. Reported like any other unreadable record.
        raise RunRecordError(0, "not a regular file")
    with path.open("rb") as fh:
        for lineno, row in enumerate(fh, 1):
            # Windows PowerShell may prepend a BOM to the file, never to each record.
            if lineno == 1:
                row = row.removeprefix(BOM_UTF8)
            if not row.strip():
                continue
            unterminated = not row.endswith(b"\n")
            # Decode each record separately so a partial UTF-8 sequence at EOF
            # does not prevent earlier records from being read.
            try:
                line = row.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise RunRecordError(
                    lineno,
                    "invalid UTF-8",
                    unterminated=unterminated and exc.reason == "unexpected end of data",
                ) from None
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                raise RunRecordError(lineno, "invalid JSON record", unterminated=unterminated) from None
            if not isinstance(record, dict) or not isinstance(record.get("type"), str):
                raise RunRecordError(lineno, "expected an event object with a string type")
            yield record


def read_run(path: str | Path) -> list[dict[str, Any]]:
    return list(iter_run(path))
