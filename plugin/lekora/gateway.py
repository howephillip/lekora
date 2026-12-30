"""Async WebSocket gateway: pairing, reconnect/replay, and chat dispatch.

The gateway knows nothing about Hermes. It is given:
  * ``dispatch(profile_id, text, message_id)``: called for each ``chat.send``;
  * ``profiles()``: the profile list advertised in ``hello.ack`` (all equal);
  * ``endpoints(port)``: the candidate URLs advertised in ``pair.response``.
Agent replies come back through :meth:`Gateway.publish_message`.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import hashlib
import json
import logging
import sqlite3
import time
import traceback
import uuid
from pathlib import Path
from collections import OrderedDict, deque
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import TYPE_CHECKING, Any, Awaitable, Callable, Optional

from .store import Store, TokenExpired, TokenInvalid
from .threads import MAIN_CHATS_EACH, LiveChatError, agent_of, from_wire, is_extra, is_group, wire
from .ws import ConnectionClosed, ServerConnection, serve

if TYPE_CHECKING:
    from .profile_admin import ProfileAdmin
    from .prompts import Prompts
    from .threads import ChatRegistry

log = logging.getLogger(__name__)


def _what_failed(exc: BaseException) -> str:
    """For the log: which error, and where. Never a message's text, which an error's own words may quote."""
    frames = traceback.extract_tb(exc.__traceback__)
    place = f"{Path(frames[-1].filename).name}:{frames[-1].lineno}" if frames else "?"
    said = f" ({exc})" if isinstance(exc, sqlite3.Error) else ""  # e.g. "database or disk is full"
    return f"{type(exc).__name__}{said} at {place}"


@contextlib.contextmanager
def _agent_still_gets_it(step: str):
    """Around what happens between saving a message and giving it to the agent: the phone was told it
    arrived, so nothing here may keep it from the agent (docs/message-delivery.md)."""
    try:
        yield
    except Exception as exc:
        log.error("Lekora: %s failed, the agent gets the message anyway: %s", step, _what_failed(exc))


PROTO_VERSION = 1
AUTH_TIMEOUT_SECONDS = 5.0
HEARTBEAT_SECONDS = 30.0
SENT_REVS_LIMIT = 512
# A chat's messages reach the agent in the order they were sent, but none waits longer than this for the
# one before it (docs/message-delivery.md).
HANDOVER_WAIT = 10.0
# Voice notes sent within this many seconds of each other are matched to Hermes' transcripts in order.
NOTES_TOGETHER = 60.0
# Chat history (docs/chat-history.md)
RECENT_PER_PROFILE = 50   # a phone with no cache gets each agent's newest 50 messages
MAX_CHANGES_REPLAY = 1000  # more changes than this waiting: send the recent ones instead
PAGE_LIMIT = 100           # history.fetch page size cap
# Several chats per agent (docs/multiple-chats.md). The requests whose envelope names a chat (``chat_id``);
# the others are about the agent.
PER_CHAT = ("chat.send", "history.fetch", "chat.read", "prompt.respond", "delegation.stop", "settings.get",
            "settings.set", "settings.action", "model.picker", "status_updates.set", "call.state", "voice.log",
            "voice.timing", "live.audio", "live.engine.get", "live.engine.set", "live.start", "live.stop",
            "live.ask", "live.mute", "voice.settings.get", "voice.settings.set")
# ...of those, the ones taken for a chat that doesn't exist (yet): its first message, what a phone only tells
# us, and what's about the agent's calls.
MAY_BE_NEW = ("chat.send", "call.state", "voice.log", "voice.timing", "live.audio", "live.engine.get",
              "live.engine.set", "live.stop", "live.mute", "voice.settings.get", "voice.settings.set")
NEEDS_YOU = ("approval", "question", "confirm", "login")  # cards a chat waits on
TITLE_WAIT = 10.0          # Hermes may name a chat a moment after its first turn

# (profile_id, text, message_id[, files=[{path, name, mime}]])
Dispatch = Callable[..., Awaitable[None]]
ProfilesProvider = Callable[[], list[dict]]
EndpointsProvider = Callable[[int], list[str]]


def _now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


MAX_INSTANCE_NAME = 40
MAX_USER_NAME = 80


class _OtherChat(str):
    """A frame about a chat beside an agent's main one: only phones that keep several chats get it."""


@dataclass(eq=False)
class _Outgoing:
    text: str
    sent: asyncio.Future
    key: Optional[str] = None
    voice: Optional[tuple[str, str]] = None  # streamed voice (docs/voice.md §4): whose, and of which reply


@dataclass(frozen=True)
class _Call:
    """What a phone said about its hands-free call (call.state)."""
    on: bool
    opus: bool
    profile_id: Optional[str]


@dataclass(eq=False)  # identity hashing: connections live in a set
class _Conn:
    """A phone's connection. Everything for it goes in its own queue, written by its own task: a phone
    that lost its network without a word never holds up the agents or the other phones."""
    ws: ServerConnection
    device_id: Optional[str] = None
    # Highest change number (rev) the replay covered; live messages at or below it aren't sent twice.
    sent_rev: int = 0
    # The change number last sent of each recent message (seq): never an older version after a newer.
    sent_revs: "OrderedDict[int, int]" = field(default_factory=OrderedDict)
    queue: "deque[_Outgoing]" = field(default_factory=deque)
    _unsent: dict[str, _Outgoing] = field(default_factory=dict)  # by key, only those still in the queue
    _wake: asyncio.Event = field(default_factory=asyncio.Event)
    _ended: Optional[ConnectionClosed] = None
    call: Optional[_Call] = None  # None: it never said (an older app)
    multi_chat: bool = False      # it keeps several chats per agent (hello.multi_chat)

    @property
    def authed(self) -> bool:
        return self.device_id is not None

    def push(self, text: str, key: Optional[str] = None, voice: Optional[tuple[str, str]] = None) -> asyncio.Future:
        """Queues ``text`` and returns at once; the result is done when it's written, or fails with
        ConnectionClosed. With a ``key``, it takes the place of an unsent one with the same key: of a reply
        being written, a slow connection only needs the latest version."""
        waiting = self._unsent.get(key) if key else None
        if waiting is not None:
            waiting.text = text
            return waiting.sent
        out = _Outgoing(text, asyncio.get_running_loop().create_future(), key, voice)
        out.sent.add_done_callback(lambda done: done.cancelled() or done.exception())  # nobody has to look
        if self._ended is not None:
            out.sent.set_exception(self._ended)
            return out.sent
        self.queue.append(out)
        if key:
            self._unsent[key] = out
        self._wake.set()
        return out.sent

    def drop_voice(self, profile_id: Optional[str] = None) -> set[str]:
        """Streamed voice still waiting here (of this agent, or any) isn't sent anymore. Of which replies there was
        any."""
        dropped: set[str] = set()
        kept: "deque[_Outgoing]" = deque()
        for out in self.queue:
            if out.voice is not None and profile_id in (None, out.voice[0]):
                out.sent.cancel()
                dropped.add(out.voice[1])
            else:
                kept.append(out)
        self.queue = kept
        return dropped - {""}

    async def write(self) -> None:
        """Sends what's queued, in order, until the connection ends."""
        current: Optional[_Outgoing] = None
        why = ConnectionClosed(1006)
        try:
            while True:
                while self.queue:
                    current = self.queue.popleft()
                    if current.key:
                        self._unsent.pop(current.key, None)
                    await self.ws.send(current.text)
                    if not current.sent.done():
                        current.sent.set_result(None)
                    current = None
                self._wake.clear()
                await self._wake.wait()
        except ConnectionClosed as exc:
            why = exc
        except Exception as exc:
            log.error("Lekora: couldn't write to a phone: %s", _what_failed(exc))
            why = ConnectionClosed(1011, "write failed")
        finally:
            self._ended = why
            for out in ([current] if current else []) + list(self.queue):
                if not out.sent.done():
                    out.sent.set_exception(why)
            self.queue.clear()
            self._unsent.clear()


MCP_REQUESTS = ("mcp.all", "mcp.catalog", "mcp.registry.search", "mcp.add", "mcp.copy", "mcp.enable", "mcp.remove",
                "mcp.test", "mcp.signin.start", "mcp.signin.finish", "mcp.signin.cancel")
VAULT_REQUESTS = ("vault.list", "vault.reveal", "vault.save", "vault.remove", "vault.check.dismiss")
KEYS_REQUESTS = ("keys.list", "keys.check", "keys.set", "keys.share", "keys.remove")
SETUP_REQUESTS = ("setup.status", "setup.providers", "setup.key", "setup.sign_in.start", "setup.sign_in.status",
                  "setup.sign_in.cancel", "setup.address", "setup.models", "setup.choose", "setup.test")
RESTART_REQUESTS = ("hermes.restart", "hermes.restart.status")
PROJECT_REQUESTS = ("projects.list", "projects.get", "projects.create", "projects.update", "projects.delete",
                    "projects.assign", "projects.task", "projects.files.add", "projects.files.remove")


class _Reject(Exception):
    def __init__(self, code: str, reason: str, recoverable: bool, close: bool,
                 msg_id: Optional[str] = None) -> None:
        self.code, self.reason, self.recoverable = code, reason, recoverable
        self.close, self.msg_id = close, msg_id


