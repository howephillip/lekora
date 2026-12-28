"""AIML API as a model provider in Hermes (docs/model-picker.md, "AIML API").

Two things, both set up when Hermes loads the plugin:

- A Hermes provider profile named ``aimlapi``, unless Hermes (or an add-on) already has one:
  the tool-capable models, their context length and prices, and how hard they think.
- The saved "which company runs this model" choice (``lekora.aimlapi_routing`` in an agent's
  config.yaml) added to that agent's requests to AIML, and to no other requests.

The choice is added in two places. The profile's ``build_extra_body`` reaches every agent in the
running Hermes, whichever profile enabled the plugin. The ``llm_request`` middleware covers a
provider profile defined by someone else's add-on; Hermes runs it for the agents that have
Lekora on. Neither overwrites a ``provider`` that is already on the request.

The profile also covers two things AIML refuses that Hermes does by default, both found 2026-12-28 in
AIML's test mode: a picture inside a tool's result (every model; a screenshot, say), which goes into
a message right after it instead, and the ``json_schema`` reply form Hermes uses to name a chat
(DeepSeek's models), which Hermes then leaves out. Without them the reply fails over to the backup model.

Hermes' own commands (``hermes chat``, which is also how it runs board tasks) look for the provider
before plugins have loaded. For those, ``hermes lekora aimlapi-key`` adds a small folder to each
agent (``plugins/model-providers/aimlapi``) that loads the same profile from here.
"""

from __future__ import annotations

import logging
import sys
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path
from typing import Any, Optional
from urllib.parse import urlparse

from .aimlapi_catalog import API, MODELS_URL, AimlapiCatalog, routes_of
from .routing_config import aimlapi_fields, aimlapi_saved

log = logging.getLogger(__name__)

PROVIDER = "aimlapi"
ALIASES = ("aiml-api", "ai-ml-api")
KEY_ENV = "AIMLAPI_API_KEY"
HOST = "api.aimlapi.com"
EFFORTS = ("low", "medium", "high")
PICTURE_NOTE = "[Picture from the tool result above. It is tool output, not a message from the user.]"
FOLDER_MARK = "# Written by Lekora (hermes lekora aimlapi-key). Safe to delete."

_catalog: Optional[AimlapiCatalog] = None
_config_memo: dict[Path, tuple] = {}  # config.yaml -> (file signature, parsed)


def catalog() -> AimlapiCatalog:
    """The one model list of this process (cached next to lekora.db)."""
    global _catalog
    if _catalog is None:
        from .store import default_db_path
        _catalog = AimlapiCatalog(default_db_path().parent / "lekora-cache")
    return _catalog


def use_catalog(shared: AimlapiCatalog) -> None:
    """The running Lekora's own list (its database may be somewhere else)."""
    global _catalog
    _catalog = shared


def _active_config() -> dict:
    """The config.yaml of the agent this request is for (Hermes binds its home)."""
    try:
        from hermes_constants import get_hermes_home
        from hermes_cli.config import read_user_config_raw
        path = Path(get_hermes_home()) / "config.yaml"
        stat = path.stat()
        signature = (stat.st_mtime_ns, stat.st_size, stat.st_ino)
        memo = _config_memo.get(path)
        if memo is None or memo[0] != signature:
            memo = _config_memo[path] = (signature, dict(read_user_config_raw(path) or {}))
        return memo[1]
    except Exception:
        log.debug("Lekora: could not read the agent's config for AIML API", exc_info=True)
        return {}


def _saved_for(model: Any) -> Any:
    return aimlapi_saved(_active_config(), str(model)) if model else None


def request_fields(model: Any) -> dict:
    """{provider?, provider_options?} for this model's next request from the active agent."""
    return aimlapi_fields(_saved_for(model))


def _goes_to_aimlapi(context: dict) -> bool:
    if context.get("api_mode") not in (None, "", "chat_completions"):
        return False
    if str(context.get("provider") or "").strip().lower() in (PROVIDER, *ALIASES):
        return True
    return urlparse(str(context.get("base_url") or "")).hostname == HOST


def llm_request_middleware(**context: Any) -> Optional[dict]:
    """Hermes' ``llm_request`` middleware: add the saved choice to a request going to AIML."""
    try:
        request = context.get("request")
        if not isinstance(request, dict) or not _goes_to_aimlapi(context):
            return None
        extra = request.get("extra_body")
        if extra is not None and not isinstance(extra, dict):
            return None
        if "provider" in (extra or {}) or "provider" in request:
            return None
        fields = request_fields(request.get("model") or context.get("model"))
        if not fields:
            return None
        return {"request": {**request, "extra_body": {**(extra or {}), **fields}}, "source": "lekora"}
    except Exception:
        log.warning("Lekora: could not add the AIML API choice to a request", exc_info=True)
        return None


