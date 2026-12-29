"""What a private chat may read of an agent's memory. It reads and never writes.

- `status(profile_home)`: (provider name, readable, plain words on what's lost).
- `notes(profile_home)`: Hermes' own memory notes (MEMORY.md, USER.md), as a normal chat sees them.
- `recall(profile_home, query)`: what the memory plugin finds for `query`, else "". The caller
  always adds `notes()` itself, and fences both as remembered context (Hermes does that with
  `agent.memory_manager.build_memory_context_block`).

A memory plugin is read only when the copy on this computer is one that was checked: its name, its
version and a fingerprint of its code (`CHECKED`). Anything else is never even loaded. Where a
plugin's own start-up writes (RetainDB, Honcho, OpenViking, Holographic, Mem0's online service), it
is never started: only its settings and search calls are used. On the ones that are started, every
way of writing is switched off on our own instance and its connection is narrowed to the search
calls. Holographic's database is opened read-only. A mistake here fails instead of saving something.

All three block (disk, and `recall` the network): call them off the event loop.
"""

from __future__ import annotations

import atexit
import contextvars
import hashlib
import importlib
import json
import logging
import re
import secrets
import sqlite3
import sys
import threading
import time
import urllib.parse
import urllib.request
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace
from typing import Any, NamedTuple, Optional

log = logging.getLogger(__name__)

