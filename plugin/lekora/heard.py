"""What the user heard of a spoken reply they cut off (docs/voice.md §3).

The agent's history holds its whole reply; the phone knows how far the voice got. ``unheard_note``
finds that point in the reply and words the note that tells the agent, right after the reply, that
the rest was never said (owner, 2026-12-25: "treat the rest of the 90 like I don't know what it was").

Pure logic: how the note reaches the agent and stays in its history is ``hermes_adapter``'s part.
When the point isn't certain, less counts as heard, never more.
"""

from __future__ import annotations

import re
from typing import Iterable, Optional

from .voice_replies import spoken_text

# A word, or one character of a language written without spaces.
_CHARACTER = r"[\u3040-\u30ff\u3400-\u9fff\uf900-\ufaff]"
_LETTERS = rf"(?:(?!{_CHARACTER})[^\W_])+"
_WORDS = re.compile(rf"{_CHARACTER}|{_LETTERS}(?:['\u2019]{_LETTERS})*")

SPARE = 2          # this many words missing at the end is still "heard all of it"
_AGREE = 3         # words in a row that must agree again after a difference
_REACH = 6         # how far to look for them
_HEARD_WORDS = 14  # how much of each side the note quotes
_UNHEARD_WORDS = 8

_RULE = ("The user does not know any of it. Never say or imply that you already told them "
         "(\"as I said\", \"I already told you\"). If it still matters, say it as new.]")


def _words(text: str) -> list[tuple[str, int, int]]:
    return [(m.group().casefold().replace("\u2019", "'"), m.start(), m.end()) for m in _WORDS.finditer(text)]


def heard_until(reply: list[str], heard: list[str]) -> int:
    """How many of the reply's words were heard. The heard words are the reply's first ones, give or take
    a word the voice or the clean-up changed; from the first real difference on, nothing counts."""
    at = said = 0
    while said < len(heard) and at < len(reply):
        if heard[said] == reply[at]:
            said += 1
            at += 1
            continue
        for skipped in range(1, _REACH + 1):
            jump = next(((skip, skipped - skip) for skip in range(skipped + 1)
                         if len(heard) - said - skip >= _AGREE
                         and heard[said + skip:said + skip + _AGREE]
                         == reply[at + skipped - skip:at + skipped - skip + _AGREE]), None)
            if jump:
                said, at = said + jump[0], at + jump[1]
                break
        else:
            break
    return at


def _tail(text: str, words: list[tuple[str, int, int]]) -> str:
    start = words[-_HEARD_WORDS][1] if len(words) > _HEARD_WORDS else 0
    return ("…" if start else "") + text[start:words[-1][2]].strip()


def unheard_note(replies: Iterable[str], heard: str, *, writing: bool = False) -> Optional[str]:
    """The note for the agent, or None when there's nothing to correct. It is about "everything up to this
    message", not "your last reply", so it stays true on every later turn and several can stand in one call.

    ``replies``: what the agent wrote since the user's previous words, in order (Markdown as written).
    ``heard``: the words the phone really played of it; "" = none. ``writing``: the agent was still
    writing when it was cut off, so more may follow what's in ``replies``.
    """
    spoken = [text for text in (spoken_text(reply) for reply in replies) if text]
    heard = " ".join(str(heard or "").split())
    played = _words(heard)
    if not spoken:
        # Nothing was written since the user spoke, so nothing was cut off; or it's gone from here
        # (a restart), and then what was played is all there is to go by.
        return _cut_note(_tail(heard, played), None) if played else None
    if not played:
        return ("[The user cut off your spoken reply just before this message, before hearing any of it. "
                "Nothing you wrote between their previous message and this one was spoken. " + _RULE)
    # What was cut off before can still be saved after the user's words: those messages were never
    # going to be played, so the played words begin at a later one.
    reply, said, until = "", [], 0
    for first in range(len(spoken)):
        text = " ".join(spoken[first:])
        words = _words(text)
        found = heard_until([word for word, _, _ in words], [word for word, _, _ in played])
        if found > until or first == 0:
            reply, said, until = text, words, found
    if until == 0:  # not this reply's words: quote them as they were played, and claim no more
        return _cut_note(_tail(heard, played), None)
    if len(said) - until <= SPARE and not writing:
        return None
    rest = said[until:]
    begins = None
    if rest:
        end = rest[_UNHEARD_WORDS - 1][2] if len(rest) > _UNHEARD_WORDS else rest[-1][2]
        begins = reply[rest[0][1]:end] + ("…" if len(rest) > _UNHEARD_WORDS else "")
    return _cut_note(_tail(reply, said[:until]), begins)


def _cut_note(heard: str, begins: Optional[str]) -> str:
    rest = f"Everything you wrote after that, from «{begins}» up to this message," if begins \
        else "Anything you wrote after that, up to this message,"
    return (f"[The user cut off your spoken reply just before this message. They heard it only up to «{heard}». "
            f"{rest} was never spoken. " + _RULE)
