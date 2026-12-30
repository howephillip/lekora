"""Hermes platform adapter for Lekora.

Written against the plugin contract in Hermes' ``gateway/platforms/ADDING_A_PLATFORM.md``
and its IRC reference adapter. It only imports Hermes modules, so it loads
inside Hermes and is NOT exercised by the fake-Hermes unit tests. It must be
verified in the real-Hermes pass before this feature counts as done.

Mapping: each Lekora profile is a real Hermes profile. Its main chat is the Hermes
chat ``chat_id == profile name``; every other chat of it has its own ``chat_id``
(``<profile>.c-<uid>``, parent ``<profile>``; ``threads.py``, docs/multiple-chats.md),
so Hermes keeps a conversation for each. A ``chat_id`` below is always such a chat
key, and whatever is said about a chat goes back under it. One Hermes gateway serves every
profile; ``hermes_routes.ProfileRouter`` keeps an in-memory route per named
profile so Hermes runs each chat as its profile, and replies come back through
``send(chat_id=profile)``. No Hermes config is written. Every profile is equal. Paired devices are authenticated by Lekora itself, so
the platform is registered ``trusted_inbound`` (no second allow-list/pairing).
"""

from __future__ import annotations

import asyncio
import collections
import dataclasses
import datetime
import functools
import inspect
import json
import logging
import uuid
from pathlib import Path
from typing import Any, Optional

from gateway.config import HomeChannel, Platform
from gateway.platforms.base import BasePlatformAdapter, SendResult
from gateway.platforms.event import MessageEvent, MessageType

from . import hermes_logins, hermes_streaming
from . import project_files_tool, threads
from .agent_bridge import SKILL_CATEGORY, SKILL_NAME, AgentBridge, ensure_skill, install_command
from .heard import unheard_note
from .hermes_files import TOOL_NAME, TOOL_SCHEMA, TOOLSET, inbound_media, send_file_async, send_file_tool
from .hermes_routes import DEFAULT_PROFILE_ID, ProfileRouter, check_routed
from .prompts import CARD_MESSAGE_PREFIX, MODEL_PICKER_PREFIX, Resolvers
from .streaming import LiveReplies
from .plugin import LekoraAlreadyRunning, LekoraConfig, LekoraService, UnsupportedHermesVersion
from . import profiles as _profiles
from .profiles import named_profile_in_scope

logger = logging.getLogger(__name__)

PLATFORM_NAME = "lekora"
# While another app's turn runs in a chat's conversation, the message waits and is offered again this often.
CLAIM_EVERY = 2.0
# Messages still waiting when Hermes stops, in Lekora's store: handed over at the next start.
WAITING_META = "waiting_messages"
STOPPED_WAITING = "Stopped waiting. What was waiting wasn't given to the agent."
OTHER_APP_GOES_ON = " The reply running in the other app keeps going."
NOT_HANDED_OVER = "A waiting message couldn't be given to the agent. Please send it again."


@dataclasses.dataclass
class _Held:
    """A message on its way to Hermes. ``said``: what ``deliver_to_agent`` was given, saved while it waits;
    ``event``: what Hermes gets (None: read back from the store, built when its turn comes)."""
    said: dict
    event: Optional[MessageEvent] = None
    saved: bool = False


def _is_stop(said: dict) -> bool:
    return not said.get("files") and str(said.get("text") or "").split()[:1] == ["/stop"]


@functools.lru_cache(maxsize=1)
def _approvals_have_ids() -> bool:
    """Whether this Hermes can list its waiting approvals and answer one by its id."""
    from tools import approval
    return (hasattr(approval, "list_gateway_approvals")
            and "request_id" in inspect.signature(approval.resolve_gateway_approval).parameters)


def _hermes_resolvers() -> Resolvers:
    """Hermes' own answer functions for approvals and questions (docs/prompts.md)."""
    def approve(session_key: str, choice: str, reason: Optional[str], request_id: Optional[str]) -> int:
        from tools.approval import resolve_gateway_approval
        if request_id is None:
            return resolve_gateway_approval(session_key, choice, reason=reason)  # the oldest one waiting
        return resolve_gateway_approval(session_key, choice, reason=reason, request_id=request_id)

    def approval_request(session_key: str, command: str, description: str, smart_denied: bool,
                         taken: frozenset) -> Optional[str]:
        # Hermes doesn't hand the id to the platform, but the request is already on its list by the time
        # it asks: the one with this text that has no card yet.
        if not _approvals_have_ids():
            return None
        from gateway.platforms.base_exec_approval import ea_default_reason_text
        from gateway.run import _redact_approval_command
        from tools.approval import list_gateway_approvals
        no_reason = ea_default_reason_text()
        for request in list_gateway_approvals(session_key):
            if (request.get("request_id") and request["request_id"] not in taken
                    and _redact_approval_command(request.get("command", "")) == command
                    and (request.get("description") or no_reason) == (description or no_reason)
                    and bool(request.get("smart_denied")) == smart_denied):
                return str(request["request_id"])
        logger.warning("Lekora: couldn't tell which waiting approval a card is about; answering in order")
        return None

    def answer(clarify_id: str, text: str) -> bool:
        from tools.clarify_gateway import resolve_gateway_clarify
        return resolve_gateway_clarify(clarify_id, text)

    def approval_timeout() -> Optional[int]:
        from gateway.platforms.base_exec_approval import approval_timeout_seconds
        return approval_timeout_seconds()

    async def confirm(session_key: str, confirm_id: str, choice: str) -> tuple[bool, Optional[str]]:
        from tools import slash_confirm
        entry = slash_confirm.get_pending(session_key)
        if not entry or entry.get("confirm_id") != confirm_id or slash_confirm.clear_if_stale(session_key):
            return False, None
        return True, await slash_confirm.resolve(session_key, confirm_id, choice)

    def waiting(kind: str, session_key: str, clarify_id: Optional[str]) -> Optional[bool]:
        if kind == "approval":
            if clarify_id:  # this one, not just any in the chat
                from tools.approval import list_gateway_approvals
                return any(request.get("request_id") == clarify_id for request in list_gateway_approvals(session_key))
            from tools.approval import has_blocking_approval
            return has_blocking_approval(session_key)
        if kind == "confirm":
            from tools import slash_confirm
            entry = slash_confirm.get_pending(session_key)
            return bool(entry and entry.get("confirm_id") == clarify_id)
        from tools.clarify_gateway import get_pending
        return get_pending(clarify_id or "") is not None

    def model_warning(model: str, provider: str) -> Optional[str]:
        # The same check Hermes' own Telegram/Discord pickers run before switching.
        from hermes_cli.model_selection_guards import combined_selection_warning
        warning = combined_selection_warning(model, provider=provider)
        return warning.message if warning is not None else None

    return Resolvers(approve=approve, answer=answer, approval_timeout=approval_timeout,
                     waiting=waiting, confirm=confirm, model_warning=model_warning,
                     approval_request=approval_request)


def _hermes_version() -> Optional[str]:
    try:
        import hermes_cli
        return str(hermes_cli.__version__)
    except Exception:  # pragma: no cover - depends on the Hermes install
        return None


# The running adapter and its event loop, for the lekora_send_file tool (docs/files.md).
_ACTIVE: Optional[tuple["LekoraAdapter", asyncio.AbstractEventLoop]] = None


def _hermes_cache(data: bytes, name: str, mime: str):
    """Hermes' own media cache (gateway.platforms.base.cache_media_bytes)."""
    from gateway.platforms.base import cache_document_from_bytes, cache_media_bytes
    cached = cache_media_bytes(data, filename=name, mime_type=mime)
    if cached is None:  # an "image" Hermes can't read: still give it to the agent, as a file
        return cache_document_from_bytes(data, name), mime or "application/octet-stream", "document"
    return cached.path, cached.media_type, cached.kind


def _local_path(url: str) -> Optional[str]:
    if url.startswith("file://"):
        from urllib.parse import unquote, urlparse
        return unquote(urlparse(url).path)
    if url.startswith("/"):
        return url
    return None


def _lekora_session() -> bool:
    """The tool is only offered in Lekora chats."""
    try:
        from gateway.session_context import get_session_env
        return get_session_env("HERMES_SESSION_PLATFORM") == PLATFORM_NAME
    except Exception:
        return False


def _helpers_target():
    """Where Hermes' delegation events go: the running Lekora's Delegated cards and its loop."""
    active = _ACTIVE
    if not active or active[0]._service is None or active[0]._service.gateway is None:
        return None
    return active[0]._service.gateway.delegations, active[1]


def _login_cards():
    """The running Lekora's login cards, or None (Hermes then behaves as without Lekora)."""
    active = _ACTIVE
    service = active[0]._service if active else None
    return getattr(service, "logins", None)


def _send_file_handler(args: dict, **_kwargs) -> str:
    from gateway.session_context import get_session_env
    active = _ACTIVE
    return send_file_tool(
        args, platform=get_session_env("HERMES_SESSION_PLATFORM"), chat_id=get_session_env("HERMES_SESSION_CHAT_ID"),
        deliver=active[0]._tool_deliver if active else None, loop=active[1] if active else None,
        validate=BasePlatformAdapter.validate_media_delivery_path)


