"""Which companies OpenRouter may use for a model: Hermes' ``provider_routing`` setting.

For OpenRouter this is the one routing setting Lekora writes outside its own section of Hermes'
config (AGENTS.md rule 8, exception agreed with the owner on 2026-11-09). Only the entry
``provider_routing.models."<model id>"`` of the agent's own ``config.yaml`` is written,
and only when the user saves a routing choice for that model. Hermes re-reads it on every
request, so it applies from the next message.

Before every write the file is copied to ``<Hermes>/lekora-backups/config/<agent>/``:
the very first copy (``config.yaml.original``, from before Lekora ever changed it) is kept
forever, plus the ten newest dated copies. Writing goes through Hermes' own config writer
(keeps comments, refuses to drop other settings).

AIML API's choice is Lekora's own (Hermes has no setting for it), so it is kept in Lekora's section,
``lekora.aimlapi_routing."<model id>"`` (``{provider, sort?, data_collection?}``), with the same
backups; the plugin adds it to that agent's requests to AIML (aimlapi_provider.py).
"""

from __future__ import annotations

import shutil
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional

KEEP_BACKUPS = 10
MODES = ("balanced", "cheapest", "fastest", "one", "only", "prefer")

Read = Callable[[Path], dict]
Write = Callable[[Path, dict], None]


class RoutingError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


def hermes_read(path: Path) -> dict:
    from hermes_cli.config import read_user_config_raw
    return read_user_config_raw(path)


def hermes_write(path: Path, data: dict) -> None:
    # A full, deliberate state: removing a model's routing must really remove it.
    from hermes_cli.config import atomic_config_replace
    atomic_config_replace(path, data)


def routing_for(mode: str, hosts: Optional[list[str]] = None, no_training: bool = False) -> Optional[dict]:
    """The setting for a choice in the app (None = OpenRouter's default balancing).
    ``no_training``: OpenRouter only uses hosts that don't store or train on prompts."""
    if mode == "balanced":
        setting: dict = {}
    elif mode == "cheapest":
        setting = {"sort": "price"}
    elif mode == "fastest":
        setting = {"sort": "throughput"}
    elif mode in ("one", "only", "prefer"):
        if not hosts:
            raise RoutingError("INVALID_ROUTING", "Choose at least one company")
        if mode == "one":
            setting = {"only": list(hosts)[:1]}
        else:
            setting = {"only": list(hosts)} if mode == "only" else {"order": list(hosts)}
    else:
        raise RoutingError("INVALID_ROUTING", "Unknown routing choice")
    if no_training:
        setting["data_collection"] = "deny"
    return setting or None


def describe(routing: Optional[dict]) -> dict:
    """The app's view of a saved setting: {mode, hosts}."""
    if not isinstance(routing, dict) or not routing:
        return {"mode": "balanced", "hosts": [], "no_training": False}
    no_training = routing.get("data_collection") == "deny"
    rest = {k: v for k, v in routing.items() if k != "data_collection"}
    if not rest:
        return {"mode": "balanced", "hosts": [], "no_training": no_training}
    if set(rest) == {"only"} and isinstance(rest["only"], list):
        return {"mode": "one" if len(rest["only"]) == 1 else "only", "hosts": list(rest["only"]), "no_training": no_training}
    if set(rest) == {"order"} and isinstance(rest["order"], list):
        return {"mode": "prefer", "hosts": list(rest["order"]), "no_training": no_training}
    if set(rest) == {"sort"} and rest["sort"] == "price":
        return {"mode": "cheapest", "hosts": [], "no_training": no_training}
    if set(rest) == {"sort"} and rest["sort"] in ("throughput", "latency"):
        return {"mode": "fastest", "hosts": [], "no_training": no_training}
    # Set by hand in config.yaml: shown as such, not overwritten unless the user saves something else.
    return {"mode": "custom", "hosts": [], "no_training": no_training}


OPENTREE = "opentree"  # AIML's only company with settings of its own
AIML_SORTS = ("price", "throughput")            # what the app offers
AIML_WIRE_SORTS = ("price", "throughput", "latency")


def aimlapi_setting(mode: str, hosts: Optional[list[str]] = None, no_training: bool = False,
                    sort: Optional[str] = None) -> Optional[dict]:
    """AIML API's saved choice (None = Automatic: AIML picks, and switches if one is down).
    ``sort`` and ``no_training`` only mean something to OpenTree, so they're dropped elsewhere."""
    if mode == "balanced":
        return None
    if mode != "one":
        raise RoutingError("INVALID_ROUTING", "Unknown routing choice")
    if not hosts:
        raise RoutingError("INVALID_ROUTING", "Choose a company")
    setting: dict = {"provider": hosts[0]}
    if hosts[0] == OPENTREE:
        if sort in AIML_SORTS:
            setting["sort"] = sort
        elif sort:
            raise RoutingError("INVALID_ROUTING", "Unknown way of choosing")
        if no_training:
            setting["data_collection"] = "deny"
    return setting