# provider -> version -> {code file: sha256 of its text with "\n" line ends}. To add a release: read
# what its start-up, search and shutdown do, run tests/test_private_memory.py against it, add it here.
CHECKED: dict[str, dict[str, dict[str, str]]] = {
    "hindsight": {
        "1.2.2": {
            "__init__.py": "e1413b07a5de59ab27ca3d0e03d37bfc57f14de42d34cbf586115b132d544531",
            "embedded.py": "f8abd9a1ae70259524eb2d58c85335f14171f0974141e57313fe2192fda31a48",
            "settings.py": "5d2e054dcb70cd16affea2b20c82b63ac30af6b5ed51c8432bb4ac68d6e5978d",
        },
        "1.2.3": {
            "__init__.py": "1b1436b80e271be8915a743e696fd63e590ab0938ffff5fb581fb1882cf1a10a",
            "embedded.py": "f8abd9a1ae70259524eb2d58c85335f14171f0974141e57313fe2192fda31a48",
            "settings.py": "cc922b593c99e9740bc49a1ec4e54824976307a1ce684f030f1f0d185a7dbded",
        },
        "1.2.4": {
            "__init__.py": "02fa1e11c336d256897f1c9931b77bc30cf5a874eb34e98e9c810892880b6398",
            "embedded.py": "3a62d0ab7e67d0536a394d10982a217aec93d70158e49d946d579371bf3933ff",
            "settings.py": "cc922b593c99e9740bc49a1ec4e54824976307a1ce684f030f1f0d185a7dbded",
        },
        "2.0.0": {
            "__init__.py": "3948887e88b724eb7063dac83cc43eab24e97fa2958679615907972875636d4d",
            "embedded.py": "314300f3af3a9c5d91a9dd570b3ce82625984101ef514932a474daa7fdc920ac",
            "settings.py": "8493a8cc30e13ec9ec2f285569d7bb376c79c231b64ba276ec9502dcf0370da9",
        },
        "2.1.3": {
            "__init__.py": "cf8ff1c795ac481a9b473d14fd7ad579f61d837df3d92ec9e302a0f54d7c6891",
            "embedded.py": "ef610321305154d434f48f132f7f7091c0050a1e209f5c3d4455d240e8c34e90",
            "settings.py": "ccf0a4f9d6f6bf9ce8f24bfd7268b058500a3ddad7acd0e0ef18945d75e9cad0",
            "sessions.py": "93b38ba79b686a71419767c1018b0694538a41a06cd10d988585e1f8a3136025",
        },
    },
    "supermemory": {
        "1.0.1": {
            "__init__.py": "34997f9e2bdaa4ba15ee1e7b878115b2efb78f6ec17d05828532f0c55cd02d88",
        },
        "2.0.0": {"__init__.py": "ee508f5caa9037d45748ad9197e2ab783f4ca9b705c31e616bf8245f511f2aea"},
    },
    "mem0": {
        "1.3.0": {
            "__init__.py": "af4ff6fd62b8109a92550fb34040cedbc89e8b717d43e2e28727f5193f783e26",
            "_backend.py": "224b93ac74210c706fd7f6f82ea2ae28367e7b3e548449b66d38248fa0503662",
        },
    },
    "holographic": {
        "0.17.4": {
            "__init__.py": "e3ecbcff061bc5fdb55c52e167aa7caf5fb98c5e711bc2c24631f40dba3540a5",
            "dictionaries/__init__.py": "3e9a1983c444152cb77647dca09f7134e93cefea50f34c7ba25beb1d8e04af57",
            "dictionaries/cjk_fold.py": "890af500da0b68beb6cc215de0e42db6094cdc7da7277ba5e183e2927fc3515a",
            "embeddings.py": "988b05356800c07b73995b54f8aa26152d5b3b1246771f89b1e530c62e1b6e68",
            "history.py": "21415299f173f2cdfc7d9aa25dae24689f25141898dc64c0275c96b51e341f7b",
            "holographic.py": "036d966dd43bb260b851b08b06b693a8c5849a9df09449ce61815e11ba5834fd",
            "retrieval.py": "895776a2166cd339ac56766025780c039834cd7a0a526701b7dbd64f7a2fb904",
            "store.py": "34369b4d3d65fdd0f1e9b1f575cd5e9c6aaed238171c71d041692c9a41061469",
            "text.py": "5d728686d8b07fd3629489e11b07be90bf3d61bf3f12daa5975d37f017d8b236",
        },
        "0.61.1": {
            "__init__.py": "2af69dc6a7a745f4f3405ba6abc12719a5a6349aa426746687434f6c5b5e0f41",
            "bridge.py": "36be1d7e3b39205640933c5a31a4a30461c2da393a487f0ef7d55181061b9fbd",
            "bridge_endpoint.py": "d643706c75c79b054e4029802bb8f1ec79dacdcfa7758bc435ba89f29f634748",
            "bridge_wire.py": "ed9d582a667e6392a24188c26ed212cd33767cb7afcce0e20c292b19bf51d760",
            "cli.py": "7f106a8114f8136c0b3762c09d7cbdfe9cffe552ee717959fb8b413fdd619149",
            "config_schema.py": "4aa52f444825ce69cf069334ab72dcc4f94849bab9b051c64e279fde568ab1e8",
            "dates.py": "4587e5c3907beffb400aee498381f4f7613cf8531890042187465c948d9f58f4",
            "dictionaries/__init__.py": "e925ff5e8d2be3368df666632c73a8b4f52820cd00ac7612b68b3c03f3ae8631",
            "dictionaries/cjk_fold.py": "890af500da0b68beb6cc215de0e42db6094cdc7da7277ba5e183e2927fc3515a",
            "embeddings.py": "c4c9d889218b41f3a726f87f6fb9f8ce1b02568fec3ce3f04c29ce911cb44e5c",
            "entities.py": "6fa9311549f80ec5ebdb4b1f32114d590f19234a43df15f44528c4c633e40c7c",
            "entity_names.py": "a9d3d2495fbf384109cfa74655ec68639c9ffafcf2e49dbab450892790012a88",
            "experience.py": "1e06403946181f2dad9076733066603a6218c697acfc0173960b81e64c55a29d",
            "graph.py": "2171193a76136dd94412ebb24425066716d6d591d4d48c486278d5199672a2e1",
            "history.py": "9702a1289152256177bc7deb4ffe084f5c808da405ba3d00a93b6aa2d4301347",
            "holographic.py": "84054220f3aeba8cd6afd1f4f8337315c523e04a2c5671cbe355e011980a666e",
            "memory_map.py": "885a3d37b7f1b7bfef53a9384c081c9f3092bdb3df3dbb61a0de4a2ef25c2512",
            "net.py": "554e783e8b97f5a25991cc4ca0fcd8adeceadc8acb2ff8ed4df2bfc284e93776",
            "recall_check.py": "24d4f9228d2c05615df830b054e514b64c190dc44b267afa593489181140f9e2",
            "received.py": "3c5c01afac42b88a04b679624b7ffa8c28127ec2f42becfe26bf9fa94702ef97",
            "rerank.py": "96501e3685ed65fa2ed8662dd8877ab10284ce16d61549eab16262c0421dbbcd",
            "retrieval.py": "8b45e73b5a537fe7d3e77049b10d4f5333648689047a9e788bc9d0d058b8a6bd",
            "screen.py": "e9aeac87f26b0f42fd284594fefbccae5e0e9ee7a3b7c4b2fe5579b8001dcb73",
            "settings.py": "80fdfa8da0133b864fb3f4ef5c7e702658d496faabb92c9c0213d88e3083d69f",
            "store.py": "0fb3c016570a06f68aa8c7d25a3e4061baad6bcef174e9e71bb8ef8f6bc5a073",
            "text.py": "e66f03702de68be4ff93fa63aff362188f86110e373806fef412a363bfb035cb",
        },
    },
    "honcho": {
        "1.0.0": {
            "__init__.py": "b439c9efb0de20f51239f1b4f8c1f37f98be985dd86deb496307705e39ba3688",
            "_shared_query_rewrite.py": "968aed23fd2a0d6c79866d0ed0c997be0a01b56282c37fece622d50033ca1ca4",
            "cli.py": "92d7769ae60c1e69568e51a11e38d11e466e581b5503cebca0ea606cb4e2b917",
            "client.py": "1ac859689b5c177d1686c817d5c4cb767b1b7905124ab0cb146e05d094ea87ce",
            "client_cache.py": "c4e6b5b6bd615651211fde01084a880022db248c7e466060a0730399d38f20d0",
            "config_schema.py": "d9c755a50f8b7da8108e27d87826f00dac3d9f9e3c65605340171ecf5983c1c3",
            "dialectic.py": "6808f2758d99f7bf01f8d12595943069da98e06eb7088a89c507590b366cac5b",
            "oauth.py": "4c6c1ace252b298a630cf47f6a0f01d33d46e0624bb8960209972057b848dddd",
            "oauth_flow.py": "bc2d2c77be725c84bae2e0ed66fe45f5ea9119df87999d3c6d50f66bfd493135",
            "recall_sync.py": "8b0ed81b4218b31d4df08cb78634167c1e384244733e46e4e65c2c81d1213803",
            "session.py": "2df19a6caa7ebb324577deb9c935d507ccf19824bb928b31407e95f83b8fe60c",
            "session_auth.py": "b75857a39e7e8bca0009d9d6166a61dccfda2eaac17d68132d4c8067771f6e52",
            "session_context.py": "0beb8664a058eda95ed48eef67f586577854ca3d9f8f65e1e41e68fa7f537ef7",
            "session_migration.py": "4c9e651614af6fff457ffb4aff8c1cacf853bd26afeea1dd19d176dd88068598",
            "session_peers.py": "37b3d895ee1d3ba96e64e772ea5b453384c4fc597d0d905e3fe3c31c31a3a481",
            "tool_schemas.py": "904059718e3dcb6963ef54abb0a8f83ef667f4395b3b438e3892b945ccfe6d03",
        },
        "1.3.3": {
            "__init__.py": "5bc1f0ccce10f64fe2e46cc1dc0b2427e40f9ead3fcb503354e0eb25036d2367",
            "attribution.py": "5ac3b509c2240052d1992bfada1a31f4fa10abfa040cc94d792d0833ce82a02d",
            "cli.py": "60b6b5c7816628ce029124c8f2c6bab74d3e077d38de4567541c0ededaf3d7ac",
            "client.py": "cbc7238d276553a72b4e15290d9be7de34c461beee214eb5db1ca30b6cb9357f",
            "client_cache.py": "0e77652533c5fc587c003a0a4ea354320aa0ddea6def77f5c6a127bed771b8bc",
            "config_panel.py": "8abba393f51557a7c625f6d1d111750b7b0fb7b8673940d6b87302041101f102",
            "config_schema.py": "ba3a402ca7d9513877bbae83620f1406ddc05f96a77c4a72730e36f7fa6a7a4f",
            "dialectic.py": "ed141a8298e4ad5c29595371f5284e04092f80b73dce1359615459faa3c35cda",
            "host_config.py": "3a8dd0eab8dd93016e1e92c73d6dd97107ec5cfeba2d5a6bab9ec8e81eca3b00",
            "oauth.py": "34a1167bef0d585aed54cbbd0c9f9b305d17bb23d7b5953e2ee5ffe304c8e26b",
            "oauth_flow.py": "3a97454765117b9d691f1b62e115a10a6b2dd16df2a6f05e10716637b847d7d9",
            "session.py": "c16bb13e60213a9c0669cbf983d55004c01a7d415eef761df97dfbfe127ffac9",
            "session_auth.py": "c4a4b5436e59efd3c283bd842d43419ef524e1ed412b98453fb889cc3c1b0bc2",
            "session_context.py": "fb9f023a5a81350b9f8fbb51daaf85d4aa6dea9d348ba5fb6e46b095e42a50cd",
            "session_migration.py": "f5ab57879317fe4fd85c7771e642c0f6534e1bdec711d5ca9a7e2dda3d10faff",
            "session_peers.py": "2249229592a6bef28fba533afbb2cc4fdeb09f9806551b0ff773351f23c79b95",
            "tool_schemas.py": "2fa861bcff456a3d54a9b946fd68d2c3ccb9855b7a9737199a2bfe087d774cff",
        },
    },
    "openviking": {
        "2.1.1": {
            "__init__.py": "eff7c2f84eed7254e2accbc8303f9934c6e076bd203c13f1939785a37bc9eb1d",
            "_setup.py": "60892acb7a021e3c39fbf0bc431676ba5884542b8dfde0eb5e82da9b62a5d4eb",
            "cli.py": "07d0dfbf130798c0e729684c1e4e230d608893027e1ea5e97c9c765e79ae71bc",
            "local_packages.py": "d7b9198245aaadc9eea0a9fba7f26a238397d7ba944f9b32b7ff54f88b6307c3",
            "local_server.py": "65ace2d554c2900ffb27fde2d56376852a3e28631bf4a7cb54021a20be456b3f",
            "native_memory_mirror.py": "efe2bac20df89c532b55d9088003bacd5478592bfb1c0123af70e9f4c890378d",
            "quick_local.py": "54c8cd13af0d1847295ebabada7621b1718be00404558d10ee6b40a01fc8d2bb",
        },
        "3.0.2": {
            "__init__.py": "a21b20856356c35ec6e9b8cbf1be9dd8969e33d83e84483a24366c04badd0168",
            "_flow.py": "9b4de2710219b91cf10aef48577fe77b539e3e167169c37ff2055c7081987802",
            "_setup.py": "a9ee04b9912fbe3007cfa4336406d7574dc7ea8e1c9f7c512157a9506cef4876",
            "cli.py": "f943d14c746b17c8d93a5c51d7d90a34afaf624d50f320a871e53970f7018d20",
            "local_packages.py": "dea91e045d44a404bf7b253cc8a426615c4685a74edfab158e86ae8e39f23c4a",
            "local_server.py": "e2381a33e8a30197c4e9d7388478fbb6845fdc2e9d8f4f8c88ade5c5c7bbb085",
            "native_memory_mirror.py": "efe2bac20df89c532b55d9088003bacd5478592bfb1c0123af70e9f4c890378d",
            "quick_local.py": "288f703cdb8ff96da1139884bc9a560f73ed8ef498b87070e2f619f4c94b342c",
        },
    },
    "retaindb": {
        "1.0.0": {
            "__init__.py": "e1ab6236dc80494e0e8e16d5de95c05fb858be395c8dd91e819708aaaf2e3bf8",
        },
        "2.0.1": {
            "__init__.py": "c117239978d8446763ec2fae4a858014fea01a12895bd88586490c4d739c743c",
        },
    },
}
_LABELS = {"hindsight": "Hindsight", "supermemory": "Supermemory", "mem0": "Mem0", "holographic": "Holographic",
           "honcho": "Honcho", "openviking": "OpenViking", "retaindb": "RetainDB", "byterover": "ByteRover"}
