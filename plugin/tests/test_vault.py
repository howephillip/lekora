"""The Vault: each agent's saved logins (docs/vault.md, protocol.md §31). A pretend Hermes vault; every
login and password here is made up."""

import base64
import json
import logging
import stat
import uuid
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit

import pytest

from lekora.plugin import LekoraConfig, LekoraService
from lekora.vault import Vault, VaultProblem, identifier_type
from tests.test_gateway import env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain, hello_rev

PW, PW2 = "not-a-real-password-1", "not-a-real-password-2"


# ---- a pretend Hermes vault (also used by tools/demo_host.py) -----------------------------

class FakeStore:
    """Behaves like Hermes' VaultStore for what Lekora uses; "encrypted" is only base64 here."""

    def __init__(self, backend, folder):
        self.backend, self.folder, self.path = backend, Path(folder), Path(folder) / "vault.json.enc"

    def _read(self):
        if self.folder in self.backend.unreadable:
            raise RuntimeError(f"could not decrypt ({self.backend.leak})")
        return json.loads(base64.b64decode(self.path.read_bytes())) if self.path.exists() else []

    def _write(self, items):
        self.folder.mkdir(parents=True, exist_ok=True)
        self.path.write_bytes(base64.b64encode(json.dumps(items).encode()))

    def list_items(self):
        return [SimpleNamespace(**{k: v for k, v in r.items() if k != "secret"}) for r in self._read()]

    def add_item(self, kind, label, secret, origin=None):
        if self.folder in self.backend.refuses_adds:
            raise RuntimeError(f"disk full while writing {secret}")  # words that quote the secret
        secret = dict(secret)
        record = {"id": "vault_" + uuid.uuid4().hex[:12], "kind": kind, "label": label.strip(), "origin": origin,
                  "identifier": None, "identifier_type": None, "created_at": datetime.now(timezone.utc).isoformat()}
        assert record["label"], "label is required"
        if kind == "login":
            assert origin and secret["password"] and secret["identifier"]
            assert secret["identifier_type"] in ("email", "phone", "username")
            record["identifier_type"] = secret.pop("identifier_type")
            record["identifier"] = secret.pop("identifier").strip()
            otp = secret.get("otp_secret")
            if otp and otp.startswith("otpauth://"):
                q = {k: v[0] for k, v in parse_qs(urlsplit(otp).query).items()}
                secret["otp_secret"] = f"{q['secret']}|{q['digits']}|{q['period']}|{q['algorithm']}"
            elif otp and "|" in otp:
                raise ValueError("authenticator key must be a base32 secret or an otpauth:// URI")
        record["secret"] = secret
        self._write(self._read() + [record])
        self.backend.log.append(("add", self.folder.parent.name, record["id"]))
        return SimpleNamespace(**{k: v for k, v in record.items() if k != "secret"})

    def remove_item(self, item_id):
        if self.folder in self.backend.refuses_removes:
            raise RuntimeError("read-only")
        items = self._read()
        left = [r for r in items if r["id"] != item_id]
        if len(left) == len(items):
            return False
        self._write(left)
        self.backend.log.append(("remove", self.folder.parent.name, item_id))
        return True

    def resolve_secret(self, item_id):
        return next(dict(r["secret"]) for r in self._read() if r["id"] == item_id)


class FakeVault:
    def __init__(self):
        self.unreadable, self.refuses_adds, self.refuses_removes, self.log = set(), set(), set(), []
        self.leak = PW

    def open(self, folder):
        return FakeStore(self, folder)

    def normalize_origin(self, url):
        parts = urlsplit(url)
        if not parts.scheme or not parts.hostname:
            raise ValueError(f"could not parse origin from {url!r}")
        port = parts.port  # raises for a bad port, quoting it
        default = {"http": 80, "https": 443}.get(parts.scheme.lower())
        host = f"{parts.scheme.lower()}://{parts.hostname.lower()}"
        return host if port in (None, default) else f"{host}:{port}"


# ---- the fixtures ---------------------------------------------------------------------------

AGENTS = ["default", "scout", "juniper"]


@pytest.fixture
def root(tmp_path):
    return tmp_path / "hermes"


