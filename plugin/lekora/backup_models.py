"""An agent's backup models (docs/backup-models.md): Hermes' own ``fallback_providers``, the models it
tries in order when the main one fails. Hermes reads the list again before each message.

Owner's choice (2026-12-28, rule 8 exception): only ``fallback_providers`` in the agent's config.yaml is
changed (and the older ``fallback_model`` removed, as ``hermes fallback`` does), through Hermes' own
config writer, after a backup.

An entry can hold more than its model: an address, the name of a key variable, even a key. None of that
is sent to the phone, which names a saved entry by ``ref`` only. A kept entry is written back as it was.
"""

from __future__ import annotations

import hashlib
import json
import logging
import shutil
import threading
from pathlib import Path
from typing import Any, Callable, Optional

from .openrouter_catalog import can_chat

log = logging.getLogger(__name__)

MOST = 10
# An entry with an address or key of its own belongs to its agent. Copied to another, Hermes would send
# that agent's own key to the address, so such a list is never written over an agent that lacks the entry.
TIED = ("base_url", "api_key", "key_env", "api_key_env")


class BackupModelsError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code = code
        self.reason = reason


def _identity(entry: dict) -> tuple[str, str, str]:
    return (str(entry.get("provider") or "").strip().lower(), str(entry.get("model") or "").strip().lower(),
            str(entry.get("base_url") or "").strip().rstrip("/").lower())


def _ref(entry: dict) -> str:
    return hashlib.sha256(json.dumps(_identity(entry)).encode()).hexdigest()[:16]


def chain(config: dict) -> list[dict]:
    """The entries Hermes would try, in order: ``fallback_providers``, then the older ``fallback_model``."""
    found: list[dict] = []
    seen: set = set()
    for key in ("fallback_providers", "fallback_model"):
        raw = config.get(key)
        for entry in raw if isinstance(raw, list) else [raw]:
            if not isinstance(entry, dict) or not str(entry.get("provider") or "").strip() \
                    or not str(entry.get("model") or "").strip():
                continue
            if _identity(entry) not in seen:
                seen.add(_identity(entry))
                found.append(entry)
    return found


def main_model(config: dict) -> Optional[dict]:
    model = config.get("model")
    if isinstance(model, str):
        model = {"default": model}
    if not isinstance(model, dict):
        return None
    name = str(model.get("default") or model.get("model") or "").strip()
    return {"provider": str(model.get("provider") or "").strip(), "model": name} if name else None


def _new_entry(item: dict) -> dict:
    """The entry for a model the phone picked. Raises for anything that isn't a model and a provider."""
    provider = str(item.get("provider") or "").strip().lower()
    model = str(item.get("model") or "").strip()
    # OpenRouter's "…Latest" models start with "~" (only there).
    name = model[1:] if model.startswith("~") else model
    if not name or len(model) > 200 or not all(c.isalnum() or c in "-_./:@" for c in name):
        raise BackupModelsError("INVALID_REQUEST", "That isn't a model name")
    if not provider or len(provider) > 64 or not all(c.isalnum() or c in "-_.:" for c in provider):
        raise BackupModelsError("INVALID_REQUEST", "That isn't a provider name")
    if provider == "openrouter" and not can_chat(model):
        raise BackupModelsError("INVALID_REQUEST", "OpenRouter only runs that model in batches. It can't be a backup.")
    entry = {"provider": provider, "model": model}
    if provider == "aimlapi":
        # Without this Hermes sends an AIML GPT-5 model to OpenAI's Responses API (it goes by the name).
        entry["api_mode"] = "chat_completions"
    return entry


