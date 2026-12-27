"""Every saved login's sign-in page is looked up (docs/vault.md, protocol.md §31). A pretend finder and a pretend
Hermes vault; every login and password here is made up."""

import asyncio
import json
import logging
import threading

import pytest

from lekora.login_page import Found
from lekora.plugin import LekoraConfig, LekoraService
from lekora.vault_checks import VaultChecks, _Marks
from tests.test_gateway import env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain
from tests.test_vault import (AGENTS, PW, PW2, agents, ask, backend, home, phone, put, root, save,  # noqa: F401
                              saved, secrets_of, vault)

GOOGLE, ACCOUNTS = "https://google.com", "https://accounts.google.com"
DANA = "dana@example.com"


def answer(website, found, outcome="subdomain"):
    return Found(outcome, website, found, True)


MOVE = {GOOGLE: answer(GOOGLE, ACCOUNTS), ACCOUNTS: answer(ACCOUNTS, ACCOUNTS, "same_site")}


class FakeChecker:
    """``answers``: website -> Found. ``hold`` a website to keep it being looked at."""

    def __init__(self, answers=None):
        self.answers, self.asked, self.gates, self.closed = dict(answers or {}), [], {}, False

    def hold(self, website):
        self.gates[website] = asyncio.Event()
        return self.gates[website]

    async def check(self, website):
        self.asked.append(website)
        if website in self.gates:
            await self.gates[website].wait()
        return self.answers.get(website) or Found("not_found", website, why="no_sign_in")

    def close(self):
        self.closed = True


class Memory:
    """As Lekora's store keeps it."""

    def __init__(self):
        self.text = "null"

    def load(self):
        return json.loads(self.text)

    def save(self, marks):
        self.text = json.dumps(marks)


class Rig:
    def __init__(self, vault, answers=None, memory=None):
        self.vault, self.checker, self.changes = vault, FakeChecker(answers), 0
        self.memory = memory or Memory()
        self.checks = VaultChecks(vault, self.checker, self.changed, self.memory)

    async def changed(self):
        self.changes += 1

    async def save(self, *, refs=None, website="example.com", username=DANA, password=None, agents=("default",)):
        return (await self.checks.save(refs, website, username, password, None, list(agents)))["item"]

    async def settle(self):
        for _ in range(5):
            if self.checks._tasks:
                await asyncio.wait(list(self.checks._tasks), timeout=0.5)

    def list(self):
        items = self.vault.list()["items"]
        self.checks.annotate(items)
        return items

    def one(self):
        [item] = self.list()
        return item


async def test_a_login_moves_to_its_sign_in_page_backed_up_first(vault, backend, home, root, caplog):
    rig = Rig(vault, MOVE)
    with caplog.at_level(logging.DEBUG):
        item = await rig.save(website="google.com", password=PW, agents=("default", "scout"))
        assert item["check"] == {"status": "checking"}
        await rig.settle()
    moved = rig.one()
    assert moved["website"] == ACCOUNTS and moved["agents"] == ["default", "scout"]
    assert moved["check"] == {"status": "found", "entered": GOOGLE} and rig.changes == 1
    assert moved["label"] == "accounts.google.com"
    for pid in ("default", "scout"):
        assert saved(backend, home, pid) == {(ACCOUNTS, DANA): PW}
    assert (root / "lekora-backups" / "vault" / "scout" / "vault.json.enc.original").is_file()
    assert rig.checker.asked == [GOOGLE]  # the website and nothing else
    assert PW not in caplog.text


async def test_each_agent_keeps_its_own_password_when_moved(vault, backend, home):
    put(backend, home, "default", website=GOOGLE)
    put(backend, home, "scout", website=GOOGLE, password=PW2)
    rig = Rig(vault, MOVE)
    await rig.save(refs=rig.one()["refs"], website=GOOGLE, agents=("default", "scout"))
    await rig.settle()
    assert saved(backend, home, "default") == {(ACCOUNTS, DANA): PW}
    assert saved(backend, home, "scout") == {(ACCOUNTS, DANA): PW2}


