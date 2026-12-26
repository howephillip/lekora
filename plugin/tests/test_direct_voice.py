"""Direct voice: Lekora talks to the voice service and streams the sound (docs/voice.md §4)."""

import asyncio
import base64
import json
import struct
import threading
import uuid

from lekora import voice_codec, voice_replies
from lekora.direct_voice import DirectVoice, DirectVoiceError, clean, elevenlabs_speaker, fish_speaker, openai_speaker
from lekora.voice_replies import VoiceReplies
from lekora.voice_settings import VoiceSettings
from tests.test_files import fgw, file_store, phone  # noqa: F401  (fixtures)
from tests.test_gateway import env, recv
from tests.test_history import drain, hello_rev
from tests.test_voice_codec import SKIP, fake_ffmpeg, ramp, unframed  # noqa: F401  (fixture)
from tests.test_voice_replies import LONG, saved_spoken, until


def fake_post(calls, chunks=(b"\x01\x00\x02", b"\x00" * 9), status=None):
    def post(provider, url, headers, body, timeout=30):
        calls.append({"provider": provider, "url": url, "headers": headers, "body": body})
        if status:
            from lekora.direct_voice import _problem
            raise _problem(provider, status, "nope")
        return "audio/pcm; rate=22050", iter(chunks)
    return post


def test_settings_are_cleaned():
    settings = clean({"source": "fish", "fish": {"voice_id": " abc ", "speed": 9}, "openai": {"base_url": "ftp://x"}})
    assert settings["source"] == "fish" and settings["fish"]["voice_id"] == "abc"
    assert settings["fish"]["speed"] == 2.0 and settings["fish"]["model"] == "s2.1-pro"
    assert settings["openai"]["base_url"] == "https://api.openai.com/v1"
    assert clean({"source": "nonsense"})["source"] == "auto"


def test_each_service_is_asked_for_streamed_pcm():
    calls = []
    rate, chunks = fish_speaker({"voice_id": "v1", "model": "drama-3-preview", "speed": 1.1}, "k", post=fake_post(calls))("Hi [laughs]")
    assert rate == 24000 and b"".join(chunks) == b"\x01\x00\x02" + b"\x00" * 9, "whole samples, nothing lost"
    fish = calls[-1]
    assert fish["url"] == "https://api.fish.audio/v1/tts" and fish["headers"]["model"] == "drama-3-preview"
    assert fish["body"]["format"] == "pcm" and fish["body"]["reference_id"] == "v1" and fish["body"]["text"] == "Hi [laughs]"
    assert fish["headers"]["Authorization"] == "Bearer k"

    elevenlabs_speaker({"voice_id": "abc", "model_id": "m"}, "k2", post=fake_post(calls))("Hi")
    assert calls[-1]["url"].endswith("/text-to-speech/abc/stream?output_format=pcm_24000")
    assert calls[-1]["headers"] == {"xi-api-key": "k2"}

    rate, _ = openai_speaker({"base_url": "http://box:8000/v1/", "model": "kokoro", "voice": "af"}, "", post=fake_post(calls))("Hi")
    assert calls[-1]["url"] == "http://box:8000/v1/audio/speech" and calls[-1]["body"]["response_format"] == "pcm"
    assert rate == 22050, "the rate the server reports"
    try:
        elevenlabs_speaker({"voice_id": ""}, "k", post=fake_post(calls))("Hi")
        raise AssertionError("needs a voice")
    except DirectVoiceError as exc:
        assert exc.code == "VOICE_NOT_CHOSEN"


