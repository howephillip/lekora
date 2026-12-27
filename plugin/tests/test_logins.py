"""The login card (docs/vault.md, protocol.md §31), with a fake Hermes. Every login here is made up."""

import asyncio
import contextvars
import json
import logging
import sys
import threading
import uuid
from datetime import datetime, timedelta, timezone
from types import ModuleType, SimpleNamespace

import pytest

from lekora import hermes_logins
from lekora.logins import Logins
from lekora.prompts import Prompts
from lekora.vault import Vault, VaultProblem
from tests.test_gateway import PROFILES, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain
from tests.test_prompts import phone, respond

SITE = "https://shop.example.com"
DECLINED = "The user chose not to save a login for this site. Do not ask again this turn."
NAME, PW = "dana@example.com", "not-a-real-password-77"
NOW = datetime(2026, 11, 8, 23, 10, tzinfo=timezone.utc)


class FakeStores:
    """Hermes' per-agent vaults, in memory, with a file so Lekora has something to back up."""

    def __init__(self):
        self.items = {}
        self.broken_reads = set()

    def open(self, folder):
        stores = self

        class Store:
            def list_items(self):
                if folder.parent.name in stores.broken_reads:
                    raise ValueError("damaged")
                return list(stores.items.get(folder, []))

            def add_item(self, kind, label, secret, origin=None):
                item = SimpleNamespace(id="vault_" + uuid.uuid4().hex[:8], kind=kind, label=label, origin=origin,
                                       identifier=secret.get("identifier"), created_at="", secret=dict(secret))
                stores.items.setdefault(folder, []).append(item)
                folder.mkdir(parents=True, exist_ok=True)
                with (folder / "vault.json.enc").open("ab") as out:
                    out.write(b"sealed\n")
                return item

        return Store()

    def normalize_origin(self, url):
        return url


class Rig:
    def __init__(self, tmp_path, gw, store):
        self.root, self.gw, self.store = tmp_path / "hermes", gw, store
        self.stores = FakeStores()
        self.prompts = Prompts(lambda: gw, clock=lambda: NOW)
        gw.prompts = self.prompts
        ids = [p["profile_id"] for p in PROFILES]
        self.home = lambda pid: self.root / "agents" / pid
        self.vault = Vault(lambda: ids, self.home, self.stores, self.root / "backups")
        self.paused = []
        self.logins = Logins(self.prompts, self.vault, lambda: ids, self.home,
                             pause=lambda chat: self.paused.append((chat, True)),
                             resume=lambda chat: self.paused.append((chat, False)))
        self.logins.slice = 0.01
        self.logins.save_timeout = 0.5
        self.interrupted = threading.Event()
        self.given = []  # what reached "Hermes"
        self.hermes_saves = True
        self.told = []  # why "Hermes" got nothing

    def tool(self, agent="coder", chat="coder", home=None):
        """Hermes' save_login on its own thread: asks, and saves what it's given."""
        def run():
            answer = self.logins.ask(SITE, chat_id=chat, session_key="s", home=home or self.home(agent),
                                     interrupted=self.interrupted.is_set, told=self.told.append)
            if answer is None:
                return None
            self.given.append(dict(answer))
            if self.hermes_saves:
                self.stores.open(self.home(agent) / "vault").add_item(
                    "login", "shop.example.com", {"identifier": answer["identifier"], "password": answer["password"]},
                    origin=SITE)
            answer.clear()  # as Hermes does
            return True
        return asyncio.get_running_loop().run_in_executor(None, run)

    def cards(self, chat="coder"):
        return [e.payload["card"] for e in self.store.events_for_profile(chat) if e.payload.get("card")]

    def saved(self, agent="coder"):
        return self.stores.items.get(self.home(agent) / "vault", [])

    async def card(self, chat="coder"):
        for _ in range(200):
            if self.cards(chat):
                return self.cards(chat)[-1]
            await asyncio.sleep(0.01)
        raise AssertionError("no card")


@pytest.fixture
async def rig(tmp_path, gw, store):
    rig = Rig(tmp_path, gw, store)
    yield rig
    rig.logins.close_all()


def everything_kept(store):
    """Every byte of Lekora's database and its side files."""
    return b"".join(p.read_bytes() for p in store.path.parent.glob(store.path.name + "*"))


