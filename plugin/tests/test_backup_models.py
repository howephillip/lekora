"""Backup models: Hermes' fallback_providers, read and written for the phone (docs/backup-models.md)."""

from __future__ import annotations

import json

import pytest

from lekora.backup_models import BackupModels, BackupModelsError, chain, main_model
from lekora.routing_config import RoutingConfig
from tests.test_voice_replies import ask, fgw, file_store, phone  # noqa: F401  (fixtures)

FLASH = {"provider": "openrouter", "model": "deepseek/flash"}
LOCAL = {"provider": "custom", "model": "house-model", "base_url": "http://box.test/v1", "key_env": "BOX_KEY",
         "api_key": "inline-secret"}


def read(path):
    return json.loads(path.read_text())


def write(path, data):
    path.write_text(json.dumps(data))


@pytest.fixture
def world(tmp_path):
    homes = {name: tmp_path / name for name in ("default", "coder")}
    for home in homes.values():
        home.mkdir()
    write(homes["default"] / "config.yaml", {
        "model": {"provider": "aimlapi", "default": "big"}, "fallback_providers": [FLASH, LOCAL],
        "fallback_model": {"provider": "nous", "model": "old"}, "keep": 1})
    write(homes["coder"] / "config.yaml", {"model": "small", "fallback_providers": [FLASH]})
    backups = BackupModels(homes.__getitem__, read, write, RoutingConfig(tmp_path / "backups").backup,
                           lambda: list(homes))
    return backups, homes, tmp_path


def refs(result):
    return [b["ref"] for b in result["backups"]]


def test_the_list_is_hermes_order_and_nothing_private_is_sent(world):
    backups, _, _ = world
    got = backups.get("default")
    assert got["main"] == {"provider": "aimlapi", "model": "big"}
    assert [(b["provider"], b["model"]) for b in got["backups"]] == [
        ("openrouter", "deepseek/flash"), ("custom", "house-model"), ("nous", "old")]
    assert all(set(b) == {"ref", "provider", "model"} for b in got["backups"])
    assert "inline-secret" not in json.dumps(got) and "box.test" not in json.dumps(got)
    assert got["agents"] == 2 and got["same_for_all"] is False


def test_saving_reorders_adds_and_removes_and_keeps_each_entrys_settings(world):
    backups, homes, tmp = world
    flash, local, _old = refs(backups.get("default"))
    before = (homes["default"] / "config.yaml").read_text()
    got = backups.set("default", [{"ref": local}, {"provider": "aimlapi", "model": "openai/gpt-5.6"},
                                  {"ref": flash}])
    saved = read(homes["default"] / "config.yaml")
    assert saved["fallback_providers"] == [
        LOCAL, {"provider": "aimlapi", "model": "openai/gpt-5.6", "api_mode": "chat_completions"}, FLASH]
    assert "fallback_model" not in saved and saved["keep"] == 1, "a removed entry can't come back"
    assert refs(got)[0] == local and "failed" not in got
    assert (tmp / "backups" / "default" / "config.yaml.original").read_text() == before
    assert read(homes["coder"] / "config.yaml")["fallback_providers"] == [FLASH], "only this agent"


def test_the_same_list_for_every_agent(world):
    backups, homes, _ = world
    flash, _local, old = refs(backups.get("default"))
    got = backups.set("default", [{"ref": old}, {"ref": flash}], True)
    assert got["failed"] == [] and got["same_for_all"] is True
    assert [e["model"] for e in read(homes["coder"] / "config.yaml")["fallback_providers"]] == ["old", "deepseek/flash"]


@pytest.mark.parametrize("tie", [{"api_key": "k"}, {"key_env": "BOX_KEY"}, {"api_key_env": "BOX_KEY"}, {}])
def test_an_entry_with_its_own_address_or_key_is_never_copied_to_another_agent(world, tie):
    backups, homes, _ = world
    box = {"provider": "custom", "model": "house-model", "base_url": "http://box.test/v1", **tie}
    write(homes["default"] / "config.yaml", {"fallback_providers": [box, FLASH]})
    before = (homes["coder"] / "config.yaml").read_text()
    got = backups.set("default", [{"ref": r} for r in refs(backups.get("default"))], True)
    assert got["failed"] == ["coder"] and (homes["coder"] / "config.yaml").read_text() == before
    # An agent that already has the entry keeps its own, and takes the new order.
    theirs = {**box, "api_key": "their-own"}
    write(homes["coder"] / "config.yaml", {"fallback_providers": [theirs]})
    flash, mine = refs(backups.get("default"))[1], refs(backups.get("default"))[0]
    assert backups.set("default", [{"ref": flash}, {"ref": mine}], True)["failed"] == []
    assert read(homes["coder"] / "config.yaml")["fallback_providers"] == [FLASH, theirs]