def test_keys_come_from_the_instance_or_the_app_and_never_go_back(store):
    direct = DirectVoice(store, env_value=lambda p, names: ("FISH_AUDIO", "sk-env") if "FISH_AUDIO" in names else None)
    assert direct.describe("coder")["keys"]["fish"] == "FISH_AUDIO"
    assert direct.describe("coder")["keys"]["elevenlabs"] == ""
    described = direct.set("coder", {"source": "elevenlabs"}, key={"provider": "elevenlabs", "value": "sk-secret"})
    assert described["keys"]["elevenlabs"] == "app"
    assert "sk-secret" not in json.dumps(described) and "sk-env" not in json.dumps(direct.describe("coder"))
    direct.set("coder", {"source": "elevenlabs"}, key={"provider": "elevenlabs", "value": ""})
    assert direct.describe("coder")["keys"]["elevenlabs"] == "", "cleared: back to the instance's key"
    assert direct.resolve("coder") is None, "no key: the old way"


def test_auto_uses_hermes_streaming_voice_when_there_is_one(store):
    speak = lambda text: (24000, iter([b"\x00\x00"]))  # noqa: E731
    assert DirectVoice(store, hermes_streamer=lambda p: ("Hermes (elevenlabs)", speak)).resolve("coder")[0] == "Hermes (elevenlabs)"
    assert DirectVoice(store, hermes_streamer=lambda p: None).resolve("coder") is None, "Hermes can't stream it: the old way"
    off = DirectVoice(store, hermes_streamer=lambda p: ("Hermes", speak))
    off.set("coder", {"source": "off"})
    assert off.resolve("coder") is None


def make_streaming(fgw, store, file_store, tmp_path, speak):
    spoken = []

    def synthesize(profile, script):
        spoken.append(script)
        out = tmp_path / f"s{len(spoken)}.mp3"
        out.write_bytes(b"ID3 " + script.encode())
        return [out]
    settings = VoiceSettings(store, file_store, hermes_voice=lambda p: {"available": True, "provider": "elevenlabs"},
                             speak=synthesize)
    settings.set("coder", {"speak": "always"})
    fgw.voice = settings
    direct = DirectVoice(store, hermes_streamer=lambda p: ("Hermes (elevenlabs)", speak))
    fgw.voice_replies = VoiceReplies(fgw, settings, synthesize, direct=direct)
    return spoken


async def test_a_reply_is_streamed_as_it_is_made_and_kept_as_a_voice_note(fgw, store, file_store, tmp_path):
    said = []

    def speak(text):
        said.append(text)
        return 24000, iter([b"\x01\x00" * 2400, b"\x02\x00" * 24000])  # 0.1 s, then 1 s
    spoken_the_old_way = make_streaming(fgw, store, file_store, tmp_path, speak)
    ws = await phone(fgw, store)
    seq = await fgw.publish_message("coder", LONG)
    told = (await until(ws, "voice.reply"))[0]["data"]
    assert told["streaming"] is True, "phones know the sound comes as a stream"
    first = (await until(ws, "voice.stream"))[0]["data"]
    assert first["index"] == 0 and first["chunk"] == 0 and first["rate"] == 24000
    assert len(base64.b64decode(first["data"])) == 4800, "the first sound goes out at once"
    rest = await until(ws, "voice.stream", 2)
    assert rest[-1]["data"].get("last") is True
    event = await saved_spoken(store, seq)
    assert len(event.payload["spoken"]) == len(said) == 3, "each piece kept as a part"
    assert said[0] == "Sure!" and spoken_the_old_way == [], "nothing made twice"
    await ws.close()


async def test_a_voice_service_failure_falls_back_to_hermes_voice(fgw, store, file_store, tmp_path):
    def speak(text):
        raise DirectVoiceError("VOICE_KEY_REFUSED", "refused")
    spoken_the_old_way = make_streaming(fgw, store, file_store, tmp_path, speak)
    ws = await phone(fgw, store)
    seq = await fgw.publish_message("coder", LONG)
    await until(ws, "voice.segment")
    event = await saved_spoken(store, seq)
    assert spoken_the_old_way, "the reply is still spoken, the old way"
    assert event.payload["spoken"]
    await ws.close()


