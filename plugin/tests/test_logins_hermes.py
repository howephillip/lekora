"""The login card against Hermes' own ``browser_vault`` tool and ``VaultStore`` (docs/vault.md), in a throwaway
Hermes home. There's no browser: only the page's address and the typing into it are stood in. Every login here is
made up. Runs only where Hermes can be imported."""

import asyncio
import contextvars
import json
import logging
import os
import threading

import pytest

pytest.importorskip("agent.vault_store")
pytest.importorskip("cryptography")
pytest.importorskip("agent.vault_backends.unlock")
os.environ["HERMES_DISABLE_LAZY_INSTALLS"] = "1"

from agent import vault_backends  # noqa: E402
from agent.vault_backends import unlock  # noqa: E402
from agent.vault_store import VaultStore  # noqa: E402
from gateway.session_context import clear_session_vars, set_session_vars  # noqa: E402
from hermes_constants import get_hermes_home, hermes_home_key  # noqa: E402
from tools import browser_vault_tool  # noqa: E402
try:
    from tools import browser_tool, browser_tool_session  # noqa: E402
except ImportError:  # Hermes 1.x drives the browser itself
    browser_tool_session = None
    from browser import session as browser_tool  # noqa: E402
from tools.daemon_pool import DaemonThreadPoolExecutor  # noqa: E402
from tools.interrupt import set_interrupt  # noqa: E402
from tools.thread_context import propagate_context_to_thread  # noqa: E402

from lekora import hermes_logins  # noqa: E402
from lekora.gateway import Gateway  # noqa: E402
from lekora.hermes_vault import HermesVault  # noqa: E402
from lekora.logins import Logins  # noqa: E402
from lekora.prompts import Prompts  # noqa: E402
from lekora.vault import Vault  # noqa: E402

REAL_FILL = browser_vault_tool.browser_vault_fill
SITE = "https://shop.example.com"
NAME, PW = "dana@example.com", "not-a-real-password-55"
AGENTS = ["default", "coder"]


@pytest.fixture
def root(tmp_path, monkeypatch):
    home = tmp_path / "hermes"
    home.mkdir()
    monkeypatch.setenv("HERMES_HOME", str(home))
    return home


@pytest.fixture
async def rig(root, store, monkeypatch):
    for module, names in ((unlock, hermes_logins.GETTERS), (browser_vault_tool, hermes_logins.TOOLS)):
        for name in names:  # restored afterwards: the wrapping is for this test only
            monkeypatch.setattr(module, name, getattr(module, name))
    # No browser here.
    monkeypatch.setattr(browser_vault_tool, "_focus_bound_origin", lambda task, origin, kind: None)
    monkeypatch.setattr(browser_vault_tool, "_current_page_origin", lambda task: SITE)
    filled, typing = [], {"success": True}
    monkeypatch.setattr(browser_vault_tool, "browser_vault_fill",
                        lambda handle, task_id=None: filled.append(handle) or json.dumps(typing))

    gateway = Gateway(store, None, lambda: [])  # saves the cards; no phone connects here
    prompts = Prompts(lambda: gateway)
    home = lambda pid: root if pid == "default" else root / "profiles" / pid  # noqa: E731
    vault = Vault(lambda: AGENTS, home, HermesVault(), root / "lekora-backups" / "vault")
    logins = Logins(prompts, vault, lambda: AGENTS, home)
    logins.slice = 0.02
    running = [logins]
    assert hermes_logins.install(lambda: running[0])

    class Rig:
        pass
    rig = Rig()
    rig.prompts, rig.vault, rig.logins, rig.running, rig.filled, rig.home = prompts, vault, logins, running, filled, home
    rig.typing = typing
    rig.cards = lambda: [e.payload["card"] for e in store.events_for_profile("default") if e.payload.get("card")]
    yield rig
    logins.close_all()


def turn(rig, work, platform="lekora", chat="default", **session):
    """As the gateway runs a turn: its session variables bound, the work on a pool thread with that context."""
    def bound():
        tokens = set_session_vars(platform=platform, chat_id=chat, session_key="agent:main:lekora:dm:default",
                                  **session)
        try:
            return work()
        finally:
            clear_session_vars(tokens)
    context = contextvars.copy_context()
    return asyncio.get_running_loop().run_in_executor(None, context.run, bound)


def save_login():
    """The tool as an agent calls it."""
    return json.loads(browser_vault_tool._handle_vault({"action": "save_login"}, task_id="t"))


