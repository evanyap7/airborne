"""Hand coding work to a headless coding agent (Claude Code, Codex) by voice.

"ask Claude Code to fix the failing test in my airborne project" starts the
configured agent command in the folder the user listed for "airborne" and,
when it ends, says one short sentence about what it did. The full output is
kept in the task's notes (History in the app).

Conservative by design:

- Only explicit phrasings at the start of a request count ("ask Claude Code
  to", "have Claude Code", "tell the coding agent to", "ask Codex to").
  Anything else stays a normal request.
- Off unless the app that started the brain turned it on (`serve
  --handoff`, Settings > Coding agent); never from a config file.
- Only in folders the user listed. The project name in the request is
  matched against that list; no match is refused with the reason.
- The agent runs as a subprocess with no shell. The request is one argument
  after `--`, never part of a command string. Commands that skip the agent's
  own permission checks, and shells, are refused.
- It has a time limit, and a stop (a stop word, Esc twice, Stop) ends the
  agent and everything it started (its process group).
- The agent gets no model API keys from the brain's environment, so Claude
  Code and Codex use the user's own sign-in, not a key Airborne holds.

The session side (approval, task state, the spoken sentence) is in
server/session.py `start_handoff`.
"""

from __future__ import annotations

import asyncio
import atexit
import json
import os
import re
import signal
import sys
import threading
from contextlib import suppress
from dataclasses import dataclass
from pathlib import Path

# Claude Code in print mode: JSON output (one result object), file edits
# accepted without asking, inside the working folder only. Anything else
# (shell commands, files outside the folder) is refused by Claude Code itself
# in print mode, since nobody is there to approve it.
DEFAULT_COMMAND = ("claude", "-p", "--output-format", "json", "--permission-mode", "acceptEdits")
DEFAULT_TIMEOUT_S = 600.0
MIN_TIMEOUT_S = 10.0
MAX_TIMEOUT_S = 3600.0
MAX_FOLDERS = 50
MAX_COMMAND_ARGS = 40
MAX_ARG_CHARS = 1000
MAX_NAME_CHARS = 80

# What is read of the agent's output (each of stdout and stderr), what the
# task's notes keep, and the longest spoken sentence.
READ_BYTES = 1_000_000
HISTORY_CHARS = 4000
SENTENCE_CHARS = 160
# After SIGTERM, how long the agent has to exit before SIGKILL.
KILL_GRACE_S = 2.0
# After the agent exits, how long a child still holding its output may keep it.
DRAIN_S = 3.0

WHERE = "Settings > Coding agent"