# `memory.provider` values that mean Hermes' own notes and no plugin.
_NO_PLUGIN = {"", "default", "builtin", "built-in", "none"}
# Known plugins that stay on notes only, whatever their version.
_WHY_NOT = {"byterover": "ByteRover searches by running a separate program that isn't part of the plugin, "
                         "so we can't show that a search saves nothing."}
_TIMEOUT = 20.0


class Status(NamedTuple):
    provider: str      # "" when the agent only has Hermes' own notes
    readable: bool     # True: a private chat remembers what a normal chat would look up
    lost: str          # in plain words


class Hermes:
    """The few things used from Hermes. Tests may pass their own object with these methods."""

    @contextmanager
    def scope(self, profile_home: Path):
        from gateway.run import _profile_runtime_scope
        with _profile_runtime_scope(profile_home, hydrate_secrets=True):
            yield

    def config(self, profile_home: Path) -> dict:
        path = profile_home / "config.yaml"
        try:
            from hermes_cli.config_effective import load_user_config_effective
            return load_user_config_effective(path, backup=False) or {}   # backup=False: write nothing
        except (ImportError, TypeError):   # an older Hermes, whose full loader may copy the file
            from hermes_cli.config import read_user_config_raw
            return read_user_config_raw(path) or {}

    def notes(self, profile_home: Path, config: dict) -> str:
        from tools.memory_tool import MemoryStore, get_builtin_memory_config, get_builtin_memory_store_flags
        if not (profile_home / "memories").is_dir():   # loading would create it
            return ""
        limits = get_builtin_memory_config(config)
        memory_on, user_on = get_builtin_memory_store_flags(config)
        store = MemoryStore(memory_char_limit=limits.get("memory_char_limit", 2200),
                            user_char_limit=limits.get("user_char_limit", 1375),
                            memory_enabled=memory_on, user_profile_enabled=user_on)
        store.load_from_disk()
        blocks = [store.format_for_system_prompt(target)
                  for target, on in (("memory", memory_on), ("user", user_on)) if on]
        return "\n\n".join(b for b in blocks if b)

    def find_provider_dir(self, name: str) -> Optional[Path]:
        from plugins.memory import find_provider_dir
        return find_provider_dir(name)

    def load_provider(self, name: str) -> Any:
        from plugins.memory import load_memory_provider
        return load_memory_provider(name, register_skills=False)

    def profile_name(self) -> str:
        from hermes_cli.profiles import get_active_profile_name
        return get_active_profile_name()