def in_hermes_workers():
    """The same, two hand-offs deeper, the way Hermes runs tools: its worker pool, then its context carrier."""
    def on_a_bare_thread():
        out = []
        thread = threading.Thread(target=propagate_context_to_thread(lambda: out.append(save_login())))
        thread.start()
        thread.join()
        return out[0]
    pool = DaemonThreadPoolExecutor(max_workers=1)
    try:
        return pool.submit(propagate_context_to_thread(on_a_bare_thread)).result()
    finally:
        pool.shutdown(wait=False)


async def card(rig):
    for _ in range(300):
        if rig.cards():
            return rig.cards()[-1]
        await asyncio.sleep(0.01)
    raise AssertionError("no card")


@pytest.mark.parametrize("work", [save_login, in_hermes_workers])
async def test_hermes_saves_what_is_typed_in_the_card(rig, root, store, caplog, work):
    caplog.set_level(logging.DEBUG)
    VaultStore(base_dir=root / "vault").add_item(
        "login", "old", {"identifier_type": "username", "identifier": "old", "password": "made-up-old"},
        origin="https://old.example.com")
    before = (root / "vault" / "vault.json.enc").read_bytes()
    tool = turn(rig, work)
    shown = await card(rig)
    assert shown["website"] == SITE and shown["agent"] == "default"
    status = await rig.prompts.respond("default", {"card_id": shown["id"], "username": NAME, "password": PW})
    assert status == (shown["id"], "saved")
    result = await tool
    assert result["success"] and result["identifier"] == NAME  # Hermes tells the agent the username, never this:
    assert PW not in json.dumps(result)
    theirs = VaultStore(base_dir=root / "vault")
    [meta] = [m for m in theirs.list_items() if m.origin == SITE]
    assert theirs.resolve_secret(meta.id) == {"password": PW} and rig.filled == [meta.id]
    assert not (root / "profiles").exists()
    assert (root / "lekora-backups" / "vault" / "default" / "vault.json.enc.original").read_bytes() == before
    assert PW not in caplog.text
    assert PW.encode() not in b"".join(p.read_bytes() for p in store.path.parent.glob(store.path.name + "*"))


async def test_not_now_is_hermes_declined(rig, root):
    tool = turn(rig, save_login)
    shown = await card(rig)
    await rig.prompts.respond("default", {"card_id": shown["id"], "choice": "not_now"})
    assert (await tool)["error_type"] == "save_declined" and not (root / "vault").exists()


async def test_the_sign_in_page_stays_open_while_the_card_waits(rig, root, monkeypatch):
    """The browser's background process has its own idle clock: only a command sent to it counts. Hermes' own
    command runner and session table here; only the program it would start is stood in."""
    sent = []

    def dispatch(task_id, session_info, browser_cmd, command, args, timeout, engine):
        sent.append((task_id, command, list(args), str(get_hermes_home())))
        return "auto", {"success": True, "data": {"cdpUrl": "ws://127.0.0.1:1/devtools/browser/x"}}

    if browser_tool_session is not None:
        monkeypatch.setattr(browser_tool_session, "_browser_command_preflight", lambda: {"browser_cmd": "not-run"})
        monkeypatch.setattr(browser_tool_session, "_dispatch_browser_command", dispatch)
    monkeypatch.setattr(hermes_logins, "KEEP_OPEN_EVERY", 0.05)
    open_now = {key: {"session_name": f"h_{key}", "features": {}, "cdp_url": None, "home_key": home}
                for key, home in (("mine", hermes_home_key()), ("theirs", "/another/agent"))}
    monkeypatch.setattr(browser_tool, "_active_sessions", dict(open_now))
    monkeypatch.setattr(browser_tool, "_session_last_activity", {"mine": 1.0, "theirs": 1.0})
    monkeypatch.setattr(browser_tool, "_session_owner_homes", {"mine": str(root), "theirs": "/another/agent"})
    monkeypatch.setattr(browser_tool, "_cleanup_thread", threading.current_thread(), raising=False)

    tool = turn(rig, save_login)
    shown = await card(rig)
    await asyncio.sleep(0.4)
    assert browser_tool_session is None or len(sent) >= 2 and set((t, c, tuple(a), h) for t, c, a, h in sent) == {("mine", "get", ("cdp-url",), str(root))}
    assert browser_tool._session_last_activity["mine"] > 1.0 and browser_tool._session_last_activity["theirs"] == 1.0
    assert browser_tool._active_sessions == open_now  # nothing started, nothing replaced
    await rig.prompts.respond("default", {"card_id": shown["id"], "choice": "not_now"})
    await tool