def _artifact_handler(name: str):
    """Artifacts tools (docs/artifacts.md), run in Hermes' tool thread."""
    def handler(args: dict, **_kwargs) -> str:
        from gateway.session_context import get_session_env
        from .artifacts import run_tool
        active = _ACTIVE
        service = None
        if active and active[0]._service is not None and active[0]._service.gateway is not None:
            service = active[0]._service.gateway.artifacts
        return run_tool(name, args or {}, platform=get_session_env("HERMES_SESSION_PLATFORM"),
                        chat_id=get_session_env("HERMES_SESSION_CHAT_ID"), service=service,
                        loop=active[1] if active else None)
    return handler


def _project_files_handler(args: dict, **_kwargs) -> str:
    """lekora_project_files (docs/projects.md), run in Hermes' tool thread."""
    from gateway.session_context import get_session_env
    active = _ACTIVE
    service = active[0]._service if active else None
    return project_files_tool.run_tool(
        args or {}, platform=get_session_env("HERMES_SESSION_PLATFORM"),
        chat_id=get_session_env("HERMES_SESSION_CHAT_ID"), gateway=service.gateway if service else None)


def _hermes_boards():
    """Hermes' own board (docs/kanban.md); None on a Hermes without one."""
    try:
        from .kanban import HermesBoards
        return HermesBoards()
    except Exception:
        logger.info("Lekora: this Hermes has no kanban board; the Board is unavailable")
        return None


def _hermes_helpers():
    """Hermes' running sub-agent list and Stop (docs/delegation.md); None on a Hermes without them."""
    try:
        from tools.delegate_tool_registry import interrupt_subagent, list_active_subagents  # noqa: F401
        from .hermes_delegation import HermesHelpers
        return HermesHelpers()
    except Exception:
        logger.info("Lekora: this Hermes can't list its sub-agents; Delegated cards show less")
        return None


def _hermes_schedules():
    """Hermes' own cron code (docs/scheduler.md); None on a Hermes without it."""
    try:
        from .schedules import HermesSchedules
        return HermesSchedules()
    except Exception:
        logger.info("Lekora: this Hermes' scheduler can't be reached; Schedules are unavailable")
        return None


def _switches_here():
    """Whether a Hermes toolset can be switched per app, for Lekora chats: ``check(key) -> bool``. By Hermes'
    own lists: some belong to one app only (Discord's), and some are a setting for all of Hermes (``stt``),
    which its own checklist leaves out too. Hermes versions without those lists: the ones known today."""
    try:
        from hermes_cli.toolset_scope import toolset_allowed_for_platform as allowed
    except ImportError:
        def allowed(key: str, platform: str) -> bool:
            return key not in ("discord", "discord_admin")
    try:
        from hermes_cli.tools_config import _CONFIG_ONLY_TOOLSETS as settings
    except ImportError:
        settings = {"stt"}
    return lambda key: key not in settings and allowed(key, PLATFORM_NAME)


