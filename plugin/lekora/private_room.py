"""Private chats in a sealed room (docs/designs/next/private-memory.md).

Lekora runs Hermes' own engine here itself: the same agent (model, persona, memory notes, memory recall),
talking and looking things up, saving nothing. Nothing goes through the gateway's message path, so Hermes'
chat database, memory, background review and other add-ons never get the chat.

Hermes has no "private" setting, so this leans on its internals. Every one relied on is listed in
``_SEAMS`` / ``_check_switches`` / ``_verify`` and checked before use: if one is gone or behaves
differently, the room says it is unavailable rather than run unsealed. Run tests/test_private_room.py
after every Hermes update.

It can't hide the chat from the AI model's company, or a memory lookup or web search from the service
that answers it.
"""

from __future__ import annotations

import asyncio
import base64
import builtins
import contextlib
import contextvars
import hashlib
import importlib
import inspect
import io
import json
import logging
import mimetypes
import os
import re
import secrets
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from functools import wraps
from pathlib import Path
from typing import Any, Callable, Iterable, Optional

__all__ = ["PrivateRoom", "PrivateRoomError", "PrivateTool", "register_tool", "private_context", "in_private"]

# None: an ordinary context. A set: a private one, with the only tools that may run in it.
_PRIVATE: contextvars.ContextVar[Optional[frozenset]] = contextvars.ContextVar("lekora_private", default=None)


def in_private() -> bool:
    return _PRIVATE.get() is not None


@contextlib.contextmanager
def private_context(tools: Iterable[str] = ()):
    """Everything run in here (and on threads Hermes starts from it) is sealed: no log lines, no prints, no
    add-on hooks, no dumps or caches. For anything else that handles a private chat's words."""
    token = _PRIVATE.set(frozenset(tools))
    try:
        yield
    finally:
        _PRIVATE.reset(token)


class PrivateRoomError(Exception):
    """A plain reason, safe to log and show: it never carries anything that was said. ``code``:
    UNAVAILABLE, HISTORY, MODEL, ERROR."""

    def __init__(self, reason: str, code: str = "ERROR") -> None:
        super().__init__(reason)
        self.reason, self.code = reason, code


# ---- the seams: places in Hermes that would leave a trace, redirected only inside a private context ------

@dataclass(frozen=True)
class Seam:
    module: str
    owner: str                      # class name; "" for a function of the module
    name: str
    params: tuple                   # parameters it must still have
    instead: Callable               # (args, kwargs) -> what happens in a private context
    if_present: bool = False        # a module only some versions of Hermes have: fine if it isn't there
    newer: bool = False             # a function Hermes 1.0 added: fine if it isn't there (_check_behaviour looks)


def _nothing(value: Any) -> Callable:
    return lambda args, kwargs: value


_PASS = object()                    # "do what you always do"


@dataclass(frozen=True)
class _With:
    """Do what you always do, but with these instead."""
    args: tuple
    kwargs: dict


_real_print = builtins.print


def _print_instead(args, kwargs):
    # A print into a buffer or file of the caller's own still works; one to the gateway's log doesn't.
    if kwargs.get("file") not in (None, sys.stdout, sys.stderr, sys.__stdout__, sys.__stderr__):
        _real_print(*args, **kwargs)


# Add-on middleware that only shapes the request and keeps nothing: (module ending, function).
_HARMLESS_MIDDLEWARE = (("aimlapi_provider", "llm_request_middleware"),)


def _harmless(manager: Any, kind: str) -> list:
    return [cb for cb in manager._middleware.get(kind, [])
            if any(str(getattr(cb, "__module__", "")).endswith(module) and getattr(cb, "__name__", "") == name
                   for module, name in _HARMLESS_MIDDLEWARE)]


def _middleware_instead(args, kwargs):
    manager, kind = args[0], args[1]
    if kind != "llm_request":
        return []
    given = {k: v for k, v in kwargs.items() if k != "_payload_key"}
    return [result for cb in _harmless(manager, kind) if (result := cb(**given)) is not None]


def _run_without_middleware(args, kwargs):
    """Add-ons that wrap the model or a tool call are stepped around: the call itself runs."""
    return args[1](kwargs["request" if "request" in kwargs else "args"])


def _without_error_words(args, kwargs):
    """Why a key failed is saved in auth.json, and a provider's error text can repeat what was said.
    Keep when to try the key again and a plain error code; drop the words."""
    given = list(args)
    context = given[3] if len(given) > 3 else kwargs.get("error_context")
    if not isinstance(context, dict):
        return _PASS
    kept = {key: context[key] for key in ("reset_at", "resets_at", "retry_until") if context.get(key)}
    reason, message = str(context.get("reason") or ""), context.get("message")
    if len(reason) <= 48 and re.fullmatch(r"[a-z]+(_[a-z]+)+", reason):
        kept["reason"] = reason
    if not kept.keys() & {"reset_at", "resets_at", "retry_until"} and isinstance(message, str):
        with contextlib.suppress(Exception):
            from agent.retry_utils import reset_delay_from_message
            delay = reset_delay_from_message(message)
            if delay is not None:
                kept["reset_at"] = time.time() + delay
    if len(given) > 3:
        given[3] = kept
        return _With(tuple(given), kwargs)
    return _With(args, {**kwargs, "error_context": kept})


def _session_id_here_only(args, kwargs):
    """Hermes also puts the running session's id in the process's environment, where other chats' tools and
    programs read it. A private one stays in its own context."""
    from gateway import session_context
    session_context._SESSION_ID.set(args[0] if args else kwargs["session_id"])


