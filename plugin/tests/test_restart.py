"""Restarting Hermes from the app (docs/restart.md), with a fake runner: nothing is restarted."""

import asyncio
import logging
import sys
import uuid
from types import ModuleType, SimpleNamespace

import pytest
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed

from lekora import restart as module
from lekora.plugin import LekoraConfig, LekoraService
from lekora.restart import BOOT, Restart, RestartProblem
from tests.test_gateway import env, gw, recv  # noqa: F401  (gw fixture)
from tests.test_history import drain
from tests.test_keys import phone


class Runner:
    def __init__(self, working=0):
        self.working = working
        self.asked, self.stopped, self.launched = [], [], 0
        self._restart_requested = self._draining = False
        self._stop_task = None

    def _active_work_count(self):
        return self.working

    async def stop(self, **how):
        self.stopped.append(how)

    async def _launch_detached_restart_command(self):
        self.launched += 1

    def request_restart(self, *, detached=False, via_service=False):
        self.asked.append({"detached": detached, "via_service": via_service})
        self._restart_requested = self._draining = True
        self._restart_detached, self._restart_via_service = detached, via_service
        return True


def make(runner, via_service=True):
    return Restart(lambda: runner, lambda: via_service)


def test_hello_offers_it_and_says_which_run_of_hermes_this_is():
    runner = Runner()
    assert make(runner).hello() == {"restart": True, "boot": BOOT}
    runner._restart_requested = True
    assert make(runner).hello() == {"restart": True, "boot": BOOT, "restarting": True}


@pytest.mark.parametrize("runner", [None, object(), SimpleNamespace(request_restart=print)])
def test_a_hermes_without_it_offers_nothing(runner):
    made = make(runner)
    assert made.hello() == {}
    for type_ in ("hermes.restart", "hermes.restart.status"):
        with pytest.raises(RestartProblem) as err:
            made.answer(type_, {}, "phone")
        assert err.value.code == "RESTART_UNAVAILABLE"


def test_looking_never_restarts():
    runner = Runner(working=2)
    made = make(runner)
    made.hello()
    assert made.answer("hermes.restart.status", {}, "phone") == {"busy": 2, "background": 0, "restarting": False}
    assert runner.asked == [] and runner.stopped == []


@pytest.mark.parametrize("via_service", [True, False])
def test_asked_once_however_often_the_phone_asks(via_service):
    runner = Runner(working=1)
    made = make(runner, via_service)
    for _ in range(3):
        assert made.answer("hermes.restart", {"boot": BOOT}, "phone") == {"restarting": True, "busy": 1}
    assert runner.asked == [{"detached": not via_service, "via_service": via_service}]
    assert made.answer("hermes.restart.status", {}, "phone") == {"busy": 1, "background": 0, "restarting": True}


def test_a_request_resent_to_the_new_hermes_does_not_restart_it_again():
    runner = Runner()
    got = make(runner).answer("hermes.restart", {"boot": "the run before"}, "phone")
    assert got == {"restarting": False, "busy": 0} and runner.asked == []


@pytest.mark.parametrize("data", [{}, {"boot": ""}, {"boot": None}, {"boot": 7}])
def test_it_has_to_say_which_run_it_means(data):
    runner = Runner()
    with pytest.raises(RestartProblem) as err:
        make(runner).answer("hermes.restart", data, "phone")
    assert err.value.code == "INVALID_REQUEST" and runner.asked == []


@pytest.mark.parametrize("field,value", [("_draining", True), ("_stop_task", object())])
def test_a_hermes_being_stopped_is_left_to_stop(field, value):
    runner = Runner()
    setattr(runner, field, value)
    with pytest.raises(RestartProblem) as err:
        make(runner).answer("hermes.restart", {"boot": BOOT}, "phone")
    assert err.value.code == "HERMES_STOPPING" and runner.asked == []


def test_a_runner_without_the_full_count_uses_the_chat_count():
    runner = Runner()
    runner._active_work_count = None
    runner._running_agent_count = lambda: 3
    assert make(runner).answer("hermes.restart.status", {}, "phone")["busy"] == 3


def test_hermes_refusing_is_said_without_its_words():
    runner = Runner()

    def refuse(**kwargs):
        raise RuntimeError("something private")
    runner.request_restart = refuse
    with pytest.raises(RestartProblem) as err:
        make(runner).answer("hermes.restart", {"boot": BOOT}, "phone")
    assert err.value.code == "RESTART_FAILED" and "private" not in err.value.reason