class LekoraAdapter(BasePlatformAdapter):
    # Streaming (docs/streaming.md): Hermes sends the first words, then edits the message.
    SUPPORTS_MESSAGE_EDITING = True
    REQUIRES_EDIT_FINALIZE = True       # always told when a message is sealed
    MAX_MESSAGE_LENGTH = 100_000        # the phone shows long replies in one bubble
    supports_status_text = True         # "Searching the web…" in the working indicator

    def __init__(self, config, **kwargs):
        super().__init__(config=config, platform=Platform(PLATFORM_NAME))
        self._cfg = LekoraConfig.from_extra(getattr(config, "extra", {}) or {})
        self._service: Optional[LekoraService] = None
        self._router = ProfileRouter(lambda: self.gateway_runner, PLATFORM_NAME)
        self._router.extra_chats = lambda: self._groups().member_chats() if self._groups() is not None else []
        # Lekora's tools for every agent, through the lekora command (docs/agent-command.md).
        self._bridge: Optional[AgentBridge] = None
        self._command: Optional[str] = None
        self._skilled: set[str] = set()
        self._live = LiveReplies(
            lambda: self._service.gateway if self._service is not None else None,
            cursor=lambda: hermes_streaming.cursor_of(self.gateway_runner))
        self._unheard: dict[str, str] = {}  # by Hermes chat: a note waiting for the turn it goes with
        self._lanes: Optional[Any] = None  # Hermes' side of several chats per agent (hermes_lanes.py)
        # By chat: the messages not yet with Hermes, in the order they came, and the task handing them over.
        self._waiting: dict[str, collections.deque[_Held]] = {}
        self._drains: dict[str, asyncio.Task] = {}
        self._stopping = False
        # A copy started inside another agent's profile stays idle (see connect), so it
        # must not become that agent's home channel either: its job output would be lost.
        if named_profile_in_scope(getattr(self, "_owner_profile", None)) is None:
            self._set_in_memory_home_channel(config)

    def _groups(self):
        gateway = self._service.gateway if self._service is not None else None
        return getattr(gateway, "groups", None) if gateway is not None else None

    def _agent_of(self, chat_id: str) -> str:
        """The profile a Lekora chat belongs to: its main chat's, another of its chats'
        (docs/multiple-chats.md) or a group member's (docs/group-chats.md)."""
        member = self._group_member(chat_id)
        return member if member else threads.agent_of(chat_id)

    def _group_member(self, chat_id: str) -> Optional[str]:
        """The profile, when this Hermes chat is a member's chat of a group."""
        groups = self._groups()
        parsed = groups.parse_chat(chat_id) if groups is not None else None
        return parsed[1] if parsed else None

    def _registry(self) -> Optional[threads.ChatRegistry]:
        """Which conversation each chat is on; None when there's one chat per agent."""
        gateway = self._service.gateway if self._service is not None else None
        return getattr(gateway, "threads", None) if gateway is not None else None

    def _source(self, chat_id: str):
        """Who Hermes sees for a chat (``threads.source_fields``); the sender is always the user."""
        return self.build_source(**threads.source_fields(chat_id), user_id="lekora-owner",
                                 user_name=self._user_name())

    def _hermes_analytics(self):
        """Hermes' usage records and account checks (docs/analytics.md); None without them."""
        try:
            from .hermes_store import modern
            if not modern():
                from hermes_state import SessionDB  # noqa: F401
            from .hermes_analytics import HermesAnalytics
            return HermesAnalytics(self._profile_home)
        except Exception:
            logger.info("Lekora: this Hermes can't be read for usage; Analytics is unavailable")
            return None

    def _hermes_live(self):
        """Hermes' GPT-Live settings and keys for live calls (docs/live-calls.md); None without them."""
        try:
            from tools import voice_live  # noqa: F401
            from .hermes_live import HermesLive
            names = lambda pid: next((p.get("name") or pid for p in self._cfg.current_profiles()  # noqa: E731
                                      if p["profile_id"] == self._agent_of(pid)), self._agent_of(pid))
            return HermesLive(self._profile_home, names)
        except Exception:
            logger.info("Lekora: this Hermes has no live voice support")
            return None

    def _hermes_mcp(self):
        """Hermes' own MCP helpers, per agent (docs/mcp.md); None on a Hermes without them."""
        try:
            from hermes_cli.mcp_config import _save_mcp_server  # noqa: F401
            from .hermes_mcp import HermesMcp
            return HermesMcp(self._profile_home, runner=lambda: self.gateway_runner)
        except Exception:
            logger.info("Lekora: this Hermes can't manage MCP servers from Lekora")
            return None

    def _hermes_private(self):
        """Private projects (docs/private.md). The sealed room checks this Hermes itself (``support``)."""
        try:
            from .private_gateway import hermes_support
        except Exception:
            logger.info("Lekora: private chats can't load here")
            return None
        return {"support": hermes_support}

    def _hermes_restart(self):
        """Restarting Hermes as its own /restart does (docs/restart.md); None where it can't be."""
        from .restart import Restart
        return Restart.from_hermes(lambda: self.gateway_runner)

    def _hermes_keys(self):
        """Hermes' own key writer (docs/keys.md); None on a Hermes without it."""
        try:
            from .hermes_keys import HermesKeys
            return HermesKeys()
        except Exception:
            logger.info("Lekora: this Hermes has no key writer Lekora can use; the Keys screen is unavailable")
            return None

    def _hermes_setup(self):
        """The setup wizard's checks (docs/setup-wizard.md); None on a Hermes without what they need."""
        try:
            from .hermes_setup import HermesSetup
            return HermesSetup()
        except Exception:
            logger.info("Lekora: the setup wizard can't choose AI models on this Hermes")
            return None

    def _hermes_vault(self):
        """Hermes' credential vault (docs/vault.md); None on a Hermes without it."""
        try:
            from .hermes_vault import HermesVault
            return HermesVault()
        except Exception:
            logger.info("Lekora: this Hermes has no credential vault; the Vault screen is unavailable")
            return None

    def _sign_in_pages(self):
        """Looks up each saved login's sign-in page (docs/vault.md), with Hermes' browser and its model."""
        try:
            from .hermes_login_page import checker
            return checker(lambda: getattr(_PLUGIN_CTX, "llm", None))
        except Exception:
            logger.info("Lekora: saved logins' sign-in pages won't be checked on this Hermes")
            return None

    def _hermes_lanes(self):
        """Hermes' side of several chats per agent (docs/multiple-chats.md); None on a Hermes without the
        session authority it needs, and then each agent has one chat, as before."""
        try:
            from gateway.session_authorities import authority_for_home  # noqa: F401
            from gateway.session_contract import SessionRef  # noqa: F401
            from .hermes_lanes import HermesLanes
            from .hermes_store import modern
            if not modern():
                from hermes_state_runtime import list_session_admissions  # noqa: F401
        except Exception:
            logger.info("Lekora: this Hermes can't keep several chats per agent; each agent has one")
            return None
        return HermesLanes(lambda: self.gateway_runner, self.build_source, self._profile_home, self._user_name)

    def group_chats_changed(self) -> None:
        """Groups changed: their members' chats get (or lose) their in-memory routes."""
        self.offered_profiles()

    def offered_profiles(self) -> list[dict]:
        """Profiles for the phone, refreshing the in-memory routes on every call (each
        phone connect and message), so new or deleted Hermes profiles need no restart."""
        profiles = self._cfg.current_profiles()
        self._ensure_skills(p["profile_id"] for p in profiles)
        return self._router.offered(profiles)

    def _ensure_skills(self, profile_ids) -> None:
        """Lekora's lekora-tools skill for each agent, once per start (and for new agents as they appear)."""
        if self._command is None:
            return
        for profile_id in profile_ids:
            if profile_id in self._skilled:
                continue
            self._skilled.add(profile_id)
            try:
                if ensure_skill(self._profile_home(profile_id), self._command):
                    logger.info("Lekora: %s has Lekora's lekora-tools skill (artifacts and files by command)", profile_id)
            except Exception as exc:
                logger.warning("Lekora: couldn't give %s Lekora's skill: %s", profile_id, exc)

    async def _bridge_run(self, tool: str, args: dict, chat_id: str) -> str:
        """A lekora command's request, run as the matching tool would in that chat."""
        if self._service is None or self._service.gateway is None:
            return json.dumps({"success": False, "error": "Lekora isn't running"})
        if tool == TOOL_NAME:
            return await send_file_async(args, chat_id, self._tool_deliver, BasePlatformAdapter.validate_media_delivery_path)
        if tool == project_files_tool.TOOL_NAME:
            return await asyncio.to_thread(project_files_tool.project_files, args, chat_id,
                                           getattr(self._service.gateway, "projects", None))
        from .artifacts import call_tool
        return await call_tool(tool, args, chat_id, self._service.gateway.artifacts)

    async def _start_bridge(self) -> None:
        try:
            folder = Path(self._service.gateway.store.path).parent / "lekora-command"
            self._bridge = AgentBridge(folder, self._bridge_run)
            await self._bridge.start()
            self._command = install_command(folder)
            self._skilled.clear()
            self.offered_profiles()
        except Exception as exc:
            logger.warning("Lekora: the lekora command for agents couldn't start: %s", exc)
            self._bridge = None

    def _set_in_memory_home_channel(self, config) -> None:
        """Stop Hermes' "no home channel is set" notice on the first message.

        Kept in memory only: nothing is written to the user's Hermes config.
        Scheduled-job output with no explicit target goes to the first profile.
        """
        try:
            profiles = self._cfg.current_profiles()
            if getattr(config, "home_channel", None) or not profiles:
                return
            first = profiles[0]
            config.home_channel = HomeChannel(
                platform=Platform(PLATFORM_NAME),
                chat_id=first["profile_id"], name=first["name"])
        except Exception as exc:  # never block startup over a cosmetic notice
            logger.debug("Lekora: could not set in-memory home channel: %s", exc)

    def _set_home_channel_for_hermes(self) -> None:
        """The same on the gateway's own settings: Hermes 1.x hands each copy its own, and looks at those."""
        try:
            platforms = getattr(getattr(self.gateway_runner, "config", None), "platforms", None) or {}
            mine = platforms.get(Platform(PLATFORM_NAME))
            if mine is not None:
                self._set_in_memory_home_channel(mine)
        except Exception as exc:  # never block startup over a cosmetic notice
            logger.debug("Lekora: could not set the gateway's home channel: %s", exc)

    async def handle_message(self, event) -> None:
        """Hermes 1.x reads its settings again whenever they change (choosing a model is enough) and
        drops what was only in memory, so the home channel goes back before every message."""
        self._set_home_channel_for_hermes()
        await super().handle_message(event)

    def _commands_for(self, profile_id: str) -> list[dict]:
        """The slash commands this agent can use, from Hermes' own lists (in its profile)."""
        from .hermes_commands import list_commands
        return list_commands(self._profile_home(profile_id))

    def _settings_for(self, chat_id: str) -> dict:
        """A chat's current settings, read from Hermes (docs/chat-settings.md)."""
        from .hermes_settings import read_settings
        return read_settings(self.gateway_runner, self._source(chat_id), self._profile_home(chat_id))

    def _user_name(self) -> str:
        """Who the agents are talking to: the name chosen in the app (docs/your-name.md).
        Hermes shows it to the agent as the user; the user id stays the same."""
        from .store import DEFAULT_USER_NAME
        store = self._service.gateway.store if self._service is not None else None
        return store.user_name_for_agents() if store is not None else DEFAULT_USER_NAME

    def _profile_home(self, profile_id: str) -> Path:
        """An agent's Hermes folder; any of its chats' keys does too."""
        from .profiles import profile_home
        root = Path(self._cfg.hermes_root) if self._cfg.hermes_root else None
        return profile_home(self._agent_of(profile_id), root)

    def _hermes_voice_for(self, profile_id: str) -> dict:
        """Which voice this agent's Hermes settings use and whether Hermes can speak with it
        (built in, command provider or plugin provider; docs/voice.md §2). Read only."""
        from gateway.run import _profile_runtime_scope
        from tools.tts_tool import _get_provider, _load_tts_config, check_tts_requirements
        with _profile_runtime_scope(self._profile_home(profile_id), hydrate_secrets=True):
            provider = _get_provider(_load_tts_config())
            return {"provider": provider, "available": bool(check_tts_requirements())}

    def _speak_as(self, profile_id: str, text: str) -> list[Path]:
        """Text in this agent's Hermes voice: its audio file(s), in order (Hermes' own
        text_to_speech splits long text into several)."""
        import json as _json
        from gateway.run import _profile_runtime_scope
        from tools.tts_tool import text_to_speech_tool
        with _profile_runtime_scope(self._profile_home(profile_id), hydrate_secrets=True):
            result = _json.loads(text_to_speech_tool(text))
        paths = result.get("file_paths") or ([result["file_path"]] if result.get("file_path") else [])
        if not result.get("success") or not paths:
            raise RuntimeError(result.get("error") or "no audio")
        return [Path(p) for p in paths]

    def _hermes_streamer_for(self, profile_id: str):
        """(label, speak) when Hermes can stream this agent's own voice (its streaming voices:
        ElevenLabs, OpenAI-compatible, Gemini, xAI, plugin voices that stream); else None.
        Uses the agent's Hermes settings and keys as they are (docs/voice.md §4). Read only."""
        from gateway.run import _profile_runtime_scope
        from tools.tts_streaming import resolve_streaming_provider
        from tools.tts_tool import _get_provider, _load_tts_config
        home = self._profile_home(profile_id)
        with _profile_runtime_scope(home, hydrate_secrets=True):
            config = _load_tts_config()
            if resolve_streaming_provider(config) is None:
                return None
            provider = _get_provider(config)

        def speak(text: str):
            from tools.tts_text_normalize import prepare_spoken_text

            def chunks():
                # Each sentence gets a fresh streamer, all of it inside the agent's settings.
                with _profile_runtime_scope(home, hydrate_secrets=True):
                    streamer = resolve_streaming_provider(_load_tts_config())
                    if streamer is None:
                        raise RuntimeError("Hermes can no longer stream this voice")
                    for chunk in streamer.stream(prepare_spoken_text(text) or text):
                        holder["rate"] = streamer.sample_rate
                        yield chunk
            holder = {"rate": 24000}
            iterator = chunks()
            first = next(iterator, b"")  # the real rate is known after the first chunk

            def rest():
                if first:
                    yield first
                yield from iterator
            return holder["rate"], rest()
        return f"Hermes ({provider})", speak

    def _session_key_for(self, chat_id: str) -> Optional[str]:
        """Hermes' routing key for a Lekora chat (its conversations hang off it)."""
        runner = self.gateway_runner
        if runner is None:
            return None
        source = runner._normalize_source_for_session_key(self._source(chat_id))
        return runner._session_key_for_source(source)

    def _sync_chat_origin(self, chat_id: str) -> bool:
        """Hermes saves who sent a chat's first message as the chat's origin and keeps it through
        every New Chat. It hands finished background work (sub-agents, processes) back to the agent
        only when that origin matches the sender of the user's messages, so an origin saved before
        the user chose their name (or tagged with the default profile, which its messages never
        carry) made every such result bounce (docs/delegation.md). Keep the origin in step with
        what Lekora sends. Hermes internals: re-check on upgrades."""
        runner = self.gateway_runner
        key = self._session_key_for(chat_id)
        store = getattr(runner, "session_store", None) if runner is not None else None
        if not key or store is None:
            return False
        try:
            entry = store.lookup_by_session_key(key)
            origin = getattr(entry, "origin", None)
            name = self._user_name()
            # A named agent's messages carry its profile (its route); the default agent's carry none.
            agent = self._agent_of(chat_id)
            profile = None if agent == DEFAULT_PROFILE_ID else agent
            if origin is None or (getattr(origin, "user_name", None) == name
                                  and getattr(origin, "profile", None) == profile):
                return False
            with store._lock:
                origin.user_name = name
                origin.profile = profile
            store._save_entry(key)
            logger.info("Lekora: %s now carries the user's name, so finished work can reach it", chat_id)
            return True
        except Exception:
            logger.debug("Lekora: couldn't update %s's chat origin", chat_id, exc_info=True)
            return False

    def sync_chat_origins(self) -> None:
        """Every chat of every agent (at start, and when the user's name changes)."""
        registry = self._registry()
        for profile in self.offered_profiles():
            agent = profile["profile_id"]
            others = [c.key for c in registry.list(agent) if c.key != agent] if registry is not None else []
            for chat_id in [agent, *others]:
                self._sync_chat_origin(chat_id)

    def _remember_conversation(self, chat_id: str) -> None:
        """After a turn: the conversation the chat is on now (compaction and /new move it), so it can
        be put back on it should Hermes drop the route (``threads.ChatRegistry``)."""
        registry = self._registry()
        if registry is None or self._group_member(chat_id) or not registry.is_known(chat_id):
            return
        session_id = self._current_session_for(chat_id)
        other = registry.remember(chat_id, session_id) if session_id else None
        if other is not None:
            logger.warning("Lekora: %s and %s are on one Hermes conversation; only one of them gets replies",
                           chat_id, other)

    def _current_session_for(self, profile_id: str) -> Optional[str]:
        """The Hermes conversation this chat is on now (in memory; docs/chats.md). Read only."""
        runner = self.gateway_runner
        key = self._session_key_for(profile_id)
        store = getattr(runner, "session_store", None) if runner is not None else None
        if not key or store is None:
            return None
        entry = store.lookup_by_session_key(key)
        return entry.session_id if entry else None

    def _starts_fresh(self, profile_id: str) -> bool:
        """Whether Hermes will answer this agent's next message in a new conversation (it marks a
        stuck chat's route suspended): then it isn't in the current chat's project. Read only; Hermes
        internals: re-check on upgrades."""
        runner = self.gateway_runner
        key = self._session_key_for(profile_id)
        store = getattr(runner, "session_store", None) if runner is not None else None
        entry = store.lookup_by_session_key(key) if key and store is not None else None
        if entry is None:
            return False
        reason = getattr(store, "_route_reset_reason", None)
        return bool(reason(entry)) if callable(reason) else bool(getattr(entry, "suspended", False))

    def _repin_project(self, profile_id: str, session_id: str, note: Optional[str]) -> None:
        """For turns Hermes starts itself (a helper finished) it reuses the last message's per-turn
        instruction, kept in memory and on the chat's route. After a project change, swap the project note
        in both copies and leave the rest. Hermes internals: does nothing if they aren't there.
        """
        from .projects import renote
        runner = self.gateway_runner
        key = self._session_key_for(profile_id)
        store = getattr(runner, "session_store", None) if runner is not None else None
        peek, make = getattr(runner, "_peek_session_state", None), getattr(runner, "_session_state", None)
        if not key or store is None or not callable(peek) or not callable(make):
            return
        if self._current_session_for(profile_id) != session_id:
            return  # moved on: what's kept is another chat's
        read, write = getattr(store, "get_prompt_pin", None), getattr(store, "set_prompt_pin", None)
        saved = read(key, expected_session_id=session_id) if callable(read) else None
        conversation = getattr(peek(key), "conversation", None)
        kept = getattr(conversation, "channel_pin", None)
        if kept is None and saved is not None:
            kept = (saved.get("channel_prompt"), saved.get("parent_chat_id"))  # after a restart
        if not isinstance(kept, tuple) or len(kept) != 2:
            return  # no turn yet to reuse
        prompt = renote(kept[0], note)
        if prompt != kept[0]:
            conversation = getattr(make(key), "conversation", None)
            if conversation is None or not hasattr(conversation, "channel_pin"):
                return
            conversation.channel_pin = (prompt, kept[1])  # never None: Hermes would restore the old one
        if saved is not None and callable(write) and renote(saved.get("channel_prompt"), note) != saved.get("channel_prompt"):
            write(key, {**saved, "channel_prompt": renote(saved.get("channel_prompt"), note)},
                  expected_session_id=session_id)

    def _chat_sessions_for(self, profile_id: str, limit: int) -> dict:
        """This chat's Hermes conversations, newest first (title, start, end). Read only."""
        from gateway.run import _profile_runtime_scope
        from .hermes_store import open_records
        key = self._session_key_for(profile_id)
        home = self._profile_home(profile_id)
        if not key or not (home / "state.db").is_file():
            return {}
        with _profile_runtime_scope(home, hydrate_secrets=False):
            db = open_records(home)
            try:
                rows = db.list_sessions_rich(source=PLATFORM_NAME, session_key=key, limit=limit)
            finally:
                close = getattr(db, "close", None)
                if callable(close):
                    close()
        return {"current": self._current_session_for(profile_id),
                "sessions": [{k: row.get(k) for k in ("id", "title", "preview", "started_at", "ended_at",
                                                     "last_active", "message_count")} for row in rows]}

    def _chat_records(self):
        """Every agent's conversations from every app, read-only (docs/continuity.md); None without Hermes' SessionDB."""
        try:
            from .hermes_store import modern
            if not modern():
                from hermes_state import SessionDB  # noqa: F401
            from .hermes_chats import HermesRecords
        except Exception:
            logger.info("Lekora: Hermes' session records can't be read here; chats from other apps won't show")
            return None

        def key(profile_id: str) -> Optional[str]:
            try:
                return self._session_key_for(profile_id)
            except Exception:
                return None
        def writer(profile_id: str):
            """The running gateway's own SessionDB for this agent (Hermes' authority for its home), so a
            delete goes through the one writer Hermes already has. None: open one normally."""
            runner = self.gateway_runner
            if runner is None:
                return None
            from gateway.session_authorities import authority_for_home
            from .hermes_store import records_of
            return records_of(authority_for_home(runner, self._profile_home(profile_id)))

        def deleted(profile_id: str, session_id: str) -> None:
            """After Hermes deleted a conversation: drop the gateway's routing entries for it, as Hermes'
            own API delete does, or the next message on such a route would bring it back."""
            runner = self.gateway_runner
            store = getattr(runner, "session_store", None) if runner is not None else None
            remove = getattr(store, "remove_by_session_id", None)
            if callable(remove):
                remove(session_id)
        return HermesRecords(self._profile_home, lekora_key=key, writer=writer, deleted=deleted)

    async def _resume_check(self, chat_id: str, session_id: str) -> Optional[str]:
        """Hermes' own /resume access check for ``/resume <id> --all`` from this Lekora chat
        (gateway/slash_commands_session.py): None when allowed, else Hermes' own refusal words.
        Hermes internals: re-check on upgrades. Any doubt: None (the real /resume decides)."""
        runner = self.gateway_runner
        check = getattr(runner, "_resume_target_allowed", None) if runner is not None else None
        if check is None:
            return None
        try:
            source = runner._normalize_source_for_session_key(self._source(chat_id))
            if await check(source, session_id, allow_override=True):
                return None
            from agent.i18n import t
            return t("gateway.resume.blocked_not_owner", name=session_id)
        except Exception:
            logger.debug("Lekora: couldn't ask Hermes whether %s may be continued", session_id, exc_info=True)
            return None

    def _refresh_continuity(self) -> bool:
        """After ``continuity.allow`` wrote Default's config.yaml: the running gateway reads command
        permissions from the config it loaded at start (gateway/slash_access.py ``policy_for_runner_source``),
        and Hermes has no in-process config reload. So the two admin lists, parsed by Hermes' own
        ``PlatformConfig.from_dict`` from the file just written, are copied into the running gateway's
        Lekora platform settings (only those two keys). True when it took; False = restart Hermes."""
        from gateway.config import PlatformConfig
        from hermes_cli.config import read_user_config_raw
        from .continuity import ADMIN_KEYS
        runner = self.gateway_runner
        if runner is None:
            return False
        raw = read_user_config_raw(self._profile_home(DEFAULT_PROFILE_ID) / "config.yaml") or {}
        block = (raw.get("platforms") or {}).get(PLATFORM_NAME) or {}
        extra = PlatformConfig.from_dict(block).extra if isinstance(block, dict) else {}
        targets = []
        for config in (getattr(runner, "config", None),
                       (getattr(runner, "_profile_configs", None) or {}).get(DEFAULT_PROFILE_ID)):
            platforms = getattr(config, "platforms", None)
            live = platforms.get(Platform(PLATFORM_NAME)) if platforms is not None else None
            if live is not None and all(live is not t for t in targets):
                targets.append(live)
        if getattr(self, "config", None) is not None and all(self.config is not t for t in targets):
            targets.append(self.config)
        if not targets:
            return False
        for live in targets:
            for key in ADMIN_KEYS:
                if key in extra:
                    live.extra[key] = extra[key]
        logger.info("Lekora: the running Hermes now lists lekora-owner as an admin for Lekora chats")
        return True

    def _env_value_for(self, profile_id: str, names: tuple):
        """(name, value) of the first of ``names`` set for this agent (its Hermes .env). Read only."""
        from gateway.run import _profile_runtime_scope
        from hermes_cli.config import get_env_value
        with _profile_runtime_scope(self._profile_home(profile_id), hydrate_secrets=True):
            for name in names:
                value = (get_env_value(name) or "").strip()
                if value:
                    return name, value
        return None

    def _tools_for(self, profile_id: str) -> dict:
        """The agent's toolsets as Hermes resolves them for Lekora chats, and the lists saved
        for its other chat platforms (to copy from). Read only (docs/agent-tools.md)."""
        from gateway.run import _profile_runtime_scope
        from hermes_cli.config import load_config
        from hermes_cli.tools_config import (CONFIGURABLE_TOOLSETS, _get_platform_tools,
                                             _get_plugin_toolset_keys, _toolset_label)
        with _profile_runtime_scope(self._profile_home(profile_id), hydrate_secrets=False):
            config = load_config()
            enabled = _get_platform_tools(config, PLATFORM_NAME, include_default_mcp_servers=False)
            is_switch = _switches_here()
            entries = [(key, label, description) for key, label, description in CONFIGURABLE_TOOLSETS if is_switch(key)]
            known = {key for key, _, _ in entries}
            entries += [(key, _toolset_label(key), "") for key in sorted(_get_plugin_toolset_keys())
                        if key not in known and is_switch(key)]
            saved = config.get("platform_toolsets") or {}
            elsewhere = {}
            for platform in saved:
                if platform != PLATFORM_NAME:
                    try:
                        elsewhere[str(platform)] = sorted(filter(is_switch, _get_platform_tools(
                            config, str(platform), include_default_mcp_servers=False)))
                    except Exception:
                        continue
            skills = config.get("skills") if isinstance(config.get("skills"), dict) else {}
            off = SKILL_NAME in (skills.get("disabled") or [])
        has = (self._profile_home(profile_id) / "skills" / SKILL_CATEGORY / SKILL_NAME / "SKILL.md").is_file()
        return {"toolsets": [{"key": key, "label": label, "description": description, "enabled": key in enabled}
                             for key, label, description in entries],
                "elsewhere": elsewhere,
                # Lekora's own tools reach every agent through its skill (docs/agent-command.md).
                "lekora_skill": "off" if has and off else "on" if has else "missing"}

    def _set_tools_for(self, profile_id: str, enable: list, disable: list) -> None:
        """Changes the agent's tools in Lekora chats with Hermes' own save (as `hermes tools
        enable|disable --platform lekora` does), in that agent's settings. The caller backs up first."""
        from gateway.run import _profile_runtime_scope
        from hermes_cli.config import load_config
        from hermes_cli.tools_config import _get_platform_tools, _save_platform_tools
        with _profile_runtime_scope(self._profile_home(profile_id), hydrate_secrets=False):
            config = load_config()
            current = _get_platform_tools(config, PLATFORM_NAME, include_default_mcp_servers=False)
            _save_platform_tools(config, PLATFORM_NAME, (set(current) | set(enable)) - set(disable))

    def _persona_for(self, profile_id: str, preset: Optional[str] = None) -> str:
        """Who's speaking, for personality voice. A Hermes personality by name (catgirl, hype…,
        as listed in the agent's Hermes settings); else the agent's own: its SOUL.md and active
        personality (or system prompt). Read only."""
        from gateway.run import _profile_runtime_scope
        from hermes_cli.config import load_config
        from hermes_cli.personality import resolve_ephemeral_system_prompt, resolve_personality
        home = self._profile_home(profile_id)
        if preset:
            with _profile_runtime_scope(home, hydrate_secrets=False):
                return resolve_personality(preset, load_config())[1]
        parts = []
        soul = home / "SOUL.md"
        if soul.is_file():
            parts.append(soul.read_text(encoding="utf-8", errors="replace")[:6000])
        with _profile_runtime_scope(home, hydrate_secrets=False):
            overlay = resolve_ephemeral_system_prompt(load_config())
        if overlay:
            parts.append(overlay[:3000])
        return "\n\n".join(parts)

    @property
    def name(self) -> str:
        return "Lekora"

    # -- AgentBridge: phone -> agent -----------------------------------------
    async def deliver_to_agent(self, profile_id: str, text: str, message_id: str,
                               files: Optional[list[dict]] = None, instructions: Optional[str] = None,
                               spoken: bool = False, heard: Optional[str] = None) -> None:
        if not self._message_handler:
            return
        said = {"profile_id": profile_id, "text": text, "message_id": message_id, "files": files,
                "instructions": instructions, "spoken": spoken, "heard": heard}
        hermes_streaming.install(self.gateway_runner)  # this agent's settings may have been read since
        await self._hand_over(profile_id, _Held(said, await self._event_for(**said)))

    async def _event_for(self, profile_id: str, text: str, message_id: str, files: Optional[list[dict]],
                         instructions: Optional[str], spoken: bool, heard: Optional[str]) -> MessageEvent:
        # Routes were refreshed when the gateway checked this profile (offered_profiles),
        # so Hermes stamps the routed profile here. Never deliver to a different agent.
        source = self._source(profile_id)
        check_routed(source, self._agent_of(profile_id))
        self._sync_chat_origin(profile_id)
        event = MessageEvent(
            # Said aloud in a hands-free call: a voice turn, as Hermes treats a voice message
            # (it may run on the agent's voice-chat model, `auxiliary.voice_chat`; docs/voice.md §3).
            text=text, message_type=MessageType.VOICE if spoken else MessageType.TEXT, source=source,
            message_id=message_id, timestamp=datetime.datetime.now())
        if instructions:
            # Personality voice: Hermes' own per-chat instruction for this turn (its system prompt,
            # not the message), so the agent writes the way it talks and exactly that is spoken.
            event.channel_prompt = instructions
        if files:
            # Photos and files (docs/files.md): into Hermes' own media cache, as Telegram does.
            media = await asyncio.to_thread(inbound_media, text, files, _hermes_cache)
            event.text = media.text
            event.message_type = MessageType(media.message_kind)
            event.media_urls = media.media_urls
            event.media_types = media.media_types
            event.media_text_inlined = media.media_text_inlined
        try:
            self._tell_unheard(profile_id, event, heard)
        except Exception:
            logger.warning("Lekora: couldn't tell the agent what of its reply was heard", exc_info=True)
        return event

    async def _claim(self, chat_id: str) -> bool:
        """Hermes keeps which app and chat used a conversation last and refuses any other: point it at this
        chat (``HermesLanes.claim``). False: a turn another app started is still running in it."""
        if self._lanes is None:
            return True
        try:
            return await self._lanes.claim(chat_id)
        except Exception:
            logger.warning("Lekora: couldn't get Hermes ready for a message of %s", chat_id, exc_info=True)
            return True  # Hermes decides

    async def _taken(self, chat_id: str, event: MessageEvent) -> None:
        """Hermes starts an idle chat's message in the background, and one right behind it can get ahead
        (nearly always on Hermes 1.x): the next one waits until this one has its place. A second at most."""
        if self._lanes is None or event.get_command():
            return
        for _ in range(50):
            key = self._session_key_for(chat_id)
            if not key or key not in self._active_sessions or self._lanes.taken(chat_id):
                return
            await asyncio.sleep(0.02)

    async def _hand_over(self, chat_id: str, held: _Held) -> None:
        """A message to Hermes' own handling, once Hermes will take it. While another app's turn runs in
        the conversation it would be refused and stay queued, so it waits here, after any already waiting,
        and is saved so a restart doesn't lose it. /stop drops what waits and never waits itself."""
        if _is_stop(held.said):
            await self._stop_chat(chat_id, held)
            return
        queue = self._waiting.get(chat_id)
        if queue is not None:
            queue.append(held)
            self._keep(held)
            return
        # Its place is taken before anything is awaited, so the order is settled.
        queue = self._waiting[chat_id] = collections.deque([held])
        waits = False
        try:
            if await self._claim(chat_id):
                await self.handle_message(held.event)
                await self._taken(chat_id, held.event)
            else:
                waits = True
        except asyncio.CancelledError:
            waits = True  # Hermes is stopping: kept for the next start
            raise
        finally:
            if waits:
                self._keep(held)
            else:
                queue.popleft()
            self._drain(chat_id)

    async def _stop_chat(self, chat_id: str, held: _Held) -> None:
        queue = self._waiting.get(chat_id)
        dropped = bool(queue) and any(waiting.saved for waiting in queue)
        if dropped:
            del self._waiting[chat_id]
            task = self._drains.pop(chat_id, None)
            if task is not None:
                task.cancel()
            self._save_waiting()
        free = await self._claim(chat_id)
        if dropped:
            gateway = self._service.gateway if self._service is not None else None
            if gateway is not None:
                await gateway.publish_typing(chat_id, False)
                await gateway.publish_message(
                    chat_id, STOPPED_WAITING + ("" if free else OTHER_APP_GOES_ON), role="system")
            if not free:
                return  # nothing of this chat's is running, and Hermes' /stop would end the other app's reply
        await self.handle_message(held.event)

    def _keep(self, held: _Held) -> None:
        # The model list is only asked for by someone looking at it now.
        if not str(held.said["message_id"]).startswith(MODEL_PICKER_PREFIX):
            held.saved = True
            self._save_waiting()

    def _save_waiting(self) -> None:
        gateway = self._service.gateway if self._service is not None else None
        if gateway is None:
            return
        try:
            gateway.store.set_meta(WAITING_META, json.dumps(
                [held.said for queue in self._waiting.values() for held in queue if held.saved]))
        except Exception:
            logger.warning("Lekora: couldn't save the waiting messages", exc_info=True)

    def restore_waiting(self) -> None:
        """Before phones can connect: the messages that were still waiting when Hermes stopped take their
        place again, ahead of anything new. ``connect`` starts handing them over."""
        gateway = self._service.gateway if self._service is not None else None
        if gateway is None:
            return
        try:
            saved = json.loads(gateway.store.get_meta(WAITING_META) or "[]")
            for said in saved:
                self._waiting.setdefault(said["profile_id"], collections.deque()).append(_Held(said, saved=True))
        except Exception:
            logger.warning("Lekora: couldn't read the messages that were waiting", exc_info=True)

    def _drain(self, chat_id: str) -> None:
        queue = self._waiting.get(chat_id)
        if queue is None:
            return
        if not queue:
            del self._waiting[chat_id]
            return
        running = self._drains.get(chat_id)
        if self._stopping or (running is not None and not running.done()):
            return
        task = self._drains[chat_id] = asyncio.create_task(self._hand_over_waiting(chat_id, queue))

        def done(finished: asyncio.Task) -> None:
            if self._drains.get(chat_id) is finished:
                del self._drains[chat_id]
            if not finished.cancelled() and finished.exception() is not None:
                logger.error("Lekora: the waiting messages of %s are stuck", chat_id,
                             exc_info=finished.exception())

        task.add_done_callback(done)

    async def _hand_over_waiting(self, chat_id: str, queue: collections.deque[_Held]) -> None:
        while queue and self._waiting.get(chat_id) is queue:
            held = queue[0]
            gateway = self._service.gateway if self._service is not None else None
            try:
                if held.event is None and self._service is not None:  # from before a restart
                    await self._service._ready_chat(chat_id, held.said["text"])
                while not await self._claim(chat_id):
                    if gateway is not None:
                        await gateway.publish_typing(chat_id, True, "Waiting for another app to finish…")
                    await asyncio.sleep(CLAIM_EVERY)
                if held.event is None:
                    held.event = await self._event_for(**held.said)
                await self.handle_message(held.event)
                await self._taken(chat_id, held.event)
            except Exception:
                logger.error("Lekora: a message of %s didn't reach the agent", chat_id, exc_info=True)
                if gateway is not None:
                    await gateway.publish_typing(chat_id, False)
                    await gateway.publish_message(chat_id, NOT_HANDED_OVER, role="system")
            queue.popleft()
            self._save_waiting()
        if self._waiting.get(chat_id) is queue and not queue:
            del self._waiting[chat_id]

    def _tell_unheard(self, chat_id: str, event: MessageEvent, heard: Optional[str]) -> None:
        """The user cut off a spoken reply (docs/voice.md §3): the agent is told what they never heard.

        The note goes through Hermes' own notes for one turn: Hermes adds them to the user's message in
        the model's copy only and sends that same copy again on every later turn, so it's still known
        ten turns on, and no chat app shows it. (A plugin hook would do the same, but hooks run only for
        agents that switched the plugin on, and every agent takes calls.) Hermes internals: re-check on
        upgrades. Without them the note is part of this turn's instruction, and lasts one turn."""
        runner, key = self.gateway_runner, self._session_key_for(chat_id)
        note = self._unheard_note(chat_id, event.message_id, heard) if heard is not None else None
        take = getattr(runner, "_consume_pending_turn_sidecar_notes", None)
        put = getattr(runner, "_set_pending_turn_sidecar_notes", None)
        if not (key and callable(take) and callable(put)):
            if note:
                event.channel_prompt = "\n\n".join(filter(None, (event.channel_prompt, note)))
            return
        waiting = self._unheard.pop(key, None)
        if waiting is None and not note:
            return
        notes = take(key)
        if waiting in notes:
            if runner._is_session_running(key) and not heard:
                note = None  # the message it's about is still in line, and nothing was written since
                self._unheard[key] = waiting
            else:
                notes.remove(waiting)  # its message never became a turn of its own
        if note and any(not kind.startswith("audio/") for kind in event.media_types or []):
            # With a picture, Hermes would make the note part of the message people see.
            event.channel_prompt = "\n\n".join(filter(None, (event.channel_prompt, note)))
        elif note and not self._answers_a_question(key):
            notes.append(note)
            self._unheard[key] = note
        put(key, notes)

    @staticmethod
    def _answers_a_question(session_key: str) -> bool:
        """The agent is waiting for an answer: the next message goes into its running turn, not a new one."""
        try:
            from tools.clarify_gateway import get_pending_for_session
            return get_pending_for_session(session_key, include_choice_prompts=True) is not None
        except Exception:
            return False

    def _unheard_note(self, chat_id: str, message_id: str, heard: str) -> Optional[str]:
        replies: list[str] = []
        events, _ = self._service.gateway.store.messages_before(chat_id, None, 60)
        for event in reversed(events):
            said = event.payload
            if said.get("role") == "user" and said.get("client_id") != message_id:
                break
            if said.get("role") == "assistant" and not said.get("card"):
                replies.insert(0, said.get("spoken_text") or said.get("text") or "")
        writing = [live.text for live in self._live._live.values() if live.chat_id == chat_id and live.seq is None]
        return unheard_note(replies + writing, heard, writing=bool(writing))

    # -- lifecycle -----------------------------------------------------------
    async def connect(self, *, is_reconnect: bool = False) -> bool:
        # Lekora serves every agent from the default profile. Hermes also starts a copy in
        # any other profile whose settings enable it (e.g. an agent cloned from default);
        # that copy stays idle so it can't take another port and break pairing codes.
        other = named_profile_in_scope(getattr(self, "_owner_profile", None))
        if other is not None:
            logger.info("Lekora: runs from the default profile only; the copy in profile %r stays idle", other)
            self._mark_connected()
            return True
        self._lanes = self._hermes_lanes()
        self._stopping = False
        self._waiting.clear()
        self._drains.clear()
        self._service = LekoraService(
            self, session_binder=self._lanes, config=self._cfg, hermes_version=_hermes_version(),
            profiles_provider=self.offered_profiles, resolvers=_hermes_resolvers(),
            commands_provider=self._commands_for, settings_reader=self._settings_for,
            hermes_voice=self._hermes_voice_for, speaker=self._speak_as,
            tools_reader=self._tools_for, tools_writer=self._set_tools_for, persona=self._persona_for,
            hermes_streamer=self._hermes_streamer_for, env_value=self._env_value_for,
            chat_sessions_reader=self._chat_sessions_for, current_session_reader=self._current_session_for,
            starts_fresh=self._starts_fresh, repin=self._repin_project,
            chat_records=self._chat_records(), resume_check=self._resume_check,
            continuity_refresh=self._refresh_continuity,
            kanban_boards=_hermes_boards(), hermes_schedules=_hermes_schedules(), draft_llm=_draft_llm,
            hermes_helpers=_hermes_helpers(), hermes_analytics=self._hermes_analytics(),
            hermes_mcp=self._hermes_mcp(),
            hermes_vault=self._hermes_vault(),
            hermes_keys=self._hermes_keys(), key_llm=_key_name_llm,
            hermes_setup=self._hermes_setup(),
            hermes_restart=self._hermes_restart(),
            hermes_private=self._hermes_private(),
            sign_in_pages=self._sign_in_pages(),
            hermes_live=self._hermes_live(),
            skills_scan=_skills_scan, skill_llm=_draft_skill_llm)
        self.offered_profiles()  # startup self-check: logs if only the default agent can be offered
        try:
            port = await self._service.start()
        except UnsupportedHermesVersion as exc:
            logger.error("Lekora: %s", exc)
            self._set_fatal_error("unsupported_hermes", str(exc), retryable=False)
            return False
        except LekoraAlreadyRunning as exc:
            logger.warning("Lekora: %s; this copy stays idle", exc)
            self._service = None
            self._mark_connected()
            return True
        except Exception as exc:
            logger.error("Lekora: failed to start: %s", exc)
            self._set_fatal_error("start_failed", str(exc), retryable=True)
            return False
        hermes_streaming.install(self.gateway_runner)  # streaming on for Lekora only, in memory
        self._set_home_channel_for_hermes()
        global _ACTIVE
        _ACTIVE = (self, asyncio.get_running_loop())  # for the lekora_send_file tool
        self._mark_connected()
        logger.info("Lekora: listening on port %s", port)
        # A card in the chat when an agent needs a website login (docs/vault.md): Hermes' own prompt, in memory.
        if self._service.logins is not None and not hermes_logins.install(_login_cards):
            logger.info("Lekora: this Hermes can't ask for a login in the chat")
        self._wire_plugin_handlers(None)
        await self._start_bridge()
        self.sync_chat_origins()  # finished background work can reach every agent (docs/delegation.md)
        for chat_id, queue in list(self._waiting.items()):
            if queue and queue[0].event is None:  # restored; one being handed over now sees to itself
                self._drain(chat_id)
        return True

    async def disconnect(self) -> None:
        global _ACTIVE
        if _ACTIVE is not None and _ACTIVE[0] is self:
            _ACTIVE = None
        self._mark_disconnected()
        self._stopping = True  # what waits stays saved for the next start
        for task in list(self._drains.values()):
            task.cancel()
        self._drains.clear()
        if self._bridge is not None:
            await self._bridge.stop()
            self._bridge = None
        if self._service is not None:
            await self._service.stop()
            self._service = None

    # -- files from the agent (docs/files.md) --------------------------------------
    # Hermes sends MEDIA: files (from its image, speech and other tools) through these.
    async def _send_local_file(self, chat_id: str, path: str, caption: Optional[str] = None,
                               file_name: Optional[str] = None) -> SendResult:
        if self._service is None:
            running = self._running_copy()
            if running is not None:
                return await running._send_local_file(chat_id, path, caption, file_name)
            return SendResult(success=False, error="Lekora is not running")
        safe = self.validate_media_delivery_path(path)
        if safe is None:
            return SendResult(success=False, error="That file can't be sent")
        try:
            seq = await self._service.handle_agent_file(chat_id, Path(safe), caption or "", file_name)
        except Exception as exc:
            return SendResult(success=False, error=getattr(exc, "reason", None) or str(exc))
        return SendResult(success=True, message_id=str(seq))

    async def send_image_file(self, chat_id: str, image_path: str, caption: Optional[str] = None,
                              reply_to: Optional[str] = None, metadata=None, **kwargs) -> SendResult:
        return await self._send_local_file(chat_id, image_path, caption)

    async def send_document(self, chat_id: str, file_path: str, caption: Optional[str] = None,
                            file_name: Optional[str] = None, reply_to: Optional[str] = None,
                            metadata=None, **kwargs) -> SendResult:
        return await self._send_local_file(chat_id, file_path, caption, file_name)

    async def send_video(self, chat_id: str, video_path: str, caption: Optional[str] = None,
                         reply_to: Optional[str] = None, metadata=None, **kwargs) -> SendResult:
        return await self._send_local_file(chat_id, video_path, caption)

    async def send_voice(self, chat_id: str, audio_path: str, caption: Optional[str] = None,
                         reply_to: Optional[str] = None, metadata=None, **kwargs) -> SendResult:
        return await self._send_local_file(chat_id, audio_path, caption)

    async def send_image(self, chat_id: str, image_url: str, caption: Optional[str] = None,
                         reply_to: Optional[str] = None, metadata=None) -> SendResult:
        local = _local_path(image_url)
        if local is not None:
            return await self._send_local_file(chat_id, local, caption)
        return await super().send_image(chat_id, image_url, caption, reply_to, metadata)  # a link stays a link

    async def send_animation(self, chat_id: str, animation_url: str, caption: Optional[str] = None,
                             reply_to: Optional[str] = None, metadata=None) -> SendResult:
        local = _local_path(animation_url)
        if local is not None:
            return await self._send_local_file(chat_id, local, caption)
        return await super().send_animation(chat_id, animation_url, caption, reply_to, metadata)

    async def _tool_deliver(self, chat_id: str, path: str, caption: str, name: Optional[str]) -> Optional[str]:
        """For the lekora_send_file tool (on the gateway's loop); raises with a reason. Returns a
        note for the agent when the file was shown as an artifact."""
        if self._service is None:
            raise RuntimeError("Lekora is not running")
        return (await self._service.agent_file(chat_id, Path(path), caption, name))[1]

    # -- agent -> phone ------------------------------------------------------
    def _running_copy(self) -> Optional["LekoraAdapter"]:
        """The copy that has the phones, for one that stays idle (see ``connect``): Hermes hands the result of an
        agent's scheduled job to that agent's own copy."""
        other = _ACTIVE[0] if _ACTIVE is not None else None
        return other if other is not None and other is not self and other._service is not None else None

    async def send(self, chat_id: str, content: str, reply_to: Optional[str] = None,
                   metadata: Optional[dict[str, Any]] = None):
        if self._service is None:
            running = self._running_copy()
            if running is not None:
                return await running.send(chat_id, content, reply_to, metadata)
            return SendResult(success=False, error="Lekora is not running")
        if self._service.prompts.silent_reply(reply_to, content):
            # Hermes' answer to the Model button's /model (e.g. "the agent is running"): the
            # phone that asked shows it in the picker; nothing lands in the chat.
            return SendResult(success=True, message_id="model-picker")
        if await self._service.take_transcript(chat_id, content):
            return SendResult(success=True, message_id="transcript")  # shown under the voice note
        try:
            message_id = await self._live.send(
                chat_id, content, expect_edits=bool((metadata or {}).get("expect_edits")))
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        return SendResult(success=True, message_id=message_id)

    async def edit_message(self, chat_id: str, message_id: str, content: str, *,
                           finalize: bool = False, metadata=None) -> SendResult:
        if self._service is None:
            return SendResult(success=False, error="Lekora is not running")
        if str(message_id).startswith(CARD_MESSAGE_PREFIX):
            # Hermes edits an approval card when nobody answered in time: nothing ran.
            ok = await self._service.prompts.approval_timed_out(str(message_id)[len(CARD_MESSAGE_PREFIX):])
            return SendResult(success=ok, message_id=str(message_id), error=None if ok else "Unknown card")
        try:
            ok = await self._live.edit(chat_id, str(message_id), content, finalize)
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        if not ok:
            return SendResult(success=False, error="Unknown message")
        return SendResult(success=True, message_id=str(message_id))

    # -- approvals and questions (docs/prompts.md) -----------------------------
    async def _send_exec_approval_prompt(self, prompt) -> SendResult:
        """Hermes' button hook for approvals: an approval card on the phone."""
        if self._service is None:
            return SendResult(success=False, error="Lekora is not running")
        try:
            message_id = await self._service.prompts.ask_approval(
                str(prompt.chat_id), str(prompt.session_key), prompt.command, prompt.description,
                list(prompt.choices), smart_denied=bool(prompt.smart_denied),
                # Hermes 1.x: which waiting request this is, and what it's about (a command, or a new schedule)
                request_id=getattr(prompt, "request_id", None), about=str(getattr(prompt, "kind", None) or "command"))
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        return SendResult(success=True, message_id=message_id)

    async def send_clarify(self, chat_id: str, question: str, choices: Optional[list], clarify_id: str,
                           session_key: str, metadata: Optional[dict[str, Any]] = None) -> SendResult:
        """A question card; the phone's answer resolves it through Hermes."""
        if self._service is None:
            return SendResult(success=False, error="Lekora is not running")
        multi = False
        options = list(choices) if choices else None
        try:
            from tools.clarify_gateway import get_pending
            entry = get_pending(clarify_id)
            multi = bool(getattr(entry, "multi_select", False))
            # Answers must match Hermes' own option texts exactly.
            options = list(getattr(entry, "choices", None) or options or []) or None
        except Exception:
            pass
        try:
            message_id = await self._service.prompts.ask_question(
                str(chat_id), str(session_key), question, options, clarify_id, multi_select=multi)
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        return SendResult(success=True, message_id=message_id)

    async def send_slash_confirm(self, chat_id: str, title: str, message: str, session_key: str,
                                 confirm_id: str, metadata: Optional[dict[str, Any]] = None) -> SendResult:
        """Confirming a slash command such as /new: a card with Approve / Always / Cancel."""
        if self._service is None:
            return SendResult(success=False, error="Lekora is not running")
        try:
            message_id = await self._service.prompts.ask_confirm(
                str(chat_id), str(session_key), title, message, str(confirm_id))
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        return SendResult(success=True, message_id=message_id)

    async def send_model_picker(self, chat_id: str, providers: list, current_model: str, current_provider: str,
                                session_key: str, on_model_selected, metadata=None) -> SendResult:
        """Hermes' /model picker hook: a card listing the models this agent can switch to."""
        if self._service is None or not providers:
            return SendResult(success=False, error="Lekora is not running" if self._service is None else "No models")
        try:
            message_id = await self._service.prompts.ask_model(
                str(chat_id), str(session_key), list(providers), current_model, current_provider, on_model_selected)
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        return SendResult(success=True, message_id=message_id)

    async def send_choice_picker(self, chat_id: str, title: str, choices: list, session_key: str,
                                 on_choice_selected, metadata=None) -> SendResult:
        """Hermes' choice picker hook (/reasoning, /fast, …): a card with one button per option."""
        if self._service is None:
            return SendResult(success=False, error="Lekora is not running")
        try:
            message_id = await self._service.prompts.ask_choice(
                str(chat_id), str(session_key), title, list(choices), on_choice_selected)
        except Exception as exc:
            return SendResult(success=False, error=str(exc))
        return SendResult(success=True, message_id=message_id)

    async def retire_clarify_card(self, clarify_id: str, notice: str) -> None:
        if self._service is not None:
            await self._service.prompts.question_retired(clarify_id)

    async def send_typing(self, chat_id: str, metadata=None) -> None:
        """Hermes calls this every ~2 s while an agent works: tell the phone, with what
        it is doing when Hermes knows ("Searching the web…")."""
        gateway = self._service.gateway if self._service is not None else None
        if gateway is not None:
            status = (getattr(self, "_status_text", None) or {}).get(str(chat_id))
            await gateway.publish_typing(str(chat_id), True, status)

    async def stop_typing(self, chat_id: str, metadata=None) -> None:
        gateway = self._service.gateway if self._service is not None else None
        if gateway is not None:
            await gateway.publish_typing(str(chat_id), False)

    async def on_processing_complete(self, event, outcome) -> None:
        """The reply is finished: save anything still live, and stop the working indicator."""
        await super().on_processing_complete(event, outcome)
        chat_id = str(getattr(getattr(event, "source", None), "chat_id", "") or "")
        if chat_id and self._service is not None:
            await self._live.turn_ended(chat_id)
            await self._service.prompts.turn_ended(chat_id)
            await self.stop_typing(chat_id)
            try:
                self._remember_conversation(chat_id)
                gateway = self._service.gateway
                # A command (/title, /new, …) changes the chat itself: tell the phones now.
                if gateway is not None and str(getattr(event, "text", "") or "").startswith("/") \
                        and not self._group_member(chat_id):
                    await gateway.publish_chat_updated(chat_id)
            except Exception:
                logger.debug("Lekora: couldn't note what changed in %s", chat_id, exc_info=True)

    async def get_chat_info(self, chat_id: str) -> dict[str, Any]:
        return {"name": chat_id, "type": "dm", "chat_id": chat_id}