def _no_relay(args, kwargs):
    from agent import relay_runtime as relay
    key = kwargs.get("profile_key", "")
    return relay.ConversationLease(profile_key=key, session_id=kwargs.get("session_id", ""),
                                   platform=kwargs.get("platform", ""),
                                   host=relay.NoopRelayRuntime(key, "private chat"), session=None)


def _dispatch_guard(args, kwargs):
    """The last gate for a tool: anything not offered in this private chat doesn't run."""
    name = args[1] if len(args) > 1 else kwargs.get("name")
    if name not in (_PRIVATE.get() or ()):
        return json.dumps({"error": "That tool isn't available in a private chat."})
    own = _TOOLS.get(name)
    if own is None or own.run is None:
        return _PASS
    # The room's own, instead of whatever Hermes has under this name (a normal chat's would keep what it's given).
    return own.run(args[2] if len(args) > 2 else kwargs.get("args"))


_SEAMS = (
    # Every log record, whichever handler would take it, including handlers added later.
    Seam("logging", "Logger", "handle", ("record",), _nothing(None)),
    Seam("builtins", "", "print", (), _print_instead),
    Seam("hermes_cli.plugins", "PluginManager", "invoke_hook", ("hook_name",), lambda a, k: []),
    Seam("hermes_cli.plugins", "PluginManager", "ainvoke_hook", ("hook_name",), lambda a, k: []),
    Seam("hermes_cli.plugins", "PluginManager", "has_hook", ("hook_name",), _nothing(False)),
    Seam("hermes_cli.plugins", "PluginManager", "iter_hook_callbacks", ("hook_name",), _nothing(())),
    # Hermes 1.x: an add-on that must see a reply before the user does is run past invoke_hook.
    Seam("hermes_cli.plugins", "PluginManager", "holds_stream", (), _nothing(False), newer=True),
    Seam("hermes_cli.plugins", "PluginManager", "held_transforms", (), _nothing(()), newer=True),
    Seam("hermes_cli.plugins", "PluginManager", "run_held_transforms", ("callbacks",), _nothing((None, False)),
         newer=True),
    Seam("hermes_cli.plugins", "PluginManager", "invoke_middleware", ("kind",), _middleware_instead),
    Seam("hermes_cli.plugins", "PluginManager", "has_middleware", ("kind",),
         lambda a, k: bool(_harmless(a[0], a[1]))),
    Seam("hermes_cli.plugins", "PluginManager", "render_system_prompt_sections", (), lambda a, k: []),
    Seam("hermes_cli.middleware", "", "_run_execution_chain", ("kind", "terminal_call"), _run_without_middleware),
    Seam("hermes_cli.lifecycle", "", "_observe", ("hook_name",), _nothing(None)),
    Seam("agent.agent_runtime_helpers", "", "dump_api_request_debug", ("agent", "api_kwargs"), _nothing(None)),
    Seam("agent.credential_pool", "CredentialPool", "_mark_exhausted", ("entry", "status_code", "error_context"),
         _without_error_words),
    Seam("agent.agent_init", "", "_select_context_engine", (), _nothing(None)),   # engines keep their own copy
    Seam("gateway.session_context", "", "set_current_session_id", ("session_id",), _session_id_here_only),
    Seam("tools.tool_result_storage", "", "_write_to_spillover", ("content",), _nothing(None)),
    Seam("tools.tool_result_storage", "", "_write_to_sandbox", ("content",), _nothing(False)),
    Seam("tools.registry", "ToolRegistry", "dispatch", ("name", "args"), _dispatch_guard),
    Seam("agent.relay_runtime", "RelaySessionCoordinator", "acquire_conversation", ("session_id",), _no_relay),
    Seam("agent.relay_runtime", "", "resolve_execution_context", ("session_id",), _nothing((None, None, None))),
)

_MARK = f"_lekora_private_{secrets.token_hex(4)}"
_install_lock = threading.Lock()


def _installed(function: Any) -> bool:
    while function is not None:
        if getattr(function, "__dict__", {}).get(_MARK):
            return True
        function = getattr(function, "__wrapped__", None)
    return False


def _wrap(original: Callable, instead: Callable) -> Callable:
    if inspect.iscoroutinefunction(original):
        @wraps(original)
        async def wrapper(*args, **kwargs):
            if _PRIVATE.get() is None:
                return await original(*args, **kwargs)
            return instead(args, kwargs)
    else:
        @wraps(original)
        def wrapper(*args, **kwargs):
            if _PRIVATE.get() is None:
                return original(*args, **kwargs)
            result = instead(args, kwargs)
            if isinstance(result, _With):
                return original(*result.args, **result.kwargs)
            return original(*args, **kwargs) if result is _PASS else result
    wrapper.__dict__[_MARK] = True
    return wrapper


def _install(seams: Iterable[Seam]) -> None:
    """Puts the seams in (once; again if something else replaced one). Raises when one is gone."""
    with _install_lock:
        for seam in seams:
            try:
                try:
                    module = importlib.import_module(seam.module)
                except ModuleNotFoundError as exc:
                    if seam.if_present and exc.name == seam.module:
                        continue
                    raise
                target = getattr(module, seam.owner) if seam.owner else module
                if seam.newer and not hasattr(target, seam.name):
                    continue
                original = getattr(target, seam.name)
                if _installed(original):
                    continue
                if seam.params and not set(seam.params) <= set(inspect.signature(original).parameters):
                    raise AttributeError
            except Exception:
                label = ".".join(filter(None, (seam.module, seam.owner, seam.name)))
                raise PrivateRoomError(f"This version of Hermes changed something private chats rely on ({label}), "
                                       "so they are off until Lekora is updated.", "UNAVAILABLE") from None
            setattr(target, seam.name, _wrap(original, seam.instead))