async def answer(ws, store, card_id, profile="coder", msg_id="r1", **data):
    await ws.send(respond(store, card_id, msg_id=msg_id, profile=profile, **data))
    got = await drain(ws, 0.8)
    return got, next(m for m in got if m["type"] in ("prompt.respond.ack", "error") and m["id"] == msg_id)


# ---- the card and the answer ------------------------------------------------------

async def test_a_lookalike_website_shows_as_punycode(rig, store):
    a = await phone(rig.gw, store, "a")
    waiting = asyncio.get_running_loop().run_in_executor(None, lambda: rig.logins.ask(
        "https://\u0430pple.com", chat_id="coder", session_key="s", home=rig.home("coder"),
        interrupted=rig.interrupted.is_set, told=rig.told.append))
    card = (await recv(a))["data"]["card"]
    assert card["website"] == "https://xn--pple-43d.com" and "xn--pple-43d.com" in card["site"]
    rig.interrupted.set()
    assert await waiting is None

async def test_a_typed_login_goes_to_the_vault_and_nowhere_else(rig, store, caplog):
    caplog.set_level(logging.DEBUG)
    a, b = await phone(rig.gw, store, "a"), await phone(rig.gw, store, "b")
    tool = rig.tool()
    first = await recv(a)
    assert first["data"]["role"] == "login" and first["profile_id"] == "coder"
    assert first["data"]["text"] == "Needs your login for shop.example.com"
    card = first["data"]["card"]
    assert card == {"kind": "login", "id": card["id"], "status": "pending", "site": "shop.example.com",
                    "website": SITE, "agent": "coder", "choices": ["not_now"],
                    "expires_at": "2026-11-08T23:15:00Z"}

    got, ack = await answer(a, store, card["id"], username=f"  {NAME} ", password=PW)
    assert ack["data"] == {"card_id": card["id"], "status": "saved"}
    assert await tool is True
    assert rig.given == [{"identifier": NAME, "password": PW}]
    assert [(i.origin, i.identifier, i.secret["password"]) for i in rig.saved()] == [(SITE, NAME, PW)]
    assert rig.saved("assistant") == []
    assert rig.cards()[-1]["status"] == "saved"
    others = await drain(b, 0.3)
    assert others[-1]["data"]["card"]["status"] == "saved"
    for secret in (PW, NAME):
        assert secret not in json.dumps(got + others)
        assert secret not in caplog.text
        assert secret.encode() not in everything_kept(store)
    assert rig.paused == [("coder", True), ("coder", False)]
    await a.close(); await b.close()


async def test_the_vault_is_backed_up_before_hermes_writes(rig, store):
    folder = rig.home("coder") / "vault"
    rig.stores.open(folder).add_item("login", "old", {"identifier": "old", "password": "x"}, origin="https://a.example")
    before = (folder / "vault.json.enc").read_bytes()
    ws = await phone(rig.gw, store)
    tool = rig.tool()
    card = await rig.card()
    await answer(ws, store, card["id"], username=NAME, password=PW)
    await tool
    assert (rig.root / "backups" / "coder" / "vault.json.enc.original").read_bytes() == before
    await ws.close()


async def test_not_now(rig, store):
    ws = await phone(rig.gw, store)
    tool = rig.tool()
    card = await rig.card()
    _, ack = await answer(ws, store, card["id"], choice="not_now")
    assert ack["data"]["status"] == "not_now"
    assert await tool is None and rig.saved() == [] and rig.cards()[-1]["status"] == "not_now"
    assert rig.told == ["not_now"]
    await ws.close()


async def test_nobody_answers(rig):
    rig.logins.timeout = 0.05
    assert await rig.tool() is None
    assert rig.cards()[-1]["status"] == "timed_out" and rig.prompts.pending_count() == 0
    assert rig.told == ["timed_out"]


async def test_a_stopped_turn_closes_the_card_and_a_late_answer_is_dropped(rig, store, caplog):
    caplog.set_level(logging.DEBUG)
    ws = await phone(rig.gw, store)
    tool = rig.tool()
    card = await rig.card()
    rig.interrupted.set()
    assert await tool is None and rig.told == ["closed"]
    await drain(ws)
    assert rig.cards()[-1]["status"] == "closed"
    _, ack = await answer(ws, store, card["id"], username=NAME, password=PW)
    assert ack["data"]["status"] == "closed" and rig.saved() == []
    assert PW not in caplog.text and PW.encode() not in everything_kept(store)
    await ws.close()