@pytest.fixture
def backend():
    return FakeVault()


@pytest.fixture
def home(root):
    return lambda pid: root if pid == "default" else root / "profiles" / pid


@pytest.fixture
def vault(backend, home, root):
    return Vault(profiles=lambda: AGENTS, home_of=home, backend=backend, backups=root / "lekora-backups" / "vault",
                 name_of=lambda pid: pid.capitalize())


def put(backend, home, pid, website="https://example.com", username="dana@example.com", password=PW,
        label="example.com", **secret):
    return backend.open(home(pid) / "vault").add_item(
        "login", label, {"identifier_type": "email", "identifier": username, "password": password, **secret},
        origin=website).id


def saved(backend, home, pid):
    """{(website, username): password} of an agent's vault."""
    store = backend.open(home(pid) / "vault")
    return {(m.origin, m.identifier): store.resolve_secret(m.id)["password"]
            for m in store.list_items() if m.kind == "login"}


def secrets_of(backend, home, pid):
    store = backend.open(home(pid) / "vault")
    return [store.resolve_secret(m.id) for m in store.list_items()]


def save(vault, *, refs=None, website="example.com", username="dana@example.com", password=None, label=None,
         agents=("default",)):
    return vault.save(refs, website, username, password, label, list(agents))["item"]


def refused(call, code):
    with pytest.raises(VaultProblem) as err:
        call()
    assert err.value.code == code, err.value.reason
    assert PW not in err.value.reason and PW2 not in err.value.reason
    assert err.value.__cause__ is None
    return err.value


# ---- reading --------------------------------------------------------------------------------

def test_the_same_website_and_username_is_one_entry_across_agents(vault, backend, home):
    a, b = put(backend, home, "default"), put(backend, home, "scout", password=PW2)
    put(backend, home, "scout", username="other")
    for pid in ("default", "juniper"):
        backend.open(home(pid) / "vault").add_item("payment", "Everyday card", {"card_number": "0000"})
    got = vault.list()
    assert got["unreadable"] == []
    assert [(e["kind"], e.get("username")) for e in got["items"]] == [
        ("login", "dana@example.com"), ("login", "other"), ("payment", None), ("payment", None)]
    first = got["items"][0]
    assert first == {"kind": "login", "label": "example.com", "website": "https://example.com",
                     "username": "dana@example.com", "agents": ["default", "scout"],
                     "refs": [{"profile_id": "default", "handle": a}, {"profile_id": "scout", "handle": b}]}
    card = got["items"][2]
    assert card["label"] == "Everyday card" and "website" not in card and len(card["refs"]) == 1
    assert PW not in json.dumps(got) and PW2 not in json.dumps(got)


def test_looking_creates_nothing(vault, root):
    assert vault.list() == {"items": [], "unreadable": []}
    assert not root.exists()


def test_a_vault_that_cant_be_read_is_named_not_fatal(vault, backend, home, caplog):
    put(backend, home, "default")
    put(backend, home, "scout")
    backend.unreadable.add(home("scout") / "vault")
    with caplog.at_level(logging.DEBUG):
        got = vault.list()
    assert got["unreadable"] == ["scout"] and got["items"][0]["agents"] == ["default"]
    assert "RuntimeError" in caplog.text and PW not in caplog.text


def test_reveal_shows_the_first_and_says_when_they_differ(vault, backend, home):
    a = {"profile_id": "default", "handle": put(backend, home, "default")}
    b = {"profile_id": "scout", "handle": put(backend, home, "scout", password=PW2)}
    assert vault.reveal([a]) == {"password": PW, "differs": False}
    assert vault.reveal([a, b]) == {"password": PW, "differs": True}
    assert vault.reveal([b, a]) == {"password": PW2, "differs": True}