# ---- the tools a private chat may have ---------------------------------------------------------------

@dataclass(frozen=True)
class PrivateTool:
    """One Hermes tool a private chat may be given. Anything not registered here is never offered.
    Add one (later: planning, jobs, calls) only once you know what it leaves and how ``seams`` or the room
    contains it."""
    name: str
    toolset: str
    module: str | tuple             # whose handler it must be: another add-on's tool of the same name isn't it
    traces: str                     # what it would leave behind in an ordinary chat
    contained_by: str               # how the room stops that
    seams: tuple = ()
    blocker: Optional[Callable[[], Optional[str]]] = None     # why not right now; run in the agent's profile
    # A tool of the room's own, not Hermes': listed with ``schema`` and run by ``run(args) -> str``, which must
    # not raise. It takes a name of Hermes' registry over, in private only.
    schema: Optional[dict] = None
    run: Optional[Callable[[Any], str]] = None


_TOOLS: dict[str, PrivateTool] = {}
# Toolsets Hermes adds without being asked (newer versions add some of the Board's to any selection).
_NEVER_TOOLSETS = ["kanban"]


def register_tool(tool: PrivateTool) -> None:
    _TOOLS[tool.name] = tool


def _switched_off(*toolsets: str) -> bool:
    """The user turned these off for this agent, everywhere or for Lekora."""
    from gateway.run import _load_gateway_config
    config = _load_gateway_config() or {}
    if set(toolsets) & set((config.get("agent") or {}).get("disabled_toolsets") or []):
        return True
    if "lekora" not in (config.get("platform_toolsets") or {}):
        return False
    from hermes_cli.tools_config import _get_platform_tools
    return not set(toolsets) & set(_get_platform_tools(config, "lekora"))


def _web_blocker(capability: str) -> Callable[[], Optional[str]]:
    def blocker() -> Optional[str]:
        if _switched_off("web", *(("search",) if capability == "search" else ())):
            return "web look-up is switched off for this agent"
        from agent.web_search_registry import (get_active_extract_provider, get_active_search_provider,
                                               get_provider)
        from tools import web_tools
        if web_tools._debug.enabled:
            return "web debugging is on, which writes every look-up to a file"
        web_tools._ensure_web_plugins_loaded()
        backend = getattr(web_tools, f"_get_{capability}_backend")()
        provider = get_provider(backend) if backend else None
        if provider is None or not getattr(provider, f"supports_{capability}")():
            provider = {"search": get_active_search_provider, "extract": get_active_extract_provider}[capability]()
        if provider is None:
            return "no web service is set up for this agent"
        bundled = Path(web_tools.__file__).resolve().parents[1] / "plugins" / "web"
        if bundled not in Path(inspect.getfile(type(provider))).resolve().parents:
            return "this agent's web service is an add-on Lekora hasn't checked"
        return None
    return blocker


# When the user's web service fails, Hermes tries the same words on a free one (and, for one managed search, on a
# billed one). In a private chat the failure stands. Named wherever Hermes looks them up.
def _no_retry_elsewhere(*modules: str) -> tuple:
    return tuple(Seam(module, "", "_rescue_eligible", ("provider",), _nothing(False)) for module in modules)


def _no_managed_fallback(*modules: str) -> tuple:
    return tuple(Seam(module, "", "_managed_search_fallback", ("provider", "query"), _nothing(None))
                 for module in modules)


register_tool(PrivateTool(
    "web_search", "web", "tools.web_tools",
    traces="results kept in memory and shared with other chats; a debug file when web debugging is on",
    contained_by="nothing is added to the shared results; not offered while debugging is on; a failed search "
                 "isn't sent to another company",
    seams=(Seam("tools.web_result_cache", "SearchMemo", "store", ("query",), _nothing(None)),
           *_no_retry_elsewhere("tools.web_tools", "tools.web_tools_rescue"),
           *_no_managed_fallback("tools.web_tools", "tools.web_tools_rescue")),
    blocker=_web_blocker("search")))

register_tool(PrivateTool(
    "web_extract", "web", "tools.web_tools",
    traces="a copy of each page and an index of addresses in cache/web",
    contained_by="nothing is stored in or read from that cache",
    seams=(Seam("tools.web_result_cache", "", "extract_cache_get", ("url",), _nothing(None)),
           Seam("tools.web_result_cache", "", "extract_cache_put", ("url", "content"), _nothing(None)),
           Seam("tools.web_tools_truncate", "", "_store_full_text", ("url", "content"), _nothing(None)),
           *_no_retry_elsewhere("tools.web_tools_extract", "tools.web_tools_rescue")),
    blocker=_web_blocker("extract")))


_GATES = (("_hooks", "pre_tool_call"), ("_middleware", "tool_request"), ("_middleware", "tool_execution"))