async def test_the_turn_ending_or_typing_leaves_the_card_waiting(rig, store):
    tool = rig.tool()
    card = await rig.card()
    rig.prompts.recheck_delay = 0
    await rig.prompts.turn_ended("coder")
    await rig.prompts.user_message("coder", "hello")
    await asyncio.sleep(0.05)
    assert rig.cards()[-1]["status"] == "pending" and not tool.done()
    assert await rig.prompts.respond("coder", {"card_id": card["id"], "choice": "not_now"}) == (card["id"], "not_now")


@pytest.mark.parametrize("data,why", [
    ({}, "Enter a username or email"),
    ({"username": "  ", "password": PW}, "Enter a username or email"),
    ({"username": NAME}, "Enter a password"),
    ({"username": NAME, "password": ""}, "Enter a password"),
    ({"username": NAME, "password": 7}, "Enter a password"),
    ({"username": "n" * 201, "password": PW}, "That username is too long"),
    ({"username": NAME, "password": PW * 500}, "That password is too long"),
    ({"username": NAME, "password": PW + "\udcff"}, "Enter a password"),
    ({"choice": "once", "password": PW}, "That choice isn't offered for this request"),
])
async def test_an_incomplete_answer_is_refused_and_the_card_stays(rig, store, caplog, data, why):
    caplog.set_level(logging.DEBUG)
    ws = await phone(rig.gw, store)
    tool = rig.tool()
    card = await rig.card()
    _, reply = await answer(ws, store, card["id"], **data)
    assert reply["type"] == "error" and reply["data"]["code"] == "INVALID_ANSWER" and reply["data"]["reason"] == why
    assert not tool.done() and rig.cards()[-1]["status"] == "pending" and PW not in caplog.text
    await ws.close()


async def test_hermes_not_keeping_it_says_so(rig, store):
    rig.hermes_saves = False
    ws = await phone(rig.gw, store)
    tool = rig.tool()
    card = await rig.card()
    _, ack = await answer(ws, store, card["id"], username=NAME, password=PW)
    assert ack["data"]["status"] == "failed" and rig.cards()[-1]["status"] == "failed"
    await tool
    await ws.close()


@pytest.mark.parametrize("how", ["backup", "unreadable"])
async def test_without_a_backup_hermes_gets_nothing(rig, store, caplog, how):
    caplog.set_level(logging.DEBUG)
    if how == "backup":
        def no(profile_id):
            raise VaultProblem("VAULT_FAILED", "disk")
        rig.vault.back_up = no
    else:
        folder = rig.home("coder") / "vault"
        folder.mkdir(parents=True)
        (folder / "vault.json.enc").write_bytes(b"x")
        rig.stores.broken_reads.add("coder")
    ws = await phone(rig.gw, store)
    tool = rig.tool()
    card = await rig.card()
    _, ack = await answer(ws, store, card["id"], username=NAME, password=PW)
    assert ack["data"]["status"] == "failed" and await tool is None and rig.given == []
    assert rig.told == ["failed"]
    assert PW not in caplog.text
    await ws.close()


async def test_a_second_answer_changes_nothing(rig):
    tool = rig.tool()
    card = await rig.card()
    one, two = await asyncio.gather(
        rig.prompts.respond("coder", {"card_id": card["id"], "username": NAME, "password": PW}),
        rig.prompts.respond("coder", {"card_id": card["id"], "username": "other", "password": "also-made-up"}))
    assert one == two == (card["id"], "saved")
    await tool
    assert rig.given == [{"identifier": NAME, "password": PW}]


async def test_a_folder_that_is_no_agents_gets_no_card(rig, tmp_path):
    assert await rig.tool(home=tmp_path / "elsewhere") is None
    assert rig.cards() == [] and rig.told == ["unavailable"]


async def test_the_login_is_for_whoever_hermes_is_running_as(rig):
    """A helper running as another agent: the card is in this chat and names whose vault it is."""
    tool = rig.tool(agent="assistant", chat="coder")
    card = await rig.card()
    assert card["agent"] == "assistant"
    await rig.prompts.respond("coder", {"card_id": card["id"], "username": NAME, "password": PW})
    await tool
    assert len(rig.saved("assistant")) == 1 and rig.saved("coder") == []


