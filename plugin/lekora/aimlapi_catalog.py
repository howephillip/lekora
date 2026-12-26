"""AIML API's public model list: models, prices and which companies run each (docs/model-picker.md).

Only models a Hermes agent can use are kept: they chat, call tools, and keep enough of a chat in
mind (Hermes refuses smaller ones). The list is public
and anonymous: nothing about the user or their key is sent. It is kept for an hour, on disk next
to lekora.db; an older copy is used when AIML API can't be reached.

Two ways in: ``models()`` / ``find()`` / ``hosts()`` may wait for the network (the gateway calls
them off the event loop); ``peek()`` never does, so Hermes' own hot paths can use it.
"""

from __future__ import annotations

import json
import logging
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional

from .openrouter_catalog import http_json

log = logging.getLogger(__name__)

API = "https://api.aimlapi.com/v1"
MODELS_URL = f"{API}/models?include=capabilities,pricing,providers"
CHAT_TYPE = "openai/chat-completions"
CATALOG_TTL = 3600
RETRY_AFTER = 60  # after a failed fetch, hot paths don't try again for this long
FETCH_TIMEOUT = 30  # the whole list is a few megabytes
MIN_CONTEXT = 64_000  # Hermes' own floor (agent.model_metadata): an agent on a smaller model won't start
# AIML's spellings of some makers, as they call themselves.
MAKER_NAMES = {"Open AI": "OpenAI", "X AI": "xAI", "LiquidAI": "Liquid AI", "Minimax AI": "MiniMax"}
Fetch = Callable[[str], Any]   # url -> parsed JSON

COMPANY_NAMES = {
    "aimlapi": "AIML API", "alibaba": "Alibaba", "anthropic": "Anthropic", "bytedance": "ByteDance",
    "deepseek": "DeepSeek", "fiftyx": "FiftyX", "google": "Google", "minimax": "MiniMax",
    "mistral": "Mistral", "moonshot": "Moonshot AI", "openai": "OpenAI", "opentree": "OpenTree",
    "relace": "Relace", "scaledown": "ScaleDown", "stepfun": "StepFun", "tencent": "Tencent",
    "togetherai": "Together AI", "wafer": "Wafer", "xai": "xAI", "zhipu": "Zhipu",
}


def company_name(key: str) -> str:
    """A readable name for AIML's provider key."""
    if key in COMPANY_NAMES:
        return COMPANY_NAMES[key]
    own = "aimlapi-inference-"
    if key.startswith(own):
        return f"AIML API ({key[len(own):].replace('-', ' ').title()})"
    return key.replace("-", " ").title()


def fetch_json(url: str) -> Any:
    return http_json(url, timeout=FETCH_TIMEOUT)


def _number(value: Any) -> Optional[float]:
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if 0 <= number < float("inf") else None


def prices_from(units: Any) -> dict:
    """USD per million text tokens from AIML's price units: {input, output, cache_read, cache_write}."""
    fields = {("provided", "user"): "input", ("generated", "model"): "output",
              ("cached", "user"): "cache_read", ("cache_write", "user"): "cache_write"}
    prices: dict[str, Optional[float]] = {name: None for name in fields.values()}
    for unit in units if isinstance(units, list) else []:
        if not isinstance(unit, dict) or unit.get("name") != "token" or unit.get("content") != "text":
            continue
        if unit.get("phase") != "inference":
            continue
        field = fields.get((unit.get("origin"), unit.get("author")))
        price, per = _number(unit.get("price")), _number(unit.get("per"))
        if field and price is not None and per:
            prices[field] = round(price / per * 1_000_000, 6)
    return prices


def _tiers(pricing: dict) -> list:
    """Higher prices past a prompt length: [[from_tokens, prices], …], shortest first."""
    tiers = []
    for tier in pricing.get("thresholds") or []:
        if isinstance(tier, dict) and (start := _number(tier.get("from"))):
            tiers.append([int(start), prices_from(tier.get("units"))])
    return sorted(tiers, key=lambda t: t[0])


def maker_of(model_id: str) -> str:
    return model_id.split("/", 1)[0]


def _released(value: Any) -> int:
    try:
        return int(datetime.strptime(str(value)[:10], "%Y-%m-%d").replace(tzinfo=timezone.utc).timestamp())
    except ValueError:
        return 0


def _hermes_refuses(model_id: str) -> bool:
    """Ids Hermes won't switch to (it takes "…-image" ones for image makers), when asked inside Hermes."""
    try:
        from hermes_cli.chat_catalog import is_known_non_chat_model
    except ImportError:
        return False
    return bool(is_known_non_chat_model(model_id))