async def test_direct_voice_settings_and_a_sample_from_the_phone(fgw, store, file_store, tmp_path):
    make_streaming(fgw, store, file_store, tmp_path, lambda text: (24000, iter([b"\x01\x00" * 100])))
    ws = await phone(fgw, store)
    await ws.send(env(store, "voice.direct.get", {}, msg_id="d1", profile_id="coder"))
    got = await recv(ws)
    assert got["type"] == "voice.direct.get.result" and got["data"]["hermes_streaming"] == "Hermes (elevenlabs)"
    await ws.send(env(store, "voice.direct.set", {"settings": {"source": "fish", "fish": {"voice_id": "v"}},
                                                  "key": {"provider": "fish", "value": "sk-x"}},
                      msg_id="d2", profile_id="coder"))
    got = await recv(ws)
    assert got["data"]["settings"]["source"] == "fish" and got["data"]["keys"]["fish"] == "app"
    assert "sk-x" not in json.dumps(got)
    fgw.voice_replies.direct.set("coder", {"source": "auto"})
    await ws.send(env(store, "voice.direct.test", {}, msg_id="d3", profile_id="coder"))
    got = await recv(ws)
    assert got["type"] == "voice.direct.test.result" and got["data"]["file"]["name"].startswith("Voice sample")
    await ws.close()