def status(profile_home: Path, *, hermes: Any = None, timeout: float = _TIMEOUT) -> Status:
    hermes, home = hermes or Hermes(), Path(profile_home)
    unknown = Status("", False, "Lekora couldn't check this agent's memory, so a private chat may remember less.")

    def work() -> Status:
        name = _provider_name(hermes.config(home))
        if name in _NO_PLUGIN:
            return Status("", True, "This agent only uses Hermes' own memory notes, which private chats can read.")
        label = _label(name)
        provider, module, why = _checked_provider(hermes, name)
        if not why:
            why = _READERS[name][0](provider, module, home, hermes.config(home))
        if why:
            return Status(name, False, "Private chats can read this agent's memory notes, but won't recall "
                                       f"what only {label} remembers. {why}")
        return Status(name, True, f"Private chats can look things up in {label}. Nothing is saved to it, "
                                  "but it does receive the question.")

    return _inside(hermes, home, work, unknown, timeout)


def notes(profile_home: Path, *, hermes: Any = None, timeout: float = _TIMEOUT) -> str:
    hermes, home = hermes or Hermes(), Path(profile_home)
    return _inside(hermes, home, lambda: hermes.notes(home, hermes.config(home)), "", timeout)


def recall(profile_home: Path, query: str, *, identity: Optional[dict] = None, hermes: Any = None,
           timeout: float = _TIMEOUT) -> str:
    """`identity`: who is asking, when it differs from Lekora's usual (`user_id`, `chat_id`, ...);
    some memory setups pick the memory to search by it."""
    hermes, home = hermes or Hermes(), Path(profile_home)
    if not query.strip():
        return ""

    def work() -> str:
        config = hermes.config(home)
        name = _provider_name(config)
        if name in _NO_PLUGIN:
            return ""
        provider, module, why = _checked_provider(hermes, name)
        problem, read = _READERS.get(name, (None, None))
        if why or problem(provider, module, home, config):
            return ""
        agent = hermes.profile_name()
        kwargs = {"hermes_home": str(home), "platform": "lekora", "user_id": "lekora-owner", "chat_type": "dm",
                  "chat_id": agent, "agent_identity": agent, "agent_workspace": "hermes", **(identity or {}),
                  "agent_context": "subagent"}   # tells the plugin not to save anything
        session = f"lekora-private-{secrets.token_hex(8)}"
        return read(provider, module, query, session, kwargs, config) or ""

    return _inside(hermes, home, work, "", timeout)


# -- shared ---------------------------------------------------------------

_QUIET: contextvars.ContextVar[bool] = contextvars.ContextVar("lekora_private_quiet", default=False)


class _Mute(logging.Filter):
    """Drops what a memory plugin logs while a private chat is reading: an error can repeat the question."""

    def filter(self, record: logging.LogRecord) -> bool:
        return not _QUIET.get()


_MUTE = _Mute()


def _inside(hermes: Any, home: Path, work, default, timeout: float):
    """`work()` as that profile, on its own thread so nothing of the scope leaks, or `default`."""
    if not home.is_dir():
        return default
    result: list = []

    def run() -> None:
        _QUIET.set(True)
        try:
            with hermes.scope(home):
                result.append(work())
        except Exception as exc:   # only the kind: the text of an error can carry the question
            _QUIET.set(False)
            log.warning("private chat: memory could not be read (%s)", type(exc).__name__)

    thread = threading.Thread(target=contextvars.copy_context().run, args=(run,), daemon=True,
                              name="lekora-private-memory")
    thread.start()
    thread.join(timeout)
    return result[0] if result else default


def _provider_name(config: dict) -> str:
    memory = config.get("memory")
    name = str((memory if isinstance(memory, dict) else {}).get("provider") or "").strip()
    return name.lower() if name.lower() in _NO_PLUGIN else name


def _label(name: str) -> str:
    return _LABELS.get(name, name)


def _fingerprint(path: Path) -> str:
    return hashlib.sha256(path.read_bytes().replace(b"\r\n", b"\n")).hexdigest()


def _version(directory: Path) -> str:
    for line in (directory / "plugin.yaml").read_text(encoding="utf-8").splitlines():
        if line.startswith("version:"):
            return line.split(":", 1)[1].strip().strip("'\"")
    return ""


def _checked_provider(hermes: Any, name: str) -> tuple[Any, Any, str]:
    """(provider, its module, "") for a copy that was checked, else (None, None, why not)."""
    label = _label(name)
    if name in _WHY_NOT:
        return None, None, _WHY_NOT[name]
    if name not in CHECKED:
        return None, None, f"We haven't checked that {label} can be read without it saving anything."
    directory = hermes.find_provider_dir(name)
    if directory is None:
        return None, None, f"{label} isn't installed."
    directory = Path(directory)
    try:
        version = _version(directory)
        files = CHECKED[name].get(version)
        same = bool(files) and all(_fingerprint(directory / f) == digest for f, digest in files.items())
    except OSError:
        version, same = "", False
    if not same:
        return None, None, f"This copy of {label} ({version or 'unknown version'}) isn't one we've checked."
    provider = hermes.load_provider(name)
    module = sys.modules.get(type(provider).__module__)
    source = getattr(module, "__file__", None)
    # Anything else (a stand-in running the plugin in another process) can't have its writes switched off.
    if provider is None or not source or Path(source).resolve().parent != directory.resolve():
        return None, None, f"{label} couldn't be loaded in a way that lets us stop it saving."
    _mute(module)
    return provider, module, ""