def test_reveal_refusals(vault, backend, home):
    handle = put(backend, home, "default")
    card = backend.open(home("default") / "vault").add_item("payment", "Card", {"card_number": "0000"}).id
    refused(lambda: vault.reveal([]), "INVALID_REQUEST")
    refused(lambda: vault.reveal("x"), "INVALID_REQUEST")
    refused(lambda: vault.reveal([{"profile_id": "default"}]), "INVALID_REQUEST")
    refused(lambda: vault.reveal([{"profile_id": "nobody", "handle": handle}]), "UNKNOWN_PROFILE")
    refused(lambda: vault.reveal([{"profile_id": "default", "handle": "vault_gone"}]), "NOT_FOUND")
    refused(lambda: vault.reveal([{"profile_id": "scout", "handle": handle}]), "NOT_FOUND")
    refused(lambda: vault.reveal([{"profile_id": "default", "handle": card}]), "INVALID_REQUEST")


# ---- saving -----------------------------------------------------------------------------------

def test_adding_a_login_for_two_agents(vault, backend, home):
    item = save(vault, website=" Example.COM:443/login?next=1 ", username=" dana@example.com ", password=" spaced ",
                agents=["default", "scout", "default"])
    assert item["website"] == "https://example.com" and item["agents"] == ["default", "scout"]
    assert item["label"] == "example.com" and item["username"] == "dana@example.com"
    assert saved(backend, home, "scout") == {("https://example.com", "dana@example.com"): " spaced "}
    assert saved(backend, home, "juniper") == {}


@pytest.mark.parametrize("username,kind", [("a@b.example", "email"), ("+15550100", "phone"), ("5550100", "phone"),
                                           ("dana", "username"), ("+", "username")])
def test_hermes_rule_for_the_kind_of_username(username, kind):
    assert identifier_type(username) == kind


@pytest.mark.parametrize("change", [
    {"website": ""}, {"website": None}, {"website": "not a website"}, {"website": "ftp://example.com"},
    {"website": "https://"}, {"website": f"https://dana:{PW}@example.com:abc"}, {"username": " "},
    {"username": None}, {"username": "u" * 500}, {"password": ""}, {"password": None}, {"password": 7},
    {"password": "p" * 9000}, {"password": "\ud800"}, {"agents": []}, {"agents": None}, {"label": 5}])
def test_what_cant_be_saved(vault, backend, change, root):
    args = {"refs": None, "website": "example.com", "username": "dana", "password": PW, "label": None,
            "agents": ["default"], **change}
    refused(lambda: vault.save(**args), "INVALID_REQUEST")
    assert backend.log == [] and not root.exists()


def test_saving_for_an_unknown_agent_writes_nothing(vault, backend):
    refused(lambda: save(vault, password=PW, agents=["default", "nobody"]), "UNKNOWN_PROFILE")
    assert backend.log == []


def test_a_new_password_is_added_before_the_old_one_goes(vault, backend, home):
    item = save(vault, password=PW)
    backend.log.clear()
    changed = save(vault, refs=item["refs"], password=PW2)
    assert [step[0] for step in backend.log] == ["add", "remove"]
    assert saved(backend, home, "default") == {("https://example.com", "dana@example.com"): PW2}
    assert changed["refs"] != item["refs"] and len(changed["refs"]) == 1


def test_who_can_use_it(vault, backend, home):
    item = save(vault, password=PW, agents=["default", "scout"])
    backend.log.clear()
    changed = save(vault, refs=item["refs"], agents=["scout", "juniper"])  # no password: kept
    assert changed["agents"] == ["scout", "juniper"]
    assert saved(backend, home, "default") == {}
    assert saved(backend, home, "juniper") == {("https://example.com", "dana@example.com"): PW}
    # Scout's copy was already right, so it wasn't rewritten.
    assert [(s[0], s[1]) for s in backend.log] == [("add", "juniper"), ("remove", "hermes")]
    assert changed["refs"][0] == item["refs"][1]


def test_saving_the_same_again_writes_nothing(vault, backend, root):
    item = save(vault, password=PW)
    backend.log.clear()
    assert save(vault, refs=item["refs"]) == item
    assert save(vault, password=PW) == item
    assert backend.log == [] and not (root / "lekora-backups").exists()


