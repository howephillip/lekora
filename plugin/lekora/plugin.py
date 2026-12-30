"""Lekora service: wires the store, route resolver and gateway to a Hermes bridge.

Everything here is independent of Hermes internals. Hermes is reached only
through the small :class:`AgentBridge` protocol, so the gateway and store stay
decoupled and tests can use a fake Hermes. The real Hermes platform adapter
lives in ``hermes_adapter.py`` and implements that bridge.
"""

from __future__ import annotations

import asyncio
import subprocess
import shutil

import logging
import re
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING, Any, Callable, Mapping, Optional, Protocol

from . import __version__, threads
from .gateway import Gateway
from .instance_lock import InstanceLock, LekoraAlreadyRunning  # noqa: F401 (re-exported)
from .profile_admin import ProfileAdmin, RunCli, run_hermes_cli
from . import profiles as _profiles
from .profiles import discover_profiles
from .routes import resolve_candidate_endpoints
from .tls import TLSIdentity, ensure_identity, tls_dir_for
from .store import Store

if TYPE_CHECKING:
    from .prompts import Resolvers
    from .threads import SessionBinder

log = logging.getLogger(__name__)

# The oldest Hermes this works with. No newest one: refusing to start on a Hermes that came out later locks
# every new user out (2026-12-30). What a newer Hermes changed is switched off or handled piece by piece.
MIN_HERMES = (0, 22, 0)

class UnsupportedHermesVersion(RuntimeError):
    """Raised at startup when the running Hermes is too old."""


def _parse_version(text: str) -> Optional[tuple[int, int, int]]:
    m = re.match(r"\s*v?(\d+)\.(\d+)(?:\.(\d+))?", text or "")
    if not m:
        return None
    return int(m.group(1)), int(m.group(2)), int(m.group(3) or 0)


def check_hermes_version(version: Optional[str]) -> None:
    """Raise UnsupportedHermesVersion with plain-language guidance if it's too old."""
    parsed = _parse_version(version or "")
    if parsed is None or parsed < MIN_HERMES:
        raise UnsupportedHermesVersion(
            f"Lekora {__version__} needs Hermes {'.'.join(map(str, MIN_HERMES))} or newer, "
            f"but this Hermes reports version {version or 'unknown'}. "
            "Update Hermes, then restart it. Lekora has not started."
        )


class AgentBridge(Protocol):
    """What Lekora needs from Hermes: hand a phone message to an agent. ``profile_id`` here and on
    ``LekoraService``'s methods is the chat's key (docs/multiple-chats.md): the agent itself for its
    main chat."""

    async def deliver_to_agent(self, profile_id: str, text: str, message_id: str) -> None: ...
    # With photos or files (docs/files.md), also ``files=[{"path", "name", "mime"}]``; with
    # personality voice (docs/voice.md §2), ``instructions`` for the turn.


@dataclass
class LekoraConfig:
    db_path: Optional[str] = None            # None -> LEKORA_DB_PATH or ~/.hermes/lekora.db
    listen_host: str = "0.0.0.0"
    instance_name: Optional[str] = None
    extra_hosts: list[str] = field(default_factory=list)   # e.g. a domain name you own
    # None (the normal case): the phone sees the real Hermes profiles, discovered live.
    # A list here pins a fixed set instead (tests, or hiding profiles from the phone).
    profiles: Optional[list[dict]] = None
    hermes_root: Optional[str] = None        # where to discover profiles; None -> Hermes' root

    def current_profiles(self) -> list[dict]:
        """The agents offered to the phone right now (re-read on every use, so a profile
        created or deleted in Hermes shows up at the phone's next connect)."""
        if self.profiles is not None:
            return [dict(p) for p in self.profiles]
        return discover_profiles(self.hermes_root)

    @classmethod
    def from_extra(cls, extra: Optional[Mapping[str, Any]]) -> "LekoraConfig":
        extra = extra or {}
        cfg = cls()
        cfg.db_path = extra.get("db_path") or None
        cfg.listen_host = extra.get("listen_host") or cfg.listen_host
        cfg.instance_name = extra.get("instance_name") or None
        cfg.extra_hosts = [str(h) for h in extra.get("extra_hosts") or []]
        cfg.hermes_root = extra.get("hermes_root") or None
        profiles = extra.get("profiles")
        if profiles:
            cfg.profiles = [
                {"profile_id": str(p["profile_id"]),
                 "name": str(p.get("name", p["profile_id"])),
                 "avatar": str(p.get("avatar", "sparkles")),
                 **({"description": str(p["description"])} if p.get("description") else {})}
                for p in profiles
            ]
        return cfg


def _playable_copy(path: Path, name: Optional[str], mime: Optional[str]) -> tuple[Path, Optional[str]]:
    """An agent's audio file as the iPhone can play it (docs/files.md); anything else as it is."""
    from .files import guess_mime
    from .playable_audio import UnplayableAudio, playable
    if not guess_mime(name or path.name, mime).startswith("audio/"):
        return path, name
    import tempfile
    copy = Path(tempfile.mkdtemp(prefix="lekora-audio-")) / path.name
    try:
        shutil.copyfile(path, copy)
        done = playable(copy)
    except (OSError, UnplayableAudio, subprocess.SubprocessError):
        return path, name  # sent as it is: the phone offers it as a file
    if done == copy:
        return path, name
    return done, (Path(name).stem + done.suffix) if name else None


