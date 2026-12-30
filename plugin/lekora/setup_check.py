"""The setup wizard's Hermes half (docs/setup-wizard.md, protocol.md §38): which agents have an AI model, how to
get one (a key, a sign-in or a server of your own), saving it, and one short test message.

Logic only: everything Hermes is behind ``Backend`` (hermes_setup.py), so it's tested without Hermes. Keys are
saved by Keys (keys.py), never here. Of ``config.yaml`` only ``model`` is written, after a backup.

A key, a token or a password in an address never reaches a log, an error or a reply: errors are logged as their
type and place, and every reason sent to the phone is a sentence written here.
"""

from __future__ import annotations

import ipaddress
import json
import logging
import re
import shutil
import threading
import time
import traceback
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable, Optional, Protocol
from urllib.parse import urlsplit

from .openrouter_catalog import _ssl_context, can_chat

log = logging.getLogger(__name__)

ADDRESS = "custom"  # Hermes' name for a server of your own
ADDRESS_NAME = "On Your Own Computer"
POPULAR = ("nous", "openrouter", "anthropic", "openai-api", "openai-codex", "xai")
EXTRAS = ("voices", "live_calls", "pictures")
PROBLEMS = ("key", "credit", "model", "busy", "unreachable", "other")
TEST_SECONDS = 60
ASK_SECONDS = 10
SESSION_KEPT = 3600     # a finished sign-in is remembered this long, for a phone that asks again
MOST_BYTES = 8_000_000  # of a server's answer
AT_ONCE = 4             # agents saved side by side: Hermes may look the model up online for each

# Names of models that make something other than a reply, or only run in batches.
_NOT_CHAT = re.compile(r"(^|[-_/:.])(batch|embed\w*|rerank\w*|whisper|tts|dall-e|moderation|transcribe|realtime|"
                       r"sora|image|audio)($|[-_/:.\d])", re.I)


class SetupProblem(Exception):
    """``reason`` is shown on the phone: always one of our own sentences."""

    def __init__(self, code: str, reason: str) -> None:
        super().__init__(reason)
        self.code, self.reason = code, reason


@dataclass(frozen=True)
class Provider:
    id: str
    name: str
    how: str                       # "key", "sign_in", "address" or "terminal"
    key_name: Optional[str] = None
    url: Optional[str] = None      # where to get a key


@dataclass(frozen=True)
class AgentModel:
    """What one agent thinks with now, as far as its settings say."""
    state: str = "none"            # "ready", "no_key" or "none"
    provider: str = ""
    provider_name: str = ""
    model: str = ""


class Backend(Protocol):
    """Hermes. ``home`` is an agent's own folder; each call works inside that agent. All of it blocks."""

    def providers(self, home: Path) -> list[Provider]: ...
    def agent(self, home: Path) -> AgentModel: ...
    def usable(self, home: Path, ids: Iterable[str]) -> set: ...        # providers it has a key or sign-in for
    def try_key(self, home: Path, provider: str, value: str) -> Optional[bool]: ...  # None: couldn't be asked
    def models(self, home: Path, provider: str) -> list[str]: ...
    def recommended(self, home: Path, provider: str, ids: list[str]) -> str: ...
    def address(self, home: Path) -> str: ...                           # of its own server, "" without one
    def read(self, path: Path) -> dict: ...                             # a config.yaml, as written
    def write(self, path: Path, config: dict) -> None: ...
    def model_block(self, home: Path, config: dict, provider: str, model: str, address: str) -> dict: ...
    def test(self, home: Path, provider: str, model: str, seconds: float) -> Optional[str]: ...  # a problem
    def sign_in_start(self, home: Path, provider: str) -> dict: ...     # {session, code, url, expires_in}
    def sign_in_state(self, session: str) -> Optional[str]: ...         # None: Hermes doesn't know it
    def sign_in_cancel(self, session: str) -> None: ...
    def voices(self, home: Path) -> list[str]: ...
    def pictures(self, home: Path) -> list[str]: ...