def test_each_agent_keeps_its_own_password_when_none_is_sent(vault, backend, home):
    put(backend, home, "default")
    put(backend, home, "scout", password=PW2)
    entry = vault.list()["items"][0]
    changed = save(vault, refs=entry["refs"], website="other.example", agents=["default", "scout", "juniper"])
    assert changed["website"] == "https://other.example" and changed["label"] == "other.example"
    key = ("https://other.example", "dana@example.com")
    assert saved(backend, home, "default") == {key: PW}
    assert saved(backend, home, "scout") == {key: PW2}
    assert saved(backend, home, "juniper") == {key: PW}, "a new agent gets the one the app shows"


def test_a_name_someone_chose_stays(vault, backend, home):
    put(backend, home, "default", label="Work account")
    entry = vault.list()["items"][0]
    assert save(vault, refs=entry["refs"], website="other.example")["label"] == "Work account"
    entry = vault.list()["items"][0]
    assert save(vault, refs=entry["refs"], website="other.example", label="Renamed")["label"] == "Renamed"


def test_a_verification_code_key_is_kept(vault, backend, home):
    put(backend, home, "default", otp_secret="JBSWY3DPEHPK3PXP")
    put(backend, home, "scout", username="other", otp_secret="otpauth://totp/x?secret=JBSWY3DP&digits=8&period=60&algorithm=SHA256")
    entries = vault.list()["items"]
    save(vault, refs=entries[0]["refs"], password=PW2, agents=["default", "juniper"])
    save(vault, refs=entries[1]["refs"], username="other", password=PW2, agents=["scout"])
    assert secrets_of(backend, home, "default") == [{"password": PW2, "otp_secret": "JBSWY3DPEHPK3PXP"}]
    assert secrets_of(backend, home, "juniper") == [{"password": PW2, "otp_secret": "JBSWY3DPEHPK3PXP"}]
    assert secrets_of(backend, home, "scout") == [{"password": PW2, "otp_secret": "JBSWY3DP|8|60|SHA256"}]


def test_adding_one_thats_already_there_replaces_it_and_leaves_other_agents(vault, backend, home):
    put(backend, home, "default")
    put(backend, home, "default")  # twice in one vault
    put(backend, home, "scout")
    item = save(vault, password=PW2, agents=["default"])
    assert len(secrets_of(backend, home, "default")) == 1
    assert saved(backend, home, "scout") == {("https://example.com", "dana@example.com"): PW}
    assert item["agents"] == ["default", "scout"]


def test_changing_takes_every_copy_even_one_the_phone_missed(vault, backend, home):
    put(backend, home, "default")
    entry = vault.list()["items"][0]
    put(backend, home, "scout")  # saved after the phone looked
    save(vault, refs=entry["refs"], password=PW2)
    assert saved(backend, home, "scout") == {}


def test_a_stale_or_odd_entry_changes_nothing(vault, backend, home):
    item = save(vault, password=PW)
    card = backend.open(home("default") / "vault").add_item("payment", "Card", {"card_number": "0000"}).id
    backend.log.clear()
    refused(lambda: save(vault, refs=[{"profile_id": "default", "handle": "vault_gone"}]), "NOT_FOUND")
    refused(lambda: save(vault, refs=item["refs"] + [{"profile_id": "scout", "handle": "vault_gone"}]), "NOT_FOUND")
    refused(lambda: save(vault, refs=[{"profile_id": "default", "handle": card}], password=PW2), "INVALID_REQUEST")
    assert backend.log == []


def test_a_failed_add_takes_back_the_others_and_loses_nothing(vault, backend, home, caplog):
    item = save(vault, password=PW, agents=["default", "scout"])
    backend.refuses_adds.add(home("scout") / "vault")
    with caplog.at_level(logging.DEBUG):
        err = refused(lambda: save(vault, refs=item["refs"], password=PW2, agents=["default", "scout"]), "VAULT_FAILED")
    assert "Scout" in err.reason
    key = ("https://example.com", "dana@example.com")
    assert saved(backend, home, "default") == {key: PW} and saved(backend, home, "scout") == {key: PW}
    assert len(secrets_of(backend, home, "default")) == 1
    assert "RuntimeError" in caplog.text and PW2 not in caplog.text and PW not in caplog.text


def test_an_old_copy_that_wont_go_is_said(vault, backend, home):
    item = save(vault, password=PW)
    backend.refuses_removes.add(home("default") / "vault")
    refused(lambda: save(vault, refs=item["refs"], password=PW2), "VAULT_FAILED")
    assert sorted(s["password"] for s in secrets_of(backend, home, "default")) == [PW, PW2]