CRON_HOME_ENV = "LEKORA_HOME_CHANNEL"


def lekora_target(ref: str):
    """``lekora:<chat>`` as a delivery target: a schedule's ``lekora:<agent>`` is that agent's main
    chat (docs/scheduler.md); another chat of it goes by its key (docs/multiple-chats.md)."""
    ref = str(ref or "").strip()
    return (ref, None) if ref and _profiles._valid_id(threads.agent_of(ref)) else None


# How Lekora describes itself to the agent: Hermes' own per-platform hint (system prompt, like
# Telegram's or iMessage's), set once at registration; never added to a message. Owner,
# 2026-12-22: replies were far too long for a phone app; short by default, long only on request,
# then back to short. The user can change it in Hermes config (`platform_hints.lekora`).
# Spec: docs/reply-length.md.
PLATFORM_HINT = (
    "You are on Lekora, the user's iPhone app for talking with their Hermes agents. Replies appear "
    "as chat bubbles on a phone, and may be read aloud. Keep every reply short: answer first, in "
    "one to four sentences or a few bullets. No preamble, no recap, no step-by-step account of what "
    "you did or checked, and no status updates unless something needs the user. Give a long or "
    "detailed reply only when the user explicitly asks for one in their latest message; after that "
    "reply, go straight back to short. If the user asked for something long (a report, a plan, a "
    "document, code), put the long part in an artifact or file if you can, and reply with a "
    "one-line summary. Markdown renders (bold, lists, code, tables)."
)