class LekoraService:
    def __init__(
        self,
        bridge: AgentBridge,
        config: Optional[LekoraConfig] = None,
        store: Optional[Store] = None,
        hermes_version: Optional[str] = None,
        check_version: bool = True,
        auth_timeout: Optional[float] = None,
        profiles_provider: Optional[Callable[[], list[dict]]] = None,
        hermes_restart: Optional[Any] = None,
        run_cli: RunCli = run_hermes_cli,
        resolvers: Optional["Resolvers"] = None,
        commands_provider: Optional[Callable[[str], list[dict]]] = None,
        model_info: Optional[Callable[[str, str], Optional[dict]]] = None,
        settings_reader: Optional[Callable[[str], dict]] = None,
        hermes_voice: Optional[Callable[[str], dict]] = None,
        speaker: Optional[Callable[[str, str], list[Path]]] = None,
        tools_reader: Optional[Callable[[str], dict]] = None,
        tools_writer: Optional[Callable[[str, list, list], None]] = None,
        persona: Optional[Callable[[str, Optional[str]], str]] = None,
        hermes_streamer: Optional[Callable[[str], Any]] = None,
        chat_sessions_reader: Optional[Callable[[str, int], dict]] = None,
        current_session_reader: Optional[Callable[[str], Optional[str]]] = None,
        chat_records: Optional[Any] = None,
        resume_check: Optional[Callable[[str, str], Any]] = None,
        continuity_refresh: Optional[Callable[[], Any]] = None,
        env_value: Optional[Callable[[str, tuple], Any]] = None,
        kanban_boards: Optional[Any] = None,
        hermes_schedules: Optional[Any] = None,
        draft_llm: Optional[Callable[[str, str], Any]] = None,
        hermes_helpers: Optional[Any] = None,
        hermes_analytics: Optional[Any] = None,
        hermes_mcp: Optional[Any] = None,
        hermes_vault: Optional[Any] = None,
        hermes_keys: Optional[Any] = None,
        key_llm: Optional[Callable[[str, str], Any]] = None,
        hermes_setup: Optional[Any] = None,
        sign_in_pages: Optional[Any] = None,
        hermes_live: Optional[Any] = None,
        skills_scan: Optional[Callable[[str], Optional[dict]]] = None,
        skill_llm: Optional[Callable[[str, str], Any]] = None,
        config_io: Optional[tuple] = None,
        starts_fresh: Optional[Callable[[str], bool]] = None,
        repin: Optional[Callable[[str, str, Optional[str]], None]] = None,
        session_binder: Optional["SessionBinder"] = None,
        hermes_private: Optional[dict] = None,
    ) -> None:
        # Private projects (docs/private.md): None = not offered. A dict of PrivateGateway's options, plus
        # ``support() -> str`` (why this Hermes can't run them, "" when it can).
        self._hermes_private = hermes_private
        # Several live chats per agent (docs/multiple-chats.md): Hermes' side of them, from the adapter.
        self._session_binder = session_binder
        # Whether an agent's next message opens a new Hermes conversation (a stuck one), from the adapter.
        self._starts_fresh = starts_fresh
        self._repin = repin  # puts right the instruction Hermes keeps for turns it starts itself
        # (read, write) of an agent's config.yaml; default: Hermes' own (a demo host passes its own).
        self._config_io = config_io
        # Skills (docs/skills.md): Hermes' own catalog check and its model for drafting.
        self._skills_scan = skills_scan
        self._skill_llm = skill_llm
        # Analytics (docs/analytics.md): Hermes' usage records and account checks, from the adapter.
        self._hermes_analytics = hermes_analytics
        self._hermes_mcp = hermes_mcp  # MCP servers through Hermes' own helpers (docs/mcp.md)
        self._hermes_live = hermes_live  # live voice engines for calls (docs/live-calls.md)
        self._hermes_vault = hermes_vault  # Hermes' credential vault, per agent (docs/vault.md)
        self._hermes_keys = hermes_keys  # Hermes' own key writer, per agent (docs/keys.md)
        self._key_llm = key_llm          # the model, asked what a key's name means
        self._hermes_setup = hermes_setup  # each agent's AI model: chosen and tested (docs/setup-wizard.md)
        self._sign_in_pages = sign_in_pages  # looks for a website's sign-in page (login_page.Checker)
        # Helpers (docs/delegation.md): Hermes' running-helper list and its Stop, from the adapter.
        self._hermes_helpers = hermes_helpers
        # Drafting a schedule from a description (docs/scheduler.md): Hermes' model for plugins.
        self._draft_llm = draft_llm
        # Schedules (docs/scheduler.md): Hermes' own cron code, from the adapter.
        self._hermes_schedules = hermes_schedules
        # The board (docs/kanban.md): Hermes' own kanban code, from the adapter.
        self._kanban_boards = kanban_boards
        # Direct voice (docs/voice.md §4): Hermes' streaming voice per agent, and its .env keys.
        self._hermes_streamer = hermes_streamer
        # Past chats (docs/chats.md): Hermes' conversations per agent, and the one now.
        self._chat_sessions_reader = chat_sessions_reader
        self._current_session_reader = current_session_reader
        # Chats everywhere (docs/continuity.md): every agent's Hermes records (read-only), Hermes' own
        # /resume access check, and how to tell the running Hermes about the admin setting.
        self._chat_records = chat_records
        self._resume_check = resume_check
        self._continuity_refresh = continuity_refresh
        self._env_value = env_value
        self._persona = persona  # the agent's own Hermes personality, for personality voice
        self._tools_reader = tools_reader  # an agent's tools in Lekora chats (docs/agent-tools.md)
        self._tools_writer = tools_writer
        # Hermes' own voice per agent (docs/voice.md §2); from the adapter.
        self._hermes_voice = hermes_voice
        self._speaker = speaker
        self._settings_reader = settings_reader
        self._commands_provider = commands_provider
        self._model_info = model_info
        self._run_cli = run_cli
        # Approval and question cards (docs/prompts.md); Hermes' resolvers come from the adapter.
        from .prompts import Prompts
        self.prompts = Prompts(lambda: self.gateway, resolvers)
        self.logins: Optional[Any] = None  # the login card (logins.py), when this Hermes has a vault
        self._instance_lock: Optional[InstanceLock] = None
        self.tls: Optional[TLSIdentity] = None
        self._bridge = bridge
        # What the phone is offered; the Hermes adapter narrows it to routable profiles.
        self._profiles_provider = profiles_provider
        self._hermes_restart = hermes_restart  # restarting Hermes from the app (docs/restart.md)
        self.config = config or LekoraConfig()
        self._hermes_version = hermes_version
        self._check_version = check_version
        self._owns_store = store is None
        self._store = store
        self._auth_timeout = auth_timeout
        self.gateway: Optional[Gateway] = None

    @property
    def store(self) -> Store:
        assert self._store is not None, "service not started"
        return self._store

    async def start(self) -> int:
        """Version-gate, open the store, start the gateway. Returns the bound port."""
        if self._check_version:
            check_hermes_version(self._hermes_version)  # before touching disk or network
        if self._store is None:
            self._store = Store(self.config.db_path)
        # One running Lekora per store (instance_lock.py). A second copy stops here,
        # before it can take another port and overwrite the saved one.
        if str(self._store.path) != ":memory:":
            lock = InstanceLock(Path(str(self._store.path) + ".lock"))
            try:
                lock.acquire()
            except LekoraAlreadyRunning:
                await self.stop()
                raise
            self._instance_lock = lock
        if self.config.instance_name:
            self._store.set_instance_name(self.config.instance_name)
        # Hermes' notices saved before they were tagged (e.g. board pings saved as agent messages)
        # are tagged once, so the chat's Status Updates setting tidies older chats too.
        try:
            from .status_updates import tag_saved
            tag_saved(self._store)
        except Exception:
            log.warning("Lekora: couldn't tag Hermes' notices in saved chats", exc_info=True)
        # Every connection is encrypted (wss://) with the plugin's own certificate, which
        # phones pin at pairing (tls.py). Created once, next to lekora.db.
        try:
            if str(self._store.path) == ":memory:":
                import tempfile
                tls_dir = Path(tempfile.mkdtemp(prefix="lekora-tls-"))
            else:
                tls_dir = tls_dir_for(self._store.path)
            self.tls = ensure_identity(tls_dir, common_name=f"Lekora {self._store.instance_id}")
        except BaseException:
            await self.stop()
            raise

        kwargs: dict[str, Any] = {}
        if self._auth_timeout is not None:
            kwargs["auth_timeout"] = self._auth_timeout
        # Create/delete agents from the phone, unless the owner pinned a fixed agent list.
        admin = None
        if self.config.profiles is None:
            admin = ProfileAdmin(
                self._store,
                hermes_root=lambda: Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root(),
                run_cli=self._run_cli,
                move_files=lambda profile_id, to: self.gateway.files.move_profile(profile_id, to)
                if self.gateway is not None and self.gateway.files is not None else None)
        self.gateway = Gateway(
            self._store,
            dispatch=self._bridge.deliver_to_agent,
            profiles=self._profiles_provider or self.config.current_profiles,
            endpoints=lambda port: resolve_candidate_endpoints(
                port, self.config.extra_hosts),
            host=self.config.listen_host,
            profile_admin=admin,
            ssl_context=self.tls.server_context(),
            **kwargs,
        )
        self.gateway.files = self._file_store()
        registry = None
        if self._session_binder is not None:
            registry = threads.ChatRegistry(self._store, self._session_binder,
                                            list_sessions=self._chat_sessions_reader)
        self.gateway.threads = registry
        from .voice_settings import VoiceSettings
        self.gateway.voice = VoiceSettings(self._store, self.gateway.files,
                                           **({"hermes_voice": self._hermes_voice} if self._hermes_voice else {}),
                                           speak=self._speaker)
        if self._tools_reader is not None and self._tools_writer is not None:
            from .agent_tools import AgentTools
            from .routing_config import RoutingConfig
            root = Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root()
            backups = RoutingConfig(root / "lekora-backups" / "config")
            self.gateway.tools = AgentTools(
                self._tools_reader, self._tools_writer,
                backup=lambda profile_id: backups.backup(profile_id, _profiles.profile_home(profile_id, root) / "config.yaml"))
        from .voice_replies import VoiceReplies
        from .direct_voice import DirectVoice
        direct = DirectVoice(self._store, hermes_streamer=self._hermes_streamer, env_value=self._env_value)
        self.gateway.voice_replies = VoiceReplies(self.gateway, self.gateway.voice, self._speaker,
                                                  persona=self._persona, direct=direct)
        if self._chat_sessions_reader is not None and self._current_session_reader is not None:
            from .chat_sessions import ChatSessions
            from .continuity import ContinuitySetting
            from .routing_config import RoutingConfig, hermes_read, hermes_write
            hermes_home = Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root()
            config_read, config_write = self._config_io or (hermes_read, hermes_write)
            gateway_for_chats = self.gateway
            self.gateway.chats = ChatSessions(
                self._store, self._chat_sessions_reader, self._current_session_reader,
                send_command=lambda profile_id, text: self.prompts.send_command(profile_id, text),
                records=self._chat_records,
                profiles=lambda: [p["profile_id"] for p in gateway_for_chats._profiles()],
                continuity=ContinuitySetting(
                    lambda: _profiles.profile_home(_profiles.DEFAULT_PROFILE_ID, hermes_home) / "config.yaml",
                    read=config_read, write=config_write,
                    backup=RoutingConfig(hermes_home / "lekora-backups" / "config").backup,
                    refresh=self._continuity_refresh),
                resume_check=self._resume_check,
                backups=hermes_home / "lekora-backups" / "chats",
                confirm_new=lambda profile_id: self.prompts.confirm_waiting(profile_id, "/new"),
                **({"registry": registry} if registry is not None else {}))
            self._store.session_tagger = self.gateway.chats.current
        from .artifacts import Artifacts
        self.gateway.artifacts = Artifacts(self._store, self.gateway.publish_artifact_message,
                                           self.gateway.publish_artifact_changed)
        self.gateway.artifacts.key = self.gateway.phone_key
        from .skills import Skills
        from .routing_config import RoutingConfig, hermes_read, hermes_write
        skills_root = Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root()
        gateway_for_skills = self.gateway
        self.gateway.skills = Skills(
            profiles=lambda: [p["profile_id"] for p in gateway_for_skills._profiles()],
            home_of=lambda pid: _profiles.profile_home(pid, skills_root),
            read_config=(self._config_io or (hermes_read, hermes_write))[0],
            write_config=(self._config_io or (hermes_read, hermes_write))[1],
            backup_config=RoutingConfig(skills_root / "lekora-backups" / "config").backup,
            run_cli=self._run_cli, backups=skills_root / "lekora-backups",
            scan=self._skills_scan, llm=self._skill_llm)
        from .call_model import CallModel
        call_root = skills_root
        gateway_for_call, env_value = self.gateway, self._env_value
        self.gateway.call_model = CallModel(
            home_of=lambda pid: _profiles.profile_home(pid, call_root),
            read=(self._config_io or (hermes_read, hermes_write))[0],
            write=(self._config_io or (hermes_read, hermes_write))[1],
            backup=RoutingConfig(call_root / "lekora-backups" / "config").backup,
            aimlapi_can_use=lambda model: gateway_for_call.models.aimlapi.can_use(model),
            has_aimlapi_key=lambda pid: bool(env_value and env_value(pid, ("AIMLAPI_API_KEY",))))
        from .backup_models import BackupModels
        gateway_for_backups = self.gateway
        self.gateway.backup_models = BackupModels(
            home_of=lambda pid: _profiles.profile_home(pid, call_root),
            read=(self._config_io or (hermes_read, hermes_write))[0],
            write=(self._config_io or (hermes_read, hermes_write))[1],
            backup=RoutingConfig(call_root / "lekora-backups" / "config").backup,
            profiles=lambda: [p["profile_id"] for p in gateway_for_backups._profiles()])
        from .live_calls import LiveCalls
        gateway_for_live, store_for_live, hermes_live = self.gateway, self._store, self._hermes_live
        names = lambda pid: next((p.get("name") or pid for p in gateway_for_live._profiles()  # noqa: E731
                                  if p["profile_id"] == threads.agent_of(pid)), threads.agent_of(pid))
        history = None
        if hermes_live is not None:
            from .hermes_live import chat_history
            history = lambda pid: chat_history(store_for_live, pid)  # noqa: E731
        self.gateway.live = LiveCalls(
            store_for_live, lambda: gateway_for_live._profiles(), gateway_for_live.live_agent_turn,
            gpt_setup=hermes_live.gpt_setup if hermes_live is not None else None,
            fish_key=hermes_live.fish_key if hermes_live is not None else None,
            connect=hermes_live.connect if hermes_live is not None else None,
            http=hermes_live.http if hermes_live is not None else None,
            history=history or (lambda pid: []), agent_name=names)
        if self._hermes_mcp is not None:
            from .mcp import Mcp, fetch_json
            store_for_mcp, gateway_for_mcp = self._store, self.gateway
            mcp_backup = RoutingConfig(skills_root / "lekora-backups" / "config")
            self.gateway.mcp = Mcp(
                profiles=lambda: [p["profile_id"] for p in gateway_for_mcp._profiles()],
                backend=self._hermes_mcp,
                backup=lambda pid: mcp_backup.backup(pid, _profiles.profile_home(pid, skills_root) / "config.yaml"),
                origins=_McpOrigins(store_for_mcp), fetch_json=fetch_json)
        self.gateway.restart = self._hermes_restart
        if self._hermes_keys is not None:
            from .keys import Keys
            gateway_for_keys = self.gateway
            self.gateway.keys = Keys(
                profiles=lambda: [p["profile_id"] for p in gateway_for_keys._profiles()],
                home_of=lambda pid: _profiles.profile_home(pid, skills_root),
                backend=self._hermes_keys, backups=skills_root / "lekora-backups" / "keys",
                labels=self._store, ask=self._key_llm,
                every_agent=lambda: [p["profile_id"] for p in self.config.current_profiles()],
                name_of=lambda pid: next((p.get("name") or pid for p in gateway_for_keys._profiles()
                                          if p["profile_id"] == pid), pid))
            # Each agent's terminal may use the keys of your own that it has (docs/keys.md).
            self._commands_watch = asyncio.create_task(self.gateway.keys.keep_commands())
        if self._hermes_setup is not None:
            from .setup_check import Setup
            gateway_for_setup = self.gateway
            self.gateway.setup = Setup(
                profiles=lambda: gateway_for_setup._profiles(),
                home_of=lambda pid: _profiles.profile_home(pid, skills_root),
                backend=self._hermes_setup, backup=RoutingConfig(skills_root / "lekora-backups" / "config").backup,
                keys=lambda: gateway_for_setup.keys, models=lambda: gateway_for_setup.models,
                live=self._hermes_live, versions=(self._hermes_version or "", __version__))
        if self._hermes_vault is not None:
            from .vault import Vault
            gateway_for_vault = self.gateway
            self.gateway.vault = Vault(
                profiles=lambda: [p["profile_id"] for p in gateway_for_vault._profiles()],
                home_of=lambda pid: _profiles.profile_home(pid, skills_root),
                backend=self._hermes_vault, backups=skills_root / "lekora-backups" / "vault",
                name_of=lambda pid: next((p.get("name") or pid for p in gateway_for_vault._profiles()
                                          if p["profile_id"] == pid), pid))
            if self._sign_in_pages is not None:
                from .vault_checks import VaultChecks
                self.gateway.vault_checks = VaultChecks(
                    self.gateway.vault, self._sign_in_pages, gateway_for_vault.publish_vault_changed,
                    memory=_VaultMarks(self._store))
            # A card in the chat when an agent needs a login (docs/vault.md).
            from .logins import Logins
            self.logins = Logins(
                self.prompts, self.gateway.vault,
                profiles=lambda: [p["profile_id"] for p in gateway_for_vault._profiles()],
                home_of=lambda pid: _profiles.profile_home(pid, skills_root),
                pause=getattr(self._bridge, "pause_typing_for_chat", None),
                resume=getattr(self._bridge, "resume_typing_for_chat", None))
        if self._hermes_analytics is not None:
            from .analytics import Analytics
            source = self._hermes_analytics
            gateway_for_analytics = self.gateway
            self.gateway.analytics = Analytics(
                profiles=lambda: [p["profile_id"] for p in gateway_for_analytics._profiles()],
                read_usage=source.read_usage, accounts=source.accounts,
                configured_provider=source.configured_provider)
        # Group chats (docs/group-chats.md): every member reached as in its own Lekora chat.
        from .groups import Groups
        gateway = self.gateway
        bridge = self._bridge
        self.gateway.groups = Groups(
            self._store, lambda: gateway._profiles(),
            deliver=lambda chat, profile, text, message_id, files, note: bridge.deliver_to_agent(
                chat, text, message_id, files or None, instructions=note),
            changed=gateway.publish_groups_changed,
            user_name=lambda: self._store.get_user_name() or "The user")
        routes = getattr(self._bridge, "group_chats_changed", None)
        self.gateway.groups_changed = routes if callable(routes) else None
        self._artifact_watch = asyncio.create_task(self.gateway.watch_artifacts())
        from .delegation import Delegations
        helpers = self._hermes_helpers
        self.gateway.delegations = Delegations(
            self._store, self.gateway.publish_helpers, self.gateway.update_helpers,
            interrupt=helpers.interrupt if helpers is not None else None,
            boards=self._kanban_boards, chat_for=self._delegating_chat)
        self._helpers_watch = asyncio.create_task(self._watch_delegations())
        self._kanban_watch = None
        if self._kanban_boards is not None:
            from .kanban import Kanban
            gateway = self.gateway
            self.gateway.kanban = Kanban(
                self._kanban_boards, gateway.publish_kanban_changed,
                profiles=lambda: [p["profile_id"] for p in gateway._profiles()],
                author=lambda: self._store.get_user_name() or "user",
                backups=(Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root())
                / "lekora-backups" / "tasks",
                upload=self._uploaded_file)
            self._kanban_watch = asyncio.create_task(self.gateway.kanban.watch(active=gateway.phones_connected))
        self._projects_watch = None
        if self.gateway.chats is not None:
            # Projects (docs/projects.md): a grouping over chats, Board tasks, files and documents, in Lekora's store.
            from .projects import Projects
            gateway_for_projects = self.gateway
            self.gateway.projects = Projects(
                self._store, self.gateway.chats,
                profiles=lambda: [p["profile_id"] for p in gateway_for_projects._profiles()],
                boards=self._kanban_boards, changed=gateway_for_projects.publish_projects_changed,
                starts_fresh=self._starts_fresh, repin=self._repin, path_of=self.gateway.files.path_of)
            self._projects_watch = asyncio.create_task(
                self.gateway.projects.watch(active=gateway_for_projects.phones_connected))
        self._schedules_watch = None
        if self._hermes_schedules is not None:
            from .schedules import Schedules
            gateway = self.gateway
            self.gateway.schedules = Schedules(
                self._hermes_schedules, gateway.publish_schedules_changed,
                profiles=lambda: [p["profile_id"] for p in gateway._profiles()],
                llm=self._draft_llm,
                agent_name=lambda pid: next((p["name"] for p in gateway._profiles() if p["profile_id"] == pid), pid))
            self._schedules_watch = asyncio.create_task(self.gateway.schedules.watch(active=gateway.phones_connected))
        self._continuity_watch = None
        if self.gateway.chats is not None and self.gateway.chats.records is not None:
            # A Lekora chat stays complete: other apps' turns on its conversation (docs/continuity.md).
            self._continuity_watch = asyncio.create_task(self.gateway.chats.watch(
                self.gateway.publish_from_app, active=self.gateway.phones_connected))
        if self._hermes_private is not None:
            try:
                await self._start_private()
            except Exception as exc:  # Lekora works as without it
                log.warning("Lekora: private chats are unavailable (%s)", type(exc).__name__)
        self.gateway.prompts = self.prompts
        sync = getattr(self._bridge, "sync_chat_origins", None)
        self.gateway.name_changed = sync if callable(sync) else None
        # "/model … --global" and friends, from the model picker: handed to Hermes like a typed command.
        async def send_command(chat_id: str, text: str) -> None:
            if self.gateway is not None and self.gateway.projects is not None:
                self.gateway.projects.switching(chat_id, text)  # the next turn waits for a /new or /resume
            await send_command_as(chat_id, text, "lekora-" + uuid.uuid4().hex[:12])
        self.prompts.send_command = send_command

        # The Model button's /model: under its own id, so Hermes' text replies to it can be told apart.
        async def send_command_as(chat_id: str, text: str, message_id: str) -> None:
            await self._ready_chat(chat_id, text)
            await self._bridge.deliver_to_agent(chat_id, text, message_id)
        self.prompts.send_command_as = send_command_as
        self.gateway.commands_provider = self._commands_provider
        self.gateway.models = self._models_service()
        from .chat_settings import ChatSettings
        self.gateway.settings = ChatSettings(
            self._settings_reader or (lambda profile_id: {}),
            send_command=self.prompts.send_command)
        if self.gateway.models is not None:
            models = self.gateway.models
            self.prompts.knows_openrouter_model = models.knows_openrouter_model
            self.prompts.knows_aimlapi_model = models.knows_aimlapi_model
            self.prompts.aimlapi_model_ids = models.aimlapi.peek_ids
        try:
            # Voice replies cut off by the last stop: nothing is making their sound any more.
            self.gateway.voice_replies.expire_leftovers()
        except Exception:
            logging.getLogger(__name__).exception("Lekora: could not finish old voice replies")
        if registry is not None:
            try:
                # Once per agent: saved messages get their conversation, before any chat is moved.
                await asyncio.to_thread(registry.tag_all,
                                        [p["profile_id"] for p in self.gateway._profiles()])
            except Exception:
                log.warning("Lekora: couldn't tag saved messages with their chats; trying again later",
                            exc_info=True)
        restore = getattr(self._bridge, "restore_waiting", None)
        if restore is not None:
            restore()  # messages still waiting at the last stop go ahead of anything new
        try:
            port = await self.gateway.start()
        except BaseException:
            await self.stop()
            raise
        try:
            # Hermes forgot any request still waiting from a previous run.
            await self.prompts.expire_leftovers()
        except Exception:
            logging.getLogger(__name__).exception("Lekora: could not expire old cards")
        try:
            # Open Delegated cards: board tasks are followed again, sub-agents are gone (docs/delegation.md).
            await self.gateway.delegations.resume()
        except Exception:
            logging.getLogger(__name__).exception("Lekora: could not resume Delegated cards")
        return port

    async def _start_private(self) -> None:
        """Private projects: their own encrypted store (outside the plugin and lekora.db), and their own
        messages (private_gateway.py). Nothing else in Lekora sees them."""
        from .private_gateway import PrivateGateway
        from .private_history import PrivateHistory
        options = dict(self._hermes_private or {})
        support = options.pop("support", None)
        why = await asyncio.to_thread(support) if support is not None else ""
        if why:
            log.info("Lekora: private chats are off: %s", why)
        root = Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root()
        if str(self._store.path) == ":memory:":
            import tempfile
            folder = Path(tempfile.mkdtemp(prefix="lekora-private-"))
        else:
            folder = root / "lekora-private"
        gateway, restart = self.gateway, self._hermes_restart
        private = PrivateGateway(
            PrivateHistory(folder, self._store.instance_id), self._store.pin_storage(),
            envelope=gateway._envelope, profiles=gateway._profiles,
            profile_home=lambda pid: _profiles.profile_home(pid, root),
            is_active=self._store.is_device_active, read_chat=self._read_chat, supported=not why,
            restarting=getattr(restart, "pending", lambda: False), **options)
        if not why and private.actions is not None:
            from . import private_calls
            private_calls.add_to_room()  # a private chat's agent may then propose a call
        if restart is not None:
            restart.extra_busy = private.busy_for
        gateway.private = private

    async def _read_chat(self, profile_id: str, session_id: str) -> Optional[tuple[str, list]]:
        """An ordinary conversation's title and words, to copy into a private project: what was said, without
        cards, notices or tool chatter."""
        chats = self.gateway.chats if self.gateway is not None else None
        if chats is None:
            return None

        def read() -> Optional[tuple[str, list]]:
            chat = chats.find(profile_id, session_id)
            if chat is None:
                return None
            events, others = chats.history(profile_id, chat)
            saved = [{**e.payload, "at": e.created_at} for e in events]
            said = []
            for message in [*others, *saved]:  # ``others``: from before it came to Lekora
                text = message.get("text") or message.get("transcript")
                if message.get("role") in ("user", "assistant") and text \
                        and not any(message.get(k) for k in ("card", "notice", "delegation")):
                    said.append({"role": message["role"], "text": text, "at": message.get("at")})
            return chat.get("title") or chat.get("preview") or "Chat", said

        return await asyncio.to_thread(read)

    async def _ready_chat(self, chat_key: str, command: str) -> None:
        """Before a command reaches a chat: put back on its conversation if Hermes dropped its route
        (docs/multiple-chats.md). A group's member chats aren't kept there. When that fails the command isn't
        sent: it would apply to another conversation (/new and /resume, which leave it anyway, still are)."""
        gateway = self.gateway
        registry = gateway.threads if gateway is not None else None
        if registry is None or (gateway.groups is not None and gateway.groups.parse_chat(chat_key)):
            return
        chat = registry.get(chat_key)
        saved = chat.session_id if chat is not None else None
        session = await registry.ready(chat_key)
        if saved and session is None and command.split()[:1] not in (["/new"], ["/resume"]):
            chat = registry.get(chat_key)
            if chat is not None and chat.session_id == saved:  # not one another chat has taken since
                raise RuntimeError("Hermes couldn't put the chat back on its conversation")

    async def _delegating_chat(self, session_id: Optional[str], created_by: Optional[str]) -> Optional[str]:
        """The Lekora chat a board task was handed off from: the one of its agent's chats that is, or
        was, on the conversation it came from."""
        gateway = self.gateway
        if not session_id or not created_by or gateway is None or gateway.chats is None:
            return None
        if created_by not in {p["profile_id"] for p in gateway._profiles()}:
            return None
        if gateway.threads is not None:
            on_it = gateway.threads.holder(created_by, [session_id])
            if on_it:
                return on_it
        elif gateway.chats.current(created_by) == session_id:
            return created_by
        chats = gateway.chats
        keys = chats._keys(created_by)  # the main chat and those used last

        def search() -> Optional[str]:  # a conversation the chat has since left (/new)
            for key in keys:
                try:
                    listed = chats._sessions(key).get("sessions") or []
                except Exception:
                    continue
                if any(isinstance(r, dict) and str(r.get("id") or r.get("session_id") or "") == session_id
                       for r in listed):
                    return key
            return None
        return await asyncio.to_thread(search)  # Hermes' database, once per chat

    async def _watch_delegations(self) -> None:
        """Sub-agents: every second while any work; the board: every 3 seconds (docs/delegation.md)."""
        tick = 0
        while True:
            await asyncio.sleep(1.0)
            tick += 1
            delegations = self.gateway.delegations if self.gateway is not None else None
            if delegations is None:
                continue
            try:
                if self._hermes_helpers is not None and delegations.any_working:
                    await delegations.running(await asyncio.to_thread(self._hermes_helpers.running))
                if tick % 3 == 0:
                    await delegations.board_tick()
            except Exception:
                logging.getLogger(__name__).debug("Lekora: delegation check failed", exc_info=True)

    def _uploaded_file(self, file_id: str) -> dict:
        """A file the phone sent up, to put on a task (docs/kanban.md)."""
        from .files import FileError
        from .kanban import KanbanError
        files = self.gateway.files if self.gateway is not None else None
        if files is None:
            raise KanbanError("KANBAN_UNAVAILABLE", "Files aren't available on this Hermes instance")
        try:
            row = files.ready(file_id)
        except FileError as exc:
            raise KanbanError(exc.code, exc.reason)
        return {"path": files.path_of(row), "name": row["name"], "mime": row["mime"]}

    def _file_store(self):
        """Files both ways (docs/files.md): kept in ``<Hermes>/lekora-files``."""
        from .files import FileStore
        if str(self._store.path) == ":memory:":
            import tempfile
            root = Path(tempfile.mkdtemp(prefix="lekora-files-"))
        else:
            root = (Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root()) / "lekora-files"
        files = FileStore(root, self._store)
        try:
            files.clean_stale_uploads()
        except OSError:
            logging.getLogger(__name__).exception("Lekora: could not clean unfinished uploads")
        return files

    async def take_transcript(self, profile_id: str, content: str) -> bool:
        """Hermes' 🎙️ "…" line after a voice note: put it on the voice bubble instead of
        showing it (docs/voice.md). False for anything else."""
        from .hermes_files import transcript_from_echo
        text = transcript_from_echo(content)
        if text is None or self.gateway is None:
            return False
        return await self.gateway.attach_transcript(profile_id, text)

    async def handle_agent_file(self, profile_id: str, path: Path, caption: str = "",
                                name: Optional[str] = None, mime: Optional[str] = None) -> int:
        """A file from the agent: a copy is kept and sent to every phone; returns its seq."""
        return (await self.agent_file(profile_id, path, caption, name, mime))[0]

    async def agent_file(self, profile_id: str, path: Path, caption: str = "",
                         name: Optional[str] = None, mime: Optional[str] = None) -> tuple[int, Optional[str]]:
        """``handle_agent_file``, plus a note for the agent when it became an artifact."""
        if self.gateway is None or self.gateway.files is None:
            raise RuntimeError("Lekora is not running")
        files = self.gateway.files
        # Something an artifact can show (a web page, document, code…) opens as one, not as a file to
        # download (docs/artifacts.md, "Files that are artifacts").
        from .artifacts import from_file
        made = await asyncio.to_thread(from_file, Path(path), name) if self.gateway.artifacts is not None else None
        if made is not None:
            try:
                seq, shown = await self.gateway.artifacts.create_from_file(profile_id, made, caption or "")
                note = (f"Shown to the user as an artifact they can open, edit and share "
                                       f"(artifact_id {shown['artifact_id']}, \"{shown['title']}\"); "
                                       "change it with lekora_update_artifact or lekora_edit_artifact.")
                return seq, note
            except Exception:
                logging.getLogger(__name__).warning("Lekora: couldn't show %s as an artifact; sending the file",
                                                    Path(path).name, exc_info=True)
        # Audio plays in the chat: a format iPhone can't play is converted when ffmpeg is here.
        path, name = await asyncio.to_thread(_playable_copy, Path(path), name, mime)
        owner = threads.agent_of(self.gateway.phone_key(profile_id))  # files are the agent's, whichever chat
        described = await asyncio.to_thread(files.add_agent_file, owner, Path(path), name, mime)
        return await self.gateway.publish_files(profile_id, [described], caption or ""), None

    def _models_service(self):
        """Model picker details: the OpenRouter and AIML API catalogs (cached next to lekora.db)
        and routing."""
        from . import aimlapi_provider
        from .aimlapi_catalog import AimlapiCatalog
        from .models_service import ModelsService
        from .openrouter_catalog import OpenRouterCatalog
        from .routing_config import RoutingConfig
        root = Path(self.config.hermes_root) if self.config.hermes_root else _profiles.hermes_root()
        db = str(self._store.path)
        cache_dir = None if db == ":memory:" else Path(db).parent / "lekora-cache"
        aimlapi = AimlapiCatalog(cache_dir)
        if cache_dir is not None:
            aimlapi_provider.use_catalog(aimlapi)  # Hermes' provider reads the same list
        return ModelsService(
            OpenRouterCatalog(cache_dir),
            RoutingConfig(root / "lekora-backups" / "config"),
            profile_home=lambda profile_id: _profiles.profile_home(profile_id, root),
            aimlapi=aimlapi,
            **({"model_info": self._model_info} if self._model_info else {}))

    async def stop(self) -> None:
        for name in ("_artifact_watch", "_kanban_watch", "_schedules_watch", "_helpers_watch", "_continuity_watch",
                     "_projects_watch", "_commands_watch"):
            watch = getattr(self, name, None)
            if watch is not None:
                watch.cancel()
        if self.logins is not None:
            self.logins.close_all()  # no agent keeps waiting for a card nobody can answer
            self.logins = None
        if self.gateway is not None:
            if self.gateway.vault_checks is not None:
                self.gateway.vault_checks.close()  # any browser it has open is closed
            if self.gateway.live is not None:
                await self.gateway.live.stop_all()  # live calls end with Lekora (docs/live-calls.md)
            await self.gateway.stop()
            self.gateway = None
        if self._owns_store and self._store is not None:
            self._store.close()
            self._store = None
        if self._instance_lock is not None:
            self._instance_lock.release()
            self._instance_lock = None

    async def handle_agent_reply(self, profile_id: str, text: str) -> int:
        """Called when an agent produces output for a phone; returns its event seq."""
        if self.gateway is None:
            raise RuntimeError("Lekora is not running")
        return await self.gateway.publish_message(profile_id, text)

    # ---- Hermes registration (only runs inside Hermes) ----------------------

    def endpoints(self) -> list[str]:
        port = self.gateway.port if self.gateway else 0
        return resolve_candidate_endpoints(port or 0, self.config.extra_hosts)


def register(ctx) -> None:
    """Hermes plugin entry point. Imported lazily so this module works without Hermes."""
    from .hermes_adapter import register as _register
    _register(ctx)


class _VaultMarks:
    """Which logins the sign-in check moved, and which were put back (vault_checks.py): hashes, in Lekora's store."""

    def __init__(self, store: Any) -> None:
        self._store = store

    def load(self) -> Optional[dict]:
        return self._store.get_app_setting("_vault", "sign_in_pages")

    def save(self, marks: dict) -> None:
        self._store.set_app_setting("_vault", "sign_in_pages", marks)


class _McpOrigins:
    """Where each MCP server came from, in Lekora's own store (docs/mcp.md)."""

    def __init__(self, store: Any) -> None:
        self._store = store

    def get(self, name: str) -> Optional[dict]:
        return self._store.mcp_origin(name)

    def set(self, name: str, info: Optional[dict]) -> None:
        self._store.set_mcp_origin(name, info)
