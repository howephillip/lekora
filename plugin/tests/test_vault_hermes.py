"""The Vault against Hermes' real VaultStore (docs/vault.md), in a throwaway Hermes home. Every login
here is made up."""

import asyncio
import logging
import os
import stat

import pytest

pytest.importorskip("agent.vault_store")
pytest.importorskip("cryptography")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from agent.vault_store import VaultStore, get_vault_store  # noqa: E402

from lekora.hermes_vault import HermesVault  # noqa: E402
from lekora.vault import Vault, VaultProblem  # noqa: E402

PW, PW2 = "not-a-real-password-1", "not-a-real-password-2"
SEED = "JBSWY3DPEHPK3PXP"


@pytest.fixture
def root(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    return home


@pytest.fixture
def home(root):
    return lambda pid: root if pid == "default" else root / "profiles" / pid


@pytest.fixture
def vault(root, home):
    return Vault(profiles=lambda: ["default", "scout"], home_of=home, backend=HermesVault(),
                 backups=root / "lekora-backups" / "vault")


def test_looking_creates_nothing(vault, root):
    assert vault.list() == {"items": [], "unreadable": []}
    assert not (root / "vault").exists() and not (root / "profiles").exists()


def test_what_lekora_saves_is_what_the_agent_has(vault, home, root, caplog):
    with caplog.at_level(logging.DEBUG):
        item = vault.save(None, "Example.com:443/login", "dana@example.com", PW, None, ["default", "scout"])["item"]
        assert item["website"] == "https://example.com" and item["agents"] == ["default", "scout"]
        theirs = get_vault_store()  # the default agent's own, as Hermes opens it
        [meta] = theirs.list_items()
        assert (meta.origin, meta.identifier, meta.identifier_type, meta.label) == (
            "https://example.com", "dana@example.com", "email", "example.com")
        assert theirs.resolve_secret(meta.id) == {"password": PW}
        assert vault.reveal(item["refs"]) == {"password": PW, "differs": False}

        changed = vault.save(item["refs"], "example.com", "+15550100", PW2, None, ["default"])["item"]
        assert changed["agents"] == ["default"] and vault.list()["items"] == [changed]
        assert VaultStore(base_dir=home("scout") / "vault").list_items() == []
        assert theirs.list_items()[0].identifier_type == "phone"
        assert vault.remove(changed["refs"]) == {"removed": 1}
    assert PW not in caplog.text and PW2 not in caplog.text
    folder = root / "lekora-backups" / "vault" / "default"
    assert (folder / "vault.json.enc.original").is_file()
    assert {stat.S_IMODE(p.stat().st_mode) for p in folder.iterdir()} == {0o600}
    assert PW.encode() not in (folder / "vault.json.enc.original").read_bytes()


@pytest.mark.parametrize("key", [SEED, f"otpauth://totp/x?secret={SEED}&digits=8&period=60&algorithm=SHA256"])
def test_a_verification_code_key_survives_a_change(vault, root, key):
    store = VaultStore(base_dir=root / "vault")
    store.add_item("login", "example.com", {"identifier_type": "username", "identifier": "dana", "password": PW,
                                            "otp_secret": key}, origin="https://example.com")
    before = store.resolve_secret(store.list_items()[0].id)["otp_secret"]
    entry = vault.list()["items"][0]
    vault.save(entry["refs"], "example.com", "dana", PW2, None, ["default", "scout"])
    for folder in (root / "vault", root / "profiles" / "scout" / "vault"):
        now = VaultStore(base_dir=folder)
        assert now.resolve_secret(now.list_items()[0].id) == {"password": PW2, "otp_secret": before}


def test_cards_are_named_and_can_be_removed(vault, root):
    VaultStore(base_dir=root / "vault").add_item(
        "payment", "Test card", {"card_number": "4242424242424242", "exp_month": "1", "exp_year": "2031", "cvc": "000"})
    [card] = vault.list()["items"]
    assert card["kind"] == "payment" and card["label"] == "Test card" and "4242" not in str(card)
    with pytest.raises(VaultProblem):
        vault.reveal(card["refs"])
    assert vault.remove(card["refs"]) == {"removed": 1} and vault.list()["items"] == []


def test_a_damaged_vault_is_named_and_left_alone(vault, root, caplog):
    vault.save(None, "example.com", "dana", PW, None, ["default", "scout"])
    broken = root / "profiles" / "scout" / "vault" / "vault.json.enc"
    broken.write_bytes(b"not a vault")
    got = vault.list()
    assert got["unreadable"] == ["scout"] and got["items"][0]["agents"] == ["default"]
    with pytest.raises(VaultProblem) as err:
        vault.save(None, "example.com", "dana", PW2, None, ["default", "scout"])
    assert err.value.code == "VAULT_FAILED" and broken.read_bytes() == b"not a vault"
    assert vault.reveal(got["items"][0]["refs"]) == {"password": PW, "differs": False}
    assert PW not in caplog.text and PW2 not in caplog.text


def add(folder, username="dana", password=PW, **secret):
    VaultStore(base_dir=folder).add_item("login", "example.com", {"identifier_type": "username", "identifier": username,
                                                                  "password": password, **secret},
                                         origin="https://example.com")


def held(folder):
    store = VaultStore(base_dir=folder)
    return {m.identifier: store.resolve_secret(m.id) for m in store.list_items()}


def test_the_newest_of_two_copies_counts_and_keeps_the_code_key(vault, root):
    add(root / "vault", otp_secret=SEED)
    add(root / "vault", password=PW2)
    entry = vault.list()["items"][0]
    assert vault.reveal(entry["refs"]) == {"password": PW2, "differs": False}
    vault.save(entry["refs"], "example.com", "dana", None, None, ["default"])
    assert len(VaultStore(base_dir=root / "vault").list_items()) == 1
    assert held(root / "vault") == {"dana": {"password": PW2, "otp_secret": SEED}}


def test_another_logins_address_is_refused_and_adding_again_keeps_its_key(vault, root):
    add(root / "vault", username="a")
    add(root / "vault", username="b", otp_secret=SEED)
    a = vault.list()["items"][0]
    with pytest.raises(VaultProblem) as err:
        vault.save(a["refs"], "example.com", "b", None, None, ["default"])
    assert err.value.code == "INVALID_REQUEST"
    vault.save(None, "example.com", "b", PW2, None, ["default"])
    assert held(root / "vault") == {"a": {"password": PW}, "b": {"password": PW2, "otp_secret": SEED}}


def test_removing_sweeps_copies_saved_since(vault, home, root):
    add(root / "vault")
    entry = vault.list()["items"][0]
    add(home("scout") / "vault")
    assert vault.remove(entry["refs"]) == {"removed": 2} and vault.list()["items"] == []
    assert not list((root / "lekora-backups" / "vault").rglob(".part-*"))


def test_an_unreadable_vault_doesnt_stop_removing_from_the_others(vault, home, root):
    add(root / "vault")
    add(home("scout") / "vault")
    entry = vault.list()["items"][0]
    (home("scout") / "vault" / "vault.json.enc").write_bytes(b"not a vault")
    with pytest.raises(VaultProblem) as err:
        vault.remove(entry["refs"])
    assert "may still be there" in err.value.reason and VaultStore(base_dir=root / "vault").list_items() == []


async def test_a_login_moves_to_its_sign_in_page_in_hermes_own_vault(vault, root):
    from lekora.login_page import Found
    from lekora.vault_checks import VaultChecks

    class Finder:
        async def check(self, website):
            return Found("subdomain", website, "https://accounts.example.com")

        def close(self):
            pass

    async def changed():
        pass
    checks = VaultChecks(vault, Finder(), changed)
    item = vault.save(None, "example.com", "dana@example.com", PW, None, ["default", "scout"])["item"]
    checks.saved(item)
    await asyncio.wait(list(checks._tasks))
    [moved] = vault.list()["items"]
    checks.annotate([moved])
    assert moved["website"] == "https://accounts.example.com" and moved["agents"] == ["default", "scout"]
    assert moved["check"] == {"status": "found", "entered": "https://example.com"}
    theirs = get_vault_store()
    [meta] = theirs.list_items()
    assert meta.origin == "https://accounts.example.com" and theirs.resolve_secret(meta.id) == {"password": PW}
    assert (root / "lekora-backups" / "vault" / "default" / "vault.json.enc.original").is_file()