def what(exc: BaseException) -> str:
    """For the log: which error, and where. Never its words, which may quote a key."""
    frames = traceback.extract_tb(exc.__traceback__)
    place = f"{Path(frames[-1].filename).name}:{frames[-1].lineno}" if frames else "?"
    return f"{type(exc).__name__} at {place}"


# ---- asking a server ---------------------------------------------------------


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect would carry the key to another host."""

    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


def is_local(host: str) -> bool:
    """This computer or its own network, where a proxy has no business."""
    host = host.lower().rstrip(".")
    if host == "localhost" or host.endswith((".localhost", ".local")) or "." not in host and ":" not in host:
        return True
    try:
        found = ipaddress.ip_address(host)
    except ValueError:
        return False
    return found.is_loopback or found.is_private or found.is_link_local


def ask(url: str, headers: Optional[dict] = None, timeout: float = ASK_SECONDS) -> tuple[int, bytes]:
    """(status, body) of a GET; raises when nothing answers. Redirects count as an answer, not followed."""
    handlers: list = [_NoRedirect(), urllib.request.HTTPSHandler(context=_ssl_context())]
    if is_local(urlsplit(url).hostname or ""):
        handlers.append(urllib.request.ProxyHandler({}))
    request = urllib.request.Request(url, headers={"Accept": "application/json",
                                                   "User-Agent": "Lekora (Hermes plugin)", **(headers or {})})
    try:
        with urllib.request.build_opener(*handlers).open(request, timeout=timeout) as response:
            return response.status, response.read(MOST_BYTES)
    except urllib.error.HTTPError as exc:
        with exc:
            return exc.code, b""


def clean_address(value: Any) -> str:
    """The address typed, tidied. One with a name and password in it is turned down: it would end up in the
    agent's settings, and in what the phone is told."""
    text = value.strip() if isinstance(value, str) else ""
    if not text:
        raise SetupProblem("INVALID_REQUEST", "Enter the address")
    if "://" not in text:
        text = "http://" + text
    wrong = SetupProblem("INVALID_REQUEST", "That isn't an address. Try something like http://localhost:11434/v1")
    if len(text) > 300 or not all("!" <= c <= "~" for c in text) or "${" in text:
        raise wrong
    try:
        parts = urlsplit(text)
        host, _ = parts.hostname, parts.port
    except ValueError:  # its words quote the address
        raise wrong from None
    if "@" in parts.netloc or parts.query or parts.fragment:
        raise SetupProblem("INVALID_REQUEST", "Leave names, passwords and keys out of the address")
    if parts.scheme.lower() not in ("http", "https") or not host:
        raise wrong
    path = parts.path.rstrip("/")
    for ending in ("/chat/completions", "/models"):
        path = path.removesuffix(ending)
    return f"{parts.scheme.lower()}://{parts.netloc}{path}"


def _listed(body: bytes) -> Optional[list[str]]:
    """The models in an OpenAI-style answer, or None if it isn't one."""
    try:
        data = json.loads(body.decode("utf-8"))
    except ValueError:
        return None
    rows = data.get("data", data.get("models")) if isinstance(data, dict) else data
    if not isinstance(rows, list):
        return None
    found = [str(r.get("id") or r.get("name") or "") if isinstance(r, dict) else str(r) for r in rows]
    return list(dict.fromkeys(m for m in found if m and len(m) <= 200))


def runs_chat(model: str) -> bool:
    return can_chat(model) and not _NOT_CHAT.search(model)


def _model_name(value: Any) -> str:
    model = value.strip() if isinstance(value, str) else ""
    # OpenRouter's "…Latest" models start with "~" (only there).
    name = model.removeprefix("~")
    if not name or len(model) > 200 or not all(c.isalnum() or c in "-_./:@+" for c in name):
        raise SetupProblem("UNKNOWN_MODEL", "That isn't a model name")
    return model


