"""A call's voice made small: Opus through ffmpeg (docs/voice.md §4)."""

import asyncio
import math
import os
import shutil
import stat
import struct
import sys
import time

import pytest

from lekora import voice_codec
from lekora.voice_codec import PACKET_SAMPLES, RATE, OggOpus, OpusEncoder, framed

SKIP = 156  # what libopus asks to drop (312 samples at 48 kHz)

# Acts like ffmpeg making Opus: every 20 ms of sound in gives a packet out, which here says where in the
# sound it starts. FAKE_FFMPEG: "dies N" / "hangs N" after N packets, "useless" (no libopus).
FAKE = r'''
import os, struct, sys, time
mode, _, after = os.environ.get("FAKE_FFMPEG", "").partition(" ")
if "pipe:1" not in sys.argv or mode == "useless":
    sys.stderr.write("Unknown encoder 'libopus'\n")
    sys.exit(1)
rate = int(sys.argv[sys.argv.index("-ar") + 1])
each, made, number = rate // 50 * 2, 0, 0
def page(packet):
    global number
    sizes = [255] * (len(packet) // 255) + [len(packet) % 255]
    os.write(1, b"OggS" + struct.pack("<BBqIII", 0, 0, 0, 1, number, 0) + bytes([len(sizes)]) + bytes(sizes) + packet)
    number += 1
page(b"OpusHead\x01\x01" + struct.pack("<HIhB", 312, 48000, 0, 0))
page(b"OpusTags" + b"x" * 600)
sound = bytes(156 * rate // 24000 * 2)
def packets(final=False):
    global sound, made
    while len(sound) >= each or (final and sound):
        sound = sound[each:]
        page(struct.pack(">i", made * 480 - 156) + b"p" * (50 + made % 300))
        made += 1
        if after and made == int(after):
            if mode == "dies":
                os._exit(1)
            while os.read(0, 65536):
                pass
            time.sleep(60)
while True:
    data = os.read(0, 65536)
    if not data:
        break
    sound += data
    packets()
packets(final=True)
'''


@pytest.fixture
def fake_ffmpeg(tmp_path, monkeypatch):
    script = tmp_path / "ffmpeg"
    script.write_text(f"#!{sys.executable}\n{FAKE}")
    script.chmod(script.stat().st_mode | stat.S_IXUSR)
    monkeypatch.setattr(shutil, "which", lambda name: str(script))
    monkeypatch.setattr(voice_codec, "_ffmpeg", None)
    monkeypatch.setattr(voice_codec, "_told", set())
    return script


def ramp(samples, start=0):
    """Sound whose every sample says where it is."""
    return b"".join(struct.pack("<H", (start + i) % 65536) for i in range(samples))


def unframed(data):
    out = []
    while data:
        size = int.from_bytes(data[:2], "big")
        out.append(data[2:2 + size])
        data = data[2 + size:]
    return out


async def packets_of(encoder, events, count=None):
    out = []
    while count is None or len(out) < count:
        _, packets = await asyncio.wait_for(events.get(), 5)
        if packets is None:
            break
        out += packets
    return out


def gone(process):
    try:
        os.kill(process.pid, 0)
    except ProcessLookupError:
        return True
    return False


def ogg_page(sizes, body):
    return b"OggS" + bytes(22) + bytes([len(sizes)]) + bytes(sizes) + body


def test_packets_come_out_of_an_ogg_stream_however_its_bytes_arrive():
    head = b"OpusHead\x01\x01" + struct.pack("<HIhB", 312, 48000, 0, 0)
    long, short, even = b"a" * 700, b"b" * 30, b"c" * 255
    stream = (ogg_page([len(head)], head) + ogg_page([8], b"OpusTags")
              + ogg_page([30, 255, 255], short + long[:510])   # the long one goes on in the next page
              + ogg_page([190, 255, 0, 30], long[510:] + even + short))
    for step in (1, 7, 100, len(stream)):
        ogg, got = OggOpus(), []
        for at in range(0, len(stream), step):
            got += ogg.feed(stream[at:at + step])
        assert got == [short, long, even, short], f"in pieces of {step}"
        assert ogg.skip == SKIP
    assert unframed(framed(got)) == got and framed([b"ab"]) == b"\x00\x02ab"
    with pytest.raises(ValueError):
        OggOpus().feed(b"not what it should be, at all")