@pytest.mark.parametrize("found, check", [
    (answer("https://example.com", "https://example.com", "same_site"), {"status": "confirmed"}),
    (Found("not_found", "https://example.com", why="no_sign_in"), {"status": "not_found"}),
    (answer("https://example.com", "https://sso.other.com", "elsewhere"),
     {"status": "ask", "website": "https://sso.other.com"}),
])
async def test_what_is_only_said_moves_nothing(vault, backend, found, check):
    rig = Rig(vault, {"https://example.com": found})
    await rig.save(password=PW)
    before = list(backend.log)
    await rig.settle()
    assert rig.one()["check"] == check and rig.one()["website"] == "https://example.com"
    assert backend.log == before


async def test_taking_a_suggestion_is_checked_again_and_stays(vault, backend, home):
    other = "https://sso.other.com"
    rig = Rig(vault, {"https://example.com": answer("https://example.com", other, "elsewhere"),
                      # Asked again, its front page would point somewhere else again.
                      other: answer(other, "https://login.third.com", "elsewhere")})
    await rig.save(password=PW)
    await rig.settle()
    taken = await rig.save(refs=rig.one()["refs"], website=other)
    assert taken["check"] == {"status": "checking"}
    await rig.settle()
    assert rig.one()["check"] == {"status": "confirmed"} and saved(backend, home, "default") == {(other, DANA): PW}
    assert rig.checker.asked == ["https://example.com", other]
    await rig.save(refs=rig.one()["refs"], website=other, password=PW2)  # a later change: checked, still not moved
    await rig.settle()
    assert rig.one()["check"] == {"status": "confirmed"}


async def test_the_exact_page_typed_is_what_is_looked_at(vault, backend):
    page = "https://example.com/portal/login"
    rig = Rig(vault, {page: Found("same_site", "https://example.com", "https://example.com", True, page=page)})
    await rig.save(website=page, password=PW)
    await rig.settle()
    assert rig.checker.asked == [page] and rig.one()["check"] == {"status": "confirmed"}
    await rig.save(refs=rig.one()["refs"], website="https://example.com", password=PW2)  # a later change sends the website
    await rig.settle()
    assert rig.checker.asked == [page, page]


async def test_a_suggestion_taken_is_looked_at_where_it_was_seen(vault):
    page = "https://login.other.com/oauth/authorize?client=1"
    rig = Rig(vault, {"https://example.com": Found("elsewhere", "https://example.com", "https://login.other.com",
                                                   page=page)})
    await rig.save(password=PW)
    await rig.settle()
    await rig.save(refs=rig.one()["refs"], website="https://login.other.com")
    await rig.settle()
    assert rig.checker.asked == ["https://example.com", page]


async def test_a_different_login_already_there_is_not_overwritten(vault, backend, home):
    put(backend, home, "scout", website=ACCOUNTS, password=PW2)
    rig = Rig(vault, MOVE)
    await rig.save(website="google.com", password=PW)
    await rig.settle()
    assert saved(backend, home, "default") == {(GOOGLE, DANA): PW}
    assert saved(backend, home, "scout") == {(ACCOUNTS, DANA): PW2}
    mine = next(i for i in rig.list() if i["website"] == GOOGLE)
    assert mine["check"] == {"status": "ask", "website": ACCOUNTS}


async def test_a_login_changed_meanwhile_is_not_moved(vault, backend, home):
    rig = Rig(vault, MOVE)
    gate = rig.checker.hold(GOOGLE)
    item = await rig.save(website="google.com", password=PW)
    save(vault, refs=item["refs"], website="google.com", password=PW2)  # not through Lekora's phone
    gate.set()
    await rig.settle()
    assert saved(backend, home, "default") == {(GOOGLE, DANA): PW2}
    assert "check" not in rig.one() and rig.changes == 1