class BackupModels:
    def __init__(self, home_of: Callable[[str], Path], read: Callable[[Path], dict],
                 write: Callable[[Path, dict], None], backup: Callable[[str, Path], Any],
                 profiles: Callable[[], list[str]]) -> None:
        self._home_of = home_of
        self._read = read
        self._write = write
        self._backup = backup
        self._profiles = profiles
        self._lock = threading.Lock()

    def _path(self, profile_id: str) -> Path:
        return Path(self._home_of(profile_id)) / "config.yaml"

    def _config(self, profile_id: str) -> dict:
        return dict(self._read(self._path(profile_id)) or {})

    def get(self, profile_id: str) -> dict:
        config = self._config(profile_id)
        entries = chain(config)
        mine = [_identity(e) for e in entries]
        agents = self._profiles()

        def same(other: str) -> bool:
            try:
                return [_identity(e) for e in chain(self._config(other))] == mine
            except Exception as exc:  # its words can quote a line of the file, keys and all
                log.debug("Lekora: could not read %s's backup models (%s)", other, type(exc).__name__)
                return False

        return {"main": main_model(config),
                "backups": [{"ref": _ref(e), "provider": str(e["provider"]).strip(), "model": str(e["model"]).strip()}
                            for e in entries],
                "same_for_all": all(same(a) for a in agents if a != profile_id),
                "agents": len(agents)}

    def set(self, profile_id: str, backups: Any, everyone: Any = False) -> dict:
        if not isinstance(backups, list) or len(backups) > MOST or not all(isinstance(b, dict) for b in backups):
            raise BackupModelsError("INVALID_REQUEST", f"Send at most {MOST} backup models")
        with self._lock:
            saved = {_ref(e): e for e in chain(self._config(profile_id))}
            known = {_identity(e): e for e in saved.values()}
            wanted: list[dict] = []
            for item in backups:
                if "ref" in item:
                    entry = saved.get(str(item["ref"]))
                    if entry is None:
                        raise BackupModelsError("CHANGED", "The list changed on Hermes. Open it again.")
                else:
                    entry = _new_entry(item)
                    entry = known.get(_identity(entry), entry)
                if _identity(entry) not in [_identity(e) for e in wanted]:
                    wanted.append(entry)
            self._save(profile_id, wanted, own=True)
            failed = []
            for other in self._profiles() if everyone is True else []:
                if other == profile_id:
                    continue
                try:
                    self._save(other, wanted, own=False)
                except Exception as exc:
                    log.warning("Lekora: could not write %s's backup models (%s)", other, type(exc).__name__)
                    failed.append(other)
        result = self.get(profile_id)
        if everyone is True:
            result["failed"] = failed
        return result

    def _save(self, profile_id: str, wanted: list[dict], own: bool) -> None:
        path = self._path(profile_id)
        config = self._config(profile_id)
        if not own:
            if not path.parent.is_dir():  # an agent deleted meanwhile is not brought back
                raise FileNotFoundError(path.parent)
            # This agent's own settings for a model win.
            theirs = {_identity(e): e for e in chain(config)}
            if any(_identity(e) not in theirs and any(e.get(k) for k in TIED) for e in wanted):
                raise ValueError("an entry has its own address or key")
            wanted = [theirs.get(_identity(e)) or e for e in wanted]
        current = config.get("fallback_providers")
        if "fallback_model" not in config and (current or []) == wanted:
            return
        saved = self._backup(profile_id, path)
        config.pop("fallback_model", None)
        config.pop("fallback_providers", None)
        try:
            # Hermes' writer lays a new list over the old one entry by entry, which mixes up YAML anchors
            # and merge keys. So the old list goes first, and what was written is read back.
            if current:
                self._write(path, config)
            config["fallback_providers"] = [dict(e) for e in wanted]
            self._write(path, config)
            if self._read(path) != config:
                raise BackupModelsError("UNAVAILABLE", "Hermes' settings file couldn't be changed safely, "
                                                       "so it was left as it was.")
        except Exception:
            if saved:
                shutil.copy2(saved, path)
            raise
        log.info("Lekora: %s now has %d backup model(s) (config backed up first)", profile_id, len(wanted))