def parse_model(raw: dict) -> Optional[dict]:
    """One catalog entry, or None when a Hermes agent can't use it. Keys starting with ``_`` stay
    on this machine (routes, price tiers)."""
    if not isinstance(raw, dict) or raw.get("type") != CHAT_TYPE:
        return None
    abilities = raw.get("capabilities")
    model_id = str(raw.get("id") or "")
    if not model_id or not isinstance(abilities, list) or "tools" not in abilities:
        return None
    info = raw.get("info") if isinstance(raw.get("info"), dict) else {}
    context = int(_number(info.get("contextLength")) or 0)
    if 0 < context < MIN_CONTEXT or _hermes_refuses(model_id):
        return None
    developer = str(info.get("developer") or maker_of(model_id).replace("-", " ").title())
    pricing = raw.get("pricing") if isinstance(raw.get("pricing"), dict) else {}
    prices = prices_from(pricing.get("units"))
    maker = maker_of(model_id)
    entry: dict[str, Any] = {
        "id": model_id,
        "name": str(info.get("name") or model_id),
        "maker": maker,
        "maker_name": MAKER_NAMES.get(developer, developer),
        "created": _released(info.get("releasedAt")),
        "context": context,
        "input": prices["input"],
        "output": prices["output"],
        "cache_read": prices["cache_read"],
        "free": prices["input"] == 0 and prices["output"] == 0,
        "reasoning": "reasoning" in abilities,
        "vision": "vision" in abilities,
        "files": "file_input" in abilities,
        "web_search": "web_search" in abilities,
        "audio": "audio" in abilities,
        "zdr": bool(info.get("zdr")),
    }
    discount = _number(info.get("discount_percent_x100"))
    if discount and discount <= 10_000:
        entry["discount"] = discount / 10_000
    if info.get("description"):
        entry["description"] = str(info["description"])
    if output := _number(info.get("outputMax")):
        entry["max_output"] = int(output)
    providers = raw.get("providers") if isinstance(raw.get("providers"), dict) else {}
    entry["_cache_write"] = prices["cache_write"]
    entry["_tiers"] = _tiers(pricing)
    entry["_primary"] = str(providers.get("primary") or "")
    entry["_rank"] = _number(info.get("popularityRank"))
    entry["_hottest"] = info.get("isHottest") is True
    fallbacks = []
    for other in providers.get("fallback") or []:
        if not isinstance(other, dict) or not other.get("provider"):
            continue
        own = other.get("pricing") if isinstance(other.get("pricing"), dict) else {}
        fallbacks.append({"provider": str(other["provider"]), **prices_from(own.get("units")), "tiers": _tiers(own)})
    entry["_fallbacks"] = fallbacks
    return entry


def parse_models(payload: Any) -> list[dict]:
    """The tool-capable models of AIML's list, one per id, popular first (then newest)."""
    rows = payload.get("data") if isinstance(payload, dict) else None
    found: dict[str, dict] = {}
    for raw in rows if isinstance(rows, list) else []:
        entry = parse_model(raw)
        if entry and entry["id"] not in found:
            found[entry["id"]] = entry
    models = sorted(found.values(), key=lambda m: (-m["created"], m["id"]))
    # "Popular": AIML's own rank; the ones it calls hottest but didn't rank come after, newest first.
    last = 0
    for model in models:
        if model["_rank"] is not None:
            model["popular"] = int(model["_rank"])
            last = max(last, model["popular"])
    for model in models:
        if model["_rank"] is None and model["_hottest"]:
            last += 1
            model["popular"] = last
    models.sort(key=lambda m: (m.get("popular") is None, m.get("popular") or 0, -m["created"], m["id"]))
    for model in models:
        model.pop("_rank", None)
        model.pop("_hottest", None)
    return models


def public(entry: dict) -> dict:
    """What the phone gets."""
    return {k: v for k, v in entry.items() if not k.startswith("_")}


def routes_of(entry: dict) -> list[dict]:
    """The companies that run a model: AIML's primary first, then the fallbacks cheapest first.
    Each: {provider, input, output, cache_read, cache_write, tiers, default}."""
    own = {k: entry.get(k) for k in ("input", "output", "cache_read")}
    own["cache_write"], own["tiers"] = entry.get("_cache_write"), entry.get("_tiers") or []
    primary = entry.get("_primary") or ""
    routes = [{"provider": primary, **own, "default": True}] if primary else []
    others: dict[str, dict] = {}
    for other in entry.get("_fallbacks") or []:
        if other["provider"] != primary:
            others.setdefault(other["provider"], other)

    def cost(route: dict) -> tuple:
        unknown = route.get("input") is None or route.get("output") is None
        return unknown, (route.get("input") or 0) + (route.get("output") or 0), route["provider"]
    return routes + [{**r, "default": False} for r in sorted(others.values(), key=cost)]


def host(route: dict, context: int) -> dict:
    """A route in the shape the phone shows hosts in (the OpenRouter one; unknowns are null)."""
    result = {
        "name": company_name(route["provider"]), "tag": route["provider"], "input": route.get("input"),
        "output": route.get("output"), "cache_read": route.get("cache_read"), "discount": 0, "context": context,
        "max_output": None, "quantization": None, "uptime": None, "status": None, "country": None,
        "privacy_url": None, "terms_url": None,
    }
    if route.get("default"):
        result["default"] = True
    return result