async def test_a_login_removed_meanwhile_stays_removed(vault, backend, home):
    rig = Rig(vault, MOVE)
    gate = rig.checker.hold(GOOGLE)
    item = await rig.save(website="google.com", password=PW)
    vault.remove(item["refs"])
    gate.set()
    await rig.settle()
    assert rig.list() == [] and saved(backend, home, "default") == {}


async def test_a_later_save_takes_the_earlier_checks_place(vault, backend, home):
    rig = Rig(vault, MOVE)
    gate = rig.checker.hold(GOOGLE)
    item = await rig.save(website="google.com", password=PW)
    await rig.save(refs=item["refs"], website="example.org")
    await asyncio.sleep(0)
    gate.set()
    await rig.settle()
    assert saved(backend, home, "default") == {("https://example.org", DANA): PW}
    assert rig.one()["check"] == {"status": "not_found"}


async def test_nothing_is_claimed_when_nothing_could_look(vault):
    rig = Rig(vault, {"https://example.com": Found("not_found", "https://example.com", why="no_browser")})
    await rig.save(password=PW)
    await rig.settle()
    assert "check" not in rig.one() and rig.changes == 1


async def test_a_login_removed_and_added_again_elsewhere_has_no_old_check(vault):
    rig = Rig(vault)
    item = await rig.save(password=PW)
    await rig.settle()
    vault.remove(item["refs"])
    save(vault, password=PW)  # as the chat card would: no check
    assert "check" not in rig.one()


async def test_a_finder_that_fails_says_nothing_secret(vault, caplog):
    rig = Rig(vault)

    async def broken(website):
        raise RuntimeError(f"about {PW}")
    rig.checker.check = broken
    with caplog.at_level(logging.DEBUG):
        await rig.save(password=PW)
        await rig.settle()
    assert "check" not in rig.one() and "RuntimeError" in caplog.text and PW not in caplog.text


async def test_closing_stops_the_checks(vault):
    rig = Rig(vault)
    rig.checker.hold("https://example.com")
    await rig.save(password=PW)
    await asyncio.sleep(0)
    rig.checks.close()
    await rig.settle()
    assert rig.checker.closed and not rig.checks._tasks


# ---- a move can be corrected -----------------------------------------------------------

async def moved_login(vault, answers=MOVE, memory=None):
    rig = Rig(vault, answers, memory)
    await rig.save(website="google.com", password=PW)
    await rig.settle()
    assert rig.one()["website"] == ACCOUNTS
    return rig


async def test_putting_a_moved_login_back_sticks(vault, backend, home):
    rig = await moved_login(vault)
    await rig.save(refs=rig.one()["refs"], website="google.com")
    await rig.settle()
    assert saved(backend, home, "default") == {(GOOGLE, DANA): PW}
    assert rig.one()["check"] == {"status": "ask", "website": ACCOUNTS}  # offered, not done
    await rig.save(refs=rig.one()["refs"], website="google.com", password=PW2)  # a new password later
    await rig.settle()
    assert saved(backend, home, "default") == {(GOOGLE, DANA): PW2}
    again = Rig(vault, MOVE, rig.memory)  # also after a restart
    await again.save(refs=again.one()["refs"], website="google.com")
    await again.settle()
    assert saved(backend, home, "default") == {(GOOGLE, DANA): PW2}
    assert DANA not in rig.memory.text and "google" not in rig.memory.text  # hashes only


async def test_correcting_a_moved_login_to_another_address_sticks_too(vault, backend, home):
    other = "https://signin.google.com"
    rig = await moved_login(vault, {**MOVE, other: Found("subdomain", other, ACCOUNTS)})
    await rig.save(refs=rig.one()["refs"], website=other)
    await rig.settle()
    assert saved(backend, home, "default") == {(other, DANA): PW}
    assert rig.one()["check"] == {"status": "ask", "website": ACCOUNTS}


async def test_adding_it_again_under_what_was_typed_updates_the_moved_login(vault, backend, home):
    rig = await moved_login(vault)
    for memory in (rig.memory, rig.memory):  # before and after a restart
        again = Rig(vault, MOVE, memory)
        item = await again.save(website="google.com", password=PW2)
        assert item["website"] == ACCOUNTS
        await again.settle()
        assert saved(backend, home, "default") == {(ACCOUNTS, DANA): PW2}  # no old password left where it's filled
        assert again.one()["check"] == {"status": "found", "entered": GOOGLE}


