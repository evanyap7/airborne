"""What the user says or types while a task runs (Session.steer).

  classify(text, approval_open)   one of:
    stop      a stop word: the task stops, as when nothing runs (is_stop)
    yes, no   exactly a short yes or no, and only while an approval is open
    unclear   only yes, no and filler words while an approval is open
              ("yes no", "maybe", "um okay"): the approval stays open
    next      a new request ("and then open Mail"): it joins the task list
              and runs after this task; `text` is the request without its
              lead words
    correct   anything else: a change to the running task

Fixed rules and no model call: a correction is never held up by one, and no
model reads a correction as a yes. Whole utterances only, like stop words:
"yes, send it to Sam" is a correction, never an approval.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

from .audio.utterance import _bare, is_stop

YES = {"yes", "yeah", "yep", "yup", "go ahead", "do it", "approve", "approved", "yes go ahead", "yes do it"}
NO = {
    "no",
    "nope",
    "no thanks",
    "cancel",
    "stop that",
    "do not",
    "don't",
    "dont",
    "do not do it",
    "don't do it",
    "no don't",
    "deny",
    "decline",
}
# Words of an answer that is neither: the user is not sure, or said both.
FILLER = {
    "yes",
    "yeah",
    "yep",
    "yup",
    "no",
    "nope",
    "um",
    "uh",
    "er",
    "erm",
    "hmm",
    "hm",
    "mm",
    "mhm",
    "maybe",
    "perhaps",
    "ok",
    "okay",
    "sure",
    "wait",
    "what",
    "well",
    "so",
    "i",
    "don't",
    "dont",
    "know",
    "not",
    "guess",
    "think",
}
# A new request: lead words that put it after the task that runs now. "next"
# counts only with a comma or colon after it: "next tab" and "next page" are
# requests of their own about the screen now.
_POLITE = r"(?:(?:hey|ok|okay|oh|please|airborne|freefall)[\s,.]+)*"
_NEXT = re.compile(
    rf"^\s*{_POLITE}(?:also|and then|and after that|after that|afterwards|next\s*[,:;]|"
    r"(?:when|once|after) you(?:'re| are|’re) (?:done|finished)(?: with (?:that|this|it))?)"
    r"(?![\w'’])[\s,:;.\-]*",
    re.IGNORECASE,
)


# Words that mark a change to the running task: "open Safari instead",
# "type hi rather". With one, words that would also be an instant command
# correct the task; they never wait for it to end.
_CHANGE = re.compile(r"(?<![\w'’])(?:instead|rather)(?![\w'’])", re.IGNORECASE)
# What an `open` names when it points at the screen, not at an app: "open the
# second one", "open the other result" (the name instant.py read).
_ON_SCREEN = re.compile(
    r"^(?:first|second|third|fourth|fifth|last|next|previous|other|top|bottom|same)\b"
    r"|\b(?:ones?|results?|links?|items?|entr(?:y|ies)|options?|videos?|emails?|messages?)$",
    re.IGNORECASE,
)


def changes_course(text: str) -> bool:
    """The words say the running task should go another way ("... instead")."""
    return bool(_CHANGE.search(text))


def names_the_screen(name: str) -> bool:
    """An `open` name that points at something on screen, not at an app."""
    return bool(_ON_SCREEN.search(name.strip()))


@dataclass(frozen=True)
class Heard:
    kind: str  # stop | yes | no | unclear | next | correct
    text: str


def answer(text: str) -> bool | None:
    """True for exactly a short yes, False for exactly a short no, else None."""
    s = _bare(text)
    if s in YES:
        return True
    if s in NO:
        return False
    return None


def unclear(text: str) -> bool:
    """Only answer and filler words, and not exactly a yes or a no."""
    words = _bare(text).split()
    return bool(words) and answer(text) is None and all(w in FILLER for w in words)


def next_request(text: str) -> str | None:
    """The request after its lead words ("and then open Mail" -> "open Mail"),
    or None when it does not start with them or nothing follows them."""
    m = _NEXT.match(text)
    if m is None:
        return None
    rest = text[m.end() :].strip()
    return rest or None


def classify(text: str, approval_open: bool = False) -> Heard:
    text = " ".join(text.split())
    if is_stop(text):
        return Heard("stop", text)
    if approval_open:
        said = answer(text)
        if said is not None:
            return Heard("yes" if said else "no", text)
        if unclear(text):
            return Heard("unclear", text)
    if (rest := next_request(text)) is not None:
        return Heard("next", rest)
    return Heard("correct", text)