# Flags and values that turn off the agent's own permission checks or sandbox.
SKIP_FLAGS = frozenset(
    {
        "--dangerously-skip-permissions",
        "--allow-dangerously-skip-permissions",
        "--dangerously-bypass-approvals-and-sandbox",
        "--yolo",
    }
)
SKIP_VALUES = frozenset({"bypasspermissions", "danger-full-access"})
# Programs that would run a command string: the request must never reach one.
SHELLS = frozenset({"sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "env", "osascript", "xargs"})

# Where agent command line tools are usually installed. The app's PATH is
# short (launchd's), so these are searched after it.
EXTRA_BIN_DIRS = ("~/.local/bin", "~/.claude/local", "/opt/homebrew/bin", "/usr/local/bin")


@dataclass(frozen=True)
class Folder:
    name: str  # what the user says ("airborne")
    path: str  # absolute folder path


@dataclass(frozen=True)
class Settings:
    folders: tuple[Folder, ...]
    command: tuple[str, ...] = DEFAULT_COMMAND
    timeout_s: float = DEFAULT_TIMEOUT_S


@dataclass(frozen=True)
class Request:
    task: str  # what the agent is asked to do: the words after the trigger


@dataclass(frozen=True)
class Summary:
    ok: bool
    sentence: str  # one short sentence, spoken and shown
    output: str  # the agent's output for History (capped)


class Refusal(ValueError):
    """A handoff that does not start; the message says why, in plain words."""


# ------------------------------------------------------------------ detection

_AGENT = r"(?:claude[\s-]*code|the\s+coding\s+agent|codex)"
_TRIGGER = re.compile(
    r"^\s*(?:(?:hey|ok|okay)\s+airborne\W+)?(?:please\s+)?(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?"
    rf"(?:(?:ask|tell|get)\s+{_AGENT}\s+to|have\s+{_AGENT})(?=[\s,:]|$)[\s,:]*(?P<task>.*?)\s*$",
    re.IGNORECASE | re.DOTALL,
)


def detect(text: str) -> Request | None:
    """The request when `text` explicitly hands work to the coding agent, else None."""
    m = _TRIGGER.match(text or "")
    if m is None:
        return None
    task = re.sub(r"^to\s+", "", m.group("task"), flags=re.IGNORECASE)  # "have Claude Code to ..."
    return Request(task=task)


# --------------------------------------------------------------- folder match

_PREPS = frozenset({"in", "on", "for", "inside", "within", "at"})
_OWNERS = frozenset({"my", "the", "our", "this"})
_KINDS = frozenset({"project", "repo", "repository", "folder", "codebase", "directory"})
_MAX_NAME_WORDS = 5


def _words(text: str) -> list[str]:
    spaced = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", " ", text)  # UniversWebDev -> Univers Web Dev
    return re.findall(r"[a-z0-9]+", spaced.lower())


def _compact(words) -> str:
    return "".join(words)


def _after_place_word(words: list[str], start: int) -> bool:
    """words[start:] follows "in", "in my", "for the" and the like."""
    i = start - 1
    if i >= 0 and words[i] in _OWNERS:
        i -= 1
    return i >= 0 and words[i] in _PREPS


def _named_projects(words: list[str]) -> list[list[str]]:
    """The names in "in my X project", "the X repo" and the like."""
    out = []
    for k, w in enumerate(words):
        if w not in _KINDS:
            continue
        start = k
        while start > 0 and k - start < _MAX_NAME_WORDS and words[start - 1] not in _PREPS | _OWNERS:
            start -= 1
        if start < k and start > 0 and words[start - 1] in _PREPS | _OWNERS:
            out.append(words[start:k])
    return out


def match_folder(task: str, folders) -> Folder:
    """The listed folder the request names. Raises Refusal when none, or
    more than one equally, matches."""
    folders = tuple(folders)
    if not folders:
        raise Refusal(f"No project folders are listed. Add one in {WHERE}.")
    words = _words(task)
    named = _named_projects(words)
    found: dict[int, Folder] = {}
    for i, folder in enumerate(folders):
        target = _compact(_words(folder.name))
        if not target:
            continue
        if any(_compact(n) == target for n in named):
            found[i] = folder
            continue
        size = len(_words(folder.name))
        # Speech can split a name ("air borne") or join one: windows of a few words.
        for n in range(1, size + 3):
            if any(
                _compact(words[s : s + n]) == target and _after_place_word(words, s)
                for s in range(0, len(words) - n + 1)
            ):
                found[i] = folder
                break
    listed = ", ".join(f.name for f in folders[:8])
    if not found:
        if named:
            heard = " ".join(named[-1])
            raise Refusal(f"No project called {heard} in {WHERE}. Listed: {listed}.")
        raise Refusal(f"Say which project, for example: in my {folders[0].name} project. Listed: {listed}.")
    longest = max(len(_compact(_words(f.name))) for f in found.values())
    best = [f for f in found.values() if len(_compact(_words(f.name))) == longest]
    # A shorter name only counts as part of the longest ("web" in "web dev");
    # two different projects named in one request are never guessed between.
    top = _compact(_words(best[0].name))
    if len(best) > 1 or any(_compact(_words(f.name)) not in top for f in found.values()):
        names = ", ".join(f.name for f in found.values())
        raise Refusal(f"That matches more than one listed project ({names}). Name just one, or remove one in {WHERE}.")
    return best[0]


# ------------------------------------------------------------------ settings


def parse_settings(raw) -> Settings | None:
    """Settings from the app (`serve --handoff`), or None when off. Raises
    ValueError for anything malformed."""
    if raw is None or raw == {}:
        return None
    if not isinstance(raw, dict):
        raise ValueError("handoff settings must be an object")
    unknown = sorted(set(raw) - {"enabled", "folders", "command", "timeout_s"})
    if unknown:
        raise ValueError(f"handoff settings have unknown keys: {', '.join(unknown)}")
    enabled = raw.get("enabled", False)
    if not isinstance(enabled, bool):
        raise ValueError("handoff enabled must be true or false")
    if not enabled:
        return None
    folders = raw.get("folders", [])
    if not isinstance(folders, list) or len(folders) > MAX_FOLDERS:
        raise ValueError(f"handoff folders must be a list of at most {MAX_FOLDERS}")
    out = []
    for f in folders:
        if not isinstance(f, dict) or not isinstance(f.get("path"), str):
            raise ValueError("each handoff folder needs a path")
        path = f["path"]
        if not os.path.isabs(path) or "\x00" in path:
            raise ValueError("a handoff folder path must be absolute")
        name = f.get("name") or ""
        if not isinstance(name, str):
            raise ValueError("a handoff folder name must be text")
        name = " ".join(name.split()) or Path(path).name
        if len(name) > MAX_NAME_CHARS or not name.isprintable():
            raise ValueError("a handoff folder name must be short printable text")
        out.append(Folder(name, path))
    command = raw.get("command", list(DEFAULT_COMMAND))
    if (
        not isinstance(command, list)
        or not 1 <= len(command) <= MAX_COMMAND_ARGS
        or not all(isinstance(a, str) and len(a) <= MAX_ARG_CHARS and "\x00" not in a for a in command)
    ):
        raise ValueError("the handoff command must be a list of arguments")
    timeout = raw.get("timeout_s", DEFAULT_TIMEOUT_S)
    if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or timeout != timeout:
        raise ValueError("handoff timeout_s must be a number")
    timeout = min(MAX_TIMEOUT_S, max(MIN_TIMEOUT_S, float(timeout)))
    return Settings(folders=tuple(out), command=tuple(command), timeout_s=timeout)


def settings_from_arg(value: str | None) -> Settings | None:
    """`serve --handoff`: JSON settings, or "off"."""
    if value is None or value.strip().lower() in ("", "off"):
        return None
    try:
        raw = json.loads(value)
    except json.JSONDecodeError as exc:
        raise ValueError(f"--handoff is not valid JSON: {exc.msg}") from None
    return parse_settings(raw)


# ------------------------------------------------------------------- command


def check_command(command) -> str | None:
    """Why `command` may not run, or None."""
    if not command or not command[0].strip():
        return f"No coding agent command is set. Set one in {WHERE}."
    program = Path(command[0]).name.lower()
    if program in SHELLS:
        return f"The coding agent command runs {program}, a shell. Name the agent itself in {WHERE}."
    for arg in command[1:]:
        low = arg.lower()
        flag = low.partition("=")[0]
        # A value anywhere in the argument: `-c sandbox_mode="danger-full-access"`,
        # a `--settings` JSON with "defaultMode": "bypassPermissions".
        if flag in SKIP_FLAGS or any(value in low for value in SKIP_VALUES):
            return f"The coding agent command turns off its permission checks ({arg}). Remove it in {WHERE}."
    return None


def build_argv(command, program: str, task: str) -> list[str]:
    """The agent's argv: the program found, the configured arguments, then
    the request as one argument after `--`, so text starting with a dash is
    never read as an option."""
    args = list(command[1:])
    if not args or args[-1] != "--":
        args.append("--")
    return [program, *args, task]


def _search_path(env) -> list[str]:
    dirs = [d for d in (env.get("PATH") or "").split(os.pathsep) if d]
    home = env.get("HOME") or str(Path.home())
    for extra in EXTRA_BIN_DIRS:
        d = extra.replace("~", home, 1) if extra.startswith("~") else extra
        if d not in dirs:
            dirs.append(d)
    return dirs


def child_env(environ) -> dict[str, str]:
    """The agent's environment: the brain's, without model API keys (the
    agent signs in on its own, and a key would bill it to the API instead)
    and without the brain's own settings, plus the usual install folders on
    PATH."""
    env = {
        k: v
        for k, v in environ.items()
        if not k.upper().endswith("_API_KEY")
        and not k.upper().startswith("FREEFALL_")
        and k.upper() not in ("ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR")
    }
    env["PATH"] = os.pathsep.join(_search_path(environ))
    return env


def _executable(path: str) -> bool:
    return os.path.isfile(path) and os.access(path, os.X_OK)


def find_program(name: str, env) -> str | None:
    """The absolute path of the agent program, or None. A bare name is looked
    up in PATH's absolute folders (never the working folder)."""
    if os.path.isabs(name):
        return name if _executable(name) else None
    if os.sep in name or (os.altsep and os.altsep in name):
        return None  # a relative path would depend on the brain's working folder
    for d in _search_path(env):
        if not os.path.isabs(d):
            continue
        candidate = os.path.join(d, name)
        if _executable(candidate):
            return candidate
    return None


def agent_name(command) -> str:
    program = Path(command[0]).name if command else ""
    return {"claude": "Claude Code", "codex": "Codex"}.get(program.lower(), program or "The coding agent")


def _holds(folder: str, inner: str) -> bool:
    """`folder` is `inner` or a folder above it (/Users holds /Users/me)."""
    try:
        return os.path.commonpath([folder, inner]) == folder
    except ValueError:  # Windows: another drive
        return False


def check_folder(folder: Folder) -> str | None:
    """Why the agent may not run in `folder`, or None."""
    path = os.path.realpath(folder.path)
    if not os.path.isdir(path):
        return f"The folder for {folder.name} is missing ({folder.path}). Fix it in {WHERE}."
    if path == os.path.dirname(path) or _holds(path, os.path.realpath(str(Path.home()))):
        return f"The folder for {folder.name} is your whole disk or home folder. List a project folder in {WHERE}."
    return None


# ------------------------------------------------------------------- summary

_SENTENCE_END = re.compile(r"(?<=[.!?])\s+")


def _plain(text: str) -> str:
    lines = []
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#") or s.startswith("```"):
            if lines and lines[-1] != "":
                lines.append("")
            continue
        s = re.sub(r"^(?:[-*+]\s+|\d+[.)]\s+|>\s*)", "", s)
        s = re.sub(r"\*\*|__|`", "", s)
        s = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", s)
        lines.append(s)
    return " ".join(x for x in lines if x).strip()


def sentence_of(text: str) -> str:
    """The first sentence of `text`, without markdown, at most SENTENCE_CHARS."""
    plain = " ".join(_plain(text).split())
    if not plain:
        return ""
    first = _SENTENCE_END.split(plain, maxsplit=1)[0]
    if len(first) <= SENTENCE_CHARS:
        return first
    cut = first[: SENTENCE_CHARS - 3].rsplit(" ", 1)[0].rstrip(",;:")
    return cut + "..."


def _final_text(stdout: str) -> tuple[str, bool]:
    """(the agent's final message, whether it reported an error)."""
    text = stdout.strip()
    if not text:
        return "", False
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        data = None
    if isinstance(data, dict) and isinstance(data.get("result"), str):
        return data["result"], data.get("is_error") is True
    if isinstance(data, list):
        for item in reversed(data):
            if isinstance(item, dict) and isinstance(item.get("result"), str):
                return item["result"], item.get("is_error") is True
    # JSON lines (stream-json, codex --json): the last result or agent message.
    for line in reversed(text.splitlines()):
        try:
            item = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(item, dict):
            continue
        if isinstance(item.get("result"), str):
            return item["result"], item.get("is_error") is True
        inner = item.get("item")
        if isinstance(inner, dict) and inner.get("type") == "agent_message" and isinstance(inner.get("text"), str):
            return inner["text"], False
    return text, False


def _capped(text: str, limit: int = HISTORY_CHARS) -> str:
    return text if len(text) <= limit else text[:limit].rstrip() + "\n(cut: the output was longer)"


def summarize(stdout: str, stderr: str, returncode: int) -> Summary:
    final, is_error = _final_text(stdout)
    ok = returncode == 0 and not is_error
    sentence = sentence_of(final)
    output = final.strip()
    if not ok:
        tail = stderr.strip()[-1500:]
        if not sentence:
            sentence = sentence_of(tail.splitlines()[0] if tail else "") or f"it exited with code {returncode}"
        if tail:
            output = f"{output}\n\n{tail}".strip()
    return Summary(ok=ok, sentence=sentence, output=_capped(output))


# --------------------------------------------------------------------- run


@dataclass(frozen=True)
class Finished:
    returncode: int
    stdout: str
    stderr: str


# Process groups of agents still running, ended if the brain exits first.
_running: set[int] = set()


def _signal_group(pid: int, sig) -> None:
    if sys.platform == "win32":
        return
    with suppress(ProcessLookupError, PermissionError):
        os.killpg(pid, sig)


@atexit.register
def _end_all() -> None:
    for pid in list(_running):
        _signal_group(pid, signal.SIGKILL)


def _end_all_then_die(signum, _frame) -> None:
    _end_all()
    signal.signal(signum, signal.SIG_DFL)
    os.kill(os.getpid(), signum)


def _end_all_on_sigterm() -> None:
    """The app stops its brain with SIGTERM (Quit, or a restart for new
    settings), and by default that skips atexit. The agent has its own
    process group, so it would keep working with no time limit: end it first,
    then die of SIGTERM as before. Only while nobody else handles SIGTERM."""
    if sys.platform == "win32" or threading.current_thread() is not threading.main_thread():
        return
    with suppress(ValueError, OSError):
        if signal.getsignal(signal.SIGTERM) == signal.SIG_DFL:
            signal.signal(signal.SIGTERM, _end_all_then_die)


async def _read(stream, limit: int = READ_BYTES) -> bytes:
    kept = bytearray()
    while chunk := await stream.read(65536):
        if len(kept) < limit:
            kept += chunk[: limit - len(kept)]
    return bytes(kept)


async def _within(awaitable, seconds: float):
    """`awaitable`, or TimeoutError after `seconds` (asyncio.timeout, never
    wait_for: tests/test_no_wait_for.py)."""
    async with asyncio.timeout(seconds):
        return await awaitable


async def _end(proc) -> None:
    """End the agent and everything in its process group: SIGTERM, then
    SIGKILL after KILL_GRACE_S. Also run after a normal exit, for children
    the agent left behind."""
    if sys.platform == "win32":
        with suppress(ProcessLookupError):
            proc.kill()
        with suppress(Exception):
            await _within(proc.wait(), KILL_GRACE_S)
        return
    if proc.returncode is None:
        _signal_group(proc.pid, signal.SIGTERM)
        with suppress(TimeoutError):
            await _within(proc.wait(), KILL_GRACE_S)
    _signal_group(proc.pid, signal.SIGKILL)
    with suppress(TimeoutError):
        await _within(proc.wait(), KILL_GRACE_S)


async def run(argv: list[str], cwd: str, env: dict[str, str], timeout_s: float) -> Finished:
    """Run the agent with no shell, in its own process group, with nothing on
    stdin. Raises TimeoutError past `timeout_s`; a cancel (stop) ends it too.
    Either way the agent and its children are ended before this returns."""
    _end_all_on_sigterm()
    proc = await asyncio.create_subprocess_exec(
        *argv,
        cwd=cwd,
        env=env,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        start_new_session=sys.platform != "win32",
    )
    _running.add(proc.pid)
    readers = asyncio.gather(_read(proc.stdout), _read(proc.stderr))
    try:
        async with asyncio.timeout(timeout_s):
            code = await proc.wait()
        try:
            out, err = await _within(asyncio.shield(readers), DRAIN_S)
        except TimeoutError:
            await _end(proc)  # a child kept the output open: end it, keep what came
            try:
                out, err = await _within(readers, KILL_GRACE_S)
            except TimeoutError:  # a child outside the group still holds it
                out, err = b"", b"the agent's output stayed open after it exited"
    except BaseException:
        try:
            await _end(proc)
        finally:
            # A second stop can cut _end short while SIGTERM's grace runs:
            # the agent and its group still get SIGKILL before this returns.
            if sys.platform == "win32":
                with suppress(ProcessLookupError):
                    proc.kill()
            else:
                _signal_group(proc.pid, signal.SIGKILL)
            readers.cancel()
            with suppress(BaseException):
                await readers
            _running.discard(proc.pid)
        raise
    await _end(proc)
    _running.discard(proc.pid)
    return Finished(code, out.decode("utf-8", "replace"), err.decode("utf-8", "replace"))