async def test_another_username_or_one_removed_and_added_again_is_its_own(vault, backend, home):
    rig = await moved_login(vault)
    await rig.save(website="google.com", username="other", password=PW2)
    await rig.settle()
    assert saved(backend, home, "default") == {(ACCOUNTS, DANA): PW, (ACCOUNTS, "other"): PW2}
    item = next(i for i in rig.list() if i["username"] == DANA)
    await rig.checks.remove(item["refs"])
    put(backend, home, "default", website=ACCOUNTS)  # as the chat card would
    assert _Marks.of(GOOGLE, DANA) not in rig.memory.load()["moved"]  # forgotten with the login
    await rig.save(website="google.com", password=PW2)
    await rig.settle()
    # A new login, not a change to the one the chat card saved: that one keeps its password.
    assert saved(backend, home, "default")[(ACCOUNTS, DANA)] == PW
    assert next(i for i in rig.list() if i["website"] == GOOGLE)["check"] == {"status": "ask", "website": ACCOUNTS}


async def test_a_remove_sent_before_the_move_was_seen_still_removes_it(vault, backend, home):
    rig = Rig(vault, MOVE)
    old = (await rig.save(website="google.com", password=PW))["refs"]
    await rig.settle()
    assert await rig.checks.remove(old) == {"removed": 1}
    assert saved(backend, home, "default") == {} and rig.list() == []


async def test_a_remove_arriving_while_it_moves_removes_it(vault, backend, home):
    rig = Rig(vault, MOVE)
    item = await rig.save(website="google.com", password=PW)
    started, go = threading.Event(), threading.Event()
    add = vault._add_all

    def slow(*args, **kw):
        started.set()
        go.wait(5)
        return add(*args, **kw)
    vault._add_all = slow
    assert await asyncio.to_thread(started.wait, 5)
    removing = asyncio.create_task(rig.checks.remove(item["refs"]))
    await asyncio.sleep(0.05)
    go.set()
    assert await removing == {"removed": 1}
    await rig.settle()
    assert saved(backend, home, "default") == {}


async def test_a_move_never_gives_one_agent_anothers_password_or_code_key(vault, backend, home):
    put(backend, home, "default", website=GOOGLE, otp_secret="JBSWY3DPEHPK3PXP")
    put(backend, home, "scout", website=GOOGLE, password=PW2)
    put(backend, home, "juniper", website=GOOGLE, otp_secret="KRSXG5CTMVRXEZLU")
    item = vault.list()["items"][0]
    moved = vault.move(GOOGLE, DANA, item["refs"], ACCOUNTS)
    assert moved["website"] == ACCOUNTS
    got = {pid: secrets_of(backend, home, pid) for pid in AGENTS}
    assert got["scout"] == [{"password": PW2}]
    assert got["default"][0]["password"] == PW and got["default"][0]["otp_secret"].startswith("JBSWY3DP")
    assert got["juniper"][0]["otp_secret"].startswith("KRSXG5CT")


async def test_using_a_suggested_address_never_copies_one_agents_code_key_to_another(vault, backend, home):
    put(backend, home, "default", website=GOOGLE, otp_secret="JBSWY3DPEHPK3PXP")
    put(backend, home, "scout", website=GOOGLE, password=PW2)
    rig = Rig(vault)
    item = rig.list()[0]
    # "Use this address": an ordinary save with only the website changed, here also given to a third agent.
    await rig.save(refs=item["refs"], website=ACCOUNTS, agents=("default", "scout", "juniper"))
    got = {pid: secrets_of(backend, home, pid) for pid in AGENTS}
    assert got["scout"] == [{"password": PW2}]
    assert got["default"][0]["otp_secret"].startswith("JBSWY3DP")
    assert got["juniper"][0]["otp_secret"].startswith("JBSWY3DP")  # new to the login: given it whole