def _mute(module: Any) -> None:
    """Quiet the plugin, each of its own files and its library while we read."""
    own = [n for n in list(sys.modules) if n == module.__name__ or n.startswith(module.__name__ + ".")]
    for logger_name in (*own, "supermemory._base_client", "supermemory._response"):
        logging.getLogger(logger_name).addFilter(_MUTE)


def _part(module: Any, name: str) -> Any:
    """One file of a checked plugin."""
    part = importlib.import_module(f"{module.__name__}.{name}")
    _mute(module)
    return part


class _NoRedirects(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args: Any) -> None:   # the key and the question go nowhere else
        return None


_WEB = urllib.request.build_opener(_NoRedirects)


def _call(method: str, url: str, headers: dict, body: Optional[dict] = None) -> Any:
    """One request to a memory service, made by us so nothing else happens along the way."""
    if not url.startswith(("http://", "https://")):
        raise ValueError("not a web address")
    data = None if body is None else json.dumps(body).encode()
    headers = {"Accept": "application/json", "User-Agent": "lekora-private-chat", **headers}
    if data is not None:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=data, method=method, headers=headers)
    with _WEB.open(request, timeout=8.0) as response:
        return json.loads(response.read().decode() or "null")


def _attempt(work, default: Any = None) -> Any:
    """`work()`, or `default`: one look-up that fails doesn't lose the others."""
    try:
        return work()
    except Exception as exc:   # only the kind: the text of an error can carry the question
        log.debug("private chat: one memory look-up failed (%s)", type(exc).__name__)
        return default


def _id(value: Any) -> str:
    return urllib.parse.quote(str(value), safe="")


def _switch_off(provider: Any, *names: str) -> None:
    """Replaces these methods on this one instance. The agent's normal chats have their own."""
    for name in names:
        if hasattr(provider, name):
            setattr(provider, name, lambda *args, **kwargs: None)   # a new function each time (atexit)


class _Only:
    """A connection with nothing on it but the calls named."""

    def __init__(self, target: Any, *allowed: str) -> None:
        self._target, self._allowed = target, allowed

    def __getattr__(self, name: str) -> Any:
        if name in self._allowed:
            return getattr(self._target, name)
        raise AttributeError(f"a private chat may not call {name}")


_HOOKS = ("sync_turn", "on_turn_start", "on_memory_write", "on_session_end", "on_session_switch",
          "on_pre_compress", "on_delegation", "queue_prefetch", "handle_tool_call", "shutdown")


# -- Hindsight -------------------------------------------------------------

def _hindsight_daemon(config: dict) -> Optional[str]:
    """The address of Hindsight's own local server, only if it is already running."""
    if not (Path.home() / ".hindsight" / "profiles").is_dir():   # asking would create it
        return None
    from hindsight_embed import get_embed_manager
    manager, profile = get_embed_manager(), str(config.get("profile", "hermes") or "hermes")
    return manager.get_url(profile) if manager.is_running(profile) else None


def _hindsight_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    if not provider.is_available():
        return "Hindsight isn't set up for this agent."
    config = module._load_config()
    if "{session}" in str(config.get("bank_id_template") or ""):
        return "Hindsight keeps a separate memory for every chat here, so there is nothing to look up."
    if config.get("mode") in ("local", "local_embedded") and _hindsight_daemon(config) is None:
        return "Hindsight's memory server on this computer isn't running, and a private chat won't start it."
    return ""


def _hindsight_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    # _resend_unsent_retains: from 2.0.0, starting up sends saves left over from earlier chats.
    _switch_off(provider, *_HOOKS, "_enqueue_retain", "_ensure_writer", "_register_atexit", "_flush_buffered_turns",
                "_resend_unsent_retains", "_spool_unsent_retains", "_write_spool_file", "_start_embedded_daemon",
                "_session")
    provider.initialize(session_id=session, **kwargs)
    if provider._mode == "disabled" or "{session}" in provider._bank_id_template:
        return ""
    if provider._mode == "local_embedded":
        url = _hindsight_daemon(provider._config)
        if url is None:
            return ""
        from hindsight_client import Hindsight
        env = module._load_simple_env(module._embedded_profile_env_path(provider._config))
        client = Hindsight(base_url=url, api_key=env.get("HINDSIGHT_API_TENANT_API_KEY") or provider._api_key or None)
        provider._mode = "local_external"   # so a failed search can't restart the server
    else:
        client = provider._new_cloud_client()
    provider._client = _Only(client, "arecall")
    try:
        limit = provider._recall_max_input_chars
        results = provider._recall(query[:limit] if limit else query)
    finally:
        provider._run_sync(client.aclose())
    dated = getattr(module, "_format_memory", None)
    zone = module._hermes_now().tzinfo
    return "\n".join(f"- {dated(r, zone) if dated else r.text}" for r in results if r.text)


# -- Supermemory -----------------------------------------------------------

def _supermemory_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    if not provider.is_available():
        return "Supermemory isn't set up for this agent."
    newer = hasattr(module, "_load_sdk")   # 2.0.0; 1.0.1 has one settings file and nothing to convert
    if newer and (home / "supermemory.json").exists() and not (home / "supermemory" / "config.json").exists():
        return "Supermemory still has a settings file to convert. Open a normal chat with this agent once."
    try:
        module._load_sdk() if newer else importlib.import_module("supermemory")
    except ImportError:
        return "Supermemory isn't fully installed."
    return ""