class Gateway:
    def __init__(
        self,
        store: Store,
        dispatch: Dispatch,
        profiles: ProfilesProvider,
        endpoints: EndpointsProvider = lambda port: [],
        host: str = "0.0.0.0",
        auth_timeout: float = AUTH_TIMEOUT_SECONDS,
        profile_admin: Optional["ProfileAdmin"] = None,
        ssl_context: Optional[Any] = None,
    ) -> None:
        # wss:// when set (always, from LekoraService); plain ws:// only in low-level tests.
        self._ssl = ssl_context
        self.store = store
        # Creates/deletes Hermes profiles (docs/agent-lifecycle.md); None = not offered.
        self._profile_admin = profile_admin
        # Stored files (docs/files.md); set by LekoraService. None = files not offered.
        self.files: Optional[Any] = None
        # Each agent's voice settings and Hermes' voice (docs/voice.md §2); set by LekoraService.
        self.voice: Optional[Any] = None
        self.voice_replies: Optional[Any] = None
        # An agent's tools in Lekora chats (docs/agent-tools.md); set by LekoraService.
        self.tools: Optional[Any] = None
        self.artifacts: Optional[Any] = None   # Artifacts (docs/artifacts.md)
        self.delegations: Optional[Any] = None  # Delegated cards (docs/delegation.md)
        self.groups: Optional[Any] = None       # Groups: group chats (docs/group-chats.md)
        self.analytics: Optional[Any] = None    # Analytics: usage and spend (docs/analytics.md)
        self.skills: Optional[Any] = None       # Skills: each agent's Hermes skills (docs/skills.md)
        self.mcp: Optional[Any] = None          # MCP servers for every agent (docs/mcp.md)
        self.vault: Optional[Any] = None        # each agent's saved logins (docs/vault.md)
        self.vault_checks: Optional[Any] = None  # looks up each saved login's sign-in page (vault_checks.py)
        self.keys: Optional[Any] = None         # each agent's API keys (docs/keys.md)
        self.setup: Optional[Any] = None        # the setup wizard's checks (docs/setup-wizard.md)
        self.restart: Optional[Any] = None      # restarting Hermes from the app (docs/restart.md)
        self.call_model: Optional[Any] = None   # an agent's call model (docs/voice.md §3)
        self.backup_models: Optional[Any] = None   # an agent's backup models (docs/backup-models.md)
        self.live: Optional[Any] = None         # live voice engines for calls (docs/live-calls.md)
        # Who follows an agent's reply as it's written (live calls): profile -> [(text so far, final)].
        self.reply_listeners: dict[str, list] = {}
        self._live_owner: dict[str, Any] = {}   # profile -> the connection whose live call it is
        self._calls: dict[str, _Call] = {}      # device -> what it last said about its hands-free call
        self.name_changed: Optional[Callable[[], None]] = None  # set by the service
        self.groups_changed: Optional[Callable[[], None]] = None  # set by the service
        self.kanban: Optional[Any] = None      # Kanban: Hermes' board (docs/kanban.md)
        self.schedules: Optional[Any] = None   # Schedules: agents' Hermes cron jobs (docs/scheduler.md)
        self.chats: Optional[Any] = None       # ChatSessions: past chats (docs/chats.md)
        self.projects: Optional[Any] = None    # Projects (docs/projects.md)
        # Private chats (docs/private.md): every private.* request and push; None = not offered.
        self.private: Optional[Any] = None
        # Several live chats per agent (docs/multiple-chats.md); set by LekoraService. None: one each.
        self.threads: Optional["ChatRegistry"] = None
        self._working: set[str] = set()   # chats an agent is working in
        self._needed: set[str] = set()    # chats last told to be waiting for the user
        self.title_wait = TITLE_WAIT
        # The voice notes waiting for Hermes' transcript, per chat, oldest first: (seq, when) (docs/voice.md).
        self._awaiting_transcript: dict[str, list[tuple[int, float]]] = {}
        # The last message of each chat still being given to the agent; the next one waits for it.
        self._handing: dict[str, asyncio.Task] = {}
        self._dispatch = dispatch
        self._profiles = profiles
        self._endpoints = endpoints
        self.host = host
        self.auth_timeout = auth_timeout
        self.port: Optional[int] = None
        self._server = None
        self._conns: set[_Conn] = set()
        self._tasks: set[asyncio.Task] = set()
        # Agents being created or deleted right now, and whether a phone that connected meanwhile was told so
        # (it waits for the next profiles.changed to learn how it ended; docs/agent-lifecycle.md).
        self._profile_ops = 0
        self._profile_ops_told = False
        # Approval and question cards (docs/prompts.md); set by LekoraService.
        self.prompts: Optional["Prompts"] = None
        # An agent's slash commands (docs/slash-commands.md); set by LekoraService.
        self.commands_provider: Optional[Callable[[str], list[dict]]] = None
        # Model picker details: catalog, hosts, routing (docs/model-picker.md); set by LekoraService.
        self.models: Optional[Any] = None
        # Per-chat settings (docs/chat-settings.md); set by LekoraService.
        self.settings: Optional[Any] = None

    # ---- lifecycle ---------------------------------------------------------

    async def start(self) -> int:
        """Bind (saved port first, else any free port) and persist the port."""
        saved = self.store.get_persisted_port()
        server = None
        if saved:
            try:
                server = await self._serve(saved)
            except OSError:
                log.warning("Saved port %s is busy; choosing a new one", saved)
        if server is None:
            server = await self._serve(0)
        self._server = server
        self.port = server.sockets[0].getsockname()[1]
        if self.port != saved:
            self.store.set_persisted_port(self.port)
        log.info("Lekora gateway listening on port %s", self.port)
        return self.port

    async def _serve(self, port: int):
        return await serve(
            self._handle, self.host, port,
            ping_interval=HEARTBEAT_SECONDS, ping_timeout=20, ssl=self._ssl,
        )

    async def stop(self) -> None:
        if self._server is not None:
            self._server.close()
            await self._wait_briefly([conn.queue[-1].sent for conn in self._conns if conn.queue], 1.0)
            await self._server.wait_closed()
            self._server = None
        await self._wait_briefly(list(self._handing.values()), 3.0)  # saved, so the agent should get them
        if self.private is not None:
            await self.private.close()
        for t in list(self._tasks):
            t.cancel()

    @staticmethod
    async def _wait_briefly(what: list, seconds: float) -> None:
        if what:
            await asyncio.wait(what, timeout=seconds)

    # ---- envelopes ---------------------------------------------------------

    def _envelope(self, type_: str, data: dict, msg_id: Optional[str] = None,
                  profile_id: Optional[str] = None) -> str:
        env: dict[str, Any] = {
            "v": PROTO_VERSION,
            "id": msg_id or str(uuid.uuid4()),
            "type": type_,
            "instance_id": self.store.instance_id,
            "ts": _now(),
            "data": data,
        }
        if profile_id is not None:
            env.update(wire(profile_id))  # a chat's key: the agent, and which of its chats
        text = json.dumps(env)
        return _OtherChat(text) if "chat_id" in env else text

    async def _send(self, conn: _Conn, text: str) -> None:
        """An answer to this phone; waits until it's written. For all phones: ``_tell_phones``."""
        await conn.push(text)

    def _tell_phones(self, payload: str, but: Optional[_Conn] = None, key: Optional[str] = None) -> None:
        """To every connected phone (``but`` one), without waiting for any of them."""
        other_chat = isinstance(payload, _OtherChat)
        for conn in list(self._conns):
            if conn is not but and conn.authed and self.store.is_device_active(conn.device_id) \
                    and (conn.multi_chat or not other_chat):
                conn.push(payload, key)

    @staticmethod
    def _message_data(seq: int, role: str, text: str, rev: int,
                      client_id: Optional[str] = None, draft_id: Optional[str] = None,
                      at: Optional[str] = None, card: Optional[dict] = None,
                      files: Optional[list] = None, voice: Optional[dict] = None,
                      transcript: Optional[str] = None, spoken: Optional[list] = None,
                      voicing: Optional[str] = None, voice_problem: Optional[str] = None,
                      voice_key: Optional[str] = None, spoken_text: Optional[str] = None,
                      artifact: Optional[dict] = None, about: Optional[dict] = None,
                      review: Optional[list] = None, session: Optional[str] = None,
                      delegation: Optional[dict] = None, speaker: Optional[str] = None,
                      notice: Optional[str] = None, from_app: Optional[str] = None) -> dict:
        data: dict[str, Any] = {"seq": seq, "role": role, "text": text, "rev": rev}
        if from_app:
            data["from_app"] = from_app  # said in another app on this conversation (docs/continuity.md)
        if notice:
            data["notice"] = notice  # one of Hermes' notices, by group (docs/status-updates.md)
        if speaker:
            data["speaker"] = speaker  # who spoke, in a group chat (docs/group-chats.md)
        if delegation:
            data["delegation"] = delegation  # a Delegated card: the delegation tree (docs/delegation.md)
        if session:
            data["session"] = session  # the Hermes conversation it belongs to (docs/chats.md)
        if review:
            data["review"] = review  # comments on an artifact's lines
        if artifact:
            data["artifact"] = artifact  # an artifact made or changed: a card (docs/artifacts.md)
        if about:
            data["about"] = about  # the user's request is about this artifact
        if files:
            data["files"] = files  # photos and files with the message (docs/files.md)
        if voice:
            data["voice"] = voice  # a voice note: {duration, waveform} (docs/voice.md)
        if transcript:
            data["transcript"] = transcript  # what Hermes heard
        if spoken:
            data["spoken"] = spoken  # voice mode: the reply in the agent's Hermes voice, in parts
        if voicing:
            data["voicing"] = voicing  # voice mode: a voice note (tts | personality), from the first word
        if voice_problem:
            data["voice_problem"] = voice_problem
        if voice_key:
            data["voice_key"] = voice_key
        if spoken_text:
            data["spoken_text"] = spoken_text
        if card:
            data["card"] = card  # an approval or question card (docs/prompts.md)
        if at:
            data["at"] = at  # when it was saved (UTC, ISO 8601): the phone shows times
        if client_id:
            data["client_id"] = client_id  # the chat.send id: the sender matches its own bubble
        if draft_id:
            data["draft_id"] = draft_id  # replaces the phone's live bubble with this message
        return data

    def _event_json(self, ev) -> str:
        return self._envelope("chat.message", self._message_data(
            ev.seq, ev.payload.get("role", "assistant"), ev.payload.get("text", ""), ev.rev,
            ev.payload.get("client_id"), at=ev.created_at, card=ev.payload.get("card"),
            files=ev.payload.get("files"), voice=ev.payload.get("voice"),
            transcript=ev.payload.get("transcript"), spoken=ev.payload.get("spoken"),
            voicing=ev.payload.get("voicing"), voice_problem=ev.payload.get("voice_problem"),
            voice_key=ev.payload.get("voice_key"), spoken_text=ev.payload.get("spoken_text"),
            artifact=ev.payload.get("artifact"), about=ev.payload.get("about"),
            review=ev.payload.get("review"), session=self._session_of(ev),
            delegation=ev.payload.get("delegation"), speaker=ev.payload.get("speaker"),
            notice=ev.payload.get("notice"), from_app=ev.payload.get("from_app")),
            profile_id=ev.chat)

    # ---- publishing (agent -> phones) --------------------------------------

    def _phone(self, chat_id: str) -> tuple[str, Optional[str]]:
        """The phone's chat for a Hermes chat, and who spoke: a member's chat of a group is the
        group's chat, spoken by that member (docs/group-chats.md). A chat that was since removed (a scheduled job
        or background result can outlive it) is its agent's main chat, so it's never made again. Anything else
        is itself."""
        chat, speaker = self.groups.phone(chat_id) if self.groups is not None else (chat_id, None)
        if speaker is None and self._removed(chat):
            chat = agent_of(chat)
        return chat, speaker

    def _removed(self, chat_key: str) -> bool:
        """An extra chat that isn't there (any more)."""
        return self.threads is not None and is_extra(chat_key) and not self.threads.is_known(chat_key)

    def phone_key(self, chat_id: str) -> str:
        return self._phone(chat_id)[0]

    def _said(self, payload: dict, speaker: Optional[str]) -> dict:
        if speaker:
            payload["speaker"] = speaker
        return payload

    async def publish_message(self, profile_id: str, text: str,
                              role: str = "assistant", draft_id: Optional[str] = None,
                              notice: Optional[str] = None) -> int:
        """Record a message as an event and push it to every connected phone. ``notice``: one of
        Hermes' notices (role "system"), by group (docs/status-updates.md)."""
        chat, speaker = self._phone(profile_id)
        if speaker is not None:
            return await self._publish_group_message(profile_id, chat, speaker, text, role, draft_id, notice)
        profile_id = chat  # the main chat, for a removed one
        payload: dict[str, Any] = {"role": role, "text": text}
        if notice:
            payload["notice"] = notice
        key = draft_id
        if role == "assistant" and self.voice_replies is not None and text.strip():
            # Voice mode: decided before it's saved, so it never shows as text first.
            key = draft_id or f"reply-{uuid.uuid4().hex[:12]}"
            try:
                style = await self.voice_replies.begin(profile_id, key)
            except Exception:
                log.exception("Lekora: voice reply failed")
                style = None
            if style:
                payload["voicing"] = style
                if key != draft_id:
                    payload["voice_key"] = key  # the id its spoken parts arrive under
        seq = self.store.append_event(profile_id, "chat.message", payload)
        await self._broadcast(self.store.get_event(seq), draft_id=draft_id)
        if role == "assistant" and self.voice_replies is not None and key is not None:
            await self._follow_reply(profile_id, key, text, True, seq)
        if role == "assistant":
            self._tell_listeners(profile_id, text, True)
        return seq

    def _tell_listeners(self, profile_id: str, text: str, final: bool) -> None:
        for listener in list(self.reply_listeners.get(profile_id, [])):
            try:
                listener(text, final)
            except Exception:
                log.debug("Lekora: a reply listener failed", exc_info=True)

    async def _publish_group_message(self, member_chat: str, chat: str, speaker: str, text: str,
                                     role: str, draft_id: Optional[str], notice: Optional[str] = None) -> int:
        """A member's message in a group (docs/group-chats.md): ``(pass)`` is never shown; a reply
        that @mentions members brings them in."""
        from .groups import is_pass
        if role == "assistant" and is_pass(text):
            if draft_id:  # never shown (drafts wait until they can't be a pass), but tidy up anyway
                await self._broadcast_ephemeral(self._envelope(
                    "chat.draft", {"draft_id": draft_id, "text": "", "discard": True, "speaker": speaker},
                    profile_id=chat))
            return 0
        payload: dict[str, Any] = {"role": role, "text": text, "speaker": speaker}
        if notice:
            payload["notice"] = notice
        seq = self.store.append_event(chat, "chat.message", payload)
        await self._broadcast(self.store.get_event(seq), draft_id=draft_id)
        if role == "assistant" and self.groups is not None:
            self._spawn(self.groups.agent_said(member_chat, seq, text))
        return seq

    async def _follow_reply(self, profile_id: str, key: str, text: str, final: bool, seq: Optional[int] = None) -> None:
        """Voice mode (docs/voice.md §2): never let speech trouble stop a reply."""
        try:
            await self.voice_replies.reply_text(profile_id, key, text, final, seq)
        except Exception:
            log.exception("Lekora: voice reply failed")

    async def publish_voice_segment(self, profile_id: str, key: str, index: int, file: dict,
                                    script: Optional[str] = None, inline: Optional[Path] = None) -> None:
        """A spoken part of a reply in voice mode, for phones to play at once (not stored:
        the saved message gets them all as ``spoken``). ``script``: the words it says, when
        they differ from the reply's text (personality voice)."""
        data: dict[str, Any] = {"message_id": key, "index": index, "file": file}
        if script:
            data["script"] = script
        if inline is not None:
            # A small part comes with the segment, so the phone can play it without fetching.
            from .voice_replies import INLINE_AUDIO_BYTES
            try:
                if inline.stat().st_size <= INLINE_AUDIO_BYTES:
                    data["data"] = base64.b64encode(await asyncio.to_thread(inline.read_bytes)).decode("ascii")
            except OSError:
                pass
        await self._broadcast_ephemeral(self._envelope("voice.segment", data, profile_id=profile_id))

    @staticmethod
    def _voice_form(conn: _Conn, profile_id: str) -> Optional[str]:
        """How this phone takes the sound of this agent's replies as it's made (docs/voice.md §4): "opus",
        "pcm", or None (it isn't in a call with this agent, so it would be of no use)."""
        if conn.call is None:
            return "pcm"  # an app from before call.state
        if not conn.call.on or conn.call.profile_id not in (None, profile_id):
            return None
        return "opus" if conn.call.opus else "pcm"

    def _voice_phones(self, profile_id: str, form: str) -> list[_Conn]:
        other_chat = is_extra(profile_id)
        return [conn for conn in self._conns if conn.authed and self._voice_form(conn, profile_id) == form
                and (conn.multi_chat or not other_chat) and self.store.is_device_active(conn.device_id)]

    def voice_wanted(self, profile_id: str, form: str) -> bool:
        return bool(self._voice_phones(profile_id, form))

    async def publish_voice_stream(self, profile_id: str, key: str, index: int, number: int, rate: int,
                                   sound: bytes, last: bool = False, text: Optional[str] = None,
                                   to: str = "pcm", codec: Optional[str] = None, skip: int = 0) -> bool:
        """Direct voice (docs/voice.md §4): sound for part ``index`` of a reply as it's made, for phones in
        a hands-free call to play at once. ``to``: the phones that take this form (``_voice_form``).
        ``sound`` is 16-bit mono PCM at ``rate``, or with ``codec`` "opus" its packets (voice_codec.framed).
        Whether any phone was there for it."""
        phones = self._voice_phones(profile_id, to)
        if not phones:
            return False
        data: dict[str, Any] = {"message_id": key, "index": index, "chunk": number, "rate": rate,
                                "data": base64.b64encode(sound).decode("ascii")}
        if codec:
            data["codec"] = codec
        if skip:
            data["skip"] = skip
        if last:
            data["last"] = True
        if text:
            data["text"] = text  # the words of this part: the phone knows what was heard (docs/voice.md §3)
        payload = self._envelope("voice.stream", data, profile_id=profile_id)
        for conn in phones:
            conn.push(payload, voice=(profile_id, key))
        return True

    async def publish_voice_end(self, profile_id: str, key: str, parts: int) -> None:
        """All of a reply's sound was sent: phones in the call play whatever they still hold."""
        payload = self._envelope("voice.stream", {"message_id": key, "index": parts, "chunk": 0, "rate": 24000,
                                                  "data": "", "end": True}, profile_id=profile_id)
        for form in ("opus", "pcm"):
            for conn in self._voice_phones(profile_id, form):
                if conn.call is not None:  # an older app doesn't know it
                    conn.push(payload, voice=(profile_id, ""))  # (no sound is lost with it)

    def drop_voice_stream(self, profile_id: str, speaking: Optional[_Conn] = None) -> set[str]:
        """You talked over this agent: its sound still waiting for a slow connection isn't sent, to any phone.
        Of which replies the phone you're talking on (``speaking``) missed some that way."""
        dropped = {conn: conn.drop_voice(profile_id) for conn in self._conns}
        return dropped.get(speaking, set()) if speaking is not None else set().union(*dropped.values())

    def _call_state(self, conn: _Conn, profile_id: Any, data: dict) -> None:
        """A phone's hands-free call started or ended (call.state; again after each connect)."""
        codecs = data.get("codecs")
        conn.call = _Call(on=data.get("on") is True, opus=isinstance(codecs, list) and "opus" in codecs,
                          profile_id=profile_id if isinstance(profile_id, str) else None)
        assert conn.device_id is not None
        self._calls[conn.device_id] = conn.call
        if not conn.call.on:
            conn.drop_voice()
        elif conn.call.opus:
            from .voice_codec import available
            self._spawn(available())  # looked into now, not when the first words are waiting

    async def publish_voice_reply(self, profile_id: str, key: str, style: str, problem: Optional[str] = None,
                                  streaming: bool = False) -> None:
        """Voice mode: this reply is (being made into) a voice note; or why its audio can't play."""
        data: dict[str, Any] = {"message_id": key, "style": style}
        if problem:
            data["problem"] = problem
        if streaming:
            data["streaming"] = True  # its sound also comes as voice.stream (docs/voice.md §4)
        await self._broadcast_ephemeral(self._envelope("voice.reply", data, profile_id=profile_id))

    async def attach_spoken(self, seq: int, parts: list[dict], style: str = "tts",
                            problem: Optional[str] = None, spoken_text: Optional[str] = None) -> None:
        """Voice mode: the saved reply becomes a voice note (its text stays as the transcript)."""
        event = self.store.get_event(seq)
        if event is None:
            return
        payload = dict(event.payload, spoken=parts, voicing=style)
        if problem:
            payload["voice_problem"] = problem
        if spoken_text:
            payload["spoken_text"] = spoken_text  # personality voice: what you hear (the text is what was written)
        updated = self.store.update_event_payload(seq, payload)
        if updated is not None:
            await self._broadcast(updated)

    async def publish_card(self, profile_id: str, role: str, text: str, card: dict) -> int:
        """Save an approval or question card as a chat message and send it to every phone."""
        chat, speaker = self._phone(profile_id)
        seq = self.store.append_event(chat, "chat.message", self._said({"role": role, "text": text, "card": card}, speaker))
        await self._broadcast(self.store.get_event(seq))
        self._needs_changed(chat)
        return seq

    async def update_card(self, seq: int, card: dict, text: Optional[str] = None) -> None:
        """A card's new state (answered, timed out…): saved with a new change number, resent."""
        event = self.store.get_event(seq)
        if event is None:
            return
        payload = dict(event.payload, card=card)
        if text is not None:
            payload["text"] = text
        updated = self.store.update_event_payload(seq, payload)
        if updated is not None:
            await self._broadcast(updated)
            self._needs_changed(updated.chat)

    async def publish_helpers(self, profile_id: str, text: str, delegation: dict) -> int:
        """A Delegated card (docs/delegation.md), saved as a chat message and sent to every phone."""
        chat, speaker = self._phone(profile_id)
        seq = self.store.append_event(chat, "chat.message",
                                      self._said({"role": "delegation", "text": text, "delegation": delegation}, speaker))
        await self._broadcast(self.store.get_event(seq))
        return seq

    async def update_helpers(self, seq: int, text: str, delegation: dict) -> None:
        """The tree's new state: saved with a new change number, resent."""
        event = self.store.get_event(seq)
        if event is None:
            return
        updated = self.store.update_event_payload(seq, dict(event.payload, text=text, delegation=delegation))
        if updated is not None:
            await self._broadcast(updated)

    async def update_message(self, seq: int, text: str) -> bool:
        """Change a saved message (Hermes corrected it after it was sealed). Phones receive
        it again with the same seq and replace the text; replays carry the new text."""
        event = self.store.update_event_text(seq, text)
        if event is None:
            return False
        await self._broadcast(event)  # a new change number, so it's never skipped
        return True

    async def publish_draft(self, profile_id: str, draft_id: str, text: str) -> None:
        """Live text of a reply being written (full text so far). Not stored or replayed."""
        chat, speaker = self._phone(profile_id)
        if speaker is not None:
            from .groups import may_be_pass
            if may_be_pass(text):
                return  # perhaps a (pass): shown once it can't be
            await self._broadcast_ephemeral(self._envelope(
                "chat.draft", {"draft_id": draft_id, "text": text, "speaker": speaker}, profile_id=chat))
            return
        profile_id = chat  # the main chat, for a removed one
        if text and self.voice_replies is not None:
            # Voice or text is decided before phones see the first words, so a phone never
            # starts reading a voice reply with the iPhone voice (owner, 2026-11-13: both at once).
            try:
                await self.voice_replies.begin(profile_id, draft_id)
            except Exception:
                log.exception("Lekora: voice reply failed")
        await self._broadcast_ephemeral(self._envelope(
            "chat.draft", {"draft_id": draft_id, "text": text}, profile_id=profile_id), key=f"draft {draft_id}")
        if text and self.voice_replies is not None:
            await self._follow_reply(profile_id, draft_id, text, False)
        if text:
            self._tell_listeners(profile_id, text, False)

    async def publish_typing(self, profile_id: str, active: bool, status: Optional[str] = None) -> None:
        """Whether an agent is working, and on what. Not stored or replayed."""
        if self.projects is not None:
            self.projects.typing(profile_id, active)  # "2 working" (docs/projects.md)
        data: dict[str, Any] = {"active": active}
        if active and status:
            data["status"] = status
        if self._removed(profile_id):
            return  # nothing to save, and it mustn't switch the main chat's own "working" off
        chat, speaker = self._phone(profile_id)
        if speaker:
            data["speaker"] = speaker
        await self._broadcast_ephemeral(self._envelope("chat.typing", data, profile_id=chat))
        if not speaker and active != (chat in self._working):
            (self._working.add if active else self._working.discard)(chat)
            if self.threads is not None and self._several_phones():
                self._spawn(self.publish_chat_updated(chat))
                if not active:
                    self._spawn(self._look_again(chat))

    async def _broadcast_ephemeral(self, payload: str, key: Optional[str] = None) -> None:
        self._tell_phones(payload, key=key)

    async def _broadcast(self, ev, draft_id: Optional[str] = None) -> None:
        if ev is None:
            return
        payload = self._envelope("chat.message", self._message_data(
            ev.seq, ev.payload.get("role", "assistant"), ev.payload.get("text", ""), ev.rev,
            ev.payload.get("client_id"), draft_id, at=ev.created_at, card=ev.payload.get("card"),
            files=ev.payload.get("files"), voice=ev.payload.get("voice"),
            transcript=ev.payload.get("transcript"), spoken=ev.payload.get("spoken"),
            voicing=ev.payload.get("voicing"), voice_problem=ev.payload.get("voice_problem"),
            voice_key=ev.payload.get("voice_key"), spoken_text=ev.payload.get("spoken_text"),
            artifact=ev.payload.get("artifact"), about=ev.payload.get("about"),
            review=ev.payload.get("review"), session=self._session_of(ev),
            delegation=ev.payload.get("delegation"), speaker=ev.payload.get("speaker"),
            notice=ev.payload.get("notice"), from_app=ev.payload.get("from_app")),
            profile_id=ev.chat)
        # Queued in the order they were saved, and nothing here waits for a phone.
        for conn in list(self._conns):
            if not conn.authed:
                continue
            if not self.store.is_device_active(conn.device_id):
                # Revoked from the CLI while connected: send nothing more, drop it.
                self._spawn(conn.ws.close(1008, "AUTH_FAILED"))
                continue
            if isinstance(payload, _OtherChat) and not conn.multi_chat:
                continue  # an app that keeps one chat per agent
            if ev.rev <= max(conn.sent_rev, conn.sent_revs.get(ev.seq, 0)):
                continue  # already delivered, by the replay or as a newer version
            conn.push(payload)
            conn.sent_revs[ev.seq] = ev.rev
            conn.sent_revs.move_to_end(ev.seq)
            while len(conn.sent_revs) > SENT_REVS_LIMIT:
                conn.sent_revs.popitem(last=False)

    # ---- connection handling -----------------------------------------------

    async def _handle(self, ws: ServerConnection) -> None:
        conn = _Conn(ws)
        self._conns.add(conn)
        writing = asyncio.create_task(conn.write())
        deadline = time.monotonic() + self.auth_timeout
        try:
            while True:
                if conn.authed:
                    raw = await ws.recv()
                else:
                    remaining = deadline - time.monotonic()
                    try:
                        raw = await asyncio.wait_for(ws.recv(), max(remaining, 0))
                    except asyncio.TimeoutError:
                        await ws.close(1008, "authentication timeout")
                        return
                try:
                    await self._process(conn, raw)
                except _Reject as r:
                    await self._send(conn, self._envelope(
                        "error",
                        {"code": r.code, "reason": r.reason, "recoverable": r.recoverable},
                        msg_id=r.msg_id))
                    if r.close:
                        await ws.close(1008, r.code)
                        return
        except ConnectionClosed:
            pass
        finally:
            self._conns.discard(conn)
            writing.cancel()
            if self.private is not None:
                self.private.disconnect(conn)  # locked again; a reply being written is still saved
            for profile_id, owner in list(self._live_owner.items()):
                if owner is conn:  # the phone went away mid-call: end its live call
                    self._spawn(self._live_end(profile_id))

    async def _process(self, conn: _Conn, raw: Any) -> None:
        if isinstance(raw, bytes):
            raise _Reject("INVALID_MESSAGE", "Binary frames are not supported",
                          True, not conn.authed)
        try:
            env = json.loads(raw)
            type_, msg_id, data = env["type"], env.get("id"), env.get("data") or {}
            if not isinstance(type_, str) or not isinstance(data, dict):
                raise ValueError
        except (ValueError, KeyError, TypeError):
            raise _Reject("INVALID_MESSAGE", "Malformed message", True, not conn.authed)

        if env.get("v", PROTO_VERSION) != PROTO_VERSION:
            raise _Reject("INCOMPATIBLE_VERSION", "Unsupported protocol version",
                          False, True, msg_id)
        if env.get("instance_id") != self.store.instance_id:
            raise _Reject("INVALID_MESSAGE", "instance_id does not match this host",
                          False, True, msg_id)

        if conn.authed and type_ not in ("pair.request", "hello", "device.unpair") \
                and self.store.is_device_active(conn.device_id):
            # From here on, "profile_id" of a request about a chat is that chat's key.
            env["profile_id"] = self._addressed(conn, msg_id, type_, env.get("profile_id"), env.get("chat_id"))

        if type_ == "pair.request":
            await self._pair(conn, msg_id, data)
        elif type_ == "hello":
            await self._hello(conn, msg_id, data)
        elif type_ == "device.unpair":
            await self._unpair(conn, msg_id, data)
        elif not conn.authed:
            raise _Reject("AUTH_FAILED", "Authenticate with pair.request or hello first",
                          False, True, msg_id)
        elif not self.store.is_device_active(conn.device_id):
            # Revoked (e.g. `hermes lekora devices --revoke`) while this socket was open.
            raise _Reject("AUTH_FAILED", "This device was removed from the host; pair again",
                          False, True, msg_id)
        elif type_.startswith("private."):
            await self._private_request(conn, msg_id, type_, data)
        elif type_ == "chat.send":
            await self._chat_send(conn, msg_id, env.get("profile_id"), data)
        elif type_ == "history.fetch":
            await self._history_fetch(conn, msg_id, env.get("profile_id"), data)
        elif type_ == "chat.read":
            await self._chat_read(conn, env.get("profile_id"), data)
        elif type_ == "status_updates.set":
            await self._status_updates_set(conn, msg_id, env.get("profile_id"), data)
        elif type_ in ("settings.get", "settings.set", "settings.action"):
            await self._settings_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in ("models.catalog", "models.hosts", "models.routing.set"):
            await self._models_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ == "commands.list":
            await self._commands_list(conn, msg_id, env.get("profile_id"))
        elif type_ in ("file.upload.begin", "file.upload.chunk", "file.upload.end", "file.read", "files.usage"):
            await self._file_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in ("chats.list", "chat.history", "chat.resume", "chats.overview", "chats.search", "chat.delete",
                       "chat.rename", "chat.open"):
            await self._chats_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in PROJECT_REQUESTS:
            await self._projects_request(conn, msg_id, type_, data)
        elif type_ == "continuity.allow":
            await self._continuity_allow(conn, msg_id)
        elif type_ in ("artifacts.list", "artifact.get", "artifact.save", "artifact.state.save"):
            await self._artifact_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_.startswith("schedule"):
            await self._schedules_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_.startswith("kanban."):
            await self._kanban_request(conn, msg_id, type_, data)
        elif type_ in ("agent.tools.get", "agent.tools.set"):
            await self._tools_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in ("models.backups.get", "models.backups.set"):
            await self._backup_models_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in ("voice.call_model.get", "voice.call_model.set"):
            await self._call_model_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in ("voice.settings.get", "voice.settings.set", "voice.speak",
                       "voice.direct.get", "voice.direct.set", "voice.direct.test"):
            await self._voice_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ == "instance.rename":
            await self._instance_rename(conn, msg_id, data)
        elif type_ == "user.name.set":
            await self._user_name_set(conn, msg_id, data)
        elif type_ == "live.audio":
            # A live call's microphone sound (docs/live-calls.md): no reply, never stored.
            if self.live is not None and isinstance(env.get("profile_id"), str):
                await self.live.audio(env["profile_id"], data.get("data"))
        elif type_ in ("live.engine.get", "live.engine.set", "live.start", "live.stop", "live.ask", "live.mute"):
            await self._live_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ == "call.state":
            self._call_state(conn, env.get("profile_id"), data)
        elif type_ == "voice.log":
            # A hands-free call's diagnostics from the phone (never what was said).
            line = " ".join(str(data.get("line") or "").split())[:300]
            if line:
                log.info("Lekora phone call (%s): %s", env.get("profile_id"), line)
        elif type_ == "voice.timing":
            if self.voice_replies is not None:
                self.voice_replies.phone_timing(env.get("profile_id"), data)
        elif type_ in ("groups.list", "group.create", "group.update", "group.delete", "group.start", "group.details"):
            await self._groups_request(conn, msg_id, type_, data)
        elif type_ in ("skills.list", "skills.all", "skill.copy", "skill.get", "skill.enable", "skills.search",
                       "skill.scan", "skill.install", "skill.remove", "skill.draft", "skill.save"):
            await self._skills_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in MCP_REQUESTS:
            await self._mcp_request(conn, msg_id, type_, env.get("profile_id"), data)
        elif type_ in VAULT_REQUESTS:
            await self._vault_request(conn, msg_id, type_, data)
        elif type_ == "keys.check":
            # May ask the model: in the background, so this phone's other messages keep flowing.
            self._spawn(self._keys_check(conn, msg_id, data))
        elif type_ in KEYS_REQUESTS:
            await self._keys_request(conn, msg_id, type_, data)
        elif type_ in SETUP_REQUESTS:
            # Asks providers and agents' models: in the background, so this phone's other messages keep flowing.
            self._spawn(self._setup_request(conn, msg_id, type_, data))
        elif type_ in RESTART_REQUESTS:
            self._restart_request(conn, msg_id, type_, data)
        elif type_ == "analytics.get":
            await self._analytics_request(conn, msg_id, data)
        elif type_ == "delegation.stop":
            await self._delegation_stop(conn, msg_id, env.get("profile_id"), data)
        elif type_ == "prompt.respond":
            if data.get("model") is not None or data.get("cancel") is True or data.get("password") is not None:
                # Switching a model waits for Hermes (up to half a minute), and so may saving a login: in the
                # background, so this phone's messages and approvals keep flowing. Prompts keeps a chat's
                # switches in order.
                self._spawn(self._prompt_respond_later(conn, msg_id, env.get("profile_id"), data))
            else:
                await self._prompt_respond(conn, msg_id, env.get("profile_id"), data)
        elif type_ == "model.picker":
            await self._model_picker(conn, msg_id, env.get("profile_id"))
        elif type_ in ("profile.create", "profile.delete"):
            if self._profile_admin is None:
                raise _Reject("PROFILE_ADMIN_UNAVAILABLE",
                              "Agents can't be added or deleted from the phone on this host",
                              True, False, msg_id)
            # Runs in the background: cloning or backing up a profile takes seconds, and
            # this connection must keep reading (pings, other messages) meanwhile.
            self._spawn(self._profile_op(conn, msg_id, type_, data))
        else:
            raise _Reject("INVALID_MESSAGE", f"Unknown message type: {type_}",
                          True, False, msg_id)

    # ---- handlers ----------------------------------------------------------

    async def _private_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        """Everything private goes to private_gateway.py and nowhere else: it answers, and never raises."""
        if self.private is None:
            raise _Reject("PRIVATE_UNAVAILABLE", "Private chats aren't available on this Hermes instance",
                          True, False, msg_id)
        request = self.private.handle(conn, conn.device_id, type_, msg_id, data)
        if type_.startswith(("private.call.", "private.card.")):
            self._spawn(request)  # may wait for the calling service; this phone's other requests keep flowing
        else:
            await request

    async def _pair(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        versions = data.get("supported_proto_versions") or []
        if PROTO_VERSION not in versions:
            raise _Reject("INCOMPATIBLE_VERSION",
                          "This host speaks protocol version 1", False, True, msg_id)
        token = data.get("pairing_token")
        if not isinstance(token, str):
            raise _Reject("TOKEN_INVALID", "Missing pairing token", False, True, msg_id)
        peer = conn.ws.remote_address
        try:
            self.store.consume_invite(token, client_ip=peer[0] if peer else None)
        except TokenExpired:
            raise _Reject("TOKEN_EXPIRED", "Pairing code expired; create a new one",
                          False, True, msg_id)
        except TokenInvalid:
            raise _Reject("TOKEN_INVALID", "Pairing code is invalid or already used",
                          False, True, msg_id)
        device_id, device_token = self.store.register_device(
            str(data.get("device_name", "")), str(data.get("client_version", "")))
        conn.device_id = device_id
        if self.private is not None:
            try:  # a phone just paired from the computer may replace a forgotten private PIN
                await asyncio.to_thread(self.private.paired, device_id)
            except Exception as exc:
                log.warning("Lekora: couldn't note a new pairing for Private (%s)", type(exc).__name__)
        await self._send(conn, self._envelope("pair.response", {
            "status": "ok",
            "proto_version": PROTO_VERSION,
            "device_id": device_id,
            "device_token": device_token,
            "instance_name": self.store.get_instance_name(),
            "endpoints": self._endpoints(self.port or 0),
        }, msg_id=msg_id))

    async def _unpair(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        """The app's "Forget Host": revoke this device, then close its sockets.

        Carries its own credentials (like ``hello``) so the app can send it on a fresh
        socket without a replay, whether or not it is currently connected."""
        device_id, token = data.get("device_id"), data.get("device_token")
        if not (isinstance(device_id, str) and isinstance(token, str)
                and self.store.verify_device_token(device_id, token)):
            raise _Reject("AUTH_FAILED", "Invalid or revoked device token",
                          False, True, msg_id)
        self.store.revoke_device(device_id)
        await self._send(conn, self._envelope(
            "device.unpair.ack", {"status": "ok", "device_id": device_id}, msg_id=msg_id))
        for other in list(self._conns):
            if other is not conn and other.device_id == device_id:
                try:
                    await other.ws.close(1000, "device unpaired")
                except ConnectionClosed:
                    pass
        await conn.ws.close(1000, "device unpaired")

    async def _current_endpoints(self) -> list:
        """The addresses phones can reach this instance on, looked up at most once a minute."""
        at, cached = getattr(self, "_endpoints_cache", (0.0, []))
        if time.monotonic() - at < 60:
            return cached
        try:
            found = await asyncio.to_thread(self._endpoints, self.port or 0)
        except Exception:
            log.debug("Lekora: couldn't list this instance's addresses", exc_info=True)
            found = cached
        self._endpoints_cache = (time.monotonic(), list(found or []))
        return self._endpoints_cache[1]

    async def _hello(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        if data.get("proto_version", PROTO_VERSION) != PROTO_VERSION:
            raise _Reject("INCOMPATIBLE_VERSION",
                          "This host speaks protocol version 1", False, True, msg_id)
        device_id, token = data.get("device_id"), data.get("device_token")
        if not (isinstance(device_id, str) and isinstance(token, str)
                and self.store.verify_device_token(device_id, token)):
            raise _Reject("AUTH_FAILED", "Invalid or revoked device token",
                          False, True, msg_id)
        def number(key: str) -> Optional[int]:
            try:
                return max(int(data[key]), 0) if key in data else None
            except (TypeError, ValueError):
                return 0
        last_seq, since_rev = number("last_seq") or 0, number("since_rev")
        # The instance's addresses as they are now (home network, Tailscale): the phone keeps them, so a new
        # address never needs pairing again (owner, 2026-11-22).
        current = await self._current_endpoints()
        several = data.get("multi_chat") is True and self.threads is not None
        # Looked up before the phone gets live messages, which must come after the reply to its hello.
        described = await self._describe(self._listed_chats(self._profiles())) if several else {}
        private = await asyncio.to_thread(self.private.hello, device_id) if self.private is not None else None
        conn.device_id, conn.multi_chat = device_id, several
        # Back in the middle of a call: the voice goes on in its form until the phone says otherwise.
        conn.call = self._calls.get(device_id)
        profiles = self._profiles()
        ack: dict[str, Any] = {
            "status": "ok",
            "current_seq": self.store.current_seq(),
            "instance_name": self.store.get_instance_name(),
            "user_name": self.store.get_user_name(),
            "profiles": profiles,
            # Lekora may continue chats from other apps (docs/continuity.md): the owner allowed it.
            "continuity_allowed": self.continuity_allowed(),
        }
        if self.vault is not None:
            ack["vault"] = True  # this Hermes has a credential vault (docs/vault.md)
        if self.keys is not None:
            ack["keys"] = True   # this Hermes has a key writer Lekora can use (docs/keys.md)
        if self.setup is not None:
            ack["setup"] = True  # it can choose and test each agent's AI model (docs/setup-wizard.md)
        if private is not None:
            ack["private"] = private  # private projects (docs/private.md); absent: not offered
        if self.restart is not None:
            ack.update(self.restart.hello())  # it can be restarted from here, and which run this is (docs/restart.md)
        # No await between reading the store and choosing what to send, so nothing saved
        # meanwhile can slip between the replay and the live messages.
        rev_now = self.store.current_rev()
        if since_rev is None:  # an app from before chat history: everything after last_seq
            replay = [e for e in self.store.fetch_events_since(last_seq, all_chats=several)
                      if e.event_type == "chat.message"]
        else:
            replay = []
            if since_rev > 0:
                replay = self.store.messages_changed_since(since_rev, MAX_CHANGES_REPLAY + 1, all_chats=several)
            # Behind a removal: only the recent messages make the phone drop what it saved.
            if since_rev > 0 and since_rev >= self.store.removed_at_rev() and len(replay) <= MAX_CHANGES_REPLAY:
                ack["replay"] = "changes"
            else:
                ack["replay"] = "recent"
                replay = self.store.recent_messages(RECENT_PER_PROFILE, all_chats=several)
            ack["rev"] = rev_now
            # Every message id is remembered for good, so the phone may send one again after a lost
            # connection; and "replay.done" follows the messages below (docs/message-delivery.md).
            ack["resend_safe"] = True
            ack["message_times"] = True  # messages carry "at" (docs/agents-home.md)
            ack["read"] = {p["profile_id"]: self.store.read_marker(p["profile_id"]) for p in profiles}
            if self.groups is not None:
                for group in self.groups.list():
                    key = self.groups.key(group["group_id"])
                    ack["read"][key] = self.store.read_marker(key)
        listed: dict[str, None] = {}
        if several:  # the live chats: each agent's, and any other the replay has messages of
            offered = {p["profile_id"] for p in profiles}
            listed = dict.fromkeys(self._listed_chats(profiles))
            listed.update(dict.fromkeys(e.chat for e in replay if is_extra(e.chat) and e.profile_id in offered))
            needing = self._needing()
            self._needed |= needing
            ack["chats"] = [self._live_chat(key, described.get(key) or {}, needing) for key in listed]
        if since_rev is not None:
            # Each chat's Status Updates setting (docs/status-updates.md): the phone filters notices by it.
            from . import status_updates
            ack["status_updates"] = status_updates.for_chats(
                self.store, [*ack["read"], *(key for key in listed if is_extra(key))])
        if current:
            ack["endpoints"] = current
        # The agents as they are now (reading the addresses may have taken a moment), and whether one is being
        # created or deleted: then the list is about to change.
        ack["profiles"], ack["profile_op_running"] = self._profiles(), self._profile_ops > 0
        self._profile_ops_told = self._profile_ops_told or ack["profile_op_running"]
        # Queued in one go, so live messages come after the replay.
        conn.sent_rev = max([rev_now] + [e.rev for e in replay])
        last = conn.push(self._envelope("hello.ack", ack, msg_id=msg_id))
        for ev in replay:
            last = conn.push(self._event_json(ev))
        if since_rev is not None:
            last = conn.push(self._envelope("replay.done", {"rev": conn.sent_rev}, msg_id=msg_id))
        await last

    async def _already_received(self, conn: _Conn, client_id: Optional[str]) -> bool:
        """A message sent again after a lost connection (docs/message-delivery.md): the agent doesn't get
        it twice; the phone that asked gets the saved one, which tells it that it arrived."""
        seq = self.store.received_seq(str(client_id)) if client_id else None
        if seq is None:
            return False
        saved = self.store.get_event(seq)
        await self._send(conn, self._event_json(saved) if saved is not None else
                         self._envelope("chat.received", {"client_id": client_id}, msg_id=client_id))
        return True

    async def _chat_send(self, conn: _Conn, msg_id: Optional[str],
                         profile_id: Any, data: dict) -> None:
        try:
            if await self._already_received(conn, msg_id):
                return
            profile_id = self._known_profile(profile_id, msg_id)
            group = self.groups.group_for_key(profile_id) if self.groups is not None else None
            if group is not None and data.get("voice"):
                raise _Reject("UNAVAILABLE", "Voice notes aren't available in group chats yet", True, False, msg_id)
            text = data.get("text")
            from .artifacts import clean_review
            review = clean_review(data.get("review")) if isinstance(data.get("about"), dict) else None
            if text is None and (data.get("files") or review):
                text = ""
            file_ids = data.get("files") or []
            if not isinstance(text, str) or (not text.strip() and not file_ids and not review):
                raise _Reject("INVALID_MESSAGE", "chat.send needs non-empty text",
                              True, False, msg_id)
            files: list[dict] = []
            if file_ids:  # may look through the projects' chats: off the event loop
                files = await asyncio.to_thread(self._message_files, profile_id, file_ids, msg_id)
                if await self._already_received(conn, msg_id):
                    return  # sent again on a new connection meanwhile
            voice = self._voice_details(data.get("voice"), files, msg_id)
            payload: dict[str, Any] = {"role": "user", "text": text}
            if files:
                payload["files"] = [self.files.describe(row) for row in files]  # type: ignore[union-attr]
            if voice:
                payload["voice"] = voice
            about = None
            if isinstance(data.get("about"), dict) and self.artifacts is not None:
                # "Ask to change" an artifact (docs/artifacts.md): which one it's about.
                about = self.artifacts.describe_for_agent(profile_id, data["about"].get("artifact_id"))
                if about is not None:
                    payload["about"] = about
                    if review:
                        payload["review"] = review  # comments on lines (docs/artifacts.md)
            # Ready for the agent before it's saved: whatever fails up to here is answered as not delivered.
            attachments = [{"path": str(self.files.path_of(row)), "name": row["name"], "mime": row["mime"]}  # type: ignore[union-attr]
                           for row in files]
            for_agent = text
            if voice:
                attachments[0]["voice"] = True  # Hermes transcribes it (docs/voice.md)
            if about is not None and payload.get("review"):
                # A review: every comment with its lines, as the user's card in the chat shows them.
                from .artifacts import review_text
                for_agent = review_text(about, payload["review"], text)
            elif about is not None:
                # The agent learns which artifact (its id), as the user's card in the chat shows it.
                for_agent = f'{text}\n\n(About the artifact "{about["title"]}", id {about["artifact_id"]}, version {about["version"]}.)'
            if msg_id:
                payload["client_id"] = msg_id
            made = False
            if self.threads is not None and group is None:
                # Its chat is ready for the agent before the message is saved, so it's saved with the right
                # conversation; a new chat is made here.
                made = is_extra(profile_id) and not self.threads.is_known(profile_id)
                project = data.get("project_id") if made else None
                try:
                    await self._ready_chat(profile_id, project if isinstance(project, str) and project else None)
                except Exception as exc:
                    # Not delivered: there is no conversation to deliver it to, or the chat's own one couldn't
                    # be reopened and delivering would start a new one over it.
                    if is_extra(profile_id) or isinstance(exc, LiveChatError):
                        raise
                    log.error("Lekora: couldn't check the chat's conversation: %s", _what_failed(exc))
                if await self._already_received(conn, msg_id):
                    return  # sent again on a new connection meanwhile
            seq = self.store.append_event(profile_id, "chat.message", payload)
        except (_Reject, ConnectionClosed):
            raise
        except LiveChatError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id) from None
        except Exception as exc:
            # Answered, with the connection kept: closing it would have the phone send this message again
            # and again (docs/message-delivery.md).
            log.error("Lekora: couldn't save a message: %s", _what_failed(exc))
            raise _Reject("UNAVAILABLE", "Your Hermes instance couldn't save this message. Try again in a moment.",
                          True, False, msg_id) from None
        heard = data.get("heard") if bool(data.get("hands_free")) and isinstance(data.get("heard"), str) else None
        if data.get("hands_free") and group is None and self.voice_replies is not None:
            # Said over the agent: nothing of what it was saying follows this message to the phone.
            with _agent_still_gets_it("stopping the earlier reply's voice"):
                before = self.voice_replies.cut_in(profile_id, all_of_it=heard is not None, conn=conn)
                if heard is None and conn.call is not None and conn.call.on:
                    heard = before  # its first sound was still on its way: the phone didn't know of it yet
        # Every phone gets it, the sender too: client_id tells it which bubble now has this seq.
        with _agent_still_gets_it("showing a message on the phones"):
            await self._broadcast(self.store.get_event(seq))
        if made:
            with _agent_still_gets_it("telling the phones of a new chat"):
                self._tell_status_updates(profile_id)
                self._spawn(self.publish_chat_updated(profile_id))
        if group is not None:
            # A group: every addressed member gets its turn (docs/group-chats.md).
            self._spawn(self.groups.user_said(profile_id, seq, text, attachments))
            return
        if self.prompts is not None:  # a typed /approve or reply answers waiting cards
            with _agent_still_gets_it("updating the waiting cards"):
                await self.prompts.user_message(profile_id, text)
        if voice:
            self._awaiting_transcript.setdefault(profile_id, []).append((seq, time.monotonic()))
        if self.voice_replies is not None:
            with _agent_still_gets_it("preparing the voice reply"):
                self.voice_replies.user_message(profile_id, bool(voice), bool(data.get("hands_free")))
        task = asyncio.create_task(self._run_dispatch(conn, msg_id, profile_id, for_agent, attachments,
                                                      spoken=bool(data.get("hands_free")) and not voice,
                                                      in_call=bool(data.get("hands_free")), heard=heard,
                                                      after=self._handing.get(profile_id)))
        self._tasks.add(task)
        self._handing[profile_id] = task
        task.add_done_callback(lambda done: self._handed(profile_id, done))

    def _handed(self, profile_id: str, task: asyncio.Task) -> None:
        self._tasks.discard(task)
        if self._handing.get(profile_id) is task:
            del self._handing[profile_id]

    def _known_profile(self, profile_id: Any, msg_id: Optional[str]) -> str:
        """An agent's id, one of its chats' keys (``_addressed``), or a group's chat (docs/group-chats.md)."""
        if self.groups is not None and self.groups.group_for_key(profile_id) is not None:
            return profile_id
        known = {p["profile_id"] for p in self._profiles()}
        if not isinstance(profile_id, str) or agent_of(profile_id) not in known:
            raise _Reject("UNKNOWN_PROFILE", "Unknown profile", True, False, msg_id)
        return profile_id

    async def _history_fetch(self, conn: _Conn, msg_id: Optional[str],
                             profile_id: Any, data: dict) -> None:
        """A page of one agent's older messages (the phone scrolled up)."""
        profile_id = self._known_profile(profile_id, msg_id)
        try:
            before = data.get("before_seq")
            before = int(before) if before is not None else None
            limit = min(max(int(data.get("limit", PAGE_LIMIT)), 1), PAGE_LIMIT)
        except (TypeError, ValueError):
            raise _Reject("INVALID_MESSAGE", "history.fetch needs numbers", True, False, msg_id)
        events, has_more = self.store.messages_before(profile_id, before, limit)
        messages = [self._message_data(e.seq, e.payload.get("role", "assistant"),
                                       e.payload.get("text", ""), e.rev, e.payload.get("client_id"),
                                       at=e.created_at, card=e.payload.get("card"), files=e.payload.get("files"),
                                       voice=e.payload.get("voice"), transcript=e.payload.get("transcript"),
                                       spoken=e.payload.get("spoken"), voicing=e.payload.get("voicing"),
                                       voice_problem=e.payload.get("voice_problem"), voice_key=e.payload.get("voice_key"),
                                       spoken_text=e.payload.get("spoken_text"), artifact=e.payload.get("artifact"),
                                       about=e.payload.get("about"), review=e.payload.get("review"),
                                       session=self._session_of(e), delegation=e.payload.get("delegation"),
                                       speaker=e.payload.get("speaker"), notice=e.payload.get("notice"),
                                       from_app=e.payload.get("from_app"))
                    for e in events]
        await self._send(conn, self._envelope(
            "history.page", {"messages": messages, "has_more": has_more},
            msg_id=msg_id, profile_id=profile_id))

    async def _settings_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                                profile_id: Any, data: dict) -> None:
        """Read or change a chat's settings (docs/chat-settings.md)."""
        from .chat_settings import SettingsError
        profile_id = self._known_profile(profile_id, msg_id)
        if self.settings is None:
            raise _Reject("UNAVAILABLE", "Chat settings aren't available on this host", True, False, msg_id)
        try:
            if type_ == "settings.get":
                result = await asyncio.to_thread(self.settings.read, profile_id)
            elif type_ == "settings.set":
                current = await asyncio.to_thread(self.settings.read, profile_id)
                result = await self.settings.change(profile_id, str(data.get("key") or ""), data.get("value"), current)
            else:
                result = await self.settings.act(profile_id, str(data.get("action") or ""))
        except SettingsError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("UNAVAILABLE", "Couldn't reach Hermes' settings right now", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _models_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                              profile_id: Any, data: dict) -> None:
        """The model picker's details (docs/model-picker.md). Network and disk: off the loop."""
        from .routing_config import RoutingError
        profile_id = self._known_profile(profile_id, msg_id)
        if self.models is None:
            raise _Reject("UNAVAILABLE", "Model details aren't available on this host", True, False, msg_id)
        model = data.get("model")
        aimlapi = data.get("provider") == "aimlapi"
        try:
            if type_ == "models.catalog":
                provider = str(data.get("provider") or "")
                ids = [str(m) for m in (data.get("models") or [])][:200]
                result = await asyncio.to_thread(self.models.catalog, provider, ids)
            elif not isinstance(model, str) or not model:
                raise _Reject("INVALID_MESSAGE", "Which model?", True, False, msg_id)
            elif type_ == "models.hosts":
                hosts_of = self.models.aimlapi_hosts if aimlapi else self.models.hosts
                result = await asyncio.to_thread(hosts_of, profile_id, model)
            else:
                hosts = data.get("hosts") if isinstance(data.get("hosts"), list) else []
                args = (profile_id, model, str(data.get("mode") or ""), [str(h) for h in hosts],
                        bool(data.get("no_training")))
                if aimlapi:
                    sort = str(data.get("sort") or "") or None
                    result = await asyncio.to_thread(self.models.set_aimlapi_routing, *args, sort)
                else:
                    result = await asyncio.to_thread(self.models.set_routing, *args)
        except RoutingError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except _Reject:
            raise
        except Exception:
            log.exception("Lekora: %s failed", type_)
            source = "AIML API" if aimlapi else "OpenRouter"
            raise _Reject("UNAVAILABLE", f"Couldn't get that from {source} or Hermes right now", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _commands_list(self, conn: _Conn, msg_id: Optional[str], profile_id: Any) -> None:
        """The slash commands this agent can use, read from Hermes (docs/slash-commands.md)."""
        profile_id = self._known_profile(profile_id, msg_id)
        commands: list[dict] = []
        if self.commands_provider is not None:
            try:
                commands = await asyncio.wait_for(
                    asyncio.to_thread(self.commands_provider, profile_id), timeout=10)
            except Exception:
                log.exception("Lekora: could not list commands for %s", profile_id)
                commands = []
        fingerprint = hashlib.sha256(json.dumps(commands, sort_keys=True).encode()).hexdigest()[:16]
        await self._send(conn, self._envelope(
            "commands.list.result", {"commands": commands, "fingerprint": fingerprint},
            msg_id=msg_id, profile_id=profile_id))

    async def _prompt_respond(self, conn: _Conn, msg_id: Optional[str], profile_id: Any, data: dict) -> None:
        """The phone answered an approval or question card (docs/prompts.md)."""
        from .prompts import PromptError
        if self.prompts is None:
            raise _Reject("UNKNOWN_CARD", "This host has no cards to answer", True, False, msg_id)
        profile_id = self._known_profile(profile_id, msg_id)
        try:
            card_id, status = await self.prompts.respond(profile_id, data)
        except PromptError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        ack: dict[str, Any] = {"card_id": card_id, "status": status}
        if status == "needs_confirmation" and self.prompts.last_warning:
            ack["message"] = self.prompts.last_warning  # e.g. why a model is flagged as expensive
        elif status == "chosen" and data.get("model") is not None:
            ack["switched"] = True  # a model card is only "chosen" once Hermes said it switched
        await self._send(conn, self._envelope("prompt.respond.ack", ack, msg_id=msg_id, profile_id=profile_id))

    async def _prompt_respond_later(self, conn: _Conn, msg_id: Optional[str], profile_id: Any, data: dict) -> None:
        with contextlib.suppress(ConnectionClosed):
            try:
                await self._prompt_respond(conn, msg_id, profile_id, data)
            except _Reject as r:
                await self._send(conn, self._envelope(
                    "error", {"code": r.code, "reason": r.reason, "recoverable": r.recoverable}, msg_id=r.msg_id))
            except ConnectionClosed:
                raise
            except Exception as exc:  # in the background nobody else would answer the phone
                if data.get("password") is not None:  # no traceback and none of its words: they could quote it
                    log.error("Lekora: answering a login card failed: %s", _what_failed(exc))
                else:
                    log.exception("Lekora: answering a card failed")
                await self._send(conn, self._envelope(
                    "error", {"code": "UNAVAILABLE", "reason": "Couldn't reach Hermes for this right now",
                              "recoverable": True}, msg_id=msg_id))

    async def _model_picker(self, conn: _Conn, msg_id: Optional[str], profile_id: Any) -> None:
        """The Model button (docs/model-picker.md): Hermes' own model list, for this phone only;
        nothing is said or shown in the chat."""
        profile_id = self._known_profile(profile_id, msg_id)
        if self.prompts is None or (self.groups is not None and self.groups.group_for_key(profile_id) is not None):
            raise _Reject("UNAVAILABLE", "Models are changed in each agent's own chat", True, False, msg_id)
        # Waits for Hermes (up to half a minute): in the background, so this phone's other
        # messages keep flowing meanwhile.
        self._spawn(self._model_picker_reply(conn, msg_id, profile_id))

    async def _model_picker_reply(self, conn: _Conn, msg_id: Optional[str], profile_id: str) -> None:
        from .prompts import PromptError
        try:
            card = await self.prompts.open_model_picker(profile_id)  # type: ignore[union-attr]
            reply = self._envelope("model.picker.result", {"card": card}, msg_id=msg_id, profile_id=profile_id)
        except PromptError as exc:
            reply = self._envelope("error", {"code": exc.code, "reason": exc.reason, "recoverable": True},
                                   msg_id=msg_id)
        with contextlib.suppress(ConnectionClosed):
            await self._send(conn, reply)

    async def _chat_read(self, conn: _Conn, profile_id: Any, data: dict) -> None:
        """A phone read an agent's chat up to ``seq``: remember it, tell the other phones."""
        if not isinstance(profile_id, str):
            return
        try:
            seq = int(data.get("seq"))
        except (TypeError, ValueError):
            return
        if not self.store.mark_read(profile_id, seq):
            return
        payload = self._envelope("chat.read", {"seq": self.store.read_marker(profile_id)},
                                 profile_id=profile_id)
        self._tell_phones(payload, but=conn)

    async def _status_updates_set(self, conn: _Conn, msg_id: Optional[str], profile_id: Any, data: dict) -> None:
        """A chat's Status Updates setting (docs/status-updates.md): saved here, told to every phone."""
        from . import status_updates
        chat = self._known_profile(profile_id, msg_id)
        try:
            value = status_updates.set_value(self.store, chat, data.get("value"))
        except status_updates.StatusUpdatesError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        await self._send(conn, self._envelope("status_updates.set.result", {"value": value},
                                              msg_id=msg_id, profile_id=chat))
        payload = self._envelope("status_updates.changed", {"value": value}, profile_id=chat)
        self._tell_phones(payload, but=conn)
        if self.threads is not None and not is_extra(chat) and not is_group(chat):
            # The agent's chats without a setting of their own follow its main one.
            for other in self.threads.list(chat, MAIN_CHATS_EACH + 1):
                if is_extra(other.key) and self.store.get_app_setting(other.key, status_updates.KEY) is None:
                    self._tell_phones(self._envelope("status_updates.changed", {"value": value}, profile_id=other.key))

    def _spawn(self, coro) -> None:
        task = asyncio.create_task(coro)
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)

    async def _profile_op(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        self._profile_ops += 1
        changed = False
        try:
            changed = await self._run_profile_op(conn, msg_id, type_, data)
        finally:
            self._profile_ops -= 1
            told, self._profile_ops_told = self._profile_ops_told, self._profile_ops_told and self._profile_ops > 0
        # Also when it failed, if a phone is waiting to hear how it ended.
        if changed or told:
            await self.broadcast_profiles()

    async def _run_profile_op(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> bool:
        """Does it and answers the phone that asked. True when the list of agents changed."""
        from .profile_admin import ProfileAdminError
        try:
            if type_ == "profile.create":
                created = await self._profile_admin.create(data.get("name"), data.get("description"))
                if self.private is not None:  # a new agent doesn't take over an earlier one's private chats
                    await self.private.agent_deleted(created["profile_id"])
                ack = self._envelope("profile.create.ack", {"status": "ok", "profile": created}, msg_id=msg_id)
            else:
                profile_id = data.get("profile_id")
                backup = await self._profile_admin.delete(profile_id, data.get("confirm"))
                if self.private is not None:
                    await self.private.agent_deleted(profile_id)  # its private jobs and calling line
                if self.groups is not None:
                    await self.groups.agent_removed(profile_id)  # it leaves its groups (docs/group-chats.md)
                ack = self._envelope("profile.delete.ack",
                                     {"status": "ok", "profile_id": profile_id, "backup": backup},
                                     msg_id=msg_id)
        except ProfileAdminError as exc:
            reply = self._envelope("error", {"code": exc.code, "reason": exc.reason, "recoverable": True},
                                   msg_id=msg_id)
            with contextlib.suppress(ConnectionClosed):
                await self._send(conn, reply)
            return False
        except Exception:
            log.exception("Profile operation failed")
            reply = self._envelope("error", {"code": "PROFILE_OP_FAILED",
                                             "reason": "The agent change failed on the host",
                                             "recoverable": True}, msg_id=msg_id)
            with contextlib.suppress(ConnectionClosed):
                await self._send(conn, reply)
            return False
        with contextlib.suppress(ConnectionClosed):
            await self._send(conn, ack)
        return True

    @staticmethod
    def _voice_details(voice: Any, files: list[dict], msg_id: Optional[str]) -> Optional[dict]:
        """A voice note's length and waveform (docs/voice.md); needs exactly one audio file."""
        if not voice:
            return None
        if not isinstance(voice, dict) or len(files) != 1 or not str(files[0]["mime"]).startswith("audio/"):
            raise _Reject("INVALID_FILE", "A voice note is one recording", True, False, msg_id)
        try:
            duration = round(max(float(voice.get("duration") or 0), 0.0), 2)
            waveform = [round(min(max(float(v), 0.0), 1.0), 3) for v in (voice.get("waveform") or [])][:64]
        except (TypeError, ValueError):
            raise _Reject("INVALID_FILE", "A voice note's details were damaged", True, False, msg_id)
        return {"duration": duration, "waveform": waveform}

    async def attach_transcript(self, profile_id: str, text: str) -> bool:
        """Hermes' transcript of a voice note in this chat goes on that message (every phone updated)
        instead of showing as its own line. False if none is waiting.

        Hermes doesn't say which note it heard, but hears them in order: of several sent together it's the
        oldest. It says nothing about a note it couldn't make out, so one left over from earlier doesn't
        count: it would take the words of the next."""
        waiting = self._awaiting_transcript.pop(profile_id, [])
        waiting = [note for note in waiting if waiting[-1][1] - note[1] <= NOTES_TOGETHER]
        seq = waiting.pop(0)[0] if waiting else None
        if waiting:
            self._awaiting_transcript[profile_id] = waiting
        event = self.store.get_event(seq) if seq is not None else None
        if event is None or not event.payload.get("voice"):
            return False
        updated = self.store.update_event_payload(seq, dict(event.payload, transcript=text))
        if updated is not None:
            await self._broadcast(updated)
        return True

    def _message_files(self, profile_id: str, file_ids: Any, msg_id: Optional[str]) -> list[dict]:
        """The uploaded files a chat.send refers to (docs/files.md): this chat's own, or any a project
        lists, which go to whichever agent the message is for (docs/projects.md)."""
        from .files import MAX_FILES_PER_MESSAGE, FileError
        if not file_ids:
            return []
        if self.files is None:
            raise _Reject("UNAVAILABLE", "Files aren't available on this host", True, False, msg_id)
        if not isinstance(file_ids, list) or len(file_ids) > MAX_FILES_PER_MESSAGE:
            raise _Reject("INVALID_FILE", f"Up to {MAX_FILES_PER_MESSAGE} files per message", True, False, msg_id)
        try:
            return [self._message_file(str(f), profile_id) for f in file_ids]
        except FileError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)

    def _message_file(self, file_id: str, profile_id: str) -> dict:
        from .files import FileError
        try:
            return self.files.ready(file_id, profile_id)  # type: ignore[union-attr]
        except FileError:
            # Not this agent's own (only then are the projects looked through).
            if self.projects is None or not self.projects.lists_file(file_id):
                raise
            return self.files.ready(file_id)  # type: ignore[union-attr]

    async def _file_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                            profile_id: Any, data: dict) -> None:
        """Uploads in pieces, reading files back, and the space used (docs/files.md).
        Disk work runs off the event loop."""
        from .files import FileError
        if self.files is None:
            raise _Reject("UNAVAILABLE", "Files aren't available on this host", True, False, msg_id)
        files = self.files
        try:
            if type_ == "files.usage":
                result = await asyncio.to_thread(files.usage)
            elif type_ == "file.read":
                result = await asyncio.to_thread(files.read_chunk, data.get("file_id"), data.get("offset"))
            else:
                if profile_id != "default":  # project files are kept there, listed or not
                    profile_id = self._known_profile(profile_id, msg_id)
                if type_ == "file.upload.begin":
                    result = await asyncio.to_thread(files.begin_upload, profile_id, str(data.get("name") or ""),
                                                     data.get("mime"), data.get("size"), data.get("copy_of"))
                elif type_ == "file.upload.chunk":
                    received = await asyncio.to_thread(files.write_chunk, profile_id, data.get("file_id"),
                                                       data.get("offset"), data.get("data"))
                    result = {"file_id": data.get("file_id"), "received": received}
                else:
                    result = {"file": await asyncio.to_thread(files.finish_upload, profile_id, data.get("file_id"))}
        except FileError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except OSError:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("UNAVAILABLE", "Couldn't store the file on this host", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def publish_files(self, profile_id: str, files: list[dict], text: str = "") -> int:
        """Files from the agent, as one chat message (with its caption, if any)."""
        chat, speaker = self._phone(profile_id)
        seq = self.store.append_event(chat, "chat.message",
                                      self._said({"role": "assistant", "text": text, "files": files}, speaker))
        await self._broadcast(self.store.get_event(seq))
        return seq

    # ---- several chats per agent (docs/multiple-chats.md, protocol.md §37) ---------

    def _addressed(self, conn: _Conn, msg_id: Optional[str], type_: str, profile_id: Any, chat_id: Any) -> Any:
        """A request's ``profile_id`` with its ``chat_id``: the chat's key, or ``profile_id`` as it came when it
        means the main chat or the request is about the agent."""
        if isinstance(profile_id, str) and is_extra(profile_id):
            raise _Reject("UNKNOWN_PROFILE", "Unknown profile", True, False, msg_id)  # chats go in chat_id
        if type_ not in PER_CHAT or chat_id in (None, "", profile_id):
            return profile_id
        try:
            if not conn.multi_chat or not isinstance(profile_id, str):
                raise ValueError("this app didn't say it keeps several chats")
            key = from_wire(profile_id, chat_id)
        except ValueError:
            raise _Reject("INVALID_REQUEST", "That chat isn't one of this agent's", True, False, msg_id) from None
        self._known_profile(profile_id, msg_id)
        if type_ not in MAY_BE_NEW and not self.threads.is_known(key):  # type: ignore[union-attr]
            raise _Reject("UNKNOWN_CHAT", "That chat isn't there any more", True, False, msg_id)
        return key

    async def _ready_chat(self, chat_key: str, project_id: Optional[str] = None) -> None:
        """Before a message is saved and handed over: the chat is made or put back on its conversation, and a
        new one that was started in a project goes into it."""
        session = await self.threads.ready(chat_key, project_id)  # type: ignore[union-attr]
        chat = self.threads.get(chat_key)  # type: ignore[union-attr]
        if session and chat is not None and chat.pending_project_id and self.projects is not None:
            with _agent_still_gets_it("putting a chat in its project"):
                await self.projects.started(chat_key, session)

    def _chat_on(self, profile_id: str, session_id: str) -> Optional[str]:
        """The live chat on this conversation, if any."""
        if self.threads is None or not session_id:
            return None
        try:
            return self.threads.holder(profile_id, [session_id])
        except Exception:
            log.debug("Lekora: couldn't tell which chat is on a conversation", exc_info=True)
            return None

    def _listed_chats(self, profiles: list[dict]) -> list[str]:
        """The keys of ``hello.ack.chats``: every agent's main chat and its other chats used last."""
        keys: list[str] = []
        for agent in (p["profile_id"] for p in profiles):
            keys.append(agent)
            keys += [c.key for c in self.threads.list(agent) if is_extra(c.key)][:MAIN_CHATS_EACH]  # type: ignore[union-attr]
        return keys

    async def _describe(self, keys: list[str]) -> dict:
        """What Hermes knows of these chats: conversation, title, preview, project."""
        if self.chats is None or not keys:
            return {}
        try:
            return await asyncio.to_thread(self.chats.describe, keys) or {}
        except Exception:
            log.warning("Lekora: couldn't read the chats' titles", exc_info=True)
            return {}

    def _needing(self) -> set[str]:
        """The chats with a card waiting for the user."""
        return {e.chat for e in self.store.pending_cards()
                if (e.payload.get("card") or {}).get("kind") in NEEDS_YOU}

    def _live_chat(self, chat_key: str, described: dict, needing: Optional[set[str]] = None) -> dict:
        data: dict[str, Any] = dict(wire(chat_key))
        chat = self.threads.get(chat_key)  # type: ignore[union-attr]
        for name in ("session_id", "title", "preview", "project_id"):
            if described.get(name):
                data[name] = described[name]
        if "session_id" not in data:
            session = self.threads.session(chat_key)  # type: ignore[union-attr]
            if session:
                data["session_id"] = session
        if chat is not None and chat.last_at > 0:
            data["last_at"] = chat.last_at
        data.update(read=self.store.read_marker(chat_key), working=chat_key in self._working,
                    needs_you=chat_key in (self._needing() if needing is None else needing))
        return data

    def _several_phones(self) -> list[_Conn]:
        return [c for c in self._conns if c.authed and c.multi_chat and self.store.is_device_active(c.device_id)]

    def _tell_several(self, payload: str) -> None:
        """To the phones that keep several chats (main chats' news too)."""
        for conn in self._several_phones():
            conn.push(payload)

    async def publish_chat_updated(self, chat_key: str) -> None:
        """A chat was made, or something about it besides its messages changed (``chat.updated``)."""
        if self.threads is None or is_group(chat_key) or not self._several_phones():
            return
        described = await self._describe([chat_key])
        if not self.threads.is_known(chat_key):
            return  # removed meanwhile
        # Working and waiting are read now, after the wait: a late one never says something old.
        self._tell_several(self._envelope("chat.updated", self._live_chat(chat_key, described.get(chat_key) or {}),
                                          profile_id=chat_key))

    def publish_chat_removed(self, chat_key: str) -> None:
        self._working.discard(chat_key)
        self._needed.discard(chat_key)
        self._tell_several(self._envelope("chat.updated", {**wire(chat_key), "removed": True}, profile_id=chat_key))

    async def _look_again(self, chat_key: str) -> None:
        await asyncio.sleep(self.title_wait)
        await self.publish_chat_updated(chat_key)

    def _needs_changed(self, chat_key: str) -> None:
        if self.threads is None or is_group(chat_key):
            return
        needs = chat_key in self._needing()
        if needs != (chat_key in self._needed):
            (self._needed.add if needs else self._needed.discard)(chat_key)
            if self._several_phones():
                self._spawn(self.publish_chat_updated(chat_key))

    def _tell_status_updates(self, chat_key: str) -> None:
        """A chat that's new to the phones follows its agent's main chat until it has a setting of its own."""
        from . import status_updates
        value = status_updates.get(self.store, chat_key)
        if value != status_updates.DEFAULT:
            self._tell_phones(self._envelope("status_updates.changed", {"value": value}, profile_id=chat_key))

    async def _chat_open(self, conn: _Conn, msg_id: Optional[str], profile_id: str, data: dict) -> None:
        """A past conversation as a live chat (``chat.open``)."""
        from .chat_sessions import ChatError
        if self.threads is None or not conn.multi_chat:
            raise _Reject("UNAVAILABLE", "Opening past chats isn't available on this Hermes instance",
                          True, False, msg_id)
        try:
            opened = await self.chats.open(profile_id, str(data.get("session_id") or ""))  # type: ignore[union-attr]
        except (ChatError, LiveChatError) as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        for event in opened.moved:  # sent again: they're in this chat now
            await self._broadcast(event)
        self._tell_phones(self._envelope("chat.read", {"seq": self.store.read_marker(opened.key)},
                                         profile_id=opened.key))
        if opened.created:
            self._tell_status_updates(opened.key)
        await self.publish_chat_updated(opened.key)
        result: dict[str, Any] = {"session_id": str(data.get("session_id")), "created": opened.created}
        if is_extra(opened.key):
            result["chat_id"] = opened.key
        await self._send(conn, self._envelope("chat.open.result", result, msg_id=msg_id, profile_id=profile_id))

    # ---- past chats (docs/chats.md) ------------------------------------------

    def _session_of(self, ev) -> Optional[str]:
        if self.chats is None or ev is None:
            return None
        try:
            return self.chats.session_of(ev.chat, ev.payload, ev.created_at)
        except Exception:
            return None

    async def _chats_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                             profile_id: Any, data: dict) -> None:
        from .chat_sessions import ChatError
        if self.chats is None:
            raise _Reject("UNAVAILABLE", "Past chats aren't available on this Hermes instance", True, False, msg_id)
        everyone = bool(data.get("include_automated"))
        if type_ == "chats.overview":  # every agent (§30): no profile_id
            result: dict[str, Any] = await asyncio.to_thread(self.chats.overview, everyone)
            await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))
            return
        if type_ == "chats.search":
            result = await asyncio.to_thread(self.chats.search, str(data.get("query") or ""), everyone, data.get("limit"))
            await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))
            return
        profile_id = self._known_profile(profile_id, msg_id)
        if type_ == "chat.open":
            await self._chat_open(conn, msg_id, profile_id, data)
            return
        if type_ == "chats.list":
            result = await asyncio.to_thread(self.chats.list, profile_id, str(data.get("query") or ""),
                                             everyone, data.get("before"), data.get("limit"),
                                             data.get("sort"), data.get("offset"))
        else:
            session_id = str(data.get("session_id") or "")
            chat = await asyncio.to_thread(self.chats.find, profile_id, session_id)
            if chat is None:
                raise _Reject("UNKNOWN_CHAT", "That chat isn't one of this agent's", True, False, msg_id)
            if type_ == "chat.history":
                events, others = await asyncio.to_thread(self.chats.history, profile_id, chat)
                result = {"session_id": session_id,
                          "messages": [json.loads(self._event_json(e))["data"] for e in events] + others}
            elif type_ == "chat.delete":
                # Owner, 2026-12-23: any chat, from any app, with Hermes' own delete (a copy kept first).
                name = next((p.get("name") for p in self._profiles() if p.get("profile_id") == profile_id), None)
                on_it = self._chat_on(profile_id, session_id)
                try:
                    deleted = await self.chats.delete(profile_id, chat, name=name)
                except ChatError as exc:
                    raise _Reject(exc.code, exc.reason, True, False, msg_id)
                removed = list(deleted.get("removed") or []) if isinstance(deleted, dict) else []
                for key in removed:
                    self.publish_chat_removed(key)
                if on_it and on_it not in removed:
                    self._spawn(self.publish_chat_updated(on_it))
                left = self.projects is not None and await asyncio.to_thread(
                    self.projects.forget_chat, profile_id, session_id)
                result = {"session_id": session_id}
                await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))
                # Every other phone drops it too.
                gone = self._envelope("chat.deleted", {"session_id": session_id}, profile_id=profile_id)
                self._tell_phones(gone, but=conn)
                if left:  # it left its project too
                    await self.projects.changed()
                return
            elif type_ == "chat.rename":
                # Owner, 2026-12-24: any chat, from any app, renamed with Hermes' own title setter.
                try:
                    result = await self.chats.rename(profile_id, chat, str(data.get("title") or ""))
                except ChatError as exc:
                    raise _Reject(exc.code, exc.reason, True, False, msg_id)
                await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))
                # Every phone shows the new name (this one too: its other screens update from it).
                renamed = self._envelope("chat.renamed", result, profile_id=profile_id)
                self._tell_phones(renamed)
                on_it = self._chat_on(profile_id, session_id)
                if on_it:
                    self._spawn(self.publish_chat_updated(on_it))
                return
            else:
                try:
                    await self.chats.resume(profile_id, session_id, chat, multi_chat=conn.multi_chat)
                except (ChatError, LiveChatError) as exc:
                    raise _Reject(exc.code, exc.reason, True, False, msg_id)
                result = {"session_id": session_id}
                self._spawn(self.publish_chat_updated(profile_id))  # the main chat is on it now
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _continuity_allow(self, conn: _Conn, msg_id: Optional[str]) -> None:
        """The owner's OK to continue chats from other apps (docs/continuity.md): Lekora on Hermes' admin list."""
        from .continuity import ContinuityError
        setting = self.chats.continuity if self.chats is not None else None
        if setting is None:
            raise _Reject("UNAVAILABLE", "Continuing chats from other apps isn't available on this Hermes instance",
                          True, False, msg_id)
        try:
            result = await asyncio.to_thread(setting.allow)
        except ContinuityError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:
            log.exception("Lekora: couldn't save the continuity setting")
            raise _Reject("UNAVAILABLE", f"Couldn't change Hermes' settings: {exc}", True, False, msg_id)
        await self._send(conn, self._envelope("continuity.allow.result", result, msg_id=msg_id))

    def continuity_allowed(self) -> bool:
        setting = self.chats.continuity if self.chats is not None else None
        try:
            return bool(setting is not None and setting.allowed())
        except Exception:
            return False

    async def publish_from_app(self, profile_id: str, payload: dict, created_at: Optional[str]) -> None:
        """A turn another app took in this agent's Lekora conversation: into the chat, to every phone."""
        if self._removed(profile_id):
            profile_id = agent_of(profile_id)
        seq = self.store.append_event(profile_id, "chat.message", payload, created_at=created_at)
        await self._broadcast(self.store.get_event(seq))

    # ---- projects (docs/projects.md, protocol §33) ------------------------------

    async def publish_projects_changed(self) -> None:
        """Phones ask for the projects again."""
        await self._broadcast_ephemeral(self._envelope("projects.changed", {}))

    async def _projects_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        from .projects import ProjectError
        projects = self.projects
        if projects is None:
            raise _Reject("UNAVAILABLE", "Projects aren't available on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "projects.list":
                result: dict[str, Any] = await asyncio.to_thread(projects.list)
            elif type_ == "projects.get":
                result = await asyncio.to_thread(projects.get, data.get("project_id"))
            else:
                change = {"projects.create": projects.create, "projects.update": projects.update,
                          "projects.delete": projects.delete, "projects.assign": projects.assign,
                          "projects.task": projects.task, "projects.files.add": projects.files_add,
                          "projects.files.remove": projects.files_remove}[type_]
                result = await asyncio.to_thread(change, data)
        except ProjectError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("UNAVAILABLE", f"Hermes couldn't do that: {exc}", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))
        if type_ not in ("projects.list", "projects.get"):
            await projects.changed()
        if type_ == "projects.assign" and self.threads is not None and isinstance(data.get("profile_id"), str):
            key = data.get("chat_id") or self._chat_on(data["profile_id"], str(data.get("session_id") or "")) \
                or data["profile_id"]
            if isinstance(key, str) and agent_of(key) == data["profile_id"]:
                self._spawn(self.publish_chat_updated(key))

    async def _project_note(self, profile_id: str, text: Optional[str] = None) -> Optional[str]:
        """For a turn in a chat that's in a project: its name and goal, as Hermes' per-turn chat
        instruction (AGENTS.md rule 7 exception; docs/projects.md). Never part of the message.
        ``text``: what's being handed to Hermes; behind a /new it waits until Hermes has switched."""
        if self.projects is None:
            return None
        try:
            known = await self.projects.switched(profile_id, text)
            if self.projects.switching(profile_id, text) or not known:
                return None  # a command that leaves this chat, or which chat it lands in isn't known
            if not self.projects.has_chats(agent_of(profile_id)):
                return None
            return await asyncio.to_thread(self.projects.note, profile_id)
        except Exception:
            log.warning("Lekora: couldn't tell the agent about this chat's project", exc_info=True)
            return None

    # ---- group chats (docs/group-chats.md) -------------------------------------

    async def _groups_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        from .groups import GroupError
        if self.groups is None:
            raise _Reject("UNAVAILABLE", "Group chats aren't available on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "groups.list":
                result: dict[str, Any] = {"groups": self.groups.list()}
            elif type_ == "group.create":
                result = {"group": await self.groups.create(data.get("name"), data.get("members"))}
            elif type_ == "group.details":
                read = self.settings.read if self.settings is not None else (lambda chat: {})
                result = await self.groups.details(data.get("group_id"), read)
            elif type_ == "group.start":
                group, made = await self.groups.start_from(data.get("from"), data.get("members"))
                result = {"group": group, "created": made}
                # The copied messages reach every phone (they're the group's first messages).
                for ev in self.store.messages_after(self.groups.key(group["group_id"]), 0, 50)[-20:]:
                    await self._broadcast(ev)
            elif type_ == "group.update":
                result = {"group": await self.groups.update(data.get("group_id"), data.get("name"), data.get("members"))}
            else:
                result = {"group_id": await self.groups.delete(data.get("group_id"))}
        except GroupError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))

    async def publish_groups_changed(self, groups: list[dict]) -> None:
        """Phones show the new list of groups (not stored)."""
        await self._broadcast_ephemeral(self._envelope("groups.changed", {"groups": groups}))
        if self.groups_changed is not None:
            try:
                self.groups_changed()  # members' chats get their routes (docs/group-chats.md)
            except Exception:
                log.debug("Lekora: group change not passed on", exc_info=True)

    # ---- skills (docs/skills.md) -------------------------------------------------

    async def _skills_request(self, conn: _Conn, msg_id: Optional[str], type_: str, profile_id: Any, data: dict) -> None:
        from .skills import SkillError
        skills = self.skills
        if skills is None:
            raise _Reject("SKILLS_UNAVAILABLE", "Skills aren't available on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "skills.list":
                result: dict[str, Any] = {"skills": await asyncio.to_thread(skills.list, profile_id)}
            elif type_ == "skills.all":
                result = {"skills": await asyncio.to_thread(skills.all)}
            elif type_ == "skill.copy":
                result = await skills.copy(profile_id, data.get("name"), data.get("to"))
            elif type_ == "skill.get":
                result = await asyncio.to_thread(skills.get, profile_id, data.get("name"))
            elif type_ == "skill.enable":
                result = {"skill": await asyncio.to_thread(skills.set_enabled, profile_id, data.get("name"), data.get("enabled"))}
            elif type_ == "skills.search":
                result = {"results": await skills.search(data.get("query"))}
            elif type_ == "skill.scan":
                result = await skills.scan(data.get("identifier"))
            elif type_ == "skill.install":
                result = {"skill": await skills.install(profile_id, data.get("identifier"))}
            elif type_ == "skill.remove":
                result = await skills.remove(profile_id, data.get("name"))
            elif type_ == "skill.draft":
                result = await skills.draft(data.get("description"))
            else:
                result = {"skill": await asyncio.to_thread(skills.save, profile_id, data.get("content"),
                                                           bool(data.get("create")), data.get("category"), data.get("name"),
                                                           data.get("base"))}
        except SkillError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:  # never drop the phone's connection over one skill
            log.exception("Lekora: %s failed", type_)
            raise _Reject("SKILLS_FAILED", f"Hermes couldn't do that: {exc}", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    # ---- analytics (docs/analytics.md) ---------------------------------------------

    async def _mcp_request(self, conn: _Conn, msg_id: Optional[str], type_: str, profile_id: Any, data: dict) -> None:
        from .mcp import McpError
        mcp = self.mcp
        if mcp is None:
            raise _Reject("MCP_UNAVAILABLE", "MCP servers aren't available on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "mcp.all":
                result: dict[str, Any] = {"servers": await asyncio.to_thread(mcp.all)}
            elif type_ == "mcp.catalog":
                result = {"entries": await asyncio.to_thread(mcp.catalog, data.get("query"))}
            elif type_ == "mcp.registry.search":
                result = {"results": await mcp.search_registry(data.get("query"))}
            elif type_ == "mcp.add":
                result = await mcp.add(data)
            elif type_ == "mcp.copy":
                result = await mcp.copy(profile_id, data.get("name"), data.get("to"))
            elif type_ == "mcp.enable":
                result = await mcp.set_enabled(profile_id, data.get("name"), data.get("enabled"))
            elif type_ == "mcp.remove":
                result = await mcp.remove(profile_id, data.get("name"))
            elif type_ == "mcp.test":
                result = await mcp.test(profile_id, data.get("name"))
            elif type_ == "mcp.signin.start":
                result = await mcp.sign_in_start(profile_id, data.get("name"), data.get("redirect_uri"),
                                                 data.get("share_with"))
            elif type_ == "mcp.signin.finish":
                result = await mcp.sign_in_finish(data.get("flow_id"), data.get("callback_url"))
            else:
                result = mcp.sign_in_cancel(data.get("flow_id"))
        except McpError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except _Reject:
            raise
        except Exception as exc:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("MCP_FAILED", f"Hermes couldn't do that: {exc}", True, False, msg_id)
        reply_profile = profile_id if isinstance(profile_id, str) else None
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=reply_profile))

    # ---- the vault (docs/vault.md) ---------------------------------------------

    async def _vault_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        """``data`` and the results carry passwords: nothing of them is logged, stored or put in an error."""
        from .vault import VaultProblem
        vault = self.vault
        if vault is None:
            raise _Reject("VAULT_UNAVAILABLE", "This Hermes instance has no password vault", True, False, msg_id)
        try:
            checks = self.vault_checks
            if type_ == "vault.list":
                result: dict[str, Any] = await asyncio.to_thread(vault.list)
                if checks is not None:
                    checks.annotate(result["items"])
            elif type_ == "vault.check.dismiss":
                if checks is not None:
                    checks.dismiss(data.get("refs"))
                result = {}
            elif type_ == "vault.reveal":
                result = await asyncio.to_thread(vault.reveal, data.get("refs"))
            elif type_ == "vault.save":
                change = [data.get(k) for k in ("refs", "website", "username", "password", "label", "agents")]
                if checks is not None:
                    result = await checks.save(*change)
                else:
                    result = await asyncio.to_thread(vault.save, *change)
            elif checks is not None:
                result = await checks.remove(data.get("refs"))
            else:
                result = await asyncio.to_thread(vault.remove, data.get("refs"))
        except VaultProblem as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:  # no traceback and none of its words: they could quote a password
            log.error("Lekora: %s failed: %s", type_, _what_failed(exc))
            raise _Reject("VAULT_FAILED", "Hermes couldn't do that with the vault", True, False, msg_id) from None
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))
        if type_ == "vault.check.dismiss":
            await self.publish_vault_changed()

    # ---- keys (docs/keys.md) ---------------------------------------------------

    def _restart_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        """On the event loop, never a thread: Hermes starts its restart as a task there."""
        from .restart import RestartProblem
        if self.restart is None:
            raise _Reject("RESTART_UNAVAILABLE", "Hermes can't be restarted from the app on this instance",
                          True, False, msg_id)
        try:
            result = self.restart.answer(type_, data, conn.device_id, conn)
        except RestartProblem as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id) from None
        conn.push(self._envelope(type_ + ".result", result, msg_id=msg_id))

    async def _keys_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        """``keys.set`` carries a key: nothing of ``data`` is logged, stored or put in an error."""
        from .keys import KeyProblem
        keys = self.keys
        if keys is None:
            raise _Reject("KEYS_UNAVAILABLE", "Keys aren't available on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "keys.list":
                result: dict[str, Any] = await asyncio.to_thread(keys.list)
            elif type_ == "keys.set":
                result = await asyncio.to_thread(keys.set, data.get("name"), data.get("value"), data.get("agents"),
                                                 data.get("label"), data.get("group"))
            elif type_ == "keys.share":
                result = await asyncio.to_thread(keys.share, data.get("name"), data.get("agents"))
            else:
                result = await asyncio.to_thread(keys.remove, data.get("name"), data.get("agents"))
        except KeyProblem as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:  # no traceback and none of its words: they could quote a key
            log.error("Lekora: %s failed: %s", type_, _what_failed(exc))
            raise _Reject("KEYS_FAILED", "Hermes couldn't do that with the keys", True, False, msg_id) from None
        if type_ != "keys.list":  # told first, so a phone that drops here doesn't leave the others behind
            self._tell_phones(self._envelope("keys.changed", {}), but=conn)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))

    async def _keys_check(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        """What a key of your own is for. The words typed may be a key: never logged."""
        from .keys import KeyProblem
        try:
            if self.keys is None:
                raise KeyProblem("KEYS_UNAVAILABLE", "Keys aren't available on this Hermes instance")
            reply = self._envelope("keys.check.result", await self.keys.check(data.get("label")), msg_id=msg_id)
        except KeyProblem as exc:
            reply = self._envelope("error", {"code": exc.code, "reason": exc.reason, "recoverable": True},
                                   msg_id=msg_id)
        except Exception as exc:
            log.error("Lekora: keys.check failed: %s", _what_failed(exc))
            reply = self._envelope("error", {"code": "KEYS_FAILED", "reason": "Couldn't check that name",
                                             "recoverable": True}, msg_id=msg_id)
        with contextlib.suppress(ConnectionClosed):
            await self._send(conn, reply)

    async def _setup_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        """``setup.key`` carries a key and ``setup.address`` may: nothing of ``data`` is logged, stored or put in
        an error."""
        from .setup_check import SetupProblem
        changed = False
        try:
            if self.setup is None:
                raise SetupProblem("SETUP_UNAVAILABLE", "Setting up a model isn't available on this Hermes instance")
            result, changed = await asyncio.to_thread(self.setup.handle, type_, data)
            reply = self._envelope(type_ + ".result", result, msg_id=msg_id)
        except SetupProblem as exc:
            reply = self._envelope("error", {"code": exc.code, "reason": exc.reason, "recoverable": True},
                                   msg_id=msg_id)
        except Exception as exc:  # no traceback and none of its words: they could quote a key
            log.error("Lekora: %s failed: %s", type_, _what_failed(exc))
            reply = self._envelope("error", {"code": "SETUP_FAILED", "reason": "Hermes couldn't do that. Try again.",
                                             "recoverable": True}, msg_id=msg_id)
        if changed:  # told first, so a phone that drops here doesn't leave the others behind
            self._tell_phones(self._envelope("keys.changed", {}), but=conn)
        with contextlib.suppress(ConnectionClosed):
            await self._send(conn, reply)

    async def publish_vault_changed(self) -> None:
        """A login's check moved on (docs/vault.md): phones read the Vault again. Carries nothing."""
        await self._broadcast_ephemeral(self._envelope("vault.changed", {}))

    async def _analytics_request(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        from .analytics import AnalyticsError
        if self.analytics is None:
            raise _Reject("UNAVAILABLE", "This Hermes instance can't show usage", True, False, msg_id)
        try:
            result = await self.analytics.get(data.get("days"), data.get("profile_id"))
        except AnalyticsError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        await self._send(conn, self._envelope("analytics.get.result", result, msg_id=msg_id))

    # ---- helpers (docs/delegation.md) ------------------------------------------

    async def _delegation_stop(self, conn: _Conn, msg_id: Optional[str], profile_id: Any, data: dict) -> None:
        if self.delegations is None:
            raise _Reject("UNAVAILABLE", "Delegated work can't be stopped on this Hermes instance", True, False, msg_id)
        seq, helper_id = data.get("seq"), data.get("helper_id")
        if not isinstance(seq, int) or (helper_id is not None and not isinstance(helper_id, str)):
            raise _Reject("INVALID_MESSAGE", "delegation.stop needs a card seq", True, False, msg_id)
        try:
            stopped = await self.delegations.stop(seq, helper_id)
        except KeyError:
            raise _Reject("UNKNOWN_CARD", "That has already finished", True, False, msg_id)
        except RuntimeError:
            raise _Reject("UNAVAILABLE", "This Hermes can't stop that", True, False, msg_id)
        await self._send(conn, self._envelope("delegation.stop.result", {"stopped": stopped},
                                              msg_id=msg_id, profile_id=profile_id))

    # ---- artifacts (docs/artifacts.md) ----------------------------------------

    async def publish_artifact_message(self, profile_id: str, payload: dict) -> int:
        """An artifact made or changed, as a card in the chat."""
        chat, speaker = self._phone(profile_id)
        seq = self.store.append_event(chat, "chat.message", self._said(dict(payload), speaker))
        await self._broadcast(self.store.get_event(seq))
        return seq

    async def watch_artifacts(self, every: float = 5.0) -> None:
        """Changes to artifacts made some other way than the tools still get their card (docs/artifacts.md)."""
        while True:
            await asyncio.sleep(every)
            if self.artifacts is None:
                continue
            try:
                await self.artifacts.announce_outside_changes()
            except Exception:
                log.debug("Lekora: artifact check failed", exc_info=True)

    async def publish_artifact_changed(self, profile_id: str, artifact: dict) -> None:
        """Phones showing this artifact load its new version."""
        await self._broadcast_ephemeral(self._envelope("artifact.changed", {"artifact": artifact},
                                                       profile_id=agent_of(profile_id)))

    async def _artifact_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                                profile_id: Any, data: dict) -> None:
        from .artifacts import ArtifactError
        profile_id = self._known_profile(profile_id, msg_id)
        if self.artifacts is None:
            raise _Reject("UNAVAILABLE", "Artifacts aren't available on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "artifacts.list":
                result: dict[str, Any] = {"artifacts": await asyncio.to_thread(self.artifacts.list, profile_id)}
            elif type_ == "artifact.get":
                result = await asyncio.to_thread(self.artifacts.read, profile_id, data.get("artifact_id"),
                                                 data.get("version"))
            elif type_ == "artifact.state.save":
                result = await asyncio.to_thread(self.artifacts.save_page_state, profile_id, data.get("artifact_id"),
                                                 data.get("state"))
            else:
                base = data.get("base_version")
                result = {"artifact": await self.artifacts.update(
                    profile_id, data.get("artifact_id"), data.get("content"), note=data.get("note"),
                    author="user", base=int(base) if isinstance(base, int) else None)}
        except ArtifactError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    # ---- schedules (docs/scheduler.md) ----------------------------------------------

    async def publish_schedules_changed(self, profile_id: str) -> None:
        """Phones showing this agent's schedules load them again."""
        await self._broadcast_ephemeral(self._envelope("schedules.changed", {}, profile_id=profile_id))

    async def _schedules_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                                 profile_id: Any, data: dict) -> None:
        from .schedules import ScheduleError
        known = ("schedules.list", "schedule.preview", "schedule.draft", "schedule.create", "schedule.update", "schedule.pause",
                 "schedule.resume", "schedule.run", "schedule.delete", "schedule.runs", "schedule.output")
        if type_ not in known:
            raise _Reject("INVALID_MESSAGE", f"Unknown message type: {type_}", True, False, msg_id)
        if self.schedules is None:
            raise _Reject("SCHEDULES_UNAVAILABLE", "Schedules can't be reached on this Hermes instance", True, False, msg_id)
        try:
            result = await self.schedules.request(type_, profile_id, data)
        except ScheduleError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("SCHEDULES_UNAVAILABLE", "Couldn't reach this agent's schedules", True, False, msg_id)
        reply_profile = profile_id if isinstance(profile_id, str) else None
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=reply_profile))

    # ---- the board (docs/kanban.md) -------------------------------------------------

    def phones_connected(self) -> bool:
        return any(c.authed for c in self._conns)

    async def publish_kanban_changed(self, board: str, task_ids: list) -> None:
        """Phones showing this board (or one of these tasks) load it again."""
        await self._broadcast_ephemeral(self._envelope("kanban.changed", {"board": board, "task_ids": task_ids}))

    async def _kanban_request(self, conn: _Conn, msg_id: Optional[str], type_: str, data: dict) -> None:
        from .kanban import KanbanError
        if self.kanban is None:
            raise _Reject("KANBAN_UNAVAILABLE", "This Hermes instance has no board", True, False, msg_id)
        try:
            if type_ == "kanban.board":
                result = await self.kanban.board(data)
            elif type_ == "kanban.task":
                result = await self.kanban.task(data)
            elif type_ == "kanban.search":
                result = await self.kanban.search(data)
            elif type_ == "kanban.log":
                result = await self.kanban.log(data)
            elif type_ == "kanban.file":
                result = await self.kanban.file(data)
            elif type_ == "kanban.models":
                result = await self.kanban.models()
            elif type_ == "kanban.assist":
                # Waits for a model (up to a minute or two): in the background, so this phone's other
                # messages keep flowing meanwhile.
                self._spawn(self._kanban_assist(conn, msg_id, data))
                return
            elif type_ == "kanban.delete":
                result = await self.kanban.delete(data)
            elif type_ == "kanban.bulk":
                result = await self.kanban.bulk(data)
            elif type_ in ("kanban.board.create", "kanban.board.edit", "kanban.board.archive", "kanban.board.use"):
                result = await self.kanban.board_change(type_, data)
            elif type_ in ("kanban.create", "kanban.edit", "kanban.move", "kanban.assign", "kanban.comment",
                           "kanban.link", "kanban.stop", "kanban.answer", "kanban.attach", "kanban.detach"):
                result = await self.kanban.change(type_, data)
            else:
                raise _Reject("INVALID_MESSAGE", f"Unknown message type: {type_}", True, False, msg_id)
        except KanbanError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except _Reject:
            raise
        except Exception:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("KANBAN_UNAVAILABLE", "Couldn't reach the board on this Hermes instance", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id))

    async def _kanban_assist(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        from .kanban import KanbanError
        try:
            reply = self._envelope("kanban.assist.result", await self.kanban.assist(data), msg_id=msg_id)
        except KanbanError as exc:
            reply = self._envelope("error", {"code": exc.code, "reason": exc.reason, "recoverable": True}, msg_id=msg_id)
        except Exception:
            log.exception("Lekora: kanban.assist failed")
            reply = self._envelope("error", {"code": "KANBAN_UNAVAILABLE", "recoverable": True,
                                             "reason": "Hermes couldn't do that just now"}, msg_id=msg_id)
        with contextlib.suppress(ConnectionClosed):
            await self._send(conn, reply)

    async def _tools_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                             profile_id: Any, data: dict) -> None:
        """Which Hermes tools an agent has in Lekora chats (docs/agent-tools.md)."""
        from .agent_tools import ToolsError
        profile_id = self._known_profile(profile_id, msg_id)
        if self.tools is None:
            raise _Reject("UNAVAILABLE", "Tools can't be changed from the phone on this Hermes instance", True, False, msg_id)
        try:
            if type_ == "agent.tools.get":
                result = await self.tools.get(profile_id)
            else:
                result = await self.tools.set(profile_id, data.get("changes"))
        except ToolsError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("UNAVAILABLE", "Couldn't read this agent's tools from Hermes", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    # ---- live calls (docs/live-calls.md) -------------------------------------------------

    async def live_agent_turn(self, profile_id: str, request: str):
        """Words said in a live call go to the agent as a normal chat turn; its reply comes back in
        speakable pieces as it's written."""
        from .live_calls import LIVE_NOTE, turn_pieces
        updates: asyncio.Queue = asyncio.Queue()
        listener = lambda text, final: updates.put_nowait((text, final))  # noqa: E731
        self.reply_listeners.setdefault(profile_id, []).append(listener)
        try:
            if self.threads is not None:
                try:
                    await self._ready_chat(profile_id)
                except LiveChatError as exc:
                    yield exc.reason  # said in the call; delivering would start a new conversation over it
                    return
                except Exception as exc:
                    log.error("Lekora: couldn't check the chat's conversation: %s", _what_failed(exc))
            seq = self.store.append_event(profile_id, "chat.message", {"role": "user", "text": request})
            with _agent_still_gets_it("showing a message on the phones"):
                await self._broadcast(self.store.get_event(seq))
            if self.prompts is not None:
                # As with a typed message: a spoken "yes" never answers an older question (e.g. a model's cost).
                with _agent_still_gets_it("updating the waiting cards"):
                    await self.prompts.user_message(profile_id, request)
            if self.voice_replies is not None:
                self.voice_replies.user_message(profile_id, False, False)
            instructions = "\n\n".join(filter(None, (LIVE_NOTE, await self._project_note(profile_id))))
            self._spawn(self._dispatch(profile_id, request, str(uuid.uuid4()), instructions=instructions))
            async for piece in turn_pieces(updates):
                yield piece
        finally:
            with contextlib.suppress(ValueError):
                self.reply_listeners.get(profile_id, []).remove(listener)

    async def _live_end(self, profile_id: str) -> None:
        self._live_owner.pop(profile_id, None)
        if self.voice_replies is not None:
            self.voice_replies.quiet.discard(profile_id)
        if self.live is not None:
            await self.live.stop(profile_id)

    async def _live_request(self, conn: _Conn, msg_id: Optional[str], type_: str, profile_id: Any, data: dict) -> None:
        from .live_calls import LiveError
        if self.live is None:
            raise _Reject("UNAVAILABLE", "Live calls aren't available on this Hermes instance", True, False, msg_id)
        live = self.live
        try:
            if type_ == "live.engine.get":
                result = await asyncio.to_thread(live.engines, profile_id)
            elif type_ == "live.engine.set":
                result = await asyncio.to_thread(live.set_engine, profile_id, data.get("engine"))
            elif type_ == "live.start":
                async def to_phone(kind: str, payload: dict, conn: _Conn = conn, profile: Any = profile_id) -> None:
                    with contextlib.suppress(ConnectionClosed):
                        await self._send(conn, self._envelope(kind, payload, profile_id=profile))
                result = await live.start(profile_id, data.get("engine"), to_phone)
                self._live_owner[profile_id] = conn
                if self.voice_replies is not None:
                    self.voice_replies.quiet.add(profile_id)  # the live voice speaks: no voice notes too
            elif type_ == "live.ask":
                result = await live.ask(profile_id, data.get("text"))
            elif type_ == "live.mute":
                await live.mute(profile_id, bool(data.get("muted")))
                result = {"muted": bool(data.get("muted"))}
            else:
                await self._live_end(profile_id)
                result = {"stopped": True}
        except LiveError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except _Reject:
            raise
        except Exception as exc:
            log.exception("Lekora: %s failed", type_)
            raise _Reject("LIVE_FAILED", f"The live call couldn't do that: {exc}", True, False, msg_id)
        reply_profile = profile_id if isinstance(profile_id, str) else None
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=reply_profile))

    async def _backup_models_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                                     profile_id: Any, data: dict) -> None:
        """An agent's backup models: Hermes' fallback_providers (docs/backup-models.md)."""
        from .backup_models import BackupModelsError
        if self.backup_models is None:
            raise _Reject("UNAVAILABLE", "Backup models can't be set on this Hermes instance", True, False, msg_id)
        if not isinstance(profile_id, str) or profile_id not in {p["profile_id"] for p in self._profiles()}:
            raise _Reject("UNKNOWN_PROFILE", "Unknown agent", True, False, msg_id)
        try:
            if type_ == "models.backups.get":
                result = await asyncio.to_thread(self.backup_models.get, profile_id)
            else:
                result = await asyncio.to_thread(
                    self.backup_models.set, profile_id, data.get("backups"), data.get("all"))
        except BackupModelsError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:  # its words can quote a line of config.yaml, keys and all
            log.error("Lekora: %s failed (%s)", type_, type(exc).__name__)
            raise _Reject("UNAVAILABLE", "Hermes couldn't read or change this agent's settings", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _call_model_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                                  profile_id: Any, data: dict) -> None:
        """An agent's call model: Hermes' auxiliary.voice_chat (docs/voice.md §3, "Speed")."""
        from .call_model import CallModelError
        if self.call_model is None:
            raise _Reject("UNAVAILABLE", "Call models can't be set on this Hermes instance", True, False, msg_id)
        if not isinstance(profile_id, str) or profile_id not in {p["profile_id"] for p in self._profiles()}:
            raise _Reject("UNKNOWN_PROFILE", "Unknown agent", True, False, msg_id)
        try:
            if type_ == "voice.call_model.get":
                result = await asyncio.to_thread(self.call_model.get, profile_id)
            else:
                result = await asyncio.to_thread(self.call_model.set, profile_id, data.get("model"), data.get("provider"))
        except CallModelError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        except Exception as exc:  # its words can quote a line of config.yaml, keys and all
            log.error("Lekora: %s failed (%s)", type_, type(exc).__name__)
            raise _Reject("UNAVAILABLE", "Hermes couldn't read or change this agent's settings", True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _voice_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                             profile_id: Any, data: dict) -> None:
        """An agent's voice settings, and its replies in Hermes' voice (docs/voice.md §2)."""
        from .voice_settings import VoiceError
        profile_id = self._known_profile(profile_id, msg_id)
        if self.voice is None:
            raise _Reject("UNAVAILABLE", "Voice settings aren't available on this host", True, False, msg_id)
        voice = self.voice
        if type_.startswith("voice.direct."):
            await self._direct_voice_request(conn, msg_id, type_, profile_id, data)
            return
        try:
            if type_ == "voice.settings.get":
                result = await asyncio.to_thread(voice.get, profile_id)
            elif type_ == "voice.settings.set":
                settings = voice.set(profile_id, data.get("settings"))
                result = {"settings": settings}
                # Every other phone uses the new voice straight away.
                payload = self._envelope("voice.settings.changed", result, profile_id=profile_id)
                self._tell_phones(payload, but=conn)
            else:
                try:
                    seq = int(data.get("seq"))
                except (TypeError, ValueError):
                    raise _Reject("INVALID_MESSAGE", "Which reply?", True, False, msg_id)
                event = self.store.get_event(seq)
                if event is None or event.profile_id != profile_id or event.payload.get("role") != "assistant" \
                        or not str(event.payload.get("text") or "").strip():
                    raise _Reject("UNKNOWN_MESSAGE", "That reply isn't here", True, False, msg_id)
                parts = await asyncio.to_thread(voice.speak, profile_id, seq, event.payload["text"])
                result = {"seq": seq, "file": parts[0], "files": parts}
        except VoiceError as exc:
            raise _Reject(exc.code, exc.reason, True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _direct_voice_request(self, conn: _Conn, msg_id: Optional[str], type_: str,
                                    profile_id: str, data: dict) -> None:
        """Direct voice settings and a test (docs/voice.md §4). Keys are never sent back."""
        from .direct_voice import DirectVoiceError
        direct = getattr(self.voice_replies, "direct", None)
        if direct is None:
            raise _Reject("UNAVAILABLE", "Direct voice isn't available on this host", True, False, msg_id)
        if type_ == "voice.direct.get":
            result = await asyncio.to_thread(direct.describe, profile_id)
        elif type_ == "voice.direct.set":
            result = await asyncio.to_thread(direct.set, profile_id, data.get("settings"), data.get("key"))
        else:
            try:
                result = {"file": await self._direct_voice_test(profile_id, direct, str(data.get("text") or ""))}
            except DirectVoiceError as exc:
                raise _Reject(exc.code, exc.reason, True, False, msg_id)
        await self._send(conn, self._envelope(type_ + ".result", result, msg_id=msg_id, profile_id=profile_id))

    async def _direct_voice_test(self, profile_id: str, direct: Any, text: str) -> dict:
        """A short sample in the chosen direct voice, as a file to play."""
        from .direct_voice import DirectVoiceError
        from .voice_replies import _write_audio
        found = await asyncio.to_thread(direct.resolve, profile_id)
        if found is None:
            raise DirectVoiceError("VOICE_NOT_STREAMING",
                                   "This choice can't stream here, so replies are made the usual way.")
        _, speak = found

        def make() -> tuple[int, bytes]:
            rate, chunks = speak(" ".join(text.split())[:300] or "Hi! This is how I'll sound in our calls.")
            return rate, b"".join(chunks)
        rate, pcm = await asyncio.to_thread(make)
        if not pcm:
            raise DirectVoiceError("VOICE_FAILED", "The voice service sent no sound.")
        path = await asyncio.to_thread(_write_audio, rate, pcm)
        return await asyncio.to_thread(self.files.add_agent_file, profile_id, path, f"Voice sample{path.suffix}")  # type: ignore[union-attr]

    async def _instance_rename(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        """Rename this computer as the app shows it (docs/multiple-instances.md)."""
        name = " ".join(str(data.get("name") or "").split())
        if not name or len(name) > MAX_INSTANCE_NAME or any(ord(c) < 32 for c in name):
            raise _Reject("INVALID_NAME", f"Use 1 to {MAX_INSTANCE_NAME} characters", True, False, msg_id)
        self.store.rename_instance(name)
        await self._send(conn, self._envelope("instance.rename.result", {"instance_name": name}, msg_id=msg_id))
        # Every other phone shows the new name straight away.
        payload = self._envelope("instance.changed", {"instance_name": name,
                                                      "user_name": self.store.get_user_name()})
        self._tell_phones(payload, but=conn)

    async def _user_name_set(self, conn: _Conn, msg_id: Optional[str], data: dict) -> None:
        """What this instance's agents call you (docs/your-name.md); "" clears it."""
        name = " ".join(str(data.get("name") or "").split())
        if len(name) > MAX_USER_NAME or any(ord(c) < 32 for c in name):
            raise _Reject("INVALID_NAME", f"Use up to {MAX_USER_NAME} characters", True, False, msg_id)
        self.store.set_user_name(name)
        if self.name_changed is not None:
            try:
                self.name_changed()  # Hermes' saved chat senders follow the new name (docs/delegation.md)
            except Exception:
                log.debug("Lekora: name change not passed on", exc_info=True)
        await self._send(conn, self._envelope("user.name.set.result", {"user_name": name}, msg_id=msg_id))
        payload = self._envelope("instance.changed", {"instance_name": self.store.get_instance_name(),
                                                      "user_name": name})
        self._tell_phones(payload, but=conn)

    async def broadcast_profiles(self) -> None:
        """Tell every connected phone the agent list changed."""
        payload = self._envelope("profiles.changed", {"profiles": self._profiles(),
                                                      "profile_op_running": self._profile_ops > 0})
        self._tell_phones(payload)

    async def _run_dispatch(self, conn: _Conn, msg_id: Optional[str],
                            profile_id: str, text: str, files: Optional[list] = None,
                            spoken: bool = False, in_call: bool = False, heard: Optional[str] = None,
                            after: Optional[asyncio.Task] = None) -> None:
        try:
            if after is not None and not after.done():
                # A photo or voice note is read from disk first; the text sent after it stays after it.
                await asyncio.wait({after}, timeout=HANDOVER_WAIT)
            extra: dict[str, Any] = {}
            if files:  # only when needed: bridges from before take (profile, text, id)
                extra["files"] = files
            if spoken:
                # Said aloud in a call (recognised on the phone): Hermes' own voice turn.
                extra["spoken"] = True
            if self.voice_replies is not None:
                try:
                    instructions = await self.voice_replies.turn_instructions(profile_id)
                except Exception:
                    log.exception("Lekora: couldn't prepare personality voice")
                    instructions = None
                if in_call:
                    # A hands-free call (docs/voice.md §3): it's a spoken conversation.
                    from .voice_replies import CALL_NOTE
                    instructions = "\n\n".join(part for part in (CALL_NOTE, instructions) if part)
                    if heard is not None:
                        extra["heard"] = heard  # cut off: what of the last reply was heard (docs/voice.md §3)
                if instructions:
                    extra["instructions"] = instructions  # personality voice (docs/voice.md §2)
            note = await self._project_note(profile_id, text)
            if note:  # after any call or voice note, never instead of it
                extra["instructions"] = "\n\n".join(filter(None, (extra.get("instructions"), note)))
            await self._dispatch(profile_id, text, msg_id or str(uuid.uuid4()), **extra)
        except asyncio.CancelledError:
            raise
        except Exception:
            log.exception("Agent dispatch failed")
            try:
                await self._send(conn, self._envelope(
                    "error",
                    {"code": "AGENT_ERROR", "reason": "The agent could not take this message",
                     "recoverable": True},
                    msg_id=msg_id))
            except ConnectionClosed:
                pass
