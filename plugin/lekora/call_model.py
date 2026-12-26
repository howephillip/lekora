"""An agent's call model (docs/voice.md §3, "Speed"): Hermes' own ``auxiliary.voice_chat``, the faster
model Hermes uses for spoken turns. Words said in a Lekora call already reach Hermes as voice turns,
so this one setting makes calls answer faster with the same agent, voice and tools.

Owner's choice (2026-11-22, rule 8 exception like OpenRouter routing): only ``auxiliary.voice_chat`` in
the agent's config.yaml is changed, through Hermes' own config writer, after a backup.
"""

from __future__ import annotations

import logging
from pathlib import Path
from typing import Any, Callable, Optional

from .openrouter_catalog import can_chat

log = logging.getLogger(__name__)


class CallModelError(Exception):
    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code = code
        self.reason = reason


class CallModel:
    def __init__(self, home_of: Callable[[str], Path], read: Callable[[Path], dict],
                 write: Callable[[Path, dict], None], backup: Callable[[str, Path], Any],
                 aimlapi_can_use: Callable[[str], Optional[bool]] = lambda model: None,
                 has_aimlapi_key: Callable[[str], bool] = lambda profile_id: False) -> None:
        self._aimlapi_can_use = aimlapi_can_use  # None: AIML's list couldn't be loaded
        self._has_aimlapi_key = has_aimlapi_key
        self._home_of = home_of
        self._read = read
        self._write = write
        self._backup = backup

    def _path(self, profile_id: str) -> Path:
        return Path(self._home_of(profile_id)) / "config.yaml"

    def get(self, profile_id: str) -> dict:
        """``{model, provider}`` when one is set; ``{}`` when calls use the agent's main model.
        Plus ``aimlapi: true`` when the agent has an AIML API key, so the app offers its models."""
        result = self._saved(profile_id)
        try:
            if self._has_aimlapi_key(profile_id):
                result["aimlapi"] = True
        except Exception:
            log.debug("Lekora: could not check %s's AIML API key", profile_id, exc_info=True)
        return result

    def _saved(self, profile_id: str) -> dict:
        cfg = self._read(self._path(profile_id)) or {}
        aux = cfg.get("auxiliary") if isinstance(cfg.get("auxiliary"), dict) else {}
        slot = aux.get("voice_chat") if isinstance(aux.get("voice_chat"), dict) else {}
        model = str(slot.get("model") or "").strip()
        return {"model": model, "provider": str(slot.get("provider") or "main")} if model else {}

    def set(self, profile_id: str, model: Any, provider: Any = None) -> dict:
        model = str(model or "").strip()
        provider = str(provider or "main").strip().lower()
        # OpenRouter's "…Latest" models start with "~" (only there).
        name = model[1:] if model.startswith("~") else model
        if len(model) > 200 or (model and not name) or not all(c.isalnum() or c in "-_./:@" for c in name):
            raise CallModelError("INVALID_REQUEST", "That isn't a model name")
        if provider == "openrouter" and not can_chat(model):
            raise CallModelError("INVALID_REQUEST", "OpenRouter only runs that model in batches. It can't answer calls.")
        if provider == "aimlapi" and model:
            usable = self._aimlapi_can_use(model)
            if usable is None:
                raise CallModelError("UNAVAILABLE", "AIML API's model list didn't load. Try again in a moment.")
            if not usable:
                raise CallModelError("INVALID_REQUEST", "AIML API doesn't offer that model to agents. It can't answer calls.")
        path = self._path(profile_id)
        cfg = self._read(path) or {}
        aux = dict(cfg.get("auxiliary") or {}) if isinstance(cfg.get("auxiliary"), dict) else {}
        if model:
            slot = dict(aux["voice_chat"]) if isinstance(aux.get("voice_chat"), dict) else {}
            if slot.get("provider") == "aimlapi" and provider != "aimlapi":
                slot.pop("api_mode", None)  # written for AIML below; it mustn't follow to another provider
            wanted = {**slot, "provider": provider, "model": model}
            if provider == "aimlapi":
                # Without this Hermes sends a call on a GPT-5 model to OpenAI's Responses API
                # (it goes by the name), where the saved company choice doesn't apply.
                wanted["api_mode"] = "chat_completions"
        else:
            wanted = None
        if (aux.get("voice_chat") or None) == wanted:
            return self.get(profile_id)
        self._backup(profile_id, path)
        if wanted is None:
            aux.pop("voice_chat", None)
        else:
            aux["voice_chat"] = wanted
        cfg = dict(cfg)
        if aux:
            cfg["auxiliary"] = aux
        else:
            cfg.pop("auxiliary", None)
        self._write(path, cfg)
        log.info("Lekora: %s's call model is now %s (config backed up first)", profile_id, model or "its main model")
        return self.get(profile_id)