class AimlapiCatalog:
    def __init__(self, cache_dir: Optional[Path], fetch: Fetch = fetch_json,
                 clock: Callable[[], float] = time.time) -> None:
        self._cache_file = Path(cache_dir) / "aimlapi_models.json" if cache_dir else None
        self._fetch = fetch
        self._clock = clock
        self._lock = threading.Lock()       # one fetch at a time
        self._disk_lock = threading.Lock()
        self._data: Optional[dict[str, dict]] = None  # id -> entry, popular first
        self._fetched_at = 0.0
        self._failed_at: Optional[float] = None
        self._refreshing = False

    # -- may wait for the network ---------------------------------------------------

    def models(self) -> list[dict]:
        """Every tool-capable model (empty only when AIML was never reached)."""
        return [public(m) for m in self._current(retry=True).values()]

    def ids(self) -> list[str]:
        return list(self._current(retry=True))

    def offered(self) -> dict[str, dict]:
        """For Hermes' own pickers: id -> entry, popular first. Waits for the list only if there's
        none at all, so AIML being slow never holds up the other providers."""
        return self._peek() or self._current(retry=False)

    def find(self, model_id: str) -> Optional[dict]:
        entry = self._current(retry=True).get(model_id)
        return public(entry) if entry else None

    def can_use(self, model_id: str) -> Optional[bool]:
        """Whether an agent can use this model; None when the list couldn't be loaded."""
        data = self._current(retry=True)
        return model_id in data if data else None

    def entry(self, model_id: str) -> Optional[dict]:
        """A model with its routes, waiting for the list only if there's none at all yet."""
        return self.offered().get(model_id)

    def hosts(self, model_id: str) -> Optional[dict]:
        """{model, hosts}; None when the list couldn't be loaded."""
        data = self._current(retry=True)
        if not data:
            return None
        entry = data.get(model_id)
        hosts = [host(r, entry["context"]) for r in routes_of(entry)] if entry else []
        return {"model": model_id, "hosts": hosts}

    # -- never waits ------------------------------------------------------------------

    def peek(self, model_id: str) -> Optional[dict]:
        return self._peek().get(model_id)

    def peek_ids(self) -> set[str]:
        return set(self._peek())

    def _peek(self) -> dict[str, dict]:
        if self._data is None:
            self._load_disk()
        if self._data is not None and not self._fresh():
            self._refresh_behind()
        return self._data or {}

    def _refresh_behind(self) -> None:
        if self._refreshing or self._recently_failed():
            return
        self._refreshing = True

        def refresh() -> None:
            try:
                self._current(retry=False)
            finally:
                self._refreshing = False
        threading.Thread(target=refresh, daemon=True, name="lekora-aimlapi-models").start()

    def _fresh(self) -> bool:
        return self._data is not None and self._clock() - self._fetched_at < CATALOG_TTL

    def _recently_failed(self) -> bool:
        return self._failed_at is not None and self._clock() - self._failed_at < RETRY_AFTER

    def _current(self, retry: bool) -> dict[str, dict]:
        """``retry``: someone is asking, so try again even just after a failure (if there's no list)."""
        # Someone else is already fetching: an old list will do, only having none is worth the wait.
        if not self._lock.acquire(blocking=not self._data):
            return self._data
        try:
            if not self._fresh():
                self._load_disk()  # another process may have refreshed it
            # After a failure an old list is served at once, not after another wait.
            if self._fresh() or (self._recently_failed() and (self._data or not retry)):
                return self._data or {}
            try:
                models = parse_models(self._fetch(MODELS_URL))
                if not models:
                    raise ValueError("no tool-capable models in the answer")
                self._data, self._fetched_at = {m["id"]: m for m in models}, self._clock()
                self._failed_at = None
                self._save_disk()
            except Exception as exc:
                self._failed_at = self._clock()
                log.warning("Lekora: AIML API's model list is unavailable: %s", exc)
            return self._data or {}
        finally:
            self._lock.release()

    def _load_disk(self) -> None:
        if not self._cache_file:
            return
        with self._disk_lock:
            try:
                saved = json.loads(self._cache_file.read_text(encoding="utf-8"))
                fetched_at = float(saved["fetched_at"])
                if self._data is None or fetched_at > self._fetched_at:
                    self._data, self._fetched_at = {str(m["id"]): m for m in saved["models"]}, fetched_at
            except (OSError, ValueError, KeyError, TypeError):
                pass

    def _save_disk(self) -> None:
        if not self._cache_file:
            return
        try:
            self._cache_file.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._cache_file.with_suffix(f".{threading.get_ident()}.tmp")
            tmp.write_text(json.dumps({"fetched_at": self._fetched_at, "models": list(self._data.values())}),
                           encoding="utf-8")
            tmp.replace(self._cache_file)
        except OSError as exc:
            log.debug("Lekora: could not cache AIML API's model list: %s", exc)