def test_a_single_entry_written_without_a_list_can_be_removed(world):
    backups, homes, _ = world
    write(homes["coder"] / "config.yaml", {"fallback_providers": FLASH})
    assert backups.set("coder", [])["backups"] == []


def test_a_write_that_comes_out_wrong_puts_the_file_back(world):
    backups, homes, _ = world
    before = (homes["default"] / "config.yaml").read_text()
    backups._write = lambda path, data: write(path, {**data, "model": "mangled"})
    with pytest.raises(BackupModelsError) as err:
        backups.set("default", [])
    assert err.value.code == "UNAVAILABLE" and (homes["default"] / "config.yaml").read_text() == before


def test_an_agent_that_cant_be_written_is_named(world):
    backups, homes, _ = world
    (homes["coder"] / "config.yaml").unlink()
    homes["coder"].rmdir()
    assert backups.set("default", [], True)["failed"] == ["coder"]
    assert read(homes["default"] / "config.yaml")["fallback_providers"] == []


def test_nothing_is_written_or_backed_up_when_nothing_changes(world):
    backups, homes, tmp = world
    backups.set("coder", [{"ref": refs(backups.get("coder"))[0]}])
    assert not (tmp / "backups").exists()
    backups.set("coder", [{"provider": "OpenRouter", "model": "deepseek/flash"}])
    assert not (tmp / "backups").exists(), "the same model again is the saved entry"


@pytest.mark.parametrize("bad", [
    "nope", [{"provider": "openrouter"}], [{"model": "x"}], [{"provider": "a b", "model": "x"}],
    [{"provider": "openrouter", "model": "x; rm"}], [{"provider": "openrouter", "model": "x:batch"}],
    [{"provider": "p", "model": str(n)} for n in range(11)], [1]])
def test_a_bad_list_changes_nothing(world, bad):
    backups, homes, tmp = world
    before = (homes["default"] / "config.yaml").read_text()
    with pytest.raises(BackupModelsError) as err:
        backups.set("default", bad)
    assert err.value.code == "INVALID_REQUEST"
    assert (homes["default"] / "config.yaml").read_text() == before and not (tmp / "backups").exists()


def test_a_ref_that_is_gone_says_so(world):
    backups, _, _ = world
    with pytest.raises(BackupModelsError) as err:
        backups.set("coder", [{"ref": "0000000000000000"}])
    assert err.value.code == "CHANGED"


def test_reading_odd_configs():
    assert chain({}) == [] and chain({"fallback_providers": "x", "fallback_model": [{"model": "m"}]}) == []
    assert chain({"fallback_model": FLASH}) == [FLASH]
    assert chain({"fallback_providers": [FLASH], "fallback_model": dict(FLASH)}) == [FLASH]
    assert main_model({}) is None and main_model({"model": "m"}) == {"provider": "", "model": "m"}


async def test_a_broken_settings_file_never_shows_its_lines(fgw, store, caplog):
    def broken(path):
        raise ValueError('line 3: api_key: "sk-made-up-123" oops')
    fgw.backup_models = BackupModels(lambda pid: "nowhere", broken, write, lambda pid, p: None, lambda: ["default"])
    ws = await phone(fgw, store)
    got = await ask(ws, store, "models.backups.get", {})
    assert got["data"]["code"] == "UNAVAILABLE"
    assert "sk-made-up" not in json.dumps(got) and "sk-made-up" not in caplog.text
    await ws.close()


async def test_the_phone_reads_and_saves_the_list(fgw, store, tmp_path):
    write(tmp_path / "config.yaml", {"model": {"provider": "p", "default": "big"}})
    fgw.backup_models = BackupModels(lambda pid: tmp_path, read, write, lambda pid, p: None, lambda: ["default"])
    ws = await phone(fgw, store)
    got = await ask(ws, store, "models.backups.set", {"backups": [FLASH], "all": False})
    assert got["type"] == "models.backups.set.result" and got["data"]["backups"][0]["model"] == "deepseek/flash"
    got = await ask(ws, store, "models.backups.get", {})
    assert got["data"]["agents"] == 1 and got["data"]["main"]["model"] == "big"
    got = await ask(ws, store, "models.backups.set", {"backups": [{"ref": "gone"}]})
    assert got["type"] == "error" and got["data"]["code"] == "CHANGED"
    await ws.close()