async def test_lekora_stopping_lets_the_agent_go_on_and_the_card_expires(rig):
    tool = rig.tool()
    await rig.card()
    rig.logins.close_all()
    assert await tool is None and rig.saved() == [] and rig.told == ["stopping"]
    assert rig.cards()[-1]["status"] == "pending"
    again = Prompts(lambda: rig.gw, clock=lambda: NOW)  # the next start
    assert await again.expire_leftovers() == 1 and rig.cards()[-1]["status"] == "expired"
    assert await rig.tool() is None


async def test_a_card_that_opens_just_as_lekora_stops_is_let_go(rig):
    publish = rig.prompts.ask_login

    async def stopped_meanwhile(*args):
        card_id = await publish(*args)
        rig.logins.close_all()  # stop() ran before the card's waiter was registered
        return card_id
    rig.prompts.ask_login = stopped_meanwhile
    assert await asyncio.wait_for(rig.tool(), 3) is None
    assert rig.told == ["stopping"] and rig.paused == [] and rig.saved() == []


async def test_a_password_that_breaks_something_is_not_logged(rig, store, caplog):
    caplog.set_level(logging.DEBUG)

    async def boom(profile_id, data):
        raise RuntimeError(f"about {data['password']}")
    rig.prompts.respond = boom
    ws = await phone(rig.gw, store)
    _, reply = await answer(ws, store, "c_x", username=NAME, password=PW)
    assert reply["type"] == "error" and PW not in reply["data"]["reason"] and PW not in caplog.text
    await ws.close()


# ---- the hook into Hermes ---------------------------------------------------------

def fake_hermes(monkeypatch):
    """Stand-ins for the Hermes modules the hook touches."""
    platform = contextvars.ContextVar("platform", default={})
    own = threading.local()
    unlock = ModuleType("agent.vault_backends.unlock")
    unlock.get_save_login_prompt_callback = lambda: getattr(own, "save", None)
    unlock.get_unlock_prompt_callback = lambda: getattr(own, "master", None)
    backends = ModuleType("agent.vault_backends")
    backends.unlock = unlock
    agent = ModuleType("agent")
    agent.vault_backends = backends
    session = ModuleType("gateway.session_context")
    session.get_session_env = lambda name, default="": platform.get().get(name, default)
    gateway = ModuleType("gateway")
    gateway.session_context = session
    constants = ModuleType("hermes_constants")
    constants.get_hermes_home = lambda: "/made/up/home"
    constants.hermes_home_key = lambda: "made-up-home"

    # The browser: its table of open sessions, and the commands sent to them.
    commands = []
    browser = ModuleType("tools.browser_tool")
    browser._cleanup_lock = threading.Lock()
    browser._active_sessions, browser._suspect_browser_sessions = {}, {}
    browser.BROWSER_SESSION_INACTIVITY_TIMEOUT = 120
    lifecycle = ModuleType("tools.browser_tool_lifecycle")
    lifecycle._session_has_expired = lambda info: bool(info.get("expired"))
    runner = ModuleType("tools.browser_tool_session")
    runner._run_browser_command = lambda key, command, args: commands.append((key, command, args)) or {"success": True}

    # The vault tool, with Hermes' own replies.
    tool = ModuleType("tools.browser_vault_tool")
    tool.fill, tool.break_save = {"success": True}, False

    def browser_vault_save_login(label="", task_id=None):
        answer = unlock.get_save_login_prompt_callback()(SITE, "shop.example.com")
        if not answer:
            return json.dumps({"success": False, "error_type": "save_declined", "error": DECLINED})
        if tool.break_save:
            return json.dumps({"success": False, "error_type": "save_failed", "error": f"bad {answer['password']}"})
        return json.dumps({"success": True, "handle": "vault_1", "fill": tool.fill, "next": "submit"})

    def browser_vault_unlock(backend_name):
        if not unlock.get_unlock_prompt_callback()(backend_name, "1Password"):
            return json.dumps({"success": False, "error_type": "unlock_cancelled",
                               "error": "The user declined to unlock 1Password."})
        return json.dumps({"success": True})

    tool.browser_vault_save_login, tool.browser_vault_unlock = browser_vault_save_login, browser_vault_unlock
    tool.browser_vault_fill = lambda handle, task_id=None: json.dumps(
        {"success": False, "error_type": "unlock_required", "error": "locked again; call browser_vault action=unlock."})
    tool.browser_vault_list = lambda: json.dumps(
        {"success": True, "items": [], "locked": [{"backend": "onepassword", "unlock": "browser_vault action=unlock"}]})
    tools = ModuleType("tools")
    tools.browser_tool, tools.browser_vault_tool = browser, tool

    for module in (agent, backends, unlock, gateway, session, constants, tools, browser, lifecycle, runner, tool):
        monkeypatch.setitem(sys.modules, module.__name__, module)
    return SimpleNamespace(unlock=unlock, platform=platform, own=own, tool=tool, browser=browser, runner=runner,
                           commands=commands)


