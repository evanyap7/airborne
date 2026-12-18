"""Today's running total of what tasks cost, for the app's "Today: $0.04".

One small file in the data folder, data_dir/spend.json, kept whether or not
the outcome log (`log_outcomes`) is on. It holds amounts and token counts per
day and nothing else: no request, no model reply, no app or window name.
Days older than KEEP_DAYS are dropped when a task is added.

A file that cannot be read starts the day again from zero, and one that
cannot be written is skipped: a full disk must not stop the task it counts.
"""

from __future__ import annotations

import json
import os
import tempfile
import time
from pathlib import Path
from typing import Callable

from .pricing import COUNTS, Spend

FILE_NAME = "spend.json"
KEEP_DAYS = 31


def _local_day() -> str:
    return time.strftime("%Y-%m-%d")


class SpendTally:
    def __init__(self, path: str | Path, today: Callable[[], str] = _local_day):
        self.path, self._today = Path(path), today

    @classmethod
    def in_data_dir(cls, data_dir: str | Path) -> "SpendTally":
        return cls(Path(data_dir).expanduser() / FILE_NAME)

    def _days(self) -> dict[str, dict]:
        try:
            days = json.loads(self.path.read_text(encoding="utf-8"))["days"]
        except (OSError, ValueError, KeyError, TypeError):
            return {}
        return {k: v for k, v in days.items() if isinstance(v, dict)} if isinstance(days, dict) else {}

    @staticmethod
    def _shown(day: dict) -> dict:
        """task.updated `today` (protocol DayCost)."""
        try:
            return dict(
                usd=round(float(day.get("usd", 0)), 9),
                tasks=int(day.get("tasks", 0)),
                unpriced_tokens=int(day.get("unpriced_tokens", 0)),
            )
        except (TypeError, ValueError):
            return dict(usd=0, tasks=0, unpriced_tokens=0)

    def today(self) -> dict:
        return self._shown(self._days().get(self._today(), {}))

    def add(self, spend: Spend) -> dict:
        """Count one task's turns in today's total; returns the new total."""
        key = self._today()
        days = self._days()
        fresh = {"usd": 0.0, "tasks": 0, "unpriced_tokens": 0, **dict.fromkeys(COUNTS, 0)}
        try:
            day = {k: type(v)(days.get(key, {}).get(k, v)) for k, v in fresh.items()}
        except (TypeError, ValueError):
            day = fresh  # a hand-edited day starts again
        day["usd"] = round(day["usd"] + spend.usd, 9)
        day["tasks"] += 1
        day["unpriced_tokens"] += spend.unpriced_tokens
        for k in COUNTS:
            day[k] += spend.tokens[k]
        days[key] = day
        oldest = _days_before(key, KEEP_DAYS)
        self._write({"days": {k: v for k, v in sorted(days.items()) if k >= oldest}})
        return self._shown(day)

    def _write(self, data: dict) -> None:
        try:
            self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            fd, tmp = tempfile.mkstemp(dir=self.path.parent, prefix=".spend-", suffix=".tmp")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    json.dump(data, fh)
                os.chmod(tmp, 0o600)
                os.replace(tmp, self.path)
            except BaseException:
                Path(tmp).unlink(missing_ok=True)
                raise
        except OSError:
            pass  # a full disk must not stop the task it counts


def _days_before(day: str, n: int) -> str:
    """The date n days before `day` (YYYY-MM-DD), as text that sorts by date."""
    try:
        t = time.mktime(time.strptime(day, "%Y-%m-%d")) - n * 86400
    except ValueError:
        return ""
    return time.strftime("%Y-%m-%d", time.localtime(t))