def _platform_options() -> dict:
    """Options only newer Hermes knows: the platform hint and scheduled-result delivery."""
    wanted = {"platform_hint": PLATFORM_HINT}
    try:
        import dataclasses
        from gateway.platform_registry import PlatformEntry
        known = {f.name for f in dataclasses.fields(PlatformEntry)}
    except Exception:
        return {}
    return {**{k: v for k, v in wanted.items() if k in known}, **_schedule_delivery_options()}


def _schedule_delivery_options() -> dict:
    """Lets Hermes' scheduler deliver results to Lekora chats (``deliver: lekora:<agent>``);
    without ``cron_deliver_env_var`` Hermes refuses "lekora" as an unknown delivery target.
    Only the options this Hermes knows are passed."""
    wanted = {"cron_deliver_env_var": CRON_HOME_ENV, "parse_target_ref_fn": lekora_target}
    try:
        import dataclasses
        from gateway.platform_registry import PlatformEntry
        known = {f.name for f in dataclasses.fields(PlatformEntry)}
    except Exception:
        return {}
    return {k: v for k, v in wanted.items() if k in known}


def _skills_scan(identifier: str):
    """Hermes' own check of a catalog skill before installing it (docs/skills.md)."""
    from .hermes_skills import scan
    return scan(identifier)