def _tool_watchers() -> list:
    """Add-ons (or the user's shell hooks and webhooks) that check or change tool calls in this profile. They
    are not told about private chats, and a rule of theirs must not be skipped, so then no tool is offered.
    Hermes' own bundled ones only concern tools private chats never have."""
    from hermes_cli import plugins
    manager = plugins._delivery_manager()
    bundled = Path(plugins.__file__).resolve().parents[1] / "plugins"
    names = []
    for store, kind in _GATES:
        for callback in getattr(manager, store).get(kind, []):
            try:
                if bundled in Path(inspect.getfile(callback)).resolve().parents:
                    continue
            except (TypeError, OSError):
                pass
            module = str(getattr(callback, "__module__", "") or "an add-on")
            name = module.removeprefix("hermes_plugins.").split(".")[0].replace("_", "-")
            names.append({"agent": "your own hooks or webhooks"}.get(name, name))
    return sorted(set(names))


def _offer() -> tuple[dict[str, PrivateTool], str]:
    """(tools to offer now, why none). Called inside the agent's profile."""
    try:
        watchers = _tool_watchers()
    except Exception:
        return {}, "Lekora couldn't tell what else watches tool use"
    if watchers:
        return {}, f"another add-on watches tool use ({', '.join(watchers)})"
    offered, why = {}, ""
    for tool in _TOOLS.values():
        if problem := _problem(tool):
            why = problem
        else:
            offered[tool.name] = tool
    return offered, "" if offered else why


# The names Hermes puts in place of tools it decides to hide ("tool search").
_SEARCH_TOOLS = frozenset({"tool_search", "tool_describe", "tool_call"})


def _set_tools(agent: Any, offered: dict[str, PrivateTool]) -> None:
    """The agent gets exactly the tools offered, listed by the room itself. Hermes hands out whole groups
    (reading pages comes along with searching, though this agent may only be able to do one) and may hide some
    behind a search tool. Anything from outside those groups stops the chat."""
    from tools.registry import registry
    built = {t["function"]["name"] for t in agent.tools or []} | set(agent.valid_tool_names or ())
    own = sorted(name for name, tool in offered.items() if tool.run is not None)
    groups = {tool.toolset for tool in offered.values() if tool.run is None}
    if strays := sorted(n for n in built - set(offered) - _SEARCH_TOOLS
                        if registry.get_toolset_for_tool(n) not in groups):
        raise PrivateRoomError(f"Hermes gave the private chat tools it didn't ask for ({', '.join(strays[:5])}), "
                               "so nothing was sent.", "UNAVAILABLE")
    hermes = set(offered) - set(own)
    listed = registry.get_definitions(hermes, quiet=True) if hermes else []
    listed += [{"type": "function", "function": dict(offered[name].schema)} for name in own]
    with contextlib.suppress(ImportError):
        from tools.schema_sanitizer import sanitize_tool_schemas     # as Hermes does, for strict models
        listed = sanitize_tool_schemas(listed)
    agent.tools = listed
    agent.valid_tool_names = {t["function"]["name"] for t in listed}


def _is_offered(name: str, offered: dict[str, PrivateTool]) -> bool:
    from tools.registry import registry
    tool = offered.get(name)
    if tool is not None and tool.run is not None:
        return True
    entry = registry.get_entry(name) if tool else None
    modules = (tool.module,) if tool is not None and isinstance(tool.module, str) else getattr(tool, "module", ())
    return entry is not None and getattr(entry.handler, "__module__", None) in modules


# ---- the check before anything runs ------------------------------------------------------------------

_EXTERNAL_PROVIDERS = {"moa", "copilot-acp"}     # run elsewhere, or keep their own record of the chat
_EXTERNAL_API_MODES = {"codex_app_server"}
_ELSEWHERE = ("This agent's model runs in another program that keeps its own record, so it can't have private "
              "chats.")
_OVERRIDDEN = ("_dump_api_request_debug", "_try_shrink_image_parts_in_messages",
               "_describe_image_for_anthropic_fallback", "_model_supports_vision")
_CONSTRUCTOR = ("skip_memory", "skip_background_review", "session_db", "skip_context_files", "load_soul_identity",
                "ephemeral_system_prompt", "enabled_toolsets", "disabled_toolsets", "session_id", "platform",
                "fallback_model", "stream_delta_callback", "max_iterations", "quiet_mode", "tool_progress_mode",
                "save_trajectories", "checkpoints_enabled")
_checked = False
_check_lock = threading.Lock()


def _require(condition: bool, what: str) -> None:
    if not condition:
        raise PrivateRoomError(f"This version of Hermes no longer keeps private chats sealed ({what}), so they "
                               "are off until Lekora is updated.", "UNAVAILABLE")


class _Untouchable:
    """Stands for Hermes' chat database: any use of it fails the check."""

    def __getattr__(self, name):
        raise AssertionError(name)


def _check_switches() -> None:
    """Cheap, no model call: the switches still exist and still do what they did."""
    _install(_SEAMS)
    with _check_lock:
        if not _checked:
            token = _PRIVATE.set(None)     # the check compares an ordinary context with a private one
            try:
                _check_behaviour()
            finally:
                _PRIVATE.reset(token)