def lekora_turn(**extra):
    return {"HERMES_SESSION_PLATFORM": "lekora", "HERMES_SESSION_CHAT_ID": "coder",
            "HERMES_SESSION_KEY": "k", **extra}


def test_only_lekora_turns_get_lekoras_prompt(monkeypatch):
    hermes = fake_hermes(monkeypatch)
    asked = []
    running = [SimpleNamespace(ask=lambda origin, **kw: asked.append((origin, kw["chat_id"], kw["session_key"],
                                                                        kw["home"])) or None)]
    assert hermes_logins.install(lambda: running[0])
    get = hermes.unlock.get_save_login_prompt_callback
    for env in ({}, {"HERMES_SESSION_PLATFORM": "telegram", "HERMES_SESSION_CHAT_ID": "1"},
                lekora_turn(HERMES_CRON_SESSION="1"), lekora_turn(HERMES_SESSION_CHAT_ID="")):
        hermes.platform.set(env)
        assert get() is None and hermes.unlock.get_unlock_prompt_callback() is None

    hermes.platform.set(lekora_turn())
    prompt = hermes.unlock.get_save_login_prompt_callback()
    assert prompt(SITE, "shop.example.com") is None
    assert asked == [(SITE, "coder", "k", "/made/up/home")]
    assert hermes.unlock.get_unlock_prompt_callback()("onepassword", "1Password") == ""  # never a master password

    hermes.platform.set({})  # handed on to a thread that then serves something else
    assert prompt(SITE, "shop.example.com") is None and len(asked) == 1
    hermes.platform.set(lekora_turn())
    running[0] = None  # Lekora stopped
    assert hermes.unlock.get_save_login_prompt_callback() is None and prompt(SITE, "x") is None


def test_hermes_own_prompt_wins_and_installing_again_does_not_stack(monkeypatch):
    hermes = fake_hermes(monkeypatch)
    original = hermes.unlock.get_save_login_prompt_callback
    assert hermes_logins.install(lambda: SimpleNamespace(ask=None))
    assert hermes_logins.install(lambda: SimpleNamespace(ask=None))
    assert hermes.unlock.get_save_login_prompt_callback._lekora_original is original
    hermes.platform.set(lekora_turn())
    hermes.own.save = lambda origin, host: None
    assert hermes.unlock.get_save_login_prompt_callback() is hermes.own.save


def test_a_failing_ask_never_reaches_hermes_as_an_error(monkeypatch, caplog):
    hermes = fake_hermes(monkeypatch)

    def ask(origin, **kw):
        raise RuntimeError("something private")
    assert hermes_logins.install(lambda: SimpleNamespace(ask=ask))
    hermes.platform.set(lekora_turn())
    assert hermes.unlock.get_save_login_prompt_callback()(SITE, "h") is None
    assert "something private" not in caplog.text


def test_an_older_hermes_without_these_prompts(monkeypatch):
    hermes = fake_hermes(monkeypatch)
    del hermes.unlock.get_save_login_prompt_callback
    assert not hermes_logins.install(lambda: None)


# ---- what the agent is told -------------------------------------------------------

def asking(why=None, answer=None):
    """A Lekora whose card ends this way."""
    def ask(origin, **kw):
        if why:
            kw["told"](why)
        return dict(answer) if answer else None
    return SimpleNamespace(ask=ask)