def test_the_log_says_who_asked_without_naming_the_phone(caplog):
    with caplog.at_level(logging.INFO):
        make(Runner()).answer("hermes.restart", {"boot": BOOT}, "Someone's iPhone")
    assert "asked Hermes to restart" in caplog.text and "Someone" not in caplog.text


@pytest.fixture
def hermes_says(monkeypatch):
    """Stands in for Hermes' ``gateway.restart``: what it detects, and whether there is a terminal."""
    def build(supervised, container, terminal):
        fake = ModuleType("gateway.restart")
        fake.is_gateway_supervisor_process = lambda: supervised
        fake.is_container_restart_context = lambda: container
        monkeypatch.setitem(sys.modules, "gateway", ModuleType("gateway"))
        monkeypatch.setitem(sys.modules, "gateway.restart", fake)
        monkeypatch.setattr(module, "_on_a_terminal", lambda: terminal)
    return build


@pytest.mark.parametrize("supervised,container,terminal,via_service", [
    (True, False, False, True),    # systemd, launchd, s6
    (False, True, False, True),    # Docker, Podman
    (False, False, True, False),   # typed into a terminal
    (False, False, False, False),  # nohup, Windows
    (True, False, True, False),    # typed into a terminal that carries a service's markers
    (True, True, True, True),      # a container run with a terminal
])
def test_how_it_comes_back_follows_how_hermes_runs(hermes_says, supervised, container, terminal, via_service):
    hermes_says(supervised, container, terminal)
    runner = Runner()
    Restart.from_hermes(lambda: runner).answer("hermes.restart", {"boot": BOOT}, "phone")
    assert runner.asked == [{"detached": not via_service, "via_service": via_service}]


def test_no_runner_means_no_restart_offered(hermes_says):
    hermes_says(True, False, False)
    assert Restart.from_hermes(lambda: None) is None


def test_no_hermes_restart_module_means_no_restart_offered(monkeypatch):
    monkeypatch.setitem(sys.modules, "gateway.restart", None)
    assert Restart.from_hermes(lambda: Runner()) is None


async def test_over_the_phones_connection(gw, store):
    """The wiring: hello says it can, the two messages are answered, and errors carry their code."""
    async def ask(ws, type_, data):
        msg_id = str(uuid.uuid4())
        await ws.send(env(store, type_, data, msg_id=msg_id))
        return [m for m in await drain(ws) if m.get("id") == msg_id][0]

    runner = Runner(working=1)
    gw.restart = make(runner)
    ws, ack = await phone(gw, store)
    await drain(ws)
    assert ack["data"]["restart"] is True and ack["data"]["boot"] == BOOT
    got = await ask(ws, "hermes.restart.status", {})
    assert got["type"] == "hermes.restart.status.result" and runner.asked == []
    assert got["data"] == {"busy": 1, "background": 0, "restarting": False}
    got = await ask(ws, "hermes.restart", {"boot": BOOT})
    assert got["data"] == {"restarting": True, "busy": 1} and len(runner.asked) == 1
    got = await ask(ws, "hermes.restart", {"boot": BOOT, "now": True})
    assert got["data"] == {"restarting": True, "busy": 1}
    await settled()
    assert len(runner.stopped) == 1
    runner._restart_requested = False  # draining, but not for a restart
    got = await ask(ws, "hermes.restart", {"boot": BOOT})
    assert got["type"] == "error" and got["data"]["code"] == "HERMES_STOPPING"
    gw.restart = None
    got = await ask(ws, "hermes.restart", {})
    assert got["type"] == "error" and got["data"]["code"] == "RESTART_UNAVAILABLE"
    await ws.close()


async def settled():
    await asyncio.sleep(0.2)


def test_status_counts_what_runs_in_the_background(monkeypatch):
    def fake(name, **has):
        module_ = ModuleType(name)
        module_.__dict__.update(has)
        monkeypatch.setitem(sys.modules, name, module_)
    fake("tools")
    fake("tools.async_delegation", active_count=lambda: 2)
    fake("tools.process_registry", process_registry=SimpleNamespace(count_running=lambda: 3))
    status = lambda: make(Runner()).answer("hermes.restart.status", {}, "phone")["background"]  # noqa: E731
    assert status() == 5
    fake("tools.async_delegation", active_count=lambda: 1 / 0)
    assert status() == 3  # one that can't be asked counts nothing
    monkeypatch.setitem(sys.modules, "tools.process_registry", None)
    assert status() == 0


