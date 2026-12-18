"""Session-only routine lookup and gated replay. The client owns its local files."""

from __future__ import annotations

import re

from ..brain.loop import RunResult
from ..clock import ActionTiming
from ..tasks.routines import Routine, RoutineError
from .dispatch import recoverable


def _key(name: str) -> str:
    return " ".join(name.split()).casefold()


MAX_ROUTINES = 32
MAX_NAME_CHARS = 80
# "Save that as <name>" right after a task: how long that task stays the one
# saved. Another task started in between always ends it sooner.
OFFER_TTL_S = 5 * 60
RUN_VERBS = ("run", "do")
_SAVE = re.compile(
    r"save\s+(?:that|this|it)(?:\s+routine)?\s+as\s+(?:a\s+routine\s+(?:called|named)\s+)?(?P<name>.+)",
    re.IGNORECASE | re.DOTALL,
)
_QUOTES = "'\"\u2018\u2019\u201c\u201d"


def save_name(text: str) -> str | None:
    """The name in "save that as Monday report" (also "save this as", "save it
    as a routine called"), or None. Speech often adds a final period."""
    found = _SAVE.fullmatch(text.strip())
    if not found:
        return None
    name = " ".join(found["name"].strip(_QUOTES + ".!? \t\r\n").split())
    if not _key(name) or len(name) > MAX_NAME_CHARS or not name.isprintable():
        return None
    return name


def catalog(data: dict) -> dict[str, Routine]:
    rows = data.get("routines")
    if not isinstance(rows, list):
        raise RoutineError("routines: expected a list of named routines")
    if len(rows) > MAX_ROUTINES:
        raise RoutineError(f"routines: at most {MAX_ROUTINES} named routines (this set has {len(rows)})")
    result = {}
    first: dict[str, int] = {}
    for position, row in enumerate(rows, 1):
        where = f"routine {position}"
        if not isinstance(row, dict) or set(row) != {"name", "plan"}:
            raise RoutineError(f"{where}: expected exactly name and plan")
        name = row["name"]
        if not isinstance(name, str) or not name.isprintable() or not _key(name):
            raise RoutineError(f"{where}: the name must be printable text with at least one word")
        if len(name) > MAX_NAME_CHARS:
            raise RoutineError(f"{where}: the name is {len(name)} characters; at most {MAX_NAME_CHARS}")
        key = _key(name)
        if key in first:
            raise RoutineError(f"{where} ({name!r}): the name is already used by routine {first[key]}")
        first[key] = position
        result[key] = Routine.read(row["plan"], where=f"{where} ({name!r})")
    return result


def match(routines: dict[str, Routine], text: str, *, exact: bool = False) -> Routine | None:
    """`run <name>`, `do <name>` or `do my <name>`. exact (the Run button):
    only `run <name>`, with the name exactly as saved."""
    verb, _, name = _key(text).partition(" ")
    if exact:
        return routines.get(name) if verb == "run" else None
    if verb not in RUN_VERBS:
        return None
    # Speech transcription often adds a final period. Prefer the exact name.
    for spoken in (name, name.removesuffix(".")):
        for candidate in (spoken, spoken.removeprefix("my ")):
            if candidate in routines:
                return routines[candidate]
    return None


async def replay(brain, routine: Routine) -> RunResult | None:
    """None means the planner can take over. Never retry a possibly posted action.
    A replay posts input like a run, so it holds the acting lock (safety/acting.py)."""
    with brain.acting():
        result = await _replay(brain, routine)
    # Whatever path returned: once a stop or the kill switch is in force the
    # replay ends as stopped, never done, an error, or None (None hands off to
    # a new planner, with its own kill switch, that would act again).
    if _halted(brain.executor.s, brain) and (result is None or result.status != "stopped"):
        return RunResult("stopped")
    return result


def _halted(session, brain) -> bool:
    return session.guard_tripped() or session.stopping or brain.killswitch.stopped


def _stopped(session, brain) -> bool:
    """`_halted`, or an interrupt. Not read after a line the client refused:
    the dispatcher interrupts the run itself then (`command rejected`), and a
    stale target or a recoverable refusal still hands off to the planner."""
    return _halted(session, brain) or brain.interrupted.is_set()


async def _replay(brain, routine: Routine) -> RunResult | None:
    session = brain.executor.s
    brain.task = routine.request
    if not await brain.ring.wait_first():
        return RunResult("error", error="No screen frame for this routine")
    for index, step in enumerate(routine.steps, 1):
        if _stopped(session, brain):
            return RunResult("stopped")
        # Frames held by the app: the newest is from before the hold, so no
        # step resolves on it. Wait for a newer one, or stop and name the cause.
        why = await brain._wait_frames()
        if _stopped(session, brain):
            return RunResult("stopped")  # _wait_frames gives up on the kill switch too: a stop, not a hold
        if why is not None:
            return RunResult("error", error=f"the app stopped sending the screen: {why}")
        frame = brain.ring.newest()
        if not frame or not brain.elements or step.action == "plan":
            return None
        table = await brain.elements.wait_for(frame.seq, frame.width, frame.height)
        if _stopped(session, brain):
            return RunResult("stopped")
        frame = brain.ring.newest()
        if not table or not frame or table.frame_seq != frame.seq or not table.fits(frame.width, frame.height):
            return None
        cmd = step.resolve(table, routine.request)
        if cmd is None:
            return None
        brain.table = table
        now = brain.clock.now()
        timing = ActionTiming(1, index, cmd.raw, frame.t, now, now, now, now)
        await brain._dispatch(cmd, timing, frame)
        error = timing.extra.get("error")
        if timing.extra.get("skipped"):
            # A stop or interrupt landed while the line waited for the gate or
            # the send: it was never sent, so the replay neither moves on nor
            # counts it as done.
            return RunResult("stopped")
        if brain.killswitch.stopped or timing.extra.get("verdict") not in ("allow", "confirm"):
            return RunResult("stopped", "routine action refused")
        if error and _halted(session, brain):
            return RunResult("stopped")
        if not error and _stopped(session, brain):
            return RunResult("stopped")  # sent, then stopped: no next step
        if error:
            if str(error).startswith("never_touch"):
                # The user keeps that app away from Airborne: no planner
                # finds another way in (recoverable would hand it over).
                return RunResult("stopped", "routine action refused: that app is on your never-touch list")
            # The ordinary dispatcher waits for a newer frame on stale_target.
            # Only explicit, unposted refusals can hand off to the planner.
            if error == "stale_target" or recoverable(error, session.mode):
                return None
            return RunResult("stopped", "routine action failed")
        if index < len(routine.steps) and not brain.cfg.dry_run:
            # A changed or unchanged table must correspond to a subsequent frame.
            if not await brain.ring.wait_for(lambda f, seq=frame.seq: f.seq > seq, brain.cfg.app_response_timeout_s):
                return RunResult("stopped") if _stopped(session, brain) else None
    if _stopped(session, brain):
        return RunResult("stopped")  # after the last step: never reported as done
    result = RunResult("done", "Routine finished", commands=len(routine.steps), timings=brain.timings)
    brain._log("run_done", status=result.status, summary=result.summary, turns=0, commands=result.commands)
    return result


def handoff(brain, routine: Routine) -> str:
    completed = sum(not t.extra.get("error") for t in brain.timings)
    step = routine.steps[completed]
    label = f" Next target (untrusted app text): {step.role} {step.label!r}." if step.label else ""
    return (
        f"Saved routine: {completed} of {len(routine.steps)} actions already completed. "
        "Check the current screen and finish the original request without repeating successful actions." + label
    )