# ---- lookalikes, and what is remembered ----------------------------------------------------

async def test_websites_are_saved_and_shown_in_punycode(vault, backend, home):
    item = await Rig(vault).save(website="faß.de", password=PW)
    assert item["website"] == "https://xn--fa-hia.de"
    await Rig(vault).save(website="fass.de", password=PW2)
    assert saved(backend, home, "default") == {("https://xn--fa-hia.de", DANA): PW, ("https://fass.de", DANA): PW2}
    # One saved before, in Unicode: shown in punycode, one entry with it, and rewritten when next saved.
    put(backend, home, "scout", website="https://bücher.de")
    old = next(i for i in vault.list()["items"] if i["agents"] == ["scout"])
    assert old["website"] == "https://xn--bcher-kva.de"
    again = save(vault, refs=old["refs"], website="https://xn--bcher-kva.de", agents=("scout",))
    assert again["website"] == "https://xn--bcher-kva.de"
    assert list(saved(backend, home, "scout")) == [("https://xn--bcher-kva.de", DANA)]


async def test_a_suggested_sites_page_is_only_used_if_the_suggestion_is_taken(vault):
    page = "https://login.other.com/somebody-elses-form"
    rig = Rig(vault, {"https://example.com": Found("elsewhere", "https://example.com", "https://login.other.com",
                                                   page=page)})
    await rig.save(password=PW)
    await rig.settle()
    await rig.save(website="login.other.com", username="other", password=PW)
    await rig.settle()
    assert rig.checker.asked == ["https://example.com", "https://login.other.com"]


# ---- over the phone's connection ---------------------------------------------------------

async def test_the_phone_is_told_and_can_decline(gw, store, agents, db_path):
    gw.vault = agents(gw)
    checker = FakeChecker({"https://example.com": answer("https://example.com", "https://sso.other.com", "elsewhere")})
    gate = checker.hold("https://example.com")
    gw.vault_checks = VaultChecks(gw.vault, checker, gw.publish_vault_changed)
    pid = gw._profiles()[0]["profile_id"]
    ws, _ = await phone(gw, store)
    got = await ask(store, ws, "vault.save", {"website": "example.com", "username": "dana", "password": PW,
                                              "agents": [pid]}, "v1")
    assert got["data"]["item"]["check"] == {"status": "checking"}
    refs = got["data"]["item"]["refs"]
    gate.set()
    told = await recv(ws)
    assert told["type"] == "vault.changed" and told["data"] == {}
    got = await ask(store, ws, "vault.list", {}, "v2")
    assert got["data"]["items"][0]["check"] == {"status": "ask", "website": "https://sso.other.com"}
    await ws.send(env(store, "vault.check.dismiss", {"refs": refs}, msg_id="v3"))
    seen = {m["type"]: m for m in await drain(ws)}
    assert seen["vault.check.dismiss.result"]["data"] == {} and "vault.changed" in seen
    got = await ask(store, ws, "vault.list", {}, "v4")
    assert "check" not in got["data"]["items"][0]
    got = await ask(store, ws, "vault.check.dismiss", {"refs": "x"}, "v5")
    assert got["data"]["code"] == "INVALID_REQUEST"
    assert PW not in json.dumps(seen)
    for path in db_path.parent.glob(db_path.name + "*"):
        assert b"sso.other.com" not in path.read_bytes(), path  # held in memory only


async def test_the_service_checks_when_it_can_and_closes_it(tmp_path, backend, fake_hermes_root):
    class Bridge:
        async def deliver_to_agent(self, *a, **k):
            pass
    cfg = LekoraConfig(db_path=str(tmp_path / "lekora.db"), listen_host="127.0.0.1")
    checker = FakeChecker()
    svc = LekoraService(Bridge(), cfg, hermes_version="0.22.5", hermes_vault=backend, sign_in_pages=checker)
    await svc.start()
    try:
        assert svc.gateway.vault_checks is not None
    finally:
        await svc.stop()
    assert checker.closed
