"""A call's voice made small (spec: docs/voice.md §4): Opus, about a tenth of plain sound's size.

Plain sound (16-bit PCM in base64) is 64 KB for every second of talking, more than many home
connections can send; the voice then stops and starts. As Opus the same second is under 7 KB.

ffmpeg makes it, when this machine has one with libopus: sound goes in as the voice service makes it,
and 20 ms packets come out a few hundredths of a second later, in an Ogg stream that is taken apart
here. Without it, or if it fails, the sound goes to the phones as PCM (voice_replies.py).
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import shutil
import subprocess
from typing import Callable, Optional

log = logging.getLogger(__name__)

RATE = 24000
PACKET_SAMPLES = 480                       # 20 ms
PACKETS_PER_SECOND = RATE // PACKET_SAMPLES
CHECK_SECONDS = 5.0

_ffmpeg: Optional[str] = None              # once looked for: its path, or "" when it can't make Opus here
_told: set[str] = set()


def _command(ffmpeg: str, rate: int) -> list[str]:
    return [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin",
            # Raw sound needs no looking into first. (Not "-fflags nobuffer" as well: that throws away the
            # first 0.1 s, which was looked at.)
            "-probesize", "32", "-analyzeduration", "0",
            "-f", "s16le", "-ar", str(rate), "-ac", "1", "-i", "pipe:0",
            "-ac", "1", "-ar", str(RATE), "-c:a", "libopus", "-b:a", "32k", "-vbr", "on",
            "-application", "voip", "-frame_duration", "20",
            # Each packet leaves at once; by default Ogg collects a second of them.
            "-f", "ogg", "-page_duration", "20000", "-flush_packets", "1", "pipe:1"]


class OggOpus:
    """Opus packets out of an Ogg stream, as its bytes arrive."""

    def __init__(self) -> None:
        self.skip = 0                      # samples at RATE to drop from the start of the decoded sound
        self._data = bytearray()
        self._packet = bytearray()         # one that goes on in the next page
        self._seen = 0

    def feed(self, data: bytes) -> list[bytes]:
        self._data += data
        out: list[bytes] = []
        while len(self._data) >= 27:
            if not self._data.startswith(b"OggS"):
                raise ValueError("not an Ogg stream")
            at = 27 + self._data[26]
            sizes = bytes(self._data[27:at])
            if len(self._data) < at + sum(sizes) or len(sizes) < self._data[26]:
                break
            for size in sizes:
                self._packet += self._data[at:at + size]
                at += size
                if size < 255:             # 255: it goes on
                    self._whole(bytes(self._packet), out)
                    self._packet.clear()
            del self._data[:at]
        return out

    def _whole(self, packet: bytes, out: list[bytes]) -> None:
        self._seen += 1
        if self._seen == 1:
            if not packet.startswith(b"OpusHead") or len(packet) < 12:
                raise ValueError("not an Opus stream")
            self.skip = round(int.from_bytes(packet[10:12], "little") * RATE / 48000)
        elif self._seen > 2:               # the second is OpusTags
            out.append(packet)


def framed(packets: list[bytes]) -> bytes:
    """Packets as a voice.stream carries them: each after its length (2 bytes, big-endian)."""
    return b"".join(len(packet).to_bytes(2, "big") + packet for packet in packets)


def log_once(what: str, *args: object) -> None:
    if what not in _told:
        _told.add(what)
        log.warning(what, *args)


def _look() -> str:
    """ffmpeg's path if it really makes Opus here (a fifth of a second of silence, encoded), else ""."""
    ffmpeg = shutil.which("ffmpeg")
    if ffmpeg is None:
        log.info("Lekora: no ffmpeg on this machine, so calls send their voice uncompressed (ten times the size)")
        return ""
    why = "too little came out"
    try:
        done = subprocess.run(_command(ffmpeg, RATE), input=bytes(RATE // 5 * 2), capture_output=True,
                              timeout=CHECK_SECONDS)
        ogg = OggOpus()
        if len(ogg.feed(done.stdout)) * PACKET_SAMPLES - ogg.skip >= RATE // 5:
            return ffmpeg
        why = done.stderr.decode(errors="replace").strip()[:200] or why
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        why = str(exc)[:200]
    log.warning("Lekora: ffmpeg can't make Opus here, so calls send their voice uncompressed (ten times the size): %s", why)
    return ""


async def available() -> bool:
    """Whether sound can be made small here. Looked into once, then remembered."""
    global _ffmpeg
    if _ffmpeg is None:
        _ffmpeg = await asyncio.to_thread(_look)
    return bool(_ffmpeg)


class OpusEncoder:
    """One stretch of sound through its own ffmpeg. ``tell`` gets the packets as they're ready, then
    None when there are no more: all of them, or fewer than expected if ffmpeg failed."""

    def __init__(self, process: asyncio.subprocess.Process, tell: Callable[["OpusEncoder", Optional[list[bytes]]], None]) -> None:
        self._process, self._tell = process, tell
        self._ogg = OggOpus()
        self._over = False
        self.reading = asyncio.create_task(self._read())

    @classmethod
    async def start(cls, rate: int, tell: Callable[["OpusEncoder", Optional[list[bytes]]], None]) -> "OpusEncoder":
        return cls(await asyncio.create_subprocess_exec(
            *_command(_ffmpeg or "ffmpeg", rate), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL), tell)

    @property
    def skip(self) -> int:
        return self._ogg.skip

    def write(self, pcm: bytes) -> None:
        """Never waits: a piece of a reply is small enough to be held until ffmpeg takes it."""
        if not self._over and pcm:
            self._process.stdin.write(pcm)  # type: ignore[union-attr]

    def finish(self) -> None:
        """No more sound: the last packets come out."""
        self._process.stdin.close()  # type: ignore[union-attr]

    def close(self) -> None:
        """Ends it now, whatever it was doing."""
        self._over = True
        with contextlib.suppress(ProcessLookupError):
            if self._process.returncode is None:
                self._process.kill()

    async def _read(self) -> None:
        try:
            while data := await self._process.stdout.read(65536):  # type: ignore[union-attr]
                packets = self._ogg.feed(data)
                if packets:
                    self._tell(self, packets)
        except (OSError, ValueError) as exc:
            log.debug("Lekora: ffmpeg's Opus couldn't be read: %s", exc)
        finally:
            self.close()
            self._tell(self, None)
        await self._process.wait()