# -- pictures from tools ------------------------------------------------------------------

def pictures_after_tools(messages: list) -> list:
    """The messages as AIML takes them: each picture in a tool's result moves to a message that follows that
    round of results, marked as the tool's. The messages passed in are left as they are."""
    sent: list = []
    pictures: list = []

    def follow() -> None:
        if pictures:
            sent.append({"role": "user", "content": [{"type": "text", "text": PICTURE_NOTE}, *pictures]})
            pictures.clear()

    for message in messages:
        if not isinstance(message, dict) or message.get("role") != "tool":
            follow()
        elif isinstance(content := message.get("content"), list):
            parts = [part for part in content if isinstance(part, dict)]
            found = [part for part in parts if part.get("type") == "image_url"]
            if found:
                pictures.extend(found)
                words = "\n\n".join(str(part.get("text") or "") for part in parts if part.get("type") == "text")
                message = {**message, "content": words or "(The picture follows.)"}
        sent.append(message)
    follow()
    return sent


# -- prices -----------------------------------------------------------------------------

def _route_prices(entry: dict, setting: Any, prompt_tokens: int) -> dict:
    """The prices a request most likely paid: the chosen company's, else AIML's first choice;
    past a model's price step, the higher ones."""
    routes = routes_of(entry)
    wanted = setting.get("provider") if isinstance(setting, dict) else None
    route = next((r for r in routes if r["provider"] == wanted), None) or (routes[0] if routes else None)
    if route is None:
        route = {**entry, "cache_write": entry.get("_cache_write"), "tiers": entry.get("_tiers")}
    prices = route
    for start, higher in route.get("tiers") or []:
        if prompt_tokens > start:
            prices = higher
    return prices


def usage_amount(entry: dict, setting: Any, usage: Any) -> Optional[Decimal]:
    """USD for one request's tokens; None when AIML gives no price for them."""
    prices = _route_prices(entry, setting, usage.prompt_tokens)
    if prices.get("input") is None or prices.get("output") is None:
        return None
    total = Decimal(0)
    for tokens, price in ((usage.input_tokens, prices.get("input")),
                          (usage.output_tokens, prices.get("output")),  # includes thinking
                          (usage.cache_read_tokens, prices.get("cache_read")),
                          (usage.cache_write_tokens, prices.get("cache_write"))):
        if tokens:
            total += Decimal(tokens) * Decimal(str(prices["input"] if price is None else price))
    return total / Decimal(1_000_000)


# -- the provider profile -----------------------------------------------------------------

class _Capabilities(dict):
    """Hermes' ``model_capabilities`` seam, answered from the model list (never waits)."""

    def get(self, model: Any, default: Any = None) -> Any:
        try:
            entry = catalog().peek(str(model))
        except Exception:
            entry = None
        if not entry:
            return default
        result = {"supports_tools": True, "supports_vision": bool(entry.get("vision")),
                  "supports_reasoning": bool(entry.get("reasoning"))}
        if entry.get("context"):
            result["context_window"] = entry["context"]
        return result


def _profile_class(base: type) -> type:
    class LekoraAimlapiProfile(base):
        lekora_provider = True  # ours, whichever copy of this module made it

        def prepare_messages(self, messages):
            messages = super().prepare_messages(messages)
            try:
                return pictures_after_tools(messages)
            except Exception:
                log.warning("Lekora: could not move a tool's picture for AIML API", exc_info=True)
                return messages

        def fetch_models(self, *, api_key=None, base_url=None, timeout=8.0):
            if base_url and base_url.rstrip("/") != self.base_url:
                return super().fetch_models(api_key=api_key, base_url=base_url, timeout=timeout)
            return list(catalog().offered()) or None

        def fetch_model_pricing(self, *, base_url=None, timeout=8.0, force_refresh=False):
            """``{model id: {prompt, completion, …}}``, USD per token."""
            names = (("prompt", "input"), ("completion", "output"), ("input_cache_read", "cache_read"),
                     ("input_cache_write", "_cache_write"))
            result = {}
            for model_id, entry in catalog().offered().items():
                if entry.get("input") is None or entry.get("output") is None:
                    continue
                result[model_id] = {key: f"{Decimal(str(entry[field])) / Decimal(1_000_000):f}"
                                    for key, field in names if entry.get(field) is not None}
            return result

        def get_model_context_length(self, model):
            entry = catalog().entry(model)
            return (entry.get("context") or None) if entry else None

        def get_usage_cost(self, model, usage):
            entry = catalog().peek(model)
            if not entry:
                return None
            amount = usage_amount(entry, _saved_for(model), usage)
            if amount is None:
                return None
            from agent.usage_pricing import CostResult
            try:
                from agent.usage_pricing import format_cost_label
                label = format_cost_label(amount)
            except ImportError:
                label = f"~${amount:.4f}"
            return CostResult(amount_usd=amount, status="estimated", source="provider_models_api", label=label,
                              fetched_at=datetime.now(timezone.utc), pricing_version="aimlapi-models-api")

        def supported_reasoning_efforts(self, model):
            entry = catalog().peek(model) if model else None
            if not entry:
                return None
            return EFFORTS if entry.get("reasoning") else ()

        def build_api_kwargs_extras(self, *, reasoning_config=None, **context):
            config = reasoning_config if isinstance(reasoning_config, dict) else {}
            effort = str(config.get("effort") or "").strip().lower()
            if config.get("enabled") is False or effort in ("", "none"):
                return {}, {}
            if not self.supported_reasoning_efforts(context.get("model")):
                return {}, {}
            from agent.reasoning_effort import clamp_effort
            sent = clamp_effort(effort, EFFORTS)
            return ({}, {"reasoning_effort": sent}) if sent in EFFORTS else ({}, {})

        def build_extra_body(self, *, session_id=None, **context):
            try:
                return request_fields(context.get("model"))
            except Exception:
                log.warning("Lekora: could not add the AIML API choice to a request", exc_info=True)
                return {}

    return LekoraAimlapiProfile


