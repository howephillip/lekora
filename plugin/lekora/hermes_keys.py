"""Hermes glue for Keys (docs/keys.md). Imports Hermes when made and used: only works inside it.

Every read of an agent's sources and every write runs inside its own profile
(``gateway.run._profile_runtime_scope``). Writes go through Hermes' own key writer, the one its dashboard uses
(``credential_lifecycle``): ``.env``, and Hermes' other copies of the same key in step.
"""

from __future__ import annotations

import contextlib
import logging
import os
from pathlib import Path
from typing import Optional

from .keys import AgentKeys, KeyInfo, KeyProblem, build_catalog

log = logging.getLogger(__name__)


class HermesKeys:
    def __init__(self) -> None:
        # ImportError on a Hermes without this key writer: the adapter then offers no Keys.
        from agent.secret_scope import load_env_file  # noqa: F401
        from hermes_cli.config import require_env_writable, validate_env_var_name_for_write  # noqa: F401
        from hermes_cli.config import require_readable_config_before_write  # noqa: F401
        from hermes_cli.credential_lifecycle import save_provider_env_credential  # noqa: F401
        from hermes_cli.provider_catalog import provider_catalog  # noqa: F401

    @contextlib.contextmanager
    def _in(self, home: Path):
        from gateway.run import _profile_runtime_scope
        with _profile_runtime_scope(Path(home), hydrate_secrets=True):
            yield

    @staticmethod
    def _is_launch(home: Path) -> bool:
        """Is this the agent the running Hermes itself is (normally Default)?"""
        import hermes_constants
        process_home = getattr(hermes_constants, "get_routing_process_hermes_home",
                               getattr(hermes_constants, "get_process_hermes_home", None))
        return process_home is not None and Path(home).resolve() == Path(process_home()).resolve()

    # ---- reading ------------------------------------------------------------

    def catalog(self) -> list[KeyInfo]:
        from hermes_cli import config
        from hermes_cli.provider_catalog import provider_catalog
        return build_catalog(dict(config.OPTIONAL_ENV_VARS), getattr(config, "_EXTRA_ENV_KEYS", ()),
                             provider_catalog())

    def refused(self, name: str) -> bool:
        from hermes_cli.config import validate_env_var_name_for_write
        try:
            validate_env_var_name_for_write(name)
        except ValueError:  # its words quote the name
            return True
        return False

    def env(self, home: Path) -> dict[str, str]:
        from agent.secret_scope import load_env_file
        path = Path(home) / ".env"
        if path.exists():
            with path.open("rb"):  # Hermes' reader calls an unreadable file empty
                pass
        return {k: v for k, v in load_env_file(path).items() if v}

    def token_names(self, home: Path) -> set:
        """The names this agent's settings give a password manager's own token. Raises if they can't be read."""
        from hermes_cli.config import read_user_config_raw
        settings = read_user_config_raw(Path(home) / "config.yaml")
        found = set()
        for section, manager, key in (("secrets", "bitwarden", "access_token_env"),
                                      ("secrets", "onepassword", "service_account_token_env"),
                                      ("vault", "onepassword", "service_account_token_env")):
            node = settings.get(section)
            node = node.get(manager) if isinstance(node, dict) else None
            name = node.get(key) if isinstance(node, dict) else None
            if isinstance(name, str) and name.strip():
                found.add(name.strip())
        return found

    def read(self, home: Path, names: set) -> AgentKeys:
        env = self.env(home)
        wanted = set(names) | set(env)
        launch = self._is_launch(home)
        with self._in(home):
            from hermes_cli.config import is_managed
            from hermes_cli.env_loader import get_secret_source, get_secret_source_values
            from hermes_cli.managed_scope import is_env_managed
            read_only = bool(is_managed())
            administrator = {n for n in wanted if is_env_managed(n)}
            supplied = get_secret_source_values(Path(home))
            manager = {n for n in wanted if n in supplied or (launch and get_secret_source(n))} - administrator
            signed_in = self._signed_in(wanted)
        outside = {n for n in wanted - set(env) - manager - administrator
                   if os.environ.get(n)} if launch else set()
        return AgentKeys(env=env, outside=outside, password_manager=manager, administrator=administrator,
                         signed_in=signed_in, read_only=read_only)

    @staticmethod
    def _signed_in(wanted: set) -> set:
        """Names whose service has an entry in Hermes' list of usable keys that didn't come from ``.env``.
        ``read_credential_pool`` only reads (``load_pool`` would write)."""
        try:
            from hermes_cli.auth import read_credential_pool
            from hermes_cli.provider_catalog import provider_catalog
            pool = read_credential_pool()
            out: set = set()
            for provider in provider_catalog():
                if any(isinstance(e, dict) and not str(e.get("source") or "").startswith("env:")
                       for e in pool.get(provider.slug) or []):
                    out.update(n for n in provider.api_key_env_vars if n in wanted)
            return out
        except Exception as exc:  # only a note on a row; its words could quote a token
            log.warning("Lekora: couldn't read an agent's sign-ins: %s", type(exc).__name__)
            return set()

    # ---- changing -----------------------------------------------------------

    @staticmethod
    def _settings_readable() -> None:
        """Hermes skips the copies in a ``config.yaml`` it can't read and says it saved: the old key would
        stay there, and win once the file is fixed. So no change until it reads."""
        from hermes_cli.config import require_readable_config_before_write
        try:
            require_readable_config_before_write()
        except Exception:  # its words quote the file
            raise KeyProblem("KEYS_FAILED", "Its settings file has an error") from None

    def save(self, home: Path, name: str, value: str) -> None:
        from hermes_cli.config import require_env_writable, validate_env_var_name_for_write
        from hermes_cli.credential_lifecycle import save_provider_env_credential
        with self._in(home):
            validate_env_var_name_for_write(name)
            require_env_writable(name, "set")
            self._settings_readable()
            save_provider_env_credential(name, value)

    def remove(self, home: Path, name: str) -> None:
        from hermes_cli.config import require_env_writable
        from hermes_cli.credential_lifecycle import remove_provider_env_credential
        with self._in(home):
            require_env_writable(name, "remove")
            self._settings_readable()
            remove_provider_env_credential(name)

    def _for_commands(self, name: str) -> bool:
        """A key only terminal commands and scripts use: one of your own, or a skill's."""
        return next((i.group for i in self.catalog() if i.name == name), "own") in ("own", "skills")

    def restart_needed(self, home: Path, name: str, value: Optional[str]) -> bool:
        """After a write: is Hermes still to be restarted before the change holds? Only for the agent it runs
        as; the others read their ``.env`` each time. Its replies prefer ``.env``, but keep what Hermes
        started with under a removed key. Its terminal commands are handed the process's own environment
        (except for the keys Hermes holds back from them): an old value stays there, and a newly added key
        isn't there yet."""
        if not self._is_launch(home):
            return False
        from agent.secret_scope import get_secret
        with self._in(home):
            if get_secret(name) != value:
                return True
            held = os.environ.get(name)
            if held == value or (held is None and value is None):
                return False
            from tools.env_passthrough import is_env_passthrough
            if held is None:
                return not is_env_passthrough(name) and self._for_commands(name)
            from tools.environments.local import _is_hermes_internal_secret, _is_provider_env_blocklisted
            return not (is_env_passthrough(name)  # given the .env value
                        or _is_provider_env_blocklisted(name) or _is_hermes_internal_secret(name))

    def allow_in_commands(self, names) -> None:
        """Hermes' own list of what a skill's scripts may be handed, in this process only: values still
        come from each agent's own keys. Asked every second, so only names not on it are added, and never
        one Hermes keeps to itself (it would warn each time)."""
        try:
            from tools import env_passthrough as hermes
        except ImportError:
            return
        kept = getattr(hermes, "_is_hermes_provider_credential", lambda name: False)
        already = getattr(hermes, "_get_allowed", lambda: ())()
        wanted = [name for name in names if name not in already and not kept(name)]
        if wanted:
            hermes.register_env_passthrough(wanted)

    def refresh(self) -> None:
        from tools.registry import invalidate_check_fn_cache
        invalidate_check_fn_cache()  # a tool a new key unlocks shows up