def _supermemory_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    _switch_off(provider, *_HOOKS, "_flush", "_mirror", "_capture", "_capture_speakers", "_retry_pending",
                "_write_turns", "_flush_pending", "_bound_pending_turns")
    provider.initialize(session_id=session, **kwargs)
    if not provider._active:
        return ""
    client = provider._client
    provider._client = _Only(client, "search_memories", "get_profile")
    provider._auto_recall = True
    try:
        if hasattr(provider, "_refresh_profile"):
            provider._refresh_profile(provider._namespace)   # so the profile is part of this first answer
            provider._profile_jobs[provider._namespace].join(provider._api_timeout)
        return provider.prefetch(query)
    finally:
        client._client.close()


# -- Mem0 ------------------------------------------------------------------

_MEM0_ONLINE = "https://api.mem0.ai"


def _mem0_online_problem(key: str) -> str:
    """Mem0's online service records each search when a project has Memory Decay on."""
    if not key:
        return "Mem0 isn't set up for this agent."
    auth = {"Authorization": f"Token {key}"}
    try:
        who = _call("GET", f"{_MEM0_ONLINE}/v1/ping/", auth)
        project = _call("GET", f"{_MEM0_ONLINE}/api/v1/orgs/organizations/{_id(who['org_id'])}/projects/"
                               f"{_id(who['project_id'])}/?fields=decay", auth)
        decay = project["decay"]
    except Exception:
        return "Mem0 couldn't be asked whether a search would be recorded."
    if decay is not False:
        return "This Mem0 project has Memory Decay on, so Mem0 would record every search in it."
    return ""


def _mem0_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    config = module._load_config()
    if config.get("mode", "platform") == "oss":
        return "Mem0 run inside Hermes opens its database for writing, so there is no look-only way in."
    if not config.get("host"):
        return _mem0_online_problem(config.get("api_key") or "")
    return ""


def _mem0_lines(rows: Any) -> str:
    return "\n".join(f"- {row['memory']}" for row in rows if row.get("memory"))


def _mem0_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    config = module._load_config()
    if not config.get("host"):   # online: asked directly, as Mem0's library sends usage reports as it searches
        configured = config.get("user_id")
        user = ((None if configured == module._DEFAULT_USER_ID else configured)
                or kwargs.get("user_id") or module._DEFAULT_USER_ID)
        found = _call("POST", f"{_MEM0_ONLINE}/v3/memories/search/", {"Authorization": f"Token {config['api_key']}"},
                      {"query": query[:2000], "filters": {"user_id": user}, "top_k": 10, "rerank": False})
        return _mem0_lines(found.get("results") or [] if isinstance(found, dict) else found or [])
    _switch_off(provider, *_HOOKS, "_start_prefetch", "_add")
    backend = None
    try:
        provider.initialize(session_id=session, **kwargs)
        backend = provider._backend
        if type(backend).__name__ != "SelfHostedBackend":
            return ""
        provider._backend = _Only(backend, "search")
        return _mem0_lines(provider._search(query[:2000], rerank=False))
    finally:
        atexit.unregister(provider.shutdown)   # initialize registers it
        if backend is not None:
            backend.close()


# -- RetainDB --------------------------------------------------------------
# Never started: starting sends saves left in its queue and uploads the agent's SOUL.md.

def _retaindb_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    return "" if provider.is_available() else "RetainDB isn't set up for this agent."


def _retaindb_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    # Address and project as the plugin's own start-up works them out.
    config = {k: v.strip() for k, v in module._load_retaindb_config().items() if isinstance(v, str)}
    url = module.get_secret("RETAINDB_BASE_URL", "") or config.get("base_url") or module._DEFAULT_BASE_URL
    name = Path(kwargs["hermes_home"]).name
    project = (module.get_secret("RETAINDB_PROJECT", "") or config.get("project")
               or (f"hermes-{name}" if name not in {"", ".hermes"} else "default"))
    client = _Only(module._Client(module.get_secret("RETAINDB_API_KEY", "") or "", url, project),
                   "search", "get_profile")
    user = kwargs.get("user_id") or "default"
    found = _attempt(lambda: client.search(user, session, query), {})
    profile = _attempt(lambda: client.get_profile(user), {})
    return module._build_overlay(profile, found)


# -- Honcho ----------------------------------------------------------------
# Never started: starting creates a session on the server and can upload the memory notes. The two
# requests here are ones Honcho's server answers with a read-only database session.

def _honcho_setup(module: Any) -> tuple[Any, Any]:
    client = _part(module, "client")
    return client, client.HonchoClientConfig.from_global_config()


def _honcho_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    client, config = _honcho_setup(module)
    if not module._cfg_usable(config):
        return "Honcho isn't set up for this agent."
    signin = client._host_block(config.raw or {}, config.host).get("oauth")
    if isinstance(signin, dict) and float(signin.get("expiresAt") or 0) < time.time() + 30:
        return ("Honcho's sign-in needs renewing, which means rewriting its settings. Open a normal chat "
                "with this agent once.")
    return ""


def _honcho_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    client, config = _honcho_setup(module)
    block = settings.get("honcho")
    base = config.base_url or str((block if isinstance(block, dict) else {}).get("base_url") or "").strip()
    key = config.api_key
    if not base:
        base = "http://localhost:8000" if config.environment == "local" else "https://api.honcho.dev"
    elif hasattr(client, "_is_local_base_url"):   # 1.0.0 keeps the cloud key away from a local server
        explicit = client._host_block(config.raw or {}, config.host).get("apiKey") or (config.raw or {}).get("apiKey")
        if client._is_local_base_url(base) and not explicit:
            key = "local"
    base = re.sub(r"/v\d+/*$", "", base).rstrip("/")
    # Who is who, by the plugin's own rules (nothing here talks to the server).
    names = _part(module, "session").HonchoSessionManager(
        honcho=None, config=config, runtime_user_peer_name=kwargs.get("user_id") or None,
        runtime_user_peer_name_alt=kwargs.get("user_id_alt") or None)
    user = names._resolve_user_peer_id(str(kwargs.get("chat_id") or ""))
    pair = SimpleNamespace(user_peer_id=user, assistant_peer_id=names.assistant_peer_id(), honcho_session_id="")
    observer, target = names._resolve_observer_target(pair, "user")
    peer = f"{base}/v3/workspaces/{_id(config.workspace_id)}/peers/{_id(observer)}"
    seen = {"target": target} if target else {}
    auth = {"Authorization": f"Bearer {key}"} if key else {}
    card = _attempt(lambda: _call("GET", f"{peer}/card" + (f"?target={_id(target)}" if target else ""),
                                  auth)["peer_card"]) or []
    about = _attempt(lambda: _call("POST", f"{peer}/representation", auth,
                                   {**seen, "search_query": query[:2000]})["representation"]) or ""
    parts = ["## User Peer Card\n" + "\n".join(f"- {line}" for line in card) if card else "",
             f"## User Representation\n{about.strip()}" if about.strip() else ""]
    return "\n\n".join(p for p in parts if p)