async def _draft_skill_llm(instructions: str, text: str) -> Any:
    """A skill drafted by the user's active model, through Hermes (docs/skills.md)."""
    if _PLUGIN_CTX is None or not hasattr(_PLUGIN_CTX, "llm"):
        from .skills import SkillError
        raise SkillError("DRAFT_UNAVAILABLE", "This Hermes version can't draft skills for Lekora")
    result = await _PLUGIN_CTX.llm.acomplete_structured(
        instructions=instructions, input=[{"type": "text", "text": text}], json_mode=True,
        max_tokens=3000, timeout=90, purpose="lekora: draft a skill from the user's words")
    return result.parsed


async def _key_name_llm(instructions: str, text: str) -> Any:
    """What a key's name means (docs/keys.md): the typed words and Hermes' list, never a key."""
    if _PLUGIN_CTX is None or not hasattr(_PLUGIN_CTX, "llm"):
        return None
    result = await _PLUGIN_CTX.llm.acomplete_structured(
        instructions=instructions, input=[{"type": "text", "text": text}], json_mode=True,
        max_tokens=200, timeout=10, purpose="lekora: check a key's name")
    return result.parsed


def check_requirements() -> bool:
    return True  # standard library only; nothing to install


_PLUGIN_CTX: Any = None  # Hermes' plugin context: its model for plugins (ctx.llm)


