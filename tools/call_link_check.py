"""Does a call's voice play without stutter over a bad connection? Simulated: no phone, no voice
service, nothing paid.

Made-up replies are cut into messages by the plugin's own code (`VoiceReplies._stream_piece` and
`Gateway`, so the sizes are real), sent through a model of the link, and played by a model of the
phone's player: the one before 2026-12-25, and today's (`Pacing`, a copy of `VoicePacing` in
app/Lekora/Views/Calls/StreamSpeaker.swift: change both together). Seeded, so runs repeat.

Run:  plugin/.venv/bin/python tools/call_link_check.py [--replies 200] [--search]
`--search` tries other holding times for the player and prints how each does.
"""
import argparse, asyncio, base64, itertools, json, logging, math, random, sys, tempfile
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "plugin"))
from lekora import voice_codec, voice_replies
from lekora.gateway import Gateway, _Call, _Conn
from lekora.store import Store
from lekora.voice_replies import FIRST_STREAM_SECONDS, VoiceReplies, _Reply

RATE = 24000
# The voice service, as measured: pieces one after another, each made faster than it plays.
PIECES, PIECE_SECONDS = (2, 6), (1.3, 10.0)
FIRST_SOUND, SPEED = (0.35, 0.5), (3.0, 4.0)
KEEPING = 0.2            # saving a piece as a voice note (assumed); before, the next piece waited for it
# The stand-in for ffmpeg's Opus (this machine may have none): 32 kbit/s in 20 ms packets.
PACKET_SECONDS, PACKET_BYTES, ENCODING = 0.02, 80, 0.05
CALL = 5                 # replies in a call: the player remembers trouble until it ends


@dataclass(frozen=True)
class Link:
    name: str
    kbs: float                       # KB/s while it flows
    delay: float                     # seconds, one way
    pauses: tuple = (0.0, 0.0)       # how long nothing gets through
    every: tuple = (2.0, 6.0)        # seconds of flow between pauses


LINKS = [Link("good", 500, 0.05), Link("today", 47, 0.1, (1.2, 2.2)), Link("bad", 25, 0.2, (3.0, 3.0))]


# ---- the plugin's messages ---------------------------------------------------------------

@dataclass
class Message:
    at: float              # sent (seconds after the reply's voice was asked for)
    size: int              # bytes
    part: int
    seconds: float = 0.0   # of sound in it
    last: bool = False     # the part's end
    end: bool = False      # the reply's end