# -- OpenViking ------------------------------------------------------------
# Never started: starting can finish saving earlier chats. Searches without a session, which the
# server does not record.

class _OpenVikingReader:
    """The plugin's connection with only its look-ups left."""

    def __init__(self, client: Any) -> None:
        self._client = client
        self._conn_snapshot, self._user = client._conn_snapshot, client._user

    def get(self, path: str, **kwargs: Any) -> Any:
        if path not in ("/api/v1/system/status", "/api/v1/content/read", "/api/v1/fs/ls"):
            raise AttributeError(f"a private chat may not read {path}")
        return self._client.get(path, **kwargs)

    def post(self, path: str, payload: Optional[dict] = None, **kwargs: Any) -> Any:
        if path != "/api/v1/search/find":
            raise AttributeError(f"a private chat may not call {path}")
        return self._client.post(path, payload, **kwargs)


def _openviking_setup(module: Any, home: Path) -> tuple[dict, Optional[dict]]:
    """(the plugin's settings block, its connection), the connection None when it isn't set up."""
    config = module._load_hermes_openviking_config()
    if config.get("deployment") == module.quick_local.DEPLOYMENT:
        # Read straight from its files: the plugin's own way of reading them also resets their permissions.
        saved = json.loads(module.quick_local.managed_paths(home).ovcli_config.read_text(encoding="utf-8"))
        found = module._connection_values_from_ovcli(saved)
        return config, {**found, "account": found.get("account") or "default",
                        "user": found.get("user") or "default", "agent": found.get("agent") or module._DEFAULT_AGENT}
    linked = module._ovcli_values_for(config).get("endpoint")
    if not (module.get_secret("OPENVIKING_ENDPOINT", "") or config.get("endpoint") or linked):
        return config, None
    return config, module._resolve_connection_settings(config, env=None, hermes_home=str(home))


def _openviking_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    _, connection = _openviking_setup(module, home)
    if not connection or not connection.get("endpoint"):
        return "OpenViking isn't set up for this agent."
    if module._is_local_openviking_url(connection["endpoint"]) and not module._local_openviking_port_is_open(
            *module._local_openviking_bind(connection["endpoint"])):
        return "OpenViking's server on this computer isn't running, and a private chat won't start it."
    return ""


def _openviking_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    config, connection = _openviking_setup(module, Path(kwargs["hermes_home"]))
    _switch_off(provider, *_HOOKS, "_ensure_client", "_recover_pending_sessions", "_acquire_run_lock")
    user_id = str(kwargs.get("user_id") or "")
    provider._hermes_home, provider._hermes_home_bound = kwargs["hermes_home"], True
    provider._profile_config_and_env = lambda: (config, None)   # ours is already this agent's
    provider._gateway_platform, provider._gateway_user_id = "lekora", user_id
    provider._user_id = module._gateway_peer_id("lekora", user_id)
    # 2.x plugins pick the results themselves; 3.x hands that to a separate Node program, which isn't run.
    older = hasattr(provider, "_recall_config")
    if older:
        recall = provider._recall_config()
    else:
        keys = ("recall_limit", "recall_score_threshold", "recall_scope", "recall_prefer_abstract",
                "recall_timeout_seconds")
        found_settings = {key.removeprefix("recall_"): provider._setting(key, config) for key in keys}
        recall = {**found_settings, "resources": False, "request_timeout_seconds": 3.0}
    peer, scope = provider._user_id, recall["scope"] or "shared"

    def reader(agent: str) -> _OpenVikingReader:
        return _OpenVikingReader(module._VikingClient(
            connection["endpoint"], connection.get("api_key") or "", account=connection.get("account"),
            user=connection.get("user"), agent=agent))

    provider._client = reader(connection.get("agent") or "")

    def text_of(client: _OpenVikingReader, uri: str) -> str:
        result = client.get("/api/v1/content/read", params={"uri": uri},
                            timeout=recall["request_timeout_seconds"]).get("result")
        if isinstance(result, dict):
            result = result.get("content")
        return result.strip() if isinstance(result, str) else ""

    if older:
        profile = _attempt(lambda: provider._session_start_memory_context(session), "")
    else:
        profile = _attempt(lambda: text_of(provider._client, "viking://user/"
                                           f"{module._resolve_user_space(provider._client)}/memories/profile.md")[:6000],
                           "")

    def search() -> str:
        if len(query.strip()) < getattr(module, "_RECALL_QUERY_MIN_CHARS", 1):
            return ""
        client = reader(peer if scope == "peer" else "") if scope in ("peer", "shared") else provider._client
        deadline = time.monotonic() + recall["timeout_seconds"]
        payload: dict = {"query": query.strip(), "limit": max(recall["limit"] * 4, 20), "score_threshold": 0,
                         "context_type": ["memory", "resource"] if recall["resources"] else "memory"}
        if scope == "peer":   # only this person's and the shared memories, as a normal chat
            space = module._resolve_user_space(client)
            if not space:
                return ""
            roots = [f"viking://user/{space}"] + ([f"viking://user/{space}/peers/{peer}"] if peer else [])
            payload["target_uri"] = [f"{root}/memories" for root in roots]
            if recall["resources"]:
                payload["target_uri"] += [f"{root}/resources" for root in roots] + ["viking://resources"]
        result = client.post("/api/v1/search/find", payload, timeout=recall["request_timeout_seconds"])
        result = result.get("result") or {}
        items = [item for kind in ("memories", "resources") for item in (result.get(kind) or [])
                 if isinstance(item, dict)]
        if not older:
            good = sorted((i for i in items if float(i.get("score") or 0) >= recall["score_threshold"]),
                          key=lambda i: -float(i.get("score") or 0))[: recall["limit"]]
            lines = []
            for item in good:
                short = str(item.get("abstract") or item.get("overview") or "").strip()
                whole = item.get("level") == 2 and item.get("uri") and not (recall["prefer_abstract"] and short)
                text = (_attempt(lambda: text_of(client, item["uri"]), "") if whole else "") or short
                if text:
                    lines.append(f"- {text[:1500]}")
            return "\n".join(lines)
        chosen = provider._select_recall_candidates(items, query, limit=recall["limit"],
                                                    score_threshold=recall["score_threshold"])
        return "\n".join(provider._build_prefetch_entries(
            client, chosen, prefer_abstract=recall["prefer_abstract"], max_injected_chars=recall["max_injected_chars"],
            deadline=deadline, request_timeout=recall["request_timeout_seconds"],
            full_read_limit=recall["full_read_limit"]))

    found = _attempt(search, "")
    return "\n\n".join(p for p in (profile, found) if p)


