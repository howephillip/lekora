"""Voice mode (spec: docs/voice.md §2): replies arrive as voice notes in the agent's own Hermes
voice, streamed sentence by sentence while the reply is still being written.

As the text of a reply grows, each finished sentence is spoken with Hermes' own
``text_to_speech`` (whatever voice that agent uses: built in, a command provider or a plugin
one) and sent to the phones straight away (``voice.segment``), so they start playing at once.
When the reply is saved and every sentence is spoken, the parts are attached to the message
(``spoken``) and it shows as a voice note from then on, with its text as the transcript.
Turning voice mode off changes only the replies that come after.

Personality voice: the agent itself writes the way it talks (Hermes' per-chat instruction for
the turn, ``MessageEvent.channel_prompt``; see ``turn_instructions``), and exactly that text is
spoken. Nothing is rewritten behind the agent's back, so what you hear, what you read and what
the agent remembers are the same (owner, 2026-11-12: a hidden rewrite once made up a story the
agent knew nothing about).
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import re
import shutil
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Optional

from . import voice_codec
from .threads import agent_of
from .voice_codec import PACKET_SAMPLES, PACKETS_PER_SECOND, OpusEncoder

log = logging.getLogger(__name__)

_CODE = re.compile(r"```[\s\S]*?(```|$)")
_LINK = re.compile(r"!?\[([^\]]*)\]\([^)]*\)")
_URL = re.compile(r"https?://\S+")
_LIST = re.compile(r"(?m)^\s{0,3}(#{1,6}|>|[-*+]|\d+\.)\s+")
_MARKS = re.compile(r"[*_`~|]")


def spoken_text(markdown: str) -> str:
    """What to say for a piece of Markdown (same rules as the app's iPhone voice)."""
    text = _CODE.sub(" ", markdown)
    text = _LINK.sub(r"\1", text)
    text = _URL.sub("link", text)
    text = _LIST.sub("", text)
    text = _MARKS.sub("", text)
    return " ".join(text.split())


def next_sentences(text: str, after: int, final: bool) -> tuple[list[str], int]:
    """Finished sentences of ``text`` after the first ``after`` characters (all the rest when
    ``final``), and how far that reaches. Open code blocks aren't split."""
    out: list[str] = []
    start = index = after
    in_code = text[:after].count("```") % 2 == 1
    while index < len(text):
        if text.startswith("```", index):
            in_code = not in_code
            index += 3
            continue
        char = text[index]
        following = text[index + 1] if index + 1 < len(text) else ""
        if not in_code and ((char in ".!?…" and following.isspace()) or char == "\n"):
            piece = spoken_text(text[start:index + 1])
            if piece:
                out.append(piece)
            start = index + 1
        index += 1
    if final and start < len(text):
        piece = spoken_text(text[start:])
        if piece:
            out.append(piece)
        start = len(text)
    return out, start


@dataclass
class _Reply:
    profile_id: str               # the chat's key (docs/multiple-chats.md): settings and files are its agent's
    key: str                      # the phone's id for the message: draft id, or "seq-N"
    style: str                    # tts | personality
    instructions: str = ""
    spoken: int = 0
    pending: str = ""             # text waiting to be spoken with the next piece
    queue: asyncio.Queue = field(default_factory=asyncio.Queue)
    parts: list[dict] = field(default_factory=list)
    scripts: list[str] = field(default_factory=list)   # what was actually said, piece by piece
    seq: Optional[int] = None
    worker: Optional[asyncio.Task] = None
    problem: Optional[str] = None
    # Timing (docs/voice.md §3, "Speed"): seconds on one clock, for the log.
    asked: Optional[float] = None         # your message arrived
    began: float = field(default_factory=time.monotonic)  # the agent's first words
    queued: Optional[float] = None        # the first piece was ready to speak
    # Direct voice (docs/voice.md §4): (label, speak) streaming this reply's sound, or None.
    direct: Optional[tuple] = None
    first_sent: bool = False              # it began sounding: a phone was sent some of it
    streaming: bool = False               # phones were told its sound comes as a stream
    plain: bool = False                   # no Opus for the rest of it (ffmpeg failed)
    cut: bool = False                     # you talked over it: no more is made or sent
    words: list[str] = field(default_factory=list)  # the pieces that were spoken, as text
    through: bool = False                 # all its sound went out
    events: Optional[asyncio.Queue] = None      # the piece being streamed: its sound as it's made
    keeping: Optional[asyncio.Task] = None      # the last streamed piece being kept as a file
    before: Optional["_Reply"] = None     # the chat's message before it, if that was still being spoken
    busy: bool = False                    # a piece is being made
    said: asyncio.Event = field(default_factory=asyncio.Event)  # nothing more of it will sound


# (profile, text) -> audio files, in order (blocking; Hermes' own text_to_speech)
Synthesize = Callable[[str, str], list[Path]]

# Hands-free call (owner, 2026-11-13: "the agent doesn't know it's in a call", long tasks stalled
# the conversation). Passed only for words said in a call, as Hermes' per-turn chat instruction
# (MessageEvent.channel_prompt, never the message), like Hermes' own note for its live voice
# conversations (tools/voice_live.py), adapted: here the agent's own words are spoken. AGENTS.md
# rule 7 exception (owner, 2026-11-13).
CALL_NOTE = (
    "[This message was spoken in a live voice call: it is a transcript recognised on the phone, "
    "so it may contain mis-hearings, hesitations and later corrections; use the latest intent. "
    "Your reply is spoken aloud as you write it, like a phone call: one to three short "
    "conversational sentences. If there's more to say, give the headline and offer to go on; "
    "the user can always ask for detail. No markdown, no lists, no code blocks, no URLs read "
    "out. Keep the conversation flowing: if a request needs longer work (research, several tool "
    "calls, anything that takes more than a few seconds), say briefly that you're on it and hand "
    "it to a background task (delegate_task with background=true, if you have that tool), then "
    "keep talking; share the result when it comes back. Do not guess a result while waiting, and "
    "do not claim an action succeeded before it actually did.]"
)


def interrupted_note(heard: str) -> str:
    """The user talked over the last reply (owner, 2026-11-22: "it thinks I heard the whole thing"):
    what of it they actually heard, from the phone's playback. Part of the call's per-turn note."""
    heard = " ".join(str(heard or "").split())[-1500:]
    if not heard:
        return ("[The user interrupted your previous reply before hearing any of it. They did not hear "
                "it; don't assume they know what it said.]")
    return ("[The user interrupted your previous reply. They heard only this much of it: \u00ab" + heard +
            "\u00bb. They did not hear the rest; don't assume they know it, and repeat anything still "
            "needed briefly.]")

MIN_TTS_PIECE = 40            # very short sentences are spoken with the next (less choppy)
MIN_PERSONALITY_PIECE = MIN_TTS_PIECE
# Small voice parts go to the phones with the segment itself (no extra round trip to fetch).
INLINE_AUDIO_BYTES = 256 * 1024
# Direct voice: the first sound goes out after this much audio, the rest in steady pieces.
FIRST_STREAM_SECONDS = 0.1
STREAM_SECONDS = 0.3
# ffmpeg makes Opus in a few hundredths of a second; after this long with nothing it has failed.
ENCODER_PATIENCE = 1.5
# A message waits for the one before it to be spoken; not for one that Hermes left unfinished this long.
UNFINISHED_WAIT = 2.0
# The end of a reply follows its last part's file, which takes a moment to make; never longer than this.
LAST_PART_WAIT = 1.0


CUT_OFF = "Hermes restarted before this reply was spoken."
TALKED_OVER = "You talked over this before it was spoken."
NOTHING_TO_SAY = "Nothing in this reply could be read aloud."
NOT_SPOKEN = "This reply couldn't be spoken."


class _Outlet:
    """One piece's sound on its way to the phones that take it in one form."""

    def __init__(self, form: str) -> None:
        self.form = form                  # opus | pcm: which phones (gateway.publish_voice_stream)
        self.at = 0                       # how much of the piece's PCM (bytes) is dealt with
        self.missed = False               # some of its sound reached nobody (no phone was connected)
        self.number = 0                   # the next chunk's number
        self.done = False                 # its last chunk went out


class _Piece:
    """One piece of a reply as it's made, sent on in steady chunks (docs/voice.md §4): small (Opus) to
    the phones in a call that take it, as PCM to the others, and nothing where nobody listens."""

    def __init__(self, gateway: Any, reply: _Reply, index: int, rate: int, events: asyncio.Queue,
                 on_first: Callable[[], None]) -> None:
        self.gateway, self.reply, self.index, self.rate = gateway, reply, index, rate
        self.events, self.on_first = events, on_first
        self.pcm = bytearray()
        self.plain, self.small = _Outlet("pcm"), _Outlet("opus")
        self.encoder: Optional[OpusEncoder] = None
        self.began = 0                    # where in the PCM the encoder began
        self.packets: list[bytes] = []    # made, not sent yet
        self.sent = 0                     # packets sent
        self.moved = 0.0                  # when the encoder last kept up
        self.finishing = False            # all the sound went in: its last packets are awaited

    async def prepare(self) -> None:
        """Starts the encoder if a phone takes Opus; early, while the voice service is still busy with
        the first sound, so that starting it costs no time."""
        if self.encoder is not None or self.reply.plain or not self.gateway.voice_wanted(self.reply.profile_id, "opus"):
            return
        if not await voice_codec.available():
            return
        try:
            self.encoder = await OpusEncoder.start(
                self.rate, lambda encoder, packets: self.events.put_nowait(("packets", encoder, packets)))
        except Exception as exc:
            self._no_opus(str(exc))
            return
        self.began, self.packets, self.sent, self.moved = self.small.at, [], 0, time.monotonic()
        self.encoder.write(bytes(self.pcm[self.began:]))

    async def add(self, rate: int, chunk: bytes) -> None:
        if rate != self.rate:             # the voice service's own rate, known only now
            self.close()
            self.rate = rate
        if self._owed() < voice_codec.RATE // 4:
            self.moved = time.monotonic()
        self.pcm += chunk
        if self.encoder is not None:
            self.encoder.write(chunk)
        else:
            await self.prepare()
        await self._send_sound()

    async def packed(self, encoder: OpusEncoder, packets: Optional[list[bytes]], text: Optional[str]) -> bool:
        """Packets from the encoder (None: it's done). ``text``: once all the sound went in, the piece's
        words. Whether that was the last of the piece."""
        if encoder is not self.encoder:
            return False                  # one that was given up
        if packets is None:
            if text is None or self._owed() > PACKET_SAMPLES:
                await self.failed("it stopped early")
                return text is not None and await self.finish(text)
            await self._send_packets()
            self.encoder = None
            self.small.done = True
            await self._send(self.small, voice_codec.RATE, b"", last=True, text=text, codec="opus")
            return True
        self.packets += packets
        self.moved = time.monotonic()
        if len(self.packets) >= PACKETS_PER_SECOND * (STREAM_SECONDS if self.small.number else FIRST_STREAM_SECONDS):
            await self._send_packets()
        return False

    async def finish(self, text: str) -> bool:
        """All the sound is here. Whether it's all sent too (else the encoder's last packets follow)."""
        await self._send_sound(final=True, text=text)
        if self.encoder is None:
            return True
        self.encoder.finish()
        self.finishing, self.moved = True, time.monotonic()
        return False

    def patience(self) -> Optional[float]:
        """How long the encoder may still take over what it was given; None: it owes nothing."""
        if self.encoder is None or (not self.finishing and self._owed() < voice_codec.RATE // 4):
            return None
        return max(self.moved + ENCODER_PATIENCE - time.monotonic(), 0)

    async def failed(self, why: str) -> None:
        """The encoder is no use: phones get PCM from exactly where the last sent packet ended."""
        assert self.encoder is not None
        done = max(self.sent * PACKET_SAMPLES - self.encoder.skip, 0)
        self.small.at = min(self.began + done * self.rate // voice_codec.RATE * 2, len(self.pcm))
        self._no_opus(why)
        await self._send_sound()

    def close(self) -> None:
        if self.encoder is not None:
            self.encoder.close()
            self.encoder = None

    def _no_opus(self, why: str) -> None:
        voice_codec.log_once("Lekora: ffmpeg couldn't make a call's voice small, so the rest of that reply went "
                             "uncompressed: %s", why)
        self.reply.plain = True
        self.close()

    def _owed(self) -> int:
        """Samples (at the Opus rate) that went into the encoder and haven't come out."""
        if self.encoder is None:
            return 0
        given = (len(self.pcm) - self.began) // 2 * voice_codec.RATE // self.rate
        return given - ((self.sent + len(self.packets)) * PACKET_SAMPLES - self.encoder.skip)

    async def _send_sound(self, final: bool = False, text: Optional[str] = None) -> None:
        """PCM, once there's enough of it for the next chunk (or all there is, ``final``)."""
        for outlet in (self.plain, self.small):
            if outlet.done or (outlet is self.small and self.encoder is not None):
                continue                  # (with an encoder, its phones get packets)
            waiting = len(self.pcm) - outlet.at
            if waiting and (final or waiting >= self.rate * 2 * (STREAM_SECONDS if outlet.number else FIRST_STREAM_SECONDS)):
                data = bytes(self.pcm[outlet.at:])
                outlet.at = len(self.pcm)
                await self._send(outlet, self.rate, data)
            if final:
                outlet.done = True
                await self._send(outlet, self.rate, b"", last=True, text=text)

    async def _send_packets(self) -> None:
        assert self.encoder is not None
        if self.packets:
            packets, self.packets = self.packets, []
            skip = 0 if self.sent else self.encoder.skip
            self.sent += len(packets)
            await self._send(self.small, voice_codec.RATE, voice_codec.framed(packets), codec="opus", skip=skip)

    async def _send(self, outlet: _Outlet, rate: int, data: bytes, **more: Any) -> None:
        if self.reply.cut:
            return
        if outlet.missed:
            more.pop("text", None)        # the phone lacks some of it: it mustn't count all the words as heard
        if await self.gateway.publish_voice_stream(self.reply.profile_id, self.reply.key, self.index, outlet.number,
                                                   rate, data, to=outlet.form, **more):
            outlet.number += 1
            if data and not self.reply.first_sent:
                self.reply.first_sent = True
                self.on_first()
        elif data:
            outlet.missed = True


class VoiceReplies:
    def __init__(self, gateway: Any, settings: Any, synthesize: Optional[Synthesize],
                 persona: Optional[Callable[[str, Optional[str]], str]] = None,
                 direct: Any = None) -> None:
        self.direct = direct              # DirectVoice, or None (docs/voice.md §4)
        # Everything kept here is per chat (a chat key); only settings, voices and files are the agent's.
        self.quiet: set[str] = set()      # chats in a live call: its own voice speaks (docs/live-calls.md)
        # (profile, Hermes personality name or None for the agent's own) -> its text (blocking)
        self.persona = persona
        self.gateway = gateway
        self.settings = settings          # VoiceSettings
        self.synthesize = synthesize
        self._replies: dict[str, _Reply] = {}
        self._decided: dict[str, Optional[str]] = {}
        self._last_was_voice: dict[str, bool] = {}
        self._hands_free: dict[str, bool] = {}
        self._asked: dict[str, float] = {}
        self._timings: dict[str, dict] = {}   # profile -> the last reply's timing
        self._rates: dict[str, int] = {}      # voice service -> the sample rate it last sent
        self._through: dict[str, dict[str, str]] = {}  # profile -> replies since your last words whose sound all went out
        self._cuts: dict[str, int] = {}       # profile -> how often you cut in

    def expire_leftovers(self) -> int:
        """At startup, before any phone connects: a voice reply whose sound was still being made when
        Hermes stopped never gets it. It shows its text and says why (docs/message-delivery.md)."""
        left = self.gateway.store.unspoken_replies()
        self.gateway.store.replace_payloads(
            {event.seq: dict(event.payload, voice_problem=CUT_OFF) for event in left})
        return len(left)

    # ---- when is it on ---------------------------------------------------------------

    quiet: set = set()  # agents in a live call (replaced per instance in __init__)

    def user_message(self, profile_id: str, voice: bool, hands_free: bool = False) -> None:
        self._last_was_voice[profile_id] = voice
        # Hands-free conversation (docs/voice.md §3): its replies are always spoken.
        self._hands_free[profile_id] = hands_free
        self._asked[profile_id] = time.monotonic()
        self._through.pop(profile_id, None)

    def cut_in(self, profile_id: str, all_of_it: bool, conn: Any = None) -> Optional[str]:
        """You're talking in a call: whatever this agent was still saying stops here. Nothing more of it is
        made or sent; the voice note keeps what was made, and the text isn't touched. If nothing had begun
        sounding, it's left alone (you'll still hear it), unless ``all_of_it``: the phone said what you heard,
        so the agent is told you don't know the rest.

        None if that stopped nothing on its way to this phone (``conn``). Else what the phone was sent all of
        before it: what you heard, if the phone had nothing to report ("": nothing)."""
        unsaid = [r for r in self._replies.values() if r.profile_id == profile_id and not r.said.is_set()]
        stopped = {reply.key for reply in unsaid if reply.first_sent and not reply.through}
        stopped |= self.gateway.drop_voice_stream(profile_id, conn)
        if stopped or all_of_it:          # then what was to follow it isn't said either
            self._cuts[profile_id] = self._cuts.get(profile_id, 0) + 1
            for reply in unsaid:
                reply.cut = True
                reply.said.set()
                if reply.events is not None:
                    reply.events.put_nowait(("cut", None, None))
        if not stopped:
            return None
        known = []
        for key, words in self._through.get(profile_id, {}).items():
            if key in stopped:
                break
            known.append(words)
        return " ".join(known)

    def _choose(self, profile_id: str) -> Optional[dict]:
        """Voice-mode settings for a new reply, or None (a text reply)."""
        if self.synthesize is None or self.gateway.files is None or profile_id in self.quiet:
            return None  # quiet: a live call's own voice speaks (docs/live-calls.md)
        agent = agent_of(profile_id)
        settings = self.settings.get_settings(profile_id)  # this chat's own on/off and style
        mode = settings.get("speak", "off")
        if self._hands_free.get(profile_id):
            mode = "always"
        if not (mode == "always" or (mode == "voice_notes" and self._last_was_voice.get(profile_id))):
            return None
        if not self.settings.hermes_voice(agent).get("available"):
            return None
        return settings

    async def turn_instructions(self, profile_id: str) -> Optional[str]:
        """Personality voice: Hermes' per-chat instruction for the coming turn, so the agent
        writes its reply the way it talks (who's speaking + cadence). None otherwise. Only
        while personality voice is on for this chat; it stops when it's turned off."""
        settings = await asyncio.to_thread(self._choose, profile_id)
        if settings is None or settings.get("style") != "personality":
            return None
        from .voice_settings import voice_turn_instructions
        persona = ""
        source = settings.get("style_source", "hermes")
        if source == "preset" and self.persona is not None:
            # The agent already is its own Hermes self; a Hermes personality is described to it.
            try:
                persona = await asyncio.to_thread(self.persona, agent_of(profile_id), settings.get("style_preset"))
            except Exception:
                log.warning("Lekora: couldn't read Hermes' %s personality", settings.get("style_preset"), exc_info=True)
        return voice_turn_instructions(settings, persona)

    async def begin(self, profile_id: str, key: str) -> Optional[str]:
        """Decides once, at the very start of a reply, whether it's a voice note; phones are
        told straight away so they show a voice note from the first word (never text first)."""
        if key in self._decided:
            return self._decided[key]
        self._decided[key] = None  # while deciding: a second update doesn't decide again
        cuts = self._cuts.get(profile_id, 0)
        settings = await asyncio.to_thread(self._choose, profile_id)
        if settings is None:
            return None
        style = "personality" if settings.get("style") == "personality" else "tts"
        instructions = ""
        reply = _Reply(profile_id, key, style, instructions, asked=self._asked.pop(profile_id, None))
        if self.direct is not None:
            try:
                reply.direct = await asyncio.to_thread(self.direct.resolve, agent_of(profile_id))
            except Exception:
                log.warning("Lekora: direct voice isn't usable for %s", profile_id, exc_info=True)
        reply.streaming = reply.direct is not None
        reply.before = next((r for r in reversed(self._replies.values())
                             if r.profile_id == profile_id and not r.said.is_set()), None)
        if self._cuts.get(profile_id, 0) != cuts:  # you cut in while this was being decided
            reply.cut = True
            reply.said.set()
        self._replies[key] = reply
        self._decided[key] = style
        if len(self._decided) > 500:
            for old in list(self._decided)[:250]:
                self._decided.pop(old, None)
        reply.worker = asyncio.create_task(self._speak_all(reply))
        await self.gateway.publish_voice_reply(profile_id, key, style, streaming=reply.streaming)
        return style

    # ---- following replies -------------------------------------------------------------

    async def reply_text(self, profile_id: str, key: str, text: str, final: bool, seq: Optional[int] = None) -> None:
        """A reply's text so far (or saved, when ``final``)."""
        if not text.strip():
            return
        if key not in self._decided:
            await self.begin(profile_id, key)
        reply = self._replies.get(key)
        if reply is None:
            return
        sentences, reply.spoken = next_sentences(text, reply.spoken, final)
        least = MIN_PERSONALITY_PIECE if reply.style == "personality" else MIN_TTS_PIECE
        for sentence in sentences:
            reply.pending = f"{reply.pending} {sentence}".strip()
            # The first sentence is spoken at once, however short: what you wait for is the
            # first sound. Later short ones join the next (less choppy).
            if reply.queued is None or len(reply.pending) >= least:
                self._queue(reply)
        if final:
            if reply.pending:
                self._queue(reply)
            reply.seq = seq
            reply.queue.put_nowait(None)  # done once these are spoken

    @staticmethod
    def _queue(reply: _Reply) -> None:
        if reply.queued is None:
            reply.queued = time.monotonic()
        reply.queue.put_nowait(reply.pending)
        reply.pending = ""

    async def _speak_all(self, reply: _Reply) -> None:
        index = 0
        while True:
            reply.busy = False
            piece = await reply.queue.get()
            if piece is None:
                break
            if reply.problem or reply.cut:
                continue  # the voice can't be played here, or you talked over it: nothing more to make
            reply.busy = True
            await self._wait_its_turn(reply)
            if reply.cut:
                continue
            made = time.monotonic()
            first = index == 0
            if reply.direct is not None:
                streamed = await self._stream_piece(reply, piece, index, made)
                if streamed is not None:
                    # Alongside: the next piece doesn't wait for this one's file.
                    reply.keeping = asyncio.create_task(self._keep_streamed(reply, piece, index, streamed, made,
                                                                              reply.keeping))
                    reply.words.append(piece)
                    index += 1
                    continue
                if reply.cut:
                    continue
            script, paths = await self._speak(reply, piece)
            made = time.monotonic() - made
            if reply.keeping is not None:
                await reply.keeping  # the parts stay in order
            if paths:
                reply.scripts.append(script)
                reply.words.append(piece)
            for number, path in enumerate(paths):
                try:
                    part = await asyncio.to_thread(
                        self.gateway.files.add_agent_file, agent_of(reply.profile_id), path,
                        f"Voice reply part {index + 1}{path.suffix or '.mp3'}")
                except Exception:
                    log.exception("Lekora: couldn't keep a voice reply part")
                    continue
                reply.parts.append(part)
                if not reply.cut:
                    # The words go with the first audio part of each piece (what you hear).
                    await self.gateway.publish_voice_segment(reply.profile_id, reply.key, index, part,
                                                             inline=path if number == 0 and first else None)
                if not reply.first_sent:
                    reply.first_sent = True
                    self._first_sound(reply, piece, made)
                index += 1
        if reply.first_sent and not reply.cut and not reply.problem:
            reply.through = True
            self._through.setdefault(reply.profile_id, {})[reply.key] = " ".join(reply.words)
        await self._wait_its_turn(reply)
        if reply.keeping is not None:
            await asyncio.wait({reply.keeping}, timeout=LAST_PART_WAIT)
        if reply.streaming and not reply.cut:
            await self.gateway.publish_voice_end(reply.profile_id, reply.key, index)
        reply.said.set()
        if reply.keeping is not None:
            await reply.keeping
        self._replies.pop(reply.key, None)
        if reply.seq is not None:
            problem = reply.problem
            if not reply.parts and problem is None:  # phones show its text, not a voice note that never comes
                problem = TALKED_OVER if reply.cut else NOT_SPOKEN if reply.queued else NOTHING_TO_SAY
            await self.gateway.attach_spoken(reply.seq, reply.parts, reply.style, problem)

    async def _wait_its_turn(self, reply: _Reply) -> None:
        """The agent's next message sounds after the one before it, never in between: phones play a stream
        in the order it arrives."""
        before, reply.before = reply.before, None
        while before is not None and before.streaming and reply.streaming and not before.said.is_set():
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(before.said.wait(), UNFINISHED_WAIT)
                return
            if before.seq is None and not before.busy and before.queue.empty():
                return  # never saved, and nothing more of it came

    # ---- direct voice (docs/voice.md §4) ---------------------------------------------

    async def _stream_piece(self, reply: _Reply, piece: str, index: int, started: float) -> Optional[tuple[int, bytes]]:
        """Streams one piece's sound to the phones as it's made. Its (rate, PCM), or None when
        the voice service failed before any sound (then the old way speaks it, and the rest).
        When you talk over it, it ends there: what was made until then."""
        label, speak = reply.direct
        loop = asyncio.get_running_loop()
        events: asyncio.Queue = asyncio.Queue()

        def tell(kind: str, given: Any, item: Any) -> None:
            loop.call_soon_threadsafe(events.put_nowait, (kind, given, item))

        def work() -> None:
            chunks: Any = None
            try:
                if reply.cut:
                    return
                rate, chunks = speak(piece)
                for chunk in chunks:
                    if reply.cut:
                        return
                    tell("sound", rate, chunk)
                tell("end", rate, None)
            except Exception as exc:
                tell("error", 0, exc)
            finally:
                if hasattr(chunks, "close"):  # cut off: the voice service is told to stop
                    with contextlib.suppress(Exception):
                        chunks.close()

        reply.events = events
        worker = loop.run_in_executor(None, work)
        sound = _Piece(self.gateway, reply, index, self._rates.get(label, voice_codec.RATE), events,
                       lambda: self._first_sound(reply, piece, time.monotonic() - started))
        words: Optional[str] = None       # the piece's, once all its sound is here
        try:
            await sound.prepare()
            while not reply.cut:
                try:
                    kind, given, item = (events.get_nowait() if not events.empty() else
                                         await asyncio.wait_for(events.get(), sound.patience()))
                except asyncio.TimeoutError:
                    await sound.failed("it stopped answering")
                    if words is not None and await sound.finish(words):
                        break
                    continue
                if kind == "sound":
                    self._rates[label] = given
                    await sound.add(given, item)
                elif kind == "packets":
                    if await sound.packed(given, item, words):
                        break
                elif kind in ("end", "error"):
                    if kind == "error":
                        log.warning("Lekora: %s couldn't stream for %s: %s", label, reply.profile_id,
                                    getattr(item, "reason", str(item)))
                        if not sound.plain.at:
                            reply.direct = None  # the old way from here on
                            return None
                    if not sound.pcm:
                        return None
                    words = piece  # (after an error, part of it was heard: what came is kept)
                    if await sound.finish(words):
                        break
        finally:
            reply.events = None
            sound.close()
            if not reply.cut:  # else it ends by itself, at the voice service's next sound
                await worker
        return (sound.rate, bytes(sound.pcm)) if sound.pcm else None

    async def _keep_streamed(self, reply: _Reply, piece: str, index: int, streamed: tuple[int, bytes],
                             started: float, after: Optional[asyncio.Task]) -> None:
        """The streamed sound, kept as the voice note's part (for replay and other phones), after the
        part before it."""
        if after is not None:
            await after
        rate, pcm = streamed
        try:
            path = await asyncio.to_thread(_write_audio, rate, pcm)
            try:
                part = await asyncio.to_thread(self.gateway.files.add_agent_file, agent_of(reply.profile_id), path,
                                               f"Voice reply part {index + 1}{path.suffix}")
            finally:
                await asyncio.to_thread(shutil.rmtree, path.parent, True)
        except Exception:
            log.exception("Lekora: couldn't keep a streamed voice part")
            return
        reply.scripts.append(piece)
        reply.parts.append(part)
        if reply.cut:
            return  # the saved message brings them all
        await self.gateway.publish_voice_segment(reply.profile_id, reply.key, index, part)
        if not reply.first_sent:  # no phone in a call: this is the first they hear of it
            reply.first_sent = True
            self._first_sound(reply, piece, time.monotonic() - started)

    # ---- speed (docs/voice.md §3) ------------------------------------------------------

    def _first_sound(self, reply: _Reply, piece: str, made: float) -> None:
        """The first voice part just went to the phones: how long each step took."""
        now = time.monotonic()
        base = reply.asked if reply.asked is not None else reply.began
        timing = {
            "agent_first_words": round(reply.began - base, 2) if reply.asked is not None else None,
            "first_sentence": round((reply.queued or now) - base, 2),
            "voice_made": round(made, 2),
            "voice_chars": len(piece),
            "sent_to_phone": round(now - base, 2),
        }
        if reply.asked is None:
            # A further message in the same turn (the agent sent more than one): from its start.
            log.info("Lekora voice timing (%s, a further message): first sentence %ss after it began, "
                     "voice made in %ss (%d characters), sent %ss after it began",
                     reply.profile_id, timing["first_sentence"], timing["voice_made"],
                     timing["voice_chars"], timing["sent_to_phone"])
            return
        self._timings[reply.profile_id] = timing
        log.info("Lekora voice timing (%s): agent's first words %ss after your message, first sentence "
                 "%ss, voice made in %ss (%d characters), first sound sent %ss after your message",
                 reply.profile_id, timing["agent_first_words"], timing["first_sentence"],
                 timing["voice_made"], timing["voice_chars"], timing["sent_to_phone"])

    def phone_timing(self, profile_id: Any, data: dict) -> None:
        """The phone's half of a hands-free turn (voice.timing), logged with this side's."""
        def seconds(key: str) -> Optional[float]:
            try:
                return round(float(data[key]), 2)
            except (KeyError, TypeError, ValueError):
                return None
        mine = self._timings.pop(str(profile_id), {})
        sounds = " ".join(str(data.get("sounds") or "").split())[:200]
        log.info("Lekora hands-free timing (%s): waited for quiet %ss, words ready %ss later, "
                 "on this instance: agent's first words %ss, first sentence %ss, voice made in %ss, "
                 "sent %ss; phone: audio in hand %ss after sending, playing %ss later; "
                 "from your last word to the agent's first: %ss; sounds noticed: %s",
                 profile_id, seconds("silence_wait"), seconds("recognize"),
                 mine.get("agent_first_words"), mine.get("first_sentence"), mine.get("voice_made"),
                 mine.get("sent_to_phone"), seconds("audio_received"), seconds("playing"), seconds("total"),
                 sounds or "none")

    async def _speak(self, reply: _Reply, piece: str) -> tuple[str, list[Path]]:
        """The words spoken (the reply's own) and their audio."""
        from .playable_audio import UnplayableAudio, playable
        script = piece  # exactly what the agent wrote (it wrote it to be spoken)
        for attempt in (1, 2):  # a provider hiccup gets one retry
            try:
                paths = [Path(p) for p in await asyncio.to_thread(self.synthesize, agent_of(reply.profile_id), script)]
                return script, [await asyncio.to_thread(playable, p) for p in paths]
            except UnplayableAudio as exc:
                reply.problem = exc.reason
                log.warning("Lekora: %s", exc.reason)
                await self.gateway.publish_voice_reply(reply.profile_id, reply.key, reply.style, exc.reason)
                return script, []
            except Exception as exc:
                log.warning("Lekora: Hermes couldn't speak for %s (try %d): %s", reply.profile_id, attempt, exc)
                if reply.cut:
                    break
        return script, []


def _write_audio(rate: int, pcm: bytes) -> Path:
    """PCM as a file the iPhone plays: AAC (.m4a) when ffmpeg is here, else WAV. In a folder of its own."""
    import subprocess
    import tempfile
    import wave
    folder = Path(tempfile.mkdtemp(prefix="lekora-voice-"))
    wav = folder / "part.wav"
    with wave.open(str(wav), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(pcm)
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg:
        m4a = folder / "part.m4a"
        done = subprocess.run([ffmpeg, "-y", "-loglevel", "error", "-i", str(wav), "-c:a", "aac", "-b:a", "64k", str(m4a)],
                              capture_output=True, timeout=60)
        if done.returncode == 0 and m4a.is_file() and m4a.stat().st_size > 0:
            wav.unlink(missing_ok=True)
            return m4a
    return wav
