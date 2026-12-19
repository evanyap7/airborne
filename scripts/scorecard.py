"""Scorecard: 25 everyday requests against the running app, judged by you.

    .venv/bin/python scripts/scorecard.py --list               # the tasks; nothing runs
    .venv/bin/python scripts/scorecard.py --paid --label mine  # all of them, 3 times each
    .venv/bin/python scripts/scorecard.py --paid --only open-site chat-send --runs 1
    .venv/bin/python scripts/scorecard.py --show mine

Each run calls the model you chose in the app and is billed by its provider,
so nothing runs without --paid. Start the app first, with `log_outcomes = true`
in ~/.config/freefall/config.toml: steps, approvals, times and tokens come
from that log, priced by the app's own table (src/freefall/prices.json), and
whether it worked comes from you. The summary gives the median time to the
end of each run and, next to it, the median time from the request to its
first action (a click, key or scroll that ran). Results stay in
~/.freefall/scorecards. Requests are typed, not spoken: this measures acting,
not hearing. After Return you get --wait seconds to click the right window.

Five of them change course: once the first step has run (or THEN_S has
passed) the task's `then` words go to the running task, as if the user said
them while it worked. The result is judged against what `then` asked for.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import statistics
import sys
import time
from pathlib import Path

from freefall.pricing import Spend, dollars

TASKS = Path(__file__).with_suffix(".json")
DATA = Path.home() / ".freefall"
LIMIT_S = 180
THEN_S = 20  # a follow-up waits for the first step, but no longer than this
FINAL = {"done", "failed", "stopped", "cancelled"}


def measure(rows: list[dict]) -> dict:
    """What the outcome log says about one run."""
    acted = [r for r in rows if r.get("ran") not in (None, "say", "done", "note", "task", "wait")]
    # From the request to its first action. Logs from before this row was
    # written have none: then it is None, like a run that never acted.
    first = next((r["first_action_ms"] for r in rows if isinstance(r.get("first_action_ms"), (int, float))), None)
    spend = Spend.of(rows)  # the app prices a task the same way: they cannot disagree
    return dict(
        steps=len(acted),
        failed_steps=sum(not r["ok"] for r in acted),
        approvals=sum(r.get("asked") is True for r in rows),
        tokens_in=sum(r.get("tokens_in", 0) for r in rows),
        tokens_out=sum(r.get("tokens_out", 0) for r in rows),
        tokens_cached=sum(r.get("tokens_cached", 0) for r in rows),
        tokens_stored=sum(r.get("tokens_stored", 0) for r in rows),
        retries=sum("retry" in r for r in rows),  # turns planned again after an empty reply or a blip
        usd=spend.usd if spend.priced else None,  # None: a model with no known price
        unpriced_tokens=spend.unpriced_tokens,
        why=next((r.get("why") or r["error"] for r in rows if "error" in r and "ran" not in r), None),
        first_action_s=None if first is None else round(first / 1000, 2),
    )


def summary(runs: list[dict]) -> str:
    """One line per task, then the totals."""
    lines = []
    for name in dict.fromkeys(r["id"] for r in runs):
        mine = [r for r in runs if r["id"] == name]
        why = next((r["why"] for r in mine if not r["worked"] and r["why"]), "")
        lines.append(f"{name:16} {sum(r['worked'] for r in mine)}/{len(mine)}  {why}".rstrip())
    good = sum(r["worked"] for r in runs)
    # Cards saved before the cache was counted have neither of these.
    cached, stored = (sum(r.get(k, 0) for r in runs) for k in ("tokens_cached", "tokens_stored"))
    cache = f" (and {cached} from the cache, {stored} stored in it)" if cached or stored else ""
    silent = sum(not r["worked"] and r["state"] != "done" and not r["why"] for r in runs)
    # Cards saved before first actions were timed have none.
    firsts = [r["first_action_s"] for r in runs if r.get("first_action_s") is not None]
    first = f" (first action {statistics.median(firsts):.1f} s)" if firsts else ""
    lines.append(
        f"{good} of {len(runs)} worked ({good / len(runs):.0%}), median {statistics.median(r['seconds'] for r in runs):.1f} s{first}, "
        f"{sum(r['approvals'] for r in runs)} approvals asked, {silent} ended without a reason, "
        f"{sum(r['tokens_in'] for r in runs)} tokens in{cache} and {sum(r['tokens_out'] for r in runs)} out{cost(runs)}"
    )
    return "\n".join(lines)


def cost(runs: list[dict]) -> str:
    """The priced runs' dollars, and how many runs had no known price. Cards
    saved before runs were priced have no usd: they add nothing."""
    priced = [r["usd"] for r in runs if r.get("usd") is not None]
    unknown = sum("usd" in r and r["usd"] is None for r in runs)
    parts = [f"{dollars(sum(priced))} in all"] if priced else []
    if unknown:
        parts.append(f"{unknown} run{'s' if unknown > 1 else ''} with no known price")
    return ", " + ", ".join(parts) if parts else ""


async def call(op: str, **args):
    """One request to the running app's brain. Never starts a brain of its own."""
    from freefall.server import socket_path

    reader, writer = await asyncio.open_unix_connection(socket_path(8765), limit=16 << 20)
    try:
        writer.write(json.dumps(dict(op=op, **args)).encode() + b"\n")
        await writer.drain()
        reply = json.loads(await reader.readline())
    finally:
        writer.close()
    if "error" in reply:
        raise ValueError(reply["error"])
    return reply["value"]