class Setup:
    def __init__(self, profiles: Callable[[], Iterable[dict]], home_of: Callable[[str], Path], backend: Backend,
                 backup: Callable[[str, Path], Any], keys: Callable[[], Any], models: Callable[[], Any],
                 live: Optional[Any] = None, versions: tuple[str, str] = ("", ""),
                 ask: Callable[..., tuple[int, bytes]] = ask, clock: Callable[[], float] = time.time,
                 test_seconds: float = TEST_SECONDS) -> None:
        """``profiles()``: ``[{profile_id, name}]``. ``keys()``: Keys. ``models()``: ModelsService, or None.
        ``live``: which live voice engines an agent can use (hermes_live.py). ``versions``: Hermes, Lekora."""
        self._profiles = profiles
        self._home_of = home_of
        self._backend = backend
        self._backup = backup
        self._keys = keys
        self._models = models
        self._live = live
        self._versions = versions
        self._ask = ask
        self._clock = clock
        self._test_seconds = test_seconds
        self._sessions: dict[str, dict] = {}  # sign-ins started from a phone
        self._sessions_lock = threading.Lock()

    def handle(self, type_: str, data: dict) -> tuple[dict, bool]:
        """(the answer, whether a key changed). Blocks; raises SetupProblem."""
        from .keys import KeyProblem
        changed = False
        try:
            if type_ == "setup.status":
                result = self.status()
            elif type_ == "setup.providers":
                result = self.providers()
            elif type_ == "setup.key":
                result, changed = self.key(data.get("provider"), data.get("value"), data.get("agents"))
            elif type_ == "setup.sign_in.start":
                result = self.sign_in_start(data.get("provider"), data.get("agents"))
            elif type_ == "setup.sign_in.status":
                result = self.sign_in_status(data.get("session"))
            elif type_ == "setup.sign_in.cancel":
                result = self.sign_in_cancel(data.get("session"))
            elif type_ == "setup.address":
                result = self.address(data.get("address"))
            elif type_ == "setup.models":
                result = self.models(data.get("provider"), data.get("profile_id"))
            elif type_ == "setup.choose":
                result = self.choose(data.get("provider"), data.get("model"), data.get("agents"), data.get("address"))
            elif type_ == "setup.test":
                result = self.test(data.get("profile_id"))
            else:
                raise SetupProblem("INVALID_REQUEST", "Lekora doesn't know that request")
        except KeyProblem as exc:  # Keys' own sentences
            code = exc.code if exc.code in ("INVALID_REQUEST", "UNKNOWN_PROFILE") else "SETUP_FAILED"
            raise SetupProblem(code, exc.reason) from None
        return result, changed

    # ---- agents and providers -----------------------------------------------

    def _names(self) -> dict[str, str]:
        return {p["profile_id"]: p.get("name") or p["profile_id"] for p in self._profiles()}

    def _home(self, profile_id: str) -> Path:
        return Path(self._home_of(profile_id))

    def _one(self, profile_id: Any) -> str:
        if not isinstance(profile_id, str) or profile_id not in self._names():
            raise SetupProblem("UNKNOWN_PROFILE", "Unknown agent")
        return profile_id

    def _targets(self, agents: Any) -> list[str]:
        if not isinstance(agents, list) or not agents:
            raise SetupProblem("INVALID_REQUEST", "Choose at least one agent")
        known = self._names()
        if any(not isinstance(p, str) or p not in known for p in agents):
            raise SetupProblem("UNKNOWN_PROFILE", "Unknown agent")
        return list(dict.fromkeys(agents))

    def _agent_model(self, profile_id: str) -> AgentModel:
        try:
            return self._backend.agent(self._home(profile_id))
        except Exception as exc:
            log.warning("Lekora setup: couldn't read %s's model: %s", profile_id, what(exc))
            return AgentModel()

    def _agent(self, profile_id: str, name: str) -> dict:
        found = self._agent_model(profile_id)
        return {"profile_id": profile_id, "name": name, "state": found.state, "provider": found.provider,
                "provider_name": found.provider_name, "model": found.model}

    def _listed_providers(self) -> list[Provider]:
        first = next(iter(self._names()), None)
        if first is None:
            return []
        return self._backend.providers(self._home(first))

    def _provider(self, provider: Any) -> Provider:
        found = next((p for p in self._listed_providers() if p.id == provider), None)
        if found is None:
            raise SetupProblem("UNKNOWN_PROVIDER", "This Hermes doesn't have that provider")
        return found

    def status(self) -> dict:
        names = self._names()
        return {"hermes": self._versions[0], "plugin": self._versions[1],
                "agents": [self._agent(pid, name) for pid, name in names.items()],
                "extras": self._extras(names)}

    def _extras(self, agents: Iterable[str]) -> list[dict]:
        on: dict[str, dict] = {id_: {} for id_ in EXTRAS}  # dicts as ordered sets of service names
        for pid in agents:
            home = self._home(pid)
            for id_, read in (("voices", lambda: self._backend.voices(home)),
                              ("live_calls", lambda: self._live_engines(pid)),
                              ("pictures", lambda: self._backend.pictures(home))):
                try:
                    on[id_].update(dict.fromkeys(read()))
                except Exception as exc:
                    log.warning("Lekora setup: couldn't check %s for %s: %s", id_, pid, what(exc))
        return [{"id": id_, "on": bool(found), "by": list(found)} for id_, found in on.items()]

    def _live_engines(self, profile_id: str) -> list[str]:
        """The engines a call by this agent can really use: the same check a call makes."""
        if self._live is None:
            return []
        from .live_calls import LiveError
        found = []
        try:
            self._live.gpt_setup(profile_id, [])
            found.append("OpenAI")
        except LiveError:
            pass  # no key
        except Exception as exc:
            log.debug("Lekora setup: couldn't check GPT-Live for %s: %s", profile_id, what(exc))
        if self._live.fish_key(profile_id):
            found.append("Fish Audio")
        return found

    def providers(self) -> dict:
        found = self._listed_providers()
        ids = [p.id for p in found]
        ready: set = set()
        for pid in self._names():
            now = self._agent_model(pid)
            if now.state == "ready":
                ready.add(now.provider)
            try:
                ready |= self._backend.usable(self._home(pid), ids)
            except Exception as exc:
                log.warning("Lekora setup: couldn't read %s's providers: %s", pid, what(exc))
        rows = []
        for p in found:
            row = {"id": p.id, "name": p.name, "how": p.how, "popular": p.id in POPULAR, "ready": p.id in ready}
            if p.how == "key" and p.key_name:
                row["key_name"] = p.key_name
            if p.url and p.url.startswith("https://"):
                row["url"] = p.url
            rows.append(row)
        rows.sort(key=lambda r: (POPULAR.index(r["id"]) if r["popular"] else len(POPULAR), r["name"].casefold()))
        return {"providers": rows}

    # ---- a key ----------------------------------------------------------------

    def key(self, provider: Any, value: Any, agents: Any) -> tuple[dict, bool]:
        from .keys import Keys
        targets = self._targets(agents)
        found = self._provider(provider)
        if found.how != "key" or not found.key_name:
            raise SetupProblem("INVALID_REQUEST", f"{found.name} isn't set up with a key here")
        keys = self._keys()
        if keys is None:
            raise SetupProblem("SETUP_UNAVAILABLE", "Lekora can't save keys on this Hermes")
        value = Keys._value(found.key_name, value)  # nothing Keys would turn down is sent to the provider
        try:
            accepted = self._backend.try_key(self._home(targets[0]), found.id, value)
        except Exception as exc:
            log.warning("Lekora setup: couldn't ask %s about a key: %s", found.id, what(exc))
            accepted = None
        if accepted is False:
            raise SetupProblem("SETUP_KEY_REFUSED",
                               f"{found.name} didn't accept that key. Check that you copied all of it.")
        saved = keys.set(found.key_name, value, targets)
        return ({"checked": accepted is True, "failed": [f["profile_id"] for f in saved["failed"]],
                 "restart": list(saved["restart"])}, bool(saved["changed"]))

    # ---- signing in -------------------------------------------------------------

    def _root(self) -> str:
        """Hermes keeps a sign-in per agent, and an agent without its own uses the one in Hermes' main folder,
        Default's. Made there, one sign-in serves every agent."""
        names = self._names()
        return "default" if "default" in names else next(iter(names))

    def sign_in_start(self, provider: Any, agents: Any) -> dict:
        targets = self._targets(agents)
        found = self._provider(provider)
        if found.how != "sign_in":
            raise SetupProblem("INVALID_REQUEST", f"{found.name} isn't set up by signing in here")
        root = self._root()
        # Finishing a Nous sign-in can move Default off Nous' free model: Hermes then writes `model` itself.
        self._backup(root, self._home(root) / "config.yaml")
        try:
            begun = self._backend.sign_in_start(self._home(root), found.id)
            session, code, url = str(begun["session"]), str(begun["code"]), str(begun["url"])
            lasts = max(0, int(begun["expires_in"]))
        except Exception as exc:
            log.warning("Lekora setup: %s's sign-in didn't start: %s", found.id, what(exc))
            raise SetupProblem("SETUP_UNREACHABLE",
                               f"{found.name}'s sign-in page didn't answer. Try again in a moment.") from None
        if not url.startswith("https://"):
            self._backend.sign_in_cancel(session)
            raise SetupProblem("SETUP_FAILED", f"{found.name} gave a sign-in page Lekora can't open")
        now = self._clock()
        with self._sessions_lock:
            for old in [s for s, v in self._sessions.items() if now > v["until"] + SESSION_KEPT]:
                del self._sessions[old]
            self._sessions[session] = {"provider": found, "agents": targets, "until": now + lasts, "answer": None}
        return {"session": session, "code": code, "url": url, "expires_in": lasts}

    def _session(self, session: Any) -> Optional[dict]:
        with self._sessions_lock:
            return self._sessions.get(session) if isinstance(session, str) else None

    def sign_in_status(self, session: Any) -> dict:
        mine = self._session(session)
        if mine is None:
            raise SetupProblem("SETUP_SESSION_GONE", "That sign-in is over. Start again.")
        if mine["answer"] is None:
            state = self._backend.sign_in_state(session)
            late = self._clock() > mine["until"] + 30  # Hermes looks once more after the code runs out
            if state is None and not late:
                with self._sessions_lock:
                    self._sessions.pop(session, None)
                raise SetupProblem("SETUP_SESSION_GONE", "That sign-in is over. Start again.")
            if state in (None, "waiting"):
                if not late:
                    return {"state": "waiting"}
                state = "expired"
            mine["answer"] = self._signed_in(mine) if state == "done" else (
                {"state": "expired", "reason": "The code ran out. Start again for a new one."} if state == "expired"
                else {"state": "failed", "reason": "The sign-in didn't go through. Start again."})
        return dict(mine["answer"])

    def _signed_in(self, mine: dict) -> dict:
        """Done only if an agent it was for can use it: one with an old sign-in of its own keeps to that."""
        provider = mine["provider"]
        for pid in mine["agents"]:
            try:
                if provider.id in self._backend.usable(self._home(pid), [provider.id]):
                    return {"state": "done"}
            except Exception as exc:
                log.warning("Lekora setup: couldn't check %s's sign-in: %s", pid, what(exc))
        return {"state": "failed", "reason": f"You signed in, but Hermes can't use it yet. On the computer Hermes "
                                             f"runs on, run: hermes auth add {provider.id}"}

    def sign_in_cancel(self, session: Any) -> dict:
        mine = self._session(session)
        if mine is not None:
            with self._sessions_lock:
                self._sessions.pop(session, None)
            if mine["answer"] is None:
                self._backend.sign_in_cancel(session)
        return {}

    # ---- a server of your own -----------------------------------------------------

    def _find_server(self, address: str) -> tuple[str, list[str]]:
        """(the address that answered, its models). OpenAI-style servers mostly live under ``/v1``."""
        if address.endswith("/v1"):
            tries = [address, address.removesuffix("/v1")]
        elif urlsplit(address).path:
            tries = [address, address + "/v1"]
        else:
            tries = [address + "/v1", address]
        locked = answered = False
        for base in tries:
            try:
                status, body = self._ask(base + "/models", {}, ASK_SECONDS)
            except Exception as exc:
                log.info("Lekora setup: a model server didn't answer: %s", type(exc).__name__)
                continue
            answered = True
            locked = locked or status in (401, 403)
            models = _listed(body) if 200 <= status < 300 else None
            if models is not None:
                return base, models
        if locked:
            raise SetupProblem("SETUP_UNREACHABLE", "That server wants a key, so Lekora can't use it this way. "
                                                    "Run hermes model on the computer Hermes runs on.")
        if answered:
            raise SetupProblem("SETUP_UNREACHABLE", "Something answered there, but not with a list of models. "
                                                    "Check the address.")
        raise SetupProblem("SETUP_UNREACHABLE", "Nothing answered at that address. Check that it's running, and that "
                                                "the computer Hermes runs on can reach it.")

    def address(self, address: Any) -> dict:
        found, models = self._find_server(clean_address(address))
        return {"address": found, "models": self._rows([{"id": m, "name": m} for m in models], "")}

    # ---- models ---------------------------------------------------------------------

    @staticmethod
    def _rows(entries: list[dict], recommended: str) -> list[dict]:
        """The ones that can chat, the recommended one first."""
        rows = [e for e in entries if runs_chat(e["id"])]
        if rows and not any(e["id"] == recommended for e in rows):
            recommended = rows[0]["id"]
        rows.sort(key=lambda e: e["id"] != recommended)
        return [{"id": e["id"], "name": str(e.get("name") or e["id"]), "recommended": e["id"] == recommended}
                for e in rows]

    def models(self, provider: Any, profile_id: Any) -> dict:
        home = self._home(self._one(profile_id))
        found = self._provider(provider)
        if found.how == "address":
            address = self._backend.address(home)
            return {"models": self.address(address)["models"] if address else []}
        service = self._models()
        entries: list[dict] = []
        if service is not None and found.id in ("openrouter", "aimlapi"):  # Lekora's own lists: they can use tools
            entries = service.catalog(found.id)["models"]
        if not entries:
            ids = [m for m in dict.fromkeys(self._backend.models(home, found.id)) if runs_chat(m)]
            entries = service.catalog(found.id, ids)["models"] if service is not None else []
            entries = entries or [{"id": m, "name": m} for m in ids]
        ids = [e["id"] for e in entries if runs_chat(e["id"])]
        try:
            recommended = self._backend.recommended(home, found.id, ids) if ids else ""
        except Exception as exc:
            log.warning("Lekora setup: no recommended model for %s: %s", found.id, what(exc))
            recommended = ""
        return {"models": self._rows(entries, recommended)}

    def _check_model(self, provider: Provider, model: Any) -> str:
        model = _model_name(model)
        if not runs_chat(model):
            raise SetupProblem("UNKNOWN_MODEL", "That model can't hold a chat. Choose another one.")
        service = self._models()
        listed = service.catalog(provider.id)["models"] if service is not None and provider.id in (
            "openrouter", "aimlapi") else []
        if listed and not any(e["id"] == model for e in listed):
            raise SetupProblem("UNKNOWN_MODEL", f"{provider.name} doesn't have that model. Choose another one.")
        return model

    def choose(self, provider: Any, model: Any, agents: Any, address: Any = None) -> dict:
        targets = self._targets(agents)
        found = self._provider(provider)
        if found.how == "address":
            address = clean_address(address)
        elif address:
            raise SetupProblem("INVALID_REQUEST", f"{found.name} doesn't take an address")
        model = self._check_model(found, model)

        def save(pid: str) -> Optional[str]:
            try:
                self._save(pid, found, model, address or "")
                return None
            except SetupProblem as exc:
                return exc.reason
            except Exception as exc:
                log.warning("Lekora setup: couldn't save %s's model: %s", pid, what(exc))
                return "Its settings file couldn't be changed"
        with ThreadPoolExecutor(AT_ONCE, thread_name_prefix="lekora-setup") as pool:
            reasons = dict(zip(targets, pool.map(save, targets)))
        names = self._names()
        return {"agents": [self._agent(pid, names.get(pid, pid)) for pid in targets],
                "failed": [{"profile_id": pid, "reason": why} for pid, why in reasons.items() if why]}

    def _save(self, profile_id: str, provider: Provider, model: str, address: str) -> None:
        home = self._home(profile_id)
        if not home.is_dir():  # an agent deleted meanwhile is not brought back
            raise SetupProblem("UNKNOWN_PROFILE", "That agent is gone")
        if provider.how != "address" and provider.id not in self._backend.usable(home, [provider.id]):
            now = self._agent_model(profile_id)  # one set up in the terminal, already in use
            if now.state != "ready" or now.provider != provider.id:
                raise SetupProblem("SETUP_FAILED", f"{provider.name} isn't set up for this agent yet")
        path = home / "config.yaml"
        for _ in range(2):
            config = dict(self._backend.read(path) or {})
            block = self._backend.model_block(home, config, provider.id, model, address)  # may take seconds
            latest = dict(self._backend.read(path) or {})
            if latest.get("model") == config.get("model"):
                break
        else:
            raise SetupProblem("SETUP_FAILED", "Its settings changed just now. Try again.")
        if latest.get("model") == block:
            return
        saved = self._backup(profile_id, path)
        current = latest.get("model")
        if isinstance(current, dict):  # in place: elsewhere in the file may be a link (a YAML alias) to it
            block = dict(block)
            current.clear()
            current.update(block)
        else:
            latest["model"] = block
        try:
            self._backend.write(path, latest)
            if dict(self._backend.read(path) or {}).get("model") != block:
                raise RuntimeError("the model isn't what was saved")
        except Exception:
            if saved is not None:
                shutil.copy2(saved, path)
            raise
        log.info("Lekora setup: %s now uses %s from %s", profile_id, model, provider.id)

    # ---- the test message ---------------------------------------------------------

    REASONS = {
        "key": "{provider} didn't accept the key or sign-in. Add it again.",
        "credit": "Your {provider} account is out of credit. Top it up on their website, then try again.",
        "model": "{provider} can't run that model for you. Choose another one.",
        "busy": "{provider} is busy right now. Try again in a minute.",
        "unreachable": "{provider} didn't answer. Check that it's running and that Hermes can reach it.",
        "other": "{provider} couldn't answer. Try again, or choose another model.",
    }

    def test(self, profile_id: Any) -> dict:
        home = self._home(self._one(profile_id))
        now = self._agent_model(profile_id)
        if now.state == "none":
            return {"ok": False, "seconds": 0, "problem": "model", "reason": "This agent has no AI model yet."}
        name = now.provider_name if now.provider != ADDRESS else "The server"
        if now.state == "no_key":
            return {"ok": False, "seconds": 0, "problem": "key", "reason": f"{name} isn't set up for this agent yet."}
        started = time.monotonic()
        problem = self._within(self._test_seconds, lambda: self._backend.test(
            home, now.provider, now.model, self._test_seconds))
        result: dict[str, Any] = {"ok": problem is None, "seconds": round(time.monotonic() - started, 1)}
        if problem is not None:
            problem = problem if problem in PROBLEMS else "other"
            result.update(problem=problem, reason=self.REASONS[problem].format(provider=name))
        return result

    @staticmethod
    def _within(seconds: float, run: Callable[[], Optional[str]]) -> Optional[str]:
        """``run()``, given up on after ``seconds``: Hermes' own retries can outlast its time limit."""
        answer: list = []

        def work() -> None:
            try:
                answer.append(run())
            except Exception as exc:
                log.warning("Lekora setup: the test message failed: %s", what(exc))
                answer.append("other")
        thread = threading.Thread(target=work, daemon=True, name="lekora-setup-test")
        thread.start()
        thread.join(seconds)
        return answer[0] if answer else "unreachable"