class StandInOpus:
    """voice_codec.OpusEncoder without ffmpeg: packets of the right size, at once."""
    skip = 156

    def __init__(self, tell) -> None:
        self.tell, self.samples = tell, self.skip

    @classmethod
    async def start(cls, rate, tell):
        return cls(tell)

    def write(self, pcm: bytes) -> None:
        self.samples += len(pcm) // 2
        self._make(self.samples // voice_codec.PACKET_SAMPLES)

    def _make(self, packets: int) -> None:
        self.samples -= packets * voice_codec.PACKET_SAMPLES
        if packets:
            self.tell(self, [bytes(PACKET_BYTES)] * packets)

    def finish(self) -> None:
        self._make(math.ceil(self.samples / voice_codec.PACKET_SAMPLES))
        self.tell(self, None)

    def close(self) -> None: ...


class Plugin:
    """The real gateway with two pretend phones in a call, an older app (PCM) and today's (Opus); what it
    would send them is kept, not sent."""

    def __init__(self, folder: str) -> None:
        async def dispatch(*args, **kwargs): ...
        voice_codec._ffmpeg, voice_replies.OpusEncoder = "stand-in", StandInOpus
        store = Store(Path(folder) / "check.db")
        self.gateway = Gateway(store, dispatch, lambda: [])
        self.phones = {name: _Conn(ws=None, device_id=store.register_device(name)[0]) for name in ("pcm", "opus")}
        self.phones["opus"].call = _Call(on=True, opus=True, profile_id="agent")
        self.gateway._conns.update(self.phones.values())
        self.voice = VoiceReplies(self.gateway, None, None)

    async def part(self, index: int, seconds: float) -> dict[str, list[tuple[int, dict]]]:
        """(size, data) of each message for one part, for each phone."""
        pcm = bytes(int(seconds * RATE) * 2)
        step = RATE // 20 * 2
        speak = lambda text: (RATE, (pcm[i:i + step] for i in range(0, len(pcm), step)))  # noqa: E731
        reply = _Reply("agent", "draft-0123456789abcdef", "tts", direct=("Pretend", speak), first_sent=True)
        await self.voice._stream_piece(reply, "word " * int(seconds * 2.5), index, 0.0)
        return self._taken()

    async def end(self, parts: int) -> int:
        """The size of the message that ends a reply."""
        await self.gateway.publish_voice_end("agent", "draft-0123456789abcdef", parts)
        return self._taken()["opus"][0][0]

    def _taken(self) -> dict[str, list[tuple[int, dict]]]:
        out = {name: [(len(item.text), json.loads(item.text)["data"]) for item in phone.queue]
               for name, phone in self.phones.items()}
        for phone in self.phones.values():
            phone.queue.clear()
        return out


def sound(data: dict) -> float:
    size = len(base64.b64decode(data["data"]))
    return size / (PACKET_BYTES + 2) * PACKET_SECONDS if data.get("codec") == "opus" else size / 2 / RATE


async def make_reply(plugin: Plugin, rng: random.Random) -> dict[str, list[Message]]:
    """One reply's messages, with when they're sent: "pcm" by the plugin before, "opus" by today's."""
    out: dict[str, list[Message]] = {"pcm": [], "opus": []}
    asked = {"pcm": 0.0, "opus": 0.0}
    count = rng.randint(*PIECES)
    for index in range(count):
        seconds, first, speed = rng.uniform(*PIECE_SECONDS), rng.uniform(*FIRST_SOUND), rng.uniform(*SPEED)
        for name, messages in (await plugin.part(index, seconds)).items():
            made = 0.0
            for size, data in messages:
                made += sound(data)
                at = asked[name] + first + max(made - FIRST_STREAM_SECONDS, 0) / speed + (ENCODING if name == "opus" else 0)
                out[name].append(Message(at, size, index, sound(data), last=bool(data.get("last"))))
            asked[name] = at + (KEEPING if name == "pcm" else -ENCODING)
    size = await plugin.end(count)
    for messages in out.values():  # (before, today's app takes the saved reply for it)
        messages.append(Message(messages[-1].at + KEEPING, size, count, end=True))
    return out


# ---- the link ----------------------------------------------------------------------------

def deliver(messages: list[Message], link: Link, rng: random.Random) -> list[tuple[float, Message]]:
    """When each message has fully arrived: first come, first served, nothing during a pause."""
    now, out = 0.0, []
    pause = rng.uniform(0, link.every[1])
    for message in messages:
        now = max(now, message.at)
        left = message.size / (link.kbs * 1000)
        while link.pauses[1] and now + left > pause:
            left -= max(pause - now, 0)
            now = max(now, pause + rng.uniform(*link.pauses))
            pause = now + rng.uniform(*link.every)
        now += left
        out.append((now + link.delay, message))
    return out


# ---- the player --------------------------------------------------------------------------

@dataclass
class Heard:
    speech: float
    first: float = 0.0                              # seconds from asking to the first sound
    inside: list = field(default_factory=list)      # gaps in the middle of a sentence
    between: list = field(default_factory=list)     # gaps between sentences


def play_before(arrivals: list[tuple[float, Message]], start: float = 0.5, resume: float = 0.3) -> Heard:
    """The old player: holds ``start`` seconds before the first sound and ``resume`` after running dry; a
    part's end plays whatever is held."""
    heard = Heard(sum(m.seconds for _, m in arrivals))
    final = {m.part: i for i, (_, m) in enumerate(arrivals) if m.seconds}   # each part's last sound
    held, need, runs_out, playing, whole, dry_whole = 0.0, start, None, False, False, False
    for i, (now, message) in enumerate(arrivals):
        if playing and now > runs_out:
            playing, need, dry_whole = False, resume, whole
        if message.seconds:
            held, whole = held + message.seconds, final[message.part] == i
        if held and (playing or held >= need or message.last):
            if runs_out is None:
                heard.first = now
            elif not playing:
                (heard.between if dry_whole else heard.inside).append(now - runs_out)
            runs_out, playing, held = (runs_out if playing else now) + held, True, 0.0
    assert not held, "every sound is played"
    return heard


class Pacing:
    """VoicePacing in StreamSpeaker.swift, line by line."""
    first_hold = 1.0
    first_hold_after_trouble = 2.0
    next_hold = 1.0
    next_hold_at_most = 4.0
    quiet_after_part = 0.7
    quiet = 1.5

    def __init__(self, compressed: bool, trouble: bool = False) -> None:
        self.compressed, self.trouble = compressed, trouble
        self.breaks = 0
        self.waiting: list[tuple[int, float]] = []
        self.ended: set[int] = set()
        self.sent_through = self.latest = self.last_played = -1
        self.last_news = 0.0
        self.started, self.flowing = False, None

    def due(self, in_hand: float, now: float) -> list[tuple[int, float]]:
        """The sounds to play now. ``in_hand``: seconds the player has; below zero, how long it's silent."""
        if not self.waiting:
            return []
        if self.waiting[0][0] == self.flowing and in_hand <= 0:
            self.flowing = None
            self.breaks += 1
        ahead, no_news, out = max(in_hand, 0), now - self.last_news, []
        stuck = no_news >= self.quiet and (not self.started or in_hand <= -self.quiet)
        while self.waiting:
            part = self.waiting[0][0]
            chunks = list(itertools.takewhile(lambda sound: sound[0] == part, self.waiting))
            seconds = sum(s for _, s in chunks)
            complete = part in self.ended or part < self.latest
            if not (part == self.flowing or part <= self.sent_through or stuck
                    or (ahead > 0 or self.short_may_start(no_news) if complete else seconds >= self.enough)):
                break
            self.started, self.flowing, self.last_played = True, part, part
            ahead += seconds
            out += chunks
            del self.waiting[:len(chunks)]
        return out

    def short_may_start(self, no_news: float) -> bool:
        return not self.started or sum(s for _, s in self.waiting) >= self.enough or no_news >= self.quiet_after_part

    @property
    def enough(self) -> float:
        if not self.started:
            hold = self.first_hold_after_trouble if self.trouble else self.first_hold
        elif self.compressed:
            hold = self.next_hold
        else:
            hold = min(self.next_hold * 2 ** max(self.breaks - 1, 0), self.next_hold_at_most)
        return hold - 0.001


def play(arrivals: list[tuple[float, Message]], pacing: Pacing, tick: float = 0.1) -> Heard:
    """Today's player: asks ``pacing`` at every arrival, and every ``tick`` seconds."""
    heard = Heard(sum(m.seconds for _, m in arrivals))
    runs_out, last_played, played = None, -1, 0.0

    def carry_on(now: float) -> None:
        nonlocal runs_out, last_played, played
        due = pacing.due(0 if runs_out is None else runs_out - now, now)
        if not due:
            return
        if runs_out is None:
            heard.first = runs_out = now
        elif now > runs_out:
            (heard.inside if due[0][0] == last_played else heard.between).append(now - runs_out)
            runs_out = now
        runs_out += sum(s for _, s in due)
        played += sum(s for _, s in due)
        last_played = due[-1][0]

    clock = arrivals[0][0]
    for now, message in arrivals + [(arrivals[-1][0] + 60, None)]:
        while pacing.waiting and clock + tick < now:
            clock += tick
            carry_on(clock)
        clock = now
        if message is None:
            break
        if message.seconds:
            pacing.waiting.append((message.part, message.seconds))
            pacing.latest, pacing.last_news = max(pacing.latest, message.part), now
            carry_on(now)
        if message.last:
            pacing.ended.add(message.part)
            pacing.last_news = now
            carry_on(now)
        if message.end:
            pacing.sent_through = pacing.latest
            carry_on(now)
    assert abs(played - heard.speech) < 1e-6, "every sound is played"
    return heard


def play_calls(replies: list[list[tuple[float, Message]]], compressed: bool, kind: type[Pacing] = Pacing) -> list[Heard]:
    out, trouble = [], False
    for i, arrivals in enumerate(replies):
        pacing = kind(compressed, trouble and i % CALL != 0)
        out.append(play(arrivals, pacing))
        trouble = pacing.trouble or pacing.breaks > 0
    return out


# ---- the check ---------------------------------------------------------------------------

def summary(results: list[Heard]) -> str:
    minutes = sum(r.speech for r in results) / 60
    inside, between = [g for r in results for g in r.inside], [g for r in results for g in r.between]
    silent = sum(inside) + sum(between)
    firsts = sorted(r.first for r in results)
    return (f"first sound {firsts[len(firsts) // 2]:4.2f} s (slowest tenth {firsts[len(firsts) * 9 // 10]:4.2f}) | "
            f"gaps a minute: {len(inside) / minutes:6.2f} mid-sentence, {len(between) / minutes:5.2f} between | "
            f"longest {max(inside + between, default=0):4.1f} s | silence {100 * silent / (silent + minutes * 60):4.1f}%")


async def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--replies", type=int, default=200)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--search", action="store_true", help="try other holding times for the player")
    args = parser.parse_args()
    logging.disable(logging.WARNING)
    rng = random.Random(args.seed)
    with tempfile.TemporaryDirectory() as folder:
        plugin = Plugin(folder)
        replies = [await make_reply(plugin, rng) for _ in range(args.replies)]
    for name in ("pcm", "opus"):
        messages = [m for r in replies for m in r[name]]
        print(f"{name}: {sum(m.size for m in messages) / sum(m.seconds for m in messages) / 1000:.1f} KB per second of speech")
    for link in LINKS:
        pcm, opus = ([deliver(r[name], link, random.Random(f"{args.seed}/{link.name}/{i}")) for i, r in enumerate(replies)]
                     for name in ("pcm", "opus"))
        print(f"\n{link.name}: {link.kbs:g} KB/s" + (f", pauses of {link.pauses[0]:g}-{link.pauses[1]:g} s" if link.pauses[1] else ""))
        print("  before          ", summary([play_before(a) for a in pcm]))
        print("  only the app new", summary(play_calls(pcm, compressed=False)))
        print("  only Opus new   ", summary([play_before(a) for a in opus]))
        print("  after           ", summary(play_calls(opus, compressed=True)))
        if args.search:
            for first, trouble, after in itertools.product((0.5, 1.0, 1.5), (1.0, 2.0, 3.0), (0.5, 1.0, 2.0)):
                other = type("Other", (Pacing,), dict(first_hold=first, first_hold_after_trouble=trouble, next_hold=after))
                print(f"    {first:g} s, {trouble:g} after trouble, {after:g} next: {summary(play_calls(opus, True, other))}")


if __name__ == "__main__":
    asyncio.run(main())
