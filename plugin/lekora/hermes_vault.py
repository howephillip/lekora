"""Hermes glue for the Vault (docs/vault.md). Imports Hermes when made: only works inside it.

Each agent's vault is opened by its folder (``<agent's home>/vault``), so no profile scope is needed.
"""

from __future__ import annotations

from pathlib import Path


class HermesVault:
    def __init__(self) -> None:
        # ImportError on a Hermes without a credential vault: the adapter then offers none.
        from agent.vault_store import VaultStore, normalize_origin
        self._store, self._normalize = VaultStore, normalize_origin

    def open(self, folder: Path):
        return self._store(base_dir=Path(folder))

    def normalize_origin(self, url: str) -> str:
        return self._normalize(url)
