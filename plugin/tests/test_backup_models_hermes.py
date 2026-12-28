"""Backup models through Hermes' own config writer and reader (docs/backup-models.md), in a throwaway
Hermes home. Every name here is made up."""

import os

import pytest

pytest.importorskip("hermes_cli.fallback_config")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from hermes_cli.fallback_config import get_fallback_chain  # noqa: E402

from lekora.backup_models import BackupModels  # noqa: E402
from lekora.routing_config import RoutingConfig, hermes_read, hermes_write  # noqa: E402

START = """# kept comment
model:
  provider: openrouter
  default: maker/big
fallback_providers:
  - provider: openrouter
    model: maker/flash
  - provider: custom
    model: house-model
    base_url: http://127.0.0.1:9/v1
    key_env: ${HOUSE_KEY_NAME}
fallback_model:
  provider: nous
  model: maker/old
"""


@pytest.fixture
def home(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    home.mkdir()
    (home / "config.yaml").write_text(START)
    monkeypatch.setenv("HERMES_HOME", str(home))
    return home


def test_what_lekora_saves_is_what_hermes_tries(home):
    backups = BackupModels(lambda pid: home, hermes_read, hermes_write,
                           RoutingConfig(home / "lekora-backups" / "config").backup, lambda: ["default"])
    got = backups.get("default")
    assert [b["model"] for b in got["backups"]] == ["maker/flash", "house-model", "maker/old"]
    assert [b["model"] for b in got["backups"]] == [e["model"] for e in get_fallback_chain(hermes_read(home / "config.yaml"))]

    flash, house, _old = [b["ref"] for b in got["backups"]]
    backups.set("default", [{"ref": house}, {"provider": "openrouter", "model": "maker/new"}, {"ref": flash}])

    saved = hermes_read(home / "config.yaml")
    chain = get_fallback_chain(saved)
    assert [e["model"] for e in chain] == ["house-model", "maker/new", "maker/flash"]
    assert chain[0]["key_env"] == "${HOUSE_KEY_NAME}", "the entry is written back as it was"
    assert "fallback_model" not in saved and saved["model"]["default"] == "maker/big"
    assert (home / "lekora-backups" / "config" / "default" / "config.yaml.original").read_text() == START

    backups.set("default", [])
    assert get_fallback_chain(hermes_read(home / "config.yaml")) == []


ANCHORED = """auxiliary:
  compression: &box
    provider: custom
    model: house-model
    base_url: http://127.0.0.1:9/v1
    key_env: BOX_KEY
shared: &other
  base_url: http://127.0.0.1:8/v1
  key_env: OTHER_KEY
fallback_providers:
  - *box
  - <<: *other
    provider: custom
    model: second-model
  - provider: openrouter
    model: maker/flash
"""


@pytest.mark.parametrize("keep", [[1, 2], [2], [2, 0], [2, 1, 0], []])
def test_anchors_and_merge_keys_never_leak_into_another_entry(home, keep):
    (home / "config.yaml").write_text(ANCHORED)
    backups = BackupModels(lambda pid: home, hermes_read, hermes_write,
                           RoutingConfig(home / "lekora-backups" / "config").backup, lambda: ["default"])
    before = hermes_read(home / "config.yaml")
    names = [b["ref"] for b in backups.get("default")["backups"]]
    backups.set("default", [{"ref": names[i]} for i in keep])
    saved = hermes_read(home / "config.yaml")
    assert saved["fallback_providers"] == [before["fallback_providers"][i] for i in keep]
    assert saved["auxiliary"] == before["auxiliary"] and saved["shared"] == before["shared"]