def test_real_http_streaming_against_a_local_server():
    """The plain-HTTP path (no SDKs), as an OpenAI-compatible server would answer."""
    import threading
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            assert body["response_format"] == "pcm" and self.headers["Authorization"] == "Bearer k"
            self.send_response(200)
            self.send_header("Content-Type", "audio/pcm; rate=16000")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for piece in (b"\x01\x00\x02", b"\x00\x03\x00"):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
            self.wfile.write(b"0\r\n\r\n")

        def log_message(self, *args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        url = f"http://127.0.0.1:{server.server_port}/v1"
        rate, chunks = openai_speaker({"base_url": url, "model": "m", "voice": "v"}, "k")("Hello")
        assert rate == 16000 and b"".join(chunks) == b"\x01\x00\x02\x00\x03\x00"
        try:
            fish_speaker({"voice_id": "v"}, "k", post=lambda *a, **k: (_ for _ in ()).throw(
                __import__("lekora.direct_voice", fromlist=["_problem"])._problem("fish", 401, "")))("Hi")
            raise AssertionError("refused")
        except DirectVoiceError as exc:
            assert exc.code == "VOICE_KEY_REFUSED" and "Fish Audio" in exc.reason
    finally:
        server.shutdown()


def test_stopping_midway_hangs_up_on_the_service():
    """You talked over it: nothing more is asked of (or paid to) the voice service."""
    from http.server import BaseHTTPRequestHandler, HTTPServer
    hung_up = threading.Event()

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            self.send_response(200)
            self.end_headers()
            try:
                while True:
                    self.wfile.write(bytes(4800))
            except OSError:
                hung_up.set()

        def log_message(self, *args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        _, chunks = openai_speaker({"base_url": f"http://127.0.0.1:{server.server_port}", "model": "m", "voice": "v"}, "")("Hi")
        assert next(chunks)
        chunks.close()
        assert hung_up.wait(5)
    finally:
        server.shutdown()


# ---- calls: small sound, and only where it's of use ----------------------------------------

class Service:
    """A voice service whose sound says where in the piece it is; with ``held`` it stops halfway through
    a piece until told to go on."""

    def __init__(self, seconds=1.0, held=(), rate=24000):
        self.seconds, self.held, self.rate = seconds, held, rate
        self.asked, self.closed, self.go_on = [], [], threading.Event()

    def __call__(self, text):
        self.asked.append(text)
        number = len(self.asked)

        def chunks():
            try:
                step, total = self.rate // 20, int(self.rate * self.seconds)
                for at in range(0, total, step):
                    if number in self.held and at >= total // 2:
                        assert self.go_on.wait(10)
                    yield ramp(min(step, total - at), at)
            finally:
                self.closed.append(text)
        return self.rate, chunks()


async def in_call(fgw, store, codecs=("opus",), on=True, profile="coder", device=None):
    device = device or store.register_device("iPhone")
    ws = await hello_rev(fgw, store, *device, since_rev=0)
    await drain(ws, 0.1)
    await ws.send(env(store, "call.state", {"on": on, "codecs": list(codecs)}, profile_id=profile))
    await ask_nothing(ws, store)
    return ws


async def ask_nothing(ws, store):
    """Returns once everything sent before it was taken in (call.state has no answer)."""
    await ws.send(env(store, "nothing.known", {}, msg_id="sync"))
    while (await recv(ws))["id"] != "sync":
        pass


async def said_in_call(ws, store, data):
    """Says something and returns once the phone has it back: what comes next came after it."""
    said = f"said-{uuid.uuid4()}"
    await ws.send(env(store, "chat.send", data, profile_id="coder", msg_id=said))
    while (await recv(ws))["data"].get("client_id") != said:
        pass


async def once(happened):
    for _ in range(500):
        if happened():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("it never happened")


async def streams(ws, end=True, timeout=5):
    """The voice.stream messages up to the reply's end (or its first ``end`` parts' last chunks)."""
    out, lasts = [], 0
    while True:
        message = await recv(ws, timeout)
        if message["type"] != "voice.stream":
            continue
        out.append(message["data"])
        lasts += bool(message["data"].get("last"))
        if message["data"].get("end") or (end is not True and lasts == end):
            return out


def sound_of(chunks, index, rate=24000):
    """Where each stretch of a part's sound starts and ends, as a phone would play it: [(form, from, to)]."""
    out, skip = [], 0
    for number, data in enumerate(c for c in chunks if c["index"] == index and not c.get("end")):
        assert data["chunk"] == number, "numbered in order"
        raw = base64.b64decode(data["data"])
        skip = data.get("skip", 0) if number == 0 else skip
        if data.get("codec") == "opus":
            assert data["rate"] == 24000 and ("skip" in data) == (number == 0)
            for packet in unframed(raw):
                start = struct.unpack(">i", packet[:4])[0]
                out.append(("opus", max(start, start + (skip if start < 0 else 0)), start + 480))
        elif raw:
            assert data["rate"] == rate
            first = struct.unpack("<H", raw[:2])[0]
            assert raw == ramp(len(raw) // 2, first)
            out.append(("pcm", first, first + len(raw) // 2))
    return out


def joined(stretches):
    """No gap and nothing twice; how far the sound goes."""
    for before, after in zip(stretches, stretches[1:]):
        assert before[2] == after[1], f"{before} then {after}"
    assert stretches[0][1] == 0, "from the very start"
    return stretches[-1][2]


async def test_each_phone_gets_the_sound_it_can_use(fgw, store, file_store, tmp_path, fake_ffmpeg):
    make_streaming(fgw, store, file_store, tmp_path, Service())
    calling = await in_call(fgw, store)
    plain = await in_call(fgw, store, codecs=())
    older = await phone(fgw, store)
    others = [await in_call(fgw, store, on=False), await in_call(fgw, store, profile="assistant")]
    seq = await fgw.publish_message("coder", LONG)
    small = await streams(calling)
    assert {c["codec"] for c in small if not c.get("end")} == {"opus"}
    for index in range(3):
        assert 24000 <= joined(sound_of(small, index)) < 24000 + 960, "all of the part, once"
    assert [c["text"] for c in small if c.get("last")][0] == "Sure!" and all(not c["data"] for c in small if c.get("last"))
    assert small[-1] == {"message_id": small[0]["message_id"], "index": 3, "chunk": 0, "rate": 24000, "data": "", "end": True}
    uncompressed = await streams(plain)
    assert uncompressed[-1]["end"] and not any("codec" in c for c in uncompressed)
    assert [joined(sound_of(uncompressed, i)) for i in range(3)] == [24000] * 3
    await saved_spoken(store, seq)
    as_before = [m["data"] for m in await drain(older) if m["type"] == "voice.stream"]
    assert as_before == uncompressed[:-1], "an older app gets what it always did, and no end it doesn't know"
    for ws in others:
        assert "voice.stream" not in {m["type"] for m in await drain(ws)}, "not in this agent's call: no sound"
    for ws in (calling, plain, older, *others):
        await ws.close()


async def test_nothing_is_encoded_when_no_phone_takes_it(fgw, store, file_store, tmp_path, fake_ffmpeg, monkeypatch):
    make_streaming(fgw, store, file_store, tmp_path, Service())
    started = []
    real = voice_codec.OpusEncoder.start
    monkeypatch.setattr(voice_replies.OpusEncoder, "start", lambda *a: started.append(a) or real(*a))
    ws = await in_call(fgw, store, codecs=())
    await saved_spoken(store, await fgw.publish_message("coder", LONG))
    assert started == []
    await drain(ws)
    await ws.close()


async def test_a_phone_that_reconnects_mid_reply_goes_on_in_its_own_form(fgw, store, file_store, tmp_path, fake_ffmpeg):
    service = Service(held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    device = store.register_device("iPhone")
    ws = await in_call(fgw, store, device=device)
    await fgw.publish_message("coder", LONG)
    first = (await until(ws, "voice.stream"))[0]["data"]
    assert first["codec"] == "opus"
    await ws.close()
    ws = await in_call(fgw, store, device=device)
    service.go_on.set()
    later = await streams(ws)
    assert {c["codec"] for c in later if not c.get("end")} == {"opus"}, "never as PCM meanwhile"
    assert joined(sound_of(later, 1)) >= 24000 and later[-1]["end"]
    await ws.close()


async def test_another_sample_rate_is_found_out_and_remembered(fgw, store, file_store, tmp_path, fake_ffmpeg):
    make_streaming(fgw, store, file_store, tmp_path, Service(rate=16000))
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", LONG)
    got = await streams(ws)
    assert all(24000 <= joined(sound_of(got, i)) < 24000 + 960 for i in range(3)), "still a second each, at 24 kHz"
    assert fgw.voice_replies._rates == {"Hermes (elevenlabs)": 16000}
    await ws.close()


async def test_a_failing_ffmpeg_never_loses_or_repeats_sound(fgw, store, file_store, tmp_path, fake_ffmpeg, monkeypatch, caplog):
    make_streaming(fgw, store, file_store, tmp_path, Service())
    ws = await in_call(fgw, store)
    assert await voice_codec.available()
    monkeypatch.setattr(voice_replies, "ENCODER_PATIENCE", 0.3)
    for trouble in ("dies 20", "hangs 20", "dies 1"):
        monkeypatch.setenv("FAKE_FFMPEG", trouble)
        await fgw.publish_message("coder", LONG)
        got = await streams(ws)
        assert joined(sound_of(got, 0)) == 24000, f"{trouble}: the PCM goes on where the packets ended"
        assert sound_of(got, 0)[-1][0] == "pcm"
        assert all({form for form, *_ in sound_of(got, i)} == {"pcm"} for i in (1, 2)), "the rest of that reply too"
        assert len([c for c in got if c.get("last")]) == 3
    assert len([r for r in caplog.records if "couldn't make a call's voice small" in r.getMessage()]) == 1, "said once"
    monkeypatch.setenv("FAKE_FFMPEG", "")
    await fgw.publish_message("coder", LONG)
    assert (await streams(ws))[0]["codec"] == "opus", "the next reply tries again"
    await ws.close()


async def test_keeping_a_part_never_holds_up_the_next(fgw, store, file_store, tmp_path, monkeypatch):
    service, kept, go_on = Service(), voice_replies._write_audio, threading.Event()

    def slow(rate, pcm):
        assert go_on.wait(10)
        return kept(rate, pcm)
    monkeypatch.setattr(voice_replies, "_write_audio", slow)
    monkeypatch.setattr(voice_replies, "LAST_PART_WAIT", 0.1)
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    seq = await fgw.publish_message("coder", LONG)
    got = await streams(ws)
    assert got[-1]["end"] and len(service.asked) == 3, "all of it sent while the first file isn't there yet"
    assert store.get_event(seq).payload.get("spoken") is None
    go_on.set()
    segments = await until(ws, "voice.segment", 3)
    assert [m["data"]["index"] for m in segments] == [0, 1, 2]
    names = [f["name"].rsplit(".", 1)[0] for f in (await saved_spoken(store, seq)).payload["spoken"]]
    assert names == ["Voice reply part 1", "Voice reply part 2", "Voice reply part 3"], "all there, in order"
    await ws.close()


async def test_the_end_comes_after_the_last_parts_file(fgw, store, file_store, tmp_path):
    make_streaming(fgw, store, file_store, tmp_path, Service())
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", LONG)
    order = []
    while not order or order[-1] != "end":
        message = await recv(ws, 5)
        if message["type"] in ("voice.stream", "voice.segment"):
            order.append("end" if message["data"].get("end") else message["type"])
    assert order.count("voice.segment") == 3
    await ws.close()


async def test_talking_over_a_reply_stops_making_and_sending_it(fgw, store, file_store, tmp_path, fake_ffmpeg):
    service = Service(seconds=2, held=(2,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    seq = await fgw.publish_message("coder", LONG)
    await streams(ws, end=1)
    await once(lambda: len(service.asked) == 2)
    conn = next(iter(fgw._conns))
    conn.push(fgw._envelope("voice.stream", {"message_id": "waiting", "index": 0}), voice=("coder", "waiting"))
    conn.push(fgw._envelope("voice.stream", {"message_id": "another agent's", "index": 0}), voice=("assistant", "another agent's"))
    assert fgw.drop_voice_stream("coder") and not fgw.drop_voice_stream("coder"), "what waits for a slow phone isn't sent"
    await said_in_call(ws, store, {"text": "wait", "hands_free": True, "heard": "Sure!"})
    service.go_on.set()
    event = await saved_spoken(store, seq)
    assert len(service.asked) == 2, "the voice service isn't asked for the rest"
    assert len(service.closed) == 2, "and is told to stop what it was making"
    assert event.payload["text"] == LONG and len(event.payload["spoken"]) == 2, "a voice note with what was made"
    after = await drain(ws)
    assert not [m for m in after if m["type"] in ("voice.stream", "voice.segment")], "nothing of it follows your words"
    assert fgw.heard == ["Sure!"]
    await fgw.publish_message("coder", "Okay.")
    assert (await streams(ws))[-1]["end"], "the new reply is spoken as ever"
    await ws.close()


async def test_a_reply_not_heard_yet_is_left_alone_unless_the_phone_says_so(fgw, store, file_store, tmp_path):
    for heard, begun, passed_on, spoken in ((None, False, None, True), ("", False, "", False), (None, True, "", False)):
        service = Service(held=(1,))
        if not begun:
            service.seconds = 0.1  # held before there's enough for a first chunk
        make_streaming(fgw, store, file_store, tmp_path, service)
        ws = await in_call(fgw, store)
        await fgw.publish_message("coder", "Sure, here you go.")
        await (until(ws, "voice.stream") if begun else until(ws, "chat.message"))
        await once(lambda: service.asked)
        said = {"text": "and tomorrow?", "hands_free": True, **({} if heard is None else {"heard": heard})}
        await said_in_call(ws, store, said)
        await once(lambda: fgw.heard)
        assert fgw.heard.pop() == passed_on, "stopped before you heard any of it: the agent is told so"
        service.go_on.set()
        assert ("voice.stream" in {m["type"] for m in await drain(ws, 0.5)}) == spoken
        await ws.close()


async def test_a_message_you_talked_over_before_it_sounded_shows_its_text(fgw, store, file_store, tmp_path):
    service = Service(held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", "Let me check that for you.")
    await until(ws, "voice.stream")
    waiting = await fgw.publish_message("coder", "It's at seven tonight.")
    await said_in_call(ws, store, {"text": "wait", "hands_free": True, "heard": "Let me"})
    service.go_on.set()
    event = await saved_spoken(store, waiting)
    assert event.payload["spoken"] == [] and event.payload["voice_problem"] == voice_replies.TALKED_OVER
    assert event.payload["text"] == "It's at seven tonight."
    code = await fgw.publish_message("coder", "```\nls\n```")
    assert (await saved_spoken(store, code)).payload["voice_problem"] == voice_replies.NOTHING_TO_SAY
    await ws.close()


async def test_another_phones_backlog_says_nothing_about_what_you_heard(fgw, store, file_store, tmp_path):
    make_streaming(fgw, store, file_store, tmp_path, Service(seconds=0.3))
    old = await phone(fgw, store)  # an older app on a slow connection: it's sent the sound too
    slow, held = next(iter(fgw._conns)), asyncio.Event()
    send = slow.ws.send

    async def slowly(text):
        if '"voice.stream"' in text:
            await held.wait()
        await send(text)
    slow.ws.send = slowly
    ws = await in_call(fgw, store, codecs=())
    seq = await fgw.publish_message("coder", LONG)
    assert (await streams(ws))[-1]["end"]
    await saved_spoken(store, seq)
    await said_in_call(ws, store, {"text": "thanks, and tomorrow?", "hands_free": True})
    await once(lambda: fgw.heard)
    assert fgw.heard == [None], "you heard all of it"
    held.set()
    await ws.close()
    await old.close()


async def test_what_you_heard_before_a_message_still_on_its_way_counts(fgw, store, file_store, tmp_path):
    service = Service(seconds=0.3, held=(2,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", "Your flight leaves at nine on Friday.")
    await streams(ws)
    service.seconds = 1.0
    await fgw.publish_message("coder", "The hotel is booked as well.")
    await once(lambda: any(reply.first_sent for reply in fgw.voice_replies._replies.values()))
    await said_in_call(ws, store, {"text": "great", "hands_free": True})
    await once(lambda: fgw.heard)
    assert fgw.heard == ["Your flight leaves at nine on Friday."]
    service.go_on.set()
    await ws.close()


async def test_what_was_to_follow_a_stopped_message_isnt_said_either(fgw, store, file_store, tmp_path):
    service = Service(held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", "Let me check that for you.")
    await once(lambda: any(reply.first_sent for reply in fgw.voice_replies._replies.values()))
    waiting = await fgw.publish_message("coder", "It's at seven tonight.")
    await said_in_call(ws, store, {"text": "stop", "hands_free": True})  # the phone has no sound of it yet
    await once(lambda: fgw.heard)
    assert fgw.heard == [""]
    service.go_on.set()
    assert (await saved_spoken(store, waiting)).payload["voice_problem"] == voice_replies.TALKED_OVER
    assert "voice.stream" not in {m["type"] for m in await drain(ws, 0.3)}
    await ws.close()


async def test_cutting_in_while_a_reply_is_being_decided_stops_it_too(fgw, store, file_store, tmp_path):
    make_streaming(fgw, store, file_store, tmp_path, Service(seconds=0.3))
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", "Let me check that for you.")
    await streams(ws)
    direct, deciding, go_on = fgw.voice_replies.direct, threading.Event(), threading.Event()
    resolve = direct.resolve

    def slowly(profile_id):
        deciding.set()
        assert go_on.wait(10)
        return resolve(profile_id)
    direct.resolve = slowly
    reply = asyncio.create_task(fgw.publish_message("coder", "The hotel is booked."))
    await asyncio.to_thread(deciding.wait, 10)
    await said_in_call(ws, store, {"text": "stop", "hands_free": True, "heard": "Let me check"})
    await once(lambda: fgw.heard)
    go_on.set()
    event = await saved_spoken(store, await reply)
    assert event.payload["voice_problem"] == voice_replies.TALKED_OVER
    assert "voice.stream" not in {m["type"] for m in await drain(ws, 0.3)}
    direct.resolve = resolve
    await fgw.publish_message("coder", "Okay.")
    assert (await streams(ws))[-1]["end"], "the next one is spoken as ever"
    await ws.close()


async def test_a_part_you_missed_some_of_doesnt_come_with_its_words(fgw, store, file_store, tmp_path):
    service = Service(seconds=1.0, held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store, codecs=())
    await fgw.publish_message("coder", "Sure, here you go.")
    await until(ws, "voice.stream")
    calls = fgw._voice_phones
    fgw._voice_phones = lambda profile_id, form: []  # the connection is gone for a moment
    lost = asyncio.Event()
    publish = fgw.publish_voice_stream

    async def losing(*args, **more):
        there = await publish(*args, **more)
        if not there and args[5] and more["to"] == "pcm":
            fgw._voice_phones = calls  # and back
            lost.set()
        return there
    fgw.publish_voice_stream = losing
    service.go_on.set()
    got = await streams(ws, end=1)
    assert lost.is_set() and got[-1]["last"] and "text" not in got[-1], "it isn't counted as heard whole"
    await ws.close()


async def test_talking_to_one_agent_doesnt_stop_another(fgw, store, file_store, tmp_path):
    service = Service(held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await phone(fgw, store)
    await fgw.publish_message("coder", "Sure, here you go.")
    await until(ws, "voice.stream")
    await ws.send(env(store, "chat.send", {"text": "hi", "hands_free": True, "heard": ""}, profile_id="assistant"))
    await ws.send(env(store, "chat.send", {"text": "typed"}, profile_id="coder"))
    await once(lambda: len(fgw.received) == 2)
    service.go_on.set()
    *_, sound, last = await streams(ws, end=1)
    assert base64.b64decode(sound["data"])[-2:] == ramp(1, 23999) and last["last"], "spoken to its end"
    await ws.close()


async def test_an_agents_next_message_sounds_after_the_one_before_it(fgw, store, file_store, tmp_path, monkeypatch):
    monkeypatch.setattr(voice_replies, "UNFINISHED_WAIT", 0.2)
    service = Service(held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    await fgw.publish_message("coder", "Let me check that for you.")
    await until(ws, "voice.stream")
    await fgw.publish_message("coder", "It's at seven tonight.")
    await asyncio.sleep(0.5)
    assert service.asked == ["Let me check that for you."]
    service.go_on.set()
    first, second = await streams(ws), await streams(ws)
    assert len({c["message_id"] for c in first}) == len({c["message_id"] for c in second}) == 1, "never mixed"
    await fgw.publish_draft("coder", "live-1", "Never finished. ")  # Hermes left it there
    await until(ws, "voice.stream")
    await fgw.publish_message("coder", "Another one.")
    assert (await asyncio.wait_for(streams(ws), 5))[-1]["end"], "one that was never finished doesn't silence the next"
    await ws.close()


async def test_hanging_up_stops_the_sound(fgw, store, file_store, tmp_path):
    service = Service(held=(1,))
    make_streaming(fgw, store, file_store, tmp_path, service)
    ws = await in_call(fgw, store)
    seq = await fgw.publish_message("coder", LONG)
    await until(ws, "voice.stream")
    await ws.send(env(store, "call.state", {"on": False, "codecs": ["opus"]}, profile_id="coder"))
    await ask_nothing(ws, store)
    service.go_on.set()
    assert len((await saved_spoken(store, seq)).payload["spoken"]) == 3, "the voice note is still made whole"
    assert "voice.stream" not in {m["type"] for m in await drain(ws)}
    await ws.close()