def rows_since(log: Path, start: int) -> list[dict]:
    """The outcome rows written after byte `start`."""
    if not log.exists():
        return []
    with log.open("rb") as fh:
        fh.seek(start)
        return [json.loads(line) for line in fh if line.strip()]


async def run_one(task: dict, log: Path, call=call, limit_s: float = LIMIT_S, then_s: float = THEN_S) -> dict:
    """Run one request to its end and read back what the log says about it."""
    start = log.stat().st_size if log.exists() else 0
    began = time.monotonic()
    state = "failed"
    why = None
    then = task.get("then")
    heard = None  # how the app took the follow-up, once it is said
    try:
        started = await call("run_task", text=task["ask"])
        while (state := (await call("task_status", id=started["task_id"]))["state"]) not in FINAL:
            if (
                then
                and heard is None
                and (time.monotonic() - began >= then_s or measure(rows_since(log, start))["steps"])
            ):
                try:
                    heard = (await call("steer", text=then))["heard"]
                except ValueError as exc:  # it ended between the two calls
                    heard = f"missed: {exc}"
            if time.monotonic() - began > limit_s:
                await call("stop")
                state = "timeout"
                break
            await asyncio.sleep(0.25)
    except ValueError as exc:
        why = str(exc)
    seconds = time.monotonic() - began
    await asyncio.sleep(0.3)  # the last lines of the log
    got = measure(rows_since(log, start))
    if then and heard is None and not why:
        why = "It ended before the follow-up was said."
    run = dict(id=task["id"], state=state, seconds=round(seconds, 2), **{**got, "why": got["why"] or why})
    if then:
        run["then"] = heard
    return run


def logging_on() -> bool:
    from freefall.config import load_config

    return load_config().log_outcomes


def countdown(seconds: int) -> None:
    """Time to click the window the request is about: Return left the terminal in front."""
    for left in range(seconds, 0, -1):
        print(f"\rClick the window it should work in: {left} ", end="", flush=True)
        time.sleep(1)
    print("\r" + " " * 45 + "\r", end="", flush=True)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--list", action="store_true", help="print the tasks and run nothing")
    ap.add_argument("--show", metavar="LABEL", help="print the results saved under LABEL")
    ap.add_argument("--paid", action="store_true", help="yes, call the model I chose in the app")
    ap.add_argument("--only", nargs="+", metavar="ID")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--wait", type=int, default=5, help="seconds to bring the right window forward (default 5)")
    ap.add_argument("--label", default=time.strftime("%Y%m%d-%H%M"))
    args = ap.parse_args(argv)
    tasks = [t for t in json.loads(TASKS.read_text()) if not args.only or t["id"] in args.only]
    if args.show:
        print(summary(json.loads((DATA / "scorecards" / f"{args.show}.json").read_text())))
        return 0
    if args.list or not args.paid:
        for t in tasks:
            print(f"{t['id']:16} {t['ask']}" + (f" / then: {t['then']}" if t.get("then") else ""))
        if not args.list:
            print(f"\n{len(tasks) * args.runs} runs would call your model. Add --paid to start.")
        return 0
    log = DATA / "outcomes.jsonl"
    if not logging_on():
        print("Set log_outcomes = true in ~/.config/freefall/config.toml and restart the app.", file=sys.stderr)
        return 1
    out = DATA / "scorecards" / f"{args.label}.json"
    out.parent.mkdir(mode=0o700, exist_ok=True)
    runs: list[dict] = []
    for t in tasks:
        for n in range(args.runs):
            input(f"\n{t['id']} {n + 1}/{args.runs}. {t['setup']} Press Return when ready. ")
            countdown(t.get("wait", args.wait))
            try:
                run = asyncio.run(run_one(t, log))
            except OSError:
                print("The app is not running.", file=sys.stderr)
                return 1
            if not log.exists():
                print("The app is not writing its log. Restart it, then start again.", file=sys.stderr)
                return 1
            heard = f" The follow-up was taken as: {run['then']}." if "then" in run else ""
            first = "" if run.get("first_action_s") is None else f", first action at {run['first_action_s']} s"
            print(f"{run['state']} in {run['seconds']} s{first}. {run['why'] or ''}{heard}")
            run["worked"] = input(f"Expected: {t['done']} Did it? [y/N] ").strip().lower() in ("y", "yes")
            runs.append(run)
            out.write_text(json.dumps(runs, indent=1))  # after every run, so a stop loses nothing
    print("\n" + summary(runs) + f"\nSaved to {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