async def test_packets_come_out_while_the_sound_is_still_being_made(fake_ffmpeg):
    assert await voice_codec.available()
    events = asyncio.Queue()
    encoder = await OpusEncoder.start(RATE, lambda who, packets: events.put_nowait((who, packets)))
    encoder.write(ramp(RATE))
    early = await packets_of(encoder, events, 50)
    assert len(early) == 50 and encoder.skip == SKIP, "a second of sound, and it isn't over yet"
    encoder.write(ramp(RATE // 2))
    encoder.finish()
    late = await packets_of(encoder, events)
    starts = [struct.unpack(">i", p[:4])[0] for p in early + late]
    assert starts == [i * PACKET_SAMPLES - SKIP for i in range(len(starts))]
    assert len(starts) * PACKET_SAMPLES - SKIP >= RATE * 3 // 2, "all of it"
    await asyncio.wait_for(encoder.reading, 5)
    assert gone(encoder._process), "nothing left running"


async def test_closing_it_midway_leaves_nothing_running(fake_ffmpeg):
    await voice_codec.available()
    events = asyncio.Queue()
    encoder = await OpusEncoder.start(RATE, lambda who, packets: events.put_nowait((who, packets)))
    encoder.write(ramp(RATE))
    encoder.close()
    encoder.close()
    encoder.write(ramp(10))
    await asyncio.wait_for(encoder.reading, 5)
    assert gone(encoder._process)


async def test_an_ffmpeg_without_opus_is_found_out_once(fake_ffmpeg, monkeypatch, caplog):
    monkeypatch.setenv("FAKE_FFMPEG", "useless")
    assert not await voice_codec.available()
    assert "Unknown encoder" in caplog.text
    monkeypatch.setenv("FAKE_FFMPEG", "")
    assert not await voice_codec.available(), "remembered"
    monkeypatch.setattr(voice_codec, "_ffmpeg", None)
    monkeypatch.setattr(shutil, "which", lambda name: None)
    assert not await voice_codec.available(), "no ffmpeg at all"


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="no ffmpeg on this machine")
@pytest.mark.parametrize("rate", [24000, 22050, 44100])
async def test_real_ffmpeg_makes_it_small_and_quickly(rate, monkeypatch):
    monkeypatch.setattr(voice_codec, "_ffmpeg", None)
    if not await voice_codec.available():
        pytest.skip("this ffmpeg has no libopus")
    seconds = 4
    pcm = b"".join(struct.pack("<h", int(9000 * math.sin(2 * math.pi * (180 + 60 * math.sin(i / 9000)) * i / rate)))
                   for i in range(rate * seconds))
    events = asyncio.Queue()
    encoder = await OpusEncoder.start(rate, lambda who, packets: events.put_nowait((time.monotonic(), packets)))
    began, step = time.monotonic(), rate // 50 * 2
    given = []
    for at in range(0, len(pcm), step):  # three times as fast as it's spoken, like a voice service
        await asyncio.sleep(max(began + at / 2 / rate / 3 - time.monotonic(), 0))
        encoder.write(pcm[at:at + step])
        given.append(time.monotonic())
    encoder.finish()
    packets, late = [], []
    while True:
        when, some = await asyncio.wait_for(events.get(), 5)
        if some is None:
            break
        for packet in some:
            packets.append(packet)
            late.append(when - given[min(len(packets) - 1, len(given) - 1)])
    await encoder.reading
    decoded = len(packets) * PACKET_SAMPLES - encoder.skip
    assert 0 <= decoded - RATE * seconds < 2 * PACKET_SAMPLES, "as long as what went in"
    assert len(framed(packets)) / seconds < 6000, "bytes for a second of sound"
    assert sorted(late)[len(late) // 2] < 0.15, "out soon after it went in"
    assert gone(encoder._process)