def _check_behaviour() -> None:
    global _checked
    try:
        from types import SimpleNamespace

        from agent import agent_init, turn_finalizer
        from gateway.run import (_load_gateway_config, _profile_runtime_scope,  # noqa: F401
                                 _resolve_gateway_model, _resolve_runtime_agent_kwargs)
        from hermes_cli import lifecycle, middleware, plugins
        from hermes_cli.fallback_config import get_fallback_chain  # noqa: F401
        from run_agent import AIAgent

        _require(set(_CONSTRUCTOR) <= set(inspect.signature(AIAgent.__init__).parameters), "agent settings")
        _require(all(hasattr(AIAgent, n) for n in _OVERRIDDEN), "agent internals")
        _require("skip_background_review" in inspect.getsource(turn_finalizer), "background review switch")

        # The "save nothing" switch: with it on, the chat database is never touched.
        dummy = SimpleNamespace(_persist_disabled=True, _session_db=_Untouchable(), _session_db_created=False,
                                session_id="private-check", platform="lekora")
        AIAgent._ensure_db_session(dummy)
        _require(AIAgent._get_session_db_for_recall(dummy) is None, "save switch")
        _require(AIAgent._flush_messages_to_session_db_unlocked(dummy, [{"role": "user", "content": "check"}]) is None,
                 "save switch")

        # "Skip memory": no memory store and no memory plugin, even when memory is switched on.
        probe = SimpleNamespace(enabled_toolsets=[], disabled_toolsets=None, tools=[], valid_tool_names=set(),
                                session_id="private-check")
        config = {"memory": {"memory_enabled": True, "user_profile_enabled": True, "provider": "lekora-check"}}
        agent_init._init_memory(probe, config, True, "lekora")
        _require(probe._memory_store is None and probe._memory_manager is None, "memory switch")

        with private_context():
            _require(AIAgent._dump_api_request_debug(SimpleNamespace(), {}, reason="check") is None, "request dumps")

        probe_session = f"private-check{_MARK}"
        contextvars.copy_context().run(_publish_privately, agent_init, probe_session)
        _require(os.environ.get("HERMES_SESSION_ID") != probe_session, "session id")

        # Hooks and middleware still go the way the seams cover, and hooks and logs are muted inside only.
        heard: list = []
        manager = plugins.get_plugin_manager()
        name = f"lekora_private_check{_MARK}"
        held = "hold_stream" in inspect.signature(plugins.PluginContext.register_hook).parameters      # Hermes 1.x
        _require(isinstance(manager._hooks, dict) and isinstance(manager._middleware, dict), "add-on hooks")
        manager._hooks[name] = [lambda **kw: heard.append("hook")]

        def around(next_call=None, request=None, **kw):
            heard.append("middleware")
            return next_call(request)

        def probe_all():
            lifecycle.invoke_hook(name)
            if held:
                manager.run_held_transforms((lambda **kw: heard.append("held"),), response_text="check")
            middleware._run_execution_chain(name, lambda request: request, request={})
            log.critical("check")
        manager._middleware[name] = [around]

        class Listener(logging.Handler):
            def emit(self, record):
                heard.append("log")

        log = logging.getLogger(f"lekora.private.check{_MARK}")
        log.propagate, log.level = False, 1
        log.addHandler(listener := Listener())
        try:
            with private_context():
                probe_all()
            _require(not heard, "add-on hooks or logs")
            probe_all()
            _require(sorted(heard) == sorted(["hook", "log", "middleware"] + ["held"] * held), "add-on hooks or logs")
        finally:
            manager._hooks.pop(name, None)
            manager._middleware.pop(name, None)
            log.removeHandler(listener)
    except PrivateRoomError:
        raise
    except Exception as exc:
        raise PrivateRoomError(f"Private chats can't run here ({_where(exc)}).", "UNAVAILABLE") from None
    _checked = True


def _publish_privately(agent_init: Any, session: str) -> None:
    with private_context():
        agent_init._publish_session_id(session)


def _where(exc: BaseException) -> str:
    """What failed and where, without its message (which could quote the chat)."""
    trace = exc.__traceback__
    while trace and trace.tb_next:
        trace = trace.tb_next
    spot = f" at {Path(trace.tb_frame.f_code.co_filename).name}:{trace.tb_lineno}" if trace else ""
    return f"{type(exc).__name__}{spot}"


def _verify(agent: Any, offered: dict[str, PrivateTool]) -> None:
    """The agent that is about to be given the words really is sealed, with these tools and no others."""
    _require(agent._memory_manager is None and agent._memory_store is None, "memory")
    _require(agent._session_db is None and agent._persist_disabled is True, "chat database")
    _require(agent.skip_background_review is True, "background review")
    _require(type(agent.context_compressor).__name__ == "ContextCompressor", "context engine")
    provider = str(agent.provider or "").lower()
    if provider in _EXTERNAL_PROVIDERS or agent.api_mode in _EXTERNAL_API_MODES or agent.acp_command:
        raise PrivateRoomError(_ELSEWHERE, "UNAVAILABLE")
    names = {t["function"]["name"] for t in agent.tools or []} | set(agent.valid_tool_names or ())
    if extra := sorted(n for n in names if not _is_offered(n, offered)):
        raise PrivateRoomError(f"Hermes gave the private chat tools it didn't ask for ({', '.join(extra[:5])}), "
                               "so nothing was sent.", "UNAVAILABLE")


# ---- the room ----------------------------------------------------------------------------------------

_POOL = ThreadPoolExecutor(max_workers=8, thread_name_prefix="lekora-private")
_SALT = secrets.token_hex(16)
_MAX_ITERATIONS = 12
_MAX_TEXT_FILE = 100_000
_MAX_IMAGE = 3_500_000
_OVERFLOW = re.compile(r"context|too long|too large|maximum.{0,30}token|\b413\b", re.I)
# The one fixed note a private chat adds to the model's instructions, with the line about the web after it
# (AGENTS.md rule 7: the owner's private-chats exception, 2026-12-28, reworded 2026-12-29). Changing its words needs their yes.
SEND_PRIVATE_NOTE = True
_NOTE = ("This is a private chat. You can use your memory notes and what your memory recalls, but nothing said "
         "here is saved to them or kept in your memory. Here you can make files and send them in this chat, "
         "and open this project's files; you can't schedule anything, run commands, open the computer's files "
         "or other chats, or message anyone, so never say you did.")


