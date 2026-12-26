"""A reply cut off in a call, against Hermes' real gateway (docs/voice.md §3): what the model is sent on the
next turn and on every one after it. Runs only where Hermes is installed, alone, in a throwaway Hermes home
with a fake model on this machine; no real model is ever called."""

import asyncio
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

import pytest

if os.environ.get("LEKORA_TEST_ALONE") != "1":
    pytest.skip("runs a whole Hermes gateway: on its own, with LEKORA_TEST_ALONE=1", allow_module_level=True)
pytest.importorskip("gateway.run")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from gateway.config import GatewayConfig, Platform, PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from gateway.run import GatewayRunner, _multiplex_profile_homes  # noqa: E402
from gateway.runtime_ownership import process_ownership  # noqa: E402

from lekora import hermes_streaming  # noqa: E402
from lekora.gateway import Gateway  # noqa: E402
from lekora.hermes_adapter import PLATFORM_NAME, LekoraAdapter  # noqa: E402
from lekora.voice_replies import CALL_NOTE  # noqa: E402

AGENTS = ["default", "researcher"]
TRIP = "The trip is booked. You fly out on Friday at nine. The return flight leaves from the other airport."
FOOD = "Dinner is at the corner place at eight. They only take cash, so bring some with you tonight."


class FakeModel:
    """Answers chat completions with the next scripted reply and keeps what it was sent. A reply given as
    ``(text, True)`` is started and never finished, as one the user cuts off while it's being written."""

    def __init__(self):
        self.replies, self.requests, self.stop = [], [], threading.Event()
        model = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self._json({"object": "list", "data": [{"id": "fake", "object": "model", "context_length": 128000}]})

            def _json(self, body):
                raw = json.dumps(body).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                text, endless = "A title", False
                if body.get("tools"):  # the agent itself, not a chat title
                    model.requests.append(body)
                    reply = model.replies.pop(0) if model.replies else "Fine."
                    text, endless = reply if isinstance(reply, tuple) else (reply, False)
                if not body.get("stream"):
                    return self._json({"id": "x", "object": "chat.completion", "model": "fake", "choices": [
                        {"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120}})
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                try:
                    for word in text.split(" "):
                        self._piece({"content": word + " "})
                    if endless:
                        model.stop.wait(60)
                        return
                    self._piece({}, "stop")
                    self.wfile.write(b"data: [DONE]\n\n")
                except OSError:
                    pass
                self.close_connection = True

            def _piece(self, delta, finish=None):
                self.wfile.write(b"data: " + json.dumps({
                    "id": "x", "object": "chat.completion.chunk", "model": "fake",
                    "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}).encode() + b"\n\n")
                self.wfile.flush()

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/v1"

    def close(self):
        self.stop.set()
        self.server.shutdown()
        self.server.server_close()


class Call:
    """One agent's chat, driven the way Lekora's gateway does it."""

    def __init__(self, adapter, store, model, agent):
        self.adapter, self.store, self.model, self.agent = adapter, store, model, agent
        self.runner, self.count = adapter.gateway_runner, 0

    async def say(self, text, heard=None, wait=True, files=None):
        self.count += 1
        turn, message_id = len(self.model.requests) + 1, f"{self.agent}-{self.count}"
        self.store.append_event(self.agent, "chat.message", {"role": "user", "text": text, "client_id": message_id})
        await self.adapter.deliver_to_agent(self.agent, text, message_id, files=files, instructions=CALL_NOTE,
                                            spoken=not files, **({} if heard is None else {"heard": heard}))
        if wait:
            await until(lambda: len(self.model.requests) >= turn and not self.busy())
        return self.model.requests[-1]["messages"] if wait else None

    def busy(self):
        key = self.adapter._session_key_for(self.agent)
        return self.runner._is_session_running(key) or bool(self.adapter._background_tasks) or bool(
            [live for live in self.adapter._live._live.values()])

    def saved(self):
        """What any chat app shows of this conversation: Hermes' own saved messages."""
        from gateway.run import _profile_runtime_scope
        from hermes_state import SessionDB
        with _profile_runtime_scope(self.adapter._profile_home(self.agent), hydrate_secrets=False):
            db = SessionDB()
            try:
                rows = db.get_messages(self.adapter._current_session_for(self.agent))
            finally:
                db.close()
        return [(row["role"], row["content"]) for row in rows if row["role"] in ("user", "assistant")]


async def until(ready, timeout=60):
    end = asyncio.get_running_loop().time() + timeout
    while not ready():
        assert asyncio.get_running_loop().time() < end, "it never happened"
        await asyncio.sleep(0.02)


def said(messages, role="user"):
    return [m["content"] for m in messages if m["role"] == role]


def notes(messages):
    return [text for text in said(messages) if "The user cut off your spoken reply" in text]


@pytest.fixture
async def call(tmp_path, monkeypatch, store, fake_hermes_root):
    model, home = FakeModel(), tmp_path / "hermes-home"
    for folder in (home, home / "profiles" / "researcher"):
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "config.yaml").write_text(
            f"model:\n  provider: custom\n  base_url: {model.url}\n  default: fake\n  context_length: 128000\n"
            "agent:\n  api_max_retries: 1\n")
        (folder / ".env").write_text("OPENAI_API_KEY=sk-fake\n")
    monkeypatch.setenv("HERMES_HOME", str(home))
    monkeypatch.setenv("HERMES_GATEWAY_LOCK_DIR", str(tmp_path / "locks"))
    monkeypatch.setattr("lekora.profiles.hermes_root", lambda: home)
    platform_registry.register(PlatformEntry(
        name=PLATFORM_NAME, label="Lekora", adapter_factory=LekoraAdapter, check_fn=lambda: True,
        trusted_inbound=True, display_overrides={"streaming": hermes_streaming.STREAMING_MARK, "tool_progress": "off"}))
    platform = Platform(PLATFORM_NAME)
    settings = PlatformConfig(enabled=True)
    config = GatewayConfig(platforms={platform: settings}, sessions_dir=home / "sessions", multiplex_profiles=True)
    homes = _multiplex_profile_homes(config)
    process_ownership.reserve([path for _, path in homes])
    config._runtime_profile_homes = tuple(homes)
    runner = GatewayRunner(config)
    from gateway.run_runtime import initialize_gateway_runtime
    await initialize_gateway_runtime(runner)
    runner._running = True
    adapter = LekoraAdapter(settings)
    adapter.gateway_runner = runner
    runner.adapters = {platform: adapter}
    runner._wire_adapter_handlers(adapter)

    async def nothing(*args, **kwargs):
        return False

    async def dispatch(*args, **kwargs):
        raise AssertionError("no phone is connected in this test")
    adapter._service = SimpleNamespace(
        gateway=Gateway(store, dispatch, lambda: []), take_transcript=nothing,
        prompts=SimpleNamespace(silent_reply=lambda *a: False, turn_ended=nothing))
    hermes_streaming.install(runner)
    assert adapter._router.sync(AGENTS)
    yield lambda agent="default": Call(adapter, store, model, agent)
    model.close()
    for path in process_ownership.homes:
        process_ownership.release(path)
    platform_registry.unregister(PLATFORM_NAME)


def test_hermes_still_keeps_notes_for_one_turn():
    assert callable(GatewayRunner._consume_pending_turn_sidecar_notes)
    assert callable(GatewayRunner._set_pending_turn_sidecar_notes)
    assert callable(GatewayRunner._is_session_running)
    from tools.clarify_gateway import get_pending_for_session
    assert get_pending_for_session("nobody", include_choice_prompts=True) is None


@pytest.mark.parametrize("agent", AGENTS)
async def test_what_was_never_heard_stays_marked_on_every_later_turn(call, agent):
    chat = call(agent)
    chat.model.replies += [TRIP, FOOD, "Seven works too.", "You're welcome."]
    first = await chat.say("Is the trip booked?")
    second = await chat.say("And dinner?", heard="The trip is booked. You fly out")
    assert second[:len(first)] == first, "nothing before the note changes"
    assert said(second, "assistant") == [TRIP], "the whole reply stays, for the agent to go on from"
    note = said(second)[-1]
    assert note.startswith("And dinner?\n\n[The user cut off your spoken reply just before this message. "
                           "They heard it only up to «The trip is booked. You fly out». Everything you wrote after "
                           "that, from «on Friday at nine. The return flight leaves…» up to this message, "
                           "was never spoken.")

    chat.runner._agent_cache.clear()  # as after a restart: only what Hermes saved
    third = await chat.say("Could it be earlier?", heard="Dinner is at the corner place at eight.")
    assert third[:len(second)] == second, "the first note is sent again exactly as it was"
    assert len(notes(third)) == 2 and "from «They only take cash" in notes(third)[1]

    fourth = await chat.say("Thanks!")  # nothing cut off this time
    assert fourth[:len(third)] == third and said(fourth)[-1].endswith("Thanks!") and len(notes(fourth)) == 2


@pytest.mark.parametrize("agent", AGENTS)
async def test_no_chat_app_shows_the_note(call, agent):
    chat = call(agent)
    chat.model.replies += [TRIP, FOOD]
    await chat.say("Is the trip booked?")
    await chat.say("And dinner?", heard="The trip is booked.")
    assert chat.saved() == [("user", "Is the trip booked?"), ("assistant", TRIP),
                            ("user", "And dinner?"), ("assistant", FOOD)]
    shown = [event.payload["text"] for event in chat.store.messages_before(agent, None, 50)[0]]
    assert shown == ["Is the trip booked?", TRIP, "And dinner?", FOOD]


async def test_nothing_is_added_when_nothing_was_cut_off(call):
    chat = call()
    chat.model.replies += [TRIP, FOOD]
    await chat.say("Is the trip booked?")
    second = await chat.say("And dinner?", heard=TRIP)
    third = await chat.say("Thanks!", heard=None)
    assert notes(second) == notes(third) == []


async def test_a_reply_cut_off_while_it_is_being_written(call):
    chat = call()
    start = "The trip is booked. You fly out on Friday at nine. And then"
    chat.model.replies += [(start, True), FOOD, "Seven works too."]
    await chat.say("Is the trip booked?", wait=False)
    await until(lambda: any("And then" in live.text for live in chat.adapter._live._live.values()))
    second = await chat.say("And dinner?", heard="The trip is booked.")
    assert said(second, "assistant")[0].startswith("The trip is booked. You fly out"), "what it wrote so far is kept"
    assert "up to «The trip is booked». Everything you wrote after that, from «You fly out on" in said(second)[-1]
    third = await chat.say("Could it be earlier?")
    assert third[:len(second)] == second and len(notes(third)) == 1


async def test_a_turn_sent_as_a_recording_is_marked_too(call, tmp_path, monkeypatch):
    chat, recording = call(), tmp_path / "turn.m4a"
    recording.write_bytes(b"\0\0\0\x18ftypM4A " + b"\0" * 64)
    monkeypatch.setattr("tools.transcription_tools.transcribe_audio",
                        lambda *args, **kwargs: {"success": True, "transcript": "And dinner?"})
    chat.model.replies += [TRIP, FOOD]
    await chat.say("Is the trip booked?")
    second = await chat.say("", heard="The trip is booked.", files=[
        {"path": str(recording), "name": "turn.m4a", "mime": "audio/mp4", "voice": True}])
    assert "And dinner?" in said(second)[-1] and len(notes(second)) == 1
    assert "cut off" not in json.dumps(chat.saved())
    third = await chat.say("Thanks!")
    assert third[:len(second)] == second


async def test_a_note_whose_message_never_became_a_turn_is_dropped(call):
    chat = call()
    chat.model.replies += [TRIP, FOOD]
    await chat.say("Is the trip booked?")
    chat.store.append_event("default", "chat.message", {"role": "user", "text": "Hm", "client_id": "lost"})
    chat.adapter._tell_unheard("default", SimpleNamespace(message_id="lost", media_types=[]), "The trip is")
    chat.adapter._tell_unheard("default", SimpleNamespace(message_id="lost", media_types=[]), "The trip is")
    key = chat.adapter._session_key_for("default")
    assert len(chat.runner._peek_session_state(key).conversation.sidecar_notes) == 1, "one note, however often it's sent"
    assert notes(await chat.say("And dinner?")) == []


async def test_an_answer_to_the_agents_question_carries_no_note(call):
    from tools import clarify_gateway
    chat = call()
    chat.model.replies += [TRIP]
    await chat.say("Is the trip booked?")
    key = chat.adapter._session_key_for("default")
    clarify_gateway.register("question", key, "Which day?", None)
    try:
        chat.adapter._tell_unheard("default", SimpleNamespace(message_id="answer", media_types=[]), "The trip is")
        assert chat.runner._consume_pending_turn_sidecar_notes(key) == []
    finally:
        clarify_gateway.clear_session(key)


async def test_one_agents_note_never_reaches_another(call):
    one, other = call("default"), call("researcher")
    one.model.replies += [TRIP, FOOD]
    await one.say("Is the trip booked?")
    await other.say("Hello")
    assert notes(await other.say("And dinner?")) == []
    assert len(notes(await one.say("And dinner?", heard="The trip is"))) == 1


async def test_without_hermes_notes_the_agent_is_told_for_one_turn(call, monkeypatch):
    chat = call()
    chat.model.replies += [TRIP, FOOD]
    await chat.say("Is the trip booked?")
    monkeypatch.setattr(chat.runner, "_set_pending_turn_sidecar_notes", None)
    second = await chat.say("And dinner?", heard="The trip is booked.")
    assert notes(second) == [] and "heard it only up to «The trip is booked»" in json.dumps(
        [m for m in second if m["role"] == "system"], ensure_ascii=False)