def test_an_unreadable_vault_stops_a_change(vault, backend, home):
    item = save(vault, password=PW)
    put(backend, home, "scout", username="other")
    backend.unreadable.add(home("scout") / "vault")
    backend.log.clear()
    refused(lambda: save(vault, password=PW2, agents=["default", "scout"]), "VAULT_FAILED")
    assert backend.log == []
    save(vault, refs=item["refs"], password=PW2)  # one that doesn't involve that agent still works


# ---- two copies, another login's address, an unreadable vault ------------------------------

def test_an_agents_newest_copy_is_the_one_that_counts(vault, backend, home):
    put(backend, home, "default")
    put(backend, home, "default", password=PW2)  # saved again by the agent: Hermes appends
    entry = vault.list()["items"][0]
    assert vault.reveal(entry["refs"]) == {"password": PW2, "differs": False}
    assert vault.reveal(entry["refs"][::-1]) == {"password": PW2, "differs": False}
    changed = save(vault, refs=entry["refs"], agents=["default", "scout"])
    key = ("https://example.com", "dana@example.com")
    assert saved(backend, home, "default") == {key: PW2} and saved(backend, home, "scout") == {key: PW2}
    assert len(secrets_of(backend, home, "default")) == 1 and len(changed["refs"]) == 2


def test_a_code_key_only_an_older_copy_has_is_kept(vault, backend, home):
    put(backend, home, "default", otp_secret="JBSWY3DPEHPK3PXP")
    put(backend, home, "default", password=PW2)
    save(vault, refs=vault.list()["items"][0]["refs"])
    assert secrets_of(backend, home, "default") == [{"password": PW2, "otp_secret": "JBSWY3DPEHPK3PXP"}]


@pytest.mark.parametrize("holder", ["default", "juniper"])
def test_a_login_cant_be_changed_into_one_already_saved(vault, backend, home, holder):
    put(backend, home, "default", username="a@example.com")
    put(backend, home, holder, username="b@example.com", password=PW2, otp_secret="JBSWY3DPEHPK3PXP")
    a = vault.list()["items"][0]
    backend.log.clear()
    err = refused(lambda: save(vault, refs=a["refs"], username="b@example.com"), "INVALID_REQUEST")
    assert err.reason == "That login is already saved. Change or remove that one instead."
    assert backend.log == [] and len(vault.list()["items"]) == 2


def test_adding_one_again_keeps_its_code_key(vault, backend, home):
    put(backend, home, "default", otp_secret="JBSWY3DPEHPK3PXP")
    save(vault, password=PW2, agents=["default", "scout"])
    for pid in ("default", "scout"):
        assert secrets_of(backend, home, pid) == [{"password": PW2, "otp_secret": "JBSWY3DPEHPK3PXP"}]


def test_removing_takes_every_copy_even_one_the_phone_missed(vault, backend, home):
    put(backend, home, "default")
    entry = vault.list()["items"][0]
    put(backend, home, "default", password=PW2)
    put(backend, home, "scout")
    put(backend, home, "scout", username="other")
    assert vault.remove(entry["refs"]) == {"removed": 3}
    assert [(e["username"], e["agents"]) for e in vault.list()["items"]] == [("other", ["scout"])]


def test_an_unreadable_vault_doesnt_stop_the_others_and_nothing_false_is_said(vault, backend, home):
    item = save(vault, password=PW, agents=["default", "scout"])
    backend.unreadable.add(home("scout") / "vault")
    err = refused(lambda: save(vault, refs=item["refs"], password=PW2), "VAULT_FAILED")
    assert err.reason.startswith("Saved, but Scout's vault") and "Nothing was changed" not in err.reason
    assert saved(backend, home, "default") == {("https://example.com", "dana@example.com"): PW2}
    entry = vault.list()["items"][0]
    refs = entry["refs"] + [item["refs"][1]]
    err = refused(lambda: vault.remove(refs), "VAULT_FAILED")
    assert "Scout" in err.reason and "may still be there" in err.reason
    assert saved(backend, home, "default") == {}
    err = refused(lambda: vault.remove([item["refs"][1]]), "VAULT_FAILED")
    assert err.reason.endswith("Nothing was changed.")
    backend.unreadable.clear()
    assert saved(backend, home, "scout") == {("https://example.com", "dana@example.com"): PW}
    assert vault.list()["items"][0]["agents"] == ["scout"]