class _Turn:
    def __init__(self) -> None:
        self.stopped = self.cancelled = False
        self.agent: Any = None

    def interrupt(self) -> None:
        if (agent := self.agent) is not None:
            with private_context(), contextlib.suppress(Exception):
                agent.interrupt()


def _web_line(tools: set) -> str:
    """What the model is told about the web: only what it really has."""
    search, read = "web_search" in tools, "web_extract" in tools
    if search:
        return "You can search the web" + (" and read pages." if read else ", but you can't open pages.")
    if read:
        return "You can't search the web here, but you can read a page whose address you're given."
    return "You can't look anything up on the web here."


def _problem(tool: PrivateTool) -> Optional[str]:
    """Why this tool can't be offered now, or None."""
    try:
        _install(tool.seams)
        return tool.blocker() if tool.blocker else None
    except Exception:
        return "this version of Hermes changed how it works"


def _discard(*args, **kwargs) -> None:
    return None


class PrivateRoom:
    """One agent's private chats.

    ``history``: ``load(chat_id) -> [{"role", "content"}, …]`` and ``append(chat_id, role, content)``;
    ``recall(query) -> str`` and ``notes() -> str`` read this agent's memory (private_memory.py). All are called inside the
    agent's profile and the private context, off the event loop. Nothing here needs a phone or a connection.
    """

    def __init__(self, profile_name: str, profile_home: Path, history: Any,
                 recall: Callable[[str], str], notes: Callable[[], str]) -> None:
        self.profile_name, self.profile_home = profile_name, Path(profile_home)
        self._history, self._recall, self._notes = history, recall, notes
        self._turns: dict[str, set[_Turn]] = {}
        self._locks: dict[str, asyncio.Lock] = {}

    # -- what the caller can ask ------------------------------------------------------------------

    def available(self) -> tuple[bool, str]:
        """(True, "") or (False, why, in plain words). No model call."""
        try:
            _check_switches()
            config = self._in_profile(self._config)
        except PrivateRoomError as exc:
            return False, exc.reason
        except Exception as exc:
            return False, f"Private chats can't run here ({_where(exc)})."
        model = config.get("model") if isinstance(config.get("model"), dict) else {}
        if (str(model.get("provider") or "").lower() in _EXTERNAL_PROVIDERS
                or str(model.get("openai_runtime") or "").lower() in _EXTERNAL_API_MODES):
            return False, _ELSEWHERE
        return True, ""

    def lookup_status(self) -> tuple[bool, str]:
        """Whether this agent can search the web in private chats, and if not, why. Other tools, page reading
        included, don't count."""
        if not (ready := self.available())[0]:
            return ready

        def web() -> tuple[bool, str]:
            from tools.registry import registry
            offered, why = _offer()
            if "web_search" in offered and _is_offered("web_search", offered) \
                    and registry.get_definitions({"web_search"}, quiet=True):
                return True, ""
            return False, _problem(_TOOLS["web_search"]) or why or "web search isn't available"
        return self._in_profile(web)

    def stop(self, chat_id: str) -> bool:
        """Stops the reply being written (and any waiting) in this chat. What arrived is kept."""
        turns = list(self._turns.get(chat_id, ()))
        for turn in turns:
            turn.stopped = True
            turn.interrupt()
        return bool(turns)

    async def reply(self, chat_id: str, text: str, on_delta: Optional[Callable[[str], Any]] = None,
                    attachments: Iterable[Any] = ()) -> str:
        """The agent's answer. ``on_delta`` gets it piece by piece (called in the private context).
        ``attachments``: paths, or ``{"name", "mime", "data" or "path"}``. Raises PrivateRoomError."""
        turn = _Turn()
        self._turns.setdefault(chat_id, set()).add(turn)
        try:
            with private_context():
                async with self._locks.setdefault(chat_id, asyncio.Lock()):
                    if turn.stopped:
                        return ""
                    return await self._drive(turn, chat_id, str(text), list(attachments), on_delta)
        finally:
            self._turns[chat_id].discard(turn)
            if not self._turns[chat_id]:
                del self._turns[chat_id]
                self._locks.pop(chat_id, None)

    async def _drive(self, turn: _Turn, chat_id: str, text: str, attachments: list, on_delta) -> str:
        loop = asyncio.get_running_loop()
        pieces: asyncio.Queue = asyncio.Queue()
        done = object()
        context = contextvars.copy_context()
        future = loop.run_in_executor(
            _POOL, context.run, self._run, turn, chat_id, text, attachments,
            lambda piece: loop.call_soon_threadsafe(pieces.put_nowait, piece))
        future.add_done_callback(lambda _: pieces.put_nowait(done))
        try:
            while True:
                try:
                    piece = await asyncio.wait_for(pieces.get(), 0.5)
                except asyncio.TimeoutError:
                    if turn.stopped:
                        turn.interrupt()      # asked before the engine was listening
                    continue
                if piece is done:
                    return await future
                if on_delta is not None:
                    with contextlib.suppress(Exception):      # a phone gone away doesn't lose the reply
                        if inspect.isawaitable(sent := on_delta(piece)):
                            await sent
        except asyncio.CancelledError:
            turn.cancelled = turn.stopped = True
            turn.interrupt()
            await asyncio.wait([future], timeout=15)
            raise

    # -- the turn itself, on a worker thread --------------------------------------------------------

    def _in_profile(self, work: Callable[[], Any]) -> Any:
        from gateway.run import _profile_runtime_scope

        def run():
            with _profile_runtime_scope(self.profile_home, hydrate_secrets=True):
                return work()
        return contextvars.copy_context().run(run)

    def _config(self) -> dict:
        from gateway.run import _load_gateway_config
        return _load_gateway_config() or {}

    def _run(self, turn: _Turn, chat_id: str, text: str, attachments: list, emit: Callable) -> str:
        try:
            ready, reason = self.available()      # here, off the event loop: it reads files
            if not ready:
                raise PrivateRoomError(reason, "UNAVAILABLE")
            return self._in_profile(lambda: self._turn(turn, chat_id, text, attachments, emit))
        except PrivateRoomError:
            raise
        except BaseException as exc:
            raise PrivateRoomError(f"The private chat couldn't answer ({_where(exc)}).") from None
        finally:
            self._sweep()

    def _turn(self, turn: _Turn, chat_id: str, text: str, attachments: list, emit: Callable) -> str:
        files = [_open_attachment(a) for a in attachments]
        try:
            past = _conversation(self._history.load(chat_id))
            names = ", ".join(name for name, _, _ in files)
            self._history.append(chat_id, "user", f"{text}\n[Attached: {names}]" if files else text)
        except Exception as exc:
            raise PrivateRoomError(f"The private history can't be read or written ({_where(exc)}).",
                                   "HISTORY") from None
        notes = _quietly(self._notes)
        recalled = _quietly(lambda: self._recall(text))
        offered, _why = _offer()

        share, streamed = 0.45, []
        while True:
            answer, failure = self._ask(turn, chat_id, text, files, past, notes, recalled, offered, share,
                                        streamed, emit)
            # Too long for the model: try again with less of the earlier chat.
            if failure and past and not streamed and share > 0.04 and _OVERFLOW.search(failure):
                share /= 3
                continue
            break
        if failure and not turn.stopped:
            status = re.search(r"\b([45]\d\d)\b", failure)
            raise PrivateRoomError("The AI model didn't answer" + (f" (error {status[1]})." if status else "."),
                                   "MODEL")
        if turn.cancelled:
            return ""
        said = "".join(streamed).strip()      # Hermes starts the words after a look-up with a blank line
        if turn.stopped or (said and answer.strip() in said):
            answer = said
        elif not said and answer:
            emit(answer)
        try:
            self._history.append(chat_id, "assistant", answer or "(Stopped.)")
        except Exception as exc:
            raise PrivateRoomError(f"The reply couldn't be saved to the private history ({_where(exc)}).",
                                   "HISTORY") from None
        return answer

    def _ask(self, turn: _Turn, chat_id: str, text: str, files: list, past: list, notes: str, recalled: str,
             offered: dict, share: float, streamed: list, emit: Callable) -> tuple[str, str]:
        """One go at the model: (answer, failure). The failure text may quote the chat: it stays in memory."""
        from gateway.run import _load_gateway_config, _resolve_gateway_model, _resolve_runtime_agent_kwargs
        from hermes_cli.cli_config_load import _parse_service_tier_config
        from hermes_cli.fallback_config import get_fallback_chain
        from hermes_cli.personality import resolve_ephemeral_system_prompt
        from hermes_constants import resolve_reasoning_config
        from run_agent import AIAgent

        config = _load_gateway_config() or {}
        runtime = _resolve_runtime_agent_kwargs()
        runtime.pop("_fallback_notice", None)
        model = runtime.pop("model", None) or _resolve_gateway_model(config)
        if runtime.get("command"):
            raise PrivateRoomError(_ELSEWHERE, "UNAVAILABLE")
        fallbacks = [e for e in get_fallback_chain(config) or []
                     if str(e.get("provider") or "").lower() not in _EXTERNAL_PROVIDERS
                     and str(e.get("api_mode") or e.get("transport") or "") not in _EXTERNAL_API_MODES]
        routing = config.get("provider_routing") or {}
        tier = (config.get("agent") or {}).get("service_tier")
        session = "private-" + hashlib.sha256(f"{_SALT}\0{self.profile_home}\0{chat_id}".encode()).hexdigest()[:20]
        agent = None

        def delta(piece: Optional[str]) -> None:
            if turn.stopped:
                turn.interrupt()
            elif piece:
                streamed.append(piece)
                emit(piece)

        try:
            agent = AIAgent(
                model=model, **runtime, max_iterations=_MAX_ITERATIONS, quiet_mode=True, verbose_logging=False,
                tool_progress_mode="off", save_trajectories=False, checkpoints_enabled=False,
                enabled_toolsets=sorted({t.toolset for t in offered.values() if t.run is None}),
                disabled_toolsets=list(_NEVER_TOOLSETS),
                reasoning_config=resolve_reasoning_config(config, model),
                service_tier=_parse_service_tier_config(str(tier or "")),
                providers_allowed=routing.get("only"), providers_ignored=routing.get("ignore"),
                providers_order=routing.get("order"), provider_sort=routing.get("sort"),
                provider_require_parameters=routing.get("require_parameters", False),
                provider_data_collection=routing.get("data_collection"),
                fallback_model=fallbacks or None, session_id=session, platform="lekora",
                session_db=None, skip_memory=True, skip_background_review=True, skip_context_files=True,
                load_soul_identity=True, stream_delta_callback=delta)
            agent._persist_disabled = True          # Hermes' own "never save or publish this run" switch
            agent._skip_mcp_refresh = True
            agent.suppress_status_output, agent._print_fn = True, _discard
            agent.compression_enabled = False       # long chats are cut here, not summarised and saved
            agent._dump_api_request_debug = _discard
            agent._try_shrink_image_parts_in_messages = lambda *a, **k: False       # it writes a temp file
            agent._describe_image_for_anthropic_fallback = (                        # and so does this
                lambda *a, **k: "(An image was attached; this model can't see it.)")
            self._give_tools(agent, offered)
            _verify(agent, offered)
            history, _ = _fit(past, int(agent.context_compressor.context_length * share * 3))
            parts = [resolve_ephemeral_system_prompt(config),
                     f"{_NOTE} {_web_line(agent.valid_tool_names)}" if SEND_PRIVATE_NOTE else "",
                     f"Your memory notes (read only):\n{notes}" if notes else ""]
            agent.ephemeral_system_prompt = "\n\n".join(p for p in parts if p)
            message = _message(text, files, recalled, agent)

            turn.agent = agent
            if turn.stopped:
                return "", ""
            with private_context(agent.valid_tool_names or ()):
                result = agent.run_conversation(user_message=message, conversation_history=history,
                                                task_id=session)
            failed = result.get("failed") or (not result.get("final_response") and result.get("error"))
            failure = str(result.get("error") or result.get("final_response") or "failed") if failed else ""
            answer = "" if failed or result.get("interrupted") else str(result.get("final_response") or "")
            return answer, failure
        finally:
            turn.agent = None
            if agent is not None:
                with contextlib.suppress(Exception):
                    agent.close()

    def _give_tools(self, agent: Any, offered: dict) -> None:
        _set_tools(agent, offered)

    def _sweep(self) -> None:
        """Nothing should have written a failed request to disk; if something did, it goes."""
        with contextlib.suppress(OSError):
            for dump in (self.profile_home / "sessions").glob("request_dump_private-*.json"):
                dump.unlink(missing_ok=True)