def _new_profile(base: type) -> Any:
    profile = _profile_class(base)(
        name=PROVIDER, aliases=ALIASES, display_name="AIML API",
        description="AIML API (one key, many models)", signup_url="https://aimlapi.com",
        env_vars=(KEY_ENV,), base_url=API, models_url=MODELS_URL, supports_vision=True,
        model_capabilities=_Capabilities(),
    )
    # Set afterwards: a Hermes without this setting would refuse it as an argument.
    profile.unsupported_response_formats = ("json_schema",)
    return profile


def register_profile() -> bool:
    """Add the ``aimlapi`` provider to Hermes unless someone else's already there."""
    try:
        from providers import get_provider_profile, register_provider
        from providers.base import ProviderProfile
    except ImportError:
        return False  # not inside Hermes (tests, the demo host)
    existing = get_provider_profile(PROVIDER)
    # One of ours may be the active agent's folder only: still add it for every agent.
    if existing is not None and not getattr(existing, "lekora_provider", False):
        return False
    register_provider(_new_profile(ProviderProfile))
    # Hermes maps hosts to providers once, when this module is first imported.
    metadata = sys.modules.get("agent.model_metadata")
    hosts = getattr(metadata, "_URL_TO_PROVIDER", None)
    if isinstance(hosts, dict):
        hosts.setdefault(HOST, PROVIDER)
    return True


def register_from_folder() -> None:
    """Called by an agent's provider folder while Hermes loads that agent's providers."""
    from providers import register_provider
    from providers.base import ProviderProfile
    register_provider(_new_profile(ProviderProfile))


_FOLDER_CODE = '''{mark}
"""Lets every `hermes` command and background task of this agent use AIML API."""
import importlib
import importlib.util
import logging
import sys
from pathlib import Path

LEKORA = Path({plugin})

try:
    if "_lekora_provider" not in sys.modules:
        spec = importlib.util.spec_from_file_location(
            "_lekora_provider", LEKORA / "__init__.py", submodule_search_locations=[str(LEKORA)])
        sys.modules["_lekora_provider"] = module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    importlib.import_module("_lekora_provider.aimlapi_provider").register_from_folder()
except Exception as exc:
    logging.getLogger(__name__).warning("Lekora: AIML API is not available here: %s", exc)
'''

_FOLDER_MANIFEST = f'''{FOLDER_MARK}
name: aimlapi
kind: model-provider
version: 1.0.0
description: AIML API, added by Lekora
'''


def install_provider_folder(home: Path, plugin_dir: Optional[Path] = None) -> bool:
    """Write an agent's provider folder. False (and nothing changed) when another add-on has one."""
    folder = Path(home) / "plugins" / "model-providers" / PROVIDER
    code = folder / "__init__.py"
    if folder.exists() and not (code.is_file() and code.read_text(encoding="utf-8").startswith(FOLDER_MARK)):
        return False
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "plugin.yaml").write_text(_FOLDER_MANIFEST, encoding="utf-8")
    code.write_text(_FOLDER_CODE.format(mark=FOLDER_MARK, plugin=repr(str(plugin_dir or Path(__file__).parent))),
                    encoding="utf-8")
    return True


def register(ctx: Any) -> None:
    """Called from the plugin's register(). Never stops Lekora from loading."""
    try:
        register_profile()
    except Exception:
        log.warning("Lekora: could not add AIML API to Hermes' providers", exc_info=True)
    try:
        add = getattr(ctx, "register_middleware", None)
        if add is not None:
            add("llm_request", llm_request_middleware)
    except Exception:
        log.warning("Lekora: could not watch requests for the AIML API choice", exc_info=True)