def test_an_add_that_cant_be_taken_back_is_said(vault, backend, home):
    item = save(vault, password=PW)
    backend.refuses_adds.add(home("juniper") / "vault")
    backend.refuses_removes.update({home("default") / "vault", home("scout") / "vault"})
    err = refused(lambda: save(vault, refs=item["refs"], password=PW2, agents=["default", "scout", "juniper"]),
                  "VAULT_FAILED")
    assert "Nothing was changed" not in err.reason and "Couldn't save to Juniper's vault." in err.reason
    assert "Default may now have both the old login and the new one." in err.reason
    assert "Scout may now have the new login." in err.reason
    assert sorted(x["password"] for x in secrets_of(backend, home, "default")) == [PW, PW2]


# ---- removing and backups -------------------------------------------------------------------

def test_removing(vault, backend, home):
    item = save(vault, password=PW, agents=["default", "scout"])
    card = backend.open(home("juniper") / "vault").add_item("payment", "Card", {"card_number": "0000"}).id
    assert vault.remove(item["refs"]) == {"removed": 2}
    assert vault.remove([{"profile_id": "juniper", "handle": card}]) == {"removed": 1}
    assert vault.list()["items"] == []
    refused(lambda: vault.remove(item["refs"]), "NOT_FOUND")
    refused(lambda: vault.remove([]), "INVALID_REQUEST")
    refused(lambda: vault.remove([{"profile_id": "nobody", "handle": "x"}]), "UNKNOWN_PROFILE")


def test_the_vault_file_is_copied_before_a_change_and_only_so_many_kept(vault, backend, home, root):
    folder = root / "lekora-backups" / "vault" / "default"
    save(vault, password=PW)
    assert not folder.exists(), "there was nothing to copy yet"
    before = (home("default") / "vault" / "vault.json.enc").read_bytes()
    for i in range(14):
        entry = vault.list()["items"][0]
        save(vault, refs=entry["refs"], password=f"{PW}-{i}")
    assert (folder / "vault.json.enc.original").read_bytes() == before
    copies = sorted(folder.glob("vault.json.enc.2*"))
    assert len(copies) == 10
    assert {stat.S_IMODE(p.stat().st_mode) for p in folder.iterdir()} == {0o600}


def test_a_backup_is_whole_or_not_there(vault, backend, home, root, monkeypatch):
    item = save(vault, password=PW)
    before = (home("default") / "vault" / "vault.json.enc").read_bytes()
    backend.log.clear()

    def stopped(fd):
        raise OSError("stopped part way")
    monkeypatch.setattr("lekora.vault.os.fsync", stopped)
    refused(lambda: save(vault, refs=item["refs"], password=PW2), "VAULT_FAILED")
    folder = root / "lekora-backups" / "vault" / "default"
    assert list(folder.iterdir()) == [] and backend.log == []
    monkeypatch.undo()
    save(vault, refs=item["refs"], password=PW2)
    assert (folder / "vault.json.enc.original").read_bytes() == before
    assert not list(folder.glob(".part-*"))


def test_no_backup_no_change(vault, backend, home, root):
    item = save(vault, password=PW)
    (root / "lekora-backups").write_text("in the way")
    backend.log.clear()
    refused(lambda: save(vault, refs=item["refs"], password=PW2), "VAULT_FAILED")
    refused(lambda: vault.remove(item["refs"]), "VAULT_FAILED")
    assert backend.log == []


def test_nothing_logged_has_a_password(vault, backend, caplog):
    with caplog.at_level(logging.DEBUG):
        item = save(vault, password=PW, agents=["default", "scout"])
        vault.reveal(item["refs"])
        changed = save(vault, refs=item["refs"], password=PW2)
        vault.remove(changed["refs"])
    assert "Lekora" in caplog.text and PW not in caplog.text and PW2 not in caplog.text