# -- Holographic -----------------------------------------------------------
# Its database is opened by us, read-only, and handed to the plugin's own search. The plugin's way of
# opening it (which updates the database) is never used.

def _holographic_file(provider: Any, home: Path, user_id: str) -> Optional[Path]:
    """The database holding what a Lekora chat would be told, or None when each chat has its own."""
    if provider._scope in ("chat", "thread"):
        return None
    provider._home, provider._platform = str(home), "lekora"
    key = provider._user_key(user_id) if provider._scope == "user" else ""
    return Path(provider._scoped_db_path(key)).expanduser()


def _read_only_database(path: Path) -> sqlite3.Connection:
    path = path.resolve()
    wal, shm, journal = (Path(f"{path}{end}") for end in ("-wal", "-shm", "-journal"))
    # In use by a normal chat: read along with it. Otherwise `immutable`, which creates no side files.
    in_use = journal.exists() or (wal.exists() and shm.exists())
    connection = sqlite3.connect(f"{path.as_uri()}?mode=ro{'' if in_use else '&immutable=1'}", uri=True,
                                 check_same_thread=False, timeout=5.0, isolation_level=None)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA query_only = ON")
    return connection


def _holographic_problem(provider: Any, module: Any, home: Path, settings: dict) -> str:
    if getattr(provider, "_config_problems", None):
        return "Holographic says its own settings are wrong, so it has turned itself off."
    path = _holographic_file(provider, home, "lekora-owner")
    if path is None:
        return "Holographic keeps a separate memory for every chat here, so there is nothing to look up."
    if not path.is_file():
        return ""   # nothing saved yet
    connection = _read_only_database(path)
    try:
        tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master")}
    finally:
        connection.close()
    if not {"facts", "facts_fts", "fact_versions", "entity_aliases"} <= tables:
        return "Holographic's database needs updating. Open a normal chat with this agent once."
    return ""


def _holographic_read(provider: Any, module: Any, query: str, session: str, kwargs: dict, settings: dict) -> str:
    path = _holographic_file(provider, Path(kwargs["hermes_home"]), str(kwargs.get("user_id") or ""))
    if path is None or not path.is_file():
        return ""
    store_file, retrieval = _part(module, "store"), _part(module, "retrieval")
    _switch_off(provider, *_HOOKS, "_counted", "_flush_counts", "_catch_up_vectors", "_open", "_activate")
    config = provider._config
    connection = _read_only_database(path)
    try:
        connection.create_function("hfold", 1, store_file.fold, deterministic=True)
        store = store_file.MemoryStore.__new__(store_file.MemoryStore)   # not __init__: that writes
        store.__dict__.update(
            db_path=path, default_trust=float(config.get("default_trust", 0.5)),
            hrr_dim=int(config.get("hrr_dim", 1024)), tz=None,
            _key=str(path), _conn=connection, _lock=threading.RLock(),
            _entry={"conn": connection, "refs": 1, "ready": True, "migrated": True, "generation": 0})
        if not hasattr(store_file.MemoryStore, "_hrr_available"):   # a plain setting on 0.17.4
            store._hrr_available = store_file.hrr._HAS_NUMPY
        provider._store = store
        provider._retriever = retrieval.FactRetriever(
            store=store, hrr_dim=store.hrr_dim, hrr_weight=float(config.get("hrr_weight", 0.3)),
            temporal_decay_half_life=int(config.get("temporal_decay_half_life", 0)))
        provider._scope_key = provider._user_key(kwargs.get("user_id")) if provider._scope == "user" else ""
        provider._embedder = None   # words only: its search by meaning goes to an outside service
        if not hasattr(provider, "_prefetch_store"):
            return provider.prefetch(query)
        # 0.61 keeps much more state as it recalls, so only its search and its two filters are used.
        retriever = provider._retriever
        retriever.clause_coverage, retriever.graph_expansion = provider._clause_coverage, provider._graph_expansion
        found = retriever.search(query[:2000], min_trust=provider._min_trust, limit=15)
        kept = [f for f in retriever.relevant(query[:2000], found, provider._min_coverage) if provider._recallable(f)]
        return "\n".join(f"- {' '.join(f['content'].split())[:1500]}" for f in kept[:5])
    finally:
        connection.close()


# name -> (why it can't be read, or ""; the read)
_READERS = {
    "hindsight": (_hindsight_problem, _hindsight_read),
    "supermemory": (_supermemory_problem, _supermemory_read),
    "mem0": (_mem0_problem, _mem0_read),
    "retaindb": (_retaindb_problem, _retaindb_read),
    "honcho": (_honcho_problem, _honcho_read),
    "openviking": (_openviking_problem, _openviking_read),
    "holographic": (_holographic_problem, _holographic_read),
}