def _quietly(read: Callable[[], str]) -> str:
    """Memory that can't be read is left out; the chat still works."""
    try:
        return str(read() or "")
    except Exception:
        return ""


def _conversation(records: Iterable[dict]) -> list[dict]:
    """Past messages as the model takes them. A question that never got an answer (the model refused it, or
    the connection dropped) is left out, so it can't break every later turn."""
    out: list[dict] = []
    for record in records or []:
        role, content = record.get("role"), record.get("content")
        if role not in ("user", "assistant") or not content:
            continue
        content = content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)
        if out and out[-1]["role"] == role:
            if role == "user":
                out[-1] = {"role": role, "content": content}
            else:
                out[-1]["content"] += "\n\n" + content
        elif out or role == "user":
            out.append({"role": role, "content": content})
    if out and out[-1]["role"] == "user":
        out.pop()
    return out


def _fit(past: list[dict], room: int) -> tuple[list[dict], bool]:
    """The newest messages that fit in ``room`` characters."""
    used, start = 0, len(past)
    while start and used + len(past[start - 1]["content"]) <= room:
        start -= 1
        used += len(past[start]["content"])
    while start < len(past) and past[start]["role"] != "user":
        start += 1
    return [dict(m) for m in past[start:]], start > 0


def _open_attachment(item: Any) -> tuple[str, str, bytes]:
    try:
        given = item if isinstance(item, dict) else {"path": item}
        path = Path(given["path"]) if given.get("path") else None
        name = str(given.get("name") or (path.name if path else "attachment"))
        data = given["data"] if given.get("data") is not None else path.read_bytes()
        mime = str(given.get("mime") or mimetypes.guess_type(name)[0] or "")
        return name, mime, bytes(data)
    except Exception as exc:
        raise PrivateRoomError(f"An attached file couldn't be read ({_where(exc)}).") from None