# ---- over the phone's connection --------------------------------------------------------------

async def phone(gw, store):
    device_id, tok = store.register_device("iPhone")
    ws = await hello_rev(gw, store, device_id, tok, since_rev=store.current_rev())
    ack = await recv(ws)
    return ws, ack


async def ask(store, ws, type_, data, msg_id):
    await ws.send(env(store, type_, data, msg_id=msg_id))
    return [m for m in await drain(ws) if m.get("id") == msg_id][0]


@pytest.fixture
def agents(home, backend, root):
    """The vault behind the test gateway's own agents."""
    def make(gw):
        ids = lambda: [p["profile_id"] for p in gw._profiles()]  # noqa: E731
        return Vault(profiles=ids, home_of=home, backend=backend, backups=root / "lekora-backups" / "vault")
    return make


async def test_the_phone_adds_shows_and_removes(gw, store, agents, db_path, caplog):
    gw.vault = agents(gw)
    pid = gw._profiles()[0]["profile_id"]
    with caplog.at_level(logging.DEBUG):
        ws, ack = await phone(gw, store)
        assert ack["data"]["vault"] is True
        got = await ask(store, ws, "vault.save", {"website": "example.com", "username": "dana", "password": PW,
                                                  "agents": [pid]}, "v1")
        assert got["type"] == "vault.save.result" and "profile_id" not in got
        item = got["data"]["item"]
        got = await ask(store, ws, "vault.list", {}, "v2")
        assert got["type"] == "vault.list.result" and got["data"] == {"items": [item], "unreadable": []}
        got = await ask(store, ws, "vault.reveal", {"refs": item["refs"]}, "v3")
        assert got["data"] == {"password": PW, "differs": False}
        got = await ask(store, ws, "vault.remove", {"refs": item["refs"]}, "v4")
        assert got["type"] == "vault.remove.result" and got["data"] == {"removed": 1}
        got = await ask(store, ws, "vault.remove", {"refs": item["refs"]}, "v5")
        assert got["type"] == "error" and got["data"]["code"] == "NOT_FOUND"
    assert PW not in caplog.text
    for path in db_path.parent.glob(db_path.name + "*"):  # nothing of it in Lekora's own store
        assert PW.encode() not in path.read_bytes() and b"dana" not in path.read_bytes(), path


async def test_a_failure_says_nothing_secret_and_keeps_the_connection(gw, store, agents, caplog):
    gw.vault = agents(gw)

    def broken(*a):
        raise RuntimeError(f"something about {PW}")
    gw.vault.list = broken
    with caplog.at_level(logging.DEBUG):
        ws, _ = await phone(gw, store)
        got = await ask(store, ws, "vault.list", {}, "v1")
        assert got["data"]["code"] == "VAULT_FAILED" and PW not in json.dumps(got)
        assert (await ask(store, ws, "vault.reveal", {}, "v2"))["data"]["code"] == "INVALID_REQUEST"
    assert "RuntimeError" in caplog.text and PW not in caplog.text


async def test_the_service_offers_it_when_hermes_has_one(tmp_path, backend, fake_hermes_root):
    class Bridge:
        async def deliver_to_agent(self, *a, **k):
            pass
    cfg = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1")
    svc = LekoraService(Bridge(), cfg, hermes_version="0.22.5", hermes_vault=backend)
    await svc.start()
    try:
        item = save(svc.gateway.vault, password=PW)
        assert item["agents"] == ["default"]
        assert (fake_hermes_root / "vault" / "vault.json.enc").is_file()  # in that agent's own folder
        entry = svc.gateway.vault.list()["items"]
        save(svc.gateway.vault, refs=entry[0]["refs"], password=PW2)
        assert (fake_hermes_root / "lekora-backups" / "vault" / "default" / "vault.json.enc.original").is_file()
    finally:
        await svc.stop()


async def test_without_a_vault(gw, store):
    ws, ack = await phone(gw, store)
    assert "vault" not in ack["data"]
    got = await ask(store, ws, "vault.list", {}, "v1")
    assert got["type"] == "error" and got["data"]["code"] == "VAULT_UNAVAILABLE"