async def _draft_llm(instructions: str, text: str) -> Any:
    """One structured completion on the user's active model, through Hermes (no keys seen here)."""
    if _PLUGIN_CTX is None or not hasattr(_PLUGIN_CTX, "llm"):
        from .schedules import ScheduleError
        raise ScheduleError("DRAFT_UNAVAILABLE", "This Hermes version can't draft schedules for Lekora")
    result = await _PLUGIN_CTX.llm.acomplete_structured(
        instructions=instructions, input=[{"type": "text", "text": text}], json_mode=True,
        max_tokens=800, timeout=60, purpose="lekora: draft a cron job from the user's words")
    return result.parsed


def _register_tool(ctx, **tool) -> None:
    """A Lekora tool, for the agents whose Hermes config enables the Lekora plugin.

    Hermes gives a plugin's tools only to those agents, by design: a plugin's registration is always
    kept in its own profile's slot (tools.registry pins a plugin caller's scope), so a plugin cannot
    share tools with every agent (owner, 2026-11-21: tried, and Hermes overruled it)."""
    ctx.register_tool(**tool)


def register(ctx) -> None:
    global _PLUGIN_CTX
    _PLUGIN_CTX = ctx
    from .pairing import handle_cli, setup_cli
    ctx.register_cli_command(
        "lekora", help="Lekora iPhone app: pairing and paired devices",
        setup_fn=setup_cli, handler_fn=handle_cli,
        description="Manage the Lekora iOS companion app "
                    "(hermes lekora pair, hermes lekora devices, hermes lekora aimlapi-key).")
    # AIML API as a model provider, and its routing choice on requests (docs/model-picker.md).
    from . import aimlapi_provider
    aimlapi_provider.register(ctx)
    ctx.register_platform(
        name=PLATFORM_NAME,
        label="Lekora",
        adapter_factory=LekoraAdapter,
        check_fn=check_requirements,
        validate_config=lambda config: True,
        required_env=[],
        install_hint="No extra packages needed (standard library only)",
        trusted_inbound=True,  # devices are authenticated by Lekora's own pairing
        emoji="📱",
        # Lekora's own display defaults: stream (see hermes_streaming.py) and show tool
        # activity in the working indicator instead of as extra chat messages.
        display_overrides={"streaming": hermes_streaming.STREAMING_MARK, "tool_progress": "off"},
        pii_safe=False,
        **_platform_options(),
    )
    # Agents send files with a real tool (rule 7), offered only in Lekora chats (docs/files.md).
    try:
        from tools.registry import no_cache_check_fn
        check = no_cache_check_fn(_lekora_session)  # per chat: never reuse another platform's answer
    except ImportError:
        check = _lekora_session
    _register_tool(ctx, name=TOOL_NAME, toolset=TOOLSET, schema=TOOL_SCHEMA, handler=_send_file_handler,
                   check_fn=check, description=TOOL_SCHEMA["description"], emoji="📎")
    # Artifacts: pages, documents and code the user opens, edits and shares (docs/artifacts.md).
    from .artifacts import SCHEMAS as ARTIFACT_SCHEMAS
    for schema in ARTIFACT_SCHEMAS:
        _register_tool(ctx, name=schema["name"], toolset=TOOLSET, schema=schema,
                       handler=_artifact_handler(schema["name"]), check_fn=check,
                       description=schema["description"], emoji="🧩")
    # The files and documents of the project the chat is in (docs/projects.md).
    schema = project_files_tool.SCHEMA
    _register_tool(ctx, name=schema["name"], toolset=TOOLSET, schema=schema, handler=_project_files_handler,
                   check_fn=check, description=schema["description"], emoji="📁")
    from .hermes_toolset import give_usual_tools
    give_usual_tools(PLATFORM_NAME, "Lekora", [TOOL_NAME, *(s["name"] for s in ARTIFACT_SCHEMAS), schema["name"]])
    # Delegation shown as a live tree in the chat (docs/delegation.md): watching only.
    from . import hermes_delegation
    hermes_delegation.register(ctx, _helpers_target)