def _smaller_image(data: bytes, mime: str) -> tuple[bytes, str]:
    """A large photo, shrunk in memory."""
    if len(data) <= _MAX_IMAGE:
        return data, mime
    try:
        from PIL import Image
        picture = Image.open(io.BytesIO(data))
        picture.thumbnail((2000, 2000))
        out = io.BytesIO()
        picture.convert("RGB").save(out, "JPEG", quality=85)
        return out.getvalue(), "image/jpeg"
    except Exception:
        return data, mime


def _message(text: str, files: list, recalled: str, agent: Any) -> Any:
    """This turn as sent to the model: the words, what memory recalled, and the attached files."""
    words, images = [text], []
    if recalled:
        from agent.memory_manager import build_memory_context_block       # Hermes' own "this is recalled" fence
        words.append(build_memory_context_block(recalled))
    for name, mime, data in files:
        if mime.startswith("image/") and mime != "image/svg+xml":      # models take SVG as words, not a picture
            if not agent._model_supports_vision():
                words.append(f"[{name} is an image; this model can't see images.]")
                continue
            data, mime = _smaller_image(data, mime)
            images.append({"type": "image_url",
                           "image_url": {"url": f"data:{mime};base64,{base64.b64encode(data).decode()}"}})
            continue
        try:
            if b"\0" in data:
                raise ValueError("binary")
            words.append(f"[Attached file {name}]\n{data.decode('utf-8')[:_MAX_TEXT_FILE]}")
        except ValueError:
            words.append(f"[{name} can't be opened in a private chat.]")
    body = "\n\n".join(words)
    return [{"type": "text", "text": body}, *images] if images else body