def reply_of(hermes, lekora, name="browser_vault_save_login", *args):
    assert hermes_logins.install(lambda: lekora)
    hermes.platform.set(lekora_turn())
    return json.loads(getattr(hermes.tool, name)(*args))


@pytest.mark.parametrize("why,error_type,says", [
    ("timed_out", "login_timed_out", "in time"),
    ("closed", "login_request_closed", "turn was stopped"),
    ("stopping", "login_request_closed", "Lekora stopped"),
    ("failed", "save_failed", "NOT saved"),
    ("unavailable", "prompt_unavailable", "was not asked"),
])
def test_only_a_real_no_is_called_a_no(monkeypatch, why, error_type, says):
    reply = reply_of(fake_hermes(monkeypatch), asking(why))
    assert reply["error_type"] == error_type and says in reply["error"]
    assert "chose not" not in reply["error"] and PW not in json.dumps(reply)


def test_not_now_stays_hermes_own_words(monkeypatch):
    reply = reply_of(fake_hermes(monkeypatch), asking("not_now"))
    assert reply == {"success": False, "error_type": "save_declined", "error": DECLINED}


def test_a_save_hermes_fails_at_quotes_nothing(monkeypatch):
    hermes = fake_hermes(monkeypatch)
    hermes.tool.break_save = True
    reply = reply_of(hermes, asking(answer={"identifier": NAME, "password": PW}))
    assert reply["error_type"] == "save_failed" and PW not in json.dumps(reply)


@pytest.mark.parametrize("fill,filled", [({"success": True}, None), ({"success": False, "error": "gone"}, False)])
def test_saved_is_not_called_filled_unless_it_was(monkeypatch, fill, filled):
    hermes = fake_hermes(monkeypatch)
    hermes.tool.fill = fill
    reply = reply_of(hermes, asking(answer={"identifier": NAME, "password": PW}))
    assert reply["success"] and reply.get("filled") is filled
    assert ("nothing was typed" in reply["next"]) == (filled is False)


def test_a_locked_password_manager_is_not_a_refusal_and_unlock_is_not_offered(monkeypatch):
    hermes = fake_hermes(monkeypatch)
    lekora = asking()
    unlocking = reply_of(hermes, lekora, "browser_vault_unlock", "onepassword")
    assert unlocking["error_type"] == "unlock_unavailable" and "declined" not in unlocking["error"]
    again = reply_of(hermes, lekora, "browser_vault_fill", "op_1")
    assert again["error_type"] == "unlock_unavailable" and "action=unlock" not in again["error"]
    assert reply_of(hermes, lekora, "browser_vault_list")["locked"][0]["unlock"] == "unavailable_in_this_session"

    hermes.own.master = lambda backend, name: ""  # where Hermes can prompt, its replies stand
    assert json.loads(hermes.tool.browser_vault_unlock("onepassword"))["error_type"] == "unlock_cancelled"
    assert "action=unlock" in hermes.tool.browser_vault_list()


# ---- the sign-in page stays open --------------------------------------------------

def test_this_agents_open_browsers_are_sent_a_real_command_and_none_is_started(monkeypatch):
    hermes = fake_hermes(monkeypatch)
    hermes_logins._keep_browser_open()
    assert hermes.commands == []
    hermes.browser._active_sessions.update({
        "mine": {"home_key": "made-up-home"}, "theirs": {"home_key": "another"},
        "broken": {"home_key": "made-up-home"}, "over": {"home_key": "made-up-home", "expired": True}})
    hermes.browser._suspect_browser_sessions["broken"] = "timed out"
    hermes_logins._keep_browser_open()
    assert hermes.commands == [("mine", "get", ["cdp-url"])]


@pytest.mark.parametrize("every,sent", [(3600.0, 1), (0.0, 3)])
def test_the_commands_repeat_while_the_card_waits(monkeypatch, every, sent):
    hermes = fake_hermes(monkeypatch)
    monkeypatch.setattr(hermes_logins, "KEEP_OPEN_EVERY", every)
    hermes.browser._active_sessions["mine"] = {"home_key": "made-up-home"}

    def ask(origin, **kw):
        for _ in range(3):
            kw["tick"]()
    reply_of(hermes, SimpleNamespace(ask=ask))
    assert len(hermes.commands) == sent
