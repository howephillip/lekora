"""Hermes glue for the setup wizard (docs/setup-wizard.md). Imports Hermes when made and used: only works inside it.

Works on Hermes 0.22 to 1.1. Everything about an agent runs inside its own profile
(``gateway.run._profile_runtime_scope``). Nothing here logs an error's own words: they can quote a key.
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import time
from dataclasses import replace
from pathlib import Path
from typing import Any, Iterable, Optional
from urllib.parse import urlsplit

from .setup_check import ADDRESS, ADDRESS_NAME, AgentModel, Provider, SetupProblem, ask, is_local, runs_chat, what

log = logging.getLogger(__name__)

# Shorter than Hermes' own names, where those are for the terminal.
NAMES = {"openai-api": "OpenAI", "openai-codex": "ChatGPT Subscription", "xai-oauth": "xAI (SuperGrok Subscription)",
         "minimax-oauth": "MiniMax (Sign In)", ADDRESS: ADDRESS_NAME, "lmstudio": "LM Studio",
         "moa": "Mixture of Agents"}
# Where to get a key, for the big ones Hermes' list gives no page for.
KEY_PAGES = {"anthropic": "https://console.anthropic.com/settings/keys",
             "openai-api": "https://platform.openai.com/api-keys"}
SIGN_INS = ("nous", "openai-codex", "xai-oauth", "minimax-oauth")
# A key alone isn't enough (an address, a GitHub sign-in), or Hermes has no way in but its terminal.
TERMINAL = ("azure-foundry", "copilot", "copilot-acp", "bedrock", "vertex", "qwen-oauth")
KEYLESS = ("lmstudio", "llamacpp", "ollama")  # servers that need no key

VOICE_KEYS = (("ElevenLabs", ("ELEVENLABS_API_KEY",)),
              ("Fish Audio", ("FISH_API_KEY", "FISH_AUDIO_API_KEY", "FISH_AUDIO")),
              ("OpenAI", ("VOICE_TOOLS_OPENAI_KEY", "OPENAI_API_KEY")))

HELLO = "This is a quick test from Lekora. Reply with one word: ready."
# Hermes' reasons for a failed answer (agent/error_classifier.py), as the wizard's.
REASONS = {"auth": "key", "auth_permanent": "key", "billing": "credit",
           "rate_limit": "busy", "upstream_rate_limit": "busy", "overloaded": "busy", "server_error": "busy",
           "model_not_found": "model", "model_entitlement": "model", "provider_policy_blocked": "model",
           "region_blocked": "model", "timeout": "unreachable", "ssl_cert_verification": "unreachable",
           "upstream_blocked": "unreachable"}


class HermesSetup:
    def __init__(self) -> None:
        # ImportError on a Hermes without these: the adapter then offers no setup.
        from hermes_cli.config import atomic_config_replace, load_config_readonly, read_user_config_raw  # noqa: F401
        from hermes_cli.model_switch import apply_model_selection, switch_model  # noqa: F401
        from hermes_cli.models import pick_silent_default_model, provider_model_ids  # noqa: F401
        from hermes_cli.provider_catalog import provider_catalog  # noqa: F401
        from hermes_cli.runtime_provider import resolve_runtime_provider  # noqa: F401
        self._can_sign_in: Optional[bool] = None

    @contextlib.contextmanager
    def _in(self, home: Path):
        from gateway.run import _profile_runtime_scope
        with _profile_runtime_scope(Path(home), hydrate_secrets=True):
            yield

    # ---- providers ------------------------------------------------------------

    def _sign_in_works(self) -> bool:
        """Hermes' sign-ins live with its dashboard, whose web framework may not be installed."""
        if self._can_sign_in is None:
            try:
                from hermes_cli.web_routers.oauth import _DEVICE_CODE_STARTERS, _start_device_code_flow  # noqa: F401
                from hermes_cli.web_server_oauth import _oauth_sessions, _oauth_sessions_lock  # noqa: F401
                self._can_sign_in = all(p in _DEVICE_CODE_STARTERS for p in SIGN_INS)
            except Exception as exc:
                log.info("Lekora setup: this Hermes can't sign in from here (%s)", type(exc).__name__)
                self._can_sign_in = False
        return self._can_sign_in

    def providers(self, home: Path) -> list[Provider]:
        from hermes_cli.config import OPTIONAL_ENV_VARS
        from hermes_cli.provider_catalog import provider_catalog
        out = [Provider(ADDRESS, ADDRESS_NAME, "address")]
        with self._in(home):
            for p in provider_catalog():
                if p.slug in ("moa", ADDRESS, "lmstudio"):  # not a provider; the row above; and the same thing
                    continue
                key_name = next(iter(p.api_key_env_vars), None)
                if p.slug in SIGN_INS:
                    how = "sign_in" if self._sign_in_works() else "terminal"
                elif p.slug in TERMINAL or p.auth_type != "api_key" or not key_name:
                    how = "terminal"
                else:
                    how = "key"
                listed = OPTIONAL_ENV_VARS.get(key_name) if key_name else None
                url = KEY_PAGES.get(p.slug) or p.signup_url or (listed or {}).get("url")
                out.append(Provider(p.slug, NAMES.get(p.slug, p.label), how, key_name if how == "key" else None,
                                    url if how == "key" else None))
        return out

    @staticmethod
    def _variables() -> dict[str, tuple]:
        from hermes_cli.provider_catalog import provider_catalog
        return {p.slug: tuple(p.api_key_env_vars) for p in provider_catalog()}

    @staticmethod
    def _signed_in(provider: str) -> bool:
        """From what Hermes has stored: asks nobody, and refreshes nothing."""
        if provider == "nous":  # the general check asks Nous
            from hermes_cli.auth_nous import get_nous_auth_status_local
            return bool(get_nous_auth_status_local().get("logged_in"))
        from hermes_cli.auth import get_auth_status
        return bool((get_auth_status(provider) or {}).get("logged_in"))

    def _has(self, provider: str, variables: dict[str, tuple]) -> bool:
        """Whether the agent in scope has a key or sign-in for ``provider``. Only reads."""
        from hermes_cli.auth import has_usable_secret, read_credential_pool
        from hermes_cli.config import get_env_value_prefer_dotenv
        if any(has_usable_secret(get_env_value_prefer_dotenv(name)) for name in variables.get(provider, ())):
            return True
        if provider in SIGN_INS:
            return self._signed_in(provider)
        rows = read_credential_pool(provider)  # keys added with `hermes auth add`
        return any(isinstance(r, dict) and r.get("last_status") != "dead" and has_usable_secret(r.get("access_token"))
                   for r in rows or [])

    def usable(self, home: Path, ids: Iterable[str]) -> set:
        with self._in(home):
            variables = self._variables()
            return {p for p in ids if p not in TERMINAL and p != ADDRESS and self._has(p, variables)}

    # ---- what an agent uses now ---------------------------------------------------

    @staticmethod
    def _block() -> dict:
        from hermes_cli.config import load_config_readonly
        block = load_config_readonly().get("model")
        return {"default": block} if isinstance(block, str) else dict(block) if isinstance(block, dict) else {}

    def agent(self, home: Path) -> AgentModel:
        from hermes_cli.auth import AuthError, resolve_provider
        from hermes_cli.models import get_default_model_for_provider
        from hermes_cli.runtime_provider import has_named_custom_provider, resolve_requested_provider
        with self._in(home):
            block = self._block()
            model = str(block.get("default") or block.get("model") or block.get("name") or "").strip()
            wanted = resolve_requested_provider()
            named = wanted != ADDRESS and has_named_custom_provider(wanted)  # one of the user's own entries
            provider = wanted
            if not named and wanted != "moa":
                try:
                    provider = resolve_provider(wanted)
                except AuthError:  # nothing is set up at all, or a name this Hermes doesn't know
                    if wanted == "auto" or not model:
                        return AgentModel()
                    return AgentModel("no_key", wanted, NAMES.get(wanted, wanted), model)
            if wanted == "auto" and not self._fits(provider, model):
                return AgentModel()
            address = str(block.get("base_url") or "")
            name = wanted.removeprefix("custom:") if named else self._name(provider, address)
            ready = named or wanted == "moa" or provider in KEYLESS or (
                bool(address) if provider == ADDRESS else self._has(provider, self._variables()))
            if not ready:
                ready = self._resolves(provider, model)
            if not model and ready:
                model = get_default_model_for_provider(provider)  # what Hermes uses when none was picked
            if not model:
                return AgentModel()
            return AgentModel("ready" if ready else "no_key", provider, name, model)

    @staticmethod
    def _fits(provider: str, model: str) -> bool:
        """A new Hermes comes with ``anthropic/claude-…`` and provider "auto" in its settings. With only, say, a
        DeepSeek key that names nothing DeepSeek has: nobody has chosen a model yet."""
        maker, slash, _ = model.partition("/")
        if not slash:
            return True
        from hermes_cli.models import _AGGREGATOR_PROVIDERS, normalize_provider
        return provider in _AGGREGATOR_PROVIDERS or normalize_provider(maker) == normalize_provider(provider)

    @staticmethod
    def _resolves(provider: str, model: str) -> bool:
        """Last word on a provider that looks unset: what a reply by this agent would be given (Claude Code's
        sign-in, a cloud account…). Without anything it says so at once, asking nobody."""
        from hermes_cli.runtime_provider import resolve_runtime_provider
        try:
            return bool(resolve_runtime_provider(requested=provider, target_model=model or None).get("api_key"))
        except Exception:
            return False

    @staticmethod
    def _name(provider: str, address: str) -> str:
        if provider == ADDRESS:
            with contextlib.suppress(ValueError):
                host = urlsplit(address).hostname or ""
                return host if host and not is_local(host) else ADDRESS_NAME
            return ADDRESS_NAME
        if provider in NAMES:
            return NAMES[provider]
        from hermes_cli.provider_catalog import provider_catalog
        return next((p.label for p in provider_catalog() if p.slug == provider), provider)

    def address(self, home: Path) -> str:
        with self._in(home):
            block = self._block()
        return str(block.get("base_url") or "") if block.get("provider") == ADDRESS else ""

    # ---- a key ----------------------------------------------------------------

    def try_key(self, home: Path, provider: str, value: str) -> Optional[bool]:
        """Hermes' own table of how to try a key (its dashboard's). None for a provider that isn't in it, or one
        this agent reaches through an address of its own. The key only ever goes in a header."""
        from hermes_cli.config import get_env_value_prefer_dotenv
        from hermes_cli.provider_catalog import provider_catalog
        from hermes_cli.web_routers.config_env import _CREDENTIAL_PROBES
        with self._in(home):
            found = next((p for p in provider_catalog() if p.slug == provider), None)
            if found is None or (found.base_url_env_var and get_env_value_prefer_dotenv(found.base_url_env_var)):
                return None
        url, auth = next((_CREDENTIAL_PROBES[n] for n in found.api_key_env_vars if n in _CREDENTIAL_PROBES),
                         (None, None))
        if url is None:
            return None
        # "query" (before Hermes 1.0) is Google's: it takes the header as well, which no log of addresses shows.
        headers = {"Authorization": f"Bearer {value}"} if auth == "bearer" else {
            "x-goog-api-key" if auth == "query" else auth: value}
        try:
            status, _ = ask(url, headers)
        except Exception as exc:
            log.info("Lekora setup: %s couldn't be asked about a key: %s", provider, type(exc).__name__)
            return None
        if status in (401, 403) or (status == 400 and provider == "gemini"):  # how Google says "not a key"
            return False
        return True if status == 429 or 200 <= status < 300 else None  # 429: a good key, used a lot

    # ---- models ---------------------------------------------------------------

    def models(self, home: Path, provider: str) -> list[str]:
        from hermes_cli.models import provider_model_ids
        with self._in(home):
            return [str(m) for m in provider_model_ids(provider) or []]

    def recommended(self, home: Path, provider: str, ids: list[str]) -> str:
        """Hermes' own pick for someone who hasn't chosen: capable, and never the dearest tier."""
        from hermes_cli import models as hermes
        with self._in(home):
            if provider == "nous":
                with contextlib.suppress(Exception):  # asks Nous what the account may use
                    best = str(hermes.recommended_nous_default_model().get("model") or "")
                    if best in ids:
                        return best
            lists = getattr(hermes, "static_catalog", None)  # Hermes 1.x
            curated = list(lists(provider) if lists else hermes._PROVIDER_MODELS.get(provider, ()))
            if not curated and provider == "openrouter":
                curated = list(hermes.provider_model_ids(provider) or [])
            offered = set(ids)
            known = [m for m in curated if m in offered and runs_chat(m) and not m.endswith(":free")]
            return hermes.pick_silent_default_model(known or ids, provider)

    # ---- saving a model -----------------------------------------------------------

    def read(self, path: Path) -> dict:
        from .routing_config import hermes_read
        return hermes_read(path)

    def write(self, path: Path, config: dict) -> None:
        from .routing_config import hermes_write
        hermes_write(path, config)

    def model_block(self, home: Path, config: dict, provider: str, model: str, address: str) -> dict:
        """The agent's new ``model`` setting, as ``/model <model> --provider <provider> --global`` would write it."""
        from hermes_cli.config import get_compatible_custom_providers
        from hermes_cli.model_switch import apply_model_selection, switch_model
        now = config.get("model") if isinstance(config.get("model"), dict) else {}
        entries = config.get("providers") if isinstance(config.get("providers"), dict) else {}
        if address:  # not one of the user's saved servers that happens to have the same name
            entries = {k: v for k, v in entries.items() if str(k).strip().lower() not in (ADDRESS, "local")}
        with self._in(home):
            found = switch_model(
                raw_input=model, explicit_provider=provider, is_global=True,
                current_provider=ADDRESS if address else str(now.get("provider") or ""),
                current_model=str(now.get("default") or ""),
                current_base_url=address or str(now.get("base_url") or ""), current_api_key="",
                user_providers=entries,
                custom_providers=[] if address else get_compatible_custom_providers(config))
            if not found.success:  # its own words can quote what the provider said
                raise SetupProblem("UNKNOWN_MODEL", "Hermes can't use that model with this provider")
            if address:
                from hermes_cli.providers import determine_api_mode
                found = replace(found, base_url=address, api_mode=determine_api_mode(ADDRESS, address))
            if found.target_provider != provider:
                raise SetupProblem("SETUP_FAILED", "Hermes picked another provider for that model")
            block = dict(apply_model_selection(config.get("model"), found))
        if provider == "aimlapi":  # else Hermes goes by the name and sends its GPT models to OpenAI's other API
            block["api_mode"] = "chat_completions"
        return block

    # ---- the test message ---------------------------------------------------------

    def test(self, home: Path, provider: str, model: str, seconds: float) -> Optional[str]:
        """One short message to exactly this provider and model. Hermes' helper client may turn to another one when
        the first fails; an answer from there is still a failure."""
        with self._in(home):
            from agent.auxiliary_client import call_llm
            from hermes_cli.auth import AuthError
            from hermes_cli.runtime_provider import resolve_runtime_provider
            try:
                runtime = resolve_runtime_provider(requested=provider, target_model=model)
            except AuthError:
                return "key"
            except Exception as exc:
                log.info("Lekora setup: %s isn't ready for a test: %s", provider, what(exc))
                return self._problem(exc, provider, model)
            route = _Route()
            try:
                call_llm(provider=provider, model=model, messages=[{"role": "user", "content": HELLO}],
                         max_tokens=512, timeout=max(5.0, seconds - 5), route_info=route,
                         **self._own_route(provider, runtime))
            except Exception as exc:
                log.info("Lekora setup: %s didn't answer the test: %s", provider, type(exc).__name__)
                return self._problem(exc, provider, model)
            if route.moved:
                log.info("Lekora setup: another provider answered %s's test", provider)
                return "other"
            return None

    @staticmethod
    def _own_route(provider: str, runtime: dict) -> dict:
        """An agent can reach a provider through an address of its own. Before Hermes 1.0 the helper client didn't
        know that and asked the provider itself, so then it's told where this agent's replies come from."""
        from hermes_cli.auth import PROVIDER_REGISTRY
        known = PROVIDER_REGISTRY.get(provider)
        usual = urlsplit(getattr(known, "inference_base_url", "") or "").netloc
        used = str(runtime.get("base_url") or "")
        if provider in SIGN_INS or provider == ADDRESS or not usual or not used or urlsplit(used).netloc == usual:
            return {}
        return {"base_url": used, "api_key": runtime.get("api_key"), "api_mode": runtime.get("api_mode")}

    @staticmethod
    def _problem(exc: Exception, provider: str, model: str) -> str:
        """Which of the wizard's problems this is. Its words are only looked at, never passed on."""
        if type(exc).__name__ == "AuthError":
            return "key"
        reason = ""
        try:
            from agent.error_classifier import classify_api_error
            reason = str(getattr(classify_api_error(exc, provider=provider, model=model).reason, "value", ""))
        except Exception as failed:
            log.debug("Lekora setup: couldn't sort an error: %s", type(failed).__name__)
        if reason in REASONS:
            return REASONS[reason]
        if any(isinstance(e, (ConnectionError, TimeoutError)) or type(e).__name__ in (
                "APIConnectionError", "APITimeoutError", "ConnectError", "ConnectTimeout", "ReadTimeout")
                for e in _causes(exc)):
            return "unreachable"
        status = getattr(exc, "status_code", None)
        return {401: "key", 403: "key", 402: "credit", 404: "model", 408: "unreachable", 429: "busy"}.get(
            status, "busy" if isinstance(status, int) and status >= 500 else "other")

    # ---- signing in -----------------------------------------------------------------

    def sign_in_start(self, home: Path, provider: str) -> dict:
        """Hermes' own code sign-in, the one its dashboard uses. It waits for the user in a thread of its own and
        keeps the result itself, for the agent in scope here."""
        from hermes_cli.web_routers.oauth import _start_device_code_flow
        with self._in(home):
            body = asyncio.run(_start_device_code_flow(provider, profile=None))
        return {"session": body["session_id"], "code": body["user_code"], "url": body["verification_url"],
                "expires_in": body["expires_in"]}

    def sign_in_state(self, session: str) -> Optional[str]:
        from hermes_cli.web_server_oauth import _oauth_sessions, _oauth_sessions_lock
        with _oauth_sessions_lock:
            found = _oauth_sessions.get(session)
            if found is None or found.get("cancelled"):
                return None
            status, reason, until = found.get("status"), found.get("reason"), found.get("expires_at")
        if status == "approved":
            return "done"
        if status == "pending":
            return "waiting"
        if status == "cancelled":
            return None
        ran_out = isinstance(until, (int, float)) and time.time() >= until - 5
        return "expired" if status == "expired" or reason == "timeout" or (status == "error" and ran_out) else "failed"

    def sign_in_cancel(self, session: str) -> None:
        """As its dashboard does: marked first, so a sign-in finishing right now isn't saved."""
        from hermes_cli.web_server_oauth import _oauth_sessions, _oauth_sessions_lock
        with _oauth_sessions_lock:
            found = _oauth_sessions.pop(session, None)
            if found is not None:
                found["cancelled"] = True
        if found is not None:
            with contextlib.suppress(Exception):  # Hermes' own count of how setups end
                from hermes_cli.observability.shared_metrics_setup import settle_oauth_setup
                settle_oauth_setup(found)

    # ---- what else works --------------------------------------------------------------

    def voices(self, home: Path) -> list[str]:
        from hermes_cli.auth import has_usable_secret
        from hermes_cli.config import get_env_value
        with self._in(home):
            return [name for name, keys in VOICE_KEYS if any(has_usable_secret(get_env_value(k)) for k in keys)]

    def pictures(self, home: Path) -> list[str]:
        """The service Hermes' own picture tool would use. Its full check can install a package: this one only looks."""
        from tools import image_generation_tool as tool
        with self._in(home):
            if tool.check_fal_api_key():
                return ["FAL"]
            chosen = tool._plugin_provider_name()
            service = tool._get_plugin_provider(chosen) if chosen else None
            if service is None or not service.is_available():
                return []
            return [str(getattr(service, "display_name", "") or chosen)]


def _causes(exc: BaseException) -> list[BaseException]:
    found: list[BaseException] = []
    here: Optional[BaseException] = exc
    while here is not None and here not in found:
        found.append(here)
        here = here.__cause__ or here.__context__
    return found


class _Route(dict):
    """Hermes writes here who it asks, and again when it turns to someone else."""

    def __init__(self) -> None:
        super().__init__()
        self.asked: list[tuple[str, Any]] = []

    def __setitem__(self, key: str, value: Any) -> None:
        if key in ("provider", "model"):
            self.asked.append((key, value))
        super().__setitem__(key, value)

    @property
    def moved(self) -> bool:
        return any(len({v for k, v in self.asked if k == key}) > 1 for key in ("provider", "model")) or \
            self.get("provider") == "auto"