def aimlapi_describe(setting: Any) -> dict:
    """The app's view of a saved AIML choice: {mode, hosts, no_training, sort?}."""
    automatic = {"mode": "balanced", "hosts": [], "no_training": False}
    custom = {"mode": "custom", "hosts": [], "no_training": False}
    if not setting:
        return automatic
    if not isinstance(setting, dict):
        return custom
    provider, rest = setting.get("provider"), {k for k in setting if k != "provider"}
    if provider in (None, "auto"):
        return automatic if not rest else custom
    if not isinstance(provider, str):
        return custom
    if not rest:
        return {"mode": "one", "hosts": [provider], "no_training": False}
    if provider != OPENTREE or rest - {"sort", "data_collection"}:
        return custom
    sort = setting.get("sort")
    if sort is not None and sort not in AIML_SORTS:
        return custom
    view = {"mode": "one", "hosts": [provider], "no_training": setting.get("data_collection") == "deny"}
    if sort:
        view["sort"] = sort
    return view


def aimlapi_fields(setting: Any) -> dict:
    """What a saved choice adds to a request to AIML: {provider?, provider_options?}."""
    provider = setting.get("provider") if isinstance(setting, dict) else None
    if not isinstance(provider, str) or not provider or provider == "auto":
        return {}
    fields: dict = {"provider": provider}
    if provider == OPENTREE:  # every other company rejects provider_options
        options = {}
        if setting.get("sort") in AIML_WIRE_SORTS:
            options["sort"] = setting["sort"]
        if setting.get("data_collection") in ("allow", "deny"):
            options["data_collection"] = setting["data_collection"]
        if options:
            fields["provider_options"] = options
    return fields


def aimlapi_saved(config: Any, model_id: str) -> Any:
    """The entry ``lekora.aimlapi_routing."<model id>"`` of a config, if any."""
    section = config.get("lekora") if isinstance(config, dict) else None
    models = section.get("aimlapi_routing") if isinstance(section, dict) else None
    return models.get(model_id) if isinstance(models, dict) else None


class RoutingConfig:
    def __init__(self, backup_root: Path, read: Read = hermes_read, write: Write = hermes_write,
                 clock: Callable[[], datetime] = lambda: datetime.now(timezone.utc)) -> None:
        self.backup_root = Path(backup_root)
        self._read, self._write, self._clock = read, write, clock

    def current(self, config_path: Path, model_id: str) -> dict:
        data = self._read(config_path) or {}
        models = ((data.get("provider_routing") or {}).get("models") or {})
        return describe(models.get(model_id))

    def saved_hosts(self, config_path: Path, model_id: str) -> list[str]:
        """The hosts in the model's saved choice, whether or not they still run it."""
        return self.current(config_path, model_id)["hosts"]

    def custom(self, config_path: Path, model_id: str, no_training: bool) -> dict:
        """A setting made by hand, with only "no training" (``data_collection``) changed."""
        data = self._read(config_path) or {}
        saved = ((data.get("provider_routing") or {}).get("models") or {}).get(model_id)
        if describe(saved)["mode"] != "custom":
            raise RoutingError("INVALID_ROUTING", "This model has no settings made by hand any more")
        setting = dict(saved)
        if no_training:
            setting["data_collection"] = "deny"
        elif setting.get("data_collection") == "deny":
            del setting["data_collection"]
        return setting

    def save(self, profile_id: str, config_path: Path, model_id: str, routing: Optional[dict]) -> dict:
        """Write (or remove) the model's routing; returns {mode, hosts, backup}."""
        backup = self._save_entry(profile_id, config_path, "provider_routing", "models", model_id, routing)
        return dict(describe(routing), backup=backup)

    def aimlapi_current(self, config_path: Path, model_id: str) -> dict:
        return aimlapi_describe(aimlapi_saved(self._read(config_path) or {}, model_id))

    def save_aimlapi(self, profile_id: str, config_path: Path, model_id: str, setting: Optional[dict]) -> dict:
        backup = self._save_entry(profile_id, config_path, "lekora", "aimlapi_routing", model_id, setting)
        return dict(aimlapi_describe(setting), backup=backup)

    def _save_entry(self, profile_id: str, config_path: Path, section_key: str, models_key: str,
                    model_id: str, value: Optional[dict]) -> Optional[str]:
        """Set or remove ``<section>.<models>."<model id>"``; returns the backup made, or None
        when there was nothing to change."""
        data = self._read(config_path) or {}
        section = data.get(section_key)
        section = dict(section) if isinstance(section, dict) else {}
        models = dict(section.get(models_key) or {})
        if (models.get(model_id) or None) == value:
            return None
        backup = self.backup(profile_id, config_path)
        if value is None:
            models.pop(model_id, None)
        else:
            models[model_id] = value
        if models:
            section[models_key] = models
        else:
            section.pop(models_key, None)
        updated = dict(data)
        if section:
            updated[section_key] = section
        else:
            updated.pop(section_key, None)
        self._write(config_path, updated)
        return str(backup) if backup else None

    def backup(self, profile_id: str, config_path: Path) -> Optional[Path]:
        """Copy config.yaml before a change; keep the original plus the newest ten."""
        if not Path(config_path).is_file():
            return None
        folder = self.backup_root / profile_id
        folder.mkdir(parents=True, exist_ok=True)
        original = folder / "config.yaml.original"
        if not original.exists():
            shutil.copy2(config_path, original)
        stamp = self._clock().strftime("%Y%m%d-%H%M%S")
        target = folder / f"config.yaml.{stamp}"
        n = 1
        while target.exists():
            n += 1
            target = folder / f"config.yaml.{stamp}-{n}"
        shutil.copy2(config_path, target)
        dated = sorted(p for p in folder.glob("config.yaml.2*"))
        for old in dated[:-KEEP_BACKUPS]:
            old.unlink(missing_ok=True)
        return target