@pytest.mark.parametrize("via_service", [True, False])
async def test_now_stops_hermes_at_once_the_way_its_restart_does(via_service):
    runner = Runner(working=2)
    made = make(runner, via_service)
    for _ in range(3):
        got = made.answer("hermes.restart", {"boot": BOOT, "now": True}, "phone")
        assert got == {"restarting": True, "busy": 2}
    # at once: no new work, and Hermes' own /restart can't start a second one
    assert runner._restart_requested and runner._draining and runner._restart_task_started
    assert runner.stopped == []  # the phone's answer leaves first
    await settled()
    assert runner.stopped == [{"restart": True, "detached_restart": not via_service, "service_restart": via_service}]
    assert runner.launched == (0 if via_service else 1) and runner.asked == []


@pytest.mark.parametrize("via_service", [True, False])
async def test_now_ends_a_waiting_restart_keeping_how_hermes_comes_back(via_service):
    runner = Runner(working=1)
    made = make(runner, via_service)
    made.answer("hermes.restart", {"boot": BOOT}, "phone")
    await settled()
    assert runner.stopped == []
    made._via_service = lambda: not via_service  # the waiting one already chose
    assert made.answer("hermes.restart", {"boot": BOOT, "now": True}, "phone")["restarting"] is True
    await settled()
    assert runner.stopped == [{"restart": True, "detached_restart": not via_service, "service_restart": via_service}]
    assert len(runner.asked) == 1


@pytest.mark.parametrize("now", [False, None, 1, "true"])
async def test_only_a_plain_true_skips_the_wait(now):
    runner = Runner(working=1)
    make(runner).answer("hermes.restart", {"boot": BOOT, "now": now}, "phone")
    await settled()
    assert runner.stopped == [] and len(runner.asked) == 1


async def test_now_leaves_a_stop_alone(caplog):
    runner = Runner()
    runner._draining = True  # being stopped, not restarted
    with pytest.raises(RestartProblem) as err:
        make(runner).answer("hermes.restart", {"boot": BOOT, "now": True}, "phone")
    assert err.value.code == "HERMES_STOPPING"
    runner._restart_requested, runner._stop_task = True, object()  # the restart's own stop has begun
    assert make(runner).answer("hermes.restart", {"boot": BOOT, "now": True}, "phone")["restarting"] is True
    got = make(Runner()).answer("hermes.restart", {"boot": "the run before", "now": True}, "phone")
    assert got["restarting"] is False
    await settled()
    assert runner.stopped == [] and runner.launched == 0


async def test_a_stop_that_fails_is_logged_without_its_words(caplog):
    runner = Runner()

    async def refuse(**how):
        raise RuntimeError("something private")
    runner.stop = refuse
    make(runner).answer("hermes.restart", {"boot": BOOT, "now": True}, "phone")
    await settled()
    assert "restart failed" in caplog.text and "private" not in caplog.text


async def test_only_a_paired_phone_can_ask(gw, store):
    runner = Runner()
    gw.restart = make(runner)

    async def refused(ws):
        await ws.send(env(store, "hermes.restart", {"boot": BOOT}))
        got = await recv(ws)
        assert got["type"] == "error" and got["data"]["code"] == "AUTH_FAILED"
        with pytest.raises(ConnectionClosed):
            await ws.recv()

    await refused(await connect(f"ws://127.0.0.1:{gw.port}"))  # never said who it is
    ws, ack = await phone(gw, store)
    await drain(ws)
    for device in store.list_devices():
        store.revoke_device(device.device_id)  # removed while its connection is open
    await refused(ws)
    assert runner.asked == []


async def test_lekora_hands_it_to_the_gateway(tmp_path, fake_hermes_root):
    cfg = LekoraConfig(db_path=str(tmp_path / "s.db"), listen_host="127.0.0.1", hermes_root=str(fake_hermes_root))
    made = make(Runner())
    svc = LekoraService(SimpleNamespace(deliver_to_agent=None), cfg, hermes_version="0.22.5", hermes_restart=made)
    await svc.start()
    try:
        assert svc.gateway.restart is made
    finally:
        await svc.stop()


@pytest.mark.parametrize("says", ["raises", "false"])  # Hermes 1.x answers False
async def test_now_leaves_hermes_up_when_its_helper_wont_start(says):
    runner = Runner(working=1)

    async def broken():
        if says == "false":
            return False
        raise OSError("no helper")

    runner._launch_detached_restart_command = broken
    made = make(runner, via_service=False)
    made.answer("hermes.restart", {"boot": BOOT, "now": True}, "phone")
    await settled()
    assert runner.stopped == [] and not runner._draining and not runner._restart_requested
    assert made.answer("hermes.restart", {"boot": BOOT}, "phone")["restarting"] is True  # can be asked again