async def test_a_card_nobody_answers_is_not_called_a_no(rig, root):
    rig.logins.timeout = 0.05
    result = await turn(rig, save_login)
    assert result["error_type"] == "login_timed_out" and "did not refuse" in result["error"]
    assert not (root / "vault").exists()


@pytest.mark.parametrize("broken", ["backup", "write"])
async def test_a_save_that_fails_says_so_and_quotes_nothing(rig, root, store, caplog, monkeypatch, broken):
    caplog.set_level(logging.DEBUG)

    def no(*args, **kwargs):
        raise ValueError(f"could not take {PW}")
    if broken == "backup":
        monkeypatch.setattr(rig.vault, "back_up", no)
    else:
        monkeypatch.setattr(VaultStore, "add_item", no)
    tool = turn(rig, save_login)
    shown = await card(rig)
    await rig.prompts.respond("default", {"card_id": shown["id"], "username": NAME, "password": PW})
    result = await tool
    assert result["error_type"] == "save_failed" and "NOT saved" in result["error"]
    assert PW not in json.dumps(result) and PW not in caplog.text and rig.cards()[-1]["status"] == "failed"


async def test_saved_but_the_page_is_gone_is_not_called_filled(rig):
    rig.typing.clear()
    rig.typing.update(success=False, error="Could not determine the current page origin.")
    tool = turn(rig, save_login)
    shown = await card(rig)
    await rig.prompts.respond("default", {"card_id": shown["id"], "username": NAME, "password": PW})
    result = await tool
    assert result["success"] and result["filled"] is False and "nothing was typed" in result["next"]
    assert rig.cards()[-1]["status"] == "saved"


class Locked:
    name, display_name, needs_unlock = "onepassword", "1Password", True

    def is_unlocked(self):
        return False

    def unlock(self, master):
        raise AssertionError("Lekora never has a master password")


async def test_a_locked_password_manager_is_not_a_refusal(rig, monkeypatch):
    monkeypatch.setattr(vault_backends, "enabled_backends", lambda: [Locked()])
    monkeypatch.setattr(vault_backends, "backend_for_handle", lambda handle: Locked())
    monkeypatch.setattr(browser_vault_tool, "browser_vault_fill", REAL_FILL)
    assert hermes_logins.install(lambda: rig.logins)

    def call(**args):
        return json.loads(browser_vault_tool._handle_vault(args, task_id="t"))
    for args in ({"action": "unlock", "backend": "onepassword"}, {"action": "fill", "handle": "op_1"}):
        result = await turn(rig, lambda: call(**args))
        assert result["error_type"] == "unlock_unavailable" and "declined" not in result["error"], args
    [locked] = (await turn(rig, lambda: call(action="list")))["locked"]
    assert locked["unlock"] == "unavailable_in_this_session" and rig.cards() == []


async def test_stopping_the_turn_ends_the_wait(rig):
    thread = []

    def work():
        thread.append(threading.get_ident())
        try:
            return save_login()
        finally:
            set_interrupt(False, thread[0])
    tool = turn(rig, work)
    await card(rig)
    set_interrupt(True, thread[0])  # what /stop does to a tool's thread
    assert (await asyncio.wait_for(tool, 5))["error_type"] == "login_request_closed"
    assert rig.cards()[-1]["status"] == "closed"


@pytest.mark.parametrize("platform,session", [("telegram", {}), ("", {}), ("lekora", {"cron_session": "1"})])
async def test_other_turns_are_as_without_lekora(rig, platform, session):
    result = await turn(rig, save_login, platform=platform, **session)
    assert result["error_type"] == "prompt_unavailable" and rig.cards() == []


async def test_and_so_is_a_lekora_turn_once_lekora_stopped(rig):
    rig.running[0] = None
    assert (await turn(rig, save_login))["error_type"] == "prompt_unavailable"
    assert await turn(rig, lambda: (unlock.get_save_login_prompt_callback(), unlock.can_prompt_here())) == (None, False)


async def test_a_pool_thread_keeps_nothing_of_a_lekora_turn(rig):
    pool = DaemonThreadPoolExecutor(max_workers=1)
    try:
        def lekora():
            return pool.submit(propagate_context_to_thread(unlock.can_prompt_here)).result()
        assert await turn(rig, lekora) is True
        assert await turn(rig, lekora, platform="telegram") is False  # the same pooled thread
    finally:
        pool.shutdown(wait=False)
